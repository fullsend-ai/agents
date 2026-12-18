#!/usr/bin/env bash
# Exercise the Scribe forge boundaries, including allowlisted hostile labels.
# Each case intentionally runs in a $(...) subshell so exports and mocks do not
# leak; mock functions are invoked indirectly by the sourced adapters.
# shellcheck disable=SC2030,SC2031,SC2317
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
FAILURES=0
expect_labels() {
  local name="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    echo "PASS: ${name}"
  else
    echo "FAIL: ${name}: expected '${expected}', got '${actual}'"
    FAILURES=$((FAILURES + 1))
  fi
}

attack='["team:platform","area/api","fs:code:ready","FS:unknown:future","ready-for-review","risk/low","fullsend-no-fix","code-agent-failed","bug","meeting-notes","team::platform"," team:platform","area/api ","team:platform,fs:fix:off","team:platform\nfs:fix:off"]'
for forge in github gitlab jira; do
  # Each adapter runs in its own shell so its functions and source guards do
  # not leak into the next forge. The mocks record the actual write payload.
  payload_log=$(mktemp)
  actual=$(
    export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
    export SCRIBE_JIRA_PROJECT="PROJ" FULLSEND_DIR="/unused"
    export SCRIBE_JIRA_LABELS="meeting-notes,fs:scribe:meeting-notes,team:platform,area/api,fs:code:ready,FS:unknown:future,ready-for-review,risk/low,fullsend-no-fix,code-agent-failed,bug,team::platform"
    export GITHUB_SERVER_URL="https://github.com" CI_SERVER_HOST="gitlab.com"
    # shellcheck disable=SC1090
    source "${SCRIPT_DIR}/lib/${forge}-scribe-ops.lib.sh"
    forge_normalize_labels "${attack}" meeting-notes
    forge_normalize_labels '["customer requested","équipe","area/api"]'
    forge_normalize_labels '[]'
    forge_normalize_labels '[]' fs:scribe:meeting-notes
    forge_normalize_labels '[]' fs:fix:off
    if [[ "${forge}" == jira ]]; then
      fullsend() {
        if [[ "$2" == add-label ]]; then printf '%s\n' "$*" >>"${payload_log}"; return; fi
        cat >/dev/null; echo '{"key":"PROJ-1","url":"https://example.atlassian.net/browse/PROJ-1"}'
      }
      jira_auth_fullsend() { local cmd="$1"; shift 3; "${cmd}" "$@"; }
      printf 'Issue body' | tracker_create_issue org/repo Title "${attack}" meeting-notes >/dev/null
    elif [[ "${forge}" == github ]]; then
      gh() { printf '%s\n' "$*" >>"${payload_log}"; echo 'https://github.com/org/repo/issues/1'; }
      printf 'Issue body' | forge_create_issue org/repo Title "${attack}" meeting-notes >/dev/null
    else
      _gitlab_api() { printf '%s\n' "$*" >>"${payload_log}"; echo '{"web_url":"https://gitlab.com/org/repo/-/issues/1"}'; }
      printf 'Issue body' | forge_create_issue org/repo Title "${attack}" meeting-notes >/dev/null
    fi
  )
  # Forge labels retain legitimate spaces and Unicode; Jira keeps its narrower
  # syntax and configured allowlist.
  contextual='customer requested,équipe,area/api'
  [[ "${forge}" == jira ]] && contextual='area/api'
  expected=$(printf 'meeting-notes,team:platform,area/api\n%s\n\nfs:scribe:meeting-notes\n' "${contextual}")
  expect_labels "${forge}/normalization" "${expected}" "${actual}"
  payload=$(cat "${payload_log}")
  rm -f "${payload_log}"
  case "${forge}" in
    github) expected='--label meeting-notes,team:platform,area/api' ;;
    gitlab) expected='labels=meeting-notes,team:platform,area/api' ;;
    jira) expected='--label meeting-notes' ;;
  esac
  if [[ "${payload}" != *"${expected}"* ]] || [[ "${payload}" == *fs:code:ready* || "${payload}" == *risk/low* || "${payload}" == *fullsend-no-fix* ]]; then
    echo "FAIL: ${forge}/write boundary: ${payload}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${forge}/write boundary"
  fi
done

actual=$(
  export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
  export SCRIBE_JIRA_PROJECT="PROJ" SCRIBE_JIRA_LABELS="team:platform,area/api, team-a,team-b "
  # shellcheck source=lib/jira-scribe-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-scribe-ops.lib.sh"
  forge_normalize_labels '["team:platform","area/api","team-a","team-b"," team:platform","area/api "]' meeting-notes
)
expect_labels 'jira/custom allowlist trims operator tokens and rejects padded proposals' 'team:platform,area/api,team-a,team-b' "${actual}"

