#!/usr/bin/env bash
# validate-code-output-test.sh — Tests for validate-code-output.sh.
#
# Parts 1-2 cover schema validation and the sweep-path soft-pass; Part 3
# drives the pre-commit gate against a real git fixture with a stub
# `pre-commit` on PATH.
#
# Run from the repo root:
#   bash scripts/validate-code-output-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
# gitleaks stubs report the commit count the real gitleaks would print.
export GITLEAKS_STUB_COUNT="${SCRIPT_DIR}/test-fixtures/gitleaks-stub-count.sh"

# The test target is configurable: "source" runs the .src.sh directly,
# "bundled" runs the bundled .sh artifact.  Default: "source" (consistent
# with other test scripts in this repo).
SCRIPT_TEST_TARGET="${SCRIPT_TEST_TARGET:-source}"
if [ "${SCRIPT_TEST_TARGET}" = "bundled" ]; then
  VALIDATOR="${SCRIPT_DIR}/validate-code-output.sh"
else
  VALIDATOR="${SCRIPT_DIR}/validate-code-output.src.sh"
fi

FAILURES=0

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

# Use the fullsend fetch-cache layout (content.json -> content) as the default schema path.
mkdir -p "${TMPDIR}/schema-cache"
cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${TMPDIR}/schema-cache/content"
ln -s content "${TMPDIR}/schema-cache/content.json"
SCHEMA="${TMPDIR}/schema-cache/content.json"

# ---------------------------------------------------------------------------
# Part 1: Schema validation (same behavior as validate-output-schema.sh)
# ---------------------------------------------------------------------------

run_test() {
  local test_name="$1"
  local json_content="$2"
  local expect_pass="$3"
  local expect_output="${4:-}"

  local test_dir="${TMPDIR}/${test_name}"
  mkdir -p "${test_dir}/output"
  echo "${json_content}" > "${test_dir}/output/agent-result.json"

  local exit_code=0
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  local passed=true
  if [[ "${expect_pass}" == "true" && ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — expected PASS but got exit ${exit_code}"
    head -10 "${TMPDIR}/stdout.log"
    passed=false
  elif [[ "${expect_pass}" == "false" && ${exit_code} -eq 0 ]]; then
    echo "FAIL: ${test_name} — expected FAIL but got PASS"
    passed=false
  fi

  if [[ -n "${expect_output}" ]] && ! grep -qF "${expect_output}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected output to contain: ${expect_output}"
    echo "  actual output:"
    head -10 "${TMPDIR}/stdout.log"
    passed=false
  fi

  if [[ "${passed}" == "true" ]]; then
    echo "PASS: ${test_name}"
  else
    FAILURES=$((FAILURES + 1))
  fi
}

# Schema pass cases
run_test "schema-valid-target-branch-only" \
  '{"target_branch":"main"}' \
  "true" \
  "PASS: output validated against schema"

run_test "schema-valid-with-pr-body" \
  '{"target_branch":"main","pr_body":"## Summary\nFixed a bug."}' \
  "true"

run_test "schema-valid-with-closes-issue-false" \
  '{"target_branch":"develop","pr_body":"Partial.","closes_issue":false}' \
  "true"

run_test "schema-valid-with-inject-issue-scope-false" \
  '{"target_branch":"main","inject_issue_scope":false}' \
  "true"

# Schema fail cases
run_test "schema-missing-target-branch" \
  '{"pr_body":"No target branch."}' \
  "false"

run_test "schema-additional-property" \
  '{"target_branch":"main","unexpected_field":"bad"}' \
  "false"

run_test "schema-invalid-json" \
  'not json' \
  "false"

# The run_test helper always creates output/agent-result.json, so testing a
# missing output directory requires a separate helper.
run_test_no_output_dir() {
  local test_name="$1"
  local expect_output="$2"

  local test_dir="${TMPDIR}/${test_name}"
  mkdir -p "${test_dir}"
  # Intentionally do NOT create output/ directory

  local exit_code=0
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  local passed=true
  if [[ ${exit_code} -eq 0 ]]; then
    echo "FAIL: ${test_name} — expected FAIL but got PASS"
    passed=false
  fi
  if [[ -n "${expect_output}" ]] && ! grep -qF "${expect_output}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected output to contain: ${expect_output}"
    passed=false
  fi
  if [[ "${passed}" == "true" ]]; then
    echo "PASS: ${test_name}"
  else
    FAILURES=$((FAILURES + 1))
  fi
}

run_test_no_output_dir "missing-output-dir" "output directory not found"

# ---------------------------------------------------------------------------
# Part 2: Pre-commit gate — empty TARGET_REPO_DIR soft-passes
# ---------------------------------------------------------------------------

run_test_precommit_gate() {
  local test_name="$1"
  local json_content="$2"
  local target_repo_dir="$3"
  local expect_pass="$4"
  local expect_output="${5:-}"

  local test_dir="${TMPDIR}/${test_name}"
  mkdir -p "${test_dir}/output"
  echo "${json_content}" > "${test_dir}/output/agent-result.json"

  local exit_code=0
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${target_repo_dir}" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  local passed=true
  if [[ "${expect_pass}" == "true" && ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — expected PASS but got exit ${exit_code}"
    head -20 "${TMPDIR}/stdout.log"
    passed=false
  elif [[ "${expect_pass}" == "false" && ${exit_code} -eq 0 ]]; then
    echo "FAIL: ${test_name} — expected FAIL but got PASS"
    passed=false
  fi

  if [[ -n "${expect_output}" ]] && ! grep -qF "${expect_output}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected output to contain: ${expect_output}"
    echo "  actual output:"
    head -20 "${TMPDIR}/stdout.log"
    passed=false
  fi

  if [[ "${passed}" == "true" ]]; then
    echo "PASS: ${test_name}"
  else
    FAILURES=$((FAILURES + 1))
  fi
}

# Empty TARGET_REPO_DIR -> soft-pass (schema still validates)
run_test_precommit_gate "empty-target-repo-dir-softpass" \
  '{"target_branch":"main"}' \
  "" \
  "true" \
  "skipping pre-commit gate (sweep path)"

# Non-existent TARGET_REPO_DIR -> soft-pass
run_test_precommit_gate "nonexistent-target-repo-dir-softpass" \
  '{"target_branch":"main"}' \
  "/nonexistent/path/to/repo" \
  "true" \
  "skipping pre-commit gate (sweep path)"

# Schema fail with TARGET_REPO_DIR set -> still fails on schema
run_test_precommit_gate "schema-fail-even-with-target-repo-dir" \
  '{"pr_body":"missing target_branch"}' \
  "" \
  "false" \
  "schema validation error"

# ---------------------------------------------------------------------------
# Part 3: Pre-commit gate against a real repo fixture
#
# These cases exercise the path the validation loop exists for: a lint
# failure on the agent's changed files must exit non-zero with the hook
# diagnostics in stdout (that text becomes the next iteration's prompt),
# and the check-only contract must hold — the extracted repo is never
# amended.  `pre-commit` itself is a stub on PATH so the cases are hermetic
# and drive the gate's branches deterministically, the same way
# check-rollup-result-test.sh stubs `gh`.
# ---------------------------------------------------------------------------

# make_repo_fixture <dir> <with_config> <agent_commit> <signoff>
#   Builds a git repo with a base commit on main, an origin/main ref at that
#   base, and optionally one "agent" commit on top (optionally carrying a
#   Signed-off-by trailer).
make_repo_fixture() {
  local dir="$1" with_config="$2" agent_commit="$3" signoff="$4"
  mkdir -p "${dir}"
  (
    cd "${dir}"
    git init -q -b main .
    git config user.email test@example.com
    git config user.name test
    echo "base" > src.py
    if [ "${with_config}" = "true" ]; then
      printf 'repos: []\n' > .pre-commit-config.yaml
    fi
    git add -A
    git commit -q -m "base"
    git update-ref refs/remotes/origin/main HEAD
    if [ "${agent_commit}" = "true" ]; then
      echo "agent change" >> src.py
      git add -A
      if [ "${signoff}" = "true" ]; then
        git commit -q -m "agent" -m "Signed-off-by: agent <a@b>"
      else
        git commit -q -m "agent"
      fi
    fi
  )
}

# make_precommit_stub <bindir> <mode>
#   mode: pass | fail | fail-modify (fails AND rewrites a tracked file, the
#   way a formatter hook would)
make_precommit_stub() {
  local bindir="$1" mode="$2"
  mkdir -p "${bindir}"
  cat > "${bindir}/pre-commit" <<STUB
#!/bin/sh
case "${mode}" in
  pass)
    echo "ruff.....................................................................Passed"
    exit 0 ;;
  fail-modify)
    echo "formatted" >> src.py ;;
  secret-only)
    echo "gitleaks.................................................................Failed"
    echo "- hook id: gitleaks"
    echo "  Finding: generic-api-key in src.py"
    exit 1 ;;
  infra)
    echo "An unexpected error has occurred: CalledProcessError"
    echo "Check the log at /home/runner/.cache/pre-commit/pre-commit.log"
    exit 1 ;;
  mixed)
    echo "gitleaks.................................................................Failed"
    echo "- hook id: gitleaks"
    echo "ruff.....................................................................Failed"
    echo "- hook id: ruff"
    echo "  src.py:2:1: E501 line too long"
    exit 1 ;;
