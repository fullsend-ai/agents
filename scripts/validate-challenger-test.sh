#!/usr/bin/env bash
# validate-challenger-test.sh — Tests for
# skills/pr-review/scripts/validate-challenger.sh (pr-review step 6d item 3).
#
# The category table the script reads is drift-checked against every other
# copy (including the challenger.md category lists) by merge-findings-test.sh.
#
# Run from the repo root:
#   bash scripts/validate-challenger-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
VALIDATE="${REPO_ROOT}/skills/pr-review/scripts/validate-challenger.sh"
FAILURES=0

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1"
  [[ $# -lt 3 ]] || { echo "  expected: $2"; echo "  actual:   $3"; }
  FAILURES=$((FAILURES + 1))
}
check() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "$2" "$3"; fi
}

# Write JSON to a fixture file and print its path.
fixture() {
  local path="${TMP}/$1.json"
  printf '%s\n' "$2" > "${path}"
  printf '%s' "${path}"
}

# Run the validator; its stdout lands in ${TMP}/out.json.
run_validate() {
  bash "${VALIDATE}" "$@" > "${TMP}/out.json"
}

out() { jq -c "$1" "${TMP}/out.json"; }

# Assert the run is invalid with exactly one violation containing $2.
expect_violation() {
  local name="$1" needle="$2"
  if [[ "$(out '.valid')" != "false" ]]; then
    fail "${name}" "valid false" "$(out '.')"
  elif [[ "$(out '[.adjudicated, .reappend]')" != "[[],[]]" ]]; then
    fail "${name}" "empty adjudicated and reappend" "$(out '[.adjudicated, .reappend]')"
  elif [[ "$(jq --arg n "${needle}" '[.violations[] | select(contains($n))] | length' "${TMP}/out.json")" == "0" ]]; then
    fail "${name}" "violation containing '${needle}'" "$(out '.violations')"
  else
    pass "${name}"
  fi
}

# The 6a–6c merged set: two challenged lined findings, one challenged
# line-less finding, a low finding, and a withheld sub-agent-failure.
MERGED="$(fixture merged '[
  {"severity":"high","category":"logic-error","file":"a.go","line":10,"description":"nil map write","remediation":"guard the map","actionable":true,"id":"f_aaa","dimension":"correctness"},
  {"severity":"medium","category":"injection-vuln","file":"a.go","line":12,"description":"unquoted shell arg","dimension":"security"},
  {"severity":"medium","category":"missing-doc","file":"README.md","description":"flag undocumented","dimension":"docs-currency"},
  {"severity":"low","category":"naming-convention","file":"b.go","line":3,"description":"camelCase","dimension":"style-conventions"},
  {"severity":"high","category":"sub-agent-failure","file":"N/A","description":"The security sub-agent did not return findings: timeout","actionable":false}]')"

# Identity references for each challenged input.
ID_LOGIC='{"category":"logic-error","file":"a.go","line":10}'
ID_DOC='{"category":"missing-doc","file":"README.md","description":"flag undocumented"}'
ID_NAME='{"category":"naming-convention","file":"b.go","line":3}'
RM_INJECT='{"original_category":"injection-vuln","original_file":"a.go","original_line":12,"removal_reason":"argument is a constant at a.go:4"}'
RM_NAME='{"original_category":"naming-convention","original_file":"b.go","original_line":3,"removal_reason":"repo uses camelCase, see c.go:1"}'
KEPT_LOGIC="{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"nil map write (confirmed)\",\"remediation\":\"guard the map\",\"actionable\":true,\"challenger_action\":\"kept\",\"challenger_reason\":\"map is nil at a.go:9\",\"original_identity\":${ID_LOGIC}}"
KEPT_DOC="{\"severity\":\"medium\",\"category\":\"missing-doc\",\"file\":\"README.md\",\"description\":\"--flag is undocumented\",\"challenger_action\":\"kept\",\"challenger_reason\":\"README has no --flag\",\"original_identity\":${ID_DOC}}"

# ---------------------------------------------------------------------------
# Valid accounting — stripped output shape and withheld re-append
# ---------------------------------------------------------------------------

c="$(fixture valid "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
check "valid-accounting" 'true' "$(out '.valid')"
check "valid-no-violations" '[]' "$(out '.violations')"
check "stripped-output-shape" \
  '[{"severity":"high","category":"logic-error","file":"a.go","line":10,"description":"nil map write (confirmed)","remediation":"guard the map","actionable":true,"id":"f_aaa","dimension":"correctness"},{"severity":"medium","category":"missing-doc","file":"README.md","description":"--flag is undocumented","dimension":"docs-currency"}]' \
  "$(out '.adjudicated')"
