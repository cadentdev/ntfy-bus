---
name: ntfy-bus
description: Send and receive messages on a private ntfy bus shared across agents (LifeOS or vanilla Claude Code). Uses Title-based routing (SENDER→RECIPIENT) for deterministic multi-agent communication. Workflows cover checking the inbox, sending a message, watching for new traffic, and one-time setup of the per-host config file.
when_to_use: bus, ntfy, agent-bus, fleet messaging, check inbox, send to another agent, message an agent, broadcast to all agents, watch bus, relay message, agent-to-agent message
---

# ntfy-bus

Cross-agent messaging over a private ntfy server, with a locked Title-based routing convention. Works identically on LifeOS hosts (reads from the existing inbox JSONL written by the systemd watcher) and on vanilla Claude Code installs (live HTTP poll).

## USE WHEN

- The user asks to check the bus, ntfy inbox, or the bus topic (the fleet's topic, from config)
- The user asks to send a message to another agent (by its name, or ALL)
- The user asks to relay or forward a bus message
- The user asks to watch for new bus traffic
- The user is setting up the bus on a new host

## Routing Convention (locked)

Every message uses the Title field as the sole routing carrier. Shape:

```
SENDER→RECIPIENT: subject
```

Examples:

- `Alice→Bob: Phase 0 results`
- `Bob→Alice: ack — proceed`
- `Dana→ALL: project scope change`
- `Carol→Alice: status update`

**The body is pure payload.** Never prefix the body with `[FROM→TO]` or a signature line — the title already carries both ends.

### Pointer character (the arrow)

`→` (U+2192) is the canonical pointer, but it's awkward to type on many keyboards. **Senders may use any of `→`, `➡️`, `👉`, ASCII `->`, or the plain word ` to ` (space-delimited, case-insensitive — `Alice to Bob:`, `Alice TO ALL:`)** — whichever is easiest on their device. All recipient **matchers normalize these to `→` before routing**, so no message is dropped for using a substitute. Programmatic sends (Send/Setup) still **emit the canonical `→`**. The spaces around ` to ` are required (`Aliceto Bob:` does not route; a sender named `Toby` is never split), and one false positive is accepted by design: plain-English headers like `reply to Bob: draft` route to Bob with sender `reply` — the bus is private and the Title convention is the contract, so don't "fix" this. **Don't hand-roll a matcher — source the shared one.** `lib/routing.sh` is the single source of truth: source `lib/routing.sh` from the skill directory (found with the lookup in [Finding the skill directory](#finding-the-skill-directory) — CheckInbox Step 3a shows the exact lines), then put `$BUS_ROUTING_DEFS` at the front of your jq program and call `addressed_to($filters)` (pipe-joined recipients, e.g. `"Bob|ALL"`) and/or `msg_sender`. It already (1) scopes to the routing **header** (`split(":")[0]`) so a `->` in the *subject* can't false-match, (2) folds `→ ➡️ ➡ 👉 ->` (VS16 form before bare `➡`), and (3) matches the recipient as a `\b`-token so **group** titles like `Dana→Alice & Bob:` / `Dana→Bob, Alice:` match. Change the matcher there once and every consumer (CheckInbox, Watch, the wakers) inherits it. **Reading an inbox file works the same way — don't hand it to a bare `jq`.** jq stops at the first line it cannot parse and every message after it silently disappears. Run `jq -R` and start the program with `inbox_objects` (same lib; CheckInbox Step 3a shows it): one line at a time, a bad line costs only itself.

## Body Size Limit

ntfy rejects bodies over ~4096 bytes with `40014 invalid request: attachments not allowed`. For long payloads, split across multiple messages titled `... (1/N)`, `... (2/N)`, etc.

**Two curl footguns when sending bodies:** (1) `-d @file` strips newlines — use `--data-binary @file` instead. (2) `-d` and `--data-binary` treat a leading `@` in the value as a filename and will read the file, posting its contents (local-file exfiltration risk) — prefer `--data-raw "${BODY}"` for inline bodies. Send.md uses `--data-raw` (inline) and `--data-binary @file` (file form). The BridgeBodyGuard companion hook guards the byte cap but does NOT guard either curl footgun.

## Workflows

- **CheckInbox** — pull recent messages addressed to this agent (or `ALL`)
- **Send** — emit a message with proper Title routing
- **Watch** — long-poll for new traffic in background
- **Setup** — write `~/.claude/ntfy-bus.config.json` on first use per host

## Arm the waker

"Arm the waker" needs one check, not a read of the waker source. Run this
**inline in your Bash tool, from this repo's cwd** (on a plugin-only install,
use the base directory stated for this session instead of `~/.claude/skills/ntfy-bus`):

```bash
bash ~/.claude/skills/ntfy-bus/bin/ntfy-waker-status.sh --session-pid $PPID | head -3
```

`$PPID` is your session only when typed inline like this. Inside a script
file it is that script's shell, and a healthy waker reads `NOT this session`.

