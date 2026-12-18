#!/usr/bin/env bash
# post-prioritize-test.sh — Test post-prioritize.sh with fixture JSON and mock gh/fullsend.
#
# Run from the repo root: bash scripts/post-prioritize-test.sh

set -euo pipefail

# GitHub Actions sets GITHUB_ACTIONS=true in every step, and the Jira
# client-credentials cases assert that a minted token is masked with the
# GHA-only ::add-mask:: command. Set it explicitly so those assertions do not
# depend on the caller's environment.
export GITHUB_ACTIONS="${GITHUB_ACTIONS:-true}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"
POST_SCRIPT="$(resolve_agent_script post-prioritize "${SCRIPT_DIR}")"
FAILURES=0

TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

GH_LOG="${TEST_TMPDIR}/gh-calls.log"
GH_FAIL_COUNT="${TEST_TMPDIR}/gh-fail-count"
FS_ENV_LOG="${TEST_TMPDIR}/fullsend-env.log"
MOCK_BIN="${TEST_TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"

MOCK_PROJECT_ID="PVT_test_project"
MOCK_ITEM_ID="PVTI_test_item"
MOCK_ISSUE_NODE_ID="I_test_issue_node"

cat > "${MOCK_BIN}/gh" <<MOCKEOF
#!/usr/bin/env bash
GH_LOG_FILE="${GH_LOG}"
GH_FAIL_COUNT_FILE="${GH_FAIL_COUNT}"

echo "gh \$*" >> "\${GH_LOG_FILE}"

if [[ "\$1" == "api" && "\$2" == "rate_limit" ]]; then
  now=\$(date +%s)
  reset=\$(( now + 3600 ))
  printf '{"resources":{"core":{"limit":5000,"remaining":4999,"reset":%s},"graphql":{"limit":5000,"remaining":4999,"reset":%s}}}\n' "\${reset}" "\${reset}"
  exit 0
fi

fail_count=0
if [[ -f "\${GH_FAIL_COUNT_FILE}" ]]; then
  fail_count=\$(cat "\${GH_FAIL_COUNT_FILE}")
fi
fail_count=\$(( fail_count + 1 ))
echo "\${fail_count}" > "\${GH_FAIL_COUNT_FILE}"

if [[ "\${GH_CSMA_FAIL_MODE:-}" == "auth" ]] && [[ "\$1" != "api" || "\$2" != "rate_limit" ]]; then
  echo "ERROR: Resource not accessible by integration" >&2
  exit 1
fi

# Simulate gh exiting 0 but printing a rate limit error to stdout.
# This is how "gh project view" behaves on GraphQL rate limits.
if [[ "\${GH_CSMA_FAIL_MODE:-}" == "exit0-ratelimit" ]] && [[ "\$1" != "api" || "\$2" != "rate_limit" ]]; then
  if (( fail_count <= GH_CSMA_FAIL_UNTIL )); then
    echo "GraphQL: API rate limit exceeded for installation ID 131739396." >&2
    exit 0
  fi
fi

if [[ -n "\${GH_CSMA_FAIL_UNTIL:-}" ]] && (( fail_count <= GH_CSMA_FAIL_UNTIL )); then
  echo "You have exceeded a secondary rate limit. Please retry again later." >&2
  exit 1
fi

case "\$*" in
  *"project view"*)
    printf '{"id":"%s"}\n' "${MOCK_PROJECT_ID}"
    exit 0
    ;;
  *"repos/"*"/issues/"*)
    if [[ "\$*" == *"--jq"* ]]; then
      printf '%s\n' "${MOCK_ISSUE_NODE_ID}"
    else
      printf '{"node_id":"%s"}\n' "${MOCK_ISSUE_NODE_ID}"
    fi
    exit 0
    ;;
  *"project field-list"*)
    cat <<'FIELDS'
{"fields":[
  {"id":"PVTF_reach","name":"RICE Reach"},
  {"id":"PVTF_impact","name":"RICE Impact"},
  {"id":"PVTF_confidence","name":"RICE Confidence"},
  {"id":"PVTF_effort","name":"RICE Effort"},
  {"id":"PVTF_score","name":"RICE Score"}
]}
FIELDS
    exit 0
    ;;
esac

if [[ "\$1" == "api" && "\$2" == "graphql" ]]; then
  if [[ "\$*" == *"--input"* ]]; then
    input=\$(cat)
    if echo "\${input}" | grep -q 'updateProjectV2ItemFieldValue'; then
      echo '{"data":{"updateProjectV2ItemFieldValue":{"projectV2Item":{"id":"PVTI_test_item"}}}}'
      exit 0
    fi
  fi
  printf '{"data":{"node":{"projectItems":{"nodes":[{"id":"%s","project":{"id":"%s"}}]}}}}\n' \
    "${MOCK_ITEM_ID}" "${MOCK_PROJECT_ID}"
  exit 0
fi

echo "unexpected gh invocation: \$*" >&2
exit 99
MOCKEOF
chmod +x "${MOCK_BIN}/gh"

cat > "${MOCK_BIN}/fullsend" <<MOCKEOF
#!/usr/bin/env bash
BODY=""
PREV=""
echo "email=\${FULLSEND_JIRA_EMAIL-<unset>} token=\${FULLSEND_JIRA_TOKEN-<unset>} client-id=\${FULLSEND_JIRA_CLIENT_ID-<unset>} client-secret=\${FULLSEND_JIRA_CLIENT_SECRET:+set}" >> "${FS_ENV_LOG}"
for arg in "\$@"; do
  if [[ "\${arg}" == "-" ]] && [[ "\${PREV}" == "--result" ]]; then
    BODY=\$(cat)
  fi
  PREV="\${arg}"
done
if [[ -n "\${BODY}" ]]; then
  echo "fullsend \$* <<BODY:\${BODY}:BODY>>" >> "${GH_LOG}"
else
  echo "fullsend \$*" >> "${GH_LOG}"
fi
if [[ "\$2" == "set-fields" && -n "\${FS_SET_FIELDS_RC:-}" ]]; then
  echo "mock set-fields failure" >&2
  exit "\${FS_SET_FIELDS_RC}"
fi
MOCKEOF
chmod +x "${MOCK_BIN}/fullsend"

