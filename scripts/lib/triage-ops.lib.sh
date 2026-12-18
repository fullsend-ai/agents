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

# Load issues_cli unconditionally before tracker dispatch so bundle-sh.sh
# inlines it at top level for every tracker even though jira-triage-ops.lib.sh
# also sources it for standalone callers.
# shellcheck source=issues-cli.lib.sh
source "${SCRIPT_DIR}/lib/issues-cli.lib.sh"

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

# --- Issue creation and label changes (fullsend CLI) ---
#
# The CLI checks every destination against the effective allowed_targets
# policy. A refused change is reported and the run continues; any other
# failure stays fatal for label changes and is returned to the caller for
# issue creation. Call after tracker_parse_issue_url, with
# ISSUES_CLI_SOURCE_REPO set to REPO.

# Label changes the CLI refused on the triaged issue, one "- ..." line each.
TRIAGE_DENIED_LABELS=""
# "true" when the last label change was refused.
TRIAGE_LABEL_DENIED=false
# "true" when the last tracker_add_existing_label found no such label in the
# tracker and left the issue unchanged.
TRIAGE_LABEL_SKIPPED=false

# Print the CLI --number of the triaged issue: the numeric suffix of the Jira
# key, or the GitHub/GitLab issue number.
_triage_cli_number() {
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    printf '%s\n' "${JIRA_ISSUE_NUM}"
  else
    printf '%s\n' "${ISSUE_NUMBER}"
  fi
}