actual=$(
  export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
  export SCRIBE_JIRA_PROJECT="PROJ" SCRIBE_JIRA_LABELS="fs:scribe:meeting-notes,area/api"
  # shellcheck source=lib/jira-scribe-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-scribe-ops.lib.sh"
  forge_normalize_labels '[]' meeting-notes
)
expect_labels 'jira/canonical allowlist spelling permits legacy provenance' 'meeting-notes' "${actual}"

actual=$(
  export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
  export SCRIBE_JIRA_PROJECT="PROJ" SCRIBE_JIRA_LABELS="meeting-notes,area/api"
  # shellcheck source=lib/jira-scribe-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-scribe-ops.lib.sh"
  forge_normalize_labels '[]' fs:scribe:meeting-notes
)
expect_labels 'jira/legacy allowlist spelling permits canonical provenance' 'fs:scribe:meeting-notes' "${actual}"

actual=$(
  export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
  export SCRIBE_JIRA_PROJECT="PROJ" SCRIBE_JIRA_LABELS="team:platform,area/api"
  # shellcheck source=lib/jira-scribe-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-scribe-ops.lib.sh"
  forge_normalize_labels '[]' meeting-notes
  forge_normalize_labels '[]' fs:scribe:meeting-notes
)
expect_labels 'jira/custom allowlist without either spelling drops provenance' '' "${actual}"

payload_log=$(mktemp)
(
  export JIRA_BASE_URL="https://example.atlassian.net" JIRA_TOKEN="test-token"
  export SCRIBE_JIRA_PROJECT="PROJ" FULLSEND_DIR="/unused" SCRIBE_JIRA_LABELS="meeting-notes,area/api"
  # shellcheck source=lib/jira-scribe-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-scribe-ops.lib.sh"
  fullsend() {
    if [[ "$2" == add-label ]]; then printf '%s\n' "$*" >>"${payload_log}"; return; fi
    cat >/dev/null; echo '{"key":"PROJ-1","url":"https://example.atlassian.net/browse/PROJ-1"}'
  }
  jira_auth_fullsend() { local cmd="$1"; shift 3; "${cmd}" "$@"; }
  printf 'Issue body' | tracker_create_issue org/repo Title '' fs:scribe:meeting-notes >/dev/null
)
if [[ "$(cat "${payload_log}")" == *'--label fs:scribe:meeting-notes'* ]]; then
  echo "PASS: jira/provenance label written when proposed labels are empty"
else
  echo "FAIL: jira/provenance label written when proposed labels are empty: $(cat "${payload_log}")"
  FAILURES=$((FAILURES + 1))
fi
rm -f "${payload_log}"

actual=$(
  export RETRO_MODE=summary_only RETRO_JIRA_LABELS="ready-for-triage,team:platform,area/api,team::platform, team-a,team-b "
  # shellcheck source=lib/jira-retro-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
  _retro_jira_filter_labels '["ready-for-triage","fs:triage:ready","team:platform","area/api","team::platform"," team:platform","area/api ","team-a","team-b"]'
)
expect_labels 'jira/retro one queue spelling and trimmed allowlist' '["ready-for-triage","team:platform","area/api","team-a","team-b"]' "${actual}"

actual=$(
  export RETRO_MODE=summary_only RETRO_JIRA_LABELS="ready-for-triage, team-a"
  # shellcheck source=lib/jira-retro-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
  # post-retro passes the comma-separated operator config as the requested labels.
  _retro_jira_filter_labels "${RETRO_JIRA_LABELS}"
)
expect_labels 'jira/retro trims trusted comma-separated requested labels' '["ready-for-triage","team-a"]' "${actual}"

actual=$(
  export RETRO_MODE=summary_only RETRO_JIRA_LABELS="ready-for-triage, fs:triage:ready "
  # shellcheck source=lib/jira-retro-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
  _retro_jira_filter_labels '["fs:triage:ready","ready-for-triage"]'
)
expect_labels 'jira/retro both queue spellings emit legacy only' '["ready-for-triage"]' "${actual}"

actual=$(
  export RETRO_MODE=summary_only RETRO_JIRA_LABELS="fs:triage:ready"
  # shellcheck source=lib/jira-retro-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
  _retro_jira_filter_labels '["fs:triage:ready"]'
)
expect_labels 'jira/retro canonical-only queue spelling is kept' '["fs:triage:ready"]' "${actual}"

# The collapse runs immediately before the ten-label cap. With the canonical
# spelling first and the legacy one past the cap, the surviving queue label
# has to move up to the first queue position or the cap drops the only label
# that dispatches triage.
actual=$(
  export RETRO_MODE=summary_only RETRO_JIRA_LABELS="fs:triage:ready,c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,ready-for-triage"
  # shellcheck source=lib/jira-retro-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
  _retro_jira_filter_labels "${RETRO_JIRA_LABELS}"
)
expect_labels 'jira/retro queue label survives the collapse-then-cap ordering' \
  '["ready-for-triage","c1","c2","c3","c4","c5","c6","c7","c8","c9"]' "${actual}"

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
