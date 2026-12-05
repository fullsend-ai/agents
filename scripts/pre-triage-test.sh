#!/usr/bin/env bash
# pre-triage-test.sh — Test pre-triage.sh with the Jira, GitLab, and GitHub
# trackers.
#
# Uses mock curl and gh commands to capture calls without hitting Jira Cloud,
# GitLab, or GitHub.
# Run from the repo root: bash scripts/pre-triage-test.sh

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
PRE_SCRIPT="$(resolve_agent_script pre-triage "${SCRIPT_DIR}")"
FAILURES=0

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

MOCK_BIN="${TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"

CURL_LOG="${TMPDIR}/curl-calls.log"
MOCK_LABELS_FILE="${TMPDIR}/mock-labels.json"
echo '[]' > "${MOCK_LABELS_FILE}"

# Mock curl: record calls and return the labels currently on the issue.
printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<CURLMOCK

METHOD="GET"
URL=""
for arg in "\$@"; do
  case "\${arg}" in
    --request) shift_next=method ;;
    --fail|--silent|--show-error) ;;
    --connect-timeout|--max-time|--user|--header|--data) shift_next=skip ;;
    *)
      if [[ "\${shift_next:-}" == "method" ]]; then
        METHOD="\${arg}"
        shift_next=""
      elif [[ "\${shift_next:-}" == "skip" ]]; then
        shift_next=""
      elif [[ "\${arg}" =~ ^https:// ]]; then
        URL="\${arg}"
      fi
      ;;
  esac
done

# OAuth 2.0 client-credentials token request: the body comes on stdin.
if [[ "\${URL}" == "https://auth.atlassian.com/oauth/token" ]]; then
  cat > /dev/null
  printf '{"access_token":"minted-access-token","expires_in":3600}\n200'
  exit 0
fi

if [[ "\${URL}" =~ \\?fields=labels\$ ]] && [[ "\${METHOD}" == "GET" ]]; then
  echo '{"fields":{"labels":'"\$(cat "${MOCK_LABELS_FILE}")"'}}'
  exit 0
fi

exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

# Mock fullsend (#2350): pre-triage reads the components with `fullsend
# issues list-components` and `fullsend issues get`. Each call is logged with
# whether the Jira token came through the environment. GitHub and GitLab
# exit 14 (no components), as the CLI does. On Jira, list-components prints
# MOCK_FS_LIST and exits with MOCK_FS_LIST_RC; get prints MOCK_FS_GET and
# exits with MOCK_FS_GET_RC.
# Exit 12 (denied) from the two reads is the contract of an upstream fullsend
# change that is not released yet: the CLI checked (version 16a676b) exits 1
# for a refused read. These tests prove how pre-triage classifies each
# status, not what the real CLI returns; see docs/triage.md ("Remaining
# upstream dependency").
FS_LOG="${TMPDIR}/fullsend-calls.log"
MOCK_FS_LIST="${TMPDIR}/mock-fs-list.json"
MOCK_FS_LIST_RC="${TMPDIR}/mock-fs-list-rc"
MOCK_FS_GET="${TMPDIR}/mock-fs-get.json"
MOCK_FS_GET_RC="${TMPDIR}/mock-fs-get-rc"
cat > "${MOCK_BIN}/fullsend" <<FSMOCK
#!/usr/bin/env bash
printf 'fullsend %s token-env=%s\n' "\$*" "\${FULLSEND_JIRA_TOKEN:+set}" >> "${FS_LOG}"
tracker="" prev=""
for arg in "\$@"; do
  [[ "\${prev}" == "--tracker" ]] && tracker="\${arg}"
  prev="\${arg}"
done
if [[ "\${tracker}" != "jira" ]]; then
  [[ "\$2" == "list-components" ]] && exit 14
  exit 1
fi
case "\$2" in
  list-components) cat "${MOCK_FS_LIST}"; exit "\$(cat "${MOCK_FS_LIST_RC}")" ;;
  get) cat "${MOCK_FS_GET}"; exit "\$(cat "${MOCK_FS_GET_RC}")" ;;
esac
exit 1
FSMOCK
chmod +x "${MOCK_BIN}/fullsend"

# mock_fs_defaults — two project components, one of them on the issue.
mock_fs_defaults() {
  echo '[{"id":"10","name":"backend","description":"API server"},{"id":"11","name":"frontend"}]' > "${MOCK_FS_LIST}"
  echo 0 > "${MOCK_FS_LIST_RC}"
  echo '{"number":42,"title":"t","labels":[],"components":["frontend"]}' > "${MOCK_FS_GET}"
  echo 0 > "${MOCK_FS_GET_RC}"
}
mock_fs_defaults

# pre-triage stages issue images (GitHub) and component data under
# RUNNER_TEMP; keep them in the test's own directory, not the CI runner's.
export RUNNER_TEMP="${TMPDIR}/runner-temp"

export PATH="${MOCK_BIN}:${PATH}"
export FULLSEND_TRACKER="jira"
export JIRA_USER_EMAIL="triage@example.com"
export JIRA_TOKEN="fake-jira-token"
unset JIRA_API_URL

