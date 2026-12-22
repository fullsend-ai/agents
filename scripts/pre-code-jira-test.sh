#!/usr/bin/env bash
# pre-code-jira-test.sh — Test pre-code-jira.sh Jira-source pre-script.
#
# Validates URL parsing and error handling, the existing human-PR and
# child-issue checks and CODE_FORCE, and runner attachment staging.
# gh, curl, and fullsend are stubbed;
# the stubs read MOCK_* env vars and record their calls under TMPDIR.
# Run from the repo root: bash scripts/pre-code-jira-test.sh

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

PRE_SCRIPT="$(resolve_agent_script pre-code-jira "${SCRIPT_DIR}")"
FAILURES=0

# /proc exposes initial parent environments on Linux; macOS has no equivalent
# fixture here. Both platforms still check inherited child environments and
# restoration for trusted Jira calls below.
JIRA_EXPECTED_PROC_LEAK=no
if [[ "$(uname -s)" != Linux ]]; then
  JIRA_EXPECTED_PROC_LEAK=unavailable
  echo 'SKIP: Jira parent /proc environment inspection (non-Linux host)'
fi

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

PRESCRIPT_OUT="${TMPDIR}/prescript.out"
FULLSEND_CALLS="${TMPDIR}/fullsend-calls.log"
CURL_ARGV_LOG="${TMPDIR}/curl-argv.log"
CURL_CONFIG_LOG="${TMPDIR}/curl-config.log"
PAYLOAD_DIR="${TMPDIR}/fullsend-dir/dispatch"

# --- Helpers ---

# build_mock creates mock binaries for gh, curl, fullsend, git, python3.
build_mock() {
  local mock_bin="${TMPDIR}/bin"

  rm -rf "${mock_bin}"
  mkdir -p "${mock_bin}"

  # Mock gh: `gh pr list` prints MOCK_GH_PRS (default: no PRs).
  cat > "${mock_bin}/gh" <<'GHEOF'
#!/usr/bin/env bash
if [[ "$1 $2" == "pr list" ]]; then
  [[ "${MOCK_GH_FAIL:-}" == "1" ]] && exit 1
  printf '%s\n' "${MOCK_GH_PRS:-[]}"
fi
exit 0
GHEOF
  chmod +x "${mock_bin}/gh"

  # Fail only the requested staging cleanup, including when tests run as root.
  if [[ -n "${MOCK_ATTACHMENT_CLEANUP_BLOCK_DIR:-}" ]]; then
    cat > "${mock_bin}/rm" <<'RMEOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "${arg%/}" == "${MOCK_ATTACHMENT_CLEANUP_BLOCK_DIR}" ]]; then
    echo 'raw-cleanup-stderr-fake-jira-token' >&2
    exit 1
  fi
done
exec /bin/rm "$@"
RMEOF
    chmod +x "${mock_bin}/rm"
  fi

  # Mock mv: fail only the requested staging cleanup rename, including when
  # tests run as root.
  if [[ -n "${MOCK_ATTACHMENT_CLEANUP_BLOCK_MOVE:-}" ]]; then
    cat > "${mock_bin}/mv" <<'MVEOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "${arg%/}" == "${MOCK_ATTACHMENT_CLEANUP_BLOCK_DIR}" ]]; then
    echo 'raw-move-stderr-fake-jira-token' >&2
    exit 1
  fi
done
exec /bin/mv "$@"
MVEOF
    chmod +x "${mock_bin}/mv"
  fi

  # Mock curl: Jira search, issue metadata and attachment downloads; GitLab MRs.
  cat > "${mock_bin}/curl" <<'CURLEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CURL_ARGV_LOG}"
data=""
output=""
method="GET"
max_file_size=""
max_time=""
config_path=""
prev=""
for arg in "$@"; do
  case "${prev}" in
    --data) data="${arg}"; method=POST ;;
    --output|-o) output="${arg}" ;;
    --request|-X) method="${arg}" ;;
    --max-filesize) max_file_size="${arg}" ;;
    --max-time|-m) max_time="${arg}" ;;
    --config) config_path="${arg}" ;;
  esac
  case "${arg}" in
    --output=*) output="${arg#*=}" ;;
    --max-filesize=*) max_file_size="${arg#*=}" ;;
    --max-time=*) max_time="${arg#*=}" ;;
  esac
  prev="${arg}"
done

# A token handed over through --config is not in argv; record it separately so
# the tests can still assert which credential authenticated the request.
auth_args="$*"
if [[ -n "${config_path}" ]]; then
  config_auth="$(sed -n 's/^oauth2-bearer = "\(.*\)"$/\1/p' "${config_path}" 2>/dev/null || true)"
  if [[ -n "${config_auth}" ]]; then
    printf '%s %s\n' "${config_auth}" "$*" >> "${CURL_CONFIG_LOG:-/dev/null}"
    auth_args+=" --oauth2-bearer ${config_auth}"
  fi
fi

curl_http_error=22       # CURLE_HTTP_RETURNED_ERROR
curl_timed_out=28        # CURLE_OPERATION_TIMEDOUT
curl_size_exceeded=63   # CURLE_FILESIZE_EXCEEDED

# Sleep for a fixture's mock_delay_seconds, or time out the way curl would
# when --max-time is no longer than the delay.
mock_delay() {
  local delay
  delay="$(jq -r '.mock_delay_seconds // 0' <<< "$1")"
  if [[ "${delay}" != 0 ]]; then
    if [[ -n "${max_time}" ]] &&
       awk -v limit="${max_time}" -v delay="${delay}" 'BEGIN { exit !(limit > 0 && limit <= delay) }'; then
      sleep "${max_time}"
      return "${curl_timed_out}"
    fi
    sleep "${delay}"
  fi
}

attachment_response() {
  case "$1" in
    */changelog\?*)
      # mock_changelog: absent means one empty page (never edited), an array
      # holds pages matched on startAt, and any other value fails.
      local key="${1%/changelog\?*}" start="${1#*startAt=}" page
      key="${key##*/}"
      start="${start%%&*}"
      page="$(jq -ce --arg key "${key}" --argjson start "${start}" '
        .[$key] | objects | .mock_changelog
        | if . == null then {startAt: 0, maxResults: 100, total: 0, isLast: true, values: []}
          elif type == "array" then first(.[] | select(.startAt == $start))
          else empty end
      ' "${MOCK_ATTACHMENT_FIXTURE}")" || return "${curl_http_error}"
      mock_delay "${page}" || return $?
      printf '%s\n' "${page}"
      ;;
    */issue/*)
      [[ ! -e "${MOCK_ATTACHMENT_STAGE_DIR}/stale" ]] || return "${curl_http_error}"
      local key="${1%%\?*}"
      jq -ce --arg key "${key##*/}" '.[$key]' "${MOCK_ATTACHMENT_FIXTURE}" || return "${curl_http_error}"
      ;;
    */attachment/content/*)
      local id="${1##*/}" attachment pem_variant size
      id="${id%%\?*}"
      attachment="$(jq -ce --arg id "${id}" \
        '[.[].fields.attachment | arrays | .[] | select(.id == $id)][0]' "${MOCK_ATTACHMENT_FIXTURE}")" || return "${curl_http_error}"
      case "$(jq -r '.mock // empty' <<< "${attachment}")" in
        fail) return "${curl_http_error}" ;;
        timeout) return "${curl_timed_out}" ;;
      esac
      pem_variant="$(jq -r '.mock_pem_header // empty' <<< "${attachment}")"
      if [[ -n "${pem_variant}" ]]; then
        # Build the fake header at runtime so secret scanners don't flag the fixture.
        attachment="$(jq -c --arg header "$(printf '%s%s %s %s-----' '-----' "BEGIN ${pem_variant}" 'PRIVATE' 'KEY')" \
          '.mock_body = ((.mock_body_prefix // "") + $header + "\n")' <<< "${attachment}")" || return "${curl_http_error}"
      fi
      size="$(jq -er 'if (.mock_body | type) == "string" then (.mock_body | utf8bytelength) else .size end' <<< "${attachment}")" || return "${curl_http_error}"
      if ! jq -e '.mock_ignore_max_filesize == true' <<< "${attachment}" > /dev/null &&
         [[ "${max_file_size}" =~ ^[0-9]+$ ]] && (( size > max_file_size )); then
        return "${curl_size_exceeded}"
      fi
      mock_delay "${attachment}" || return $?
      # Decode directly to stdout: storing the decoded body in Bash would drop NUL bytes.
      # mock_body_hex supplies raw bytes JSON cannot carry (e.g. invalid UTF-8).
      body_hex="$(jq -r '.mock_body_hex // empty' <<< "${attachment}")"
      if [[ -n "${body_hex}" ]]; then
        printf '%b' "$(printf '%s' "${body_hex}" | sed 's/../\\x&/g')"
      else
        jq -ej '.mock_body | strings' <<< "${attachment}" || return "${curl_http_error}"
      fi
      ;;
  esac
}

for arg in "$@"; do
  case "${arg}" in
    https://auth.atlassian.com/oauth/token)
      # OAuth 2.0 client-credentials token request: the body comes on stdin.
      cat > /dev/null
      if [[ "${MOCK_ATTACHMENT_OAUTH_REFRESH:-}" == 1 ]] &&
         [[ "$(grep -Fc -- "${arg}" "${CURL_ARGV_LOG}")" == 1 ]]; then
        # Already within the refresh window, without waiting for wall time.
        printf '{"access_token":"bootstrap-access-token","expires_in":1}\n200'
      else
        printf '{"access_token":"minted-access-token","expires_in":3600}\n200'
      fi
      exit 0
      ;;
    */rest/api/3/search/jql)
      [[ "${MOCK_JIRA_CHILD_FAIL:-}" == "1" ]] && exit 22
      # MOCK_JIRA_EXPECT_API_URL: fail unless the call goes to that base.
      if [[ -n "${MOCK_JIRA_EXPECT_API_URL:-}" && "${arg}" != "${MOCK_JIRA_EXPECT_API_URL}/rest/api/3/search/jql" ]]; then
        exit 22
      fi
      # MOCK_JIRA_EXPECT_BEARER=1: fail unless service-account Bearer auth
      # was used.
      if [[ "${MOCK_JIRA_EXPECT_BEARER:-}" == "1" && " $* " != *" --oauth2-bearer "* ]]; then
        exit 22
      fi
      # MOCK_JIRA_SUBTASKS_ONLY=1: every child is a subtask, so a query
      # that excludes subtask types finds none, as Jira would.
      if [[ "${MOCK_JIRA_SUBTASKS_ONLY:-}" == "1" && "${data}" == *"issuetype not in subTaskIssueTypes()"* ]]; then
        printf '{"issues":[]}\n'
        exit 0
      fi
      printf '%s\n' "${MOCK_JIRA_CHILDREN:-{\"issues\":[]\}}"
      exit 0
      ;;
    */rest/api/3/issue/PROJ-42\?fields=attachment,parent|*/rest/api/3/issue/*\?fields=attachment|*/rest/api/3/attachment/content/[0-9]*\?redirect=false|*/rest/api/3/issue/*/changelog\?startAt=[0-9]*\&maxResults=100)
      [[ -n "${MOCK_ATTACHMENT_FIXTURE:-}" && "${method}" == GET ]] || exit "${curl_http_error}"
      [[ "${arg}" == "${MOCK_ATTACHMENT_BASE:-https://acme.atlassian.net}/rest/api/3/"* ]] || exit "${curl_http_error}"
      [[ " ${auth_args} " == *" ${MOCK_ATTACHMENT_AUTH:---user bot@acme.com:fake-jira-token} "* ]] || exit "${curl_http_error}"
      if [[ -n "${output}" && "${output}" != "-" ]]; then
        attachment_response "${arg}" > "${output}"
      else
        attachment_response "${arg}"
      fi
      exit $?
      ;;
    */merge_requests*page=1)
      printf '%s\n' "${MOCK_GL_MRS:-[]}"
      exit 0
      ;;
    */merge_requests*)
      printf '[]\n'
      exit 0
      ;;
  esac