export PATH="${MOCK_BIN}:${PATH}"
export GH_LOG="${GH_LOG}"
export GH_FAIL_COUNT="${GH_FAIL_COUNT}"
export MOCK_PROJECT_ID="${MOCK_PROJECT_ID}"
export MOCK_ITEM_ID="${MOCK_ITEM_ID}"
export MOCK_ISSUE_NODE_ID="${MOCK_ISSUE_NODE_ID}"
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
export GH_TOKEN="fake-token"
export ORG="test-org"
export PROJECT_NUMBER="1"
export FULLSEND_FORGE="github"
export GITHUB_CSMA_SLOT_MAX_MS=0
export GITHUB_CSMA_BACKOFF_CAP_SEC=1
export GITHUB_CSMA_SPREAD_MAX_SEC=0

FIXTURE_JSON='{
  "reach": 3,
  "impact": 2,
  "confidence": 0.8,
  "effort": 2,
  "reasoning": {
    "reach": "Many users affected.",
    "impact": "Moderate workflow improvement.",
    "confidence": "Some customer signal.",
    "effort": "Small scoped change."
  }
}'

run_test() {
  local test_name="$1"
  local fail_until="${2:-}"
  local min_gh_calls="${3:-1}"
  local expect_failure="${4:-false}"
  local fail_mode="${5:-}"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${GH_LOG}"
  rm -f "${GH_FAIL_COUNT}"
  unset GH_CSMA_FAIL_UNTIL GH_CSMA_FAIL_MODE
  if [[ -n "${fail_until}" ]]; then
    export GH_CSMA_FAIL_UNTIL="${fail_until}"
  fi
  if [[ -n "${fail_mode}" ]]; then
    export GH_CSMA_FAIL_MODE="${fail_mode}"
  fi

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
      FAILURES=$((FAILURES + 1))
      return
    fi
    echo "PASS: ${test_name} (expected failure)"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local gh_calls
  gh_calls=$(wc -l < "${GH_LOG}")
  if (( gh_calls < min_gh_calls )); then
    echo "FAIL: ${test_name} — expected at least ${min_gh_calls} gh calls, got ${gh_calls}"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF 'project view' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — missing project view call"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF 'fullsend post-comment' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — missing fullsend post-comment call"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF 'fullsend:prioritize-agent' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — comment marker not posted"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_test_failure_stderr() {
  local test_name="$1"
  local fail_until="$2"
  local expected_stderr="$3"
  local fail_mode="${4:-}"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${GH_LOG}"
  rm -f "${GH_FAIL_COUNT}"
  unset GH_CSMA_FAIL_UNTIL GH_CSMA_FAIL_MODE
  export GITHUB_CSMA_MAX_ATTEMPTS="${GITHUB_CSMA_MAX_ATTEMPTS:-8}"
  if [[ -n "${fail_until}" ]]; then
    export GH_CSMA_FAIL_UNTIL="${fail_until}"
  fi
  if [[ -n "${fail_mode}" ]]; then
    export GH_CSMA_FAIL_MODE="${fail_mode}"
  fi

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2> "${TEST_TMPDIR}/stderr-${test_name}.log" || exit_code=$?

  if [[ ${exit_code} -eq 0 ]]; then
    echo "FAIL: ${test_name} — expected failure but got success"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF "${expected_stderr}" "${TEST_TMPDIR}/stderr-${test_name}.log"; then
    echo "FAIL: ${test_name} — expected stderr containing '${expected_stderr}'"
    cat "${TEST_TMPDIR}/stderr-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Unit tests for shared CSMA helpers.
# --- Inlined from lib/github-api-csma.sh ---
# CSMA/CD-style resilience for GitHub API calls via gh/fullsend.
# Carrier sense: check rate_limit before transmitting.
# Slot time: random jitter between calls to desynchronize parallel runners.
# Collision detection: retry on 429 / secondary rate limit errors with exponential backoff.
#
# Environment (all optional):
#   GITHUB_CSMA_MAX_ATTEMPTS          — default 8
#   GITHUB_CSMA_MIN_REMAINING_CORE    — default 100
#   GITHUB_CSMA_MIN_REMAINING_GRAPHQL — default 100
#   GITHUB_CSMA_SLOT_MIN_MS           — default 250
#   GITHUB_CSMA_SLOT_MAX_MS           — default 750 (0 disables jitter)
#   GITHUB_CSMA_SPREAD_MAX_SEC        — default 60 (post-reset desync spread)
#   GITHUB_CSMA_BACKOFF_CAP_SEC       — default 120

# shellcheck shell=bash

[[ -n "${GITHUB_API_CSMA_SH_LOADED:-}" ]] && return 0
GITHUB_API_CSMA_SH_LOADED=1

_github_csma_max_attempts() {
  echo "${GITHUB_CSMA_MAX_ATTEMPTS:-8}"
}

_github_csma_min_remaining() {
  local resource="$1"
  case "${resource}" in
    graphql) echo "${GITHUB_CSMA_MIN_REMAINING_GRAPHQL:-100}" ;;
    *) echo "${GITHUB_CSMA_MIN_REMAINING_CORE:-100}" ;;
  esac
}

_github_csma_slot_min_ms() {
  echo "${GITHUB_CSMA_SLOT_MIN_MS:-250}"
}

_github_csma_slot_max_ms() {
  echo "${GITHUB_CSMA_SLOT_MAX_MS:-750}"
}

_github_csma_spread_max_sec() {
  echo "${GITHUB_CSMA_SPREAD_MAX_SEC:-60}"
}

_github_csma_backoff_cap_sec() {
  echo "${GITHUB_CSMA_BACKOFF_CAP_SEC:-120}"
}

# Add a random spread delay after a rate-limit sleep to desynchronize runners.
# Called from both github_csma_sense and _github_csma_sleep_after_rate_limit.
_github_csma_post_reset_spread() {
  local spread_max
  spread_max=$(_github_csma_spread_max_sec)
  if (( spread_max > 0 )); then
    local spread_secs=$(( RANDOM % spread_max ))
    echo "Rate limit reset — spreading ${spread_secs}s to desync from other runners..." >&2
    sleep "${spread_secs}"
  fi
}

_github_csma_emit_failure() {
  printf '%s\n' "$1" >&2
}

