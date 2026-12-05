#!/usr/bin/env bash
# tests/routing.sh — regression tests for lib/routing.sh.
#
# The matcher is the nervous system: every consumer (CheckInbox, Watch, both
# wakers) sources these jq defs. Each case runs a title through addressed_to /
# msg_sender exactly the way consumers do.
set -u
. "$(dirname "$0")/lib/harness.sh"
. "$SKILL_ROOT/lib/routing.sh"

# routes TITLE FILTERS -> exit 0 if addressed_to matches
routes() {
  printf '{"title":"%s"}\n' "$1" \
    | jq -e "$BUS_ROUTING_DEFS"' addressed_to("'"$2"'")' >/dev/null
}
sender_of() {
  printf '{"title":"%s"}\n' "$1" | jq -r "$BUS_ROUTING_DEFS"' msg_sender'
}

echo "R1: canonical pointer routes"
assert_true  "A→B: hits filter B"                routes "Alice→Bob: hello" "Bob|ALL"
assert_false "A→B: misses filter C"              routes "Alice→Bob: hello" "Carol|ALL"

echo "R2: every tolerated pointer variant routes"
assert_true  "emoji arrow ➡️"                    routes "Alice➡️Bob: hi" "Bob|ALL"
assert_true  "bare arrow ➡"                      routes "Alice➡Bob: hi" "Bob|ALL"
assert_true  "pointing finger 👉"                routes "Alice👉Bob: hi" "Bob|ALL"
assert_true  "ASCII ->"                          routes "Alice->Bob: hi" "Bob|ALL"

echo "R3: broadcast + group titles"
assert_true  "ALL broadcast"                     routes "Alice→ALL: scope change" "Bob|ALL"
assert_true  "group 'X & Y' matches Y"           routes "Alice→Bob & Carol: sync" "Carol|ALL"
assert_true  "group 'X, Y' matches Y"            routes "Alice→Bob, Carol: sync" "Carol|ALL"
assert_true  "group 'X & Y' matches X"           routes "Alice→Bob & Carol: sync" "Bob|ALL"

echo "R4: token boundary — substrings must not route"
assert_false "BOBBY does not hit filter BOB"     routes "Alice→BOBBY: hi" "BOB|ALL"
assert_false "recipient BOB not hit by BO"       routes "Alice→BOB: hi" "BO"

echo "R5: header scoping — pointer in the SUBJECT must not route"
assert_false "-> in subject only"                routes "status: a->Bob deploy" "Bob"
assert_false "no pointer at all"                 routes "Bob: just a mention" "Bob"

echo "R6: msg_sender extraction"
assert_eq "sender lowercased"        "alice" "$(sender_of 'Alice→Bob: hi')"
assert_eq "sender trimmed"           "alice" "$(sender_of ' Alice ➡️Bob: hi')"
assert_eq "ASCII pointer sender"     "alice" "$(sender_of 'Alice->Bob: hi')"

echo "R7: ' to ' pointer variant routes"
assert_true  "'Alice to Bob:' routes"            routes "Alice to Bob: hi" "Bob|ALL"
assert_true  "'Alice to ALL:' broadcasts"        routes "Alice to ALL: scope change" "Bob|ALL"
assert_true  "'Alice To Bob:' routes (case)"     routes "Alice To Bob: hi" "Bob|ALL"
assert_true  "'Alice TO Bob:' routes (case)"     routes "Alice TO Bob: hi" "Bob|ALL"
assert_true  "group 'Dana to Bob & Carol:' hits Carol" routes "Dana to Bob & Carol: sync" "Carol|ALL"
assert_true  "group 'Dana to Bob & Carol:' hits Bob" routes "Dana to Bob & Carol: sync" "Bob|ALL"
assert_eq    "' to ' sender extracted"           "alice" "$(sender_of 'Alice to Bob: hi')"

echo "R8: ' to ' space delimiters are load-bearing"
assert_false "'Aliceto Bob:' does not route"     routes "Aliceto Bob: hi" "Bob|ALL"
assert_false "'Alice toBob:' does not route"     routes "Alice toBob: hi" "Bob|ALL"
assert_true  "sender Toby unaffected by ' to '"  routes "Toby→Alice: hi" "Alice|ALL"
assert_eq    "msg_sender of Toby stays toby"     "toby" "$(sender_of 'Toby→Alice: hi')"

echo "R9: ' to ' header scoping — subject-only ' to ' must not route"
assert_false "' to ' in subject only"            routes "Dana: how to deploy" "deploy"

echo "R10: accepted false positive pinned — plain-English header DOES route"
assert_true  "'reply to Bob: draft' routes"      routes "reply to Bob: draft attached" "Bob|ALL"
assert_eq    "its sender is 'reply'"             "reply" "$(sender_of 'reply to Bob: draft attached')"

