#!/usr/bin/env bash
# merge-findings-test.sh — Tests for skills/pr-review/scripts/merge-findings.sh
# (pr-review steps 6a–6c) and the category-table drift check.
#
# The drift check asserts that every copy of the category table agrees with
# skills/pr-review/references/category-dimensions.tsv: the schema enum, the
# host lib, both generated bundles, the re-review.md table, the upstream
# persona categories frontmatter, and the challenger.md category lists.
#
# Run from the repo root:
#   bash scripts/merge-findings-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILL_DIR="${REPO_ROOT}/skills/pr-review"
MERGE="${SKILL_DIR}/scripts/merge-findings.sh"
TABLE="${SKILL_DIR}/references/category-dimensions.tsv"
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

# Write findings JSON to a fixture file and print its path.
fixture() {
  local path="${TMP}/$1.json"
  printf '%s\n' "$2" > "${path}"
  printf '%s' "${path}"
}

# Run the merge; findings land in ${TMP}/out.json, report in ${TMP}/report.json.
run_merge() {
  rm -f "${TMP}/out.json" "${TMP}/report.json"
  bash "${MERGE}" --output "${TMP}/out.json" --report "${TMP}/report.json" "$@"
}

out() { jq -c "$1" "${TMP}/out.json"; }
report() { jq -c "$1" "${TMP}/report.json"; }

# ---------------------------------------------------------------------------
# 6a grouping — 5-line proximity edges
# ---------------------------------------------------------------------------

for gap in 4 5 6; do
  f="$(fixture "gap${gap}" "[
    {\"severity\":\"medium\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":10,\"description\":\"first\"},
    {\"severity\":\"low\",\"category\":\"logic-error\",\"file\":\"a.go\",\"line\":$((10 + gap)),\"description\":\"second\"}]")"
  run_merge "correctness=${f}"
  if [[ "${gap}" -le 5 ]]; then
    check "proximity-gap-${gap}-merges" '1' "$(out 'length')"
  else
    check "proximity-gap-${gap}-stays-separate" '2' "$(out 'length')"
  fi
done

f="$(fixture chain '[
  {"severity":"low","category":"logic-error","file":"a.go","line":1,"description":"a"},
  {"severity":"low","category":"logic-error","file":"a.go","line":6,"description":"b"},
  {"severity":"low","category":"logic-error","file":"a.go","line":11,"description":"c"},
  {"severity":"low","category":"logic-error","file":"b.go","line":6,"description":"other file"}]')"
run_merge "correctness=${f}"
check "proximity-chains-within-file-only" '[["a.go",1],["b.go",6]]' "$(out '[.[] | [.file, .line]]')"

f="$(fixture nofile '[
  {"severity":"low","category":"misleading-label","file":"N/A","description":"title"},
  {"severity":"low","category":"misleading-label","file":"N/A","description":"body"}]')"
run_merge "intent-coherence=${f}"
check "no-file-findings-each-own-group" '2' "$(out 'length')"
check "no-file-findings-no-cross-reference" '0' "$(out '[.[] | select(.description | contains("See also"))] | length')"

f="$(fixture lineless-a '[{"severity":"low","category":"missing-doc","file":"README.md","description":"A"}]')"
g="$(fixture lineless-b '[{"severity":"medium","category":"missing-doc","file":"README.md","description":"B"},
  {"severity":"medium","category":"missing-doc","file":"README.md","line":3,"description":"lined"}]')"
run_merge "docs-currency=${f}" "extra=${g}"
check "line-less-same-file-merge-across-dimensions" '[["B",null],["lined",3]]' "$(out '[.[] | [.description, .line]]')"

# ---------------------------------------------------------------------------
# 6b merge — cross-dimension duplicates, severity, actionable, descriptions
# ---------------------------------------------------------------------------