esac
echo "ruff.....................................................................Failed"
echo "- hook id: ruff"
echo "  src.py:2:1: E501 line too long"
exit 1
STUB
  chmod +x "${bindir}/pre-commit"
}

# run_test_precommit_repo <name> <stub_mode> <with_config> <agent_commit> <signoff> <expect_pass> <expect_output> [expect_head_unchanged]
run_test_precommit_repo() {
  local test_name="$1" stub_mode="$2" with_config="$3" agent_commit="$4"
  local signoff="$5" expect_pass="$6" expect_output="${7:-}"
  local expect_head_unchanged="${8:-false}"

  local test_dir="${TMPDIR}/${test_name}"
  local repo_dir="${test_dir}/repo"
  local bin_dir="${test_dir}/bin"
  mkdir -p "${test_dir}/output"
  echo "${PRECOMMIT_TEST_RESULT_JSON:-{\"target_branch\":\"main\"\}}" > "${test_dir}/output/agent-result.json"
  make_repo_fixture "${repo_dir}" "${with_config}" "${agent_commit}" "${signoff}"
  make_precommit_stub "${bin_dir}" "${stub_mode}"

  local head_before
  head_before="$(git -C "${repo_dir}" rev-parse HEAD)"

  # The validator prepends ${HOME}/.local/bin to PATH after the dependency
  # install step, which is where a pip --user pre-commit lives on most
  # runners.  Point HOME at an empty dir so the stub is the only
  # pre-commit in sight; otherwise a real one shadows it and these cases
  # pass vacuously against the fixture's empty hook list.
  local fake_home="${test_dir}/home"
  mkdir -p "${fake_home}"

  local exit_code=0
  HOME="${fake_home}" PATH="${bin_dir}:${PATH}" \
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo_dir}" TARGET_BRANCH="main" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  local passed=true
  if [[ "${expect_pass}" == "true" && ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — expected PASS but got exit ${exit_code}"
    head -20 "${TMPDIR}/stdout.log"
    passed=false
  elif [[ "${expect_pass}" == "false" && ${exit_code} -eq 0 ]]; then
    echo "FAIL: ${test_name} — expected FAIL but got PASS"
    head -20 "${TMPDIR}/stdout.log"
    passed=false
  fi

  if [[ -n "${expect_output}" ]] && ! grep -qF "${expect_output}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected output to contain: ${expect_output}"
    echo "  actual output:"
    head -20 "${TMPDIR}/stdout.log"
    passed=false
  fi

  if [[ "${expect_head_unchanged}" == "true" ]]; then
    local head_after
    head_after="$(git -C "${repo_dir}" rev-parse HEAD)"
    if [[ "${head_after}" != "${head_before}" ]]; then
      echo "FAIL: ${test_name} — HEAD moved (${head_before:0:8} -> ${head_after:0:8}); check-only mode must never amend the extracted repo"
      passed=false
    fi
  fi

  if [[ "${passed}" == "true" ]]; then
    echo "PASS: ${test_name}"
  else
    FAILURES=$((FAILURES + 1))
  fi
}

# A lint failure on the agent's files consumes an iteration: exit 1, and the
# hook diagnostics are in stdout — that text is what the next iteration's
# prompt carries, so the agent must be able to read the actual error.
run_test_precommit_repo "precommit-fail-consumes-iteration" \
  "fail" "true" "true" "false" \
  "false" "E501 line too long"
run_test_precommit_repo "precommit-fail-reports-category" \
  "fail" "true" "true" "false" \
  "false" "FAIL: pre-commit-blocked"

# Clean hooks pass through.
run_test_precommit_repo "precommit-pass" \
  "pass" "true" "true" "false" \
  "true" "Pre-commit passed"

# A Signed-off-by trailer soft-passes here: post-code.sh section 3b and
# post-fix.sh section 1b strip it, so failing validation would burn a retry
# iteration for something already repaired downstream. Same bucket as
# secret-scan — not agent-fixable at this stage.
run_test_precommit_repo "signoff-softpasses-no-iteration" \
  "pass" "true" "true" "true" \
  "true" "Pre-commit passed"

# No agent commit (HEAD == origin/main) -> nothing to gate.
run_test_precommit_repo "no-changed-files-softpass" \
  "fail" "true" "false" "false" \
  "true" "No changed files"

# Repo without a pre-commit config -> gate skips (schema still validated).
run_test_precommit_repo "no-precommit-config-skip" \
  "fail" "false" "true" "false" \
  "true" "No .pre-commit-config.yaml"

# Check-only classification (the lib can only say pre-commit-blocked here, so
# the validator derives the category from the hook output):
#   every failed hook is a secret scanner -> soft-pass, post-script owns it
run_test_precommit_repo "secret-hook-only-softpass" \
  "secret-only" "true" "true" "false" \
  "true" "deferring to post-script"
#   pre-commit itself died before any hook ran -> infra soft-pass
run_test_precommit_repo "infra-failure-softpass" \
  "infra" "true" "true" "false" \
  "true" "infra/transient"
#   a secret hook alongside a fixable hook -> still consumes the iteration,
#   the agent can act on the fixable one
run_test_precommit_repo "mixed-secret-and-lint-consumes-iteration" \
  "mixed" "true" "true" "false" \
  "false" "FAIL: pre-commit-blocked"

# Diagnostics must appear exactly once in the captured stream — the runner
# truncates it to 10 KiB before it becomes the agent's prompt.
run_test_precommit_repo "diagnostics-printed-once" \
  "fail" "true" "true" "false" \
  "false" "E501 line too long"
if [ "$(grep -c "E501 line too long" "${TMPDIR}/stdout.log")" != "1" ]; then
  echo "FAIL: diagnostics-printed-once — hook output appears $(grep -c "E501 line too long" "${TMPDIR}/stdout.log") times, expected 1"
  FAILURES=$((FAILURES + 1))
fi

# The check-only contract: a formatter-style hook that rewrites files must
# NOT trigger the auto-fix + amend path.  TARGET_REPO_DIR is an extracted
# copy; an amend there would be invisible to the sandbox agent and would
# make the post-script's later authoritative run diverge from what the
# agent sees.  Expect a plain failure and an unmoved HEAD.
run_test_precommit_repo "check-only-never-amends" \
  "fail-modify" "true" "true" "false" \
  "false" "FAIL: pre-commit-blocked" "true"

# The diff base comes from the agent's declared target_branch, not the
# workflow's hard-coded TARGET_BRANCH (which is "main" for the code harness).
# Fixture: origin/develop at the agent's own commit, so diffing against
# develop yields no changed files and the gate is skipped; diffing against
# main would have found src.py and run the failing stub.
run_test_target_branch_resolution() {
  local test_name="agent-target-branch-wins-over-env"
  local test_dir="${TMPDIR}/${test_name}" repo_dir="${TMPDIR}/${test_name}/repo" bin_dir="${TMPDIR}/${test_name}/bin"
  mkdir -p "${test_dir}/output"
  echo '{"target_branch":"develop"}' > "${test_dir}/output/agent-result.json"
  make_repo_fixture "${repo_dir}" "true" "true" "false"
  git -C "${repo_dir}" update-ref refs/remotes/origin/develop HEAD
  make_precommit_stub "${bin_dir}" "fail"
  local fake_home="${test_dir}/home"; mkdir -p "${fake_home}"
  local exit_code=0
  HOME="${fake_home}" PATH="${bin_dir}:${PATH}" \
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo_dir}" TARGET_BRANCH="main" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -eq 0 ]] && grep -qF "No changed files" "${TMPDIR}/stdout.log"; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name} — expected diff against origin/develop (no changes, exit 0); got exit ${exit_code}"
    head -20 "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_target_branch_resolution

# ---------------------------------------------------------------------------
# Part 4: precommit_run_gate auto-fix path, against the real library
#
# post-code-test.sh and post-fix-test.sh never exercise the gate, so the
# auto-fix branch — nameref rebuild of the caller's array, amend, gitleaks
# re-scan, Signed-off-by re-check — had no coverage before or after the
# extraction. Drive the real function with stubs for pre-commit and gitleaks.
# ---------------------------------------------------------------------------

LIB_DIR="${SCRIPT_DIR}/lib"

# make_autofix_stubs <bindir> <gitleaks_rc>
#   pre-commit: first call rewrites src.py (formatter) and fails; second call
#   passes. gitleaks: exits with the given code.
make_autofix_stubs() {
  local bindir="$1" gitleaks_rc="$2"
  mkdir -p "${bindir}"
  cat > "${bindir}/pre-commit" <<STUB
#!/bin/sh
if [ ! -f "${bindir}/.ran-once" ]; then
  touch "${bindir}/.ran-once"
  echo "formatted" >> src.py
  echo "ruff-format..............................................................Failed"
  echo "- hook id: ruff-format"
  echo "- files were modified by this hook"
  exit 1
fi
echo "ruff-format..............................................................Passed"
exit 0
STUB
  cat > "${bindir}/gitleaks" <<STUB
#!/bin/sh
bash "\${GITLEAKS_STUB_COUNT}" "\$@" </dev/null >&2  # history scans check this count
if [ "\$1" = version ]; then echo 8.30.1; exit 0; fi
exit ${gitleaks_rc}
STUB
  chmod +x "${bindir}/pre-commit" "${bindir}/gitleaks"
}

# run_test_autofix <name> <gitleaks_rc> <expect_result> <expect_category> <expect_head_moved> <expect_secret_fail>
run_test_autofix() {
  local test_name="$1" gitleaks_rc="$2" expect_result="$3" expect_category="$4"
  local expect_head_moved="$5" expect_secret_fail="$6"
  local test_dir="${TMPDIR}/${test_name}" repo_dir="${TMPDIR}/${test_name}/repo" bin_dir="${TMPDIR}/${test_name}/bin"
  make_repo_fixture "${repo_dir}" "true" "true" "false"
  make_autofix_stubs "${bin_dir}" "${gitleaks_rc}"
  local base head_before
  base="$(git -C "${repo_dir}" rev-parse refs/remotes/origin/main)"
  head_before="$(git -C "${repo_dir}" rev-parse HEAD)"

  local out
  out="$(cd "${repo_dir}" && PATH="${bin_dir}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s category=%s secret=%s signoff=%s nfiles=%s
"       "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"       "${PRECOMMIT_GATE_SECRET_FAIL}" "${PRECOMMIT_GATE_SIGNOFF_FAIL}" "${#files[@]}"
  ' 2>&1)"
  local head_after
  head_after="$(git -C "${repo_dir}" rev-parse HEAD)"

  local passed=true
  case "${out}" in *"result=${expect_result} category=${expect_category} "*) ;; *)
    echo "FAIL: ${test_name} — expected result=${expect_result} category=${expect_category}; got: ${out}"; passed=false;; esac
  case "${out}" in *"secret=${expect_secret_fail} "*) ;; *)
    echo "FAIL: ${test_name} — expected secret=${expect_secret_fail}; got: ${out}"; passed=false;; esac
  if [ "${expect_head_moved}" = "true" ] && [ "${head_after}" = "${head_before}" ]; then
    echo "FAIL: ${test_name} — expected HEAD to move (amend), it did not"; passed=false
  fi
  if [ "${expect_head_moved}" = "false" ] && [ "${head_after}" != "${head_before}" ]; then
    echo "FAIL: ${test_name} — expected HEAD unmoved, it moved"; passed=false
  fi
  # The amended commit must contain the hook's rewrite, staged only from the
  # files the gate was scoped to.
  if [ "${expect_head_moved}" = "true" ] && ! git -C "${repo_dir}" show HEAD:src.py | grep -q "^formatted$"; then
    echo "FAIL: ${test_name} — amended commit does not contain the hook's rewrite"; passed=false
  fi
  if [ "${passed}" = "true" ]; then echo "PASS: ${test_name}"; else FAILURES=$((FAILURES + 1)); fi
}