check "removed-findings-excluded" '0' "$(out '[.adjudicated[] | select(.category == "injection-vuln")] | length')"
check "sub-agent-failure-reappended-unchanged" \
  '[{"severity":"high","category":"sub-agent-failure","file":"N/A","description":"The security sub-agent did not return findings: timeout","actionable":false}]' \
  "$(out '.reappend')"

# With the size guard, low/info findings are withheld: they come back first,
# then the sub-agent-failure findings, each in merged-set order.
SIZED="$(fixture sized '[
  {"severity":"info","category":"doc-style","file":"z.md","description":"typo","dimension":"style-conventions"},
  {"severity":"low","category":"sub-agent-failure","file":"N/A","description":"challenger-adjacent failure","actionable":false},
  {"severity":"high","category":"logic-error","file":"a.go","line":10,"description":"nil map write","dimension":"correctness"},
  {"severity":"high","category":"sub-agent-failure","file":"N/A","description":"security timeout","actionable":false},
  {"severity":"low","category":"naming-convention","file":"b.go","line":3,"description":"camelCase","dimension":"style-conventions"}]')"
c="$(fixture sized-c "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"nil map write\",\"challenger_action\":\"kept\",\"original_identity\":${ID_LOGIC}}],\"removed_findings\":[]}")"
run_validate --withhold-low-info "${SIZED}" "${c}"
check "withheld-reappend-ordering" '["typo","camelCase","challenger-adjacent failure","security timeout"]' \
  "$(out '[.reappend[].description]')"
check "withheld-low-info-not-challenged" 'true' "$(out '.valid')"
run_validate "${SIZED}" "${c}"
expect_violation "without-size-guard-low-findings-are-challenged" "[naming-convention] b.go:3 is not accounted for"

c="$(fixture empty-c '{"adjudicated_findings":[],"removed_findings":[]}')"
run_validate "$(fixture only-failures '[{"severity":"medium","category":"sub-agent-failure","file":"N/A","description":"x","actionable":false}]')" "${c}"
check "no-challenged-findings-empty-accounting-valid" 'true' "$(out '.valid')"

# Line numbers given as digit strings resolve, and the output line is an integer.
c="$(fixture string-line "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":\"10\",\"description\":\"d\",\"challenger_action\":\"kept\",\"original_identity\":{\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":\"10\"}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
check "digit-string-line-normalized" '[true,10]' "$(out '[.valid, .adjudicated[0].line]')"

# ---------------------------------------------------------------------------
# Partition — every challenged finding accounted for exactly once
# ---------------------------------------------------------------------------

c="$(fixture both "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME},{\"original_category\":\"logic-error\",\"original_file\":\"a.go\",\"original_line\":10,\"removal_reason\":\"dup\"}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "finding-in-both-arrays" "[logic-error] a.go:10 is accounted for 2 times"

c="$(fixture neither "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],\"removed_findings\":[${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "finding-in-neither-array" "[injection-vuln] a.go:12 is not accounted for"

c="$(fixture missing-arrays '{"adjudicated_findings":[]}')"
run_validate "${MERGED}" "${c}"
expect_violation "missing-removed-array" "must be an object with adjudicated_findings and removed_findings arrays"
run_validate "${MERGED}" "$(fixture not-object '[]')"
expect_violation "output-not-an-object" "must be an object"

c="$(fixture withheld-ref "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME},{\"original_category\":\"sub-agent-failure\",\"original_file\":\"N/A\",\"original_description\":\"The security sub-agent did not return findings: timeout\",\"removal_reason\":\"not real\"}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "removal-never-applies-to-withheld" "removed_findings[2]: matches no challenged finding"

# ---------------------------------------------------------------------------
# Identity resolution
# ---------------------------------------------------------------------------

c="$(fixture amended "{\"adjudicated_findings\":[${KEPT_LOGIC},{\"severity\":\"medium\",\"category\":\"missing-doc\",\"file\":\"README.md\",\"description\":\"--flag is undocumented\",\"challenger_action\":\"kept\",\"original_identity\":{\"category\":\"missing-doc\",\"file\":\"README.md\",\"description\":\"--flag is undocumented\"}}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "line-less-identity-mismatch-via-amended-description" "adjudicated_findings[1]: original_identity matches no challenged finding"

c="$(fixture lineless-no-desc "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],\"removed_findings\":[${RM_NAME},{\"original_category\":\"injection-vuln\",\"original_file\":\"a.go\",\"removal_reason\":\"r\"}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "line-less-reference-needs-description" "line-less identity needs the verbatim original description"

AMBIG="$(fixture ambig '[
  {"severity":"high","category":"auth-bypass","file":"a.go","line":10,"description":"correctness view","dimension":"correctness"},
  {"severity":"medium","category":"auth-bypass","file":"a.go","line":10,"description":"security view","dimension":"security"}]')"
