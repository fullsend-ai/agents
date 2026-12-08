#!/usr/bin/env bash
# shellcheck shell=bash
# triage-ops.lib.sh — Tracker-dispatch wrapper for triage operations.
#
# Sources the correct tracker-specific ops based on FULLSEND_TRACKER
# (falling back to FULLSEND_FORGE if FULLSEND_TRACKER is unset).
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${TRIAGE_OPS_SH_LOADED:-}" ]] && return 0
TRIAGE_OPS_SH_LOADED=1

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"

case "${FULLSEND_TRACKER:-}" in
  github)
    source "${SCRIPT_DIR}/lib/github-triage-ops.lib.sh"
    ;;
  gitlab)
    source "${SCRIPT_DIR}/lib/gitlab-triage-ops.lib.sh"
    ;;
  jira)
    source "${SCRIPT_DIR}/lib/jira-triage-ops.lib.sh"
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '${FULLSEND_TRACKER:-}' — pass --tracker <github|gitlab|jira> or set FULLSEND_TRACKER" >&2
    exit 1
    ;;
esac

# shellcheck source=issues-cli.lib.sh
source "${SCRIPT_DIR}/lib/issues-cli.lib.sh"

# --- Issue creation and label changes (fullsend CLI) ---
#
# The CLI checks every destination against the effective allowed_targets
# policy. A refused change is reported and the run continues; any other
# failure stays fatal for label changes and is returned to the caller for
# issue creation. Call after tracker_parse_issue_url, with
# ISSUES_CLI_SOURCE_REPO set to REPO.

# Label changes the CLI refused on the triaged issue, one "- ..." line each.
TRIAGE_DENIED_LABELS=""
# "true" when the last tracker_add_label or tracker_remove_label was refused.
TRIAGE_LABEL_DENIED=false

# Print the CLI --number of the triaged issue: the numeric suffix of the Jira
# key, or the GitHub/GitLab issue number.
_triage_cli_number() {
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    printf '%s\n' "${JIRA_ISSUE_NUM}"
  else
    printf '%s\n' "${ISSUE_NUMBER}"
  fi
}

# _triage_label_change add|remove LABEL — change LABEL on the triaged issue.
# Returns 0 when the change was made or refused (a refusal is logged and
# recorded in TRIAGE_DENIED_LABELS), 1 on any other failure. Adding a label
# the issue has, or removing one it lacks, succeeds without an update.
_triage_label_change() {
  local verb="$1" label="$2" rc=0
  TRIAGE_LABEL_DENIED=false
  issues_cli "${verb}-label" --project "${REPO}" --number "$(_triage_cli_number)" \
    --label "${label}" > /dev/null || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    # shellcheck disable=SC2034 # read by post-triage after a label change
    TRIAGE_LABEL_DENIED=true
    echo "::warning::Did not ${verb} label '$(_gha_sanitize "${label}")' on issue $(_gha_sanitize "${ISSUE_NUMBER}"): refused by allowed_targets or the tracker (see stderr for details)"
    TRIAGE_DENIED_LABELS="${TRIAGE_DENIED_LABELS}
- \`${label}\` (${verb})"
    return 0
  fi
  echo "ERROR: failed to ${verb} label '${label}' on issue ${ISSUE_NUMBER} (fullsend issues ${verb}-label exited ${rc})" >&2
  return 1
}

tracker_add_label() {
  _triage_label_change add "$1"
}

tracker_remove_label() {
  _triage_label_change remove "$1"
}

# tracker_create_issue TARGET TITLE BODY — create an issue in TARGET (an
# owner/repo, GitLab project path, or Jira project key) and print the CLI's
# JSON result, which carries the new issue's number and url. Returns
# ISSUES_CLI_DENIED_RC when the destination is refused, non-zero otherwise
# on failure.
tracker_create_issue() {
  local target="$1" title="$2" body="$3" response rc=0
  local type_args=()
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    type_args=(--type "${JIRA_CREATE_ISSUE_TYPE:-Task}")
  fi
  response=$(printf '%s' "${body}" | issues_cli create --project "${target}" \
    ${type_args[@]+"${type_args[@]}"} --title "${title}" --body -) || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    return "${rc}"
  fi
  if ! jq -e '(.number | type == "number") and (.url | type == "string" and length > 0)' \
      <<<"${response}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues create returned no issue number and URL for ${target}" >&2
    return 1
  fi
  printf '%s\n' "${response}"
}

# tracker_dispatch_triage TARGET NUMBER CREATED_URL — apply ready-for-triage
# to an issue this run created, so the dispatch shim picks it up:
# issues.opened from a workflow-driven create may not start a new run, while
# issues.labeled does. TARGET and NUMBER are the create's destination and the
# number the CLI returned, not values parsed from CREATED_URL, which is used
# only in messages. Failures are non-fatal for the caller.
tracker_dispatch_triage() {
  local target="$1" number="$2" created_url="$3"
  local saved_repo="${REPO}" saved_encoded="${REPO_ENCODED:-}" rc=0
  # Give the label its dispatch description and color in the target repo
  # (needed for cross-repo splits); the label change creates it otherwise.
  REPO="${target}"
  REPO_ENCODED=$(printf '%s' "${target}" | jq -sRr @uri)
  tracker_create_label "ready-for-triage" "Triggers triage agent dispatch" "0E8A16"
  REPO="${saved_repo}"
  REPO_ENCODED="${saved_encoded}"
  issues_cli add-label --project "${target}" --number "${number}" \
    --label "ready-for-triage" > /dev/null || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    echo "::warning::ready-for-triage was not added to $(_gha_sanitize "${created_url}"): refused by allowed_targets or the tracker" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "::warning::Failed to add ready-for-triage label to $(_gha_sanitize "${created_url}")" >&2
    return 1
  fi
}

# triage_find_skip_label — print the first skip label on the issue (#2076).
# A skip label keeps an issue with a planning process: the built-in
# skip-triage, plus each label in the comma-separated TRIAGE_SKIP_LABELS.
# Returns 0 when the issue carries one, 1 when it carries none, and 2 when
# its labels cannot be read. Call after tracker_parse_issue_url.
triage_find_skip_label() {
  local issue_labels
  issue_labels=$(tracker_list_issue_labels) || return 2

  local skip_labels=("skip-triage") extra_labels label
  IFS=',' read -ra extra_labels <<< "${TRIAGE_SKIP_LABELS:-}"
  for label in "${extra_labels[@]}"; do
    label="${label#"${label%%[![:space:]]*}"}"
    label="${label%"${label##*[![:space:]]}"}"
    [[ -n "${label}" ]] && skip_labels+=("${label}")
  done

  local current
  while IFS= read -r current; do
    for label in "${skip_labels[@]}"; do
      if [[ -n "${current}" && "${current}" == "${label}" ]]; then
        printf '%s\n' "${current}"
        return 0
      fi
    done
  done <<< "${issue_labels}"
  return 1
}
