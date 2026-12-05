#!/usr/bin/env bash
# tests/onboard.sh — regression tests for bin/onboard.sh (issue #21).
#
# onboard.sh folds the mechanical half of Setup step 6 into one idempotent
# script: repo-local identity config (fleet settings copied from the
# host-global config), instant fence via .git/info/exclude, host-global
# BridgeBodyGuard wiring, and a printed list of the steps that still need a
# human. It must refuse cleanly on locked hosts (write-time hijack guard) and
# skip cleanly everything already done.
set -u
. "$(dirname "$0")/lib/harness.sh"
ONBOARD="$TESTS_DIR/../bin/onboard.sh"

# Unlocked host + a git repo to onboard. HOME is pointed at the scratch root
# too: onboard writes the host-global settings.json and probes the installed
# skill under the home it is onboarding for. The hook fixture (skill hook file
# + executable bun fallback) exists because onboard refuses to wire a hook
# whose interpreter or file it cannot verify.
onboard_env() {
  new_env
  jq '.per_repo_identity_allowed = true' "$ROOT/.claude/ntfy-bus.config.json" > "$ROOT/c" \
    && mv "$ROOT/c" "$ROOT/.claude/ntfy-bus.config.json"
  mkdir -p "$ROOT/repo"
  git -C "$ROOT/repo" init -q
  mkdir -p "$ROOT/.claude/skills/ntfy-bus/hooks" "$ROOT/.bun/bin"
  touch "$ROOT/.claude/skills/ntfy-bus/hooks/BridgeBodyGuard.hook.ts"
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/.bun/bin/bun" && chmod +x "$ROOT/.bun/bin/bun"
}
run_onboard() { ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" "$@" 2>&1 ); }

echo "O1: locked host (PAI marker) refuses cleanly"
onboard_env
mkdir -p "$ROOT/.claude/PAI"
rc=0; out=$( ( cd "$ROOT/repo"; HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "locked refusal exits 1" "1" "$rc"
case "$out" in
  *"host-locked"*) pass "refusal names the lock" ;;
  *) fail "refusal names the lock (got: '$out')" ;;
esac
[ ! -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] && pass "no identity born on a locked host" \
  || fail "no identity born on a locked host"
cleanup

# Issue #46: current LifeOS has ~/.claude/LIFEOS/ and no PAI dir. onboard_env
# sets the opt-in flag, so before the fix this host sailed through to a write.
echo "O1b: locked host (LIFEOS marker, no PAI dir, opt-in set) refuses cleanly (issue #46)"
onboard_env
mkdir -p "$ROOT/.claude/LIFEOS"
rc=0; out=$( ( cd "$ROOT/repo"; HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "LIFEOS refusal exits 1" "1" "$rc"
case "$out" in
  *"host-locked"*"LIFEOS"*) pass "refusal names the lock and the marker that produced it" ;;
  *) fail "refusal names the lock and the marker that produced it (got: '$out')" ;;
esac
[ ! -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] && pass "no identity born on a LIFEOS-marked host" \
  || fail "no identity born on a LIFEOS-marked host"
cleanup

# The refusal must fail CLOSED when the lib is too old to know the marker
# predicate: run a COPY of bin/ + skills/ with that one function removed.
echo "O1c: lib without the marker predicate -> onboard refuses, writes nothing (issue #46)"
onboard_env
mkdir -p "$ROOT/clone" "$ROOT/.claude/LIFEOS"
cp -R "$TESTS_DIR/../bin" "$TESTS_DIR/../skills" "$ROOT/clone/"
sed -e 's/^ntfy_lifeos_marker()/ntfy_gone_marker()/' -e 's/ntfy_lifeos_marker >/false >/' \
  "$SKILL_ROOT/lib/resolve-config.sh" > "$ROOT/clone/skills/ntfy-bus/lib/resolve-config.sh"
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ROOT/clone/bin/onboard.sh" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "incomplete-lib refusal exits 1" "1" "$rc"
case "$out" in
  *"incomplete"*) pass "refusal says the lib is incomplete" ;;
  *) fail "refusal says the lib is incomplete (got: '$out')" ;;
