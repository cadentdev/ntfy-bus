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
# Shell: bus_complete_lines (end of this file) drops a last line that has no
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
def inbox_objects:
  . as $l
  | [$l | fromjson?] as $whole
  | (if ($whole | length) > 0 then $whole[]
     else ($l | split("}{")) as $p
       | ($p | length) as $n
       | if $n < 2 then empty
         else range(0; $n) as $i
           | ((if $i > 0 then "{" else "" end) + $p[$i] + (if $i < $n - 1 then "}" else "" end))
           | fromjson?
         end
     end)
  | select(type == "object");
def line_leftovers:
  . as $l
  | if ($l | test("\\S") | not) then empty
    elif ([$l | fromjson?] | length) > 0 then empty
    else ($l | split("}{")) as $p
      | ($p | length) as $n
      | if $n < 2 then $l
        else range(0; $n) as $i
          | ((if $i > 0 then "{" else "" end) + $p[$i] + (if $i < $n - 1 then "}" else "" end)) as $piece
          | select(([$piece | fromjson?] | length) == 0)
          | $piece
        end
    end;
def unreadable_line: ([line_leftovers] | length) > 0;
def msg_key:
  ((.id | if . == null or . == "" then null else tostring end)
   // ((.time // .received // 0 | tostring) + ":" + (.title // "" | tostring)))
  | gsub("[\t\n\r\u001f]"; " ");
'

# bus_complete_lines: stdin -> only the lines that END in a newline (issue #68).
# A last line with no newline may still be being written, so it is held back
# for a later read instead of being called unreadable. `read` fails on such a
# line, which is the whole trick. NULs are stripped first: bash 3.2's `read`
# (macOS /bin/bash) stops at a NUL, bash 5 drops them; tr makes every shell
# see the same line. bash and zsh, so Workflow snippets can call it.
# LC_ALL=C on tr is load-bearing: in a UTF-8 locale macOS tr quits with
# "Illegal byte sequence" at the first invalid byte (a write torn mid-emoji)
# and every line after it is gone from the scan. In C it passes bytes through.
# `local` keeps the loop variable out of the caller: in zsh the last stage of
# a pipeline runs in the current shell.
# Use it in front of any scan that REPORTS unreadable lines.
bus_complete_lines() {
  local _bus_l
  LC_ALL=C tr -d '\000' | while IFS= read -r _bus_l; do printf '%s\n' "$_bus_l"; done
}
