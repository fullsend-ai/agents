#!/usr/bin/env bash
# pre-triage-test.sh — Test pre-triage.sh with the Jira, GitLab, and GitHub
# trackers.
#
# Uses mock fullsend, curl and gh commands to capture calls without hitting
# Jira Cloud, GitLab, or GitHub. Labels are read and reset through the mock
# fullsend CLI on every tracker.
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

# Mock curl: record calls and answer the Jira token endpoint.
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

exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

# Mock fullsend. Each call is logged to FS_LOG with the Jira credentials the
# environment gave it (email-env, client-env, token-env; never the values of
# secrets). Tests reset FS_LOG before every run.
#
# Labels (#2315): pre-triage reads the issue's labels with `fullsend issues
# get` and removes each triage label with `fullsend issues remove-label`, on
# every tracker. A `get` before any list-components call in the run is a
# label read: it prints {"labels": <MOCK_LABELS_FILE>} and exits with
# MOCK_FS_LABELS_RC. remove-label logs "<tracker> <project>#<number> <label>"
# to LABEL_LOG, exits 12 (refused) for a label listed in MOCK_FS_DENY_LABELS
# and 1 for one listed in MOCK_FS_FAIL_LABELS (one per line), and otherwise
# succeeds. It does not change MOCK_LABELS_FILE, which holds the labels the
# issue carries after the reset.
#
# Components (#2350): pre-triage reads the components with `fullsend issues
# list-components` and then `fullsend issues get`. GitHub and GitLab exit 14
# (no components), as the CLI does. On Jira, list-components prints
# MOCK_FS_LIST and exits with MOCK_FS_LIST_RC; the get after it prints
# MOCK_FS_GET and exits with MOCK_FS_GET_RC.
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
LABEL_LOG="${TMPDIR}/label-calls.log"
MOCK_FS_LABELS_RC="${TMPDIR}/mock-fs-labels-rc"
MOCK_FS_DENY_LABELS="${TMPDIR}/mock-fs-deny-labels"
MOCK_FS_FAIL_LABELS="${TMPDIR}/mock-fs-fail-labels"
echo 0 > "${MOCK_FS_LABELS_RC}"
: > "${MOCK_FS_DENY_LABELS}"
: > "${MOCK_FS_FAIL_LABELS}"
cat > "${MOCK_BIN}/fullsend" <<FSMOCK
#!/usr/bin/env bash
components_read=false
grep -q ' list-components ' "${FS_LOG}" 2>/dev/null && components_read=true
printf 'fullsend %s email-env=%s client-env=%s token-env=%s\n' "\$*" \
  "\${FULLSEND_JIRA_EMAIL-unset}" "\${FULLSEND_JIRA_CLIENT_ID:+set}" "\${FULLSEND_JIRA_TOKEN:+set}" >> "${FS_LOG}"
tracker="" project="" number="" label="" prev=""
for arg in "\$@"; do
  case "\${prev}" in
    --tracker) tracker="\${arg}" ;;
    --project) project="\${arg}" ;;
    --number) number="\${arg}" ;;
    --label) label="\${arg}" ;;
  esac
  prev="\${arg}"
done
if [[ "\$2" == "get" && "\${components_read}" == "false" ]]; then
  jq -cn --argjson l "\$(cat "${MOCK_LABELS_FILE}")" '{number: 42, title: "t", labels: \$l}'
  exit "\$(cat "${MOCK_FS_LABELS_RC}")"
fi
if [[ "\$2" == "remove-label" ]]; then
  printf '%s %s#%s %s\n' "\${tracker}" "\${project}" "\${number}" "\${label}" >> "${LABEL_LOG}"
  if grep -qxF -- "\${label}" "${MOCK_FS_DENY_LABELS}"; then
    echo "Error: \${project} is not allowed: add it to allowed_targets" >&2
    exit 12
  fi
  if grep -qxF -- "\${label}" "${MOCK_FS_FAIL_LABELS}"; then
    echo "Error: remove-label \${label}: API returned 500" >&2
    exit 1
  fi
  exit 0
fi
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

# reset_logs — clear the call logs before a run.
reset_logs() {
  : > "${CURL_LOG}"
  : > "${FS_LOG}"
  : > "${LABEL_LOG}"
}

# no_component_read — the run read no components.
no_component_read() { ! grep -q ' list-components ' "${FS_LOG}"; }