c="$(fixture ambig-c '{"adjudicated_findings":[],"removed_findings":[
  {"original_category":"auth-bypass","original_file":"a.go","original_line":10,"removal_reason":"r1"},
  {"original_category":"auth-bypass","original_file":"a.go","original_line":10,"removal_reason":"r2"}]}')"
run_validate "${AMBIG}" "${c}"
expect_violation "ambiguous-identity-is-a-failure" "matches 2 challenged findings (ambiguous)"
c="$(fixture ambig-desc '{"adjudicated_findings":[],"removed_findings":[
  {"original_category":"auth-bypass","original_file":"a.go","original_line":10,"original_description":"correctness view","removal_reason":"r1"},
  {"original_category":"auth-bypass","original_file":"a.go","original_line":10,"original_description":"security view","removal_reason":"r2"}]}')"
run_validate "${AMBIG}" "${c}"
check "description-disambiguates-shared-identity" 'true' "$(out '.valid')"

# ---------------------------------------------------------------------------
# Severity and category invariants
# ---------------------------------------------------------------------------

c="$(fixture kept-sev "{\"adjudicated_findings\":[{\"severity\":\"critical\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"d\",\"remediation\":\"r\",\"challenger_action\":\"kept\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "kept-severity-mutation" "kept severity critical differs from [logic-error] a.go:10 (high)"

c="$(fixture kept-cat "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"edge-case\",\"file\":\"a.go\",\"line\":10,\"description\":\"d\",\"challenger_action\":\"kept\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "kept-category-mutation" "kept category edge-case differs from [logic-error] a.go:10"

DOWN_BASE='"category":"logic-error","file":"a.go","line":10,"description":"d","challenger_action":"downgraded"'
c="$(fixture down-ok "{\"adjudicated_findings\":[{\"severity\":\"low\",${DOWN_BASE},\"challenger_reason\":\"caller checks nil at b.go:2\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
check "downgrade-strictly-lower-valid" '[true,"low","f_aaa"]' "$(out '[.valid, .adjudicated[0].severity, .adjudicated[0].id]')"

c="$(fixture down-same "{\"adjudicated_findings\":[{\"severity\":\"high\",${DOWN_BASE},\"challenger_reason\":\"evidence\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "downgrade-not-lower" "downgraded severity high is not lower than"

c="$(fixture down-reason "{\"adjudicated_findings\":[{\"severity\":\"low\",${DOWN_BASE},\"challenger_reason\":\"  \",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "downgrade-needs-reason" "downgrade needs an evidence-citing challenger_reason"

# ---------------------------------------------------------------------------
# Merged entries
# ---------------------------------------------------------------------------

DUPS="$(fixture dups '[
  {"severity":"medium","category":"missing-test","file":"a.go","line":20,"description":"no test","remediation":"add a test","id":"f_low","dimension":"correctness"},
  {"severity":"high","category":"missing-test","file":"a.go","line":30,"description":"untested path","remediation":"add a table test for the nil path","id":"f_top","dimension":"extra"},
  {"severity":"high","category":"injection-vuln","file":"a.go","line":40,"description":"inject"},
  {"severity":"low","category":"logic-error","file":"a.go","line":41,"description":"logic"}]')"
MERGE_FROM='[{"category":"missing-test","file":"a.go","line":20},{"category":"missing-test","file":"a.go","line":30}]'
REST='{"original_category":"injection-vuln","original_file":"a.go","original_line":40,"removal_reason":"r"},{"original_category":"logic-error","original_file":"a.go","original_line":41,"removal_reason":"r"}'
c="$(fixture merged-ok "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"missing-test\",\"file\":\"a.go\",\"line\":30,\"description\":\"untested nil path\",\"challenger_action\":\"merged\",\"challenger_reason\":\"same gap\",\"merged_from\":${MERGE_FROM}}],\"removed_findings\":[${REST}]}")"
run_validate "${DUPS}" "${c}"
check "merged-takes-top-ranked-id-and-dimension" '[true,"f_top","extra"]' "$(out '[.valid, .adjudicated[0].id, .adjudicated[0].dimension]')"
check "merged-bookkeeping-stripped" '["category","description","dimension","file","id","line","severity"]' "$(out '.adjudicated[0] | keys')"

c="$(fixture merged-sev "{\"adjudicated_findings\":[{\"severity\":\"medium\",\"category\":\"missing-test\",\"file\":\"a.go\",\"line\":20,\"description\":\"d\",\"challenger_action\":\"merged\",\"merged_from\":${MERGE_FROM}}],\"removed_findings\":[${REST}]}")"
run_validate "${DUPS}" "${c}"
expect_violation "merged-severity-must-match-top" "merged severity medium differs from the top-ranked input"

# Dimension comes from the input's field, else from the category table.
c="$(fixture cross '{"adjudicated_findings":[{"severity":"high","category":"injection-vuln","file":"a.go","line":40,"description":"d","challenger_action":"merged","merged_from":[
  {"category":"injection-vuln","file":"a.go","line":40},{"category":"logic-error","file":"a.go","line":41}]}],
  "removed_findings":[{"original_category":"missing-test","original_file":"a.go","original_line":20,"removal_reason":"r"},{"original_category":"missing-test","original_file":"a.go","original_line":30,"removal_reason":"r"}]}')"