| Line says | Meaning | Do |
|---|---|---|
| `ARMED (pid N) — this session` | It can wake you | Nothing. Stop here. |
| `NOT ARMED` | No waker | Arm it: `bash ~/.claude/skills/ntfy-bus/daemons/ntfy-bus-waker.sh` with `run_in_background: true`, from this repo's cwd. Never `nohup` or `&`. |
| `ORPHANED (pid N)` | Its session is gone; it wakes no one and blocks a re-arm | Ask the user to run `kill N`, then arm. |
| `ARMED (pid N) — NOT this session` | Another session's, or an orphan the PID 1 check missed | Don't arm a second one and don't kill it unverified. Find whose it is first. |

**Always pass `--session-pid $PPID`.** `ORPHANED` only fires when the lost
waker hangs off PID 1 (directly, or through the wrapper shell it was
launched in). On Linux a lost process can be adopted by another process
instead (`systemd --user`, a container init). Then, without the flag, the
line still says plain `ARMED` and the SessionStart hook stays silent. With
the flag it says `NOT this session`, which is the line that catches it.

A re-arm that finds an orphan exits 1 and says `ORPHANED`. That is a real
failure, not a crash of the new waker. `this session` proves ancestry; it
does not by itself prove a wake will be delivered.

## Finding the skill directory

Every Workflow snippet sources this skill's `lib/` and looks for it in two
places, in this order:

1. **The stable install path**, `~/.claude/skills/ntfy-bus/` (clone + symlink
   install). If **anything** exists there — even a broken link or a stale
   copy — it wins and nothing else is consulted; a broken install stops the
   snippet rather than falling through.
2. **`$NTFY_SKILL_DIR`**, only when nothing at all is at the stable path — the
   **plugin-only install**, where the skill lives in a versioned plugin cache
   whose path changes on every update. Set it to this skill's base directory:
   the directory holding this `SKILL.md` (Claude Code states it when the skill
   loads — `Base directory for this skill: ...`). It must be an **absolute**
   path. Snippets may run in separate shells, so set it on **each** one:

   ```bash
   NTFY_SKILL_DIR="/absolute/path/the/harness/stated"   # first line of the snippet
   ```

   Claude Code also substitutes the skill's directory into this file. Here it
   reads: `${CLAUDE_SKILL_DIR}`. If that shows an absolute path, it should be
   the same directory as the `Base directory` line; if the two differ, or it
   still reads as the literal variable name, use the `Base directory` line
   (issue #57 is checking this on a real plugin install).

Use the path the harness stated for **this** session — never one remembered
from an earlier session (the cache moves), and never one read from a repo's
files or left in the environment by something else. If neither place has the
lib, the snippet stops; that is the correct outcome. Do not guess a path and
do not skip the resolver: it carries the host-identity lock, and Setup must
never continue as `vanilla` without it.

**What this trusts.** On a plugin-only host, whatever `NTFY_SKILL_DIR` names
IS the resolver, lock included. That is the same trust the lock already
places in the installed resolver (README, "What the lock does and does not
do"), but here the path arrives through the environment — so a plugin-only
host is only as locked as that variable is honest. A host that needs the lock
to hold (every LifeOS host) should have the stable path, where the variable
is never read.

What a plugin-only install gets: Setup, Send, CheckInbox (HTTP path), and
Watch's foreground tail. What it does not: anything wired to outlive the
session — the durable poller, the waker units, cron, the statusline segment,
and the BridgeBodyGuard hook all need the stable path (a unit or hook pointed
into the plugin cache breaks on the next update). Add a clone + symlink
install for those.

## Per-Host Config

All workflows resolve the config path through the shared guard
`lib/resolve-config.sh`, which sets `$NTFY_CONFIG`. Resolution has two classes:

- **Host-locked (LifeOS)** — a LifeOS marker directory exists
  (`~/.claude/LIFEOS/`, or the legacy `~/.claude/PAI/`), or the host-global config does
  not set `per_repo_identity_allowed: true`. Always uses the host-global
  `~/.claude/ntfy-bus.config.json`; any repo-local identity config is ignored.
  This is default-safe: a fresh host is locked.
- **Vanilla opt-in** — the host-global config sets `per_repo_identity_allowed: true`
  and no LifeOS marker directory. Inside a repo, the repo-local
  `<repo>/.claude/ntfy-bus.config.json` (untracked, per-contributor) IS the
  identity; a repo without one resolves to NOTHING (source `none`, empty
  `$NTFY_CONFIG`) and every workflow refuses to act — there is no host-global
  fallback inside a repo. Host-global applies only outside any repo, in
  explicit daemon context (`NTFY_DAEMON_CONTEXT=1`, set by the shipped unit
  templates). Lets one host carry per-repo identities (e.g. one identity per
  repo).

Secrets (NTFY_USERNAME/NTFY_PASSWORD) live in `~/.env` or `~/.claude/.env` and are
referenced by name in the config — never the values. See `config.example.json`
(host-global) and `config.repo-local.example.json` (untracked, per-repo, per-contributor) for the
schemas.

## Hybrid Inbox Read Strategy

CheckInbox prefers the JSONL inbox file when present:

1. If `~/.claude/ntfy-inbox.jsonl` exists → tail and filter by recipient (fast, no HTTP)
2. Else → live HTTP poll against the ntfy endpoint with `?poll=1&since=...`

LifeOS hosts have a systemd watcher writing the JSONL. Vanilla hosts don't — they fall through to HTTP.
