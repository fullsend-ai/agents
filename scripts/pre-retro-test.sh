#!/usr/bin/env bash
# pre-retro-test.sh — Test pre-retro.sh originating-URL validation and
# trigger-context logging.
#
# Uses mock gh and curl commands to assert the pre-script makes no forge calls.
# Run from the repo root: bash scripts/pre-retro-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"
PRE_SCRIPT="$(resolve_agent_script pre-retro "${SCRIPT_DIR}")"
FAILURES=0

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

MOCK_BIN="${TMPDIR}/bin"
FORGE_LOG="${TMPDIR}/forge-calls.log"
OUT="${TMPDIR}/out.log"
# Jira-originated runs write the issue context here; the harness mounts the
# same path. Keeping it inside TMPDIR also stops the suite leaving a context
# file behind on the host.
JIRA_CONTEXT_FILE="${TMPDIR}/retro-jira-context.json"
mkdir -p "${MOCK_BIN}"

# Mock gh: record every call.
printf '#!/usr/bin/env bash
echo "gh $*" >> %q
exit 0
' "${FORGE_LOG}" > "${MOCK_BIN}/gh"
chmod +x "${MOCK_BIN}/gh"

# Mock curl: record every call. pre-retro reaches Jira only through the
# fullsend CLI, so any curl call is a failure.
printf '#!/usr/bin/env bash
echo "curl $*" >> %q
exit 0
' "${FORGE_LOG}" > "${MOCK_BIN}/curl"
chmod +x "${MOCK_BIN}/curl"

# Mock fullsend: record every call (and the Jira credentials the CLI got)
# under TMPDIR, and answer `issues get` the way the real CLI does, applying
# the --max-comments, --max-body-chars and --max-comment-chars bounds it was
# given. Knobs, passed as VAR=value arguments to run_test:
#   FULLSEND_MOCK_GET=fail       — the read fails (exit 1)
#   FULLSEND_MOCK_GET=denied     — Jira refuses the read (exit 12)
#   FULLSEND_MOCK_GET=malformed  — the CLI prints something other than JSON
#   FULLSEND_MOCK_GET=nokey      — the CLI prints JSON without the issue key or URL
#   FULLSEND_MOCK_GET_HELP=old   — --help lacks the bound flags and --from-url
#                                  (older CLI)
#   FULLSEND_MOCK_GET_HELP=no-from-url — --help has the bound flags but not
#                                  --from-url (the CLI before fullsend#10442)
#   FULLSEND_MOCK_GET_URL=...    — the issue URL the CLI reports (default: the
#                                  --from-url value)
#   FULLSEND_MOCK_JIRA_BASE=...  — the Jira site the connection under
#                                  --fullsend-dir configures (default
#                                  https://test.atlassian.net); a --from-url on
#                                  another site exits 12 without a response,
#                                  as the CLI does. A call without --from-url
#                                  exits 3: retro must never read by key.
#   FULLSEND_MOCK_GET_LONG=1     — a long Markdown description
#   FULLSEND_MOCK_GET_COMMENTS=N — the issue has N comments (default 1)
#   FULLSEND_MOCK_GET_INCOMPLETE=1 — the tracker's listing cap stopped the read
FULLSEND_LOG="${TMPDIR}/fullsend-calls.log"
FULLSEND_ENV_LOG="${TMPDIR}/fullsend-env.log"
cat > "${MOCK_BIN}/fullsend" <<'FSEOF'
#!/usr/bin/env bash
log_dir="$(cd "$(dirname "$0")/.." && pwd)"
echo "fullsend $*" >> "${log_dir}/fullsend-calls.log"
echo "token=${FULLSEND_JIRA_TOKEN-unset} email=${FULLSEND_JIRA_EMAIL-unset} client-id=${FULLSEND_JIRA_CLIENT_ID-unset}" >> "${log_dir}/fullsend-env.log"
[[ "$1" == "issues" && "$2" == "get" ]] || exit 0
if [[ "$3" == "--help" ]]; then
  printf 'Usage:\n  fullsend issues get [flags]\n\nFlags:\n      --fields strings\n'
  if [[ "${FULLSEND_MOCK_GET_HELP:-}" != "old" ]]; then
    printf '      --max-body-chars int\n      --max-comment-chars int\n      --max-comments int\n'
  fi
  if [[ "${FULLSEND_MOCK_GET_HELP:-}" != "old" && "${FULLSEND_MOCK_GET_HELP:-}" != "no-from-url" ]]; then
    printf '      --from-url string\n'
  fi
  printf '      --number int\n'
  exit 0