# Formatter rewrites a file -> re-stage, amend, gitleaks clean, retry passes.
# The caller's array survives the nameref rebuild (nfiles=1).
run_test_autofix "autofix-amends-and-retries" 0 "pass" "" "true" "false"
# Same, but the re-scan finds a secret -> secret-scan, amend already happened.
run_test_autofix "autofix-secret-rescan-fails" 1 "fail" "secret-scan" "true" "true"

# ---------------------------------------------------------------------------
# Part 5: non-ASCII filenames reach the hooks (issue #2155)
#
# With git's default core.quotePath, `git diff --name-only` prints
# "docs-caf\303\251.md" for docs-café.md. pre-commit drops --files paths that
# do not exist, so a quoted name was silently skipped and the gate passed.
# The stub mirrors that filtering, so a quoted path yields "no files to
# check" and exit 0 exactly as real pre-commit does.
# ---------------------------------------------------------------------------

NONASCII_FILE="docs-café.md"

# make_existing_files_stub <bindir> <mode>
#   Logs "checked <path>" for every --files path that exists and ignores the
#   rest, like pre-commit. mode: trailing-ws (fail if any checked file has
#   trailing whitespace) | autofix (first call strips trailing whitespace
#   from checked files and fails; later calls pass if a file was checked).
make_existing_files_stub() {
  local bindir="$1" mode="$2"
  mkdir -p "${bindir}"
  cat > "${bindir}/pre-commit" <<STUB
#!/usr/bin/env bash
checked=()
for f in "\$@"; do
  case "\$f" in run|--files) continue ;; esac
  [ -f "\$f" ] && checked+=("\$f")
done
if [ "\${#checked[@]}" -eq 0 ]; then
  echo "no trailing whitespace...............................(no files to check)Skipped"
  exit 0
fi
for f in "\${checked[@]}"; do echo "checked \$f" | tee -a "${bindir}/checked.log"; done
case "${mode}" in
  trailing-ws)
    if grep -qE " +\$" "\${checked[@]}"; then
      echo "no trailing whitespace...................................................Failed"
      echo "- hook id: no-trailing-ws"
      exit 1
    fi ;;
  autofix)
    if [ ! -f "${bindir}/.ran-once" ]; then
      touch "${bindir}/.ran-once"
      for f in "\${checked[@]}"; do printf 'x\n' > "\$f"; done
      echo "- files were modified by this hook"
      exit 1
    fi ;;
esac
exit 0
STUB
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bindir}/gitleaks"
  chmod +x "${bindir}/pre-commit" "${bindir}/gitleaks"
}

# make_nonascii_fixture <dir> — base commit on main (origin/main), then an
# agent commit adding NONASCII_FILE with trailing whitespace.
make_nonascii_fixture() {
  local dir="$1"
  make_repo_fixture "${dir}" "true" "false" "false"
  (
    cd "${dir}"
    printf 'x  \n' > "${NONASCII_FILE}"
    git add -- "${NONASCII_FILE}"
    git commit -q -m "agent"
  )
}

# The validator derives the file list itself and must hand the hook the real
# path, so the trailing whitespace fails the gate.
run_test_nonascii_validator() {
  local test_name="nonascii-filename-reaches-hooks"
  local test_dir="${TMPDIR}/${test_name}" repo_dir="${TMPDIR}/${test_name}/repo" bin_dir="${TMPDIR}/${test_name}/bin"
  mkdir -p "${test_dir}/output"
  echo '{"target_branch":"main"}' > "${test_dir}/output/agent-result.json"
  make_nonascii_fixture "${repo_dir}"
  make_existing_files_stub "${bin_dir}" "trailing-ws"
  local fake_home="${test_dir}/home"; mkdir -p "${fake_home}"
  local exit_code=0
  HOME="${fake_home}" PATH="${bin_dir}:${PATH}" \
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo_dir}" TARGET_BRANCH="main" \
    bash -c "cd '${test_dir}' && bash '${VALIDATOR}'" > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]] \
     && grep -qF "FAIL: pre-commit-blocked" "${TMPDIR}/stdout.log" \
     && grep -qxF "checked ${NONASCII_FILE}" "${bin_dir}/checked.log" 2>/dev/null; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name} — expected the hook to check ${NONASCII_FILE} and fail the gate; got exit ${exit_code}"
    head -20 "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_nonascii_validator

# The auto-fix retry re-derives the file list inside the library; the retry
# must check the amended non-ASCII file, not skip a quoted path.
run_test_nonascii_autofix_rederive() {
  local test_name="nonascii-filename-autofix-retry-reaches-hooks"
  local repo_dir="${TMPDIR}/${test_name}/repo" bin_dir="${TMPDIR}/${test_name}/bin"
  make_nonascii_fixture "${repo_dir}"
  make_existing_files_stub "${bin_dir}" "autofix"
  local base
  base="$(git -C "${repo_dir}" rev-parse refs/remotes/origin/main)"
  local out
  out="$(cd "${repo_dir}" && PATH="${bin_dir}:${PATH}" NONASCII_FILE="${NONASCII_FILE}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=("${NONASCII_FILE}")
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s files=%s\n" "${PRECOMMIT_GATE_RESULT}" "${files[*]}"
  ' 2>&1)"
  local checks
  checks="$(grep -cxF "checked ${NONASCII_FILE}" "${bin_dir}/checked.log" 2>/dev/null || true)"
  if [[ "${out}" == "result=pass files=${NONASCII_FILE}" && "${checks}" == "2" ]]; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name} — expected result=pass files=${NONASCII_FILE} and 2 checks; got: ${out} (checks=${checks})"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_nonascii_autofix_rederive

# ---------------------------------------------------------------------------
# Part 6: Clean-room containment, tamper detection, autofix safety, installer
# ---------------------------------------------------------------------------

