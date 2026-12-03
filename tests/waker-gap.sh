#!/usr/bin/env bash
# tests/waker-gap.sh — functional tests for the in-session waker's gap recovery
# and the wake behaviours it must not regress.
#
# WHY THIS EXISTS: daemons/ntfy-bus-waker.sh used to baseline to the inbox's EOF
# on every arm and keep no state between arms, so every message that landed in
# the gap between a reaper-killed waker and its re-arm was dropped from the wake
# path. The fix backs arms with an id-keyed seen-ledger. These tests reproduce
# the original drop and pin every behaviour the fix must preserve.
#
# HOW IT WORKS: each case builds a throwaway $NTFY_HOME with its own config and a
# fake inbox JSONL, arms the real waker against it, and asserts on whether a
# `WAKE:` line was emitted. No live bus, no network — the inbox is written by
# hand the way the poller would have appended it.
#
# Hermetic: the waker under test is THIS repo's copy ($SKILL_ROOT via the
# harness), and it resolves its libs self-relatively — no installed skill, no
# configured bus, no credentials. NTFY_HOME redirects the config and inbox, so
# the scratch env never touches your real inbox.
#
# USAGE:  bash tests/waker-gap.sh          # exit 0 = all pass
set -u
. "$(dirname "$0")/lib/harness.sh"

WAKER="$SKILL_ROOT/daemons/ntfy-bus-waker.sh"
export NTFY_WAKER_INTERVAL=1

# Arm the waker, capture output to $1, let it run $2 seconds, then reap it (the
# reaper's SIGTERM, which — as on macOS — leaves no termination trace).
arm() {
  "$WAKER" TestAgent > "$1" 2>&1 & local p=$!
  sleep "$2"; kill -TERM "$p" 2>/dev/null; wait "$p" 2>/dev/null
}
woke() { grep -q '^WAKE:' "$1"; }
expect() { # $1=desc $2=wake|nowake $3=outfile
  if [ "$2" = wake ]; then
    if woke "$3"; then pass "$1"
    else fail "$1 (expected a wake, got none)"; fi
  else
    if woke "$3"; then fail "$1 (expected no wake, but woke: $(grep '^WAKE:' "$3"))"
    else pass "$1"; fi
  fi
}

echo "T1: first arm does not wake on pre-existing backlog"
new_env; emit id1 "Dana->ALL: old backlog message"
arm "$ROOT/o" 2; expect "first arm suppresses backlog" nowake "$ROOT/o"; cleanup

echo "T2: message in the kill->re-arm gap IS recovered"
new_env; emit id1 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit id2 "Dana->TestAgent: gap decision"
arm "$ROOT/o2" 3; expect "re-arm recovers gap message" wake "$ROOT/o2"; cleanup

echo "T3: no double wake — re-arm after a genuine wake does not re-fire it"
new_env; emit id1 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit id2 "Dana->TestAgent: the one real message"
arm "$ROOT/o2" 3          # wakes on id2
arm "$ROOT/o3" 2          # id2 already seen -> silent
expect "second re-arm does not re-wake" nowake "$ROOT/o3"; cleanup

echo "T4: in-arm wake — a message arriving while armed still wakes"
new_env
"$WAKER" TestAgent > "$ROOT/o" 2>&1 & P=$!
sleep 2; emit id9 "Dana->TestAgent: live message while armed"; sleep 2
kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
expect "in-arm live message wakes" wake "$ROOT/o"; cleanup

echo "T5: self-sent message does not wake (gap scan)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit id1 "TestAgent->ALL: my own message"
arm "$ROOT/o2" 3; expect "self-sent suppressed" nowake "$ROOT/o2"; cleanup

echo "T6: message addressed to someone else does not wake"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit id1 "Dana->SomeoneElse: not for me"
arm "$ROOT/o2" 3; expect "non-addressed suppressed" nowake "$ROOT/o2"; cleanup

echo "T7: automation-noise sender does not wake"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit id1 "cron->TestAgent: nightly job report"
arm "$ROOT/o2" 3; expect "noise sender suppressed" nowake "$ROOT/o2"; cleanup