fi
from_url="" prev=""
for arg in "$@"; do
  [[ "${prev}" == "--from-url" ]] && from_url="${arg}"
  prev="${arg}"
done
if [[ -z "${from_url}" ]]; then
  echo "Error: unexpected key-based read: retro must pass --from-url" >&2
  exit 3
fi
if [[ "${from_url}" != "${FULLSEND_MOCK_JIRA_BASE:-https://test.atlassian.net}"/browse/* ]]; then
  echo "Error: URL is not on the configured Jira instance; no request sent" >&2
  exit 12
fi
issue_key="${from_url##*/browse/}"
case "${FULLSEND_MOCK_GET:-}" in
  fail) echo "Error: getting issue: jira api: 404 Issue does not exist" >&2; exit 1 ;;
  denied) echo "Error: read issue PROJ-123: Jira refused the request (HTTP 403)" >&2; exit 12 ;;
  malformed) echo '<html>maintenance</html>'; exit 0 ;;
  nokey) echo '{"comments": [], "title": "No key or URL"}'; exit 0 ;;
esac
max_body=0 max_comment=0 max_comments=0 prev=""
for arg in "$@"; do
  case "${prev}" in
    --max-body-chars) max_body="${arg}" ;;
    --max-comment-chars) max_comment="${arg}" ;;
    --max-comments) max_comments="${arg}" ;;
  esac
  prev="${arg}"
done
desc="Test description"
if [[ "${FULLSEND_MOCK_GET_LONG:-}" == "1" ]]; then
  desc="## Requirement

$(printf 'long text %.0s' $(seq 1 400))"
fi
complete=true
[[ "${FULLSEND_MOCK_GET_INCOMPLETE:-}" == "1" ]] && complete=false
jq -n --arg url "${FULLSEND_MOCK_GET_URL:-${from_url}}" --arg key "${issue_key}" \
  --arg desc "${desc}" --argjson n "${FULLSEND_MOCK_GET_COMMENTS:-1}" \
  --argjson max_body "${max_body}" --argjson max_comment "${max_comment}" \
  --argjson max_comments "${max_comments}" --argjson complete "${complete}" '
  def clip(n): if n > 0 and length > n then [.[0:n], true] else [., false] end;
  [range(0; $n) | {id: (. + 1 | tostring), author: "User", body: "Test comment",
    created_at: "2026-11-20T00:00:00.000+0000"}] as $all
  | (if $max_comments > 0 and ($all | length) > $max_comments then $all[-$max_comments:] else $all end) as $kept
  | ($desc | clip($max_body)) as $d
  | {number: ($key | sub("^.*-"; "") | tonumber), key: $key, title: "Test issue", body: $d[0], url: $url,
     labels: ["test"], issue_type: "Task", components: [], project: "PROJ",
     state: "open", status: "Open", created_at: "2026-11-19T00:00:00.000+0000",
     updated_at: "2026-11-21T00:00:00.000+0000", reporter: {name: "Reporter", account_id: "r1"},
     assignees: [{name: "Assignee", account_id: "a1"}],
     parent: {key: "PROJ-1", title: "Parent", url: "https://test.atlassian.net/browse/PROJ-1"},
     links: [{type: "Blocks", direction: "outward", relation: "blocks", key: "PROJ-9",
       title: "Blocked", url: "https://test.atlassian.net/browse/PROJ-9"}],
     unavailable_fields: [], body_truncated: $d[1],
     comments: ($kept | map((.body | clip($max_comment)) as $b | .body = $b[0] | .truncated = $b[1])),
     comments_total: ($all | length), comments_omitted: (($all | length) - ($kept | length)),
     comments_complete: $complete,
     comments_truncated: ((($all | length) - ($kept | length)) > 0 or ($complete | not))}'
FSEOF
chmod +x "${MOCK_BIN}/fullsend"