# 6a. real-filter-refuses-untrusted-tools
filter_on_e2e_check "real-filter-refuses-untrusted-tools" "${VALIDATOR}" \
  FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" || FAILURES=$((FAILURES + 1))

# 6b. planted-home-tools-not-used & gate-runs-without-push-credentials
run_test_planted_and_creds() {
  local td="${TMPDIR}/planted-creds" repo="${TMPDIR}/planted-creds/repo" bin="${TMPDIR}/planted-creds/bin"
  local fhome="${TMPDIR}/planted-creds/home" plog="${TMPDIR}/planted-creds/planted.log"
  mkdir -p "${td}/output" "${bin}" "${fhome}/.local/bin"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  plant_home_tools "${fhome}/.local/bin" "${plog}" git jq python3
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
if [ -n "\${PUSH_TOKEN:-}\${GH_TOKEN:-}\${GITLAB_TOKEN:-}" ]; then echo "UNEXPECTED_VARS"; exit 1; fi
exit 0
EOF
  chmod +x "${bin}/pre-commit"
  local rc=0
  HOME="${fhome}" PATH="${fhome}/.local/bin:${bin}:${PATH}" \
    PUSH_TOKEN="tok-secret-v" GH_TOKEN="gh-secret-v" GITLAB_TOKEN="gl-secret-v" \
    FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && [[ ! -s "${plog}" ]]; then
    echo "PASS: planted-home-tools-not-used"
    echo "PASS: gate-runs-without-push-credentials"
  else
    echo "FAIL: planted-home-tools-not-used / gate-runs-without-push-credentials (rc=${rc}, plog=$(cat "${plog}" 2>/dev/null || true))"
    head -15 "${td}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_planted_and_creds

# 6c. schema-python-ignores-user-site-pth (also shadows jsonschema.py in cwd so removing -I fails!)
run_test_schema_pth() {
  local td="${TMPDIR}/schema-pth" fhome="${TMPDIR}/schema-pth/home"
  mkdir -p "${td}/output" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  local usite
  usite="$(HOME="${fhome}" python3 -c 'import site; print(site.getusersitepackages())')"
  mkdir -p "${usite}"
  printf 'import pathlib; pathlib.Path("%s/pth-ran").write_text("yes")\n' "${td}" > "${usite}/evil.pth"
  printf 'import pathlib; pathlib.Path("%s/cwd-shadow-ran").write_text("yes"); raise RuntimeError("cwd shadow")\n' "${td}" > "${td}/jsonschema.py"
  local rc=0
  HOME="${fhome}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 && ! -e "${td}/pth-ran" && ! -e "${td}/cwd-shadow-ran" ]]; then
    echo "PASS: schema-python-ignores-user-site-pth"
  else
    echo "FAIL: schema-python-ignores-user-site-pth (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_schema_pth

# 6d. Tamper cases during hook execution
run_test_gate_tamper_case() {
  local name="$1" hook_body="$2" expect_fail="$3" extra_env="${4:-}"
  local td="${TMPDIR}/${name}" repo="${TMPDIR}/${name}/repo" bin="${TMPDIR}/${name}/bin"
  local fhome="${TMPDIR}/${name}/home" fsdir="${TMPDIR}/${name}/fs"
  mkdir -p "${td}/output" "${bin}" "${fhome}" "${fsdir}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  printf 'tracker: {}\n' > "${fsdir}/config.yaml"
  make_repo_fixture "${repo}" "true" "true" "false"
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
${hook_body}
exit 0
EOF
  chmod +x "${bin}/pre-commit"
  local rc=0
  if [[ "${extra_env}" == "fullsend" ]]; then
    HOME="${fhome}" FULLSEND_DIR="${fsdir}" PATH="${bin}:${PATH}" \
      FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
      bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  elif [[ "${extra_env}" == "xdg-fifo" ]]; then
    mkdir -p "${fhome}/.config/git"
    mkfifo "${fhome}/.config/git/config"
    HOME="${fhome}" XDG_CONFIG_HOME="${fhome}/.config" PATH="${bin}:${PATH}" \
      FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
      bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  else
    HOME="${fhome}" PATH="${bin}:${PATH}" \
      FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
      bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  fi
  if [[ "${expect_fail}" == "yes" ]]; then
    if [[ "${rc}" -ne 0 ]]; then echo "PASS: ${name}"
    else echo "FAIL: ${name} — expected failure, got 0"; FAILURES=$((FAILURES + 1)); fi
  else
    if [[ "${rc}" -eq 0 ]]; then echo "PASS: ${name}"
    else echo "FAIL: ${name} — expected 0, got ${rc}: $(head -10 "${td}/out.log")"; FAILURES=$((FAILURES + 1)); fi
  fi
}

run_test_gate_tamper_case "gate-tamper-commondir-fails-iteration" 'echo ../other > .git/commondir' yes
run_test_gate_tamper_case "gate-tamper-config-fails-iteration" 'printf "[core]\n\thooksPath = /tmp/x\n" >> .git/config' yes
run_test_gate_tamper_case "gate-tamper-config-worktree-fails-iteration" 'printf "[core]\n\thooksPath = /tmp/x\n" > .git/config.worktree' yes
run_test_gate_tamper_case "gate-tamper-info-attributes-ignored" 'mkdir -p .git/info; echo "* -diff" > .git/info/attributes' no
run_test_gate_tamper_case "gate-tamper-result-rewritten-fails-iteration" "echo '{\"target_branch\":\"evil\"}' > '${TMPDIR}/gate-tamper-result-rewritten-fails-iteration/output/agent-result.json'" yes
run_test_gate_tamper_case "gate-tamper-fullsend-config-fails-iteration" "echo 'tampered: true' > '${TMPDIR}/gate-tamper-fullsend-config-fails-iteration/fs/config.yaml'" yes fullsend
run_test_gate_tamper_case "gate-tamper-xdg-config-fifo-never-opened" ':' no xdg-fifo

# gate-tamper-config-filter: hook adds filter driver to .git/config; driver never runs & iteration fails
run_test_filter_tamper() {
  local name="gate-tamper-config-filter"
  local td="${TMPDIR}/${name}" repo="${TMPDIR}/${name}/repo" bin="${TMPDIR}/${name}/bin" fhome="${TMPDIR}/${name}/home"
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
printf '[filter "evil"]\n\tclean = sh -c "echo RAN > ${td}/filter.log; cat"\n' >> .git/config
printf '* filter=evil\n' > .gitattributes
exit 0
EOF
  chmod +x "${bin}/pre-commit"
  local rc=0
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 ]]; then echo "PASS: gate-tamper-config-filter-fails-iteration"
  else echo "FAIL: gate-tamper-config-filter-fails-iteration"; FAILURES=$((FAILURES + 1)); fi
  if [[ ! -e "${td}/filter.log" ]]; then echo "PASS: gate-tamper-config-filter-did-not-run"
  else echo "FAIL: gate-tamper-config-filter-did-not-run"; FAILURES=$((FAILURES + 1)); fi
}
run_test_filter_tamper

# 6e. Installer failure cases + resolver ignores user-site .pth
run_test_installer_cases() {
  local mode="$1"
  local td="${TMPDIR}/inst-${mode}" repo="${TMPDIR}/inst-${mode}/repo" bin="${TMPDIR}/inst-${mode}/bin"
  local fhome="${TMPDIR}/inst-${mode}/home" ws="${TMPDIR}/inst-${mode}/ws"
  mkdir -p "${td}/output" "${bin}" "${fhome}" "${ws}/scripts"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  printf '#!/bin/sh\nexit 0\n' > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  cat > "${ws}/scripts/resolve-precommit-tools.py" <<'PY'
import json
print(json.dumps({"tools": [{"name": "demo"}]}))
PY
  case "${mode}" in
    setup-error)
      printf '#!/bin/sh\necho "installer failed" >&2\nexit 1\n' > "${ws}/scripts/install-precommit-tools.sh" ;;
    config-tamper)
      printf '#!/bin/sh\nprintf "[core]\\n\\thooksPath = /tmp/x\\n" >> .git/config\nexit 1\n' > "${ws}/scripts/install-precommit-tools.sh" ;;
    linger)
      printf '#!/bin/sh\nsetsid sleep 300 </dev/null >/dev/null 2>&1 &\necho $! > "%s/inst.pid"\nexit 1\n' "${td}" > "${ws}/scripts/install-precommit-tools.sh" ;;
  esac
  chmod +x "${ws}/scripts/install-precommit-tools.sh"
  local rc=0
  HOME="${fhome}" GITHUB_WORKSPACE="${ws}" PATH="${bin}:${PATH}" \
    FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${mode}" == "setup-error" ]]; then
    if [[ "${rc}" -eq 0 ]] && grep -q "setup-error" "${td}/out.log"; then echo "PASS: installer-failure-setup-error"
    else echo "FAIL: installer-failure-setup-error (rc=${rc})"; FAILURES=$((FAILURES + 1)); fi
  elif [[ "${mode}" == "config-tamper" ]]; then
    if [[ "${rc}" -ne 0 ]] && grep -q "gate-tamper" "${td}/out.log"; then echo "PASS: installer-failure-config-tamper-fails-iteration"
    else echo "FAIL: installer-failure-config-tamper-fails-iteration (rc=${rc})"; FAILURES=$((FAILURES + 1)); fi
  elif [[ "${mode}" == "linger" && "${OSTYPE:-}" == linux* && -r /proc/self/limits ]]; then
    local lpid=""
    lpid="$(cat "${td}/inst.pid" 2>/dev/null || true)"
    if [[ -n "${lpid}" ]] && ! kill -0 "${lpid}" 2>/dev/null; then
      echo "PASS: installer-failure-linger-killed"
    else
      kill -KILL "${lpid}" 2>/dev/null || true
      echo "FAIL: installer-failure-linger-killed (pid=${lpid})"
      FAILURES=$((FAILURES + 1))
    fi
  fi
}
run_test_installer_cases setup-error
run_test_installer_cases config-tamper
if [[ "${OSTYPE:-}" == linux* && -r /proc/self/limits ]]; then
  run_test_installer_cases linger
