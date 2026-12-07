#!/usr/bin/env bash
# connection-targets.lib.sh — Cross-repo issue-creation targets from the
# provider-named connection (connections.<provider>.allowed_targets).
#
# Shared by post-triage.sh and post-retro.sh. Requires jq and the
# _gha_sanitize helper from the calling script's ops library.

# shellcheck shell=bash

[[ -n "${CONNECTION_TARGETS_SH_LOADED:-}" ]] && return 0
CONNECTION_TARGETS_SH_LOADED=1

# resolve_connection_targets PROVIDER — apply fullsend's resolution of the
# work-item creation policy to the layers the caller read.
#
# Reads TRACKER_JSON (the effective, whole-object layered tracker mapping)
# and ENTITY_LAYERS (a JSON array of each layer's
# {"connections": ..., "entity_sources": ...}, most specific first).
# Updates TRACKER_JSON and ALLOW_TARGETS_KEY:
#
# - connections merge by name across layers and a more-specific layer
#   replaces the whole entry, so a local entry with an empty (or no)
#   allowed_targets revokes a base grant.
# - Only the connection named after PROVIDER is read. Its allowed_targets
#   are expressed as the equivalent tracker.<PROVIDER> mapping (the inverse
#   of fullsend's legacy tracker translation), so callers apply one policy.
# - fullsend rejects a configuration that combines tracker with entity
#   connections or entity_sources, even across layers, and rejects a
#   malformed provider connection or a non-mapping connections or
#   entity_sources value in any layer, or a non-mapping tracker. All grant no
#   cross-repo targets.
# shellcheck disable=SC2034 # ALLOW_TARGETS_KEY is read by the calling post-script
resolve_connection_targets() {
  local provider="$1" resolution status detail
  resolution=$(jq -c --arg provider "${provider}" --argjson tracker "${TRACKER_JSON}" '
    def merged($key): map(.[$key] | if type == "object" then . else {} end) | reverse | add // {};
    def kind($name):
      (if type == "object" then .kind else null end) as $k
      | if $k == null or $k == "" then
          (if $name | IN("github", "gitlab", "forgejo") then $name else "" end)
        elif ($k | type) == "string" then $k
        else "invalid" end;
    def malformed: any(.[]; any(.connections, .entity_sources; type | IN("null", "object") | not));
    if malformed then
      {status: "invalid", detail: "connections and entity_sources must be mappings in every layer"}
    elif ($tracker | type | IN("null", "object") | not) then
      {status: "invalid", detail: "tracker must be a mapping"}
    else
    merged("connections") as $conns
    | merged("entity_sources") as $sources
    | ([$conns | to_entries[] | .key as $n
        | select(.value | kind($n) | IN("github", "gitlab", "forgejo", "jira"))
        | "connections." + $n]
      + [$sources | keys[] | "entity_sources." + .]) as $entity
    | (if ($tracker | type) == "object"
       then [("github", "gitlab", "jira") | select($tracker[.] != null)]
       else [] end) as $tracker_providers
    | if ($tracker_providers | length) > 0 then
        ([$tracker_providers[] as $p | select($conns | has($p)) | "connections." + $p] + $entity | unique) as $conflicts
        | if ($conflicts | length) > 0
          then {status: "conflict", detail: ($conflicts | join(", "))}
          else {status: "tracker"} end
      elif ($conns | has($provider)) then
        $conns[$provider] as $c
        | ({github: ["orgs", "repos"], gitlab: ["groups", "repos"], jira: ["projects"]}[$provider] // []) as $fields
        | ($c | if type == "object" then .allowed_targets else null end) as $t
        | if ($c | type) != "object" and $c != null then
            {status: "invalid", detail: "the entry must be a mapping"}
          elif ($c | kind($provider)) != $provider then
            {status: "invalid", detail: ("kind must be " + $provider)}
          elif $provider == "jira" and (($c.base_url // "") | type != "string" or . == "") then
            {status: "invalid", detail: "base_url is required for kind: jira"}
          elif $t != null and (($t | type) != "object"
            or any($t | to_entries[];
                 (.key | IN($fields[]) | not)
                 or (.value != null and ((.value | type) != "array" or any(.value[]; type != "string"))))) then
            {status: "invalid", detail: ("allowed_targets accepts only lists of " + ($fields | join(" and ")))}
          else
            {status: "connection", tracker: {($provider): {allowed_targets: ($t // {})}}}
          end
      elif ($entity | length) > 0 then {status: "entity"}
      else {status: "none"} end
    end
  ' <<<"${ENTITY_LAYERS}" 2>/dev/null) || resolution='{"status":"error"}'
  status=$(jq -r '.status' <<<"${resolution}")
  detail=$(jq -r '.detail // ""' <<<"${resolution}")
  case "${status}" in
    tracker | none) ;;
    conflict)
      echo "::warning::tracker cannot be combined with entity-source configuration ($(_gha_sanitize "${detail}")) in the effective configuration — move the tracker settings to connections.${provider} in every layer and remove tracker; cross-repo issue creation disabled"
      TRACKER_JSON="null"
      ;;
    connection)
      TRACKER_JSON=$(jq -c '.tracker' <<<"${resolution}")
      ALLOW_TARGETS_KEY="connections.${provider}.allowed_targets"
      ;;
    entity)
      ALLOW_TARGETS_KEY="connections.${provider}.allowed_targets"
      ;;
    invalid)
      echo "::warning::connections.${provider} is invalid: $(_gha_sanitize "${detail}") — cross-repo issue creation disabled"
      TRACKER_JSON="null"
      ALLOW_TARGETS_KEY="connections.${provider}.allowed_targets"
      ;;
    *)
      echo "::warning::cannot resolve connections.${provider}.allowed_targets from config — cross-repo issue creation disabled"
      TRACKER_JSON="null"
      ;;
  esac
}