# Wait until the named rate_limit resource has enough quota (carrier sense).
# Usage: github_csma_sense [core|graphql] [min_remaining]
github_csma_sense() {
  local resource="${1:-core}"
  local min_remaining="${2:-$(_github_csma_min_remaining "${resource}")}"

  local info remaining reset now wait_secs
  if ! info=$(gh api rate_limit 2>/dev/null); then
    echo "WARNING: github_csma_sense: could not read rate_limit; proceeding" >&2
    return 0
  fi

  remaining=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].remaining // empty')
  reset=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].reset // empty')

  if [[ -z "${remaining}" || "${remaining}" == "null" ]]; then
    echo "WARNING: github_csma_sense: no .resources.${resource} in rate_limit; proceeding" >&2
    return 0
  fi

  if (( remaining >= min_remaining )); then
    return 0
  fi

  now=$(date +%s)
  wait_secs=$(( reset - now + 1 ))
  if (( wait_secs < 1 )); then
    wait_secs=1
  fi
  cap=$(_github_csma_backoff_cap_sec)
  if (( wait_secs > cap )); then
    wait_secs="${cap}"
  fi

  echo "Rate limit sense: ${resource} remaining=${remaining} (min=${min_remaining}); waiting ${wait_secs}s until reset..." >&2
  sleep "${wait_secs}"

  # After a rate-limit sleep, all runners wake at the same reset timestamp.
  # Spread them over a wide window to avoid a thundering herd.
  _github_csma_post_reset_spread
}

# Random inter-call delay (slot time) to reduce synchronized collisions.
github_csma_slot() {
  local max_ms min_ms span_ms delay_ms
  max_ms=$(_github_csma_slot_max_ms)
  if (( max_ms <= 0 )); then
    return 0
  fi
  min_ms=$(_github_csma_slot_min_ms)
  if (( min_ms > max_ms )); then
    min_ms="${max_ms}"
  fi
  span_ms=$(( max_ms - min_ms + 1 ))
  delay_ms=$(( min_ms + RANDOM % span_ms ))
  sleep "$(awk -v ms="${delay_ms}" 'BEGIN { printf "%.3f", ms / 1000 }')"
}

# Return 0 if combined output looks like a retryable GitHub rate limit error.
github_csma_is_rate_limit() {
  local text="$1"
  local lower
  lower=$(echo "${text}" | tr '[:upper:]' '[:lower:]')

  if echo "${lower}" | grep -qE 'http 429|status: 429'; then
    return 0
  fi
  if echo "${lower}" | grep -qE 'secondary rate limit|rate limit exceeded|api rate limit'; then
    return 0
  fi
  if echo "${lower}" | grep -qE 'http 403|status: 403'; then
    if echo "${lower}" | grep -qE 'secondary|rate limit|abuse|retry.after'; then
      return 0
    fi
  fi
  return 1
}

# Compute backoff seconds for attempt (0-based). Writes to stdout.
github_csma_backoff() {
  local attempt="$1"
  local cap base delay
  cap=$(_github_csma_backoff_cap_sec)
  base=$(( 1 << attempt ))
  if (( base > cap )); then
    base="${cap}"
  fi
  delay=$(( RANDOM % (base + 1) ))
  if (( delay < 1 )); then
    delay=1
  fi
  echo "${delay}"
}

_github_csma_sleep_after_rate_limit() {
  local attempt="$1"
  local resource="${2:-core}"
  local delay wait_secs now reset info cap

  delay=$(github_csma_backoff "${attempt}")
  if info=$(gh api rate_limit 2>/dev/null); then
    now=$(date +%s)
    reset=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].reset // empty')
    if [[ -n "${reset}" && "${reset}" != "null" ]]; then
      wait_secs=$(( reset - now + 1 ))
      cap=$(_github_csma_backoff_cap_sec)
      if (( wait_secs > cap )); then
        wait_secs="${cap}"
      fi
      if (( wait_secs > delay && wait_secs > 0 )); then
        delay="${wait_secs}"
      fi
    fi
  fi
  echo "GitHub API rate limit (attempt $(( attempt + 1 ))); backing off ${delay}s..." >&2
  sleep "${delay}"

  # After backing off, spread runners to avoid thundering herd on wake.
  _github_csma_post_reset_spread
}

# Run gh with CSMA/CD. First argument: rate_limit resource (core|graphql).
# Remaining arguments are passed to gh. Prints gh stdout on success.
github_csma_run() {
  local resource="${1:-core}"
  shift

  local max_attempts attempt outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  outfile=$(mktemp)
  errfile=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    gh "$@" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}

