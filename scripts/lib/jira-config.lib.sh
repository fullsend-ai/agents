#!/usr/bin/env bash
# shellcheck shell=bash
# jira-config.lib.sh — Effective Jira connection settings for host-side scripts.
#
# Bundled into the prioritize and retro scripts through their Jira libraries.
# Their host-side Jira REST calls must reach the same gateway and tenant as
# the `fullsend issues` CLI they also shell out to, so the settings are
# resolved the way fullsend resolves its Jira connection
# (config.EntityConfig.JiraConnection): connections.jira, declared explicitly
# or translated from the legacy tracker.jira block. Only that connection uses
# the FULLSEND_JIRA_* credentials; a Jira connection under another name has
# no credential binding, and fullsend refuses it.
#
# Layering follows fullsend's config loader: config.yaml is layered over
# config.base.yaml. connections entries merge by name, and the more specific
# layer replaces a whole entry. tracker is layered as a whole object: a
# missing, null or bare tracker inherits the base. An effective tracker.jira
# cannot be combined with a Jira connection, even from different layers.
#
# Expected env vars:
#   FULLSEND_DIR — .fullsend directory holding config.yaml / config.base.yaml

[[ -n "${JIRA_CONFIG_SH_LOADED:-}" ]] && return 0
JIRA_CONFIG_SH_LOADED=1

# jira_config_value KEY — print the trimmed effective value of the Jira
# connection setting KEY (base_url or api_url). Prints nothing when no layer
# configures a Jira connection or the key is unset. Fails closed (non-zero)
# when a config layer exists but cannot be read (yq missing or a parse
# error), or when the configuration is one fullsend refuses, so calls are
# never routed to the default gateway or past the tenant check by accident.
jira_config_value() {
  local key="$1" dir="${FULLSEND_DIR:-}" cfg json result
  local tracker="null" base_conns="{}" overlay_conns="{}"
  [[ -n "${dir}" ]] || return 0
  [[ -f "${dir}/config.yaml" || -f "${dir}/config.base.yaml" ]] || return 0
  if ! command -v yq &>/dev/null; then
    echo "ERROR: a config file exists under FULLSEND_DIR but yq is not installed — cannot read the Jira connection ${key}" >&2
    return 1
  fi
  # Base first, so the overlay replaces what it sets.
  for cfg in config.base.yaml config.yaml; do
    [[ -f "${dir}/${cfg}" ]] || continue
    json=$(yq -o=json -I=0 '.tracker' "${dir}/${cfg}" 2>/dev/null) || {
      echo "ERROR: failed to parse the Jira connection settings from ${cfg}" >&2
      return 1
    }
    [[ -n "${json}" && "${json}" != "null" ]] && tracker="${json}"
    json=$(yq -o=json -I=0 '.connections // {}' "${dir}/${cfg}" 2>/dev/null) || {
      echo "ERROR: failed to parse the Jira connection settings from ${cfg}" >&2
      return 1
    }
    [[ -n "${json}" ]] || json="{}"
    if [[ "${cfg}" == "config.yaml" ]]; then
      overlay_conns="${json}"
    else
      base_conns="${json}"
    fi
  done
  # Prints "V<value>" or "E<error>".
  result=$(jq -nr --arg key "${key}" --argjson t "${tracker}" \
    --argjson base "${base_conns}" --argjson overlay "${overlay_conns}" '
    def str: if . == null then "" elif type == "string" then . else tostring end;
    if ($base | type) != "object" or ($overlay | type) != "object" then
      "Econnections must be a mapping"
    else
      ($base + $overlay) as $c
      | [$c | to_entries[] | select(.key != "jira" and (.value | type) == "object" and .value.kind == "jira") | .key] as $others
      | if ($t | type) == "object" and ($t | has("jira")) then
          if ($c | has("jira")) or ($others | length) > 0 then
            "Etracker.jira cannot be combined with a Jira connection (connections.\((([$c | keys[] | select(. == "jira")]) + $others) | join(", connections."))): move the tracker.jira settings to connections.jira and remove tracker"
          else
            "V" + ($t.jira | if type == "object" then .[$key] else null end | str)
          end
        elif $c | has("jira") then
          ($c.jira | if type == "object" then . else {} end) as $j
          | ($j.kind | str) as $kind
          | if $kind != "" and $kind != "jira" then
              "Econnections.jira has kind \($kind), not jira"
            else
              "V" + ($j[$key] | str)
            end
        elif ($others | length) > 0 then
          "EJira connection connections.\($others | join(", connections.")) has no credential binding, because only connections.jira uses the FULLSEND_JIRA_* credentials: rename it to jira"
        else
          "V"
        end
    end') || {
    echo "ERROR: failed to resolve the Jira connection ${key} from the config under FULLSEND_DIR" >&2
    return 1
  }
  if [[ "${result}" != V* ]]; then
    echo "ERROR: $(_gha_sanitize "${result#E}")" >&2
    return 1
  fi
  result="${result#V}"
  result="${result#"${result%%[![:space:]]*}"}"
  result="${result%"${result##*[![:space:]]}"}"
  printf '%s' "${result}"
}
