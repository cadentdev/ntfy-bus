#!/usr/bin/env bash
# tests/workflow-login.sh — the Send/CheckInbox/Watch curl calls send a login
# only when one is set, and a refused Watch stream is visible.
#
# Found by the plugin-only install test (#57): every shipped curl passed
# `-u "${NTFY_USER}:${NTFY_PASS}"`, so with no login configured ntfy.sh got an
# empty login and answered 401 — and Watch's tail then printed nothing and
# exited 0. Watch's curl also lacked -N, so live messages sat in a buffer.
#
# Each case extracts the snippet from the doc and runs it in a fresh shell
# with a fake curl first on PATH that records its arguments (one per line).
set -u
. "$(dirname "$0")/lib/harness.sh"
WF="$SKILL_ROOT/Workflows"

block_after() { # doc heading-regex [nth block after it, default 1]
  awk -v pat="$2" -v n="${3:-1}" '
    !found && $0 ~ pat { found=1; next }
    found && !inb && /^```/ { inb=1; k++; next }
    found && inb && /^```/ { inb=0; if (k==n) exit; next }
    found && inb && k==n { print }' "$1"
}
SEND1=$(block_after "$WF/Send.md" '^## Step 1:')
SEND4=$(block_after "$WF/Send.md" '^\*\*Inline body' )
CHECK1=$(block_after "$WF/CheckInbox.md" '^## Step 1:')
CHECK3B=$(block_after "$WF/CheckInbox.md" '^## Step 3b:')
WATCH=$(block_after "$WF/Watch.md" '^## Foreground')
for v in SEND1 SEND4 CHECK1 CHECK3B WATCH; do
  eval "[ -n \"\$$v\" ]" || { echo "workflow-login: could not extract $v" >&2; exit 1; }
done

# fake_curl MODE: ok (print $FAKE_OUT), refuse (curl -f on a 401).
fake_curl() {
  mkdir -p "$ROOT/fakebin"
  cat > "$ROOT/fakebin/curl" <<SH
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$ROOT/curl.args"
case "$1" in
  refuse) echo "curl: (22) The requested URL returned error: 401" >&2; exit 22 ;;
  *) [ -f "$ROOT/fake.out" ] && cat "$ROOT/fake.out"; exit 0 ;;
esac
SH
  chmod +x "$ROOT/fakebin/curl"
}
run() { # shell code [VAR=val...] -> prints combined output, sets RC
  local sh="$1" code="$2"; shift 2
  OUT=$( cd "$ROOT" && env -u NTFY_USERNAME -u NTFY_PASSWORD -u CLAUDE_PROJECT_DIR \
      HOME="$ROOT" NTFY_HOME="$ROOT" NTFY_SKILL_DIR="$SKILL_ROOT" PATH="$ROOT/fakebin:$PATH" \
      "$@" "$sh" -c "$code" 2>&1 ); RC=$?
}
has_arg() { grep -qxF -- "$1" "$ROOT/curl.args" 2>/dev/null; }

SHELLS="bash"
command -v zsh >/dev/null 2>&1 && SHELLS="bash zsh"

for sh in $SHELLS; do
  for name in SEND CHECK WATCH; do
    case "$name" in
      SEND)  code="$SEND1
BODY=hi; RECIPIENT=ALL; SUBJECT=test
$SEND4" ;;
      CHECK) code="$CHECK1
$CHECK3B" ;;
      WATCH) code="$WATCH" ;;
    esac

    echo "L1 ($sh, $name): no login set"
    new_env; fake_curl ok
    run "$sh" "$code"
    assert_true "curl ran" test -f "$ROOT/curl.args"
    assert_false "no -u sent" has_arg -u
    assert_false "no empty login sent" has_arg ":"
    assert_true "-f set (a refusal is an error)" has_arg -f
    cleanup

    echo "L2 ($sh, $name): login set"
    new_env; fake_curl ok
    run "$sh" "$code" NTFY_USERNAME=alice NTFY_PASSWORD='p w$1'
    assert_true "-u sent" has_arg -u
    assert_true "login passed as one argument" has_arg 'alice:p w$1'
    cleanup

    echo "L3 ($sh, $name): token-only login (empty user) still sent"
    new_env; fake_curl ok
    run "$sh" "$code" NTFY_PASSWORD=tk_abc
    assert_true "login passed" has_arg ':tk_abc'
    cleanup
  done

  echo "L4 ($sh): Watch streams without buffering"
  new_env; fake_curl ok
  printf '%s\n' '{"event":"open","id":"o1"}' \
    '{"event":"message","id":"m1","title":"Someone→TestAgent: hi","message":"b"}' \
    '{"event":"message","id":"m2","title":"Someone→Other: no","message":"b"}' > "$ROOT/fake.out"
  run "$sh" "$WATCH"
  assert_true "curl -N set" has_arg -N
  case "$OUT" in *'"id":"m1"'*) pass "addressed message shown" ;; *) fail "addressed message shown (got: '$OUT')" ;; esac
  case "$OUT" in *'"id":"m2"'*) fail "other mail hidden" ;; *) pass "other mail hidden" ;; esac
  assert_eq "clean stream exits 0" 0 "$RC"
  cleanup

  echo "L4b ($sh): CheckInbox HTTP path filters the poll itself"
  new_env; fake_curl ok
  printf '%s\n' '{"event":"message","id":"m1","title":"Someone→TestAgent: hi","message":"b"}' \
    '{"event":"message","id":"m2","title":"Someone→Other: no","message":"b"}' > "$ROOT/fake.out"
  run "$sh" "$CHECK1
$CHECK3B"
  case "$OUT" in *'"id":"m1"'*) pass "addressed message shown" ;; *) fail "addressed message shown (got: '$OUT')" ;; esac
  case "$OUT" in *'"id":"m2"'*) fail "other mail hidden" ;; *) pass "other mail hidden" ;; esac
  cleanup

  echo "L5 ($sh): a refused Watch stream is visible"
  new_env; fake_curl refuse
  run "$sh" "$WATCH"
  case "$OUT" in *401*) pass "curl's error shown" ;; *) fail "curl's error shown (got: '$OUT')" ;; esac
  case "$OUT" in *"Watch stopped"*) pass "Watch says it stopped" ;; *) fail "Watch says it stopped (got: '$OUT')" ;; esac
  assert_false "refused stream exits non-zero" test "$RC" -eq 0
  cleanup
done

finish