echo "T8: gap WINDOW bound — addressed mail older than the scan window does not wake"
# NOTE: this pins the GAP_WINDOW bound, NOT the cap-trim path (the ledger holds
# only 40 ids here, far under the cap, so no trim runs). The trim path is T9.
new_env; export NTFY_WAKER_GAP_LINES=50
for i in $(seq 1 40); do emit "old-$i" "Dana->TestAgent: old $i"; done
arm "$ROOT/o1" 2                                   # all 40 marked seen (window=50)
for i in $(seq 1 200); do emit "flood-$i" "Dana->SomeoneElse: noise $i"; done
arm "$ROOT/o2" 3                                   # old ids now outside last-50 window
expect "no wake on ancient mail beyond gap window" nowake "$ROOT/o2"
unset NTFY_WAKER_GAP_LINES; cleanup

echo "T9: cap-trim path actually runs and keeps the ledger bounded (invariant held)"
# Force a real trim with tiny cap/keep, keeping SEEN_KEEP(4) > GAP_WINDOW(3) so
# the invariant holds. Drive >CAP marks via successive in-arm wakes (one id each).
# Total marks = 1 seed + 8 wakes = 9; without a trim the ledger would hold all 9.
# bus_cap_trim trims to KEEP whenever the file EXCEEDS CAP, so the steady-state
# ceiling is CAP (6), not KEEP — the file grows back toward CAP between trims.
# So the proof the trim path ran is: ledger <= CAP (6) < 9 total marks. Then
# assert no false wake results.
new_env
export NTFY_WAKER_SEEN_CAP=6 NTFY_WAKER_SEEN_KEEP=4 NTFY_WAKER_GAP_LINES=3
LEDGER="$ROOT/.claude/ntfy-inbox.testagent.wake-seen"
emit seed "Dana->ALL: backlog"
arm "$ROOT/w0" 2                                   # first arm: creates ledger
for i in $(seq 1 8); do                            # 8 genuine wakes -> 8 marks, crosses cap 6
  emit "wake-$i" "Dana->TestAgent: real $i"
  arm "$ROOT/w$i" 2
done
lines=$(wc -l < "$LEDGER" | tr -d ' ')
if [ "$lines" -le 6 ] && [ "$lines" -lt 9 ]; then
  pass "trim ran and bounded the ledger at <=CAP ($lines lines, 9 marks issued)"
else
  fail "ledger not bounded by CAP (found $lines lines; expected <=6 and <9)"
fi
arm "$ROOT/wf" 2                                    # nothing new -> must not false-wake
expect "no false wake after a real trim" nowake "$ROOT/wf"
unset NTFY_WAKER_SEEN_CAP NTFY_WAKER_SEEN_KEEP NTFY_WAKER_GAP_LINES; cleanup

# --- drain, don't single-step (issues #44, #49) ---
# One arm used to retire exactly ONE addressed-unseen message. Against stale
# backlog that cost one agent turn per message (#44); against a live sender,
# arrivals outpaced arms and the remainder stayed queued and silent (#49).
# These pin the fix: one arm retires EVERYTHING addressed and unseen, wakes
# once, and says how many.
LEDGER_REL=".claude/ntfy-inbox.testagent.wake-seen"
summary() { grep -m1 '^WAKE:' "$1"; }
in_ledger() { grep -qxF "$1" "$ROOT/$LEDGER_REL"; }

echo "T10: re-arm drains the WHOLE backlog in one wake (#44/#49)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2                                   # first arm: creates ledger
emit g1 "Dana->TestAgent: gap one"
emit g2 "Dana->SomeoneElse: not mine"
emit g3 "Dana->ALL: gap two"
emit g4 "Dana->TestAgent: gap three"
arm "$ROOT/o2" 3
assert_eq "one summary line counts all three" \
  "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_eq "exactly one WAKE line per arm" "1" "$(grep -c '^WAKE:' "$ROOT/o2")"
