#!/bin/sh
# End-to-end verification of sahil87/tmux hexokit custom features:
#   1. Version stamp and #{hexokit_features}
#   2. %option-changed across pane/window/session/server on set & unset
#   3. Stock control client without option-notify receives 0 %option-changed lines
#   4. no-target implies ignore-size and does not break send-keys (read-only or writable)
#   5. no-pty control mode over plain stdin/stdout pipes and < /dev/null listener
#   6. Zero-session attach with -f no-target (no anchor session needed)
#   7. Ordinary terminal attach using only the system terminfo database
#   8. Native CLI bare-kill-server guard and RK_TMUX_GUARD scrubbing

set -eu

TMUX_BIN="${1:-${TMUX_BIN:-./tmux}}"
SOCK="hk-test-$$"
SOCK_ZERO="hk-zero-$$"
SOCK_TTY="hk-tty-$$"
SOCK_GUARD_L="hk-guard-l-$$"
SOCK_GUARD_ENV="hk-guard-env-$$"
TMPDIR_TEST=$(mktemp -d "${TMPDIR:-/tmp}/tmux-hk-test.XXXXXX")
# Keep Unix socket paths under /tmp to stay well below macOS's 104-byte sun_path limit
# (macOS $TMPDIR is /private/var/folders/... which is already ~58 bytes).
GUARD_TMPDIR=$(mktemp -d "/tmp/tmux-hk-g.XXXXXX")
GUARD_SOCK_S="$GUARD_TMPDIR/s.sock"
PIDS=""

