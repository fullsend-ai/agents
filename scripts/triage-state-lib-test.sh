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

# Lines inside a fenced code block render as code, inert on every tracker,
# so a closed HTML comment and a balanced <details> fold quoted in one stay
# as written instead of being escaped into &lt; visible text.
fc_in=$'Example template:\n```\n<!-- x -->\n<details><summary>fold</summary>ok</details>\n```\nDone.'
if fc_out="$(triage_state_compose '{"open_causes":[{"cause":"a cause","evidence":"e","verified":true}],"ruled_out":[]}' "${fc_in}" "${c_footer}" 2>&1)"; then
  if [[ "${fc_out}" == *'<!-- x -->'* ]] \
    && [[ "${fc_out}" == *'<details><summary>fold</summary>ok</details>'* ]] \
    && [[ "${fc_out}" != *'&lt;!-- x'* ]] \
    && [[ "${fc_out}" != *'&lt;details><summary>fold'* ]]; then
    pass "state-compose-fenced-code-left-as-written"
  else
    fail "state-compose-fenced-code-left-as-written" "expected the fenced block unchanged: ${fc_out:0:300}"
  fi
else
  fail "state-compose-fenced-code-left-as-written" "rc=$? (an argv limit would fail here): ${fc_out:0:200}"
fi

# An unclosed "<!--" or <details> opener outside a fence would hide or fold
# the lists and "Next steps": every one of them is still escaped.
fo_in=$'Analysis.\n<!-- note to self\n<details>\nstack trace'
if fo_out="$(triage_state_compose '{"open_causes":[{"cause":"a cause","evidence":"e","verified":true}],"ruled_out":[]}' "${fo_in}" "${c_footer}" 2>&1)"; then
  if [[ "${fo_out}" == *'&lt;!-- note to self'* ]] && [[ "${fo_out}" == *'&lt;details>'* ]] \
    && [[ "${fo_out}" != *'<!-- note to self'* ]] && [[ "${fo_out}" != *'<details>'* ]]; then
    pass "state-compose-unclosed-openers-still-escaped"
  else
    fail "state-compose-unclosed-openers-still-escaped" "expected the unclosed openers escaped: ${fo_out:0:300}"
  fi
else
  fail "state-compose-unclosed-openers-still-escaped" "rc=$? (an argv limit would fail here): ${fo_out:0:200}"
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

# An "Other open candidates" entry whose evidence alone busts the state's
# escaped-length cap fails the run with an error that names that entry (its
# evidence is bounded at validation, capped at 4000 characters by the
# triage result schema, but a schematically valid entry can still be too
# big after escaping): the log must point at the evidence, not at the
# cause names. CJK escapes to 6 characters per character, so 12000
# ideographs of names is past the 30000-character cap by themselves.
sufficient_result() {
  jq -cn --argjson open "$1" --argjson ruled "${2:-[]}" '
    {triage_summary: {open_causes: $open, ruled_out: $ruled}}'
}
oc_big_ev="$(jq -nr --argjson n 12000 '"漢" * $n')"
oc_open_big="$(jq -cn --arg e "${oc_big_ev}" \
  '[range(0; 9) | {cause: "cause \(.)", evidence: "e", verified: true}] + [{cause: "Other open candidates", evidence: $e, verified: false}]')"
oc_big_file="$(mktemp)"
printf '%s\n' "$(sufficient_result "${oc_open_big}")" > "${oc_big_file}"
oc_big_err="$(mktemp)"
if triage_state_json "${oc_big_file}" >/dev/null 2>"${oc_big_err}"; then
  fail "state-other-candidates-error-names-entry" "expected the oversized entry to fail the run"
else
  if grep -qF 'does not fit' "${oc_big_err}" \
    && grep -qF 'the "Other open candidates" evidence' "${oc_big_err}"; then
    pass "state-other-candidates-error-names-entry"
  else
    fail "state-other-candidates-error-names-entry" "expected the error to name the overflow entry: $(head -c 300 "${oc_big_err}")"
  fi
fi
rm -f "${oc_big_file}" "${oc_big_err}"

# A state that does not fit for a different reason (too many names for a
# small cap) keeps the plain error: the overflow entry is only named when
# its evidence is what does not fit, and a small entry is not the blocker.
oc_open_small="$(jq -cn --arg e "cache eviction race; DNS TTL drift; clock skew on the runner" \
  '[range(0; 9) | {cause: ("名" * 190 + " \(.)"), evidence: "e", verified: true}] + [{cause: "Other open candidates", evidence: $e, verified: false}]')"
oc_small_file="$(mktemp)"
printf '%s\n' "$(sufficient_result "${oc_open_small}")" > "${oc_small_file}"
oc_small_err="$(mktemp)"
if TRIAGE_STATE_MAX_CHARS=500 triage_state_json "${oc_small_file}" >/dev/null 2>"${oc_small_err}"; then
  fail "state-plain-overflow-error-not-misattributed" "expected the state to fail the run"
