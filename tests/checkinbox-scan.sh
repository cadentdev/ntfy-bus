#!/usr/bin/env bash
# tests/checkinbox-scan.sh — CheckInbox's JSONL read survives a corrupt line
# (issue #52).
#
# Step 3a fed the inbox tail to one jq. jq stops at the first line it cannot
# parse, so one corrupt line hid every later message from the agent reading
# its inbox by hand — the fallback the waker doctrine points to. The snippet
# is extracted from the doc itself and run in a fresh shell, as an agent would.
set -u
. "$(dirname "$0")/lib/harness.sh"
WF="$SKILL_ROOT/Workflows"

# Print the first fenced code block after the heading matching $2 in doc $1.
block_after() {
  awk -v pat="$2" '
    !found && $0 ~ pat { found=1; next }
    found && !inb && /^```/ { inb=1; next }
    found && inb && /^```/ { exit }
    found && inb { print }' "$1"
}
STEP1=$(block_after "$WF/CheckInbox.md" '^## Step 1:')
STEP3A=$(block_after "$WF/CheckInbox.md" '^## Step 3a:')
[ -n "$STEP1" ] && [ -n "$STEP3A" ] \
  || { echo "checkinbox-scan: could not extract a snippet from $WF/CheckInbox.md" >&2; exit 1; }

run_in() { # shell -> the snippet's stdout (the matched messages)
  ( cd "$ROOT" && env -u NTFY_SKILL_DIR -u CLAUDE_PROJECT_DIR HOME="$ROOT" NTFY_HOME="$ROOT" \
      "$1" -c "$STEP1
$STEP3A" 2>/dev/null )
}

COUNT=$(block_after "$WF/CheckInbox.md" '^### Unreadable lines')
[ -n "$COUNT" ] || fail "no '### Unreadable lines' snippet in CheckInbox.md (#59)"
count_in() { # shell -> the count snippet's stdout
  ( cd "$ROOT" && env -u NTFY_SKILL_DIR -u CLAUDE_PROJECT_DIR HOME="$ROOT" NTFY_HOME="$ROOT" \
      "$1" -c "$STEP1
$COUNT" 2>/dev/null )
}

SHELLS="bash"
command -v zsh >/dev/null 2>&1 && SHELLS="bash zsh"

for sh in $SHELLS; do
  echo "C1 ($sh): a clean inbox lists the addressed messages"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  emit a1 "Dana->TestAgent: one"
  emit a2 "Dana->SomeoneElse: not mine"
  emit a3 "Dana->ALL: two"
  out=$(run_in "$sh")
  assert_eq "two addressed messages" "2" "$(printf '%s\n' "$out" | grep -c '"id"')"
  cleanup

  echo "C2 ($sh): a corrupt line does not hide the messages after it"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  emit b1 "Dana->TestAgent: before"
  printf '%s\n' '{"event":"message","id":"bad1","tit' '42' 'not json' '' >> "$INBOX"
  emit b2 "Dana->TestAgent: after"
  emit b3 "Dana->ALL: also after"
  out=$(run_in "$sh")
  assert_eq "all three real messages" "3" "$(printf '%s\n' "$out" | grep -c '"id"')"
  assert_true "the message after the bad line is there" \
    sh -c 'printf "%s\n" "$1" | grep -q "\"id\":\"b2\""' _ "$out"
  assert_true "output is still one compact JSON object per line" \
    sh -c 'printf "%s\n" "$1" | jq -e -s "length == 3 and all(.[]; type == \"object\")" >/dev/null' _ "$out"
  cleanup

  echo "C3 ($sh): two messages glued on one line are both listed"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  printf '{"event":"message","id":"g1","time":1,"title":"Dana->TestAgent: no newline","message":"b"}' >> "$INBOX"
  printf '{"event":"message","id":"g2","time":2,"title":"Dana->ALL: glued on","message":"b"}\n' >> "$INBOX"
  out=$(run_in "$sh")
  assert_eq "both glued messages" "2" "$(printf '%s\n' "$out" | grep -c '"id"')"
  cleanup

  echo "C4 ($sh): the unreadable-line count reports torn lines, not junk JSON (#59)"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  emit u1 "Dana->TestAgent: fine"
  printf '%s\n' '{"event":"message","id":"bad1","tit' 'not json' '42' '' >> "$INBOX"
  emit u2 "Dana->ALL: fine too"
  assert_eq "two unreadable lines" "2" "$(count_in "$sh")"
  cleanup

  echo "C5 ($sh): a last line still being written is not counted (#68)"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  emit w1 "Dana->TestAgent: fine"
  printf '{"event":"message","id":"w2","time":1,"tit' >> "$INBOX"
  assert_eq "the line in flight is not unreadable yet" "0" "$(count_in "$sh")"
  printf '\n' >> "$INBOX"
  assert_eq "once it ends torn, it is counted" "1" "$(count_in "$sh")"
  cleanup

  echo "C6 ($sh): a torn half glued after a good message is counted, and the good one is listed (#67)"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  printf '{"event":"message","id":"k1","time":1,"title":"Dana->TestAgent: whole","message":"b"}{"event":"message","id":"k2","title":"Dana->TestAgent: Ali\n' >> "$INBOX"
  assert_eq "one unreadable line" "1" "$(count_in "$sh")"
  assert_eq "the good half is listed" "1" "$(run_in "$sh" | grep -c '"id":"k1"')"
  cleanup

  echo "C7 ($sh): a line torn mid-emoji is counted, and so is a torn line after it (review of #67/#68)"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  emit e1 "Dana->TestAgent: fine"
  printf '{"event":"message","id":"e2","time":1,"title":"Dana->TestAgent: look \360\237\n' >> "$INBOX"
  printf '%s\n' '{"event":"message","id":"e3","tit' >> "$INBOX"
  assert_eq "both torn lines counted" "2" "$(LC_ALL=en_US.UTF-8 count_in "$sh")"
  cleanup

  echo "C8 ($sh): two glued messages, the first with }{ in its body: both listed, none counted (#72)"
  new_env; mkdir -p "$ROOT/.claude/skills"; ln -s "$SKILL_ROOT" "$ROOT/.claude/skills/ntfy-bus"
  printf '{"event":"message","id":"s1","time":1,"title":"Dana->TestAgent: template","message":"use {{a}}{{b}}"}{"event":"message","id":"s2","time":2,"title":"Dana->ALL: second","message":"b"}\n' >> "$INBOX"
  assert_eq "both glued messages listed" "2" "$(run_in "$sh" | grep -c '"id"')"
  assert_eq "no unreadable line" "0" "$(count_in "$sh")"
  cleanup
done



finish