run_test() {
  local test_name="$1"
  local issue_url="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"
  local expect_no_mutation="${5:-false}"

  : > "${CURL_LOG}"
  local exit_code=0
  (ISSUE_URL="${issue_url}" bash "${PRE_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
      FAILURES=$((FAILURES + 1))
      return
    fi
    if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${TMPDIR}/stdout.log"; then
      echo "FAIL: ${test_name} — expected error pattern '${expected_pattern}' not found"
      cat "${TMPDIR}/stdout.log"
      FAILURES=$((FAILURES + 1))
      return
    fi
    if [[ "${expect_no_mutation}" == "true" ]] && [[ -s "${CURL_LOG}" ]]; then
      echo "FAIL: ${test_name} — expected no mutation but curl was called"
      cat "${CURL_LOG}"
      FAILURES=$((FAILURES + 1))
      return
    fi
    echo "PASS: ${test_name} (expected failure, got exit code ${exit_code})"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — expected curl call pattern '${expected_pattern}' not found"
    echo "Actual curl calls:"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Valid Jira issue URL: parses and strips each triage control label.
echo '[]' > "${MOCK_LABELS_FILE}"
run_test "jira-valid-url-resets-labels" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  '"remove":"needs-info"'

run_test "jira-valid-url-resets-pr-open-label" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  '"remove":"pr-open"'

run_test "jira-valid-url-resets-completed-label" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  '"remove":"completed"'

# Malformed Jira issue URL: fails validation, performs no mutation.
run_test "jira-malformed-url-fails" \
  "https://test.atlassian.net/not-an-issue-url" \
  "does not match expected Jira pattern" \
  "true" "true"

# Jira host outside the Cloud allowlist: fails validation, performs no mutation.
run_test "jira-disallowed-host-fails" \
  "https://jira.example.com/browse/TESTPROJ-42" \
  "is not in the allowed host list" \
  "true" "true"

# A control label still present after stripping fails verification (mutation
# is attempted, but the post-strip verification GET still reports it).
echo '["needs-info"]' > "${MOCK_LABELS_FILE}"
run_test "jira-label-not-stripped-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "triage labels still present after reset" \
  "true"
echo '[]' > "${MOCK_LABELS_FILE}"

# An unexpected response shape must fail loudly, not read as "no labels left".
# The override skips the skip-label read, which would fail first.
echo 'null' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_test "jira-label-verify-malformed-response-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "cannot verify label state" \
  "true"
unset TRIAGE_SKIP_LABEL_OVERRIDE

# The same response fails the skip-label read, before any label change.
run_test "jira-skip-label-read-malformed-response-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "Cannot read the issue labels" \
  "true"
if grep -qF -- "--request PUT" "${CURL_LOG}"; then
  echo "FAIL: jira-skip-label-read-failure-no-mutation — labels changed after a failed read"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-skip-label-read-failure-no-mutation"
fi
echo '[]' > "${MOCK_LABELS_FILE}"

# --- Skip labels (#2076) ---
# A skip label stops the run through the pre-script output protocol before
# any label change; a human /fs-triage (TRIAGE_SKIP_LABEL_OVERRIDE) runs.
PRESCRIPT_OUT="${TMPDIR}/prescript-output"

# run_skip_test NAME ISSUE_URL WANT MUTATION_PATTERN — run pre-triage with
# FULLSEND_PRESCRIPT_OUTPUT set. WANT is "skip" (exit 0, skipped=true, no
# call matching MUTATION_PATTERN) or "run" (exit 0, no skip, a call matching
# MUTATION_PATTERN).
run_skip_test() {
  local test_name="$1" issue_url="$2" want="$3" mutation_pattern="$4"
  : > "${CURL_LOG}"
  : > "${PRESCRIPT_OUT}"
  local exit_code=0
  (ISSUE_URL="${issue_url}" FULLSEND_PRESCRIPT_OUTPUT="${PRESCRIPT_OUT}" bash "${PRE_SCRIPT}") \
    > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ "${want}" == "skip" ]]; then
    if ! grep -qx "skipped=true" "${PRESCRIPT_OUT}" || ! grep -q "^reason=.*skip label" "${PRESCRIPT_OUT}"; then
      echo "FAIL: ${test_name} — expected skipped=true and a reason"
      cat "${PRESCRIPT_OUT}" "${TMPDIR}/stdout.log"
      FAILURES=$((FAILURES + 1))
      return
    fi
    if grep -qF -- "${mutation_pattern}" "${CURL_LOG}"; then
      echo "FAIL: ${test_name} — skipped run changed labels"
      cat "${CURL_LOG}"
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if [[ -s "${PRESCRIPT_OUT}" ]]; then
      echo "FAIL: ${test_name} — expected no skip"
      cat "${PRESCRIPT_OUT}"
      FAILURES=$((FAILURES + 1))
      return
    fi
    if ! grep -qF -- "${mutation_pattern}" "${CURL_LOG}"; then
      echo "FAIL: ${test_name} — expected the label reset"
      cat "${CURL_LOG}"
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi
  echo "PASS: ${test_name}"
}

# check_skip_reason NAME REASON — the last skip wrote exactly this reason.
check_skip_reason() {
  if grep -qxF "reason=$2" "${PRESCRIPT_OUT}"; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 — expected reason '$2'"
    cat "${PRESCRIPT_OUT}"
    FAILURES=$((FAILURES + 1))
  fi
}

JIRA_TEST_URL="https://test.atlassian.net/browse/TESTPROJ-42"

echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-skip-triage-label-skips" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-asks-for-labels" \
  "issue carries a skip label; to triage it, remove it (and ready-for-triage if present), then add ready-for-triage. Skip label: 'skip-triage'"

for skip_state in '["fs:triage:skip"]' '["skip-triage","fs:triage:skip"]'; do
  echo "${skip_state}" > "${MOCK_LABELS_FILE}"
  run_skip_test "jira-canonical-or-mixed-skip-label-skips" "${JIRA_TEST_URL}" skip "--request PUT"
  export TRIAGE_SKIP_LABEL_OVERRIDE="true"
  run_skip_test "jira-canonical-skip-command-override-runs" "${JIRA_TEST_URL}" run '"remove":"fs:triage:needs-info"'
  unset TRIAGE_SKIP_LABEL_OVERRIDE
done

echo '["area/api","needs-design"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS=" other-label , needs-design"
run_skip_test "jira-configured-skip-label-skips" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-configured-skip-reason-asks-for-labels" \
  "issue carries a skip label; to triage it, remove it (and ready-for-triage if present), then add ready-for-triage. Skip label: 'needs-design'"
unset TRIAGE_SKIP_LABELS
run_skip_test "jira-unconfigured-label-runs" "${JIRA_TEST_URL}" run '"remove":"needs-info"'