assert_contains "title 1 listed" "$ROOT/o2" 'Dana->TestAgent: gap one'
assert_contains "title 2 listed" "$ROOT/o2" 'Dana->ALL: gap two'
assert_contains "title 3 listed" "$ROOT/o2" 'Dana->TestAgent: gap three'
assert_false "non-addressed message not listed" grep -q 'not mine' "$ROOT/o2"
assert_true "g1 in ledger" in_ledger g1
assert_true "g3 in ledger" in_ledger g3
assert_true "g4 in ledger" in_ledger g4
arm "$ROOT/o3" 2
expect "next arm is silent — nothing left queued" nowake "$ROOT/o3"
assert_contains "next arm stays armed (reached the live loop)" "$ROOT/o3" 'arm=rearm'
cleanup

echo "T11: a single message still reports a count (singular)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit g1 "Dana->TestAgent: the only one"
arm "$ROOT/o2" 3
assert_eq "singular summary" "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "its title is listed" "$ROOT/o2" 'Dana->TestAgent: the only one'
cleanup

echo "T12: in-arm burst — everything that landed in one interval wakes ONCE, as new"
new_env
"$WAKER" TestAgent > "$ROOT/o" 2>&1 & P=$!
sleep 2
# One write, so both lines land inside the same poll interval deterministically.
INBOX_REAL="$INBOX"; INBOX="$ROOT/burst"; : > "$INBOX"
emit b1 "Dana->TestAgent: burst one"; emit b2 "Dana->ALL: burst two"
INBOX="$INBOX_REAL"; cat "$ROOT/burst" >> "$INBOX"
sleep 3; kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
assert_eq "burst summary" "WAKE: 2 messages (0 backlog, 2 new)" "$(summary "$ROOT/o")"
assert_contains "burst title 1" "$ROOT/o" 'Dana->TestAgent: burst one'
assert_contains "burst title 2" "$ROOT/o" 'Dana->ALL: burst two'
assert_true "b1 in ledger" in_ledger b1
assert_true "b2 in ledger" in_ledger b2
cleanup

echo "T13: a long backlog lists only the newest titles, but retires all of it"
new_env; export NTFY_WAKER_LIST_MAX=2
emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
for i in 1 2 3 4 5; do emit "m$i" "Dana->TestAgent: msg $i"; done
arm "$ROOT/o2" 3
assert_eq "summary counts all five" "WAKE: 5 messages (5 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "newest listed" "$ROOT/o2" 'Dana->TestAgent: msg 5'
assert_contains "second newest listed" "$ROOT/o2" 'Dana->TestAgent: msg 4'
assert_false "older ones not listed" grep -q 'msg [123]$' "$ROOT/o2"
assert_contains "says how many were left off" "$ROOT/o2" '3 older not listed \(oldest: [0-9]{4}-[0-9]{2}-[0-9]{2}\)'
assert_contains "overflow line names the inbox file" "$ROOT/o2" "within the last [0-9]+ lines of $INBOX"
for i in 1 2 3 4 5; do assert_true "m$i in ledger" in_ledger "m$i"; done
arm "$ROOT/o3" 2
expect "unlisted messages do not re-wake" nowake "$ROOT/o3"
unset NTFY_WAKER_LIST_MAX; cleanup

echo "T14: a message captured twice (same id) counts once"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit dup "Dana->TestAgent: delivered twice"
emit dup "Dana->TestAgent: delivered twice"
arm "$ROOT/o2" 3
assert_eq "duplicate id counted once" "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
cleanup

echo "T15: backlog lines carry the message date, so stale mail is recognisable"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"old1","time":1756155600,"title":"Dana->TestAgent: from last year","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o2" 3
assert_contains "date shown beside the title" "$ROOT/o2" '\[2025-08-25\] Dana->TestAgent: from last year'
assert_contains "backlog wakes carry the may-be-handled hint" "$ROOT/o2" 'backlog = found waiting at arm time'
cleanup

