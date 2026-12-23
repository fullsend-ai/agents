#!/usr/bin/env bash
# post-scribe-test.sh — Test post-scribe.sh with fixture JSON inputs.
#
# Run from the repo root: bash scripts/post-scribe-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"

POST_SCRIPT="$(resolve_agent_script post-scribe)"
FAILURES=0

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

GH_LOG="${TMPDIR}/gh-calls.log"
CURL_LOG="${TMPDIR}/curl-calls.log"
FULLSEND_LOG="${TMPDIR}/fullsend-calls.log"
ISSUE_BODY="${TMPDIR}/issue-body.md"
MOCK_BIN="${TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"

# Mock fullsend CLI — handles `fullsend issues create --tracker jira`
FULLSEND_ENV_LOG="${TMPDIR}/fullsend-env.log"
cat > "${MOCK_BIN}/fullsend" <<MOCKEOF
#!/usr/bin/env bash
echo "fullsend \$*" >> "${FULLSEND_LOG}"
# Record the Jira credentials the CLI reads from its environment.
echo "token=\${FULLSEND_JIRA_TOKEN-unset} email=\${FULLSEND_JIRA_EMAIL-unset} client-id=\${FULLSEND_JIRA_CLIENT_ID-unset} client-secret=\${FULLSEND_JIRA_CLIENT_SECRET:+set}" >> "${FULLSEND_ENV_LOG}"
if [[ "\$1" == "issues" ]] && [[ "\$2" == "create" ]]; then
  if [[ "\$3" == "--help" ]]; then
    echo "Usage: fullsend issues create [flags]"
    exit 0
  fi
  if [[ -n "\${FULLSEND_MOCK_FAIL_TITLE:-}" ]] && [[ "\$*" == *"--title \${FULLSEND_MOCK_FAIL_TITLE}"* ]]; then
    echo "ERROR: mocked creation failure for \${FULLSEND_MOCK_FAIL_TITLE}" >&2
    exit 1
  fi
  # Read --body from stdin if present (consume it so pipe doesn't break)
  cat > "${ISSUE_BODY}"
  : > "${TMPDIR}/jira-labels.jsonl"
  if [[ "\${JIRA_MOCK_NO_CREATE_URL:-}" == "1" ]]; then
    echo '{"number":100,"key":"PROJ-100"}'
  else
    jq -cn --arg site "\${JIRA_MOCK_CREATE_SITE:-https://mock.atlassian.net}" \
      '{number:100,key:"PROJ-100",url:(\$site + "/browse/PROJ-100")}'
  fi
  exit 0
fi
if [[ "\$2" == set-fields && "\$3" == --help ]]; then
  case "\${FULLSEND_MOCK_FIELD_SUPPORT:-all}" in
    none) printf 'Usage:\n  fullsend issues [command]\n'; exit 0 ;;
    typed) printf 'Usage:\n  fullsend issues set-fields [flags]\n      --field stringArray\n'; exit 0 ;;
  esac
  printf 'Usage:\n  fullsend issues set-fields [flags]\n      --field stringArray\n      --field-file stringArray\n'
  exit 0
fi
if [[ "\$2" == add-label || "\$2" == set-fields ]]; then
  op="\$2"
  shift 2
  fields='{}'
  while (( \$# > 0 )); do
    case "\$1" in
      --label)
        jq -cn --arg label "\$2" '{add:\$label}' >> "${TMPDIR}/jira-labels.jsonl"
        sed -i.bak '/^LABEL_PUT_DATA=/d' "${CURL_LOG}"
        printf 'LABEL_PUT_DATA=%s\n' "\$(jq -cs '{update:{labels:.}}' "${TMPDIR}/jira-labels.jsonl")" >> "${CURL_LOG}"
        [[ "\${JIRA_MOCK_LABEL_FAIL:-}" != 1 ]]
        exit \$?
        ;;
      --field-file)
        fields=\$(jq -ec --arg id "\${2%%=*}" --slurpfile doc "\${2#*=}" '. + {(\$id):\$doc[0]}' <<< "\${fields}") || exit 1
        shift
        ;;
      --field)
        key="\${2%%:*}"
        value="\${2#*=}"
        case "\${value}" in
          'Future Sustainability') id=951 ;;
          Uncategorized) id=952 ;;
          *) exit 1 ;;
        esac
        fields=\$(jq -c --arg id "\${id}" --arg key "\${key}" '{(\$key):{id:\$id}}' <<< '{}')
        shift
        ;;
    esac
    shift
  done
  if [[ "\${op}" == set-fields ]]; then
    printf 'CUSTOM_PUT_DATA=%s\n' "\$(jq -c '{fields:.}' <<< "\${fields}")" >> "${CURL_LOG}"
    if [[ -n "\${JIRA_MOCK_CUSTOM_FAIL:-}" && "\${fields}" == *"\"\${JIRA_MOCK_CUSTOM_FAIL}\""* ]]; then
      echo 'response content must not leak' >&2
      exit 1
    fi
    exit 0
  fi
fi
exit 1
MOCKEOF
chmod +x "${MOCK_BIN}/fullsend"

cat > "${MOCK_BIN}/gh" <<MOCKEOF
#!/usr/bin/env bash
if [[ "\$1" == "api" ]] && [[ "\$2" == *"/comments" ]] && [[ "\$*" == *"--paginate"* ]]; then
  echo "gh \$*" >> "${GH_LOG}"
  echo "[]"
  exit 0
fi
if [[ "\$1" == "issue" ]] && [[ "\$2" == "comment" ]]; then
  echo "gh \$*" >> "${GH_LOG}"
  exit 0
fi
if [[ "\$1" == "issue" ]] && [[ "\$2" == "create" ]]; then
  echo "gh \$*" >> "${GH_LOG}"
  while [[ \$# -gt 1 ]]; do
    if [[ "\$1" == '--body-file' ]]; then
      cat -- "\$2" > "${TMPDIR}/github-issue-body.md" || exit 1
      break
    fi
    shift
  done
  echo "https://github.com/mock-org/mock-repo/issues/999"
  exit 0
fi
echo "gh \$*" >> "${GH_LOG}"
MOCKEOF
chmod +x "${MOCK_BIN}/gh"

# Retry tests verify backoff without waiting.

cat > "${MOCK_BIN}/curl" <<MOCKEOF
#!/usr/bin/env bash
echo "curl \$*" >> "${CURL_LOG}"

# Detect endpoint from URL argument
URL=""
for arg in "\$@"; do
  if [[ "\${arg}" == https://* ]]; then
    URL="\${arg}"
  fi
done
DATA=""
PREV=""
for arg in "\$@"; do
  [[ "\${PREV}" == "--data" ]] && DATA="\${arg}"
  PREV="\${arg}"
done

# OAuth 2.0 client-credentials token request: the body comes on stdin.
if [[ "\${URL}" == "https://auth.atlassian.com/oauth/token" ]]; then
  cat > /dev/null
  printf '{"access_token":"minted-access-token","expires_in":3600}\n200'
  exit 0
fi

# Jira Cloud REST API
if [[ "\${URL}" == *"atlassian.net/rest/api/3"* ]]; then
  case "\${URL}" in
    */issue/createmeta/PROJ/issuetypes\?*)
      if [[ "\${JIRA_MOCK_PAGED_META:-}" == "1" ]]; then
        if [[ "\${URL}" == *"startAt=0"* ]]; then
          echo '{"issueTypes":[{"id":"10002","name":"Bug"}],"startAt":0,"total":2,"isLast":false}'
        else
          echo '{"issueTypes":[{"id":"10001","name":"Task"}],"startAt":1,"total":2,"isLast":true}'
        fi
      else
        echo '{"issueTypes":[{"id":"10001","name":"Task"}]}'
      fi
      ;;
    */issue/createmeta/PROJ/issuetypes/10001\?*)
      if [[ "\${JIRA_MOCK_PAGED_META:-}" == "1" ]]; then
        if [[ "\${URL}" == *"startAt=0"* ]]; then
          echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false}],"startAt":0,"total":2,"isLast":false}'
        else
          echo '{"fields":[{"fieldId":"customfield_10060","required":true,"hasDefaultValue":false}],"startAt":1,"total":2,"isLast":true}'
        fi
      elif [[ "\${JIRA_MOCK_REQUIRED_FIELD:-}" == "1" ]]; then
        echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false},{"fieldId":"customfield_10050","required":true,"hasDefaultValue":false}]}'
      elif [[ "\${JIRA_MOCK_REQUIRED_LABELS:-}" == "1" ]]; then
        echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false},{"fieldId":"description","required":false,"hasDefaultValue":false},{"fieldId":"labels","required":true,"hasDefaultValue":false}]}'
      elif [[ "\${JIRA_MOCK_NO_LABELS:-}" == "1" ]]; then
        echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false},{"fieldId":"description","required":false,"hasDefaultValue":false}]}'
      elif [[ "\${JIRA_MOCK_NO_DESCRIPTION:-}" == "1" ]]; then
        echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false},{"fieldId":"labels","required":false,"hasDefaultValue":false}]}'
      elif [[ -n "\${JIRA_MOCK_CUSTOM_META:-}" ]]; then
        # Return custom fields on page two, using the alternate key property.
        if [[ "\${URL}" == *"startAt=0"* ]]; then
          echo '{"fields":[{"fieldId":"description"},{"fieldId":"labels"}],"isLast":false}'
        else
          jq -cn --argjson fields "\${JIRA_MOCK_CUSTOM_META}" '{fields: \$fields, isLast: true}'
        fi
      else
        echo '{"fields":[{"fieldId":"summary","required":true,"hasDefaultValue":false},{"fieldId":"description","required":false,"hasDefaultValue":false},{"fieldId":"labels","required":false,"hasDefaultValue":false},{"fieldId":"reporter","required":true,"hasDefaultValue":true},{"fieldId":"customfield_10718","schema":{"type":"string","custom":"com.atlassian.jira.plugin.system.customfieldtypes:textarea"}},{"fieldId":"customfield_10464","schema":{"type":"option"},"allowedValues":[{"id":"951","value":"Future Sustainability"},{"id":"952","value":"Uncategorized"},{"id":"953","value":"Incidents & Support","disabled":true},{"id":"954","value":"Future\u0000 Sustainability"}]}]}'
      fi
      ;;
    */search/jql)
      if [[ "\${JIRA_MOCK_BAD_SEARCH:-}" == "html" ]]; then
        echo '<html>maintenance</html>'
      elif [[ "\${JIRA_MOCK_BAD_SEARCH:-}" == "no-issues" ]]; then
        echo '{"isLast":true}'
      elif [[ "\${JIRA_MOCK_BAD_SEARCH:-}" == "islast-false-no-token" ]]; then
        echo '{"issues":[],"isLast":false}'
      elif [[ "\${JIRA_MOCK_ENDLESS:-}" == "1" ]]; then
        echo '{"issues":[{"key":"PROJ-3","fields":{"summary":"Unrelated"}}],"nextPageToken":"more","isLast":false}'
      elif [[ "\${DATA}" == *'添加深色模式'* ]]; then
        if [[ "\${JIRA_MOCK_DUP_CJK:-}" == "1" ]]; then
          echo '{"issues":[{"key":"PROJ-8","fields":{"summary":"添加深色模式"}}],"isLast":true}'
        else
          echo '{"issues":[],"isLast":true}'
        fi
      elif [[ "\${DATA}" == *'"nextPageToken":"p2"'* ]]; then
        if [[ "\${JIRA_MOCK_DUP:-}" == "1" ]]; then
          echo '{"issues":[{"key":"PROJ-7","fields":{"summary":"Add dark mode"}}],"isLast":true}'
        else
          echo '{"issues":[],"isLast":true}'
        fi
      else
        echo '{"issues":[{"key":"PROJ-3","fields":{"summary":"Add dark mode toggle"}}],"nextPageToken":"p2","isLast":false}'
      fi
      ;;
    */serverInfo)
      jq -cn --arg site "\${JIRA_MOCK_REST_SITE:-https://mock.atlassian.net}" '{baseUrl:\$site}'
      ;;
    */issue/PROJ-*)
      echo 'Jira issue mutations must use Fullsend' >&2
      exit 22
      ;;
    *)
      exit 22
      ;;
  esac
  exit 0
fi

# Slack incoming webhook — success unless fail/timeout markers are set.
# Exit 28 matches curl's timeout status (connection or --max-time).
if [[ "\${URL}" == *"hooks.slack.com"* ]]; then
  if [[ -f "${TMPDIR}/slack-timeout" ]]; then
    exit 28
  fi
  if [[ -f "${TMPDIR}/slack-fail" ]]; then
    exit 1
  fi
  # Capture the piped payload (sent via --data-binary @-) so tests can assert
  # on the notification text (issues #1618, #706).
  SLACK_BODY="\$(cat 2>/dev/null || true)"
  printf 'SLACK_PAYLOAD=%s\n' "\$(printf '%s' "\${SLACK_BODY}" | tr '\n' ' ')" >> "${CURL_LOG}"
  echo "ok"
  exit 0
fi

# Note listing (comments) — return empty array
if [[ "\${URL}" == *"/notes"* ]] && [[ " \$* " == *" GET "* ]]; then
  echo "[]"
  exit 0
fi

# Note creation (comments) — succeed
if [[ "\${URL}" == *"/notes" ]] && [[ " \$* " == *" POST "* ]]; then
  echo '{"id": 1}'
  exit 0
fi

# Issue creation — return fake URL
if [[ "\${URL}" == *"/issues" ]] && [[ " \$* " == *" POST "* ]]; then
  echo '{"web_url": "https://gitlab.com/mock-group/mock-project/-/issues/999", "iid": 999}'
  exit 0
fi

exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/curl"

# Fail if the post-script still shells out to bc (not in the runner image).
cat > "${MOCK_BIN}/bc" <<'MOCKEOF'
#!/usr/bin/env bash
echo "bc was invoked" >&2
exit 127
MOCKEOF
chmod +x "${MOCK_BIN}/bc"

export PATH="${MOCK_BIN}:${PATH}"
# Isolate the runner-side scribe workspace so the meta file (no-notes #1618 and
# meeting-title #706) lives under the test tempdir, not the real ${RUNNER_TEMP:-/tmp}.
export RUNNER_TEMP="${TMPDIR}"
export SCRIBE_REPO="mock-org/mock-repo"
export GH_TOKEN="fake-token"
export SCRIBE_DRY_RUN="true"
# shellcheck disable=SC2031 # FULLSEND_FORGE exported for subshell test runs
export FULLSEND_FORGE="github"
unset SCRIBE_JIRA_ACCEPTANCE_FIELD SCRIBE_JIRA_ACTIVITY_TYPE_FIELD

