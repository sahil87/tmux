#!/bin/sh
# End-to-end verification of sahil87/tmux hexokit custom features:
#   1. Version stamp (3.8a-hk1) and #{hexokit_features}
#   2. %option-changed across pane/window/session/server on set & unset
#   3. Stock control client without option-notify receives 0 %option-changed lines
#   4. no-target implies ignore-size and does not break send-keys (read-only or writable)
#   5. no-pty control mode over plain stdin/stdout pipes and < /dev/null listener
#   6. Zero-session attach with -f no-target (no anchor session needed)

set -eu

TMUX_BIN="${1:-${TMUX_BIN:-./tmux}}"
SOCK="hk-test-$$"
SOCK_ZERO="hk-zero-$$"
TMPDIR_TEST=$(mktemp -d "${TMPDIR:-/tmp}/tmux-hk-test.XXXXXX")
PIDS=""

cleanup() {
	for pid in $PIDS; do
		kill "$pid" 2>/dev/null || true
	done
	"$TMUX_BIN" -L "$SOCK" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -L "$SOCK_ZERO" -f /dev/null kill-server 2>/dev/null || true
	rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT INT TERM

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

pass() {
	printf 'PASS: %s\n' "$1"
}

wait_for_grep() {
	pattern="$1"
	file="$2"
	attempts=0
	while [ "$attempts" -lt 50 ]; do
		if grep -Fq "$pattern" "$file" 2>/dev/null; then
			return 0
		fi
		sleep 0.1
		attempts=$((attempts + 1))
	done
	return 1
}

wait_for_count() {
	pattern="$1"
	file="$2"
	want="$3"
	attempts=0
	while [ "$attempts" -lt 50 ]; do
		got=$(grep -Fc "$pattern" "$file" 2>/dev/null || true)
		if [ "$got" -ge "$want" ]; then
			return 0
		fi
		sleep 0.1
		attempts=$((attempts + 1))
	done
	return 1
}

# Scrub inherited TMUX env so tests never touch caller's server.
unset TMUX TMUX_PANE

TMUX_CMD() {
	"$TMUX_BIN" -L "$SOCK" -f /dev/null "$@"
}

TMUX_ZERO() {
	"$TMUX_BIN" -L "$SOCK_ZERO" -f /dev/null "$@"
}

# 1. Version stamp and #{hexokit_features}.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
EXPECTED_VER=$(sed -n 's/^AC_INIT(\[tmux\], \([^)]*\))/\1/p' "$SCRIPT_DIR/../configure.ac" 2>/dev/null || true)
[ -n "$EXPECTED_VER" ] || EXPECTED_VER="3.8a-hk2"
ver=$("$TMUX_BIN" -V)
[ "$ver" = "tmux $EXPECTED_VER" ] || fail "expected 'tmux $EXPECTED_VER', got '$ver'"
pass "tmux -V reports '$ver'"

TMUX_CMD new-session -d -s main -x 80 -y 24 'exec sleep 60'
features=$(TMUX_CMD display-message -p '#{hexokit_features}')
[ "$features" = "option-notify,no-target,no-pty" ] || \
	fail "expected #{hexokit_features}='option-notify,no-target,no-pty', got '$features'"
pass "#{hexokit_features} = $features"

SID=$(TMUX_CMD display-message -t main -p '#{session_id}')
WID=$(TMUX_CMD display-message -t main -p '#{window_id}')
PID=$(TMUX_CMD display-message -t main -p '#{pane_id}')

# 2 & 3. Opt-in %option-changed vs stock control client (no option-notify).
OPT_FIFO="$TMPDIR_TEST/opt.in"
OPT_OUT="$TMPDIR_TEST/opt.out"
STOCK_FIFO="$TMPDIR_TEST/stock.in"
STOCK_OUT="$TMPDIR_TEST/stock.out"
mkfifo "$OPT_FIFO" "$STOCK_FIFO"

(sleep 60 > "$OPT_FIFO") &
PIDS="$PIDS $!"
(sleep 60 > "$STOCK_FIFO") &
PIDS="$PIDS $!"

"$TMUX_BIN" -L "$SOCK" -f /dev/null -C attach-session -t main \
	-f no-target,option-notify < "$OPT_FIFO" > "$OPT_OUT" 2>&1 &
OPT_PID=$!
PIDS="$PIDS $OPT_PID"

"$TMUX_BIN" -L "$SOCK" -f /dev/null -C attach-session -t main \
	-f ignore-size < "$STOCK_FIFO" > "$STOCK_OUT" 2>&1 &
STOCK_PID=$!
PIDS="$PIDS $STOCK_PID"

wait_for_grep '%end ' "$OPT_OUT" || fail "option-notify control client did not attach"
wait_for_grep '%end ' "$STOCK_OUT" || fail "stock control client did not attach"

# Verify no-target implies ignore-size.
flags=$(TMUX_CMD list-clients -F '#{client_flags}' | grep 'no-target' || true)
case "$flags" in
	*no-target*ignore-size*|*ignore-size*no-target*) ;;
	*) fail "expected no-target client to imply ignore-size, got '$flags'" ;;