echo "R11: chained ' to ' folds — first pointer wins for sender, any recipient matches"
assert_true  "'Alice to Bob to Carol:' hits Carol" routes "Alice to Bob to Carol: hi" "Carol|ALL"
assert_eq    "chained sender is alice"           "alice" "$(sender_of 'Alice to Bob to Carol: hi')"

# --- inbox_objects / msg_key (issue #52) ---
objs() { printf '%s\n' "$@" | jq -R -c "$BUS_ROUTING_DEFS"' inbox_objects | .id'; }
key_of() { printf '%s\n' "$1" | jq -r "$BUS_ROUTING_DEFS"' msg_key'; }

echo "R20: inbox_objects — a bad line costs only itself"
assert_eq "clean lines pass through" '"a""b"' "$(objs '{"id":"a"}' '{"id":"b"}' | tr -d '\n')"
assert_eq "a truncated line is skipped, later lines kept" '"a""c"' \
  "$(objs '{"id":"a"}' '{"id":"b","tit' '{"id":"c"}' | tr -d '\n')"
assert_eq "non-objects and blanks are dropped" '"z"' \
  "$(objs '42' '"s"' '[1]' 'null' 'true' '' '   ' 'not json' '{"id":"z"}' | tr -d '\n')"
assert_eq "trailing CR is tolerated" '"cr"' "$(objs "$(printf '{"id":"cr"}\r')" | tr -d '\n')"

echo "R21: inbox_objects — objects glued on one line are all recovered"
assert_eq "two glued" '"a""b"' "$(objs '{"id":"a"}{"id":"b"}' | tr -d '\n')"
assert_eq "three glued" '"a""b""c"' "$(objs '{"id":"a"}{"id":"b"}{"id":"c"}' | tr -d '\n')"
assert_eq "a valid object containing }{ in a string is ONE object" '"x"' \
  "$(objs '{"id":"x","title":"a}{b"}' | tr -d '\n')"
assert_eq "glued onto a torn fragment: nothing invented" '"after"' \
  "$(objs '{"id":"t1","time":17{"id":"t2"}' '{"id":"after"}' | tr -d '\n')"

echo "R26: glued messages whose BODY contains }{ are all recovered (#72)"
G1='{"id":"h1","message":"use {{a}}{{b}}"}'
G2='{"id":"h2","message":"plain"}'
G3='{"id":"h3","message":"sh ${x}{y} and {\"k\":{}}{} too"}'
assert_eq "first body has }{"            '"h1""h2"'     "$(objs "$G1$G2" | tr -d '\n')"
assert_eq "second body has }{"           '"h2""h1"'     "$(objs "$G2$G1" | tr -d '\n')"
assert_eq "both bodies have }{"          '"h1""h3"'     "$(objs "$G1$G3" | tr -d '\n')"
assert_eq "three glued, all with }{"     '"h1""h3""h1"' "$(objs "$G1$G3$G1" | tr -d '\n')"
assert_eq "such a line is not unreadable" "false" \
  "$(printf '%s\n' "$G1$G2" | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line')"
assert_eq "and leaves nothing over" "" \
  "$(printf '%s\n' "$G1$G3$G1" | jq -R -r "$BUS_ROUTING_DEFS"' line_leftovers')"
assert_eq "good with }{, then torn: good kept" '"h1"' \
  "$(objs "$G1"'{"id":"t","title":"Ali' | tr -d '\n')"
assert_eq "good with }{, then torn: torn half reported" '{"id":"t","title":"Ali' \
  "$(printf '%s\n' "$G1"'{"id":"t","title":"Ali' | jq -R -r "$BUS_ROUTING_DEFS"' line_leftovers')"
assert_eq "torn mid-string, then good with }{: reported" "true" \
  "$(printf '%s\n' '{"id":"t","tit{"id":"q"}'"$G1" | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line')"
# After a torn piece the old rule must still find what it always found: an
# open quote flips the walk, and a lone } or ] in a later body would cut it.
TORN='{"id":"t","message":"abc{"id":"p1","message":"plain"}'
assert_eq "torn, then a body with a lone }: kept" '"k1"' \
  "$(objs "$TORN"'{"id":"k1","message":"use x} now"}' | tr -d '\n')"
assert_eq "torn, then a body with a lone ]: kept" '"k2"' \
  "$(objs "$TORN"'{"id":"k2","message":"see a[1] ok"}' | tr -d '\n')"
assert_eq "good with }{ BEFORE the torn piece is still exact" '"h1""k1"' \
  "$(objs "$G1$TORN"'{"id":"k1","message":"use x} now"}' | tr -d '\n')"
assert_eq "an array glued between messages gets the line reported" "true" \
  "$(printf '%s\n' '{"id":"a"}[1,2]{"id":"b"}' | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line')"