run_test() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${CURL_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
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

  if [[ -n "${expected_pattern}" ]] && ! grep -qF "${expected_pattern}" "${GH_LOG}" 2>/dev/null; then
    if ! grep -qF "${expected_pattern}" "${CURL_LOG}" 2>/dev/null; then
      if ! grep -qF "${expected_pattern}" "${FULLSEND_LOG}" 2>/dev/null; then
        if ! grep -qF "${expected_pattern}" "${TMPDIR}/stdout.log"; then
          echo "FAIL: ${test_name} — expected pattern '${expected_pattern}' not found"
          echo "stdout:"
          cat "${TMPDIR}/stdout.log"
          echo "gh calls:"
          cat "${GH_LOG}" 2>/dev/null || true
          echo "curl calls:"
          cat "${CURL_LOG}" 2>/dev/null || true
          echo "fullsend calls:"
          cat "${FULLSEND_LOG}" 2>/dev/null || true
          FAILURES=$((FAILURES + 1))
          return
        fi
      fi
    fi
  fi

  echo "PASS: ${test_name}"
}

run_test_stdout() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${CURL_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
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

  if ! grep -qF "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# run_test_content_suppressed — run the post-script and assert that stdout
# contains the expected pattern and never contains the forbidden value.
run_test_content_suppressed() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"
  local forbidden_stdout="$4"
  local expected_rejections="${5:-1}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${CURL_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if grep -qF "${forbidden_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — forbidden value '${forbidden_stdout}' found in stdout"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF "Gate rejections: ${expected_rejections}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected Gate rejections: ${expected_rejections}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- GitHub test cases (FULLSEND_FORGE=github) ---

run_test_missing_dry_run() {
  local run_dir="${TMPDIR}/run-missing-dry-run"
  mkdir -p "${run_dir}/iteration-1/output"
  echo '{"topics":[],"new_issues":[],"stats":{"notes_processed":0,"topics_extracted":0,"existing_matched":0,"new_proposed":0,"omitted":0}}' \
    > "${run_dir}/iteration-1/output/agent-result.json"
  local exit_code=0
  (cd "${run_dir}" && env -u SCRIBE_DRY_RUN bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -eq 0 ]]; then
    echo "FAIL: missing-dry-run-fails — expected failure but got success"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: missing-dry-run-fails (expected failure, got exit code ${exit_code})"
}

run_test_missing_dry_run

run_test_stdout "github/dry-run-comment" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "[DRY RUN] Would post comment"

run_test_stdout "github/low-confidence-rejected" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.2,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "GATE REJECTED"

run_test_stdout "github/confidence-at-threshold-passes" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.6,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "[DRY RUN] Would post comment"

run_test_stdout "github/confidence-decimal-just-below-rejected" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.59,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "GATE REJECTED"

run_test_stdout "github/confidence-equal-decimal-passes" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.60,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "[DRY RUN] Would post comment"

export SCRIBE_MIN_CONFIDENCE="1.5"
run_test_stdout "github/min-confidence-above-one-fails" \
  '{"topics":[],"new_issues":[],"stats":{"notes_processed":0,"topics_extracted":0,"existing_matched":0,"new_proposed":0,"omitted":0}}' \
  "" \
  "true"
unset SCRIBE_MIN_CONFIDENCE

run_test_stdout "github/public-safe-false-rejected" \
  '{"topics":[{"topic":"Comp review","summary":"**Meeting update — 2026-04-28**\n\nSalary discussion.","existing_issue":42,"confidence":0.9,"public_safe":false,"public_safe_category":"hr","omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: hr"

run_test_stdout "github/sensitive-email-rejected" \
  '{"topics":[{"topic":"Contact follow-up","summary":"**Meeting update — 2026-04-28**\n\nReach out at alice@example.com.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: sensitive content"
if grep -qF "alice@example.com" "${TMPDIR}/stdout.log"; then
  echo "FAIL: github/sensitive-email-not-in-stdout — sensitive text leaked to stdout"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: github/sensitive-email-not-in-stdout"
fi

run_test_stdout "github/sensitive-title-rejected" \
  '{"topics":[],"new_issues":[{"title":"Contact alice@example.com","summary":"Follow up.","body":"## Problem\nContact.\n\n## Acceptance criteria\n- [ ] Done","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: sensitive content"
if grep -qF "alice@example.com" "${TMPDIR}/stdout.log"; then
  echo "FAIL: github/sensitive-title-not-in-stdout — sensitive title leaked to stdout"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: github/sensitive-title-not-in-stdout"
fi

# Content gates must run before every gate that prints the title/topic,
# so a low-confidence proposal with sensitive content is never printed.
run_test_content_suppressed "github/low-confidence-sensitive-topic-suppressed" \
  '{"topics":[{"topic":"Ping alice@example.com","summary":"**Meeting update — 2026-04-28**\n\nFollow up.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.2,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: sensitive content" \
  "alice@example.com"

run_test_content_suppressed "github/low-confidence-sensitive-summary-suppressed" \
  '{"topics":[{"topic":"Payroll followup","summary":"**Meeting update — 2026-04-28**\n\nSSN 123-45-6789.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.2,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: sensitive content" \
  "Payroll followup"

run_test_content_suppressed "github/invalid-issue-unicode-topic-suppressed" \
  '{"topics":[{"topic":"Hidden\u200bdirective","summary":"**Meeting update — 2026-04-28**\n\nFollow up.","existing_issue":"abc","confidence":0.2,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: suspicious Unicode" \
  "Hidden"

run_test_content_suppressed "github/omitted-sensitive-topic-suppressed" \
  '{"topics":[{"topic":"Ping alice@example.com","summary":null,"existing_issue":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":"not actionable"}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":0,"new_proposed":0,"omitted":1}}' \
  "OMITTED: item 1 of 1 (details suppressed)" \
  "alice@example.com" \
  0

run_test_content_suppressed "github/omitted-clean-topic-unsuppressed" \
  '{"topics":[{"topic":"Rollout followup","summary":null,"existing_issue":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":"not actionable"}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":0,"new_proposed":0,"omitted":1}}' \
  "OMITTED: [Rollout followup] — not actionable" \
  "(details suppressed)" \
  0

run_test_content_suppressed "github/no-issue-sensitive-topic-skipped" \
  '{"topics":[{"topic":"Ping alice@example.com","summary":"Follow up.","existing_issue":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":0,"new_proposed":0,"omitted":0}}' \
  "Topics processed: 1" \
  "alice@example.com" \
  0

run_test_content_suppressed "github/low-confidence-sensitive-new-issue-title-suppressed" \
  '{"topics":[],"new_issues":[{"title":"Email bob@example.com about rollout","summary":"Rollout.","body":"## Problem\nRollout.\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.2,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: sensitive content" \
  "bob@example.com"

run_test_content_suppressed "github/low-confidence-sensitive-new-issue-body-suppressed" \
  '{"topics":[],"new_issues":[{"title":"Rollout followup","summary":"Rollout.","body":"## Problem\nContact bob@example.com.\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.2,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: sensitive content" \
  "Rollout followup"

run_test_content_suppressed "github/invalid-confidence-unicode-new-issue-suppressed" \
  '{"topics":[],"new_issues":[{"title":"Hidden\u202edirective","summary":"Rollout.","body":"## Problem\nRollout.","confidence":"invalid","public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: suspicious Unicode" \
  "Hidden"

run_test_content_suppressed "github/sensitive-new-issue-label-suppressed" \
  '{"topics":[],"new_issues":[{"title":"Rollout followup","summary":"Rollout.","body":"## Problem\nRollout.","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes","bob@example.com"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: sensitive content" \
  "bob@example.com"

# Unbounded fields (labels, omit_reason) larger than the pipe buffer must still
# be scanned in full: a detector whose reader exits early must not report
# "clean" because the writer was killed by SIGPIPE. The match sits on the first
# line and the padding is many short lines (JSON \n escapes, ~600KB decoded —
# well past both the pipe buffer and grep's read buffer), so an early-exiting
# reader stops before the writer has finished.
PADDING="$(printf 'a\\n%.0s' $(seq 1 300000))"
# JSON escape for U+200B (zero-width space), decoded by jq in the post-script.
ZWSP_ESCAPE="\\u200b"

run_test_content_suppressed "github/oversized-omit-reason-sensitive-suppressed" \
  '{"topics":[{"topic":"Rollout followup","summary":null,"existing_issue":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":"bob@example.com\n'"${PADDING}"'"}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":0,"new_proposed":0,"omitted":1}}' \
  "OMITTED: item 1 of 1 (details suppressed)" \
  "bob@example.com" \
  0

run_test_content_suppressed "github/oversized-omit-reason-unicode-suppressed" \
  '{"topics":[{"topic":"Rollout followup","summary":null,"existing_issue":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":"Hidden'"${ZWSP_ESCAPE}"'directive\n'"${PADDING}"'"}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":0,"new_proposed":0,"omitted":1}}' \
  "OMITTED: item 1 of 1 (details suppressed)" \
  "Hidden" \
  0

run_test_content_suppressed "github/oversized-label-sensitive-suppressed" \
  '{"topics":[],"new_issues":[{"title":"Rollout followup","summary":"Rollout.","body":"## Problem\nRollout.","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes","bob@example.com\n'"${PADDING}"'"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "content gate: sensitive content" \
  "bob@example.com"

run_test_stdout "github/code-block-rejected" \
  '{"topics":[{"topic":"Config change","summary":"**Meeting update — 2026-04-28**\n\nUse ```yaml\nkey: value\n``` in the workflow.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "contains code block"

run_test_stdout "github/new-issue-code-block-rejected" \
  '{"topics":[],"new_issues":[{"title":"Add config","summary":"Need config docs.","body":"## Problem\nUse ```yaml\nkey: value\n``` here.\n\n## Options considered\nInline only.\n\n## Acceptance criteria\n- [ ] Works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "issue body contains code block"

run_test_stdout "github/dedup-merges-duplicate-issues" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\nPoint A.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.8,"public_safe":true,"public_safe_category":null,"omit_reason":null},{"topic":"CI reliability (cont.)","summary":"**Meeting update — 2026-04-28**\n\nPoint B.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":2,"existing_matched":2,"new_proposed":0,"omitted":0}}' \
  "Dedup: merged 2"

export SCRIBE_MODE="comments_only"
run_test_stdout "github/comments-only-mode-skips-new-issues" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Options considered\nTheme toggle.\n\n## Acceptance criteria\n- [ ] Toggle works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "Skipping 1 new issue proposals (mode: comments_only)"
export SCRIBE_MODE="all"

export SCRIBE_MODE="new_issues_only"
run_test_stdout "github/new-issues-only-invalid-confidence-rejected" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Options considered\nTheme toggle.\n\n## Acceptance criteria\n- [ ] Toggle works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":"invalid","public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "GATE REJECTED"
export SCRIBE_MODE="all"

export SCRIBE_DRY_RUN="false"
run_test "github/split-acceptance-criteria-create" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Add a theme.","body":"## Problem\nNo dark mode.\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","acceptance_criteria":"- [ ] Toggle works\n- [ ] Selection persists","confidence":0.9,"public_safe":true,"labels":[]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  'gh issue create'
if [[ "$(grep -c '^gh issue create ' "${GH_LOG}")" == 1 ]] && \
    diff -u <(printf '%s\n' '> [!NOTE]' \
      '> This issue was automatically generated from meeting notes by the scribe agent.' \
      '> Please review, edit, and add any missing context before prioritizing.' '' \
      '## Problem' 'No dark mode.' '' '## Acceptance criteria' \
      '- [ ] Toggle works' '- [ ] Selection persists' '' '## Related'; \
      printf '%s' 'Source: [Meeting notes](https://docs.google.com/document/d/abc123)') \
      "${TMPDIR}/github-issue-body.md"; then
  echo 'PASS: github/split-acceptance-criteria-body'
else
  echo 'FAIL: github/split-acceptance-criteria-body — expected one issue with criteria before Related'
  FAILURES=$((FAILURES + 1))
fi

run_test "github/live-mode-uses-paginate-for-idempotency" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "api --paginate repos/mock-org/mock-repo/issues/42/comments"

# Omitted and unsafe topics carry summary: null (issue #1838). They must
# never cause writes, and must not suppress a valid actionable topic.
run_test "github/omitted-and-unsafe-null-summary-no-writes" \
  '{"topics":[{"topic":"Low-confidence aside","summary":null,"existing_issue":42,"new_issue_title":null,"confidence":0.3,"public_safe":true,"public_safe_category":null,"omit_reason":"Below confidence threshold"},{"topic":"Unsafe topic","summary":null,"existing_issue":43,"new_issue_title":null,"confidence":0.9,"public_safe":false,"public_safe_category":"hr","omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":2,"existing_matched":0,"new_proposed":0,"omitted":2}}' \
  "OMITTED: [Low-confidence aside]"
if grep -qF "issue comment" "${GH_LOG}"; then
  echo "FAIL: github/omitted-and-unsafe-null-summary-no-writes — omitted/unsafe topic posted a comment"
  FAILURES=$((FAILURES + 1))
fi
if ! grep -qF "content gate: hr" "${TMPDIR}/stdout.log"; then
  echo "FAIL: github/omitted-and-unsafe-null-summary-no-writes — unsafe topic not rejected by content gate"
  FAILURES=$((FAILURES + 1))
fi

run_test "github/mixed-omitted-unsafe-actionable-one-write" \
  '{"topics":[{"topic":"Low-confidence aside","summary":null,"existing_issue":42,"new_issue_title":null,"confidence":0.3,"public_safe":true,"public_safe_category":null,"omit_reason":"Below confidence threshold"},{"topic":"Unsafe topic","summary":null,"existing_issue":43,"new_issue_title":null,"confidence":0.9,"public_safe":false,"public_safe_category":"hr","omit_reason":null},{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\nPoint A.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"new_issue_title":null,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null},{"topic":"Omitted with placeholder","summary":"OMITTED_CONTENT_MARKER","existing_issue":42,"new_issue_title":null,"confidence":0.3,"public_safe":true,"public_safe_category":null,"omit_reason":"Below confidence threshold"}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":4,"existing_matched":1,"new_proposed":0,"omitted":3}}' \
  "gh issue comment 42 --repo mock-org/mock-repo --body-file -"
MIXED_COMMENTS=$(grep -cF "issue comment" "${GH_LOG}" || true)
if [[ "${MIXED_COMMENTS}" -ne 1 ]]; then
  echo "FAIL: github/mixed-omitted-unsafe-actionable-one-write — expected 1 comment, got ${MIXED_COMMENTS}"
  FAILURES=$((FAILURES + 1))
fi
if grep -qF "Dedup: merged" "${TMPDIR}/stdout.log"; then
  echo "FAIL: github/mixed-omitted-unsafe-actionable-one-write — omitted topic was merged into actionable topic"
  FAILURES=$((FAILURES + 1))
fi
export SCRIBE_DRY_RUN="true"

# ---------------------------------------------------------------------------
# FULLSEND_VALIDATED_ITERATION_DIR tests
# ---------------------------------------------------------------------------

VALIDATED_DIR_FIXTURE='{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}'
WRONG_ITERATION_FIXTURE='{"topics":[{"topic":"WRONG_ITERATION_MARKER","summary":"should not be used","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}'

