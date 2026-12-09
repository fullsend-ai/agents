#!/usr/bin/env bash
# shellcheck shell=bash
# triage-components.lib.sh — Stage the triaged issue's component data for
# the jira-components skill.
#
# Bundled into pre-triage.sh (#2350). The triage sandbox has no fullsend CLI
# access to the tracker, so this runs on the runner, before the sandbox
# exists. It reads the project's components (`fullsend issues
# list-components`) and the issue's current components (`fullsend issues
# get`) through issues_cli (lib/issues-cli.lib.sh), which brings the
# connection, credentials and allowed_targets checks. It writes the result,
# with a status, to ${RUNNER_TEMP}/fullsend-triage-components/components.json.
# harness/triage.yaml copies that file into the sandbox, where
# skills/jira-components reads it. The file holds only tracker data, never
# credentials or configuration.
#
# components.json is one of:
#   {"status":"ok","available":[{"name":"...","description":"..."}],"current":["..."]}
#       Both reads succeeded. "available" is [] when the project defines no
#       components; "description" is present only when set.
#   {"status":"unsupported"}
#       The tracker has no components (CLI exit ISSUES_CLI_UNSUPPORTED_RC);
#       GitHub and GitLab, where no request is sent.
#   {"status":"denied","read":"available"|"current"}
#       The read was refused by allowed_targets or the tracker (CLI exit
#       ISSUES_CLI_DENIED_RC).
#   {"status":"failed","read":"available"|"current"}
#       Any other failure, including output that is not the expected shape.
#
# Expected globals (set by tracker_parse_issue_url and triage-ops.lib.sh):
#   FULLSEND_TRACKER, REPO, ISSUE_NUMBER, JIRA_ISSUE_NUM (Jira),
#   ISSUES_CLI_SOURCE_REPO
#
# Expected env vars:
#   RUNNER_TEMP — runner temp directory (set by GitHub Actions)

[[ -n "${TRIAGE_COMPONENTS_SH_LOADED:-}" ]] && return 0
TRIAGE_COMPONENTS_SH_LOADED=1

# _triage_components_write FILE JQ_FILTER [JQ_ARGS...] — write the status
# document built by JQ_FILTER (jq -n) to FILE. Fails when jq fails.
_triage_components_write() {
  local file="$1" filter="$2"
  shift 2
  jq -nc "$@" "${filter}" > "${file}"
}

# _triage_components_read_failed FILE READ RC [MESSAGE] — log MESSAGE (by
# default the CLI exit status) and write the denied status for READ
# ("available" or "current") when RC is ISSUES_CLI_DENIED_RC, else the
# failed status.
_triage_components_read_failed() {
  local file="$1" read="$2" rc="$3" status=failed
  local message="${4:-fullsend issues exited ${rc}}"
  [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]] && status=denied
  echo "::warning::Cannot read the ${read} components (${message}; status ${status}) — triage will recommend no component changes"
  _triage_components_write "${file}" '{status: $s, read: $r}' --arg s "${status}" --arg r "${read}"
}

# triage_stage_components — write components.json to
# ${RUNNER_TEMP}/fullsend-triage-components. Never fails the run: when the
# file cannot be written, none is left and the skill treats the data as
# unavailable.
triage_stage_components() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "RUNNER_TEMP is not set — no component data staged for triage"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-triage-components"
  local file="${dir}/components.json"
  # A runner that reuses its host could keep an earlier run's file.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the component data directory — no component data staged for triage"
    return 0
  fi

  local rc=0 listed available current issue
  listed=$(issues_cli list-components --project "${REPO}") || rc=$?
  if [[ "${rc}" -eq "${ISSUES_CLI_UNSUPPORTED_RC}" ]]; then
    echo "Components are not supported on the ${FULLSEND_TRACKER} tracker"
    _triage_components_write "${file}" '{status: "unsupported"}' || rm -f "${file}"
    return 0
  fi
  if [[ "${rc}" -ne 0 ]]; then
    _triage_components_read_failed "${file}" available "${rc}" || rm -f "${file}"
    return 0
  fi
  if ! available=$(jq -ce '
      select(type == "array" and all(.[]; type == "object"
        and (.name | type == "string" and length > 0)
        and ((.description // "") | type == "string")))
      | map({name} + (if (.description // "") != "" then {description} else {} end))' \
      <<<"${listed}" 2>/dev/null); then
    _triage_components_read_failed "${file}" available 1 \
      "fullsend issues list-components returned invalid data" || rm -f "${file}"
    return 0
  fi

  rc=0
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    _triage_components_read_failed "${file}" current "${rc}" || rm -f "${file}"
    return 0
  fi
  if ! current=$(jq -ce '.components | select(type == "array" and all(.[]; type == "string"))' \
      <<<"${issue}" 2>/dev/null); then
    _triage_components_read_failed "${file}" current 1 \
      "fullsend issues get returned no components" || rm -f "${file}"
    return 0
  fi

  if ! _triage_components_write "${file}" '{status: "ok", available: $a, current: $c}' \
      --argjson a "${available}" --argjson c "${current}"; then
    echo "::warning::Cannot write the component data — no component data staged for triage"
    rm -f "${file}"
    return 0
  fi
  echo "Components: $(jq -r '.available | length' "${file}") available, $(jq -r '.current | length' "${file}") on the issue"
}
