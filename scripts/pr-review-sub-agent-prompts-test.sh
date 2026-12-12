#!/usr/bin/env bash
# pr-review-sub-agent-prompts-test.sh — Verify step 4 sub-agent prompt files.
#
# Runs the pr-review step 4 "compose-sub-agent-prompts.sh" command, taken
# from skills/pr-review/SKILL.md, against a staged copy of the skills and
# checks each prompt file it builds: scope constraint, persona body,
# filled meta-prompt, linked skill, context package and dispatch guard
# flag, in step 4 order.
#
# Run from the repo root:
#   bash scripts/pr-review-sub-agent-prompts-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILL="${REPO_ROOT}/skills/pr-review/SKILL.md"
COMPOSE="${REPO_ROOT}/skills/pr-review/scripts/compose-sub-agent-prompts.sh"
FAILURES=0
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "${TMP_ROOT}"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

assert_contains() {
  local name="$1" file="$2" expected="$3"
  if grep -qF -- "${expected}" "${file}"; then
    pass "${name}"
  else
    fail "${name} — missing '${expected}' in ${file#"${TMP_ROOT}/"}"
  fi
}

assert_not_contains() {
  local name="$1" file="$2" text="$3"
  if grep -qF -- "${text}" "${file}"; then
    fail "${name} — unexpectedly found: ${text}"
  else
    pass "${name}"
  fi
}

# assert_order NAME FILE PHRASE... — each PHRASE occurs, on a later line
# than the one before it.
assert_order() {
  local name="$1" file="$2" prev=0 line phrase
  shift 2
  for phrase in "$@"; do
    line=$(grep -nF -- "${phrase}" "${file}" | head -1 | cut -d: -f1)
    if [[ -z "${line}" || "${line}" -le "${prev}" ]]; then
      fail "${name} — '${phrase}' missing or out of order"
      return
    fi
    prev="${line}"
  done
  pass "${name}"
}

# The step 4 command from SKILL.md, placeholders filled.
SNIPPET=$(grep -F 'compose-sub-agent-prompts.sh" ' "${SKILL}" | head -1 | sed 's/^ *//')
[[ -n "${SNIPPET}" ]] || fail "SKILL.md step 4 has no compose-sub-agent-prompts.sh command"
SNIPPET="${SNIPPET//<step 1 PR number>/42}"
SNIPPET="${SNIPPET//<owner\/repo>/example/repo}"

CONFIG="${TMP_ROOT}/config"
WS="${TMP_ROOT}/workspace"
D="${WS}/sub-agent-prompts"
mkdir -p "${CONFIG}/skills" "${D}"
for s in pr-review docs-review pr-risk-assessment; do
  cp -R "${REPO_ROOT}/skills/${s}" "${CONFIG}/skills/${s}"
done
sed "s#/sandbox/workspace#${WS}#g" "${COMPOSE}" \
  > "${CONFIG}/skills/pr-review/scripts/compose-sub-agent-prompts.sh"
STAGED="${CONFIG}/skills/pr-review/scripts/compose-sub-agent-prompts.sh"

for n in correctness risk-assessment docs-currency style-conventions; do
  printf '## Context\n\n### Diff\nRead `/sandbox/workspace/pr-diff.txt`.\n\nCONTEXT-%s\n' "${n}" \
    > "${D}/${n}.context.md"
done
printf 'small: ≤15 tool calls.\n' > "${D}/correctness.scope.md"
printf '"none"\n' > "${D}/style-conventions.scope.md"

# --- The SKILL.md command (correctness, risk-assessment) ------------------

rc=0
(cd "${TMP_ROOT}" && env CLAUDE_CONFIG_DIR="${CONFIG}" bash -u -c "${SNIPPET}") \
  > "${TMP_ROOT}/out" 2> "${TMP_ROOT}/err" || rc=$?
if [[ "${rc}" -eq 0 ]] && grep -qxF "WROTE: ${D}/correctness.md" "${TMP_ROOT}/out" \
  && grep -qxF "WROTE: ${D}/risk-assessment.md" "${TMP_ROOT}/out"; then
  pass "SKILL.md command writes the correctness and risk-assessment prompts"
else
  fail "SKILL.md command failed (rc ${rc}) — out: $(cat "${TMP_ROOT}/out") err: $(cat "${TMP_ROOT}/err")"
fi

P="${D}/correctness.md"
if [[ "$(head -1 "${P}")" == '## Scope constraint (HARD LIMIT — set by orchestrator)' ]]; then
  pass "scope constraint comes first"
else
  fail "scope constraint is not the first line of the correctness prompt"
fi
assert_order "dimension prompt holds parts 0-5 in order" "${P}" \
  'small: ≤15 tool calls.' '# Correctness' \
  'You are reviewing PR #42 in example/repo.' '## Output format' \
  'CONTEXT-correctness'