run_validated_dir_test() {
  local test_name="$1"
  local validated_dir_file="$2"   # "agent-result.json", "result.json", or "none"
  local expect_failure="${3:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  local validated_dir="${run_dir}/validated-output"
  mkdir -p "${validated_dir}"

  if [[ "${validated_dir_file}" != "none" ]]; then
    echo "${VALIDATED_DIR_FIXTURE}" > "${validated_dir}/${validated_dir_file}"
  fi

  # A later iteration with different, distinguishable content — must never
  # be used when FULLSEND_VALIDATED_ITERATION_DIR is set.
  mkdir -p "${run_dir}/iteration-2/output"
  echo "${WRONG_ITERATION_FIXTURE}" > "${run_dir}/iteration-2/output/agent-result.json"

  : > "${GH_LOG}"
  : > "${CURL_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    export FULLSEND_VALIDATED_ITERATION_DIR="${validated_dir}"
    bash "${POST_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ "${expect_failure}" == "true" ]]; then
    if [[ ${exit_code} -eq 0 ]]; then
      echo "FAIL: ${test_name} — expected failure but got success"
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

  if grep -qF "WRONG_ITERATION_MARKER" "${TMPDIR}/stdout.log" "${GH_LOG}" "${CURL_LOG}" 2>/dev/null; then
    echo "FAIL: ${test_name} — used iteration-2's output instead of the validated iteration"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_validated_dir_test "validated-dir-expected-filename" "agent-result.json"
run_validated_dir_test "validated-dir-fallback-filename" "result.json"
run_validated_dir_test "validated-dir-neither-filename" "none" "true"

# Provenance is host-selected before contextual labels cross the guard. Keep
# the absent/null default and the explicit empty-list behavior unchanged.
LABEL_FIXTURE='{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Acceptance criteria\n- [ ] Toggle works","confidence":0.9,"public_safe":true,"public_safe_category":null}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}'
export SCRIBE_DRY_RUN="true"
run_test_stdout "github/absent-labels-keep-provenance" "${LABEL_FIXTURE}" \
  "[DRY RUN] Labels: fs:scribe:meeting-notes"
run_test_stdout "github/null-labels-keep-provenance" \
  "$(jq -c '.new_issues[0].labels = null' <<<"${LABEL_FIXTURE}")" \
  "[DRY RUN] Labels: fs:scribe:meeting-notes"
for provenance in meeting-notes fs:scribe:meeting-notes; do
  run_test_stdout "github/${provenance//:/_}-emits-canonical-provenance" \
    "$(jq -c --arg label "${provenance}" '.new_issues[0].labels = [$label]' <<<"${LABEL_FIXTURE}")" \
    "[DRY RUN] Labels: fs:scribe:meeting-notes"
done
run_test_stdout "github/empty-labels-have-no-provenance" \
  "$(jq -c '.new_issues[0].labels = []' <<<"${LABEL_FIXTURE}")" \
  "[DRY RUN] Labels: "
if ! grep -qFx '    [DRY RUN] Labels: ' "${TMPDIR}/stdout.log"; then
  echo "FAIL: github/explicit-empty-list-remains-empty"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: github/explicit-empty-list-remains-empty"
fi
LABEL_INJECTION_FIXTURE=$(jq -c '.new_issues[0].labels = ["meeting-notes","FS:fix:off","ready-for-review","bug","risk/low","code-agent-failed","team::platform"," area/api","area/api ","safe,fs:code:ready","area/api","team:platform","customer requested"]' <<<"${LABEL_FIXTURE}")
run_test_stdout "github/dry-run-filters-control-injection" "${LABEL_INJECTION_FIXTURE}" \
  "[DRY RUN] Labels: fs:scribe:meeting-notes,area/api,team:platform,customer requested"
export SCRIBE_DRY_RUN="false"
run_test "github/live-filters-control-injection" "${LABEL_INJECTION_FIXTURE}" \
  " --label fs:scribe:meeting-notes,area/api,team:platform,customer requested"
export SCRIBE_DRY_RUN="true"

# --- GitLab test cases (FULLSEND_FORGE=gitlab) ---

# shellcheck disable=SC2031 # FULLSEND_FORGE exported for subshell test runs
export FULLSEND_FORGE="gitlab"
export GITLAB_TOKEN="fake-gitlab-token"
export SCRIBE_REPO="mock-group/mock-project"
export CI_SERVER_HOST="gitlab.com"

run_test_stdout "gitlab/dry-run-comment" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "[DRY RUN] Would post comment"

run_test_stdout "gitlab/low-confidence-rejected" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.2,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "GATE REJECTED"

run_test_stdout "gitlab/public-safe-false-rejected" \
  '{"topics":[{"topic":"Comp review","summary":"**Meeting update — 2026-04-28**\n\nSalary discussion.","existing_issue":42,"confidence":0.9,"public_safe":false,"public_safe_category":"hr","omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: hr"

run_test_stdout "gitlab/dedup-merges-duplicate-issues" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\nPoint A.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.8,"public_safe":true,"public_safe_category":null,"omit_reason":null},{"topic":"CI reliability (cont.)","summary":"**Meeting update — 2026-04-28**\n\nPoint B.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":2,"existing_matched":2,"new_proposed":0,"omitted":0}}' \
  "Dedup: merged 2"

run_test_stdout "gitlab/sensitive-email-rejected" \
  '{"topics":[{"topic":"Contact follow-up","summary":"**Meeting update — 2026-04-28**\n\nReach out at alice@example.com.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "content gate: sensitive content"

run_test_stdout "gitlab/code-block-rejected" \
  '{"topics":[{"topic":"Config change","summary":"**Meeting update — 2026-04-28**\n\nUse ```yaml\nkey: value\n``` in the workflow.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "contains code block"

run_test_stdout "gitlab/new-issue-code-block-rejected" \
  '{"topics":[],"new_issues":[{"title":"Add config","summary":"Need config docs.","body":"## Problem\nUse ```yaml\nkey: value\n``` here.\n\n## Options considered\nInline only.\n\n## Acceptance criteria\n- [ ] Works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "issue body contains code block"

export SCRIBE_MODE="comments_only"
run_test_stdout "gitlab/comments-only-mode-skips-new-issues" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Options considered\nTheme toggle.\n\n## Acceptance criteria\n- [ ] Toggle works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "Skipping 1 new issue proposals (mode: comments_only)"
export SCRIBE_MODE="all"

export SCRIBE_MODE="new_issues_only"
run_test_stdout "gitlab/new-issues-only-invalid-confidence-rejected" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Options considered\nTheme toggle.\n\n## Acceptance criteria\n- [ ] Toggle works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":"invalid","public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "GATE REJECTED"
export SCRIBE_MODE="all"

export SCRIBE_DRY_RUN="false"
run_test "gitlab/live-mode-posts-comment" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "mock-group%2Fmock-project/issues/42/notes"
run_test "gitlab/live-mode-creates-issue" \
  '{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Options considered\nTheme toggle.\n\n## Acceptance criteria\n- [ ] Toggle works\n\n## Related\nSource: [Meeting notes](https://docs.google.com/document/d/abc123)","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}' \
  "mock-group%2Fmock-project/issues"

# Live GitLab writes must succeed even when Slack cannot be notified.
touch "${TMPDIR}/slack-fail"
export SCRIBE_SLACK_WEBHOOK_URL="https://hooks.slack.com/test-webhook"
run_test_stdout "gitlab/live-write-succeeds-when-slack-fails" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "WARNING: Slack notification failed (non-fatal)"
if ! grep -qF "mock-group%2Fmock-project/issues/42/notes" "${CURL_LOG}"; then
  echo "FAIL: gitlab/live-write-succeeds-when-slack-fails — GitLab write missing from curl log"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
fi
unset SCRIBE_SLACK_WEBHOOK_URL
rm -f "${TMPDIR}/slack-fail"
export SCRIBE_DRY_RUN="true"

# --- GitLab self-managed origin with a non-default HTTPS port (#1732) ---
# API requests and generated links must keep the port from CI_SERVER_URL.

export CI_SERVER_URL="https://ce.example.test:34881"
export CI_SERVER_HOST="ce.example.test"
export SCRIBE_DRY_RUN="false"
export GITHUB_STEP_SUMMARY="${TMPDIR}/step-summary.md"
: > "${GITHUB_STEP_SUMMARY}"
run_test "gitlab/custom-port-api-url-keeps-port" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "https://ce.example.test:34881/api/v4/projects/mock-group%2Fmock-project/issues/42/notes"
if grep -qF "](https://ce.example.test:34881/mock-group/mock-project/-/issues/42)" "${GITHUB_STEP_SUMMARY}"; then
  echo "PASS: gitlab/custom-port-step-summary-link-keeps-port"
else
  echo "FAIL: gitlab/custom-port-step-summary-link-keeps-port — issue link missing port"
  cat "${GITHUB_STEP_SUMMARY}"
  FAILURES=$((FAILURES + 1))
fi
unset GITHUB_STEP_SUMMARY

# Non-HTTPS CI_SERVER_URL fails closed before any API call.
export CI_SERVER_URL="http://ce.example.test:34881"
run_test "gitlab/non-https-ci-server-url-rejected" \
  '{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}' \
  "" "true"
if ! grep -qF "CI_SERVER_URL is not an HTTPS origin" "${TMPDIR}/stdout.log"; then
  echo "FAIL: gitlab/non-https-ci-server-url-error — expected error not found"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif grep -qF "/api/v4/" "${CURL_LOG}"; then
  echo "FAIL: gitlab/non-https-ci-server-url-no-api-call — API was called"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: gitlab/non-https-ci-server-url-no-api-call"
fi
export SCRIBE_DRY_RUN="true"

# Link builders, exercised directly from the GitLab scribe lib.
run_scribe_link_test() {
  local test_name="$1" expected="$2"
  shift 2
  local actual
  actual=$(bash -c 'source "$1"; shift; "$@"' _ "${SCRIPT_DIR}/lib/gitlab-scribe-ops.lib.sh" "$@" 2>&1) || true
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL: ${test_name} — expected '${expected}', got '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

export CI_SERVER_URL="https://ce.example.test:34881"
run_scribe_link_test "gitlab/issue-url-base-keeps-port" \
  "https://ce.example.test:34881/mock-group/mock-project/-/issues" \
  forge_issue_url_base "mock-group/mock-project"
run_scribe_link_test "gitlab/run-url-fallback-keeps-port" \
  "https://ce.example.test:34881/mock-group/mock-project" \
  forge_run_url "mock-group/mock-project"

# CI_SERVER_URL host that does not match CI_SERVER_HOST is rejected.
export CI_SERVER_URL="https://evil.example.test:34881"
run_scribe_link_test "gitlab/issue-url-base-host-mismatch-rejected" \
  "ERROR: GitLab host 'evil.example.test' does not match CI_SERVER_HOST" \
  forge_issue_url_base "mock-group/mock-project"

# Standard-port regression: no CI_SERVER_URL falls back to CI_SERVER_HOST.
unset CI_SERVER_URL
export CI_SERVER_HOST="gitlab.com"
run_scribe_link_test "gitlab/issue-url-base-default-port" \
  "https://gitlab.com/mock-group/mock-project/-/issues" \
  forge_issue_url_base "mock-group/mock-project"

# Restore GitHub defaults for any subsequent test additions
export FULLSEND_FORGE="github"
export SCRIBE_REPO="mock-org/mock-repo"
unset GITLAB_TOKEN
unset CI_SERVER_HOST

# ---------------------------------------------------------------------------
# Slack notification: best-effort, bounded timeouts, never fails the job
# ---------------------------------------------------------------------------
SLACK_OK_JSON='{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\n**Relevant to this issue:** flaky matrix tests.\n\n[Meeting notes](https://docs.google.com/document/d/abc123)","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}'
SLACK_WEBHOOK_FAKE="https://hooks.slack.com/test-webhook"

run_slack_test() {
  local test_name="$1"
  local slack_result="$2"
  local expected_stdout="$3"
  local expected_curl="${4:-}"

  rm -f "${TMPDIR}/slack-fail" "${TMPDIR}/slack-timeout"
  case "${slack_result}" in
    fail) touch "${TMPDIR}/slack-fail" ;;
    timeout) touch "${TMPDIR}/slack-timeout" ;;
  esac

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${SLACK_OK_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${CURL_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    export SCRIBE_SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_FAKE}"
    bash "${POST_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  rm -f "${TMPDIR}/slack-fail" "${TMPDIR}/slack-timeout"

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code} (Slack must be non-fatal)"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if grep -qF "bc was invoked" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — post-script invoked bc"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout '${expected_stdout}' not found"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_curl}" ]] && ! grep -qF -- "${expected_curl}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — expected curl pattern '${expected_curl}' not found"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_slack_test "github/slack-reachable-webhook" "ok" \
  "Slack notification sent" \
  "--connect-timeout 10 --max-time 30"

run_slack_test "github/slack-unreachable-webhook" "fail" \
  "WARNING: Slack notification failed (non-fatal)" \
  "--connect-timeout 10 --max-time 30"

run_slack_test "github/slack-stalled-webhook" "timeout" \
  "WARNING: Slack notification failed (non-fatal)" \
  "--max-time 30"