cleanup() {
	for pid in $PIDS; do
		kill "$pid" 2>/dev/null || true
	done
	"$TMUX_BIN" -L "$SOCK" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -L "$SOCK_ZERO" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -L "$SOCK_TTY" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -L "$SOCK_GUARD_L" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -L "$SOCK_GUARD_ENV" -f /dev/null kill-server 2>/dev/null || true
	"$TMUX_BIN" -S "$GUARD_SOCK_S" -f /dev/null kill-server 2>/dev/null || true
	TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -L default -f /dev/null kill-server 2>/dev/null || true
	rm -rf "$TMPDIR_TEST" "$GUARD_TMPDIR"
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

# Scrub inherited TMUX and RK_TMUX_GUARD env so tests never touch caller's server.
unset TMUX TMUX_PANE RK_TMUX_GUARD

TMUX_CMD() {
	"$TMUX_BIN" -L "$SOCK" -f /dev/null "$@"
}

TMUX_ZERO() {
	"$TMUX_BIN" -L "$SOCK_ZERO" -f /dev/null "$@"
}

TMUX_TTY() {
	"$TMUX_BIN" -L "$SOCK_TTY" -f /dev/null "$@"
}

# 1. Version stamp and #{hexokit_features}.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
EXPECTED_VER=$(sed -n 's/^AC_INIT(\[tmux\], \([^)]*\))/\1/p' "$SCRIPT_DIR/../configure.ac" 2>/dev/null || true)
[ -n "$EXPECTED_VER" ] || EXPECTED_VER="3.8a-hk7"
ver=$("$TMUX_BIN" -V)
[ "$ver" = "tmux $EXPECTED_VER" ] || fail "expected 'tmux $EXPECTED_VER', got '$ver'"
pass "tmux -V reports '$ver'"

TMUX_CMD new-session -d -s main -x 80 -y 24 'exec sleep 60'
features=$(TMUX_CMD display-message -p '#{hexokit_features}')
[ "$features" = "option-notify,no-target,no-pty,stream-mux,stream-mux-paced" ] || \
	fail "expected #{hexokit_features}='option-notify,no-target,no-pty,stream-mux,stream-mux-paced', got '$features'"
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

# 7. Ordinary terminal attach. Control clients never open terminfo, so only this
# catches a build that cannot read the system database. A pane supplies the
# terminal because script(1) takes different arguments on each platform. HOME
# and TERMINFO* are cleared so a personal database cannot hide the failure. Only
# non-control clients count: a running HexoKit attaches control clients to every
# server it finds.
TMUX_TTY new-session -d -s inner -x 80 -y 24 'exec sleep 60'
TMUX_CMD set-option -g remain-on-exit on
TTY_PANE=$(TMUX_CMD new-window -d -P -F '#{pane_id}' -t main: \
	env -u TMUX -u TERMINFO -u TERMINFO_DIRS \
	HOME="$TMPDIR_TEST" TERM=xterm-256color \
	"$TMUX_BIN" -L "$SOCK_TTY" -f /dev/null attach-session -t inner)
attempts=0
until TMUX_TTY list-clients -F '#{client_control_mode} #{client_termname}' | \
	grep -Fxq '0 xterm-256color'; do
	if [ "$attempts" -ge 50 ]; then
		TMUX_CMD capture-pane -p -S - -t "$TTY_PANE" | sed '/^$/d' >&2
		fail "terminal client did not attach with TERM=xterm-256color"
	fi
	sleep 0.1
	attempts=$((attempts + 1))
done
pass "terminal client attaches using the system terminfo database"

# 8. Native CLI bare-kill-server guard and RK_TMUX_GUARD scrubbing.
TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null new-session -d -s guardtest 'exec sleep 60'
GUARD_SOCK_PATH=$(TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -L default -f /dev/null display-message -p '#{socket_path}')
GUARD_ERR="$TMPDIR_TEST/guard.err"

expect_guard_blocked() {
	desc="$1"
	shift
	rc=0
	"$@" > /dev/null 2> "$GUARD_ERR" || rc=$?
	[ "$rc" -eq 1 ] || \
		{ cat "$GUARD_ERR" >&2; fail "$desc: expected exit 1, got $rc"; }
	grep -Fq "tmux: BLOCKED: kill-server without an explicit -L/-S socket (TMUX_TMPDIR is ignored when \$TMUX is set)." "$GUARD_ERR" || \
		{ cat "$GUARD_ERR" >&2; fail "$desc: missing expected BLOCKED message"; }
	grep -Fq "Re-run with an explicit socket:  tmux -L <name> kill-server" "$GUARD_ERR" || \
		{ cat "$GUARD_ERR" >&2; fail "$desc: missing explicit socket hint"; }
	grep -Fq "Or bypass once:                  RK_TMUX_GUARD=off tmux kill-server" "$GUARD_ERR" || \
		{ cat "$GUARD_ERR" >&2; fail "$desc: missing bypass hint"; }
	TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -L default -f /dev/null has-session -t guardtest || \
		fail "$desc: guarded server was killed despite block"
}

# 8a. Bare kill-server blocked (both outside and inside $TMUX, and after flags/--).
expect_guard_blocked "bare kill-server" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null kill-server
expect_guard_blocked "bare kill-server after --" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null -- kill-server
expect_guard_blocked "bare kill-server with \$TMUX set" \
	env TMUX="$GUARD_SOCK_PATH,1,0" TMUX_TMPDIR="$TMPDIR_TEST/other" "$TMUX_BIN" -f /dev/null kill-server

# 8b. Unambiguous prefix kill-ser blocked.
expect_guard_blocked "prefix kill-ser" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null kill-ser

# 8c. Chained commands containing kill-server blocked.
expect_guard_blocked "chained display ; kill-server" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null display \; kill-server
expect_guard_blocked "chained display-message ; kill-server" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null display-message -p hi \; kill-server
expect_guard_blocked "chained unknown alias ; kill-server" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null nonexistent-alias \; kill-server

# 8d. Non-'off' RK_TMUX_GUARD values do not bypass the guard.
expect_guard_blocked "RK_TMUX_GUARD=1 still blocks" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" RK_TMUX_GUARD=1 "$TMUX_BIN" -f /dev/null kill-server
expect_guard_blocked "RK_TMUX_GUARD=OFF still blocks" \
	env TMUX_TMPDIR="$GUARD_TMPDIR" RK_TMUX_GUARD=OFF "$TMUX_BIN" -f /dev/null kill-server
pass "bare, prefix, and chained kill-server invocations are blocked"

# 8e. send-keys with literal 'kill-server' argument is allowed without -L/-S.
TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -f /dev/null send-keys -t guardtest "kill-server" || \
	fail "send-keys \"kill-server\" without -L/-S was unexpectedly blocked"
TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -L default -f /dev/null has-session -t guardtest || \
	fail "server missing after send-keys \"kill-server\""
pass "send-keys \"kill-server\" is allowed without -L/-S"

# 8f. RK_TMUX_GUARD=off allows bare kill-server on isolated TMUX_TMPDIR server.
TMUX_TMPDIR="$GUARD_TMPDIR" RK_TMUX_GUARD=off "$TMUX_BIN" -f /dev/null kill-server || \
	fail "RK_TMUX_GUARD=off tmux kill-server failed"
attempts=0
while TMUX_TMPDIR="$GUARD_TMPDIR" "$TMUX_BIN" -L default -f /dev/null has-session -t guardtest 2>/dev/null; do
	[ "$attempts" -lt 50 ] || fail "isolated server still running after RK_TMUX_GUARD=off kill-server"
	sleep 0.1
	attempts=$((attempts + 1))
done
pass "RK_TMUX_GUARD=off allows bare kill-server"

# 8g. Explicit -L <sock> kill-server is allowed.
"$TMUX_BIN" -L "$SOCK_GUARD_L" -f /dev/null new-session -d -s ltest 'exec sleep 60'
"$TMUX_BIN" -L "$SOCK_GUARD_L" -f /dev/null kill-server || \
	fail "tmux -L <sock> kill-server failed"
attempts=0
while "$TMUX_BIN" -L "$SOCK_GUARD_L" -f /dev/null has-session -t ltest 2>/dev/null; do
	[ "$attempts" -lt 50 ] || fail "-L server still running after kill-server"
	sleep 0.1
	attempts=$((attempts + 1))
done
pass "tmux -L <sock> kill-server is allowed"

# 8h. Explicit -S <path> kill-server is allowed.
"$TMUX_BIN" -S "$GUARD_SOCK_S" -f /dev/null new-session -d -s stest 'exec sleep 60'
"$TMUX_BIN" -S "$GUARD_SOCK_S" -f /dev/null kill-server || \
	fail "tmux -S <path> kill-server failed"
attempts=0
while "$TMUX_BIN" -S "$GUARD_SOCK_S" -f /dev/null has-session -t stest 2>/dev/null; do
	[ "$attempts" -lt 50 ] || fail "-S server still running after kill-server"
	sleep 0.1
	attempts=$((attempts + 1))
done
pass "tmux -S <path> kill-server is allowed"

# 8i. RK_TMUX_GUARD=off on server startup must NOT leak into server global or pane environment.
GUARD_ENV_FILE="$TMPDIR_TEST/guard-env.out"
RK_TMUX_GUARD=off "$TMUX_BIN" -L "$SOCK_GUARD_ENV" -f /dev/null new-session -d -s envtest \
	"printf '%s\n' \"\${RK_TMUX_GUARD-UNSET}\" > '$GUARD_ENV_FILE'; exec sleep 60"
env_out=$("$TMUX_BIN" -L "$SOCK_GUARD_ENV" -f /dev/null show-environment -g)
if printf '%s\n' "$env_out" | grep -q '^RK_TMUX_GUARD='; then
	printf '%s\n' "$env_out" >&2
	fail "RK_TMUX_GUARD leaked into server show-environment -g"
fi
wait_for_grep "UNSET" "$GUARD_ENV_FILE" || \
	{ cat "$GUARD_ENV_FILE" >&2 2>/dev/null || true; fail "RK_TMUX_GUARD leaked into pane environment"; }
"$TMUX_BIN" -L "$SOCK_GUARD_ENV" -f /dev/null kill-server
pass "RK_TMUX_GUARD is scrubbed before server start and absent from show-environment -g"

printf 'ALL HEXOKIT FEATURE TESTS PASSED\n'