assert_eq "a good message with junk after it is kept" '"a"' "$(objs '{"id":"a"}garbage' | tr -d '\n')"
assert_eq "and the junk is what gets reported" 'garbage' \
  "$(printf '%s\n' '{"id":"a"}garbage' | jq -R -r "$BUS_ROUTING_DEFS"' line_leftovers')"
assert_eq "exactly two objects come out of two glued messages: nothing invented" "2" \
  "$(printf '%s\n' '{"id":"a","message":"}{}{}{}{"}{"id":"b"}' | jq -R -c "$BUS_ROUTING_DEFS"' inbox_objects' | wc -l | tr -d ' ')"
assert_eq "whitespace between glued messages is fine" '"h1""h2"' "$(objs "$G1  $G2" | tr -d '\n')"
assert_eq "an escaped quote before }{ does not end the string" '"e1""h2"' \
  "$(objs '{"id":"e1","message":"say \"hi\"}{ and \\"}'"$G2" | tr -d '\n')"

echo "R28: no limit on }{ in a glued body (#72)"
B500=$(printf '}{%.0s' $(jot 500 2>/dev/null || seq 500))
assert_eq "500 }{ in a body: both read, nothing else" '"a""b"' \
  "$(printf '%s\n' '{"id":"a","message":"'"$B500"'"}{"id":"b"}' | jq -R -c "$BUS_ROUTING_DEFS"' inbox_objects | .id' | tr -d '\n')"

echo "R27: a hostile line full of }{ cannot stall the scan (#72)"
# 2000 "}{x" in a torn line. A search that tries start/end pairs takes
# seconds here on every arm; the one-pass walk does not.
HOSTILE='{"id":"x","message":"'"$(printf '}{x%.0s' $(jot 2000 2>/dev/null || seq 2000))"
t0=$(date +%s)
assert_eq "it is reported, not hung" "true" \
  "$(printf '%s\n' "$HOSTILE" | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line')"
assert_eq "objects scan finishes too" "" "$(objs "$HOSTILE" | tr -d '\n')"
t1=$(date +%s)
assert_true "both scans took under 5 s (took $((t1-t0)) s)" test $((t1-t0)) -lt 5
# Thousands of small pieces on one damaged line (40 KB).
MANY="$(printf '{}%.0s' $(jot 20000 2>/dev/null || seq 20000))"'{"id":"x","tit'
t0=$(date +%s)
assert_eq "20000 pieces and a torn tail: reported" "true" \
  "$(printf '%s\n' "$MANY" | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line')"
t1=$(date +%s)
assert_true "in under 5 s (took $((t1-t0)) s)" test $((t1-t0)) -lt 5
# The same body in a WHOLE message is one parse.
assert_eq "a whole message with 2000 }{ is read" '"x"' "$(objs "$HOSTILE"'"}' | tr -d '\n')"

echo "R22: msg_key — one line, one field, never the literal null for a missing id"
assert_eq "string id is itself"        "abc"      "$(key_of '{"id":"abc","time":5,"title":"T"}')"
assert_eq "missing id -> time:title"   "5:T"      "$(key_of '{"time":5,"title":"T"}')"
assert_eq "null id -> time:title"      "5:T"      "$(key_of '{"id":null,"time":5,"title":"T"}')"
assert_eq "empty id -> time:title"     "5:T"      "$(key_of '{"id":"","time":5,"title":"T"}')"
assert_eq "no time -> received"        "9:T"      "$(key_of '{"received":9,"title":"T"}')"
assert_eq "object id stays one line"   '{"k":1}'  "$(key_of '{"id":{"k":1},"title":"T"}')"
assert_eq "numeric id is its text"     "0"        "$(key_of '{"id":0,"title":"T"}')"
assert_eq "false id is its text"       "false"    "$(key_of '{"id":false,"title":"T"}')"
assert_eq "newline/tab in an id fold to a space" "a b c" "$(key_of '{"id":"a\nb\tc"}')"
assert_eq "key is always exactly one line" "1" \
  "$(key_of '{"id":{"k":[1,2]},"title":"x\ny"}' | wc -l | tr -d ' ')"

# --- unreadable_line / line_leftovers (issues #59, #67) ---
bad() { printf '%s\n' "$1" | jq -R -r "$BUS_ROUTING_DEFS"' unreadable_line'; }
left() { printf '%s\n' "$1" | jq -R -r "$BUS_ROUTING_DEFS"' line_leftovers'; }