# ---------------------------------------------------------------------------
# ::add-mask:: only on GitHub Actions (#2058): other CI systems print the
# workflow command verbatim, which would put each secret in the job log.
# ---------------------------------------------------------------------------
run_mask_test() {
  local test_name="$1"
  local gha="$2"
  local gh_tok="gh-tok-2058-distinct"
  local gitlab_tok="gitlab-tok-2058-distinct"
  local jira_tok="jira-tok-2058-distinct"
  local webhook="https://hooks.slack.com/services/webhook-2058-distinct"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${SLACK_OK_JSON}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${CURL_LOG}"

  local -a gha_env=(-u GITHUB_ACTIONS)
  if [[ -n "${gha}" ]]; then
    gha_env=("GITHUB_ACTIONS=${gha}")
  fi

  local exit_code=0
  (cd "${run_dir}" && env "${gha_env[@]}" \
    GH_TOKEN="${gh_tok}" GITLAB_TOKEN="${gitlab_tok}" JIRA_TOKEN="${jira_tok}" \
    SCRIBE_SLACK_WEBHOOK_URL="${webhook}" bash "${POST_SCRIPT}") \
    > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local secret
  if [[ "${gha}" == "true" ]]; then
    for secret in "${gh_tok}" "${gitlab_tok}" "${jira_tok}" "${webhook}"; do
      if ! grep -qxF "::add-mask::${secret}" "${TMPDIR}/stdout.log"; then
        echo "FAIL: ${test_name} — missing ::add-mask:: for '${secret}'"
        cat "${TMPDIR}/stdout.log"
        FAILURES=$((FAILURES + 1))
        return
      fi
    done
  elif grep -qF -e "${gh_tok}" -e "${gitlab_tok}" -e "${jira_tok}" -e "${webhook}" \
       -e "::add-mask::" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — secret or ::add-mask:: printed outside GitHub Actions"
    grep -nF -e "${gh_tok}" -e "${gitlab_tok}" -e "${jira_tok}" -e "${webhook}" \
      -e "::add-mask::" "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_mask_test "github/mask-skipped-outside-gha" ""
run_mask_test "github/mask-skipped-gha-false" "false"
run_mask_test "github/mask-printed-on-gha" "true"

# --- Jira tracker test cases (FULLSEND_FORGE=github, FULLSEND_TRACKER=jira) ---

JIRA_NEW_ISSUE='{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"## Problem\nNo dark mode.\n\n## Acceptance criteria\n- [ ] Toggle works","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}'
JIRA_REJECTED_ISSUE='{"topics":[],"new_issues":[{"title":"Add dark mode","summary":"Users want dark mode.","body":"Contact jane@example.com","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":1,"omitted":0}}'
JIRA_COMMENT_TOPIC='{"topics":[{"topic":"CI reliability","summary":"**Meeting update — 2026-04-28**\n\nflaky tests.","existing_issue":42,"confidence":0.9,"public_safe":true,"public_safe_category":null,"omit_reason":null}],"new_issues":[],"stats":{"notes_processed":1,"topics_extracted":1,"existing_matched":1,"new_proposed":0,"omitted":0}}'

export FULLSEND_TRACKER="jira"
export JIRA_BASE_URL="https://mock.atlassian.net"
export JIRA_USER_EMAIL="bot@mock.example"
export JIRA_TOKEN="fake-jira-token"
export FULLSEND_DIR="${TMPDIR}/dot-fullsend"
export SCRIBE_JIRA_PROJECT="PROJ"
export SCRIBE_MODE="all"

# Fails if any Jira create (fullsend issues create) or forge write happened.
# Preflight help probes are not writes and are excluded.
assert_no_writes() {
  local test_name="$1"
  if grep -E '^fullsend issues (create|add-label|set-fields) ' "${FULLSEND_LOG}" 2>/dev/null | grep -qvF -- '--help' \
    || grep -qE '^gh issue (create|comment)' "${GH_LOG}" 2>/dev/null; then
    echo "FAIL: ${test_name} — unexpected write call"
    cat "${FULLSEND_LOG}" "${CURL_LOG}" "${GH_LOG}" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name} (no write calls)"
  fi
}

run_test_stdout "jira/dry-run-validates-project" "${JIRA_NEW_ISSUE}" \
  "[DRY RUN] Would create issue: Add dark mode"
assert_no_writes "jira/dry-run-no-writes"

run_test_stdout "jira/all-mode-skips-comments" "${JIRA_COMMENT_TOPIC}" \
  "comments are not supported; using new_issues_only"
assert_no_writes "jira/comment-topic-no-writes"

export SCRIBE_MODE="comments_only"
run_test_stdout "jira/comments-only-rejected" "${JIRA_COMMENT_TOPIC}" "" true
export SCRIBE_MODE="all"

export SCRIBE_DRY_RUN="false"
run_test_stdout "jira/live-creates-issue" "${JIRA_NEW_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
if grep -qF 'fullsend issues create' "${FULLSEND_LOG}" 2>/dev/null \
  && grep -qF -- '--project PROJ' "${FULLSEND_LOG}" 2>/dev/null; then
  echo "PASS: jira/live-create-scoped-to-project"
else
  echo "FAIL: jira/live-create-scoped-to-project — fullsend issues create not called with --project PROJ"
  cat "${FULLSEND_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi
if grep -F 'fullsend issues create' "${FULLSEND_LOG}" 2>/dev/null | grep -qF -- '--token'; then
  echo "FAIL: jira/live-create-no-token-arg — token exposed in command line arguments"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/live-create-no-token-arg"
fi
if grep -F 'fullsend issues create' "${FULLSEND_LOG}" 2>/dev/null | grep -v -- '--help' \
  | grep -qF -- "--fullsend-dir ${FULLSEND_DIR}" \
  && ! grep -qF -- '--jira-email' "${FULLSEND_LOG}"; then
  echo "PASS: jira/live-create-uses-config-backed-cli"
else
  echo "FAIL: jira/live-create-uses-config-backed-cli — expected --fullsend-dir and no --jira-email"
  cat "${FULLSEND_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi
if grep -qF "token=fake-jira-token email=bot@mock.example" "${FULLSEND_ENV_LOG}" 2>/dev/null \
  && grep -qF -- '--user bot@mock.example:fake-jira-token' "${CURL_LOG}" \
  && ! grep -qF -- '--oauth2-bearer' "${CURL_LOG}"; then
  echo "PASS: jira/live-basic-auth-with-email"
else
  echo "FAIL: jira/live-basic-auth-with-email — expected Basic auth and FULLSEND_JIRA_EMAIL for the CLI"
  cat "${FULLSEND_ENV_LOG}" "${CURL_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

# Service account (#1900): an unset, empty, or blank email selects Bearer
# auth for the REST calls and gives the CLI no FULLSEND_JIRA_EMAIL, even
# when one is inherited.
for email_case in unset empty blank; do
  case "${email_case}" in
    unset) unset JIRA_USER_EMAIL ;;
    empty) export JIRA_USER_EMAIL="" ;;
    blank) export JIRA_USER_EMAIL="  " ;;
  esac
  FULLSEND_JIRA_EMAIL="inherited@mock.example" \
    run_test_stdout "jira/live-bearer-auth-email-${email_case}" "${JIRA_NEW_ISSUE}" \
    "Created: https://mock.atlassian.net/browse/PROJ-100"
  if grep -qF -- '--oauth2-bearer fake-jira-token' "${CURL_LOG}" \
    && ! grep -qF -- '--user' "${CURL_LOG}" \
    && grep -qF "token=fake-jira-token email=unset" "${FULLSEND_ENV_LOG}" \
    && ! grep -qF "token=fake-jira-token email=inherited" "${FULLSEND_ENV_LOG}"; then
    echo "PASS: jira/live-bearer-auth-email-${email_case}-no-basic"
  else
    echo "FAIL: jira/live-bearer-auth-email-${email_case}-no-basic — expected Bearer auth and no CLI email"
    cat "${FULLSEND_ENV_LOG}" "${CURL_LOG}" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
done
export JIRA_USER_EMAIL="bot@mock.example"

# OAuth 2.0 client credentials (#1926): REST calls send a minted Bearer
# token to JIRA_API_URL, `fullsend issues create` gets the client variables
# and no token or email, and the secret reaches no argv and no output.
JIRA_CLIENT_SECRET_VALUE="client-secret-DO-NOT-LEAK"
_saved_jira_token="${JIRA_TOKEN}"
export JIRA_TOKEN=""
export FULLSEND_JIRA_CLIENT_ID="client-id-1"
export FULLSEND_JIRA_CLIENT_SECRET="${JIRA_CLIENT_SECRET_VALUE}"
export JIRA_API_URL="https://mock-gateway.atlassian.net"
: > "${FULLSEND_ENV_LOG}"
run_test_stdout "jira/live-client-credentials" "${JIRA_NEW_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
if grep -qF -- "--oauth2-bearer minted-access-token" "${CURL_LOG}" \
  && grep -F -- "--oauth2-bearer minted-access-token" "${CURL_LOG}" | grep -qF "${JIRA_API_URL}/rest/api/3/" \
  && ! grep -qF -- '--user' "${CURL_LOG}" \
  && grep -qF "token=unset email=unset client-id=client-id-1 client-secret=set" "${FULLSEND_ENV_LOG}" \
  && ! grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${CURL_LOG}" "${FULLSEND_LOG}" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/live-client-credentials-minted-token-and-cli-env"
else
  echo "FAIL: jira/live-client-credentials-minted-token-and-cli-env — expected minted Bearer to JIRA_API_URL, client vars for the CLI, and no secret in argv or output"
  cat "${FULLSEND_ENV_LOG}" "${CURL_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi
unset JIRA_API_URL
run_test_stdout "jira/live-client-credentials-without-api-url-fails" "${JIRA_NEW_ISSUE}" "" true
unset FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET
export JIRA_TOKEN="${_saved_jira_token}"

# The config-backed CLI needs FULLSEND_DIR for tracker.jira.
unset FULLSEND_DIR
run_test_stdout "jira/live-missing-fullsend-dir-fails" "${JIRA_NEW_ISSUE}" "" true
export FULLSEND_DIR="${TMPDIR}/dot-fullsend"
if grep -q '^gh issue create' "${GH_LOG}" 2>/dev/null; then
  echo "FAIL: jira/live-no-github-issue — GitHub issue created on Jira path"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/live-no-github-issue"
fi

run_test_stdout "jira/live-content-gate-rejected" "${JIRA_REJECTED_ISSUE}" "GATE REJECTED"
assert_no_writes "jira/content-gate-no-writes"

export JIRA_MOCK_DUP="1"
run_test_stdout "jira/live-rerun-duplicate-on-page-2-skipped" "${JIRA_NEW_ISSUE}" \
  "SKIP: duplicate issue (already exists: https://mock.atlassian.net/browse/PROJ-7)"
assert_no_writes "jira/duplicate-no-writes"
unset JIRA_MOCK_DUP

# Non-Latin title: the duplicate lookup must still run and find the match.
JIRA_CJK_ISSUE="${JIRA_NEW_ISSUE//Add dark mode/添加深色模式}"
export JIRA_MOCK_DUP_CJK="1"
run_test_stdout "jira/live-rerun-non-latin-title-skipped" "${JIRA_CJK_ISSUE}" \
  "SKIP: duplicate issue (already exists: https://mock.atlassian.net/browse/PROJ-8)"
assert_no_writes "jira/non-latin-duplicate-no-writes"
unset JIRA_MOCK_DUP_CJK

# Title with no letters or digits: lookup cannot run, so refuse to create.
JIRA_PUNCT_ISSUE="${JIRA_NEW_ISSUE//Add dark mode/!!!}"
run_test_stdout "jira/live-no-searchable-terms-refused" "${JIRA_PUNCT_ISSUE}" "" true
assert_no_writes "jira/no-searchable-terms-no-writes"

# Page cap hit with no exact match: refuse to create.
export JIRA_MOCK_ENDLESS="1"
export SCRIBE_JIRA_MAX_PAGES=2
run_test_stdout "jira/live-page-cap-refused" "${JIRA_NEW_ISSUE}" "" true
assert_no_writes "jira/page-cap-no-writes"
unset JIRA_MOCK_ENDLESS SCRIBE_JIRA_MAX_PAGES

# Create metadata spread over two pages: page two must be read.
export JIRA_MOCK_PAGED_META="1"
run_test_stdout "jira/createmeta-page-two-required-field" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "requires fields scribe does not set: customfield_10060" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/createmeta-page-two-field-detected"
else
  echo "FAIL: jira/createmeta-page-two-field-detected"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
assert_no_writes "jira/createmeta-page-two-no-writes"
unset JIRA_MOCK_PAGED_META

export JIRA_MOCK_REQUIRED_FIELD="1"
run_test_stdout "jira/required-field-fails-before-create" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "requires fields scribe does not set: customfield_10050" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/required-field-error-message"
else
  echo "FAIL: jira/required-field-error-message"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
assert_no_writes "jira/required-field-no-writes"
unset JIRA_MOCK_REQUIRED_FIELD

export JIRA_MOCK_REQUIRED_LABELS="1"
run_test_stdout "jira/required-labels-fails-before-create" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "requires fields scribe does not set: labels" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/required-labels-error-message"
else
  echo "FAIL: jira/required-labels-error-message"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
assert_no_writes "jira/required-labels-no-writes"
unset JIRA_MOCK_REQUIRED_LABELS

# A search response that is not JSON, or has no issues array, must not be
# read as "no duplicate": refuse to create.
for bad_search in html no-issues islast-false-no-token; do
  export JIRA_MOCK_BAD_SEARCH="${bad_search}"
  run_test_stdout "jira/live-malformed-search-${bad_search}-refused" "${JIRA_NEW_ISSUE}" \
    "Jira duplicate check failed" true
  if grep -qF "Jira duplicate check failed — refusing to create issue" "${TMPDIR}/stdout.log"; then
    echo "PASS: jira/malformed-search-${bad_search}-error-message"
  else
    echo "FAIL: jira/malformed-search-${bad_search}-error-message"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  fi
  if [[ "${bad_search}" == "islast-false-no-token" ]]; then
    if grep -qF "ERROR: Jira JQL search returned isLast=false with no nextPageToken" "${TMPDIR}/stdout.log"; then
      echo "PASS: jira/malformed-search-islast-false-specific-error-message"
    else
      echo "FAIL: jira/malformed-search-islast-false-specific-error-message"
      cat "${TMPDIR}/stdout.log"
      FAILURES=$((FAILURES + 1))
    fi
  fi
  assert_no_writes "jira/malformed-search-${bad_search}-no-writes"
done
unset JIRA_MOCK_BAD_SEARCH

# Create screen without Description: fail validation before any create.
export JIRA_MOCK_NO_DESCRIPTION="1"
run_test_stdout "jira/no-description-field-fails-before-create" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "has no Description field" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/no-description-field-error-message"
else
  echo "FAIL: jira/no-description-field-error-message"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
assert_no_writes "jira/no-description-field-no-writes"
unset JIRA_MOCK_NO_DESCRIPTION

# Create screen without Labels: the label PUT must not be sent.
export JIRA_MOCK_NO_LABELS="1"
run_test_stdout "jira/live-no-labels-field-creates-without-labels" "${JIRA_NEW_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
if grep -qF 'issue/PROJ-' "${CURL_LOG}" 2>/dev/null; then
  echo "FAIL: jira/no-labels-field-payload-omits-labels — label PUT sent"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/no-labels-field-payload-omits-labels"
fi
unset JIRA_MOCK_NO_LABELS

# Labels pass the same content gates as title and body.
JIRA_SENSITIVE_LABEL_ISSUE="${JIRA_NEW_ISSUE//\"meeting-notes\"/\"jane@example.com\"}"
run_test_stdout "jira/live-sensitive-label-rejected" "${JIRA_SENSITIVE_LABEL_ISSUE}" "GATE REJECTED"
assert_no_writes "jira/sensitive-label-no-writes"
if grep -qF "jane@example.com" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira/sensitive-label-not-in-stdout — sensitive label leaked to stdout"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/sensitive-label-not-in-stdout"
fi
JIRA_UNICODE_LABEL_ISSUE="${JIRA_NEW_ISSUE//\"meeting-notes\"/\"notes\\u200bx\"}"
run_test_stdout "jira/live-suspicious-unicode-label-rejected" "${JIRA_UNICODE_LABEL_ISSUE}" "GATE REJECTED"
assert_no_writes "jira/suspicious-unicode-label-no-writes"

# Large multiline label list: verify that pipefail does not cause early-exit SIGPIPE to drop detection
LARGE_LABELS_JSON=$(jq -cn '["confidential@example.com"] + [range(500) | "label\(.)"]')
JIRA_LARGE_SENSITIVE_LABELS_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c --argjson l "${LARGE_LABELS_JSON}" '.new_issues[0].labels = $l')
run_test_stdout "jira/live-large-sensitive-label-rejected" "${JIRA_LARGE_SENSITIVE_LABELS_ISSUE}" "GATE REJECTED"
assert_no_writes "jira/large-sensitive-label-no-writes"
if grep -qF "confidential@example.com" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira/large-sensitive-label-not-in-stdout — sensitive label leaked to stdout"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/large-sensitive-label-not-in-stdout"
fi
export SCRIBE_DRY_RUN="true"