# no_get_after_list — no `issues get` followed the components list.
no_get_after_list() { ! sed -n '/ list-components /,$p' "${FS_LOG}" | grep -q 'issues get'; }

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

  reset_logs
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
    if [[ "${expect_no_mutation}" == "true" ]] && [[ -s "${CURL_LOG}" || -s "${FS_LOG}" ]]; then
      echo "FAIL: ${test_name} — expected no mutation but curl or the fullsend CLI was called"
      cat "${CURL_LOG}" "${FS_LOG}"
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

  if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${CURL_LOG}" "${FS_LOG}"; then
    echo "FAIL: ${test_name} — expected call pattern '${expected_pattern}' not found"
    echo "Actual curl and fullsend calls:"
    cat "${CURL_LOG}" "${FS_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Valid Jira issue URL: parses and strips each triage control label through
# the fullsend CLI, sending no REST request.
echo '[]' > "${MOCK_LABELS_FILE}"
run_test "jira-valid-url-resets-labels" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "fullsend issues remove-label --tracker jira --project TESTPROJ --number 42 --label needs-info"
if grep -qF "/rest/api/" "${CURL_LOG}"; then
  echo "FAIL: jira-label-reset-no-rest-call — curl sent a REST request"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-label-reset-no-rest-call"
fi

run_test "jira-valid-url-resets-pr-open-label" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--number 42 --label pr-open"

run_test "jira-valid-url-resets-completed-label" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--number 42 --label completed"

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

# A control label still present after stripping fails verification (removal
# is attempted, but the post-strip verification read still reports it).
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
if [[ -s "${LABEL_LOG}" ]]; then
  echo "FAIL: jira-skip-label-read-failure-no-mutation — labels changed after a failed read"
  cat "${LABEL_LOG}"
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
  reset_logs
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
    if grep -qF -- "${mutation_pattern}" "${CURL_LOG}" "${FS_LOG}"; then
      echo "FAIL: ${test_name} — skipped run changed labels"
      cat "${CURL_LOG}" "${FS_LOG}"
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
    if ! grep -qF -- "${mutation_pattern}" "${CURL_LOG}" "${FS_LOG}"; then
      echo "FAIL: ${test_name} — expected the label reset"
      cat "${CURL_LOG}" "${FS_LOG}"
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
run_skip_test "jira-skip-triage-label-skips" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-asks-for-labels" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'skip-triage'"

for skip_state in '["fs:triage:skip"]' '["skip-triage","fs:triage:skip"]'; do
  echo "${skip_state}" > "${MOCK_LABELS_FILE}"
  run_skip_test "jira-canonical-or-mixed-skip-label-skips" "${JIRA_TEST_URL}" skip "remove-label"
  export TRIAGE_SKIP_LABEL_OVERRIDE="true"
  run_skip_test "jira-canonical-skip-command-override-runs" "${JIRA_TEST_URL}" run "--label fs:triage:needs-info"
  unset TRIAGE_SKIP_LABEL_OVERRIDE
done

echo '["area/api","needs-design"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS=" other-label , needs-design"
run_skip_test "jira-configured-skip-label-skips" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-configured-skip-reason-asks-for-labels" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'needs-design'"
unset TRIAGE_SKIP_LABELS
run_skip_test "jira-unconfigured-label-runs" "${JIRA_TEST_URL}" run "--label needs-info"

