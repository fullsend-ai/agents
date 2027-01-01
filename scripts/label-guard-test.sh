#!/usr/bin/env bash
# Shared label guards must reject agent controls while preserving context.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The shared Jira coordination prefixes are reserved only with
# FULLSEND_SHARED_JIRA=1: run this whole file once with it on, then check
# the off case in a fresh shell.
if [[ -z "${LABEL_GUARD_TEST_MODE:-}" ]]; then
  LABEL_GUARD_TEST_MODE=on FULLSEND_SHARED_JIRA=1 bash "${BASH_SOURCE[0]}"
  LABEL_GUARD_TEST_MODE=off FULLSEND_SHARED_JIRA='' bash "${BASH_SOURCE[0]}"
  exit 0
fi

# shellcheck source=lib/label-guard.lib.sh
source "${SCRIPT_DIR}/lib/label-guard.lib.sh"

FAILURES=0
expect_status() {
  local expected="$1" name="$2" actual=0
  shift 2
  "$@" || actual=$?
  if [[ "${actual}" == "${expected}" ]]; then
    echo "PASS: ${name}"
  else
    echo "FAIL: ${name} (expected ${expected}, got ${actual})"
    FAILURES=$((FAILURES + 1))
  fi
}

COORDINATION_LABELS=(candidate:github.com/acme/app lead:gitlab.example.com/group/app
  retry:2 target:github.com/acme/app target:prod force-target:github.com/acme/app)

if [[ "${LABEL_GUARD_TEST_MODE}" == off ]]; then
  # Without shared Jira, the coordination prefixes are ordinary labels.
  for label in "${COORDINATION_LABELS[@]}"; do
    expect_status 1 "shared Jira off: context ${label}" label_is_reserved_or_legacy_control "${label}"
  done
  expect_status 0 "shared Jira off: reserved fs:triage:needs-human" label_is_reserved_or_legacy_control fs:triage:needs-human
  expect_status 0 "shared Jira off: reserved ready-to-code" label_is_reserved_or_legacy_control ready-to-code
  actual=$(label_filter_untrusted_json '["target:github.com/acme/app","lead:x","fs:fix:off","ready-to-code","area/api"]')
  if [[ "${actual}" != '["target:github.com/acme/app","lead:x","area/api"]' ]]; then
    echo "FAIL: shared Jira off: JSON guard keeps coordination labels: ${actual}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: shared Jira off: JSON guard keeps coordination labels"
  fi
  echo ""
  if [[ ${FAILURES} -gt 0 ]]; then
    echo "${FAILURES} test(s) failed"
    exit 1
  fi
  echo "All tests passed (shared Jira off)"
  exit 0
fi

for label in \
  ready-for-triage ready-to-code ready-for-review skip-triage needs-info duplicate blocked \
  triaged question not-planned completed pr-open ready-for-merge \
  requires-manual-review rejected fullsend-no-fix fullsend-fix needs-human \
  code-agent-failed fix-agent-failed meeting-notes bug documentation feature \
  risk/low risk/unknown fullsend-fix-budget/2 \
  fullsend-fix-budget/invalid fs:triage:ready fs:unknown:future \
  fs:triage:needs-human "${COORDINATION_LABELS[@]}"; do
  expect_status 0 "reserved ${label}" label_is_reserved_or_legacy_control "${label}"
  expect_status 0 "reserved uppercase ${label}" label_is_reserved_or_legacy_control "${label^^}"
done
for label in area/api priority:high 'customer requested' enhancement performance security fs-other \
  candidates leader target retryable; do
  expect_status 1 "context ${label}" label_is_reserved_or_legacy_control "${label}"
done
for label in ' leading' 'trailing ' $'\tleading' $'trailing\n' $'\rleading'; do
  expect_status 0 "edge whitespace" label_has_edge_whitespace "${label}"
done
expect_status 1 "internal spaces" label_has_edge_whitespace 'customer requested'
expect_status 0 "double colon" label_has_double_colon 'team::platform'
expect_status 1 "single colon" label_has_double_colon 'team:platform'

actual=$(label_filter_untrusted_json '["area/api","team:platform","customer requested","FS:unknown:future","Target:github.com/acme/app","lead:x","risk/low","ready-to-code","BUG"," leading","trailing\n","team::platform","area/api,fs:fix:off","area/api\nfs:fix:off","\"fs:triage:ready\"",null,1]')
if [[ "${actual}" != '["area/api","team:platform","customer requested"]' ]]; then
  echo "FAIL: JSON guard preserves boundaries: ${actual}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: JSON guard preserves boundaries"
fi

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed (shared Jira on)"
