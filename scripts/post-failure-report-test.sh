#!/usr/bin/env bash
# post-failure-report-test.sh — Tests for scripts/lib/post-failure-report.lib.sh
#
# Run from the repo root:
#   bash scripts/post-failure-report-test.sh

set -euo pipefail

if [[ "${SCRIPT_TEST_TARGET:-source}" == "bundled" ]]; then
  echo "SKIP: post-failure-report-test (lib tests skipped in bundled mode)"
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/post-failure-report.lib.sh
source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"

FAILURES=0

run_failure_comment_test() {
  local test_name="$1"
  local category="$2"
  local detail="$3"
  local repo="$4"
  local run_id="$5"
  local check_pattern="$6"
  local expect_present="$7"
  local github_repository="${8:-}"

  local actual
  export GITHUB_RUN_ID="${run_id}"
  export GITHUB_REPOSITORY="${github_repository}"
  actual="$(build_post_failure_comment "code" 1 "${category}" "${detail}" "${repo}" "/fs-code")"
  unset GITHUB_RUN_ID GITHUB_REPOSITORY

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

run_fix_failure_comment_test() {
  local test_name="$1"
  local category="$2"
  local detail="$3"
  local check_pattern="$4"
  local expect_present="$5"

  local actual
  actual="$(build_post_failure_comment "fix" 1 "${category}" "${detail}" "my-org/my-repo" "/fs-fix")"

  if [ "${expect_present}" = "yes" ]; then
    if ! echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected to find: '${check_pattern}'"
      FAILURES=$((FAILURES + 1))
      return
    fi
  else
    if echo "${actual}" | grep -qF "${check_pattern}"; then
      echo "FAIL: ${test_name}"
      echo "  expected NOT to find: '${check_pattern}'"
      FAILURES=$((FAILURES + 1))
      return
    fi
  fi

  echo "PASS: ${test_name}"
}

run_failure_comment_test "failure-comment-push-rejected-category" \
  "push-rejected" "error: failed to push" "my-org/my-repo" "12345" \
  "Push rejected" "yes"

run_failure_comment_test "failure-comment-workflow-permission-category" \
  "push-workflow-permission" \
  "refusing to allow a GitHub App to create or update workflow without workflows permission" \
  "my-org/my-repo" "12345" \
  "workflows permission" "yes"

run_failure_comment_test "failure-comment-workflow-permission-security-boundary" \
  "push-workflow-permission" "permission denied on workflow path" "my-org/my-repo" "12345" \
  "Security boundary" "yes"

run_failure_comment_test "failure-comment-workflow-permission-intentional" \
  "push-workflow-permission" "permission denied on workflow path" "my-org/my-repo" "12345" \
  "intentionally lacks" "yes"

run_failure_comment_test "failure-comment-workflow-permission-no-update-suggestion" \
  "push-workflow-permission" "permission denied on workflow path" "my-org/my-repo" "12345" \
  "update repo or app permissions" "no"

run_failure_comment_test "failure-comment-pre-commit-category" \
  "pre-commit-blocked" "trim trailing whitespace.............................Failed" \
  "my-org/my-repo" "12345" \
  "Pre-commit blocked" "yes"

run_failure_comment_test "failure-comment-secret-scan-category" \
  "secret-scan" "leaks found: 1 commit in src/config.go rule-id: aws-access-token" \
  "my-org/my-repo" "12345" \
  "Secret scan blocked" "yes"

run_failure_comment_test "failure-comment-secret-scan-no-findings" \
  "secret-scan" "leaks found: 1 commit in src/config.go" "my-org/my-repo" "12345" \
  "src/config.go" "no"

run_failure_comment_test "failure-comment-secret-scan-finding-keeps-text" \
  "secret-scan" "$(post_failure_secret_scan_message 1)" "my-org/my-repo" "12345" \
  "Secret scan blocked the push. See workflow logs for details." "yes"

run_failure_comment_test "failure-comment-secret-scan-config-error-text" \
  "secret-scan" "${POST_FAILURE_SECRET_SCAN_CONFIG_MESSAGE}" "my-org/my-repo" "12345" \
  "The secret scan configuration on the target branch could not be loaded, so nothing was pushed. The workflow log names the file." "yes"

run_failure_comment_test "failure-comment-secret-scan-config-error-not-finding-text" \
  "secret-scan" "${POST_FAILURE_SECRET_SCAN_CONFIG_MESSAGE}" "my-org/my-repo" "12345" \
  "${POST_FAILURE_SECRET_SCAN_MESSAGE}" "no"

run_failure_comment_test "failure-comment-secret-scan-config-error-keeps-category" \
  "secret-scan" "${POST_FAILURE_SECRET_SCAN_CONFIG_MESSAGE}" "my-org/my-repo" "12345" \
  "Secret scan blocked" "yes"

# post_failure_secret_scan_message picks the sentence from the scan exit code.
# shellcheck disable=SC2034  # read by post_failure_secret_scan_message
GITLEAKS_CONFIG_ERROR_RC=3
for _ssm_case in "3:${POST_FAILURE_SECRET_SCAN_CONFIG_MESSAGE}" "1:${POST_FAILURE_SECRET_SCAN_MESSAGE}" \
                 "2:${POST_FAILURE_SECRET_SCAN_MESSAGE}"; do
  _ssm_actual="$(post_failure_secret_scan_message "${_ssm_case%%:*}")"
  if [ "${_ssm_actual}" = "${_ssm_case#*:}" ]; then echo "PASS: secret-scan-message-rc-${_ssm_case%%:*}"
  else echo "FAIL: secret-scan-message-rc-${_ssm_case%%:*} (got '${_ssm_actual}')"; FAILURES=$((FAILURES + 1)); fi
done
unset GITLEAKS_CONFIG_ERROR_RC
if [ "$(post_failure_secret_scan_message 3)" = "${POST_FAILURE_SECRET_SCAN_MESSAGE}" ]; then
  echo "PASS: secret-scan-message-without-gitleaks-lib"
else
  echo "FAIL: secret-scan-message-without-gitleaks-lib"; FAILURES=$((FAILURES + 1))
fi

run_failure_comment_test "failure-comment-has-workflow-link" \
  "push-rejected" "push failed" "my-org/my-repo" "12345" \
  "https://github.com/my-org/my-repo/actions/runs/12345" "yes"

run_failure_comment_test "failure-comment-org-mode-uses-dispatch-repo" \
  "push-rejected" "push failed" "test-org/my-app" "12345" \
  "https://github.com/test-org/.fullsend/actions/runs/12345" "yes" \
  "test-org/.fullsend"

run_failure_comment_test "failure-comment-org-mode-not-source-repo" \
  "push-rejected" "push failed" "test-org/my-app" "12345" \
  "https://github.com/test-org/my-app/actions/runs/12345" "no" \
  "test-org/.fullsend"

run_failure_comment_test "failure-comment-non-org-mode-fallback" \
  "push-rejected" "push failed" "my-org/my-repo" "12345" \
  "https://github.com/my-org/my-repo/actions/runs/12345" "yes"

run_failure_comment_test "failure-comment-has-retry-hint" \
  "pr-creation-failed" "GraphQL error" "my-org/my-repo" "12345" \
  "/fs-code" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-heading" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "killed before committing" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-lists-files" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "src/foo.go" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-not-noop" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "agent determined no changes needed" "no"

run_failure_comment_test "failure-comment-uncommitted-work-not-generic-completed" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "The code agent completed, but the post-code script failed" "no"

run_failure_comment_test "failure-comment-uncommitted-work-retry" \
  "uncommitted-work" "A  scripts/bar.sh" "my-org/my-repo" "12345" \
  "/fs-code" "yes"

run_failure_comment_test "failure-comment-no-recovery-note-by-default" \
  "push-failed" "fatal: repository not found" "my-org/my-repo" "12345" \
  "Recovered work" "no"

# Recovery note set by post-code's post_failure_capture_recovery hook.
POST_FAILURE_RECOVERY_NOTE="**Recovered work:** saved as \`run/recovery/agent-work.patch\`"
POST_FAILURE_RECOVERY_PATCH="/tmp/run/recovery/agent-work.patch"

run_failure_comment_test "failure-comment-includes-recovery-note" \
  "push-workflow-permission" "refusing to allow a GitHub App" "my-org/my-repo" "12345" \
  "run/recovery/agent-work.patch" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-recovered-heading" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "uncommitted work saved as a recovery patch" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-recovered-not-discarded" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "work was discarded" "no"

# A withheld patch leaves PATCH empty: the work is still reported as discarded.
POST_FAILURE_RECOVERY_NOTE="**Recovered work withheld:** secret scan"
# shellcheck disable=SC2034  # read by build_post_failure_comment
POST_FAILURE_RECOVERY_PATCH=""

run_failure_comment_test "failure-comment-uncommitted-work-withheld-discarded" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "uncommitted work discarded" "yes"

run_failure_comment_test "failure-comment-uncommitted-work-withheld-note" \
  "uncommitted-work" "M  src/foo.go" "my-org/my-repo" "12345" \
  "Recovered work withheld" "yes"

# shellcheck disable=SC2034  # read by build_post_failure_comment
POST_FAILURE_RECOVERY_NOTE=""

run_fix_failure_comment_test "fix-failure-comment-push-rejected" \
  "push-rejected" "permission denied" "Push rejected" "yes"

run_fix_failure_comment_test "fix-failure-comment-workflow-permission" \
  "push-workflow-permission" \
  "refusing to allow a GitHub App to create or update workflow without workflows permission" \
  "Security boundary" "yes"

run_fix_failure_comment_test "fix-failure-comment-pre-commit" \
  "pre-commit-blocked" "hook failed" "Pre-commit blocked" "yes"

run_fix_failure_comment_test "fix-failure-comment-secret-scan-no-findings" \
  "secret-scan" "finding: ghp_REDACTED in config.go" "config.go" "no"

run_fix_failure_comment_test "fix-failure-comment-secret-scan-generic-message" \
  "secret-scan" "leaks found in src/secret.env" "See workflow logs for details" "yes"

run_fix_failure_comment_test "fix-failure-comment-has-fs-fix-retry" \
  "push-rejected" "push failed" "/fs-fix" "yes"

run_fix_failure_comment_test "fix-failure-comment-has-workflow-link" \
  "push-rejected" "push failed" "/actions/runs/" "yes"

# check_retry_line NAME EXPECTED_LINE ARGS... — the comment built from ARGS
# has EXPECTED_LINE as a whole line. With a retry label (Jira, fullsend
# ADR 0096) it must not name the retry command at all.
check_retry_line() {
  local test_name="$1" expected_line="$2"
  shift 2
  local actual
  actual="$(build_post_failure_comment "$@")"
  if ! printf '%s\n' "${actual}" | grep -qxF -- "${expected_line}"; then
    echo "FAIL: ${test_name}"
    echo "  expected line: '${expected_line}'"
    FAILURES=$((FAILURES + 1))
  elif [ -n "${7:-}" ] && printf '%s\n' "${actual}" | grep -qF -- "$6"; then
    echo "FAIL: ${test_name}"
    echo "  label retry still names '$6'"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
}

JIRA_RETRY_HINT='If appropriate, retry by adding the `fs:code:ready` label again, removing it first if it is still on the issue.'

check_retry_line "failure-comment-forge-retry-line" \
  'Please check the workflow logs for full details and retry with `/fs-code` if appropriate.' \
  code 1 push-rejected "push failed" my-org/my-repo /fs-code ""

check_retry_line "failure-comment-uncommitted-work-forge-retry-line" \
  'Retry with `/fs-code` if appropriate.' \
  code 1 uncommitted-work "M  src/foo.go" my-org/my-repo /fs-code ""

check_retry_line "fix-failure-comment-forge-retry-line" \
  'Please check the workflow logs for full details and retry with `/fs-fix` if appropriate.' \
  fix 1 push-rejected "push failed" my-org/my-repo /fs-fix

check_retry_line "failure-comment-label-retry-line" \
  "Please check the workflow logs for full details. ${JIRA_RETRY_HINT}" \
  code 1 push-rejected "push failed" my-org/my-repo /fs-code fs:code:ready

check_retry_line "failure-comment-uncommitted-work-label-retry-line" \
  "${JIRA_RETRY_HINT}" \
  code 1 uncommitted-work "M  src/foo.go" my-org/my-repo /fs-code fs:code:ready

run_sanitize_test() {
  local test_name="$1"
  local input="$2"
  local must_not_contain="$3"

  local actual
  actual="$(sanitize_failure_detail "${input}")"

  if echo "${actual}" | grep -qF "${must_not_contain}"; then
    echo "FAIL: ${test_name}"
    echo "  sanitized output still contains: '${must_not_contain}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_sanitize_test "sanitize-redacts-ghp-token" \
  "auth failed with ghp_abcdefghijklmnopqrstuvwxyz1234567890" \
  "ghp_abcdefghijklmnopqrstuvwxyz1234567890"

run_sanitize_test "sanitize-redacts-ghs-token" \
  "installation token ghs_abcdefghijklmnopqrstuvwxyz1234567890" \
  "ghs_abcdefghijklmnopqrstuvwxyz1234567890"

run_sanitize_test "sanitize-redacts-access-token-url" \
  "remote: https://x-access-token:ghp_secret@github.com/org/repo.git" \
  "ghp_secret"

run_sanitize_test "sanitize-strips-gha-workflow-commands" \
  "$(printf '%s\n' '::warning::injected' 'line two')" \
  "::warning::"

run_sanitize_gha_log_test() {
  local test_name="$1"
  local input="$2"
  local must_not_contain="$3"

  local actual
  actual="$(sanitize_gha_log_output "${input}")"

  if echo "${actual}" | grep -qF "${must_not_contain}"; then
    echo "FAIL: ${test_name}"
    echo "  sanitized output still contains: '${must_not_contain}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_sanitize_gha_log_test "sanitize-gha-log-strips-workflow-commands" \
  $'::error::boom' \
  "::error::"

run_sanitize_gha_log_test "sanitize-gha-log-reassembly-stays-inert" \
  ':%0A:warning:%0A:x' \
  "::warning::"

run_sanitize_gha_log_test "sanitize-gha-log-strips-control-characters" \
  "$(printf 'bad\x1b[31m\x01\rend')" \
  $'\x1b'

run_sanitize_gha_log_test "sanitize-gha-log-percent-neutralized" \
  '100%0Acoverage' \
  '%0A'


run_categorize_push_test() {
  local test_name="$1"
  local push_output="$2"
  local expected="$3"

  local actual
  actual="$(categorize_push_failure "${push_output}")"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_categorize_push_test "categorize-workflow-permission" \
  "refusing to allow a GitHub App to create or update workflow without workflows permission" \
  "push-workflow-permission"

run_categorize_push_test "categorize-generic-push-rejected" \
  "error: failed to push some refs: non-fast-forward" \
  "push-rejected"

run_categorize_push_test "categorize-api-non-fast-forward-rejected" \
  "gh: Update is not a fast forward (HTTP 422)" \
  "push-rejected"

run_categorize_push_test "categorize-api-rule-violation-rejected" \
  "gh: Repository rule violations found (HTTP 422)" \
  "push-rejected"

run_categorize_push_test "categorize-signed-push-moved-branch-rejected" \
  "error: origin/agent/1-x moved from 1111111 to 2222222 (non-fast-forward)" \
  "push-rejected"

# The same refusal GitHub gives git push, as gh prints it for the API path
# (REST and the updateRefs mutation).
run_categorize_push_test "categorize-api-workflow-permission" \
  "gh: refusing to allow a GitHub App to create or update workflow \`.github/workflows/ci.yml\` without \`workflows\` permission (HTTP 422)" \
  "push-workflow-permission"

run_categorize_push_test "categorize-graphql-workflow-permission" \
  "GraphQL: refusing to allow a GitHub App to create or update workflow \`.github/workflows/ci.yml\` without \`workflows\` permission (updateRefs)" \
  "push-workflow-permission"

run_categorize_push_test "categorize-unexpected-push-failed" \
  "fatal: repository 'org/missing' not found" \
  "push-failed"

run_preserve_scoped_name_test() {
  local test_name="$1"
  local input="$2"
  local must_contain="$3"

  local actual
  actual="$(sanitize_failure_detail "${input}")"

  if ! echo "${actual}" | grep -qF "${must_contain}"; then
    echo "FAIL: ${test_name}"
    echo "  expected to preserve: '${must_contain}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_preserve_scoped_name_test "sanitize-preserves-scoped-names" \
  "error: no member named 'foo' in namespace std::string" \
  "std::string"

run_sanitize_test "sanitize-redacts-bearer-token" \
  "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig" \
  "eyJhbGciOiJIUzI1NiJ9"

run_pem_redaction_test() {
  local test_name="$1"
  local pem_input="${2:-}"
  local pem_end
  # Trailing context after the END marker (issue #239 finding, waynesun09):
  # once is_pem_begin sets in_pem=1, ONLY is_pem_end clears it — if the END
  # pattern fails to match (e.g. a format-specific regex change landed on
  # BEGIN but not END), every remaining line is silently dropped, and the two
  # checks below alone would not catch it (the payload line is gone and
  # [REDACTED PRIVATE KEY] was already printed, either way). Appending this
  # sentinel after the END line and asserting it survives pins that the END
  # match actually re-enables passthrough, not just that something was
  # redacted. Appended unconditionally (default and custom fixtures alike)
  # so every call gets the check without repeating it in each fixture.
  local sentinel="trailing-context-after-key"

  if [ -z "${pem_input}" ]; then
    pem_input="$(printf '%s\n' \
      "$(printf '%s%s %s %s-----' '-----' 'BEGIN RSA' 'PRIVATE' 'KEY')" \
      "MIIEowIBAAKCAQEAfake" \
      "$(printf '%s%s %s %s-----' '-----' 'END RSA' 'PRIVATE' 'KEY')")"
    pem_end="MIIEowIBAAKCAQEAfake"
  else
    pem_end="MIIEowIBAAKCAQEAfake"
  fi
  pem_input="$(printf '%s\n%s' "${pem_input}" "${sentinel}")"

  local actual
  actual="$(sanitize_failure_detail "${pem_input}")"

  if echo "${actual}" | grep -qF "${pem_end}"; then
    echo "FAIL: ${test_name}"
    echo "  sanitized output still contains PEM payload"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! echo "${actual}" | grep -qF '[REDACTED PRIVATE KEY]'; then
    echo "FAIL: ${test_name}"
    echo "  expected [REDACTED PRIVATE KEY] in output"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! echo "${actual}" | grep -qF "${sentinel}"; then
    echo "FAIL: ${test_name}"
    echo "  expected trailing content after the END marker to survive (the END pattern may not be matching)"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_pem_redaction_test "sanitize-redacts-pem-block"

run_pem_redaction_test "sanitize-redacts-lowercase-pem-block" \
  "$(printf '%s\n' \
    "-----begin rsa private key-----" \
    "MIIEowIBAAKCAQEAfake" \
    "-----end rsa private key-----")"

# issue #239: OpenPGP's ASCII-armor format ends in "...private key
# block-----" (an extra "BLOCK" token), which the original PEM-only pattern
# did not match, so a PGP key reaching stray CI output would have posted to a
# public comment unredacted.
# Built via split printf args (not a literal "-----BEGIN PGP PRIVATE KEY
# BLOCK-----" string) so the pre-commit detect-private-key hook, which scans
# committed file text for that exact marker, does not flag this fixture.
run_pem_redaction_test "sanitize-redacts-pgp-private-key-block" \
  "$(printf '%s\n' \
    "$(printf '%s%s %s %s %s-----' '-----' 'BEGIN PGP' 'PRIVATE' 'KEY' 'BLOCK')" \
    "MIIEowIBAAKCAQEAfake" \
    "$(printf '%s%s %s %s %s-----' '-----' 'END PGP' 'PRIVATE' 'KEY' 'BLOCK')")"

run_pem_redaction_test "sanitize-redacts-lowercase-pgp-private-key-block" \
  "$(printf '%s\n' \
    "-----begin pgp private key block-----" \
    "MIIEowIBAAKCAQEAfake" \
    "-----end pgp private key block-----")"

run_push_token_redaction_test() {
  local test_name="$1"
  local token="$2"
  local input="$3"

  local actual
  export PUSH_TOKEN="${token}"
  actual="$(sanitize_failure_detail "${input}")"
  unset PUSH_TOKEN

  if echo "${actual}" | grep -qF "${token}"; then
    echo "FAIL: ${test_name}"
    echo "  sanitized output still contains literal PUSH_TOKEN"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_push_token_redaction_test "sanitize-redacts-literal-push-token" \
  "test-secret-token-value-12345" \
  "push failed: auth test-secret-token-value-12345 invalid"

run_push_token_redaction_test "sanitize-redacts-literal-push-token-glob-chars" \
  'tok*en?value' \
  'push failed: tok*en?value invalid'

run_push_token_redaction_test "sanitize-redacts-literal-push-token-backslash" \
  $'tok\\back' \
  $'push failed: tok\\back invalid'

run_report_post_failure_test() {
  local test_name="$1"
  local mock_bin="$2"

  local actual rc=0
  export PUSH_TOKEN="ghp_test"
  export GH_TOKEN=""
  export REPO_FULL_NAME="my-org/my-repo"
  export ISSUE_NUMBER="42"
  export GITHUB_RUN_ID="99"
  # shellcheck disable=SC2034
  POST_FAILURE_REPORTED=false
  set_post_failure "push-rejected" "push failed"
  actual="$(PATH="${mock_bin}:${PATH}" report_post_failure_to_issue 1 2>&1)" || rc=$?
  unset PUSH_TOKEN GH_TOKEN REPO_FULL_NAME ISSUE_NUMBER GITHUB_RUN_ID

  if [ "${rc}" -ne 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  report_post_failure_to_issue exited ${rc}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! printf '%s' "${actual}" | /usr/bin/grep -q 'issue comment'; then
    echo "FAIL: ${test_name}"
    echo "  expected gh issue comment invocation"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

MOCK_BIN="$(mktemp -d)/bin"
mkdir -p "${MOCK_BIN}"
cat > "${MOCK_BIN}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
echo "gh $*"
exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/gh"
run_report_post_failure_test "report-post-failure-invokes-gh-issue-comment" "${MOCK_BIN}"

export PUSH_TOKEN="ghp_test"
export REPO_FULL_NAME="my-org/my-repo"
export ISSUE_NUMBER="42"
# shellcheck disable=SC2034
POST_FAILURE_REPORTED=false
set_post_failure "push-rejected" "first"
PATH="${MOCK_BIN}:${PATH}" report_post_failure_to_issue 1 >/dev/null
call_count="$(PATH="${MOCK_BIN}:${PATH}" report_post_failure_to_issue 1 2>&1 | grep -c 'issue comment' || true)"
if [ "${call_count}" -eq 0 ]; then
  echo "PASS: post-failure-dedups-within-single-invocation"
else
  echo "FAIL: post-failure-dedups-within-single-invocation"
  echo "  expected second report_post_failure_to_issue call to be skipped"
  FAILURES=$((FAILURES + 1))
fi
unset PUSH_TOKEN REPO_FULL_NAME ISSUE_NUMBER

rm -rf "$(dirname "${MOCK_BIN}")"

# ---------------------------------------------------------------------------
# Transient retry + last-resort label (issue #1361)
# ---------------------------------------------------------------------------

run_transient_detector_test() {
  local test_name="$1"
  local sample="$2"
  local expect_transient="$3"

  if forge_is_transient_error "${sample}"; then
    if [ "${expect_transient}" = "yes" ]; then
      echo "PASS: ${test_name}"
    else
      echo "FAIL: ${test_name}"
      echo "  treated as transient: ${sample}"
      FAILURES=$((FAILURES + 1))
    fi
  else
    if [ "${expect_transient}" = "no" ]; then
      echo "PASS: ${test_name}"
    else
      echo "FAIL: ${test_name}"
      echo "  not treated as transient: ${sample}"
      FAILURES=$((FAILURES + 1))
    fi
  fi
}

run_transient_detector_test "transient-http-503" \
  "HTTP 503: Server Error" "yes"
run_transient_detector_test "transient-internal-server-error" \
  "GraphQL: Internal Server Error" "yes"
run_transient_detector_test "transient-deadline-exceeded" \
  "Post \"https://api.github.com/graphql\": context deadline exceeded" "yes"
run_transient_detector_test "transient-curl-503" \
  "curl: (22) The requested URL returned error: 503" "yes"
run_transient_detector_test "transient-shurcool-520-no-phrase" \
  'non-200 OK status code: 520  body: ""' "yes"
run_transient_detector_test "transient-tls-handshake-timeout" \
  'Post "https://api.github.com/graphql": net/http: TLS handshake timeout' "yes"
run_transient_detector_test "transient-response-headers-timeout" \
  'Get "https://api.github.com/repos/o/r": net/http: timeout awaiting response headers' "yes"
run_transient_detector_test "transient-curl-ssl-connection-timeout" \
  "curl: (28) SSL connection timeout" "yes"
run_transient_detector_test "transient-curl-connection-timeout-after" \
  "curl: (28) Connection timeout after 10000 ms" "yes"
run_transient_detector_test "transient-go-client-timeout-exceeded" \
  'Get "https://api.github.com/repos/o/r": net/http: request canceled (Client.Timeout exceeded while awaiting headers)' "yes"
run_transient_detector_test "non-transient-bare--timeout-in-branch-name" \
  "branch agent/42-fix-webhook-timeout already exists" "no"
run_transient_detector_test "non-transient-422" \
  "HTTP 422: Validation Failed" "no"
run_transient_detector_test "non-transient-403-permission" \
  "HTTP 403: Resource not accessible by integration" "no"

run_comment_retry_test() {
  # shellcheck disable=SC2030,SC2031,SC2317
  local test_name="$1"
  local fail_times="$2"
  local error_msg="$3"
  local expect_attempts="$4"
  local expect_label="${5:-no}"

  local tmp mock_bin call_log rc=0 output attempts
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  call_log="${tmp}/calls"
  mkdir -p "${mock_bin}"
  : > "${call_log}"

  cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
n=$(grep -c 'issue comment' "${CALL_LOG}" 2>/dev/null || true)
if printf '%s' " $*" | grep -q ' issue comment '; then
  if [ "${n}" -le "${FAIL_TIMES}" ]; then
    echo "${ERROR_MSG}" >&2
    exit 1
  fi
  echo "https://github.com/my-org/my-repo/issues/42#issuecomment-1"
  exit 0
fi
exit 0
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      sleep() { :; }
      export PUSH_TOKEN="ghp_test"
      export GH_TOKEN=""
      export REPO_FULL_NAME="my-org/my-repo"
      export ISSUE_NUMBER="42"
      export GITHUB_RUN_ID="99"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      export CALL_LOG="${call_log}"
      export FAIL_TIMES="${fail_times}"
      export ERROR_MSG="${error_msg}"
      # shellcheck disable=SC2034
      POST_FAILURE_REPORTED=false
      set_post_failure "pr-creation-failed" "create failed"
      PATH="${mock_bin}:${PATH}" report_post_failure_to_issue 1
    } 2>&1
  ) || rc=$?

  attempts=$(grep -c 'issue comment' "${call_log}" || true)

  if [ "${rc}" -ne 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  report_post_failure_to_issue exited ${rc}"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ "${attempts}" -ne "${expect_attempts}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected ${expect_attempts} gh issue comment attempts, got ${attempts}"
    echo "  calls:"
    cat "${call_log}"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ "${expect_label}" = "yes" ]; then
    if ! echo "${output}" | grep -q 'Failed to post error comment'; then
      echo "FAIL: ${test_name}"
      echo "  expected comment-post failure warning"
      echo "  output: ${output}"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
    if ! grep -q 'fs:code:failed' "${call_log}"; then
      echo "FAIL: ${test_name}"
      echo "  expected last-resort fs:code:failed label apply"
      echo "  calls:"
      cat "${call_log}"
      echo "  output: ${output}"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
    if ! echo "${output}" | grep -qF "${error_msg}"; then
      echo "FAIL: ${test_name}"
      echo "  expected real gh stderr to be logged, not swallowed"
      echo "  output: ${output}"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
  else
    if echo "${output}" | grep -q 'Failed to post error comment'; then
      echo "FAIL: ${test_name}"
      echo "  expected comment post to succeed, but failure warning was emitted"
      echo "  output: ${output}"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
    if grep -q 'fs:code:failed' "${call_log}"; then
      echo "FAIL: ${test_name}"
      echo "  last-resort label applied even though comment succeeded"
      FAILURES=$((FAILURES + 1))
      rm -rf "${tmp}"
      return
    fi
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

# gh issue/pr comment go through cli/shurcooL-graphql, which reports a non-200
# response as `non-200 OK status code: <code> <reason> body: "..."` -- not the
# REST `HTTP 503: ...` shape. The stubs use that real string.

# 503 twice then success — 3 attempts, no last-resort label
run_comment_retry_test "failure-comment-retries-transient-503" \
  2 'non-200 OK status code: 503 Service Unavailable body: ""' 3 no

# 520 has no standard reason phrase, so only the status-code arm can match it
run_comment_retry_test "failure-comment-retries-transient-520-no-phrase" \
  2 'non-200 OK status code: 520  body: ""' 3 no

# Real Go/curl timeout diagnostics retry too (no 5xx, no "timed out")
run_comment_retry_test "failure-comment-retries-tls-handshake-timeout" \
  2 'Post "https://api.github.com/graphql": net/http: TLS handshake timeout' 3 no
run_comment_retry_test "failure-comment-retries-response-headers-timeout" \
  2 'Post "https://api.github.com/graphql": net/http: timeout awaiting response headers' 3 no
run_comment_retry_test "failure-comment-retries-curl-ssl-connection-timeout" \
  2 'curl: (28) SSL connection timeout' 3 no
run_comment_retry_test "failure-comment-retries-curl-connection-timeout-after" \
  2 'curl: (28) Connection timeout after 10000 ms' 3 no
run_comment_retry_test "failure-comment-retries-go-client-timeout-exceeded" \
  2 'Get "https://api.github.com/repos/o/r": Client.Timeout exceeded while awaiting headers' 3 no

# 503 every time — 3 attempts then last-resort label, stderr preserved
run_comment_retry_test "failure-comment-gives-up-after-3" \
  99 'non-200 OK status code: 503 Service Unavailable body: ""' 3 yes

# Non-transient 422 — single attempt, then last-resort label
run_comment_retry_test "failure-comment-no-retry-on-422" \
  99 "HTTP 422: Validation Failed" 1 yes

run_pr_comment_retry_test() {
  # shellcheck disable=SC2030,SC2031,SC2317
  local test_name="$1"
  local fail_times="$2"
  local error_msg="$3"
  local expect_attempts="$4"

  local tmp mock_bin call_log rc=0 output attempts
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  call_log="${tmp}/calls"
  mkdir -p "${mock_bin}"
  : > "${call_log}"

  cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
n=$(grep -c 'pr comment' "${CALL_LOG}" 2>/dev/null || true)
if printf '%s' " $*" | grep -q ' pr comment '; then
  if [ "${n}" -le "${FAIL_TIMES}" ]; then
    echo "${ERROR_MSG}" >&2
    exit 1
  fi
  echo "https://github.com/my-org/my-repo/pull/7#issuecomment-1"
  exit 0
fi
exit 0
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      sleep() { :; }
      export PUSH_TOKEN="ghp_test"
      export GH_TOKEN=""
      export REPO_FULL_NAME="my-org/my-repo"
      export PR_NUMBER="7"
      export GITHUB_RUN_ID="99"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      export CALL_LOG="${call_log}"
      export FAIL_TIMES="${fail_times}"
      export ERROR_MSG="${error_msg}"
      # shellcheck disable=SC2034
      POST_FAILURE_REPORTED=false
      set_post_failure "push-rejected" "push failed"
      PATH="${mock_bin}:${PATH}" report_post_failure_to_pr 1
    } 2>&1
  ) || rc=$?

  attempts=$(grep -c 'pr comment' "${call_log}" || true)

  if [ "${rc}" -ne 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  report_post_failure_to_pr exited ${rc}"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if [ "${attempts}" -ne "${expect_attempts}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected ${expect_attempts} gh pr comment attempts, got ${attempts}"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! grep -q 'fs:fix:failed' "${call_log}"; then
    echo "FAIL: ${test_name}"
    echo "  expected last-resort fs:fix:failed label apply"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_pr_comment_retry_test "fix-failure-comment-retries-transient-503" \
  99 'non-200 OK status code: 503 Service Unavailable body: ""' 3

run_pr_comment_retry_test "fix-failure-comment-retries-transient-520-no-phrase" \
  99 'non-200 OK status code: 520  body: ""' 3

# ---------------------------------------------------------------------------
# forge_retry_transient sanitizes failure output before logging (review on
# PR #1364, 2nd pass: preferring sanitize_failure_detail alone leaves
# parameterized workflow commands and mid-string commands like
# ::stop-commands::/::add-mask:: intact, since sanitize_comment_workflow_
# commands only strips an exact line-start "::word::" form. Composing it
# with sanitize_gha_log_output -- which strips any "::" occurrence
# regardless of position or parameters -- closes that gap. Also uses a
# token that actually matches the redaction regex ({20,} chars), unlike the
# previous placeholder literal which never matched.
# ---------------------------------------------------------------------------

run_retry_sanitizes_output_test() {
  local test_name="$1"
  local real_token="$2"

  local tmp mock_bin rc=0 output
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  mkdir -p "${mock_bin}"
  cat > "${mock_bin}/gh" <<MOCK
#!/usr/bin/env bash
echo '::error file=x::HTTP 500 token=${real_token} ::stop-commands::deadbeef ::add-mask::secretvalue' >&2
exit 1
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    {
      # shellcheck disable=SC2317
      sleep() { :; }
      PATH="${mock_bin}:${PATH}" FORGE_TRANSIENT_RETRY_ATTEMPTS=1 \
        forge_retry_transient gh whatever
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected non-zero exit code"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if echo "${output}" | grep -q '::'; then
    echo "FAIL: ${test_name}"
    echo "  a workflow-command sequence was not stripped: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if echo "${output}" | grep -qF "${real_token}"; then
    echo "FAIL: ${test_name}"
    echo "  token was not redacted: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! echo "${output}" | grep -q 'HTTP 500'; then
    echo "FAIL: ${test_name}"
    echo "  diagnostic text was lost, not just sanitized: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_retry_sanitizes_output_test "forge-retry-sanitizes-failure-output" \
  "$(printf 'gh%s_%s' 'p' 'abcdefghijklmnopqrstuvwxyz1234')"

# Fallback path (no shared sanitizer loaded, as in pre-code.sh): encoded
# newlines must not reassemble into a live "::" workflow command, and ANSI
# escapes/control characters must be dropped.
run_retry_fallback_sanitizer_test() {
  local test_name="forge-retry-fallback-sanitizer-no-shared-sanitizer"
  local out
  out=$(
    unset -f sanitize_failure_detail sanitize_gha_log_output 2>/dev/null || true
    _forge_retry_sanitize $':%0A:error file=x:%0A:forged ::stop-commands::x\x1b[31mred\x07'
  )
  if printf '%s' "${out}" | grep -q '::' || printf '%s' "${out}" | grep -qE '%0[AaDd]' \
    || printf '%s' "${out}" | grep -q $'\x1b' || printf '%s' "${out}" | grep -q $'\x07'; then
    echo "FAIL: ${test_name}"
    echo "  unsafe sequence survived fallback sanitizer: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! printf '%s' "${out}" | grep -q 'forged'; then
    echo "FAIL: ${test_name}"
    echo "  diagnostic text was lost: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

run_retry_fallback_sanitizer_test

# Shared-sanitizer path (post-code.sh / post-fix.sh): both sanitize_failure_detail
# and sanitize_gha_log_output are loaded. A nested encoded-newline payload must
# not reassemble into a live "::" command, and ANSI/control characters must be
# dropped, exactly as on the fallback path.
run_retry_shared_sanitizer_nested_test() {
  local test_name="forge-retry-shared-sanitizers-nested-payload"
  local out
  if ! declare -F sanitize_failure_detail >/dev/null 2>&1 \
    || ! declare -F sanitize_gha_log_output >/dev/null 2>&1; then
    echo "FAIL: ${test_name}"
    echo "  shared sanitizers are not loaded in this test"
    FAILURES=$((FAILURES + 1))
    return
  fi
  out=$(_forge_retry_sanitize $':%0%0AA:error file=x:%0%0AA:forged\x1b[31mred\x07')
  if printf '%s' "${out}" | grep -q '::' || printf '%s' "${out}" | grep -qE '%0[AaDd]' \
    || printf '%s' "${out}" | grep -q $'\x1b' || printf '%s' "${out}" | grep -q $'\x07'; then
    echo "FAIL: ${test_name}"
    echo "  unsafe sequence survived shared-sanitizer path: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! printf '%s' "${out}" | grep -q 'forged'; then
    echo "FAIL: ${test_name}"
    echo "  diagnostic text was lost: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

run_retry_shared_sanitizer_nested_test


# ---------------------------------------------------------------------------
# _post_failure_apply_failed_label dispatch, target=pr (review on PR #1364,
# 2nd pass): forge_add_pr_label in both github-fix-ops.lib.sh and
# gitlab-fix-ops.lib.sh unconditionally swallows forge errors
# (`2>/dev/null || true` / `> /dev/null 2>/dev/null || true`) and always
# returns 0, so calling it for last-resort apply would silently report
# success during the exact outage this label exists to catch. These tests
# source the real fix-ops libs (not stubs) so forge_add_pr_label is declared
# with its actual swallowing body, then force the underlying gh/curl call to
# fail persistently with a 5xx and assert the failure still surfaces via
# "Failed to apply last-resort" rather than being absorbed by
# forge_add_pr_label's `|| true`.
# ---------------------------------------------------------------------------

run_apply_label_surfaces_failure_github_test() {
  local test_name="$1"

  local tmp mock_bin call_log rc=0 output
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  call_log="${tmp}/calls"
  mkdir -p "${mock_bin}"
  : > "${call_log}"

  cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
echo "HTTP 500: Internal Server Error" >&2
exit 1
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      sleep() { :; }
      # shellcheck disable=SC1091
      source "${SCRIPT_DIR}/lib/github-fix-ops.lib.sh"
      export CALL_LOG="${call_log}"
      export REPO_FULL_NAME="my-org/my-repo"
      export PR_NUMBER="7"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      PATH="${mock_bin}:${PATH}" _post_failure_apply_failed_label "fs:fix:failed" "pr"
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected a non-zero exit -- the persistent gh 500 should not be"
    echo "  absorbed by forge_add_pr_label's swallow-all body"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! echo "${output}" | grep -q 'Failed to apply last-resort'; then
    echo "FAIL: ${test_name}"
    echo "  expected the apply failure to be surfaced, not swallowed"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! grep -qE '^pr edit ' "${call_log}"; then
    echo "FAIL: ${test_name}"
    echo "  expected the direct 'gh pr edit' path to be used"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_apply_label_surfaces_failure_github_test \
  "apply-label-github-fix-agent-surfaces-persistent-failure"

run_apply_label_surfaces_failure_gitlab_test() {
  local test_name="$1"

  local tmp mock_bin call_log rc=0 output
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  call_log="${tmp}/calls"
  mkdir -p "${mock_bin}"
  : > "${call_log}"

  cat > "${mock_bin}/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
echo "HTTP 500: Internal Server Error" >&2
exit 1
MOCK
  chmod +x "${mock_bin}/curl"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      sleep() { :; }
      # shellcheck disable=SC1091
      source "${SCRIPT_DIR}/lib/gitlab-fix-ops.lib.sh"
      export CALL_LOG="${call_log}"
      export FULLSEND_FORGE="gitlab"
      export REPO_FULL_NAME="group/project"
      export REPO_ENCODED="group%2Fproject"
      export GITLAB_HOST="gitlab.example.com"
      export CI_SERVER_HOST="gitlab.example.com"
      export GITLAB_TOKEN="test-token"
      export PR_NUMBER="7"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      PATH="${mock_bin}:${PATH}" _post_failure_apply_failed_label "fs:fix:failed" "pr"
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected a non-zero exit -- the persistent curl 500 should not be"
    echo "  absorbed by forge_add_pr_label's swallow-all body"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! echo "${output}" | grep -q 'Failed to apply last-resort'; then
    echo "FAIL: ${test_name}"
    echo "  expected the apply failure to be surfaced, not swallowed"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! grep -q 'merge_requests/7' "${call_log}"; then
    echo "FAIL: ${test_name}"
    echo "  expected the direct _gitlab_api PUT against the MR label endpoint"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_apply_label_surfaces_failure_gitlab_test \
  "apply-label-gitlab-fix-agent-surfaces-persistent-failure"

run_gitlab_issue_label_direct_api_test() {
  # shellcheck disable=SC2030,SC2031,SC2317
  local test_name="$1"

  local tmp call_log rc=0 output
  tmp=$(mktemp -d)
  call_log="${tmp}/calls"
  : > "${call_log}"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      sleep() { :; }
      _gitlab_code_api() {
        printf '%s\n' "$*" >> "${CALL_LOG}"
        if printf '%s' "$*" | grep -q '/labels '; then
          return 0
        fi
        echo "GitLab API error (HTTP 503): Service Unavailable" >&2
        return 1
      }
      export CALL_LOG="${call_log}"
      export FULLSEND_FORGE="gitlab"
      export REPO_FULL_NAME="group/project"
      export REPO_ENCODED="group%2Fproject"
      export ISSUE_NUMBER="42"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      _post_failure_apply_failed_label "fs:code:failed" "issue"
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected a non-zero exit — the stubbed issue-label API always fails"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! grep -q 'issues/42' "${call_log}"; then
    echo "FAIL: ${test_name}"
    echo "  expected _gitlab_code_api PUT against the issue label endpoint"
    echo "  calls:"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! echo "${output}" | grep -q 'Failed to apply last-resort'; then
    echo "FAIL: ${test_name}"
    echo "  expected the apply failure to be surfaced, not swallowed"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_gitlab_issue_label_direct_api_test \
  "apply-label-gitlab-issue-uses-direct-api-and-surfaces-failure"

# ---------------------------------------------------------------------------
# When the comment post AND the last-resort label calls all fail,
# _post_failure_apply_failed_label returns 1. The report functions run inside
# ERR-trap handlers under set -e, so that status must not escape: the report
# function has to still return 0.
# ---------------------------------------------------------------------------

run_report_survives_label_failure_test() {
  local test_name="$1"
  local fn="$2"

  local tmp mock_bin call_log rc=0 output
  tmp=$(mktemp -d)
  mock_bin="${tmp}/bin"
  call_log="${tmp}/calls"
  mkdir -p "${mock_bin}"
  : > "${call_log}"

  cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
echo "HTTP 500: Internal Server Error" >&2
exit 1
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      set -e
      sleep() { :; }
      export PUSH_TOKEN="ghp_test"
      export GH_TOKEN=""
      export REPO_FULL_NAME="my-org/my-repo"
      export ISSUE_NUMBER="42"
      export PR_NUMBER="7"
      export GITHUB_RUN_ID="99"
      export FORGE_TRANSIENT_RETRY_BASE_DELAY=0
      export CALL_LOG="${call_log}"
      # shellcheck disable=SC2034
      POST_FAILURE_REPORTED=false
      set_post_failure "post-script-error" "boom"
      PATH="${mock_bin}:${PATH}" "${fn}" 1
      echo "REPORT_RETURNED_OK"
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -ne 0 ] || ! echo "${output}" | grep -q 'REPORT_RETURNED_OK'; then
    echo "FAIL: ${test_name}"
    echo "  expected ${fn} to return 0 when comment and label calls all fail (rc=${rc})"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi
  if ! echo "${output}" | grep -q 'Failed to apply last-resort'; then
    echo "FAIL: ${test_name}"
    echo "  expected the label failure to be exercised and surfaced"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    rm -rf "${tmp}"
    return
  fi

  echo "PASS: ${test_name}"
  rm -rf "${tmp}"
}

run_report_survives_label_failure_test \
  "report-to-issue-returns-0-when-label-also-fails" report_post_failure_to_issue
run_report_survives_label_failure_test \
  "report-to-pr-returns-0-when-label-also-fails" report_post_failure_to_pr

# The last-resort failure warning interpolates the raw (possibly unvalidated)
# number. A crafted value must not reassemble into a live workflow command.
run_last_resort_warning_escapes_number_test() {
  local test_name="$1"
  local payload=$'7:%0%0AA:error\n::error::pwned'
  local output rc=0

  output=$(
    # shellcheck disable=SC2030,SC2031,SC2317
    {
      _post_failure_create_label() { return 0; }
      _post_failure_add_label() { return 1; }
      export REPO_FULL_NAME="my-org/my-repo"
      export PR_NUMBER="${payload}"
      _post_failure_apply_failed_label "fs:fix:failed" "pr"
    } 2>&1
  ) || rc=$?

  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"
    echo "  expected a non-zero exit when the label add fails"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! echo "${output}" | grep -q 'Failed to apply last-resort'; then
    echo "FAIL: ${test_name}"
    echo "  expected the failure warning to be emitted"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if echo "${output}" | grep -qE '^::error|%0A|%0D'; then
    echo "FAIL: ${test_name}"
    echo "  crafted number reassembled into a workflow command or newline escape"
    echo "  output: ${output}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

run_last_resort_warning_escapes_number_test \
  "last-resort-warning-escapes-crafted-number"

# External reporting works without a hook and keeps the fixed secret-scan
# body, which asks for the fs:code:ready label instead of /fs-code. A second
# report in the same process must not invoke the hook again.
for hook_mode in absent success failure; do
  # The sourced reporter reads these globals and invokes the hook indirectly.
  # shellcheck disable=SC2030,SC2031,SC2034,SC2317
  hook_output="$(
    export EXTERNAL_WORK_ITEM=true WORK_ITEM_KEY=TESTPROJ-42 REPO_FULL_NAME=test-org/test-repo
    POST_FAILURE_REPORTED=false
    unset -f post_external_failure_comment
    if [ "${hook_mode}" != absent ]; then
      post_external_failure_comment() {
        printf 'HOOK:%s\n' "$1"
        [ "${hook_mode}" = success ]
      }
    fi
    set_post_failure secret-scan 'RAW SCANNER DETAIL MUST NOT BE POSTED'
    report_post_failure_to_issue 1
    report_post_failure_to_issue 1
  )"
  if [ "${hook_mode}" = absent ]; then expected_calls=0; else expected_calls=1; fi
  actual_calls="$(printf '%s\n' "${hook_output}" | grep -c '^HOOK:' || true)"
  if [ "${actual_calls}" -ne "${expected_calls}" ] \
     || { [ "${hook_mode}" = success ] && printf '%s' "${hook_output}" | grep -q 'see workflow logs'; } \
     || { [ "${hook_mode}" != success ] && ! printf '%s' "${hook_output}" | grep -q 'see workflow logs'; } \
     || printf '%s' "${hook_output}" | grep -q 'RAW SCANNER DETAIL MUST NOT BE POSTED'; then
    echo "FAIL: external-failure-hook-${hook_mode}"
    FAILURES=$((FAILURES + 1))
  elif [ "${hook_mode}" != absent ] \
       && ! printf '%s' "${hook_output}" | grep -qF "${POST_FAILURE_SECRET_SCAN_MESSAGE}"; then
    echo "FAIL: external-failure-hook-${hook_mode}-safe-body"
    FAILURES=$((FAILURES + 1))
  elif [ "${hook_mode}" != absent ] \
       && { ! printf '%s\n' "${hook_output}" | grep -qxF "Please check the workflow logs for full details. ${JIRA_RETRY_HINT}" \
            || printf '%s' "${hook_output}" | grep -qF '/fs-code'; }; then
    echo "FAIL: external-failure-hook-${hook_mode}-label-retry"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: external-failure-hook-${hook_mode}"
  fi
done

# Missing or invalid system-filter lookups fail clearly before traps exist.
_pfr_bundle_tmp="$(mktemp -d)"
cat > "${_pfr_bundle_tmp}/pfr-only.src.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
echo SOURCE_CONTINUED
EOF
"${SCRIPT_DIR}/bundle-sh.sh" -o "${_pfr_bundle_tmp}/pfr-only.sh" "${_pfr_bundle_tmp}/pfr-only.src.sh"
for _lookup_tool in sed awk tail cat grep; do
  for _lookup_mode in missing empty relative nonexecutable; do
    for _lookup_target in sourced bundled; do
      _lookup_rc=0
      _lookup_output="$(LOOKUP_TOOL="${_lookup_tool}" LOOKUP_MODE="${_lookup_mode}" LOOKUP_TARGET="${_lookup_target}" bash -c '
        set -euo pipefail
        command() {
          if [ "${1:-}" = -p ] && [ "${2:-}" = -v ] && [ "${3:-}" = "$LOOKUP_TOOL" ]; then
            case "$LOOKUP_MODE" in
              missing) return 1 ;;
              empty) return 0 ;;
              relative) printf "%s" "$LOOKUP_TOOL" ;;
              nonexecutable) printf "/nonexistent/system-filter" ;;
            esac
          else
            builtin command "$@"
          fi
        }
        if [ "$LOOKUP_TARGET" = bundled ]; then
          export -f command
          bash "$2"
        else
          source "$1"
        fi
        echo SOURCE_CONTINUED
      ' _ "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" "${_pfr_bundle_tmp}/pfr-only.sh" 2>&1)" || _lookup_rc=$?
      if [ "${_lookup_rc}" -ne 1 ] \
           || ! grep -qF "required system filter ${_lookup_tool} is unavailable" <<< "${_lookup_output}" \
           || grep -qF SOURCE_CONTINUED <<< "${_lookup_output}" \
           || grep -qF "return:" <<< "${_lookup_output}"; then
        echo "FAIL: system-filter-${_lookup_tool}-${_lookup_mode}-${_lookup_target}"
        FAILURES=$((FAILURES + 1))
      else
        echo "PASS: system-filter-${_lookup_tool}-${_lookup_mode}-${_lookup_target}"
      fi
    done
  done
done
rm -rf "${_pfr_bundle_tmp}"

# report_post_failure_to_pr runs the caller's recovery hook (post-fix defines
# one) with the failure category before building the PR comment, and the
# recovery note reaches the comment.
run_pr_recovery_hook_test() {
  local test_name="fix-report-runs-recovery-hook"
  local tmp mock_bin output rc=0
  tmp="$(mktemp -d)"
  mock_bin="${tmp}/bin"
  mkdir -p "${mock_bin}"
  cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  if [ "$1" = "--body" ]; then printf '%s\n' "$2"; fi
  shift
done
exit 0
MOCK
  chmod +x "${mock_bin}/gh"

  output=$(
    # shellcheck disable=SC2317
    {
      post_failure_capture_recovery() {
        echo "hook category: $1"
        # shellcheck disable=SC2034  # read by build_post_failure_comment
        POST_FAILURE_RECOVERY_NOTE="**Recovered work:** saved as \`run/recovery/agent-work.patch\`"
      }
      # shellcheck disable=SC2034
      POST_FAILURE_REPORTED=false
      set_post_failure "push-workflow-permission" "refusing to allow a GitHub App"
      PATH="${mock_bin}:${PATH}" PUSH_TOKEN="ghp_test" GH_TOKEN="" \
        REPO_FULL_NAME="my-org/my-repo" PR_NUMBER="7" GITHUB_RUN_ID="99" \
        report_post_failure_to_pr 1
    } 2>&1
  ) || rc=$?
  rm -rf "${tmp}"

  if [ "${rc}" -ne 0 ] \
     || ! printf '%s\n' "${output}" | grep -qF "hook category: push-workflow-permission" \
     || ! printf '%s\n' "${output}" | grep -qF "Post-fix script failed" \
     || ! printf '%s\n' "${output}" | grep -qF "run/recovery/agent-work.patch"; then
    echo "FAIL: ${test_name}"
    echo "  exit ${rc}; output: ${output}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}
run_pr_recovery_hook_test

# Even a hostile PATH present before library loading must not select filters.
_filter_tmp="$(mktemp -d)"
for _filter in sed awk tail cat grep tr; do
  printf '#!/usr/bin/env bash\nprintf "untrusted filter invoked\\n" >> "%s"\nexit 99\n' \
    "${_filter_tmp}/invocations" > "${_filter_tmp}/${_filter}"
  chmod +x "${_filter_tmp}/${_filter}"
done
_filter_actual="$(
  export PATH="${_filter_tmp}:${PATH}"
  unset POST_FAILURE_REPORT_SH_LOADED
  source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
  PUSH_TOKEN='arbitrary-filter-test-credential'
  sanitize_failure_detail '::warning::arbitrary-filter-test-credential' 1
)"
if [ "${_filter_actual}" != '[REDACTED]' ] || [ -e "${_filter_tmp}/invocations" ]; then
  echo "FAIL: sanitizer-ignores-hostile-starting-path"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: sanitizer-ignores-hostile-starting-path"
fi
rm -rf "${_filter_tmp}"

# --- Clean-room & barrier integration tests for post-failure-report ---
_cr_pfr_tmp="$(mktemp -d)"

# 1. failure-report-exports-forge-token-from-shell-push-token (outside clean room)
_pfr_tok="$(
  unset GH_TOKEN GITLAB_TOKEN _CLEAN_ROOM_ACTIVE
  PUSH_TOKEN="tok-from-shell" FULLSEND_FORGE="github"
  _post_failure_ensure_token
  env | grep '^GH_TOKEN=' || echo NONE
)"
if [ "${_pfr_tok}" = "GH_TOKEN=tok-from-shell" ]; then
  echo "PASS: failure-report-exports-forge-token-from-shell-push-token"
else
  echo "FAIL: failure-report-exports-forge-token-from-shell-push-token (got ${_pfr_tok})"
  FAILURES=$((FAILURES + 1))
fi

# 2. failure-report-keeps-an-exported-forge-token
# shellcheck disable=SC2030,SC2031 # GH_TOKEN is scoped to this subshell on purpose
_pfr_keep="$(
  export GH_TOKEN="already-exported"
  PUSH_TOKEN="other-tok" FULLSEND_FORGE="github"
  _post_failure_ensure_token
  printf '%s' "${GH_TOKEN}"
)"
if [ "${_pfr_keep}" = "already-exported" ]; then
  echo "PASS: failure-report-keeps-an-exported-forge-token"
else
  echo "FAIL: failure-report-keeps-an-exported-forge-token (got ${_pfr_keep})"
  FAILURES=$((FAILURES + 1))
fi

# 3. failure-report-skipped-when-post-gate-home-refresh-fails (CLEAN_ROOM_FATAL=1)
_pfr_fatal="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"; source "$3"
    CLEAN_ROOM_FATAL=1 POST_FAILURE_REPORTED=false
    REPO_FULL_NAME="o/r" ISSUE_NUMBER="1"
    forge_post_issue_comment() { echo "CALLED"; }
    report_post_failure_to_issue 1
    echo "DONE"
  ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" 2>&1
)"
if [[ "${_pfr_fatal}" == *"DONE"* && "${_pfr_fatal}" != *"CALLED"* ]]; then
  echo "PASS: failure-report-skipped-when-post-gate-home-refresh-fails"
else
  echo "FAIL: failure-report-skipped-when-post-gate-home-refresh-fails (${_pfr_fatal})"
  FAILURES=$((FAILURES + 1))
fi

# 4. failure-report runs gate_barrier when GATE_OPEN=1 (reaping real marked process), skips when GATE_OPEN=0
_pfr_bar="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"; source "$3"
    _CLEAN_ROOM_TMPBASE="$4"
    gate_mark_init
    _cr_refresh_home
    trap "_cr_on_exit" EXIT
    H1="${HOME}"
    mpid=""
    if [[ "${GATE_MARK_ENABLED}" == "1" ]]; then
      (
        ulimit -x "${GATE_MARK_LOCKS}"
        [[ -n "${GATE_MARK_RSS}" ]] && ulimit -m "${GATE_MARK_RSS}"
        setsid sleep 300 </dev/null >/dev/null 2>&1 &
        echo $! > "$4/marked.pid"
      )
      mpid="$(cat "$4/marked.pid")"
    fi
    GATE_OPEN=1 POST_FAILURE_REPORTED=false
    REPO_FULL_NAME="o/r" ISSUE_NUMBER="1" PUSH_TOKEN="t"
    forge_post_issue_comment() {
      local alive="no"
      if [[ -n "${mpid}" ]] && kill -0 "${mpid}" 2>/dev/null; then alive="yes"; fi
      printf "POST_HOME=%s MARKED_ALIVE=%s\n" "${HOME}" "${alive}"
    }
    report_post_failure_to_issue 1
    printf "H1=%s\n" "${H1}"
  ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" "${_cr_pfr_tmp}" 2>&1
)"
_h1="$(printf '%s\n' "${_pfr_bar}" | sed -n 's/^H1=//p')"
_ph="$(printf '%s\n' "${_pfr_bar}" | sed -n 's/^POST_HOME=//p' | awk '{print $1}')"
_ma="$(printf '%s\n' "${_pfr_bar}" | sed -n 's/.*MARKED_ALIVE=//p')"
if [[ -n "${_h1}" && -n "${_ph}" && "${_h1}" != "${_ph}" && "${_ma}" == "no" ]]; then
  echo "PASS: failure-report-waits-for-gate-survivors"
  echo "PASS: failure-report-refreshes-home-without-proc"
  echo "PASS: failure-report-after-clean-survivor-check"
else
  echo "FAIL: failure-report-barrier-refresh (H1=${_h1} POST_HOME=${_ph} MARKED_ALIVE=${_ma})"
  FAILURES=$((FAILURES + 1))
fi

_pfr_skip="$(
  bash -c '
    set -euo pipefail
    source "$1"
    GATE_OPEN=0 POST_FAILURE_REPORTED=false
    REPO_FULL_NAME="o/r" ISSUE_NUMBER="1" PUSH_TOKEN="t"
    gate_barrier() { echo "BARRIER_RAN"; }
    forge_post_issue_comment() { echo "POSTED"; }
    report_post_failure_to_issue 1
  ' _ "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" 2>&1
)"
if [[ "${_pfr_skip}" == *"POSTED"* && "${_pfr_skip}" != *"BARRIER_RAN"* ]]; then
  echo "PASS: failure-report-skips-repeat-survivor-check"
else
  echo "FAIL: failure-report-skips-repeat-survivor-check (${_pfr_skip})"
  FAILURES=$((FAILURES + 1))
fi

# 5. push-refuses-branch-moved-behind-head (plain and signed push paths)
_pr_repo="${_cr_pfr_tmp}/push-ref-repo"
mkdir -p "${_pr_repo}"
git -C "${_pr_repo}" init -q -b feat
git -C "${_pr_repo}" config user.name t && git -C "${_pr_repo}" config user.email t@e
printf 'a\n' > "${_pr_repo}/a" && git -C "${_pr_repo}" add a && git -C "${_pr_repo}" commit -q -m init
git -C "${_pr_repo}" checkout -q --detach HEAD
_pr_rc=0
(
  cd "${_pr_repo}"
  source "${SCRIPT_DIR}/lib/forge-push-url.lib.sh"
  _forge_plain_push_branch feat
) >/dev/null 2>&1 || _pr_rc=$?
if [ "${_pr_rc}" -ne 0 ]; then
  echo "PASS: push-refuses-branch-moved-behind-head"
else
  echo "FAIL: push-refuses-branch-moved-behind-head"
  FAILURES=$((FAILURES + 1))
fi

# 6. graph-policy-init-appends-after-caller-pairs
_gp_out="$(
  bash -c '
    set -euo pipefail
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.test GIT_CONFIG_VALUE_0=keep
    source "$1"; source "$2"; source "$3"
    git_graph_policy_init
    printf "K0=%s V0=%s COUNT=%s\n" "${GIT_CONFIG_KEY_0}" "${GIT_CONFIG_VALUE_0}" "${GIT_CONFIG_COUNT}"
  ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" "${SCRIPT_DIR}/lib/git-graph-policy.lib.sh" 2>&1
)"
if [[ "${_gp_out}" == "K0=user.test V0=keep COUNT=24" ]]; then
  echo "PASS: graph-policy-init-appends-after-caller-pairs"
else
  echo "FAIL: graph-policy-init-appends-after-caller-pairs (got ${_gp_out})"
  FAILURES=$((FAILURES + 1))
fi

rm -rf "${_cr_pfr_tmp}"

echo ""
if [ ${FAILURES} -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All post-failure-report tests passed"