c="$(fixture dup-c '[{"severity":"medium","category":"missing-test","file":"a.go","line":20,"description":"from correctness","remediation":"add a test for the nil path","actionable":true}]')"
x="$(fixture dup-x '[{"severity":"high","category":"missing-test","file":"a.go","line":22,"description":"from extra","remediation":"add test","actionable":false,"dimension":"forged"}]')"
run_merge "correctness=${c}" "extra=${x}"
check "cross-dimension-duplicate-merges" '1' "$(out 'length')"
check "merge-keeps-higher-severity-and-its-dimension" '["high","extra",22]' "$(out '.[0] | [.severity, .dimension, .line]')"
check "description-rule-higher-severity-wins" '"from extra"' "$(out '.[0].description')"
check "remediation-rule-longest-kept" '"add a test for the nil path"' "$(out '.[0].remediation')"
check "actionable-true-preserved" 'true' "$(out '.[0].actionable')"
check "merge-report-lists-merged-input" \
  '[{"kept":{"dimension":"extra","severity":"high","category":"missing-test","file":"a.go","line":22},"merged":[{"dimension":"correctness","severity":"medium","category":"missing-test","file":"a.go","line":20}]}]' \
  "$(report '.merges')"

f="$(fixture tie '[
  {"severity":"high","category":"logic-error","file":"a.go","line":5,"description":"short fix","remediation":"fix it"},
  {"severity":"high","category":"logic-error","file":"a.go","line":7,"description":"long fix","remediation":"guard the nil map before indexing"}]')"
run_merge "correctness=${f}"
check "description-rule-severity-tie-goes-to-longer-remediation" '["long fix",7]' "$(out '.[0] | [.description, .line]')"

f="$(fixture ids '[
  {"severity":"high","category":"logic-error","file":"a.go","line":5,"description":"prior one","id":"f_aaa"},
  {"severity":"low","category":"logic-error","file":"a.go","line":6,"description":"prior two","id":"f_bbb"},
  {"severity":"low","category":"logic-error","file":"a.go","line":7,"description":"new"}]')"
run_merge "correctness=${f}"
check "distinct-prior-ids-and-new-concerns-stay-separate" '[["f_aaa","prior one"],["f_bbb","prior two"],[null,"new"]]' "$(out '[.[] | [.id, .description]]')"
check "id-less-finding-never-inherits-a-prior-id" '[]' "$(report '.merges')"

f="$(fixture same-id '[
  {"severity":"low","category":"logic-error","file":"a.go","line":5,"description":"prior","id":"f_aaa"},
  {"severity":"medium","category":"logic-error","file":"a.go","line":6,"description":"same prior","id":"f_aaa"},
  {"severity":"high","category":"logic-error","file":"a.go","line":7,"description":"new"}]')"
run_merge "correctness=${f}"
check "same-id-still-merges-when-new-concern-ranks-first" '[["f_aaa","same prior"],[null,"new"]]' "$(out '[.[] | [.id, .description]]')"

f="$(fixture null-optional '[{"severity":"low","category":"logic-error","file":"a.go","line":null,"remediation":null,"actionable":null,"id":null,"description":"a"}]')"
run_merge "correctness=${f}"
check "null-optional-fields-are-absent" '["category","description","dimension","file","severity"]' "$(out '.[0] | keys')"

# ---------------------------------------------------------------------------
# 6c cross-references and correctness + security co-retention
# ---------------------------------------------------------------------------

c="$(fixture xref-c '[{"severity":"medium","category":"logic-error","file":"a.go","line":10,"description":"logic"}]')"
s="$(fixture xref-s '[{"severity":"high","category":"injection-vuln","file":"a.go","line":11,"description":"inject"}]')"
run_merge "correctness=${c}" "security=${s}"
check "different-categories-both-kept" '2' "$(out 'length')"
check "cross-reference-emitted" \
  '["inject\n\nSee also: [logic-error] finding at this location.","logic\n\nSee also: [injection-vuln] finding at this location."]' \
  "$(out '[.[].description] | sort')"

CUSTOM_DIR="${TMP}/sub-agents"
mkdir -p "${CUSTOM_DIR}"
printf -- '---\nname: correctness\nrole: dimension\n---\n# Correctness\n' > "${CUSTOM_DIR}/correctness.md"
printf -- '---\nname: security\nrole: dimension\ncategories: [auth-bypass, "xss"]\n---\n' > "${CUSTOM_DIR}/security.md"
printf -- '---\nname: style\nrole: dimension\ncategories:\n  - doc-style # comment\n  - not-in-enum\n  - naming-convention\nfailure_severity: info\n---\n' > "${CUSTOM_DIR}/style.md"

