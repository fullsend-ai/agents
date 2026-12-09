#!/usr/bin/env bash
# shellcheck shell=bash
# triage-state-lib-test.sh — Tests for the triage-state libs' input handling
# (fullsend-ai/agents#2042, review round 3).
#
# The state composition reads its text inputs without passing them as jq
# arguments (Linux caps one argv string at 128 KiB, MAX_ARG_STRLEN, and an
# agent comment carrying an issue body can be longer), and a failed
# GET /myself in the Jira state lookup names the OAuth scope it needs.
#
# Run from the repo root:
#   bash scripts/triage-state-lib-test.sh

set -euo pipefail

if [[ "${SCRIPT_TEST_TARGET:-source}" == "bundled" ]]; then
  echo "SKIP: triage-state-lib-test (lib tests skipped in bundled mode)"
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"

FAILURES=0
pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1 — $2"
  FAILURES=$((FAILURES + 1))
}

source "${SCRIPT_DIR}/lib/triage-state.lib.sh"

# A comment over Linux's 128 KiB per-argument limit: pure x's, no line end,
# so the cut in compose falls straight to the character cap.
BIG="$(head -c 140000 /dev/zero | tr '\0' 'x')"

# triage_state_neutralize must escape the marker opener in a comment over
# the argv limit, not fail with "Argument list too long".
if n_out="$(triage_state_neutralize "${BIG}<!-- triage-state-v1:abc -->" 2>&1)"; then
  if [[ "${n_out}" == "${BIG}"*'&lt;!-- triage-state-v1:abc -->' ]]; then
    pass "state-neutralize-oversized-comment"
  else
    fail "state-neutralize-oversized-comment" "expected the marker opener escaped and nothing else: length ${#n_out}"
  fi
else
  fail "state-neutralize-oversized-comment" "rc=$? (an argv limit would fail here): ${n_out:0:200}"
fi

# triage_state_compose must cut a comment over the argv limit to the
# readable cap and keep the lists and the footer.
c_footer=$'\n\n---\n**Next steps:**\n- one'
if c_out="$(triage_state_compose '{"open_causes":[{"cause":"a cause","evidence":"e","verified":true}],"ruled_out":[]}' "${BIG}" "${c_footer}" 2>&1)"; then
  # ${#c_out} counts bytes in a byte-counting locale; the cap is 4000
  # characters, so count codepoints (jq counts characters in any locale).
  c_chars=$(jq -nr --arg s "$c_out" '$s | length')
  if [[ "${c_chars}" -le 4000 ]] && [[ "${c_out}" == *'- a cause'* ]] \
    && [[ "${c_out}" == *'_(Cut to fit the comment limit; the triage state keeps every cause.)_'* ]] \
    && [[ "${c_out}" == *$'**Next steps:**\n- one' ]]; then
    pass "state-compose-oversized-comment"
  else
    fail "state-compose-oversized-comment" "readable text ${c_chars} characters: ${c_out: -200}"
  fi
else
  fail "state-compose-oversized-comment" "rc=$? (an argv limit would fail here): ${c_out:0:200}"
fi

# A failed GET /myself in the Jira state lookup fails with its own error
# naming the read:jira-user scope, not only the generic listing message.
export JIRA_TOKEN="fake-jira-token"
source "${SCRIPT_DIR}/lib/jira-triage-ops.lib.sh"
_jira_api_with_status() {
  echo "Jira API error (HTTP 403): forbidden" >&2
  return 1
}
myself_err="$(mktemp)"
if _jira_own_marked_comments "<!-- fullsend:triage-agent -->" >/dev/null 2>"${myself_err}"; then
  fail "state-jira-myself-failure-names-scope" "expected a failure"
else
  if grep -qF 'cannot resolve the posting account' "${myself_err}" \
    && grep -qF 'read:jira-user' "${myself_err}"; then
    pass "state-jira-myself-failure-names-scope"
  else
    fail "state-jira-myself-failure-names-scope" "expected the error to name the scope: $(cat "${myself_err}")"
  fi
fi
rm -f "${myself_err}"

echo ""
if [ ${FAILURES} -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