echo "T16: a message with an unconvertible .time is still delivered (review of PR #50)"
# todate raises on 1e18; with stderr discarded the message used to vanish from
# the scan — never woken on, never marked. The silent class #49 is about.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit t1 "Dana->TestAgent: before"
printf '{"event":"message","id":"t2","time":1e18,"title":"Dana->TestAgent: HUGE TIME","message":"b"}\n' >> "$INBOX"
printf '{"event":"message","id":"t3","title":"Dana->TestAgent: no time at all","message":"b"}\n' >> "$INBOX"
emit t4 "Dana->TestAgent: after"
arm "$ROOT/o2" 3
assert_eq "all four counted" "WAKE: 4 messages (4 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "bad-time message listed as undated" "$ROOT/o2" '\[undated\] Dana->TestAgent: HUGE TIME'
assert_contains "missing-time message listed as undated" "$ROOT/o2" '\[undated\] Dana->TestAgent: no time at all'
assert_true "t2 in ledger" in_ledger t2
cleanup

echo "T17: a bad NTFY_WAKER_LIST_MAX never hides every title (review of PR #50)"
for bad in 0 abc -2 2.5; do
  new_env; export NTFY_WAKER_LIST_MAX="$bad"
  emit id0 "Dana->ALL: backlog"
  arm "$ROOT/o1" 2
  for i in 1 2 3; do emit "m$i" "Dana->TestAgent: msg $i"; done
  arm "$ROOT/o2" 3
  assert_eq "LIST_MAX='$bad': count right" "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o2")"
  assert_eq "LIST_MAX='$bad': all three titles shown" "3" "$(grep -c 'Dana->TestAgent: msg [123]$' "$ROOT/o2")"
  assert_false "LIST_MAX='$bad': no shell error leaks into the wake" grep -Eq 'integer expected|illegal|invalid' "$ROOT/o2"
  unset NTFY_WAKER_LIST_MAX; cleanup
done

echo "T18: odd titles and ids keep their fields (review of PR #50)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"n1","time":1756155600,"title":"Dana->TestAgent: line one\\nline two","message":"b"}\n' >> "$INBOX"
printf '{"event":"message","id":"n2","time":1756155600,"title":"Dana->TestAgent: has\\ta tab","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o2" 3
assert_eq "a two-line title is ONE message" "WAKE: 2 messages (2 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "newline folded to a space" "$ROOT/o2" '\[2025-08-25\] Dana->TestAgent: line one line two'
assert_false "no junk id from a title fragment in the ledger" in_ledger "line two"
assert_true "n2 in ledger" in_ledger n2
cleanup

# --- a bad line or an odd id must not cost mail (issue #52) ---
# match_scan fed the whole window to one jq. jq stops at the first line it
# cannot parse, so one corrupt line hid every message after it — silently,
# stderr being discarded — until it scrolled out of the scan window.
CORRUPT='{"event":"message","id":"bad1","tit'

echo "T19: a corrupt line does not hide the messages after it (re-arm scan, #52)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit c1 "Dana->TestAgent: before the bad line"
printf '%s\n' "$CORRUPT" >> "$INBOX"
emit c2 "Dana->TestAgent: after the bad line"
emit c3 "Dana->ALL: also after"
arm "$ROOT/o2" 3
assert_eq "all three real messages counted" \
  "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "message after the bad line listed" "$ROOT/o2" 'Dana->TestAgent: after the bad line'
assert_true "c2 in ledger" in_ledger c2
assert_true "c3 in ledger" in_ledger c3
arm "$ROOT/o3" 2
expect "nothing re-wakes with the bad line still in the window" nowake "$ROOT/o3"
cleanup

echo "T20: a corrupt line arriving while armed does not hide its neighbours (#52)"
new_env
"$WAKER" TestAgent > "$ROOT/o" 2>&1 & P=$!
sleep 2
INBOX_REAL="$INBOX"; INBOX="$ROOT/burst"; : > "$INBOX"
printf '%s\n' "$CORRUPT" >> "$INBOX"
emit l1 "Dana->TestAgent: live, after a bad line"
INBOX="$INBOX_REAL"; cat "$ROOT/burst" >> "$INBOX"
sleep 3; kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
assert_eq "live message behind a bad line wakes" \
  "WAKE: 1 message (0 backlog, 1 new)" "$(summary "$ROOT/o")"
cleanup