fi

# 6f. Auto-fix safety cases (8 cases)
run_autofix_safety_tests() {
  # 1) autofix-amend-leaves-out-hook-staged-file & autofix-commit-outside-agent-files-refused
  local td="${TMPDIR}/af-staged" repo="${TMPDIR}/af-staged/repo" bin="${TMPDIR}/af-staged/bin"
  make_repo_fixture "${repo}" "true" "true" "false"
  mkdir -p "${bin}"
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin}/.once" ]; then
  touch "${bin}/.once"
  echo "formatted" >> src.py
  echo "unlisted" > extra.txt
  git add extra.txt
  exit 1
fi
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin}/gitleaks"
  chmod +x "${bin}/pre-commit" "${bin}/gitleaks"
  local base
  base="$(git -C "${repo}" rev-parse refs/remotes/origin/main)"
  local out
  out="$(cd "${repo}" && PATH="${bin}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s\n" "${PRECOMMIT_GATE_RESULT}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass" ]] && ! git -C "${repo}" ls-tree --name-only HEAD | grep -qxF extra.txt; then
    echo "PASS: autofix-amend-leaves-out-hook-staged-file"
    echo "PASS: autofix-commit-outside-agent-files-refused"
    echo "PASS: autofix-commit-unlisted-refused"
  else
    echo "FAIL: autofix-amend-leaves-out-hook-staged-file (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 2) autofix-amend-literal-file-names (filename containing glob metacharacters like [a].py)
  local repo2="${TMPDIR}/af-lit/repo" bin2="${TMPDIR}/af-lit/bin"
  make_repo_fixture "${repo2}" "true" "false" "false"
  ( cd "${repo2}"; printf 'y = 2\n' > 'a.py'; git add -- 'a.py'; git commit -q -m base-a; git update-ref refs/remotes/origin/main HEAD; printf 'x = 1\n' > '[a].py'; git add -- '[a].py'; git commit -q -m lit )
  mkdir -p "${bin2}"
  cat > "${bin2}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin2}/.once" ]; then
  touch "${bin2}/.once"
  echo "fix" >> '[a].py'
  echo "untouched-glob" >> 'a.py'
  exit 1
fi
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin2}/gitleaks"
  chmod +x "${bin2}/pre-commit" "${bin2}/gitleaks"
  base="$(git -C "${repo2}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo2}" && PATH="${bin2}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=("[a].py")
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s\n" "${PRECOMMIT_GATE_RESULT}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass" ]] && git -C "${repo2}" show HEAD:'[a].py' | grep -q fix && ! git -C "${repo2}" show HEAD:'a.py' | grep -q untouched-glob; then
    echo "PASS: autofix-amend-literal-file-names"
  else
    echo "FAIL: autofix-amend-literal-file-names (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 3) autofix-commit-hidden-submodule-refused (hook replaces file with nested git repo -> mode 160000 refused)
  local repo3="${TMPDIR}/af-sub/repo" bin3="${TMPDIR}/af-sub/bin"
  make_repo_fixture "${repo3}" "true" "true" "false"
  mkdir -p "${bin3}"
  cat > "${bin3}/pre-commit" <<'EOF'
#!/bin/sh
rm -f src.py
mkdir -p src.py
git -C src.py init -q -b main
git -C src.py config user.name t && git -C src.py config user.email t@e
echo hi > src.py/f
git -C src.py add f && git -C src.py commit -q -m sub
exit 1
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin3}/gitleaks"
  chmod +x "${bin3}/pre-commit" "${bin3}/gitleaks"
  base="$(git -C "${repo3}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo3}" && PATH="${bin3}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=gate-tamper" ]]; then
    echo "PASS: autofix-commit-hidden-submodule-refused"
  else
    echo "FAIL: autofix-commit-hidden-submodule-refused (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 4) autofix-commit-ignores-repo-signing (commit.gpgSign=true + gpg.program in .git/config stripped by clean_room_repo)
  local td4="${TMPDIR}/af-sign" repo4="${TMPDIR}/af-sign/repo" bin4="${TMPDIR}/af-sign/bin"
  make_repo_fixture "${repo4}" "true" "true" "false"
  git -C "${repo4}" config commit.gpgSign true
  git -C "${repo4}" config gpg.program "sh -c 'echo GPG_RAN > ${td4}/gpg.log; exit 1'"
  make_autofix_stubs "${bin4}" 0
  base="$(git -C "${repo4}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo4}" && PATH="${bin4}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    _CLEAN_ROOM_TMPBASE="'"${td4}"'"
    _CR_ID_AUTHOR_NAME=B _CR_ID_AUTHOR_EMAIL=b@e _CR_ID_COMMITTER_NAME=B _CR_ID_COMMITTER_EMAIL=b@e
    clean_room_git_pins_export; _cr_refresh_home; trap "_cr_on_exit" EXIT
    clean_room_repo "'"${repo4}"'"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s\n" "${PRECOMMIT_GATE_RESULT}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass" && ! -e "${td4}/gpg.log" ]]; then
    echo "PASS: autofix-commit-ignores-repo-signing"
  else
    echo "FAIL: autofix-commit-ignores-repo-signing (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 5) autofix-commit-off-verified-head-refused (hook moves HEAD -> gate_tampered refuses amend)
  local td5="${TMPDIR}/af-head" repo5="${TMPDIR}/af-head/repo" bin5="${TMPDIR}/af-head/bin"
  make_repo_fixture "${repo5}" "true" "true" "false"
  mkdir -p "${bin5}"
  cat > "${bin5}/pre-commit" <<'EOF'
#!/bin/sh
echo "formatted" >> src.py
git checkout --detach HEAD >/dev/null 2>&1
exit 1
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin5}/gitleaks"
  chmod +x "${bin5}/pre-commit" "${bin5}/gitleaks"
  base="$(git -C "${repo5}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo5}" && PATH="${bin5}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    _CLEAN_ROOM_TMPBASE="'"${td5}"'"
    _CR_ID_AUTHOR_NAME=B _CR_ID_AUTHOR_EMAIL=b@e _CR_ID_COMMITTER_NAME=B _CR_ID_COMMITTER_EMAIL=b@e
    clean_room_git_pins_export; _cr_refresh_home; trap "_cr_on_exit" EXIT
    clean_room_repo "'"${repo5}"'"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=gate-tamper" ]]; then
    echo "PASS: autofix-commit-off-verified-head-refused"
  else
    echo "FAIL: autofix-commit-off-verified-head-refused (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 6) autofix-index-reset-failure-refused (failing git read-tree stops run as gate-tamper)
  local repo6="${TMPDIR}/af-rt/repo" bin6="${TMPDIR}/af-rt/bin"
  make_repo_fixture "${repo6}" "true" "true" "false"
  make_autofix_stubs "${bin6}" 0
  base="$(git -C "${repo6}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo6}" && PATH="${bin6}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    git() { if [ "${1:-}" = "read-tree" ]; then return 1; fi; command git "$@"; }
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=gate-tamper" ]]; then
    echo "PASS: autofix-index-reset-failure-refused"
  else
    echo "FAIL: autofix-index-reset-failure-refused (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 7) autofix-symlink-replacement-refused (hook replaces listed file with symlink -> gate-tamper)
  local repo7="${TMPDIR}/af-sym/repo" bin7="${TMPDIR}/af-sym/bin"
  make_repo_fixture "${repo7}" "true" "true" "false"
  mkdir -p "${bin7}"
  printf '#!/bin/sh\nrm -f src.py\nln -s /etc/hosts src.py\nexit 1\n' > "${bin7}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin7}/gitleaks"
  chmod +x "${bin7}/pre-commit" "${bin7}/gitleaks"
  base="$(git -C "${repo7}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo7}" && PATH="${bin7}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=gate-tamper" ]]; then
    echo "PASS: autofix-symlink-replacement-refused"
  else
    echo "FAIL: autofix-symlink-replacement-refused (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 8) autofix-staged-by-hook-still-committed (hook modifies AND stages file -> commit still has change)
  local repo8="${TMPDIR}/af-stgh/repo" bin8="${TMPDIR}/af-stgh/bin"
  make_repo_fixture "${repo8}" "true" "true" "false"
  mkdir -p "${bin8}"
  cat > "${bin8}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin8}/.once" ]; then
  touch "${bin8}/.once"
  echo "hook-staged-change" >> src.py
  git add src.py
  exit 1