# On Jira the reason names every skip label: removing only the first leaves
# the issue skipped, so adding fs:triage:ready again would start nothing.
echo '["needs-design","area/api","fs:triage:skip"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="needs-design"
run_skip_test "jira-two-skip-labels-skip" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-names-every-label" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: 'needs-design', 'fs:triage:skip'"
# The Jira reason names the labels as they are on the issue: the person
# removes them by name, and nothing decodes the GitHub-log escaping.
echo '["team::review","50%done"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="team::review,50%done"
run_skip_test "jira-skip-labels-with-symbols-skip" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-names-labels-as-set" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: 'team::review', '50%done'"
echo '["team::review"]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-skip-label-with-symbols-skips" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-names-label-as-set" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'team::review'"
# fullsend turns the reason from Markdown into Jira's ADF, so \ ` * _ & get
# a backslash; [ and < none, since fullsend escapes them itself.
printf '%s\n' '["_wip_","*urgent*","R&D","a\\b","a`b","[wip]","<x>"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS='_wip_,*urgent*,R&D,a\b,a`b,[wip],<x>'
run_skip_test "jira-skip-labels-with-markdown-skip" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-escapes-markdown" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: '\\_wip\\_', '\\*urgent\\*', 'R\\&D', 'a\\\\b', 'a\\\`b', '[wip]', '<x>'"
echo '["_wip_"]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-skip-label-with-markdown-skips" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-escapes-markdown-label" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: '\\_wip\\_'"
# Only the Jira reason gets the backslashes: the log line keeps the name.
if grep -qF "::notice::Issue carries skip label '_wip_'" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-skip-notice-keeps-label"
else
  echo "FAIL: jira-skip-notice-keeps-label"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
# A skip label listed twice is still one label on the issue.
echo '["fs:triage:skip"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="fs:triage:skip"
run_skip_test "jira-repeated-skip-label-skips" "${JIRA_TEST_URL}" skip "--request PUT"
check_skip_reason "jira-skip-reason-names-repeated-label-once" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'fs:triage:skip'"
unset TRIAGE_SKIP_LABELS

echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "jira-fs-triage-override-runs" "${JIRA_TEST_URL}" run '"remove":"needs-info"'
unset TRIAGE_SKIP_LABEL_OVERRIDE

# An empty TRIAGE_SKIP_LABELS entry must not match every label.
echo '["bug"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS=","
run_skip_test "jira-empty-configured-label-runs" "${JIRA_TEST_URL}" run '"remove":"needs-info"'
unset TRIAGE_SKIP_LABELS

echo '[]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-no-skip-label-runs" "${JIRA_TEST_URL}" run '"remove":"needs-info"'

# JIRA_BASE_URL with trailing slash should still match the parsed URL.
export JIRA_BASE_URL="https://test.atlassian.net/"
run_test "jira-base-url-trailing-slash-ok" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  '"remove":"needs-info"'
unset JIRA_BASE_URL

# More than one trailing slash must normalise too.
export JIRA_BASE_URL="https://test.atlassian.net//"
run_test "jira-base-url-multiple-trailing-slashes-ok" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  '"remove":"needs-info"'
unset JIRA_BASE_URL

# --- JIRA_API_URL routing (#1876) ---
# Unset: REST calls fall back to the site URL (older fullsend releases).
run_test "jira-api-url-unset-falls-back-to-site" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "https://test.atlassian.net/rest/api/3/issue/TESTPROJ-42"

# Set: REST calls go to the API gateway; trailing slashes are stripped so
# the request URL has no double slash.
JIRA_GATEWAY="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
export JIRA_API_URL="${JIRA_GATEWAY}//"
run_test "jira-api-url-routes-rest-calls" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "${JIRA_GATEWAY}/rest/api/3/issue/TESTPROJ-42"
if grep -qF "atlassian.net/rest/api/3" "${CURL_LOG}"; then
  echo "FAIL: jira-api-url-no-site-rest-calls — REST call sent to the site URL"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-api-url-no-site-rest-calls"
fi

# The credentials are sent to JIRA_API_URL, so a non-https value is refused
# before any request is made.
export JIRA_API_URL="http://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
run_test "jira-api-url-non-https-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "JIRA_API_URL must start with https://" \
  "true" "true"
unset JIRA_API_URL

# --- Jira credential guard tests (#876, #1900) ---
# Verify that the source-time :? guard on JIRA_TOKEN rejects unset and empty
# values before any API call is made. JIRA_USER_EMAIL is optional: with it
# the REST calls use Basic auth, without it (unset, empty, or blank) Bearer
# auth with the service-account token.

unset JIRA_TOKEN
run_test "jira-missing-token-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "JIRA_TOKEN must be set" \
  "true" "true"
export JIRA_TOKEN="fake-jira-token"

export JIRA_TOKEN=""
run_test "jira-empty-token-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "JIRA_TOKEN must be set" \
  "true" "true"
export JIRA_TOKEN="fake-jira-token"

echo '[]' > "${MOCK_LABELS_FILE}"
run_test "jira-email-uses-basic-auth" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--user triage@example.com:fake-jira-token"
if grep -qF -- "--oauth2-bearer" "${CURL_LOG}"; then
  echo "FAIL: jira-email-no-bearer-auth — Bearer auth sent alongside an email"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-email-no-bearer-auth"
fi

# Unset, empty, and whitespace-only emails all mean "no email": Bearer auth,
# never an empty-user Basic header.
for email_case in unset empty blank; do
  case "${email_case}" in
    unset) unset JIRA_USER_EMAIL ;;
    empty) export JIRA_USER_EMAIL="" ;;
    blank) export JIRA_USER_EMAIL="  " ;;
  esac
  run_test "jira-email-${email_case}-uses-bearer-auth" \
    "https://test.atlassian.net/browse/TESTPROJ-42" \
    "--oauth2-bearer fake-jira-token"
  if grep -qF -- "--user" "${CURL_LOG}"; then
    echo "FAIL: jira-email-${email_case}-no-basic-auth — Basic auth sent without an email"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: jira-email-${email_case}-no-basic-auth"
  fi
done
export JIRA_USER_EMAIL="triage@example.com"

# Bearer mode uses the same JIRA_API_URL gateway path as Basic mode.
unset JIRA_USER_EMAIL
export JIRA_API_URL="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
run_test "jira-bearer-routes-to-api-url" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--oauth2-bearer fake-jira-token --fail --silent --show-error --connect-timeout 10 --max-time 30 --header Content-Type: application/json --request GET ${JIRA_API_URL}/rest/api/3/issue/TESTPROJ-42"
if grep -qF "atlassian.net/rest/api/3" "${CURL_LOG}"; then
  echo "FAIL: jira-bearer-no-site-rest-calls — REST call sent to the site URL"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-bearer-no-site-rest-calls"
fi
unset JIRA_API_URL
export JIRA_USER_EMAIL="triage@example.com"

# --- OAuth 2.0 client credentials (#1926) ---
# With only the client credentials, REST calls send a minted, masked Bearer
# token to JIRA_API_URL, and the secret reaches no command line or output.
JIRA_CLIENT_SECRET_VALUE="client-secret-DO-NOT-LEAK"
export JIRA_TOKEN=""
export FULLSEND_JIRA_CLIENT_ID="client-id-1"
export FULLSEND_JIRA_CLIENT_SECRET="${JIRA_CLIENT_SECRET_VALUE}"
export JIRA_API_URL="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
run_test "jira-client-credentials-uses-minted-token" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--oauth2-bearer minted-access-token --fail --silent --show-error --connect-timeout 10 --max-time 30 --header Content-Type: application/json --request GET ${JIRA_API_URL}/rest/api/3/issue/TESTPROJ-42"
if grep -qF -- "--user" "${CURL_LOG}" \
  || ! grep -qx "::add-mask::minted-access-token" "${TMPDIR}/stdout.log" \
  || grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${CURL_LOG}" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira-client-credentials-masked-and-secret-hidden"
  cat "${CURL_LOG}" "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-client-credentials-masked-and-secret-hidden"
fi

# The documented setup maps only the client variables, so JIRA_TOKEN is
# unset, not empty; the script runs under set -u.
unset JIRA_TOKEN
run_test "jira-client-credentials-token-unset" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--request GET ${JIRA_API_URL}/rest/api/3/issue/TESTPROJ-42"
export JIRA_TOKEN=""

# A first mint inside a command substitution, with stdout redirected to a
# file, sends its mask line to stderr. When the REST call then fails, the
# error that echoes curl's stderr must not print the token.
MINT_FAIL_BIN="${TMPDIR}/bin-mint-fail"
MINT_FAIL_STATE="${TMPDIR}/mint-fail-count"
mkdir -p "${MINT_FAIL_BIN}"
cat > "${MINT_FAIL_BIN}/curl" <<MOCKEOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\${arg}" == "https://auth.atlassian.com/oauth/token" ]]; then
    cat > /dev/null
    n=0; [[ -f "${MINT_FAIL_STATE}" ]] && n="\$(cat "${MINT_FAIL_STATE}")"
    printf '%s' "\$((n + 1))" > "${MINT_FAIL_STATE}"
    if [[ "\${n}" -eq 0 ]]; then printf '{}\n401'; else printf '{"access_token":"subshell-tok-xyz","expires_in":3600}\n200'; fi
    exit 0
  fi
done
echo "curl: (7) Failed to connect" >&2
exit 7
MOCKEOF
chmod +x "${MINT_FAIL_BIN}/curl"
mint_fail_rc=0
env -u JIRA_TOKEN PATH="${MINT_FAIL_BIN}:${PATH}" JIRA_BASE_URL="https://test.atlassian.net" bash -c '
  set -euo pipefail
  SCRIPT_DIR="$1"
  source "${SCRIPT_DIR}/lib/jira-triage-ops.lib.sh"
  r="$(_jira_api_with_status GET /myself)" || true
' _ "${SCRIPT_DIR}" > "${TMPDIR}/mint-fail.out" 2> "${TMPDIR}/mint-fail.err" || mint_fail_rc=$?
if [[ ${mint_fail_rc} -ne 0 ]] || ! grep -qF "Jira API error: curl failed" "${TMPDIR}/mint-fail.err" \
  || grep -h "subshell-tok-xyz" "${TMPDIR}/mint-fail.out" "${TMPDIR}/mint-fail.err" | grep -qv '^::add-mask::'; then
  echo "FAIL: jira-client-subshell-mint-curl-failure — the token was printed outside a mask line, or no curl error was reported (rc=${mint_fail_rc})"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-client-subshell-mint-curl-failure"
fi

# Client credentials need JIRA_API_URL; JIRA_BASE_URL is no fallback.
unset JIRA_API_URL
run_test "jira-client-credentials-without-api-url-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "JIRA_API_URL (the Atlassian API gateway URL) must be set" \
  "true" "true"

# A token next to client credentials, or one client variable alone, fails
# before any request, naming the variables.
export JIRA_API_URL="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
export JIRA_TOKEN="fake-jira-token"
run_test "jira-token-and-client-credentials-fail" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "not both" \
  "true" "true"
export JIRA_TOKEN=""
unset FULLSEND_JIRA_CLIENT_SECRET
run_test "jira-one-client-variable-fails" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "must be set together" \
  "true" "true"
export JIRA_TOKEN="fake-jira-token"
unset FULLSEND_JIRA_CLIENT_ID JIRA_API_URL

# --- Component data (#2350) ---
# pre-triage reads the project's components and the issue's current
# components with the fullsend CLI and writes them, with a status, to
# RUNNER_TEMP for harness/triage.yaml to copy into the sandbox. No component
# read goes over REST, and no failure fails the run.
#
# Each CI job stages into its own directory under RUNNER_TEMP, named for the
# job identifiers (scripts/lib/triage-components.lib.sh), because GitLab jobs
# can share the default RUNNER_TEMP=/tmp.
export GITHUB_RUN_ID="1001" GITHUB_RUN_ATTEMPT="1" GITHUB_JOB="triage"
unset CI_JOB_ID
COMP_ROOT="${RUNNER_TEMP}/fullsend-triage-components"
COMP_DIR="${COMP_ROOT}/run-1001-1-triage-"
COMP_FILE="${COMP_DIR}/components.json"

# run_component_test NAME ISSUE_URL — run pre-triage; it must succeed.
run_component_test() {
  local test_name="$1" issue_url="$2" exit_code=0
  : > "${CURL_LOG}"
  : > "${FS_LOG}"
  (ISSUE_URL="${issue_url}" bash "${PRE_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

# check_component NAME CONDITION... — PASS when the command succeeds.
check_component() {
  local test_name="$1"; shift
  if "$@"; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name}"
    [[ -f "${COMP_FILE}" ]] && cat "${COMP_FILE}"
    cat "${FS_LOG}" "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
}

components_are() { [[ "$(jq -c "$1" "${COMP_FILE}" 2>/dev/null)" == "$2" ]]; }

mock_fs_defaults
if run_component_test "jira-components-staged" "${JIRA_TEST_URL}"; then
  check_component "jira-components-ok" components_are '.' \
    '{"status":"ok","available":[{"name":"backend","description":"API server"},{"name":"frontend"}],"current":["frontend"]}'
  check_component "jira-components-list-via-cli" \
    grep -qF "fullsend issues list-components --tracker jira --project TESTPROJ" "${FS_LOG}"
  check_component "jira-components-current-via-cli" \
    grep -qF "fullsend issues get --tracker jira --project TESTPROJ --number 42" "${FS_LOG}"
  check_component "jira-components-token-in-env-not-argv" \
    bash -c "grep -q 'token-env=set\$' '${FS_LOG}' && ! grep -qF 'fake-jira-token' '${FS_LOG}'"
  check_component "jira-components-file-has-no-credentials" \
    bash -c "! grep -qE 'fake-jira-token|triage@example.com' '${COMP_FILE}'"
  check_component "jira-components-no-rest-read" \
    bash -c "! grep -q 'components' '${CURL_LOG}'"
fi

# A project with no components: a successful, empty result.
echo '[]' > "${MOCK_FS_LIST}"
if run_component_test "jira-components-empty-project" "${JIRA_TEST_URL}"; then
  check_component "jira-components-empty-project-ok" components_are '.' \
    '{"status":"ok","available":[],"current":["frontend"]}'
fi
mock_fs_defaults

echo '{"number":42,"components":[]}' > "${MOCK_FS_GET}"
if run_component_test "jira-components-none-on-issue" "${JIRA_TEST_URL}"; then
  check_component "jira-components-none-on-issue-ok" components_are '.current' '[]'
fi
mock_fs_defaults

# Denied (exit 12) and failed reads are told apart, name the read, and stop
# before the next read.
echo 12 > "${MOCK_FS_LIST_RC}"
if run_component_test "jira-components-list-denied" "${JIRA_TEST_URL}"; then
  check_component "jira-components-list-denied-status" components_are '.' \
    '{"status":"denied","read":"available"}'
  check_component "jira-components-list-denied-no-get" \
    bash -c "! grep -q 'issues get' '${FS_LOG}'"
  check_component "jira-components-list-denied-warns" \
    grep -qF "::warning::Cannot read the available components" "${TMPDIR}/stdout.log"
fi
echo 1 > "${MOCK_FS_LIST_RC}"
if run_component_test "jira-components-list-failed" "${JIRA_TEST_URL}"; then
  check_component "jira-components-list-failed-status" components_are '.' \
    '{"status":"failed","read":"available"}'
fi
mock_fs_defaults

echo 12 > "${MOCK_FS_GET_RC}"
if run_component_test "jira-components-get-denied" "${JIRA_TEST_URL}"; then
  check_component "jira-components-get-denied-status" components_are '.' \
    '{"status":"denied","read":"current"}'
fi
echo 1 > "${MOCK_FS_GET_RC}"
if run_component_test "jira-components-get-failed" "${JIRA_TEST_URL}"; then
  check_component "jira-components-get-failed-status" components_are '.' \
    '{"status":"failed","read":"current"}'
fi
mock_fs_defaults

# Data in an unexpected shape is a failed read, never a partial result.
for bad_list in 'not json' '{"name":"backend"}' '[{"description":"no name"}]' \
    '[{"name":""}]' '[{"name":"backend","description":7}]' '["backend"]'; do
  printf '%s\n' "${bad_list}" > "${MOCK_FS_LIST}"
  if run_component_test "jira-components-invalid-list" "${JIRA_TEST_URL}"; then
    check_component "jira-components-invalid-list-failed (${bad_list})" components_are '.' \
      '{"status":"failed","read":"available"}'
  fi
done
mock_fs_defaults
for bad_get in 'not json' '{"number":42}' '{"components":[7]}' '{"components":"backend"}'; do
  printf '%s\n' "${bad_get}" > "${MOCK_FS_GET}"
  if run_component_test "jira-components-invalid-current" "${JIRA_TEST_URL}"; then
    check_component "jira-components-invalid-current-failed (${bad_get})" components_are '.' \
      '{"status":"failed","read":"current"}'
  fi
done
mock_fs_defaults

# A directory left by an earlier attempt of this same job on a reused host is
# replaced.
mkdir -p "${COMP_DIR}"
echo stale > "${COMP_DIR}/stale"
if run_component_test "jira-components-stale-removed" "${JIRA_TEST_URL}"; then
  check_component "jira-components-stale-file-removed" test ! -e "${COMP_DIR}/stale"
fi

# Two runs that share a RUNNER_TEMP root (GitLab jobs default to /tmp) neither
# overwrite, delete nor consume each other's data. Run A stages first; run B
# then stages different data. A's file and anything else in A's directory must
# survive B, and B's cleanup must touch only B's directory.
unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_JOB
export CI_JOB_ID="7001"
COMP_DIR_A="${COMP_ROOT}/run----7001"
echo '[{"id":"20","name":"alpha"}]' > "${MOCK_FS_LIST}"
if run_component_test "jira-components-concurrent-run-a" "${JIRA_TEST_URL}"; then
  echo "a-pending" > "${COMP_DIR_A}/pending"
  cp "${COMP_DIR_A}/components.json" "${TMPDIR}/run-a.expected"
  check_component "jira-components-concurrent-run-a-dir" test -f "${COMP_DIR_A}/components.json"
  export CI_JOB_ID="7002"
  COMP_DIR_B="${COMP_ROOT}/run----7002"
  echo '[{"id":"21","name":"beta"}]' > "${MOCK_FS_LIST}"
  if run_component_test "jira-components-concurrent-run-b" "${JIRA_TEST_URL}"; then
    check_component "jira-components-concurrent-run-b-own-data" \
      jq -e '.available == [{"name":"beta"}]' "${COMP_DIR_B}/components.json"
    check_component "jira-components-concurrent-run-a-not-overwritten" \
      cmp -s "${COMP_DIR_A}/components.json" "${TMPDIR}/run-a.expected"
    check_component "jira-components-concurrent-run-a-not-deleted" \
      test -f "${COMP_DIR_A}/pending"
  fi
  # A re-run of A cleans only A's directory: B's data stays.
  cp "${COMP_DIR_B}/components.json" "${TMPDIR}/run-b.expected"
  export CI_JOB_ID="7001"
  if run_component_test "jira-components-concurrent-run-a-again" "${JIRA_TEST_URL}"; then
    check_component "jira-components-concurrent-rerun-cleans-own-dir" test ! -e "${COMP_DIR_A}/pending"
    check_component "jira-components-concurrent-rerun-keeps-other-run" \
      cmp -s "${COMP_DIR_B}/components.json" "${TMPDIR}/run-b.expected"
  fi
fi
mock_fs_defaults

# A second attempt of a GitHub run, and another job of the same run, get
# their own directories too.
unset CI_JOB_ID
export GITHUB_RUN_ID="1001" GITHUB_RUN_ATTEMPT="1" GITHUB_JOB="triage"
run_component_test "jira-components-github-attempt-1" "${JIRA_TEST_URL}" || true
export GITHUB_RUN_ATTEMPT="2"
if run_component_test "jira-components-github-attempt-2" "${JIRA_TEST_URL}"; then
  check_component "jira-components-github-attempt-dirs-differ" \
    test -f "${COMP_ROOT}/run-1001-1-triage-/components.json" -a -f "${COMP_ROOT}/run-1001-2-triage-/components.json"
fi
export GITHUB_RUN_ATTEMPT="1" GITHUB_JOB="other"
if run_component_test "jira-components-github-job-other" "${JIRA_TEST_URL}"; then
  check_component "jira-components-github-job-dirs-differ" \
    test -f "${COMP_ROOT}/run-1001-1-triage-/components.json" -a -f "${COMP_ROOT}/run-1001-1-other-/components.json"
fi
export GITHUB_JOB="triage"

# Without RUNNER_TEMP, or without any job identifier (jobs that cannot be told
# apart must not share a directory), nothing is staged, no read is made, and
# triage runs.
saved_runner_temp="${RUNNER_TEMP}"
unset RUNNER_TEMP
if run_component_test "jira-components-no-runner-temp" "${JIRA_TEST_URL}"; then
  check_component "jira-components-no-runner-temp-no-read" test ! -s "${FS_LOG}"
fi
export RUNNER_TEMP="${saved_runner_temp}"
rm -rf "${COMP_ROOT}"
unset GITHUB_RUN_ID
if run_component_test "jira-components-no-job-identifier" "${JIRA_TEST_URL}"; then
  check_component "jira-components-no-job-identifier-no-read" test ! -s "${FS_LOG}"
  check_component "jira-components-no-job-identifier-no-dir" test ! -e "${COMP_ROOT}"
fi
export GITHUB_RUN_ID="1001"

# A skipped issue stages nothing.
echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
rm -rf "${COMP_ROOT}"
if run_component_test "jira-components-skipped-issue" "${JIRA_TEST_URL}"; then
  check_component "jira-components-skipped-issue-no-read" test ! -s "${FS_LOG}"
fi
echo '[]' > "${MOCK_LABELS_FILE}"

# The harness copies the file into the sandbox on Jira, and the skill reads
# it instead of calling Jira. The harness src, expanded with the job's
# variables, must be the file the pre-script wrote.
TRIAGE_HARNESS="${SCRIPT_DIR}/../harness/triage.yaml"
COMPONENTS_SKILL="${SCRIPT_DIR}/../skills/jira-components/SKILL.md"
check_component "jira-components-harness-mounts-file" \
  grep -qxF '      - src: ${RUNNER_TEMP}/fullsend-triage-components/run-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-${GITHUB_JOB}-${CI_JOB_ID}/components.json' "${TRIAGE_HARNESS}"
harness_components_src() {
  local line
  line=$(sed -n 's/^      - src: \(\${RUNNER_TEMP}\/fullsend-triage-components\/.*\)$/\1/p' "${TRIAGE_HARNESS}")
  # fullsend expands an unset variable to empty; do the same under set -u.
  ( set +u; eval "printf '%s' \"${line}\"" )
}
# GitHub identity.
mock_fs_defaults
if run_component_test "jira-components-harness-path-github" "${JIRA_TEST_URL}"; then
  check_component "jira-components-harness-path-matches-github" \
    test "$(harness_components_src)" = "${COMP_FILE}" -a -f "$(harness_components_src)"
fi
# GitLab identity.
unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_JOB
export CI_JOB_ID="7003"
if run_component_test "jira-components-harness-path-gitlab" "${JIRA_TEST_URL}"; then
  check_component "jira-components-harness-path-matches-gitlab" \
    test "$(harness_components_src)" = "${COMP_ROOT}/run----7003/components.json" -a -f "$(harness_components_src)"
fi
unset CI_JOB_ID
export GITHUB_RUN_ID="1001" GITHUB_RUN_ATTEMPT="1" GITHUB_JOB="triage"
check_component "jira-components-harness-dest" \
  grep -qxF '        dest: /tmp/jira-components/components.json' "${TRIAGE_HARNESS}"
check_component "jira-components-skill-reads-file" \
  grep -qF '/tmp/jira-components/components.json' "${COMPONENTS_SKILL}"
check_component "jira-components-skill-no-rest" \
  bash -c "! grep -qE 'curl|/rest/api|JIRA_AUTH|JIRA_TOKEN' '${COMPONENTS_SKILL}'"

# --- GitLab origin validation (#1732) ---
# Self-managed GitLab on a non-default HTTPS port: the issue URL's scheme,
# host, and port must match the trusted CI server origin before any token is
# sent, and API requests must keep the port.

printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'
echo '{"labels":[]}'
exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

export FULLSEND_TRACKER="gitlab"
export GITLAB_TOKEN="fake-gitlab-token"
export CI_SERVER_URL="https://ce.example.test:34881"
export CI_SERVER_HOST="ce.example.test"

run_test "gitlab-custom-port-matching-origin-ok" \
  "https://ce.example.test:34881/group/project/-/issues/42" \
  "https://ce.example.test:34881/api/v4/projects/group%2Fproject/issues/42"

run_test "gitlab-custom-port-mismatched-port-fails" \
  "https://ce.example.test:8443/group/project/-/issues/42" \
  "does not match CI server origin" \
  "true" "true"

run_test "gitlab-custom-port-missing-port-fails" \
  "https://ce.example.test/group/project/-/issues/42" \
  "does not match CI server origin" \
  "true" "true"

run_test "gitlab-custom-port-http-scheme-fails" \
  "http://ce.example.test:34881/group/project/-/issues/42" \
  "does not match expected GitLab pattern" \
  "true" "true"

run_test "gitlab-custom-port-different-host-fails" \
  "https://evil.example.test:34881/group/project/-/issues/42" \
  "does not match CI server origin" \
  "true" "true"

# A non-HTTPS trusted origin fails closed, even for a matching host and port.
export CI_SERVER_URL="http://ce.example.test:34881"
run_test "gitlab-non-https-ci-server-url-fails" \
  "https://ce.example.test:34881/group/project/-/issues/42" \
  "CI_SERVER_URL is not an HTTPS origin" \
  "true" "true"

# CI_SERVER_URL host must match CI_SERVER_HOST.
export CI_SERVER_URL="https://evil.example.test:34881"
run_test "gitlab-ci-server-url-host-mismatch-fails" \
  "https://evil.example.test:34881/group/project/-/issues/42" \
  "does not match CI_SERVER_HOST" \
  "true" "true"

# Standard-port regression: gitlab.com with and without CI_SERVER_URL.
export CI_SERVER_URL="https://gitlab.com"
export CI_SERVER_HOST="gitlab.com"
run_test "gitlab-com-default-port-ok" \
  "https://gitlab.com/group/project/-/issues/42" \
  "https://gitlab.com/api/v4/projects/group%2Fproject/issues/42"

run_test "gitlab-com-unexpected-port-fails" \
  "https://gitlab.com:8443/group/project/-/issues/42" \
  "does not match CI server origin" \
  "true" "true"

unset CI_SERVER_URL
run_test "gitlab-com-no-ci-server-url-ok" \
  "https://gitlab.com/group/project/-/issues/42" \
  "https://gitlab.com/api/v4/projects/group%2Fproject/issues/42"

# GitLab has no components (#2350): the CLI reports them as unsupported, the
# file says so, and the issue is not read.
if run_component_test "gitlab-components-unsupported" "https://gitlab.com/group/project/-/issues/42"; then
  check_component "gitlab-components-unsupported-status" components_are '.' '{"status":"unsupported"}'
  check_component "gitlab-components-unsupported-list-only" \
    bash -c "grep -qF 'fullsend issues list-components --tracker gitlab' '${FS_LOG}' && ! grep -q 'issues get' '${FS_LOG}'"
fi

# A skip label on a GitLab issue (#2076) skips before any label change.
printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'
echo '{"labels":["skip-triage"]}'
exit 0
CURLMOCK
run_skip_test "gitlab-skip-triage-label-skips" \
  "https://gitlab.com/group/project/-/issues/42" skip "remove_labels="
check_skip_reason "gitlab-skip-reason-keeps-fs-triage" \
  "issue carries skip label 'skip-triage'; comment /fs-triage to triage it anyway"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "gitlab-fs-triage-override-runs" \
  "https://gitlab.com/group/project/-/issues/42" run "remove_labels=needs-info"
unset TRIAGE_SKIP_LABEL_OVERRIDE

unset CI_SERVER_HOST GITLAB_TOKEN

# --- GitHub host validation (#1865) ---
# The issue URL must be on the GitHub host the run executes against
# (GITHUB_SERVER_URL, default https://github.com), and REPO must parse as
# owner/repo for it. Mock gh logs to the same calls log as mock curl.

printf '#!/usr/bin/env bash\necho "gh $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/gh"
cat >> "${MOCK_BIN}/gh" <<'GHMOCK'
echo '[]'
exit 0
GHMOCK
chmod +x "${MOCK_BIN}/gh"

export FULLSEND_TRACKER="github"
export GH_TOKEN="fake-gh-token"
unset GITHUB_SERVER_URL
# GitHub runs stage issue images under RUNNER_TEMP (#2172); keep them in the
# test's own directory, not the CI runner's.
export RUNNER_TEMP="${TMPDIR}/runner-temp"

run_test "github-com-no-server-url-ok" \
  "https://github.com/test-org/test-repo/issues/42" \
  "gh api repos/test-org/test-repo/issues/42/labels"

export GITHUB_SERVER_URL="https://ghe.example.com"
run_test "github-custom-host-matching-url-ok" \
  "https://ghe.example.com/acme/widgets/issues/79" \
  "gh api repos/acme/widgets/issues/79/labels"

run_test "github-custom-host-github-com-url-fails" \
  "https://github.com/acme/widgets/issues/79" \
  "ISSUE_URL does not match expected pattern" \
  "true" "true"

run_test "github-custom-host-lookalike-host-fails" \
  "https://ghe.example.com.evil.test/acme/widgets/issues/79" \
  "ISSUE_URL does not match expected pattern" \
  "true" "true"

run_test "github-custom-host-non-numeric-issue-fails" \
  "https://ghe.example.com/acme/widgets/issues/abc" \
  "ISSUE_URL does not match expected pattern" \
  "true" "true"

run_test "github-custom-host-extra-path-fails" \
  "https://ghe.example.com/acme/widgets/extra/issues/79" \
  "ISSUE_URL does not match expected pattern" \
  "true" "true"

# A trailing slash on GITHUB_SERVER_URL still matches.
export GITHUB_SERVER_URL="https://ghe.example.com/"
run_test "github-server-url-trailing-slash-ok" \
  "https://ghe.example.com/acme/widgets/issues/79" \
  "gh api repos/acme/widgets/issues/79/labels"

# A non-HTTPS GITHUB_SERVER_URL fails closed.
export GITHUB_SERVER_URL="http://ghe.example.com"
run_test "github-non-https-server-url-fails" \
  "http://ghe.example.com/acme/widgets/issues/79" \
  "GITHUB_SERVER_URL is not an HTTPS origin" \
  "true" "true"
unset GITHUB_SERVER_URL

# Skip labels on a GitHub issue (#2076): the issue labels list (--jq
# '.[].name') reports the labels in MOCK_GH_ISSUE_LABELS.
MOCK_GH_ISSUE_LABELS="${TMPDIR}/mock-gh-issue-labels"
printf '#!/usr/bin/env bash\necho "gh $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/gh"
cat >> "${MOCK_BIN}/gh" <<GHMOCK
if [[ "\$2" == */issues/*/labels && "\$*" == *--paginate* ]]; then
  cat "${MOCK_GH_ISSUE_LABELS}"
  exit 0
fi
echo '[]'
exit 0
GHMOCK
chmod +x "${MOCK_BIN}/gh"

printf '%s\n' "kind/feature" "skip-triage" > "${MOCK_GH_ISSUE_LABELS}"
run_skip_test "github-skip-triage-label-skips" \
  "https://github.com/test-org/test-repo/issues/42" skip "-X DELETE"
check_skip_reason "github-skip-reason-keeps-fs-triage" \
  "issue carries skip label 'skip-triage'; comment /fs-triage to triage it anyway"

# With three skip labels the GitHub reason still names the first only.
printf '%s\n' "needs-design" "on-hold" "skip-triage" > "${MOCK_GH_ISSUE_LABELS}"
export TRIAGE_SKIP_LABELS="needs-design,on-hold"
run_skip_test "github-three-skip-labels-skip" \
  "https://github.com/test-org/test-repo/issues/42" skip "-X DELETE"
check_skip_reason "github-skip-reason-names-first-label" \
  "issue carries skip label 'needs-design'; comment /fs-triage to triage it anyway"
unset TRIAGE_SKIP_LABELS

for skip_state in 'fs:triage:skip' $'skip-triage\nfs:triage:skip'; do
  printf '%s\n' "${skip_state}" > "${MOCK_GH_ISSUE_LABELS}"
  run_skip_test "github-canonical-or-mixed-skip-label-skips" \
    "https://github.com/test-org/test-repo/issues/42" skip "-X DELETE"
  export TRIAGE_SKIP_LABEL_OVERRIDE="true"
  run_skip_test "github-canonical-skip-command-override-runs" \
    "https://github.com/test-org/test-repo/issues/42" run "labels/fs%3Atriage%3Aneeds-info -X DELETE"
  unset TRIAGE_SKIP_LABEL_OVERRIDE
done

printf '%s\n' "needs-design" > "${MOCK_GH_ISSUE_LABELS}"
export TRIAGE_SKIP_LABELS="needs-design"
run_skip_test "github-configured-skip-label-skips" \
  "https://github.com/test-org/test-repo/issues/42" skip "-X DELETE"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "github-fs-triage-override-runs" \
  "https://github.com/test-org/test-repo/issues/42" run "labels/needs-info -X DELETE"
unset TRIAGE_SKIP_LABELS TRIAGE_SKIP_LABEL_OVERRIDE

printf '%s\n' "bug" > "${MOCK_GH_ISSUE_LABELS}"
run_skip_test "github-no-skip-label-runs" \
  "https://github.com/test-org/test-repo/issues/42" run "labels/needs-info -X DELETE"

# GitHub has no components (#2350): an expected skip, not a failure.
if run_component_test "github-components-unsupported" "https://github.com/test-org/test-repo/issues/42"; then
  check_component "github-components-unsupported-status" components_are '.' '{"status":"unsupported"}'
  check_component "github-components-unsupported-list-only" \
    bash -c "grep -qF 'fullsend issues list-components --tracker github --project test-org/test-repo' '${FS_LOG}' && ! grep -q 'issues get' '${FS_LOG}'"
  check_component "github-components-unsupported-no-warning" \
    bash -c "! grep -q '::warning::Cannot read' '${TMPDIR}/stdout.log'"
fi

# --- Issue images (#2172) ---
# pre-triage stages only images posted by the issue author or by a user whose
# role is admin, maintain or write, under RUNNER_TEMP, for harness/triage.yaml
# to copy into the sandbox. The gh mock serves the rendered issue and comments
# from fixtures and each poster's permission from MOCK_GH_PERMS/<login> (no
# file: the lookup fails). The curl mock fails URLs ending in fail.png, serves
# text.png as text/html, and anything else as image/png.
IMG_DIR="${RUNNER_TEMP}/fullsend-triage-images"
MOCK_GH_ISSUE="${TMPDIR}/mock-gh-issue.json"
MOCK_GH_COMMENTS="${TMPDIR}/mock-gh-comments.json"
MOCK_GH_PERMS="${TMPDIR}/mock-gh-perms"
mkdir -p "${MOCK_GH_PERMS}"
printf '' > "${MOCK_GH_ISSUE_LABELS}"

printf '#!/usr/bin/env bash\necho "gh $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/gh"
cat >> "${MOCK_BIN}/gh" <<GHMOCK
endpoint="" jq_expr=""
prev=""
for arg in "\$@"; do
  [[ "\${prev}" == "--jq" ]] && jq_expr="\${arg}"
  [[ "\${arg}" == repos/* ]] && endpoint="\${arg}"
  prev="\${arg}"
done
case "\${endpoint}" in
  */issues/*/labels|*/issues/*/labels/*)
    [[ "\$*" == *--paginate* ]] && { cat "${MOCK_GH_ISSUE_LABELS}"; exit 0; }
    echo '[]'; exit 0 ;;
  */issues/*/comments) cat "${MOCK_GH_COMMENTS}"; exit 0 ;;
  */issues/[0-9]*) cat "${MOCK_GH_ISSUE}"; exit 0 ;;
  */collaborators/*/permission)
    login="\${endpoint%/permission}"; login="\${login##*/}"
    [[ -f "${MOCK_GH_PERMS}/\${login}" ]] || { echo "HTTP 404" >&2; exit 1; }
    jq -r "\${jq_expr}" "${MOCK_GH_PERMS}/\${login}"; exit 0 ;;
esac
echo '[]'
exit 0
GHMOCK
chmod +x "${MOCK_BIN}/gh"

printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'
out="" url="" prev=""
for arg in "$@"; do
  [[ "${prev}" == "--output" ]] && out="${arg}"
  [[ "${arg}" == https://* ]] && url="${arg}"
  prev="${arg}"
done
path="${url%%\?*}"
case "${path}" in
  *fail.png) exit 22 ;;
  *text.png) printf '<html>' > "${out}"; printf 'text/html; charset=utf-8' ;;
  *) printf 'PNG' > "${out}"; printf 'image/png' ;;
esac
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

# perm LOGIN ROLE_NAME PERMISSION — the collaborator permission response.
perm() {
  jq -n --arg r "$2" --arg p "$3" '{role_name: $r, permission: $p}' > "${MOCK_GH_PERMS}/$1"
}
perm bob write write
perm erin maintain write
perm ada admin admin
perm cora custom-reviewer write
perm carol read read
perm dave triage read
perm mia write read

# html IMAGE_NAME... — rendered HTML with one private image per name.
html() {
  local name out=""
  for name in "$@"; do
    out+="<p><img src=\"https://private-user-images.githubusercontent.com/1/${name}?jwt=tok&amp;x=1\"></p>"
  done
  printf '%s' "${out}"
}

# comment LOGIN IMAGE_NAME... — one rendered comment; an empty LOGIN is a
# deleted account (user null).
comment() {
  local login="$1"; shift
  jq -nc --arg l "${login}" --arg h "$(html "$@")" \
    '{user: (if $l == "" then null else {login: $l} end), body_html: $h}'
}

jq -n --arg h "$(html a1.png diagram.svg)" '{user: {login: "alice"}, body_html: $h}' > "${MOCK_GH_ISSUE}"
{
  comment bob b1.png
  comment carol c1.png
  comment dave d1.png
  comment erin e1.jpg
  comment frank f1.png
  comment mia m1.png
  comment "" g1.png
  comment ada ad1.gif
  comment cora co1.webp
  comment alice a2.png demo.mp4
  comment bob text.png fail.png
  comment carol c2.png
} | jq -s '.' > "${MOCK_GH_COMMENTS}"

# run_image_test NAME — run pre-triage on the GitHub issue; it must succeed.
run_image_test() {
  local test_name="$1" exit_code=0
  : > "${CURL_LOG}"
  (ISSUE_URL="https://github.com/test-org/test-repo/issues/42" bash "${PRE_SCRIPT}") \
    > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

# check NAME CONDITION... — PASS when the command succeeds.
check() {
  local test_name="$1"; shift
  if "$@"; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name}"
    [[ -f "${IMG_DIR}/manifest.json" ]] && cat "${IMG_DIR}/manifest.json"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
}

manifest_is() { [[ "$(jq -c "$1" "${IMG_DIR}/manifest.json" 2>/dev/null)" == "$2" ]]; }

if run_image_test "github-images-mixed-posters"; then
  # Author (body and comment), write, maintain, admin and a custom role with
  # write permission are staged, in order; the svg and mp4 are skipped.
  check "github-images-allowed-posters-staged" manifest_is '[.images[].posted_by]' \
    '["alice","bob","erin","ada","cora","alice"]'
  check "github-images-body-first" manifest_is '.images[0]' \
    '{"file":"image-1","source":"issue body","posted_by":"alice","content_type":"image/png"}'
  check "github-images-files-staged" test -f "${IMG_DIR}/image-1" -a -f "${IMG_DIR}/image-6"
  # read, triage, role_name write with permission read, failed lookup and a
  # deleted account: five posters, six images (carol posted two).
  check "github-images-unauthorized-omitted-and-counted" manifest_is '.omitted' '6'
  # text/html and a failed download are counted, and their files removed.
  check "github-images-unreadable-counted" manifest_is '.unreadable' '2'
  check "github-images-unreadable-files-removed" test ! -e "${IMG_DIR}/image-7" -a ! -e "${IMG_DIR}/image-8"
  check "github-images-svg-video-not-downloaded" \
    bash -c "! grep -qE 'diagram\.svg|demo\.mp4' '${CURL_LOG}'"
  check "github-images-no-unauthorized-download" \
    bash -c "! grep -qE '/(c1|c2|d1|f1|m1|g1)\.png' '${CURL_LOG}'"
  check "github-images-curl-carries-no-token" \
    bash -c "! grep -E '^curl ' '${CURL_LOG}' | grep -qiE 'authorization|fake-gh-token'"
  check "github-images-permission-looked-up-once" \
    test "$(grep -c 'collaborators/carol/permission' "${CURL_LOG}")" -eq 1
  check "github-images-author-not-looked-up" \
    bash -c "! grep -q 'collaborators/alice/permission' '${CURL_LOG}'"
  check "github-images-signed-url-not-logged" \
    bash -c "! grep -q 'jwt=' '${TMPDIR}/stdout.log'"
fi

# More than 10 allowed images: only the first 10 are downloaded and staged.
jq -n --arg h "$(html i1.png i2.png i3.png i4.png i5.png i6.png i7.png i8.png i9.png i10.png i11.png i12.png)" \
  '{user: {login: "alice"}, body_html: $h}' > "${MOCK_GH_ISSUE}"
echo '[]' > "${MOCK_GH_COMMENTS}"
if run_image_test "github-images-limit"; then
  check "github-images-limit-ten-staged" manifest_is '.images | length' '10'
  check "github-images-limit-no-eleventh-file" test ! -e "${IMG_DIR}/image-11"
  check "github-images-limit-ten-downloads" test "$(grep -c '^curl ' "${CURL_LOG}")" -eq 10
fi

# No images: an empty manifest, so the agent knows the check ran.
jq -n '{user: {login: "alice"}, body_html: "<p>text only</p>"}' > "${MOCK_GH_ISSUE}"
if run_image_test "github-images-none"; then
  check "github-images-none-empty-manifest" manifest_is '.' '{"images":[],"omitted":0,"unreadable":0}'
  check "github-images-stale-files-removed" test ! -e "${IMG_DIR}/image-1"
fi

# The images cannot be listed: triage still runs, with no manifest.
echo 'not json' > "${MOCK_GH_ISSUE}"
if run_image_test "github-images-listing-fails"; then
  check "github-images-listing-fails-no-manifest" test ! -e "${IMG_DIR}/manifest.json"
  check "github-images-listing-fails-warns" grep -qF "Cannot list the images" "${TMPDIR}/stdout.log"
fi

# Without RUNNER_TEMP nothing is staged and triage still runs.
jq -n --arg h "$(html a1.png)" '{user: {login: "alice"}, body_html: $h}' > "${MOCK_GH_ISSUE}"
saved_runner_temp="${RUNNER_TEMP}"
unset RUNNER_TEMP
if run_image_test "github-images-no-runner-temp"; then
  check "github-images-no-runner-temp-no-download" bash -c "! grep -q '^curl ' '${CURL_LOG}'"
fi
export RUNNER_TEMP="${saved_runner_temp}"

# The harness copies the staged files and gives the sandbox no image-host route.
TRIAGE_HARNESS="${SCRIPT_DIR}/../harness/triage.yaml"
check "github-images-harness-no-attachment-provider" \
  bash -c "! grep -qF 'github-attachments' '${TRIAGE_HARNESS}'"
check "github-images-harness-mounts-manifest" \
  grep -qF 'src: ${RUNNER_TEMP}/fullsend-triage-images/manifest.json' "${TRIAGE_HARNESS}"
for slot in 1 2 3 4 5 6 7 8 9 10; do
  check "github-images-harness-mounts-slot-${slot}" \
    grep -qxF "      - src: \${RUNNER_TEMP}/fullsend-triage-images/image-${slot}" "${TRIAGE_HARNESS}"
done

unset GH_TOKEN

# --- Summary ---

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