# _triage_label_change add|remove LABEL [CLI_ARGS...] — change LABEL on the
# triaged issue, passing CLI_ARGS to the CLI. Returns 0 when the change was
# made, refused (a refusal is logged and recorded in TRIAGE_DENIED_LABELS),
# or skipped by --only-if-exists (TRIAGE_LABEL_SKIPPED), 1 on any other
# failure. Adding a label the issue has, or removing one it lacks, succeeds
# without an update.
_triage_label_change() {
  local verb="$1" label="$2" rc=0
  shift 2
  TRIAGE_LABEL_DENIED=false
  TRIAGE_LABEL_SKIPPED=false
  issues_cli "${verb}-label" --project "${REPO}" --number "$(_triage_cli_number)" \
    --label "${label}" "$@" > /dev/null || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    return 0
  fi
  if [[ "${verb}" == "add" && ${rc} -eq ${ISSUES_CLI_SKIPPED_RC} ]]; then
    # shellcheck disable=SC2034 # read by post-triage after a label change
    TRIAGE_LABEL_SKIPPED=true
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

# tracker_add_label LABEL [DESCRIPTION COLOR] — add LABEL, creating it when
# the tracker does not know it. DESCRIPTION and COLOR (six hex digits) apply
# only when the label is created; Jira labels have neither.
tracker_add_label() {
  local label="$1" description="${2:-}" color="${3:-}"
  local meta_args=()
  [[ -n "${description}" ]] && meta_args+=(--description "${description}")
  [[ -n "${color}" ]] && meta_args+=(--color "${color}")
  _triage_label_change add "${label}" ${meta_args[@]+"${meta_args[@]}"}
}

# tracker_add_existing_label LABEL — add LABEL only when the tracker already
# knows it (a repository, project or group label, or one in use on the Jira
# site). Otherwise the issue is left unchanged and TRIAGE_LABEL_SKIPPED is
# set to "true".
tracker_add_existing_label() {
  _triage_label_change add "$1" --only-if-exists
}

tracker_remove_label() {
  _triage_label_change remove "$1"
}

# --- Label reads and reset (fullsend CLI) ---

# tracker_list_issue_labels — print the triaged issue's labels, one per line,
# in the order `fullsend issues get` lists them. Fails when they cannot be
# read or the CLI returns no labels array.
tracker_list_issue_labels() {
  local issue
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || return 1
  if ! jq -e '.labels | type == "array" and all(.[]; type == "string")' \
      <<<"${issue}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues get returned no labels for issue ${ISSUE_NUMBER}" >&2
    return 1
  fi
  jq -r '.labels[]' <<<"${issue}"
}

# tracker_strip_labels LABEL... — remove each LABEL from the triaged issue, in
# order. A refused or failed removal is reported and the remaining labels are
# still removed; tracker_verify_labels_stripped decides whether the reset
# succeeded.
tracker_strip_labels() {
  local label
  for label in "$@"; do
    tracker_remove_label "${label}" || true
  done
}

# tracker_verify_labels_stripped LABEL... — fail when the triaged issue still
# carries any LABEL (exact match), naming those labels in issue order, or when
# its labels cannot be read.
tracker_verify_labels_stripped() {
  local current_labels current label remaining=""
  current_labels=$(tracker_list_issue_labels) || {
    echo "ERROR: cannot verify label state — fullsend issues get failed" >&2
    return 1
  }
  while IFS= read -r current; do
    [[ -z "${current}" ]] && continue
    for label in "$@"; do
      if [[ "${current}" == "${label}" ]]; then
        remaining="${remaining:+${remaining}, }${current}"
        break
      fi
    done
  done <<< "${current_labels}"
  if [[ -n "${remaining}" ]]; then
    echo "ERROR: triage labels still present after reset: ${remaining}" >&2
    return 1
  fi
}

# --- Components (fullsend CLI) ---
#
# Only Jira has project components. The CLI's component commands exit with
# ISSUES_CLI_UNSUPPORTED_RC, sending no request, on GitHub and GitLab, so the
# same calls run on every tracker.

# Outcome of the last tracker_change_component: "changed", "denied" or
# "unsupported".
TRIAGE_COMPONENT_RESULT=""

# tracker_check_components — check that the tracker has project components by
# listing the triaged issue's project components (output discarded). Returns
# 0 when it does, ISSUES_CLI_UNSUPPORTED_RC when the tracker has none, and
# another non-zero status when they cannot be read.
tracker_check_components() {
  issues_cli list-components --project "${REPO}" > /dev/null
}

# tracker_get_components — print the triaged issue's current component names
# as a JSON array. Fails when they cannot be read.
tracker_get_components() {
  local issue
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || return 1
  if ! jq -ce '.components | select(type == "array" and all(.[]; type == "string"))' \
      <<<"${issue}" 2>/dev/null; then
    echo "ERROR: fullsend issues get returned no components for issue ${ISSUE_NUMBER}" >&2
    return 1
  fi
}

# tracker_change_component add|remove COMPONENT — add COMPONENT to the
# triaged issue or remove it, keeping its other components. Sets
# TRIAGE_COMPONENT_RESULT and returns 0 when the change was made, refused by
# allowed_targets or the tracker ("denied", logged), or not supported by the
# tracker ("unsupported"); returns 1 on any other failure.
# shellcheck disable=SC2034 # TRIAGE_COMPONENT_RESULT is read by post-triage
tracker_change_component() {
  local verb="$1" component="$2" rc=0
  TRIAGE_COMPONENT_RESULT=""
  issues_cli "${verb}-component" --project "${REPO}" --number "$(_triage_cli_number)" \
    --component "${component}" > /dev/null || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    TRIAGE_COMPONENT_RESULT="changed"
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_UNSUPPORTED_RC} ]]; then
    TRIAGE_COMPONENT_RESULT="unsupported"
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    TRIAGE_COMPONENT_RESULT="denied"
    echo "::warning::Did not ${verb} component '$(_gha_sanitize "${component}")' on issue $(_gha_sanitize "${ISSUE_NUMBER}"): refused by allowed_targets or the tracker (see stderr for details)"
    return 0
  fi
  echo "ERROR: failed to ${verb} component '${component}' on issue ${ISSUE_NUMBER} (fullsend issues ${verb}-component exited ${rc})" >&2
  return 1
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

# tracker_move_issue TARGET — move the triaged issue to TARGET with
# `fullsend issues move`, and print the CLI's JSON result, which carries the
# destination's dest_number and dest_url. TARGET is owner/repo, the full
# GitLab project path, or a Jira project key. The CLI creates the
# destination, closes the source with a cross-link, and resumes a partly
# finished move from its marker. Returns ISSUES_CLI_DENIED_RC for a
# refused move (either project on Jira), non-zero otherwise on failure.
tracker_move_issue() {
  local target="$1" response rc=0 source
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    source="${ISSUE_NUMBER}"
  else
    source="${REPO}#${ISSUE_NUMBER}"
  fi
  response=$(issues_cli move --source "${source}" --target "${target}") || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    return "${rc}"
  fi
  # Require one result with a single-line link. Preserve URL encoding in
  # the comment; only the Actions log needs _gha_sanitize.
  if ! jq -se 'length == 1 and (.[0] |
      (.dest_number | type == "number") and
      (.dest_url | type == "string" and test("^https?://[^[:space:][:cntrl:]<>]+\\z")))' \
      <<<"${response}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues move returned an invalid destination number or URL for $(_gha_sanitize "${target}")" >&2
    return 1
  fi
  printf '%s\n' "${response}"
}