c="$(fixture co-c '[{"severity":"high","category":"auth-bypass","file":"a.go","line":10,"description":"correctness view"}]')"
s="$(fixture co-s '[{"severity":"medium","category":"auth-bypass","file":"a.go","line":10,"description":"security view"}]')"
x="$(fixture co-x '[{"severity":"low","category":"auth-bypass","file":"a.go","line":11,"description":"extra view"}]')"
run_merge --sub-agents-dir "${CUSTOM_DIR}" "correctness=${c}" "security=${s}" "extra=${x}"
check "correctness-and-security-same-code-both-kept" '[["correctness","correctness view"],["security","security view"]]' \
  "$(out '[.[] | [.dimension, .description]] | sort')"
check "other-dimension-joins-category-owner-side" '[{"kept":{"dimension":"security","severity":"medium","category":"auth-bypass","file":"a.go","line":10},"merged":[{"dimension":"extra","severity":"low","category":"auth-bypass","file":"a.go","line":11}]}]' \
  "$(report '.merges')"

# ---------------------------------------------------------------------------
# 6b remap
# ---------------------------------------------------------------------------

c="$(fixture remap-c '[
  {"severity":"low","category":"injection-vuln","file":"a.go","line":1,"description":"stray"},
  {"severity":"high","category":"sub-agent-failure","file":"N/A","description":"The correctness sub-agent did not return findings: timeout","actionable":false},
  {"severity":"low","category":"protected-path","file":"N/A","description":"pp"}]')"
run_merge "correctness=${c}"
check "stray-category-remapped-to-first-declared" '"logic-error"' "$(out '[.[] | select(.description == "stray")][0].category')"
check "non-dimensional-categories-untouched" '["protected-path","sub-agent-failure"]' \
  "$(out '[.[] | select(.file == "N/A") | .category] | sort')"
check "remap-report" '[{"dimension":"correctness","severity":"low","file":"a.go","line":1,"from":"injection-vuln","to":"logic-error","reason":"category not in the persona categories"}]' \
  "$(report '.remaps')"

x="$(fixture remap-x '[{"severity":"low","category":"made-up","file":"a.go","line":1,"description":"x"},
  {"severity":"low","category":"xss","file":"b.go","line":1,"description":"y"}]')"
run_merge "custom-persona=${x}"
check "no-categories-persona-uses-schema-enum" '["logic-error","xss"]' "$(out '[.[].category]')"
check "no-categories-remap-reason" '"category not in the closed schema enum"' "$(report '.remaps[0].reason')"

s="$(fixture remap-flow '[{"severity":"low","category":"ssrf","file":"a.go","line":1,"description":"s"}]')"
y="$(fixture remap-block '[{"severity":"low","category":"api-shape","file":"a.go","line":1,"description":"y"}]')"
run_merge --sub-agents-dir "${CUSTOM_DIR}" "security=${s}" "style=${y}"
check "frontmatter-flow-and-block-lists-parsed" '[["security","auth-bypass"],["style","doc-style"]]' \
  "$(out '[.[] | [.dimension, .category]] | sort')"

# ---------------------------------------------------------------------------
# Determinism — shuffled input order produces identical output
# ---------------------------------------------------------------------------

a="$(fixture order-a '[
  {"severity":"medium","category":"logic-error","file":"a.go","line":10,"description":"one","remediation":"r1"},
  {"severity":"medium","category":"logic-error","file":"a.go","line":12,"description":"two","remediation":"r2"},
  {"severity":"low","category":"edge-case","file":"a.go","line":11,"description":"three"},
  {"severity":"info","category":"missing-test","file":"c.go","description":"four"}]')"
b="$(fixture order-b '[
  {"severity":"medium","category":"logic-error","file":"a.go","line":11,"description":"five","remediation":"r3"},
  {"severity":"medium","category":"logic-error","file":"a.go","line":11,"description":"five","remediation":"r3"}]')"
jq 'reverse' "${a}" > "${TMP}/order-a-rev.json"
run_merge "correctness=${a}" "extra=${b}"
first_out="$(cat "${TMP}/out.json" "${TMP}/report.json")"
run_merge "extra=${b}" "correctness=${TMP}/order-a-rev.json"
check "shuffled-input-order-identical-output" "${first_out}" "$(cat "${TMP}/out.json" "${TMP}/report.json")"

stdout_findings="$(bash "${MERGE}" --output - --report "${TMP}/report.json" "correctness=-" < "${a}" | jq -c 'length')"
check "stdin-input-and-stdout-output" '3' "${stdout_findings}"