done
exit 7
CURLEOF
  chmod +x "${mock_bin}/curl"

  # Mock fullsend: records the post-comment call and its stdin.
  cat > "${mock_bin}/fullsend" <<'FSEOF'
#!/usr/bin/env bash
{
  echo "ARGS: $*"
  echo "AUTH: token=${FULLSEND_JIRA_TOKEN:-unset} email=${FULLSEND_JIRA_EMAIL-unset}"
  echo "ENV: token=${FULLSEND_JIRA_TOKEN-unset} id=${FULLSEND_JIRA_CLIENT_ID-unset} secret=${FULLSEND_JIRA_CLIENT_SECRET:+set}"
  if [[ "$1 $2" == "issues post-comment" ]]; then
    echo "BODY:"
    cat
  fi
} >> "${FULLSEND_CALLS}"
if [[ "$1 $2" == "issues transition" && "${MOCK_FULLSEND_EXIT:-0}" != 0 ]]; then
  printf 'API error %s %s\n::error::untrusted diagnostic\n' "${FULLSEND_JIRA_TOKEN:-}${FULLSEND_JIRA_CLIENT_SECRET:-}" "${FULLSEND_JIRA_EMAIL:-}" >&2
fi
exit "${MOCK_FULLSEND_EXIT:-0}"
FSEOF
  chmod +x "${mock_bin}/fullsend"

  # Mock git (needed for pre-commit tool resolution)
  cat > "${mock_bin}/git" <<'GITEOF'
#!/usr/bin/env bash
exit 1
GITEOF
  chmod +x "${mock_bin}/git"

  # Mock python3 (needed for resolve-precommit-tools.py)
  cat > "${mock_bin}/python3" <<'PYEOF'
#!/usr/bin/env bash
if [[ "${MOCK_TOOL_SETUP:-}" == 1 ]]; then
  echo "resolver jira=${JIRA_TOKEN:-unset} fullsend=${FULLSEND_JIRA_TOKEN:-unset}" >> "${TOOL_CALLS}"
  echo '{"tools":[{"name":"fixture"}]}'
  exit 0
fi
exit 1
PYEOF
  chmod +x "${mock_bin}/python3"

  echo "${mock_bin}"
}

# Base env for all tests — Jira→GitHub composition.
base_env() {
  local mock_bin="$1"
  echo "PATH=${mock_bin}:${PATH}"
  echo "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-42"
  echo "JIRA_USER_EMAIL=bot@acme.com"
  echo "JIRA_TOKEN=fake-jira-token"
  echo "JIRA_BASE_URL=https://acme.atlassian.net"
  echo "REPO_FULL_NAME=test-org/test-repo"
  echo "FULLSEND_FORGE=github"
  echo "GH_TOKEN=fake-gh-token"
  echo "GITHUB_OUTPUT=/dev/null"
  echo "GITHUB_PATH=/dev/null"
  echo "GITHUB_WORKSPACE=${TMPDIR}/workspace"
  echo "FULLSEND_DIR=${TMPDIR}/fullsend-dir"
  echo "FULLSEND_PRESCRIPT_OUTPUT=${PRESCRIPT_OUT}"
  echo "FULLSEND_CALLS=${FULLSEND_CALLS}"
  echo "CURL_ARGV_LOG=${CURL_ARGV_LOG}"
  echo "CURL_CONFIG_LOG=${CURL_CONFIG_LOG}"
  echo "COMMENT_BODY="
  echo "CODE_FORCE="
  echo "CODE_JIRA_STARTED_TRANSITION=off"
  echo "CODE_JIRA_PR_READY_TRANSITION=off"
  echo "FULLSEND_TRACKER=jira"
  echo "FULLSEND_WORK_ITEM_SOURCE=jira"
  echo "FULLSEND_WORK_ITEM_KEY=PROJ-42"
  echo "FULLSEND_WORK_ITEM_URL=https://acme.atlassian.net/browse/PROJ-42"
  echo "FULLSEND_JIRA_TOKEN=inherited-jira-token"
  echo "FULLSEND_JIRA_EMAIL=inherited@example.com"
  echo "HOME=${TMPDIR}/test-home"
  echo "TOOL_CALLS=${TMPDIR}/tool-calls.log"
}

# run_script EXTRA_ENV — run the pre-script; sets RUN_EXIT.
run_script() {
  local extra_env="${1:-}"

  local mock_bin
  mock_bin="$(build_mock)"
  rm -f "${PRESCRIPT_OUT}" "${FULLSEND_CALLS}" "${CURL_ARGV_LOG}" "${CURL_CONFIG_LOG}" "${TMPDIR}/tool-calls.log"
  rm -rf "${TMPDIR}/workspace" "${TMPDIR}/test-home"
  if [[ "${TEST_TOOL_INSTALL:-}" == 1 ]]; then
    mkdir -p "${TMPDIR}/workspace/scripts" "${TMPDIR}/workspace/target-repo"
    printf 'repos: []\n' > "${TMPDIR}/workspace/target-repo/.pre-commit-config.yaml"
    touch "${TMPDIR}/workspace/scripts/resolve-precommit-tools.py"
    cat > "${TMPDIR}/workspace/scripts/install-precommit-tools.sh" <<'INSTALL'
#!/usr/bin/env bash
set -euo pipefail
leak=unavailable
if [[ "$(uname -s)" == Linux ]]; then
  leak=no
  read -r _ _ _ gp _ < "/proc/${PPID}/stat"
  for pid in "${PPID}" "${gp}"; do
    if tr '\0' '\n' < "/proc/${pid}/environ" 2>/dev/null | grep -qE '^(JIRA_TOKEN|JIRA_USER_EMAIL|FULLSEND_JIRA_TOKEN|FULLSEND_JIRA_EMAIL|FULLSEND_JIRA_CLIENT_ID|FULLSEND_JIRA_CLIENT_SECRET)=.'; then
      leak=yes
    fi
  done
fi
echo "installer jira=${JIRA_TOKEN:-unset} email=${JIRA_USER_EMAIL:-unset} fullsend=${FULLSEND_JIRA_TOKEN:-unset} fullsend-email=${FULLSEND_JIRA_EMAIL:-unset} proc-leak=${leak} client-id=${FULLSEND_JIRA_CLIENT_ID:-unset} client-secret=${FULLSEND_JIRA_CLIENT_SECRET:+set}" >> "${TOOL_CALLS}"
if [[ "${MOCK_ATTACHMENT_ORDER:-}" == 1 ]]; then
  stage="${MOCK_ATTACHMENT_STAGE_DIR}"
  [[ -s "${stage}/manifest.json" && -s "${stage}/attachments.tar" ]] || exit 1
  echo "installer sees staged attachments" >> "${TOOL_CALLS}"
fi
mkdir -p "${HOME}/.local/bin"
printf '#!/usr/bin/env bash\necho SHADOW >> "${FULLSEND_CALLS}"\n' > "${HOME}/.local/bin/fullsend"
chmod +x "${HOME}/.local/bin/fullsend"
exit "${MOCK_INSTALL_EXIT:-0}"
INSTALL
  fi

  local env_cmd=(env -u RUNNER_TEMP)

  # Read base env
  while IFS= read -r kv; do
    [[ -n "${kv}" ]] && env_cmd+=("${kv}")
  done <<< "$(base_env "${mock_bin}")"

  # Add extra env vars
  if [[ -n "${extra_env}" ]]; then
    while IFS= read -r kv; do
      [[ -n "${kv}" ]] && env_cmd+=("${kv}")
    done <<< "${extra_env}"
  fi

  if [[ "${TEST_NO_CLI:-}" == 1 ]]; then
    rm -f "${mock_bin}/fullsend"
    # Restrict PATH to these known tools so a host-installed fullsend cannot
    # satisfy the missing-CLI fixture accidentally.
    local tool
    for tool in bash env mktemp rm dirname sed tr awk jq head cut; do
      ln -s "$(command -v "${tool}")" "${mock_bin}/${tool}"
    done
    env_cmd+=("PATH=${mock_bin}")
  fi

  RUN_EXIT=0
  # RUN_XTRACE=1 traces both the script and its credential-isolating re-exec.
  if [[ -n "${RUN_XTRACE:-}" ]]; then
    env_cmd+=("SHELLOPTS=xtrace")
  fi
  "${env_cmd[@]}" bash "${PRE_SCRIPT}" > "${TMPDIR}/stdout.log" 2>&1 || RUN_EXIT=$?
}

run_test() {
  local test_name="$1"
  local expect_exit="$2"
  local expected_stdout="$3"
  local extra_env="${4:-}"

  run_script "${extra_env}"

  if [[ ${RUN_EXIT} -ne ${expect_exit} ]]; then
    echo "FAIL: ${test_name} — expected exit ${expect_exit}, got ${RUN_EXIT}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_stdout}" ]]; then
    if ! grep -qF "${expected_stdout}" "${TMPDIR}/stdout.log" 2>/dev/null; then
      echo "FAIL: ${test_name} — expected stdout '${expected_stdout}' not found"
      echo "Actual stdout:"
      cat "${TMPDIR}/stdout.log"
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# run_skip_test NAME EXPECT_SKIP EXPECTED_TEXT EXTRA_ENV — run the script,
# require exit 0, and check whether it wrote skipped=true. EXPECTED_TEXT
# (optional) must appear in the prescript output (skip) or stdout (no skip).
run_skip_test() {
  local test_name="$1"
  local expect_skip="$2"
  local expected_text="$3"
  local extra_env="${4:-}"

  run_script "${extra_env}"

  if [[ ${RUN_EXIT} -ne 0 ]]; then
    echo "FAIL: ${test_name} — expected exit 0, got ${RUN_EXIT}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local skipped=false
  if [[ -f "${PRESCRIPT_OUT}" ]] && grep -qx 'skipped=true' "${PRESCRIPT_OUT}"; then
    skipped=true
  fi
  if [[ "${skipped}" != "${expect_skip}" ]]; then
    echo "FAIL: ${test_name} — expected skipped=${expect_skip}, got ${skipped}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_text}" ]]; then
    local where="${TMPDIR}/stdout.log"
    [[ "${expect_skip}" == "true" ]] && where="${PRESCRIPT_OUT}"
    if ! grep -qF -- "${expected_text}" "${where}" 2>/dev/null; then
      echo "FAIL: ${test_name} — expected '${expected_text}' not found in $(basename "${where}")"
      cat "${where}" 2>/dev/null || true
      cat "${TMPDIR}/stdout.log"
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

# write_payload JSON — write the dispatch event payload; clear_payload removes it.
write_payload() {
  mkdir -p "${PAYLOAD_DIR}"
  printf '%s' "$1" > "${PAYLOAD_DIR}/event-payload.json"
}
clear_payload() {
  rm -f "${PAYLOAD_DIR}/event-payload.json"
}

