#!/bin/bash
# bin/doctor.sh — host drift probe. Run on any fleet host: is this host's
# bus install healthy and canonical? Read-only; exit 0 = healthy.
set -u
# Portable symlink resolver — keep in sync with bin/check.sh (pre-lib bootstrap).
bus_resolve() {
  local t="$1" d
  while [ -L "$t" ]; do
    d=$(cd -P "$(dirname "$t")" && pwd -P); t=$(readlink "$t")
    case "$t" in /*) ;; *) t="$d/$t" ;; esac
  done
  printf '%s/%s' "$(cd -P "$(dirname "$t")" && pwd -P)" "$(basename "$t")"
}
REPO=$(cd -P "$(dirname "$(bus_resolve "${BASH_SOURCE[0]}")")/.." && pwd -P)
SKILL_LINK="$HOME/.claude/skills/ntfy-bus"
warn=0
ok()   { printf 'ok    %s\n' "$*"; }
bad()  { printf 'DRIFT %s\n' "$*"; warn=1; }
# A finding worth acting on that must not fail the run (exit stays healthy).
note() { printf 'warn  %s\n' "$*"; }

# 1. skill path resolves into this repo
if [ -e "$SKILL_LINK/SKILL.md" ]; then
  real=$(bus_resolve "$SKILL_LINK/SKILL.md")
  case "$real" in
    "$REPO"/*) ok "skill path resolves into canonical repo" ;;
    *)         bad "skill path resolves OUTSIDE repo: $real" ;;
  esac
else
  bad "no skill at $SKILL_LINK (symlink missing or dangling)"
fi

# 2. repo clean and current
dirty=$(git -C "$REPO" status --porcelain 2>/dev/null)
[ -z "$dirty" ] && ok "repo clean" || bad "repo has uncommitted changes"
# The clone the skill path links to IS production: every identity on the host
# runs whatever it has checked out (issue #61 — unmerged branches went live for
# seven agents). Develop in a worktree beside it; change this clone via git only.
main_branch=$(git -C "$REPO" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
main_branch=${main_branch#origin/}; main_branch=${main_branch:-main}
branch=$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)
case "$branch" in
  "$main_branch") ok "repo on $main_branch" ;;
  "")             bad "cannot read the repo's checked-out branch" ;;
  HEAD)           bad "repo is on a detached HEAD, not $main_branch — the installed skill runs that commit for every agent on this host; develop in a worktree (git worktree add)" ;;
  *)              bad "repo is on branch $branch, not $main_branch — the installed skill runs that branch for every agent on this host; switch back and develop in a worktree (git worktree add)" ;;
esac
git -C "$REPO" fetch --quiet 2>/dev/null
if git -C "$REPO" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  # BSD `wc -l` PADS its output ("       0"), so a string compare against "0" is
  # false even at zero and macOS hosts report drift while printing a count of
  # zero. Use a numeric compare, which tolerates the padding. (seen on a Darwin
  # host — invisible on GNU coreutils, which does not pad.)
  behind=$(git -C "$REPO" log 'HEAD..@{u}' --oneline 2>/dev/null | wc -l)
  [ "$behind" -eq 0 ] 2>/dev/null && ok "repo current with origin" || bad "repo behind origin by $behind commit(s)"
else
  bad "no upstream configured (detached or upstream-less clone) — cannot verify currency"
fi

# 3. config parses and identity resolves
. "$REPO/skills/ntfy-bus/lib/resolve-config.sh" 2>/dev/null
if [ -f "${NTFY_CONFIG:-}" ] && jq -e '.agent_id' "$NTFY_CONFIG" >/dev/null 2>&1; then
  ok "config parses, identity: $(jq -r .agent_id "$NTFY_CONFIG") (source: ${NTFY_IDENTITY_SOURCE:-?})"
elif [ "${NTFY_IDENTITY_SOURCE:-}" = "none" ]; then
  # "run Setup" cannot fix an unresolved identity (issue #37): the remedy is
  # naming one — a repo cwd, CLAUDE_PROJECT_DIR, or the daemon marker.
  bad "identity UNRESOLVED (source none) — run doctor from inside the identity's repo; daemons set NTFY_DAEMON_CONTEXT=1 in their unit"
else
  bad "config missing/unparseable at ${NTFY_CONFIG:-unresolved} — run the Setup workflow"
fi

# 3b. host class, and what produced it (issue #46). The classification decides
# whether the identity lock can ever be lifted, and it used to be silent — a
# wrong answer looked identical to a right one. Asked of the lib, never probed
# inline here. A missing function means a stale/broken lib: say so, because
# "vanilla" printed by default would be the exact silent wrong answer.
if type ntfy_host_class >/dev/null 2>&1 && type ntfy_lifeos_marker >/dev/null 2>&1 \
   && type ntfy_lock_reason >/dev/null 2>&1; then
  if marker=$(ntfy_lifeos_marker); then
    ok "host class: lifeos (marker: ~/.claude/$marker/) — host-locked, always"
    # The marker wins, so this flag is inert — but it means the host opted
    # into per-repo identity while it was misclassified, and any repo-local
    # identities it grew are now (correctly) ignored. DRIFT, not a note: the
    # per-repo pollers and wakers built on those identities are now refusing
    # or running as the host agent, and this line is the only place that says
    # why.
    if [ "$(jq -r '.per_repo_identity_allowed // false' "${NTFY_HOME:-$HOME}/.claude/ntfy-bus.config.json" 2>/dev/null)" = "true" ]; then
      bad "host-global config sets per_repo_identity_allowed: true on a LifeOS host — IGNORED (the marker wins). Repo-local identity configs on this host are no longer read: every session and daemon resolves the host-global identity, and a per-repo poller with EXPECT_AGENT now refuses on each run. Set the flag to false, remove per-repo poller units, and make sure the host identity has its own poller."
    fi
  else
    ok "host class: vanilla (no LifeOS marker directory in ~/.claude/) — lock state: $(ntfy_lock_reason)"
  fi
else
  bad "cannot determine host class — resolver lib missing or stale at $REPO/skills/ntfy-bus/lib/resolve-config.sh"
fi

# 3c. one bus (issue #48). The topic is a bus-wide contract, and a host on the
# wrong one is invisible everywhere else: send returns an id, the poller runs
# clean, a self-sent smoke test round-trips. Two configs on one host naming
# different buses is nearly always a typo, so compare every config the fleet
# lib can see from here (host-global, this repo, its sibling clones). A warn,
# not DRIFT: a host may legitimately sit on two buses, but it should be said.
if . "$REPO/skills/ntfy-bus/lib/fleet.sh" 2>/dev/null && type ntfy_fleet_scan >/dev/null 2>&1; then
  fleet_scan=$(ntfy_fleet_scan "$(git rev-parse --show-toplevel 2>/dev/null)")
  if [ -n "$fleet_scan" ]; then
    n_cfg=$(printf '%s\n' "$fleet_scan" | wc -l | tr -d ' ')
    n_bus=$(printf '%s\n' "$fleet_scan" | cut -f1,2 | sort -u | wc -l | tr -d ' ')
    if [ "$n_bus" = "1" ]; then
      ok "one bus across $n_cfg config(s): $(printf '%s\n' "$fleet_scan" | head -n 1 | cut -f1,2 | tr '\t' ' ')"
    else
      note "configs on this host name $n_bus DIFFERENT buses — one of these identities is probably deaf (endpoint, topic, file):
$(printf '%s\n' "$fleet_scan" | sed 's/^/        /')"
    fi
  fi
else
  bad "cannot load the fleet lib at $REPO/skills/ntfy-bus/lib/fleet.sh — the clone is stale or corrupted"
fi

# 4. shadow scan: known bus-component basenames living outside repo-owned homes.
# Allowlist of legitimately host-local files; everything else matching is drift.
# ~/.local/bin is scanned WITH -L: both symlinked ENTRIES (a stow-managed shadow
# script) and a symlinked START POINT (a stow-managed ~/.local/bin itself) must
# be followed — without -L, find treats a symlinked root as a symlink, never
# descends, and reports a false all-clear on exactly the tidier dotfiles hosts
# (issue #13). -maxdepth 1 bounds the traversal, so the usual -L cycle concern
# does not apply; a broken symlink is still -type l under -L, so broken-link
# shadows still surface.
# /ntfy alone is the standalone ntfy client binary, not a bus component.
ALLOW='ntfy-bus.config.json|ntfy-inbox.jsonl|.bus-wake.log|.bus-wake.seen-ids|bus-wake-notify.sh|bus-waker.service|ntfy-bus.waker.pid|ntfy-bus.wake.log|ntfy-bus.seen-ids|/ntfy'
shadows=$(find -L "$HOME/.claude/bin" "$HOME/.claude/hooks" "$HOME/.local/bin" -maxdepth 1 \
  \( -type f -o -type l \) \
  \( -name '*bus-wak*' -o -name '*bus-monitor*' -o -name '*ntfy*' \) 2>/dev/null \
  | grep -vE "($ALLOW)$")
if [ -n "$shadows" ]; then
  printf 'DRIFT host-local bus code shadowing canonical (fold in or allowlist):\n%s\n' "$shadows"; warn=1
else
  ok "no host-local shadows of canonical components"
fi

# 5. tracking state of the identity config in the repo doctor is run FROM.
# A tracked .claude/ntfy-bus.config.json ships a live fleet identity to
# everyone who clones — the first clone to run a workflow sends and arms wakers
# AS that agent. check.sh section 7 guards only the canonical repo; identity
# configs live in OTHER repos by design, and this host probe is what reaches
# them (issue #19). git-guarded: outside a work tree there is no tracking state
# to check, and a config there is legitimately just a file (see #9 — the
# not-a-git-repo case is load-bearing on this fleet). Ignore state comes from
# `git check-ignore -v`, not a .gitignore grep: the rule may live in a GLOBAL
# ignore file, which protects this host and NOT a fresh clone — so the
# report names where the rule came from.
cwd_repo=$(git rev-parse --show-toplevel 2>/dev/null) || cwd_repo=""
if [ -n "$cwd_repo" ] && [ -f "$cwd_repo/.claude/ntfy-bus.config.json" ]; then
  rel=".claude/ntfy-bus.config.json"
  if git -C "$cwd_repo" ls-files --error-unmatch "$rel" >/dev/null 2>&1; then
    bad "identity config is TRACKED in $cwd_repo — every clone becomes this agent. Untrack it (git -C \"$cwd_repo\" rm --cached $rel), add an ignore rule, and treat the identity as disclosed to anyone with clone access (rotating the agent name is the conservative move)."
  elif rule=$(git -C "$cwd_repo" check-ignore -v "$rel" 2>/dev/null); then
    ok "identity config untracked + ignored (rule: ${rule%%	*})"
  else
    note "identity config in $cwd_repo is untracked but NOT ignored — one 'git add .' away from tracked. Add $rel to $cwd_repo/.git/info/exclude (instant, this clone) and consider a tracked .gitignore entry (protects every clone)."
  fi
fi

exit "$warn"
