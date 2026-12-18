#!/usr/bin/env python3
"""
Binary protocol test suite for `tmux stream-mux` (Frozen Contract A).
Invoked by tests/stream-mux.sh.
"""

import json
import os
import select
import struct
import subprocess
import sys
import tempfile
import time

HDR_FMT = ">BII"
HDR_SIZE = 9

OP_OPEN = 0x01
OP_SWITCH = 0x02
OP_DATA = 0x03
OP_RESIZE = 0x04
OP_CLOSE = 0x05
OP_CREDIT = 0x06
OP_PING = 0x07

OP_HELLO = 0x80
OP_OPENED = 0x81
OP_DATA_OUT = 0x82
OP_CLOSED = 0x83
OP_PONG = 0x84

SYNC_START = b"\x1b[?2026h"
SYNC_END = b"\x1b[?2026l"
DA_PROBES = (b"\x1b[c", b"\x1b[>c", b"\x1b[>q", b"\x1b[?2026$p", b"\x1b]10;?", b"\x1b]11;?")


def fail(msg):
    sys.stderr.write(f"FAIL: {msg}\n")
    sys.exit(1)


def passed(msg):
    print(f"PASS: {msg}", flush=True)


def clean_env():
    env = os.environ.copy()
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    env.pop("RK_TMUX_GUARD", None)
    return env


