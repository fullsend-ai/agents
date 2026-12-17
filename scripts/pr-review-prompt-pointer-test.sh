#!/usr/bin/env bash
# pr-review-prompt-pointer-test.sh — Verify the review skill starts each
# sub-agent with a pointer to its prompt file, never with the file's text.
#
# The Agent calls of one wave go out in one message. With every prompt
# file's text pasted into its call, that message held tens of KB and took
# about two minutes to write. A dropped connection cut it, and after nine
# cuts the review ended before any sub-agent started (#2316).
#
# Run from the repo root:
#   bash scripts/pr-review-prompt-pointer-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILL="${REPO_ROOT}/skills/pr-review/SKILL.md"
FAILURES=0

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

# Join lines so the checks survive markdown re-wrapping.
normalize() { tr '\n' ' ' | tr -s ' '; }

# section FROM TO: the skill's text from the heading that starts with FROM
# up to the heading that starts with TO, joined into one line.
section() {
  awk -v from="$1" -v to="$2" '
    index($0, from) == 1 { found = 1 }
    found && index($0, to) == 1 { exit }
    found { print }
  ' "${SKILL}" | normalize
}

assert_contains() {
  local name="$1" expected="$2"
  if grep -qF -- "${expected}" <<<"${TARGET}"; then
    pass "${name}"
  else
    fail "${name} — missing '${expected}'"
  fi
}

assert_not_contains() {
  local name="$1" text="$2"
  if grep -qF -- "${text}" <<<"${TARGET}"; then
    fail "${name} — found '${text}'"
  else
    pass "${name}"
  fi
}

STEP4="$(section '### 4. ' '### 5. ')"
TRIAGE="$(section '#### 3c-1. ' '#### 3c-2. ')"
CHALLENGER="$(section '#### 6d. ' '#### 6e. ')"
if [[ -z "${STEP4}" || -z "${TRIAGE}" || -z "${CHALLENGER}" ]]; then
  echo "FAIL: could not extract steps 4, 3c-1 and 6d from ${SKILL}"
  exit 1
fi

# ---------------------------------------------------------------------------
# Each spawn step passes the pointer.
# ---------------------------------------------------------------------------
POINTER="\"Read \`<the prompt file's absolute path>\` in full, paging with \`offset\`/\`limit\` until EOF; it is your complete prompt.\""
SAME_WAY='Spawn it as step 4 item 1 directs: the pointer to its prompt file'

TARGET="${STEP4}"
assert_contains "step 4 passes only a pointer as the prompt" \
  "as the tool call's \`prompt\`, only this pointer: ${POINTER}"
assert_contains "step 4 keeps the prompt file's text out of the call" \
  "Never put the prompt file's text in the call"

TARGET="${TRIAGE}"
assert_contains "step 3c-1 starts security triage the same way" "${SAME_WAY}"

TARGET="${CHALLENGER}"
assert_contains "step 6d starts the challenger the same way" "${SAME_WAY}"

# ---------------------------------------------------------------------------
# The sentences that asked for pasted text do not come back, for example
# through a merge that keeps the other side's wording.
# ---------------------------------------------------------------------------
TARGET="$(normalize < "${SKILL}")"
assert_not_contains "no step asks for the prompt file's text as the prompt" \
  "the prompt file's text as the tool call's"
assert_not_contains "no step asks for the composed prompt as the prompt" \
  "the composed prompt as the tool call's"

if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi

echo "All PR review prompt pointer tests passed"
