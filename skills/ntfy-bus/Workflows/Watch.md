# Watch

Long-poll the bus for new messages and surface them immediately. Two modes: foreground (for live debugging) and background daemon (for normal operation).

## Foreground (live tail)

For quick interactive monitoring during a session:

```bash
set -a; . "$HOME/.env" 2>/dev/null; . "$HOME/.claude/.env" 2>/dev/null; set +a
# Resolve identity via the shared guard (host-locked LifeOS vs vanilla per-repo).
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
. "$NTFY_SKILL_DIR/lib/routing.sh"   # shared pointer-agnostic matcher
CONFIG="$NTFY_CONFIG"
ENDPOINT=$(jq -r '.endpoint' "$CONFIG")
TOPIC=$(jq -r '.topic' "$CONFIG")
USER_VAR=$(jq -r '.auth_env.username' "$CONFIG")
PASS_VAR=$(jq -r '.auth_env.password' "$CONFIG")
FILTERS=$(jq -r '.recipient_filters | join("|")' "$CONFIG")
# Resolve the env-var NAMES to their values portably. bash's ${!VAR} indirect
# expansion is a parse error in zsh ("bad substitution"); eval works in bash,
# zsh, and POSIX sh. The names come from the trusted config.
NTFY_USER=$(eval "printf '%s' \"\${$USER_VAR}\"")
NTFY_PASS=$(eval "printf '%s' \"\${$PASS_VAR}\"")
# Send the login only when one is set. An open topic (e.g. on ntfy.sh) rejects
# an EMPTY login with a 401, so "-u :" breaks a server that needs no login.
set --
if [ -n "${NTFY_USER}${NTFY_PASS}" ]; then set -- -u "${NTFY_USER}:${NTFY_PASS}"; fi
# A refused stream must not look like a quiet bus: -f turns a 401/403/404 into
# a curl error, -S prints it, and pipefail makes the exit status say so.
set -o pipefail

curl -sS -f -N "$@" \
  "${ENDPOINT}/${TOPIC}/json" \
  | jq -c --unbuffered --arg filters "$FILTERS" "$BUS_ROUTING_DEFS"'select(.event == "message") | select(.title != null) | select(addressed_to($filters))' \
  || { echo "Watch stopped: the stream failed or was refused (see the curl error above)." >&2; false; }
```

Ctrl-C to exit. Useful for ad-hoc tailing.

Keep `-N` and `--unbuffered`: without them curl and jq hold messages in their
buffers, so a live message shows up late or not at all. And keep `-f`: without
it a refused login streams nothing and exits 0, which looks exactly like a quiet
bus.

## Background Daemon (LifeOS hosts)

On LifeOS hosts a systemd user unit already runs the watcher and writes to `~/.claude/ntfy-inbox.jsonl`. Check that it's active:

```bash
systemctl --user status ntfy-bridge-watcher.service
```

If it's not running but should be, refer the user to the watcher script in their LifeOS infrastructure (e.g. `~/.claude/bin/ntfy-bridge-watcher.sh`). This skill does NOT install that systemd unit — it is LifeOS infrastructure, owned by the host's LifeOS setup.

## Background Daemon (vanilla hosts)

For vanilla Claude Code hosts that want continuous capture, two options:

1. **Cron polling every N minutes** — schedule the foreground command above with output redirected to a local JSONL file. (Not on a plugin-only install: a cron line would have to name the plugin cache path, which moves on every plugin update — use a clone + symlink install for anything scheduled.) Cron runs from `$HOME`, outside any repo, and on an opt-in host an unmarked outside-repo run **refuses to resolve** (issue #37) — so the cron line must declare which identity it means: set `NTFY_DAEMON_CONTEXT=1` to poll as the host-global identity (daemon context is explicit), or `CLAUDE_PROJECT_DIR=/path/to/repo` to poll as a repo's identity. Example: `*/5 * * * * NTFY_DAEMON_CONTEXT=1 <command>`
2. **tmux pane running the foreground command** — simplest, restarts on Ctrl-C; run it from inside the identity's repo so resolution is repo-local

The skill itself doesn't manage the daemon — it just defines the read paths in `CheckInbox`.
