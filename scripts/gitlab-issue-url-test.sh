#!/usr/bin/env bash
# gitlab-issue-url-test.sh — Test that the GitLab ops libraries accept both
# /-/issues/<iid> and /-/work_items/<iid> issue URLs and extract the same
# project path and issue IID from either form.
#
# Run from the repo root:
#   bash scripts/gitlab-issue-url-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAILURES=0

GL="https://gitlab.com"
export CI_SERVER_HOST="gitlab.com"
unset CI_SERVER_URL

# check NAME EXPECTED LIB SNIPPET
# Sources scripts/lib/LIB in a fresh shell, runs SNIPPET and compares
# "<stdout>|rc=<rc>".
check() {
  local name="$1" expected="$2" lib="$3" snippet="$4" actual
  actual=$(bash -c '
    _gha_sanitize() { printf "%s" "$1"; }
    SCRIPT_DIR="$1"
    # shellcheck disable=SC1090
    source "${SCRIPT_DIR}/lib/$2"
    rc=0
    out=$(eval "$3" 2>/dev/null) || rc=$?
    printf "%s|rc=%s" "${out}" "${rc}"
  ' _ "${SCRIPT_DIR}" "${lib}" "${snippet}")
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL: ${name} — expected '${expected}', got '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${name}"
}

# validate_cases LABEL LIB FN VAR
# FN is the validation function; it reads the URL from VAR.
validate_cases() {
  local label="$1" lib="$2" fn="$3" var="$4" kind
  for kind in issues work_items; do
    check "${label}/${kind}-accepted" "|rc=0" "${lib}" \
      "${var}='${GL}/group/project/-/${kind}/42' ${fn}"
    check "${label}/${kind}-subgroup-accepted" "|rc=0" "${lib}" \
      "${var}='${GL}/group/sub/project/-/${kind}/42' ${fn}"
    check "${label}/${kind}-other-host-rejected" "|rc=1" "${lib}" \
      "${var}='https://gitlab.example.com/group/project/-/${kind}/42' ${fn}"
    check "${label}/${kind}-non-numeric-rejected" "|rc=1" "${lib}" \
      "${var}='${GL}/group/project/-/${kind}/abc' ${fn}"
    check "${label}/${kind}-no-dash-segment-rejected" "|rc=1" "${lib}" \
      "${var}='${GL}/group/project/${kind}/42' ${fn}"
  done
  check "${label}/unknown-resource-rejected" "|rc=1" "${lib}" \
    "${var}='${GL}/group/project/-/work_item/42' ${fn}"
}

# --- Validation ---

validate_cases triage gitlab-triage-ops.lib.sh tracker_validate_issue_url ISSUE_URL
validate_cases code gitlab-code-ops.lib.sh forge_validate_issue_url ISSUE_URL
validate_cases prioritize gitlab-prioritize-ops.lib.sh forge_validate_issue_url ISSUE_URL
validate_cases retro gitlab-retro-ops.lib.sh forge_validate_originating_url ORIGINATING_URL

check "code/work_items-argument-accepted" "|rc=0" gitlab-code-ops.lib.sh \
  "forge_validate_issue_url '${GL}/group/sub/project/-/work_items/42'"
check "code/merge-request-rejected" "|rc=1" gitlab-code-ops.lib.sh \
  "forge_validate_issue_url '${GL}/group/project/-/merge_requests/42'"
check "retro/merge-request-accepted" "|rc=0" gitlab-retro-ops.lib.sh \
  "ORIGINATING_URL='${GL}/group/project/-/merge_requests/42' forge_validate_originating_url"

# --- Parsing ---

for kind in issues work_items; do
  url="${GL}/group/sub/project/-/${kind}/42"

  check "triage/${kind}-parse" "group/sub/project 42|rc=0" gitlab-triage-ops.lib.sh \
    "ISSUE_URL='${url}' tracker_parse_issue_url; echo \"\${REPO} \${ISSUE_NUMBER}\""
  check "code/${kind}-parse" "gitlab.com group/sub/project group%2Fsub%2Fproject 42|rc=0" \
    gitlab-code-ops.lib.sh \
    "forge_parse_issue_url '${url}'; echo \"\${GITLAB_HOST} \${REPO_FULL_NAME} \${REPO_ENCODED} \${ISSUE_NUMBER}\""
  check "code/${kind}-extract-repo" "group/sub/project|rc=0" gitlab-code-ops.lib.sh \
    "forge_extract_repo_from_url '${url}'"
  check "code/${kind}-extract-issue" "42|rc=0" gitlab-code-ops.lib.sh \
    "forge_extract_issue_from_url '${url}'"
  check "prioritize/${kind}-parse" "gitlab.com group/sub/project group%2Fsub%2Fproject 42|rc=0" \
    gitlab-prioritize-ops.lib.sh \
    "ISSUE_URL='${url}' forge_parse_issue_url; echo \"\${GITLAB_HOST} \${REPO} \${REPO_ENCODED} \${ISSUE_NUMBER}\""
  check "retro/${kind}-parse" "gitlab.com group/sub/project 42 issues|rc=0" gitlab-retro-ops.lib.sh \
    "ORIGINATING_URL='${url}' forge_parse_originating_url; echo \"\${GITLAB_HOST} \${ORIGINATING_REPO} \${ORIGINATING_NUMBER} \${ORIGINATING_RESOURCE}\""
done

check "retro/merge-request-parse" "group/sub/project 10 merge_requests|rc=0" gitlab-retro-ops.lib.sh \
  "ORIGINATING_URL='${GL}/group/sub/project/-/merge_requests/10' forge_parse_originating_url; echo \"\${ORIGINATING_REPO} \${ORIGINATING_NUMBER} \${ORIGINATING_RESOURCE}\""

if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
