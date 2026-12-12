#!/usr/bin/env bash
# pr-review-spawn-prompt-test.sh — Verify the pr-review spawn-prompt script
# and the SKILL.md steps that start sub-agents with it.
#
# Run from the repo root:
#   bash scripts/pr-review-spawn-prompt-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILL="${REPO_ROOT}/skills/pr-review/SKILL.md"
WRITER="${REPO_ROOT}/skills/pr-review/scripts/write-spawn-prompt.sh"
FAILURES=0

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1"
  FAILURES=$((FAILURES + 1))
}

# check NAME COMMAND...: pass when COMMAND succeeds.
check() {
  local name="$1"
  shift
  if "$@"; then pass "${name}"; else fail "${name}"; fi
}

# line_of FILE TEXT: the first line number of FILE that is exactly TEXT.
line_of() {
  grep -nxF -- "$2" "$1" | head -1 | cut -d: -f1
}

# in_order FILE TEXT...: each TEXT is a whole line of FILE, after the one
# before it.
in_order() {
  local file="$1" prev=0 n
  shift
  for text in "$@"; do
    n="$(line_of "${file}" "${text}")"
    test -n "${n}" || return 1
    test "${n}" -gt "${prev}" || return 1
    prev="${n}"
  done
}

has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }

# run OUT_NAME ARGS...: run the writer with PR_NUMBER/REPO_FULL_NAME set,
# recording its exit code, stdout and stderr.
run() {
  local name="$1"
  shift
  RC=0
  PR_NUMBER=42 REPO_FULL_NAME=example/repo bash "${WRITER}" "$@" \
    > "${WORK}/${name}.stdout" 2> "${WORK}/${name}.stderr" || RC=$?
}

printf '## Context\n\n### Diff\nRead `/sandbox/workspace/pr-diff.txt`.\n' > "${WORK}/context.md"
printf '### PR metadata\nshared metadata\n' > "${WORK}/shared.md"
SCOPE='trivial: ≤5 tool calls. Read ONLY `/sandbox/workspace/pr-incremental-diff.txt`.'

# --- (a) dimension sub-agent with a scope constraint ------------------------
OUT="${WORK}/prompts/correctness.md"
run a --out "${OUT}" --agent sub-agents/correctness.md --scope "${SCOPE}" \
  --meta-prompt --context "${WORK}/context.md" --guard
check "dimension: exits 0" test "${RC}" -eq 0
check "dimension: parts in order (scope, definition, meta-prompt, context, guard)" \
  in_order "${OUT}" "## Scope constraint (HARD LIMIT — set by orchestrator)" "${SCOPE}" \
  "# Correctness" "## Review context" "## Context" "REVIEW_SUB_AGENT_TRUE"
check "dimension: scope constraint is the first line" \
  test "$(head -1 "${OUT}")" = "## Scope constraint (HARD LIMIT — set by orchestrator)"
check "dimension: frontmatter removed" lacks "${OUT}" "name: correctness"
check "dimension: meta-prompt template filled" \
  has "${OUT}" "You are reviewing PR #42 in example/repo."
check "dimension: no template placeholder left" lacks "${OUT}" "{number}"
check "dimension: guard flag is the last non-empty line" \
  test "$(grep -v '^$' "${OUT}" | tail -1)" = "REVIEW_SUB_AGENT_TRUE"
check "dimension: stdout names the file and never the prompt" \
  test "$(wc -l < "${WORK}/a.stdout" | tr -d ' ')" -eq 1 -a \
  "$(grep -c '^WROTE ' "${WORK}/a.stdout")" -eq 1
check "dimension: stdout does not echo the definition" lacks "${WORK}/a.stdout" "# Correctness"

# Byte-identical across repeated runs.
run a2 --out "${WORK}/prompts/correctness-2.md" --agent sub-agents/correctness.md \
  --scope "${SCOPE}" --meta-prompt --context "${WORK}/context.md" --guard
check "dimension: repeated runs are byte-identical" cmp -s "${OUT}" "${WORK}/prompts/correctness-2.md"

# --- (b) sub-agent with a linked skill ---------------------------------------
OUT="${WORK}/prompts/docs-currency.md"
run b --out "${OUT}" --agent sub-agents/docs-currency.md --meta-prompt \
  --skill ../docs-review/SKILL.md --context "${WORK}/shared.md" \
  --context "${WORK}/context.md" --guard
check "linked skill: exits 0" test "${RC}" -eq 0
check "linked skill: no scope heading without --scope" lacks "${OUT}" "## Scope constraint"
check "linked skill: skill after meta-prompt, contexts in the order given" \
  in_order "${OUT}" "# Docs Currency" "## Review context" "# Docs Review" \
  "### PR metadata" "## Context" "REVIEW_SUB_AGENT_TRUE"
check "linked skill: skill frontmatter removed" lacks "${OUT}" "name: docs-review"