else
  if grep -qF 'does not fit 500 characters' "${oc_small_err}" \
    && ! grep -qF 'the "Other open candidates" evidence' "${oc_small_err}"; then
    pass "state-plain-overflow-error-not-misattributed"
  else
    fail "state-plain-overflow-error-not-misattributed" "expected the plain names error without the entry named: $(head -c 300 "${oc_small_err}")"
  fi
fi
rm -f "${oc_small_file}" "${oc_small_err}"

# The schema-capped entry still stores whole when it fits: 4000 characters
# of names (the cap the triage result schema enforces) plus the rest of a
# full result is well inside the 30000-character escaped cap in ASCII.
oc_at_ev="$(jq -nr --argjson n 4000 '"s" * $n')"
oc_open_at="$(jq -cn --arg e "${oc_at_ev}" \
  '[range(0; 9) | {cause: "cause \(.)", evidence: "e", verified: true}] + [{cause: "Other open candidates", evidence: $e, verified: false}]')"
oc_at_file="$(mktemp)"
printf '%s\n' "$(sufficient_result "${oc_open_at}")" > "${oc_at_file}"
if oc_at_out="$(triage_state_json "${oc_at_file}" 2>&1)"; then
  if [[ "$(jq -r '.open_causes[] | select(.cause == "Other open candidates") | .evidence' <<<"${oc_at_out}")" == "${oc_at_ev}" ]]; then
    pass "state-other-candidates-at-schema-cap-stores"
  else
    fail "state-other-candidates-at-schema-cap-stores" "expected the 4000-character evidence stored whole: ${oc_at_out:0:200}"
  fi
else
  fail "state-other-candidates-at-schema-cap-stores" "expected the state to fit at the schema cap: ${oc_at_out:0:200}"
fi
rm -f "${oc_at_file}"

# The schema's if-pattern accepts every whitespace spelling the post-script
# folds (\s+ between the words, so validation bounds each at 4000
# characters), and every spelling normalizes to the exact "Other open
# candidates" name, so a double-spaced entry keeps its evidence whole too
# instead of being cut like an ordinary cause.
oc_ds_ev="$(jq -nr --argjson n 4000 '"s" * $n')"
oc_open_ds="$(jq -cn --arg e "${oc_ds_ev}" \
  '[range(0; 9) | {cause: "cause \(.)", evidence: "e", verified: true}] + [{cause: "Other  open candidates", evidence: $e, verified: false}]')"
oc_ds_file="$(mktemp)"
printf '%s\n' "$(sufficient_result "${oc_open_ds}")" > "${oc_ds_file}"
if oc_ds_out="$(triage_state_json "${oc_ds_file}" 2>&1)"; then
  if [[ "$(jq -r '.open_causes[] | select(.cause == "Other open candidates") | .evidence' <<<"${oc_ds_out}")" == "${oc_ds_ev}" ]]; then
    pass "state-other-candidates-double-space-normalizes"
  else
    fail "state-other-candidates-double-space-normalizes" "expected the double-spaced entry to keep its evidence whole: ${oc_ds_out:0:200}"
  fi
else
  fail "state-other-candidates-double-space-normalizes" "expected the state to fit with the double-spaced entry: ${oc_ds_out:0:200}"
fi
rm -f "${oc_ds_file}"

# A state rich in backslashes stores whole: the cap measures the escaped
# serialisation tojson writes (each \ of the text doubled once there,
# never doubled again), so 8000 backslashes of "Other open candidates"
# evidence — about 16100 characters of the serialisation, and the entry
# whose evidence is never cut to 300 characters, so the fits measure is
# what decides — is well inside the 30000-character cap and must not fire
# the shrink path. The result file is fed straight to the state builder,
# past the schema cap that would trim a validated one.
bs_ev="$(jq -nr --argjson n 4000 '"\\\\" * $n')"
bs_open="$(jq -cn --arg e "${bs_ev}" \
  '[{cause: "Other open candidates", evidence: $e, verified: false}]')"
bs_file="$(mktemp)"
printf '%s\n' "$(sufficient_result "${bs_open}")" > "${bs_file}"
if bs_out="$(triage_state_json "${bs_file}" 2>&1)"; then
  if [[ "$(jq -r '.open_causes[0].evidence' <<<"${bs_out}")" == "${bs_ev}" ]]; then
    pass "state-backslash-rich-evidence-stored-whole"
  else
    fail "state-backslash-rich-evidence-stored-whole" "expected the 8000-backslash evidence stored whole: ${bs_out:0:200}"
  fi
else
  fail "state-backslash-rich-evidence-stored-whole" "expected the state to store: ${bs_out:0:200}"
fi
rm -f "${bs_file}"

echo ""
if [ ${FAILURES} -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