# Run producer | gh with CSMA/CD. First argument: resource; rest are gh args.
# Reads producer output from stdin (save once for retries).
github_csma_run_pipe() {
  local resource="${1:-graphql}"
  shift

  local max_attempts attempt infile outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  infile=$(mktemp)
  outfile=$(mktemp)
  errfile=$(mktemp)
  cat >"${infile}"
  # shellcheck disable=SC2064
  trap "rm -f '${infile}' '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    gh "$@" <"${infile}" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}

# Run an arbitrary command with stdin from caller; retries on rate-limit errors in output.
# First argument: rate_limit resource (core|graphql); remaining args are the command.
github_csma_run_cmd() {
  local resource="${1:-core}"
  shift

  local max_attempts attempt infile outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  infile=$(mktemp)
  outfile=$(mktemp)
  errfile=$(mktemp)
  cat >"${infile}"
  # shellcheck disable=SC2064
  trap "rm -f '${infile}' '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    "$@" <"${infile}" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}
# --- End inlined CSMA ---
if github_csma_is_rate_limit "HTTP 429: Too Many Requests"; then
  :
else
  echo "FAIL: github_csma_is_rate_limit — expected HTTP 429 match"
  FAILURES=$((FAILURES + 1))
fi
if github_csma_is_rate_limit "You have exceeded a secondary rate limit"; then
  :
else
  echo "FAIL: github_csma_is_rate_limit — expected secondary limit match"
  FAILURES=$((FAILURES + 1))
fi
if ! github_csma_is_rate_limit '{"totalCount":429}'; then
  :
else
  echo "FAIL: github_csma_is_rate_limit — bare 429 must not match"
  FAILURES=$((FAILURES + 1))
fi
delay=$(github_csma_backoff 0)
if (( delay >= 1 && delay <= 120 )); then
  echo "PASS: github_csma_backoff"
else
  echo "FAIL: github_csma_backoff — delay out of range: ${delay}"
  FAILURES=$((FAILURES + 1))
fi

# Happy path: no injected failures.
run_test "happy-path" "" 8

# Retry path: first two non-rate-limit gh calls fail with secondary limit, then succeed.
run_test "rate-limit-retry" "2" 10

# Non-retryable errors must surface to stderr without retry loops.
run_test_failure_stderr "auth-error" "" "Resource not accessible by integration" "auth"

# Exhausted retries on persistent rate limits.
export GITHUB_CSMA_MAX_ATTEMPTS=3
run_test_failure_stderr "exhausted-retries" "100" "secondary rate limit"
unset GITHUB_CSMA_MAX_ATTEMPTS

# gh exits 0 but output contains rate limit error (gh project view behavior).
# First 2 calls fail with exit-0 rate limit, then succeed.
run_test "exit0-rate-limit-retry" "2" 10 "false" "exit0-ratelimit"

# Exhausted retries when gh keeps exiting 0 with rate limit errors.
export GITHUB_CSMA_MAX_ATTEMPTS=3
run_test_failure_stderr "exit0-rate-limit-exhausted" "100" "rate limit exceeded" "exit0-ratelimit"
unset GITHUB_CSMA_MAX_ATTEMPTS

# ---------------------------------------------------------------------------
# FULLSEND_VALIDATED_ITERATION_DIR tests
# Verify that when FULLSEND_VALIDATED_ITERATION_DIR is set, the script reads
# from that directory instead of scanning iteration-*/output.
# ---------------------------------------------------------------------------

run_validated_dir_test() {
  local test_name="$1"
  local validated_dir_file="$2"   # "agent-result.json", "result.json", or "none"
  local expected_stdout="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  local validated_dir="${run_dir}/validated-output"
  mkdir -p "${validated_dir}"

  # Place the fixture in the validated dir under the specified filename.
  if [[ "${validated_dir_file}" != "none" ]]; then
    echo "${FIXTURE_JSON}" > "${validated_dir}/${validated_dir_file}"
  fi

  # Also place a DIFFERENT result in iteration-2 to ensure the script does
  # NOT fall back to scanning when the validated dir is set.
  mkdir -p "${run_dir}/iteration-2/output"
  echo '{"reach":0,"impact":0,"confidence":0,"effort":1,"reasoning":{"reach":"wrong","impact":"wrong","confidence":"wrong","effort":"wrong"}}' \
    > "${run_dir}/iteration-2/output/agent-result.json"

  : > "${GH_LOG}"
  rm -f "${GH_FAIL_COUNT}"
  unset GH_CSMA_FAIL_UNTIL GH_CSMA_FAIL_MODE 2>/dev/null || true

  local exit_code=0
  (
    cd "${run_dir}"
    export FULLSEND_VALIDATED_ITERATION_DIR="${validated_dir}"
    bash "${POST_SCRIPT}"
  ) > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
      FAILURES=$((FAILURES + 1))
      return
    fi
    echo "PASS: ${test_name} (expected failure)"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_stdout}" ]] && ! grep -qF -- "${expected_stdout}" "${TEST_TMPDIR}/stdout-${test_name}.log"; then
    echo "FAIL: ${test_name} — expected stdout '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Validated dir has agent-result.json → used
run_validated_dir_test "validated-dir-expected-filename" \
  "agent-result.json" \
  "Reading RICE result from: ${TEST_TMPDIR}/run-validated-dir-expected-filename/validated-output/agent-result.json"

# Validated dir has only result.json → used as fallback
run_validated_dir_test "validated-dir-fallback-filename" \
  "result.json" \
  "Reading RICE result from: ${TEST_TMPDIR}/run-validated-dir-fallback-filename/validated-output/result.json"

# Validated dir has neither filename → fails closed
run_validated_dir_test "validated-dir-neither-filename" \
  "none" \
  "" \
  "true"

# ---------------------------------------------------------------------------
# GitLab forge tests
# Verify that post-prioritize.sh works correctly with FULLSEND_FORGE=gitlab.
# ---------------------------------------------------------------------------

# Switch to GitLab forge.
export FULLSEND_FORGE="gitlab"
export ISSUE_URL="https://gitlab.com/test-group/test-project/-/issues/42"
export GITLAB_TOKEN="fake-gitlab-token"
export CI_SERVER_HOST="gitlab.com"
unset GH_TOKEN
unset GITLAB_HOST
unset ORG
unset PROJECT_NUMBER

CURL_LOG="${TEST_TMPDIR}/curl-calls.log"
MOCK_NOTES_FILE="${TEST_TMPDIR}/mock-notes-override.json"
printf '#!/usr/bin/env bash\necho "curl $*" >> %s\nMOCK_NOTES_FILE=%s\n' "${CURL_LOG}" "${MOCK_NOTES_FILE}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'

# Parse the URL from args.
URL=""
METHOD="GET"
WRITE_OUT=""
HAS_FAIL=""
for arg in "$@"; do
  case "${arg}" in
    --request) shift_next=method ;;
    --fail) HAS_FAIL=1 ;;
    --silent|--show-error) ;;
    --header|--connect-timeout|--max-time|--data|--data-urlencode) shift_next=skip ;;
    --write-out) shift_next=writeout ;;
    *)
      if [[ "${shift_next:-}" == "method" ]]; then
        METHOD="${arg}"
        shift_next=""
      elif [[ "${shift_next:-}" == "skip" ]]; then
        shift_next=""
      elif [[ "${shift_next:-}" == "writeout" ]]; then
        WRITE_OUT="${arg}"
        shift_next=""
      elif [[ "${arg}" =~ ^https:// ]]; then
        URL="${arg}"
      fi
      ;;
  esac
done

# Return bot user identity.
if [[ "${URL}" =~ /user$ ]] && [[ "${METHOD}" == "GET" ]]; then
  echo '{"username":"fullsend-bot","id":12345,"name":"Fullsend Bot"}'
  exit 0
fi

# Return notes list — check for test-specific override file (page 1 only).
if [[ "${URL}" =~ /notes\? ]] && [[ "${METHOD}" == "GET" ]]; then
  if [[ "${URL}" =~ page=1 ]] || [[ ! "${URL}" =~ page=[0-9] ]]; then
    if [[ -f "${MOCK_NOTES_FILE}" ]]; then
      cat "${MOCK_NOTES_FILE}"
    else
      echo '[]'
    fi
  else
    echo '[]'
  fi
  exit 0
fi

# PUT to notes — sticky comment update.
if [[ "${URL}" =~ /notes/[0-9]+$ ]] && [[ "${METHOD}" == "PUT" ]]; then
  echo '{"id":1}'
  exit 0
fi

# POST to notes — comment posting.
if [[ "${URL}" =~ /notes$ ]] && [[ "${METHOD}" == "POST" ]]; then
  echo '{"id":1}'
  exit 0
fi

echo '{"ok":true}'
exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

run_gitlab_test() {
  local test_name="$1"
  local expect_failure="${2:-false}"
  local custom_fixture="${3:-}"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  if [[ -n "${custom_fixture}" ]]; then
    echo "${custom_fixture}" > "${run_dir}/iteration-1/output/agent-result.json"
  else
    echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"
  fi

  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
      FAILURES=$((FAILURES + 1))
      return
    fi
    echo "PASS: ${test_name} (expected failure)"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_gitlab_test_no_gh() {
  local test_name="$1"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -s "${GH_LOG}" ]]; then
    echo "FAIL: ${test_name} — gh was called but should not be on gitlab forge"
    echo "gh calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_gitlab_test_curl_pattern() {
  local test_name="$1"
  local expected_pattern="$2"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_pattern}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — expected curl call pattern '${expected_pattern}' not found"
    echo "Actual curl calls:"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_gitlab_test_stdout() {
  local test_name="$1"
  local expected_stdout="$2"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_stdout}" "${TEST_TMPDIR}/stdout-${test_name}.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Core test: GitLab forge uses curl, not gh.
run_gitlab_test_no_gh "gitlab-no-gh-calls"

# GitLab happy path: scores posted and comment posted.
run_gitlab_test "gitlab-happy-path"

# GitLab posts comment via curl POST to notes API.
run_gitlab_test_curl_pattern "gitlab-posts-comment" \
  "--request POST https://gitlab.com/api/v4/projects/test-group%2Ftest-project/issues/42/notes"

# GitLab curl calls use timeout flags.
run_gitlab_test_curl_pattern "gitlab-curl-has-timeout-flags" \
  "--connect-timeout 10 --max-time 30"

# GitLab custom fields: stub logs notice that feature is not yet implemented.
run_gitlab_test_stdout "gitlab-custom-fields-stub" \
  "custom fields not yet implemented"

# GitLab URL validation: reject non-allowlisted host.
SAVED_ISSUE_URL="${ISSUE_URL}"
export ISSUE_URL="https://evil.example/group/project/-/issues/1"
run_gitlab_test "gitlab-rejects-non-allowlisted-host" "true"
export ISSUE_URL="${SAVED_ISSUE_URL}"

# --- GitLab sticky-comment author filtering ---

# Test: sticky comment ignores notes from other users (spoofing protection).
printf '%s' '[{"id":100,"body":"<!-- fullsend:prioritize-agent -->\nSpoofed content","author":{"username":"attacker"}}]' > "${MOCK_NOTES_FILE}"
run_gitlab_test_curl_pattern "gitlab-sticky-comment-ignores-spoofed-notes" \
  "--request POST"
if grep -qF "notes/100" "${CURL_LOG}"; then
  echo "FAIL: gitlab-sticky-comment-ignores-spoofed-notes — attacker note 100 was updated (PUT)"
  FAILURES=$((FAILURES + 1))
fi
rm -f "${MOCK_NOTES_FILE}"

# Test: sticky comment updates own note when bot-authored note exists.
printf '%s' '[{"id":200,"body":"<!-- fullsend:prioritize-agent -->\nOld RICE scores","author":{"username":"fullsend-bot"}}]' > "${MOCK_NOTES_FILE}"
run_gitlab_test_curl_pattern "gitlab-sticky-comment-updates-own-note" \
  "notes/200"
rm -f "${MOCK_NOTES_FILE}"

# Test: sticky comment preserves history in <details> block.
printf '%s' '[{"id":300,"body":"<!-- fullsend:prioritize-agent -->\nPrevious RICE summary here","author":{"username":"fullsend-bot"}}]' > "${MOCK_NOTES_FILE}"
run_gitlab_test_curl_pattern "gitlab-sticky-comment-preserves-history" \
  "Previous run"
rm -f "${MOCK_NOTES_FILE}"

# Test: sticky comment finds a note where fullsend merged its status header
# ahead of the marker, and folds the old body without a duplicate marker.
printf '%s' '[{"id":400,"body":"<!-- fullsend:agent-status:123 -->\n<!-- fullsend:status:terminal -->\nFinished Prioritize\n<!-- fullsend:prioritize-agent -->\nOld merged RICE summary","author":{"username":"fullsend-bot"}}]' > "${MOCK_NOTES_FILE}"
run_gitlab_test_curl_pattern "gitlab-sticky-comment-updates-merged-note" \
  "notes/400"
for expected in "Previous run" "Old merged RICE summary"; do
  if ! grep -qF -- "${expected}" "${CURL_LOG}"; then
    echo "FAIL: gitlab-sticky-comment-updates-merged-note — '${expected}' not in PUT body"
    FAILURES=$((FAILURES + 1))
  fi
done
if grep -qxF "<!-- fullsend:prioritize-agent -->" "${CURL_LOG}"; then
  echo "FAIL: gitlab-sticky-comment-updates-merged-note — marker line kept in Previous run block"
  FAILURES=$((FAILURES + 1))
fi
rm -f "${MOCK_NOTES_FILE}"

# Test: sticky comment ignores a bot note that quotes the marker mid-line.
printf '%s' '[{"id":500,"body":"Status header\nSee <!-- fullsend:prioritize-agent --> mid-line","author":{"username":"fullsend-bot"}}]' > "${MOCK_NOTES_FILE}"
run_gitlab_test_curl_pattern "gitlab-sticky-comment-ignores-mid-line-marker" \
  "--request POST"
if grep -qF "notes/500" "${CURL_LOG}"; then
  echo "FAIL: gitlab-sticky-comment-ignores-mid-line-marker — note 500 was updated (PUT)"
  FAILURES=$((FAILURES + 1))
fi
rm -f "${MOCK_NOTES_FILE}"

# --- GitLab subgroup URL parsing ---

# Test: forge_parse_issue_url handles subgroup URLs correctly.
SAVED_ISSUE_URL="${ISSUE_URL}"
export ISSUE_URL="https://gitlab.com/top/sub/deep/project/-/issues/99"
run_gitlab_test_curl_pattern "gitlab-subgroup-url-parsing" \
  "projects/top%2Fsub%2Fdeep%2Fproject/issues/99/notes"
export ISSUE_URL="${SAVED_ISSUE_URL}"

# Test: unset GITLAB_TOKEN triggers guard error.
SAVED_GITLAB_TOKEN="${GITLAB_TOKEN}"
unset GITLAB_TOKEN
run_gitlab_test "gitlab-unset-token-fails" "true"
export GITLAB_TOKEN="${SAVED_GITLAB_TOKEN}"

# Restore GitHub forge for any subsequent tests.
export FULLSEND_FORGE="github"
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
export GH_TOKEN="fake-token"
export ORG="test-org"
export PROJECT_NUMBER="1"
unset GITLAB_TOKEN CI_SERVER_HOST

# Smoke test: GitHub forge still works after GitLab section (catches state leakage).
run_test "github-after-gitlab-smoke" "" 8

# ---------------------------------------------------------------------------
# Jira forge tests
# Verify FULLSEND_FORGE=jira writes the five RICE fields with one
# `fullsend issues set-fields` call (Confidence mapped onto the shared
# select; RICE Score uses the unmapped float), posts the unmapped breakdown
# in the sticky comment, reads no fullsend configuration, calls no Jira REST
# API, and never calls gh or writes Rank/Priority.
# ---------------------------------------------------------------------------

export FULLSEND_FORGE="jira"
export ISSUE_URL="https://redhat.atlassian.net/browse/AISDLC-8"
export JIRA_TOKEN="fake-jira-token"
export JIRA_USER_EMAIL="bot@example.com"
# fullsend run exports the Jira connection's base_url as JIRA_BASE_URL.
export JIRA_BASE_URL="https://redhat.atlassian.net"
export FULLSEND_DIR="${TEST_TMPDIR}/fullsend-dir"
mkdir -p "${FULLSEND_DIR}"
unset GH_TOKEN ORG PROJECT_NUMBER GITLAB_TOKEN CI_SERVER_HOST JIRA_API_URL FS_SET_FIELDS_RC

CURL_LOG="${TEST_TMPDIR}/jira-curl-calls.log"

# Any curl call is a direct Jira REST call or token mint the CLI now owns.
cat > "${MOCK_BIN}/curl" <<CURLMOCK
#!/usr/bin/env bash
echo "curl \$*" >> "${CURL_LOG}"
echo '{}'
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

SET_FIELDS_PREFIX="fullsend issues set-fields --tracker jira --fullsend-dir ${FULLSEND_DIR} --from-url ${ISSUE_URL}"

run_jira_test() {
  local test_name="$1"
  local expect_failure="${2:-false}"

  local run_dir="${TEST_TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${FIXTURE_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${CURL_LOG}"
  : > "${GH_LOG}"
  : > "${FS_ENV_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TEST_TMPDIR}/stdout-${test_name}.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
      cat "${TEST_TMPDIR}/stdout-${test_name}.log"
      FAILURES=$((FAILURES + 1))
      return
    fi
    echo "PASS: ${test_name} (expected failure)"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TEST_TMPDIR}/stdout-${test_name}.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_jira_test_stdout() {
  local test_name="$1"
  local expected_stdout="$2"
  local expect_failure="${3:-false}"

  run_jira_test "${test_name}" "${expect_failure}"
  local log="${TEST_TMPDIR}/stdout-${test_name}.log"
  if ! grep -qF -- "${expected_stdout}" "${log}"; then
    echo "FAIL: ${test_name} — expected output containing '${expected_stdout}'"
    cat "${log}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}-message"
}

# Assert set-fields was not called and no comment was posted.
assert_jira_no_writes() {
  local test_name="$1"
  if grep -qF 'issues set-fields' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — fullsend issues set-fields was called"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  elif grep -qF 'issues post-comment' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — a comment was posted"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}-no-writes"
  fi
}

