# shellcheck shell=bash
# lib/fleet.sh — find the fleet settings (endpoint + topic) already on this
# host, so nobody retypes a bus-wide contract (issues #47, #48).
#
# The topic is a bus-wide contract. A host that types the wrong one sends and
# receives perfectly on a topic nobody else listens to: send returns an id,
# the poller runs clean, a self-sent smoke test round-trips, and doctor stays
# green. Retyping a value that is already on disk is where that typo comes
# from. So Setup, bin/onboard.sh and bin/doctor.sh all ask THIS file where the
# fleet settings are, and none of them invents one.
#
# Where it looks (existing, readable files only; each path printed once):
#   1. the host-global config     ~/.claude/ntfy-bus.config.json
#   2. the hint repo's config     <repo>/.claude/ntfy-bus.config.json
#   3. sibling clones' configs    <repo>/../*/.claude/ntfy-bus.config.json
# The hint repo is optional (the first argument of every function here). One
# directory level of siblings only: the scan must stay cheap, and sibling
# clones under one parent are the observed layout.
#
# Functions:
#   ntfy_fleet_configs [repo]   candidate config paths, one per line
#   ntfy_fleet_scan [repo]      "endpoint<TAB>topic<TAB>path" for every
#                               candidate that carries both keys
#   ntfy_fleet_settings [repo]  the ONE fleet those configs agree on, as JSON:
#                               {endpoint, topic, auth_env, source}
#                               return 0 = found and agreed
#                               return 1 = nothing found (a genuinely new fleet)
#                               return 2 = configs DISAGREE — the scan goes to
#                                          stderr; the caller must ask, never pick
#
# Endpoints compare without a trailing slash. Bash + jq only; zsh-safe; no
# baked-in homes. NTFY_HOME overrides $HOME for testing (same contract as
# lib/resolve-config.sh).

_ntfy_fleet_home() { printf '%s' "${NTFY_HOME:-$HOME}"; }

ntfy_fleet_configs() {
  local repo="${1:-}" seen="" f parent
  {
    printf '%s\n' "$(_ntfy_fleet_home)/.claude/ntfy-bus.config.json"
    if [ -n "$repo" ] && [ -d "$repo" ]; then
      repo=$(cd -P "$repo" 2>/dev/null && pwd -P) || repo=""
    else
      repo=""
    fi
    if [ -n "$repo" ]; then
      printf '%s\n' "$repo/.claude/ntfy-bus.config.json"
      parent=$(dirname "$repo")
      # find, not a glob: an unmatched glob is an ERROR in zsh (NOMATCH).
      # Dot-directories are skipped, as a glob would. Sorted for a stable order.
      find "$parent" -mindepth 3 -maxdepth 3 -path "$parent/*/.claude/ntfy-bus.config.json" \
        ! -path "$parent/.*" 2>/dev/null | sort
    fi
  } | while IFS= read -r f; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    case "
$seen
" in *"
$f
"*) continue ;; esac
    seen="$seen
$f"
    printf '%s\n' "$f"
  done
}

ntfy_fleet_scan() {
  local f
  ntfy_fleet_configs "${1:-}" | while IFS= read -r f; do
    jq -r --arg p "$f" '
      select((.endpoint | type) == "string" and (.topic | type) == "string"
             and .endpoint != "" and .topic != "")
      | [(.endpoint | sub("/+$"; "")), .topic, $p] | @tsv' "$f" 2>/dev/null
  done
}

ntfy_fleet_settings() {
  local scan first pairs
  scan=$(ntfy_fleet_scan "${1:-}")
  [ -n "$scan" ] || return 1
  pairs=$(printf '%s\n' "$scan" | cut -f1,2 | sort -u | wc -l | tr -d ' ')
  if [ "$pairs" != "1" ]; then
    echo "ntfy fleet: configs on this host name DIFFERENT buses (endpoint, topic, file):" >&2
    printf '%s\n' "$scan" | sed 's/^/  /' >&2
    return 2
  fi
  first=$(printf '%s\n' "$scan" | head -n 1 | cut -f3)
  # auth_env holds env-var NAMES, a knob with a safe default — not a contract.
  jq -c --arg src "$first" '{
      endpoint: (.endpoint | sub("/+$"; "")),
      topic,
      auth_env: (.auth_env // {username: "NTFY_USERNAME", password: "NTFY_PASSWORD"}),
      source: $src }' "$first"
}