# tracker_dispatch_triage TARGET NUMBER CREATED_URL — apply fs:triage:ready
# to an issue this run created, so the dispatch shim picks it up:
# issues.opened from a workflow-driven create may not start a new run, while
# issues.labeled does. TARGET and NUMBER are the create's destination and the
# number the CLI returned, not values parsed from CREATED_URL, which is used
# only in messages. Failures are non-fatal for the caller.
tracker_dispatch_triage() {
  local target="$1" number="$2" created_url="$3" rc=0
  # A label missing from the target (e.g. after a cross-repo split) is
  # created with its dispatch description and color.
  issues_cli add-label --project "${target}" --number "${number}" \
    --label "fs:triage:ready" \
    --description "Triggers triage agent dispatch" --color "0E8A16" > /dev/null || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    echo "::warning::fs:triage:ready was not added to $(_gha_sanitize "${created_url}"): refused by allowed_targets or the tracker" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "::warning::Failed to add fs:triage:ready label to $(_gha_sanitize "${created_url}")" >&2
    return 1
  fi
}

# --- Comments (fullsend CLI) ---
#
# `fullsend issues post-comment` posts on every tracker, converting Markdown
# to ADF for Jira. Every call adds a new comment at the end of the thread;
# nothing is edited in place. Call after tracker_parse_issue_url, with
# ISSUES_CLI_SOURCE_REPO set to REPO.

# tracker_post_marked_comment BODY MARKER — post BODY on the triaged issue,
# identified by the hidden MARKER (e.g. "<!-- fullsend:triage-agent -->").
tracker_post_marked_comment() {
  local body="$1" marker="$2"
  printf '%s' "${body}" | issues_cli post-comment --project "${REPO}" \
    --number "$(_triage_cli_number)" --marker "${marker}" --result -
}

# tracker_post_comment BODY — post BODY on the triaged issue. The CLI
# requires a marker; it is scoped to the CI run (GITHUB_RUN_ID survives a
# workflow re-run, CI_PIPELINE_ID a GitLab job retry), so it matches no
# other run's comment even on a CLI release that still edits a marked
# comment in place.
tracker_post_comment() {
  local body="$1" marker stamp
  local run_id="${GITHUB_RUN_ID:-${CI_PIPELINE_ID:-}}"
  if [[ "${run_id}" =~ ^[0-9]+$ ]]; then
    marker="<!-- fullsend:triage-run-${run_id} -->"
  else
    # No CI run ID: a marker unique to this invocation guarantees no prior
    # comment matches it.
    stamp=$(date +%s%N)
    # BSD date without %N support leaves the literal "N" in place, which would
    # make the marker identical for every invocation within the same second.
    # Fall back to a random suffix.
    if [[ "${stamp}" == *N* ]]; then
      stamp="$(date +%s)${RANDOM}${RANDOM}"
    fi
    marker="<!-- fullsend:triage-${stamp} -->"
  fi
  tracker_post_marked_comment "${body}" "${marker}"
}

# triage_find_skip_labels — print each skip label on the issue (#2076), one
# per line in issue order.
# A skip label keeps an issue with a planning process: the built-in
# skip-triage or fs:triage:skip, plus each label in TRIAGE_SKIP_LABELS.
# Returns 0 when the issue carries one, 1 when it carries none, and 2 when
# its labels cannot be read. Call after tracker_parse_issue_url.
triage_find_skip_labels() {
  local found=1
  local issue_labels
  issue_labels=$(tracker_list_issue_labels) || return 2

  local skip_labels=("skip-triage" "fs:triage:skip") extra_labels label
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
        found=0
        break
      fi
    done
  done <<< "${issue_labels}"
  return "${found}"
}

# triage_find_skip_label — print the first skip label on the issue, with
# the return codes of triage_find_skip_labels.
triage_find_skip_label() {
  local labels
  labels="$(triage_find_skip_labels)" || return "$?"
  printf '%s\n' "${labels%%$'\n'*}"
}
