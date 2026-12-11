# Changelog

All notable changes to ntfy-bus are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/). The project is **beta**: versions
stay 0.x until the fleet declares the surface stable, and minor versions may
change behavior (each such change is called out under **Security** or
**Changed** with its migration note).

The root `VERSION` file is the source of truth; `bin/check.sh` §10 enforces
that it, this file's top entry, and `.claude-plugin/plugin.json` agree.

## [0.3.13] — 2026-12-11

Two bugs in the shipped Send, CheckInbox and Watch commands, found by the
plugin-only install test (#57) against a public ntfy.sh topic.

### Fixed
- **The login is sent only when one is set.** Every documented curl passed
  `-u "${NTFY_USER}:${NTFY_PASS}"`, so with no login configured the server got
  an empty login (`-u :`), and ntfy.sh answers that with a 401 even on an open
  topic. The Send, CheckInbox, Watch and Setup smoke-test snippets (and the
  README copies) now build the login into `"$@"` only when a user or password
  is set. A token-only login (empty user, token as password) still goes out.
- **A refused Watch stream is visible.** The Watch tail used `curl -s`, so a
  401 streamed nothing into jq and exited 0, which looks like a quiet bus. It
  now uses `-sS -f` with `pipefail`, prints curl's error and a "Watch stopped"
  line, and exits non-zero. Send and CheckInbox also use `-sS -f`, so a
  refused send or read is an error rather than an error JSON or an empty list.
- **Watch no longer holds messages back.** Its curl lacked `-N`, so live
  messages sat in curl's buffer (0 of 2 shown in the test; 2 of 2 with `-N`).
  It also passes `--unbuffered` to jq, for the same reason when Watch's output
  goes to a pipe.

- **CheckInbox's HTTP path shows its filter.** Step 3b said to filter
  "identically to Step 3a", whose command reads a local file, so an agent had
  to rewrite the command. Step 3b now shows the whole pipe: the poll into the
  same `lib/routing.sh` matcher.

### Added
- `tests/workflow-login.sh`: runs the snippets from the docs against a fake
  curl, with and without a login, and checks `-N` and the refused-stream case.

## [0.3.12] — 2026-12-05

Docs for the plugin-only install, ahead of the real-install test in #57.

### Fixed
- **README: a plugin install copies the whole repo, not just the skill.**
  The marketplace entry's `source` is `./`, so Claude Code copies the repo
  root into `~/.claude/plugins/cache/cadentdev/ntfy-bus/<version>/`. Repo-root
  `bin/` is therefore present on a plugin install, but at a path that moves
  on every update, so it stays clone-only in practice. `marketplace.json` is
  unchanged.

### Added
- **`SKILL.md` shows `${CLAUDE_SKILL_DIR}`** under "Finding the skill
  directory". Claude Code substitutes it with the skill's own directory, which
  on a plugin install is the `NTFY_SKILL_DIR` value. The `Base directory`
  line stays the rule until #57 confirms the substitution.

## [0.3.11] — 2026-12-05

Onboarding reads the bus it joins instead of asking for it, and a host-locked
host can now be onboarded with one command.

### Fixed
- **Setup no longer suggests `agent-bus` as the topic** (#48). The topic is a
  bus-wide contract, and a host on the wrong one stays green everywhere while
  hearing nothing. Setup Step 2 now reads the endpoint and topic from configs
  already on the host, names the file they came from, and stops if two
  configs disagree. Only a genuinely new fleet chooses a topic, with no
  suggested default. The example configs say `your-fleet-topic`.

### Added
- **`lib/fleet.sh`**, the one place that finds the fleet settings on a host:
  the host-global config, the named repo's config, and its sibling clones'.
  Setup, `bin/onboard.sh` and `bin/doctor.sh` all ask it (#47, #48).
- **`bin/onboard.sh --host <AgentName>`** for host-locked hosts (#47). It
  writes the host-global config (`per_repo_identity_allowed: false`) from the
  fleet settings already on the host, then wires the hook, installs the
  poller and lists the human steps, as the per-repo mode does. It refuses
  when the host's configs disagree, and takes `--endpoint`/`--topic` only
  when nothing on the host names a bus yet. A repo-local request on a locked
  host still refuses, and now points at `--host`.
- **Doctor warns when configs on the host name different buses** (#48), and
  reports the one bus when they agree.

### Changed
- Per-repo `bin/onboard.sh` refuses when a sibling clone names a different
  bus than the host-global config, rather than copying one side of the
  disagreement into a new identity.

## [0.3.10] — 2026-12-05

The durable daemon no longer loses a message to a NUL byte on macOS.

### Fixed
- **The durable daemon reads NUL bytes safely under macOS `/bin/bash` 3.2**
  (#75). Its bare `read` stopped at a NUL: a line that started with NULs (what
  a crash can leave) read as empty and the message was skipped with no
  notice, and a NUL inside a line cut a good message into an `UNREADABLE`
  notice. Both are now delivered whole.

### Changed
- **Both wakers share one inbox line reader**, `bus_complete_lines` in
  `lib/routing.sh`. It now strips NULs and holds back an unfinished last line
  with one `jq -R --unbuffered`, in place of `tr` and a shell loop. `tr`
  buffers when it writes to a pipe, which would have held a followed message
  back, so it could not go in front of the daemon's `tail -F`. Invalid UTF-8
  bytes now reach the routing step as U+FFFD, as that step already read them.
  An unreadable line holding such a byte gets a new ledger key, so the daemon
  may report it once more after the upgrade.

## [0.3.9] — 2026-12-05

The durable daemon reports unreadable inbox lines too.

### Fixed
- **The durable daemon (`bus-waker-daemon.sh`) no longer skips an unreadable
  inbox line in silence** (#69). It handed each line to a bare `jq`: a torn
  line was dropped and the error went only to the daemon's journal. Now it
  reads lines the way the session waker does (#59, #67): each line is read
  through `inbox_objects`, so the good half of a glued line is still
  delivered, and a line that does not parse is reported once, whoever it was
  for, as `UNREADABLE inbox line: <start of the bad part>`, through the
  normal wake-log and notify hook. Its seen-ledger key is
  `unreadable:<cksum of the line>`, so a restart that replays the startup
  window does not report it again.
- **One odd object on a glued line no longer costs the daemon the message
  beside it** (#69 review). Each object is now routed on its own, so an
  object with, say, a non-string title is dropped alone.
- **The daemon's unreadable-line notice folds every control character**, so
  a torn line holding an escape code never reaches the notify hook raw.

### Known limits
- Under macOS `/bin/bash` 3.2 the daemon's `read` still stops at a NUL byte,
  so a line holding one is cut short (reported as unreadable, or skipped if
  it starts with NUL). The session waker strips NULs; the daemon does not
  yet. This was true before 0.3.9 too. Fixed in 0.3.10 (#75).

## [0.3.8] — 2026-12-01

Glued messages are split where they really end.

### Fixed
- **Two good messages glued on one line no longer lose one when a body
  contains `}{`** (#72). The splitter cut the line at every `}{`, including
  inside a body such as `use {{a}}{{b}}` or `${x}{y}`. That message came out
  in unparseable pieces and was lost; since 0.3.7 the line was at least
  reported as unreadable, wrongly, as "never arrived whole". Now a glued
  line is walked once, tracking strings and bracket depth, and cut where
  each object really ends: both messages are delivered and the line is not
  reported. On a damaged line the cuts are trusted only up to the damage;
  from there the old rule runs, so nothing the old rule found is lost. Session waker, CheckInbox and the poller's
  already-captured check all read through the same `inbox_objects`, so all
  three are fixed. This closes the "Known limits" item of 0.3.7.

### Changed
- Glued messages with spaces, tabs or a CR between them (`{...} {...}`)
  are now read. Before, such a line was reported as unreadable.
- A good message with junk after it on the same line (`{...}garbage`) is
  now delivered, and the line is still reported. Before, the message was
  lost with the junk.
- The `UNREADABLE:` notice may show a different stretch of a damaged glued
  line than before, because the line is cut differently. It is still
  reported once: the ledger key is the whole line.

### Upgrade note
- A line of this kind that 0.3.7 already reported stays reported (its
  ledger key is unchanged); the message it lost is delivered on the first
  re-arm if the line is still in the scan window.

## [0.3.7] — 2026-12-01

Two gaps left by the unreadable-line report (0.3.5) are closed.

### Fixed
- **A torn message glued after a good one is now reported** (#67). A line
  like `{good message}{"id":"abc","title":"Ali` used to count as readable,
  because one message came out of it; the torn half vanished with no trace.
  Now the good message is still delivered and the line is also reported as
  unreadable, once: the session waker's `UNREADABLE:` notice shows the start
  of the torn half, and CheckInbox counts the line. `lib/routing.sh` gains
  `line_leftovers` (the text on a line that did not parse);
  `unreadable_line` is true whenever it finds any.
- **CheckInbox no longer counts a line that is still being written** (#68).
  Its count read the last line even with no newline yet, so a check that ran
  mid-append could print a false `⚠ 1 unreadable line(s)`. It now holds that
  line back, the same rule the session waker uses. The rule lives in one
  place, `bus_complete_lines` in `lib/routing.sh`, and the waker calls it
  too.

- **A line torn mid-character no longer blinds the scan** (found in review).
  On macOS, the `tr` that strips NULs quit with "Illegal byte sequence" at
  the first invalid UTF-8 byte (a title cut mid-emoji), so the session waker
  saw nothing after that line, on every arm, until it left the scan window:
  no wake for later messages and no `UNREADABLE:` notice. `tr` now runs in
  the C locale and passes the bytes through.

### Known limits
- Two healthy messages glued on one line are still split wrongly when a
  body contains `}{` (say `{{a}}{{b}}`): the first is lost. Before, that
  loss was silent; now the line is reported as unreadable. The splitter
  itself is not fixed here.

### Upgrade note
- A `{good}{torn` line already sitting in a waker's scan window is reported
  once on the first re-arm after upgrading. That is the fix working, not new
  damage.

## [0.3.6] — 2026-12-01

"Armed" now says whether the waker can wake **you**.

### Fixed
- **An orphaned session waker no longer reads as armed** (#66). A waker can
  outlive its session: reparented to PID 1, pidfile kept, alive, and unable
  to wake anyone. Before, the status tool said `ARMED`, the SessionStart hook
  stayed silent, and a re-arm exited 0 with "already armed". Now:
  - `bin/ntfy-waker-status.sh` prints `ORPHANED (pid N)` for it, on the
    first line and in the host table. The durable daemon runs under
    launchd/systemd, so PID 1 is normal for it and it is never called
    orphaned.
  - `hooks/arm-bus-waker.sh` reports the orphan and the `kill` line.
  - A re-arm against an orphan prints `ORPHANED` and **exits 1**, so the
    task reads as a failure. It does not kill the orphan; that is the user's
    call.

### Added
- **`ntfy-waker-status.sh --session-pid PID`** (#66). Run inline from the
  agent's Bash tool with `$PPID`, the first line says `ARMED (pid N) — this
  session` or `— NOT this session`. Without the flag the output is unchanged.
- **"Arm the waker" in SKILL.md**: one check and a table of what to do, so
  arming no longer means reading the waker source.

### Known limits
- "Orphaned" means the waker hangs off PID 1, directly or through the
  wrapper shell it was launched in (the usual shape after a session crash).
  On Linux an orphan may land on a subreaper
  (systemd --user, a container init) instead. Then the hook stays silent
  and the status tool without `--session-pid` still says `ARMED`; only
  `--session-pid $PPID` catches it (`NOT this session`). Tested on macOS
  only; needs a Linux check before relying on it there.

## [0.3.5] — 2026-11-17

An inbox line nobody can read is no longer lost in silence.

### Fixed
- **The session waker reports an unreadable inbox line, once** (#59).
  Since 0.3.3 a line jq cannot parse costs only itself, but it cost itself
  silently, and it may be a message: a torn write, or a title cut mid-emoji
  (a lone `\ud83d` escape, which jq rejects). Now such a line wakes the agent
  with `UNREADABLE: N line(s) in <inbox> …` and the first 120 characters of
  each. It is recorded in the waker's seen ledger under a content key, so the
  next arm does not repeat it. A first arm takes old unreadable lines quietly,
  like any backlog. When it is the only thing found, the summary reads
  `WAKE: 0 messages (0 backlog, 0 new)`. Valid JSON that is not a message
  (`42`, `null`) is still skipped without a notice. A last line with no
  newline yet is left alone until it is complete, so a write in flight is
  never called unreadable. NUL bytes (what a crash can leave) are stripped
  before reading, so macOS's bash 3.2 no longer drops a line led by zeros.
- **The poller re-fetches a message whose earlier write was torn** (#59).
  Its dedup was a substring `grep` for the id, which also matched the torn
  fragment, so the message counted as captured and was never fetched again.
  An id now counts only if a line holding it parses to that message.
- **CheckInbox counts unreadable lines** (#59), in a new "Unreadable lines"
  step, and shows a `⚠` line under the messages when the count is above 0.

### Added
- `unreadable_line` in `lib/routing.sh`: the one definition of "this line
  may be a lost message", shared by the waker and CheckInbox.

## [0.3.4] — 2026-11-11

A running waker says whose it is.

### Changed
- **The session waker puts its identity in its command line** (#45).
  `daemons/ntfy-bus-waker.sh` launched without an argument — the documented
  way — resolves its identity, then re-execs itself once with that identity
  as `$1`. Same pid, so harness tracking, the pidfile, and the wake are
  unchanged. Every identity on a shared-`$HOME` host used to run the
  byte-identical command line, and twice an agent saw another identity's
  waker in `ps`, concluded its own was armed, and sat silently unarmed. Now
  `ps -ax -o pid=,command= | grep 'ntfy-bus-waker.sh Alice$'` is a quick look
  at whether Alice's is up. It is a hint, not proof;
  `bin/ntfy-waker-status.sh` remains the real check. How you launch the waker
  does not change. A waker already running from an older version shows no
  identity until its next re-arm.
- **The waker refuses a name that disagrees with its config** (#45).
  `ntfy-bus-waker.sh Bob` (or `NTFY_WAKER_IDENTITY=Bob`) in a directory whose
  bus config is Alice's used to start: it watched Alice's inbox, called
  itself Bob, and filtered self-sent mail by the wrong name. It now exits
  with a FATAL naming both. **Migration:** launch with no argument, and
  remove any `NTFY_WAKER_IDENTITY` exported for more than one identity. A
  matching name is still accepted, in any letter case; a config with no
  `agent_id` (pre-backfill) still takes the name as given.
- **The arm prompt says how to check later** (#45). `hooks/arm-bus-waker.sh`
  fires only at SessionStart; after the first wake the agent was on its own
  and reached for a bare `ps`. The prompt now names
  `bin/ntfy-waker-status.sh`, shows the identity-specific `ps` line, and says
  that some waker running is not proof that yours is.

## [0.3.3] — 2026-11-11

One bad inbox line, or one odd message id, no longer costs the mail around it.

### Fixed
- **A corrupt line in the inbox JSONL no longer hides every message after
  it** (#52). The in-session waker (`daemons/ntfy-bus-waker.sh`) and
  CheckInbox's JSONL read fed the inbox to one `jq`, which stops at the first
  line it cannot parse; with stderr discarded, everything after that line was
  silently invisible — no wake, nothing listed — until the line scrolled out
  of the scan window (1000 lines for the waker, 200 for CheckInbox). Both now
  read one line at a time through a shared `inbox_objects` def
  (`lib/routing.sh`): a line that is not JSON costs only itself, and two
  objects glued on one line (`{...}{...}`) are both read.
- **The poller no longer stalls behind one bad response line**
  (`daemons/ntfy-poll-to-jsonl.sh`). Same shape: every message after an
  unparseable line was dropped, the saved position stopped short of it, and
  the next poll re-fetched and stopped at the same place.
- **The poller closes a torn line before appending.** An inbox left without a
  final newline (disk full, a kill mid-write) had the next message glued onto
  the fragment, costing both. It now ends the line first and logs that it did.
- **A message id starting with `-` is handled as an id** (#52). `bus_seen`
  (`lib/dedup.sh`) passed the id to `grep` without `--`, so it was read as
  grep options: depending on the id and the grep, the message re-woke on
  every arm or was wrongly treated as seen, and `-e` made grep read the
  caller's stdin, swallowing the rest of that scan. Real ntfy ids are
  alphanumeric; this is hardening.
- **Messages with a missing or empty `.id` are no longer collapsed into one**
  (#52). The session waker keyed a missing id as the literal `null`, and the
  durable daemon keyed an empty id as `""` — either way the first such
  message got through and every later one was suppressed. The daemon also
  printed a non-string id over several lines, which then matched other ids.
  Both now use one shared `msg_key` (`lib/routing.sh`): the `.id`, or
  `time:title` when it is missing or empty. Two id-less messages with the
  same second and the same title are still one message to the ledger.

### Changed
- The waker and CheckInbox read the inbox strictly one line at a time. An
  object pretty-printed over several lines was readable before and is skipped
  now. The poller and the LifeOS watcher both write one object per line.
- **Expect one catch-up wake after upgrading, if it applies to you.** A host
  whose inbox has a corrupt line inside the scan window gets everything that
  was hidden behind it as a single backlog wake on the next arm. Id-less
  messages already in the window re-wake once, under their new key.

### Known limits
- A skipped line is skipped quietly. If it was a real message that `jq`
  cannot parse (a torn write, a lone `\ud800` surrogate escape), nothing says
  so; the raw file is the only record. Tracked in #59.
- A glued line whose pieces contain `}{` inside a string, or a good message
  glued onto a torn fragment already in the file, is not recovered.
- The poller's id dedup is a substring match on the file, so the id inside a
  torn fragment still counts as captured and that message is not re-fetched.

## [0.3.2] — 2026-11-10

Plugin-only installs can run the Workflows.

### Fixed
- **Setup, Send, CheckInbox, and Watch no longer assume the skill is at
  `~/.claude/skills/ntfy-bus/`** (#55). On a plugin-only install that path
  does not exist — the skill lives in the plugin cache — so every Workflow
  stopped at its first line (Setup since 0.3.1, the others before). Snippets
  now look at the stable path first and, only when nothing at all is there,
  in `NTFY_SKILL_DIR`, which the agent sets to the skill's base directory
  (absolute; "Finding the skill directory" in `SKILL.md`). With neither, they
  stop; Setup still never continues as `vanilla`.
  **No change on a host with anything at the stable path** — a working
  install, a broken link, a stale copy: it wins, `NTFY_SKILL_DIR` is not
  read, and a broken install stops exactly as before.

### Changed
- Setup Step 6b wires the BridgeBodyGuard hook only when the hook file exists
  at the stable path, and says `NOT wiring` otherwise. It used to write the
  entry unconditionally; a hook entry naming a missing file fails on every
  Bash call. The plugin cache path is never wired (it moves on every update).
- `bin/check.sh` §12 fails a Workflow code block that spells the lib's fixed
  install path.
- Setup Step 8 skips `bin/doctor.sh` when no clone sits behind the stable
  path, instead of running whatever `bin/doctor.sh` is one directory up; it
  now also follows a relative install symlink correctly.

### Security
- On a plugin-only host the resolver — lock included — is whatever
  `NTFY_SKILL_DIR` names. A host that needs the lock to hold should keep the
  stable path, where the variable is never read (`SKILL.md`, "What this
  trusts").

### Known gaps (plugin-only)
- The durable poller, waker units, cron, statusline segment, and
  BridgeBodyGuard hook still need the stable path. Add a clone + symlink install for those.

## [0.3.1] — 2026-11-10

LifeOS hosts are recognized again.

### Security
- **Host-class detection accepts the current LifeOS marker** (#46). Detection
  looked only for `~/.claude/PAI/`, which current LifeOS no longer creates (it
  creates `~/.claude/LIFEOS/`). Such a host was classed `vanilla`: Setup offered
  it per-repo identity, `bin/onboard.sh` skipped its LifeOS refusal, and once
  `per_repo_identity_allowed: true` was written the read-time lock was off too
  — a cloned repo carrying a tracked identity config could then send as that
  agent. Either marker now counts, and the marker wins over the opt-in flag.
  Anything by a marker's name counts — a directory, a file, or a symlink
  whose target is missing — because a lock should lean locked.
  **Migration:** a LifeOS host that opted into per-repo identity while
  misclassified becomes host-locked on upgrade. What the operator sees:
  - sessions in those repos resolve, send, and arm wakers as the
    **host-global** identity; the repo-local identity configs are no longer
    read;
  - a per-repo poller with `EXPECT_AGENT` refuses on every run (`identity
    guard: resolved '<host>' != expected '<repo agent>'`), so that agent's
    inbox stops growing; one without `EXPECT_AGENT` polls as the host agent;
  - `bin/doctor.sh` reports DRIFT naming the flag.

  To finish the move: set `per_repo_identity_allowed` to `false`, remove the
  per-repo poller units, and make sure the host identity has its own poller.

### Changed
- One predicate, `ntfy_lifeos_marker` (with `ntfy_host_class`) in
  `lib/resolve-config.sh`, now answers "is this a LifeOS host" for the
  resolver, Setup, `bin/onboard.sh`, and `bin/doctor.sh`. `bin/check.sh` §11
  fails a marker path spelled out in shared shell code or in a doc's code
  block (it does not catch a path assembled from parts).
- `ntfy_lock_reason` prints `lifeos-marker` where it printed `pai-marker`.
- Setup asks the lib for the host class in Steps 0, 5, and 6 — each on its
  own, since snippets may run in separate shells — and stops when it cannot
  tell, instead of defaulting to `vanilla`. Setup now needs the skill
  reachable at `~/.claude/skills/ntfy-bus/`, as Send, CheckInbox, and Watch
  already did.
- `bin/doctor.sh` prints the detected host class and the marker (or lock
  state) that produced it.

## [0.3.0] — 2026-11-10

The in-session waker drains instead of single-stepping.

### Changed
- **One wake now retires every addressed, unseen message, and reports a
  count** (#44, #49). The wake line is now a summary followed by dated titles:

  ```
  WAKE: 3 messages (3 backlog, 0 new)
    [2026-11-10] Dana→Gus: first
    [2026-11-10] Dana→ALL: second
    [2026-11-10] Dana→Gus: third
    (backlog = found waiting at arm time, not live arrivals; check the dates — some may already be handled)
  ```

  `backlog` = found by the arm-time gap scan; `new` = landed while the arm was
  live. At most `NTFY_WAKER_LIST_MAX` titles (default 20, newest) are listed;
  the count always covers everything retired, and the overflow line names the
  inbox file and scan window so the unlisted ones can be found. **Migration:** anything that
  parsed `WAKE: <title>` must read the title lines below the summary instead.
  The first line still starts with `WAKE:` and there is still exactly one per
  wake.

### Fixed
- **Silent loss of live traffic** (#49): one arm retired one message, so when
  arrivals outpaced re-arms the remainder stayed queued and never woke anyone.
- **Backlog replayed one agent turn per message** (#44): a re-arm after a long
  unarmed stretch stepped through already-handled mail one arm at a time,
  which read as the waker crashing on startup.

## [0.2.0] — 2026-08-18

The identity-hardening wave: seventeen issues closed via PRs #30–#40,
completing ROADMAP Phase 1 ("close the identity layer").

### Security
- **Unmarked outside-repo resolution now refuses on opt-in hosts** (#9 phase 2,
  #37, PR #40): outside any git work tree, without `NTFY_DAEMON_CONTEXT=1`, the
  resolver returns source `none` instead of silently resolving the host-global
  identity. Host-locked hosts are unaffected by construction (the lock
  short-circuits first) and need no unit edits. **Migration:** daemons on
  opt-in hosts must set `NTFY_DAEMON_CONTEXT=1` in their installed units (the
  shipped systemd/launchd templates already do); cron/interactive runs declare
  identity via a repo cwd or `CLAUDE_PROJECT_DIR`.
- Explicit daemon-context marker introduced, phase 1 warn-and-allow (#9,
  PR #35); all shipped unit templates carry it.
- `Send`/`CheckInbox`/`Watch` now hard-gate on a resolved identity via
  `ntfy_require_config` — an unresolved identity refuses instead of acting
  with empty variables (#8, PR #33); the source-implies-gate pairing is
  enforced by `bin/check.sh` §8 (extended to README snippets in PR #40).
- Waker pidfile claims are atomic (noclobber `O_CREAT|O_EXCL`), eliminating a
  reproduced check-then-write race that let two wakers share one pidfile
  (#29, PR #32).

### Added
- `bin/onboard.sh` — idempotent per-repo onboarding for opt-in hosts: writes
  the untracked repo config from the host's fleet settings, fences it via the
  worktree-safe local exclude *before* writing, wires the BridgeBodyGuard
  hook, installs the scheduler unit, and prints the steps needing a human
  (#21, PR #39).
- `ntfy-waker-status.sh` reports the two waker JOBS distinctly — session waker
  (wake-capable) vs durable daemon (notify-only) — so the healthy pair no
  longer reads as a duplicate; the daemon pidfile is config-declared evidence
  (#27, PR #32).
- Versioning and this changelog: root `VERSION` file as source of truth, with
  a `bin/check.sh` §10 consistency gate across VERSION / CHANGELOG /
  plugin.json (#42).

### Fixed
- Poller: `EXPECT_AGENT` folds case on both sides, so a correctly-resolved
  identity is never refused for capitalization (#5, PR #30).
- Poller: a repo path is required only on hosts where the repo selects
  identity; a stale `NTFY_POLL_REPO` on a locked host logs a cleanup note
  instead of killing capture (#12, PR #30).
- Doctor: shadow scan follows symlinked roots (`find -L`) and flags a tracked
  identity config on any host (#13, #19, PR #31).
- `ntfy-poll-install.sh` ships inside the skill (`skills/ntfy-bus/bin/`), so
  plugin installs carry it and PATH shims resolve (#22, PR #34).
- Source-aware error messages in the waker daemon, waker status, and doctor:
  an unresolved identity names the marker or repo cwd as the remedy instead
  of the wrong "run the Setup workflow" (PR #40).

### Docs
- Setup workflow onboarding rewritten: fence-first config write, host-global
  hook install, honest self-send smoke test, green-doctor finish
  (#23–#26, PR #36).
- README/SKILL.md teach the post-PR#7 identity model; per-machine → per-host
  terminology sweep; Send recipient shape validation documented
  (#3, #10, #18, PR #38).
- Cron recipes declare identity explicitly (`NTFY_DAEMON_CONTEXT=1` or
  `CLAUDE_PROJECT_DIR`) (PR #40).

## [0.1.0] — 2026-08-11

Retroactive baseline: the state of `main` at 23ba08c, before the hardening
wave. Core bus as deployed on the first fleet hosts:

- `SENDER→RECIPIENT:` Title routing with `→ALL` broadcast and pointer-character
  normalization.
- Shared identity resolver (`lib/resolve-config.sh`) with the host-locked
  guard: locked by default, per-repo identity as explicit opt-in.
- Durable capture poller (`ntfy-poll-to-jsonl.sh`), in-session waker,
  durable notify daemon, statusline segment, BridgeBodyGuard hook.
- Workflows: Send, CheckInbox, Watch, Setup.
- Portability/doctrine gate (`bin/check.sh`), host drift probe
  (`bin/doctor.sh`), hermetic test suite.
- Linux `INBOX AGE` fix and waker-status moved into the skill (PRs #16, #20).