esac
[ ! -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] && pass "no identity born through an incomplete lib" \
  || fail "no identity born through an incomplete lib"
cleanup

echo "O2: unopted host refuses, pointing at Setup"
onboard_env
jq '.per_repo_identity_allowed = false' "$ROOT/.claude/ntfy-bus.config.json" > "$ROOT/c" \
  && mv "$ROOT/c" "$ROOT/.claude/ntfy-bus.config.json"
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "unopted refusal exits 1" "1" "$rc"
case "$out" in
  *"Setup"*) pass "points at the Setup workflow" ;;
  *) fail "points at the Setup workflow (got: '$out')" ;;
esac
cleanup

echo "O3: fresh onboard writes config + fence + hook wiring, lists human steps"
onboard_env
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "fresh onboard exits 0" "0" "$rc"
cfg="$ROOT/repo/.claude/ntfy-bus.config.json"
assert_eq "repo config carries the identity" "NewAgent" "$(jq -r '.agent_id' "$cfg" 2>/dev/null)"
assert_eq "fleet endpoint copied from host-global" "http://127.0.0.1:9/unused" "$(jq -r '.endpoint' "$cfg" 2>/dev/null)"
assert_eq "inbox is per-identity" "~/.claude/ntfy-inbox.newagent.jsonl" "$(jq -r '.inbox_jsonl' "$cfg" 2>/dev/null)"
assert_true "fence in .git/info/exclude" grep -qxF '.claude/ntfy-bus.config.json' "$ROOT/repo/.git/info/exclude"
assert_true "config is git-ignored" git -C "$ROOT/repo" check-ignore -q .claude/ntfy-bus.config.json
assert_contains "hook wired host-globally" "$ROOT/.claude/settings.json" "BridgeBodyGuard"
case "$out" in
  *"still need a human"*) pass "human-steps section printed" ;;
  *) fail "human-steps section printed (got: '$out')" ;;
esac
case "$out" in
  *".gitignore"*) pass "tracked-fence follow-up listed" ;;
  *) fail "tracked-fence follow-up listed (got: '$out')" ;;
esac
cleanup

echo "O4: re-run is idempotent — skips, never duplicates"
onboard_env
( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" ) >/dev/null 2>&1
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "re-run exits 0" "0" "$rc"
assert_eq "fence not duplicated" "1" "$(grep -cxF '.claude/ntfy-bus.config.json' "$ROOT/repo/.git/info/exclude")"
assert_eq "hook not duplicated" "1" "$(grep -o 'BridgeBodyGuard' "$ROOT/.claude/settings.json" | wc -l | tr -d ' ')"
case "$out" in
  *"skip"*|*"already"*) pass "re-run reports skips" ;;
  *) fail "re-run reports skips (got: '$out')" ;;
esac
cleanup

echo "O5: existing repo config under a DIFFERENT identity refuses"
onboard_env
mkdir -p "$ROOT/repo/.claude"
echo '{ "agent_id": "SomeoneElse" }' > "$ROOT/repo/.claude/ntfy-bus.config.json"
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "identity mismatch exits 1" "1" "$rc"
case "$out" in
  *"SomeoneElse"*) pass "mismatch names the existing identity" ;;
  *) fail "mismatch names the existing identity (got: '$out')" ;;
esac
cleanup

echo "O6: a TRACKED identity config refuses with untrack guidance"
onboard_env
mkdir -p "$ROOT/repo/.claude"
echo '{ "agent_id": "NewAgent" }' > "$ROOT/repo/.claude/ntfy-bus.config.json"
git -C "$ROOT/repo" add .claude/ntfy-bus.config.json
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -qm x
rc=0; out=$( ( HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" NewAgent "$ROOT/repo" 2>&1 ) ) || rc=$?
assert_eq "tracked config exits 1" "1" "$rc"
case "$out" in
  *"rm --cached"*) pass "untrack guidance printed" ;;
  *) fail "untrack guidance printed (got: '$out')" ;;