# run_test NAME EXPECTED_EXIT EXPECTED_PATTERN [VAR=value ...] — run
# pre-retro in a clean environment (GitHub forge by default; later
# VAR=value arguments override it) and check exit code and output.
run_test() {
  local test_name="$1" expected="$2" pattern="$3"
  shift 3
  : > "${FORGE_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"
  local rc=0
  env -i \
    PATH="${MOCK_BIN}:${PATH}" \
    GH_TOKEN="fake-gh-token" \
    GITLAB_TOKEN="fake-gitlab-token" \
    FULLSEND_FORGE="github" \
    "$@" \
    bash "${PRE_SCRIPT}" > "${OUT}" 2>&1 || rc=$?

  if [[ "${rc}" -ne "${expected}" ]]; then
    echo "FAIL: ${test_name} — exit code ${rc}, expected ${expected}"
    cat "${OUT}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! grep -qF -- "${pattern}" "${OUT}"; then
    echo "FAIL: ${test_name} — expected output '${pattern}' not found"
    cat "${OUT}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  # pre-retro makes no forge call, and a Jira-originated run reads the issue
  # through the fullsend CLI, so neither gh nor curl may run at all.
  if [[ -s "${FORGE_LOG}" ]]; then
    echo "FAIL: ${test_name} — unexpected forge calls:"
    cat "${FORGE_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

run_test_unbound_forge_tokens() {
  local test_name="$1" expected="$2" pattern="$3"
  shift 3
  : > "${FORGE_LOG}"
  : > "${FULLSEND_LOG}"
  : > "${FULLSEND_ENV_LOG}"
  local rc=0
  env -i \
    PATH="${MOCK_BIN}:${PATH}" \
    FULLSEND_FORGE="github" \
    "$@" \
    bash "${PRE_SCRIPT}" > "${OUT}" 2>&1 || rc=$?

  if [[ "${rc}" -ne "${expected}" ]]; then
    echo "FAIL: ${test_name} — exit code ${rc}, expected ${expected}"
    cat "${OUT}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! grep -qF -- "${pattern}" "${OUT}"; then
    echo "FAIL: ${test_name} — expected output '${pattern}' not found"
    cat "${OUT}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  # pre-retro makes no forge call, and a Jira-originated run reads the issue
  # through the fullsend CLI, so neither gh nor curl may run at all.
  if [[ -s "${FORGE_LOG}" ]]; then
    echo "FAIL: ${test_name} — unexpected forge calls:"
    cat "${FORGE_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

# --- Positive control for the curl mock ---
# run_test fails on any call recorded in FORGE_LOG, so an absent mock would
# make "no curl calls" pass for the wrong reason. Run a deliberate curl call
# with the same PATH and environment run_test gives pre-retro, and assert the
# mock recorded it. The mock only appends to FORGE_LOG; it makes no network
# request. Clear the entry afterwards so the assertions above stay meaningful.
: > "${FORGE_LOG}"
env -i \
  PATH="${MOCK_BIN}:${PATH}" \
  GH_TOKEN="fake-gh-token" \
  GITLAB_TOKEN="fake-gitlab-token" \
  FULLSEND_FORGE="github" \
  bash -c 'curl -s https://test.atlassian.net/_edge/tenant_info' > "${OUT}" 2>&1 || true
if grep -qF 'curl -s https://test.atlassian.net/_edge/tenant_info' "${FORGE_LOG}" \
  && [[ ! -s "${OUT}" ]]; then
  echo "PASS: curl-mock-positive-control"
else
  echo "FAIL: curl-mock-positive-control — mocked curl call not recorded in FORGE_LOG (or produced output)"
  cat "${FORGE_LOG}"
  cat "${OUT}"
  FAILURES=$((FAILURES + 1))
fi
: > "${FORGE_LOG}"

# --- Required environment ---

run_test "missing-originating-url-fails" 1 "ORIGINATING_URL is required"

run_test "missing-forge-fails" 1 "FULLSEND_FORGE must be set" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42" FULLSEND_FORGE=

run_test "invalid-forge-fails" 1 "invalid FULLSEND_FORGE" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42" FULLSEND_FORGE=bitbucket

# --- GitHub ---

run_test "github-pr-url-automatic" 0 "Retro triggered automatically (PR close)." \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "github-pr-url-logs-target" 0 "::notice::Retro target: https://github.com/test-org/test-repo/pull/42" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "github-issue-url-on-demand" 0 "Retro triggered on-demand with comment." \
  ORIGINATING_URL="https://github.com/test-org/test-repo/issues/7" RETRO_COMMENT="/retro why did review miss this?"

run_test "github-validation-complete" 0 "Pre-retro validation complete." \
  ORIGINATING_URL="https://github.com/test-org/test-repo/issues/7"

run_test "github-malformed-url-fails" 1 "ORIGINATING_URL does not match expected pattern" \
  ORIGINATING_URL="https://github.com/test-org/test-repo"

run_test "github-non-numeric-number-fails" 1 "does not match expected pattern" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/abc"

run_test "github-other-host-fails" 1 "does not match expected pattern" \
  ORIGINATING_URL="https://evil.example/test-org/test-repo/pull/42"

run_test "github-trailing-path-fails" 1 "does not match expected pattern" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42/files"

run_test "github-rejects-gitlab-url" 1 "does not match expected pattern" \
  ORIGINATING_URL="https://gitlab.com/group/project/-/merge_requests/42"

# A workflow-command injection attempt is rejected and sanitized in the log.
run_test "github-injection-sanitized" 1 "%3A%3Awarning%3A%3Ax" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42::warning::x"

# --- GitLab ---

run_test "gitlab-mr-url-subgroup" 0 "Retro target: https://gitlab.example.com/group/sub/project/-/merge_requests/42" \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=gitlab.example.com \
  ORIGINATING_URL="https://gitlab.example.com/group/sub/project/-/merge_requests/42"

run_test "gitlab-issue-url-on-demand" 0 "Retro triggered on-demand with comment." \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=gitlab.example.com RETRO_COMMENT="/retro" \
  ORIGINATING_URL="https://gitlab.example.com/group/project/-/issues/7"

run_test "gitlab-host-case-insensitive" 0 "Pre-retro validation complete." \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=GitLab.Example.com \
  ORIGINATING_URL="https://gitlab.example.com/group/project/-/issues/7"

run_test "gitlab-malformed-url-fails" 1 "does not match expected GitLab pattern" \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=gitlab.example.com \
  ORIGINATING_URL="https://gitlab.example.com/group/project/issues/7"

run_test "gitlab-top-level-project-fails" 1 "does not match expected GitLab pattern" \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=gitlab.example.com \
  ORIGINATING_URL="https://gitlab.example.com/project/-/issues/7"

run_test "gitlab-untrusted-host-fails" 1 "does not match CI_SERVER_HOST" \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST=gitlab.example.com \
  ORIGINATING_URL="https://evil.example/group/project/-/issues/7"

run_test "gitlab-no-ci-server-host-fails-closed" 1 "CI_SERVER_HOST is not set" \
  FULLSEND_FORGE=gitlab \
  ORIGINATING_URL="https://gitlab.example.com/group/project/-/issues/7"

run_test "gitlab-invalid-ci-server-host-fails" 1 "CI_SERVER_HOST contains invalid characters" \
  FULLSEND_FORGE=gitlab CI_SERVER_HOST="gitlab.example.com/evil" \
  ORIGINATING_URL="https://gitlab.example.com/group/project/-/issues/7"

# --- Jira tracker ---

run_test "jira-missing-fullsend-dir-fails" 1 "FULLSEND_DIR must be set when FULLSEND_TRACKER=jira" \
  FULLSEND_TRACKER=jira JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-pr-url-with-fullsend-dir" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

# Client-credentials runs never mint on the host: the CLI mints for itself,
# and a forge-originated pre-retro makes no Jira call at all. run_test fails
# on any curl invocation, so a token exchange would be caught here.
run_test "jira-client-credentials-pre-retro-no-mint" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
  FULLSEND_JIRA_CLIENT_ID="client-id" FULLSEND_JIRA_CLIENT_SECRET="client-secret" \
  RETRO_JIRA_PROJECT="PROJ" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-issue-url" 0 "Retro target: https://test.atlassian.net/browse/PROJ-123" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test "jira-token-masked" 0 "::add-mask::secret-jira-token" \
  GITHUB_ACTIONS=true \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="secret-jira-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test_unbound_forge_tokens "jira-origin-gha-no-forge-token" 0 "::add-mask::secret-jira-token" \
  GITHUB_ACTIONS=true \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="secret-jira-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test_unbound_forge_tokens "jira-origin-gha-gitlab-forge-no-token" 0 "::add-mask::secret-jira-token" \
  GITHUB_ACTIONS=true FULLSEND_FORGE=gitlab \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="secret-jira-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test "jira-token-not-masked-without-gha" 0 "Retro target: https://test.atlassian.net/browse/PROJ-123" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="secret-jira-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
if grep -qF "::add-mask::secret-jira-token" "${OUT}" 2>/dev/null; then
  echo "FAIL: jira-token-not-masked-without-gha — token masked when GITHUB_ACTIONS is unset"
  FAILURES=$((FAILURES + 1))
fi

# Without FULLSEND_TRACKER=jira there is no Jira lookup: a Jira URL is not a
# GitHub URL, and the CLI is never asked about it.
run_test "jira-url-without-jira-tracker-fails" 1 "does not match expected pattern" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
if grep -qF 'fullsend issues get' "${FULLSEND_LOG}"; then
  echo "FAIL: jira-url-without-jira-tracker-no-read — a Jira URL was read without FULLSEND_TRACKER=jira"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-url-without-jira-tracker-no-read"
fi

# The URL is forwarded to the CLI whole, with the CLI's own site selection:
# retro extracts no key and sends none. The CLI resolves the issue, so a
# custom-domain browse URL needs no change here.
run_test "jira-url-forwarded-whole" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  FULLSEND_MOCK_JIRA_BASE="https://jira.example.com" \
  ORIGINATING_URL="https://jira.example.com/browse/PROJ-123"
if grep -qF -- "--from-url https://jira.example.com/browse/PROJ-123 " "${FULLSEND_LOG}" \
  && grep -qF -- "--fullsend-dir ${TMPDIR}/dot-fullsend" "${FULLSEND_LOG}" \
  && ! grep -F 'fullsend issues get' "${FULLSEND_LOG}" | grep -qE -- '--(project|number) '; then
  echo "PASS: jira-url-forwarded-whole-call"
else
  echo "FAIL: jira-url-forwarded-whole-call — issues get was not called with the whole URL and --fullsend-dir alone"
  cat "${FULLSEND_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

# The CLI owns instance validation: a URL on another site is refused by the CLI
# (exit 12, no request), the run fails closed, and no context file is written.
# Retro compares the host with no setting of its own (JIRA_BASE_URL is unset).
run_test "jira-instance-mismatch-refused-by-cli" 1 "not on the Jira instance configured under FULLSEND_DIR" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://evil.example/browse/PROJ-123"
if grep -qF -- "--from-url https://evil.example/browse/PROJ-123" "${FULLSEND_LOG}" && [[ ! -e "${JIRA_CONTEXT_FILE}" ]]; then
  echo "PASS: jira-instance-mismatch-asked-the-cli-no-file"
else
  echo "FAIL: jira-instance-mismatch-asked-the-cli-no-file — the CLI was not the one to refuse the URL, or a context file was written"
  cat "${FULLSEND_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi

# A URL the CLI cannot resolve fails the run closed with the CLI's answer
# deciding, not a shape check of retro's own.
run_test "jira-unresolvable-url-fails-closed" 1 "failed to fetch the Jira issue at ORIGINATING_URL" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET=fail \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# The Jira connection in FULLSEND_DIR's resolved configuration selects the
# site, so JIRA_BASE_URL is neither required nor compared with anything: an
# unset one passes, and a stale one is ignored.
run_test "jira-no-base-url-needed" 0 "Retro target: https://test.atlassian.net/browse/PROJ-123" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test "jira-stale-base-url-ignored" 0 "Retro target: https://test.atlassian.net/browse/PROJ-123" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  JIRA_BASE_URL="https://other.atlassian.net" RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# RETRO_JIRA_MAX_PAGES is used in bash arithmetic, so anything outside a
# plain positive integer is refused: 0 would make every duplicate search
# incomplete, and a non-numeric value would be evaluated as arithmetic.
run_test "jira-zero-max-pages-fails" 1 "RETRO_JIRA_MAX_PAGES must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" RETRO_JIRA_MAX_PAGES=0 \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-nonnumeric-max-pages-fails" 1 "RETRO_JIRA_MAX_PAGES must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" "RETRO_JIRA_MAX_PAGES=x[1]" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-invalid-context-max-bytes-fails" 1 "RETRO_JIRA_CONTEXT_MAX_BYTES must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" "RETRO_JIRA_CONTEXT_MAX_BYTES=abc" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-invalid-context-max-pages-fails" 1 "RETRO_JIRA_CONTEXT_MAX_PAGES must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" "RETRO_JIRA_CONTEXT_MAX_PAGES=0" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-invalid-context-comment-chars-fails" 1 "RETRO_JIRA_CONTEXT_COMMENT_CHARS must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" "RETRO_JIRA_CONTEXT_COMMENT_CHARS=-5" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-invalid-context-description-chars-fails" 1 "RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS must be a positive integer" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" "RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS=invalid" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

run_test "jira-summary-only-forge-no-credentials" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira RETRO_MODE="summary_only" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

# --- Jira-originated host-side context file ---
#
# The context file is the only Jira data the sandbox gets, and it carries
# untrusted issue text, so its content and its failure modes are asserted
# here rather than left to the mocked happy path above.

# check_context NAME JQ_FILTER EXPECTED — assert the written context file.
check_context() {
  local test_name="$1" filter="$2" expected="$3" actual=""
  actual=$(jq -r "${filter}" "${JIRA_CONTEXT_FILE}" 2>/dev/null) || actual=""
  if [[ "${actual}" == "${expected}" ]]; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name} — expected '${filter}' = '${expected}', got '${actual}'"
    cat "${JIRA_CONTEXT_FILE}" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}

check_context_contains() {
  local test_name="$1" pattern="$2"
  if grep -qF -- "${pattern}" "${JIRA_CONTEXT_FILE}" 2>/dev/null; then
    echo "PASS: ${test_name}"
  else
    echo "FAIL: ${test_name} — expected '${pattern}' in the context file"
    cat "${JIRA_CONTEXT_FILE}" 2>/dev/null || true
    FAILURES=$((FAILURES + 1))
  fi
}

# The harness mounts ${RETRO_JIRA_CONTEXT_FILE}, so a Jira-originated run
# without it would mount nothing and analyze blind. Fail closed instead.
run_test "jira-context-file-unset-fails" 1 "RETRO_JIRA_CONTEXT_FILE must be set for a Jira-originated retro" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# The mount takes a host path, so a relative value must be refused rather than
# written under the working directory and mounted from somewhere else.
run_test "jira-context-relative-path-fails" 1 "RETRO_JIRA_CONTEXT_FILE must be an absolute path" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="jira-origin.json" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# An unreadable issue fails the run: a retrospective must not analyze a work
# item it cannot see.
run_test "jira-context-issue-read-fails-closed" 1 "failed to fetch the Jira issue at ORIGINATING_URL" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET=fail \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# A Jira HTTP 403 (CLI exit 12) names the permission to grant.
run_test "jira-context-read-denied-fails-closed" 1 "Jira refused the read with HTTP 403 (the Jira credential needs the Browse Projects permission" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET=denied \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

run_test "jira-context-malformed-read-fails-closed" 1 "fullsend issues get returned a malformed response" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET=malformed \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# A CLI without the bounded read is refused with an upgrade message before any
# read, instead of failing on an unknown flag.
run_test "jira-context-old-cli-fails-closed" 1 "installed fullsend does not support 'issues get --from-url'" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET_HELP=old \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
if grep -F 'fullsend issues get' "${FULLSEND_LOG}" | grep -qvF -- '--help'; then
  echo "FAIL: jira-context-old-cli-no-read — the issue was read with an unsupported CLI"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-context-old-cli-no-read"
fi

# A CLI with the bounded read but without --from-url (before fullsend#10442)
# fails with an upgrade message naming fullsend#10442. It never falls back to a
# key-based read: that call would skip the CLI's instance check, and the mock
# exits 3 and the log would show it.
run_test "jira-context-cli-without-from-url-fails-closed" 1 "upgrade to a fullsend build that includes fullsend#10442" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET_HELP=no-from-url \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
if grep -F 'fullsend issues get' "${FULLSEND_LOG}" | grep -qvF -- '--help'; then
  echo "FAIL: jira-context-no-from-url-no-fallback — an older CLI was called for the issue instead of failing"
  cat "${FULLSEND_LOG}"
  FAILURES=$((FAILURES + 1))
elif [[ -e "${JIRA_CONTEXT_FILE}" ]]; then
  echo "FAIL: jira-context-no-from-url-no-fallback — a context file was written with an older CLI"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-context-no-from-url-no-fallback"
fi

# The context carries the key, project and URL the CLI returned, whatever the
# CLI canonicalized them to, not values retro parsed from ORIGINATING_URL.
run_test "jira-context-uses-cli-url" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  FULLSEND_MOCK_GET_URL="https://test.atlassian.net/browse/PROJ-123?canonical=1" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-cli-url" ".issue.url" "https://test.atlassian.net/browse/PROJ-123?canonical=1"
check_context "jira-context-cli-key-project" '"\(.issue.key) \(.issue.project)"' "PROJ-123 PROJ"
if grep -qF "Jira issue context for PROJ-123 written" "${OUT}"; then
  echo "PASS: jira-context-cli-key-logged"
else
  echo "FAIL: jira-context-cli-key-logged — the CLI-returned key is not in the log"
  FAILURES=$((FAILURES + 1))
fi

# A response with no issue key or URL is refused, and no context file is
# written.
rm -f "${JIRA_CONTEXT_FILE}"
run_test "jira-context-no-key-or-url-fails-closed" 1 "returned a malformed response for ORIGINATING_URL (no issue key or URL)" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET=nokey \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
if [[ -e "${JIRA_CONTEXT_FILE}" ]]; then
  echo "FAIL: jira-context-no-key-no-file — context file written without an issue key"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-context-no-key-no-file"
fi

# Complete list, no truncation; every context field comes from the CLI.
run_test "jira-context-written" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-key" ".issue.key" "PROJ-123"
check_context "jira-context-url" ".issue.url" "https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-summary" ".issue.summary" "Test issue"
check_context "jira-context-description" ".issue.description" "Test description"
check_context "jira-context-status-type-project" '"\(.issue.status) \(.issue.issue_type) \(.issue.project)"' "Open Task PROJ"
check_context "jira-context-people" '"\(.issue.reporter) \(.issue.assignee)"' "Reporter Assignee"
check_context "jira-context-dates" '"\(.issue.created) \(.issue.updated)"' "2026-11-19T00:00:00.000+0000 2026-11-21T00:00:00.000+0000"
check_context "jira-context-parent" ".issue.parent" "PROJ-1"
check_context "jira-context-links" '.issue.links | map("\(.type):\(.key)") | join(",")' "Blocks:PROJ-9"
check_context "jira-context-labels" '.issue.labels | join(",")' "test"
check_context "jira-context-comment" '"\(.comments[0].id) \(.comments[0].author) \(.comments[0].created) \(.comments[0].body)"' \
  "1 User 2026-11-20T00:00:00.000+0000 Test comment"
check_context "jira-context-comments-not-truncated" ".comments_truncated" "false"
check_context "jira-context-description-not-truncated" ".issue.description_truncated" "false"
if grep -qF -- "fullsend issues get --tracker jira --from-url https://test.atlassian.net/browse/PROJ-123 --max-comments 1000 --max-body-chars 20000 --max-comment-chars 4000 --fullsend-dir ${TMPDIR}/dot-fullsend" "${FULLSEND_LOG}"; then
  echo "PASS: jira-context-cli-call"
else
  echo "FAIL: jira-context-cli-call — issues get not called with the whole URL, bounds and config"
  cat "${FULLSEND_LOG}" 2>/dev/null || true
  FAILURES=$((FAILURES + 1))
fi
if grep -qF "token=test-token email=unset" "${FULLSEND_ENV_LOG}" && ! grep -qF "test-token" "${FULLSEND_LOG}"; then
  echo "PASS: jira-context-token-in-env-only"
else
  echo "FAIL: jira-context-token-in-env-only — the CLI did not get the token through its environment alone"
  FAILURES=$((FAILURES + 1))
fi

# A long description is clipped by the CLI to RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS,
# keeps its Markdown, and is marked.
run_test "jira-context-long-description" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET_LONG=1 \
  RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS=100 \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context_contains "jira-context-markdown-heading" "## Requirement"
check_context "jira-context-description-clipped" ".issue.description_truncated" "true"
check_context_contains "jira-context-description-clip-marker" "(truncated)"

# An individual comment body over RETRO_JIRA_CONTEXT_COMMENT_CHARS is clipped
# and marked, without claiming the comment list itself is incomplete.
run_test "jira-context-comment-clipped" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" RETRO_JIRA_CONTEXT_COMMENT_CHARS=5 \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context_contains "jira-context-comment-clip-marker" "(truncated)"
check_context "jira-context-comment-clip-not-list-truncation" ".comments_truncated" "false"

# Over RETRO_JIRA_CONTEXT_MAX_BYTES the oldest comments are dropped and the file
# says so, so the agent reports the gap instead of trusting a partial list.
run_test "jira-context-byte-cap-truncated" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" RETRO_JIRA_CONTEXT_MAX_BYTES=64 \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-byte-cap-drops-comments" ".comments | length" "0"
check_context "jira-context-byte-cap-flag" ".comments_truncated" "true"

# RETRO_JIRA_CONTEXT_MAX_PAGES bounds the comments kept, in pages of 100: the
# CLI keeps the newest ones (still oldest first) and the file says the list is
# incomplete.
run_test "jira-context-comment-cap-truncated" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" RETRO_JIRA_CONTEXT_MAX_PAGES=1 \
  FULLSEND_MOCK_GET_COMMENTS=150 \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-comment-cap-flag" ".comments_truncated" "true"
check_context "jira-context-comment-cap-keeps-newest" '"\(.comments | length) \(.comments[0].id) \(.comments[-1].id)"' "100 51 150"

# A listing the tracker's cap stopped is incomplete too, even with every
# comment it returned kept.
run_test "jira-context-incomplete-listing-truncated" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" FULLSEND_MOCK_GET_INCOMPLETE=1 \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"
check_context "jira-context-incomplete-listing-flag" ".comments_truncated" "true"

# A reused host keeps the context file between runs, and the harness uploads it
# on every retro run. A forge-originated run must not leave an earlier Jira
# issue's text where the mount will find it.
printf '{"source":"jira","issue":{"key":"OLD-1"}}' > "${JIRA_CONTEXT_FILE}"
run_test "jira-context-stale-removed-on-forge-run" 0 "Pre-retro validation complete." \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${JIRA_CONTEXT_FILE}" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"
if [[ -e "${JIRA_CONTEXT_FILE}" ]]; then
  echo "FAIL: jira-context-stale-removed-on-forge-run — stale context file left in place"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-context-stale-file-gone"
fi

# A write that cannot put the file in place must fail the run. The caller reads
# the write through `if !`, which turns errexit off for the whole function, so a
# silent mkdir/mv failure would report success and leave the optional mount
# empty — the agent would then run without the issue text.
: > "${TMPDIR}/context-parent-is-a-file"
run_test "jira-context-unwritable-path-fails" 1 "cannot create the directory for RETRO_JIRA_CONTEXT_FILE" \
  FULLSEND_TRACKER=jira FULLSEND_DIR="${TMPDIR}/dot-fullsend" JIRA_TOKEN="test-token" \
  RETRO_JIRA_PROJECT="PROJ" \
  RETRO_JIRA_CONTEXT_FILE="${TMPDIR}/context-parent-is-a-file/context.json" \
  ORIGINATING_URL="https://test.atlassian.net/browse/PROJ-123"

# RETRO_MODE is validated before the tracker library acts on it, so a typo is
# rejected with its own message instead of a missing-credential error.
run_test "jira-invalid-retro-mode-fails" 1 "RETRO_MODE must be 'all', 'summary_only', or 'issues_only'" \
  FULLSEND_TRACKER=jira RETRO_MODE="summary-only" \
  ORIGINATING_URL="https://github.com/test-org/test-repo/pull/42"

# --- Summary ---

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
