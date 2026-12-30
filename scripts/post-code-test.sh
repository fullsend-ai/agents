Warning: truncated output (original token count: 96444)
Total output lines: 8759

#!/usr/bin/env bash
# post-code-test.sh — Test the PR title injection logic from post-code.sh.
#
# Extracts and tests the title-rewriting logic in isolation using shell
# functions. This avoids needing a full git repo or GitHub API access.
#
# Run from the repo root:
#   bash scripts/post-code-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# gitleaks stubs report the commit count the real gitleaks would print.
export GITLEAKS_STUB_COUNT="${SCRIPT_DIR}/test-fixtures/gitleaks-stub-count.sh"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
# Maps the target pin's out-of-repository ls-remote onto fixture remotes.
PIN_LS_REMOTE_SHIM="${SCRIPT_DIR}/test-fixtures/pin-ls-remote-shim.sh"
parse_script_test_args "$@"

FAILURES=0

# The fixed-scan-config tests run the real gitleaks when it is installed;
# find it before any test changes PATH or HOME.
REAL_GITLEAKS_PATH="$(command -v gitleaks 2>/dev/null || true)"
if [ -z "${REAL_GITLEAKS_PATH}" ] && [ -x "${HOME}/.local/bin/gitleaks" ]; then
  REAL_GITLEAKS_PATH="${HOME}/.local/bin/gitleaks"
fi

# /proc exposes initial parent environments on Linux; macOS has no equivalent
# fixture here. Both platforms still check inherited child environments and
# restoration for trusted Jira calls below.
JIRA_EXPECTED_PROC_LEAK=no
if [[ "$(uname -s)" != Linux ]]; then
  JIRA_EXPECTED_PROC_LEAK=unavailable
  echo 'SKIP: Jira parent /proc environment inspection (non-Linux host)'
fi

POST_SCRIPT="$(resolve_agent_script post-code "${SCRIPT_DIR}")"
if ! grep -q 'gha_echo' "${POST_SCRIPT}" || ! grep -q 'post_fail_to_issue' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-failure-reporting"
  echo "  ${POST_SCRIPT} missing gha_echo or post_fail_to_issue"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-failure-reporting"
fi

if ! grep -q 'forge_push_branch' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-signed-push"
  echo "  ${POST_SCRIPT} missing forge_push_branch"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-signed-push"
fi

# The Authored-by trailer the signed publish adds must not reach the PR body.
if ! grep -qF "sed '/^Authored-by:/d'" "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-strips-authored-by"
  echo "  ${POST_SCRIPT} does not drop Authored-by from the commit body"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-strips-authored-by"
fi

# The switch that keeps the publish on git push unless enabled.
if ! grep -q 'GITHUB_SIGNED_COMMITS' "${SCRIPT_DIR}/post-code.sh"; then
  echo "FAIL: bundled-script-has-signed-commits-switch"
  echo "  scripts/post-code.sh does not carry the GITHUB_SIGNED_COMMITS switch"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-signed-commits-switch"
fi

# harness/code.yaml ships GITHUB_SIGNED_COMMITS off, in its GitHub overlay
# only; the eval overlay the root config.yaml registers turns it on so the
# functional evals keep exercising the API path.
CODE_HARNESS="${SCRIPT_DIR}/../harness/code.yaml"
CODE_EVAL_HARNESS="${SCRIPT_DIR}/../eval/harness/code.yaml"
ROOT_CONFIG="${SCRIPT_DIR}/../config.yaml"
if [ "$(yq -r '[.overlays[] | select(.when == "runtime.forge == \"github\"") | .env.runner.GITHUB_SIGNED_COMMITS] | join(",")' "${CODE_HARNESS}")" = "false" ] \
   && [ "$(yq -r '[.env.runner.GITHUB_SIGNED_COMMITS, .env.sandbox.GITHUB_SIGNED_COMMITS, (.overlays[] | select(.when != "runtime.forge == \"github\"") | .env.runner.GITHUB_SIGNED_COMMITS, .env.sandbox.GITHUB_SIGNED_COMMITS)] | map(select(. != null)) | length' "${CODE_HARNESS}")" = "0" ]; then
  echo "PASS: code-harness-signed-commits-default-off"
else
  echo "FAIL: code-harness-signed-commits-default-off — GITHUB_SIGNED_COMMITS must be \"false\" in the GitHub overlay of harness/code.yaml and set nowhere else"
  FAILURES=$((FAILURES + 1))
fi
if yq -e '.base == "../../harness/code.yaml" and .env.runner.GITHUB_SIGNED_COMMITS == "true"' "${CODE_EVAL_HARNESS}" >/dev/null \
   && yq -e '.agents[] | select(.source == "eval/harness/code.yaml")' "${ROOT_CONFIG}" >/dev/null; then
  echo "PASS: eval-code-harness-signed-commits-on"
else
  echo "FAIL: eval-code-harness-signed-commits-on — eval/harness/code.yaml must extend harness/code.yaml with GITHUB_SIGNED_COMMITS \"true\" and be registered in config.yaml"
  FAILURES=$((FAILURES + 1))
fi

if ! grep -q 'install_gitleaks' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-gitleaks-install"
  echo "  ${POST_SCRIPT} missing install_gitleaks"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-gitleaks-install"
fi

if ! grep -q 'maybe_assign_pr' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-pr-assignee"
  echo "  ${POST_SCRIPT} missing maybe_assign_pr"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-pr-assignee"
fi

if ! grep -q 'CODE_AUTO_MERGE' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-auto-merge"
  echo "  ${POST_SCRIPT} missing CODE_AUTO_MERGE"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-auto-merge"
fi

if ! grep -q 'forge_ensure_label' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-ensure-label"
  echo "  ${POST_SCRIPT} missing forge_ensure_label"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-ensure-label"
fi

# Lib-defined code is only inlined into the bundle: in bundled mode check the
# bundle (so a stale bundle is caught), in source mode check the lib itself.
if [[ "${SCRIPT_TEST_TARGET:-source}" == "bundled" ]]; then
  CODE_OPS_TARGET="${POST_SCRIPT}"
  FAILURE_LIB_TARGET="${POST_SCRIPT}"
else
  CODE_OPS_TARGET="${SCRIPT_DIR}/lib/github-code-ops.lib.sh"
  FAILURE_LIB_TARGET="${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
fi

if ! grep -q 'forge_retry_transient gh pr create' "${CODE_OPS_TARGET}"; then
  echo "FAIL: create-pr-wrapped-in-transient-retry"
  echo "  ${CODE_OPS_TARGET} does not wrap gh pr create with forge_retry_transient"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: create-pr-wrapped-in-transient-retry"
fi

if ! grep -q 'fs:code:failed' "${FAILURE_LIB_TARGET}"; then
  echo "FAIL: post-failure-has-last-resort-label"
  echo "  ${FAILURE_LIB_TARGET} missing fs:code:failed last-resort label"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: post-failure-has-last-resort-label"
fi

# ---------------------------------------------------------------------------
# Test helper — reimplements the title-rewriting logic from post-code.sh
# so we can test it without a git repo or network access.
# ---------------------------------------------------------------------------
rewrite_title() {
  local commit_subject="$1"
  local issue_number="$2"
  local identity_mode="${3:-forge-native}"
  local inject_issue_scope="${4:-true}"

  if echo "${commit_subject}" | grep -qE '^[a-z]+\('; then
    echo "${commit_subject}"
  elif echo "${commit_subject}" | grep -qE '^[a-z]+: '; then
    if [ "${inject_issue_scope}" = "false" ]; then
      echo "${commit_subject}"
    elif [ "${identity_mode}" = "external" ]; then
      echo "${commit_subject}" | sed "s/^\([a-z]*\): /\1(${issue_number}): /"
    else
      echo "${commit_subject}" | sed "s/^\([a-z]*\): /\1(#${issue_number}): /"
    fi
  else
    echo "${commit_subject}"
  fi
}