esac
cleanup

echo "O7: tracked-but-DELETED config refuses BEFORE writing into the tracked path"
onboard_env
mkdir -p "$ROOT/repo/.claude"
echo '{ "agent_id": "NewAgent" }' > "$ROOT/repo/.claude/ntfy-bus.config.json"
git -C "$ROOT/repo" add .claude/ntfy-bus.config.json
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -qm x
rm "$ROOT/repo/.claude/ntfy-bus.config.json"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo") || rc=$?
assert_eq "tracked-deleted exits 1" "1" "$rc"
[ ! -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] \
  && pass "nothing written into the tracked path" \
  || fail "nothing written into the tracked path"
cleanup

echo "O8: linked worktree — the fence lands where git actually reads it"
onboard_env
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$ROOT/repo" worktree add -q "$ROOT/wt" 2>/dev/null
rc=0; out=$(run_onboard NewAgent "$ROOT/wt") || rc=$?
assert_eq "worktree onboard exits 0" "0" "$rc"
assert_true "config ignored inside the worktree" git -C "$ROOT/wt" check-ignore -q .claude/ntfy-bus.config.json
cleanup

echo "O9: a subdirectory target is normalized to the git toplevel"
onboard_env
mkdir -p "$ROOT/repo/src"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo/src") || rc=$?
assert_eq "subdir onboard exits 0" "0" "$rc"
[ -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] && pass "config written at the toplevel" \
  || fail "config written at the toplevel"
[ ! -e "$ROOT/repo/src/.claude" ] && pass "nothing written under the subdirectory" \
  || fail "nothing written under the subdirectory"
cleanup

echo "O10: missing host-global config gets ITS OWN message (not the opt-in one)"
onboard_env
rm -f "$ROOT/.claude/ntfy-bus.config.json"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo") || rc=$?
assert_eq "no-config exits 1" "1" "$rc"
case "$out" in
  *"no host-global config"*) pass "message names the missing config" ;;
  *) fail "message names the missing config (got: '$out')" ;;
esac
cleanup

echo "O11: hostile or reserved agent names refuse before touching anything"
onboard_env
rc=0; out=$(run_onboard 'A/B' "$ROOT/repo") || rc=$?
assert_eq "slash name exits 1" "1" "$rc"
rc=0; out=$(run_onboard ALL "$ROOT/repo") || rc=$?
assert_eq "ALL exits 1" "1" "$rc"
case "$out" in
  *"broadcast"*) pass "ALL refusal names the reservation" ;;
  *) fail "ALL refusal names the reservation (got: '$out')" ;;
esac
cleanup

echo "O12: an incomplete same-name config is refused, not skipped as done"
onboard_env
mkdir -p "$ROOT/repo/.claude"
echo '{ "agent_id": "NewAgent" }' > "$ROOT/repo/.claude/ntfy-bus.config.json"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo") || rc=$?
assert_eq "incomplete config exits 1" "1" "$rc"
case "$out" in
  *"missing required keys"*) pass "incompleteness named" ;;
  *) fail "incompleteness named (got: '$out')" ;;
esac
cleanup

echo "O13: hook is NOT wired when its file or interpreter is unverifiable"
onboard_env
rm -f "$ROOT/.claude/skills/ntfy-bus/hooks/BridgeBodyGuard.hook.ts"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo") || rc=$?
assert_eq "onboard still exits 0" "0" "$rc"
if grep -q 'BridgeBodyGuard' "$ROOT/.claude/settings.json" 2>/dev/null; then
  fail "no broken hook entry written"
else
  pass "no broken hook entry written"