echo "T21: first arm suppresses the backlog on BOTH sides of a corrupt line (#52)"
# Otherwise the fix would turn old, already-handled history into a wake.
new_env; emit h1 "Dana->TestAgent: history one"
printf '%s\n' "$CORRUPT" >> "$INBOX"
emit h2 "Dana->TestAgent: history two"
arm "$ROOT/o1" 2
expect "first arm stays silent" nowake "$ROOT/o1"
assert_true "history before the bad line marked" in_ledger h1
assert_true "history after the bad line marked" in_ledger h2
arm "$ROOT/o2" 2
expect "re-arm does not wake on that history" nowake "$ROOT/o2"
cleanup

echo "T22: lines that are JSON but not a message object are skipped, not fatal (#52)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '%s\n' '42' '"just a string"' '[1,2]' 'null' '' '   ' 'not json at all' '{"event":"message"' >> "$INBOX"
emit j1 "Dana->TestAgent: after the junk"
arm "$ROOT/o2" 3
assert_eq "the one real message is delivered" \
  "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
cleanup

echo "T23: an id starting with '-' is remembered as seen (#52)"
# bus_seen handed the id to grep with no '--', so grep read it as options,
# never matched, and the message re-woke on every arm.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
# Order matters. '--help' first: unfixed, grep prints its usage into the wake.
# Then '-e': unfixed, grep takes the ledger path as its pattern and reads
# stdin, which here is the rest of the scan — '-c4' behind it vanishes.
emit "--help" "Dana->TestAgent: double dash id"
emit "-e" "Dana->TestAgent: dash e id"
emit "-c4" "Dana->TestAgent: dash id"
arm "$ROOT/o2" 3
assert_eq "all three delivered once" "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o2")"
arm "$ROOT/o3" 2
expect "dash ids do not re-wake" nowake "$ROOT/o3"
assert_false "no grep usage error leaks into the output" grep -Eqi 'usage|invalid option|unrecognized' "$ROOT/o2" "$ROOT/o3"
cleanup

echo "T24: messages with no id are each delivered once (#52)"
# A missing .id used to be recorded as the literal 'null': the first id-less
# message woke, and every later one was suppressed as already seen.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","time":1756155600,"title":"Dana->TestAgent: no id, first","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o2" 3
assert_eq "first id-less message delivered" "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
printf '{"event":"message","time":1756155601,"title":"Dana->TestAgent: no id, second","message":"b"}\n' >> "$INBOX"
printf '{"event":"message","id":"","time":1756155602,"title":"Dana->TestAgent: empty id","message":"b"}\n' >> "$INBOX"
printf '{"event":"message","id":null,"time":1756155603,"title":"Dana->TestAgent: null id","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o3" 3
assert_eq "later id-less messages are not swallowed" \
  "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o3")"
assert_contains "second id-less listed" "$ROOT/o3" 'Dana->TestAgent: no id, second'
assert_contains "empty-id listed" "$ROOT/o3" 'Dana->TestAgent: empty id'
assert_contains "null-id listed" "$ROOT/o3" 'Dana->TestAgent: null id'
assert_false "the literal 'null' is not used as an id" in_ledger null
arm "$ROOT/o4" 2
expect "id-less messages do not re-wake" nowake "$ROOT/o4"
cleanup

echo "T25: two messages glued on one line are both delivered (review of PR #58)"
# A write with no trailing newline followed by an append leaves "{...}{...}".
# The raw-stream parse read both; a plain per-line fromjson reads neither.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"g1","time":1756155600,"title":"Dana->TestAgent: no newline","message":"b"}' >> "$INBOX"
printf '{"event":"message","id":"g2","time":1756155601,"title":"Dana->TestAgent: glued on","message":"b"}\n' >> "$INBOX"
emit g3 "Dana->TestAgent: after the glued line"
arm "$ROOT/o2" 3
assert_eq "all three counted" "WAKE: 3 messages (3 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "first glued message listed" "$ROOT/o2" 'Dana->TestAgent: no newline'
assert_contains "second glued message listed" "$ROOT/o2" 'Dana->TestAgent: glued on'
assert_true "g1 in ledger" in_ledger g1
assert_true "g2 in ledger" in_ledger g2
cleanup