# Assert no direct Jira REST call (or token mint) was made.
assert_jira_no_curl() {
  local test_name="$1"
  if [[ -s "${CURL_LOG}" ]]; then
    echo "FAIL: ${test_name} — curl was called"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}-no-curl"
  fi
}

run_jira_test "jira-happy-path"
assert_jira_no_curl "jira-happy-path"
if grep -qE '^gh ' "${GH_LOG}"; then
  echo "FAIL: jira-no-gh-calls — gh was called but should not be on jira forge"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-no-gh-calls"
fi

# --- Five-field write through the CLI ---

# One set-fields call names the five RICE fields, numbers and the mapped
# Confidence option. Fixture Confidence 0.8 → 100% (High). RICE Score is
# still (3 * 2 * 0.8 / 2 = 2.4) from the unmapped float.
run_jira_test "jira-writes-five-rice-fields"
EXPECTED_SET_FIELDS="${SET_FIELDS_PREFIX} --field Reach:number=3 --field Impact:number=2 --field Effort:number=2 --field RICE Score:number=2.4 --field Confidence:string/select=100% (High)"
if grep -qxF -- "${EXPECTED_SET_FIELDS}" "${GH_LOG}"; then
  echo "PASS: jira-writes-five-rice-fields-cli"
else
  echo "FAIL: jira-writes-five-rice-fields-cli — expected: ${EXPECTED_SET_FIELDS}"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
