#!/usr/bin/env bash
# write-review-result-test.sh — Tests for
# skills/pr-review/scripts/write-review-result.sh (the review agent's result
# writer) and the agent/skill prose that invokes it.
#
# `fullsend-check-output` is stubbed on PATH. The "schema" stub validates
# against schemas/review-result.schema.json with scripts/validate-output-schema.sh
# (the harness validator); the "script" stub replays a list of outcomes, one
# line per call: PASS, a result path to report a failure at, or an empty line
# for a failure with no path.
#
# Run from the repo root:
#   bash scripts/write-review-result-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WRITER="${REPO_ROOT}/skills/pr-review/scripts/write-review-result.sh"
AGENT="${REPO_ROOT}/agents/review.md"
SKILL="${REPO_ROOT}/skills/pr-review/SKILL.md"
export FULLSEND_OUTPUT_SCHEMA="${REPO_ROOT}/schemas/review-result.schema.json"
export VALIDATE="${REPO_ROOT}/scripts/validate-output-schema.sh"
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

# --- fullsend-check-output stub ---------------------------------------------
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/fullsend-check-output" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "${STUB_COUNT}" 2>/dev/null || echo 0) + 1 ))
echo "${n}" > "${STUB_COUNT}"
case "${STUB_MODE:-schema}" in
  schema)
    cd "$(dirname "$(dirname "$1")")" && exec bash "${VALIDATE}"
    ;;
  script)
    outcome="$(sed -n "${n}p" "${STUB_SCRIPT}")"
    if [[ "${outcome}" == PASS ]]; then echo "PASS: stub"; exit 0; fi
    echo "FAIL: stub"
    [[ -z "${outcome}" ]] || echo "  at: ${outcome}"
    exit 1
    ;;
esac
STUB
chmod +x "${TMP}/bin/fullsend-check-output"
export PATH="${TMP}/bin:${PATH}"
export STUB_COUNT="${TMP}/count" STUB_SCRIPT="${TMP}/stub-script"

OUT_DIR="${TMP}/run/output"
RESULT="${OUT_DIR}/agent-result.json"
SHA="0123456789abcdef0123456789abcdef01234567"

# Fixture files.
printf '<!-- **Head SHA:** %s -->\n\n## Review\n\nBody with "quotes", $dollar and `ticks`.\n\n\n' \
  "${SHA}" > "${TMP}/body.md"
FINDINGS='[{"severity":"high","category":"logic-error","file":"a.go","line":12,"description":"Off by \"one\".\n\nSee also: x","remediation":"Use <=","actionable":true,"dimension":"correctness"},{"severity":"info","category":"stale-doc","file":"README.md","description":"d"}]'
printf '%s\n' "${FINDINGS}" > "${TMP}/findings.json"
printf '{"findings": %s}\n' "${FINDINGS}" > "${TMP}/findings-envelope.json"
printf '%s\n' "${FINDINGS}" | jq '.[0]' > "${TMP}/finding-object.json"
printf '[]\n' > "${TMP}/empty-array.json"
LABELS='{"reason":"PR modifies API surface","actions":[{"action":"add","label":"area/api"}]}'
printf '%s\n' "${LABELS}" > "${TMP}/labels.json"
printf '{"label_actions": %s}\n' "${LABELS}" > "${TMP}/labels-envelope.json"
printf '{"reason":"r","actions":[]}\n' > "${TMP}/labels-empty.json"
DISPOSITIONS='[{"id":"f_abc1","status":"resolved_by_change","rationale":"fixed","evidence":"a.go:12"}]'
printf '%s\n' "${DISPOSITIONS}" > "${TMP}/dispositions.json"
printf '{"dispositions": %s}\n' "${DISPOSITIONS}" > "${TMP}/dispositions-envelope.json"
RISK='{"score":2,"level":"moderate","rationale":"small change"}'
printf '%s\n' "${RISK}" > "${TMP}/risk.json"
printf '{"risk_assessment": %s}\n' "${RISK}" > "${TMP}/risk-envelope.json"
printf '[{"severity":"high","category":"not-a-category","file":"a.go","description":"d"}]\n' \
  > "${TMP}/findings-bad-category.json"
printf '{not json\n' > "${TMP}/broken.json"
: > "${TMP}/empty.json"