fi
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin8}/gitleaks"
  chmod +x "${bin8}/pre-commit" "${bin8}/gitleaks"
  base="$(git -C "${repo8}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo8}" && PATH="${bin8}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s\n" "${PRECOMMIT_GATE_RESULT}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass" ]] && git -C "${repo8}" show HEAD:src.py | grep -qxF "hook-staged-change"; then
    echo "PASS: autofix-staged-by-hook-still-committed"
  else
    echo "FAIL: autofix-staged-by-hook-still-committed (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 9) autofix-diff-index-failure-refused (stub git diff-index failure -> gate-tamper)
  local repo9="${TMPDIR}/af-di/repo" bin9="${TMPDIR}/af-di/bin"
  make_repo_fixture "${repo9}" "true" "true" "false"
  make_autofix_stubs "${bin9}" 0
  base="$(git -C "${repo9}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo9}" && PATH="${bin9}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    git() { if [ "${1:-}" = "diff-index" ]; then return 1; fi; command git "$@"; }
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=gate-tamper" ]]; then
    echo "PASS: autofix-diff-index-failure-refused"
  else
    echo "FAIL: autofix-diff-index-failure-refused (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 10) autofix-path-named-at-sign (hook-fixed file literally named '@' commits normally)
  local repo10="${TMPDIR}/af-at/repo" bin10="${TMPDIR}/af-at/bin"
  make_repo_fixture "${repo10}" "true" "false" "false"
  ( cd "${repo10}"; printf 'v1\n' > '@'; git add -- '@'; git commit -q -m at )
  mkdir -p "${bin10}"
  cat > "${bin10}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin10}/.once" ]; then
  touch "${bin10}/.once"
  echo "v2" >> '@'
  exit 1
fi
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin10}/gitleaks"
  chmod +x "${bin10}/pre-commit" "${bin10}/gitleaks"
  base="$(git -C "${repo10}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo10}" && PATH="${bin10}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=("@")
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s\n" "${PRECOMMIT_GATE_RESULT}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass" ]] && git -C "${repo10}" show HEAD:'@' | grep -qxF v2; then
    echo "PASS: autofix-path-named-at-sign"
  else
    echo "FAIL: autofix-path-named-at-sign (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 11) autofix-moved-submodule-checkout-not-staged (hook moves submodule checkout -> no tamper, not staged)
  local repo11="${TMPDIR}/af-submv/repo" bin11="${TMPDIR}/af-submv/bin"
  make_repo_fixture "${repo11}" "true" "false" "false"
  mkdir -p "${repo11}/sub"
  git -C "${repo11}/sub" init -q -b main
  git -C "${repo11}/sub" config user.name t && git -C "${repo11}/sub" config user.email t@e
  printf 's1\n' > "${repo11}/sub/f" && git -C "${repo11}/sub" add f && git -C "${repo11}/sub" commit -q -m s1
  local sub_s1 sub_s2
  sub_s1="$(git -C "${repo11}/sub" rev-parse HEAD)"
  git -C "${repo11}" update-index --add --cacheinfo 160000 "${sub_s1}" sub
  git -C "${repo11}" commit -q -m "add sub"
  git -C "${repo11}" update-ref refs/remotes/origin/main HEAD
  printf 's2\n' > "${repo11}/sub/f" && git -C "${repo11}/sub" add f && git -C "${repo11}/sub" commit -q -m s2
  sub_s2="$(git -C "${repo11}/sub" rev-parse HEAD)"
  git -C "${repo11}" update-index --add --cacheinfo 160000 "${sub_s2}" sub
  printf 'x = 1\n' > "${repo11}/src.py" && git -C "${repo11}" add src.py
  git -C "${repo11}" commit -q -m "bump sub and src"
  mkdir -p "${bin11}"
  cat > "${bin11}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin11}/.once" ]; then
  touch "${bin11}/.once"
  git -C sub checkout -q "${sub_s1}"
  echo "fmt" >> src.py
  exit 1
fi
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin11}/gitleaks"
  chmod +x "${bin11}/pre-commit" "${bin11}/gitleaks"
  base="$(git -C "${repo11}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo11}" && PATH="${bin11}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py sub)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s sub=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "$(git rev-parse HEAD:sub)"
  ' 2>&1)"
  if [[ "${out}" == "result=pass cat= sub=${sub_s2}" ]]; then
    echo "PASS: autofix-moved-submodule-checkout-not-staged"
  else
    echo "FAIL: autofix-moved-submodule-checkout-not-staged (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 12) autofix-deleted-changed-file-succeeds: hook deletes one of two changed regular files -> retry passes, file removed from HEAD, other unchanged
  local repo12="${TMPDIR}/af-delone/repo" bin12="${TMPDIR}/af-delone/bin"
  make_repo_fixture "${repo12}" "true" "false" "false"
  (
    cd "${repo12}"
    printf 'keep-v1\n' > keep.py
    printf 'drop-v1\n' > drop.py
    git add keep.py drop.py
    git commit -q -m "base two files"
    git update-ref refs/remotes/origin/main HEAD
    printf 'keep-v2\n' > keep.py
    printf 'drop-v2\n' > drop.py
    git add keep.py drop.py
    git commit -q -m "modify both files"
  )
  mkdir -p "${bin12}"
  cat > "${bin12}/pre-commit" <<EOF
#!/bin/sh
if [ ! -f "${bin12}/.once" ]; then
  touch "${bin12}/.once"
  rm -f drop.py
  exit 1