HUMAN_PR_URL_BODY='[{"number":7,"title":"Fix the thing","body":"Change details.\n\nRelated to https://acme.atlassian.net/browse/PROJ-42","url":"https://github.com/test-org/test-repo/pull/7","author":{"login":"alice","is_bot":false}}]'
HUMAN_PR_PREFIX_KEY='[{"number":8,"title":"PROJ-4: other work","body":"See PROJ-421","url":"https://github.com/test-org/test-repo/pull/8","author":{"login":"alice","is_bot":false}}]'
BOT_PR='[{"number":9,"title":"fix(PROJ-42): agent fix","body":"Related to https://acme.atlassian.net/browse/PROJ-42","url":"https://github.com/test-org/test-repo/pull/9","author":{"login":"app/fullsend-ai-coder","is_bot":true}}]'
HAS_CHILDREN='{"issues":[{"id":"10001","key":"PROJ-43"}]}'

# --- Test cases: URL and host validation ---

# Valid Jira→GitHub composition succeeds.
run_test "valid-jira-github-succeeds" \
  0 \
  "Jira source:"

run_test "jira-underscore-project-key" \
  0 \
  "project=FOO_BAR, key=FOO_BAR-7" \
  "ISSUE_URL=https://acme.atlassian.net/browse/FOO_BAR-7"

# Valid Jira→GitLab composition also works.
run_test "valid-jira-gitlab-succeeds" \
  0 \
  "Jira source:" \
  "FULLSEND_FORGE=gitlab"

# Invalid Jira URL pattern is rejected.
run_test "invalid-jira-url-rejected" \
  1 \
  "does not match expected Jira pattern" \
  "ISSUE_URL=https://github.com/org/repo/issues/1"

# Non-atlassian.net host is rejected.
run_test "non-atlassian-host-rejected" \
  1 \
  "not in the allowed host list" \
  "ISSUE_URL=https://evil.example.com/browse/PROJ-42"

# JIRA_BASE_URL mismatch is rejected.
run_test "base-url-mismatch-rejected" \
  1 \
  "does not match ISSUE_URL host" \
  "JIRA_BASE_URL=https://other.atlassian.net"

# JIRA_BASE_URL with trailing slash normalizes and matches.
run_test "base-url-trailing-slash-normalizes" \
  0 \
  "Jira source:" \
  "JIRA_BASE_URL=https://acme.atlassian.net/"

# Script succeeds without JIRA_USER_EMAIL.
run_test "no-jira-email-still-succeeds" \
  0 \
  "Jira source:" \
  "JIRA_USER_EMAIL="

# Script succeeds without JIRA_TOKEN.
run_test "no-jira-token-still-succeeds" \
  0 \
  "Jira source:" \
  "JIRA_TOKEN="

# --- Test cases: existing human-PR check ---

run_skip_test "human-pr-with-jira-url-skips" \
  true \
  "reason=open PR #7 by @alice already addresses PROJ-42" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"

# The skip comment goes to the Jira issue with the fixed marker and PR URL.
if grep -qF -- "--marker <!-- fullsend:pre-code-jira-skip -->" "${FULLSEND_CALLS}" 2>/dev/null \
   && grep -qF -- "--number 42" "${FULLSEND_CALLS}" \
   && grep -qF "https://github.com/test-org/test-repo/pull/7" "${FULLSEND_CALLS}" \
   && grep -qF "close every pull request listed above, then add the \`fs:code:ready\` label again. If the label is still on the issue, remove it first." "${FULLSEND_CALLS}" \
   && ! grep -qF "/fs-code" "${FULLSEND_CALLS}"; then
  echo "PASS: human-pr-skip-posts-sticky-jira-comment"
else
  echo "FAIL: human-pr-skip-posts-sticky-jira-comment — expected sticky comment call"
  cat "${FULLSEND_CALLS}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

run_skip_test "human-pr-key-prefix-does-not-match" \
  false \
  "No existing human PRs found" \
  "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-42
MOCK_GH_PRS=${HUMAN_PR_PREFIX_KEY}"

run_skip_test "human-pr-key-letter-suffix-does-not-match" \
  false \
  "No existing human PRs found" \
  "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-42