# Label PUT payload shape: verify that the PUT sends the correct
# {update:{labels:[{add:"meeting-notes"}]}} structure.
export SCRIBE_DRY_RUN="false"
: > "${CURL_LOG}"
run_test_stdout "jira/live-label-put-payload-shape" "${JIRA_NEW_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
if grep -qF 'LABEL_PUT_DATA=' "${CURL_LOG}" 2>/dev/null; then
  # The DATA variable captured by the mock may contain multiline jq output.
  # Extract everything after LABEL_PUT_DATA= on that line.
  LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
  if echo "${LABEL_DATA}" | jq -e '.update.labels | length > 0' >/dev/null 2>&1 \
    && echo "${LABEL_DATA}" | jq -e '.update.labels[0].add == "fs:scribe:meeting-notes"' >/dev/null 2>&1; then
    echo "PASS: jira/label-put-payload-has-update-labels-add"
  else
    echo "FAIL: jira/label-put-payload-has-update-labels-add — unexpected payload: ${LABEL_DATA}"
    FAILURES=$((FAILURES + 1))
  fi
else
  echo "FAIL: jira/label-put-payload-shape — no label PUT recorded"
  cat "${CURL_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

# Allowlist filtering: agent-proposed labels not in allowlist are excluded
JIRA_UNALLOWLISTED_LABELS_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c '.new_issues[0].labels = ["meeting-notes", "release-blocker", "do-not-triage"]')
run_test_stdout "jira/live-unallowlisted-labels-filtered" "${JIRA_UNALLOWLISTED_LABELS_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
if echo "${LABEL_DATA}" | jq -e '.update.labels == [{"add":"fs:scribe:meeting-notes"}]' >/dev/null 2>&1; then
  echo "PASS: jira/unallowlisted-labels-excluded-from-put"
else
  echo "FAIL: jira/unallowlisted-labels-excluded-from-put — unexpected payload: ${LABEL_DATA}"
  FAILURES=$((FAILURES + 1))
fi

# Custom allowlist: operator-specified allowlist permits multiple configured labels
export SCRIBE_JIRA_LABELS="fs:scribe:meeting-notes,team-a"
JIRA_CUSTOM_ALLOWLIST_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c '.new_issues[0].labels = ["meeting-notes", "team-a", "unapproved"]')
run_test_stdout "jira/live-custom-allowlist-applied" "${JIRA_CUSTOM_ALLOWLIST_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
if echo "${LABEL_DATA}" | jq -e '.update.labels == [{"add":"fs:scribe:meeting-notes"},{"add":"team-a"}]' >/dev/null 2>&1; then
  echo "PASS: jira/custom-allowlist-permitted-labels"
else
  echo "FAIL: jira/custom-allowlist-permitted-labels — unexpected payload: ${LABEL_DATA}"
  FAILURES=$((FAILURES + 1))
fi
unset SCRIBE_JIRA_LABELS

# A legacy-only allowlist is aliased to the canonical spelling, so the
# canonical provenance label is still applied
export SCRIBE_JIRA_LABELS="meeting-notes"
run_test_stdout "jira/legacy-only-allowlist-applies-canonical-provenance" "${JIRA_NEW_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
if echo "${LABEL_DATA}" | jq -e '.update.labels == [{"add":"fs:scribe:meeting-notes"}]' >/dev/null 2>&1; then
  echo "PASS: jira/legacy-only-allowlist-aliases-canonical-provenance"
else
  echo "FAIL: jira/legacy-only-allowlist-aliases-canonical-provenance — unexpected payload: ${LABEL_DATA}"
  FAILURES=$((FAILURES + 1))
fi
unset SCRIBE_JIRA_LABELS

# Label with comma is rejected by format regex and not split into multiple labels

JIRA_COMMA_LABEL_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c '.new_issues[0].labels = ["label,with,comma", "meeting-notes"]')
run_test_stdout "jira/live-label-with-comma-rejected-not-split" "${JIRA_COMMA_LABEL_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
if echo "${LABEL_DATA}" | jq -e '.update.labels == [{"add":"fs:scribe:meeting-notes"}]' >/dev/null 2>&1; then
  echo "PASS: jira/label-with-comma-rejected-and-not-split"
else
  echo "FAIL: jira/label-with-comma-rejected-and-not-split — unexpected payload: ${LABEL_DATA}"
  FAILURES=$((FAILURES + 1))
fi

# Label exceeding 64 chars is filtered out by format regex even when allowlisted;
# 64-char boundary label is preserved.
LONG_LABEL="this-label-is-sixty-five-characters-long-which-exceeds-the-max-65"
BOUNDARY_64_LABEL="label-with-exact-length-of-sixty-four-characters-boundary-case64"
export SCRIBE_JIRA_LABELS="fs:scribe:meeting-notes,${LONG_LABEL},${BOUNDARY_64_LABEL}"
JIRA_LONG_LABEL_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c --arg long "${LONG_LABEL}" --arg b64 "${BOUNDARY_64_LABEL}" \
  '.new_issues[0].labels = [$long, $b64, "meeting-notes"]')
run_test_stdout "jira/live-label-over-64-chars-filtered" "${JIRA_LONG_LABEL_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
if echo "${LABEL_DATA}" | jq -e --arg b64 "${BOUNDARY_64_LABEL}" \
    '.update.labels == [{"add":"fs:scribe:meeting-notes"},{"add":$b64}]' >/dev/null 2>&1; then
  echo "PASS: jira/label-over-64-chars-filtered"
else
  echo "FAIL: jira/label-over-64-chars-filtered — unexpected payload: ${LABEL_DATA}"
  FAILURES=$((FAILURES + 1))
fi
unset SCRIBE_JIRA_LABELS

# Label count capped at 10
export SCRIBE_JIRA_LABELS="l1,l2,l3,l4,l5,l6,l7,l8,l9,l10,l11,l12"
TWELVE_LABELS_JSON=$(jq -cn '[range(1; 13) | "l\(.)"]')
JIRA_MANY_LABELS_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c --argjson l "${TWELVE_LABELS_JSON}" '.new_issues[0].labels = $l')
run_test_stdout "jira/live-label-count-capped-at-10" "${JIRA_MANY_LABELS_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
LABEL_DATA=$(sed -n 's/^LABEL_PUT_DATA=//p' "${CURL_LOG}" | head -1)
LABEL_COUNT=$(echo "${LABEL_DATA}" | jq -r '.update.labels | length' 2>/dev/null || echo 0)
if [[ "${LABEL_COUNT}" -eq 10 ]]; then
  echo "PASS: jira/label-count-capped-at-10"
else
  echo "FAIL: jira/label-count-capped-at-10 — expected 10 labels, got ${LABEL_COUNT} (payload: ${LABEL_DATA})"
  FAILURES=$((FAILURES + 1))
fi
unset SCRIBE_JIRA_LABELS

# When all proposed labels are unallowlisted, issue is created without label PUT
JIRA_NO_ALLOWED_LABELS_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c '.new_issues[0].labels = ["unapproved-label"]')
run_test_stdout "jira/live-all-unallowlisted-omits-put" "${JIRA_NO_ALLOWED_LABELS_ISSUE}" \
  "Created: https://mock.atlassian.net/browse/PROJ-100"
if grep -qF 'LABEL_PUT_DATA=' "${CURL_LOG}" 2>/dev/null; then
  echo "FAIL: jira/all-unallowlisted-omits-put — unexpected label PUT sent"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/all-unallowlisted-omits-put"
fi

# Dry run reflects filtered labels in output
export SCRIBE_DRY_RUN="true"
JIRA_DRY_RUN_FILTER_ISSUE=$(echo "${JIRA_NEW_ISSUE}" | jq -c '.new_issues[0].labels = ["meeting-notes", "unapproved-label"]')
run_test_stdout "jira/dry-run-filters-labels-in-output" "${JIRA_DRY_RUN_FILTER_ISSUE}" \
  "[DRY RUN] Labels: fs:scribe:meeting-notes"
if grep -qF "unapproved-label" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira/dry-run-filters-labels-in-output — unapproved label leaked into stdout"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira/dry-run-excludes-unapproved-label-from-stdout"
fi
export SCRIBE_DRY_RUN="false"

# Label PUT failure: verify the issue is still created but the failure
# is surfaced in the console summary.
export JIRA_MOCK_LABEL_FAIL="1"
run_test_stdout "jira/live-label-put-failure-surfaced" "${JIRA_NEW_ISSUE}" \
  "Label failures: 1 issue(s) with incomplete label updates"
if grep -qF "Created: https://mock.atlassian.net/browse/PROJ-100" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/label-put-failure-issue-still-created"
else
  echo "FAIL: jira/label-put-failure-issue-still-created — issue not created"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
unset JIRA_MOCK_LABEL_FAIL

assert_fields_test() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: jira/${name}"
  else
    echo "FAIL: jira/${name}"
    FAILURES=$((FAILURES + 1))
  fi
}

JIRA_FIELDS_ISSUE=$(jq -c '.new_issues[0] += {
  body: "## Problem\nAdd a dark mode.\n\n## Related\nSource: meeting notes",
  acceptance_criteria: "- [ ] Dark & light modes work\n- [x] Selection persists",
  activity_type: "Future Sustainability"
}' <<< "${JIRA_NEW_ISSUE}")
run_test_stdout "jira/custom-fields-disabled" "${JIRA_FIELDS_ISSUE}" "Created:"
assert_fields_test "disabled-puts-no-custom-fields" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 0
assert_fields_test "disabled-keeps-criteria-in-body" grep -qF -- '- [ ] Dark & light modes work' "${ISSUE_BODY}"
assert_fields_test "disabled-skips-capability-probe" test "$(grep -cF 'fullsend issues set-fields --help' "${FULLSEND_LOG}")" -eq 0

JIRA_API_URL=https://mock-gateway.atlassian.net JIRA_MOCK_REST_SITE=https://other.atlassian.net \
  run_test_stdout "jira/label-only-gateway" "${JIRA_FIELDS_ISSUE}" 'Created: https://mock.atlassian.net/browse/PROJ-100'
assert_fields_test "label-only-gateway-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"
assert_fields_test "label-only-gateway-skips-verification" test "$(grep -cF '/serverInfo' "${CURL_LOG}")" -eq 0

JIRA_API_URL=https://mock-gateway.atlassian.net JIRA_MOCK_NO_CREATE_URL=1 \
  run_test_stdout "jira/label-only-gateway-no-create-url" "${JIRA_FIELDS_ISSUE}" 'Created: https://mock.atlassian.net/browse/PROJ-100'
assert_fields_test "no-create-url-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"

export SCRIBE_JIRA_ACCEPTANCE_FIELD=customfield_10718 SCRIBE_JIRA_ACTIVITY_TYPE_FIELD=customfield_10464
CUSTOM_META='[{"key":"customfield_10464","schema":{"type":"option","custom":"com.atlassian.jira.plugin.system.customfieldtypes:select"},"allowedValues":[{"id":"951","value":"Future Sustainability"}]},{"key":"customfield_10718","schema":{"type":"string","custom":"com.atlassian.jira.plugin.system.customfieldtypes:textarea"}}]'
SCRIBE_DRY_RUN=true JIRA_MOCK_CUSTOM_META="${CUSTOM_META}" run_test_stdout "jira/custom-fields-dry-run" "${JIRA_FIELDS_ISSUE}" \
  "Would set Activity Type (customfield_10464, option 951)"
assert_fields_test "dry-run-routes-criteria" grep -qF 'Would set Acceptance Criteria (customfield_10718)' "${TMPDIR}/stdout.log"
assert_fields_test "valid-page-two-fields-no-config-warning" test "$(grep -cF 'WARNING: Jira Acceptance Criteria field' "${TMPDIR}/stdout.log")" -eq 0
assert_no_writes "jira/custom-fields-dry-run-no-writes"

while IFS='|' read -r name transform diagnostic; do
  JIRA_MOCK_CUSTOM_META=$(jq -c "${transform}" <<< "${CUSTOM_META}") \
    run_test_stdout "jira/custom-meta-${name}" "${JIRA_FIELDS_ISSUE}" "" true
  assert_fields_test "custom-meta-${name}-diagnostic" grep -qF "ERROR: Jira ${diagnostic}" "${TMPDIR}/stdout.log"
  assert_fields_test "custom-meta-${name}-no-proposal-warning" test "$(grep -cF 'empty or unmatched Activity Type' "${TMPDIR}/stdout.log")" -eq 0
  assert_fields_test "custom-meta-${name}-no-put" test "$(grep -cE '^(LABEL|CUSTOM)_PUT_DATA=' "${CURL_LOG}")" -eq 0
  assert_no_writes "jira/custom-meta-${name}-no-create"
done <<'META_CASES'
missing-activity|del(.[0])|Activity Type field customfield_10464 is not on the create screen
multi-select|.[0].schema.type = "array"|Activity Type field customfield_10464 must be single-select
cascading-select|.[0].schema.custom = "com.atlassian.jira.plugin.system.customfieldtypes:cascadingselect"|Activity Type field customfield_10464 must be single-select
missing-options|del(.[0].allowedValues)|Activity Type field customfield_10464 has no enabled options
empty-options|.[0].allowedValues = []|Activity Type field customfield_10464 has no enabled options
disabled-options|.[0].allowedValues[0].disabled = true|Activity Type field customfield_10464 has no enabled options
bad-option-id|.[0].allowedValues[0].id = "invalid"|Activity Type field customfield_10464 has no enabled options
newline-option-id|.[0].allowedValues[0].id = "951\n"|Activity Type field customfield_10464 has no enabled options
single-line-criteria|.[1].schema.custom = "com.atlassian.jira.plugin.system.customfieldtypes:textfield"|Acceptance Criteria field customfield_10718 must be a textarea
META_CASES