# run_writer [STUB_MODE] -- ARGS... — run the writer with a fresh output dir;
# sets RC and ATTEMPTS.
run_writer() {
  local mode="schema"
  if [[ "$1" != "--" ]]; then mode="$1"; shift; fi
  shift
  rm -rf "${TMP}/run" "${STUB_COUNT}"
  mkdir -p "${OUT_DIR}"
  RC=0
  STUB_MODE="${mode}" FULLSEND_OUTPUT_DIR="${OUT_DIR}" \
    bash "${WRITER}" "$@" 2>"${TMP}/stderr" || RC=$?
  ATTEMPTS="$(cat "${STUB_COUNT}" 2>/dev/null || echo 0)"
}
res() { jq -c "$1" "${RESULT}"; }
# input FILE — the file's JSON, compact and key-sorted, for content comparison.
input() { jq -cS "${2:-.}" "$1"; }

common=(--pr-number 42 --repo example-org/example-repo)

# ---------------------------------------------------------------------------
# Templates: each action assembles a schema-valid result; exit code contract
# ---------------------------------------------------------------------------
run_writer -- --action approve "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md"
check "approve-exit-0" 0 "${RC}"
check "approve-one-attempt" 1 "${ATTEMPTS}"
check "approve-fields" '["action","body","head_sha","pr_number","repo"]' "$(res 'keys')"
check "approve-body-trailing-newlines-dropped" \
  "$(jq -Rs 'sub("\n+$"; "")' "${TMP}/body.md")" "$(res '.body')"
check "approve-scalars" "[\"approve\",42,\"example-org/example-repo\",\"${SHA}\"]" \
  "$(res '[.action, .pr_number, .repo, .head_sha]')"

run_writer -- --action comment "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md"
check "comment-exit-2" 2 "${RC}"
check "comment-action" '"comment"' "$(res '.action')"

run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/findings.json"
check "request-changes-exit-1" 1 "${RC}"
check "request-changes-findings-unchanged" "$(input "${TMP}/findings.json")" "$(jq -cS '.findings' "${RESULT}")"

run_writer -- --action reject "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/findings.json"
check "reject-exit-4" 4 "${RC}"
check "reject-fields" '["action","body","findings","head_sha","pr_number","repo"]' "$(res 'keys')"

for reason in tool-failure missing-context ambiguous-findings token-limit time-budget; do
  run_writer -- --action failure "${common[@]}" --reason "${reason}"
  check "failure-${reason}-exit-3" 3 "${RC}"
  check "failure-${reason}-fields" \
    "{\"action\":\"failure\",\"pr_number\":42,\"repo\":\"example-org/example-repo\",\"reason\":\"${reason}\"}" \
    "$(res '.')"
done

run_writer -- --action approve "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md" \
  --label-actions "${TMP}/labels.json"
check "label-actions-exit-0" 0 "${RC}"
check "label-actions-unchanged" "$(input "${TMP}/labels.json")" "$(jq -cS '.label_actions' "${RESULT}")"

run_writer -- --action comment "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md" \
  --dispositions "${TMP}/dispositions.json" --risk-assessment "${TMP}/risk.json"
check "optional-inputs-exit-2" 2 "${RC}"
check "dispositions-unchanged" "$(input "${TMP}/dispositions.json")" "$(jq -cS '.dispositions' "${RESULT}")"
check "risk-assessment-unchanged" "$(input "${TMP}/risk.json")" "$(jq -cS '.risk_assessment' "${RESULT}")"

# ---------------------------------------------------------------------------
# Mechanical retries against the real schema
# ---------------------------------------------------------------------------
run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/findings-envelope.json"
check "envelope-findings-exit-1" 1 "${RC}"
check "envelope-findings-two-attempts" 2 "${ATTEMPTS}"
check "envelope-findings-content-unchanged" "$(input "${TMP}/findings.json")" "$(jq -cS '.findings' "${RESULT}")"

run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/finding-object.json"
check "single-finding-object-wrapped" "[$(input "${TMP}/finding-object.json")]" "$(jq -cS '.findings' "${RESULT}")"
check "single-finding-object-exit-1" 1 "${RC}"

run_writer -- --action approve "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/empty-array.json"
check "approve-empty-findings-exit-0" 0 "${RC}"
check "approve-empty-findings-dropped" 'false' "$(res 'has("findings")')"