# The original issue URL reaches the CLI, which validates its tenant against
# the connection it resolves from --fullsend-dir; the library must not
# substitute a project/number pair that drops the site.
if grep -F 'issues set-fields' "${GH_LOG}" | grep -qF -- "--from-url ${ISSUE_URL} " \
  && ! grep -F 'issues set-fields' "${GH_LOG}" | grep -qE -- '--(project|number) '; then
  echo "PASS: jira-set-fields-receives-original-issue-url"
else
  echo "FAIL: jira-set-fields-receives-original-issue-url — expected --from-url ${ISSUE_URL} and no --project/--number"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if [[ "$(grep -cF 'issues set-fields' "${GH_LOG}")" -eq 1 ]] \
  && [[ "$(grep -F 'issues set-fields' "${GH_LOG}" | grep -oF -- '--field ' | wc -l)" -eq 5 ]]; then
  echo "PASS: jira-single-set-fields-call-with-five-fields"
else
  echo "FAIL: jira-single-set-fields-call-with-five-fields"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if grep -F 'issues set-fields' "${GH_LOG}" | grep -Eiq 'rank|priority|status|assignee|--hidden'; then
  echo "FAIL: jira-does-not-write-rank-or-priority — unexpected field in set-fields"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-does-not-write-rank-or-priority"