# On Jira the reason names every skip label: removing only the first leaves
# the issue skipped, so adding fs:triage:ready again would start nothing.
echo '["needs-design","area/api","fs:triage:skip"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="needs-design"
run_skip_test "jira-two-skip-labels-skip" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-names-every-label" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: 'needs-design', 'fs:triage:skip'"
# The Jira reason names the labels as they are on the issue: the person
# removes them by name, and nothing decodes the GitHub-log escaping.
echo '["team::review","50%done"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="team::review,50%done"
run_skip_test "jira-skip-labels-with-symbols-skip" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-names-labels-as-set" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: 'team::review', '50%done'"
echo '["team::review"]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-skip-label-with-symbols-skips" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-names-label-as-set" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'team::review'"
# fullsend turns the reason from Markdown into Jira's ADF, so \ ` * _ & get
# a backslash; [ and < none, since fullsend escapes them itself.
printf '%s\n' '["_wip_","*urgent*","R&D","a\\b","a`b","[wip]","<x>"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS='_wip_,*urgent*,R&D,a\b,a`b,[wip],<x>'
run_skip_test "jira-skip-labels-with-markdown-skip" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-escapes-markdown" \
  "issue carries skip labels; to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: '\\_wip\\_', '\\*urgent\\*', 'R\\&D', 'a\\\\b', 'a\\\`b', '[wip]', '<x>'"
echo '["_wip_"]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-skip-label-with-markdown-skips" "${JIRA_TEST_URL}" skip "remove-label"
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
run_skip_test "jira-repeated-skip-label-skips" "${JIRA_TEST_URL}" skip "remove-label"
check_skip_reason "jira-skip-reason-names-repeated-label-once" \
  "issue carries a skip label; to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: 'fs:triage:skip'"
unset TRIAGE_SKIP_LABELS

echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "jira-fs-triage-override-runs" "${JIRA_TEST_URL}" run "--label needs-info"
unset TRIAGE_SKIP_LABEL_OVERRIDE

# An empty TRIAGE_SKIP_LABELS entry must not match every label.
echo '["bug"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS=","
run_skip_test "jira-empty-configured-label-runs" "${JIRA_TEST_URL}" run "--label needs-info"
unset TRIAGE_SKIP_LABELS

echo '[]' > "${MOCK_LABELS_FILE}"
run_skip_test "jira-no-skip-label-runs" "${JIRA_TEST_URL}" run "--label needs-info"

# JIRA_BASE_URL with trailing slash should still match the parsed URL.
export JIRA_BASE_URL="https://test.atlassian.net/"
run_test "jira-base-url-trailing-slash-ok" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--label needs-info"
unset JIRA_BASE_URL

# More than one trailing slash must normalise too.
export JIRA_BASE_URL="https://test.atlassian.net//"
run_test "jira-base-url-multiple-trailing-slashes-ok" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--label needs-info"
unset JIRA_BASE_URL

# --- JIRA_API_URL (#1876) ---
# The label reads and reset go through the fullsend CLI, which takes the site
# and API gateway from its config, so pre-triage sends no REST request with
# JIRA_API_URL set either.
export JIRA_API_URL="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555//"
run_test "jira-api-url-labels-via-cli" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "fullsend issues remove-label --tracker jira --project TESTPROJ --number 42 --label needs-info"
if grep -qF "/rest/api/" "${CURL_LOG}"; then
  echo "FAIL: jira-api-url-no-rest-calls — curl sent a REST request"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-api-url-no-rest-calls"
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
# the CLI gets FULLSEND_JIRA_EMAIL for Basic auth, without it (unset, empty,
# or blank) only the service-account token, for Bearer auth.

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
run_test "jira-email-cli-gets-token-and-email" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--label needs-info"
if grep -q 'issues remove-label .* email-env=triage@example.com client-env= token-env=set$' "${FS_LOG}" \
  && ! grep -qF "fake-jira-token" "${FS_LOG}"; then
  echo "PASS: jira-email-cli-env-not-argv"
else
  echo "FAIL: jira-email-cli-env-not-argv — CLI did not get the token and email through the environment"
  cat "${FS_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# Unset, empty, and whitespace-only emails all mean "no email": the CLI gets
# the token and no FULLSEND_JIRA_EMAIL, even an inherited one.
for email_case in unset empty blank; do
  case "${email_case}" in
    unset) unset JIRA_USER_EMAIL ;;
    empty) export JIRA_USER_EMAIL="" ;;
    blank) export JIRA_USER_EMAIL="  " ;;
  esac
  FULLSEND_JIRA_EMAIL="inherited@example.com" run_test "jira-email-${email_case}-cli-gets-token" \
    "https://test.atlassian.net/browse/TESTPROJ-42" \
    "--label needs-info"
  if grep -q 'issues remove-label .* email-env=unset client-env= token-env=set$' "${FS_LOG}" \
    && ! grep -qF "inherited@example.com" "${FS_LOG}"; then
    echo "PASS: jira-email-${email_case}-cli-no-email"
  else
    echo "FAIL: jira-email-${email_case}-cli-no-email — CLI got an email without a configured one"
    cat "${FS_LOG}"
    FAILURES=$((FAILURES + 1))
  fi
done
export JIRA_USER_EMAIL="triage@example.com"

# --- OAuth 2.0 client credentials (#1926) ---
# With only the client credentials, the token minted at load time is masked,
# the CLI gets the client variables and no token, and the secret reaches no
# command line or output.
JIRA_CLIENT_SECRET_VALUE="client-secret-DO-NOT-LEAK"
export JIRA_TOKEN=""
export FULLSEND_JIRA_CLIENT_ID="client-id-1"
export FULLSEND_JIRA_CLIENT_SECRET="${JIRA_CLIENT_SECRET_VALUE}"
export JIRA_API_URL="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
run_test "jira-client-credentials-cli-gets-client-vars" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--label needs-info"
if ! grep -q 'issues remove-label .* client-env=set token-env=$' "${FS_LOG}" \
  || grep -qF "/rest/api/" "${CURL_LOG}" \
  || ! grep -qx "::add-mask::minted-access-token" "${TMPDIR}/stdout.log" \
  || grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${CURL_LOG}" "${FS_LOG}" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira-client-credentials-masked-and-secret-hidden"
  cat "${CURL_LOG}" "${FS_LOG}" "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-client-credentials-masked-and-secret-hidden"
fi

# The documented setup maps only the client variables, so JIRA_TOKEN is
# unset, not empty; the script runs under set -u.
unset JIRA_TOKEN
run_test "jira-client-credentials-token-unset" \
  "https://test.atlassian.net/browse/TESTPROJ-42" \
  "--label needs-info"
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
  reset_logs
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

# components_list_only CALL — the run listed the components with CALL and did
# not read the issue's components after it.
components_list_only() { grep -qF -- "$1" "${FS_LOG}" && no_get_after_list; }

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
  check_component "jira-components-list-denied-no-get" no_get_after_list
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
  check_component "jira-components-no-runner-temp-no-read" no_component_read
fi
export RUNNER_TEMP="${saved_runner_temp}"
rm -rf "${COMP_ROOT}"
unset GITHUB_RUN_ID
if run_component_test "jira-components-no-job-identifier" "${JIRA_TEST_URL}"; then
  check_component "jira-components-no-job-identifier-no-read" no_component_read
  check_component "jira-components-no-job-identifier-no-dir" test ! -e "${COMP_ROOT}"
fi
export GITHUB_RUN_ID="1001"

# A skipped issue stages nothing.
echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
rm -rf "${COMP_ROOT}"
if run_component_test "jira-components-skipped-issue" "${JIRA_TEST_URL}"; then
  check_component "jira-components-skipped-issue-no-read" no_component_read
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
# sent. The labels are then read and reset through the fullsend CLI, with no
# curl request.

export FULLSEND_TRACKER="gitlab"
export GITLAB_TOKEN="fake-gitlab-token"
export CI_SERVER_URL="https://ce.example.test:34881"
export CI_SERVER_HOST="ce.example.test"
echo '[]' > "${MOCK_LABELS_FILE}"

run_test "gitlab-custom-port-matching-origin-ok" \
  "https://ce.example.test:34881/group/project/-/issues/42" \
  "fullsend issues remove-label --tracker gitlab --project group/project --number 42 --label needs-info"
if [[ -s "${CURL_LOG}" ]]; then
  echo "FAIL: gitlab-label-reset-no-curl — curl was called"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: gitlab-label-reset-no-curl"
fi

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
  "fullsend issues remove-label --tracker gitlab --project group/project --number 42 --label needs-info"

run_test "gitlab-com-unexpected-port-fails" \
  "https://gitlab.com:8443/group/project/-/issues/42" \
  "does not match CI server origin" \
  "true" "true"

unset CI_SERVER_URL
run_test "gitlab-com-no-ci-server-url-ok" \
  "https://gitlab.com/group/project/-/issues/42" \
  "fullsend issues remove-label --tracker gitlab --project group/project --number 42 --label needs-info"

# GitLab has no components (#2350): the CLI reports them as unsupported, the
# file says so, and the issue is not read.
if run_component_test "gitlab-components-unsupported" "https://gitlab.com/group/project/-/issues/42"; then
  check_component "gitlab-components-unsupported-status" components_are '.' '{"status":"unsupported"}'
  check_component "gitlab-components-unsupported-list-only" \
    components_list_only "fullsend issues list-components --tracker gitlab"
fi

# A skip label on a GitLab issue (#2076) skips before any label change.
echo '["skip-triage"]' > "${MOCK_LABELS_FILE}"
run_skip_test "gitlab-skip-triage-label-skips" \
  "https://gitlab.com/group/project/-/issues/42" skip "remove-label"
check_skip_reason "gitlab-skip-reason-keeps-fs-triage" \
  "issue carries skip label 'skip-triage'; comment /fs-triage to triage it anyway"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "gitlab-fs-triage-override-runs" \
  "https://gitlab.com/group/project/-/issues/42" run "--label needs-info"
unset TRIAGE_SKIP_LABEL_OVERRIDE
echo '[]' > "${MOCK_LABELS_FILE}"

unset CI_SERVER_HOST GITLAB_TOKEN

# --- GitHub host validation (#1865) ---
# The issue URL must be on the GitHub host the run executes against
# (GITHUB_SERVER_URL, default https://github.com), and REPO must parse as
# owner/repo for it. Mock gh logs to the same calls log as mock curl. The
# labels are read and reset through the fullsend CLI, not gh.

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
  "fullsend issues remove-label --tracker github --project test-org/test-repo --number 42 --label needs-info"
if grep -q '/labels' "${CURL_LOG}"; then
  echo "FAIL: github-label-reset-no-gh-labels-call — gh called the labels API"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: github-label-reset-no-gh-labels-call"
fi

export GITHUB_SERVER_URL="https://ghe.example.com"
run_test "github-custom-host-matching-url-ok" \
  "https://ghe.example.com/acme/widgets/issues/79" \
  "fullsend issues remove-label --tracker github --project acme/widgets --number 79 --label needs-info"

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
  "fullsend issues remove-label --tracker github --project acme/widgets --number 79 --label needs-info"

# A non-HTTPS GITHUB_SERVER_URL fails closed.
export GITHUB_SERVER_URL="http://ghe.example.com"
run_test "github-non-https-server-url-fails" \
  "http://ghe.example.com/acme/widgets/issues/79" \
  "GITHUB_SERVER_URL is not an HTTPS origin" \
  "true" "true"
unset GITHUB_SERVER_URL

# Skip labels on a GitHub issue (#2076): the mock `fullsend issues get`
# reports the labels in MOCK_LABELS_FILE.
echo '["kind/feature","skip-triage"]' > "${MOCK_LABELS_FILE}"
run_skip_test "github-skip-triage-label-skips" \
  "https://github.com/test-org/test-repo/issues/42" skip "remove-label"
check_skip_reason "github-skip-reason-keeps-fs-triage" \
  "issue carries skip label 'skip-triage'; comment /fs-triage to triage it anyway"

# With three skip labels the GitHub reason still names the first only.
echo '["needs-design","on-hold","skip-triage"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="needs-design,on-hold"
run_skip_test "github-three-skip-labels-skip" \
  "https://github.com/test-org/test-repo/issues/42" skip "remove-label"
check_skip_reason "github-skip-reason-names-first-label" \
  "issue carries skip label 'needs-design'; comment /fs-triage to triage it anyway"
unset TRIAGE_SKIP_LABELS

for skip_state in '["fs:triage:skip"]' '["skip-triage","fs:triage:skip"]'; do
  echo "${skip_state}" > "${MOCK_LABELS_FILE}"
  run_skip_test "github-canonical-or-mixed-skip-label-skips" \
    "https://github.com/test-org/test-repo/issues/42" skip "remove-label"
  export TRIAGE_SKIP_LABEL_OVERRIDE="true"
  run_skip_test "github-canonical-skip-command-override-runs" \
    "https://github.com/test-org/test-repo/issues/42" run "--label fs:triage:needs-info"
  unset TRIAGE_SKIP_LABEL_OVERRIDE
done

echo '["needs-design"]' > "${MOCK_LABELS_FILE}"
export TRIAGE_SKIP_LABELS="needs-design"
run_skip_test "github-configured-skip-label-skips" \
  "https://github.com/test-org/test-repo/issues/42" skip "remove-label"
export TRIAGE_SKIP_LABEL_OVERRIDE="true"
run_skip_test "github-fs-triage-override-runs" \
  "https://github.com/test-org/test-repo/issues/42" run "--label needs-info"
unset TRIAGE_SKIP_LABELS TRIAGE_SKIP_LABEL_OVERRIDE

echo '["bug"]' > "${MOCK_LABELS_FILE}"
run_skip_test "github-no-skip-label-runs" \
  "https://github.com/test-org/test-repo/issues/42" run "--label needs-info"

# GitHub has no components (#2350): an expected skip, not a failure.
if run_component_test "github-components-unsupported" "https://github.com/test-org/test-repo/issues/42"; then
  check_component "github-components-unsupported-status" components_are '.' '{"status":"unsupported"}'
  check_component "github-components-unsupported-list-only" \
    components_list_only "fullsend issues list-components --tracker github --project test-org/test-repo"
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
echo '[]' > "${MOCK_LABELS_FILE}"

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
  reset_logs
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

# --- Label reset through the fullsend CLI, per tracker (#2315) ---
# On every tracker pre-triage reads the issue's labels with `fullsend issues
# get` and removes each triage label, in order, with `fullsend issues
# remove-label`; the calls differ only in --tracker, --project and --number.
# A refused or failed removal is reported and the reset goes on; the
# verification read then decides the outcome. No label operation uses gh or
# curl.
EXPECTED_RESET_LABELS="needs-info ready-to-code duplicate feature question not-planned completed pr-open fs:triage:needs-info fs:code:ready fs:triage:duplicate fs:triage:category/feature fs:triage:question fs:triage:not-planned fs:triage:completed fs:code:pr-open"