esac
case "$flags" in
	*option-notify*) ;;
	*) fail "expected option-notify in client_flags, got '$flags'" ;;
esac
pass "client_flags exposes no-target, ignore-size, and option-notify"

# Exercise set-option and set-option -u across all 4 scopes.
TMUX_CMD set-option -p -t "$PID" @rk_pane_agent_state working
TMUX_CMD set-option -p -u -t "$PID" @rk_pane_agent_state

TMUX_CMD set-option -w -t "$WID" @rk_win_layout split
TMUX_CMD set-option -w -u -t "$WID" @rk_win_layout

TMUX_CMD set-option -t "$SID" @rk_ses_color blue
TMUX_CMD set-option -u -t "$SID" @rk_ses_color

TMUX_CMD set-option -s @rk_srv_origin https://example.test
TMUX_CMD set-option -s -u @rk_srv_origin

TMUX_CMD set-option -g @rk_global_flag 1
TMUX_CMD set-option -g -u @rk_global_flag

# Rename window as a sync barrier for the stock control client.
TMUX_CMD rename-window -t "$WID" synced-win

wait_for_count "%option-changed pane $PID @rk_pane_agent_state" "$OPT_OUT" 2 || \
	{ cat "$OPT_OUT" >&2; fail "missing pane %option-changed (set+unset)"; }
wait_for_count "%option-changed window $WID @rk_win_layout" "$OPT_OUT" 2 || \
	{ cat "$OPT_OUT" >&2; fail "missing window %option-changed (set+unset)"; }
wait_for_count "%option-changed session $SID @rk_ses_color" "$OPT_OUT" 2 || \
	{ cat "$OPT_OUT" >&2; fail "missing session %option-changed (set+unset)"; }
wait_for_count "%option-changed server - @rk_srv_origin" "$OPT_OUT" 2 || \
	{ cat "$OPT_OUT" >&2; fail "missing server (-s) %option-changed (set+unset)"; }
wait_for_count "%option-changed server - @rk_global_flag" "$OPT_OUT" 2 || \
	{ cat "$OPT_OUT" >&2; fail "missing server (-g) %option-changed (set+unset)"; }
pass "%option-changed emitted for pane/window/session/server on set and unset"

wait_for_grep "synced-win" "$STOCK_OUT" || fail "stock client did not receive window rename"
if grep -Fq "%option-changed" "$STOCK_OUT"; then
	cat "$STOCK_OUT" >&2
	fail "stock control client without option-notify received %option-changed"
fi
pass "stock control client without option-notify received 0 %option-changed lines"

# 4. Read-only and writable no-target control clients must NOT break send-keys.
kill "$STOCK_PID" 2>/dev/null || true
wait "$STOCK_PID" 2>/dev/null || true

RO_FIFO="$TMPDIR_TEST/ro.in"
RO_OUT="$TMPDIR_TEST/ro.out"
mkfifo "$RO_FIFO"
(sleep 60 > "$RO_FIFO") &
PIDS="$PIDS $!"

"$TMUX_BIN" -L "$SOCK" -f /dev/null -C attach-session -t main \
	-r -f no-target < "$RO_FIFO" > "$RO_OUT" 2>&1 &
RO_PID=$!
PIDS="$PIDS $!"
wait_for_grep '%end ' "$RO_OUT" || fail "read-only no-target client did not attach"