# --- (c) challenger ----------------------------------------------------------
OUT="${WORK}/prompts/challenger.md"
run c --out "${OUT}" --agent sub-agents/challenger.md --meta-prompt \
  --context "${WORK}/context.md" --guard
check "challenger: exits 0" test "${RC}" -eq 0
check "challenger: definition, meta-prompt, context, guard" \
  in_order "${OUT}" "# Challenger" "## Review context" "## Context" "REVIEW_SUB_AGENT_TRUE"
check "challenger: starts with its definition" test "$(grep -v '^$' "${OUT}" | head -1)" = "# Challenger"

# --- Preprocessor without meta-prompt or guard -------------------------------
OUT="${WORK}/prompts/security-triage.md"
run t --out "${OUT}" --agent sub-agents/security-triage.md --context "${WORK}/context.md"
check "no --meta-prompt or --guard: neither is written" \
  test "${RC}" -eq 0 -a -z "$(grep -e '## Review context' -e 'REVIEW_SUB_AGENT_TRUE' "${OUT}" || true)"

# --- Paths with spaces -------------------------------------------------------
mkdir -p "${WORK}/with space"
cp "${WORK}/context.md" "${WORK}/with space/ctx file.md"
OUT="${WORK}/with space/out dir/prompt file.md"
run s --out "${OUT}" --agent sub-agents/correctness.md --context "${WORK}/with space/ctx file.md"
check "paths with spaces: exits 0 and writes the file" test "${RC}" -eq 0 -a -s "${OUT}"
check "paths with spaces: context included" has "${OUT}" "## Context"

# --- Failures write nothing --------------------------------------------------
OUT="${WORK}/fail/missing-skill.md"
run m --out "${OUT}" --agent sub-agents/docs-currency.md --skill ../no-such-skill/SKILL.md \
  --context "${WORK}/context.md"
check "missing linked skill: exits non-zero" test "${RC}" -ne 0
check "missing linked skill: names it on stderr" has "${WORK}/m.stderr" "linked skill not found"
check "missing linked skill: writes no file" test ! -e "${OUT}"
check "missing linked skill: leaves no temp file" \
  test -z "$(find "${WORK}/fail" -type f 2>/dev/null)"

run n --out "${WORK}/fail/no-agent.md" --agent sub-agents/no-such-agent.md --context "${WORK}/context.md"
check "missing definition: exits non-zero" test "${RC}" -ne 0

run x --out "${WORK}/fail/no-context.md" --agent sub-agents/correctness.md
check "missing --context: exits non-zero" test "${RC}" -ne 0

run y --out "${WORK}/fail/missing-context.md" --agent sub-agents/correctness.md \
  --context "${WORK}/no-such-context.md"
check "missing context file: exits non-zero" test "${RC}" -ne 0 -a ! -e "${WORK}/fail/missing-context.md"

RC=0
env -u PR_NUMBER REPO_FULL_NAME=example/repo bash "${WRITER}" --out "${WORK}/fail/no-pr.md" \
  --agent sub-agents/correctness.md --meta-prompt --context "${WORK}/context.md" \
  > /dev/null 2> "${WORK}/p.stderr" || RC=$?
check "--meta-prompt without PR_NUMBER: exits non-zero" test "${RC}" -ne 0 -a ! -e "${WORK}/fail/no-pr.md"

# --- SKILL.md wiring ---------------------------------------------------------
SKILL_TEXT="${WORK}/skill-joined.txt"
tr '\n' ' ' < "${SKILL}" | tr -s ' ' > "${SKILL_TEXT}"
check "SKILL.md runs the packaged script" \
  has "${SKILL_TEXT}" '"${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/write-spawn-prompt.sh"'
check "SKILL.md request says to read the whole file first" \
  has "${SKILL_TEXT}" "Read all of <file> first"
check "SKILL.md request carries the guard flag" \
  has "${SKILL_TEXT}" "return the output it asks for. REVIEW_SUB_AGENT_TRUE"
check "SKILL.md forbids pasting and reading the file back" \
  has "${SKILL_TEXT}" "Never paste the file into a spawn request or read it back yourself."
check "SKILL.md challenger is built and spawned like step 4" \
  has "${SKILL_TEXT}" "Build and spawn it as in step 4 item 2 (Part 3 as \`--context\`"
check "SKILL.md security triage is built and spawned like step 4" \
  has "${SKILL_TEXT}" "Build and spawn it as in step 4 item 2 (only \`--agent\`"
check "SKILL.md no longer spawns with a composed prompt" \
  lacks "${SKILL_TEXT}" 'with `prompt` composed from parts'
check "SKILL.md no longer spawns the challenger with the parts" \
  lacks "${SKILL_TEXT}" 'Spawn it with `prompt` from parts'

if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} failure(s)"
  exit 1
fi
echo "All pr-review spawn-prompt checks passed"
