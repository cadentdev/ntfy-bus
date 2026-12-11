# CheckInbox

Pull recent bus messages addressed to this agent (or `ALL`).

## Step 1: Load Config

Resolve the config path through the shared guard, then extract fields:

```bash
# Host-locked (LifeOS) hosts always get the host-global config; vanilla opt-in
# hosts get the repo-local config when present.
# Where the skill lives: anything at the stable install path wins, else the
# absolute NTFY_SKILL_DIR you set (plugin install — see SKILL.md).
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) unset NTFY_SKILL_DIR ;; esac
. "${NTFY_SKILL_DIR:?must be the absolute path of the skill directory (see Finding the skill directory in SKILL.md)}/lib/resolve-config.sh"
# GATE (issue #8): an unresolved identity refuses here, loudly. If this exits,
# STOP the workflow — do not source another config or improvise an identity;
# run the Setup workflow instead.
ntfy_require_config || exit 1
CONFIG="$NTFY_CONFIG"
AGENT_ID=$(jq -r '.agent_id' "$CONFIG")
RECIPIENT_FILTERS=$(jq -c '.recipient_filters' "$CONFIG")
ENDPOINT=$(jq -r '.endpoint' "$CONFIG")
TOPIC=$(jq -r '.topic' "$CONFIG")
AUTH_USER_VAR=$(jq -r '.auth_env.username' "$CONFIG")
AUTH_PASS_VAR=$(jq -r '.auth_env.password' "$CONFIG")
INBOX_JSONL=$(jq -r '.inbox_jsonl // ""' "$CONFIG")
# Config paths may carry "~/" — bash won't expand a tilde inside a variable,
# and an unexpanded one silently fails the -f test in Step 2 (dropping you to
# the slow HTTP path). ntfy_expand_home comes from resolve-config.sh above.
INBOX_JSONL=$(ntfy_expand_home "$INBOX_JSONL")
```

If `$CONFIG` is missing or unreadable, refer the user to the `Setup` workflow.

## Step 2: Choose Read Path

**Prefer JSONL when available** (LifeOS hosts have a systemd watcher writing to it):

```bash
if [ -f "$INBOX_JSONL" ]; then
  read_from_jsonl
else
  read_from_http
fi
```

## Step 3a: Read from JSONL (LifeOS host path)

Read the last N lines (default 50) from `$INBOX_JSONL`. Filter by Title routing:

The recipient match comes from the shared routing routine (`lib/routing.sh`), the single
source of truth for the pointer-agnostic, header-scoped, `\b`-token matcher (see that file
for why). Source it, then call `addressed_to($filters)`:

```bash
# Same lookup as Step 1 — this snippet may run in a fresh shell.
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) unset NTFY_SKILL_DIR ;; esac
. "${NTFY_SKILL_DIR:?must be the absolute path of the skill directory (see Finding the skill directory in SKILL.md)}/lib/routing.sh"
FILTERS=$(printf '%s' "$RECIPIENT_FILTERS" | jq -r 'join("|")')
tail -n 200 "$INBOX_JSONL" \
  | jq -R -c --arg filters "$FILTERS" "$BUS_ROUTING_DEFS"'
      inbox_objects |
      select(.event == "message") |
      select(.title != null) |
      select(addressed_to($filters))
    '
```

Note: `-R` with `inbox_objects` (from `lib/routing.sh`) reads the inbox one line at a time and skips a line that is not valid JSON. Do not drop either: fed the raw stream, jq stops at the first corrupt line and every message after it silently disappears from this read (issue #52). The skipped lines are counted next, so they are not lost in silence.

### Unreadable lines

Count the lines in the same window that hold text that could not be read (issue #59). Such a line may be a message that never arrived whole: a torn write, or a title cut mid-emoji that jq rejects.

```bash
# Same lookup as Step 1 — this snippet may run in a fresh shell.
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) unset NTFY_SKILL_DIR ;; esac
. "${NTFY_SKILL_DIR:?must be the absolute path of the skill directory (see Finding the skill directory in SKILL.md)}/lib/routing.sh"
tail -n 200 "$INBOX_JSONL" | bus_complete_lines \
  | jq -R -n "$BUS_ROUTING_DEFS"'[inputs | select(unreadable_line)] | length'
```

Keep `bus_complete_lines` (same lib): it holds back a last line with no newline yet. That line may still be being written, and counting it would warn about a healthy message (issue #68). A line counts even when part of it was readable: a good message with a torn one glued after it is listed above and counted here (issue #67).

If the count is above 0, say so under the messages in Step 4 (see there). This repeats on every check while the line is in the window. That is fine: CheckInbox only runs when asked.

Note: the `select(.title != null)` guard is required — JSONL watcher entries with `event != "message"` may have null titles even after the event filter (e.g. heartbeats that occasionally leak through), and `test()` against null throws `null (null) cannot be matched`. Same guard applies to the HTTP path in Step 3b.

Drop messages where `.topic == "system"` (those are watcher breadcrumbs).

## Step 3b: Read from HTTP (vanilla host path)

Load auth from env, then poll and filter by Title routing in one pipe, with the same matcher as Step 3a:

```bash
# Same lookup as Step 1 — this snippet may run in a fresh shell.
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) unset NTFY_SKILL_DIR ;; esac
. "${NTFY_SKILL_DIR:?must be the absolute path of the skill directory (see Finding the skill directory in SKILL.md)}/lib/routing.sh"
set -a; . "$HOME/.env" 2>/dev/null; . "$HOME/.claude/.env" 2>/dev/null; set +a
# Resolve the env-var NAMES to their values portably. bash's ${!VAR} indirect
# expansion is a parse error in zsh ("bad substitution"); eval works in bash,
# zsh, and POSIX sh. The names come from the trusted config.
NTFY_USER=$(eval "printf '%s' \"\${$AUTH_USER_VAR}\"")
NTFY_PASS=$(eval "printf '%s' \"\${$AUTH_PASS_VAR}\"")
# Send the login only when one is set: an open topic (e.g. on ntfy.sh) rejects
# an EMPTY login with a 401. -f makes a refused read a visible curl error, not
# an empty inbox.
set --
if [ -n "${NTFY_USER}${NTFY_PASS}" ]; then set -- -u "${NTFY_USER}:${NTFY_PASS}"; fi
set -o pipefail
FILTERS=$(printf '%s' "$RECIPIENT_FILTERS" | jq -r 'join("|")')
curl -sS -f "$@" \
  "$ENDPOINT/$TOPIC/json?poll=1&since=10m" \
  | jq -R -c --arg filters "$FILTERS" "$BUS_ROUTING_DEFS"'
      inbox_objects |
      select(.event == "message") |
      select(.title != null) |
      select(addressed_to($filters))
    '
```

If curl reports an error (for example `returned error: 401`), say so and stop: the read failed, the inbox is not empty.

## Step 4: Format Output

Show each matched message as:

```
[<received-iso>] <title>
<body>
─────────
```

Sort newest-first. Cap at 20 messages unless the user asks for more.

If the unreadable count from Step 3a is above 0, add one line after the messages:

```
⚠ N unreadable line(s) in the last 200 lines of <inbox path> — each may be a lost message; look at the raw file.
```

## Step 5: Suggest Next Action

If any new message is addressed to this agent specifically (not just `ALL`), suggest replying via the `Send` workflow.