TWO_FIELDS_ISSUES=$(jq -c '.new_issues += [(.new_issues[0] + {title:"Enable light mode"})]' <<< "${JIRA_FIELDS_ISSUE}")
for capability in none typed; do
  if [[ "${capability}" == none ]]; then
    warning='Skipping Jira custom-field updates; upgrade Fullsend'
    activity_count=0
  else
    warning='Skipping Jira Acceptance Criteria; upgrade Fullsend'
    activity_count=2
  fi
  for dry_run in true false; do
    test_case="cli-${capability}-dry-run-${dry_run}"
    FULLSEND_MOCK_FIELD_SUPPORT="${capability}" SCRIBE_DRY_RUN="${dry_run}" \
      run_test_stdout "jira/${test_case}" "${TWO_FIELDS_ISSUES}" "${warning}"
    assert_fields_test "${test_case}-warns-once" test "$(grep -cF "${warning}" "${TMPDIR}/stdout.log")" -eq 1
    assert_fields_test "${test_case}-probes-once" test "$(grep -cF 'fullsend issues set-fields --help' "${FULLSEND_LOG}")" -eq 1
    if [[ "${dry_run}" == true ]]; then
      assert_no_writes "jira/${test_case}"
      assert_fields_test "${test_case}-no-criteria-plan" test "$(grep -cF 'Would set Acceptance Criteria' "${TMPDIR}/stdout.log")" -eq 0
      assert_fields_test "${test_case}-activity-plan" test "$(grep -cF 'Would set Activity Type' "${TMPDIR}/stdout.log")" -eq "${activity_count}"
    else
      assert_fields_test "${test_case}-creates-both" test "$(grep -cF 'fullsend issues create --tracker' "${FULLSEND_LOG}")" -eq 2
      assert_fields_test "${test_case}-keeps-criteria" grep -qF -- '- [ ] Dark & light modes work' "${ISSUE_BODY}"
      assert_fields_test "${test_case}-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"
      assert_fields_test "${test_case}-no-criteria-write" test "$(grep -cE '^CUSTOM_PUT_DATA=.*customfield_10718' "${CURL_LOG}")" -eq 0
      assert_fields_test "${test_case}-activity-writes" test "$(grep -cE '^CUSTOM_PUT_DATA=.*customfield_10464' "${CURL_LOG}")" -eq "${activity_count}"
    fi
  done
done

JIRA_MOCK_CUSTOM_META=$(jq -c 'del(.[1])' <<< "${CUSTOM_META}") \
  run_test_stdout "jira/edit-only-criteria" "${TWO_FIELDS_ISSUES}" 'Created:'
assert_fields_test "edit-only-criteria-warns-once" test "$(grep -cF 'WARNING: Jira Acceptance Criteria field customfield_10718 is not on the create screen' "${TMPDIR}/stdout.log")" -eq 1
assert_fields_test "edit-only-criteria-still-writes" test "$(grep -c '^CUSTOM_PUT_DATA=.*"customfield_10718"' "${CURL_LOG}")" -eq 2

SCRIBE_JIRA_LABELS='meeting-notes,team-a,split,left' run_test_stdout "jira/custom-fields-enabled" \
  "$(jq -c '.new_issues[0].labels = ["meeting-notes", "team-a", "split,left"]' <<< "${JIRA_FIELDS_ISSUE}")" "Created:"
assert_fields_test "enabled-keeps-allowed-labels-without-splitting" grep -qFx 'LABEL_PUT_DATA={"update":{"labels":[{"add":"fs:scribe:meeting-notes"},{"add":"team-a"}]}}' "${CURL_LOG}"
assert_fields_test "enabled-create-keeps-one-checklist" test "$(grep -cFx -- '- [ ] Dark & light modes work' "${ISSUE_BODY}")" -eq 1
assert_fields_test "enabled-body-keeps-related" grep -qF '## Related' "${ISSUE_BODY}"
assert_fields_test "activity-payload-uses-configured-id" grep -qFx 'CUSTOM_PUT_DATA={"fields":{"customfield_10464":{"id":"951"}}}' "${CURL_LOG}"
assert_fields_test "acceptance-edit-sets-only-textarea-adf" jq -e '
  .fields.customfield_10718.content[0] as $list |
  $list.type == "bulletList" and
  [$list.content[].content[0].content[0].text] == ["☐ Dark & light modes work", "☑ Selection persists"] and
  (.fields | keys) == ["customfield_10718"]
' < <(sed -n 's/^CUSTOM_PUT_DATA=\(.*"customfield_10718".*\)$/\1/p' "${CURL_LOG}")
assert_fields_test "no-description-readback" test "$(grep -cF '?fields=description' "${CURL_LOG}")" -eq 0

LEGACY_FIELDS_ISSUE=$(jq -c '.new_issues[0] |= (del(.acceptance_criteria, .activity_type) | .body |= sub("## Related"; "  ## Acceptance Criteria\n### Nested heading\n- [ ] Legacy checklist\n\n  ## Related"))' <<< "${JIRA_FIELDS_ISSUE}")
run_test_stdout "jira/legacy-acceptance-section" "${LEGACY_FIELDS_ISSUE}" "Created:"
assert_fields_test "legacy-criteria-copied" grep -qE '^CUSTOM_PUT_DATA=.*Legacy checklist' "${CURL_LOG}"
assert_fields_test "nested-heading-kept-in-criteria" grep -qE '^CUSTOM_PUT_DATA=.*Nested heading' "${CURL_LOG}"
assert_fields_test "legacy-related-not-moved" test "$(grep -cE '^CUSTOM_PUT_DATA=.*Source: meeting notes' "${CURL_LOG}")" -eq 0
assert_fields_test "legacy-create-has-one-checklist" test "$(grep -c 'Legacy checklist' "${ISSUE_BODY}")" -eq 1
assert_fields_test "legacy-related-section-retained" grep -qF '## Related' "${ISSUE_BODY}"
assert_fields_test "omitted-activity-no-warning" test "$(grep -c 'WARNING: Jira custom field skipped' "${TMPDIR}/stdout.log")" -eq 0

UNCATEGORIZED_ACTIVITY=$(jq -c '.new_issues[0].activity_type = "Uncategorized"' <<< "${JIRA_FIELDS_ISSUE}")
run_test_stdout "jira/enabled-uncategorized-option" "${UNCATEGORIZED_ACTIVITY}" 'Created:'
assert_fields_test "enabled-uncategorized-option-resolves" grep -qFx \
  'CUSTOM_PUT_DATA={"fields":{"customfield_10464":{"id":"952"}}}' "${CURL_LOG}"

for label in 'Invented label' '' 'Incidents & Support' $'Future Sustainability\n'; do
  BAD_ACTIVITY=$(jq -c --arg activity "${label}" '.new_issues[0].activity_type = $activity' <<< "${JIRA_FIELDS_ISSUE}")
  run_test_stdout "jira/invalid-activity-${label:-blank}" "${BAD_ACTIVITY}" 'empty or unmatched Activity Type'
  assert_fields_test "invalid-activity-no-write-${label:-blank}" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 1
done

# The mock metadata contains the exact value: a match must still reject NUL.
NUL_ACTIVITY=$(jq -c '.new_issues[0].activity_type = "Future\u0000 Sustainability"' <<< "${JIRA_FIELDS_ISSUE}")
run_test_stdout "jira/embedded-nul-activity" "${NUL_ACTIVITY}" 'empty or unmatched Activity Type'
assert_fields_test "nul-activity-keeps-acceptance-only" test "$(grep -c '^CUSTOM_PUT_DATA=.*"customfield_10718"' "${CURL_LOG}")" -eq 1
assert_fields_test "nul-activity-not-written" test "$(grep -c '^CUSTOM_PUT_DATA=.*"customfield_10464"' "${CURL_LOG}")" -eq 0

MIXED_AC=$(jq -c '.new_issues[0].acceptance_criteria = "- [ ] Updated checklist"' <<< "${LEGACY_FIELDS_ISSUE}")
SCRIBE_JIRA_ACCEPTANCE_FIELD='' run_test_stdout "jira/mixed-format-criteria-disabled" "${MIXED_AC}" "Created:"
assert_fields_test "mixed-format-keeps-updated-criteria" grep -qF -- '- [ ] Updated checklist' "${ISSUE_BODY}"
assert_fields_test "mixed-format-omits-stale-criteria" test "$(grep -cF 'Legacy checklist' "${ISSUE_BODY}")" -eq 0

MANY_AC_LINES=$(jq -c '.new_issues[0].acceptance_criteria = ("x\n" * 7000)' <<< "${JIRA_FIELDS_ISSUE}")
run_test_stdout "jira/large-adf-streams-to-jira" "${MANY_AC_LINES}" "Created:"
assert_fields_test "large-adf-put-attempted" grep -qF 'CUSTOM_PUT_DATA={"fields":{"customfield_10718"' "${CURL_LOG}"

for bad_ac in 'example@example.com' $'invisible\u200b' "$(printf '%15001s' x)"; do
  BAD_AC=$(jq -c --arg ac "${bad_ac}" '.new_issues[0].acceptance_criteria = $ac' <<< "${JIRA_FIELDS_ISSUE}")
  run_test_stdout "jira/unsafe-criteria-gate" "${BAD_AC}" 'GATE REJECTED'
  assert_no_writes "jira/unsafe-criteria-no-writes"
done

OVERSIZED_ISSUE=$(jq -c '.new_issues[0] += {body:("b" * 10000),acceptance_criteria:("a" * 5001)}' <<< "${JIRA_FIELDS_ISSUE}")
for ac_field in customfield_10718 ''; do
  SCRIBE_JIRA_ACCEPTANCE_FIELD="${ac_field}" run_test_stdout "jira/combined-length-${ac_field:-disabled}" "${OVERSIZED_ISSUE}" 'body and acceptance criteria length exceeds max 15000'
  assert_no_writes "jira/combined-length-${ac_field:-disabled}-no-writes"
done

JIRA_MOCK_CREATE_SITE=https://other.atlassian.net run_test_stdout "jira/mismatched-create-site" "${JIRA_FIELDS_ISSUE}" 'Created: https://other.atlassian.net/browse/PROJ-100'
assert_fields_test "mismatched-create-site-warns" grep -qF 'Jira site could not be verified' "${TMPDIR}/stdout.log"
assert_fields_test "same-key-on-other-site-no-custom-put" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 0
assert_fields_test "mismatched-create-site-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"
assert_fields_test "mismatched-site-keeps-fallback" grep -qF -- '- [ ] Dark & light modes work' "${ISSUE_BODY}"
JIRA_API_URL=https://mock-gateway.atlassian.net JIRA_MOCK_REST_SITE=https://other.atlassian.net \
  run_test_stdout "jira/mismatched-gateway" "${JIRA_FIELDS_ISSUE}" 'Jira site could not be verified'
assert_fields_test "mismatched-gateway-no-custom-put" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 0
assert_fields_test "mismatched-gateway-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"

JIRA_API_URL=https://mock-gateway.atlassian.net JIRA_MOCK_NO_CREATE_URL=1 \
  run_test_stdout "jira/custom-fields-gateway-no-create-url" "${JIRA_FIELDS_ISSUE}" 'Jira site could not be verified'
assert_fields_test "no-create-url-is-not-proof-of-site" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 0
assert_fields_test "unverified-no-create-url-keeps-labels" grep -qE '^LABEL_PUT_DATA=.*meeting-notes' "${CURL_LOG}"

JIRA_API_URL=https://mock-gateway.atlassian.net \
  run_test_stdout "jira/custom-fields-verified-gateway" "${JIRA_FIELDS_ISSUE}" 'Created: https://mock.atlassian.net/browse/PROJ-100'
assert_fields_test "verified-gateway-writes-both-fields" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 2

for failed_field in customfield_10718 customfield_10464; do
  SUMMARY_FILE="${TMPDIR}/summary-${failed_field}.md"
  GITHUB_STEP_SUMMARY="${SUMMARY_FILE}" SCRIBE_SLACK_WEBHOOK_URL="https://hooks.slack.com/mock" \
    JIRA_MOCK_CUSTOM_FAIL="${failed_field}" run_test_stdout "jira/nonfatal-${failed_field}" "${JIRA_FIELDS_ISSUE}" "Created:"
  assert_fields_test "summary-reports-${failed_field}" grep -qF "PROJ-100: ${failed_field} (field update failed)" "${SUMMARY_FILE}"
  assert_fields_test "slack-reports-${failed_field}" grep -qE "^SLACK_PAYLOAD=.*PROJ-100: ${failed_field} \(field update failed\)" "${CURL_LOG}"
  assert_fields_test "one-create-after-${failed_field}-rejection" test "$(grep -c 'fullsend issues create --tracker' "${FULLSEND_LOG}")" -eq 1
  assert_fields_test "both-writes-attempted-after-${failed_field}-rejection" test "$(grep -c '^CUSTOM_PUT_DATA=' "${CURL_LOG}")" -eq 2
  assert_fields_test "no-response-leak-${failed_field}" test "$(grep -cF 'response content must not leak' "${TMPDIR}/stdout.log")" -eq 0
  assert_fields_test "create-checklist-survives-${failed_field}-rejection" grep -qF -- '- [ ] Dark & light modes work' "${ISSUE_BODY}"
done
unset SCRIBE_JIRA_ACCEPTANCE_FIELD SCRIBE_JIRA_ACTIVITY_TYPE_FIELD

# Missing fullsend CLI: verify preflight check catches it.
# Replace the mock fullsend with one that rejects `issues create --help`.
cat > "${MOCK_BIN}/fullsend" <<'NOCLIMOCK'
#!/usr/bin/env bash
# Simulate an old fullsend that does not have `issues create`
echo "fullsend: unknown command \"issues\"" >&2
exit 1
NOCLIMOCK
chmod +x "${MOCK_BIN}/fullsend"
run_test_stdout "jira/missing-cli-subcommand-fails-preflight" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "fullsend issues create" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/missing-cli-error-message"
else
  echo "FAIL: jira/missing-cli-error-message — expected error about missing CLI"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
assert_no_writes "jira/missing-cli-no-jira-writes"
# Restore the working mock.
cat > "${MOCK_BIN}/fullsend" <<MOCKEOF
#!/usr/bin/env bash
echo "fullsend \$*" >> "${FULLSEND_LOG}"
if [[ "\$1" == "issues" ]] && [[ "\$2" == "create" ]]; then
  if [[ "\$3" == "--help" ]]; then
    echo "Usage: fullsend issues create [flags]"
    exit 0
  fi
  if [[ -n "\${FULLSEND_MOCK_FAIL_TITLE:-}" ]] && [[ "\$*" == *"--title \${FULLSEND_MOCK_FAIL_TITLE}"* ]]; then
    echo "ERROR: mocked creation failure for \${FULLSEND_MOCK_FAIL_TITLE}" >&2
    exit 1
  fi
  cat > /dev/null
  echo '{"number":100,"key":"PROJ-100","title":"mock title","url":"https://mock.atlassian.net/browse/PROJ-100"}'
  exit 0
fi
exit 1
MOCKEOF
chmod +x "${MOCK_BIN}/fullsend"

# Single failed create: verify that a run with only one failing proposal exits nonzero
export SCRIBE_DRY_RUN="false"
export FULLSEND_MOCK_FAIL_TITLE="Add dark mode"
run_test_stdout "jira/single-failed-create-exits-nonzero" "${JIRA_NEW_ISSUE}" "" true
if grep -qF "New issues created: 0" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/single-failed-create-zero-created"
else
  echo "FAIL: jira/single-failed-create-zero-created"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
unset FULLSEND_MOCK_FAIL_TITLE

