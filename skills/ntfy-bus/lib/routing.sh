# Canonical bus routing matcher — SINGLE SOURCE OF TRUTH.
#
# Source this file, then put $BUS_ROUTING_DEFS at the FRONT of a jq program and use:
#   addressed_to($filters)  -> true if the title routes to any recipient in the
#                              pipe-joined $filters string (e.g. "Bob|ALL").
#   msg_sender              -> normalized lowercased sender token (text before first →).
#   inbox_objects           -> the message object(s) on ONE inbox line. Run jq
#                              with -R (each line arrives as a string) and start
#                              the program with it. See "Reading an inbox".
#   line_leftovers          -> the text on an inbox line (-R string) that
#                              parses as nothing, exactly as it stands in the
#                              file: the whole line, or just the torn piece(s)
#                              of a glued line ("{good}{torn" -> "{torn").
#                              Nothing for a blank or readable line.
#   unreadable_line         -> true when line_leftovers finds anything: a
#                              torn write, a lone surrogate escape jq
#                              rejects, a glued line with a piece that does
#                              not parse (issue #67: even when other pieces
#                              are good messages). It may be a lost message,
#                              so readers REPORT it (issue #59), and still
#                              deliver what inbox_objects recovers from it.
#                              Valid JSON that is not a message (42, null,
#                              []) is not unreadable, just skipped.
# Shell: bus_complete_lines (end of this file) is the one inbox line reader for
# both wakers: it strips NULs (issue #75) and drops a last line that has no
# newline yet (issue #68).
#   msg_key                 -> the dedup key for a message: its .id, or
#                              "time:title" when the id is missing or empty.
#
# Properties (the reasons this is shared, not duplicated):
#   - Pointer-agnostic: senders type the pointer as → ➡️ ➡ 👉 ASCII "->" or the
#     word " to " (space-delimited, case-insensitive); all are folded to →
#     (fold ➡️/VS16 BEFORE bare ➡ or a stray variation selector lands between →
#     and the recipient and breaks the match). The spaces around " to " are
#     load-bearing: they keep names like Toby or auto from splitting mid-word.
#     ACCEPTED FALSE POSITIVE (deliberate — do not "fix"): plain-English
#     headers like "reply to Bob: draft" now route (sender "reply" → Bob).
#     The bus is private and the Title convention is the contract.
#   - Header-scoped: only the routing header (before the first colon) is tested, so a
#     "->" appearing in the SUBJECT cannot false-match.
#   - Token recipient: the recipient is matched as a \b-bounded token (not "→FILTER:"),
#     so group/multi-recipient titles like "Dana→Alice & Bob:" / "Dana→Bob, Alice:" match,
#     and substrings (BOBBY ≠ BOB) do not.
#
# Reading an inbox (issue #52): never hand an inbox FILE to a bare jq. jq stops
# at the first line it cannot parse, and every message after it is silently
# gone. Use `jq -R ... 'inbox_objects | ...'`: one line at a time, a line that
# is not JSON is skipped and costs only itself. Two objects glued on one line
# ("{...}{...}", what an append after a write with no trailing newline leaves)
# are both recovered. Anything that is not an object is dropped.
#
# How a glued line is split (glued_parts, issue #72): "}{" also turns up
# INSIDE a message body ("{{a}}{{b}}"), so cutting at every "}{" loses that
# message. Instead the line is walked once, character by character, keeping
# track of "inside a string" (with backslash escapes) and of bracket depth.
# Each time the depth comes back to 0 one top-level value has ended: cut
# there. On a line of whole objects every cut is a real boundary.
# The cuts are trusted only up to the first piece that is not a whole
# object. That piece is damage (a torn write, junk between objects), and an
# open quote in it turns the rest of the line inside out: body text reads as
# structure, so later cuts land in the wrong places. From that piece to the
# end of the line the old rule takes over: cut at every "}{" and keep what
# parses. So a damaged line gives at least what the old rule alone gave, and
# anything that did not parse is leftover text, which gets the line
# reported. The old rule can still lose a message whose body has "}{", but
# only after real damage on the same line, and never in silence.
# Cost: a whole line never gets here (it is one parse). A damaged line the
# size of a message costs a fraction of a second; measured on jq 1.7.1, a
# 200 KB line of 100,000 "{}" pieces with a torn tail takes about 5 s in
# the waker's scan, and time grows in step with length.
# cuts[.n] = ... and not cuts += [...]: the += form copies the array on
# every cut and made that case take over a minute.
#
# msg_key is the ONE ledger key (lib/dedup.sh) for both wakers. A missing or
# empty .id falls back to "time:title": two id-less messages with the same
# second AND title are one message to the ledger. ntfy always sets .id, so
# the fallback is a floor, not a guarantee. Tab/newline/US are folded to a
# space so a key is always one line and one field.
#
# Consumers: ntfy-bus skill CheckInbox/Watch, both wakers, and any fleet-side
# monitors. Change the matcher HERE and every consumer inherits it.
BUS_ROUTING_DEFS='
def normalize_pointer: gsub("➡️";"→") | gsub("➡";"→") | gsub("👉";"→") | gsub("->";"→") | gsub(" to ";"→";"i");
def routing_header: ((.title // "") | split(":")[0] | normalize_pointer);
def addressed_to($filters): (routing_header | test("→.*\\b(" + $filters + ")\\b"));
def msg_sender: (routing_header | split("→")[0] | gsub("^\\s+|\\s+$";"") | ascii_downcase);
def glued_parts:
  explode as $c
  | ($c | length) as $len
  | (reduce $c[] as $ch ({i: 0, n: 0, d: 0, s: false, e: false, from: 0, cuts: []};
      (if .s then
         (if .e then .e = false
          elif $ch == 92 then .e = true
          elif $ch == 34 then .s = false
          else . end)
       elif $ch == 34 then .s = true
       elif $ch == 123 or $ch == 91 then .d += 1
       elif ($ch == 125 or $ch == 93) and .d > 0 then
         .d -= 1
         | if .d == 0 then .cuts[.n] = [.from, .i + 1] | .n += 1 | .from = .i + 1 else . end
       else . end)
      | .i += 1)) as $st
  | ($st.cuts + (if $st.from < $len then [[$st.from, $len]] else [] end)) as $segs
  | ($segs | length) as $m
  | def seg($k): $c[$segs[$k][0]:$segs[$k][1]] | implode;
    (first(range(0; $m) as $k
           | seg($k)
           | select(test("\\S") and (([fromjson? | select(type == "object")] | length) == 0))
           | $k) // $m) as $bad
  | (range(0; $bad) as $k | seg($k) | select(test("\\S")) | {ok: true, text: .}),
    (if $bad < $m then
       ($c[$segs[$bad][0]:] | implode) as $rest
       | ($rest | split("}{")) as $p
       | ($p | length) as $n
       | if $n < 2 then {ok: false, text: $rest}
         else range(0; $n) as $i
           | ((if $i > 0 then "{" else "" end) + $p[$i] + (if $i < $n - 1 then "}" else "" end)) as $t
           | {ok: (([$t | fromjson?] | length) > 0), text: $t}
         end
     else empty end);
def inbox_objects:
  . as $l
  | [$l | fromjson?] as $whole
  | (if ($whole | length) > 0 then $whole[]
     else $l | glued_parts | select(.ok) | .text | fromjson
     end)
  | select(type == "object");
def line_leftovers:
  . as $l
  | if ($l | test("\\S") | not) then empty
    elif ([$l | fromjson?] | length) > 0 then empty
    else $l | glued_parts | select(.ok | not) | .text
    end;
def unreadable_line: ([line_leftovers] | length) > 0;
def msg_key:
  ((.id | if . == null or . == "" then null else tostring end)
   // ((.time // .received // 0 | tostring) + ":" + (.title // "" | tostring)))
  | gsub("[\t\n\r\u001f]"; " ");
'

# bus_complete_lines: stdin -> only the lines that END in a newline, with every
# NUL byte removed. The ONE inbox line reader: the session waker scans through
# it and the durable daemon follows `tail -F` through it.
#
# Why NULs go: bash 3.2's `read` (macOS /bin/bash, which launchd runs the
# daemon under) stops at a NUL, and bash 5 drops them. A crash can leave NULs
# in the inbox; read raw, a NUL-led line read as empty (a message skipped with
# no notice) and a mid-line NUL cut a good message into an UNREADABLE one
# (issue #75). With them gone every shell sees the same line.
# Why a last line with no newline is held back (issue #68): it may still be
# being written, so it waits for a later read instead of being called
# unreadable. At EOF a sentinel is appended with no newline; the last thing jq
# emits is then either the bare sentinel (the input ended in a newline) or a
# partial line glued to it, and both are dropped. A `tail -F` never reaches
# EOF, so the daemon never sees the sentinel.
# Why jq and not tr: tr buffers when it writes to a pipe, which would hold a
# followed message back until 4 KB more arrived. jq --unbuffered flushes each
# line as it is read, and jq is already on the floor. jq also never quits on an
# invalid UTF-8 byte (macOS tr in a UTF-8 locale did, losing every later line);
# it passes the line on with U+FFFD in place of the byte, as the routing jq
# downstream would read it anyway.
# Plain pipeline, no shell loop: nothing leaks into the caller, bash or zsh.
# Use it in front of any scan that REPORTS unreadable lines.
bus_complete_lines() {
  { cat; printf '\000ntfy-bus:eof'; } \
    | jq -R -r --unbuffered 'select(endswith("\u0000ntfy-bus:eof") | not) | gsub("\u0000"; "")'
}