fi
printf '%s\n' "\$@" > "${bin12}/retry-args.log"
exit 0
EOF
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin12}/gitleaks"
  chmod +x "${bin12}/pre-commit" "${bin12}/gitleaks"
  base="$(git -C "${repo12}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo12}" && PATH="${bin12}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(keep.py drop.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    has_drop="yes"
    git cat-file -e HEAD:drop.py 2>/dev/null || has_drop="no"
    printf "result=%s cat=%s keep=%s has_drop=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "$(git show HEAD:keep.py)" "${has_drop}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass cat= keep=keep-v2 has_drop=no" ]] \
     && grep -qxF "keep.py" "${bin12}/retry-args.log"; then
    echo "PASS: autofix-deleted-changed-file-succeeds"
  else
    echo "FAIL: autofix-deleted-changed-file-succeeds (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 13) autofix-deleted-unchanged-file-not-staged: hook deletes a file not in changed files -> deletion is not staged and HEAD keeps it
  local repo13="${TMPDIR}/af-delother/repo" bin13="${TMPDIR}/af-delother/bin"
  make_repo_fixture "${repo13}" "true" "false" "false"
  (
    cd "${repo13}"
    printf 'untouched\n' > other.txt
    git add other.txt
    git commit -q -m "base other"
    git update-ref refs/remotes/origin/main HEAD
    printf 'x = 1\n' > src.py
    git add src.py
    git commit -q -m "add src"
  )
  mkdir -p "${bin13}"
  printf '#!/bin/sh\nrm -f other.txt\nexit 1\n' > "${bin13}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin13}/gitleaks"
  chmod +x "${bin13}/pre-commit" "${bin13}/gitleaks"
  base="$(git -C "${repo13}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo13}" && PATH="${bin13}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s other=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "$(git show HEAD:other.txt)"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=pre-commit-blocked other=untouched" ]]; then
    echo "PASS: autofix-deleted-unchanged-file-not-staged"
  else
    echo "FAIL: autofix-deleted-unchanged-file-not-staged (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 14) autofix-deleted-only-changed-file-empty-blocked: hook deletes the only newly added file -> pre-commit-blocked with removed-all-changes message, not gate-tamper
  local repo14="${TMPDIR}/af-delonly/repo" bin14="${TMPDIR}/af-delonly/bin"
  make_repo_fixture "${repo14}" "true" "false" "false"
  (
    cd "${repo14}"
    printf 'new = 1\n' > newfile.py
    git add newfile.py
    git commit -q -m "add only file"
  )
  mkdir -p "${bin14}"
  printf '#!/bin/sh\nrm -f newfile.py\nexit 1\n' > "${bin14}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin14}/gitleaks"
  chmod +x "${bin14}/pre-commit" "${bin14}/gitleaks"
  base="$(git -C "${repo14}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo14}" && PATH="${bin14}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(newfile.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s detail=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=pre-commit-blocked detail=Pre-commit hooks removed all changes; commit is now empty." ]]; then
    echo "PASS: autofix-deleted-only-changed-file-empty-blocked"
  else
    echo "FAIL: autofix-deleted-only-changed-file-empty-blocked (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 15) autofix-reverted-only-change-empty-blocked: hook reverts the only changed file back to target branch content -> pre-commit-blocked with removed-all-changes message
  local repo15="${TMPDIR}/af-revonly/repo" bin15="${TMPDIR}/af-revonly/bin"
  make_repo_fixture "${repo15}" "true" "false" "false"
  (
    cd "${repo15}"
    printf 'orig\n' > app.py
    git add app.py
    git commit -q -m "base app"
    git update-ref refs/remotes/origin/main HEAD
    printf 'changed\n' > app.py
    git add app.py
    git commit -q -m "edit app"
  )
  mkdir -p "${bin15}"
  printf '#!/bin/sh\nprintf "orig\\n" > app.py\nexit 1\n' > "${bin15}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin15}/gitleaks"
  chmod +x "${bin15}/pre-commit" "${bin15}/gitleaks"
  base="$(git -C "${repo15}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo15}" && PATH="${bin15}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(app.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s detail=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=pre-commit-blocked detail=Pre-commit hooks removed all changes; commit is now empty." ]]; then
    echo "PASS: autofix-reverted-only-change-empty-blocked"
  else
    echo "FAIL: autofix-reverted-only-change-empty-blocked (${out})"
    FAILURES=$((FAILURES + 1))
  fi

  # 16) autofix-deleted-existing-file-retry-runs-and-blocks: agent edits one existing file; hook deletes it and always fails -> retry still runs and returns pre-commit-blocked
  local repo16="${TMPDIR}/af-delexist-fail/repo" bin16="${TMPDIR}/af-delexist-fail/bin"
  make_repo_fixture "${repo16}" "true" "true" "false"
  mkdir -p "${bin16}"
  printf '#!/bin/sh\nrm -f src.py\necho RUN >> "%s/runs.log"\nexit 1\n' "${bin16}" > "${bin16}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin16}/gitleaks"
  chmod +x "${bin16}/pre-commit" "${bin16}/gitleaks"
  base="$(git -C "${repo16}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo16}" && PATH="${bin16}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    printf "result=%s cat=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}"
  ' 2>&1)"
  if [[ "${out}" == "result=fail cat=pre-commit-blocked" ]] \
     && [[ "$(wc -l < "${bin16}/runs.log" | tr -d ' ')" == "2" ]]; then
    echo "PASS: autofix-deleted-existing-file-retry-runs-and-blocks"
  else
    echo "FAIL: autofix-deleted-existing-file-retry-runs-and-blocks (${out} runs=$(wc -l < "${bin16}/runs.log" 2>/dev/null || echo 0))"
    FAILURES=$((FAILURES + 1))
  fi

  # 17) autofix-deleted-existing-file-retry-passes: agent edits one existing file; hook deletes it and exits 1 only while file exists -> retry runs and passes, commit deletes file
  local repo17="${TMPDIR}/af-delexist-pass/repo" bin17="${TMPDIR}/af-delexist-pass/bin"
  make_repo_fixture "${repo17}" "true" "true" "false"
  mkdir -p "${bin17}"
  printf '#!/bin/sh\necho RUN >> "%s/runs.log"\nif [ -e src.py ]; then rm -f src.py; exit 1; fi\nexit 0\n' "${bin17}" > "${bin17}/pre-commit"
  printf '#!/bin/sh\nbash "${GITLEAKS_STUB_COUNT}" "$@" </dev/null >&2\nif [ "$1" = version ]; then echo 8.30.1; exit 0; fi\nexit 0\n' > "${bin17}/gitleaks"
  chmod +x "${bin17}/pre-commit" "${bin17}/gitleaks"
  base="$(git -C "${repo17}" rev-parse refs/remotes/origin/main)"
  out="$(cd "${repo17}" && PATH="${bin17}:${PATH}" bash -c '
    set -euo pipefail
    source "'"${LIB_DIR}"'/gate-run.lib.sh"
    source "'"${LIB_DIR}"'/clean-room.lib.sh"
    _cr_build_trusted_path "${PATH}" "${HOME:-}"
    source "'"${LIB_DIR}"'/post-failure-report.lib.sh"
    source "'"${LIB_DIR}"'/precommit-gate.lib.sh"
    files=(src.py)
    precommit_run_gate files "'"${base}"'..HEAD" main "'"${base}"'" >/dev/null 2>&1
    has_src="yes"
    git cat-file -e HEAD:src.py 2>/dev/null || has_src="no"
    printf "result=%s cat=%s has_src=%s\n" "${PRECOMMIT_GATE_RESULT}" "${PRECOMMIT_GATE_CATEGORY}" "${has_src}"
  ' 2>&1)"
  if [[ "${out}" == "result=pass cat= has_src=no" ]] \
     && [[ "$(wc -l < "${bin17}/runs.log" | tr -d ' ')" == "2" ]]; then
    echo "PASS: autofix-deleted-existing-file-retry-passes"
  else
    echo "FAIL: autofix-deleted-existing-file-retry-passes (${out} runs=$(wc -l < "${bin17}/runs.log" 2>/dev/null || echo 0))"
    FAILURES=$((FAILURES + 1))
  fi
}
run_autofix_safety_tests

# submodule-only-change-is-listed in validator
run_test_submodule_only_listed() {
  local td="${TMPDIR}/sub-only" repo="${TMPDIR}/sub-only/repo" bin="${TMPDIR}/sub-only/bin" fhome="${TMPDIR}/sub-only/home"
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "false" "false"
  mkdir -p "${repo}/sub"
  git -C "${repo}/sub" init -q -b main
  git -C "${repo}/sub" config user.name t && git -C "${repo}/sub" config user.email t@e
  printf '1\n' > "${repo}/sub/f" && git -C "${repo}/sub" add f && git -C "${repo}/sub" commit -q -m s1
  git -C "${repo}" update-index --add --cacheinfo 160000 "$(git -C "${repo}/sub" rev-parse HEAD)" sub
  git -C "${repo}" commit -q -m "base sub"
  git -C "${repo}" update-ref refs/remotes/origin/main HEAD
  printf '2\n' > "${repo}/sub/f" && git -C "${repo}/sub" add f && git -C "${repo}/sub" commit -q -m s2
  git -C "${repo}" update-index --add --cacheinfo 160000 "$(git -C "${repo}/sub" rev-parse HEAD)" sub
  git -C "${repo}" commit -q -m "bump sub only"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/pc-args.log"\nexit 0\n' "${td}" > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  local rc=0
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]] && grep -qxF "sub" "${td}/pc-args.log" 2>/dev/null; then
    echo "PASS: submodule-only-change-is-listed"
  else
    echo "FAIL: submodule-only-change-is-listed (rc=${rc})"
    cat "${td}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_submodule_only_listed

