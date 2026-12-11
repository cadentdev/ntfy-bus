# Setup

Per-host (and, on vanilla hosts, per-repo) setup of the bus identity.

Identity resolution is governed by the shared guard in `lib/resolve-config.sh`.
This workflow writes the config(s) that guard reads. Two host classes:

- **LifeOS host** (a LifeOS marker directory exists: `~/.claude/LIFEOS/`, or
  the legacy `~/.claude/PAI/` from LifeOS's former name) — one identity per
  host, host-locked.
  Setup writes ONLY the host-global config and **refuses** to create a
  repo-local identity config (write-time half of the hijack guard).
- **Vanilla host** — may opt in to per-repo identity, where the atomic unit of
  identity is the repo, not the host.

## Step 0: Detect Host Class

Ask the shared lib — never probe the marker directory inline (its name has
changed before; the lib is the one place that knows every name, issue #46).
Setup runs before any identity exists, so the resolver's "unresolved" chatter
is expected here and silenced; `ntfy_require_config` is deliberately NOT called
in this step.

```bash
# Where the skill lives: the stable install path, else the NTFY_SKILL_DIR you
# set (plugin install — "Finding the skill directory" in SKILL.md). ANYTHING
# at the stable path wins, even a broken link or a stale copy: a broken
# install must stop here, not fall through to a path taken from the
# environment. NTFY_SKILL_DIR must be absolute (a relative one would resolve
# inside whatever repo this shell is standing in).
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) NTFY_SKILL_DIR="" ;; esac
NTFY_LIB="${NTFY_SKILL_DIR:+$NTFY_SKILL_DIR/lib/resolve-config.sh}"
if [ -r "$NTFY_LIB" ]; then . "$NTFY_LIB" >/dev/null 2>&1 || true; fi
HOST_CLASS=$(ntfy_host_class 2>/dev/null) || HOST_CLASS=""
case "$HOST_CLASS" in
  lifeos)  echo "host class: lifeos (marker: ~/.claude/$(ntfy_lifeos_marker)/)" ;;
  vanilla) echo "host class: vanilla" ;;
  *)       echo "CANNOT detect host class — skill lib missing or stale (looked in: ${NTFY_SKILL_DIR:-nowhere: nothing at ~/.claude/skills/ntfy-bus, and NTFY_SKILL_DIR is not an absolute path}). STOP." ;;
esac
```

If that prints `CANNOT detect host class` — or prints nothing at all —
**STOP**: fix the lookup first. On a clone + symlink install the lib must be
reachable at `~/.claude/skills/ntfy-bus/` (update the clone if it is stale).
If something is there but broken (a dangling link, a partial copy), repair
it — the snippets will not look anywhere else while it exists. On a
plugin-only install nothing is there: set `NTFY_SKILL_DIR` to this skill's
base directory (an absolute path) and run the snippet again — see "Finding the skill
directory" in `SKILL.md`; Send, CheckInbox, and Watch look in the same two
places. Never continue as `vanilla` by default —
that is the unlocked branch, and a host class you could not determine must not
be the one that offers per-repo identity. Never set `HOST_CLASS` by hand.

Each snippet in this workflow may run in a fresh shell, so `HOST_CLASS` is for
reading here, not for later steps to trust: Steps 5 and 6 ask the lib again
(and on a plugin-only install each needs `NTFY_SKILL_DIR` set again).

On a **vanilla** host, ask the user:

- **Per-repo identity, or one identity for the whole machine?**
  - *Per-repo* (one identity per repo): each repo carries its own bus identity
    in an **untracked, per-contributor** config (never committed — see Step 6a).
    Requires `per_repo_identity_allowed: true`
    in the host-global config (this Setup sets it).
  - *Host-global*: a single identity for every repo on this host.

On a **LifeOS** host there is no choice — always host-global, host-locked.

## Step 1: Gather Identity

Ask the user:

- **What is this agent's ID?** Examples: `Alice`, `Bob`, `Carol`. Appears in the
  `SENDER` half of the routing Title.
- **What recipient filters apply?** Default `[<agent_id>, "ALL"]`. The agent
  surfaces any message whose Title contains `<pointer><filter>:`, where `<pointer>`
  is any of `→ ➡️ 👉 ->` (all normalized to `→` by the matcher).

For a **per-repo** setup, this identity is for the *current repo*. Capture the
repo root:

```bash
REPO_ROOT="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}"
[ -n "$REPO_ROOT" ] || { echo "Not inside a repo — per-repo identity needs one." >&2; }
```

## Step 2: Confirm Endpoint and Topic

The endpoint and topic are a **bus-wide contract**: every agent on the same
bus uses the same pair. A host on the wrong topic sends and receives perfectly
on a topic nobody else listens to, and nothing downstream catches it: send
returns an `id`, the poller runs clean, a self-sent smoke test (Step 7)
round-trips, and doctor stays green (issue #48). So do not ask the user to
type a pair that is already on this machine. Read it first:

```bash
# Same lookup as Step 0 (anything at the stable path wins, else NTFY_SKILL_DIR).
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) NTFY_SKILL_DIR="" ;; esac
NTFY_FLEET_LIB="${NTFY_SKILL_DIR:+$NTFY_SKILL_DIR/lib/fleet.sh}"
if [ -r "$NTFY_FLEET_LIB" ]; then . "$NTFY_FLEET_LIB" >/dev/null 2>&1 || true; fi
FLEET_HINT="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}"
FLEET=$(ntfy_fleet_settings "$FLEET_HINT"); rc=$?
case "$rc" in
  0) echo "found: $(echo "$FLEET" | jq -r '"endpoint \(.endpoint)  topic \(.topic)  (from \(.source))"')" ;;
  1) echo "none found: no config on this host names a bus" ;;
  2) echo "DISAGREE: configs on this host name different buses (listed above). STOP." ;;
  *) echo "CANNOT look: fleet lib missing (looked in: ${NTFY_SKILL_DIR:-nowhere}). STOP." ;;
esac
```

It looks in the host-global config, the current repo's config and its sibling
clones' configs (`lib/fleet.sh`).

- **`found`**: offer that endpoint and topic as the answer, and name the file
  they came from, so the user can reject them. Use them unless the user says
  this host joins a different bus.
- **`none found`**: ask. If this host joins an existing fleet, ask for that
  fleet's endpoint and topic, or for the path of any config that already has
  them (`jq '{endpoint, topic}' <file>`), which beats retyping. Only for a
  genuinely new fleet does the user choose a topic, and there is **no
  suggested default**: a suggested topic invites acceptance, and a fleet on
  any other topic would gain a deaf host.
- **`DISAGREE`** or **`CANNOT look`**: stop and ask the user which bus is
  right. Never pick one of the listed pairs yourself.

## Step 3: Confirm Auth Env Vars

Default env-var names `NTFY_USERNAME` / `NTFY_PASSWORD`. Confirm they resolve:

```bash
( set -a; . "$HOME/.env" 2>/dev/null; . "$HOME/.claude/.env" 2>/dev/null; set +a; [ -n "$NTFY_USERNAME" ] && [ -n "$NTFY_PASSWORD" ] && echo "ok" )
```

If `ok` doesn't print, walk the user through adding the credentials to their
dotenv file. **Never accept the password as plaintext typed to the assistant.**

## Step 4: Detect Inbox Path

If `~/.claude/ntfy-inbox.jsonl` exists (LifeOS host), set `inbox_jsonl` to it.
Otherwise keep the template default below — the key must be PRESENT (the daemon
fails loud without it), and CheckInbox still falls through to HTTP polling
whenever the named file doesn't exist yet.

## Step 5: Write the Host-Global Config

Every host gets a host-global config. The `per_repo_identity_allowed` flag is the
single switch that unlocks repo-local identity, and it is **false on LifeOS hosts,
always**.

On a **host-locked** setup (LifeOS, or a vanilla host that chose one identity
for the whole machine) with a clone at hand, `bin/onboard.sh --host <AgentName>`
does this step mechanically and then wires the hook and poller (issue #47). It
reads the endpoint and topic the same way Step 2 does and refuses rather than
guess: pass `--endpoint` and `--topic` only for a genuinely new fleet.

```bash
# Only a host positively detected as vanilla may opt in; anything else is false.
# Asked of the lib HERE, not read from Step 0's variable: this snippet may be
# running in a fresh shell, where that variable no longer exists.
# Same lookup as Step 0 (anything at the stable path wins, else NTFY_SKILL_DIR).
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) NTFY_SKILL_DIR="" ;; esac
NTFY_LIB="${NTFY_SKILL_DIR:+$NTFY_SKILL_DIR/lib/resolve-config.sh}"
if [ -r "$NTFY_LIB" ]; then . "$NTFY_LIB" >/dev/null 2>&1 || true; fi
if [ "$(ntfy_host_class 2>/dev/null)" = vanilla ]; then PER_REPO="${PER_REPO:-false}"; else PER_REPO=false; fi
echo "per_repo_identity_allowed will be: $PER_REPO"

cat > "$HOME/.claude/ntfy-bus.config.json" <<EOF
{
  "agent_id": "${AGENT_ID}",
  "endpoint": "${ENDPOINT}",
  "topic": "${TOPIC}",
  "auth_env": {
    "username": "NTFY_USERNAME",
    "password": "NTFY_PASSWORD"
  },
  "recipient_filters": ${RECIPIENT_FILTERS_JSON},
  "inbox_jsonl": "${INBOX_JSONL:-~/.claude/ntfy-inbox.jsonl}",
  "per_repo_identity_allowed": ${PER_REPO},
  "waker": {
    "mode": "auto",
    "systemd_unit": "bus-waker.service",
    "pidfile": "~/.claude/ntfy-bus.waker.pid",
    "cmdline_match": "bus-waker-daemon",
    "wakelog": "~/.claude/ntfy-bus.wake.log",
    "seen_ids": "~/.claude/ntfy-bus.seen-ids"
  }
}
EOF
chmod 600 "$HOME/.claude/ntfy-bus.config.json"
```

The `waker` block's state paths are **required by the daemon** (it fails loud on
any missing one — state paths have no code defaults). Writing them at setup
time, even on hosts that never run the daemon, costs nothing and means enabling
the daemon later is just `systemctl --user enable --now`. A leading `~/` in any
config path is expanded to `$HOME` by every consumer (`ntfy_expand_home`).

On a host-global setup, the `agent_id` above IS the host's identity.

On a per-repo (opt-in) setup it is **not** a fallback for config-less repos —
there is no such fallback. Inside a repo with no `.claude/ntfy-bus.config.json`,
identity resolves to NOTHING (`NTFY_IDENTITY_SOURCE=none`, empty `NTFY_CONFIG`)
and every consumer refuses to act on the bus. The host-global `agent_id` is used
only outside any repo, in explicit daemon context — the shipped systemd/launchd
unit templates set `NTFY_DAEMON_CONTEXT=1` — so durable notification keeps
working while nothing can ever send or wake as an agent the repo never named.

## Step 6: (Vanilla, per-repo only) Write the Repo-Local Identity + Wiring

> **LifeOS guard:** run the check below first. If it does not print
> `ok: vanilla host`, STOP here. Do **not** write a
> repo-local identity config — an identity-bearing tracked config must not even
> be born on a LifeOS host. The read-time guard in `resolve-config.sh` would ignore
> it anyway; this is the belt-and-suspenders write-time half. (`bin/onboard.sh`
> does this whole step, refusal included, mechanically — prefer it when a clone
> is at hand.)

```bash
# Same lookup as Step 0 (anything at the stable path wins, else NTFY_SKILL_DIR).
NTFY_STABLE="$HOME/.claude/skills/ntfy-bus"
if [ -e "$NTFY_STABLE" ] || [ -L "$NTFY_STABLE" ]; then NTFY_SKILL_DIR="$NTFY_STABLE"; fi
case "${NTFY_SKILL_DIR:-}" in /*) ;; *) NTFY_SKILL_DIR="" ;; esac
NTFY_LIB="${NTFY_SKILL_DIR:+$NTFY_SKILL_DIR/lib/resolve-config.sh}"
if [ -r "$NTFY_LIB" ]; then . "$NTFY_LIB" >/dev/null 2>&1 || true; fi
if [ "$(ntfy_host_class 2>/dev/null)" = vanilla ]; then echo "ok: vanilla host"
else echo "STOP: not a vanilla host (or host class unknown) — no repo-local identity here"; fi
```

**6a. Untracked identity config** (per-contributor — never committed):

```bash
cat > "${REPO_ROOT}/.claude/ntfy-bus.config.json" <<EOF
{
  "agent_id": "${REPO_AGENT_ID}",
  "endpoint": "${ENDPOINT}",
  "topic": "${TOPIC}",
  "auth_env": {
    "username": "NTFY_USERNAME",
    "password": "NTFY_PASSWORD"
  },
  "recipient_filters": ${REPO_RECIPIENT_FILTERS_JSON},
  "inbox_jsonl": "~/.claude/ntfy-inbox.$(echo "$REPO_AGENT_ID" | tr '[:upper:]' '[:lower:]').jsonl"
}
EOF

# Fence FIRST, via the repo's local-only exclude file: same syntax as
# .gitignore, effective immediately, no commit and no PR to wait on
# (issue #23 — on a branch-protected repo the tracked-.gitignore PR was the
# one onboarding step that blocked on a human, and until it merged the live
# identity sat unfenced). --git-path (NOT --absolute-git-dir): in a linked
# worktree the git dir is .git/worktrees/<name>/, whose info/exclude git
# never reads — --git-path resolves to the COMMON dir's exclude, the one git
# actually consults.
EXCL="$(git -C "$REPO_ROOT" rev-parse --git-path info/exclude)"
case "$EXCL" in /*) ;; *) EXCL="$REPO_ROOT/$EXCL" ;; esac
mkdir -p "$(dirname "$EXCL")"
grep -qxF '.claude/ntfy-bus.config.json' "$EXCL" 2>/dev/null \
  || echo '.claude/ntfy-bus.config.json' >> "$EXCL"
```

Then, as a **follow-up** (not a blocker — the exclude above already protects
this clone): add the same entry to the repo's tracked `.gitignore`, via PR if
the repo is branch-protected. The tracked entry still has real value — it
protects every *other* clone's contributor, which `.git/info/exclude` cannot —
but the identity config must never sit unfenced while that PR waits.

```bash
IGN="${REPO_ROOT}/.gitignore"
grep -qxF '.claude/ntfy-bus.config.json' "$IGN" 2>/dev/null \
  || echo '.claude/ntfy-bus.config.json' >> "$IGN"
```

**Do not commit the identity config**, and do not encourage anyone else to. It
carries no secrets (creds are env-var *names*), but it does carry a live fleet
**identity**: committing it hands that agent's name to everyone who clones the
repo, and the first clone to run a workflow starts sending and arming wakers
as that agent. Identity is per-contributor, not per-project. On a locked host
the read-time guard would ignore a tracked config anyway — so committing it
buys nothing and risks a hijack.

`inbox_jsonl` must be a real path, not `""`. It is the one key that turns the
wake path on: `daemons/ntfy-bus-waker.sh` fails loud on an empty value, and both
the session pidfile (`${inbox%.jsonl}.waker.pid`) and the wake-private ledger
(`${inbox%.jsonl}.wake-seen`) derive from it. A leading `~/` is expanded by
`ntfy_expand_home`, so the value stays portable across hosts.

**6b. BridgeBodyGuard hook — verify the HOST-GLOBAL wiring** (once per host,
not per repo — issue #24):

Nothing in the hook is repo-specific; the only host-specific part is the bun
interpreter path. It belongs in `~/.claude/settings.json`, exactly like
`arm-bus-waker.sh` already is — one entry covers every repo on the host,
present and future, where per-repo copies meant every unwired repo silently
lost the byte-cap guard. The hook no-ops cheaply on non-bus Bash calls, so
host-global scope costs nothing on repos that never touch the bus.

First check whether it is already wired:

```bash
grep -q 'BridgeBodyGuard' "$HOME/.claude/settings.json" 2>/dev/null \
  && echo "already wired host-globally" || echo "NOT wired"
```

If NOT wired, add it host-globally:

```bash
BUN="$(command -v bun || echo "$HOME/.bun/bin/bun")"
HOOK_TS="${HOME}/.claude/skills/ntfy-bus/hooks/BridgeBodyGuard.hook.ts"
HOOK_CMD="${BUN} ${HOOK_TS}"
SETTINGS="$HOME/.claude/settings.json"

# The STABLE path only, never NTFY_SKILL_DIR: settings.json outlives this
# session, and a plugin cache path moves on every plugin update — a hook wired
# there fails on every Bash call in every session from the next update on.
if [ ! -f "$HOOK_TS" ]; then
  echo "NOT wiring: no skill at the stable path ($HOOK_TS)"
else
  [ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
  tmp=$(mktemp)
  jq --arg cmd "$HOOK_CMD" '
    .hooks //= {} |
    .hooks.PreToolUse //= [] |
    if any(.hooks.PreToolUse[]?; any(.hooks[]?; .command == $cmd))
    then .
    else .hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":$cmd}]}]
    end
  ' "$SETTINGS" > "$tmp" && mv "$tmp" "$SETTINGS"
fi
```

If that prints `NOT wiring`, there is no usable skill at the stable path — a
plugin-only install, or a broken link: the byte-cap guard is not available
until the skill is reachable at `~/.claude/skills/ntfy-bus/` (clone + symlink
— see the README). Tell the user
about the gap; do not wire a plugin cache path by hand.

An agent may be blocked from editing hook config in settings files (the
permission classifier sensibly gates hook self-modification). If the edit is
refused, print the `HOOK_CMD` value and the jq snippet above and hand the step
to the human — it is pure boilerplate and needs doing once per host, ever.

## Step 7: Smoke Test (capture path)

```bash
# Send the login only when one is set: an open topic (e.g. on ntfy.sh) rejects
# an EMPTY login with a 401. -f turns a refusal into a visible curl error.
set --
if [ -n "${NTFY_USERNAME:-}${NTFY_PASSWORD:-}" ]; then set -- -u "${NTFY_USERNAME:-}:${NTFY_PASSWORD:-}"; fi
echo "smoke test from $(hostname)" \
  | curl -sS -f "$@" \
      -H "Title: ${AGENT_ID}→${AGENT_ID}: setup smoke" \
      --data-binary @- \
      "${ENDPOINT}/${TOPIC}" \
  | jq .
```

A successful response shows `id`, `time`, `topic`. Then run `CheckInbox` — the
smoke message should appear, addressed from this agent to itself. For a per-repo
setup, confirm `CheckInbox` resolves the repo-local identity (the resolver
exports `NTFY_IDENTITY_SOURCE=repo-local`).

> **What this validates — and deliberately does NOT** (issue #25): a
> **self-sent** message exercises send → capture → CheckInbox only. The waker
> drops `msg_sender == me` **by design**, so a self-sent message can NEVER
> produce a wake. Do not test the wake path by messaging yourself, and do not
> report "the waker failed" when it correctly ignores one — that mis-diagnosis
> has happened in a real onboarding.

## Step 7b: Wake-Path Test (only if a waker is armed)

Send with an **external sender header** so the waker's self-skip does not
apply. `Setup` as the sender also stays clear of the noise-sender mute list,
which `cron`/`bot`-style names would trip:

```bash
set --
if [ -n "${NTFY_USERNAME:-}${NTFY_PASSWORD:-}" ]; then set -- -u "${NTFY_USERNAME:-}:${NTFY_PASSWORD:-}"; fi
echo "wake test from $(hostname)" \
  | curl -sS -f "$@" \
      -H "Title: Setup→${AGENT_ID}: wake test" \
      --data-binary @- \
      "${ENDPOINT}/${TOPIC}" \
  | jq .
```

Expect, in order: durable capture within one poll interval (the inbox JSONL
grows), then the armed session waker prints `WAKE: 1 message (0 backlog, 1 new)`
with the `Setup→...` title on the line below, and **exits** — exit-on-match is
the wake mechanism, not a crash. Re-arm it afterwards. (A wake that says
`backlog` is reporting mail that was already waiting at arm time; it is one
wake for the whole backlog, not a crash loop.)

## Step 8: Finish With a Green Doctor Run

The smoke test validates one path; `bin/doctor.sh` probes the rest of what
Setup just configured — skill path resolution, config parse + identity source,
shadow scan, and the identity-config tracking state (tracked = DRIFT,
unignored = warn; Step 6a's fence should make it report `ok ... ignored`).

It lives in repo-root `bin/` (host tooling, not part of the installed skill),
so run it from the clone — on the recommended clone+symlink install:

```bash
# cd -P follows the install symlink into the clone (relative link targets
# included); two levels up is the repo root. With no clone there — a
# plugin-only install, or a plain copy — this skips; it never runs some other
# bin/doctor.sh found relative to the current directory.
if cd -P "$HOME/.claude/skills/ntfy-bus" 2>/dev/null && cd ../.. && [ -f bin/doctor.sh ] && [ -d skills/ntfy-bus ]; then
  bash bin/doctor.sh
else
  echo "no clone behind ~/.claude/skills/ntfy-bus — doctor skipped"
fi
```

For a per-repo setup, run it from the identity repo's directory so the
tracking-state section checks THAT repo. Onboarding is done when doctor exits
green (the `repo has uncommitted changes` line is expected while a fence PR is
in flight). On a plugin-only install there is no clone to run it from — skip,
and note the gap.

## Step 9: (Optional) Register for auto-sync

If this host has infrastructure that auto-syncs git repos, register the skill
repo (`cadentdev/ntfy-bus`) with it so updates arrive automatically. Skip on
hosts without such infrastructure.