fi
# The fields are written before the comment is posted.
if [[ "$(grep -nF 'issues set-fields' "${GH_LOG}" | cut -d: -f1)" -lt "$(grep -nF 'issues post-comment' "${GH_LOG}" | cut -d: -f1)" ]]; then
  echo "PASS: jira-fields-written-before-comment"
else
  echo "FAIL: jira-fields-written-before-comment"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# Confidence 0.6 is Medium on the agent rubric; RICE Score still uses 0.6
# (3 * 2 * 0.6 / 2 = 1.8), not 0.75 from the select label.
SAVED_FIXTURE_JSON="${FIXTURE_JSON}"
FIXTURE_JSON="${FIXTURE_JSON/\"confidence\": 0.8/\"confidence\": 0.6}"
run_jira_test "jira-maps-confidence-medium"
FIXTURE_JSON="${SAVED_FIXTURE_JSON}"
if grep -F 'issues set-fields' "${GH_LOG}" | grep -qF -- '--field RICE Score:number=1.8 --field Confidence:string/select=75% (Medium)'; then
  echo "PASS: jira-maps-confidence-medium-fields"
else
  echo "FAIL: jira-maps-confidence-medium — expected 75% (Medium) and RICE Score 1.8"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if grep -qF 'Confidence: 0.6**' "${GH_LOG}"; then
  echo "PASS: jira-maps-confidence-medium-comment-keeps-float"
else
  echo "FAIL: jira-maps-confidence-medium-comment-keeps-float"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi

SAVED_FIXTURE_JSON="${FIXTURE_JSON}"
FIXTURE_JSON="${FIXTURE_JSON/\"confidence\": 0.8/\"confidence\": 0.2}"
run_jira_test "jira-maps-confidence-low"
FIXTURE_JSON="${SAVED_FIXTURE_JSON}"
if grep -F 'issues set-fields' "${GH_LOG}" | grep -qF -- '--field Confidence:string/select=50% (Low)'; then
  echo "PASS: jira-maps-confidence-low-fields"
else
  echo "FAIL: jira-maps-confidence-low — expected 50% (Low)"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# --- Sticky comment carries the complete breakdown ---

run_jira_test "jira-posts-sticky-comment"
if ! grep -qF 'fullsend issues post-comment --tracker jira' "${GH_LOG}"; then
  echo "FAIL: jira-posts-sticky-comment — missing fullsend issues post-comment --tracker jira"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-posts-sticky-comment-cli"
fi
if ! grep -qF 'fullsend:prioritize-agent' "${GH_LOG}"; then
  echo "FAIL: jira-posts-sticky-comment — comment marker not posted"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-posts-sticky-comment-marker"
fi
for expected in \
  'RICE Score: 2.4' \
  'Reach: 3** — Many users affected.' \
  'Impact: 2** — Moderate workflow improvement.' \
  'Confidence: 0.8** — Some customer signal.' \
  'Effort: 2** — Small scoped change.' \
  'Formula:** (Reach 3 x Impact 2 x Confidence 0.8) / Effort 2 = **2.4**'; do
  if grep -qF -- "${expected}" "${GH_LOG}"; then
    echo "PASS: jira-sticky-comment-contains: ${expected}"
  else
    echo "FAIL: jira-sticky-comment-contains: ${expected}"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  fi
done
# Jira renders markdown, so the GitHub <details> table is not used.
if grep -qF '<details>' "${GH_LOG}"; then
  echo "FAIL: jira-sticky-comment-no-details-block"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-sticky-comment-no-details-block"
fi

# Reasoning from the agent has HTML stripped and newlines collapsed.
HTML_FIXTURE_JSON='{"reach":3,"impact":2,"confidence":0.8,"effort":2,"reasoning":{"reach":"Many <b>users</b>\nare affected.","impact":"i","confidence":"c","effort":"e"}}'
SAVED_FIXTURE_JSON="${FIXTURE_JSON}"
FIXTURE_JSON="${HTML_FIXTURE_JSON}"
run_jira_test "jira-sticky-comment-sanitizes-reasoning"
FIXTURE_JSON="${SAVED_FIXTURE_JSON}"
if grep -qF 'Reach: 3** — Many users are affected.' "${GH_LOG}"; then
  echo "PASS: jira-sticky-comment-sanitizes-reasoning-body"
else
  echo "FAIL: jira-sticky-comment-sanitizes-reasoning-body"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# --- set-fields failures fail closed, with an actionable message ---
# The CLI resolves the fields; its exit code says why a write failed. No
# comment is posted after a failed write.

assert_jira_no_comment() {
  local test_name="$1"
  if grep -qF 'issues post-comment' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — comment posted after a failed field write"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}-no-comment"
  fi
}

for case_spec in \
  "12|jira-set-fields-denied|not an allowed target of the Jira connection" \
  "14|jira-set-fields-unsupported|does not support Jira field writes" \
  "15|jira-set-fields-undefined|a Jira administrator must create the Reach, Impact, Effort and RICE Score" \
  "16|jira-set-fields-invalid|is ambiguous, has the wrong type, or Jira rejected its value" \
  "1|jira-set-fields-other-failure|failed to write RICE fields on AISDLC-8 with fullsend issues set-fields (exit 1)"; do
  IFS='|' read -r case_rc case_name case_msg <<< "${case_spec}"
  export FS_SET_FIELDS_RC="${case_rc}"
  run_jira_test_stdout "${case_name}" "${case_msg}" "true"
  unset FS_SET_FIELDS_RC
  assert_jira_no_comment "${case_name}"
  assert_jira_no_curl "${case_name}"
done

# --- Tenant check: the run's connection site must own the issue ---

# Without the JIRA_BASE_URL fullsend run exports, the issue's site cannot be
# checked against the configured one, so nothing is written.
unset JIRA_BASE_URL
run_jira_test_stdout "jira-unset-base-url-fails" "JIRA_BASE_URL is not set" "true"
assert_jira_no_writes "jira-unset-base-url-fails"
export JIRA_BASE_URL="https://redhat.atlassian.net"

export JIRA_BASE_URL="https://other.atlassian.net"
run_jira_test_stdout "jira-base-url-mismatch-fails" "does not match ISSUE_URL host" "true"
assert_jira_no_writes "jira-base-url-mismatch"
export JIRA_BASE_URL="https://redhat.atlassian.net/"
run_jira_test "jira-base-url-trailing-slash-accepted"
export JIRA_BASE_URL="https://redhat.atlassian.net"

