#!/usr/bin/env bash
# jira-ops-drift-test.sh — Drift tests for the duplicated Jira triage helpers.
#
# tracker_list_issue_labels lives verbatim in scripts/lib/triage-ops.lib.sh
# (fullsend CLI) and the bundles scripts/pre-triage.sh and
# scripts/post-triage.sh; _jira_own_marked_comments lives verbatim in
# scripts/lib/jira-triage-ops.lib.sh and all three bundles (make script-build
# inlines the libs into the bundles; edit the lib or the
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

# extract FILE FUNCTION MARKER — print the function's comment block and body:
# the contiguous comment lines above its definition through its closing brace,
# of the definition whose body calls MARKER (the CLI get or the Jira API
# call), so a same-named definition for another forge is not matched.
extract() {
  awk -v fn="$2" -v marker="$3" '
    { lines[NR] = $0 }
    END {
      found = 0
      for (i = 1; i <= NR; i++) {
        if (lines[i] !~ "^" fn "\\(\\) \\{") continue
        body = ""
        j = i
        while (j <= NR && lines[j] !~ /^}/) { body = body lines[j] "\n"; j++ }
        if (body !~ marker) continue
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
# 1. Each copy matches the lib it is inlined from, comment block and body.
# ---------------------------------------------------------------------------
for fn in tracker_list_issue_labels _jira_own_marked_comments; do
  case "${fn}" in
    tracker_list_issue_labels)
      lib="${ROOT}/scripts/lib/triage-ops.lib.sh"
      marker="issues_cli"
      copies=("${ROOT}/scripts/pre-triage.sh" "${ROOT}/scripts/post-triage.sh")
      ;;
    _jira_own_marked_comments)
      lib="${ROOT}/scripts/lib/jira-triage-ops.lib.sh"
      marker="_jira_api"
      copies=("${ROOT}/scripts/pre-triage.sh" \
        "${ROOT}/scripts/pre-code-jira.sh" "${ROOT}/scripts/post-triage.sh")
      ;;
  esac
  libname="scripts/lib/$(basename "${lib}")"
  ref="${TMPROOT}/lib.${fn}"
  if ! extract "${lib}" "${fn}" "${marker}" > "${ref}"; then
    fail "${libname}: ${fn} not found"
    continue
  fi
  for file in "${copies[@]}"; do
    name="$(basename "${file}")"
    out="${TMPROOT}/${name}.${fn}"
    if ! extract "${file}" "${fn}" "${marker}" > "${out}"; then
      fail "${name}: ${fn} not found"
      continue
    fi
    if diff -q "${ref}" "${out}" >/dev/null; then
      pass "${name}: ${fn} matches ${libname}"
    else
      fail "${name}: ${fn} drifted from ${libname}"
      diff -u "${ref}" "${out}" || true
    fi
  done
done

if [ "${FAILURES}" -gt 0 ]; then
  echo "${FAILURES} check(s) failed"
  exit 1
fi
echo "All checks passed"