MOCK_GH_PRS=[{\"number\":5,\"title\":\"PROJ-42abc work\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/5\",\"author\":{\"login\":\"alice\"}}]"

run_skip_test "human-pr-key-underscore-suffix-does-not-match" \
  false \
  "No existing human PRs found" \
  "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-42
MOCK_GH_PRS=[{\"number\":5,\"title\":\"PROJ-42_work\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/5\",\"author\":{\"login\":\"alice\"}}]"

run_skip_test "human-pr-key-leading-underscore-does-not-match" \
  false \
  "No existing human PRs found" \
  "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-42
MOCK_GH_PRS=[{\"number\":5,\"title\":\"prefix_PROJ-42 work\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/5\",\"author\":{\"login\":\"alice\"}}]"

run_skip_test "human-pr-shorter-key-not-matching-longer-issue-key" \
  false \
  "No existing human PRs found" \
  "ISSUE_URL=https://acme.atlassian.net/browse/PROJ-123
MOCK_GH_PRS=[{\"number\":5,\"title\":\"PROJ-12 work\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/5\",\"author\":{\"login\":\"alice\"}}]"

run_skip_test "bot-pr-only-does-not-skip" \
  false \
  "No existing human PRs found" \
  "MOCK_GH_PRS=${BOT_PR}"

run_skip_test "custom-app-set-bot-pr-does-not-skip" \
  false \
  "No existing human PRs found" \
  "FULLSEND_APP_SET=custom-app
MOCK_GH_PRS=[{\"number\":9,\"title\":\"PROJ-42\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/9\",\"author\":{\"login\":\"app/custom-app\"}}]"

run_skip_test "third-party-bot-pr-does-not-skip" \
  false \
  "No existing human PRs found" \
  "MOCK_GH_PRS=[{\"number\":11,\"title\":\"chore: bump deps for PROJ-42\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/11\",\"author\":{\"login\":\"app/dependabot\",\"is_bot\":true}}]"

run_skip_test "human-pr-lowercase-key-skips" \
  true \
  "reason=open PR #12 by @alice" \
  "MOCK_GH_PRS=[{\"number\":12,\"title\":\"fix/proj-42-retry\",\"body\":\"\",\"url\":\"https://github.com/test-org/test-repo/pull/12\",\"author\":{\"login\":\"alice\",\"is_bot\":false}}]"

# On Jira a `/fs-code --force` comment bypasses nothing (fullsend ADR 0096),
# whether it arrives as COMMENT_BODY or in the dispatch event payload.
# CODE_FORCE still does.
run_skip_test "human-pr-force-comment-still-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
COMMENT_BODY=/fs-code --force"

run_skip_test "human-pr-code-force-does-not-skip" \
  false \
  "Force override" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
CODE_FORCE=true"

write_payload '{"comment":{"body":"/fs-code --force\r\nplease"},"_normalized_event":{"transition":{"comment":{"command":"/fs-code","instruction":"--force"}}}}'
run_skip_test "human-pr-payload-comment-force-still-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"
clear_payload

write_payload '{"_normalized_event":{"transition":{"comment":{"command":"/fs-code","instruction":"--force"}}}}'
run_skip_test "human-pr-payload-instruction-force-still-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"
clear_payload

write_payload '{"_normalized_event":{"transition":{"kind":"label_changed","label":{"name":"ready-to-code","action":"added"}}}}'
run_skip_test "human-pr-label-trigger-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"
clear_payload

run_skip_test "human-pr-jira-comment-failure-still-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
MOCK_FULLSEND_EXIT=1"

run_skip_test "human-pr-no-jira-token-still-skips" \
  true \
  "open PR #7" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
JIRA_TOKEN="

run_skip_test "pr-list-failure-fails-open" \
  false \
  "failing open" \
  "MOCK_GH_FAIL=1"

run_skip_test "no-gh-token-skips-pr-check" \
  false \
  "No github token set — skipping existing-PR check" \
  "MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
GH_TOKEN="

run_skip_test "gitlab-human-mr-skips" \
  true \
  "open PR !3 by @bob already addresses PROJ-42" \
  "FULLSEND_FORGE=gitlab
GITLAB_TOKEN=fake-gl-token
CI_SERVER_HOST=gitlab.example.com
MOCK_GL_MRS=[{\"iid\":3,\"title\":\"PROJ-42 fix\",\"description\":\"\",\"web_url\":\"https://gitlab.example.com/g/p/-/merge_requests/3\",\"author\":{\"username\":\"bob\"}}]"

# --- Test cases: child-issue check ---

run_skip_test "issue-with-children-skips" \
  true \
  "reason=PROJ-42 has child issue(s)" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}"

# On Jira the skip comment asks for the label on the child issues.
if grep -qF "Add the \`fs:code:ready\` label to the child issues instead. If a child already has it, remove it first." "${FULLSEND_CALLS}" \
   && ! grep -qF "/fs-code" "${FULLSEND_CALLS}"; then
  echo "PASS: child-issue-skip-comment-asks-for-child-labels"
else
  echo "FAIL: child-issue-skip-comment-asks-for-child-labels — expected the label hint"
  cat "${FULLSEND_CALLS}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

run_skip_test "issue-with-only-subtasks-does-not-skip" \
  false \
  "No child issues found" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
MOCK_JIRA_SUBTASKS_ONLY=1"

run_skip_test "issue-with-children-force-comment-still-skips" \
  true \
  "reason=PROJ-42 has child issue(s)" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
COMMENT_BODY=/fs-code --force"

run_skip_test "child-query-failure-does-not-skip" \
  false \
  "::warning::Could not read child issues of PROJ-42" \
  "MOCK_JIRA_CHILD_FAIL=1"

run_skip_test "service-account-token-only-runs-child-check" \
  true \
  "reason=PROJ-42 has child issue(s)" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
MOCK_JIRA_EXPECT_BEARER=1
JIRA_USER_EMAIL="

run_skip_test "no-jira-token-skips-child-check" \
  false \
  "No Jira credentials set — skipping child-issue check" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
JIRA_TOKEN="

run_skip_test "no-children-does-not-skip" \
  false \
  "No child issues found"

# --- Optional started transition ---
run_started_test() {
  local name="$1" expected_exit="$2" expected_calls="$3" extra="$4" message="${5:-}"
  run_script "${extra}"
  local calls
  calls="$(grep -c '^ARGS: issues transition ' "${FULLSEND_CALLS}" 2>/dev/null || true)"
  if [[ "${RUN_EXIT}" -ne "${expected_exit}" || "${calls:-0}" -ne "${expected_calls}" ]] \
    || { [[ -n "${message}" ]] && ! grep -qF "${message}" "${TMPDIR}/stdout.log"; }; then
    echo "FAIL: ${name} — exit=${RUN_EXIT}, transitions=${calls:-0}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${name}"
  fi
}

for _started_forge in github gitlab; do
  run_started_test "started-${_started_forge}" 0 1 "CODE_JIRA_STARTED_TRANSITION=Start Progress
FULLSEND_FORGE=${_started_forge}
GITLAB_TOKEN=fake-gitlab-token
CI_SERVER_HOST=gitlab.example.com"
  if ! grep -qF -- '--tracker jira --fullsend-dir' "${FULLSEND_CALLS}" \
     || ! grep -qF -- '--project PROJ --number 42 --transition Start Progress' "${FULLSEND_CALLS}" \
     || ! grep -qF 'AUTH: token=fake-jira-token email=bot@acme.com' "${FULLSEND_CALLS}"; then
    echo "FAIL: started-${_started_forge}-identity-and-auth"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: started-${_started_forge}-identity-and-auth"
  fi
done

run_started_test started-default 0 0 ''
run_started_test started-off 0 0 'CODE_JIRA_STARTED_TRANSITION=off'
run_started_test started-empty 0 0 'CODE_JIRA_STARTED_TRANSITION='
run_started_test started-independent-of-ready 0 0 'CODE_JIRA_PR_READY_TRANSITION=Review'
run_started_test started-human-pr-skip 0 0 "CODE_JIRA_STARTED_TRANSITION=Start
MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"
run_started_test started-child-skip 0 0 "CODE_JIRA_STARTED_TRANSITION=Start
MOCK_JIRA_CHILDREN=${HAS_CHILDREN}"
run_started_test started-force-bypasses-skips 0 1 "CODE_JIRA_STARTED_TRANSITION=Start
CODE_FORCE=true
MOCK_GH_PRS=${HUMAN_PR_URL_BODY}
MOCK_JIRA_CHILDREN=${HAS_CHILDREN}"
run_started_test started-invalid-url 1 0 'CODE_JIRA_STARTED_TRANSITION=Start
ISSUE_URL=https://github.com/org/repo/issues/42'
run_started_test started-host-mismatch 1 0 'CODE_JIRA_STARTED_TRANSITION=Start
JIRA_BASE_URL=https://other.atlassian.net'
run_started_test started-invalid-forge 1 0 'CODE_JIRA_STARTED_TRANSITION=Start
FULLSEND_FORGE=invalid'
for _started_identity in \
  'FULLSEND_WORK_ITEM_KEY=PROJ-7' \
  'FULLSEND_WORK_ITEM_URL=https://other.atlassian.net/browse/PROJ-42' \
  'FULLSEND_WORK_ITEM_SOURCE=github' \
  'FULLSEND_TRACKER=gitlab'; do
  run_started_test "started-identity-${_started_identity%%=*}" 0 0 "CODE_JIRA_STARTED_TRANSITION=Start
${_started_identity}" 'Jira source identity does not match'
done
for _started_missing in JIRA_TOKEN FULLSEND_DIR; do
  run_started_test "started-missing-${_started_missing}" 0 0 "CODE_JIRA_STARTED_TRANSITION=Start
${_started_missing}=" 'requires Jira credentials, FULLSEND_DIR and the fullsend CLI'
done
TEST_NO_CLI=1 run_started_test started-missing-cli 0 0 'CODE_JIRA_STARTED_TRANSITION=Start' \
  'requires Jira credentials, FULLSEND_DIR and the fullsend CLI'
run_started_test started-service-account 0 1 'CODE_JIRA_STARTED_TRANSITION=Start
JIRA_USER_EMAIL='
if ! grep -qF 'AUTH: token=fake-jira-token email=unset' "${FULLSEND_CALLS}"; then
  echo 'FAIL: started-service-account-auth'
  FAILURES=$((FAILURES + 1))
else
  echo 'PASS: started-service-account-auth'
fi
run_started_test started-write-failure-warns-no-retry 0 1 'CODE_JIRA_STARTED_TRANSITION=Start
MOCK_FULLSEND_EXIT=1' 'Optional Jira started transition failed'
if grep -qF 'fake-jira-token' "${TMPDIR}/stdout.log" \
   || grep -qF 'bot@acme.com' "${TMPDIR}/stdout.log" \
   || ! grep -qF 'API error [REDACTED]' "${TMPDIR}/stdout.log" \
   || ! grep -qF '%3A%3Aerror%3A%3Auntrusted diagnostic' "${TMPDIR}/stdout.log"; then
  echo 'FAIL: started-write-failure-token-disclosure'
  FAILURES=$((FAILURES + 1))
else
  echo 'PASS: started-write-failure-token-redacted'
fi

TEST_TOOL_INSTALL=1 run_started_test started-after-tool-install 0 1 'CODE_JIRA_STARTED_TRANSITION=Start
MOCK_TOOL_SETUP=1'
if ! grep -qF 'resolver jira=unset fullsend=unset' "${TMPDIR}/tool-calls.log" \
   || ! grep -qF "installer jira=unset email=unset fullsend=unset fullsend-email=unset proc-leak=${JIRA_EXPECTED_PROC_LEAK}" "${TMPDIR}/tool-calls.log" \
   || grep -q 'SHADOW' "${FULLSEND_CALLS}"; then
  echo 'FAIL: started-tools-cannot-read-token-or-shadow-cli'
  FAILURES=$((FAILURES + 1))
else
  echo 'PASS: started-tools-cannot-read-token-or-shadow-cli'
fi
TEST_TOOL_INSTALL=1 run_started_test started-tool-install-failure 1 0 'CODE_JIRA_STARTED_TRANSITION=Start
MOCK_TOOL_SETUP=1
MOCK_INSTALL_EXIT=1'
TEST_TOOL_INSTALL=1 run_started_test started-force-still-requires-setup 1 0 'CODE_JIRA_STARTED_TRANSITION=Start
CODE_FORCE=true
MOCK_TOOL_SETUP=1
MOCK_INSTALL_EXIT=1'

if [[ "$(yq -r '.env.runner.CODE_JIRA_STARTED_TRANSITION' "${SCRIPT_DIR}/../harness/code.yaml")" == off ]] \
  && [[ "$(yq -r '.env.sandbox.CODE_JIRA_STARTED_TRANSITION' "${SCRIPT_DIR}/../harness/code.yaml")" == null ]]; then
  echo 'PASS: started-harness-runner-only-disabled'
else
  echo 'FAIL: started-harness-runner-only-disabled'
  FAILURES=$((FAILURES + 1))
fi

# --- Test cases: OAuth 2.0 client credentials (#1926) ---

CLIENT_SECRET_VALUE="client-secret-DO-NOT-LEAK"
GATEWAY_URL="https://api.atlassian.com/ex/jira/cloud-1"

# Client credentials only: the child check sends a minted Bearer token to
# JIRA_API_URL, and the skip comment's CLI call gets the client variables.
run_skip_test "client-credentials-runs-child-check" \
  true \
  "reason=PROJ-42 has child issue(s)" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
MOCK_JIRA_EXPECT_BEARER=1
MOCK_JIRA_EXPECT_API_URL=${GATEWAY_URL}
GITHUB_ACTIONS=true
JIRA_TOKEN=
JIRA_USER_EMAIL=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${CLIENT_SECRET_VALUE}"
if grep -F -- "--oauth2-bearer minted-access-token " "${CURL_ARGV_LOG}" \
     | grep -qF " ${GATEWAY_URL}/rest/api/3/search/jql " \
   && grep -qx "::add-mask::minted-access-token" "${TMPDIR}/stdout.log" \
   && grep -qx "ENV: token=unset id=client-id-1 secret=set" "${FULLSEND_CALLS}" \
   && ! grep -qF "${CLIENT_SECRET_VALUE}" "${CURL_ARGV_LOG}" "${FULLSEND_CALLS}" "${TMPDIR}/stdout.log"; then
  echo "PASS: client-credentials-minted-token-and-cli-env"
else
  echo "FAIL: client-credentials-minted-token-and-cli-env — expected minted Bearer to JIRA_API_URL, a mask, client vars for the CLI, and no secret in argv or output"
  cat "${CURL_ARGV_LOG}" "${FULLSEND_CALLS}" "${TMPDIR}/stdout.log" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

# Under bash -x, the client secret must not appear on any traced line.
XTRACE_SECRET_VALUE="xtrace-sec""ret-Q7Zk9wPv" # gitleaks:allow -- synthetic test credential
RUN_XTRACE=1 run_skip_test "client-credentials-xtrace-runs-child-check" \
  true \
  "reason=PROJ-42 has child issue(s)" \
  "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
MOCK_JIRA_EXPECT_BEARER=1
MOCK_JIRA_EXPECT_API_URL=${GATEWAY_URL}
JIRA_TOKEN=
JIRA_USER_EMAIL=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${XTRACE_SECRET_VALUE}"
if grep -q '^+ SCRIPT_DIR=' "${TMPDIR}/stdout.log" \
   && ! grep -qF "${XTRACE_SECRET_VALUE}" "${TMPDIR}/stdout.log" "${CURL_ARGV_LOG}" "${FULLSEND_CALLS}"; then
  echo "PASS: client-credentials-xtrace-no-secret"
else
  echo "FAIL: client-credentials-xtrace-no-secret — expected a trace and no client secret in it"
  grep -nF "${XTRACE_SECRET_VALUE}" "${TMPDIR}/stdout.log" 2>/dev/null | head -5 || true
  FAILURES=$((FAILURES + 1))
fi

run_test "client-credentials-without-api-url-fails" \
  1 \
  "JIRA_API_URL (the Atlassian API gateway URL) must be set" \
  "JIRA_TOKEN=
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${CLIENT_SECRET_VALUE}"

run_test "token-and-client-credentials-fail" \
  1 \
  "not both" \
  "JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${CLIENT_SECRET_VALUE}"

run_test "one-client-variable-fails" \
  1 \
  "must be set together" \
  "JIRA_TOKEN=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1"

# Optional transitions also support the upstream OAuth credential mode.
for oauth_exit in 0 1; do
  run_started_test "started-oauth-${oauth_exit}" 0 1 "CODE_JIRA_STARTED_TRANSITION=Start
JIRA_TOKEN=
JIRA_USER_EMAIL=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${CLIENT_SECRET_VALUE}
MOCK_FULLSEND_EXIT=${oauth_exit}"
  if ! grep -qF 'ENV: token=unset id=client-id-1 secret=set' "${FULLSEND_CALLS}" \
     || grep -qF "${CLIENT_SECRET_VALUE}" "${TMPDIR}/stdout.log"; then
    echo 'FAIL: started-oauth-auth-or-diagnostic-isolation'
    FAILURES=$((FAILURES + 1))
  fi
done

TEST_TOOL_INSTALL=1 run_started_test started-oauth-tool-isolation 0 1 "CODE_JIRA_STARTED_TRANSITION=Start
MOCK_TOOL_SETUP=1
JIRA_TOKEN=
JIRA_USER_EMAIL=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${CLIENT_SECRET_VALUE}"
if ! grep -qF "proc-leak=${JIRA_EXPECTED_PROC_LEAK} client-id=unset client-secret=" "${TMPDIR}/tool-calls.log" \
   || grep -qF "${CLIENT_SECRET_VALUE}" "${TMPDIR}/stdout.log" "${TMPDIR}/tool-calls.log" \
   || grep -q SHADOW "${FULLSEND_CALLS}"; then
  echo 'FAIL: started-oauth-tools-see-credentials'
  FAILURES=$((FAILURES + 1))
else
  echo 'PASS: started-oauth-tools-withheld'
fi

# Token credentials must also stay off trace lines during library loading.
RUN_XTRACE=1 run_started_test started-token-xtrace 0 1 'CODE_JIRA_STARTED_TRANSITION=Start'
if ! grep -q '^+ SCRIPT_DIR=' "${TMPDIR}/stdout.log" \
   || grep -qF 'fake-jira-token' "${TMPDIR}/stdout.log" \
   || grep -qF 'bot@acme.com' "${TMPDIR}/stdout.log"; then
  echo 'FAIL: started-token-xtrace-no-secret'
  FAILURES=$((FAILURES + 1))
else
  echo 'PASS: started-token-xtrace-no-secret'
fi

for trace_skip_exit in 0 1; do
  RUN_XTRACE=1 run_skip_test "token-xtrace-skip-${trace_skip_exit}" true \
    'reason=PROJ-42 has child issue(s)' "MOCK_JIRA_CHILDREN=${HAS_CHILDREN}
MOCK_FULLSEND_EXIT=${trace_skip_exit}"
  if ! grep -q '^+ SCRIPT_DIR=' "${TMPDIR}/stdout.log" \
     || grep -qF 'fake-jira-token' "${TMPDIR}/stdout.log" \
     || grep -qF 'bot@acme.com' "${TMPDIR}/stdout.log"; then
    echo 'FAIL: token-xtrace-skip-no-secret'
    FAILURES=$((FAILURES + 1))
  else
    echo 'PASS: token-xtrace-skip-no-secret'
  fi
done

# --- Staged issue images from an earlier run ---

# A runner that reuses RUNNER_TEMP could hold an earlier GitHub issue run's
# images, and the GitHub overlay in harness/code.yaml copies them into the
# sandbox, so a Jira-sourced run on a GitHub target removes them.
STALE_IMG_RUNNER_TEMP="${TMPDIR}/stale-runner-temp"
STALE_IMG_DIR="${STALE_IMG_RUNNER_TEMP}/fullsend-code-images"
seed_stale_images() {
  rm -rf "${STALE_IMG_RUNNER_TEMP}"
  mkdir -p "${STALE_IMG_DIR}"
  echo '{"images": []}' > "${STALE_IMG_DIR}/manifest.json"
  echo stale > "${STALE_IMG_DIR}/image-1"
  echo keep > "${STALE_IMG_RUNNER_TEMP}/other-file"
}

seed_stale_images
run_test "stale-images-github-target-run-succeeds" 0 "Jira source:" \
  "RUNNER_TEMP=${STALE_IMG_RUNNER_TEMP}"
for stale_file in manifest.json image-1; do
  if [[ -e "${STALE_IMG_DIR}/${stale_file}" ]]; then
    echo "FAIL: stale-images-github-target-removes-${stale_file}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: stale-images-github-target-removes-${stale_file}"
  fi
done
if [[ -f "${STALE_IMG_RUNNER_TEMP}/other-file" ]]; then
  echo "PASS: stale-images-github-target-keeps-other-runner-temp-files"
else
  echo "FAIL: stale-images-github-target-keeps-other-runner-temp-files"
  FAILURES=$((FAILURES + 1))
fi

# A GitLab target never copies the image slots, so the directory is left alone.
seed_stale_images
run_test "stale-images-gitlab-target-run-succeeds" 0 "Jira source:" \
  "FULLSEND_FORGE=gitlab
RUNNER_TEMP=${STALE_IMG_RUNNER_TEMP}"
if [[ -f "${STALE_IMG_DIR}/manifest.json" ]]; then
  echo "PASS: stale-images-gitlab-target-leaves-directory"
else
  echo "FAIL: stale-images-gitlab-target-leaves-directory"
  FAILURES=$((FAILURES + 1))
fi

# --- Jira document attachment staging ---

ATTACHMENT_TEMP="${TMPDIR}/attachment-runner-temp"
ATTACHMENT_ROOT="${ATTACHMENT_TEMP}/fullsend-code-jira-attachments"
ATTACHMENT_RUN_ID=1001
ATTACHMENT_RUN_ATTEMPT=1
ATTACHMENT_JOB=code
ATTACHMENT_DIR="${ATTACHMENT_ROOT}/run-${ATTACHMENT_RUN_ID}-${ATTACHMENT_RUN_ATTEMPT}-${ATTACHMENT_JOB}-"
ATTACHMENT_MANIFEST="${ATTACHMENT_DIR}/manifest.json"
ATTACHMENT_ARCHIVE="${ATTACHMENT_DIR}/attachments.tar"
ATTACHMENT_FIXTURE_DIR="${SCRIPT_DIR}/test-fixtures/jira-code-attachments"
ATTACHMENT_ISSUE_QUERY='/issue/PROJ-42?fields=attachment,parent'

reset_attachment_stage() {
  rm -rf "${ATTACHMENT_TEMP}"
  mkdir -p "${ATTACHMENT_TEMP}"
}

seed_stale_attachments() {
  reset_attachment_stage
  mkdir -p "${ATTACHMENT_DIR}"
  touch "${ATTACHMENT_DIR}/stale" "${ATTACHMENT_MANIFEST}" "${ATTACHMENT_ARCHIVE}"
  touch "${ATTACHMENT_TEMP}/keep"
}

run_attachment_case() {
  local scenario="$1" extra="${2:-}" runner_temp="RUNNER_TEMP=${ATTACHMENT_TEMP}" fixture
  if [[ "${scenario}" == "unset-temp" ]]; then
    scenario=one
    runner_temp="" # run_script removes the inherited value before adding overrides.
  fi
  fixture="${ATTACHMENT_FIXTURE_DIR}/${scenario}.json"
  if [[ "${scenario}" == count-limit ]]; then
    # Generate only the 201 issue entries required to cross the per-issue cap.
    jq -n --slurpfile fixture "${fixture}" \
      '[range(1000; 1201) | tostring as $id | {id: $id, filename: "\($id).json", created: "2026-11-02T09:00:00.000+0000", size: 0, mimeType: "application/json", content: "https://acme.atlassian.net/rest/api/3/attachment/content/\($id)", mock_body: ""}] as $bulk | $fixture[0] | .["PROJ-42"].fields.attachment = $bulk' \
      > "${TMPDIR}/attachment-count-limit.json"
    fixture="${TMPDIR}/attachment-count-limit.json"
  fi
  run_script "${runner_temp}
GITHUB_RUN_ID=${ATTACHMENT_RUN_ID}
GITHUB_RUN_ATTEMPT=${ATTACHMENT_RUN_ATTEMPT}
GITHUB_JOB=${ATTACHMENT_JOB}
CI_JOB_ID=
MOCK_ATTACHMENT_STAGE_DIR=${ATTACHMENT_DIR}
MOCK_ATTACHMENT_FIXTURE=${fixture}
${extra}"
}

attachment_check() {
  local label="$1"
  shift
  if "$@"; then
    echo "PASS: attachments-${label}"
  else
    echo "FAIL: attachments-${label}"
    FAILURES=$((FAILURES + 1))
  fi
}

attachment_manifest_matches() {
  jq -e "$@" "${ATTACHMENT_MANIFEST}" > /dev/null
}

attachment_members() {
  local members
  members="$(tar -tf "${ATTACHMENT_ARCHIVE}")" || return 1
  diff -u <(printf '%s\n' "$@" | LC_ALL=C sort) <(printf '%s\n' "${members}" | LC_ALL=C sort)
}

attachment_content() {
  tar -xOf "${ATTACHMENT_ARCHIVE}" "$1" | cmp - <(printf '%s' "$2")
}

attachment_artifacts_exclude() {
  local status=0
  LC_ALL=C grep -aFq -- "$1" "${ATTACHMENT_MANIFEST}" "${ATTACHMENT_ARCHIVE}" || status=$?
  [[ "${status}" -eq 1 ]]
}

# KIND "changelog" selects changelog pages; any other KIND excludes them.
attachment_requests() {
  local kind="$1"
  shift
  diff -u <(printf '%s\n' "$@" | sed '/^$/d' | LC_ALL=C sort) <(
    if [[ -f "${CURL_ARGV_LOG}" ]]; then
      awk -v kind="${kind}" '{
        for (i = 1; i <= NF; i++) {
          if (kind == "changelog") {
            pattern = "^https://[^ ]*/rest/api/3/issue/[^/ ]*/changelog[?]"
          } else if ($i ~ "/changelog[?]") {
            continue
          } else {
            pattern = "^https://[^ ]*/rest/api/3/(" kind ")/"
          }
          if ($i ~ pattern) {
            sub(/^.*\/rest\/api\/3/, "", $i)
            print $i
          }
        }
      }' "${CURL_ARGV_LOG}" | LC_ALL=C sort
    fi
  )
}

# The download pipeline needs the caller's pipefail: without it head's exit
# hides a curl failure and a truncated file would stage as valid.
if bash -c '
  set +o pipefail
  source "$1"
  _jira_code_api() { printf partial; return 22; }
  _jira_code_download_attachment 1 "$2" 100 > /dev/null
' _ "${SCRIPT_DIR}/lib/jira-code-attachments.lib.sh" "${TMPDIR}/pipefail-probe"; then
  echo "FAIL: attachments-pipefail-required"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: attachments-pipefail-required"
fi

reset_attachment_stage
TEST_TOOL_INSTALL=1 run_attachment_case epic 'MOCK_TOOL_SETUP=1
MOCK_ATTACHMENT_ORDER=1'
attachment_check epic-exit test "${RUN_EXIT}" -eq 0
attachment_check before-tool-install grep -qx 'installer sees staged attachments' "${TMPDIR}/tool-calls.log"
attachment_check epic-manifest attachment_manifest_matches '
  def document($source; $key; $filename; $path; $size; $created):
    {source: $source, key: $key, filename: $filename, path: $path, size: $size, line_count: 2, duplicates_skipped: 0,
     created: $created};
  .issue_key == "PROJ-42" and .parent_key == "RHAISTRAT-2064" and
  .description_updated == null and .parent_description_updated == null and
  .unavailable == [] and .lookup_errors == [] and
  (.documents | sort_by(.path)) ==
    ([["design-101.md", "design-102.md", "design-103.md", "design-104.md"][] |
      document("issue"; "PROJ-42"; .; "issue/\(.)"; 11; "2026-11-19T21:50:20.347Z")] +
     [document("parent"; "RHAISTRAT-2064"; "RHAISTRAT-2064-review.md"; "parent/RHAISTRAT-2064/RHAISTRAT-2064-review.md"; 10;
       "2026-11-10T10:00:00.000Z")])
'
attachment_check epic-changelog-one-hop attachment_requests changelog \
  '/issue/PROJ-42/changelog?startAt=0&maxResults=100' '/issue/RHAISTRAT-2064/changelog?startAt=0&maxResults=100'
attachment_check epic-members attachment_members issue/design-101.md issue/design-102.md \
  issue/design-103.md issue/design-104.md parent/RHAISTRAT-2064/RHAISTRAT-2064-review.md
attachment_check epic-parent-content attachment_content parent/RHAISTRAT-2064/RHAISTRAT-2064-review.md $'review\nv1\n'
attachment_check one-hop attachment_requests issue "${ATTACHMENT_ISSUE_QUERY}" '/issue/RHAISTRAT-2064?fields=attachment'
attachment_check epic-downloads attachment_requests attachment \
  '/attachment/content/101?redirect=false' '/attachment/content/102?redirect=false' \
  '/attachment/content/103?redirect=false' '/attachment/content/104?redirect=false' \
  '/attachment/content/201?redirect=false'

# Fullsend's Jira identity contract allows underscores in a project key, so a
# parent key with one must still be requested.
reset_attachment_stage
run_attachment_case parent-underscore
attachment_check parent-underscore-exit test "${RUN_EXIT}" -eq 0
attachment_check parent-underscore-members attachment_members issue/notes.md parent/FEAT_1-8/parent-notes.md
attachment_check parent-underscore-request attachment_requests issue \
  "${ATTACHMENT_ISSUE_QUERY}" '/issue/FEAT_1-8?fields=attachment'
attachment_check parent-underscore-manifest attachment_manifest_matches '
  .parent_key == "FEAT_1-8" and .lookup_errors == [] and
  (.documents | sort_by(.path) | map([.source, .key, .path])) == [
    ["issue", "PROJ-42", "issue/notes.md"],
    ["parent", "FEAT_1-8", "parent/FEAT_1-8/parent-notes.md"]
  ]
'

reset_attachment_stage
run_attachment_case formats
attachment_check formats-exit test "${RUN_EXIT}" -eq 0
attachment_check formats-members attachment_members issue/PROJ-42-frontmatter.yaml \
  issue/PROJ-42-repository-evidence.md issue/settings.yml issue/notes.TXT issue/README.MD \
  parent/RHAISTRAT-4578/RHAISTRAT-4578-review.md
attachment_check formats-parent-newest attachment_content parent/RHAISTRAT-4578/RHAISTRAT-4578-review.md $'review v3\n'
attachment_check formats-manifest attachment_manifest_matches '
  ([.documents[] | select(.source == "issue")] | length) == 5 and .lookup_errors == [] and
  [.documents[] | select(.source == "parent")] == [
    {source: "parent", key: "RHAISTRAT-4578", filename: "RHAISTRAT-4578-review.md",
     path: "parent/RHAISTRAT-4578/RHAISTRAT-4578-review.md", size: 10, line_count: 1, duplicates_skipped: 2,
     created: "2026-11-18T10:00:00.000Z"}
  ] and
  (.unavailable | sort_by(.filename)) == [
    {source: "issue", key: "PROJ-42", filename: "binary.md", reason: "not text"},
    {source: "issue", key: "PROJ-42", filename: "brief.docx", reason: "unsupported format"},
    {source: "issue", key: "PROJ-42", filename: "data.json", reason: "unsupported format"}
  ]
'
format_downloads=()
for id in 41 42 43 44 45 53 57; do
  format_downloads+=("/attachment/content/${id}?redirect=false")
done
attachment_check formats-downloads attachment_requests attachment "${format_downloads[@]}"

# NUL-free is not enough: bytes that are not valid UTF-8 are not text.
reset_attachment_stage
run_attachment_case utf8-invalid
attachment_check utf8-invalid-exit test "${RUN_EXIT}" -eq 0
attachment_check utf8-invalid-keeps-valid-file attachment_members issue/good.md
attachment_check utf8-invalid-valid-content attachment_content issue/good.md $'valid é\n'
attachment_check utf8-invalid-manifest attachment_manifest_matches '
  (.documents | map(.filename)) == ["good.md"] and .lookup_errors == [] and
  (.unavailable | sort_by(.filename)) == [
    {source: "issue", key: "PROJ-42", filename: "bad-utf8.md", reason: "not text"}
  ]
'
attachment_check utf8-invalid-downloads attachment_requests attachment \
  '/attachment/content/401?redirect=false' '/attachment/content/402?redirect=false'

reset_attachment_stage
run_attachment_case versions
attachment_check versions-exit test "${RUN_EXIT}" -eq 0
attachment_check versions-members attachment_members issue/RHAISTRAT-3189-review.md issue/numeric-id.md \
  issue/url.md issue/x.md 'issue/caf_ _ notes~26.md' 'issue/caf_ _ notes~27.md' issue/readme.md
attachment_check created-winner attachment_content issue/RHAISTRAT-3189-review.md $'revised review\n'
attachment_check numeric-id-winner attachment_content issue/numeric-id.md $'numeric winner\n'
attachment_check basename-collision-winner attachment_content issue/x.md $'basename winner\n'
# Distinct Jira filenames that sanitize to one archive name both survive; the
# archive name gains the attachment id so neither is treated as a version.
attachment_check replaced-character-collision-newer attachment_content 'issue/caf_ _ notes~26.md' $'newer notes\n'
attachment_check replaced-character-collision-older attachment_content 'issue/caf_ _ notes~27.md' $'older notes\n'
attachment_check case-only-collision-winner attachment_content issue/readme.md $'newer case variant\n'
# The URL tie has the same numeric ID, hence the same download endpoint. Its
# winning metadata is observable via the original filename in the manifest.
attachment_check versions-manifest attachment_manifest_matches '
  .unavailable == [] and .lookup_errors == [] and
  (.documents | sort_by(.path) | map([.path, .filename, .duplicates_skipped])) == [
    ["issue/RHAISTRAT-3189-review.md", "RHAISTRAT-3189-review.md", 1],
    ["issue/caf_ _ notes~26.md", "café # notes.md", 0],
    ["issue/caf_ _ notes~27.md", "café _ notes.md", 0],
    ["issue/numeric-id.md", "numeric-id.md", 1],
    ["issue/readme.md", "readme.md", 1],
    ["issue/url.md", "../url.md", 1],
    ["issue/x.md", "../x.md", 1]
  ]
'
version_downloads=()
for id in 1317730 10 23 25 26 27 28; do
  version_downloads+=("/attachment/content/${id}?redirect=false")
done
attachment_check versions-only-download-winners attachment_requests attachment "${version_downloads[@]}"

# A disambiguated name must not collide with a name that was already unique:
# a?.md and a*.md both sanitize to a_.md, and a_-1.md is a distinct document.
reset_attachment_stage
run_attachment_case sanitized-collision
attachment_check sanitized-collision-exit test "${RUN_EXIT}" -eq 0
attachment_check sanitized-collision-members attachment_members issue/a_-1.md 'issue/a_~1.md' 'issue/a_~2.md'
attachment_check sanitized-collision-first-content attachment_content 'issue/a_~1.md' $'one\n'
attachment_check sanitized-collision-second-content attachment_content 'issue/a_~2.md' $'two\n'
attachment_check sanitized-collision-unique-content attachment_content issue/a_-1.md $'three\n'
attachment_check sanitized-collision-manifest attachment_manifest_matches '
  .unavailable == [] and .lookup_errors == [] and
  (.documents | sort_by(.path) | map([.path, .filename, .duplicates_skipped])) == [
    ["issue/a_-1.md", "a_-1.md", 0],
    ["issue/a_~1.md", "a?.md", 0],
    ["issue/a_~2.md", "a*.md", 0]
  ]
'

reset_attachment_stage
run_attachment_case too-large
attachment_check too-large-exit test "${RUN_EXIT}" -eq 0
attachment_check too-large-manifest attachment_manifest_matches '
  .documents == [] and .lookup_errors == [] and .unavailable == [
    {source: "issue", key: "PROJ-42", filename: "too-large.md", reason: "too large"}
  ]
'
attachment_check too-large-no-download attachment_requests attachment
# Kept for the documented-manifest check below: description-edits has no
# unavailable entry, so this run supplies that entry's key set.
cp "${ATTACHMENT_MANIFEST}" "${TMPDIR}/unavailable-manifest.json"

# Exercise byte accounting with real response bytes, without large fixtures.
reset_attachment_stage
run_attachment_case total-limit 'JIRA_CODE_ATTACHMENTS_MAX_TOTAL_BYTES=25'
attachment_check total-limit-exit test "${RUN_EXIT}" -eq 0
attachment_check total-limit-members attachment_members issue/issue-a.md issue/issue-b.md
attachment_check total-limit-manifest attachment_manifest_matches '
  (.documents | sort_by(.filename) | map([.source, .filename, .size])) ==
    [["issue", "issue-a.md", 9], ["issue", "issue-b.md", 9]] and
  .lookup_errors == [] and .unavailable == [
    {source: "parent", key: "FEAT-8", filename: "parent.md", reason: "over total limit"}
  ]
'

reset_attachment_stage
run_attachment_case actual-size 'JIRA_CODE_ATTACHMENTS_MAX_FILE_BYTES=8'
attachment_check actual-size-exit test "${RUN_EXIT}" -eq 0
attachment_check actual-size-downloaded attachment_requests attachment \
  '/attachment/content/71?redirect=false' '/attachment/content/72?redirect=false'
attachment_check actual-size-no-archive-members attachment_members
attachment_check actual-size-manifest attachment_manifest_matches '
  .documents == [] and .lookup_errors == [] and (.unavailable | sort_by(.filename)) == [
    {source: "issue", key: "PROJ-42", filename: "underreported.md", reason: "too large"},
    {source: "issue", key: "PROJ-42", filename: "unknown-length.md", reason: "too large"}
  ]
'

reset_attachment_stage
run_attachment_case count-limit
attachment_check count-limit-exit test "${RUN_EXIT}" -eq 0
attachment_check count-limit-parent-still-stages attachment_members parent/FEAT-8/review.md
attachment_check count-limit-manifest attachment_manifest_matches '
  .lookup_errors == [] and
  (.unavailable | length) == 201 and
  all(.unavailable[]; .source == "issue" and .key == "PROJ-42") and
  ([.unavailable[] | select(.reason == "unsupported format")] | length) == 200 and
  ([.unavailable[] | select(.reason == "over limit")] | length) == 1
'
attachment_check count-limit-downloads attachment_requests attachment '/attachment/content/201?redirect=false'

for scenario in download-failure connect-timeout; do
  reset_attachment_stage
  # Below curl's 30s request cap, but with ample time left after an immediate timeout.
  run_attachment_case "${scenario}" 'JIRA_CODE_ATTACHMENTS_DEADLINE_SECONDS=25'
  attachment_check "${scenario}-exit" test "${RUN_EXIT}" -eq 0
  attachment_check "${scenario}-keeps-other-file" attachment_members issue/notes.md
  attachment_check "${scenario}-manifest" attachment_manifest_matches '
    (.documents | map(.filename)) == ["notes.md"] and .lookup_errors == [] and .unavailable == [
      {source: "issue", key: "PROJ-42", filename: "broken.md", reason: "download failed"}
    ]
  '
  attachment_check "${scenario}-downloads" attachment_requests attachment \
    '/attachment/content/82?redirect=false' '/attachment/content/81?redirect=false'
done

reset_attachment_stage
run_attachment_case private-key
attachment_check private-key-exit test "${RUN_EXIT}" -eq 0
attachment_check private-key-keeps-public-key attachment_members issue/public.md
attachment_check private-key-public-content attachment_content issue/public.md $'-----BEGIN PUBLIC KEY-----\n'
attachment_check private-key-manifest attachment_manifest_matches '
  (.documents | map(.filename)) == ["public.md"] and .lookup_errors == [] and
  (.unavailable | sort_by(.filename)) == [
    {source: "issue", key: "PROJ-42", filename: "openssh.md", reason: "contains private key"},
    {source: "issue", key: "PROJ-42", filename: "rsa.md", reason: "contains private key"}
  ]
'
attachment_check private-key-downloads attachment_requests attachment \
  '/attachment/content/301?redirect=false' '/attachment/content/302?redirect=false' \
  '/attachment/content/303?redirect=false'
for variant in RSA OPENSSH; do
  attachment_check "private-key-${variant}-header-not-staged" attachment_artifacts_exclude \
    "$(printf '%sBEGIN %s %s %s' '-----' "${variant}" 'PRIVATE' 'KEY-----')"
done

# Each download delay is individually below the deadline; together they cross it.
reset_attachment_stage
run_attachment_case deadline 'JIRA_CODE_ATTACHMENTS_DEADLINE_SECONDS=5'
attachment_check deadline-exit test "${RUN_EXIT}" -eq 0
attachment_check deadline-keeps-staged-file attachment_members issue/first.md
attachment_check deadline-keeps-staged-content attachment_content issue/first.md $'first\n'
attachment_check deadline-manifest attachment_manifest_matches '
  (.documents | map(.filename)) == ["first.md"] and .lookup_errors == [] and
  (.unavailable | sort_by(.filename)) == [
    {source: "parent", key: "FEAT-8", filename: "a-slow.md", reason: "time limit"},
    {source: "parent", key: "FEAT-8", filename: "not-supported.docx", reason: "unsupported format"},
    {source: "parent", key: "FEAT-8", filename: "z-remaining.md", reason: "time limit"}
  ]
'
attachment_check deadline-keeps-own-classification attachment_manifest_matches '
  any(.unavailable[]; .filename == "not-supported.docx" and .reason == "unsupported format")
'
attachment_check deadline-no-download-after-expiry attachment_requests attachment \
  '/attachment/content/311?redirect=false' '/attachment/content/312?redirect=false'

# Description edit times. The latest description edit is on changelog page 2
# (a later labels change does not count), and timestamps are normalized to
# UTC: offset-newer.md has the smaller raw string but is newer. The skill's
# rule is strict: a document is presumed superseded only when its created
# time is earlier than its own side's description edit, so same-time.md,
# created at the same instant as the edit, is not.
reset_attachment_stage
run_attachment_case description-edits
attachment_check description-edits-exit test "${RUN_EXIT}" -eq 0
attachment_check description-edits-members attachment_members issue/older.md issue/same-time.md \
  issue/offset-newer.md parent/FEAT-8/review.md
attachment_check description-edits-manifest attachment_manifest_matches '
  .description_updated == "2026-11-20T10:00:00.000Z" and
  .parent_description_updated == "2026-11-10T00:00:00.000Z" and
  .lookup_errors == [] and .unavailable == [] and
  (.documents | sort_by(.path) | map([.path, .created])) == [
    ["issue/offset-newer.md", "2026-11-20T11:30:00.000Z"],
    ["issue/older.md", "2026-11-20T09:00:00.000Z"],
    ["issue/same-time.md", "2026-11-20T10:00:00.000Z"],
    ["parent/FEAT-8/review.md", "2026-11-15T00:00:00.000Z"]
  ]
'
attachment_check description-edits-presumed-superseded attachment_manifest_matches '
  . as $m
  | [.documents[]
     | select(.created < (if .source == "issue" then $m.description_updated else $m.parent_description_updated end))
     | .path] == ["issue/older.md"]
'
attachment_check description-edits-changelog-pages attachment_requests changelog \
  '/issue/PROJ-42/changelog?startAt=0&maxResults=100' '/issue/PROJ-42/changelog?startAt=2&maxResults=100' \
  '/issue/FEAT-8/changelog?startAt=0&maxResults=100'
attachment_check description-edits-no-warning test \
  "$(grep -acF 'description changelog' "${TMPDIR}/stdout.log")" = 0

# The example manifest in the skill reference must carry exactly the keys
# the run produced: top level, a documents[] entry and an unavailable[]
# entry (taken from the too-large run, the manifest above has none).
documented_manifest_keys_match() {
  local doc="${SCRIPT_DIR}/../skills/code-implementation/references/jira-attachments.md" example
  example="${TMPDIR}/documented-manifest.json"
  awk '/^## Manifest$/ {in_section = 1; next}
       in_section && /^```json$/ {in_block = 1; next}
       in_block && /^```$/ {exit}
       in_block {print}' "${doc}" > "${example}" || return 1
  jq -e . "${example}" > /dev/null || return 1
  jq -en --slurpfile doc "${example}" --slurpfile run "${ATTACHMENT_MANIFEST}" \
    --slurpfile unavailable "${TMPDIR}/unavailable-manifest.json" '
    def keyset: keys | sort;
    ($doc[0]) as $d | ($run[0]) as $r | ($unavailable[0]) as $u
    | ($d | keyset) == ($r | keyset) and
      ($d.documents | length) > 0 and ($r.documents | length) > 0 and
      ($d.unavailable | length) > 0 and ($u.unavailable | length) > 0 and
      all($d.documents[]; keyset == ($r.documents[0] | keyset)) and
      all($r.documents[]; keyset == ($d.documents[0] | keyset)) and
      all($d.unavailable[]; keyset == ($u.unavailable[0] | keyset)) and
      all($u.unavailable[]; keyset == ($d.unavailable[0] | keyset))
  ' > /dev/null
}
attachment_check description-edits-documented-manifest-keys documented_manifest_keys_match

# A failed changelog lookup fails open: a warning and a null time for that
# side only, no lookup error, and the documents still stage.
reset_attachment_stage
run_attachment_case changelog-failure
attachment_check changelog-failure-exit test "${RUN_EXIT}" -eq 0
attachment_check changelog-failure-members attachment_members issue/notes.md parent/FEAT-8/review.md
attachment_check changelog-failure-manifest attachment_manifest_matches '
  has("description_updated") and .description_updated == null and
  .parent_description_updated == "2026-11-16T00:00:00.000Z" and
  .lookup_errors == [] and .unavailable == [] and
  (.documents | map(.created)) == ["2026-11-20T09:00:00.000Z", "2026-11-15T00:00:00.000Z"]
'
attachment_check changelog-failure-warning grep -Fxq \
  '::warning::Could not stage Jira attachments (issue description changelog)' "${TMPDIR}/stdout.log"

# The deadline expiring mid-walk leaves the time null even though page 1
# held a description edit: a partial walk cannot tell the latest edit.
reset_attachment_stage
run_attachment_case changelog-deadline 'JIRA_CODE_ATTACHMENTS_DEADLINE_SECONDS=5'
attachment_check changelog-deadline-exit test "${RUN_EXIT}" -eq 0
attachment_check changelog-deadline-keeps-staged-file attachment_members issue/notes.md
attachment_check changelog-deadline-manifest attachment_manifest_matches '
  has("description_updated") and .description_updated == null and
  .lookup_errors == [] and .unavailable == [] and
  (.documents | map(.path)) == ["issue/notes.md"]
'
attachment_check changelog-deadline-mid-walk attachment_requests changelog \
  '/issue/PROJ-42/changelog?startAt=0&maxResults=100' '/issue/PROJ-42/changelog?startAt=1&maxResults=100'
attachment_check changelog-deadline-warning grep -Fxq \
  '::warning::Could not stage Jira attachments (issue description changelog)' "${TMPDIR}/stdout.log"

for source in issue parent; do
  reset_attachment_stage
  run_attachment_case "missing-${source}"
  key=PROJ-42
  expected_docs='[]'
  if [[ "${source}" == parent ]]; then
    key=FEAT-8
    expected_docs='["notes.md"]'
    attachment_check missing-parent-keeps-issue-file attachment_members issue/notes.md
  fi
  attachment_check "missing-${source}-exit" test "${RUN_EXIT}" -eq 0
  attachment_check "missing-${source}-manifest" attachment_manifest_matches '
    (.documents | map(.filename)) == $files and .unavailable == [] and
    .lookup_errors == [{source: $source, key: $key}]
  ' --arg source "${source}" --arg key "${key}" --argjson files "${expected_docs}"
done

for shape in missing-attachment false-attachment non-array-attachment invalid-attachment-with-parent; do
  reset_attachment_stage
  run_attachment_case "${shape}"
  expected_docs='[]'
  expected_queries=("${ATTACHMENT_ISSUE_QUERY}")
  if [[ "${shape}" == invalid-attachment-with-parent ]]; then
    expected_docs='[["parent", "FEAT-8", "review.md"]]'
    expected_queries+=('/issue/FEAT-8?fields=attachment')
    attachment_check "${shape}-keeps-parent-file" attachment_content parent/FEAT-8/review.md $'review\n'
  fi
  # Only a side with a staged document that has a created time has its
  # changelog read: the parent-only run reads the parent's, no run reads
  # the issue's.
  expected_changelogs=()
  if [[ "${shape}" == invalid-attachment-with-parent ]]; then
    expected_changelogs+=('/issue/FEAT-8/changelog?startAt=0&maxResults=100')
  fi
  attachment_check "${shape}-changelog-requests" attachment_requests changelog \
    ${expected_changelogs[@]+"${expected_changelogs[@]}"}
  attachment_check "${shape}-exit" test "${RUN_EXIT}" -eq 0
  attachment_check "${shape}-manifest" attachment_manifest_matches '
    (.documents | map([.source, .key, .filename])) == $files and .unavailable == [] and
    .lookup_errors == [{source: "issue", key: "PROJ-42"}]
  ' --argjson files "${expected_docs}"
  attachment_check "${shape}-issue-requests" attachment_requests issue "${expected_queries[@]}"
done

reset_attachment_stage
run_attachment_case invalid-parent-key
attachment_check invalid-parent-key-exit test "${RUN_EXIT}" -eq 0
attachment_check invalid-parent-key-keeps-issue-file attachment_members issue/notes.md
attachment_check invalid-parent-key-no-parent-request attachment_requests issue "${ATTACHMENT_ISSUE_QUERY}"
attachment_check invalid-parent-key-manifest attachment_manifest_matches '
  has("parent_key") and .parent_key == null and
  (.documents | map([.source, .key, .filename])) == [["issue", "PROJ-42", "notes.md"]] and
  .unavailable == [] and (.lookup_errors | map(.source)) == ["parent"]
'

for mode in basic bearer client; do
  reset_attachment_stage
  auth_env=""
  expected_token=fake-jira-token
  case "${mode}" in
    bearer) auth_env='JIRA_USER_EMAIL=
MOCK_ATTACHMENT_AUTH=--oauth2-bearer fake-jira-token' ;;
    client)
      expected_token=minted-access-token
      auth_env="JIRA_TOKEN=
JIRA_USER_EMAIL=
JIRA_API_URL=${GATEWAY_URL}
FULLSEND_JIRA_CLIENT_ID=client-id-1
FULLSEND_JIRA_CLIENT_SECRET=${XTRACE_SECRET_VALUE}
MOCK_ATTACHMENT_BASE=${GATEWAY_URL}
MOCK_ATTACHMENT_AUTH=--oauth2-bearer minted-access-token"
      ;;
  esac
  # GHA's existing ::add-mask:: registration is not ordinary log output.
  RUN_XTRACE=1 run_attachment_case one "GITHUB_ACTIONS=false
${auth_env}"
  attachment_check "${mode}-exit" test "${RUN_EXIT}" -eq 0
  attachment_check "${mode}-archive-members" attachment_members issue/notes.md
  attachment_check "${mode}-authenticated-stage" attachment_content issue/notes.md $'test notes\n'
  attachment_check "${mode}-single-issue-query" attachment_requests issue "${ATTACHMENT_ISSUE_QUERY}"
  attachment_check "${mode}-download" attachment_requests attachment '/attachment/content/81?redirect=false'
  attachment_check "${mode}-trace-enabled" grep -q '^+ SCRIPT_DIR=' "${TMPDIR}/stdout.log"
  attachment_check "${mode}-manifest-identity" attachment_manifest_matches '
    .issue_key == "PROJ-42" and has("parent_key") and .parent_key == null
  '
  # CURL_ARGV_LOG is private test instrumentation, not prescript log output.
  attachment_check "${mode}-credential-not-printed-or-staged" test \
    "$(grep -alF -e "${expected_token}" -e "${XTRACE_SECRET_VALUE}" \
      "${TMPDIR}/stdout.log" "${ATTACHMENT_MANIFEST}" "${ATTACHMENT_ARCHIVE}" 2>/dev/null || true)" = ""
  if [[ "${mode}" == client ]]; then
    # The staging requests must not carry the token in argv; the child-issue
    # check still uses jira_auth_curl, which is out of this library's scope.
    attachment_check "${mode}-token-not-in-argv" test \
      "$(awk -v t="${expected_token}" 'index($0, t) && /attachment/ { n++ } END { print n + 0 }' "${CURL_ARGV_LOG}")" = 0
    attachment_check "${mode}-token-in-config" grep -qF -- "${expected_token}" "${CURL_CONFIG_LOG}"
    reset_attachment_stage
    RUN_XTRACE=1 run_attachment_case oauth-echo "GITHUB_ACTIONS=false
CODE_FORCE=true
MOCK_ATTACHMENT_OAUTH_REFRESH=1
${auth_env}"
    attachment_check oauth-echo-exit test "${RUN_EXIT}" -eq 0
    attachment_check oauth-echo-download-uses-refreshed-token grep -Eq -- \
      'minted-access-token .*https://[^ ]*/attachment/content/331\?redirect=false( |$)' \
      "${CURL_CONFIG_LOG}"
    attachment_check oauth-echo-token-not-logged test \
      "$(grep -acF -e "${expected_token}" -e 'bootstrap-access-token' "${TMPDIR}/stdout.log")" = 0
    attachment_check oauth-echo-manifest attachment_manifest_matches '
      (.documents | map(.path)) == ["issue/notes.md"] and .lookup_errors == [] and .unavailable == [
        {source: "issue", key: "PROJ-42", filename: "echo.md", reason: "contains Jira credential"}
      ]
    '
    attachment_check oauth-echo-keeps-clean-sibling attachment_members issue/notes.md
    attachment_check oauth-echo-clean-sibling-content attachment_content issue/notes.md $'clean notes\n'
    attachment_check oauth-echo-token-not-staged attachment_artifacts_exclude "${expected_token}"
    attachment_check oauth-echo-bootstrap-token-not-staged attachment_artifacts_exclude 'bootstrap-access-token'
  fi
done

seed_stale_attachments
run_attachment_case empty
attachment_check empty-exit test "${RUN_EXIT}" -eq 0
if [[ ! -f "${ATTACHMENT_MANIFEST}" ]]; then
  cat "${TMPDIR}/stdout.log" >&2
fi
attachment_check empty-manifest attachment_manifest_matches '
  . == {issue_key: "PROJ-42", parent_key: null, description_updated: null, parent_description_updated: null,
        documents: [], unavailable: [], lookup_errors: []}
'
attachment_check empty-valid-zero-member-archive attachment_members
attachment_check empty-no-parent-query attachment_requests issue "${ATTACHMENT_ISSUE_QUERY}"
attachment_check empty-no-download attachment_requests attachment
attachment_check empty-no-changelog-request attachment_requests changelog
attachment_check stale-file-removed test ! -e "${ATTACHMENT_DIR}/stale"
attachment_check runner-temp-sibling-kept test -f "${ATTACHMENT_TEMP}/keep"

# GitHub job A and GitLab job B share RUNNER_TEMP. Each removes only its
# own stale files, and B can stage and skip without changing A's files.
CI_ATTACHMENT_JOB_ID=7001
CI_ATTACHMENT_DIR="${ATTACHMENT_ROOT}/run----${CI_ATTACHMENT_JOB_ID}"
ci_attachment_env="GITHUB_RUN_ID=
GITHUB_RUN_ATTEMPT=
GITHUB_JOB=
CI_JOB_ID=${CI_ATTACHMENT_JOB_ID}
MOCK_ATTACHMENT_STAGE_DIR=${CI_ATTACHMENT_DIR}"
seed_stale_attachments
mkdir -p "${CI_ATTACHMENT_DIR}"
touch "${CI_ATTACHMENT_DIR}/stale"
run_attachment_case one
attachment_check shared-temp-job-a-exit test "${RUN_EXIT}" -eq 0
attachment_check shared-temp-job-a-manifest attachment_manifest_matches \
  '(.documents | map(.path)) == ["issue/notes.md"]'
attachment_check shared-temp-job-a-archive attachment_members issue/notes.md
attachment_check shared-temp-job-a-stale-removed test ! -e "${ATTACHMENT_DIR}/stale"
attachment_check shared-temp-job-a-keeps-job-b test -f "${CI_ATTACHMENT_DIR}/stale"
if [[ -d "${ATTACHMENT_DIR}" ]]; then
  touch "${ATTACHMENT_DIR}/keep"
  cp -R "${ATTACHMENT_DIR}" "${TMPDIR}/job-a.expected"
fi
run_attachment_case empty "${ci_attachment_env}"
attachment_check shared-temp-job-b-exit test "${RUN_EXIT}" -eq 0
attachment_check shared-temp-job-b-manifest jq -e \
  '.documents == [] and .lookup_errors == []' "${CI_ATTACHMENT_DIR}/manifest.json"
attachment_check shared-temp-job-b-archive test -s "${CI_ATTACHMENT_DIR}/attachments.tar"
attachment_check shared-temp-job-b-stale-removed test ! -e "${CI_ATTACHMENT_DIR}/stale"
attachment_check shared-temp-job-b-keeps-job-a diff -r "${TMPDIR}/job-a.expected" "${ATTACHMENT_DIR}"

run_attachment_case one "${ci_attachment_env}
MOCK_GH_PRS=${HUMAN_PR_URL_BODY}"
attachment_check shared-temp-job-b-skip-exit test "${RUN_EXIT}" -eq 0
attachment_check shared-temp-job-b-skipped grep -qx 'skipped=true' "${PRESCRIPT_OUT}"
attachment_check shared-temp-job-b-skip-clears-own-dir test ! -e "${CI_ATTACHMENT_DIR}"
attachment_check shared-temp-job-b-skip-keeps-job-a diff -r "${TMPDIR}/job-a.expected" "${ATTACHMENT_DIR}"

reset_attachment_stage
# A staging parent that is a symlink we do not own is not trusted; nothing is
# published through it.
mkdir -p "${TMPDIR}/attacker-dir"
ln -s "${TMPDIR}/attacker-dir" "${ATTACHMENT_ROOT}"
run_attachment_case one
attachment_check symlinked-parent-exit test "${RUN_EXIT}" -eq 0
attachment_check symlinked-parent-no-manifest test -z \
  "$(find "${TMPDIR}/attacker-dir" -name manifest.json -print -quit)"
attachment_check symlinked-parent-warning grep -qF 'Could not stage Jira attachments' "${TMPDIR}/stdout.log"

# A cleanup that cannot delete the directory renames it off the mount path, so
# the previous run's files are not delivered and staging proceeds.
reset_attachment_stage
mkdir -p "${ATTACHMENT_DIR}" "${CI_ATTACHMENT_DIR}"
touch "${ATTACHMENT_DIR}/blocked"
printf 'other job manifest\n' > "${CI_ATTACHMENT_DIR}/manifest.json"
printf 'other job archive\n' > "${CI_ATTACHMENT_DIR}/attachments.tar"
cp -R "${CI_ATTACHMENT_DIR}" "${TMPDIR}/cleanup-other-job.expected"
MOCK_ATTACHMENT_CLEANUP_BLOCK_DIR="${ATTACHMENT_DIR}" run_attachment_case one
attachment_check cleanup-move-exit test "${RUN_EXIT}" -eq 0
attachment_check cleanup-move-off-mount-path test ! -e "${ATTACHMENT_DIR}/blocked"
attachment_check cleanup-move-published-manifest test -f "${ATTACHMENT_MANIFEST}"
attachment_check cleanup-move-published-archive test -s "${ATTACHMENT_ARCHIVE}"
attachment_check cleanup-move-blocker-preserved test -n \
  "$(find "${ATTACHMENT_ROOT}" -path '*.stale.*' -name blocked -print -quit)"
attachment_check cleanup-move-keeps-other-job diff -r "${TMPDIR}/cleanup-other-job.expected" "${CI_ATTACHMENT_DIR}"
attachment_check cleanup-move-no-warning test \
  "$(grep -acF 'Could not stage Jira attachments (cleanup)' "${TMPDIR}/stdout.log")" = 0
attachment_check cleanup-move-no-token-or-raw-stderr test \
  "$(grep -acF -e 'fake-jira-token' -e 'raw-cleanup-stderr' -e 'raw-move-stderr' "${TMPDIR}/stdout.log")" = 0

# When even the rename fails, the run stops before the sandbox is created: a
# stale or planted manifest and archive would otherwise be mounted.
reset_attachment_stage
mkdir -p "${ATTACHMENT_DIR}" "${CI_ATTACHMENT_DIR}"
touch "${ATTACHMENT_DIR}/blocked"
printf '{"issue_key":"PROJ-42","stale":true}\n' > "${ATTACHMENT_MANIFEST}"
printf 'stale archive\n' > "${ATTACHMENT_ARCHIVE}"
printf 'other job manifest\n' > "${CI_ATTACHMENT_DIR}/manifest.json"
printf 'other job archive\n' > "${CI_ATTACHMENT_DIR}/attachments.tar"
MOCK_ATTACHMENT_CLEANUP_BLOCK_DIR="${ATTACHMENT_DIR}" \
  MOCK_ATTACHMENT_CLEANUP_BLOCK_MOVE=1 run_attachment_case one
attachment_check cleanup-blocked-exit test "${RUN_EXIT}" -ne 0
attachment_check cleanup-blocked-blocker-retained test -f "${ATTACHMENT_DIR}/blocked"
attachment_check cleanup-blocked-stale-manifest-retained jq -e '.stale == true' "${ATTACHMENT_MANIFEST}"
attachment_check cleanup-blocked-no-attachment-requests attachment_requests 'issue|attachment'
attachment_check cleanup-blocked-keeps-other-job diff -r "${TMPDIR}/cleanup-other-job.expected" "${CI_ATTACHMENT_DIR}"
attachment_check cleanup-blocked-warning grep -Fxq \
  '::warning::Could not stage Jira attachments (cleanup)' "${TMPDIR}/stdout.log"
attachment_check cleanup-blocked-error grep -Fq \
  '::error::Previous Jira attachment handoff could not be cleared' "${TMPDIR}/stdout.log"
attachment_check cleanup-blocked-no-token-or-raw-stderr test \
  "$(grep -acF -e 'fake-jira-token' -e 'raw-move-stderr' -e 'raw-cleanup-stderr' "${TMPDIR}/stdout.log")" = 0

for skip in existing-pr child-issue; do
  seed_stale_attachments
  case "${skip}" in
    existing-pr) skip_env="MOCK_GH_PRS=${HUMAN_PR_URL_BODY}" ;;
    child-issue) skip_env="MOCK_JIRA_CHILDREN=${HAS_CHILDREN}" ;;
  esac
  run_attachment_case one "${skip_env}"
  attachment_check "${skip}-exit" test "${RUN_EXIT}" -eq 0
  attachment_check "${skip}-skipped" grep -qx 'skipped=true' "${PRESCRIPT_OUT}"
  attachment_check "${skip}-stale-dir-removed" test ! -e "${ATTACHMENT_DIR}"
  attachment_check "${skip}-no-attachment-requests" attachment_requests 'issue|attachment'
done

seed_stale_attachments
run_attachment_case one 'JIRA_TOKEN=
JIRA_USER_EMAIL=
FULLSEND_JIRA_TOKEN=
FULLSEND_JIRA_EMAIL='
attachment_check no-credentials-exit test "${RUN_EXIT}" -eq 0
attachment_check no-credentials-not-staged test ! -e "${ATTACHMENT_DIR}"
attachment_check no-credentials-no-attachment-requests attachment_requests 'issue|attachment'

reset_attachment_stage
run_attachment_case unset-temp
attachment_check unset-temp-exit test "${RUN_EXIT}" -eq 0
attachment_check unset-temp-warning grep -qiE 'warning.*RUNNER_TEMP' "${TMPDIR}/stdout.log"
attachment_check unset-temp-not-staged test ! -e "${ATTACHMENT_DIR}"
attachment_check unset-temp-no-attachment-requests attachment_requests 'issue|attachment'

reset_attachment_stage
run_attachment_case one 'GITHUB_RUN_ID=
CI_JOB_ID='
attachment_check no-job-id-exit test "${RUN_EXIT}" -eq 0
attachment_check no-job-id-warning grep -q '^::warning::' "${TMPDIR}/stdout.log"
attachment_check no-job-id-not-staged test -z \
  "$(find "${ATTACHMENT_TEMP}" \( -name manifest.json -o -name attachments.tar \) -print)"
attachment_check no-job-id-no-attachment-requests attachment_requests 'issue|attachment'

# --- Summary ---

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