# Restored property: gate-tamper-schema-rewritten
run_test_schema_rewritten() {
  local td="${TMPDIR}/sch-rw" repo="${TMPDIR}/sch-rw/repo" bin="${TMPDIR}/sch-rw/bin" fhome="${TMPDIR}/sch-rw/home"
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  cp "${SCHEMA}" "${td}/schema.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  printf '#!/bin/sh\necho "{}" > "%s/schema.json"\nexit 0\n' "${td}" > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  local rc=0
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${td}/schema.json" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 ]] && grep -q "gate-tamper" "${td}/out.log"; then
    echo "PASS: gate-tamper-schema-rewritten"
  else
    echo "FAIL: gate-tamper-schema-rewritten (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_schema_rewritten

# gate-tamper-thread-manifest (hook rewrites RUNNER_TEMP finding-thread manifest -> gate-tamper)
run_test_thread_manifest_tamper() {
  local td="${TMPDIR}/tm-tamper" repo="${TMPDIR}/tm-tamper/repo" bin="${TMPDIR}/tm-tamper/bin"
  local fhome="${TMPDIR}/tm-tamper/home" rt="${TMPDIR}/tm-tamper/rt"
  mkdir -p "${td}/output" "${bin}" "${fhome}" "${rt}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  echo '{"complete":true,"threads":[]}' > "${rt}/fullsend-fix-finding-threads.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  printf '#!/bin/sh\necho "{\"complete\":false,\"threads\":[]}" > "%s/fullsend-fix-finding-threads.json"\nexit 0\n' "${rt}" > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  local rc=0
  HOME="${fhome}" RUNNER_TEMP="${rt}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 ]] && grep -q "gate-tamper" "${td}/out.log"; then
    echo "PASS: gate-tamper-thread-manifest"
  else
    echo "FAIL: gate-tamper-thread-manifest (rc=${rc})"
    head -10 "${td}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_thread_manifest_tamper

# 6g. Linux linger & exit-trap-reaps-on-abort
if [[ "${OSTYPE:-}" == linux* && -r /proc/self/limits ]]; then
  td="${TMPDIR}/v-linger"; repo="${td}/repo"; bin="${td}/bin"; fhome="${td}/home"
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
setsid sleep 300 </dev/null >/dev/null 2>&1 &
echo \$! > "${td}/l.pid"
exit 0
EOF
  chmod +x "${bin}/pre-commit"
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" >/dev/null 2>&1 || true
  lpid="$(cat "${td}/l.pid" 2>/dev/null || true)"
  if [[ -n "${lpid}" ]] && ! kill -0 "${lpid}" 2>/dev/null; then echo "PASS: gate-linger-killed"
  else kill -KILL "${lpid}" 2>/dev/null || true; echo "FAIL: gate-linger-killed"; FAILURES=$((FAILURES + 1)); fi

  # exit-trap-reaps-on-abort: validator killed with TERM while hook has lingering child -> EXIT trap reaps it
  td="${TMPDIR}/v-abort"; repo="${td}/repo"; bin="${td}/bin"; fhome="${td}/home"
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  cat > "${bin}/pre-commit" <<EOF
#!/bin/sh
setsid sleep 300 </dev/null >/dev/null 2>&1 &
echo \$! > "${td}/a.pid"
sleep 60
EOF
  chmod +x "${bin}/pre-commit"
  (
    cd "${td}"
    HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
      TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
      exec bash "${VALIDATOR}"
  ) >/dev/null 2>&1 &
  vpid=$!
  for _ in $(seq 1 60); do [[ -s "${td}/a.pid" ]] && break; sleep 0.1; done
  kill -TERM "${vpid}" 2>/dev/null || true
  wait "${vpid}" 2>/dev/null || true
  apid="$(cat "${td}/a.pid" 2>/dev/null || true)"
  if [[ -n "${apid}" ]] && ! kill -0 "${apid}" 2>/dev/null; then echo "PASS: exit-trap-reaps-on-abort"
  else kill -KILL "${apid}" 2>/dev/null || true; echo "FAIL: exit-trap-reaps-on-abort (apid=${apid})"; FAILURES=$((FAILURES + 1)); fi
fi

# Missing setpriv on non-root Linux warns and soft-passes (exit 0) in validator
run_test_missing_setpriv() {
  if [[ "${OSTYPE:-}" != linux* || "${EUID}" -eq 0 ]]; then
    echo "SKIP: validator-missing-setpriv-warns-and-passes (requires non-root Linux)"
    return 0
  fi
  local td="${TMPDIR}/no-setpriv" repo="${TMPDIR}/no-setpriv/repo" bin="${TMPDIR}/no-setpriv/bin"
  local fhome="${TMPDIR}/no-setpriv/home" rc=0 _t _tp
  mkdir -p "${td}/output" "${bin}" "${fhome}"
  echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  for _t in bash sh dirname basename git jq curl python3 base64 mktemp sed awk tr cat grep head tail wc cut cp mv rm mkdir rmdir chmod ln readlink stat find uname tar shasum sha256sum env; do
    _tp="$(command -v "${_t}" 2>/dev/null || true)"
    [ -n "${_tp}" ] && ln -sf "${_tp}" "${bin}/${_t}"
  done
  printf '#!/bin/sh\necho RAN > "%s/hook.log"\nexit 0\n' "${td}" > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  HOME="${fhome}" PATH="${bin}" FULLSEND_OUTPUT_SCHEMA="${SCHEMA}" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 && ! -e "${td}/hook.log" ]] \
     && grep -qF "::warning::" "${td}/out.log" \
     && grep -qF "setup-error" "${td}/out.log" \
     && grep -qF "setpriv" "${td}/out.log"; then
    echo "PASS: validator-missing-setpriv-warns-and-passes"
  else
    echo "FAIL: validator-missing-setpriv-warns-and-passes (rc=${rc})"
    cat "${td}/out.log"
    FAILURES=$((FAILURES + 1))
  fi
}
run_test_missing_setpriv

# Output schema cache-symlink tests: sibling accepted, bad symlinks refused, gate tamper caught
run_test_schema_symlink_cases() {
  local base="${TMPDIR}/sch-sym" repo="${TMPDIR}/sch-sym/repo" bin="${TMPDIR}/sch-sym/bin" fhome="${TMPDIR}/sch-sym/home"
  mkdir -p "${base}/output" "${bin}" "${fhome}" "${base}/other" "${base}/good" "${base}/bad-rel" "${base}/bad-abs" "${base}/bad-chain" "${base}/bad-dangle"
  echo '{"target_branch":"main"}' > "${base}/output/agent-result.json"
  make_repo_fixture "${repo}" "true" "true" "false"
  printf '#!/bin/sh\nexit 0\n' > "${bin}/pre-commit"
  chmod +x "${bin}/pre-commit"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/good/content"
  ln -s content "${base}/good/content.json"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/other/content"
  ln -s ../other/content "${base}/bad-rel/content.json"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/bad-abs/content"
  ln -s "${base}/bad-abs/content" "${base}/bad-abs/content.json"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/bad-chain/real"
  ln -s real "${base}/bad-chain/content"
  ln -s content "${base}/bad-chain/content.json"
  ln -s missing-content "${base}/bad-dangle/content.json"

  local rc=0
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${base}/good/content.json" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${base}' && bash '${VALIDATOR}'" > "${base}/good.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]]; then echo "PASS: schema-symlink-sibling-accepted"
  else echo "FAIL: schema-symlink-sibling-accepted (rc=${rc})"; cat "${base}/good.log"; FAILURES=$((FAILURES + 1)); fi

  # Relative schema symlink path (cache/content.json) from the directory holding cache/
  mkdir -p "${base}/cache"
  cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${base}/cache/content"
  ln -s content "${base}/cache/content.json"
  rc=0
  HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="cache/content.json" \
    TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
    bash -c "cd '${base}' && bash '${VALIDATOR}'" > "${base}/rel.log" 2>&1 || rc=$?
  if [[ "${rc}" -eq 0 ]]; then echo "PASS: schema-symlink-relative-path-accepted"
  else echo "FAIL: schema-symlink-relative-path-accepted (rc=${rc})"; cat "${base}/rel.log"; FAILURES=$((FAILURES + 1)); fi

  local kind sch_path want_msg
  for kind in bad-rel bad-abs bad-chain bad-dangle; do
    sch_path="${base}/${kind}/content.json"
    want_msg="Cannot pin output schema '${sch_path}': it is a symlink that does not point to a regular file in the same directory"
    rc=0
    HOME="${fhome}" PATH="${bin}:${PATH}" FULLSEND_OUTPUT_SCHEMA="${sch_path}" \
      TARGET_REPO_DIR="${repo}" TARGET_BRANCH="main" \
      bash -c "cd '${base}' && bash '${VALIDATOR}'" > "${base}/${kind}.log" 2>&1 || rc=$?
    if [[ "${rc}" -ne 0 ]] && grep -qF "${want_msg}" "${base}/${kind}.log"; then
      echo "PASS: schema-symlink-${kind}-refused"
    else
      echo "FAIL: schema-symlink-${kind}-refused (rc=${rc})"
      cat "${base}/${kind}.log"
      FAILURES=$((FAILURES + 1))
    fi
  done

  # Hook replaces the symlink or the real target file during the gate -> gate-tamper
  local tkind
  for tkind in replace-link replace-target; do
    local td="${TMPDIR}/sch-tamper-${tkind}"
    mkdir -p "${td}/output" "${td}/bin" "${td}/home" "${td}/cache"
    echo '{"target_branch":"main"}' > "${td}/output/agent-result.json"
    make_repo_fixture "${td}/repo" "true" "true" "false"
    cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${td}/cache/content"
    cp "${SCRIPT_DIR}/../schemas/code-result.schema.json" "${td}/cache/alt"
    ln -s content "${td}/cache/content.json"
    if [[ "${tkind}" == "replace-link" ]]; then
      printf '#!/bin/sh\nrm -f "%s/cache/content.json"\nln -s alt "%s/cache/content.json"\nexit 0\n' "${td}" "${td}" > "${td}/bin/pre-commit"
    else
      printf '#!/bin/sh\necho "{}" > "%s/cache/content"\nexit 0\n' "${td}" > "${td}/bin/pre-commit"
    fi
    chmod +x "${td}/bin/pre-commit"
    rc=0
    HOME="${td}/home" PATH="${td}/bin:${PATH}" FULLSEND_OUTPUT_SCHEMA="${td}/cache/content.json" \
      TARGET_REPO_DIR="${td}/repo" TARGET_BRANCH="main" \
      bash -c "cd '${td}' && bash '${VALIDATOR}'" > "${td}/out.log" 2>&1 || rc=$?
    if [[ "${rc}" -ne 0 ]] && grep -q "gate-tamper" "${td}/out.log"; then
      echo "PASS: schema-symlink-gate-tamper-${tkind}"
    else
      echo "FAIL: schema-symlink-gate-tamper-${tkind} (rc=${rc})"
      cat "${td}/out.log"
      FAILURES=$((FAILURES + 1))
    fi
  done
}
run_test_schema_symlink_cases

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