# Failed create followed by a successful create: verify that the failed proposal's
# title is removed from NEW_ISSUE_TITLES, subsequent successful proposals remain
# properly aligned in the summary and step summary, and the run exits non-zero.
JIRA_TWO_ISSUES='{"topics":[],"new_issues":[{"title":"First will fail","summary":"Summary 1","body":"Body 1","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]},{"title":"Second will succeed","summary":"Summary 2","body":"Body 2","confidence":0.9,"public_safe":true,"public_safe_category":null,"labels":["meeting-notes"]}],"stats":{"notes_processed":1,"topics_extracted":0,"existing_matched":0,"new_proposed":2,"omitted":0}}'
export FULLSEND_MOCK_FAIL_TITLE="First will fail"
export GITHUB_STEP_SUMMARY="${TMPDIR}/step-summary-create-fail.md"
: > "${GITHUB_STEP_SUMMARY}"
run_test_stdout "jira/failed-create-removes-title-and-exits-nonzero" "${JIRA_TWO_ISSUES}" "" true

if grep -qF "New issues created: 1" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/failed-create-title-removed-from-summary"
else
  echo "FAIL: jira/failed-create-title-removed-from-summary — unexpected summary count"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi

if grep -qF -- "[Second will succeed](https://mock.atlassian.net/browse/PROJ-100)" "${GITHUB_STEP_SUMMARY}" 2>/dev/null; then
  echo "PASS: jira/failed-create-subsequent-url-aligned-with-correct-title"
else
  echo "FAIL: jira/failed-create-subsequent-url-aligned-with-correct-title — wrong title-URL pair in step summary"
  cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

if grep -qF "issue creation(s) failed" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira/failed-create-error-message-on-exit"
else
  echo "FAIL: jira/failed-create-error-message-on-exit — expected exit error not found"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
unset FULLSEND_MOCK_FAIL_TITLE GITHUB_STEP_SUMMARY
export SCRIBE_DRY_RUN="true"

export SCRIBE_JIRA_PROJECT="bad key"
run_test_stdout "jira/invalid-project-key-rejected" "${JIRA_NEW_ISSUE}" "" true
export SCRIBE_JIRA_PROJECT="PROJ"

export JIRA_BASE_URL="https://jira.example.com"
run_test_stdout "jira/non-cloud-base-url-rejected" "${JIRA_NEW_ISSUE}" "" true

unset FULLSEND_TRACKER JIRA_BASE_URL JIRA_USER_EMAIL JIRA_TOKEN SCRIBE_JIRA_PROJECT

# ============================================================
# No-notes notification (#1618) and meeting title (#706)
# ============================================================
# pre-scribe writes ${RUNNER_TEMP}/scribe-workspace/scribe-meta.json (post-scribe
# reads docs_downloaded, the no-notes gate, from it) and scribe-titles.json
# (post-scribe reads doc_names, the meeting title, from there instead — kept
# out of the sandbox-mounted meta file since titles are untrusted). A
# confirmed numeric 0 with an empty result yields the concise no-notes message;
# doc_names are untrusted Drive titles rendered on a sanitized "Meeting:" line.
SCRIBE_META_DIR="${RUNNER_TEMP}/scribe-workspace"
mkdir -p "${SCRIBE_META_DIR}"
EMPTY_RESULT='{"topics":[],"new_issues":[]}'

run_no_notes_test() {
  local test_name="$1" meta_json="$2" result_json="$3" must_contain="$4" must_not="$5"
  local run_dir="${TMPDIR}/run-${test_name//\//-}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${result_json}" > "${run_dir}/iteration-1/output/agent-result.json"
  rm -f "${TMPDIR}/slack-fail" "${TMPDIR}/slack-timeout"
  rm -f "${SCRIBE_META_DIR}/scribe-meta.json" "${SCRIBE_META_DIR}/scribe-titles.json"
  [[ -n "${meta_json}" ]] && printf '%s' "${meta_json}" > "${SCRIBE_META_DIR}/scribe-meta.json"
  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  # Scope the webhook to the command (not a top-level export) so it does not
  # collide with run_slack_test's subshell-local use (shellcheck SC2030/SC2031).
  local exit_code=0
  (cd "${run_dir}" && SCRIBE_SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_FAKE}" bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ -n "${must_contain}" ]] && ! grep -qF "${must_contain}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — expected '${must_contain}' in Slack payload"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ -n "${must_not}" ]] && grep -qF "${must_not}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — unexpected '${must_not}' in Slack payload"
    cat "${CURL_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

# run_meeting_test NAME TITLES_JSON MUST_CONTAIN MUST_NOT — a no-notes test with
# an empty agent result, used for the meeting-title (#706) Slack assertions.
# TITLES_JSON is written to the runner-only scribe-titles.json (where post-scribe
# reads doc_names); a minimal meta with docs_downloaded>0 keeps the no-notes
# branch off. An empty TITLES_JSON leaves the titles file absent.
run_meeting_test() {
  local test_name="$1" titles_json="$2" must_contain="$3" must_not="$4"
  local run_dir="${TMPDIR}/run-${test_name//\//-}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${EMPTY_RESULT}" > "${run_dir}/iteration-1/output/agent-result.json"
  rm -f "${TMPDIR}/slack-fail" "${TMPDIR}/slack-timeout"
  rm -f "${SCRIBE_META_DIR}/scribe-meta.json" "${SCRIBE_META_DIR}/scribe-titles.json"
  echo '{"docs_downloaded":1}' > "${SCRIBE_META_DIR}/scribe-meta.json"
  [[ -n "${titles_json}" ]] && printf '%s' "${titles_json}" > "${SCRIBE_META_DIR}/scribe-titles.json"
  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && SCRIBE_SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_FAKE}" bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"; cat "${TMPDIR}/stdout.log"; FAILURES=$((FAILURES + 1)); return
  fi
  if [[ -n "${must_contain}" ]] && ! grep -qF -- "${must_contain}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — expected '${must_contain}' in Slack payload"; cat "${CURL_LOG}"; FAILURES=$((FAILURES + 1)); return
  fi
  if [[ -n "${must_not}" ]] && grep -qF -- "${must_not}" "${CURL_LOG}"; then
    echo "FAIL: ${test_name} — unexpected '${must_not}' in Slack payload"; cat "${CURL_LOG}"; FAILURES=$((FAILURES + 1)); return
  fi
  echo "PASS: ${test_name}"
}

export SCRIBE_MODE="all"

export SCRIBE_DRY_RUN="true"
run_no_notes_test "no-notes/empty-search-message" \
  '{"docs_downloaded":0}' "${EMPTY_RESULT}" \
  "No meeting notes found for today." "Topics processed"

# DRY RUN: label is kept on the no-notes path (must_not proves the branch fired,
# since "Topics processed" only appears in the normal activity report).
run_no_notes_test "no-notes/dry-run-keeps-label" \
  '{"docs_downloaded":0}' "${EMPTY_RESULT}" \
  "Scribe agent* (DRY RUN)" "Topics processed"

# LIVE: label and View run link are kept on the no-notes path. must_not is
# "Topics processed" so these fail if the no-notes branch stops firing.
export SCRIBE_DRY_RUN="false"
run_no_notes_test "no-notes/live-keeps-label" \
  '{"docs_downloaded":0}' "${EMPTY_RESULT}" \
  "Scribe agent* (LIVE)" "Topics processed"
run_no_notes_test "no-notes/live-keeps-view-run-link" \
  '{"docs_downloaded":0}' "${EMPTY_RESULT}" \
  "View run" "Topics processed"
export SCRIBE_DRY_RUN="true"

run_no_notes_test "no-notes/notes-with-zero-topics-keeps-report" \
  '{"docs_downloaded":3}' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."

run_no_notes_test "no-notes/missing-meta-no-false-positive" \
  "" "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."

run_no_notes_test "no-notes/non-numeric-meta-no-false-positive" \
  '{"docs_downloaded":"nan"}' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."

# Invalid JSON must hit the `jq -e .` guard and not trigger the no-notes message.
run_no_notes_test "no-notes/malformed-meta-no-false-positive" \
  '{"docs_downloaded":' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."

# Valid JSON with a NON-object root must not abort the run (reading
# .docs_downloaded on it errors with jq exit 5): treat as invalid, keep the
# normal report. run_no_notes_test fails on any non-zero exit, so these also
# guard against the script aborting before summary/Slack delivery.
run_no_notes_test "no-notes/array-root-meta-no-abort" \
  '[]' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."
run_no_notes_test "no-notes/string-root-meta-no-abort" \
  '"bad"' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."
run_no_notes_test "no-notes/number-root-meta-no-abort" \
  '123' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."
run_no_notes_test "no-notes/bool-root-meta-no-abort" \
  'true' "${EMPTY_RESULT}" \
  "Topics processed" "No meeting notes found for today."

# Zero-document search but the agent still produced an actionable result: the
# post-script acts on it, so the activity report must win over the no-notes line.
run_no_notes_test "no-notes/empty-search-with-actionable-result-keeps-report" \
  '{"docs_downloaded":0}' \
  '{"topics":[{"topic":"leftover","summary":"s","confidence":0.99,"public_safe":true,"public_safe_category":null,"existing_issue":1}],"new_issues":[]}' \
  "Topics processed" "No meeting notes found for today."

# comments_only + zero-document search + leftover new_issues: the proposals are
# skipped by mode (so never created), but the agent still produced them, so the
# activity report must win over the no-notes message. The gate reads the raw
# .topics/.new_issues counts from RESULT_FILE, so mode zeroing of
# NEW_COUNT/TOPIC_COUNT cannot hide these proposals.
export SCRIBE_MODE="comments_only"
run_no_notes_test "no-notes/empty-search-skipped-new-issues-keeps-report" \
  '{"docs_downloaded":0}' \
  '{"topics":[],"new_issues":[{"title":"Leftover proposal","summary":"s","body":"b","confidence":0.99,"public_safe":true,"public_safe_category":null,"labels":[]}]}' \
  "Topics processed" "No meeting notes found for today."
export SCRIBE_MODE="all"

# --- Meeting title cases (issue #706) ---
export SCRIBE_DRY_RUN="true"

# Single doc: title appears on a Meeting: line.
run_meeting_test "meeting/single-doc-title" \
  '{"docs_downloaded":1,"doc_names":["Team Sync - 2026/08/06"]}' \
  "Meeting: \`Team Sync - 2026/08/06\`" ""

# Multiple docs: count header plus each title listed.
run_meeting_test "meeting/multi-doc-titles" \
  '{"docs_downloaded":2,"doc_names":["Team Sync","User Forum"]}' \
  "Meetings (2):" ""
run_meeting_test "meeting/multi-doc-second-title" \
  '{"docs_downloaded":2,"doc_names":["Team Sync","User Forum"]}' \
  "User Forum" ""

# Missing meta / absent field: no Meeting line, no crash.
run_meeting_test "meeting/missing-meta-no-line" \
  "" "View run" "Meeting"
run_meeting_test "meeting/absent-field-no-line" \
  '{"docs_downloaded":1}' "View run" "Meeting"

# Untrusted title: newline must not inject an extra line, and mrkdwn/link
# metacharacters must be escaped (issue #706 — doc names are untrusted input).
run_meeting_test "meeting/untrusted-title-newline-stripped" \
  '{"docs_downloaded":1,"doc_names":["Evil\n• Topics processed: *999*"]}' \
  "Meeting: \`Evil• Topics processed: *999*\`" "Meeting: Evil\n"
run_meeting_test "meeting/untrusted-title-mrkdwn-escaped" \
  '{"docs_downloaded":1,"doc_names":["<https://evil|x> & <y>"]}' \
  "&lt;https://evil¦x&gt; &amp; &lt;y&gt;" ""

# fullsend-ai-review finding: sanitize_slack_mrkdwn only escapes \ & < > |, not
# Slack's emphasis metacharacters (* _ ~), so an untrusted title could render
# as bold/italic/strikethrough. The Slack Meeting line is now rendered inside a
# code span (backtick-wrapped, matching the step summary), which Slack does not
# apply mrkdwn formatting inside — so the asterisks/underscores/tildes must
# appear literally, un-interpreted, within the backticks.
run_meeting_test "meeting/untrusted-title-slack-formatting-codespan" \
  '{"docs_downloaded":1,"doc_names":["*bold* _italic_ ~strike~"]}' \
  "Meeting: \`*bold* _italic_ ~strike~\`" ""

# A bare URL in a title must stay inside the code span, not as plain text.
run_meeting_test "meeting/untrusted-title-slack-bare-url-codespan" \
  '{"docs_downloaded":1,"doc_names":["Action required https://attacker.example/login"]}' \
  "Meeting: \`Action required https://attacker.example/login\`" ""

# fullsend-ai-review finding on 51cb6c8: the code span alone is not relied on
# to stop Slack from generating a link-preview card for a URL in an untrusted
# title — the payload explicitly disables unfurling too.
run_meeting_test "meeting/slack-payload-disables-unfurl" \
  '{"docs_downloaded":1,"doc_names":["Action required https://attacker.example/login"]}' \
  '"unfurl_links": false' ""
run_meeting_test "meeting/slack-payload-disables-media-unfurl" \
  '{"docs_downloaded":1,"doc_names":["Action required https://attacker.example/login"]}' \
  '"unfurl_media": false' ""

# Control chars (VT \u000b), Unicode line separator (U+2028) and bidi override
# (U+202E) must be stripped from the Slack title (they reach the title as raw
# bytes after jq decodes the JSON escapes). If stripped, the title is contiguous.
run_meeting_test "meeting/untrusted-title-control-unicode-stripped" \
  '{"docs_downloaded":1,"doc_names":["A\u000bB C‮D"]}' \
  "Meeting: \`ABCD\`" ""

# A title with sensitive content (email, key/token, SSN, ...) has only the
# matching span replaced with [redacted] — the rest stays readable so the
# meeting is still identifiable (span-level redaction, not whole-title blanking).
run_meeting_test "meeting/sensitive-title-redacted" \
  '{"docs_downloaded":1,"doc_names":["1:1 jane.doe@corp.example - performance"]}' \
  "Meeting: \`1:1 [redacted] - performance\`" "jane.doe@corp.example"

# Obfuscated secret: a zero-width space splits the email so the raw title would
# evade the check, but strip_unsafe_chars runs BEFORE redaction, so the
# normalized "jane@corp.example" is caught and redacted (not published). Here the
# whole title is the email, so the span is the whole title.
run_meeting_test "meeting/sensitive-title-zwsp-split-redacted" \
  '{"docs_downloaded":1,"doc_names":["jane@​corp.example"]}' \
  "Meeting: \`[redacted]\`" "corp.example"

# Backtick-split secret: backticks are stripped by strip_unsafe_chars BEFORE
# redaction (not only later by the step-summary sanitizer), so an SSN split by a
# backtick is normalized to 123-45-6789, caught, and redacted — not reassembled.
run_meeting_test "meeting/sensitive-title-backtick-split-redacted" \
  '{"docs_downloaded":1,"doc_names":["123-45-`6789`"]}' \
  "Meeting: \`[redacted]\`" "123-45-6789"

