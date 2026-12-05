#!/usr/bin/env bash
# tests/fleet.sh — lib/fleet.sh, the one place that finds the fleet settings
# (endpoint + topic) already on a host (issues #47, #48).
#
# The topic is a bus-wide contract and a wrong one is invisible downstream, so
# the lib must: find the pair where it already is, name the file it came from,
# report "nothing" honestly for a new fleet, and REFUSE to pick when configs
# on the host disagree.
set -u
. "$(dirname "$0")/lib/harness.sh"
. "$SKILL_ROOT/lib/fleet.sh"

put_cfg() { # DIR ENDPOINT TOPIC — write DIR/.claude/ntfy-bus.config.json
  mkdir -p "$1/.claude"
  jq -n --arg e "$2" --arg t "$3" '{agent_id: "X", endpoint: $e, topic: $t}' \
    > "$1/.claude/ntfy-bus.config.json"
}

echo "F1: host-global config alone -> found, source named"
new_env
out=$(ntfy_fleet_settings ""); rc=$?
assert_eq "rc 0" "0" "$rc"
assert_eq "topic read" "test-bus" "$(jq -r .topic <<<"$out")"
assert_eq "source is the host-global config" "$ROOT/.claude/ntfy-bus.config.json" "$(jq -r .source <<<"$out")"
assert_eq "auth_env copied" "NTFY_USERNAME" "$(jq -r .auth_env.username <<<"$out")"
cleanup

echo "F2: nothing anywhere -> rc 1 (a new fleet), no output"
new_env
rm -f "$ROOT/.claude/ntfy-bus.config.json"
out=$(ntfy_fleet_settings "" 2>&1); rc=$?
assert_eq "rc 1" "1" "$rc"
assert_eq "no output" "" "$out"
cleanup

echo "F3: no host-global, a SIBLING clone carries the fleet -> found there"
new_env
rm -f "$ROOT/.claude/ntfy-bus.config.json"
mkdir -p "$ROOT/src/target"
put_cfg "$ROOT/src/sibling" "https://ntfy.example.net/" "fleet-topic"
out=$(ntfy_fleet_settings "$ROOT/src/target"); rc=$?
assert_eq "rc 0" "0" "$rc"
assert_eq "topic from the sibling" "fleet-topic" "$(jq -r .topic <<<"$out")"
assert_eq "endpoint trailing slash dropped" "https://ntfy.example.net" "$(jq -r .endpoint <<<"$out")"
case "$(jq -r .source <<<"$out")" in
  */src/sibling/.claude/ntfy-bus.config.json) pass "source names the sibling's file" ;;
  *) fail "source names the sibling's file (got: $out)" ;;
esac
assert_eq "default auth_env names when the config has none" "NTFY_PASSWORD" "$(jq -r .auth_env.password <<<"$out")"
cleanup

echo "F4: agreeing configs (slash differences aside) -> one fleet"
new_env
jq '.endpoint = "https://ntfy.example.net" | .topic = "fleet-topic"' "$ROOT/.claude/ntfy-bus.config.json" > "$ROOT/c" \
  && mv "$ROOT/c" "$ROOT/.claude/ntfy-bus.config.json"
put_cfg "$ROOT/src/a" "https://ntfy.example.net/" "fleet-topic"
put_cfg "$ROOT/src/b" "https://ntfy.example.net" "fleet-topic"
assert_eq "three configs scanned" "3" "$(ntfy_fleet_scan "$ROOT/src/a" | wc -l | tr -d ' ')"
out=$(ntfy_fleet_settings "$ROOT/src/a"); rc=$?
assert_eq "rc 0" "0" "$rc"
assert_eq "host-global listed first, so it is the source" "$ROOT/.claude/ntfy-bus.config.json" "$(jq -r .source <<<"$out")"
cleanup

echo "F5: the wrong-bus case (#48) -> rc 2, both buses on stderr, nothing on stdout"
new_env
put_cfg "$ROOT/src/a" "http://127.0.0.1:9/unused" "agent-bus"
err=$(ntfy_fleet_settings "$ROOT/src/a" 2>&1 >/dev/null); rc=$?
out=$(ntfy_fleet_settings "$ROOT/src/a" 2>/dev/null)
assert_eq "rc 2" "2" "$rc"
assert_eq "no settings printed" "" "$out"
case "$err" in
  *test-bus*agent-bus*|*agent-bus*test-bus*) pass "both topics named" ;;
  *) fail "both topics named (got: '$err')" ;;
esac
cleanup

echo "F6: configs missing endpoint/topic, or unparseable, are skipped"
new_env
rm -f "$ROOT/.claude/ntfy-bus.config.json"
mkdir -p "$ROOT/src/a/.claude" "$ROOT/src/b/.claude"
echo '{ "agent_id": "NoFleet" }' > "$ROOT/src/a/.claude/ntfy-bus.config.json"
echo 'not json' > "$ROOT/src/b/.claude/ntfy-bus.config.json"
out=$(ntfy_fleet_settings "$ROOT/src/a" 2>&1); rc=$?
assert_eq "rc 1" "1" "$rc"
cleanup

echo "F7: the hint repo's own config is listed once, not twice"
new_env
put_cfg "$ROOT/src/a" "http://127.0.0.1:9/unused" "test-bus"
assert_eq "two configs, no duplicate" "2" "$(ntfy_fleet_configs "$ROOT/src/a" | wc -l | tr -d ' ')"
cleanup

finish