SAVED_ISSUE_URL="${ISSUE_URL}"
export ISSUE_URL="https://evil.example/browse/AISDLC-8"
run_jira_test "jira-rejects-non-allowlisted-host" "true"
assert_jira_no_writes "jira-rejects-non-allowlisted-host"
export ISSUE_URL="${SAVED_ISSUE_URL}"

SAVED_FULLSEND_DIR="${FULLSEND_DIR}"
unset FULLSEND_DIR
run_jira_test_stdout "jira-unset-fullsend-dir-fails" "FULLSEND_DIR is not set" "true"
assert_jira_no_writes "jira-unset-fullsend-dir-fails"
export FULLSEND_DIR="${SAVED_FULLSEND_DIR}"

# --- No configuration reader or direct REST client remains ---

for script in "${POST_SCRIPT}" "${SCRIPT_DIR}/lib/jira-prioritize-ops.lib.sh"; do
  if grep -nE '_jira_config_value|tracker\.jira\.|yq |/rest/api/3|_edge/tenant_info|_jira_api ' "${script}"; then
    echo "FAIL: jira-no-config-reader — ${script##*/} still reads config or calls Jira REST"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: jira-no-config-reader: ${script##*/}"
  fi
done

# --- Authentication: bot user (Basic) and service account (Bearer) ---

# Bot user: JIRA_USER_EMAIL set -> both CLI calls get FULLSEND_JIRA_TOKEN
# and FULLSEND_JIRA_EMAIL.
run_jira_test "jira-bot-user-auth"
if [[ "$(grep -cxF "email=bot@example.com token=fake-jira-token client-id=<unset> client-secret=" "${FS_ENV_LOG}")" -eq 2 ]]; then
  echo "PASS: jira-bot-user-auth-cli-env"
else
  echo "FAIL: jira-bot-user-auth-cli-env"
  cat "${FS_ENV_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# Service account: no email (or whitespace only) -> the CLI must not see an
# inherited FULLSEND_JIRA_EMAIL.
for sa_email in "" "   "; do
  export JIRA_USER_EMAIL="${sa_email}"
  export FULLSEND_JIRA_EMAIL="stale@example.com"
  run_jira_test "jira-service-account-auth"
  if [[ "$(grep -cF "email=<unset> token=fake-jira-token" "${FS_ENV_LOG}")" -eq 2 ]]; then
    echo "PASS: jira-service-account-auth-cli-env"
  else
    echo "FAIL: jira-service-account-auth-cli-env (email='${sa_email}')"
    cat "${FS_ENV_LOG}"
    FAILURES=$((FAILURES + 1))
  fi
done
unset FULLSEND_JIRA_EMAIL
export JIRA_USER_EMAIL="bot@example.com"

SAVED_JIRA_TOKEN="${JIRA_TOKEN}"
unset JIRA_TOKEN
run_jira_test_stdout "jira-unset-token-fails" "JIRA_TOKEN must be set" "true"
assert_jira_no_writes "jira-unset-token-fails"
export JIRA_TOKEN="${SAVED_JIRA_TOKEN}"

# --- OAuth 2.0 client credentials (#1926) ---
# post-prioritize selects the credential mode with jira_auth_select before
# any Jira call. Client credentials alone: the field write and the sticky
# comment work without JIRA_TOKEN, the CLI gets the client variables and no
# token or email and mints for itself (no curl), and the secret reaches no
# command line and no output.
JIRA_CLIENT_SECRET_VALUE="test-client-secret-value"
export JIRA_TOKEN=""
export FULLSEND_JIRA_CLIENT_ID="client-id-1"
export FULLSEND_JIRA_CLIENT_SECRET="${JIRA_CLIENT_SECRET_VALUE}"

run_jira_test "jira-client-credentials-only"
assert_jira_no_curl "jira-client-credentials-only"
if grep -qF "${SET_FIELDS_PREFIX}" "${GH_LOG}" \
  && grep -qF 'fullsend issues post-comment --tracker jira' "${GH_LOG}" \
  && [[ "$(grep -cxF "email=<unset> token=<unset> client-id=client-id-1 client-secret=set" "${FS_ENV_LOG}")" -eq 2 ]]; then
  echo "PASS: jira-client-credentials-only-cli-env"
else
  echo "FAIL: jira-client-credentials-only-cli-env — expected set-fields and post-comment with client vars and no token or email"
  cat "${GH_LOG}" "${FS_ENV_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${GH_LOG}" "${TEST_TMPDIR}/stdout-jira-client-credentials-only.log"; then
  echo "FAIL: jira-client-credentials-only-secret-hidden — client secret in argv or output"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-client-credentials-only-secret-hidden"
fi

# A token next to client credentials fails closed: no CLI call and no
# write, and the error names the variables, never the secret.
export JIRA_TOKEN="${SAVED_JIRA_TOKEN}"
run_jira_test_stdout "jira-token-and-client-credentials-fail" "not both" "true"
assert_jira_no_writes "jira-token-and-client-credentials-fail"
assert_jira_no_curl "jira-token-and-client-credentials-fail"
if grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${TEST_TMPDIR}/stdout-jira-token-and-client-credentials-fail.log"; then
  echo "FAIL: jira-token-and-client-credentials-fail — the client secret appeared in the output"
  FAILURES=$((FAILURES + 1))
fi

# Only one of the two client variables fails closed too.
export JIRA_TOKEN=""
unset FULLSEND_JIRA_CLIENT_SECRET
run_jira_test_stdout "jira-client-id-without-secret-fails" "must be set together" "true"
assert_jira_no_writes "jira-client-id-without-secret-fails"

unset FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET
export JIRA_TOKEN="${SAVED_JIRA_TOKEN}"

# Restore GitHub forge and prove no Jira state leaked into it.
export FULLSEND_FORGE="github"
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
export GH_TOKEN="fake-token"
export ORG="test-org"
export PROJECT_NUMBER="1"
unset JIRA_TOKEN JIRA_USER_EMAIL FULLSEND_DIR JIRA_BASE_URL JIRA_API_URL

run_test "github-after-jira-smoke" "" 8

# --- Summary ---

if [[ ${FAILURES} -gt 0 ]]; then
  echo ""
  echo "${FAILURES} test(s) failed."
  exit 1
fi

echo ""
echo "All post-prioritize tests passed."
