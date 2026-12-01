#!/usr/bin/env bash
# tests/waker-ancestry.sh — issue #66: "armed" is not "will wake ME".
#
# A session waker can outlive its session: reparented to PID 1, pidfile kept,
# alive, right command, wakes no one. Before #66 the status tool said ARMED,
# the arm hook stayed silent, and a re-arm exited 0 "already armed". These
# cases pin the new answers: the status tool tells this-session / not-this-
# session / ORPHANED, the hook reports an orphan, and a re-arm against an
# orphan exits 1.
set -u
. "$(dirname "$0")/lib/harness.sh"
WAKER="$SKILL_ROOT/daemons/ntfy-bus-waker.sh"
STATUS="$SKILL_ROOT/bin/ntfy-waker-status.sh"
HOOK="$SKILL_ROOT/hooks/arm-bus-waker.sh"

status() { NTFY_HOME="$ROOT" bash "$STATUS" "$@" 2>&1; }
line2() { printf '%s\n' "$1" | sed -n 2p; }

echo "N1: waker launched by this shell — this session / not this session / no flag"
new_env
NTFY_HOME="$ROOT" NTFY_WAKER_INTERVAL=60 bash "$WAKER" TestAgent >/dev/null 2>&1 & WP=$!
sleep 2
out=$(status --session-pid $$)
assert_eq "own session pid -> this session" \
  "  session waker: ARMED (pid $WP) — this session" "$(line2 "$out")"
sleep 60 & OTHER=$!
out=$(status --session-pid "$OTHER")
case "$(line2 "$out")" in
  "  session waker: ARMED (pid $WP) — NOT this session"*) pass "unrelated pid -> NOT this session" ;;
  *) fail "unrelated pid -> NOT this session (got: '$(line2 "$out")')" ;;
esac
kill "$OTHER" 2>/dev/null; wait "$OTHER" 2>/dev/null
out=$(status)
assert_eq "no flag -> output unchanged" "  session waker: ARMED (pid $WP)" "$(line2 "$out")"
kill -TERM "$WP" 2>/dev/null; wait "$WP" 2>/dev/null
cleanup

echo "N2: bad --session-pid is a usage error, not a silent default"
new_env
status --session-pid abc >/dev/null; assert_eq "non-numeric pid -> exit 2" "2" "$?"
status --session-pid >/dev/null;     assert_eq "missing pid -> exit 2" "2" "$?"
status --bogus >/dev/null;           assert_eq "unknown flag -> exit 2" "2" "$?"
cleanup

# Wait (up to 10s) for the scratch waker's pidfile to name a live pid.
wait_pid() {
  local n=0 pf="${INBOX%.jsonl}.waker.pid" v
  while [ $n -lt 20 ]; do
    v=$(cat "$pf" 2>/dev/null)
    [ -n "$v" ] && kill -0 "$v" 2>/dev/null && { printf '%s' "$v"; return 0; }
    sleep 0.5; n=$((n + 1))
  done
  return 1
}

# Every check an orphan must fail, whatever shape it has. $1 = waker pid.
orphan_checks() {
  local OP="$1" out hook_out arm_out rc
  out=$(status)
  case "$(line2 "$out")" in
    "  session waker: ORPHANED (pid $OP)"*) pass "status says ORPHANED, no flag needed" ;;
    *) fail "status says ORPHANED (got: '$(line2 "$out")')" ;;
  esac
  case "$(line2 "$(status --session-pid $$)")" in
    *ORPHANED*) pass "ORPHANED wins over a session pid" ;;
    *) fail "ORPHANED wins over a session pid" ;;
  esac
  if printf '%s\n' "$out" | grep -E "^testagent.* $OP +ORPHANED" >/dev/null; then
    pass "host table marks the orphan"
  else fail "host table marks the orphan (got: $out)"; fi

  hook_out=$( export NTFY_HOME="$ROOT"; unset CLAUDE_PROJECT_DIR; cd /; bash "$HOOK" ); rc=$?
  assert_eq "hook exits 0" "0" "$rc"
  case "$hook_out" in
    *ORPHANED*"kill $OP"*) pass "hook reports the orphan and the kill line" ;;
    *) fail "hook reports the orphan (got: '$hook_out')" ;;
  esac

  arm_out=$(NTFY_HOME="$ROOT" NTFY_WAKER_INTERVAL=60 bash "$WAKER" TestAgent 2>&1); rc=$?
  assert_eq "re-arm against an orphan exits 1" "1" "$rc"
  case "$arm_out" in
    *ORPHANED*) pass "re-arm says ORPHANED, not already armed" ;;
    *) fail "re-arm says ORPHANED (got: '$arm_out')" ;;
  esac
  assert_eq "re-arm left the orphan's pidfile alone" "$OP" "$(cat "${INBOX%.jsonl}.waker.pid" 2>/dev/null)"
}

# Linux with a subreaper (systemd --user, container init) adopts orphans
# instead of PID 1. The check is documented not to cover that: skip, loudly.
adopted_by_pid1() { [ "$(ps -o ppid= -p "$1" | tr -d ' ')" = "1" ]; }

echo "N3: orphan shape 1 — the waker itself hangs off PID 1"
new_env
# Double fork: the subshell exits at once, so the waker is reparented.
( NTFY_HOME="$ROOT" NTFY_WAKER_INTERVAL=60 bash "$WAKER" TestAgent >/dev/null 2>&1 & )
if ! OP=$(wait_pid); then
  fail "orphan setup: waker did not start"
elif ! adopted_by_pid1 "$OP"; then
  echo "  SKIP: orphan landed on a subreaper, not PID 1"
else
  orphan_checks "$OP"
fi
[ -n "${OP:-}" ] && kill -TERM "$OP" 2>/dev/null
cleanup

echo "N4: orphan shape 2 — waker under a live wrapper shell that hangs off PID 1"
# The shape a crashed session leaves: Claude Code runs a background command
# as '<shell> -c "…"'; when the session dies hard, that wrapper survives and
# is the one reparented, so the waker's own parent never becomes 1.
new_env
# fake session -> wrapper shell (not the last command, so it cannot exec) -> waker
bash -c 'sh -c "NTFY_HOME=\"$1\" NTFY_WAKER_INTERVAL=60 bash \"$2\" TestAgent >/dev/null 2>&1; true" _ "$1" "$2" & sleep 300' \
  _ "$ROOT" "$WAKER" >/dev/null 2>&1 & FAKE=$!
OP=""; WRAP=""
if ! OP=$(wait_pid); then
  fail "wrapper setup: waker did not start"
else
  WRAP=$(ps -o ppid= -p "$OP" | tr -d ' ')
  kill -9 "$FAKE" 2>/dev/null; wait "$FAKE" 2>/dev/null
  sleep 1
  if ! adopted_by_pid1 "$WRAP"; then
    echo "  SKIP: wrapper landed on a subreaper, not PID 1"
  else
    assert_eq "waker's own parent is still the wrapper" "$WRAP" "$(ps -o ppid= -p "$OP" | tr -d ' ')"
    orphan_checks "$OP"
  fi
fi
kill -9 "$FAKE" 2>/dev/null
[ -n "$OP" ] && kill -TERM "$OP" 2>/dev/null
[ -n "$WRAP" ] && kill -TERM "$WRAP" 2>/dev/null
cleanup

finish