# ---------------------------------------------------------------------------
# Fail-closed input handling
# ---------------------------------------------------------------------------

expect_exit() {
  local name="$1" want="$2"; shift 2
  local rc=0 err
  rm -f "${TMP}/out.json" "${TMP}/report.json"
  err="$(bash "${MERGE}" "$@" 2>&1 >/dev/null)" || rc=$?
  if [[ "${rc}" -ne "${want}" ]]; then
    fail "${name}" "exit ${want}" "exit ${rc}: ${err}"
  elif [[ -e "${TMP}/out.json" || -e "${TMP}/report.json" ]]; then
    fail "${name}" "no output written" "output written"
  else
    pass "${name}"
  fi
  LAST_ERR="${err}"
}

O=(--output "${TMP}/out.json" --report "${TMP}/report.json")
ok="$(fixture ok '[]')"
expect_exit "invalid-not-array" 3 "${O[@]}" "security=$(fixture bad1 '{"a":1}')"
check "invalid-input-names-dimension" "1" "$(grep -c "dimension 'security'" <<< "${LAST_ERR}")"
expect_exit "invalid-severity" 3 "${O[@]}" "correctness=$(fixture bad2 '[{"severity":"urgent","category":"logic-error","file":"a","description":"d"}]')"
expect_exit "invalid-unknown-key" 3 "${O[@]}" "correctness=$(fixture bad3 '[{"severity":"low","category":"logic-error","file":"a","description":"d","evidence":"x"}]')"
expect_exit "invalid-string-line" 3 "${O[@]}" "correctness=$(fixture bad4 '[{"severity":"low","category":"logic-error","file":"a","line":"4","description":"d"}]')"
expect_exit "invalid-missing-description" 3 "${O[@]}" "correctness=$(fixture bad5 '[{"severity":"low","category":"logic-error","file":"a"}]')"
expect_exit "invalid-id" 3 "${O[@]}" "correctness=$(fixture bad6 '[{"severity":"low","category":"logic-error","file":"a","description":"d","id":"x"}]')"
expect_exit "invalid-json" 3 "${O[@]}" "correctness=$(fixture bad7 '[{')"
: > "${TMP}/empty.json"
expect_exit "invalid-empty-file" 3 "${O[@]}" "security=${TMP}/empty.json"
check "invalid-empty-file-names-dimension" "1" "$(grep -c "dimension 'security'" <<< "${LAST_ERR}")"
expect_exit "invalid-whitespace-only-file" 3 "${O[@]}" "correctness=$(fixture bad8 '   ')"
expect_exit "invalid-empty-stdin" 3 "${O[@]}" "security=-" < /dev/null
expect_exit "invalid-multiple-documents" 3 "${O[@]}" "correctness=$(fixture bad9 '[] []')"
run_merge "correctness=${ok}"
check "explicit-empty-array-accepted" "[]" "$(out '.')"
expect_exit "unreadable-input" 3 "${O[@]}" "correctness=${TMP}/missing.json"
expect_exit "duplicate-dimension" 2 "${O[@]}" "correctness=${ok}" "correctness=${ok}"
expect_exit "unsafe-dimension-label" 2 "${O[@]}" "../x=${ok}"
expect_exit "missing-report-flag" 2 --output "${TMP}/out.json" "correctness=${ok}"
expect_exit "no-inputs" 2 "${O[@]}"
expect_exit "both-outputs-stdout" 2 --output - --report - "correctness=${ok}"
expect_exit "unknown-flag" 2 "${O[@]}" --bogus "correctness=${ok}"

# ---------------------------------------------------------------------------
# Drift check — every copy of the category table matches the TSV
# ---------------------------------------------------------------------------

table_json="$(jq -Rnc '[inputs | select(length > 0 and (startswith("#") | not)) | split("\t") | {dimension: .[0], category: .[1]}]' < "${TABLE}")"
table_rows() { jq -c --arg d "$1" '[.[] | select(.dimension == $d) | .category]' <<< "${table_json}"; }
table_dims="$(jq -r '[.[] | select(.dimension != "-") | .dimension] | unique | .[]' <<< "${table_json}")"

check "drift-schema-enum-equals-table" \
  "$(jq -c '[.[].category]' <<< "${table_json}")" \
  "$(jq -c '."$defs".finding.properties.category.enum' "${REPO_ROOT}/schemas/review-result.schema.json")"