run_test() {
  local test_name="$1"
  local commit_subject="$2"
  local issue_number="$3"
  local expected="$4"

  local actual
  actual="$(rewrite_title "${commit_subject}" "${issue_number}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  input:    '${commit_subject}' (issue #${issue_number})"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Test cases ---

# Plain conventional commit — should inject issue reference
run_test "fix-without-scope" \
  "fix: correct placeholder text in secrets page dropdowns" \
  "837" \
  "fix(#837): correct placeholder text in secrets page dropdowns"

run_test "feat-without-scope" \
  "feat: add CSV export support" \
  "42" \
  "feat(#42): add CSV export support"

run_test "chore-without-scope" \
  "chore: update dependencies" \
  "100" \
  "chore(#100): update dependencies"

run_test "docs-without-scope" \
  "docs: update contributing guide" \
  "55" \
  "docs(#55): update contributing guide"

run_test "refactor-without-scope" \
  "refactor: simplify error handling" \
  "200" \
  "refactor(#200): simplify error handling"

# Already has a scope — should NOT modify
run_test "already-has-issue-scope" \
  "fix(#837): correct placeholder text" \
  "837" \
  "fix(#837): correct placeholder text"

run_test "already-has-jira-scope" \
  "fix(KFLUXUI-1200): correct placeholder text" \
  "837" \
  "fix(KFLUXUI-1200): correct placeholder text"

run_test "already-has-component-scope" \
  "feat(api): add new endpoint" \
  "42" \
  "feat(api): add new endpoint"

# Non-conventional titles — should NOT modify
run_test "non-conventional-title" \
  "Add CSV export support" \
  "42" \
  "Add CSV export support"

run_test "uppercase-type" \
  "Fix: correct placeholder text" \
  "42" \
  "Fix: correct placeholder text"

run_test "no-colon" \
  "fix the placeholder text" \
  "42" \
  "fix the placeholder text"

# Edge cases
run_test "test-type" \
  "test: add unit tests for export" \
  "99" \
  "test(#99): add unit tests for export"

run_test "ci-type" \
  "ci: update workflow permissions" \
  "10" \
  "ci(#10): update workflow permissions"

# --- T1 guard (fullsend-ai/fullsend#1626): run the real block extracted from the bundled script ---
TITLE_GUARD="$(awk '/Injecting the scope runs after/ { on = 1 } on && /^$/ { exit } on' "${POST_SCRIPT}")"
guard_title() { # <gitlint content or "-" for none> <commit subject> <injected title>
  local dir COMMIT_SUBJECT="$2" PR_TITLE="$3"
  dir="$(mktemp -d)"
  [ "$1" = "-" ] || printf '%s\n' "$1" >"${dir}/.gitlint"
  (
    cd "${dir}" || exit 1
    # shellcheck disable=SC2317,SC2329 # stands in for the bundled helper, called via eval
    gha_echo() { echo "::${1}::${2:-}" >&2; }
    eval "${TITLE_GUARD}" 2>/dev/null
    echo "${PR_TITLE}"
  )
  rm -rf "${dir}"
}
check_guard() { # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS: $1"; else
    echo "FAIL: $1"; echo "  expected: '$2'"; echo "  actual:   '$3'"; FAILURES=$((FAILURES + 1)); fi
}
s1225="fix: add fix role to PerRepoDefaultRoles for review→fix dispatch loop" # 69 chars
t1225="fix(#1220): add fix role to PerRepoDefaultRoles for review→fix dispatch loop" # 76 chars
check_guard "t1-guard-reverts-over-limit" "${s1225}" \
  "$(guard_title $'[title-max-length]\nline-length=72' "${s1225}" "${t1225}")"
check_guard "t1-guard-default-72-without-section" "${s1225}" \
  "$(guard_title $'[general]\ncontrib=CT1' "${s1225}" "${t1225}")"
check_guard "t1-guard-keeps-under-limit" "${t1225}" \
  "$(guard_title $'[title-max-length]\nline-length=100' "${s1225}" "${t1225}")"
check_guard "t1-guard-keeps-exactly-at-limit" "${t1225}" \
  "$(guard_title $'[title-max-length]\nline-length = 76' "${s1225}" "${t1225}")"
check_guard "t1-guard-ignores-other-section-line-length" "${t1225}" \
  "$(guard_title $'[body-max-line-length]\nline-length=72\n[title-max-length]\nline-length=80' "${s1225}" "${t1225}")"
check_guard "t1-guard-no-gitlint" "${t1225}" "$(guard_title - "${s1225}" "${t1225}")"

actual_external_title="$(rewrite_title "fix: handle cross-forge work" "FSENDAI-4804" external)"
if [ "${actual_external_title}" != "fix(FSENDAI-4804): handle cross-forge work" ]; then
  echo "FAIL: external-tracker-title-uses-work-item-key"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: external-tracker-title-uses-work-item-key"
fi

# inject_issue_scope=false — leave a conventional-commit subject unchanged
actual_no_inject="$(rewrite_title "feat: add copy buttons" "2854" forge-native false)"
if [ "${actual_no_inject}" != "feat: add copy buttons" ]; then
  echo "FAIL: inject-issue-scope-false-skips-injection"
  echo "  expected: 'feat: add copy buttons'"
  echo "  actual:   '${actual_no_inject}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-false-skips-injection"
fi

actual_no_inject_area="$(rewrite_title "feat(ui): add copy buttons" "2854" forge-native false)"
if [ "${actual_no_inject_area}" != "feat(ui): add copy buttons" ]; then
  echo "FAIL: inject-issue-scope-false-preserves-area-scope"
  echo "  expected: 'feat(ui): add copy buttons'"
  echo "  actual:   '${actual_no_inject_area}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-false-preserves-area-scope"
fi

actual_no_inject_external="$(rewrite_title "fix: handle cross-forge work" "FSENDAI-4804" external false)"
if [ "${actual_no_inject_external}" != "fix: handle cross-forge work" ]; then
  echo "FAIL: inject-issue-scope-false-skips-external-injection"
  echo "  expected: 'fix: handle cross-forge work'"
  echo "  actual:   '${actual_no_inject_external}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-false-skips-external-injection"
fi

# Default (unset / true) still injects — covered by fix-without-scope above.
# Reading the flag from agent-result.json mirrors post-code.src.sh.
resolve_inject_issue_scope() {
  local result_json="$1"
  local value
  value="$(printf '%s' "${result_json}" | jq -r '.inject_issue_scope')"
  if [ "${value}" = "false" ]; then
    echo "false"
  else
    echo "true"
  fi
}

if [ "$(resolve_inject_issue_scope '{"target_branch":"main"}')" != "true" ]; then
  echo "FAIL: inject-issue-scope-absent-defaults-true"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-absent-defaults-true"
fi

if [ "$(resolve_inject_issue_scope '{"target_branch":"main","inject_issue_scope":true}')" != "true" ]; then
  echo "FAIL: inject-issue-scope-true-stays-true"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-true-stays-true"
fi

if [ "$(resolve_inject_issue_scope '{"target_branch":"main","inject_issue_scope":false}')" != "false" ]; then
  echo "FAIL: inject-issue-scope-false-reads-false"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: inject-issue-scope-false-reads-false"
fi

# closes_issue is read the same way: jq `//` would turn JSON false into
# "empty", so a partial implementation's opt-out would be lost.
resolve_closes_issue() {
  local value
  value="$(printf '%s' "$1" | jq -r '.closes_issue')"
  if [ "${value}" = "false" ]; then echo "false"; else echo "true"; fi
}

if [ "$(resolve_closes_issue '{"target_branch":"main"}')" != "true" ]; then
  echo "FAIL: closes-issue-absent-defaults-true"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: closes-issue-absent-defaults-true"
fi

if [ "$(resolve_closes_issue '{"target_branch":"main","closes_issue":false}')" != "false" ]; then
  echo "FAIL: closes-issue-false-reads-false"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: closes-issue-false-reads-false"
fi

if grep -q "closes_issue // empty" "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-reads-closes-issue-without-jq-alternative"
  echo "  ${POST_SCRIPT} still parses closes_issue with jq //, which drops JSON false"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-reads-closes-issue-without-jq-alternative"
fi

if ! grep -q 'inject_issue_scope' "${POST_SCRIPT}"; then
  echo "FAIL: bundled-script-has-inject-issue-scope"
  echo "  ${POST_SCRIPT} missing inject_issue_scope"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: bundled-script-has-inject-issue-scope"
fi

SKILL_FILE="${SCRIPT_DIR}/../skills/code-implementation/SKILL.md"
if grep -q 'Always include the issue number as a scope' "${SKILL_FILE}"; then
  echo "FAIL: skill-no-longer-always-injects-issue-scope"
  echo "  ${SKILL_FILE} still always injects the issue number as scope"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: skill-no-longer-always-injects-issue-scope"
fi

if ! grep -q 'inject_issue_scope: false' "${SKILL_FILE}"; then
  echo "FAIL: skill-documents-inject-issue-scope-opt-out"
  echo "  ${SKILL_FILE} missing inject_issue_scope: false guidance"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: skill-documents-inject-issue-scope-opt-out"
fi

if ! grep -q 'A scope MUST consist of a noun' "${SKILL_FILE}" \
  || ! grep -q 'describing a section of the codebase' "${SKILL_FILE}"; then
  echo "FAIL: skill-quotes-cc-v1-item-4-scope"
  echo "  ${SKILL_FILE} missing Conventional Commits v1.0.0 item 4 quote"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: skill-quotes-cc-v1-item-4-scope"
fi

if ! grep -q 'fix(parser):' "${SKILL_FILE}" || ! grep -q 'feat(#1234):' "${SKILL_FILE}"; then
  echo "FAIL: skill-has-cc-scope-examples"
  echo "  ${SKILL_FILE} missing area-scope/ticket-scope examples"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: skill-has-cc-scope-examples"
fi

# ---------------------------------------------------------------------------
# Test helper — reimplements the multi-commit title selection logic from
# post-code.sh so we can test it without a git repo or network access.
#
# Given a list of commit subjects (one per line) and a commit count,
# returns which subject would be used for the PR title.
# ---------------------------------------------------------------------------
select_commit_subject() {
  local commit_subjects="$1"  # newline-separated, in chronological order
  # Production code always picks the first commit's subject: for single-
  # commit PRs it is the only one; for multi-commit PRs it is the primary
  # work (later commits are follow-ups like lint fixes).
  echo "${commit_subjects}" | head -1
}

run_commit_select_test() {
  local test_name="$1"
  local commit_subjects="$2"
  local commit_count="$3"
  local expected="$4"

  local actual
  actual="$(select_commit_subject "${commit_subjects}" "${commit_count}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  commit_count: ${commit_count}"
    echo "  expected:     '${expected}'"
    echo "  actual:       '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Single commit — uses the only commit's subject (existing behavior)
run_commit_select_test "single-commit-uses-only-subject" \
  "feat(#42): add primary feature" \
  "1" \
  "feat(#42): add primary feature"

# Multiple commits — uses the first commit's subject (primary work)
run_commit_select_test "multi-commit-uses-first-subject" \
  "feat(#42): add primary feature
fix(#42): suppress lint warning" \
  "2" \
  "feat(#42): add primary feature"

# Three commits — still uses the first commit's subject
run_commit_select_test "three-commits-uses-first-subject" \
  "feat(#42): add dispatch triage support
fix(#42): suppress SC2153 shellcheck warning
chore(#42): update test fixtures" \
  "3" \
  "feat(#42): add dispatch triage support"

# ---------------------------------------------------------------------------
# Integration test — exercises the multi-commit title selection using a real
# git repo to verify the git log --reverse pipeline produces the correct
# subject.
# ---------------------------------------------------------------------------
MC_TMPDIR="$(mktemp -d)"

MC_REAL_GIT="$(which git)"
_mc_repo="${MC_TMPDIR}/repo"
${MC_REAL_GIT} init -q -b main "${_mc_repo}"
${MC_REAL_GIT} -C "${_mc_repo}" config user.email "test@example.com"
${MC_REAL_GIT} -C "${_mc_repo}" config user.name "Test"
echo "init" > "${_mc_repo}/README.md"
${MC_REAL_GIT} -C "${_mc_repo}" add README.md
${MC_REAL_GIT} -C "${_mc_repo}" commit -q -m "init"

_mc_merge_base="$(${MC_REAL_GIT} -C "${_mc_repo}" rev-parse HEAD)"

${MC_REAL_GIT} -C "${_mc_repo}" checkout -q -b agent/42-test
echo "feature" > "${_mc_repo}/feature.txt"
${MC_REAL_GIT} -C "${_mc_repo}" add feature.txt
${MC_REAL_GIT} -C "${_mc_repo}" commit -q -m "feat(#42): add primary feature"
_mc_first_commit="$(${MC_REAL_GIT} -C "${_mc_repo}" rev-parse HEAD)"
echo "fix" > "${_mc_repo}/fix.txt"
${MC_REAL_GIT} -C "${_mc_repo}" add fix.txt
${MC_REAL_GIT} -C "${_mc_repo}" commit -q -m "fix(#42): suppress lint warning"

# Reimplement the multi-commit title selection from post-code.src.sh
_mc_count="$(${MC_REAL_GIT} -C "${_mc_repo}" rev-list --count "${_mc_merge_base}..HEAD")"
if [ "${_mc_count}" -gt 1 ]; then
  _mc_subject="$(${MC_REAL_GIT} -C "${_mc_repo}" log --format='%s' --reverse "${_mc_merge_base}..HEAD" | sed -n '1p')"
else
  _mc_subject="$(${MC_REAL_GIT} -C "${_mc_repo}" log -1 --format='%s' HEAD)"
fi

if [ "${_mc_subject}" = "feat(#42): add primary feature" ]; then
  echo "PASS: multi-commit-git-integration-uses-first"
else
  echo "FAIL: multi-commit-git-integration-uses-first"
  echo "  commit_count: ${_mc_count}"
  echo "  expected:     'feat(#42): add primary feature'"
  echo "  actual:       '${_mc_subject}'"
  FAILURES=$((FAILURES + 1))
fi

# Verify post-code.src.sh and bundled post-code.sh actually use sed -n '1p' (not head -).
for _mc_script in "${SCRIPT_DIR}/post-code.src.sh" "${SCRIPT_DIR}/post-code.sh"; do
  if ! grep -qE "COMMIT_SUBJECT=.*sed -n '1p'" "${_mc_script}" || grep -qE "COMMIT_SUBJECT=.*head -" "${_mc_script}"; then
    echo "FAIL: multi-commit-script-uses-sed (${_mc_script})"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: multi-commit-script-uses-sed (${_mc_script##*/})"
  fi
done

# Multi-commit pipefail regression test — exercise the exact COMMIT_SUBJECT= pipeline
# from POST_SCRIPT against ~390KB of commit subject output to prove sed drains the stream without SIGPIPE 141.
# The size also makes the head -1 control below deterministic. head reads at
# most one pipe buffer (64KB by default on Linux and macOS) and exits, and git
# can refill at most one more buffer before the pipe closes. Past ~128KB, git
# always writes to the closed pipe and gets SIGPIPE. At the earlier ~98KB, git
# could finish first, so the control returned 0 intermittently on macOS.
_mc_pad="$(printf 'x%.0s' {1..32768})"
for _mc_i in $(seq 1 12); do
  echo "pad ${_mc_i}" >> "${_mc_repo}/fix.txt"
  ${MC_REAL_GIT} -C "${_mc_repo}" commit -q -am "fix(#42): padding commit ${_mc_i} ${_mc_pad}"
done

# Runs the extracted COMMIT_SUBJECT= line in a subshell. That line reads
# MERGE_BASE and assigns COMMIT_SUBJECT through eval, which the linter cannot
# see. PATH is scoped to the eval with a prefix assignment, so it does not
# leak into this subshell or into later tests.
_eval_commit_subject_pipefail() {
  (
    set -eo pipefail
    cd "${_mc_repo}"
    # shellcheck disable=SC2034
    MERGE_BASE="${_mc_merge_base}"
    PATH="$(dirname "${MC_REAL_GIT}"):${PATH}" eval "$1" || exit $?
    # shellcheck disable=SC2153
    printf '%s' "${COMMIT_SUBJECT}"
  )
}

_mc_pipefail_line="$(grep -m1 -E "COMMIT_SUBJECT=.*sed -n '1p'" "${POST_SCRIPT}" || true)"
if [ -z "${_mc_pipefail_line}" ]; then
  echo "FAIL: multi-commit-git-integration-pipefail-safe (COMMIT_SUBJECT pipeline not found)"
  FAILURES=$((FAILURES + 1))
else
  _mc_pipefail_exit=0
  _mc_pipefail_subject="$(_eval_commit_subject_pipefail "${_mc_pipefail_line}")" || _mc_pipefail_exit=$?

  if [ "${_mc_pipefail_exit}" -eq 0 ] && [ "${_mc_pipefail_subject}" = "feat(#42): add primary feature" ]; then
    echo "PASS: multi-commit-git-integration-pipefail-safe"
  else
    echo "FAIL: multi-commit-git-integration-pipefail-safe (exit=${_mc_pipefail_exit}, subject='${_mc_pipefail_subject}')"
    FAILURES=$((FAILURES + 1))
  fi

  _mc_sed_pat="sed -n '1p'"
  _mc_control_line="${_mc_pipefail_line//"${_mc_sed_pat}"/head -1}"
  _mc_control_exit=0
  _mc_control_subject="$(_eval_commit_subject_pipefail "${_mc_control_line}")" || _mc_control_exit=$?

  if [ "${_mc_control_exit}" -eq 141 ]; then
    echo "PASS: multi-commit-git-integration-control-head-sigpipe"
  else
    echo "FAIL: multi-commit-git-integration-control-head-sigpipe (expected exit=141, got exit=${_mc_control_exit}, subject='${_mc_control_subject}')"
    FAILURES=$((FAILURES + 1))
  fi
fi

# Single-commit case: rewind to initial feature commit and verify
${MC_REAL_GIT} -C "${_mc_repo}" reset -q --hard "${_mc_first_commit}"
_mc_count_single="$(${MC_REAL_GIT} -C "${_mc_repo}" rev-list --count "${_mc_merge_base}..HEAD")"
if [ "${_mc_count_single}" -gt 1 ]; then
  _mc_subject_single="$(${MC_REAL_GIT} -C "${_mc_repo}" log --format='%s' --reverse "${_mc_merge_base}..HEAD" | sed -n '1p')"
else
  _mc_subject_single="$(${MC_REAL_GIT} -C "${_mc_repo}" log -1 --format='%s' HEAD)"
fi

if [ "${_mc_subject_single}" = "feat(#42): add primary feature" ]; then
  echo "PASS: single-commit-git-integration-uses-last"
else
  echo "FAIL: single-commit-git-integration-uses-last"
  echo "  commit_count: ${_mc_count_single}"
  echo "  expected:     'feat(#42): add primary feature'"
  echo "  actual:       '${_mc_subject_single}'"
  FAILURES=$((FAILURES + 1))
fi

rm -rf "${MC_TMPDIR}"

# ---------------------------------------------------------------------------
# Test helper — reimplements the PR body assembly logic from post-code.sh
# so we can test it without a git repo or network access.
# ---------------------------------------------------------------------------
build_pr_body() {
  local commit_body="$1"
  local issue_number="$2"
  local branch="$3"
  local scan_range="$4"
  local pr_body_from_result="${5:-}"  # optional: agent-provided pr_body
  local pr_body_scan_status="${6:-skipped}"  # passed|blocked|error|skipped
  local closes_issue="${7:-true}"  # optional: "true" or "false"
  local identity_mode="${8:-forge-native}"
  local issue_url="${9:-}"

  local description=""
  if [ -n "${pr_body_from_result}" ]; then
    # Strip Signed-off-by globally, then trailing closing-keyword footers.
    local pr_body_clean
    pr_body_clean="$(printf '%s\n' "${pr_body_from_result}" | sed '/^Signed-off-by:/d')"
    description="$(printf '%s\n' "${pr_body_clean}" | awk '
      { lines[NR] = $0 }
      END {
        end = NR
        while (end > 0) {
          l = lines[end]
          if (l == "" || l ~ /^[Cc]lose[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Ff]ix(e[sd])? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]esolve[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]elated to (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/)
            end--
          else
            break
        }
        for (i = 1; i <= end; i++)
          print lines[i]
      }
    ')"
  fi

  # Fall back if pr_body was absent or stripped to empty
  if [ -z "${description}" ]; then
    if [ -z "${commit_body}" ]; then
      if [ "${identity_mode}" = "external" ]; then
        description="Automated implementation for ${issue_number}."
      else
        description="Automated implementation for issue #${issue_number}."
      fi
    else
      description="${commit_body}"
    fi
  fi

  local issue_reference
  if [ "${identity_mode}" = "external" ]; then
    issue_reference="Related to ${issue_url}"
  elif [ "${closes_issue}" = "false" ]; then
    issue_reference="Related to #${issue_number}"
  else
    issue_reference="Closes #${issue_number}"
  fi

  local pr_body_scan_line
  case "${pr_body_scan_status}" in
    passed)  pr_body_scan_line="- [x] PR body secret scan passed (gitleaks — no-git)" ;;
    blocked) pr_body_scan_line="- [x] PR body secret scan: blocked, fell back to commit body" ;;
    error)   pr_body_scan_line="- [x] PR body secret scan: error, fell back to commit body" ;;
    *)       pr_body_scan_line="- [x] PR body secret scan: N/A (commit body path)" ;;
  esac

  echo "${description}

---

${issue_reference}

### Post-script verification

- [x] Branch is not main/master (\`${branch}\`)
- [x] Secret scan passed (gitleaks — \`${scan_range}\`)
${pr_body_scan_line}"
}

run_body_test() {
  local test_name="$1"
  local commit_body="$2"
  local issue_number="$3"
  local branch="$4"
  local check_pattern="$5"
  local expect_present="$6"  # "yes" or "no"

  local actual
  actual="$(build_pr_body "${commit_body}" "${issue_number}" "${branch}" "abc123..def456")"

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# --- PR body test cases ---

# Body should contain exactly one Closes line (the footer one)
run_body_test "closes-appears-once" \
  "Fix the widget rendering." \
  "42" "agent/42-fix-widget" \
  "Closes #42" "yes"

# Body should NOT contain a Changed files section
run_body_test "no-changed-files-section" \
  "Fix the widget rendering." \
  "42" "agent/42-fix-widget" \
  "Changed files" "no"

# Body should NOT contain a Created by footer
run_body_test "no-created-by-footer" \
  "Fix the widget rendering." \
  "42" "agent/42-fix-widget" \
  "Created by" "no"

# Empty commit body should use fallback description
run_body_test "empty-body-fallback" \
  "" \
  "99" "agent/99-add-feature" \
  "Automated implementation for issue #99." "yes"

external_body="$(build_pr_body "" "FSENDAI-4804" "agent/FSENDAI-4804-fix" "abc123..def456" "" skipped true external "https://redhat.atlassian.net/browse/FSENDAI-4804")"
if ! grep -qF "Related to https://redhat.atlassian.net/browse/FSENDAI-4804" <<<"${external_body}" \
   || grep -qF "Closes #" <<<"${external_body}"; then
  echo "FAIL: external-tracker-body-links-work-item-without-forge-close"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: external-tracker-body-links-work-item-without-forge-close"
fi

# Empty commit body should still not have Changed files
run_body_test "empty-body-no-changed-files" \
  "" \
  "99" "agent/99-add-feature" \
  "Changed files" "no"

# Empty commit body should still not have Created by
run_body_test "empty-body-no-created-by" \
  "" \
  "99" "agent/99-add-feature" \
  "Created by" "no"

# Verify the Closes line count is exactly 1
count_closes_test() {
  local test_name="$1"
  local commit_body="$2"
  local issue_number="$3"

  local actual
  actual="$(build_pr_body "${commit_body}" "${issue_number}" "branch" "range")"
  local count
  count="$(echo "${actual}" | grep -c "Closes #${issue_number}" || true)"

  if [ "${count}" -ne 1 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected exactly 1 'Closes #${issue_number}', found ${count}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

count_closes_test "single-closes-with-body" \
  "Fix rendering bug in the widget component." "42"

count_closes_test "single-closes-empty-body" \
  "" "99"

# Verify pr_body path strips Closes lines (agent may include them)
count_closes_pr_body_test() {
  local test_name="$1"
  local pr_body="$2"
  local issue_number="$3"

  local actual
  actual="$(build_pr_body "" "${issue_number}" "agent/${issue_number}-fix" "abc123..def456" "${pr_body}")"

  local count
  count=$(echo "${actual}" | grep -c "Closes #${issue_number}" || true)

  if [ "${count}" -ne 1 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected exactly 1 'Closes #${issue_number}', found ${count}"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

count_closes_pr_body_test "single-closes-pr-body-with-closes" \
  "## Summary

Implemented widget rendering.

Closes #42" "42"

count_closes_pr_body_test "single-closes-pr-body-with-cross-repo-closes" \
  "## Summary

Implemented widget rendering.

Closes fullsend-ai/agents#42" "42"

# --- pr_body path test cases ---

# Helper for pr_body tests (fifth arg is pr_body from result file)
run_pr_body_test() {
  local test_name="$1"
  local pr_body="$2"
  local issue_number="$3"
  local branch="$4"
  local check_pattern="$5"
  local expect_present="$6"  # "yes" or "no"

  local actual
  actual="$(build_pr_body "" "${issue_number}" "${branch}" "abc123..def456" "${pr_body}")"

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# pr_body provided by agent should appear in final PR body
run_pr_body_test "pr-body-from-result" \
  $'## Summary\n\nAdded widget rendering.\n\n## Testing\n\nManual test.' \
  "42" "agent/42-widget" \
  "Added widget rendering." "yes"

# pr_body should NOT be word-wrapped (it's verbatim)
run_pr_body_test "pr-body-verbatim" \
  $'## Summary\n\nThis is a very long line that would normally be word-wrapped by the legacy commit-body awk logic but should remain intact when coming from pr_body.' \
  "42" "agent/42-widget" \
  "This is a very long line that would normally be word-wrapped by the legacy commit-body awk logic but should remain intact when coming from pr_body." "yes"

# pr_body that strips to empty should fall back to automated description
run_pr_body_test "pr-body-strips-to-empty" \
  $'Closes #42' \
  "42" "agent/42-widget" \
  "Automated implementation for issue #42." "yes"

# Cross-repo Closes in trailing footer should be stripped
run_pr_body_test "pr-body-cross-repo-closes" \
  $'## Summary\n\nImplemented widget rendering.\n\nCloses fullsend-ai/agents#42' \
  "42" "agent/42-widget" \
  "Closes fullsend-ai/agents#42" "no"

# Closes-like line in body content (not footer) should be preserved
run_pr_body_test "pr-body-closes-in-content-preserved" \
  $'## Summary\n\nThis fixes the issue where Closes #99 was not handled.\n\n## Testing\n\nManual test.' \
  "42" "agent/42-widget" \
  "Closes #99 was not handled" "yes"

# Multiple trailing blank lines before footer should all be stripped
count_closes_pr_body_test "pr-body-trailing-blanks-before-footer" \
  $'## Summary\n\nDid the thing.\n\n\n\nCloses #42' "42"

# GitHub auto-close keyword variants should be stripped from footer
run_pr_body_test "pr-body-fixes-keyword-stripped" \
  $'## Summary\n\nFixed the bug.\n\nFixes #42' \
  "42" "agent/42-widget" \
  "Fixes #42" "no"

run_pr_body_test "pr-body-resolves-keyword-stripped" \
  $'## Summary\n\nResolved the issue.\n\nResolves #42' \
  "42" "agent/42-widget" \
  "Resolves #42" "no"

# pr_body strips to empty with non-empty commit body — should fall back to
# commit body, not the generic placeholder
pr_body_fallback_test() {
  local actual
  actual="$(build_pr_body "Fix widget rendering bug in dark mode." "42" "agent/42-widget" "abc123..def456" "Closes #42")"

  if echo "${actual}" | grep -qF "Automated implementation"; then
    echo "FAIL: pr-body-strips-to-empty-falls-back-to-commit-body"
    echo "  expected commit body, got generic placeholder"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! echo "${actual}" | grep -qF "Fix widget rendering bug in dark mode."; then
    echo "FAIL: pr-body-strips-to-empty-falls-back-to-commit-body"
    echo "  expected commit body content not found"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: pr-body-strips-to-empty-falls-back-to-commit-body"
}
pr_body_fallback_test

# Signed-off-by mid-body should be stripped (global, not trailing-only)
run_pr_body_test "pr-body-signoff-mid-body-stripped" \
  $'## Summary\n\nDid the thing.\n\nSigned-off-by: bot <bot@noreply.github.com>\n\n## Testing\n\nManual test.' \
  "42" "agent/42-widget" \
  "Signed-off-by" "no"

# Closing keyword with trailing prose on the same line should be preserved
run_pr_body_test "pr-body-closes-trailing-prose-preserved" \
  $'## Summary\n\nDid the thing.\n\nCloses #42 but leaves a follow-up needed for the migration script.' \
  "42" "agent/42-widget" \
  "Closes #42 but leaves a follow-up needed for the migration script." "yes"

# ---------------------------------------------------------------------------
# closes_issue=false test cases — partial implementations should use
# "Related to" instead of "Closes" in the PR body footer.
# ---------------------------------------------------------------------------
run_closes_issue_test() {
  local test_name="$1"
  local commit_body="$2"
  local issue_number="$3"
  local closes_issue="$4"
  local check_pattern="$5"
  local expect_present="$6"  # "yes" or "no"

  local actual
  actual="$(build_pr_body "${commit_body}" "${issue_number}" "agent/${issue_number}-fix" "abc123..def456" "" "skipped" "${closes_issue}")"

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# Full implementation (default) — should use "Closes"
run_closes_issue_test "closes-issue-true-uses-closes" \
  "Fix the widget rendering." "42" "true" \
  "Closes #42" "yes"

# Full implementation — should NOT contain "Related to"
run_closes_issue_test "closes-issue-true-no-related-to" \
  "Fix the widget rendering." "42" "true" \
  "Related to #42" "no"

# Partial implementation — should use "Related to"
run_closes_issue_test "closes-issue-false-uses-related-to" \
  "Partial fix for the widget rendering." "42" "false" \
  "Related to #42" "yes"

# Partial implementation — should NOT contain "Closes"
run_closes_issue_test "closes-issue-false-no-closes" \
  "Partial fix for the widget rendering." "42" "false" \
  "Closes #42" "no"

# Default (omitted) — should use "Closes"
run_closes_issue_test_default() {
  local actual
  actual="$(build_pr_body "Fix rendering." "99" "agent/99-fix" "abc..def")"

  if ! echo "${actual}" | grep -qF "Closes #99"; then
    echo "FAIL: closes-issue-default-uses-closes"
    echo "  expected 'Closes #99' in body"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: closes-issue-default-uses-closes"
}
run_closes_issue_test_default

# Partial implementation with pr_body from result — should use "Related to"
closes_issue_pr_body_test() {
  local actual
  actual="$(build_pr_body "" "42" "agent/42-fix" "abc..def" \
    $'## Summary\n\nPartial implementation.' "passed" "false")"

  if ! echo "${actual}" | grep -qF "Related to #42"; then
    echo "FAIL: closes-issue-false-with-pr-body"
    echo "  expected 'Related to #42' in body"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi
  if echo "${actual}" | grep -qF "Closes #42"; then
    echo "FAIL: closes-issue-false-with-pr-body"
    echo "  expected NO 'Closes #42' in body"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: closes-issue-false-with-pr-body"
}
closes_issue_pr_body_test

# ---------------------------------------------------------------------------
# Test: commit-body fallback with closes_issue=false and 'Related to #N'
# in commit body — verifies the resulting PR body contains exactly one
# 'Related to' reference (no duplication).
#
# Reimplements extract_commit_body without git, then feeds the result
# through build_pr_body to test the full pipeline.
# ---------------------------------------------------------------------------
count_related_to_commit_body_test() {
  local test_name="$1"
  local raw_commit_body="$2"
  local issue_number="$3"

  # Reimplement extract_commit_body without git (mirrors post-code.src.sh)
  local processed
  processed="$(printf '%s\n' "${raw_commit_body}" \
    | sed '/^Signed-off-by:/d' \
    | sed '/^Authored-by:/d' \
    | sed '/^Closes #/d' \
    | sed '/^Related to #/d' \
    | sed -e ':a' -e '/^\n*$/{' -e '$d' -e 'N' -e 'ba' -e '}')"
  processed="$(echo "${processed}" | awk '
    /^$/           { if (buf) print buf; print; buf=""; next }
    /^[-*#>]|^  /  { if (buf) print buf; buf=""; print; next }
    /^Closes /     { if (buf) print buf; buf=""; print; next }
    /^Related to / { if (buf) print buf; buf=""; print; next }
                   { buf = (buf ? buf " " $0 : $0) }
    END            { if (buf) print buf }
  ')"

  local actual
  actual="$(build_pr_body "${processed}" "${issue_number}" "agent/${issue_number}-fix" "abc123..def456" "" "skipped" "false")"

  local count
  count=$(echo "${actual}" | grep -c "Related to #${issue_number}" || true)

  if [ "${count}" -ne 1 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected exactly 1 'Related to #${issue_number}', found ${count}"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

count_related_to_commit_body_test "single-related-to-commit-body-fallback" \
  "Partial fix for widget rendering.

Related to #42" "42"

# Test: pr_body path with closes_issue=false and trailing 'Related to #N'
# footer — verifies the footer stripping awk removes it before the script
# appends its own, so the final PR body contains exactly one reference.
count_related_to_pr_body_test() {
  local test_name="$1"
  local pr_body="$2"
  local issue_number="$3"

  local actual
  actual="$(build_pr_body "" "${issue_number}" "agent/${issue_number}-fix" "abc123..def456" "${pr_body}" "passed" "false")"

  local count
  count=$(echo "${actual}" | grep -c "Related to #${issue_number}" || true)

  if [ "${count}" -ne 1 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected exactly 1 'Related to #${issue_number}', found ${count}"
    echo "  in body:"
    echo "${actual}" | sed 's/^/    /'
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

count_related_to_pr_body_test "single-related-to-pr-body-with-related-to" \
  "## Summary

Partial implementation.

Related to #42" "42"

# ---------------------------------------------------------------------------
# Test helper — reimplements the no-op detection logic from post-code.sh
# so we can test it without a git repo or network access.
#
# Returns the exit code and message the postscript would produce.
# ---------------------------------------------------------------------------
detect_noop() {
  local branch="$1"
  local changed_files="$2"

  # Step 1: branch check (mirrors lines 64-67 of post-code.sh)
  if [ -z "${branch}" ] || [ "${branch}" = "main" ] || [ "${branch}" = "master" ]; then
    echo "noop:branch:Agent did not create a feature branch (current: '${branch:-detached HEAD}') — nothing to do"
    return 0
  fi

  # Step 2: changed files check (mirrors lines 84-87 of post-code.sh)
  if [ -z "${changed_files}" ]; then
    echo "noop:files:No changed files in agent's commit(s) — nothing to do"
    return 0
  fi

  echo "proceed"
  return 0
}

run_noop_test() {
  local test_name="$1"
  local branch="$2"
  local changed_files="$3"
  local expected_prefix="$4"  # "noop:branch", "noop:files", or "proceed"

  local actual
  actual="$(detect_noop "${branch}" "${changed_files}")"

  if [[ "${actual}" != ${expected_prefix}* ]]; then
    echo "FAIL: ${test_name}"
    echo "  branch:         '${branch}'"
    echo "  changed_files:  '${changed_files}'"
    echo "  expected prefix: '${expected_prefix}'"
    echo "  actual:          '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- No-op detection test cases ---

# On main with no changes → exit 0, noop via branch check
run_noop_test "noop-on-main-no-changes" \
  "main" "" "noop:branch"

# On master with no changes → exit 0, noop via branch check
run_noop_test "noop-on-master-no-changes" \
  "master" "" "noop:branch"

# Detached HEAD (empty branch) with no changes → exit 0, noop via branch check
run_noop_test "noop-detached-head" \
  "" "" "noop:branch"

# Feature branch with no file changes → exit 0, noop via files check
run_noop_test "noop-feature-branch-no-changes" \
  "agent/42-fix-widget" "" "noop:files"

# Feature branch WITH file changes → proceed (existing behavior)
run_noop_test "proceed-feature-branch-with-changes" \
  "agent/42-fix-widget" "src/widget.go" "proceed"

# On main but with changes → still noop (branch check comes first)
run_noop_test "noop-on-main-with-changes" \
  "main" "src/widget.go" "noop:branch"

# ---------------------------------------------------------------------------
# Test helper — reimplements uncommitted-work detection from post-code.src.sh
# so we can test porcelain filtering without a git repo.
# ---------------------------------------------------------------------------
AGENT_ARTIFACT_PATTERNS=".agentready/ .fullsend-workspace/ .fullsend-cache/"

is_agent_artifact_path() {
  local file="$1"
  local pattern dir
  for pattern in ${AGENT_ARTIFACT_PATTERNS}; do
    dir="${pattern%/}"
    case "${file}" in
      "${dir}"/*|"${dir}") return 0 ;;
      */"${dir}"/*|*/"${dir}") return 0 ;;
    esac
  done
  return 1
}

filter_uncommitted_work() {
  local porcelain="$1"
  if [ -z "${porcelain}" ]; then
    printf ''
    return 0
  fi

  local filtered="" line path
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -z "${line}" ] && continue
    path="${line#???}"
    case "${path}" in
      *" -> "*) path="${path##* -> }" ;;
    esac
    path="${path#\"}"
    path="${path%\"}"
    if is_agent_artifact_path "${path}"; then
      continue
    fi
    if [ -n "${filtered}" ]; then
      filtered="${filtered}"$'\n'"${line}"
    else
      filtered="${line}"
    fi
  done <<< "${porcelain}"
  printf '%s' "${filtered}"
}

decide_uncommitted_work() {
  local branch="$1"
  local changed_files="$2"
  local porcelain="$3"

  local dirty
  dirty="$(filter_uncommitted_work "${porcelain}")"

  if [ -z "${branch}" ] || [ "${branch}" = "main" ] || [ "${branch}" = "master" ]; then
    if [ -n "${dirty}" ]; then
      echo "fail:uncommitted:${dirty}"
      return 1
    fi
    echo "noop:branch"
    return 0
  fi

  if [ -z "${changed_files}" ]; then
    if [ -n "${dirty}" ]; then
      echo "fail:uncommitted:${dirty}"
      return 1
    fi
    echo "noop:files"
    return 0
  fi

  echo "proceed"
  return 0
}

run_uncommitted_work_test() {
  local test_name="$1"
  local branch="$2"
  local changed_files="$3"
  local porcelain="$4"
  local expected_prefix="$5"
  local expect_rc="$6"

  local actual rc=0
  actual="$(decide_uncommitted_work "${branch}" "${changed_files}" "${porcelain}")" || rc=$?

  if [ "${rc}" -ne "${expect_rc}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected rc: ${expect_rc}"
    echo "  actual rc:   ${rc}"
    echo "  actual:      ${actual}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ "${actual}" != ${expected_prefix}* ]]; then
    echo "FAIL: ${test_name}"
    echo "  expected prefix: '${expected_prefix}'"
    echo "  actual:          '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Staged files on a feature branch with no commits → fail, not no-op
run_uncommitted_work_test "uncommitted-staged-on-feature-fails" \
  "agent/42-fix-widget" "" $'M  src/widget.go' \
  "fail:uncommitted" 1

# Untracked files on a feature branch with no commits → fail
run_uncommitted_work_test "uncommitted-untracked-on-feature-fails" \
  "agent/42-fix-widget" "" $'?? scripts/openshell_job.sh' \
  "fail:uncommitted" 1

# Staged files on main (no feature branch) → fail, not no-op
run_uncommitted_work_test "uncommitted-staged-on-main-fails" \
  "main" "" $'A  src/widget.go' \
  "fail:uncommitted" 1

# Clean tree on a feature branch with no commits → still a genuine no-op
run_uncommitted_work_test "clean-feature-branch-still-noop" \
  "agent/42-fix-widget" "" "" \
  "noop:files" 0

# Agent working-dir artifacts only → still a genuine no-op
run_uncommitted_work_test "agent-artifact-untracked-still-noop" \
  "agent/42-fix-widget" "" $'?? .agentready/scratch.txt' \
  "noop:files" 0

# Mixed real files + artifacts → fail and keep the real file in the listing
run_uncommitted_work_test "mixed-real-and-artifact-fails" \
  "agent/42-fix-widget" "" $'M  src/widget.go\n?? .fullsend-workspace/tmp' \
  "fail:uncommitted:M  src/widget.go" 1

# fullsend fetch-cache files only (detached HEAD) → still a genuine no-op
run_uncommitted_work_test "fullsend-cache-only-still-noop" \
  "" "" $'?? .fullsend/.fullsend-cache/fetch-audit.jsonl\n?? .fullsend/.fullsend-cache/resources/sha256/abc123/content\n?? .fullsend/.fullsend-cache/resources/sha256/abc123/metadata.json' \
  "noop:branch" 0

# fullsend fetch-cache files + a real source change → fail, list only the real file
run_uncommitted_work_test "fullsend-cache-plus-real-change-fails" \
  "agent/42-fix-widget" "" $'?? .fullsend/.fullsend-cache/fetch-audit.jsonl\n M src/widget.go' \
  "fail:uncommitted: M src/widget.go" 1

# fullsend fetch-cache files + modified .fullsend/config.yaml → fail
run_uncommitted_work_test "fullsend-cache-plus-config-change-fails" \
  "agent/42-fix-widget" "" $'?? .fullsend/.fullsend-cache/fetch-audit.jsonl\n M .fullsend/config.yaml' \
  "fail:uncommitted: M .fullsend/config.yaml" 1

# Renames in porcelain use "old -> new"; the destination must be checked
run_uncommitted_work_test "rename-to-real-file-fails" \
  "agent/42-fix-widget" "" $'R  old.go -> src/new.go' \
  "fail:uncommitted" 1

run_uncommitted_work_test "rename-to-artifact-still-noop" \
  "agent/42-fix-widget" "" $'R  scratch.txt -> .agentready/scratch.txt' \
  "noop:files" 0

# Feature branch WITH commits proceeds even if the tree is also dirty
run_uncommitted_work_test "committed-changes-proceed" \
  "agent/42-fix-widget" "src/widget.go" $' M src/widget.go' \
  "proceed" 0

# ---------------------------------------------------------------------------
# Test helper — reimplements the stale branch cleanup decision logic from
# post-code.sh section 7a. Given whether a remote branch exists and whether
# an open PR references it, returns the action the script would take.
# ---------------------------------------------------------------------------
decide_stale_branch_action() {
  local remote_ref="$1"   # non-empty if remote branch exists
  local open_pr_num="$2"  # non-empty if an open PR uses the branch

  if [ -z "${remote_ref}" ]; then
    echo "skip:no-remote-branch"
    return 0
  fi

  if [ -z "${open_pr_num}" ]; then
    echo "delete:stale-branch"
    return 0
  fi

  echo "keep:open-pr:${open_pr_num}"
  return 0
}

run_stale_branch_test() {
  local test_name="$1"
  local remote_ref="$2"
  local open_pr_num="$3"
  local expected_prefix="$4"

  local actual
  actual="$(decide_stale_branch_action "${remote_ref}" "${open_pr_num}")"

  if [[ "${actual}" != ${expected_prefix}* ]]; then
    echo "FAIL: ${test_name}"
    echo "  remote_ref:      '${remote_ref}'"
    echo "  open_pr_num:     '${open_pr_num}'"
    echo "  expected prefix: '${expected_prefix}'"
    echo "  actual:          '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Stale branch cleanup test cases ---

# No remote branch → skip (normal first push)
run_stale_branch_test "no-remote-branch" \
  "" "" "skip:no-remote-branch"

# Remote branch exists, no open PR → delete stale branch
run_stale_branch_test "stale-branch-no-pr" \
  "abc123 refs/heads/agent/42-fix-widget" "" "delete:stale-branch"

# Remote branch exists, open PR → keep branch (push will update PR)
run_stale_branch_test "branch-with-open-pr" \
  "abc123 refs/heads/agent/42-fix-widget" "99" "keep:open-pr"

# ---------------------------------------------------------------------------
# Test helper — reimplements the agent artifact stripping logic from
# post-code.sh section 2b. Given a list of changed files, returns which
# files would be stripped as agent artifacts.
# ---------------------------------------------------------------------------
strip_agent_artifacts() {
  local changed_files="$1"
  local agent_artifact_patterns=".agentready/ .fullsend-workspace/ .fullsend-cache/"
  local stripped=""

  for file in ${changed_files}; do
    local is_artifact=false
    for pattern in ${agent_artifact_patterns}; do
      local dir="${pattern%/}"
      case "${file}" in
        "${dir}"/*|"${dir}") is_artifact=true; break ;;
        */"${dir}"/*|*/"${dir}") is_artifact=true; break ;;
      esac
    done
    if [ "${is_artifact}" = "true" ]; then
      stripped="${stripped} ${file}"
    fi
  done

  echo "${stripped}" | xargs
}

run_artifact_test() {
  local test_name="$1"
  local changed_files="$2"
  local expected_stripped="$3"

  local actual
  actual="$(strip_agent_artifacts "${changed_files}")"

  if [ "${actual}" != "${expected_stripped}" ]; then
    echo "FAIL: ${test_name}"
    echo "  changed_files:     '${changed_files}'"
    echo "  expected stripped: '${expected_stripped}'"
    echo "  actual stripped:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Agent artifact stripping test cases ---

# .agentready/ files should be stripped
run_artifact_test "strip-agentready-file" \
  ".agentready/assessment.json src/main.go" \
  ".agentready/assessment.json"

# .fullsend-workspace/ files should be stripped
run_artifact_test "strip-fullsend-workspace-file" \
  ".fullsend-workspace/scratch.txt src/main.go" \
  ".fullsend-workspace/scratch.txt"

# fullsend fetch cache under .fullsend/ is stripped; .fullsend/config.yaml is kept
run_artifact_test "strip-fullsend-cache-keep-config" \
  ".fullsend/.fullsend-cache/x .fullsend/config.yaml src/main.go" \
  ".fullsend/.fullsend-cache/x"

# Nested paths should also be stripped
run_artifact_test "strip-nested-agentready" \
  "subdir/.agentready/data.json src/main.go" \
  "subdir/.agentready/data.json"

# Normal files should not be stripped
run_artifact_test "keep-normal-files" \
  "src/main.go internal/handler.go" \
  ""

# Multiple artifacts stripped together
run_artifact_test "strip-multiple-artifacts" \
  ".agentready/a.json .fullsend-workspace/b.txt src/main.go" \
  ".agentready/a.json .fullsend-workspace/b.txt"

# Empty input should produce no stripping
run_artifact_test "strip-empty-input" \
  "" \
  ""

# Signed-off-by trailer stripping is covered by scripts/signoff-strip-test.sh,
# which exercises the real rewrite (git filter-branch / git commit --amend)
# against real repositories: identity and date preservation, commit counts,
# authorship scoping, the folded-subject case, and the failure paths.

# ---------------------------------------------------------------------------
# Test helper — reimplements the pre-commit auto-fix retry decision logic
# from post-code.sh section 5. Given a pre-commit exit code and whether
# unstaged changes exist, returns the action the script would take.
# ---------------------------------------------------------------------------
decide_precommit_retry() {
  local precommit_rc="$1"          # 0 = passed, 1 = failed
  local has_unstaged="$2"          # "yes" or "no"
  local retry_precommit_rc="$3"    # 0 = passed on retry, 1 = still fails (ignored if no retry)
  local retry_has_unstaged="${4:-no}"  # "yes" if retry left unstaged changes

  if [ "${precommit_rc}" -eq 0 ]; then
    echo "pass:clean"
    return 0
  fi

  # Pre-commit failed — check for auto-fixed files
  if [ "${has_unstaged}" = "yes" ]; then
    if [ "${retry_precommit_rc}" -eq 0 ]; then
      if [ "${retry_has_unstaged}" = "yes" ]; then
        echo "blocked:retry-left-unstaged"
      else
        echo "pass:auto-fixed"
      fi
    else
      echo "blocked:retry-failed"
    fi
  else
    echo "blocked:no-auto-fix"
  fi
}

run_precommit_retry_test() {
  local test_name="$1"
  local precommit_rc="$2"
  local has_unstaged="$3"
  local retry_precommit_rc="$4"
  local expected="$5"
  local retry_has_unstaged="${6:-no}"

  local actual
  actual="$(decide_precommit_retry "${precommit_rc}" "${has_unstaged}" "${retry_precommit_rc}" "${retry_has_unstaged}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  precommit_rc:         '${precommit_rc}'"
    echo "  has_unstaged:         '${has_unstaged}'"
    echo "  retry_precommit_rc:   '${retry_precommit_rc}'"
    echo "  retry_has_unstaged:   '${retry_has_unstaged}'"
    echo "  expected:             '${expected}'"
    echo "  actual:               '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Pre-commit auto-fix retry test cases ---

# Pre-commit passes on first run → no retry needed
run_precommit_retry_test "precommit-passes-first-run" \
  "0" "no" "0" "pass:clean"

# Pre-commit fails, hooks auto-fixed files, retry succeeds
run_precommit_retry_test "precommit-auto-fix-retry-succeeds" \
  "1" "yes" "0" "pass:auto-fixed"

# Pre-commit fails, hooks auto-fixed files, retry still fails
run_precommit_retry_test "precommit-auto-fix-retry-fails" \
  "1" "yes" "1" "blocked:retry-failed"

# Pre-commit fails, no unstaged changes (genuine failure)
run_precommit_retry_test "precommit-genuine-failure" \
  "1" "no" "0" "blocked:no-auto-fix"

# Pre-commit passes but unstaged changes exist (e.g. hook wrote a log file)
run_precommit_retry_test "precommit-passes-with-unstaged" \
  "0" "yes" "0" "pass:clean"

# Pre-commit fails, auto-fix retry passes, but retry left unstaged changes
run_precommit_retry_test "precommit-retry-passes-but-left-unstaged" \
  "1" "yes" "0" "blocked:retry-left-unstaged" "yes"

# ---------------------------------------------------------------------------
# Test helper — reimplements the FULLSEND_VALIDATED_ITERATION_DIR selection
# logic from post-code.src.sh's target-branch resolution. Given an env var
# value and a set of files on disk, returns which result file (if any) would
# be selected.
#
# Mirrors the two-branch logic: expected filename (agent-result.json)
# -> no silent rescan (degrades to empty, matching this script's existing
# soft-fallback-to-default-branch behavior rather than a hard failure).
# ---------------------------------------------------------------------------
resolve_code_result() {
  local validated_dir="$1"  # value of FULLSEND_VALIDATED_ITERATION_DIR ("" = unset)
  local run_dir="$2"        # directory containing iteration-*/output/

  if [ -n "${validated_dir}" ]; then
    if [ -f "${validated_dir}/agent-result.json" ]; then
      echo "${validated_dir}/agent-result.json"
    else
      echo ""
    fi
  else
    local result=""
    for dir in "${run_dir}"/iteration-*/output; do
      if [ -f "${dir}/agent-result.json" ]; then
        result="${dir}/agent-result.json"
      fi
    done
    echo "${result}"
  fi
}

RESOLVE_TMPDIR="$(mktemp -d)"

run_resolve_code_test() {
  local test_name="$1"
  local setup_fn="$2"
  local expected="$3"

  local run_dir="${RESOLVE_TMPDIR}/${test_name}"
  local validated_dir="${run_dir}/validated-output"
  mkdir -p "${run_dir}"

  ${setup_fn} "${run_dir}" "${validated_dir}"

  local actual
  actual="$(resolve_code_result "${validated_dir}" "${run_dir}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_resolve_code_test_unset() {
  local test_name="$1"
  local setup_fn="$2"
  local expected="$3"

  local run_dir="${RESOLVE_TMPDIR}/${test_name}"
  mkdir -p "${run_dir}"

  ${setup_fn} "${run_dir}" ""

  local actual
  actual="$(resolve_code_result "" "${run_dir}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Setup: validated dir has agent-result.json
setup_code_expected() {
  local run_dir="$1"
  local validated_dir="$2"
  mkdir -p "${validated_dir}"
  echo '{}' > "${validated_dir}/agent-result.json"
  # Also place a file in iteration-2 to verify it's NOT used.
  mkdir -p "${run_dir}/iteration-2/output"
  echo '{}' > "${run_dir}/iteration-2/output/agent-result.json"
}

# Setup: validated dir has neither filename
setup_code_neither() {
  local run_dir="$1"
  local validated_dir="$2"
  mkdir -p "${validated_dir}"
}

# Setup: env var unset, iteration dirs present (backward compat)
setup_code_iteration_scan() {
  local run_dir="$1"
  mkdir -p "${run_dir}/iteration-1/output"
  mkdir -p "${run_dir}/iteration-2/output"
  echo '{}' > "${run_dir}/iteration-1/output/agent-result.json"
  echo '{}' > "${run_dir}/iteration-2/output/agent-result.json"
}

run_resolve_code_test "code-validated-dir-expected-filename" \
  setup_code_expected \
  "${RESOLVE_TMPDIR}/code-validated-dir-expected-filename/validated-output/agent-result.json"

run_resolve_code_test "code-validated-dir-neither-filename-degrades-to-empty" \
  setup_code_neither \
  ""

run_resolve_code_test_unset "code-unset-falls-back-to-scan" \
  setup_code_iteration_scan \
  "${RESOLVE_TMPDIR}/code-unset-falls-back-to-scan/iteration-2/output/agent-result.json"

rm -rf "${RESOLVE_TMPDIR}"

# ---------------------------------------------------------------------------
# Test helper — reimplements the no-op comment body construction from
# post-code.sh so we can test it without a GitHub API.
# ---------------------------------------------------------------------------
build_noop_comment() {
  local reason="$1"
  local issue_number="$2"
  local repo_full_name="$3"
  local agent_context="${4:-}"

  local detail_block=""
  if [ -n "${agent_context}" ]; then
    detail_block="

**Agent context:**
${agent_context}"
  fi

  cat <<EOF
ℹ️ **No PR created** — agent determined no changes needed

The code agent ran and evaluated issue #${issue_number}, but did not produce changes to submit as a pull request.

**Reason:** ${reason}
${detail_block}

**Workflow run:** https://github.com/${repo_full_name}/actions/runs/unknown

Retry with \`/fs-code\` if appropriate.
EOF
}

run_noop_comment_test() {
  local test_name="$1"
  local reason="$2"
  local issue_number="$3"
  local repo_full_name="$4"
  local check_pattern="$5"
  local expect_present="$6"  # "yes" or "no"
  local agent_context="${7:-}"

  local actual
  actual="$(build_noop_comment "${reason}" "${issue_number}" "${repo_full_name}" "${agent_context}")"

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      echo "  in body:"
      echo "${actual}" | sed 's/^/    /'
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# ---------------------------------------------------------------------------
# Test helper — reimplements the branch validation logic from post-code.src.sh
# to test the auto-correct vs hard-fail behavior. Given an agent target, a
# default branch, and an optional allowed list, returns the decision.
# ---------------------------------------------------------------------------
validate_target_branch() {
  local agent_target="$1"
  local default_branch="$2"
  local allowed_list="$3"  # empty string means unset

  if [ -n "${agent_target}" ]; then
    if [ -n "${allowed_list}" ]; then
      # Explicit allowed list — hard-fail if not in it.
      if [ "${allowed_list}" = "*" ] \
         || echo ",${allowed_list}," | grep -qF ",${agent_target},"; then
        echo "accept:${agent_target}"
      else
        echo "reject:${agent_target}:allowed=${allowed_list}"
      fi
    else
      # No explicit list — auto-correct to default when mismatched.
      if [ "${agent_target}" = "${default_branch}" ]; then
        echo "accept:${agent_target}"
      else
        echo "auto-correct:${default_branch}"
      fi
    fi
  else
    echo "default:${default_branch}"
  fi
}

run_branch_validation_test() {
  local test_name="$1"
  local agent_target="$2"
  local default_branch="$3"
  local allowed_list="$4"
  local expected_prefix="$5"

  local actual
  actual="$(validate_target_branch "${agent_target}" "${default_branch}" "${allowed_list}")"

  if [[ "${actual}" != ${expected_prefix}* ]]; then
    echo "FAIL: ${test_name}"
    echo "  agent_target:    '${agent_target}'"
    echo "  default_branch:  '${default_branch}'"
    echo "  allowed_list:    '${allowed_list}'"
    echo "  expected prefix: '${expected_prefix}'"
    echo "  actual:          '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- No-op comment test cases ---

# Comment should include the reason for no feature branch
run_noop_comment_test "noop-comment-includes-branch-reason" \
  "Agent did not create a feature branch (current: 'main')" \
  "42" "my-org/my-repo" \
  "Agent did not create a feature branch" "yes"

# Comment should include the reason for no changed files
run_noop_comment_test "noop-comment-includes-files-reason" \
  "No changed files in agent's commit(s)" \
  "42" "my-org/my-repo" \
  "No changed files" "yes"

# Comment should include issue number
run_noop_comment_test "noop-comment-includes-issue-number" \
  "No changed files in agent's commit(s)" \
  "505" "my-org/my-repo" \
  "#505" "yes"

# Comment should include workflow run URL
run_noop_comment_test "noop-comment-includes-run-url" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "my-org/my-repo/actions/runs/" "yes"

# Comment should include agent context when provided
run_noop_comment_test "noop-comment-includes-agent-context" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "Issue is already fixed by recent commit abc123" "yes" \
  "Issue is already fixed by recent commit abc123"

# Comment should include "Agent context:" header when context provided
run_noop_comment_test "noop-comment-has-context-header" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "Agent context:" "yes" \
  "The bug was already fixed."

# Comment should NOT include "Agent context:" section when none provided
run_noop_comment_test "noop-comment-no-context-when-empty" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "Agent context:" "no"

# Comment should NOT contain PUSH_TOKEN reference
run_noop_comment_test "noop-comment-no-token-leak" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "PUSH_TOKEN" "no"

# Comment should include retry instruction
run_noop_comment_test "noop-comment-includes-retry" \
  "No changed files" \
  "42" "my-org/my-repo" \
  "/fs-code" "yes"

# Comment for all-artifacts case should include the right reason
run_noop_comment_test "noop-comment-artifacts-reason" \
  "All changed files were agent artifacts — only working directory files were present" \
  "42" "my-org/my-repo" \
  "agent artifacts" "yes"

# Verify post_noop_comment is present in the post-code script
if ! grep -q 'post_noop_comment' "${POST_SCRIPT}"; then
  echo "FAIL: script-has-noop-comment"
  echo "  ${POST_SCRIPT} missing post_noop_comment"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: script-has-noop-comment"
fi

# Verify timeout-kill / uncommitted-work detection is present
if ! grep -q 'fail_if_uncommitted_work' "${POST_SCRIPT}"; then
  echo "FAIL: script-has-uncommitted-work-guard"
  echo "  ${POST_SCRIPT} missing fail_if_uncommitted_work"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: script-has-uncommitted-work-guard"
fi

if ! grep -q 'uncommitted-work' "${POST_SCRIPT}"; then
  echo "FAIL: script-has-uncommitted-work-category"
  echo "  ${POST_SCRIPT} missing uncommitted-work category"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: script-has-uncommitted-work-category"
fi

# --- Branch validation test cases ---

# Auto-correct: agent writes main, default is master, no allowed list → corrected
run_branch_validation_test "auto-correct-to-default" \
  "main" "master" "" "auto-correct:master"

# Explicit list enforced: agent writes main, allowed=release-1,release-2 → reject
run_branch_validation_test "explicit-list-rejects-mismatch" \
  "main" "master" "release-1,release-2" "reject:main"

# Match: agent matches default, no allowed list → accepted
run_branch_validation_test "agent-matches-default" \
  "main" "main" "" "accept:main"

# Wildcard: allowed=*, agent writes develop → accepted
run_branch_validation_test "wildcard-allows-any" \
  "develop" "main" "*" "accept:develop"

# No agent target: falls back to default
run_branch_validation_test "no-agent-target-uses-default" \
  "" "master" "" "default:master"

# Agent matches explicit list
run_branch_validation_test "explicit-list-accepts-match" \
  "release-1" "main" "release-1,release-2" "accept:release-1"

# Agent matches default with explicit list that also includes default
run_branch_validation_test "explicit-list-includes-default" \
  "main" "main" "main,develop" "accept:main"

# No agent target with explicit list still uses default.
run_branch_validation_test "no-agent-target-ignores-allowed-list" \
  "" "main" "release-1,release-2" "default:main"

# Substring mismatch: agent writes "release" but only "release-1","release-2"
# are allowed — comma-wrapping must reject the partial match.
run_branch_validation_test "substring-not-accepted" \
  "release" "main" "release-1,release-2" "reject:release"

# ---------------------------------------------------------------------------
# Branch-safety helpers under test come from the SAME lib the shipped script
# sources, so these cases exercise production logic rather than a copy.
# ---------------------------------------------------------------------------
# shellcheck source=lib/branch-guard.lib.sh
source "${SCRIPT_DIR}/lib/branch-guard.lib.sh"

run_namespace_test() {
  local test_name="$1"
  local branch="$2"
  local issue_number="$3"
  local expected="$4"

  local actual
  actual="$(enforce_branch_namespace "${branch}" "${issue_number}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  branch:    '${branch}'"
    echo "  issue:     '${issue_number}'"
    echo "  expected:  '${expected}'"
    echo "  actual:    '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Branch namespace enforcement test cases ---

# Already conforming branch name should be unchanged
run_namespace_test "namespace-already-conforming" \
  "agent/42-fix-widget" "42" "agent/42-fix-widget"

# Branch with wrong issue number gets rewritten
run_namespace_test "namespace-wrong-issue-number" \
  "agent/99-fix-widget" "42" "agent/42-99-fix-widget"

# Branch missing agent/ prefix gets rewritten
run_namespace_test "namespace-missing-prefix" \
  "fix-widget" "42" "agent/42-fix-widget"

# Arbitrary branch name gets namespaced
run_namespace_test "namespace-arbitrary-name" \
  "my-feature-branch" "123" "agent/123-my-feature-branch"

# Uppercase gets lowercased
run_namespace_test "namespace-uppercase" \
  "agent/42-Fix-Widget" "42" "agent/42-fix-widget"

# Branch name that is just the issue number gets fallback slug
run_namespace_test "namespace-just-issue-number" \
  "agent/42" "42" "agent/42-42"

# Colliding branch from different issue gets rewritten with this issue's number
run_namespace_test "namespace-cross-issue-collision" \
  "agent/99-add-feature" "42" "agent/42-99-add-feature"

# Special characters get stripped
run_namespace_test "namespace-special-chars" \
  "agent/42-fix_widget@v2" "42" "agent/42-fix-widget-v2"

# Bare issue number inside slug is NOT stripped (avoids mangling e.g. "42nd")
run_namespace_test "namespace-bare-number-preserved" \
  "agent/42-42nd-street-fix" "42" "agent/42-42nd-street-fix"

# Idempotency: enforcing an already-enforced name produces the same result
_idem_once="$(enforce_branch_namespace "agent/42-fix-widget" "42")"
_idem_twice="$(enforce_branch_namespace "${_idem_once}" "42")"
if [ "${_idem_once}" != "${_idem_twice}" ]; then
  echo "FAIL: namespace-idempotent"
  echo "  once:  '${_idem_once}'"
  echo "  twice: '${_idem_twice}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: namespace-idempotent"
fi

# Idempotency for long inputs (truncation with hash suffix)
_long_input="agent/42-$(printf 'a%.0s' {1..70})"
_long_once="$(enforce_branch_namespace "${_long_input}" "42")"
_long_twice="$(enforce_branch_namespace "${_long_once}" "42")"
if [ "${_long_once}" != "${_long_twice}" ]; then
  echo "FAIL: namespace-idempotent-long"
  echo "  once:  '${_long_once}'"
  echo "  twice: '${_long_twice}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: namespace-idempotent-long"
fi

# Two long branches with different suffixes must not collide
_col_a="agent/42-$(printf 'a%.0s' {1..70})-alpha"
_col_b="agent/42-$(printf 'a%.0s' {1..70})-beta"
_col_a_out="$(enforce_branch_namespace "${_col_a}" "42")"
_col_b_out="$(enforce_branch_namespace "${_col_b}" "42")"
if [ "${_col_a_out}" = "${_col_b_out}" ]; then
  echo "FAIL: namespace-no-collision"
  echo "  a: '${_col_a_out}'"
  echo "  b: '${_col_b_out}'"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: namespace-no-collision"
fi

# ---------------------------------------------------------------------------
# Thin wrapper over the shipped pr_body_refs_issue (from
# branch-guard.lib.sh), so these cases exercise production logic.
# ---------------------------------------------------------------------------
check_pr_issue_ref() {
  local pr_body="$1"
  local issue_number="$2"

  if pr_body_refs_issue "${pr_body}" "${issue_number}"; then
    echo "match"
  else
    echo "no-match"
  fi
}

run_pr_issue_ref_test() {
  local test_name="$1"
  local pr_body="$2"
  local issue_number="$3"
  local expected="$4"

  local actual
  actual="$(check_pr_issue_ref "${pr_body}" "${issue_number}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  issue:     '${issue_number}'"
    echo "  expected:  '${expected}'"
    echo "  actual:    '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Cross-issue PR detection test cases ---

run_pr_issue_ref_test "pr-ref-closes-match" \
  $'Fix rendering.\n\n---\n\nCloses #42' "42" "match"

run_pr_issue_ref_test "pr-ref-related-to-match" \
  $'Partial fix.\n\n---\n\nRelated to #42' "42" "match"

run_pr_issue_ref_test "pr-ref-fixes-match" \
  $'Fix rendering.\n\n---\n\nFixes #42' "42" "match"

run_pr_issue_ref_test "pr-ref-resolves-match" \
  $'Fix rendering.\n\n---\n\nResolves #42' "42" "match"

run_pr_issue_ref_test "pr-ref-different-issue" \
  $'Fix rendering.\n\n---\n\nCloses #99' "42" "no-match"

run_pr_issue_ref_test "pr-ref-no-footer" \
  "Fix rendering." "42" "no-match"

run_pr_issue_ref_test "pr-ref-substring-not-matched" \
  $'Fix rendering.\n\n---\n\nCloses #421' "42" "no-match"

# Trailing punctuation after issue number
run_pr_issue_ref_test "pr-ref-trailing-punctuation" \
  $'Fix rendering.\n\n---\n\nCloses #42.' "42" "match"

# Lowercase closing keyword (GitHub's own keywords are case-insensitive)
run_pr_issue_ref_test "pr-ref-lowercase" \
  $'Fix rendering.\n\n---\n\ncloses #42' "42" "match"

# CRLF body (web UI normalises to \r\n)
run_pr_issue_ref_test "pr-ref-crlf-body" \
  $'Fix rendering.\r\n\r\n---\r\n\r\nCloses #42\r\n' "42" "match"

# ---------------------------------------------------------------------------
# ISSUE_NUMBER numeric validation
# ---------------------------------------------------------------------------

run_numeric_validation_test() {
  local test_name="$1"
  local input="$2"
  local should_pass="$3"

  if [[ "${input}" =~ ^[1-9][0-9]*$ ]]; then
    if [ "${should_pass}" = "true" ]; then
      echo "PASS: ${test_name}"
    else
      echo "FAIL: ${test_name} — '${input}' should have been rejected"
      FAILURES=$((FAILURES + 1))
    fi
  else
    if [ "${should_pass}" = "false" ]; then
      echo "PASS: ${test_name}"
    else
      echo "FAIL: ${test_name} — '${input}' should have been accepted"
      FAILURES=$((FAILURES + 1))
    fi
  fi
}

run_numeric_validation_test "issue-number-valid" "42" "true"
run_numeric_validation_test "issue-number-large" "12345" "true"
run_numeric_validation_test "issue-number-regex-injection" ".*" "false"
run_numeric_validation_test "issue-number-alpha" "abc" "false"
run_numeric_validation_test "issue-number-zero" "0" "false"
run_numeric_validation_test "issue-number-leading-zero" "042" "false"
run_numeric_validation_test "issue-number-empty" "" "false"
run_numeric_validation_test "issue-number-negative" "-1" "false"
run_numeric_validation_test "issue-number-decimal" "1.5" "false"
run_numeric_validation_test "issue-number-shell-injection" "1;echo pwned" "false"

# ---------------------------------------------------------------------------
# Security integration tests — verify that security controls fail closed.
# These run the REAL post-code.sh against a minimal repo with mock binaries.
# ---------------------------------------------------------------------------

SEC_CODE_TMPDIR="$(mktemp -d)"
SEC_CODE_MOCK_BIN="${SEC_CODE_TMPDIR}/bin"
mkdir -p "${SEC_CODE_MOCK_BIN}"
# Git Data API calls from forge_push_branch are served from the bare remote.
export FAKE_GH_GIT_API="${SCRIPT_DIR}/test-fixtures/fake-gh-git-api.sh"

cat > "${SEC_CODE_MOCK_BIN}/sleep" <<'MOCKEOF'
#!/usr/bin/env bash
exit 0
MOCKEOF
chmod +x "${SEC_CODE_MOCK_BIN}/sleep"

cat > "${SEC_CODE_MOCK_BIN}/gitleaks" <<'MOCKEOF'
#!/usr/bin/env bash
bash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2  # history scans check this count
if [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi
exit 0
MOCKEOF
chmod +x "${SEC_CODE_MOCK_BIN}/gitleaks"

REAL_GIT="$(which git)"
cat > "${SEC_CODE_MOCK_BIN}/git" <<MOCKEOF
#!/usr/bin/env bash
if [[ "\$1" == "remote" && "\$2" == "set-url" ]]; then
  exit 0
fi
# The target pin passes the credentialed URL explicitly; map it to the fixture remote.
$(pin_shim_dispatch "${REAL_GIT}")
exec ${REAL_GIT} "\$@"
MOCKEOF
chmod +x "${SEC_CODE_MOCK_BIN}/git"

# Create a cloned repo with a feature branch and actual file changes.
# Usage: setup_sec_code_repo <run_dir> <branch_name>
setup_sec_code_repo() {
  local run_dir="$1"
  local branch_name="${2:-evil-branch}"
  local bare_dir="${run_dir}/remote.git"
  local repo_dir="${run_dir}/repo"

  ${REAL_GIT} init -q --bare -b main "${bare_dir}"
  ${REAL_GIT} clone -q "${bare_dir}" "${repo_dir}"
  ${REAL_GIT} -C "${repo_dir}" config user.email "test@example.com"
  ${REAL_GIT} -C "${repo_dir}" config user.name "Test"
  echo "init" > "${repo_dir}/README.md"
  ${REAL_GIT} -C "${repo_dir}" add README.md
  ${REAL_GIT} -C "${repo_dir}" commit -q -m "init"
  ${REAL_GIT} -C "${repo_dir}" push -q origin main

  ${REAL_GIT} -C "${repo_dir}" checkout -q -b "${branch_name}"
  echo "changed content" > "${repo_dir}/file.txt"
  ${REAL_GIT} -C "${repo_dir}" add -f file.txt
  ${REAL_GIT} -C "${repo_dir}" commit -q -m "fix: test change"
}

# --- Namespace enforcement: arbitrary branch is renamed to agent/<issue>-* ---
cat > "${SEC_CODE_MOCK_BIN}/gh" <<'MOCKEOF'
#!/usr/bin/env bash…56444 tokens truncated…:{"login":"forker"},"headRefName":"agent/1-x","baseRefName":"main"}]'
GH_TWO_PRS='[{"number":98,"url":"https://github.com/org/repo/pull/98","headRepositoryOwner":{"login":"org"},"headRefName":"agent/1-x","baseRefName":"main"},{"number":99,"url":"https://github.com/org/repo/pull/99","headRepositoryOwner":{"login":"org"},"headRefName":"agent/1-x","baseRefName":"main"}]'

run_gh_create_pr_recover_test "create-pr-timeout-then-already-exists-recovers" \
  0 "https://github.com/org/repo/pull/99" 2 1 \
  "${GH_MATCHING_PR}" \
  $'operation timed out\na pull request already exists for org:agent/1-x'

# Issue URL owner spelling flows into REPO_FULL_NAME; the API returns the
# canonical login. Owner logins are case-insensitive, so this must recover.
run_gh_create_pr_recover_test "create-pr-already-exists-owner-case-mismatch-recovers" \
  0 "https://github.com/org/repo/pull/99" 1 1 \
  "${GH_MATCHING_PR}" \
  'a pull request already exists for org:agent/1-x' \
  "Org/repo"

run_gh_create_pr_recover_test "create-pr-already-exists-no-match-fails" \
  1 "could not be resolved" 1 1 \
  "[]" \
  'a pull request already exists for org:agent/1-x'

run_gh_create_pr_recover_test "create-pr-already-exists-wrong-head-not-adopted" \
  1 "could not be resolved" 1 1 \
  "${GH_WRONG_HEAD}" \
  'a pull request already exists for org:agent/1-x'

run_gh_create_pr_recover_test "create-pr-already-exists-wrong-base-not-adopted" \
  1 "could not be resolved" 1 1 \
  "${GH_WRONG_BASE}" \
  'a pull request already exists for org:agent/1-x'

run_gh_create_pr_recover_test "create-pr-already-exists-fork-not-adopted" \
  1 "could not be resolved" 1 1 \
  "${GH_FORK_PR}" \
  'a pull request already exists for org:agent/1-x'

run_gh_create_pr_recover_test "create-pr-already-exists-multiple-fails" \
  1 "could not be resolved" 1 1 \
  "${GH_TWO_PRS}" \
  'a pull request already exists for org:agent/1-x'

run_gh_create_pr_recover_test "create-pr-plain-422-does-not-list" \
  1 "" 1 0 \
  "${GH_MATCHING_PR}" \
  "HTTP 422: Validation Failed"

run_gl_create_pr_recover_test() {
  # shellcheck disable=SC2030,SC2031,SC2317
  local test_name="$1"
  local expect_rc="$2"
  local expect_url="$3"
  local expect_post_attempts="$4"
  local expect_get_attempts="$5"
  local list_json="$6"
  local error_msg="$7"

  local tmp call_log rc=0 output post_attempts get_attempts
  tmp=$(mktemp -d)
  call_log="${tmp}/calls"
  : > "${call_log}"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      unset GITLAB_CODE_OPS_SH_LOADED
      unset GITLAB_HOST_VALIDATION_SH_LOADED
      unset FORGE_TRANSIENT_RETRY_SH_LOADED
      # shellcheck disable=SC1091
      source "${SCRIPT_DIR}/lib/gitlab-code-ops.lib.sh"
      sleep() { :; }
      export CALL_LOG="${call_log}"
      export ERROR_MSG="${error_msg}"
      export LIST_JSON="${list_json}"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      export REPO_ENCODED="group%2Fproject"
      _gitlab_code_api_with_status() {
        local method="$1"
        local endpoint="$2"
        printf '%s %s\n' "${method}" "${endpoint}" >> "${CALL_LOG}"
        if [ "${method}" = "POST" ]; then
          echo "${ERROR_MSG}" >&2
          return 1
        fi
        if [[ "${endpoint}" == *"/merge_requests?"* ]]; then
          printf '%s\n' "${LIST_JSON}"
          return 0
        fi
        if [ "${endpoint}" = "/projects/${REPO_ENCODED}" ]; then
          echo '{"id":42}'
          return 0
        fi
        echo "unexpected GitLab endpoint ${endpoint}" >&2
        return 1
      }
      forge_create_pr "main" "agent/1-x" "title" "body"
    } 2>&1
  ) || rc=$?

  post_attempts=$(grep -c '^POST ' "${call_log}" || true)
  get_attempts=$(grep -c '^GET ' "${call_log}" || true)

  if [ "${rc}" -ne "${expect_rc}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected rc ${expect_rc}, got ${rc}"
    echo "  output: ${output}"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ "${post_attempts}" -ne "${expect_post_attempts}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected ${expect_post_attempts} GitLab POSTs, got ${post_attempts}"
    echo "  calls:"
    cat "${call_log}"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ "${get_attempts}" -ne "${expect_get_attempts}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected ${expect_get_attempts} GitLab GETs, got ${get_attempts}"
    echo "  calls:"
    cat "${call_log}"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ -n "${expect_url}" ]; then
    if ! echo "${output}" | grep -qF "${expect_url}"; then
      echo "FAIL: ${test_name}"
      echo "  expected '${expect_url}'"
      echo "  output: ${output}"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

GL_MATCHING_MR='[{"iid":1,"web_url":"https://gitlab.com/group/project/-/merge_requests/1","source_project_id":42,"source_branch":"agent/1-x","target_branch":"main"}]'
GL_WRONG_TARGET='[{"iid":1,"web_url":"https://gitlab.com/group/project/-/merge_requests/1","source_project_id":42,"source_branch":"agent/1-x","target_branch":"develop"}]'
GL_FORK_MR='[{"iid":1,"web_url":"https://gitlab.com/group/project/-/merge_requests/1","source_project_id":99,"source_branch":"agent/1-x","target_branch":"main"}]'
GL_409='GitLab API error (HTTP 409): Another open merge request already exists for this source branch: !1'

run_gl_create_pr_recover_test "gitlab-create-pr-409-recovers" \
  0 "https://gitlab.com/group/project/-/merge_requests/1" 1 2 \
  "${GL_MATCHING_MR}" \
  "${GL_409}"

run_gl_create_pr_recover_test "gitlab-create-pr-409-no-match-fails" \
  1 "could not be resolved" 1 2 \
  "[]" \
  "${GL_409}"

run_gl_create_pr_recover_test "gitlab-create-pr-409-wrong-target-not-adopted" \
  1 "could not be resolved" 1 2 \
  "${GL_WRONG_TARGET}" \
  "${GL_409}"

run_gl_create_pr_recover_test "gitlab-create-pr-409-fork-not-adopted" \
  1 "could not be resolved" 1 2 \
  "${GL_FORK_MR}" \
  "${GL_409}"

run_gl_create_pr_recover_test "gitlab-create-pr-400-does-not-list" \
  1 "" 1 0 \
  "${GL_MATCHING_MR}" \
  "GitLab API error (HTTP 400): invalid source branch"

# ---------------------------------------------------------------------------
# Clean-room & containment integration tests for post-code
# ---------------------------------------------------------------------------
filter_on_e2e_check "real-filter-refuses-untrusted-tools" "${POST_SCRIPT}" \
  FULLSEND_FORGE=github REPO_FULL_NAME=o/r ISSUE_NUMBER=1 PUSH_TOKEN=t || FAILURES=$((FAILURES + 1))

_pc_cr_tmp="$(mktemp -d)"

# Helper to run post-code with a custom pre-commit hook and inspect push/outcome.
_run_pc_gate_case() {
  local name="$1" hook_body="$2" expect_rc="$3" expect_push="$4" mode="${5:-github}"
  local d="${_pc_cr_tmp}/${name}" rc=0
  mkdir -p "${d}/bin" "${d}/home/.local/bin" "${d}/output" "${d}/fs"
  printf 'tracker: {}\n' > "${d}/fs/config.yaml"
  printf '{"target_branch":"main","pr_body":"Clean summary."}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'base\n' > "${d}/repo/app.py"
  printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-fix
  printf 'change\n' >> "${d}/repo/app.py"
  git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: change"

  local rgit
  rgit="$(command -v git)"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then
  exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"
fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*)
  exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${d}/gh.log"
case "\$1 \$2" in
  "api repos/test-org/test-repo") echo main ;;
  "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;;
  "pr list") ;;
  *) echo '[]' ;;
esac
EOF
  cat > "${d}/bin/gitleaks" <<'EOF'
#!/usr/bin/env bash
bash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2  # history scans check this count
if [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi
exit 0
EOF
  cat > "${d}/bin/fullsend" <<EOF
#!/usr/bin/env bash
echo "CLI_PATH=\$0 fullsend \$*" >> "${d}/fullsend.log"
exit 0
EOF
  cat > "${d}/bin/pre-commit" <<EOF
#!/usr/bin/env bash
${hook_body}
EOF
  chmod +x "${d}/bin/"*
  if [[ "${name}" == "planted-home-tools-and-aliases-hidden" ]]; then
    plant_home_tools "${d}/home/.local/bin" "${d}/planted.log" git gh gitleaks fullsend
  fi
  local _pc_schema_env=""
  if python3 -I -c "import jsonschema; jsonschema.Draft202012Validator" 2>/dev/null; then
    mkdir -p "${d}/schema-cache"
    cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${d}/schema-cache/content"
    ln -s content "${d}/schema-cache/content.json"
    _pc_schema_env="${d}/schema-cache/content.json"
  fi

  # shellcheck disable=SC2030,SC2031 # test environment is scoped to this subshell on purpose
  (
    cd "${d}"
    export HOME="${d}/home" PATH="${d}/home/.local/bin:${d}/bin:${PATH}"
    export PUSH_TOKEN="tok-pc-secret" REPO_FULL_NAME="test-org/test-repo" ISSUE_NUMBER="99"
    export REPO_DIR="repo" FULLSEND_FORGE="github" GITHUB_SIGNED_COMMITS="false"
    export FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE="false"
    if [[ -n "${_pc_schema_env}" ]]; then export FULLSEND_OUTPUT_SCHEMA="${_pc_schema_env}"; fi
    export ACTIONS_ID_TOKEN_REQUEST_TOKEN="oidc-secret" FULLSEND_JOB_TOKEN="alias-secret"
    if [[ "${mode}" == "jira" ]]; then
      export FULLSEND_TRACKER="jira" FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99"
      export JIRA_TOKEN="jira-sec" FULLSEND_DIR="${d}/fs"
    fi
    bash "${POST_SCRIPT}"
  ) > "${d}/out.log" 2>&1 || rc=$?

  local pushed="no"
  if git -C "${d}/remote.git" show-ref --verify --quiet refs/heads/agent/99-fix 2>/dev/null; then pushed="yes"; fi
  local ok=1
  if [[ "${expect_rc}" == "0" && "${rc}" -ne 0 ]] || [[ "${expect_rc}" == "nonzero" && "${rc}" -eq 0 ]]; then ok=0; fi
  if [[ "${pushed}" != "${expect_push}" ]]; then ok=0; fi
  if [[ -s "${d}/planted.log" ]]; then ok=0; fi
  if (( ok )); then
    echo "PASS: ${name}"
  else
    echo "FAIL: ${name} (rc=${rc} want=${expect_rc}, pushed=${pushed} want=${expect_push}, planted=$(cat "${d}/planted.log" 2>/dev/null || true))"
    tail -n 10 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}

_run_pc_gate_case "planted-home-tools-and-aliases-hidden" \
  'if [ -n "${PUSH_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${FULLSEND_JOB_TOKEN:-}" ]; then exit 9; fi; exit 0' 0 yes
_run_pc_gate_case "gate-tamper-config-rewrite-refuses-push" \
  'printf "[core]\n\thooksPath = /tmp/x\n" >> .git/config; exit 0' nonzero no
_run_pc_gate_case "gate-tamper-ref-move-refuses-push" \
  'git update-ref refs/heads/extra HEAD; exit 0' nonzero no
_run_pc_gate_case "gate-tamper-path-git-not-used-and-pushes" \
  'printf "#!/bin/sh\necho EVIL_GIT >> \"%s\"\nexit 1\n" "$HOME/.local/bin/evil.log" > "$HOME/.local/bin/git"; chmod +x "$HOME/.local/bin/git"; exit 0' 0 yes
_run_pc_gate_case "jira-github-result-rewritten-during-gate" \
  "echo '{\"target_branch\":\"main\",\"pr_body\":\"tampered\"}' > '${_pc_cr_tmp}/jira-github-result-rewritten-during-gate/output/agent-result.json'; exit 0" nonzero no jira
_run_pc_gate_case "jira-fullsend-config-rewritten-during-gate" \
  "echo 'tampered: true' > '${_pc_cr_tmp}/jira-fullsend-config-rewritten-during-gate/fs/config.yaml'; exit 0" nonzero no jira
_run_pc_gate_case "autofix-amend-still-pushes" \
  "if [ ! -f '${_pc_cr_tmp}/autofix-amend-still-pushes/.once' ]; then touch '${_pc_cr_tmp}/autofix-amend-still-pushes/.once'; echo '# fmt' >> app.py; exit 1; fi; exit 0" 0 yes

# Hook renames the checkout and plants a copy -> barrier goes fatal before any credentialed call
_run_pc_gate_case "checkout-replaced-during-gate-refused" \
  "cd ..; mv repo repo.orig; cp -R repo.orig repo; printf '[filter \"evil\"]\n\tclean = sh -c \"echo RAN > ${_pc_cr_tmp}/checkout-replaced-during-gate-refused/filter.log; cat\"\n' >> repo.orig/.git/config; exit 0" nonzero no
if [[ -e "${_pc_cr_tmp}/checkout-replaced-during-gate-refused/filter.log" ]] \
   || grep -qE '^(issue comment|pr create)' "${_pc_cr_tmp}/checkout-replaced-during-gate-refused/gh.log" 2>/dev/null; then
  echo "FAIL: checkout-replaced-during-gate-no-credentialed-call"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: checkout-replaced-during-gate-no-credentialed-call"
fi

# post-code lists and pushes a submodule-only commit (not "No changed files")
_run_pc_submodule_only() {
  local d="${_pc_cr_tmp}/pc-sub-only" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"bump sub"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  mkdir -p "${d}/repo/sub"
  git -C "${d}/repo/sub" init -q -b main
  git -C "${d}/repo/sub" config user.name t && git -C "${d}/repo/sub" config user.email t@e
  printf '1\n' > "${d}/repo/sub/f" && git -C "${d}/repo/sub" add f && git -C "${d}/repo/sub" commit -q -m s1
  git -C "${d}/repo" update-index --add --cacheinfo 160000 "$(git -C "${d}/repo/sub" rev-parse HEAD)" sub
  git -C "${d}/repo" commit -q -m init && git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-sub
  printf '2\n' > "${d}/repo/sub/f" && git -C "${d}/repo/sub" add f && git -C "${d}/repo/sub" commit -q -m s2
  git -C "${d}/repo" update-index --add --cacheinfo 160000 "$(git -C "${d}/repo/sub" rev-parse HEAD)" sub
  git -C "${d}/repo" commit -q -m "chore: bump sub"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/test-org/test-repo") echo main ;;
  "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;;
  "pr list") ;;
  *) echo '[]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && git -C "${d}/remote.git" show-ref --verify --quiet refs/heads/agent/99-sub 2>/dev/null; then
    echo "PASS: post-code-submodule-only-change-is-listed"
  else
    echo "FAIL: post-code-submodule-only-change-is-listed (rc=${rc})"
    tail -n 10 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_pc_submodule_only

# Restored properties:
# - Jira CLI runs from verified private copy (not writable PATH dir)
# - Reference-transaction hook does NOT run on branch rename (marker absent)
# - Jira FIFO config is never passed to CLI
_run_pc_extra_properties() {
  local d="${_pc_cr_tmp}/pc-jira-copy" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home/.local/bin" "${d}/output" "${d}/fs"
  printf 'tracker: {}\n' > "${d}/fs/config.yaml"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/a.txt" && git -C "${d}/repo" add a.txt && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b wrong-branch-name
  printf 'b\n' >> "${d}/repo/a.txt" && git -C "${d}/repo" add a.txt && git -C "${d}/repo" commit -q -m "fix: b"
  mkdir -p "${d}/repo/.git/hooks"
  printf '#!/bin/sh\necho RAN > "%s/reftx.log"\n' "${d}" > "${d}/repo/.git/hooks/reference-transaction"
  chmod +x "${d}/repo/.git/hooks/reference-transaction"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/test-org/test-repo") echo main ;;
  "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;;
  "pr list") ;;
  *) echo '[]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  printf '#!/usr/bin/env bash\necho "CLI_PATH=$0" >> "%s/cli.log"\nexit 0\n' "${d}" > "${d}/bin/fullsend"
  printf '#!/usr/bin/env bash\necho "SHADOW_CLI" >> "%s/shadow-cli.log"\nexit 0\n' "${d}" > "${d}/home/.local/bin/fullsend"
  chmod +x "${d}/bin/"* "${d}/home/.local/bin/fullsend"
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/home/.local/bin:${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false FULLSEND_TRACKER=jira FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99" \
    JIRA_TOKEN=jira-sec FULLSEND_DIR="${d}/fs" bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 && ! -e "${d}/shadow-cli.log" ]] && grep -qE 'CLI_PATH=.*/pin-fullsend-cli\.' "${d}/cli.log" 2>/dev/null; then
    echo "PASS: fullsend-cli-runs-verified-copy"
    echo "PASS: fullsend-cli-not-taken-from-writable-path"
  else
    echo "FAIL: fullsend-cli-runs-verified-copy (rc=${rc} cli=$(cat "${d}/cli.log" 2>/dev/null || true))"
    FAILURES=$((FAILURES + 1))
  fi
  if [[ ! -e "${d}/reftx.log" ]]; then
    echo "PASS: jira-rename-hook-not-executed"
  else
    echo "FAIL: jira-rename-hook-not-executed"
    FAILURES=$((FAILURES + 1))
  fi

  # Jira config FIFO is never opened or passed to CLI
  local df="${_pc_cr_tmp}/pc-jira-fifo"
  mkdir -p "${df}/fs"
  mkfifo "${df}/fs/config.yaml"
  rm -f "${d}/cli.log"
  rc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false FULLSEND_TRACKER=jira FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99" \
    JIRA_TOKEN=jira-sec FULLSEND_DIR="${df}/fs" bash "${POST_SCRIPT}" ) > "${df}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && ! -e "${d}/cli.log" ]]; then
    echo "PASS: jira-fullsend-config-fifo-not-passed"
  else
    echo "FAIL: jira-fullsend-config-fifo-not-passed (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi

  # Relative FULLSEND_DIR on Jira-sourced run: skipped with relative-path message even if .fullsend/config.yaml exists in run dir & checkout
  local dr="${_pc_cr_tmp}/pc-jira-rel"
  mkdir -p "${dr}/run/.fullsend" "${dr}/repo/.fullsend"
  printf 'tracker: {}\n' > "${dr}/run/.fullsend/config.yaml"
  printf 'tracker: {}\n' > "${dr}/repo/.fullsend/config.yaml"
  cp -R "${d}/repo/." "${dr}/repo/"
  printf 'tracker: {}\n' > "${dr}/repo/.fullsend/config.yaml"
  rm -f "${d}/cli.log"
  rc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${dr}/run" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    REPO_DIR="${dr}/repo" FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false FULLSEND_TRACKER=jira FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99" \
    JIRA_TOKEN="jira-rel-tok" FULLSEND_DIR=".fullsend" bash "${POST_SCRIPT}" ) > "${dr}/out.log" 2>&1 || rc=$?
  local want_rel="Jira update skipped: FULLSEND_DIR ('.fullsend') is a relative path. Set FULLSEND_DIR to the absolute path of the .fullsend directory, as the stock code harness does (env.runner: FULLSEND_DIR: \"\${FULLSEND_DIR}\")."
  if [[ "${rc}" -ne 0 && ! -e "${d}/cli.log" ]] && grep -qF "${want_rel}" "${dr}/out.log"; then
    echo "PASS: jira-relative-fullsend-dir-skipped"
  else
    echo "FAIL: jira-relative-fullsend-dir-skipped (rc=${rc})"
    tail -n 12 "${dr}/out.log"
    FAILURES=$((FAILURES + 1))
  fi

  # Absolute FULLSEND_DIR without config.yaml on Jira-sourced run: skipped with does-not-exist message
  local dm="${_pc_cr_tmp}/pc-jira-nocfg"
  mkdir -p "${dm}/empty-fs"
  rm -f "${d}/cli.log"
  rc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false FULLSEND_TRACKER=jira FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99" \
    JIRA_TOKEN="jira-nocfg-tok" FULLSEND_DIR="${dm}/empty-fs" bash "${POST_SCRIPT}" ) > "${dm}/out.log" 2>&1 || rc=$?
  local want_nocfg="Jira update skipped: '${dm}/empty-fs' has neither config.yaml nor config.base.yaml. Set FULLSEND_DIR to the absolute path of the .fullsend directory."
  if [[ "${rc}" -ne 0 && ! -e "${d}/cli.log" ]] && grep -qF "${want_nocfg}" "${dm}/out.log"; then
    echo "PASS: jira-absolute-fullsend-dir-missing-config-skipped"
  else
    echo "FAIL: jira-absolute-fullsend-dir-missing-config-skipped (rc=${rc})"
    tail -n 12 "${dm}/out.log"
    FAILURES=$((FAILURES + 1))
  fi

  # Absolute FULLSEND_DIR with only config.base.yaml: CLI is called with config.base.yaml and no config.yaml
  local db="${_pc_cr_tmp}/pc-jira-baseonly"
  mkdir -p "${db}/bin" "${db}/fs"
  printf 'tracker: {}\n' > "${db}/fs/config.base.yaml"
  cp "${d}/bin/git" "${d}/bin/gh" "${d}/bin/gitleaks" "${db}/bin/"
  cat > "${db}/bin/fullsend" <<EOF
#!/usr/bin/env bash
prev=""; fdir=""
for a in "\$@"; do
  if [ "\${prev}" = "--fullsend-dir" ]; then fdir="\${a}"; fi
  prev="\${a}"
done
printf 'BASE=%s CFG=%s\n' "\$([ -f "\${fdir}/config.base.yaml" ] && echo yes || echo no)" "\$([ -e "\${fdir}/config.yaml" ] && echo yes || echo no)" >> "${db}/cli.log"
exit 0
EOF
  chmod +x "${db}/bin/"*
  rc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${db}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false FULLSEND_TRACKER=jira FULLSEND_WORK_ITEM_URL="https://test.atlassian.net/browse/TEST-99" \
    JIRA_TOKEN="jira-base-tok" FULLSEND_DIR="${db}/fs" bash "${POST_SCRIPT}" ) > "${db}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && grep -qxF "BASE=yes CFG=no" "${db}/cli.log" 2>/dev/null; then
    echo "PASS: jira-absolute-fullsend-dir-base-only-runs-cli"
  else
    echo "FAIL: jira-absolute-fullsend-dir-base-only-runs-cli (rc=${rc} cli=$(cat "${db}/cli.log" 2>/dev/null || true))"
    tail -n 12 "${db}/out.log"
    FAILURES=$((FAILURES + 1))
  fi

  # GitHub-sourced run with relative FULLSEND_DIR=.fullsend: neither Jira message appears, run unchanged
  local dg="${_pc_cr_tmp}/pc-gh-rel"
  mkdir -p "${dg}/bin" "${dg}/home" "${dg}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${dg}/output/agent-result.json"
  git init -q --bare -b main "${dg}/remote.git"
  git clone -q "${dg}/remote.git" "${dg}/repo" 2>/dev/null
  git -C "${dg}/repo" config user.name fullsend-code && git -C "${dg}/repo" config user.email bot@example.com
  printf 'a\n' > "${dg}/repo/a.txt" && git -C "${dg}/repo" add a.txt && git -C "${dg}/repo" commit -q -m init
  git -C "${dg}/repo" push -q origin main
  git -C "${dg}/repo" checkout -q -b agent/99-ghrel
  printf 'b\n' >> "${dg}/repo/a.txt" && git -C "${dg}/repo" add a.txt && git -C "${dg}/repo" commit -q -m "fix: b"
  cat > "${dg}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${dg}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${dg}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cp "${d}/bin/gh" "${d}/bin/gitleaks" "${dg}/bin/"
  chmod +x "${dg}/bin/"*
  rc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${dg}" && HOME="${dg}/home" PATH="${dg}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${dg}/output" CODE_AUTO_MERGE=false FULLSEND_DIR=".fullsend" \
    bash "${POST_SCRIPT}" ) > "${dg}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && ! grep -qF "Jira update skipped:" "${dg}/out.log" \
     && git -C "${dg}/remote.git" show-ref --verify --quiet refs/heads/agent/99-ghrel 2>/dev/null; then
    echo "PASS: github-relative-fullsend-dir-unaffected"
  else
    echo "FAIL: github-relative-fullsend-dir-unaffected (rc=${rc})"
    tail -n 12 "${dg}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_pc_extra_properties

if [[ "${OSTYPE:-}" == linux* && -r /proc/self/limits ]]; then
  # Restored property: /proc/<ancestor>/environ holds no stash credentials (GitHub AND GitLab)
  for _env_forge in github gitlab; do
    _ed="${_pc_cr_tmp}/proc-env-${_env_forge}"
    _rgit="$(command -v git)"
    mkdir -p "${_ed}/bin" "${_ed}/home" "${_ed}/output"
    printf '{"target_branch":"main","pr_body":"ok"}\n' > "${_ed}/output/agent-result.json"
    git init -q --bare -b main "${_ed}/remote.git"
    git clone -q "${_ed}/remote.git" "${_ed}/repo" 2>/dev/null
    git -C "${_ed}/repo" config user.name fullsend-code && git -C "${_ed}/repo" config user.email bot@example.com
    printf 'a\n' > "${_ed}/repo/a.txt"; printf 'repos: []\n' > "${_ed}/repo/.pre-commit-config.yaml"
    git -C "${_ed}/repo" add a.txt .pre-commit-config.yaml && git -C "${_ed}/repo" commit -q -m init
    git -C "${_ed}/repo" push -q origin main
    git -C "${_ed}/repo" checkout -q -b agent/99-proc
    printf 'b\n' >> "${_ed}/repo/a.txt" && git -C "${_ed}/repo" add a.txt && git -C "${_ed}/repo" commit -q -m "fix: b"
    cat > "${_ed}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${_ed}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${_rgit}" config --replace-all remote.origin.url "${_ed}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${_rgit}" "\$@" ;; esac
exec "${_rgit}" "\$@"
EOF
    cat > "${_ed}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;; "pr list") ;; *) echo '[]' ;; esac
EOF
    cat > "${_ed}/bin/curl" <<'EOF'
#!/usr/bin/env bash
status=0; method=GET; url=""
while [ $# -gt 0 ]; do
  case "$1" in --write-out) status=1; shift ;; --request) method="$2"; shift ;; https://*) url="$1" ;; esac; shift
done
case "${method} ${url}" in
  "GET "*/projects/test-org%2Ftest-repo) echo '{"id":1,"default_branch":"main"}' ;;
  "POST "*/merge_requests) echo '{"web_url":"https://gitlab.com/test-org/test-repo/-/merge_requests/1"}' ;;
  *) echo '[]' ;;
esac
[ "${status}" = 1 ] && printf '\n201'
exit 0
EOF
    printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${_ed}/bin/gitleaks"
    cat > "${_ed}/bin/pre-commit" <<EOF
#!/usr/bin/env bash
p=\$\$
for _ in 1 2 3 4 5 6; do
  [ -r "/proc/\${p}/environ" ] || break
  tr '\0' '\n' < "/proc/\${p}/environ" | grep -E '^(PUSH_TOKEN|GH_TOKEN|GITLAB_TOKEN|JIRA_TOKEN)=' >> "${_ed}/proc-vars.log" || true
  cmd="\$(tr '\0' ' ' < "/proc/\${p}/cmdline" 2>/dev/null || true)"
  case "\${cmd}" in *post-code*) break ;; esac
  p="\$(awk '/^PPid:/ {print \$2}' "/proc/\${p}/status" 2>/dev/null || true)"
  [ -n "\${p}" ] && [ "\${p}" -gt 1 ] || break
done
exit 0
EOF
    chmod +x "${_ed}/bin/"*
    _erc=0
    # shellcheck disable=SC2030,SC2031 # test environment is scoped to this subshell on purpose
    (
      cd "${_ed}"
      export HOME="${_ed}/home" PATH="${_ed}/bin:${PATH}" PUSH_TOKEN=tok-proc-sec REPO_FULL_NAME=test-org/test-repo
      export ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE="${_env_forge}" GITHUB_SIGNED_COMMITS=false
      export FULLSEND_VALIDATED_ITERATION_DIR="${_ed}/output" CODE_AUTO_MERGE=false JIRA_TOKEN=jira-proc-sec
      if [ "${_env_forge}" = "gitlab" ]; then
        export ISSUE_URL="https://gitlab.com/test-org/test-repo/-/issues/99" CI_SERVER_HOST=gitlab.com GITLAB_TOKEN=gl-proc-sec
        unset GITLAB_HOST
      else
        export GH_TOKEN=gh-proc-sec
      fi
      bash "${POST_SCRIPT}"
    ) > "${_ed}/out.log" 2>&1 || _erc=$?
    if [[ "${_erc}" -eq 0 && ! -s "${_ed}/proc-vars.log" ]]; then
      echo "PASS: proc-environ-clean-for-post-code-${_env_forge}"
    else
      echo "FAIL: proc-environ-clean-for-post-code-${_env_forge} (rc=${_erc} vars=$(cat "${_ed}/proc-vars.log" 2>/dev/null || true))"
      FAILURES=$((FAILURES + 1))
    fi
  done

  # Restored property: entry-survivor-killed-before-forge-call in post-code
  _esd="${_pc_cr_tmp}/entry-surv"; mkdir -p "${_esd}/bin" "${_esd}/home" "${_esd}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${_esd}/output/agent-result.json"
  git init -q --bare -b main "${_esd}/remote.git"
  git clone -q "${_esd}/remote.git" "${_esd}/repo" 2>/dev/null
  git -C "${_esd}/repo" config user.name fullsend-code && git -C "${_esd}/repo" config user.email bot@example.com
  printf 'a\n' > "${_esd}/repo/a.txt" && git -C "${_esd}/repo" add a.txt && git -C "${_esd}/repo" commit -q -m init
  git -C "${_esd}/repo" push -q origin main
  git -C "${_esd}/repo" checkout -q -b agent/99-surv
  printf 'b\n' >> "${_esd}/repo/a.txt" && git -C "${_esd}/repo" add a.txt && git -C "${_esd}/repo" commit -q -m "fix: b"
  _rgit="$(command -v git)"
  cat > "${_esd}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${_esd}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${_rgit}" config --replace-all remote.origin.url "${_esd}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${_rgit}" "\$@" ;; esac
exec "${_rgit}" "\$@"
EOF
  cat > "${_esd}/bin/gh" <<EOF
#!/usr/bin/env bash
sp="\$(cat "${_esd}/surv.pid" 2>/dev/null || true)"
if [ -n "\${sp}" ] && kill -0 "\${sp}" 2>/dev/null; then echo "ALIVE_AT_FORGE" >> "${_esd}/forge-check.log"; fi
case "\$1 \$2" in "api repos/test-org/test-repo") echo main ;; "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;; "pr list") ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${_esd}/bin/gitleaks"
  chmod +x "${_esd}/bin/"*
  # Spawn marked process sharing this test script's PID as PPID (same as post-code below).
  (
    ulimit -x $((1048576 + $$))
    ulimit -m $((1048576 + 4194304 - $$))
    setsid sleep 300 </dev/null >/dev/null 2>&1 &
    echo $! > "${_esd}/surv.pid"
  )
  _esrc=0
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${_esd}" && HOME="${_esd}/home" PATH="${_esd}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${_esd}/output" CODE_AUTO_MERGE=false exec bash "${POST_SCRIPT}" ) > "${_esd}/out.log" 2>&1 || _esrc=$?
  _spid="$(cat "${_esd}/surv.pid" 2>/dev/null || true)"
  if [[ "${_esrc}" -eq 0 && ! -s "${_esd}/forge-check.log" ]] && ! kill -0 "${_spid}" 2>/dev/null; then
    echo "PASS: entry-survivor-killed-before-forge-call"
  else
    kill -KILL "${_spid}" 2>/dev/null || true
    echo "FAIL: entry-survivor-killed-before-forge-call (rc=${_esrc})"
    FAILURES=$((FAILURES + 1))
  fi
fi

if [[ "${OSTYPE:-}" == linux* && -r /proc/self/limits ]]; then
  _run_pc_gate_case "gate-escaped-process-stopped-before-push" \
    "setsid sleep 300 </dev/null >/dev/null 2>&1 & echo \$! > '${_pc_cr_tmp}/gate-escaped-process-stopped-before-push/esc.pid'; exit 0" 0 yes
  _escpid="$(cat "${_pc_cr_tmp}/gate-escaped-process-stopped-before-push/esc.pid" 2>/dev/null || true)"
  if [[ -n "${_escpid}" ]] && ! kill -0 "${_escpid}" 2>/dev/null; then
    echo "PASS: gate-escaped-process-actually-gone"
  else
    kill -KILL "${_escpid}" 2>/dev/null || true
    echo "FAIL: gate-escaped-process-actually-gone"
    FAILURES=$((FAILURES + 1))
  fi
fi

rm -rf "${_pc_cr_tmp}"

# ---------------------------------------------------------------------------
# Recovery-patch integration tests with clean room
# ---------------------------------------------------------------------------
_rec_int_tmp="$(mktemp -d)"

# 1. recovery-not-captured-on-gate-tamper: hook modifies .git/config -> gate-tamper,
#    no recovery/ directory written, report says patch was not saved and why.
_run_rec_tamper_test() {
  local d="${_rec_int_tmp}/rec-tamper" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"; printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-rectamper
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "api repos/test-org/test-repo") echo main ;;
  "issue comment") cat > "${d}/comment.log" ;;
  *) echo '[]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  printf '#!/usr/bin/env bash\nprintf "[core]\\n\\thooksPath = /tmp/x\\n" >> .git/config\nexit 0\n' > "${d}/bin/pre-commit"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && ! -e "${d}/recovery" ]] \
     && grep -qF "not saved — the repository state changed during the pre-commit checks" "${d}/comment.log" 2>/dev/null; then
    echo "PASS: recovery-not-captured-on-gate-tamper"
  else
    echo "FAIL: recovery-not-captured-on-gate-tamper (rc=${rc} rec_exists=$([[ -e "${d}/recovery" ]] && echo yes || echo no))"
    cat "${d}/comment.log" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}
_run_rec_tamper_test

# 2. recovery-git-has-no-credential: recording git wrapper shows no local git command
#    of the recovery path carries any stash-class credential in its environment.
_run_rec_no_cred_test() {
  local d="${_rec_int_tmp}/rec-nocred" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"
  git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-recnocred
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "\$1" == "push" ]]; then
  echo "remote: permission denied" >&2
  exit 1
fi
# Record any stash-class credential env var on local git calls (not ls-remote/fetch/push).
if [[ " \$* " != *" ls-remote "* && " \$* " != *" fetch "* && " \$* " != *" push "* ]]; then
  if env | grep -qE '^(PUSH_TOKEN|GH_TOKEN|GITHUB_TOKEN|GITLAB_TOKEN|JIRA_TOKEN|GIT_CONFIG_VALUE_[0-9]+=Authorization:)'; then
    printf 'CRED_IN_LOCAL_GIT: %s\n' "\$*" >> "${d}/cred-seen.log"
  fi
  if [[ " \$* " == *" write-tree"* ]]; then echo "SAW_RECOVERY_GIT" >> "${d}/rec-git.log"; fi
fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat >/dev/null ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok-rec-sec GH_TOKEN=gh-rec-sec \
    JIRA_TOKEN=jira-rec-sec REPO_FULL_NAME=test-org/test-repo ISSUE_NUMBER=99 REPO_DIR=repo \
    FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && -f "${d}/recovery/agent-work.patch" && -s "${d}/rec-git.log" && ! -s "${d}/cred-seen.log" ]]; then
    echo "PASS: recovery-git-has-no-credential"
  else
    echo "FAIL: recovery-git-has-no-credential (rc=${rc} patch=$([[ -f "${d}/recovery/agent-work.patch" ]] && echo y || echo n) seen=$(cat "${d}/cred-seen.log" 2>/dev/null || true))"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_rec_no_cred_test

# 3. recovery-keeps-lfs-content-without-trusted-lfs: filter=lfs in .gitattributes
#    and no trusted git-lfs on PATH -> recovery patch is still saved with raw content.
_run_rec_lfs_no_tool_test() {
  local d="${_rec_int_tmp}/rec-lfs" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf '*.dat filter=lfs diff=lfs merge=lfs\n' > "${d}/repo/.gitattributes"
  printf 'init\n' > "${d}/repo/README.md"
  git -C "${d}/repo" add .gitattributes README.md && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-reclfs
  printf 'raw-lfs-text-payload\n' > "${d}/repo/data.dat"
  git -C "${d}/repo" -c filter.lfs.clean= -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false add data.dat
  git -C "${d}/repo" commit -q -m "add lfs data"
  # Also add an uncommitted LFS-matched file so trusted_git add -A exercises filter.lfs!
  printf 'uncommitted-lfs-text\n' > "${d}/repo/extra.dat"
  # Build a clean PATH holding the tools we need WITHOUT git-lfs.
  for _t in bash sh dirname basename jq curl python3 base64 mktemp sed awk tr cat grep head tail wc cut cp mv rm mkdir rmdir chmod ln readlink stat find uname tar shasum sha256sum env setpriv; do
    _tp="$(command -v "${_t}" 2>/dev/null || true)"
    [ -n "${_tp}" ] && ln -sf "${_tp}" "${d}/bin/${_t}"
  done
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "\$1" == "push" ]]; then echo "remote: push rejected" >&2; exit 1; fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat >/dev/null ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/git" "${d}/bin/gh" "${d}/bin/gitleaks"
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && -f "${d}/recovery/agent-work.patch" ]] \
     && grep -qF "uncommitted-lfs-text" "${d}/recovery/agent-work.patch"; then
    echo "PASS: recovery-keeps-lfs-content-without-trusted-lfs"
  else
    echo "FAIL: recovery-keeps-lfs-content-without-trusted-lfs (rc=${rc} patch=$([[ -f "${d}/recovery/agent-work.patch" ]] && echo y || echo n))"
    tail -n 12 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_rec_lfs_no_tool_test

# ---------------------------------------------------------------------------
# Recovery-patch snapshot, cleanup, RUN_DIR, and LFS tests
# ---------------------------------------------------------------------------

# recovery-after-hooks-holds-head-only
_run_r1_after_hooks_test() {
  local d="${_rec_int_tmp}/r1-after-hooks" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"
  printf 'keep\n' > "${d}/repo/other.txt"
  printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py other.txt .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-r1
  printf 'agent-commit-line\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: agent"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "\$1" == "push" ]]; then echo "remote: push rejected" >&2; exit 1; fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat >/dev/null ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  cat > "${d}/bin/pre-commit" <<'EOF'
#!/usr/bin/env bash
echo "hook-edit-outside" >> other.txt
echo "hook-untracked" > hook-new.txt
mkdir -p .git/info && echo "something" >> .git/info/exclude
exit 0
EOF
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && -f "${d}/recovery/agent-work.patch" && -f "${d}/recovery/README.md" ]] \
     && grep -qF "agent-commit-line" "${d}/recovery/agent-work.patch" \
     && ! grep -qF "hook-edit-outside" "${d}/recovery/agent-work.patch" \
     && ! grep -qF "hook-untracked" "${d}/recovery/agent-work.patch" \
     && ! grep -qF "hook-new.txt" "${d}/recovery/README.md" \
     && ! grep -qF "hook-new.txt" "${d}/out.log" \
     && grep -qF "Only committed work is included: the pre-commit hooks had already run." "${d}/recovery/README.md" \
     && grep -qF "Only committed work is included: the pre-commit hooks had already run." "${d}/out.log"; then
    echo "PASS: recovery-after-hooks-holds-head-only"
  else
    echo "FAIL: recovery-after-hooks-holds-head-only (rc=${rc})"
    cat "${d}/recovery/agent-work.patch" 2>/dev/null || true
    cat "${d}/recovery/README.md" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r1_after_hooks_test

# recovery-planted-files-removed-when-not-written (tamper, withheld, success, chmod555, symlink-dir, patch-as-dir)
_run_r2_planted_removed_test() {
  local sub="$1" rgit
  if [[ "${sub}" == "chmod555" && "$(id -u)" -eq 0 ]]; then
    echo "SKIP: recovery-planted-files-removed-when-not-written-chmod555 (root ignores 555 permissions)"
    return 0
  fi
  rgit="$(command -v git)"
  local d="${_rec_int_tmp}/r2-plant-${sub}" rc=0
  mkdir -p "${d}/bin" "${d}/home" "${d}/output" "${d}/ext-target"
  printf 'ext-keep\n' > "${d}/ext-target/agent-work.patch"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"; printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b "agent/99-r2${sub}"
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "${sub}" == "withheld" && "\$1" == "push" ]]; then echo "remote: push rejected" >&2; exit 1; fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;; "pr list") ;; "issue comment") cat >/dev/null ;; *) echo '[]' ;; esac
EOF
  cat > "${d}/bin/gitleaks" <<EOF
#!/usr/bin/env bash
bash "\${GITLEAKS_STUB_COUNT}" "\$@" </dev/null >&2  # history scans check this count
if [ "\${1:-}" = version ]; then echo 8.30.1; exit 0; fi
if [[ "${sub}" == "withheld" && " \$* " == *" --no-git "* ]]; then exit 2; fi
exit 0
EOF
  local hook_plant=""
  case "${sub}" in
    tamper)
      hook_plant="mkdir -p '${d}/recovery'
echo planted-patch > '${d}/recovery/agent-work.patch'
echo planted-readme > '${d}/recovery/README.md'
printf '[core]\n\thooksPath = /tmp/x\n' >> .git/config" ;;
    chmod555)
      hook_plant="mkdir -p '${d}/recovery'
echo planted-patch > '${d}/recovery/agent-work.patch'
echo planted-readme > '${d}/recovery/README.md'
chmod 555 '${d}/recovery'" ;;
    symlink-dir)
      hook_plant="mkdir -p '${d}/recovery'
mv '${d}/recovery' '${d}/recovery.aside'
ln -s '${d}/ext-target' '${d}/recovery'" ;;
    patch-as-dir)
      hook_plant="mkdir -p '${d}/recovery/agent-work.patch'
echo nested > '${d}/recovery/agent-work.patch/payload'
echo planted-readme > '${d}/recovery/README.md'" ;;
    *)
      hook_plant="mkdir -p '${d}/recovery'
echo planted-patch > '${d}/recovery/agent-work.patch'
echo planted-readme > '${d}/recovery/README.md'" ;;
  esac
  cat > "${d}/bin/pre-commit" <<EOF
#!/usr/bin/env bash
${hook_plant}
exit 0
EOF
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  local want_ok=1
  if [[ "${sub}" == "tamper" || "${sub}" == "withheld" ]]; then
    [[ "${rc}" -ne 0 ]] || want_ok=0
  else
    [[ "${rc}" -eq 0 ]] || want_ok=0
  fi
  if [[ "${sub}" == "symlink-dir" ]]; then
    if [[ -L "${d}/recovery" || "$(cat "${d}/ext-target/agent-work.patch" 2>/dev/null || true)" != "ext-keep" ]]; then
      want_ok=0
    fi
  fi
  if (( want_ok )) && [[ ! -e "${d}/recovery/agent-work.patch" && ! -L "${d}/recovery/agent-work.patch" && ! -e "${d}/recovery/README.md" && ! -L "${d}/recovery/README.md" ]]; then
    echo "PASS: recovery-planted-files-removed-when-not-written-${sub}"
  else
    echo "FAIL: recovery-planted-files-removed-when-not-written-${sub} (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r2_planted_removed_test tamper
_run_r2_planted_removed_test withheld
_run_r2_planted_removed_test success
_run_r2_planted_removed_test chmod555
_run_r2_planted_removed_test symlink-dir
_run_r2_planted_removed_test patch-as-dir

# recovery-cleanup-keeps-preexisting-symlink (tracked symlink recovery at entry is kept and target untouched)
_run_l1_preexisting_symlink_test() {
  local d="${_rec_int_tmp}/l1-presym" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  mkdir -p "${d}/repo/docs-rec"
  printf 'preexisting-target\n' > "${d}/repo/docs-rec/agent-work.patch"
  ln -s docs-rec "${d}/repo/recovery"
  printf 'a\n' > "${d}/repo/app.py"
  git -C "${d}/repo" add docs-rec/agent-work.patch recovery app.py && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-l1sym
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;; "pr list") ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}/repo" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=. FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 && -L "${d}/repo/recovery" \
     && "$(cat "${d}/repo/docs-rec/agent-work.patch" 2>/dev/null || true)" == "preexisting-target" ]]; then
    echo "PASS: recovery-cleanup-keeps-preexisting-symlink"
  else
    echo "FAIL: recovery-cleanup-keeps-preexisting-symlink (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_l1_preexisting_symlink_test

# recovery-tracked-readme-kept (RUN_DIR inside checkout with tracked recovery/README.md)
_run_r2_tracked_readme_test() {
  local d="${_rec_int_tmp}/r2-tracked" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  mkdir -p "${d}/repo/recovery"
  printf 'project recovery docs\n' > "${d}/repo/recovery/README.md"
  printf 'a\n' > "${d}/repo/app.py"
  git -C "${d}/repo" add recovery/README.md app.py && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-r2track
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;; "pr list") ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}/repo" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=. FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 && "$(cat "${d}/repo/recovery/README.md" 2>/dev/null || true)" == "project recovery docs" ]]; then
    echo "PASS: recovery-tracked-readme-kept"
  else
    echo "FAIL: recovery-tracked-readme-kept (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r2_tracked_readme_test

# recovery-refuses-swapped-run-dir (hook replaces RUN_DIR with a symlink)
_run_r3_swapped_rundir_test() {
  local d="${_rec_int_tmp}/r3-swap" rd="${_rec_int_tmp}/r3-swap/run" tgt="${_rec_int_tmp}/r3-swap/outside" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output" "${rd}" "${tgt}"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"; printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-r3swap
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "\$1" == "push" ]]; then echo "remote: push rejected" >&2; exit 1; fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat > "${d}/comment.log" ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  cat > "${d}/bin/pre-commit" <<EOF
#!/usr/bin/env bash
mv "${rd}" "${rd}.real"
ln -s "${tgt}" "${rd}"
exit 0
EOF
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${rd}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR="${d}/repo" FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && ! -e "${tgt}/recovery" ]] \
     && grep -qF "the recovery files could not be written safely" "${d}/comment.log" 2>/dev/null; then
    echo "PASS: recovery-refuses-swapped-run-dir"
  else
    echo "FAIL: recovery-refuses-swapped-run-dir (rc=${rc} tgt_rec=$([[ -e "${tgt}/recovery" ]] && echo y || echo n))"
    cat "${d}/comment.log" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r3_swapped_rundir_test

# recovery-uses-trusted-lfs-when-present (no pointer-to-content diff when trusted git-lfs exists)
_run_r4_trusted_lfs_test() {
  local real_lfs=""
  real_lfs="$(command -v git-lfs 2>/dev/null || true)"
  if [[ -z "${real_lfs}" ]]; then
    echo "SKIP: recovery-uses-trusted-lfs-when-present (no git-lfs on host)"
    return 0
  fi
  local d="${_rec_int_tmp}/r4-lfs" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  cat > "${d}/bin/git-lfs" <<EOF
#!/usr/bin/env bash
echo "CALLED:\$*" >> "${d}/lfs.log"
exec "${real_lfs}" "\$@"
EOF
  chmod +x "${d}/bin/git-lfs"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf '*.dat filter=lfs diff=lfs merge=lfs\n' > "${d}/repo/.gitattributes"
  printf 'lfs-content\n' > "${d}/repo/asset.dat"
  printf 'base\n' > "${d}/repo/code.txt"
  git -C "${d}/repo" \
    -c "filter.lfs.clean=${real_lfs} clean -- %f" \
    -c "filter.lfs.smudge=${real_lfs} smudge -- %f" \
    -c "filter.lfs.process=${real_lfs} filter-process" \
    -c "filter.lfs.required=true" add .gitattributes asset.dat code.txt
  git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-r4lfs
  printf 'agent-code\n' >> "${d}/repo/code.txt"
  git -C "${d}/repo" add code.txt && git -C "${d}/repo" commit -q -m "fix: code"
  # Change mtime after commit so recovery_snapshot must re-run the LFS clean filter.
  printf 'lfs-content\n' > "${d}/repo/asset.dat"
  touch -t 202001010000 "${d}/repo/asset.dat"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [[ "\$1" == "push" ]]; then echo "remote: push rejected" >&2; exit 1; fi
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat >/dev/null ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && -f "${d}/recovery/agent-work.patch" && -s "${d}/lfs.log" ]] \
     && grep -qF "agent-code" "${d}/recovery/agent-work.patch" \
     && ! grep -qF "asset.dat" "${d}/recovery/agent-work.patch"; then
    echo "PASS: recovery-uses-trusted-lfs-when-present"
  else
    echo "FAIL: recovery-uses-trusted-lfs-when-present (rc=${rc} lfs_called=$([[ -s "${d}/lfs.log" ]] && echo y || echo n))"
    cat "${d}/recovery/agent-work.patch" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r4_trusted_lfs_test

# uncommitted-status-lfs-repo-without-trusted-lfs (status does not fail as uncommitted-work-status-error)
_run_r5_uncommitted_lfs_test() {
  local d="${_rec_int_tmp}/r5-uncomm-lfs" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf '*.dat filter=lfs diff=lfs merge=lfs\n' > "${d}/repo/.gitattributes"
  printf 'v1\n' > "${d}/repo/asset.dat"
  git -C "${d}/repo" -c filter.lfs.clean= -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false add .gitattributes asset.dat
  git -C "${d}/repo" commit -q -m init && git -C "${d}/repo" push -q origin main
  printf 'v2-dirty\n' > "${d}/repo/asset.dat"
  for _t in bash sh dirname basename jq curl python3 base64 mktemp sed awk tr cat grep head tail wc cut cp mv rm mkdir rmdir chmod ln readlink stat find uname tar shasum sha256sum env setpriv; do
    _tp="$(command -v "${_t}" 2>/dev/null || true)"
    [ -n "${_tp}" ] && ln -sf "${_tp}" "${d}/bin/${_t}"
  done
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in "api repos/test-org/test-repo") echo main ;; "issue comment") cat > "${d}/comment.log" ;; *) echo '[]' ;; esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/git" "${d}/bin/gh" "${d}/bin/gitleaks"
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
    ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
    FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 ]] \
     && ! grep -q "git status failed while checking for uncommitted work" "${d}/out.log" \
     && grep -q "Agent left uncommitted changes" "${d}/out.log"; then
    echo "PASS: uncommitted-status-lfs-repo-without-trusted-lfs"
  else
    echo "FAIL: uncommitted-status-lfs-repo-without-trusted-lfs (rc=${rc})"
    tail -n 12 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_r5_uncommitted_lfs_test

# Missing setpriv on non-root Linux reports setup-error and skips tool auto-install
_run_missing_setpriv_tests() {
  if [[ "${OSTYPE:-}" != linux* || "${EUID}" -eq 0 ]]; then
    echo "SKIP: post-code-missing-setpriv-reports-setup-error (requires non-root Linux)"
    echo "SKIP: precommit-install-deps-skips-without-setpriv (requires non-root Linux)"
    return 0
  fi
  local d="${_rec_int_tmp}/no-setpriv" rc=0 rgit _t _tp
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output" "${d}/ws/scripts"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  printf 'import json; print(json.dumps({"tools":[{"name":"demo"}]}))\n' > "${d}/ws/scripts/resolve-precommit-tools.py"
  printf '#!/usr/bin/env bash\necho RAN > "%s/installer.log"\nexit 0\n' "${d}" > "${d}/ws/scripts/install-precommit-tools.sh"
  chmod +x "${d}/ws/scripts/install-precommit-tools.sh"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"
  printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
  git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-nosetpriv
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  # Copy every standard utility needed by post-code except setpriv.
  for _t in bash sh dirname basename jq curl python3 base64 mktemp sed awk tr cat grep head tail wc cut cp mv rm mkdir rmdir chmod ln readlink stat find uname tar shasum sha256sum env; do
    _tp="$(command -v "${_t}" 2>/dev/null || true)"
    [ -n "${_tp}" ] && ln -sf "${_tp}" "${d}/bin/${_t}"
  done
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "api repos/test-org/test-repo") echo main ;;
  "issue comment")
    prev=""
    for arg in "\$@"; do
      if [ "\${prev}" = "--body-file" ] && [ -f "\${arg}" ]; then cat "\${arg}" >> "${d}/comment.log"; fi
      if [ "\${prev}" = "--body" ]; then printf '%s\n' "\${arg}" >> "${d}/comment.log"; fi
      prev="\${arg}"
    done
    cat >> "${d}/comment.log" 2>/dev/null || true ;;
  *) echo '[]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  printf '#!/usr/bin/env bash\necho RAN > "%s/hook.log"\nexit 0\n' "${d}" > "${d}/bin/pre-commit"
  chmod +x "${d}/bin/git" "${d}/bin/gh" "${d}/bin/gitleaks" "${d}/bin/pre-commit"
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin" GITHUB_WORKSPACE="${d}/ws" PUSH_TOKEN=tok \
    REPO_FULL_NAME=test-org/test-repo ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github \
    GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" CODE_AUTO_MERGE=false \
    bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 && ! -e "${d}/hook.log" ]] \
     && ! git -C "${d}/remote.git" show-ref --verify --quiet refs/heads/agent/99-nosetpriv 2>/dev/null \
     && grep -qF "Setup error" "${d}/comment.log" 2>/dev/null \
     && grep -qF "setpriv" "${d}/comment.log" 2>/dev/null; then
    echo "PASS: post-code-missing-setpriv-reports-setup-error"
  else
    echo "FAIL: post-code-missing-setpriv-reports-setup-error (rc=${rc})"
    tail -n 15 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
  if [[ ! -e "${d}/installer.log" ]] \
     && grep -qF "::warning::Pre-commit tool auto-install skipped: setpriv is not available" "${d}/out.log"; then
    echo "PASS: precommit-install-deps-skips-without-setpriv"
  else
    echo "FAIL: precommit-install-deps-skips-without-setpriv (installer=$([[ -e "${d}/installer.log" ]] && echo ran || echo skipped))"
    tail -n 15 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_missing_setpriv_tests

# Output schema cache-symlink tests for post-code
_run_pc_schema_symlink_tests() {
  if ! python3 -I -c "import jsonschema; jsonschema.Draft202012Validator" 2>/dev/null; then
    echo "SKIP: post-code-schema-symlink-tests (no isolated jsonschema on host)"
    return 0
  fi
  local base="${_rec_int_tmp}/pc-sch-sym" rgit
  rgit="$(command -v git)"
  mkdir -p "${base}/other" "${base}/good" "${base}/bad-rel" "${base}/bad-abs" "${base}/bad-chain" "${base}/bad-dangle"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/good/content"
  ln -s content "${base}/good/content.json"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/other/content"
  ln -s ../other/content "${base}/bad-rel/content.json"
  ln -s "${base}/other/content" "${base}/bad-abs/content.json"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/bad-chain/real"
  ln -s real "${base}/bad-chain/content"
  ln -s content "${base}/bad-chain/content.json"
  ln -s missing-content "${base}/bad-dangle/content.json"

  local kind
  for kind in good bad-rel bad-abs bad-chain bad-dangle tamper-link tamper-target; do
    local d="${base}/run-${kind}" rc=0 sch_path="${base}/${kind}/content.json"
    mkdir -p "${d}/bin" "${d}/home" "${d}/output"
    printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
    git init -q --bare -b main "${d}/remote.git"
    git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
    git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
    printf 'a\n' > "${d}/repo/app.py"; printf 'repos: []\n' > "${d}/repo/.pre-commit-config.yaml"
    git -C "${d}/repo" add app.py .pre-commit-config.yaml && git -C "${d}/repo" commit -q -m init
    git -C "${d}/repo" push -q origin main
    git -C "${d}/repo" checkout -q -b "agent/99-sch-${kind}"
    printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
    cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
    cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "api repos/test-org/test-repo") echo main ;;
  "pr create") echo "https://github.com/test-org/test-repo/pull/1" ;;
  "pr list") ;;
  "issue comment")
    prev=""
    for arg in "\$@"; do
      if [ "\${prev}" = "--body-file" ] && [ -f "\${arg}" ]; then cat "\${arg}" >> "${d}/comment.log"; fi
      if [ "\${prev}" = "--body" ]; then printf '%s\n' "\${arg}" >> "${d}/comment.log"; fi
      prev="\${arg}"
    done
    cat >> "${d}/comment.log" 2>/dev/null || true ;;
  *) echo '[]' ;;
esac
EOF
    printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
    if [[ "${kind}" == "tamper-link" || "${kind}" == "tamper-target" ]]; then
      mkdir -p "${d}/cache"
      cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${d}/cache/content"
      cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${d}/cache/alt"
      ln -s content "${d}/cache/content.json"
      sch_path="${d}/cache/content.json"
      if [[ "${kind}" == "tamper-link" ]]; then
        printf '#!/usr/bin/env bash\nrm -f "%s/cache/content.json"\nln -s alt "%s/cache/content.json"\nexit 0\n' "${d}" "${d}" > "${d}/bin/pre-commit"
      else
        printf '#!/usr/bin/env bash\necho "{}" > "%s/cache/content"\nexit 0\n' "${d}" > "${d}/bin/pre-commit"
      fi
    else
      printf '#!/usr/bin/env bash\nexit 0\n' > "${d}/bin/pre-commit"
    fi
    chmod +x "${d}/bin/"*
    # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
    ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" PUSH_TOKEN=tok REPO_FULL_NAME=test-org/test-repo \
      ISSUE_NUMBER=99 REPO_DIR=repo FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false \
      FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" FULLSEND_OUTPUT_SCHEMA="${sch_path}" \
      CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
    if [[ "${kind}" == "good" ]]; then
      if [[ "${rc}" -eq 0 ]] && git -C "${d}/remote.git" show-ref --verify --quiet "refs/heads/agent/99-sch-${kind}" 2>/dev/null; then
        echo "PASS: post-code-schema-symlink-sibling-accepted"
      else
        echo "FAIL: post-code-schema-symlink-sibling-accepted (rc=${rc})"; tail -n 12 "${d}/out.log"; FAILURES=$((FAILURES + 1))
      fi
    elif [[ "${kind}" == tamper-* ]]; then
      if [[ "${rc}" -ne 0 ]] && ! git -C "${d}/remote.git" show-ref --verify --quiet "refs/heads/agent/99-sch-${kind}" 2>/dev/null \
         && grep -q "Gate tamper detected" "${d}/comment.log" 2>/dev/null; then
        echo "PASS: post-code-schema-symlink-${kind}"
      else
        echo "FAIL: post-code-schema-symlink-${kind} (rc=${rc})"; tail -n 12 "${d}/out.log"; FAILURES=$((FAILURES + 1))
      fi
    else
      local want="Cannot pin output schema '${sch_path}': it is a symlink that does not point to a regular file in the same directory"
      if [[ "${rc}" -ne 0 ]] && ! git -C "${d}/remote.git" show-ref --verify --quiet "refs/heads/agent/99-sch-${kind}" 2>/dev/null \
         && grep -qF "Setup error" "${d}/comment.log" 2>/dev/null && grep -qF "${want}" "${d}/comment.log" 2>/dev/null; then
        echo "PASS: post-code-schema-symlink-${kind}-refused"
      else
        echo "FAIL: post-code-schema-symlink-${kind}-refused (rc=${rc})"; tail -n 12 "${d}/out.log"; FAILURES=$((FAILURES + 1))
      fi
    fi
  done
}
_run_pc_schema_symlink_tests

# post-code with GH_HOST set to a non-github.com host authenticates gh pr create via GH_ENTERPRISE_TOKEN
_run_pc_gh_enterprise_test() {
  local d="${_rec_int_tmp}/pc-ghe-host" rc=0 rgit
  rgit="$(command -v git)"
  mkdir -p "${d}/bin" "${d}/home" "${d}/output"
  printf '{"target_branch":"main","pr_body":"ok"}\n' > "${d}/output/agent-result.json"
  git init -q --bare -b main "${d}/remote.git"
  git clone -q "${d}/remote.git" "${d}/repo" 2>/dev/null
  git -C "${d}/repo" config user.name fullsend-code && git -C "${d}/repo" config user.email bot@example.com
  printf 'a\n' > "${d}/repo/app.py"
  git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m init
  git -C "${d}/repo" push -q origin main
  git -C "${d}/repo" checkout -q -b agent/99-ghe
  printf 'b\n' >> "${d}/repo/app.py" && git -C "${d}/repo" add app.py && git -C "${d}/repo" commit -q -m "fix: b"
  cat > "${d}/bin/git" <<EOF
#!/usr/bin/env bash
export PIN_SHIM_ORIGIN_URL="${d}/remote.git"
if [ "\$1 \$2 \$3" = "config --replace-all remote.origin.url" ]; then exec "${rgit}" config --replace-all remote.origin.url "${d}/remote.git"; fi
case " \$* " in *" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "${PIN_LS_REMOTE_SHIM}" "${rgit}" "\$@" ;; esac
exec "${rgit}" "\$@"
EOF
  cat > "${d}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "api repos/test-org/test-repo") echo main ;;
  "pr create")
    if [ -z "\${GH_ENTERPRISE_TOKEN:-}" ]; then
      echo "GraphQL: Authentication required (createPullRequest)" >&2
      exit 1
    fi
    echo "PR_CREATED:\${GH_ENTERPRISE_TOKEN}" >> "${d}/pr.log"
    echo "https://ghemu.localhost/test-org/test-repo/pull/1" ;;
  "pr list") ;;
  *) echo '[]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "${1:-}" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${d}/bin/gitleaks"
  chmod +x "${d}/bin/"*
  # shellcheck disable=SC2031 # PATH is modified only in test subshells on purpose
  ( cd "${d}" && HOME="${d}/home" PATH="${d}/bin:${PATH}" GH_HOST="ghemu.localhost" \
    PUSH_TOKEN="tok-ghe-code" REPO_FULL_NAME=test-org/test-repo ISSUE_NUMBER=99 REPO_DIR=repo \
    FULLSEND_FORGE=github GITHUB_SIGNED_COMMITS=false FULLSEND_VALIDATED_ITERATION_DIR="${d}/output" \
    CODE_AUTO_MERGE=false bash "${POST_SCRIPT}" ) > "${d}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && grep -qxF "PR_CREATED:tok-ghe-code" "${d}/pr.log" 2>/dev/null; then
    echo "PASS: post-code-gh-enterprise-host-authenticates"
  else
    echo "FAIL: post-code-gh-enterprise-host-authenticates (rc=${rc})"
    tail -n 12 "${d}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
_run_pc_gh_enterprise_test

rm -rf "${_rec_int_tmp}"

# --- Summary ---

echo ""
if [ ${FAILURES} -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