run_writer -- --action approve "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --label-actions "${TMP}/labels-empty.json"
check "empty-label-actions-exit-0" 0 "${RC}"
check "empty-label-actions-dropped" 'false' "$(res 'has("label_actions")')"

run_writer -- --action approve "${common[@]}" --head-sha " ${SHA}
" --body "${TMP}/body.md"
check "head-sha-whitespace-exit-0" 0 "${RC}"
check "head-sha-whitespace-trimmed" "\"${SHA}\"" "$(res '.head_sha')"

# approve: the check reports the root-level protected-path rule (no path),
# so every applicable fix is applied in one retry.
run_writer -- --action approve "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md" \
  --findings "${TMP}/findings-envelope.json" --label-actions "${TMP}/labels-envelope.json"
check "pathless-error-exit-0" 0 "${RC}"
check "pathless-error-two-attempts" 2 "${ATTEMPTS}"
check "pathless-error-content-unchanged" \
  "$(jq -cSn --slurpfile f "${TMP}/findings.json" --slurpfile l "${TMP}/labels.json" '[$f[0], $l[0]]')" \
  "$(jq -cS '[.findings, .label_actions]' "${RESULT}")"

# Cap: four wrapped inputs, one field reported per check -> 3 attempts, exit 3.
run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md" \
  --findings "${TMP}/findings-envelope.json" --dispositions "${TMP}/dispositions-envelope.json" \
  --label-actions "${TMP}/labels-envelope.json" --risk-assessment "${TMP}/risk-envelope.json"
check "retry-cap-exit-3" 3 "${RC}"
check "retry-cap-three-attempts" 3 "${ATTEMPTS}"
check "retry-cap-best-effort-written" '"request-changes"' "$(res '.action')"
# Whichever inputs were unwrapped, the finding objects are the input's.
check "retry-cap-findings-content-unchanged" "$(input "${TMP}/findings.json")" \
  "$(jq -cS '.findings | if type == "object" then .findings else . end' "${RESULT}")"

# Content errors are never fixed: one attempt, exit 3, content untouched.
run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/findings-bad-category.json"
check "bad-category-exit-3" 3 "${RC}"
check "bad-category-one-attempt" 1 "${ATTEMPTS}"
check "bad-category-not-edited" "$(input "${TMP}/findings-bad-category.json")" "$(jq -cS '.findings' "${RESULT}")"

run_writer -- --action request-changes "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/empty-array.json"
check "request-changes-empty-findings-exit-3" 3 "${RC}"
check "request-changes-empty-findings-kept" '[]' "$(res '.findings')"

run_writer -- --action failure "${common[@]}" --reason bogus
check "bad-reason-exit-3" 3 "${RC}"
check "bad-reason-best-effort" '"bogus"' "$(res '.reason')"

# ---------------------------------------------------------------------------
# Retry counting with the scripted stub
# ---------------------------------------------------------------------------
# Fails twice (each at a fixable path), then passes: 3 attempts, action code.
printf '%s\n' findings head_sha PASS > "${STUB_SCRIPT}"
run_writer script -- --action request-changes "${common[@]}" --head-sha "${SHA} " \
  --body "${TMP}/body.md" --findings "${TMP}/findings-envelope.json"
check "fail-twice-then-pass-exit-1" 1 "${RC}"
check "fail-twice-then-pass-three-attempts" 3 "${ATTEMPTS}"
check "fail-twice-then-pass-findings-unchanged" "$(input "${TMP}/findings.json")" "$(jq -cS '.findings' "${RESULT}")"
check "fail-twice-then-pass-body-unchanged" \
  "$(jq -Rs 'sub("\n+$"; "")' "${TMP}/body.md")" "$(res '.body')"

# Always fails, always fixable: stops at exactly 3 attempts.
printf '%s\n' findings head_sha repo findings > "${STUB_SCRIPT}"
run_writer script -- --action request-changes --pr-number 42 --repo " example-org/example-repo" \
  --head-sha "${SHA} " --body "${TMP}/body.md" --findings "${TMP}/findings-envelope.json"
check "always-fail-exit-3" 3 "${RC}"
check "always-fail-three-attempts" 3 "${ATTEMPTS}"
check "always-fail-best-effort-written" '"request-changes"' "$(res '.action')"