fi
case "$out" in
  *"wire BridgeBodyGuard"*) pass "hook queued as a human step" ;;
  *) fail "hook queued as a human step (got: '$out')" ;;
esac
cleanup

# --- --host mode (issue #47) and fleet discovery (issue #48) -----------------
# A locked host with no config yet: onboard_env minus the host-global config,
# plus the LifeOS marker. Fleet settings live in a sibling clone's config.
host_env() {
  onboard_env
  rm -f "$ROOT/.claude/ntfy-bus.config.json"
  mkdir -p "$ROOT/.claude/LIFEOS" "$ROOT/src/sibling/.claude"
  git -C "$ROOT" init -q "$ROOT/src/here" 2>/dev/null || { mkdir -p "$ROOT/src/here"; git -C "$ROOT/src/here" init -q; }
  jq -n '{agent_id: "Sib", endpoint: "https://ntfy.example.net", topic: "fleet-topic",
          auth_env: {username: "U_NAME", password: "U_PASS"}}' > "$ROOT/src/sibling/.claude/ntfy-bus.config.json"
}

echo "O14: --host on a locked host with no config writes the host config from a sibling's fleet"
host_env
rc=0; out=$(run_onboard --host HostAgent "$ROOT/src/here") || rc=$?
hg="$ROOT/.claude/ntfy-bus.config.json"
assert_eq "--host exits 0" "0" "$rc"
assert_eq "identity written" "HostAgent" "$(jq -r .agent_id "$hg" 2>/dev/null)"
assert_eq "topic recovered, not invented" "fleet-topic" "$(jq -r .topic "$hg" 2>/dev/null)"
assert_eq "auth env names recovered" "U_NAME" "$(jq -r .auth_env.username "$hg" 2>/dev/null)"
assert_eq "host stays locked" "false" "$(jq -r .per_repo_identity_allowed "$hg" 2>/dev/null)"
assert_eq "waker state paths written" "~/.claude/ntfy-bus.seen-ids" "$(jq -r .waker.seen_ids "$hg" 2>/dev/null)"
assert_eq "config is private" "600" "$(stat -c %a "$hg" 2>/dev/null || stat -f %Lp "$hg")"
case "$out" in
  *"sibling/.claude/ntfy-bus.config.json"*) pass "names the file the fleet came from" ;;
  *) fail "names the file the fleet came from (got: '$out')" ;;
esac
[ ! -e "$ROOT/src/here/.claude" ] && pass "no repo-local identity born" || fail "no repo-local identity born"
assert_contains "hook wired" "$ROOT/.claude/settings.json" "BridgeBodyGuard"
case "$out" in
  *"still need a human"*"any Claude session on this host"*) pass "human steps printed, waker not tied to a repo" ;;
  *) fail "human steps printed, waker not tied to a repo (got: '$out')" ;;
esac
echo "O15: --host re-run is idempotent"
rc=0; out=$(run_onboard --host HostAgent "$ROOT/src/here") || rc=$?
assert_eq "re-run exits 0" "0" "$rc"
case "$out" in *"skip  host-global identity config"*) pass "config skipped" ;; *) fail "config skipped (got: '$out')" ;; esac
echo "O16: --host with a DIFFERENT name refuses, naming the existing identity"
rc=0; out=$(run_onboard --host Other) || rc=$?
assert_eq "mismatch exits 1" "1" "$rc"
case "$out" in *"HostAgent"*) pass "existing identity named" ;; *) fail "existing identity named (got: '$out')" ;; esac
echo "O17: the repo-local request on the same locked host still refuses, pointing at --host"
rc=0; out=$(run_onboard NewAgent "$ROOT/src/here") || rc=$?
assert_eq "repo-local refusal exits 1" "1" "$rc"
case "$out" in *"host-locked"*"--host"*) pass "refusal points at --host" ;; *) fail "refusal points at --host (got: '$out')" ;; esac
cleanup

