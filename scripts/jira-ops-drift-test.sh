#!/usr/bin/env bash
# jira-ops-drift-test.sh — Drift tests for the duplicated Jira triage helpers.
#
# tracker_list_issue_labels and _jira_own_marked_comments live verbatim in
# four places: scripts/lib/jira-triage-ops.lib.sh and the bundles in
# scripts/pre-triage.sh, scripts/pre-code-jira.sh and scripts/post-triage.sh
# (make script-build inlines the lib into all three; edit the lib or the
# .src.sh files, never a generated .sh). make check-bundle fails when a
# committed bundle drifts from its sources; these tests additionally
# compare the committed copies against the lib directly, so the same
# drift also fails a bare make script-test that skips check-bundle.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FAILURES=0
TMPROOT="$(mktemp -d)"
trap 'rm -rf "${TMPROOT}"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

COPIES=(
  "${ROOT}/scripts/lib/jira-triage-ops.lib.sh"
  "${ROOT}/scripts/pre-triage.sh"
  "${ROOT}/scripts/pre-code-jira.sh"
  "${ROOT}/scripts/post-triage.sh"
)

# extract FILE FUNCTION — print the function's comment block and body: the
# contiguous comment lines above its definition through its closing brace.
# pre-triage.sh and post-triage.sh define tracker_list_issue_labels for
# every forge; the Jira variant is the one whose body calls _jira_api.
extract() {
  awk -v fn="$2" '
    { lines[NR] = $0 }
    END {
      found = 0
      for (i = 1; i <= NR; i++) {
        if (lines[i] !~ "^" fn "\\(\\) \\{") continue
        body = ""
        j = i
        while (j <= NR && lines[j] !~ /^}/) { body = body lines[j] "\n"; j++ }
        if (body !~ /_jira_api/) continue
        b = i - 1
        while (b > 0 && lines[b] ~ /^#/) b--
        for (k = b + 1; k <= j; k++) print lines[k]
        found = 1
        exit
      }
      if (!found) exit 1
    }
  ' "$1"
}

# ---------------------------------------------------------------------------
# 1. Each copy matches the lib, comment block and body.
# ---------------------------------------------------------------------------
for fn in tracker_list_issue_labels _jira_own_marked_comments; do
  ref="${TMPROOT}/lib.${fn}"
  if ! extract "${COPIES[0]}" "${fn}" > "${ref}"; then
    fail "scripts/lib/jira-triage-ops.lib.sh: ${fn} not found"
    continue
  fi
  for file in "${COPIES[@]:1}"; do
    name="$(basename "${file}")"
    out="${TMPROOT}/${name}.${fn}"
    if ! extract "${file}" "${fn}" > "${out}"; then
      fail "${name}: ${fn} not found"
      continue
    fi
    if diff -q "${ref}" "${out}" >/dev/null; then
      pass "${name}: ${fn} matches scripts/lib/jira-triage-ops.lib.sh"
    else
      fail "${name}: ${fn} drifted from scripts/lib/jira-triage-ops.lib.sh"
      diff -u "${ref}" "${out}" || true
    fi
  done
done

if [ "${FAILURES}" -gt 0 ]; then
  echo "${FAILURES} check(s) failed"
  exit 1
fi
echo "All checks passed"