# label_case_url TRACKER / label_case_target TRACKER — the test issue's URL
# and the "<project>#<number>" the CLI must get for it.
label_case_url() {
  case "$1" in
    github) echo "https://github.com/test-org/test-repo/issues/42" ;;
    gitlab) echo "https://gitlab.com/group/project/-/issues/42" ;;
    jira) echo "https://test.atlassian.net/browse/TESTPROJ-42" ;;
  esac
}
label_case_target() {
  case "$1" in
    github) echo "test-org/test-repo#42" ;;
    gitlab) echo "group/project#42" ;;
    jira) echo "TESTPROJ#42" ;;
  esac
}

# run_label_case TRACKER — run pre-triage on TRACKER's test issue with that
# tracker's credentials and no RUNNER_TEMP (no images or components are
# staged). Sets LABEL_CASE_RC.
run_label_case() {
  local tracker="$1"
  reset_logs
  LABEL_CASE_RC=0
  (
    unset RUNNER_TEMP CI_SERVER_URL GITHUB_SERVER_URL JIRA_API_URL FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET
    ISSUE_URL="$(label_case_url "${tracker}")"
    export FULLSEND_TRACKER="${tracker}" ISSUE_URL
    export GH_TOKEN="fake-gh-token" GITLAB_TOKEN="fake-gitlab-token" CI_SERVER_HOST="gitlab.com"
    export JIRA_TOKEN="fake-jira-token" JIRA_USER_EMAIL="triage@example.com"
    bash "${PRE_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || LABEL_CASE_RC=$?
}

# label_case_result NAME FAILURE — PASS when FAILURE is empty.
label_case_result() {
  if [[ -z "$2" ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 — $2"
    cat "${LABEL_LOG}" "${FS_LOG}" "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
}

# removed_labels — the labels remove-label was called with, space-separated,
# in call order.
removed_labels() { cut -d' ' -f3- "${LABEL_LOG}" | paste -sd' ' -; }

# label_calls_normalized — the label reads and removals, without the
# tracker, project, number and credential fields.
label_calls_normalized() {
  grep -E '^fullsend issues (get|remove-label) ' "${FS_LOG}" \
    | sed -E 's/ --tracker [^ ]+//; s/ --project [^ ]+//; s/ --number [^ ]+//; s/ email-env=.*$//'
}

for tracker in github gitlab jira; do
  target="$(label_case_target "${tracker}")"

  # Every triage label is removed, in order, from the triaged issue. Labels
  # the issue lacks are removed without error (the CLI's no-op).
  echo '[]' > "${MOCK_LABELS_FILE}"
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -ne 0 ]]; then
    failure="exit code ${LABEL_CASE_RC}"
  elif [[ "$(removed_labels)" != "${EXPECTED_RESET_LABELS}" ]]; then
    failure="labels not removed in order: $(removed_labels)"
  elif grep -qvF "${tracker} ${target} " "${LABEL_LOG}"; then
    failure="a removal targeted another tracker or issue"
  elif grep -qE '/rest/api/|/api/v4/|/labels' "${CURL_LOG}"; then
    failure="gh or curl was called for a label operation"
  fi
  label_case_result "${tracker}-label-reset-via-cli" "${failure}"
  label_calls_normalized > "${TMPDIR}/label-calls-${tracker}"

  # A refused removal of a label the issue lacks: a warning, the rest of the
  # reset, and success.
  echo '[]' > "${MOCK_LABELS_FILE}"
  echo "duplicate" > "${MOCK_FS_DENY_LABELS}"
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -ne 0 ]]; then
    failure="exit code ${LABEL_CASE_RC}"
  elif [[ "$(removed_labels)" != "${EXPECTED_RESET_LABELS}" ]]; then
    failure="the reset stopped at the refused label"
  elif ! grep -qF "::warning::Did not remove label 'duplicate'" "${TMPDIR}/stdout.log"; then
    failure="the refusal was not reported"
  fi
  label_case_result "${tracker}-label-denied-absent-continues" "${failure}"

  # A refused removal of a label the issue still carries fails the reset.
  echo '["bug","duplicate"]' > "${MOCK_LABELS_FILE}"
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -eq 0 ]]; then
    failure="expected failure"
  elif ! grep -qF "triage labels still present after reset: duplicate" "${TMPDIR}/stdout.log"; then
    failure="the remaining label was not named"
  fi
  label_case_result "${tracker}-label-denied-present-fails" "${failure}"
  : > "${MOCK_FS_DENY_LABELS}"

  # A failed removal is reported and the rest of the reset still runs.
  echo '[]' > "${MOCK_LABELS_FILE}"
  echo "pr-open" > "${MOCK_FS_FAIL_LABELS}"
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -ne 0 ]]; then
    failure="exit code ${LABEL_CASE_RC}"
  elif [[ "$(removed_labels)" != "${EXPECTED_RESET_LABELS}" ]]; then
    failure="the reset stopped at the failed label"
  elif ! grep -qF "failed to remove label 'pr-open'" "${TMPDIR}/stdout.log"; then
    failure="the failure was not reported"
  fi
  label_case_result "${tracker}-label-remove-failure-continues" "${failure}"
  : > "${MOCK_FS_FAIL_LABELS}"

  # Labels left after the reset are named in the issue's order.
  echo '["pr-open","bug","needs-info"]' > "${MOCK_LABELS_FILE}"
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -eq 0 ]]; then
    failure="expected failure"
  elif ! grep -qF "triage labels still present after reset: pr-open, needs-info" "${TMPDIR}/stdout.log"; then
    failure="the remaining labels were not named in issue order"
  fi
  label_case_result "${tracker}-remaining-labels-in-issue-order" "${failure}"

  # Labels that cannot be read after the reset fail it.
  echo '[]' > "${MOCK_LABELS_FILE}"
  echo 1 > "${MOCK_FS_LABELS_RC}"
  TRIAGE_SKIP_LABEL_OVERRIDE="true" run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -eq 0 ]]; then
    failure="expected failure"
  elif ! grep -qF "cannot verify label state" "${TMPDIR}/stdout.log"; then
    failure="the read failure was not reported"
  fi
  label_case_result "${tracker}-label-verify-read-failure-fails" "${failure}"

  # Labels that cannot be read for the skip check fail before any removal.
  run_label_case "${tracker}"
  failure=""
  if [[ ${LABEL_CASE_RC} -eq 0 ]]; then
    failure="expected failure"
  elif ! grep -qF "Cannot read the issue labels" "${TMPDIR}/stdout.log"; then
    failure="the read failure was not reported"
  elif [[ -s "${LABEL_LOG}" ]]; then
    failure="labels were removed after a failed read"
  fi
  label_case_result "${tracker}-skip-label-read-failure-no-removal" "${failure}"
  echo 0 > "${MOCK_FS_LABELS_RC}"
done

# The label reads and removals are the same on every tracker apart from
# --tracker, --project and --number.
if cmp -s "${TMPDIR}/label-calls-github" "${TMPDIR}/label-calls-gitlab" \
  && cmp -s "${TMPDIR}/label-calls-github" "${TMPDIR}/label-calls-jira" \
  && [[ -s "${TMPDIR}/label-calls-github" ]]; then
  echo "PASS: label-calls-same-across-trackers"
else
  echo "FAIL: label-calls-same-across-trackers"
  diff "${TMPDIR}/label-calls-github" "${TMPDIR}/label-calls-gitlab"
  diff "${TMPDIR}/label-calls-github" "${TMPDIR}/label-calls-jira"
  FAILURES=$((FAILURES + 1))
fi
echo '[]' > "${MOCK_LABELS_FILE}"

# --- Summary ---

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