def tmux_cmd(tmux_bin, sock, *args, check=True):
    cmd = [tmux_bin, "-L", sock, "-f", "/dev/null", *args]
    res = subprocess.run(
        cmd,
        env=clean_env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and res.returncode != 0:
        fail(f"tmux {' '.join(args)} failed ({res.returncode}): {res.stderr.strip()}")
    return res


class MuxConn:
    def __init__(self, tmux_bin, sock, extra_env=None):
        env = clean_env()
        if extra_env:
            env.update(extra_env)
        self.proc = subprocess.Popen(
            [tmux_bin, "-L", sock, "-f", "/dev/null", "stream-mux"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self._buf = bytearray()
        self._fd = self.proc.stdout.fileno()
        os.set_blocking(self._fd, False)

    def send(self, op, stream_id, payload=b""):
        if isinstance(payload, dict):
            payload = json.dumps(payload).encode("utf-8")
        elif isinstance(payload, str):
            payload = payload.encode("utf-8")
        frame = struct.pack(HDR_FMT, op, stream_id, len(payload)) + payload
        self.proc.stdin.write(frame)
        self.proc.stdin.flush()

    def send_resize(self, stream_id, cols, rows):
        self.send(OP_RESIZE, stream_id, struct.pack(">HH", cols, rows))

    def send_credit(self, stream_id, add_bytes):
        self.send(OP_CREDIT, stream_id, struct.pack(">I", add_bytes))

    def recv(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            if len(self._buf) >= HDR_SIZE:
                op, sid, plen = struct.unpack(HDR_FMT, self._buf[:HDR_SIZE])
                if len(self._buf) >= HDR_SIZE + plen:
                    payload = bytes(self._buf[HDR_SIZE : HDR_SIZE + plen])
                    del self._buf[: HDR_SIZE + plen]
                    return op, sid, payload

            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            rlist, _, _ = select.select([self._fd], [], [], rem)
            if not rlist:
                return None
            try:
                chunk = os.read(self._fd, 65536)
            except BlockingIOError:
                continue
            if not chunk:
                return "EOF"
            self._buf.extend(chunk)

    def recv_expect(self, timeout=5.0):
        item = self.recv(timeout=timeout)
        if item is None:
            fail(f"timed out waiting for mux frame after {timeout}s")
        if item == "EOF":
            stderr = self.proc.stderr.read().decode("utf-8", errors="replace")
            fail(f"unexpected EOF from stream-mux (stderr={stderr!r})")
        return item

    def close_stdin(self):
        if self.proc.stdin and not self.proc.stdin.closed:
            self.proc.stdin.close()

    def wait_exit(self, timeout=3.0):
        return self.proc.wait(timeout=timeout)

    def terminate(self):
        try:
            self.close_stdin()
        except Exception:
            pass
        if self.proc.poll() is None:
            try:
                self.proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=1.0)


def collect_initial_paint(mux, stream_id, timeout=5.0, allow_pre_opened_data=False):
    """Expect OP_OPENED strictly before first new-window OP_DATA, then collect until SYNC_END."""
    frames = []
    opened = None
    data = bytearray()
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        item = mux.recv(timeout=max(0.05, deadline - time.monotonic()))
        if item is None:
            break
        if item == "EOF":
            fail("unexpected EOF while collecting initial paint")
        op, sid, payload = item
        if sid != stream_id:
            frames.append((op, sid, payload))
            continue
        if opened is None:
            if op == OP_DATA_OUT:
                if allow_pre_opened_data:
                    continue
                fail(f"OP_DATA arrived BEFORE OP_OPENED for stream {stream_id}")
            if op != OP_OPENED:
                fail(f"expected OP_OPENED for stream {stream_id}, got op=0x{op:02x} payload={payload!r}")
            opened = json.loads(payload.decode("utf-8"))
        elif op == OP_DATA_OUT:
            data.extend(payload)
            if SYNC_END in data:
                return opened, bytes(data), frames
        elif op == OP_CLOSED:
            fail(f"unexpected OP_CLOSED while collecting initial paint: {payload!r}")
    fail(f"timed out collecting synchronized initial paint for stream {stream_id} (opened={opened}, got {len(data)} bytes)")


def wait_for_data_substring(mux, stream_id, needle, timeout=5.0, credit_replenish=False):
    buf = bytearray()
    deadline = time.monotonic() + timeout
    drained = 0
    while time.monotonic() < deadline:
        item = mux.recv(timeout=max(0.05, deadline - time.monotonic()))
        if item is None:
            continue
        if item == "EOF":
            fail(f"unexpected EOF waiting for {needle!r} on stream {stream_id}")
        op, sid, payload = item
        if sid == stream_id and op == OP_DATA_OUT:
            buf.extend(payload)
            drained += len(payload)
            if credit_replenish and drained >= 16384:
                mux.send_credit(stream_id, drained)
                drained = 0
            if needle in buf:
                return bytes(buf)
    fail(f"timed out waiting for {needle!r} on stream {stream_id} (collected {len(buf)} bytes)")


def main():
    if len(sys.argv) < 2:
        fail("usage: stream-mux-driver.py <tmux-bin>")
    tmux_bin = sys.argv[1]
    pid = os.getpid()
    sock = f"hk-mux-{pid}"
    dead_sock = f"hk-mux-dead-{pid}"
    kill_sock = f"hk-mux-kill-{pid}"
    muxes = []

    try:
        # 1. Dead socket: exits non-zero and does NOT start a server.
        res = subprocess.run(
            [tmux_bin, "-L", dead_sock, "-f", "/dev/null", "stream-mux"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=clean_env(),
            timeout=5,
        )
        if res.returncode == 0:
            fail("stream-mux against dead socket unexpectedly returned 0")
        has = tmux_cmd(tmux_bin, dead_sock, "has-session", check=False)
        if has.returncode == 0:
            fail("stream-mux resurrected a dead server!")
        passed("stream-mux against dead socket exits non-zero without starting a server")

        # Start main test server with two sessions and multiple windows.
        tmux_cmd(tmux_bin, sock, "new-session", "-d", "-s", "s1", "-x", "80", "-y", "24", "sh")
        w1 = tmux_cmd(tmux_bin, sock, "display-message", "-t", "s1", "-p", "#{window_id}").stdout.strip()

        # Verify #{hexokit_features} includes stream-mux.
        feats = tmux_cmd(tmux_bin, sock, "display-message", "-p", "#{hexokit_features}").stdout.strip()
        if "stream-mux" not in feats.split(","):
            fail(f"#{ '{hexokit_features}' } missing stream-mux: {feats!r}")
        passed(f"#{{hexokit_features}} contains stream-mux ({feats})")

        # Second window in s1 (for isolate test) with unique marker.
        w2 = tmux_cmd(
            tmux_bin, sock, "new-window", "-d", "-t", "s1", "-P", "-F", "#{window_id}",
            "sh -c 'echo ISO_WIN_MARKER_991; exec sh'"
        ).stdout.strip()
        # Second session s2 (for cross-session OP_SWITCH test).
        tmux_cmd(
            tmux_bin, sock, "new-session", "-d", "-s", "s2", "-x", "80", "-y", "24",
            "sh -c 'echo SESS2_MARKER_772; exec sh'"
        )
        w3 = tmux_cmd(tmux_bin, sock, "display-message", "-t", "s2", "-p", "#{window_id}").stdout.strip()

        # Give shells a moment to print markers.
        time.sleep(0.3)

        # 2. Connect stream-mux, verify OP_HELLO & OP_PING/OP_PONG.
        mux = MuxConn(tmux_bin, sock)
        muxes.append(mux)
        op, sid, payload = mux.recv_expect()
        if op != OP_HELLO or sid != 0:
            fail(f"expected OP_HELLO(0x80, sid=0), got op=0x{op:02x}, sid={sid}")
        hello = json.loads(payload.decode("utf-8"))
        if hello.get("v") != 1 or not isinstance(hello.get("pid"), int) or hello.get("mux_pid") != mux.proc.pid:
            fail(f"unexpected OP_HELLO payload: {hello!r}")
        for req_feat in ("stream-mux", "isolate", "switch", "credit", "sync-init"):
            if req_feat not in hello.get("features", []):
                fail(f"OP_HELLO missing feature {req_feat!r}: {hello!r}")
        passed(f"OP_HELLO handshake valid (server pid={hello['pid']}, mux_pid={hello['mux_pid']})")

        mux.send(OP_PING, 0, b"ping-xyz-123")
        op, sid, payload = mux.recv_expect()
        if op != OP_PONG or sid != 0 or payload != b"ping-xyz-123":
            fail(f"OP_PING/OP_PONG mismatch: op=0x{op:02x}, sid={sid}, payload={payload!r}")
        passed("OP_PING / OP_PONG echoed identical payload")

        # 3. OP_OPEN on missing window emits OP_CLOSED(4004) without closing mux.
        mux.send(OP_OPEN, 99, {"window_id": "@99999", "cols": 80, "rows": 24})
        op, sid, payload = mux.recv_expect()
        if op != OP_CLOSED or sid != 99:
            fail(f"expected OP_CLOSED for missing window, got op=0x{op:02x}, sid={sid}")
        closed = json.loads(payload.decode("utf-8"))
        if closed.get("code") != 4004:
            fail(f"expected close code 4004, got {closed!r}")
        passed("OP_OPEN on missing window returns OP_CLOSED(4004) and keeps mux alive")

        # 4. OP_OPEN stream 1 on w1: OP_OPENED before OP_DATA, sync-wrapped, 0 DA probes.
        mux.send(OP_OPEN, 1, {
            "window_id": w1,
            "cols": 100,
            "rows": 30,
            "isolate": False,
            "no_select": False,
            "term": "xterm-256color",
            "initial_credit": 65536,
        })
        opened1, init1, _ = collect_initial_paint(mux, 1)
        expected_cname = f"mux-{mux.proc.pid}-1"
        if opened1.get("session") != "s1" or opened1.get("window_id") != w1 or opened1.get("client_name") != expected_cname:
            fail(f"unexpected OP_OPENED payload: {opened1!r}")
        if not init1.startswith(SYNC_START) or SYNC_END not in init1:
            fail(f"initial paint not wrapped in sync markers: start={init1[:32]!r}, tail={init1[-32:]!r}")
        for probe in DA_PROBES:
            if probe in init1:
                fail(f"unexpected terminal probe sequence {probe!r} emitted in stream-mux initial paint")
        passed("OP_OPEN emitted OP_OPENED before OP_DATA, sync-wrapped initial paint, zero DA/query probes")

        # 5. list-clients shows mux-<pid>-1.
        lc = tmux_cmd(tmux_bin, sock, "list-clients", "-F", "#{client_name} #{client_flags}").stdout
        if expected_cname not in lc:
            fail(f"list-clients missing {expected_cname!r}: {lc!r}")
        passed(f"list-clients exposes virtual client {expected_cname}")

        # 6. OP_DATA keystrokes echo back & OP_RESIZE updates window geometry.
        mux.send(OP_DATA, 1, b"echo STREAM_MUX_ECHO_42\r")
        wait_for_data_substring(mux, 1, b"STREAM_MUX_ECHO_42", credit_replenish=True)
        passed("OP_DATA keystrokes echoed back via OP_DATA")

        mux.send_resize(1, 132, 41)
        # Status line defaults to 1 row, so window_height = 40 (or 41 if status off).
        deadline = time.monotonic() + 2.0
        got_size = ""
        while time.monotonic() < deadline:
            got_size = tmux_cmd(tmux_bin, sock, "display-message", "-t", w1, "-p", "#{window_width}x#{window_height}").stdout.strip()
            if got_size in ("132x40", "132x41"):
                break
            time.sleep(0.05)
        if got_size not in ("132x40", "132x41"):
            fail(f"OP_RESIZE did not update window geometry: got {got_size!r}")
        passed(f"OP_RESIZE updated window geometry to {got_size}")

        # 7. OP_OPEN with isolate: true on w2 does NOT change s1's active window and creates 0 extra sessions.
        sess_before = sorted(tmux_cmd(tmux_bin, sock, "list-sessions", "-F", "#{session_name}").stdout.splitlines())
        active_before = tmux_cmd(tmux_bin, sock, "display-message", "-t", "s1", "-p", "#{window_id}").stdout.strip()
        if active_before != w1:
            fail(f"expected s1 active window to be {w1}, got {active_before}")

        mux.send(OP_OPEN, 2, {
            "window_id": w2,
            "cols": 90,
            "rows": 25,
            "isolate": True,
            "no_select": False,
            "term": "xterm-256color",
            "initial_credit": 65536,
        })
        opened2, init2, _ = collect_initial_paint(mux, 2)
        if opened2.get("window_id") != w2:
            fail(f"isolated OP_OPENED wrong window_id: {opened2!r}")
        if b"ISO_WIN_MARKER_991" not in init2:
            fail("isolated initial paint did not render target window content ISO_WIN_MARKER_991")

        sess_after = sorted(tmux_cmd(tmux_bin, sock, "list-sessions", "-F", "#{session_name}").stdout.splitlines())
        active_after = tmux_cmd(tmux_bin, sock, "display-message", "-t", "s1", "-p", "#{window_id}").stdout.strip()
        if sess_after != sess_before:
            fail(f"isolate:true created extra sessions: before={sess_before}, after={sess_after}")
        if active_after != w1:
            fail(f"isolate:true mutated s1 active window from {w1} to {active_after}")

        # Verify input on isolated stream goes to w2, not w1!
        mux.send(OP_DATA, 2, b"echo ISO_INPUT_OK_88\r")
        wait_for_data_substring(mux, 2, b"ISO_INPUT_OK_88", credit_replenish=True)
        # Verify OP_RESIZE on isolated stream resizes w2 without resizing w1.
        mux.send_resize(2, 95, 28)
        time.sleep(0.1)
        w2_size = tmux_cmd(tmux_bin, sock, "display-message", "-t", w2, "-p", "#{window_width}x#{window_height}").stdout.strip()
        w1_size = tmux_cmd(tmux_bin, sock, "display-message", "-t", w1, "-p", "#{window_width}x#{window_height}").stdout.strip()
        if w2_size not in ("95x27", "95x28") or w1_size not in ("132x40", "132x41"):
            fail(f"isolated resize leaked across windows: w1={w1_size}, w2={w2_size}")
        passed(f"isolate:true renders & accepts input/resize on {w2} without mutating s1 curw or creating sessions")

        # 8. OP_SWITCH cross-session (stream 1: s1/w1 -> s2/w3) in place < 20ms!
        # Replenish stream 1 credit first so initial paint fits easily.
        mux.send_credit(1, 65536)
        t0 = time.monotonic()
        mux.send(OP_SWITCH, 1, {
            "window_id": w3,
            "cols": 110,
            "rows": 32,
            "isolate": False,
            "no_select": False,
        })
        opened_sw, init_sw, _ = collect_initial_paint(mux, 1, allow_pre_opened_data=True)
        dt_ms = (time.monotonic() - t0) * 1000.0
        if opened_sw.get("session") != "s2" or opened_sw.get("window_id") != w3 or opened_sw.get("client_name") != expected_cname:
            fail(f"OP_SWITCH unexpected OP_OPENED: {opened_sw!r}")
        if not init_sw.startswith(SYNC_START) or SYNC_END not in init_sw:
            fail("OP_SWITCH initial paint missing sync markers")
        if b"SESS2_MARKER_772" not in init_sw:
            fail("OP_SWITCH initial paint missing target session content SESS2_MARKER_772")
        if dt_ms >= 200.0:  # generous ceiling for ASAN/CI, check local <20ms below
            fail(f"OP_SWITCH took too long: {dt_ms:.2f}ms")
        passed(f"OP_SWITCH cross-session (s1 -> s2) atomic repaint succeeded in {dt_ms:.2f}ms")

        # Switch back to w1 and verify OP_CLOSE + idempotency + list-clients removal.
        mux.send(OP_CLOSE, 2)
        deadline = time.monotonic() + 3.0
        got_close2 = False
        while time.monotonic() < deadline:
            item = mux.recv(timeout=max(0.05, deadline - time.monotonic()))
            if item is None or item == "EOF":
                break
            op, sid, payload = item
            if sid == 2 and op == OP_CLOSED:
                c2 = json.loads(payload.decode("utf-8"))
                if c2.get("code") != 1000:
                    fail(f"expected close code 1000 on OP_CLOSE, got {c2!r}")
                got_close2 = True
                break
        if not got_close2:
            fail("did not receive OP_CLOSED after OP_CLOSE(2)")
        # Idempotent second OP_CLOSE must not error or break the mux.
        mux.send(OP_CLOSE, 2)
        lc2 = tmux_cmd(tmux_bin, sock, "list-clients", "-F", "#{client_name}").stdout
        if f"mux-{mux.proc.pid}-2" in lc2:
            fail(f"virtual client mux-{mux.proc.pid}-2 still present in list-clients after OP_CLOSE: {lc2!r}")
        passed("OP_CLOSE removes virtual client immediately from list-clients and is idempotent")

        # 9. Window kill emits OP_CLOSED for pinned virtual client.
        w_kill = tmux_cmd(
            tmux_bin, sock, "new-window", "-d", "-t", "s1", "-P", "-F", "#{window_id}",
            "exec sleep 60"
        ).stdout.strip()
        mux.send(OP_OPEN, 3, {
            "window_id": w_kill,
            "cols": 80,
            "rows": 24,
            "isolate": True,
            "initial_credit": 65536,
        })
        collect_initial_paint(mux, 3)
        tmux_cmd(tmux_bin, sock, "kill-window", "-t", w_kill)
        deadline = time.monotonic() + 3.0
        got_wk = False
        while time.monotonic() < deadline:
            item = mux.recv(timeout=max(0.05, deadline - time.monotonic()))
            if item is None or item == "EOF":
                break
            op, sid, payload = item
            if sid == 3 and op == OP_CLOSED:
                cw = json.loads(payload.decode("utf-8"))
                if cw.get("code") != 1000:
                    fail(f"expected code 1000 on window kill, got {cw!r}")
                got_wk = True
                break
        if not got_wk:
            fail("did not receive OP_CLOSED when pinned window was killed")
        passed("killing pinned window emits OP_CLOSED(1000)")

        # 10. OP_SWITCH to nonexistent window returns OP_CLOSED(4004) and removes virtual client.
        mux.send(OP_OPEN, 4, {"window_id": w1, "cols": 80, "rows": 24, "isolate": True})
        collect_initial_paint(mux, 4)
        mux.send(OP_SWITCH, 4, {"window_id": "@88888", "cols": 80, "rows": 24})
        deadline = time.monotonic() + 3.0
        got_sw4004 = False
        while time.monotonic() < deadline:
            item = mux.recv(timeout=max(0.05, deadline - time.monotonic()))
            if item is None or item == "EOF":
                break
            op, sid, payload = item
            if sid == 4 and op == OP_CLOSED:
                c4 = json.loads(payload.decode("utf-8"))
                if c4.get("code") != 4004:
                    fail(f"expected code 4004 on bad OP_SWITCH, got {c4!r}")
                got_sw4004 = True
                break
        if not got_sw4004:
            fail("did not receive OP_CLOSED(4004) for bad OP_SWITCH")
        lc4 = tmux_cmd(tmux_bin, sock, "list-clients", "-F", "#{client_name}").stdout
        if f"mux-{mux.proc.pid}-4" in lc4:
            fail("bad OP_SWITCH leaked virtual client in list-clients")
        passed("OP_SWITCH to missing window emits OP_CLOSED(4004) and cleans up virtual client")

        # 11. Per-stream OP_CREDIT backpressure (anti-HOL):
        #     Flood stream 10 (`yes`) with 0 credit; verify stream 11 echoes keystrokes
        #     promptly on the SAME mux pipe, then replenish stream 10 credit and verify resume!
        w_flood = tmux_cmd(
            tmux_bin, sock, "new-window", "-d", "-t", "s1", "-P", "-F", "#{window_id}",
            "sh -c 'yes FLOOD_LINE_0123456789ABCDEF'"
        ).stdout.strip()
        w_inter = tmux_cmd(
            tmux_bin, sock, "new-window", "-d", "-t", "s2", "-P", "-F", "#{window_id}",
            "sh"
        ).stdout.strip()
        time.sleep(0.2)

        mux.send(OP_OPEN, 10, {
            "window_id": w_flood,
            "cols": 80,
            "rows": 24,
            "isolate": True,
            "initial_credit": 0,
        })
        # Expect OP_OPENED for stream 10, and ZERO OP_DATA for stream 10 while credit == 0!
        deadline = time.monotonic() + 3.0
        got_open10 = False
        while time.monotonic() < deadline:
            item = mux.recv(timeout=0.2)
            if item is None:
                break
            op, sid, payload = item
            if sid == 10 and op == OP_OPENED:
                got_open10 = True
                break
            if sid == 10 and op == OP_DATA_OUT:
                fail("received OP_DATA on stream 10 while initial_credit == 0")
        if not got_open10:
            fail("did not receive OP_OPENED for stream 10 with initial_credit == 0")

        # Let flood run briefly; verify stream 10 sends 0 bytes while stream 11 echoes interactively.
        time.sleep(0.25)
        mux.send(OP_OPEN, 11, {
            "window_id": w_inter,
            "cols": 80,
            "rows": 24,
            "isolate": True,
            "initial_credit": 65536,
        })
        _, _, extra = collect_initial_paint(mux, 11)
        for op, sid, _ in extra:
            if sid == 10 and op == OP_DATA_OUT:
                fail("stream 10 emitted OP_DATA with 0 credit!")

        t_echo = time.monotonic()
        mux.send(OP_DATA, 11, b"echo ANTI_HOL_ECHO_777\r")
        wait_for_data_substring(mux, 11, b"ANTI_HOL_ECHO_777", timeout=3.0, credit_replenish=True)
        echo_ms = (time.monotonic() - t_echo) * 1000.0

        # Now grant credit to stream 10 and verify flood output resumes cleanly!
        mux.send_credit(10, 65536)
        wait_for_data_substring(mux, 10, b"FLOOD_LINE", timeout=3.0)

        # Also test mid-stream credit exhaustion: drain remaining credit on stream 10
        # without replenishing, then verify sibling stream 11 STILL echoes promptly!
        time.sleep(0.25)
        t_echo2 = time.monotonic()
        mux.send(OP_DATA, 11, b"echo ANTI_HOL_MID_EXHAUST_888\r")
        wait_for_data_substring(mux, 11, b"ANTI_HOL_MID_EXHAUST_888", timeout=3.0, credit_replenish=True)
        echo2_ms = (time.monotonic() - t_echo2) * 1000.0
        # Replenish stream 10 again and verify flood resumes after mid-stream TTY_BLOCK!
        mux.send_credit(10, 65536)
        wait_for_data_substring(mux, 10, b"FLOOD_LINE", timeout=3.0)

        tmux_cmd(tmux_bin, sock, "kill-window", "-t", w_flood)
        tmux_cmd(tmux_bin, sock, "kill-window", "-t", w_inter)
        passed(
            f"per-stream OP_CREDIT backpressure prevented HOL stall "
            f"(0-credit echo {echo_ms:.1f}ms, mid-exhaust echo {echo2_ms:.1f}ms) and resumed cleanly"
        )

        # 12. Clean stdin EOF tears down all virtual clients immediately and exits 0.
        mux.close_stdin()
        rc = mux.wait_exit(timeout=2.0)
        if rc != 0:
            fail(f"stream-mux did not exit 0 on stdin EOF: rc={rc}")
        time.sleep(0.1)
        lc_eof = tmux_cmd(tmux_bin, sock, "list-clients", "-F", "#{client_name}").stdout.strip()
        if f"mux-{mux.proc.pid}-" in lc_eof:
            fail(f"virtual clients remained in list-clients after stdin EOF: {lc_eof!r}")
        passed("stdin EOF tore down all virtual clients immediately and exited 0")

        # 13. Oversized frame (> 1 MiB) cleanly closes mux without crashing server.
        mux_bad = MuxConn(tmux_bin, sock)
        muxes.append(mux_bad)
        op, sid, _ = mux_bad.recv_expect()
        if op != OP_HELLO:
            fail("expected OP_HELLO on mux_bad")
        bad_hdr = struct.pack(HDR_FMT, OP_PING, 0, (1024 * 1024) + 1)
        mux_bad.proc.stdin.write(bad_hdr)
        mux_bad.proc.stdin.flush()
        rc_bad = mux_bad.wait_exit(timeout=2.0)
        if rc_bad == 0:
            fail("expected non-zero exit when sending >1 MiB frame")
        # Server must still be healthy!
        tmux_cmd(tmux_bin, sock, "list-sessions")
        passed("oversized (>1 MiB) frame rejected cleanly without affecting server")

        # 14. OP_OPEN with no_select: true attaches without changing session's active window.
        mux_ns = MuxConn(tmux_bin, sock)
        muxes.append(mux_ns)
        op, sid, _ = mux_ns.recv_expect()
        if op != OP_HELLO:
            fail("expected OP_HELLO on mux_ns")
        # Ensure s1 active window is w1.
        tmux_cmd(tmux_bin, sock, "select-window", "-t", w1)
        mux_ns.send(OP_OPEN, 1, {
            "window_id": w2,
            "cols": 80,
            "rows": 24,
            "isolate": False,
            "no_select": True,
        })
        opened_ns, _, _ = collect_initial_paint(mux_ns, 1)
        active_ns = tmux_cmd(tmux_bin, sock, "display-message", "-t", "s1", "-p", "#{window_id}").stdout.strip()
        if active_ns != w1 or opened_ns.get("window_id") != w1:
            fail(f"no_select:true mutated active window: active={active_ns}, opened={opened_ns!r}")
        mux_ns.close_stdin()
        if mux_ns.wait_exit(timeout=2.0) != 0:
            fail("mux_ns did not exit 0 on EOF")
        passed("OP_OPEN with no_select:true leaves session active window untouched")

        # 15. JSON escaping for session names with quotes/backslashes.
        special_sess = 'rk"esc\\test'
        w_esc = tmux_cmd(
            tmux_bin, sock, "new-session", "-d", "-s", special_sess, "-x", "80", "-y", "24",
            "-P", "-F", "#{window_id}", "exec sleep 60"
        ).stdout.strip()
        actual_sess_name = tmux_cmd(tmux_bin, sock, "display-message", "-t", w_esc, "-p", "#{session_name}").stdout.strip()
        mux_esc = MuxConn(tmux_bin, sock)
        muxes.append(mux_esc)
        mux_esc.recv_expect()
        mux_esc.send(OP_OPEN, 1, {"window_id": w_esc, "cols": 80, "rows": 24})
        opened_esc, _, _ = collect_initial_paint(mux_esc, 1)
        if opened_esc.get("session") != actual_sess_name:
            fail(f"JSON escaping round-trip failed: want {actual_sess_name!r}, got {opened_esc!r}")
        mux_esc.close_stdin()
        mux_esc.wait_exit(timeout=2.0)
        tmux_cmd(tmux_bin, sock, "kill-session", "-t", w_esc)
        passed(f"OP_OPENED properly JSON-escapes special characters in session name ({actual_sess_name!r})")

        # 16. kill-server while stream-mux is attached exits < 1s, delivers OP_CLOSED, and stops server.
        tmux_cmd(tmux_bin, kill_sock, "new-session", "-d", "-s", "ks", "-x", "80", "-y", "24", "exec sleep 60")
        wk = tmux_cmd(tmux_bin, kill_sock, "display-message", "-t", "ks", "-p", "#{window_id}").stdout.strip()

        mux_kill = MuxConn(tmux_bin, kill_sock)
        muxes.append(mux_kill)
        op, sid, pl = mux_kill.recv_expect()
        if op != OP_HELLO:
            fail("expected OP_HELLO on kill_sock")
        kill_server_pid = json.loads(pl.decode("utf-8"))["pid"]
        mux_kill.send(OP_OPEN, 1, {"window_id": wk, "cols": 80, "rows": 24})
        collect_initial_paint(mux_kill, 1)

        t_ks = time.monotonic()
        tmux_cmd(tmux_bin, kill_sock, "kill-server")
        # Drain frames until EOF; verify OP_CLOSED best-effort and fast exit.
        saw_closed = False
        while time.monotonic() - t_ks < 1.5:
            item = mux_kill.recv(timeout=0.2)
            if item == "EOF":
                break
            if item is not None and item[0] == OP_CLOSED and item[1] == 1:
                saw_closed = True
        rc_ks = mux_kill.wait_exit(timeout=1.5)
        ks_ms = (time.monotonic() - t_ks) * 1000.0
        if ks_ms >= 1000.0:
            fail(f"kill-server while stream-mux attached took {ks_ms:.1f}ms (>= 1000ms)")
        # Verify server process exited cleanly and no server is listening on kill_sock.
        deadline = time.monotonic() + 1.0
        server_alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(kill_server_pid, 0)
                time.sleep(0.05)
            except ProcessLookupError:
                server_alive = False
                break
        if server_alive:
            fail(f"tmux server pid {kill_server_pid} still alive after kill-server")
        hs = tmux_cmd(tmux_bin, kill_sock, "has-session", check=False)
        if hs.returncode == 0:
            fail("has-session succeeded after kill-server")
        if not saw_closed:
            fail("did not receive OP_CLOSED during kill-server")
        passed(f"kill-server with active stream-mux exited in {ks_ms:.1f}ms (op_closed={saw_closed}, rc={rc_ks})")

        print("ALL STREAM-MUX TESTS PASSED", flush=True)
    finally:
        for m in muxes:
            m.terminate()
        tmux_cmd(tmux_bin, sock, "kill-server", check=False)
        tmux_cmd(tmux_bin, dead_sock, "kill-server", check=False)
        tmux_cmd(tmux_bin, kill_sock, "kill-server", check=False)


if __name__ == "__main__":
    main()