# shellcheck source=lib/review-categories.lib.sh
source "${SCRIPT_DIR}/lib/review-categories.lib.sh"
if diff -q <(review_category_table) "${TABLE}" > /dev/null; then
  pass "drift-lib-equals-table"
else
  fail "drift-lib-equals-table"
fi
check "drift-lib-dimension-categories" \
  "$(jq -c '[.[] | select(.dimension != "-") | .category]' <<< "${table_json}")" \
  "$(review_dimension_categories_json)"

for bundle in pre-review post-review; do
  bundled="${SCRIPT_DIR}/${bundle}.sh"
  bundled_table="$(awk '/^review_category_table\(\) \{$/{f=1; next} f && /^TSV$/{exit} f && !/cat <<.TSV./' "${bundled}")"
  if diff -q <(printf '%s\n' "${bundled_table}") "${TABLE}" > /dev/null; then
    pass "drift-${bundle}-bundle-table-equals-table"
  else
    fail "drift-${bundle}-bundle-table-equals-table"
  fi
  check "drift-${bundle}-bundle-uses-shared-table" "1" \
    "$(grep -c 'def allowed_category: IN(\$allowed_categories\[\]);' "${bundled}")"
  check "drift-${bundle}-bundle-has-no-inline-copy" "0" "$(grep -c '"uxd-evaluate-code-heuristics"' "${bundled}" || true)"
done

# post-review lists the orchestrator-only categories itself; sub-agent-failure
# is matched separately in its non_dimensional_finding.
check "drift-post-review-non-dimensional-categories" \
  "$(jq -c '[.[] | select(.dimension == "-") | .category] | sort' <<< "${table_json}")" \
  "$( (awk '/def non_dimensional_category:/{f=1} f{gsub(/type == "string"/, ""); print} f && /\);/{exit}' "${SCRIPT_DIR}/post-review.sh" \
      | grep -oE '"[a-z-]+"' | tr -d '"'; echo "sub-agent-failure") | jq -Rnc '[inputs] | sort')"

check "drift-re-review-table-dimensions" "$(jq -Rnc '[inputs]' <<< "${table_dims}")" \
  "$(awk -F'|' '$3 ~ /`/ {gsub(/ /, "", $2); print $2}' "${SKILL_DIR}/references/re-review.md" | LC_ALL=C sort | jq -Rnc '[inputs]')"
persona_dims="$(for persona in "${SKILL_DIR}"/sub-agents/*.md; do
  name="$(basename "${persona}" .md)"
  # shellcheck source=../skills/pr-review/scripts/merge-findings.sh
  [[ -z "$(source "${MERGE}"; persona_categories "${SKILL_DIR}/sub-agents" "${name}")" ]] || echo "${name}"
done | LC_ALL=C sort)"
check "drift-persona-dimensions" "$(jq -Rnc '[inputs]' <<< "${table_dims}")" "$(jq -Rnc '[inputs]' <<< "${persona_dims}")"

for dim in ${table_dims}; do
  expected="$(table_rows "${dim}")"
  rendered="$(awk -v d="${dim}" -F'|' '$2 ~ "^ "d" +$" {print $3}' "${SKILL_DIR}/references/re-review.md" \
    | grep -o '`[^`]*`' | tr -d '`' | jq -Rnc '[inputs]')"
  check "drift-re-review-table-${dim}" "${expected}" "${rendered}"
  # shellcheck source=../skills/pr-review/scripts/merge-findings.sh
  frontmatter="$(source "${MERGE}"; persona_categories "${SKILL_DIR}/sub-agents" "${dim}" | jq -Rnc '[inputs]')"
  check "drift-persona-frontmatter-${dim}" "${expected}" "${frontmatter}"
done

challenger_text="$(tr '\n' ' ' < "${SKILL_DIR}/sub-agents/challenger.md")"
for dim in correctness security; do
  case "${dim}" in
    correctness) section="${challenger_text#*correctness = }"; section="${section%%; security =*}" ;;
    security) section="${challenger_text#*; security = }"; section="${section%%.*}" ;;
  esac
  check "drift-challenger-${dim}-list" "$(table_rows "${dim}")" \
    "$(grep -o '`[^`]*`' <<< "${section}" | tr -d '`' | jq -Rnc '[inputs]')"
done

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All merge-findings tests passed"