# Always fails with nothing to fix: one attempt, the assembled result stays.
printf '\n\n\n' > "${STUB_SCRIPT}"
run_writer script -- --action approve "${common[@]}" --head-sha "${SHA}" --body "${TMP}/body.md"
check "unfixable-exit-3" 3 "${RC}"
check "unfixable-one-attempt" 1 "${ATTEMPTS}"
check "unfixable-best-effort-written" '"approve"' "$(res '.action')"

# ---------------------------------------------------------------------------
# Usage errors: exit 64, the existing (provisional) result untouched
# ---------------------------------------------------------------------------
PROVISIONAL='{"action":"failure","pr_number":42,"repo":"example-org/example-repo","reason":"tool-failure"}'
usage_case() {
  local name="$1"
  shift
  rm -rf "${TMP}/run" "${STUB_COUNT}"
  mkdir -p "${OUT_DIR}"
  printf '%s\n' "${PROVISIONAL}" > "${RESULT}"
  RC=0
  FULLSEND_OUTPUT_DIR="${OUT_DIR}" bash "${WRITER}" "$@" 2>"${TMP}/stderr" || RC=$?
  check "usage-${name}-exit-64" 64 "${RC}"
  check "usage-${name}-provisional-kept" "${PROVISIONAL}" "$(jq -c . "${RESULT}")"
  check "usage-${name}-no-check" 0 "$(cat "${STUB_COUNT}" 2>/dev/null || echo 0)"
}
usage_case missing-action "${common[@]}" --reason tool-failure
usage_case bad-action --action outcome "${common[@]}" --reason tool-failure
usage_case bad-pr-number --action failure --pr-number abc --repo a/b --reason tool-failure
usage_case missing-repo --action failure --pr-number 42 --reason tool-failure
usage_case approve-no-body --action approve "${common[@]}" --head-sha "${SHA}"
usage_case comment-no-head-sha --action comment "${common[@]}" --body "${TMP}/body.md"
usage_case request-changes-no-findings --action request-changes "${common[@]}" \
  --head-sha "${SHA}" --body "${TMP}/body.md"
usage_case failure-no-reason --action failure "${common[@]}"
usage_case unknown-flag --action failure "${common[@]}" --reason tool-failure --outcome x
usage_case missing-value --action failure "${common[@]}" --reason
usage_case missing-file --action reject "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/nope.json"
usage_case broken-json --action reject "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --findings "${TMP}/broken.json"
usage_case empty-json --action approve "${common[@]}" --head-sha "${SHA}" \
  --body "${TMP}/body.md" --label-actions "${TMP}/empty.json"

RC=0
env -u FULLSEND_OUTPUT_DIR bash "${WRITER}" --action failure "${common[@]}" \
  --reason tool-failure 2>/dev/null || RC=$?
check "usage-no-output-dir-exit-64" 64 "${RC}"

# ---------------------------------------------------------------------------
# Prose contract: the agent and skill invoke the writer instead of hand jq
# ---------------------------------------------------------------------------
normalize() { tr '\n' ' ' | tr -s ' '; }
AGENT_TEXT="$(normalize < "${AGENT}")"
SKILL_TEXT="$(normalize < "${SKILL}")"
WRITER_CALL='bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/write-review-result.sh"'
if grep -qF -- "${WRITER_CALL}" <<<"${AGENT_TEXT}"; then
  pass "agent invokes write-review-result.sh"
else
  fail "agent does not invoke write-review-result.sh"
fi
if grep -qF -- 'write-review-result.sh' <<<"${SKILL_TEXT}"; then
  pass "skill points to write-review-result.sh"
else
  fail "skill does not point to write-review-result.sh"
fi
check "agent keeps one writer example" 1 \
  "$(grep -cF 'skills/pr-review/scripts/write-review-result.sh' "${AGENT}")"
# The provisional result is the only jq-assembled result left in the agent.
check "agent has no hand-filled result templates" 1 "$(grep -c 'jq -n' "${AGENT}")"
for f in "${AGENT}" "${SKILL}"; do
  if grep -qF 'still fails after 3 attempts' "${f}"; then
    fail "${f#"${REPO_ROOT}"/}: prose retry loop remains"
  else
    pass "${f#"${REPO_ROOT}"/}: no prose retry loop"
  fi
done

if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi

echo "All write-review-result tests passed"