# External one-shot send-keys must succeed even though the most recent client is read-only + no-target.
TMUX_CMD send-keys -t "$PID" "hello" Enter || \
	fail "send-keys failed with read-only -f no-target control client attached"
pass "send-keys succeeds with read-only and writable -f no-target control clients"

# 5a. Plain pipe command round-trip over stdin/stdout (no PTY).
PIPE_OUT="$TMPDIR_TEST/pipe.out"
printf 'display-message -p "#{hexokit_features}"\n\n' | \
	"$TMUX_BIN" -L "$SOCK" -f /dev/null -C attach-session -t main -f no-target \
	> "$PIPE_OUT" 2>&1
grep -Fq "option-notify,no-target,no-pty" "$PIPE_OUT" || \
	{ cat "$PIPE_OUT" >&2; fail "no-pty stdin/stdout pipe command round-trip failed"; }
pass "no-pty stdin/stdout pipe command round-trip succeeded"

# 5b. Pure /dev/null listener with -f no-target,option-notify (no PTY).
NULL_OUT="$TMPDIR_TEST/null.out"
"$TMUX_BIN" -L "$SOCK" -f /dev/null -C attach-session -t main \
	-f no-target,option-notify < /dev/null > "$NULL_OUT" 2>&1 &
NULL_PID=$!
PIDS="$PIDS $NULL_PID"
wait_for_grep '%end ' "$NULL_OUT" || fail "/dev/null control client did not attach"
sleep 0.2
kill -0 "$NULL_PID" 2>/dev/null || fail "/dev/null control client exited prematurely"
TMUX_CMD set-option -p -t "$PID" @rk_null_probe ok
wait_for_grep "%option-changed pane $PID @rk_null_probe" "$NULL_OUT" || \
	{ cat "$NULL_OUT" >&2; fail "/dev/null control client missed %option-changed"; }
pass "no-pty < /dev/null listener receives %option-changed cleanly"

# 6. Zero-session attach (no anchor session required) when exit-empty is off.
TMUX_ZERO start-server \; set-option -s exit-empty off
ZERO_FIFO="$TMPDIR_TEST/zero.in"
ZERO_OUT="$TMPDIR_TEST/zero.out"
mkfifo "$ZERO_FIFO"
(sleep 60 > "$ZERO_FIFO") &
PIDS="$PIDS $!"

"$TMUX_BIN" -L "$SOCK_ZERO" -f /dev/null -C attach-session \
	-f no-target,ignore-size,option-notify < "$ZERO_FIFO" > "$ZERO_OUT" 2>&1 &
ZERO_PID=$!
PIDS="$PIDS $ZERO_PID"
wait_for_grep '%end ' "$ZERO_OUT" || \
	{ cat "$ZERO_OUT" >&2; fail "zero-session control attach failed"; }

TMUX_ZERO new-session -d -s ephemeral -x 80 -y 24 'exec sleep 60'
wait_for_grep '%sessions-changed' "$ZERO_OUT" || \
	{ cat "$ZERO_OUT" >&2; fail "zero-session client missed %sessions-changed"; }
EPID=$(TMUX_ZERO display-message -t ephemeral -p '#{pane_id}')
TMUX_ZERO set-option -p -t "$EPID" @rk_zero_probe alive
wait_for_grep "%option-changed pane $EPID @rk_zero_probe" "$ZERO_OUT" || \
	{ cat "$ZERO_OUT" >&2; fail "zero-session client missed %option-changed"; }

# Destroy the only session; client must remain alive because exit-empty is off.
TMUX_ZERO kill-session -t ephemeral
sleep 0.2
kill -0 "$ZERO_PID" 2>/dev/null || \
	{ cat "$ZERO_OUT" >&2; fail "zero-session no-target client exited after last session closed"; }
TMUX_ZERO set-option -s @rk_after_empty still_here
wait_for_grep "%option-changed server - @rk_after_empty" "$ZERO_OUT" || \
	{ cat "$ZERO_OUT" >&2; fail "zero-session client missed server option after last session closed"; }
pass "zero-session -f no-target control attach survives empty server lifecycle"

printf 'ALL HEXOKIT FEATURE TESTS PASSED\n'