echo "O18: --host with nothing to recover refuses and names what is missing"
host_env
rm -rf "$ROOT/src/sibling"
rc=0; out=$( ( cd "$ROOT"; HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" --host HostAgent 2>&1 ) ) || rc=$?
assert_eq "no-fleet exits 1" "1" "$rc"
case "$out" in *"no fleet settings found"*"--topic"*) pass "refusal names the missing fleet and the new-fleet flags" ;; *) fail "refusal names the missing fleet (got: '$out')" ;; esac
[ ! -f "$ROOT/.claude/ntfy-bus.config.json" ] && pass "no config written" || fail "no config written"
echo "O19: ...and a genuinely new fleet is accepted through the flags"
rc=0; out=$( ( cd "$ROOT"; HOME="$ROOT" NTFY_HOME="$ROOT" bash "$ONBOARD" --host HostAgent --endpoint https://ntfy.example.org/ --topic new-fleet 2>&1 ) ) || rc=$?
assert_eq "new-fleet exits 0" "0" "$rc"
assert_eq "topic from the flag" "new-fleet" "$(jq -r .topic "$ROOT/.claude/ntfy-bus.config.json" 2>/dev/null)"
assert_eq "endpoint slash dropped" "https://ntfy.example.org" "$(jq -r .endpoint "$ROOT/.claude/ntfy-bus.config.json" 2>/dev/null)"
cleanup

echo "O20: --host flags that contradict the fleet on disk refuse (the #48 typo)"
host_env
rc=0; out=$(run_onboard --host HostAgent "$ROOT/src/here" --endpoint https://ntfy.example.net --topic agent-bus) || rc=$?
assert_eq "contradiction exits 1" "1" "$rc"
case "$out" in *"fleet-topic"*"sibling"*) pass "refusal names the fleet and its file" ;; *) fail "refusal names the fleet and its file (got: '$out')" ;; esac
[ ! -f "$ROOT/.claude/ntfy-bus.config.json" ] && pass "no config written" || fail "no config written"
cleanup

echo "O21: --host refuses when configs on the host disagree"
host_env
mkdir -p "$ROOT/src/other/.claude"
jq -n '{agent_id: "Oth", endpoint: "https://ntfy.example.net", topic: "agent-bus"}' > "$ROOT/src/other/.claude/ntfy-bus.config.json"
rc=0; out=$(run_onboard --host HostAgent "$ROOT/src/here") || rc=$?
assert_eq "disagreement exits 1" "1" "$rc"
case "$out" in *"disagree"*"agent-bus"*) pass "both buses listed" ;; *"disagree"*) pass "both buses listed" ;; *) fail "both buses listed (got: '$out')" ;; esac
cleanup

echo "O22: --host on an opted-in host refuses (its host identity is daemon-only)"
onboard_env
rc=0; out=$(run_onboard --host TestAgent) || rc=$?
assert_eq "opted-in --host exits 1" "1" "$rc"
case "$out" in *"opted into per-repo"*) pass "refusal names the opt-in" ;; *) fail "refusal names the opt-in (got: '$out')" ;; esac
cleanup

echo "O23: --endpoint/--topic without --host refuse"
onboard_env
rc=0; out=$(run_onboard NewAgent "$ROOT/repo" --topic x) || rc=$?
assert_eq "repo-mode flags exit 1" "1" "$rc"
cleanup

echo "O24: per-repo onboarding refuses when a sibling clone names a different bus"
onboard_env
mkdir -p "$ROOT/other/.claude"
jq -n '{agent_id: "Oth", endpoint: "http://127.0.0.1:9/unused", topic: "agent-bus"}' > "$ROOT/other/.claude/ntfy-bus.config.json"
rc=0; out=$(run_onboard NewAgent "$ROOT/repo") || rc=$?
assert_eq "disagreement exits 1" "1" "$rc"
[ ! -f "$ROOT/repo/.claude/ntfy-bus.config.json" ] && pass "no repo identity written" || fail "no repo identity written"
cleanup

finish
