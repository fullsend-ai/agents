#!/usr/bin/env bash
# post-repo-finder-test.sh — Test post-repo-finder.sh with a stub fullsend CLI.
#
# Run from the repo root:
#   bash scripts/post-repo-finder-test.sh            # source script
#   bash scripts/post-repo-finder-test.sh --bundled  # bundled script

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"
POST_SCRIPT="$(resolve_agent_script post-repo-finder "${SCRIPT_DIR}")"
FAILURES=0

TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

MOCK_BIN="${TEST_TMPDIR}/bin"
FS_LOG="${TEST_TMPDIR}/fullsend.log"
mkdir -p "${MOCK_BIN}"
cat > "${MOCK_BIN}/fullsend" <<MOCKEOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${FS_LOG}"
exit "\${STUB_FULLSEND_RC:-0}"
MOCKEOF
chmod +x "${MOCK_BIN}/fullsend"

# A run directory with a validated iteration-1 and an unvalidated, later
# iteration-2. The post-script runs from the run directory, as under
# `fullsend run`.
RUN_DIR="${TEST_TMPDIR}/run"
VALIDATED_DIR="${RUN_DIR}/iteration-1/output"
mkdir -p "${VALIDATED_DIR}" "${RUN_DIR}/iteration-2/output"
printf '%s\n' '{"targets":["github.com/acme/app"],"reason":"r"}' > "${VALIDATED_DIR}/agent-result.json"
printf '%s\n' '{"targets":["github.com/acme/other"],"reason":"r"}' > "${RUN_DIR}/iteration-2/output/agent-result.json"
EMPTY_DIR="${RUN_DIR}/iteration-3/output"
mkdir -p "${EMPTY_DIR}"

# run_post EXPECTED_RC [VAR=VALUE...] — run the script from RUN_DIR with a
# clean environment plus the given variables; store the output in OUT.
run_post() {
  local want_rc="$1" rc=0
  shift
  rm -f "${FS_LOG}"
  OUT="$(cd "${RUN_DIR}" && env -i HOME="${TEST_TMPDIR}" PATH="${MOCK_BIN}:/usr/bin:/bin" "$@" \
    bash "${POST_SCRIPT}" 2>&1)" || rc=$?
  if [[ "${rc}" -ne "${want_rc}" ]]; then
    echo "  exit ${rc}, want ${want_rc}; output: ${OUT}"
    return 1
  fi
}

check() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: ${name}"
  else
    echo "FAIL: ${name}"
    FAILURES=$((FAILURES + 1))
  fi
}

no_fullsend_call() { [[ ! -s "${FS_LOG}" ]]; }

BASE_ENV=(FULLSEND_WORK_ITEM_SOURCE=jira FULLSEND_WORK_ITEM_KEY=PROJ-7 FULLSEND_REPO_FINDER_WORKSPACE="${TEST_TMPDIR}/workspace")

test_applies_validated_result() {
  run_post 0 "${BASE_ENV[@]}" FULLSEND_VALIDATED_ITERATION_DIR="${VALIDATED_DIR}" || return 1
  local want="repo-finder apply --issue PROJ-7 --workspace ${TEST_TMPDIR}/workspace --result ${VALIDATED_DIR}/agent-result.json"
  [[ "$(cat "${FS_LOG}")" == "${want}" ]] || { echo "  got: $(cat "${FS_LOG}")"; return 1; }
}
check "applies the validated iteration's result, not the latest one" test_applies_validated_result

test_failure_passes_through() {
  run_post 1 "${BASE_ENV[@]}" FULLSEND_VALIDATED_ITERATION_DIR="${VALIDATED_DIR}" STUB_FULLSEND_RC=1
}
check "fails when fullsend repo-finder apply fails" test_failure_passes_through

test_refuses_without_validated_dir() {
  run_post 1 "${BASE_ENV[@]}" || return 1
  no_fullsend_call && [[ "${OUT}" == *"FULLSEND_VALIDATED_ITERATION_DIR is not set"* ]]
}
check "refuses to scan iteration-*/output without a validated iteration" test_refuses_without_validated_dir

test_refuses_missing_result() {
  run_post 1 "${BASE_ENV[@]}" FULLSEND_VALIDATED_ITERATION_DIR="${EMPTY_DIR}" || return 1
  no_fullsend_call && [[ "${OUT}" == *"agent-result.json not found"* ]]
}
check "refuses a validated iteration without agent-result.json" test_refuses_missing_result

test_refuses_forge_source() {
  run_post 1 FULLSEND_WORK_ITEM_SOURCE=gitlab FULLSEND_WORK_ITEM_KEY=PROJ-7 FULLSEND_REPO_FINDER_WORKSPACE="${TEST_TMPDIR}/workspace" \
    FULLSEND_VALIDATED_ITERATION_DIR="${VALIDATED_DIR}" || return 1
  no_fullsend_call && [[ "${OUT}" == *"only on Jira issues"* ]]
}
check "refuses a run that is not Jira-sourced" test_refuses_forge_source

test_refuses_missing_key() {
  run_post 1 FULLSEND_WORK_ITEM_SOURCE=jira FULLSEND_REPO_FINDER_WORKSPACE="${TEST_TMPDIR}/workspace" \
    FULLSEND_VALIDATED_ITERATION_DIR="${VALIDATED_DIR}" || return 1
  no_fullsend_call && [[ "${OUT}" == *"FULLSEND_WORK_ITEM_KEY must be set"* ]]
}
check "refuses a missing FULLSEND_WORK_ITEM_KEY" test_refuses_missing_key

test_refuses_missing_workspace() {
  run_post 1 FULLSEND_WORK_ITEM_SOURCE=jira FULLSEND_WORK_ITEM_KEY=PROJ-7 \
    FULLSEND_VALIDATED_ITERATION_DIR="${VALIDATED_DIR}" || return 1
  no_fullsend_call && [[ "${OUT}" == *"FULLSEND_REPO_FINDER_WORKSPACE must be set"* ]]
}
check "refuses a run without the workspace fullsend run made" test_refuses_missing_workspace

echo ""
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All post-repo-finder tests passed"