# fullsend-ai-review findings on 51cb6c8 and 99e3cae: strip_unsafe_chars hand-
# picked Cf code points, missing invisible characters like the soft hyphen
# (U+00AD), word joiner (U+2060), and variation selectors (U+FE00-FE0F,
# U+E0100-E01EF — category Mn, not Cf). Any of these could split a secret/PII
# pattern so neither half matched, while rendering invisibly — exposing the
# full value unredacted. strip_unsafe_chars now matches the
# Default_Ignorable_Code_Point property, which covers all of these (and
# similar invisible-by-design code points) in one property instead of an
# enumerated list or general-category class.
run_meeting_test "meeting/sensitive-title-soft-hyphen-split-redacted" \
  '{"docs_downloaded":1,"doc_names":["jane­oe@example.com"]}' \
  "Meeting: \`[redacted]\`" "example.com"
run_meeting_test "meeting/sensitive-title-word-joiner-split-redacted" \
  '{"docs_downloaded":1,"doc_names":["SSN 123⁠-45-6789"]}' \
  "Meeting: \`SSN [redacted]\`" "123-45-6789"
run_meeting_test "meeting/sensitive-title-variation-selector-split-redacted" \
  '{"docs_downloaded":1,"doc_names":["SSN 123️-45-6789"]}' \
  "Meeting: \`SSN [redacted]\`" "123-45-6789"

# Titles also carry the PII pre-scribe scrubs from note bodies (phone / IP /
# card); only the matching span is redacted, the surrounding words stay.
run_meeting_test "meeting/sensitive-title-phone-redacted" \
  '{"docs_downloaded":1,"doc_names":["Call 555-123-4567 re Q3"]}' \
  "Meeting: \`Call [redacted] re Q3\`" "555-123-4567"
run_meeting_test "meeting/sensitive-title-ip-redacted" \
  '{"docs_downloaded":1,"doc_names":["Incident on 10.0.0.5 postmortem"]}' \
  "Meeting: \`Incident on [redacted] postmortem\`" "10.0.0.5"
# A Luhn-valid card number (Visa test 4111...) is redacted.
run_meeting_test "meeting/sensitive-title-card-redacted" \
  '{"docs_downloaded":1,"doc_names":["card 4111 1111 1111 1111 dispute"]}' \
  "Meeting: \`card [redacted] dispute\`" "4111 1111 1111 1111"

# fullsend-ai-review finding on 129bd76: a valid PAN adjacent to an unrelated
# number must still be redacted (the card regex must not swallow the extra
# digits into one non-Luhn candidate and miss the real card inside it).
run_meeting_test "meeting/card-with-trailing-digits-redacted" \
  '{"docs_downloaded":1,"doc_names":["card 4111 1111 1111 1111 12 review"]}' \
  "Meeting: \`card [redacted] 12 review\`" "4111 1111 1111 1111"
run_meeting_test "meeting/card-with-leading-digit-redacted" \
  '{"docs_downloaded":1,"doc_names":["Item 1 4111 1111 1111 1111"]}' \
  "Meeting: \`Item 1 [redacted]\`" "4111 1111 1111 1111"

# fullsend-ai-review finding on ea95e04: a real PAN directly preceded by an
# unrelated FOUR-digit number must still be redacted — a single s///g cannot
# retry starting one token later once the greedy (unrelated-number + PAN)
# candidate fails Luhn, so the overlapping valid card was missed.
run_meeting_test "meeting/card-after-four-digit-id-redacted" \
  '{"docs_downloaded":1,"doc_names":["Item 1234 4111 1111 1111 1111"]}' \
  "Meeting: \`Item 1234 [redacted]\`" "4111 1111 1111 1111"
run_meeting_test "meeting/card-after-year-like-id-redacted" \
  '{"docs_downloaded":1,"doc_names":["Item 2026 4111 1111 1111 1111"]}' \
  "Meeting: \`Item 2026 [redacted]\`" "4111 1111 1111 1111"
# Amex 4-6-5 grouping (not recognized by the 4-4-4-4 shape) must also redact.
run_meeting_test "meeting/amex-4-6-5-grouping-redacted" \
  '{"docs_downloaded":1,"doc_names":["card 3782 822463 10005 dispute"]}' \
  "Meeting: \`card [redacted] dispute\`" "3782 822463 10005"

# Negative controls (finding from waynesun09): numeric IDs/versions must NOT be
# blanked. Luhn clears card false positives entirely; a version number redacts
# only its span (an IPv4 regex cannot tell 4.18.0.1 from an IP), so the rest of
# the title still names the meeting.
run_meeting_test "meeting/version-number-span-only" \
  '{"docs_downloaded":1,"doc_names":["Release 4.18.0.1 planning"]}' \
  "Meeting: \`Release [redacted] planning\`" ""
run_meeting_test "meeting/card-id-not-redacted-luhn" \
  '{"docs_downloaded":1,"doc_names":["OKR 1234567890123"]}' \
  "Meeting: \`OKR 1234567890123\`" "[redacted]"
run_meeting_test "meeting/sprint-id-not-redacted-luhn" \
  '{"docs_downloaded":1,"doc_names":["Sprint 20260806 101500 retro"]}' \
  "Meeting: \`Sprint 20260806 101500 retro\`" "[redacted]"
# The issue's own default Gemini title format must pass through untouched.
run_meeting_test "meeting/issue-example-title-not-redacted" \
  '{"docs_downloaded":1,"doc_names":["Issue review take 2 - 2026/08/06 09:00 EDT - Notes by Gemini"]}' \
  "Meeting: \`Issue review take 2 - 2026/08/06 09:00 EDT - Notes by Gemini\`" "[redacted]"

# Untrusted title with a literal backslash escape: SLACK_TEXT is expanded with
# printf '%b', so an un-doubled "\c" would truncate the message (dropping the
# counters and View run link) and "\n" would inject a line. The backslash is now
# doubled before display, so the full message is still delivered.
run_meeting_test "meeting/untrusted-title-backslash-no-truncate" \
  '{"docs_downloaded":1,"doc_names":["Evil\\cTITLE"]}' \
  "View run" ""

# Hex escape must not be decoded by printf '%b' into a Slack mention/link that
# bypasses the mrkdwn escaping — "\x3c!channel\x3e" must stay literal, not "<!channel>".
run_meeting_test "meeting/untrusted-title-hex-escape-not-decoded" \
  '{"docs_downloaded":1,"doc_names":["\\x3c!channel\\x3e ping"]}' \
  "View run" "<!channel>"

# Empty title must be skipped without aborting the run (notification still sent).
run_meeting_test "meeting/empty-title-skipped" \
  '{"docs_downloaded":1,"doc_names":[""]}' \
  "View run" "Meeting"

rm -f "${SCRIBE_META_DIR}/scribe-meta.json"

# Step-summary (GitHub Markdown/HTML): an untrusted title with a Markdown link or
# raw HTML must be escaped so it does not render as an active link (issue #706).
run_md_summary_test() {
  local test_name="$1" titles_json="$2" must_contain="$3" must_not="$4"
  local run_dir="${TMPDIR}/run-${test_name//\//-}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${EMPTY_RESULT}" > "${run_dir}/iteration-1/output/agent-result.json"
  rm -f "${SCRIBE_META_DIR}/scribe-meta.json" "${SCRIBE_META_DIR}/scribe-titles.json"
  echo '{"docs_downloaded":1}' > "${SCRIBE_META_DIR}/scribe-meta.json"
  printf '%s' "${titles_json}" > "${SCRIBE_META_DIR}/scribe-titles.json"
  local summary="${TMPDIR}/step-summary-${test_name//\//-}.md"
  : > "${summary}"
  local exit_code=0
  (cd "${run_dir}" && GITHUB_STEP_SUMMARY="${summary}" bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?
  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"; cat "${TMPDIR}/stdout.log"; FAILURES=$((FAILURES + 1)); return
  fi
  if ! grep -qF -- "${must_contain}" "${summary}"; then
    echo "FAIL: ${test_name} — expected '${must_contain}' in step summary"; cat "${summary}"; FAILURES=$((FAILURES + 1)); return
  fi
  if [[ -n "${must_not}" ]] && grep -qF -- "${must_not}" "${summary}"; then
    echo "FAIL: ${test_name} — unexpected '${must_not}' in step summary"; cat "${summary}"; FAILURES=$((FAILURES + 1)); return
  fi
  echo "PASS: ${test_name}"
}

# Titles are rendered inside an inline code span (`...`), which suppresses
# Markdown links, raw HTML, and GitHub bare-URL autolinking. Each test asserts
# the title appears backtick-wrapped (i.e. inert), and % / :: stay readable.
run_md_summary_test "meeting/step-summary-markdown-link-codespan" \
  '{"docs_downloaded":1,"doc_names":["[click](http://evil.example)"]}' \
  '`[click](http://evil.example)`' ''
run_md_summary_test "meeting/step-summary-html-codespan" \
  '{"docs_downloaded":1,"doc_names":["<a href=\"http://evil\">x</a>"]}' \
  '`<a href="http://evil">x</a>`' ''
run_md_summary_test "meeting/step-summary-percent-colon-readable" \
  '{"docs_downloaded":1,"doc_names":["100% Review :: Q3"]}' \
  '`100% Review :: Q3`' '%25'
run_md_summary_test "meeting/step-summary-preescaped-brackets-codespan" \
  '{"docs_downloaded":1,"doc_names":["\\[click\\](http://evil.example)"]}' \
  '`\[click\](http://evil.example)`' ''
# Bare URL must not autolink: it is wrapped in a code span, not left as plain text.
run_md_summary_test "meeting/step-summary-bare-url-codespan" \
  '{"docs_downloaded":1,"doc_names":["https://evil.example/pwn"]}' \
  '`https://evil.example/pwn`' ''

rm -f "${SCRIBE_META_DIR}/scribe-meta.json"

# fullsend-ai-review finding on 8c6bf43: redact_cards' window scan was O(n^3) in
# the number of digit tokens (for every start, scan every end down to start,
# rebuilding an O(count) window/widths array each time), reachable because
# Drive titles are untrusted (issue #706) and the Drive search returns any doc
# whose name contains the query string. Measured ~23s for a 1000-token
# ("1 " * 1000) title before the fix; a 2500-token (~5000-char) title would
# have run far longer. Bound the window size to the max possible PAN length
# (19 digits) so the scan is linear in the number of tokens, and assert a
# ~5000-char digit-heavy title still completes quickly.
test_redact_cards_linear_time() {
  local test_name="redact-cards-linear-time"
  local title
  title="$(python3 -c "print('1 ' * 2500, end='')")"
  local out_file="${TMPDIR}/${test_name}.out"
  : > "${out_file}"

  # Stock macOS has no `timeout` (GNU coreutils only, not shipped by default),
  # so enforce the bound with background-job + poll + kill instead — portable
  # across Linux and macOS with only bash builtins, no external dependency.
  bash -c '
    SCRIPT_DIR="$1"
    FULLSEND_FORGE=github
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/scribe-ops.lib.sh"
    redact_sensitive_title "$2"
  ' _ "${SCRIPT_DIR}" "${title}" > "${out_file}" 2>&1 &
  local pid=$!

  local waited=0
  while kill -0 "${pid}" 2>/dev/null && [[ ${waited} -lt 5 ]]; do
    sleep 1
    waited=$((waited + 1))
  done

  if kill -0 "${pid}" 2>/dev/null; then
    kill -9 "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
    echo "FAIL: ${test_name} — did not complete within 5s"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local rc=0
  wait "${pid}" || rc=$?
  local out
  out="$(cat "${out_file}")"
  if [[ ${rc} -ne 0 ]]; then
    echo "FAIL: ${test_name} — errored: ${out:0:200}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  # A run of all "1"s has no Luhn-valid card-shaped window, so it must survive
  # unredacted — this also confirms the function actually ran to completion
  # rather than timing out silently on a partial result.
  if [[ "${out}" != "${title}" ]]; then
    echo "FAIL: ${test_name} — unexpected output for an all-1s title"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}
test_redact_cards_linear_time

# fullsend-ai-review finding on 73322ac: redact_sensitive_title (titles) and
# scrub_note_pii (note bodies, scripts/lib/scribe-ops.lib.sh) are two
# hand-copied secret/PII pattern lists — this table-driven check runs a shared
# sample set through both and fails if either stops redacting a sample the
# other still catches, so the lists cannot silently drift apart again. (A
# third list, contains_sensitive in post-scribe.src.sh, is not included here:
# it has no standalone entry point to call in isolation the way these two
# shared-lib functions do. Its topic/new-issue gating behavior is covered by
# the existing end-to-end post-scribe tests instead.)
test_title_and_body_redaction_agree() {
  local test_name="title-and-body-redaction-agree"
  # Flat (name, sample) pairs — each sample must contain exactly one
  # PII/secret span to redact.
  local samples=(
    "email" "contact jane.doe@corp.example please"
    "ssn" "id 123-45-6789 on file"
    "phone-nanp" "call 555-123-4567 today"
    "phone-intl" "call +44 2079460958 today"
    "ipv4" "host 10.0.0.5 is down"
    "card" "card 4111 1111 1111 1111 on file"
    "github-pat" "token gh""p_abcdefghij1234567890abcdefghij123456 set"
    "aws-akid" "key AKIA1234567890ABCDEF set"
    "aws-secret" "aws_sec""ret_acc""ess_k""ey=abcdefghij1234567890ABCDEFGHIJ1234567890"
    "private-key-id" "private_key_id: 1234567890abcdef1234567890abcdef12345678"
    "jwt" "token ey""JhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U set"
    "generic-kv" "secret: abcdefghijklmnopqrstuvwxyz123456 set"
  )
  # Note: the Slack-incoming-webhook pattern (hooks.slack.com/services/T.../
  # B.../...) is deliberately not covered here, and has no redaction-specific
  # test elsewhere in this suite either — any value matching that exact URL
  # shape trips GitHub push protection regardless of how obviously fake the ID
  # segments are (SLACK_WEBHOOK_FAKE above avoids the shape entirely for the
  # same reason). The pattern itself is unchanged by this PR.
  local out
  if ! out=$(
    bash -c '
      SCRIPT_DIR="$1"; shift
      FULLSEND_FORGE=github
      # shellcheck disable=SC1091
      source "${SCRIPT_DIR}/lib/scribe-ops.lib.sh"
      fail=0
      while [[ $# -ge 2 ]]; do
        name="$1"; sample="$2"; shift 2
        title_out=$(redact_sensitive_title "${sample}")
        body_out=$(scrub_note_pii "${sample}")
        title_ok=0; [[ "${title_out}" == *"[redacted]"* ]] && title_ok=1
        body_ok=0; [[ "${body_out}" == *"[REDACTED]"* ]] && body_ok=1
        if [[ "${title_ok}" -ne "${body_ok}" ]]; then
          echo "DISAGREE ${name}: title_redacted=${title_ok} body_redacted=${body_ok}"
          fail=1
        elif [[ "${title_ok}" -eq 0 ]]; then
          echo "NEITHER ${name}: sample=${sample}"
          fail=1
        fi
      done
      exit "${fail}"
    ' _ "${SCRIPT_DIR}" "${samples[@]}" 2>&1
  ); then
    echo "FAIL: ${test_name} — lists disagree or both miss a sample:"
    echo "${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}
test_title_and_body_redaction_agree

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