echo "T26: a message left without a newline, then glued, is delivered once (review of PR #58)"
new_env
"$WAKER" TestAgent > "$ROOT/o" 2>&1 & P=$!
sleep 2
printf '{"event":"message","id":"q1","time":1756155600,"title":"Dana->TestAgent: no newline yet","message":"b"}' >> "$INBOX"
sleep 2
printf '{"event":"message","id":"q2","time":1756155601,"title":"Dana->TestAgent: glued live","message":"b"}\n' >> "$INBOX"
sleep 3; kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
assert_eq "both glued messages wake, once" "WAKE: 2 messages (0 backlog, 2 new)" "$(summary "$ROOT/o")"
arm "$ROOT/o2" 2
expect "neither re-wakes" nowake "$ROOT/o2"
cleanup

# --- an unreadable line leaves a trace, once (issue #59) ---
# Since #52 a line jq cannot parse costs only itself — but it cost itself in
# silence, and it may BE a message (a torn write, a lone surrogate escape).
unreadable_notice() { grep -q 'UNREADABLE:' "$1"; }

echo "T27: an unreadable line found at re-arm wakes, with its start shown, and only once (#59)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '%s\n' "$CORRUPT" >> "$INBOX"
arm "$ROOT/o2" 3
expect "the unreadable line alone wakes" wake "$ROOT/o2"
assert_eq "no message counted" "WAKE: 0 messages (0 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "the notice names the count and the inbox" "$ROOT/o2" "UNREADABLE: 1 line in .*ntfy-inbox.testagent.jsonl"
assert_contains "the start of the line is shown" "$ROOT/o2" '\{"event":"message","id":"bad1","tit'
arm "$ROOT/o3" 2
expect "the same line does not wake again" nowake "$ROOT/o3"
cleanup

echo "T28: an unreadable line arriving while armed wakes (#59)"
new_env
"$WAKER" TestAgent > "$ROOT/o" 2>&1 & P=$!
sleep 2; printf '%s\n' "$CORRUPT" >> "$INBOX"; sleep 3
kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
expect "live unreadable line wakes" wake "$ROOT/o"
assert_true "with the notice" unreadable_notice "$ROOT/o"
arm "$ROOT/o2" 2
expect "the re-arm after it stays quiet" nowake "$ROOT/o2"
cleanup

echo "T29: first arm takes unreadable history quietly, like any backlog (#59)"
new_env; emit h1 "Dana->TestAgent: history"
printf '%s\n' "$CORRUPT" >> "$INBOX"
arm "$ROOT/o1" 2
expect "first arm silent" nowake "$ROOT/o1"
assert_false "no notice on first arm" unreadable_notice "$ROOT/o1"
arm "$ROOT/o2" 2
expect "re-arm silent too" nowake "$ROOT/o2"
cleanup

echo "T30: messages and an unreadable line in one wake (#59)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit m1 "Dana->TestAgent: real one"
printf '%s\n' "$CORRUPT" >> "$INBOX"
emit m2 "Dana->ALL: real two"
arm "$ROOT/o2" 3
assert_eq "message count is unchanged by the bad line" "WAKE: 2 messages (2 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "the notice is there too" "$ROOT/o2" 'UNREADABLE: 1 line in'
assert_eq "still exactly one WAKE line" "1" "$(grep -c '^WAKE:' "$ROOT/o2")"
cleanup

echo "T31: a lone surrogate escape (jq rejects it) is reported (#59)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '%s\n' '{"event":"message","id":"s1","time":1756155600,"title":"Dana->TestAgent: emoji cut \ud83d","message":"b"}' >> "$INBOX"
arm "$ROOT/o2" 3
assert_true "reported as unreadable" unreadable_notice "$ROOT/o2"
cleanup

echo "T32: a last line still being written is not reported until it is complete (#59)"
# No final newline = a write may be in flight. Reporting it would mark a
# half-seen line and call a healthy message unreadable.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"p1","time":1756155600,"tit' >> "$INBOX"
arm "$ROOT/o2" 2
expect "no wake on the line in flight" nowake "$ROOT/o2"
printf 'le":"Dana->TestAgent: finished now","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o3" 3
assert_eq "the finished line is a message" "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o3")"
assert_false "and not reported as unreadable" unreadable_notice "$ROOT/o3"
cleanup