echo "R23: unreadable_line — a torn half glued after a good message is reported (#67)"
assert_eq "a whole message is readable"          "false" "$(bad '{"id":"a"}')"
assert_eq "two good glued messages are readable" "false" "$(bad '{"id":"a"}{"id":"b"}')"
assert_eq "a blank line is not unreadable"       "false" "$(bad '   ')"
assert_eq "junk JSON is not unreadable"          "false" "$(bad '42')"
assert_eq "a torn line is unreadable"            "true"  "$(bad '{"id":"b","tit')"
assert_eq "good then torn is unreadable"         "true"  "$(bad '{"id":"a"}{"id":"abc","title":"Ali')"
assert_eq "torn then good is unreadable"         "true"  "$(bad '{"id":"abc","tit}{"id":"a"}')"
assert_eq "good, torn, good is unreadable"       "true"  "$(bad '{"id":"a"}{"id":"x","ti}{"id":"c"}')"
assert_eq "a valid object with }{ in a string is readable" "false" "$(bad '{"id":"x","title":"a}{b"}')"

echo "R24: line_leftovers — only the text that did not parse, as it stands in the file (#67)"
assert_eq "good then torn: the torn half" '{"id":"abc","title":"Ali' \
  "$(left '{"id":"a"}{"id":"abc","title":"Ali')"
assert_eq "a wholly torn line: the whole line" '{"id":"b","tit' "$(left '{"id":"b","tit')"
assert_eq "a readable line leaves nothing" "" "$(left '{"id":"a"}{"id":"b"}')"
assert_eq "the good half is still recovered" '"a"' \
  "$(objs '{"id":"a"}{"id":"abc","title":"Ali' | tr -d '\n')"

echo "R25: bus_complete_lines — a last line with no newline is held back (#68)"
assert_eq "only finished lines pass" "one" "$(printf 'one\ntw' | bus_complete_lines)"
assert_eq "a finished file passes whole" "2" "$(printf 'one\ntwo\n' | bus_complete_lines | wc -l | tr -d ' ')"
assert_eq "NULs are stripped" "ab" "$(printf 'a\0\0b\n' | bus_complete_lines)"
# A write torn mid-emoji leaves an invalid UTF-8 byte. macOS tr in a UTF-8
# locale stops there ("Illegal byte sequence") and drops every later line.
assert_eq "an invalid byte does not cut the stream" "3" \
  "$(printf 'a\nbad \360\237\nc\n' | LC_ALL=en_US.UTF-8 bus_complete_lines 2>/dev/null | wc -l | tr -d ' ')"
_bus_l=precious; printf 'x\n' | bus_complete_lines >/dev/null
assert_eq "the loop variable does not leak into the caller" "precious" "$_bus_l"
if command -v zsh >/dev/null 2>&1; then
  assert_eq "no leak in zsh either" "precious" \
    "$(zsh -c '. "$1"; _bus_l=precious; printf "x\n" | bus_complete_lines >/dev/null; print -r -- "$_bus_l"' _ "$SKILL_ROOT/lib/routing.sh")"
  assert_eq "same in zsh" "one" \
    "$(zsh -c '. "$1"; printf "one\ntw" | bus_complete_lines' _ "$SKILL_ROOT/lib/routing.sh")"
fi

assert_eq "empty input gives nothing" "" "$(printf '' | bus_complete_lines)"
assert_eq "a bare newline is one empty line" "1" "$(printf '\n' | bus_complete_lines | wc -l | tr -d ' ')"

echo "R29: bus_complete_lines — no NUL reaches \`read\`, and a followed line is not held back (#75)"
# bash 3.2's read (macOS /bin/bash) stops at a NUL. If no NUL byte leaves the
# reader, every shell's read sees the whole line, so this pins the bug on any bash.
assert_eq "a NUL-led line is kept whole" '{"id":"a"}' "$(printf '\0\0{"id":"a"}\n' | bus_complete_lines)"
assert_eq "a mid-line NUL does not cut the line" '{"id":"a","t":"xy"}' \
  "$(printf '{"id":"a","t":"x\0y"}\n' | bus_complete_lines)"
assert_eq "no NUL byte in the output" "0" \
  "$(printf '\0a\0\nb\0\n\0\n' | bus_complete_lines | LC_ALL=C tr -cd '\000' | wc -c | tr -d ' ')"
assert_eq "a NUL-only line is still one line" "3" \
  "$(printf 'a\n\0\0\nb\n' | bus_complete_lines | wc -l | tr -d ' ')"
# The daemon reads a `tail -F` that never ends. A buffering filter (tr into a
# pipe) would hold the first line until 4 KB more arrived; this one must not.
_r29_0=$SECONDS
_r29=$( { printf 'first\n'; sleep 4; printf 'second\n'; } | bus_complete_lines \
  | { IFS= read -r l; printf '%s@%s' "$l" "$SECONDS"; } )
_r29_t=$(( ${_r29#*@} - _r29_0 ))
assert_eq "a followed line comes through" "first" "${_r29%@*}"
if [ "$_r29_t" -lt 3 ]; then pass "it comes through at once (${_r29_t}s, not after the writer's next line)"
else fail "it comes through at once (took ${_r29_t}s: the reader buffers)"; fi

finish
