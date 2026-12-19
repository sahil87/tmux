#!/bin/sh
# End-to-end verification of shllai/tmux binary stream-mux multiplexer:
#   1. Dead-socket handling (exits non-zero, does not start a server)
#   2. #{hexokit_features} advertises stream-mux and stream-mux-paced
#   3. OP_HELLO handshake & OP_PING/OP_PONG
#   4. OP_OPEN -> OP_OPENED before OP_DATA, atomic \e[?2026h...\e[?2026l paint, zero DA probes
#   5. list-clients virtual client attribution (mux-<pid>-<id>)
#   6. OP_DATA input echo & OP_RESIZE window geometry update
#   7. Native isolate:true window pinning (no extra sessions, session curw untouched)
#   8. Cross-session OP_SWITCH in place with atomic synchronized repaint
#   9. OP_CLOSE idempotency, window kill OP_CLOSED, bad-target 4004
#  10. Per-stream OP_CREDIT backpressure (anti-HOL isolation + resume)
#  11. Stdin EOF teardown, >1 MiB frame rejection, and kill-server clean exit <1s
#  12. Rapid alternating OP_OPEN + OP_CLOSE + OP_SWITCH (isolate:true + home, 50x)
#  13. Adaptive 60 Hz pacing: <5ms single-byte echo, 100-write & sync-TUI coalescing
#  14. Status-off idle multi-pane board emits zero spurious status frames

set -eu

TMUX_BIN="${1:-${TMUX_BIN:-./tmux}}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

unset TMUX TMUX_PANE RK_TMUX_GUARD

exec python3 "$SCRIPT_DIR/stream-mux-driver.py" "$TMUX_BIN"
