#!/usr/bin/env bash
# pr-review-risk-fallback-test.sh — The risk-assessment failure fallback in
# skills/pr-review/SKILL.md scores Tier 1 alone, and only when Tier 1
# measured the PR. When risk-tier1.sh fails closed (every signal UNKNOWN,
# agents#1227), the block must print nothing and fail, so the review omits
# risk_assessment instead of storing an "elevated" score built on nothing.
#
# The fenced bash block is lifted from the skill and run as written, with a
# stub risk-tier1.sh and the real risk-score.sh under CLAUDE_CONFIG_DIR.
#
# Run from the repo root:
#   bash scripts/pr-review-risk-fallback-test.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

run_test() {
  if [[ "$3" == "$2" ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    echo "  expected: '$2'"
    echo "  actual:   '$3'"
    FAILURES=$((FAILURES + 1))
  fi
}

BLOCK="$(awk '/^\*\*Failure fallback:\*\*/ { found = 1 }
  found && /^```bash$/ { inside = 1; next }
  inside && /^```$/ { exit }
  inside { print }' "${REPO_ROOT}/skills/pr-review/SKILL.md")"
run_test "block-extracted" "1" "$(grep -c 'risk-score.sh' <<< "${BLOCK}" || true)"

SCRIPTS="${WORK}/skills/pr-risk-assessment/scripts"
mkdir -p "${SCRIPTS}"
cp "${REPO_ROOT}/skills/pr-risk-assessment/scripts/risk-score.sh" "${SCRIPTS}/"

# $1 = the Tier 1 lines the stub prints -> "<exit code> <stdout>"
run_fallback() {
  printf '%s\n' "$1" > "${WORK}/tier1.txt"
  printf '#!/usr/bin/env bash\ncat %q\n' "${WORK}/tier1.txt" > "${SCRIPTS}/risk-tier1.sh"
  local out rc=0
  # The block's mktemp writes under /tmp; keep it in the work dir instead
  # (macOS mktemp does not randomise a template with a suffix).
  rm -f "${WORK}"/risk-tier1.*
  out="$(CLAUDE_CONFIG_DIR="${WORK}" bash -c "${BLOCK//\/tmp\//${WORK}/}" 2>/dev/null)" || rc=$?
  echo "${rc} ${out}"
}

UNKNOWN_TIER1='FILES_CHANGED=UNKNOWN
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=UNKNOWN
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN'

MEASURED_TIER1='FILES_CHANGED=2
LINES_CHANGED=30
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=false
TEST_FILE_RATIO=0.50
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false'

result="$(run_fallback "${UNKNOWN_TIER1}")"
run_test "unknown-file-list-scores-nothing" "1" "${result%% *}"
run_test "unknown-file-list-prints-nothing" "" "${result#* }"

result="$(run_fallback "${MEASURED_TIER1}")"
run_test "measured-tier1-exit-0" "0" "${result%% *}"
run_test "measured-tier1-prints-a-score" "true" \
  "$(jq -r '(.score | type) == "number" and (.level | type) == "string"' <<< "${result#* }" 2>/dev/null || echo invalid)"

echo ""
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