echo "T34: zero bytes before a message do not hide it, on every bash (review of PR #65)"
# A crash can leave a run of NULs. bash 3.2's `read` stops at a NUL, so the
# line came through empty and vanished with no notice; bash 5 drops the NULs.
# Run under each bash we can find; macOS /bin/bash is 3.2.
for B in bash /bin/bash; do
  command -v "$B" >/dev/null 2>&1 || continue
  new_env; emit id0 "Dana->ALL: backlog"
  "$B" "$WAKER" TestAgent > "$ROOT/o1" 2>&1 & P=$!; sleep 2; kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
  printf '\0\0\0\0{"event":"message","id":"z1","time":1756155600,"title":"Dana->TestAgent: after zeros","message":"b"}\n' >> "$INBOX"
  "$B" "$WAKER" TestAgent > "$ROOT/o2" 2>&1 & P=$!; sleep 3; kill -TERM "$P" 2>/dev/null; wait "$P" 2>/dev/null
  assert_eq "message behind NULs delivered ($B, $("$B" -c 'echo $BASH_VERSION'))" \
    "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
  cleanup
done

echo "T33: valid JSON that is not a message is skipped, not reported (#59)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '%s\n' '42' 'null' '[1,2]' '"a string"' '' '   ' >> "$INBOX"
arm "$ROOT/o2" 2
expect "no wake" nowake "$ROOT/o2"
cleanup

echo "T35: a torn half glued after a good message: the message wakes AND the torn half is reported, once (#67)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"g67","time":1756155600,"title":"Dana->TestAgent: whole one","message":"b"}{"event":"message","id":"t67","title":"Dana->TestAgent: Ali\n' >> "$INBOX"
arm "$ROOT/o2" 3
assert_eq "the good half is delivered" "WAKE: 1 message (1 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "the good title is listed" "$ROOT/o2" 'Dana->TestAgent: whole one'
assert_contains "the torn half is reported" "$ROOT/o2" 'UNREADABLE: 1 line in'
assert_contains "the notice shows the torn half, not the good one" "$ROOT/o2" '^    \{"event":"message","id":"t67"'
arm "$ROOT/o3" 2
expect "neither half wakes again" nowake "$ROOT/o3"
cleanup

echo "T36: a line torn mid-emoji is reported and does not hide the messages after it (review of #67/#68)"
# The raw bytes are an unfinished 4-byte character. macOS tr in a UTF-8 locale
# quit there, so the scan saw nothing after it, on every later arm too.
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
emit n1 "Dana->TestAgent: before"
printf '{"event":"message","id":"n2","time":1756155600,"title":"Dana->TestAgent: look \360\237\n' >> "$INBOX"
emit n3 "Dana->TestAgent: after"
LC_ALL=en_US.UTF-8 arm "$ROOT/o2" 3
assert_eq "both whole messages wake" "WAKE: 2 messages (2 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "the torn line is reported" "$ROOT/o2" 'UNREADABLE: 1 line in'
cleanup

echo "T37: two whole messages glued on one line, the first with }{ in its body: both wake, nothing reported (#72)"
new_env; emit id0 "Dana->ALL: backlog"
arm "$ROOT/o1" 2
printf '{"event":"message","id":"s1","time":1756155600,"title":"Dana->TestAgent: template","message":"use {{a}}{{b}}"}{"event":"message","id":"s2","time":1756155601,"title":"Dana->TestAgent: second","message":"b"}\n' >> "$INBOX"
arm "$ROOT/o2" 3
assert_eq "both messages wake" "WAKE: 2 messages (2 backlog, 0 new)" "$(summary "$ROOT/o2")"
assert_contains "the first one is listed" "$ROOT/o2" 'Dana->TestAgent: template'
assert_false "a healthy line is not called unreadable" unreadable_notice "$ROOT/o2"
arm "$ROOT/o3" 2
expect "neither wakes again" nowake "$ROOT/o3"
cleanup

finish