if [[ "$(tail -1 "${P}")" == REVIEW_SUB_AGENT_TRUE ]]; then
  pass "dispatch guard flag ends the dimension prompt"
else
  fail "dispatch guard flag is not the last line of the correctness prompt"
fi
assert_not_contains "persona frontmatter is stripped" "${P}" 'name: correctness'
assert_not_contains "meta-prompt placeholders are filled" "${P}" '{number}'

P="${D}/risk-assessment.md"
assert_order "risk-assessment prompt holds step 3c-2 parts 1-3" "${P}" \
  '# Risk Assessment' '# PR Risk Assessment Scoring Model' 'CONTEXT-risk-assessment'
assert_not_contains "risk-assessment prompt has no meta-prompt" "${P}" 'You are reviewing PR'
assert_not_contains "risk-assessment prompt has no guard flag" "${P}" 'REVIEW_SUB_AGENT_TRUE'
assert_not_contains "linked skill frontmatter is stripped" "${P}" 'name: pr-risk-assessment'

# --- Linked skill and "none" scope ----------------------------------------

rc=0
env PR_NUMBER=42 REPO_FULL_NAME=group/sub/repo bash "${STAGED}" \
  docs-currency=sub-agents/docs-currency.md style-conventions=sub-agents/style-conventions.md \
  > "${TMP_ROOT}/out" 2> "${TMP_ROOT}/err" || rc=$?
if [[ "${rc}" -eq 0 ]]; then
  pass "docs-currency and style-conventions prompts build"
else
  fail "docs-currency/style-conventions build failed — err: $(cat "${TMP_ROOT}/err")"
fi
P="${D}/docs-currency.md"
assert_order "docs-currency prompt adds docs-review after the meta-prompt" "${P}" \
  '# Docs Currency' 'You are reviewing PR #42 in group/sub/repo.' '# Docs Review' \
  'CONTEXT-docs-currency'
if [[ "$(tail -1 "${P}")" == REVIEW_SUB_AGENT_TRUE ]]; then
  pass "docs-currency prompt ends with the guard flag"
else
  fail "docs-currency prompt does not end with the guard flag"
fi
P="${D}/style-conventions.md"
assert_not_contains "a \"none\" scope adds no scope section" "${P}" 'Scope constraint (HARD LIMIT'
assert_not_contains "style-conventions gets no linked skill" "${P}" '# Docs Review'

# --- Failures ---------------------------------------------------------------

expect_failure() {
  local name="$1"
  shift
  local rc=0
  env "$@" > "${TMP_ROOT}/out" 2> "${TMP_ROOT}/err" || rc=$?
  if [[ "${rc}" -ne 0 ]] && grep -q '^FAILURE: ' "${TMP_ROOT}/err"; then
    pass "${name}"
  else
    fail "${name} — rc ${rc}, err: $(cat "${TMP_ROOT}/err")"
  fi
}

expect_failure "missing context file fails" PR_NUMBER=42 REPO_FULL_NAME=example/repo \
  bash "${STAGED}" security=sub-agents/security.md
expect_failure "challenger is not composed here" PR_NUMBER=42 REPO_FULL_NAME=example/repo \
  bash "${STAGED}" challenger=sub-agents/challenger.md
expect_failure "security-triage is not composed here" PR_NUMBER=42 REPO_FULL_NAME=example/repo \
  bash "${STAGED}" security-triage=sub-agents/security-triage.md
expect_failure "roster path outside the skill fails" PR_NUMBER=42 REPO_FULL_NAME=example/repo \
  bash "${STAGED}" correctness=../docs-review/SKILL.md
expect_failure "unset PR_NUMBER fails" PR_NUMBER= REPO_FULL_NAME=example/repo \
  bash "${STAGED}" correctness=sub-agents/correctness.md

# --- Wiring -----------------------------------------------------------------

if [[ -x "${COMPOSE}" ]]; then
  pass "compose script is executable"
else
  fail "compose script is not executable"
fi
assert_contains "step 4 dispatches a pointer to the prompt file" "${SKILL}" \
  '`/sandbox/workspace/sub-agent-prompts/<name>.md` in full, paging'
assert_contains "step 4 keeps the inline fallback" "${SKILL}" \
  'On `FAILURE:`, compose every sub-agent without a `WROTE:` line from'
# The script's linked skills match the step 4 skill-loading table.
while read -r name linked; do
  if grep -qE "^ *\| ${name} +\| ${linked//./\\.} \|" "${SKILL}"; then
    pass "skill-loading table lists ${name} -> ${linked}"
  else
    fail "skill-loading table does not list ${name} -> ${linked}"
  fi
done < <(sed -nE 's/^ +([a-z-]+)\) echo ([^ ]+) ;;$/\1 \2/p' "${COMPOSE}")

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} failure(s)"
  exit 1
fi
echo "All sub-agent prompt tests passed."