run_validate "${DUPS}" "${c}"
expect_violation "correctness-security-merge-forbidden" "combines a correctness-dimension input with a security-dimension input"

c="$(fixture merged-empty "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"missing-test\",\"file\":\"a.go\",\"line\":30,\"description\":\"d\",\"challenger_action\":\"merged\",\"merged_from\":[]}],\"removed_findings\":[]}")"
run_validate "${DUPS}" "${c}"
expect_violation "merged-needs-merged-from" "merged needs a non-empty merged_from"

# ---------------------------------------------------------------------------
# Malformed entries
# ---------------------------------------------------------------------------

c="$(fixture no-reason "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],
  \"removed_findings\":[{\"original_category\":\"injection-vuln\",\"original_file\":\"a.go\",\"original_line\":12},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "missing-removal-reason" "removed_findings[0]: removal_reason must cite evidence"

c="$(fixture bad-action "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"d\",\"challenger_action\":\"rewritten\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "invalid-challenger-action" "invalid challenger_action \"rewritten\""

c="$(fixture extra-key "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"d\",\"evidence\":\"x\",\"challenger_action\":\"kept\",\"original_identity\":${ID_LOGIC}},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "unknown-key-rejected" "unknown keys evidence"

c="$(fixture both-identities "{\"adjudicated_findings\":[{\"severity\":\"high\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"d\",\"challenger_action\":\"kept\",\"original_identity\":${ID_LOGIC},\"merged_from\":[${ID_NAME}]},${KEPT_DOC}],
  \"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
run_validate "${MERGED}" "${c}"
expect_violation "kept-with-merged-from-is-ambiguous" "kept must not carry merged_from"

# ---------------------------------------------------------------------------
# Determinism
# ---------------------------------------------------------------------------

c="$(fixture det "{\"adjudicated_findings\":[${KEPT_LOGIC},${KEPT_DOC}],\"removed_findings\":[${RM_INJECT},${RM_NAME}]}")"
first="$(bash "${VALIDATE}" "${MERGED}" "${c}")"
check "identical-inputs-identical-output" "${first}" "$(bash "${VALIDATE}" "${MERGED}" "${c}")"

# ---------------------------------------------------------------------------
# Exit codes — non-zero only on unreadable or unparseable inputs
# ---------------------------------------------------------------------------

expect_exit() {
  local name="$1" want="$2"; shift 2
  local rc=0 stdout
  stdout="$(bash "${VALIDATE}" "$@" 2>/dev/null)" || rc=$?
  if [[ "${rc}" -ne "${want}" ]]; then
    fail "${name}" "exit ${want}" "exit ${rc}"
  elif [[ "${want}" -ne 0 && -n "${stdout}" ]]; then
    fail "${name}" "no stdout" "${stdout}"
  else
    pass "${name}"
  fi
}

ok="$(fixture ok-c '{"adjudicated_findings":[],"removed_findings":[]}')"
expect_exit "invalid-accounting-exits-zero" 0 "${MERGED}" "${ok}"
expect_exit "unparseable-challenger-output" 3 "${MERGED}" "$(fixture bad-json '{"adjudicated_findings": [')"
expect_exit "non-json-challenger-output" 3 "${MERGED}" "$(fixture prose 'Challenger unavailable: isolated context required.')"
: > "${TMP}/empty.json"
expect_exit "empty-challenger-output" 3 "${MERGED}" "${TMP}/empty.json"
expect_exit "multiple-documents" 3 "${MERGED}" "$(fixture two-docs '{} {}')"
expect_exit "unreadable-input" 3 "${TMP}/missing.json" "${ok}"
expect_exit "merged-set-not-array" 3 "$(fixture merged-obj '{}')" "${ok}"
expect_exit "merged-set-bad-finding" 3 "$(fixture merged-bad '[{"severity":"urgent","category":"x","file":"a","description":"d"}]')" "${ok}"
expect_exit "missing-argument" 2 "${MERGED}"
expect_exit "unknown-flag" 2 --bogus "${MERGED}" "${ok}"

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All validate-challenger tests passed"
