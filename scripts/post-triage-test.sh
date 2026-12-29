#!/usr/bin/env bash
# post-triage-test.sh — Test post-triage.sh with fixture JSON inputs.
#
# Uses a mock gh command to capture calls without hitting GitHub.
# Run from the repo root: bash scripts/post-triage-test.sh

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
POST_SCRIPT="$(resolve_agent_script post-triage "${SCRIPT_DIR}")"
FAILURES=0

# Create a temp directory for test fixtures and mock state.
TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

# Mock gh: record all calls to a log file.
GH_LOG="${TMPDIR}/gh-calls.log"
FULLSEND_ENV_LOG="${TMPDIR}/fullsend-env.log"
FULLSEND_HELP_LOG="${TMPDIR}/fullsend-help.log"
: > "${FULLSEND_HELP_LOG}"
MOCK_ISSUE_LABELS_FILE="${TMPDIR}/mock-issue-labels"
MOCK_ISSUE_LABELS_FAIL="${TMPDIR}/mock-issue-labels-fail"
MOCK_ISSUE_LABELS_PERSIST="${TMPDIR}/mock-issue-labels-persist"
MOCK_ISSUE_LABELS_READS="${TMPDIR}/mock-issue-labels-reads"
: > "${MOCK_ISSUE_LABELS_FILE}"
MOCK_BIN="${TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"
cat > "${MOCK_BIN}/gh" <<MOCKEOF
#!/usr/bin/env bash
# Capture stdin when --body-file - is used.
if echo "\$*" | grep -q -- "--body-file -"; then
  BODY=\$(cat)
  echo "gh \$* <<BODY:\${BODY}:BODY>>" >> "${GH_LOG}"
else
  echo "gh \$*" >> "${GH_LOG}"
fi
MOCKEOF
chmod +x "${MOCK_BIN}/gh"

# Mock fullsend. Every call is logged to GH_LOG. `issues add-label`,
# `remove-label` and `create` also log a canonical line that tests match:
#   fullsend-label-add <project>#<number> [<label>]
#   fullsend-label-remove <project>#<number> [<label>]
#   fullsend-create <project> --title <title> --body <body>
# The create body is read from stdin (--body -) and appended to CLI_BODY_LOG.
# Policy switches:
#   - a project whose name starts with "disallowed" (any case) is refused
#     with exit 12, like a destination outside allowed_targets;
#   - labels listed in MOCK_CLI_DENY_LABELS (one per line) are refused with
#     exit 12;
#   - `add-label --only-if-exists` exits 13 for a label not listed in
#     MOCK_CLI_KNOWN_LABELS (the tracker's label catalog), and fails like the
#     CLI when combined with --color or --description;
#   - MOCK_CLI_LABEL_FAIL makes every label change fail with exit 1, and
#     MOCK_JIRA_FAIL_LABEL_REMOVE (env) every removal. MOCK_JIRA_READ_ONLY
#     rejects label edits after the move has closed the source.
#   - MOCK_CLI_CREATE_FAIL makes creates fail with exit 1;
#     MOCK_CLI_CREATE_NO_URL (env) returns a result without a URL;
#   - mock-dispatch-fail-remaining fails the first N ready-for-triage adds;
#   - MOCK_ISSUE_LABELS_PERSIST appends added labels to MOCK_ISSUE_LABELS_FILE;
#   - MOCK_FULLSEND_FAIL (env) fails comment posting;
#   - `issues move` logs "fullsend-move <source> -> <target>", refuses a
#     "disallowed*" target with exit 12, fails with exit 1 under
#     MOCK_CLI_MOVE_FAIL (env), and returns no dest_url under
#     MOCK_CLI_MOVE_NO_URL (env). MOCK_CLI_MOVE_URL overrides the returned
#     link. A Jira source read can also be refused (MOCK_CLI_MOVE_DENY_SOURCE).
#   - MOCK_CLI_TRANSITION_FAIL (env) fails `issues transition`.
# `issues get` returns the issue's labels (skip-label check, #2076) from
# MOCK_ISSUE_LABELS_FILE, one per line, and fails when MOCK_ISSUE_LABELS_FAIL
# exists.
# `issues list-components`, `get`, `add-component` and `remove-component`
# model Jira components: the issue's components are listed in
# MOCK_CLI_ISSUE_COMPONENTS (one per line). Changes log a canonical line:
#   fullsend-component-add <project>#<number> [<component>]
#   fullsend-component-remove <project>#<number> [<component>]
# Component switches:
#   - any tracker but jira exits 14 (unsupported) without a request;
#   - MOCK_JIRA_FAIL_COMPONENTS (env) fails the components read (`get`);
#   - MOCK_CLI_COMPONENT_DENY (env) refuses changes with exit 12, and
#     MOCK_CLI_COMPONENT_FAIL (env) fails them with exit 1;
#   - MOCK_CLI_COMPONENTS_PERSIST (env) writes changes back to
#     MOCK_CLI_ISSUE_COMPONENTS.
# The environment the CLI reads (Jira credentials and the source repository)
# is recorded in FULLSEND_ENV_LOG.
CLI_BODY_LOG="${TMPDIR}/cli-create-bodies.log"
MOCK_CLI_DENY_LABELS="${TMPDIR}/mock-cli-deny-labels"
MOCK_CLI_LABEL_FAIL="${TMPDIR}/mock-cli-label-fail"
MOCK_CLI_CREATE_FAIL="${TMPDIR}/mock-cli-create-fail"
MOCK_CLI_KNOWN_LABELS="${TMPDIR}/mock-cli-known-labels"
printf '%s\n' "area/api" "area/cli" "priority/high" "component/parser" "enhancement" "bug" "documentation" "pr-open" "needs-design" "skip-triage" "ready-for-triage" > "${MOCK_CLI_KNOWN_LABELS}"
MOCK_CLI_ISSUE_COMPONENTS="${TMPDIR}/mock-cli-issue-components"
printf '%s\n' "existing-component" > "${MOCK_CLI_ISSUE_COMPONENTS}"
cat > "${MOCK_BIN}/fullsend" <<MOCKEOF
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "issues transition" && "\${3:-}" == "--help" ]]; then
  echo "fullsend \$*" >> "${FULLSEND_HELP_LOG}"
  case "\${MOCK_FULLSEND_TRANSITION_NO_HELP:-}" in
    cobra-parent)
      # Real Cobra behavior on fullsend <= v0.56.0: exits 0 and prints parent
      # "fullsend issues [command]" help when "transition" is unknown.
      printf 'Usage:\n  fullsend issues [command]\n\nAvailable Commands:\n  post-comment Post a comment\n'
      exit 0
      ;;
    "")
      printf 'Usage:\n  fullsend issues transition [flags]\n\nFlags:\n      --state string        Semantic lifecycle state\n      --transition string   Exact Jira transition name\n'
      exit 0
      ;;
    *)
      echo 'Error: unknown command "transition" for "fullsend issues"' >&2
      exit 1
      ;;
  esac
fi
echo "token=\${FULLSEND_JIRA_TOKEN-unset} email=\${FULLSEND_JIRA_EMAIL-unset} client-id=\${FULLSEND_JIRA_CLIENT_ID-unset} client-secret=\${FULLSEND_JIRA_CLIENT_SECRET:+set} source-github=\${GITHUB_REPOSITORY-unset} source-gitlab=\${CI_PROJECT_PATH-unset}" >> "${FULLSEND_ENV_LOG}"
TRACKER="" PROJECT="" NUMBER="" LABEL="" COMPONENT="" TITLE="" BODY="" PREV=""
SOURCE="" TARGET=""
ONLY_IF_EXISTS=false HAS_LABEL_META=false
for arg in "\$@"; do
  case "\${PREV}" in
    --tracker) TRACKER="\${arg}" ;;
    --project) PROJECT="\${arg}" ;;
    --source) SOURCE="\${arg}" ;;
    --target) TARGET="\${arg}" ;;
    --number) NUMBER="\${arg}" ;;
    --label) LABEL="\${arg}" ;;
    --component) COMPONENT="\${arg}" ;;
    --title) TITLE="\${arg}" ;;
    --body|--result) [[ "\${arg}" == "-" ]] && BODY=\$(cat) ;;
  esac
  case "\${arg}" in
    --only-if-exists) ONLY_IF_EXISTS=true ;;
    --color|--description) HAS_LABEL_META=true ;;
  esac
  PREV="\${arg}"
done
deny_project() {
  [[ "\$(printf '%s' "\${PROJECT}" | tr '[:upper:]' '[:lower:]')" == disallowed* ]]
}
if [[ "\$1" == "issues" ]] && [[ "\$2" == "add-label" || "\$2" == "remove-label" ]]; then
  echo "fullsend \$*" >> "${GH_LOG}"
  echo "fullsend-label-\${2%-label} \${PROJECT}#\${NUMBER} [\${LABEL}]" >> "${GH_LOG}"
  if deny_project || grep -qxF -- "\${LABEL}" "${MOCK_CLI_DENY_LABELS}" 2>/dev/null; then
    echo "Error: \${PROJECT} is not allowed: add it to tracker.\${TRACKER}.allowed_targets" >&2
    exit 12
  fi
  if [[ "\${ONLY_IF_EXISTS}" == "true" ]]; then
    if [[ "\${HAS_LABEL_META}" == "true" ]]; then
      echo "Error: --only-if-exists cannot be combined with --color or --description" >&2
      exit 1
    fi
    if ! grep -qxF -- "\${LABEL}" "${MOCK_CLI_KNOWN_LABELS}"; then
      echo "label \${LABEL} does not exist; issue left unchanged" >&2
      exit 13
    fi
  fi
  if [[ -n "\${MOCK_JIRA_READ_ONLY:-}" ]] && grep -q '^fullsend-move ' "${GH_LOG}"; then
    echo "Error: closed issue is read-only" >&2
    exit 1
  fi
  if [[ -f "${MOCK_CLI_LABEL_FAIL}" ]] || [[ "\$2" == "remove-label" && -n "\${MOCK_JIRA_FAIL_LABEL_REMOVE:-}" ]]; then
    echo "Error: \$2 \${LABEL}: API returned 500" >&2
    exit 1
  fi
  FAIL_FILE="${TMPDIR}/mock-dispatch-fail-remaining"
  if [[ "\${LABEL}" == "fs:triage:ready" ]] && [[ -f "\${FAIL_FILE}" ]]; then
    remaining=\$(cat "\${FAIL_FILE}")
    if [[ "\${remaining}" -gt 0 ]]; then
      echo \$((remaining - 1)) > "\${FAIL_FILE}"
      echo "Error: add label: API returned 422" >&2
      exit 1
    fi
  fi
  if [[ "\$2" == "add-label" ]] && [[ -f "${MOCK_ISSUE_LABELS_PERSIST}" ]]; then
    echo "\${LABEL}" >> "${MOCK_ISSUE_LABELS_FILE}"
  fi
  exit 0
fi
if [[ "\$1" == "issues" ]] && [[ "\$2" == "create" ]]; then
  echo "fullsend \$*" >> "${GH_LOG}"
  echo "fullsend-create \${PROJECT} --title \${TITLE} --body \${BODY}" >> "${GH_LOG}"
  printf '%s\n' "\${BODY}" >> "${CLI_BODY_LOG}"
  if deny_project; then
    echo "Error: \${PROJECT} is not allowed: add it to tracker.\${TRACKER}.allowed_targets" >&2
    exit 12
  fi
  if [[ -f "${MOCK_CLI_CREATE_FAIL}" ]]; then
    echo "Error: creating issue: API returned 500" >&2
    exit 1
  fi
  if [[ -n "\${MOCK_CLI_CREATE_NO_URL:-}" ]]; then
    echo '{"number":999}'
    exit 0
  fi
  case "\${TRACKER}" in
    gitlab) echo '{"number":999,"url":"https://gitlab.com/mock-group/mock-project/-/issues/999"}' ;;
    jira) echo "{\"number\":999,\"key\":\"\${PROJECT}-999\",\"url\":\"https://test.atlassian.net/browse/\${PROJECT}-999\"}" ;;
    *) echo '{"number":999,"url":"https://github.com/mock-org/mock-repo/issues/999"}' ;;
  esac
  exit 0
fi
if [[ "\$1" == "issues" ]] && [[ "\$2" == "move" ]]; then
  echo "fullsend \$*" >> "${GH_LOG}"
  echo "fullsend-move \${SOURCE} -> \${TARGET}" >> "${GH_LOG}"
  PROJECT="\${TARGET}"
  if [[ "\${TRACKER}" == jira && -n "\${MOCK_CLI_MOVE_DENY_SOURCE:-}" ]]; then
    echo "Error: Jira refused to read \${SOURCE}: HTTP 403" >&2
    exit 12
  fi
  if deny_project; then
    echo "Error: \${TARGET} is not allowed: add it to tracker.\${TRACKER}.allowed_targets" >&2
    exit 12
  fi
  if [[ -n "\${MOCK_CLI_MOVE_FAIL:-}" ]]; then
    echo "Error: closing source issue: API returned 500" >&2
    exit 1
  fi
  if [[ -n "\${MOCK_CLI_MOVE_NO_URL:-}" ]]; then
    echo '{"dest_number":7,"method":"close-and-recreate"}'
    exit 0
  fi
  case "\${TRACKER}" in
    gitlab) DEST_URL="https://gitlab.com/\${TARGET}/-/issues/7" ;;
    jira) DEST_URL="https://test.atlassian.net/browse/\${TARGET}-7" ;;
    *) DEST_URL="https://github.com/\${TARGET}/issues/7" ;;
  esac
  jq -cn --arg s "\${SOURCE%#*}" --arg d "\${TARGET}" --arg u "\${MOCK_CLI_MOVE_URL:-\${DEST_URL}}" \
    '{source_project:\$s,source_number:42,dest_project:\$d,dest_number:7,dest_url:\$u,method:"close-and-recreate"}'
  exit 0
fi
if [[ "\$1" == "issues" ]] && [[ "\$2" == "list-components" || "\$2" == "add-component" || "\$2" == "remove-component" ]]; then
  echo "fullsend \$*" >> "${GH_LOG}"
  if [[ "\${TRACKER}" != "jira" ]]; then
    echo "Error: issue components are not supported by --tracker \${TRACKER} (only jira has components)" >&2
    exit 14
  fi
  if [[ "\$2" == "list-components" ]]; then
    echo '[{"id":"10000","name":"backend"},{"id":"10001","name":"existing-component"}]'
    exit 0
  fi
  echo "fullsend-component-\${2%-component} \${PROJECT}#\${NUMBER} [\${COMPONENT}]" >> "${GH_LOG}"
  if [[ -n "\${MOCK_CLI_COMPONENT_DENY:-}" ]]; then
    echo "Error: Jira refused to \${2%-component} component \${COMPONENT}: HTTP 403" >&2
    exit 12
  fi
  if [[ -n "\${MOCK_CLI_COMPONENT_FAIL:-}" ]]; then
    echo "Error: \$2 \${COMPONENT}: API returned 500" >&2
    exit 1
  fi
  if [[ -n "\${MOCK_CLI_COMPONENTS_PERSIST:-}" ]]; then
    if [[ "\$2" == "add-component" ]]; then
      grep -qxF -- "\${COMPONENT}" "${MOCK_CLI_ISSUE_COMPONENTS}" || echo "\${COMPONENT}" >> "${MOCK_CLI_ISSUE_COMPONENTS}"
    else
      { grep -vxF -- "\${COMPONENT}" "${MOCK_CLI_ISSUE_COMPONENTS}" || true; } > "${MOCK_CLI_ISSUE_COMPONENTS}.new"
      mv "${MOCK_CLI_ISSUE_COMPONENTS}.new" "${MOCK_CLI_ISSUE_COMPONENTS}"
    fi
  fi
  exit 0
fi
if [[ "\$1" == "issues" ]] && [[ "\$2" == "get" ]]; then
  echo "fullsend \$*" >> "${GH_LOG}"
  if [[ -n "\${MOCK_JIRA_FAIL_COMPONENTS:-}" ]] || [[ -f "${MOCK_ISSUE_LABELS_FAIL}" ]]; then
    echo "Error: reading issue: API returned 500" >&2
    exit 1
  fi
  # MOCK_LATE_LABEL_READ_FAIL=true lets the first read succeed and fails the rest.
  if [[ "\${MOCK_LATE_LABEL_READ_FAIL:-}" == "true" ]]; then
    reads=\$(cat "${MOCK_ISSUE_LABELS_READS}" 2>/dev/null || echo 0)
    echo \$((reads + 1)) > "${MOCK_ISSUE_LABELS_READS}"
    if [[ \${reads} -ge 1 ]]; then
      echo "Error: reading issue: API returned 500" >&2
      exit 1
    fi
  fi
  jq -cn --rawfile c "${MOCK_CLI_ISSUE_COMPONENTS}" --rawfile l "${MOCK_ISSUE_LABELS_FILE}" --argjson n "\${NUMBER}" \
    '{number:\$n,title:"t",body:"",labels:(\$l | split("\n") | map(select(length > 0))),comments:[],issue_type:"Bug",components:(\$c | split("\n") | map(select(length > 0)))}'
  exit 0
fi
if [[ -n "\${BODY}" ]]; then
  echo "fullsend \$* <<BODY:\${BODY}:BODY>>" >> "${GH_LOG}"
else
  echo "fullsend \$*" >> "${GH_LOG}"
fi
if [[ -n "\${MOCK_FULLSEND_FAIL:-}" ]]; then
  echo "Error: Jira API returned 401" >&2
  exit 1
fi
if [[ "\$2" == "transition" ]] && [[ -n "\${MOCK_CLI_TRANSITION_FAIL:-}" ]]; then
  echo "Error: transitioning issue: API returned 403" >&2
  exit 1
fi
MOCKEOF
chmod +x "${MOCK_BIN}/fullsend"

export PATH="${MOCK_BIN}:${PATH}"
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
export GH_TOKEN="fake-token"
export FULLSEND_TRACKER="github"
# Harness defaults — post-triage.sh expects these from the harness env.
export TRIAGE_AUTO_CODE="on"
export TRIAGE_AUTO_CODE_CATEGORIES="bug,documentation,performance"

# The CLI reads allowed_targets from the config checkout in GITHUB_WORKSPACE
# (passed as --fullsend-dir); the post-script itself never parses it.
WORKSPACE="${TMPDIR}/workspace"
mkdir -p "${WORKSPACE}"
printf 'version: "1"\n' > "${WORKSPACE}/config.yaml"
export GITHUB_WORKSPACE="${WORKSPACE}"

run_test() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"

  # Create iteration output structure.
  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"

  # Clear gh call log.
  : > "${GH_LOG}"

  # Run the post-script.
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

  if ! grep -qF -- "${expected_pattern}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — expected gh call pattern '${expected_pattern}' not found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_test_stdout() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# --- Test cases ---

run_test "insufficient-uses-plain-comment" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "insufficient-posts-comment-and-labels" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:needs-info]"

run_test "insufficient-removes-blocked-label" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "insufficient-removes-pr-open-label" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

# A stale "triaged" label from a prior re-triage must be cleared on every
# terminal action, not just "sufficient" — the removal happens once before
# the action dispatch (see #1754 review feedback).
run_test "insufficient-clears-stale-triaged-label" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend-label-remove test-org/test-repo#42 [triaged]"

run_test "sufficient-posts-summary-and-labels" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash"},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

run_test "sufficient-bug-gets-fs:code:ready" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash"},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

run_test "sufficient-bug-gets-bug-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash"},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/bug]"

# A stale "triaged" label from a prior re-triage (e.g. TRIAGE_AUTO_CODE was
# "off" at the time) must be cleared even when this run auto-promotes to
# ready-to-code, or the issue ends up with both labels simultaneously.
run_test "sufficient-clears-stale-triaged-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash"},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-remove test-org/test-repo#42 [triaged]"

run_test "sufficient-feature-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"

run_test "sufficient-feature-gets-feature-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/feature]"

run_test "sufficient-other-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Misc","severity":"low","category":"other","problem":"Misc","root_cause_hypothesis":"Unclear","reproduction_steps":["step 1"],"environment":"Linux","impact":"Some","recommended_fix":"Investigate","proposed_test_case":"test_misc"},"comment":"## Triage Summary\n\nMisc."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"

run_test "sufficient-performance-gets-fs:code:ready" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Slow query","severity":"medium","category":"performance","problem":"Slow","root_cause_hypothesis":"Missing index","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add index","proposed_test_case":"test_query_speed"},"comment":"## Triage Summary\n\nThis is a performance issue."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

run_test "sufficient-documentation-gets-fs:code:ready" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs"},"comment":"## Triage Summary\n\nThis is a documentation issue."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

run_test "sufficient-documentation-gets-documentation-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs"},"comment":"## Triage Summary\n\nThis is a documentation issue."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/documentation]"

run_test "sufficient-with-empty-info-gaps-passes" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash","information_gaps":[]},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

run_test "sufficient-with-info-gaps-fails" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash","information_gaps":["What label naming convention to use?"]},"comment":"## Triage Summary\n\nThis is ready."}' \
  "" \
  "true"

run_test "sufficient-removes-blocked-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash","information_gaps":[]},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "sufficient-removes-needs-info-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash","information_gaps":[]},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "sufficient-removes-pr-open-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash","information_gaps":[]},"comment":"## Triage Summary\n\nThis is ready."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "duplicate-labels" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:duplicate]"

run_test "duplicate-removes-blocked-label" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "duplicate-removes-pr-open-label" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "duplicate-closes-issue" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "gh issue close 42 --repo test-org/test-repo --reason duplicate"

run_test "duplicate-self-reference-fails" \
  '{"action":"duplicate","reasoning":"same issue","duplicate_of":42,"comment":"Duplicate of itself."}' \
  "" \
  "true"

run_test "prerequisites-posts-comment-and-labels" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]},"comment":"This issue is blocked on an upstream dependency."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "prerequisites-applies-blocked-label" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]},"comment":"This issue is blocked on an upstream dependency."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:blocked]"

run_test "prerequisites-removes-pr-open-label" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]},"comment":"This issue is blocked on an upstream dependency."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "prerequisites-missing-comment-fails" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]}}' \
  "" \
  "true"

run_test "prerequisites-creates-allowed-issue" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"allowed-org/allowed-repo","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "fullsend-create allowed-org/allowed-repo --title Need X --body We need X for downstream."

run_test_stdout "prerequisites-skips-disallowed-target" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"disallowed-org/other-repo","title":"Need Y","body":"We need Y."}]},"comment":"Blocked on upstream work."}' \
  "::warning::Did not create issue in 'disallowed-org/other-repo' — destination not allowed"

# Verify prerequisites handler works without GITHUB_WORKSPACE set (local execution).
# Temporarily unset GITHUB_WORKSPACE to exercise the :-/tmp fallback guard (#2458).
# The script must not crash with an unbound variable error under set -u.
unset GITHUB_WORKSPACE
run_test "prerequisites-no-github-workspace-fallback" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]},"comment":"This issue is blocked on an upstream dependency."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"
export GITHUB_WORKSPACE="${WORKSPACE}"

run_test "in-progress-posts-sticky-comment" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-in-progress -->"

run_test "in-progress-applies-pr-open-label" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:pr-open]"

run_test "in-progress-removes-blocked-label" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "in-progress-removes-ready-to-code-label" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend-label-remove test-org/test-repo#42 [ready-to-code]"

run_test "in-progress-removes-needs-info-label" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "in-progress-appends-pr-links" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "Addressed by:"

run_test "in-progress-multiple-prs-both-linked" \
  '{"action":"in-progress","reasoning":"PR #50 and #51 together fix the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"},{"url":"https://github.com/test-org/test-repo/pull/51"}],"comment":"Open PRs are already addressing this issue."}' \
  "- https://github.com/test-org/test-repo/pull/50"

run_test "in-progress-multiple-prs-second-linked" \
  '{"action":"in-progress","reasoning":"PR #50 and #51 together fix the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"},{"url":"https://github.com/test-org/test-repo/pull/51"}],"comment":"Open PRs are already addressing this issue."}' \
  "- https://github.com/test-org/test-repo/pull/51"

run_test "in-progress-creates-pr-open-label" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend issues add-label --tracker github --project test-org/test-repo --number 42 --label fs:code:pr-open --description An open PR already addresses this issue --color D4C5F9"

run_test "in-progress-missing-comment-fails" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}]}' \
  "" \
  "true"

run_test "in-progress-empty-pull-requests-fails" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[],"comment":"An open PR is already addressing this issue."}' \
  "" \
  "true"

run_test "in-progress-missing-pull-requests-fails" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","comment":"An open PR is already addressing this issue."}' \
  "" \
  "true"

run_test "in-progress-malformed-pull-requests-fails" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":["https://github.com/test-org/test-repo/pull/50"],"comment":"An open PR is already addressing this issue."}' \
  "" \
  "true"

run_test "in-progress-null-url-fails" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":null}],"comment":"An open PR is already addressing this issue."}' \
  "" \
  "true"

run_test_stdout "in-progress-warns-on-dropped-prerequisites" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"prerequisites":{"existing":[{"url":"https://github.com/other-org/other-repo/issues/99"}],"create":[]},"comment":"An open PR is already addressing this issue."}' \
  "::warning::Ignoring 'prerequisites' on an 'in-progress' result"

run_test_stdout "in-progress-control-label-refused" \
  '{"action":"in-progress","reasoning":"PR #50 fixes the reported bug","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue.","label_actions":{"reason":"Tried to set pr-open label.","actions":[{"action":"add","label":"pr-open"}]}}' \
  "::warning::Refused to add control label 'pr-open' -- control labels are managed by the triage pipeline"

run_test "question-posts-comment" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the repository docs, Python 4 is not currently supported.\n\nDid this answer your question, or would you like to open a feature request for Python 4 support?"}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "question-applies-question-label" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the repository docs, Python 4 is not currently supported.\n\nDid this answer your question, or would you like to open a feature request for Python 4 support?"}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:question]"

run_test "question-removes-blocked-label" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the repository docs, Python 4 is not currently supported."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "question-removes-needs-info-label" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the repository docs, Python 4 is not currently supported."}' \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "question-removes-pr-open-label" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the repository docs, Python 4 is not currently supported."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "question-missing-comment-fails" \
  '{"action":"question","reasoning":"issue is asking a question"}' \
  "" \
  "true"

run_test "not-planned-posts-comment" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope for the project goals. See docs/scope.md for more details."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "not-planned-applies-label" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope for the project goals."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:not-planned]"

run_test "not-planned-removes-blocked-label" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "not-planned-removes-needs-info-label" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "not-planned-removes-pr-open-label" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "not-planned-closes-issue" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope for the project goals."}' \
  "gh issue close 42 --repo test-org/test-repo --reason not planned"

run_test "not-planned-missing-comment-fails" \
  '{"action":"not-planned","reasoning":"out of scope"}' \
  "" \
  "true"

run_test "completed-posts-comment" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done. Child issues #1, #2, and #3 are closed."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "completed-applies-label" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:completed]"

run_test "completed-removes-blocked-label" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "completed-removes-needs-info-label" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "completed-removes-pr-open-label" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "completed-closes-issue" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "gh issue close 42 --repo test-org/test-repo --reason completed"

run_test "completed-missing-comment-fails" \
  '{"action":"completed","reasoning":"all child issues are closed"}' \
  "" \
  "true"

run_test_stdout "question-control-label-refused" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Answer here.","label_actions":{"reason":"Tried to set question label.","actions":[{"action":"add","label":"question"}]}}' \
  "::warning::Refused to add control label 'question' -- control labels are managed by the triage pipeline"

run_test "unknown-action-fails" \
  '{"action":"not_a_bug","reasoning":"working as intended","comment":"This is working as intended."}' \
  "" \
  "true"

run_test "missing-json-fails" \
  "" \
  "" \
  "true"

run_test "invalid-json-fails" \
  "this is not json" \
  "" \
  "true"

run_test "label-actions-applied" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"API crash matches area/api label.","actions":[{"action":"add","label":"area/api"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [area/api]"

run_test_stdout "label-actions-control-label-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Tried to set control label.","actions":[{"action":"add","label":"ready-to-code"}]}}' \
  "::warning::Refused to add control label 'ready-to-code' -- control labels are managed by the triage pipeline"

run_test_stdout "label-actions-feature-control-label-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Tried to set feature label.","actions":[{"action":"add","label":"feature"}]}}' \
  "::warning::Refused to add control label 'feature' -- control labels are managed by the triage pipeline"

run_test_stdout "label-actions-not-planned-control-label-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Tried to set not-planned label.","actions":[{"action":"add","label":"not-planned"}]}}' \
  "::warning::Refused to add control label 'not-planned' -- control labels are managed by the triage pipeline"

run_test_stdout "label-actions-completed-control-label-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Tried to set completed label.","actions":[{"action":"add","label":"completed"}]}}' \
  "::warning::Refused to add control label 'completed' -- control labels are managed by the triage pipeline"

# ready-for-triage dispatches triage, so the agent adding it to the issue it
# is triaging would start its own next run (#2082).
run_test_stdout "label-actions-ready-for-triage-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Re-run triage.","actions":[{"action":"add","label":"ready-for-triage"}]}}' \
  "::warning::Refused to add control label 'ready-for-triage' -- control labels are managed by the triage pipeline"

# A remove of ready-for-triage is refused too, like every control label.
run_test_stdout "label-actions-ready-for-triage-remove-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Clear the trigger.","actions":[{"action":"remove","label":"ready-for-triage"}]}}' \
  "::warning::Refused to remove control label 'ready-for-triage' -- control labels are managed by the triage pipeline"

run_test "label-actions-absent-still-posts-comment" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-agent -->"

run_test "label-actions-with-insufficient" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?","label_actions":{"reason":"Component label applies regardless of triage outcome.","actions":[{"action":"add","label":"component/parser"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [component/parser]"

run_test "label-actions-reason-appended-to-comment" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"API crash matches area/api label.","actions":[{"action":"add","label":"area/api"}]}}' \
  "API crash matches area/api label."

run_test "label-actions-remove" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Stale area label removed.","actions":[{"action":"remove","label":"area/cli"}]}}' \
  "fullsend-label-remove test-org/test-repo#42 [area/cli]"

run_test "label-actions-multiple-add" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Multiple labels apply.","actions":[{"action":"add","label":"area/api"},{"action":"add","label":"priority/high"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [area/api]"

run_test "label-actions-multiple-second-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Multiple labels apply.","actions":[{"action":"add","label":"area/api"},{"action":"add","label":"priority/high"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [priority/high]"

run_test_stdout "label-actions-nonexistent-label-skipped" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Agent recommended a label that does not exist.","actions":[{"action":"add","label":"nonexistent-label"}]}}' \
  "::warning::Skipping label 'nonexistent-label' -- does not exist in repo (will not auto-create)"

run_test_stdout "label-actions-invalid-characters-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Injection attempt.","actions":[{"action":"add","label":"label;injection"}]}}' \
  "::warning::Refused label 'label;injection' -- contains invalid characters"

# Verify that when all label actions are refused, the reason is NOT appended to the comment.
# We check that the fullsend call does NOT contain "Labels:" in the body.
run_test_no_pattern() {
  local test_name="$1"
  local json_content="$2"
  local forbidden_pattern="$3"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if grep -qF -- "${forbidden_pattern}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — forbidden pattern '${forbidden_pattern}' was found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# The refused ready-for-triage add makes no label call (#2082).
run_test_no_pattern "label-actions-ready-for-triage-not-applied" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Re-run triage.","actions":[{"action":"add","label":"ready-for-triage"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [ready-for-triage]"

run_test_no_pattern "label-actions-all-refused-no-reason" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Should not appear.","actions":[{"action":"add","label":"ready-to-code"}]}}' \
  "Should not appear."

# Re-categorization must clear stale category labels from a prior triage run,
# since label_actions cannot remove control labels (#1725). The current
# category's own label must not be removed.
CATEGORY_BUG_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash on save","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_save_crash"},"comment":"## Triage Summary\n\nThis is ready."}'
CATEGORY_DOCS_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs"},"comment":"## Triage Summary\n\nThis is a documentation issue."}'
CATEGORY_FEATURE_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature.","label_actions":{"reason":"Reporter asked for bug label removal.","actions":[{"action":"remove","label":"bug"},{"action":"add","label":"feature"}]}}'
CATEGORY_PERF_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Slow query","severity":"medium","category":"performance","problem":"Slow","root_cause_hypothesis":"Missing index","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add index","proposed_test_case":"test_query_speed"},"comment":"## Triage Summary\n\nThis is a performance issue."}'
CATEGORY_OTHER_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Misc","severity":"low","category":"other","problem":"Misc","root_cause_hypothesis":"Unclear","reproduction_steps":["step 1"],"environment":"Linux","impact":"Some","recommended_fix":"Investigate","proposed_test_case":"test_misc"},"comment":"## Triage Summary\n\nMisc."}'
CATEGORY_LABEL_DELETE="fullsend-label-remove test-org/test-repo#42"

for pair in "bug:${CATEGORY_BUG_FIXTURE}" "documentation:${CATEGORY_DOCS_FIXTURE}" "feature:${CATEGORY_FEATURE_FIXTURE}" "performance:${CATEGORY_PERF_FIXTURE}" "other:${CATEGORY_OTHER_FIXTURE}"; do
  category="${pair%%:*}"
  fixture="${pair#*:}"
  for label in bug documentation feature; do
    if [[ "${label}" == "${category}" ]]; then
      run_test_no_pattern "sufficient-${category}-keeps-${label}-label" \
        "${fixture}" \
        "${CATEGORY_LABEL_DELETE} [fs:triage:category/${label}]"
    else
      run_test "sufficient-${category}-clears-stale-${label}-label" \
        "${fixture}" \
        "${CATEGORY_LABEL_DELETE} [fs:triage:category/${label}]"
    fi
  done
  for label in bug documentation feature question duplicate; do
    run_test_no_pattern "sufficient-${category}-preserves-bare-${label}" \
      "${fixture}" "${CATEGORY_LABEL_DELETE} [${label}]"
  done
done

# Canonical spellings participate in the same cleanup, without changing #1725.
for stale in documentation feature; do
  run_test "canonical-stale-${stale}-category-cleaned" "${CATEGORY_BUG_FIXTURE}" \
    "fullsend-label-remove test-org/test-repo#42 [fs:triage:category/${stale}]"
done
run_test "canonical-triaged-state-cleaned" "${CATEGORY_BUG_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [fs:triage:triaged]"
run_test "canonical-blocked-state-cleaned" "${CATEGORY_BUG_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [fs:triage:blocked]"
run_test "canonical-writer-emits-category" "${CATEGORY_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/bug]"

for guarded_label in 'fs:future:state' 'FS:Fix:Opt-In' 'skip-triage' ' ready-to-code' 'ready-to-code ' 'triage::run'; do
  for guarded_action in add remove; do
    fixture=$(jq -c --arg label "${guarded_label}" --arg action "${guarded_action}" \
      '.label_actions = {reason: "Untrusted recommendation", actions: [{action: $action, label: $label}]}' <<< "${CATEGORY_BUG_FIXTURE}")
    run_test_stdout "guard-${guarded_action}-${guarded_label//[ :]/_}" "${fixture}" "::warning::Refused"
    if grep -qF -- "fullsend-label-${guarded_action} test-org/test-repo#42 [${guarded_label}]" "${GH_LOG}"; then
      echo "FAIL: untrusted ${guarded_action} reached the labels API: ${guarded_label}"
      FAILURES=$((FAILURES + 1))
    fi
  done
done

# The control-label guard still refuses agent label_actions on category labels;
# the post-script performs the cleanup itself.
run_test_stdout "sufficient-feature-label-actions-remove-bug-still-refused" \
  "${CATEGORY_FEATURE_FIXTURE}" \
  "::warning::Refused to remove control label 'bug' -- control labels are managed by the triage pipeline"

# run_test_label_order verifies that a pattern appears AFTER another pattern
# in the gh call log (i.e., ordering of API calls).
run_test_label_order() {
  local test_name="$1"
  local json_content="$2"
  local before_pattern="$3"
  local after_pattern="$4"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local before_line after_line
  before_line=$(grep -nF -- "${before_pattern}" "${GH_LOG}" | head -1 | cut -d: -f1)
  after_line=$(grep -nF -- "${after_pattern}" "${GH_LOG}" | head -1 | cut -d: -f1)

  if [[ -z "${before_line}" ]]; then
    echo "FAIL: ${test_name} — before pattern '${before_pattern}' not found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -z "${after_line}" ]]; then
    echo "FAIL: ${test_name} — after pattern '${after_pattern}' not found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ "${before_line}" -ge "${after_line}" ]]; then
    echo "FAIL: ${test_name} — '${before_pattern}' (line ${before_line}) should appear before '${after_pattern}' (line ${after_line})"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Verify ready-to-code is applied AFTER informational labels from label_actions
# to prevent the ready-to-code webhook event from being superseded (#1752).
run_test_label_order "ready-to-code-applied-after-label-actions" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Component label.","actions":[{"action":"add","label":"area/api"},{"action":"add","label":"priority/high"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [priority/high" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready"

# Verify ready-to-code is still applied when there are no label_actions.
run_test "ready-to-code-applied-without-label-actions" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

# Verify label-category consistency guard strips contradicting labels (#39).
run_test_stdout "label-category-contradiction-stripped" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs"},"comment":"## Triage Summary\n\nDocs issue.","label_actions":{"reason":"Reclassifying to enhancement.","actions":[{"action":"add","label":"enhancement"}]}}' \
  "::warning::Stripping label 'enhancement' from label_actions — contradicts triage_summary.category 'documentation'"

# Verify non-contradicting labels pass through the consistency guard.
run_test "label-category-consistent-passes" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Area label applies.","actions":[{"action":"add","label":"area/api"}]}}' \
  "fullsend-label-add test-org/test-repo#42 [area/api]"

# ---------------------------------------------------------------------------
# FULLSEND_VALIDATED_ITERATION_DIR tests
# Verify that when FULLSEND_VALIDATED_ITERATION_DIR is set, the script reads
# from that directory instead of scanning iteration-*/output.
# ---------------------------------------------------------------------------

# Minimal sufficient fixture for validated-dir tests.
VALIDATED_DIR_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}'

run_validated_dir_test() {
  local test_name="$1"
  local validated_dir_file="$2"   # "agent-result.json", "result.json", or "none"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  local validated_dir="${run_dir}/validated-output"
  mkdir -p "${validated_dir}"

  # Place the fixture in the validated dir under the specified filename.
  if [[ "${validated_dir_file}" != "none" ]]; then
    echo "${VALIDATED_DIR_FIXTURE}" > "${validated_dir}/${validated_dir_file}"
  fi

  # Also place a DIFFERENT result in iteration-2 to verify it's NOT used
  # when the validated dir is set.
  mkdir -p "${run_dir}/iteration-2/output"
  echo '{"action":"not_a_bug","reasoning":"wrong","comment":"Should not be used."}' \
    > "${run_dir}/iteration-2/output/agent-result.json"

  : > "${GH_LOG}"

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
    echo "PASS: ${test_name} (expected failure)"
    return
  fi

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout '${expected_pattern}' not found"
    echo "Actual stdout:"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Validated dir has agent-result.json → used
run_validated_dir_test "validated-dir-expected-filename" \
  "agent-result.json" \
  "Reading triage result from: ${TMPDIR}/run-validated-dir-expected-filename/validated-output/agent-result.json"

# Validated dir has only result.json → used as fallback
run_validated_dir_test "validated-dir-fallback-filename" \
  "result.json" \
  "Reading triage result from: ${TMPDIR}/run-validated-dir-fallback-filename/validated-output/result.json"

# Validated dir has neither filename → fails closed
run_validated_dir_test "validated-dir-neither-filename" \
  "none" \
  "" \
  "true"

# --- Workflow change detection tests (#325) ---

# Bug with requires_workflow_changes=true should get triaged instead of ready-to-code.
run_test "workflow-changes-bug-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix CI caching step","severity":"high","category":"bug","problem":"CI cache miss","root_cause_hypothesis":"Missing cache key","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Update workflow","proposed_test_case":"test_cache","requires_workflow_changes":true},"comment":"## Triage Summary\n\nThis requires workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"

# Bug with requires_workflow_changes=true should NOT get ready-to-code.
run_test_no_pattern "workflow-changes-bug-no-ready-to-code" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix CI caching step","severity":"high","category":"bug","problem":"CI cache miss","root_cause_hypothesis":"Missing cache key","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Update workflow","proposed_test_case":"test_cache","requires_workflow_changes":true},"comment":"## Triage Summary\n\nThis requires workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready"

# Documentation with requires_workflow_changes=true should get triaged instead of ready-to-code.
run_test "workflow-changes-documentation-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update CI docs","severity":"low","category":"documentation","problem":"Outdated CI docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update workflow and docs","proposed_test_case":"test_docs","requires_workflow_changes":true},"comment":"## Triage Summary\n\nThis requires workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"

# Performance with requires_workflow_changes=true should get triaged instead of ready-to-code.
run_test "workflow-changes-performance-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Speed up CI","severity":"medium","category":"performance","problem":"Slow CI","root_cause_hypothesis":"No parallelism","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add parallel steps","proposed_test_case":"test_speed","requires_workflow_changes":true},"comment":"## Triage Summary\n\nThis requires workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"

# Bug without requires_workflow_changes still gets ready-to-code (regression guard).
run_test "no-workflow-flag-bug-still-gets-ready-to-code" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

# Bug with requires_workflow_changes=false still gets ready-to-code.
run_test "workflow-false-bug-gets-ready-to-code" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash","requires_workflow_changes":false},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

# Workflow changes warning appears in stdout.
run_test_stdout "workflow-changes-warning-emitted" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix CI caching","severity":"high","category":"bug","problem":"CI cache miss","root_cause_hypothesis":"Missing cache key","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Update workflow","proposed_test_case":"test_cache","requires_workflow_changes":true},"comment":"## Triage Summary\n\nThis requires workflow changes."}' \
  "::warning::Triage detected workflow file changes required (#325)"

# --- TRIAGE_AUTO_CODE configuration tests (#1754) ---

# Helper: run_test with extra env vars. Accepts a 5th arg: newline-separated
# KEY=VALUE pairs exported into the post-script subshell (values may contain
# spaces).
run_test_with_env() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"
  local extra_env="$5"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    # shellcheck disable=SC2163  # exporting KEY=VALUE, not the var "kv"
    while IFS= read -r kv; do [[ -n "$kv" ]] && export "$kv"; done <<< "$extra_env"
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

  if ! grep -qF -- "${expected_pattern}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — expected gh call pattern '${expected_pattern}' not found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_test_unset_env() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local vars_to_unset="$4"
  local extra_env="${5:-}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    for var in ${vars_to_unset}; do unset "${var}"; done
    # shellcheck disable=SC2163  # exporting KEY=VALUE, not the var "kv"
    while IFS= read -r kv; do [[ -n "$kv" ]] && export "$kv"; done <<< "$extra_env"
    bash "${POST_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_pattern}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — expected gh call pattern '${expected_pattern}' not found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_test_stdout_with_env() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"
  local extra_env="$4"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    # shellcheck disable=SC2163  # exporting KEY=VALUE, not the var "kv"
    while IFS= read -r kv; do [[ -n "$kv" ]] && export "$kv"; done <<< "$extra_env"
    bash "${POST_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_test_no_pattern_with_env() {
  local test_name="$1"
  local json_content="$2"
  local forbidden_pattern="$3"
  local extra_env="$4"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"

  local exit_code=0
  (
    cd "${run_dir}"
    # shellcheck disable=SC2163  # exporting KEY=VALUE, not the var "kv"
    while IFS= read -r kv; do [[ -n "$kv" ]] && export "$kv"; done <<< "$extra_env"
    bash "${POST_SCRIPT}"
  ) > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if grep -qF -- "${forbidden_pattern}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — forbidden pattern '${forbidden_pattern}' was found"
    echo "Actual calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Shared fixture: sufficient bug.
AUTO_CODE_BUG_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}'

# Shared fixture: sufficient documentation.
AUTO_CODE_DOCS_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs"},"comment":"## Triage Summary\n\nDocs issue."}'

# Shared fixture: sufficient performance.
AUTO_CODE_PERF_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Slow query","severity":"medium","category":"performance","problem":"Slow","root_cause_hypothesis":"Missing index","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add index","proposed_test_case":"test_speed"},"comment":"## Triage Summary\n\nPerformance issue."}'

# Shared fixture: sufficient feature.
AUTO_CODE_FEATURE_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nFeature request."}'

# Default (unset): with TRIAGE_AUTO_CODE_CATEGORIES also genuinely unset,
# bug gets triaged rather than ready-to-code. TRIAGE_AUTO_CODE_CATEGORIES has
# no in-script default -- an absent/unset value means an empty allowlist, so
# nothing auto-promotes even under the ${TRIAGE_AUTO_CODE:-on} fallback.
run_test_unset_env "auto-code-default-categories-unset-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "TRIAGE_AUTO_CODE TRIAGE_AUTO_CODE_CATEGORIES"

# TRIAGE_AUTO_CODE=on: bug gets ready-to-code (explicit on).
run_test_with_env "auto-code-on-bug-gets-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=on"

run_test "auto-code-footer-explains-label-trigger" \
 "${AUTO_CODE_BUG_FIXTURE}" 'The `fs:code:ready` label was applied and a code agent was dispatched'

run_test "auto-code-footer-warns-about-restarting" \
  "${AUTO_CODE_BUG_FIXTURE}" 'This can cancel the current code run.'

run_test_no_pattern "auto-code-footer-omits-manual-start" \
  "${AUTO_CODE_BUG_FIXTURE}" '- `/fs-code`'

run_test_with_env "manual-code-footer-keeps-start-command" \
  "${AUTO_CODE_BUG_FIXTURE}" '- `/fs-code`' "false" "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: bug gets triaged instead of ready-to-code.
run_test_with_env "auto-code-off-bug-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: bug does NOT get ready-to-code.
run_test_no_pattern_with_env "auto-code-off-bug-no-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: documentation gets triaged instead of ready-to-code.
run_test_with_env "auto-code-off-docs-gets-triaged" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: performance gets triaged instead of ready-to-code.
run_test_with_env "auto-code-off-perf-gets-triaged" \
  "${AUTO_CODE_PERF_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: feature still gets triaged (unchanged behavior).
run_test_with_env "auto-code-off-feature-gets-triaged" \
  "${AUTO_CODE_FEATURE_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: bug still gets the bug category label.
run_test_with_env "auto-code-off-bug-still-gets-bug-label" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/bug]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=off: documentation still gets the documentation label.
run_test_with_env "auto-code-off-docs-still-gets-docs-label" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/documentation]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=on with TRIAGE_AUTO_CODE_CATEGORIES genuinely unset: no
# in-script default to fall back to, so the category list is empty and bug
# gets triaged rather than ready-to-code. Locks in that the var is required
# for auto-promotion to happen at all.
run_test_unset_env "auto-code-on-categories-unset-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "TRIAGE_AUTO_CODE_CATEGORIES" \
  "TRIAGE_AUTO_CODE=on"

# TRIAGE_AUTO_CODE=on with only bug: bug gets ready-to-code.
run_test_with_env "auto-code-on-bug-only-bug-gets-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug'

# TRIAGE_AUTO_CODE=on with only bug: documentation gets triaged.
run_test_with_env "auto-code-on-bug-only-docs-gets-triaged" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug'

# TRIAGE_AUTO_CODE=on with only bug: docs does NOT get ready-to-code.
run_test_no_pattern_with_env "auto-code-on-bug-only-docs-no-ready-to-code" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug'

# TRIAGE_AUTO_CODE=on with only documentation: performance gets triaged.
run_test_with_env "auto-code-on-docs-only-perf-gets-triaged" \
  "${AUTO_CODE_PERF_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=documentation'

# TRIAGE_AUTO_CODE=on with bug,documentation: both get ready-to-code.
run_test_with_env "auto-code-on-bug-docs-bug-gets-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug,documentation'

run_test_with_env "auto-code-on-bug-docs-docs-gets-ready-to-code" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug,documentation'

# TRIAGE_AUTO_CODE=garbage: unrecognized value falls back to "on" but warns.
run_test_stdout_with_env "auto-code-unrecognized-value-warns" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "::warning::Unrecognized TRIAGE_AUTO_CODE value 'garbage' — falling back to 'on'" \
  "TRIAGE_AUTO_CODE=garbage"

# TRIAGE_AUTO_CODE=garbage: unrecognized value still gets ready-to-code (fallback behavior).
run_test_with_env "auto-code-unrecognized-value-still-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=garbage"

# TRIAGE_AUTO_CODE=on with uppercase category name: still matches (case-insensitive).
run_test_with_env "auto-code-on-uppercase-still-matches" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=Bug,Documentation'

# TRIAGE_AUTO_CODE=off with workflow-changes: still triaged (both guards agree).
run_test_with_env "auto-code-off-with-workflow-changes-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix CI","severity":"high","category":"bug","problem":"CI broken","root_cause_hypothesis":"Missing step","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Update workflow","proposed_test_case":"test_ci","requires_workflow_changes":true},"comment":"## Triage Summary\n\nNeeds workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

# TRIAGE_AUTO_CODE=on: feature still gets feature+triaged (unchanged).
run_test_with_env "auto-code-on-feature-gets-feature-label" \
  "${AUTO_CODE_FEATURE_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/feature]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug'

# TRIAGE_AUTO_CODE=on with explicit empty categories: promotes nothing.
run_test_with_env "auto-code-on-empty-string-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES='

# TRIAGE_AUTO_CODE=on with whitespace in categories: still matches.
# Uses documentation fixture (not bug) to verify multi-item matching actually
# works — bug would match even a truncated list.
run_test_with_env "auto-code-on-whitespace-tolerant" \
  "${AUTO_CODE_DOCS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  $'TRIAGE_AUTO_CODE=on\nTRIAGE_AUTO_CODE_CATEGORIES=bug, documentation, performance'

# --- TRIAGE_AUTO_CODE discretionary mode and aliases (#1250) ---

# Shared fixtures with an explicit promote_to_ready_to_code field.
AUTO_CODE_BUG_PROMOTE_TRUE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash","promote_to_ready_to_code":true},"comment":"## Triage Summary\n\nReady."}'
AUTO_CODE_BUG_PROMOTE_FALSE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash","promote_to_ready_to_code":false},"comment":"## Triage Summary\n\nReady."}'
AUTO_CODE_DOCS_PROMOTE_TRUE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Update docs","severity":"low","category":"documentation","problem":"Outdated docs","root_cause_hypothesis":"Not updated","reproduction_steps":["step 1"],"environment":"Linux","impact":"Contributors","recommended_fix":"Update README","proposed_test_case":"test_docs","promote_to_ready_to_code":true},"comment":"## Triage Summary\n\nDocs issue."}'
AUTO_CODE_FEATURE_PROMOTE_TRUE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode","promote_to_ready_to_code":true},"comment":"## Triage Summary\n\nFeature request."}'

# always is an alias of on: bug still gets ready-to-code.
run_test_with_env "auto-code-always-bug-gets-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=always"

# never is an alias of off: bug gets triaged.
run_test_with_env "auto-code-never-bug-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=never"

run_test_no_pattern_with_env "auto-code-never-bug-no-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=never"

# discretionary + promote true: eligible bug gets ready-to-code.
run_test_with_env "auto-code-discretionary-promote-true-gets-ready-to-code" \
  "${AUTO_CODE_BUG_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary + promote false: eligible bug is withheld (triaged).
run_test_with_env "auto-code-discretionary-promote-false-gets-triaged" \
  "${AUTO_CODE_BUG_PROMOTE_FALSE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

run_test_no_pattern_with_env "auto-code-discretionary-promote-false-no-ready-to-code" \
  "${AUTO_CODE_BUG_PROMOTE_FALSE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary withhold still applies the category label.
run_test_with_env "auto-code-discretionary-promote-false-still-gets-bug-label" \
  "${AUTO_CODE_BUG_PROMOTE_FALSE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:category/bug]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary + field absent: fail closed (triaged), do not promote.
run_test_with_env "auto-code-discretionary-field-absent-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

run_test_no_pattern_with_env "auto-code-discretionary-field-absent-no-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary + promote true: documentation (eligible) still promotes.
run_test_with_env "auto-code-discretionary-docs-promote-true-gets-ready-to-code" \
  "${AUTO_CODE_DOCS_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary + promote true cannot bypass the category allowlist.
run_test_with_env "auto-code-discretionary-feature-promote-true-gets-triaged" \
  "${AUTO_CODE_FEATURE_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

run_test_no_pattern_with_env "auto-code-discretionary-feature-promote-true-no-ready-to-code" \
  "${AUTO_CODE_FEATURE_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=discretionary"

# Legacy on/off ignore the new field, whether it is present or absent (#681).
run_test_with_env "auto-code-on-ignores-promote-false" \
  "${AUTO_CODE_BUG_PROMOTE_FALSE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=on"

run_test_with_env "auto-code-off-ignores-promote-true" \
  "${AUTO_CODE_BUG_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=off"

run_test_no_pattern_with_env "auto-code-off-ignores-promote-true-no-ready-to-code" \
  "${AUTO_CODE_BUG_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_AUTO_CODE=off"

run_test_with_env "auto-code-always-field-absent-gets-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=always"

# discretionary + promote true still respects the workflow-change guard.
run_test_with_env "auto-code-discretionary-promote-true-workflow-changes-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix CI","severity":"high","category":"bug","problem":"CI broken","root_cause_hypothesis":"Missing step","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Update workflow","proposed_test_case":"test_ci","requires_workflow_changes":true,"promote_to_ready_to_code":true},"comment":"## Triage Summary\n\nNeeds workflow changes."}' \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_AUTO_CODE=discretionary"

# discretionary with categories unset: empty allowlist, so withhold even if
# the agent asked to promote. Exercises the genuine unset path (#681).
run_test_unset_env "auto-code-discretionary-categories-unset-gets-triaged" \
  "${AUTO_CODE_BUG_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "TRIAGE_AUTO_CODE_CATEGORIES" \
  "TRIAGE_AUTO_CODE=discretionary"

# Case-insensitive mode names.
run_test_with_env "auto-code-discretionary-uppercase-promote-true" \
  "${AUTO_CODE_BUG_PROMOTE_TRUE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_AUTO_CODE=DISCRETIONARY"

# --- Skip labels never promote to ready-to-code (#2076) ---
# A human /fs-triage can triage an issue that carries skip-triage or a label
# in TRIAGE_SKIP_LABELS, but post-triage must not promote it. The mock
# `fullsend issues get` reports the issue labels from MOCK_ISSUE_LABELS_FILE.

printf '%s\n' "kind/bug" "skip-triage" > "${MOCK_ISSUE_LABELS_FILE}"
run_test "skip-label-bug-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"
run_test_no_pattern "skip-label-bug-no-fs:code:ready" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready"
run_test_stdout "skip-label-bug-logs-notice" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "Issue carries skip label 'skip-triage' — not promoting to fs:code:ready"

printf '%s\n' "needs-design" > "${MOCK_ISSUE_LABELS_FILE}"
for skip_state in 'fs:triage:skip' $'skip-triage\nfs:triage:skip'; do
  printf '%s\n' "${skip_state}" > "${MOCK_ISSUE_LABELS_FILE}"
  run_test_no_pattern "canonical-or-mixed-skip-prevents-promotion" \
    "${AUTO_CODE_BUG_FIXTURE}" "fullsend-label-add test-org/test-repo#42 [fs:code:ready"
done
printf '%s\n' "needs-design" > "${MOCK_ISSUE_LABELS_FILE}"
run_test_no_pattern_with_env "configured-skip-label-bug-no-ready-to-code" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_SKIP_LABELS=needs-design"
run_test "unconfigured-label-bug-gets-fs:code:ready" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]"

# With three skip labels the notice still names the first only.
printf '%s\n' "needs-design" "on-hold" "fs:triage:skip" > "${MOCK_ISSUE_LABELS_FILE}"
run_test_stdout_with_env "three-skip-labels-bug-logs-first" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "Issue carries skip label 'needs-design' — not promoting to fs:code:ready" \
  "TRIAGE_SKIP_LABELS=needs-design,on-hold"

# Labels that cannot be read withhold promotion.
touch "${MOCK_ISSUE_LABELS_FAIL}"
run_test "skip-label-read-failure-gets-triaged" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]"
run_test_no_pattern "skip-label-read-failure-no-fs:code:ready" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready"
rm -f "${MOCK_ISSUE_LABELS_FAIL}"
: > "${MOCK_ISSUE_LABELS_FILE}"

# A skip label added through label_actions in the same result also withholds
# promotion: the deferred ready-to-code label re-checks the labels (#2076).
SKIP_VIA_LABEL_ACTIONS_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Needs a design first.","actions":[{"action":"add","label":"needs-design"}]}}'
touch "${MOCK_ISSUE_LABELS_PERSIST}"
run_test_no_pattern_with_env "label-actions-skip-label-no-ready-to-code" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "TRIAGE_SKIP_LABELS=needs-design"
: > "${MOCK_ISSUE_LABELS_FILE}"
run_test_with_env "label-actions-skip-label-gets-triaged" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" \
  "TRIAGE_SKIP_LABELS=needs-design"
: > "${MOCK_ISSUE_LABELS_FILE}"
run_test_with_env "label-actions-non-skip-label-gets-ready-to-code" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" \
  "false" \
  "TRIAGE_SKIP_LABELS=other-label"
rm -f "${MOCK_ISSUE_LABELS_PERSIST}"
: > "${MOCK_ISSUE_LABELS_FILE}"

# A read failure after contextual labels were applied also uses the canonical
# fallback state and never emits a queue request.
rm -f "${MOCK_ISSUE_LABELS_READS}"
run_test_with_env "late-label-read-failure-gets-canonical-triaged" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#42 [fs:triage:triaged]" \
  "false" "MOCK_LATE_LABEL_READ_FAIL=true"
rm -f "${MOCK_ISSUE_LABELS_READS}"
run_test_no_pattern_with_env "late-label-read-failure-no-code-queue" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" "fullsend-label-add test-org/test-repo#42 [fs:code:ready" \
  "MOCK_LATE_LABEL_READ_FAIL=true"
rm -f "${MOCK_ISSUE_LABELS_READS}"

# --- Split action tests (#756) ---

SPLIT_FIXTURE='{"action":"split","reasoning":"issue bundles independent concerns","sub_issues":[{"title":"Fix crash on save","body":"The save handler crashes when input is empty."},{"title":"Update error messages","body":"Error messages are outdated and reference old API."}],"comment":"This issue covers two independent problems that should be tracked separately."}'

run_test "split-posts-comment" \
  "${SPLIT_FIXTURE}" \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"

run_test "split-creates-first-sub-issue" \
  "${SPLIT_FIXTURE}" \
  "fullsend-create test-org/test-repo --title Fix crash on save --body The save handler crashes when input is empty."

run_test "split-creates-second-sub-issue" \
  "${SPLIT_FIXTURE}" \
  "fullsend-create test-org/test-repo --title Update error messages --body Error messages are outdated and reference old API."

run_test "split-closes-original" \
  "${SPLIT_FIXTURE}" \
  "gh issue close 42 --repo test-org/test-repo --reason completed"

run_test "split-appends-sub-issue-links" \
  "${SPLIT_FIXTURE}" \
  "Split into:"

# Only a Jira split comment says what the label on each sub-issue does
# (#2527; the GitLab and Jira tests are below).
SPLIT_JIRA_NOTE='Where labels that triage adds can start triage (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the `fs:triage:ready` label that triage adds to a new issue starts triage there within a few minutes and comes off the issue as the run starts. If a new issue still has the label 30 minutes later and triage has not commented on it, remove the label and add it again.'
run_test_no_pattern "split-comment-has-no-jira-triage-note" \
  "${SPLIT_FIXTURE}" \
  "${SPLIT_JIRA_NOTE}"

run_test "split-removes-blocked-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [blocked]"

run_test "split-removes-needs-info-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [needs-info]"

run_test "split-removes-ready-to-code-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [ready-to-code]"

run_test "split-removes-pr-open-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [pr-open]"

run_test "split-clears-stale-triaged-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-remove test-org/test-repo#42 [triaged]"

run_test "split-missing-comment-fails" \
  '{"action":"split","reasoning":"bundles independent concerns","sub_issues":[{"title":"A","body":"a"},{"title":"B","body":"b"}]}' \
  "" \
  "true"

run_test "split-fewer-than-two-sub-issues-fails" \
  '{"action":"split","reasoning":"bundles independent concerns","sub_issues":[{"title":"Only one","body":"single item"}],"comment":"Split."}' \
  "" \
  "true"

run_test "split-three-sub-issues" \
  '{"action":"split","reasoning":"bundles three concerns","sub_issues":[{"title":"A","body":"a"},{"title":"B","body":"b"},{"title":"C","body":"c"}],"comment":"Three independent items."}' \
  "fullsend-create test-org/test-repo --title C --body c"

# Cross-repo split: sub-issue targeting an allowed repo should be created there.
run_test "split-creates-allowed-cross-repo-issue" \
  '{"action":"split","reasoning":"spans repos","sub_issues":[{"title":"Local fix","body":"Fix here."},{"repo":"allowed-org/allowed-repo","title":"Upstream fix","body":"Fix upstream."}],"comment":"Split across repos."}' \
  "fullsend-create allowed-org/allowed-repo --title Upstream fix --body Fix upstream."

# Cross-repo split: triage dispatch must label the issue in the create's
# target repo with the number the CLI returned, not a repo re-derived by
# parsing the created-issue URL (the mock always returns a fixed
# mock-org/mock-repo URL regardless of --project, so this fails if dispatch
# trusts that parse instead of the target).
run_test "split-dispatches-triage-to-target-repo-not-parsed-url" \
  '{"action":"split","reasoning":"spans repos","sub_issues":[{"title":"Local fix","body":"Fix here."},{"repo":"allowed-org/allowed-repo","title":"Upstream fix","body":"Fix upstream."}],"comment":"Split across repos."}' \
  "fullsend-label-add allowed-org/allowed-repo#999 [fs:triage:ready]"

# Cross-repo split: a sub-issue the CLI refuses is reported, not created.
run_test_stdout "split-skips-disallowed-cross-repo-issue" \
  '{"action":"split","reasoning":"spans repos","sub_issues":[{"title":"Local fix","body":"Fix here."},{"repo":"disallowed-org/other-repo","title":"Remote fix","body":"Fix remote."}],"comment":"Split across repos."}' \
  "::warning::Did not create sub-issue 'Remote fix' in 'disallowed-org/other-repo' — destination not allowed"

# Cross-repo split: sub-issue without repo field defaults to source repo.
run_test "split-defaults-to-source-repo" \
  '{"action":"split","reasoning":"no repo field","sub_issues":[{"title":"First","body":"a"},{"title":"Second","body":"b"}],"comment":"Split."}' \
  "fullsend-create test-org/test-repo --title First --body a"

# --- Split triage dispatch tests (#1123) ---

# Verify triage dispatch is issued for each created sub-issue via
# the ready-for-triage label on the created issue, applied against
# the create's target repo (test-org/test-repo — the sub-issue has no
# repo field, so it defaults to REPO).
run_test "split-dispatches-triage-for-sub-issues" \
  "${SPLIT_FIXTURE}" \
  "fullsend-label-add test-org/test-repo#999 [fs:triage:ready]"

# Verify the ready-for-triage label carries its dispatch description and
# color, used if the CLI creates it in the target repo (cross-repo splits).
run_test "split-ensures-ready-for-triage-label" \
  "${SPLIT_FIXTURE}" \
  "fullsend issues add-label --tracker github --project test-org/test-repo --number 999 --label fs:triage:ready --description Triggers triage agent dispatch --color 0E8A16"

# Verify triage dispatch is ordered after issue creation.
run_test_label_order "split-dispatch-after-creation" \
  "${SPLIT_FIXTURE}" \
  "fullsend-create test-org/test-repo --title Fix crash on save" \
  "fullsend-label-add test-org/test-repo#999 [fs:triage:ready]"

# Verify dispatch stdout message appears.
run_test_stdout "split-dispatch-triage-logged" \
  "${SPLIT_FIXTURE}" \
  "Dispatching triage for sub-issue:"

# Verify one dispatch failure does not block other sub-issues from being
# created, dispatched, or from closing the original issue.
echo "1" > "${TMPDIR}/mock-dispatch-fail-remaining"
DISPATCH_FAIL_NAME="split-dispatch-failure-does-not-block-others"
DISPATCH_FAIL_DIR="${TMPDIR}/run-${DISPATCH_FAIL_NAME}"
mkdir -p "${DISPATCH_FAIL_DIR}/iteration-1/output"
echo "${SPLIT_FIXTURE}" > "${DISPATCH_FAIL_DIR}/iteration-1/output/agent-result.json"
: > "${GH_LOG}"
DISPATCH_FAIL_EXIT=0
(cd "${DISPATCH_FAIL_DIR}" && bash "${POST_SCRIPT}") > "${TMPDIR}/dispatch-fail-stdout.log" 2>&1 || DISPATCH_FAIL_EXIT=$?
rm -f "${TMPDIR}/mock-dispatch-fail-remaining"
DISPATCH_FAIL_FAILURES=0
if [[ ${DISPATCH_FAIL_EXIT} -ne 0 ]]; then
  echo "FAIL: ${DISPATCH_FAIL_NAME} — script exited with code ${DISPATCH_FAIL_EXIT}"
  cat "${TMPDIR}/dispatch-fail-stdout.log"
  DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
else
  if ! grep -qF "fullsend-create test-org/test-repo --title Fix crash on save" "${GH_LOG}"; then
    echo "FAIL: ${DISPATCH_FAIL_NAME} — first sub-issue not created"
    DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
  fi
  if ! grep -qF "fullsend-create test-org/test-repo --title Update error messages" "${GH_LOG}"; then
    echo "FAIL: ${DISPATCH_FAIL_NAME} — second sub-issue not created"
    DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
  fi
  DISPATCH_COUNT=$(grep -cF "[fs:triage:ready]" "${GH_LOG}" || true)
  if [[ "${DISPATCH_COUNT}" -lt 2 ]]; then
    echo "FAIL: ${DISPATCH_FAIL_NAME} — expected 2 dispatch attempts, got ${DISPATCH_COUNT}"
    DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
  fi
  if ! grep -qF '**Triage dispatch failed** (run `/fs-triage` manually on these issues):' "${GH_LOG}"; then
    echo "FAIL: ${DISPATCH_FAIL_NAME} — dispatch failure not disclosed in comment"
    DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
  fi
  if ! grep -qF "gh issue close 42 --repo test-org/test-repo --reason completed" "${GH_LOG}"; then
    echo "FAIL: ${DISPATCH_FAIL_NAME} — original issue not closed after dispatch failure"
    DISPATCH_FAIL_FAILURES=$((DISPATCH_FAIL_FAILURES + 1))
  fi
fi
if [[ ${DISPATCH_FAIL_FAILURES} -gt 0 ]]; then
  echo "FAIL: ${DISPATCH_FAIL_NAME} — ${DISPATCH_FAIL_FAILURES} assertion(s) failed"
  echo "Actual gh calls:"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + DISPATCH_FAIL_FAILURES))
else
  echo "PASS: ${DISPATCH_FAIL_NAME}"
fi

# --- Split functional test: end-to-end flow (#756) ---
# Runs the split action once and verifies the complete flow in a single test:
# sub-issue creation, comment with appended links, label cleanup, and issue closure.

SPLIT_FUNC_FIXTURE='{"action":"split","reasoning":"issue bundles independent concerns","sub_issues":[{"title":"Fix crash on save","body":"The save handler crashes when input is empty."},{"title":"Update error messages","body":"Error messages are outdated and reference old API."}],"comment":"This issue covers two independent problems that should be tracked separately."}'

FUNC_TEST_NAME="split-functional-end-to-end"
FUNC_RUN_DIR="${TMPDIR}/run-${FUNC_TEST_NAME}"
mkdir -p "${FUNC_RUN_DIR}/iteration-1/output"
echo "${SPLIT_FUNC_FIXTURE}" > "${FUNC_RUN_DIR}/iteration-1/output/agent-result.json"
: > "${GH_LOG}"

FUNC_EXIT=0
(cd "${FUNC_RUN_DIR}" && bash "${POST_SCRIPT}") > "${TMPDIR}/func-stdout.log" 2>&1 || FUNC_EXIT=$?

FUNC_FAILURES=0

if [[ ${FUNC_EXIT} -ne 0 ]]; then
  echo "FAIL: ${FUNC_TEST_NAME} — script exited with code ${FUNC_EXIT}"
  cat "${TMPDIR}/func-stdout.log"
  FUNC_FAILURES=$((FUNC_FAILURES + 1))
else
  # 1. Both sub-issues are created in the source repo.
  if ! grep -qF "fullsend-create test-org/test-repo --title Fix crash on save --body The save handler crashes when input is empty." "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — first sub-issue not created"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi
  if ! grep -qF "fullsend-create test-org/test-repo --title Update error messages --body Error messages are outdated and reference old API." "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — second sub-issue not created"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 2. Comment is posted on the original issue.
  if ! grep -qF "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-" "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — comment not posted"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 3. Comment body includes "Split into:" with sub-issue URLs.
  if ! grep -qF "Split into:" "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — 'Split into:' not appended to comment"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi
  if ! grep -qF "https://github.com/mock-org/mock-repo/issues/999" "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — sub-issue URL not in comment body"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 4. Stale labels are cleaned up.
  for label in blocked needs-info ready-to-code pr-open triaged; do
    if ! grep -qF "fullsend-label-remove test-org/test-repo#42 [${label}]" "${GH_LOG}"; then
      echo "FAIL: ${FUNC_TEST_NAME} — '${label}' label not removed"
      FUNC_FAILURES=$((FUNC_FAILURES + 1))
    fi
  done

  # 5. Original issue is closed with "completed" reason.
  if ! grep -qF "gh issue close 42 --repo test-org/test-repo --reason completed" "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — original issue not closed"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 6. Sub-issues are created BEFORE the comment is posted (order matters:
  #    URLs must be collected before the comment is assembled and posted).
  CREATE_LINE=$(grep -nF "fullsend-create " "${GH_LOG}" | head -1 | cut -d: -f1)
  COMMENT_LINE=$(grep -nF "fullsend issues post-comment" "${GH_LOG}" | head -1 | cut -d: -f1)
  if [[ -n "${CREATE_LINE}" ]] && [[ -n "${COMMENT_LINE}" ]] && [[ "${CREATE_LINE}" -ge "${COMMENT_LINE}" ]]; then
    echo "FAIL: ${FUNC_TEST_NAME} — sub-issue creation should precede comment posting"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 7. Comment is posted BEFORE the issue is closed.
  CLOSE_LINE=$(grep -nF "gh issue close" "${GH_LOG}" | head -1 | cut -d: -f1)
  if [[ -n "${COMMENT_LINE}" ]] && [[ -n "${CLOSE_LINE}" ]] && [[ "${COMMENT_LINE}" -ge "${CLOSE_LINE}" ]]; then
    echo "FAIL: ${FUNC_TEST_NAME} — comment should be posted before issue is closed"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 8. Triage dispatch: ready-for-triage label is added to created sub-issues (#1123).
  if ! grep -qF "fullsend-label-add test-org/test-repo#999 [fs:triage:ready]" "${GH_LOG}"; then
    echo "FAIL: ${FUNC_TEST_NAME} — triage dispatch (fs:triage:ready label) not applied to sub-issue"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi
  DISPATCH_COUNT=$(grep -cF "[fs:triage:ready]" "${GH_LOG}" || true)
  if [[ "${DISPATCH_COUNT}" -lt 2 ]]; then
    echo "FAIL: ${FUNC_TEST_NAME} — expected dispatch for each sub-issue, got ${DISPATCH_COUNT}"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi

  # 9. Triage dispatch happens AFTER sub-issue creation but BEFORE comment posting.
  DISPATCH_LINE=$(grep -nF "[fs:triage:ready]" "${GH_LOG}" | head -1 | cut -d: -f1)
  if [[ -n "${CREATE_LINE}" ]] && [[ -n "${DISPATCH_LINE}" ]] && [[ "${CREATE_LINE}" -ge "${DISPATCH_LINE}" ]]; then
    echo "FAIL: ${FUNC_TEST_NAME} — triage dispatch should happen after sub-issue creation"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi
  if [[ -n "${DISPATCH_LINE}" ]] && [[ -n "${COMMENT_LINE}" ]] && [[ "${DISPATCH_LINE}" -ge "${COMMENT_LINE}" ]]; then
    echo "FAIL: ${FUNC_TEST_NAME} — triage dispatch should happen before comment posting"
    FUNC_FAILURES=$((FUNC_FAILURES + 1))
  fi
fi

if [[ ${FUNC_FAILURES} -gt 0 ]]; then
  echo "FAIL: ${FUNC_TEST_NAME} — ${FUNC_FAILURES} assertion(s) failed"
  echo "Actual gh calls:"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + FUNC_FAILURES))
else
  echo "PASS: ${FUNC_TEST_NAME}"
fi

# ---------------------------------------------------------------------------
# Fullsend CLI delegation (#2314)
# Issue creation and label changes go through `fullsend issues`, which
# enforces allowed_targets. The post-script passes the config directory and
# the triaged repository as the source repository, never parses the policy
# itself, reports a refusal (exit 12) without aborting, and keeps every other
# failure visible.
# ---------------------------------------------------------------------------

PREREQ_OTHER_TARGET='{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"test-org/other-repo","title":"Need X","body":"We need X."}]},"comment":"Blocked on upstream work."}'
AREA_LABEL_FIXTURE='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"API crash matches area/api label.","actions":[{"action":"add","label":"area/api"}]}}'

# run_cli_case NAME JSON — run post-triage once. Leaves the exit code in
# CLI_CASE_RC, the calls in GH_LOG, and the output in ${TMPDIR}/stdout.log.
run_cli_case() {
  local run_dir="${TMPDIR}/run-$1"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "$2" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${FULLSEND_ENV_LOG}"
  CLI_CASE_RC=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || CLI_CASE_RC=$?
}

# cli_case_result NAME FAILURE — record a pass when FAILURE is empty.
cli_case_result() {
  if [[ -n "$2" ]]; then
    echo "FAIL: $1 — $2"
    echo "stdout:"; cat "${TMPDIR}/stdout.log"
    echo "calls:"; cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: $1"
  fi
}

# The config checkout in the workspace is passed as --fullsend-dir: the
# workspace itself for an org config repo, its .fullsend/ for a per-repo one.
run_cli_case "cli-passes-workspace-config-dir" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF -- "fullsend issues create --tracker github --project test-org/other-repo --title Need X --body - --fullsend-dir ${WORKSPACE}" "${GH_LOG}" \
     || ! grep -qF -- "fullsend issues add-label --tracker github --project test-org/test-repo --number 42 --label fs:triage:blocked --fullsend-dir ${WORKSPACE}" "${GH_LOG}"; then
  failure="create or label call did not pass the workspace as --fullsend-dir"
fi
cli_case_result "cli-passes-workspace-config-dir" "${failure}"

PER_REPO_WS="${TMPDIR}/per-repo-workspace"
mkdir -p "${PER_REPO_WS}/.fullsend"
printf 'version: "1"\n' > "${PER_REPO_WS}/.fullsend/config.base.yaml"
GITHUB_WORKSPACE="${PER_REPO_WS}" run_cli_case "cli-passes-per-repo-config-dir" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF -- "--body - --fullsend-dir ${PER_REPO_WS}/.fullsend" "${GH_LOG}"; then
  failure="create did not pass the per-repo .fullsend directory"
fi
cli_case_result "cli-passes-per-repo-config-dir" "${failure}"

# Without a config checkout the CLI gets no --fullsend-dir and allows only
# the source repository.
EMPTY_WS="${TMPDIR}/empty-workspace"
mkdir -p "${EMPTY_WS}"
GITHUB_WORKSPACE="${EMPTY_WS}" run_cli_case "cli-no-config-omits-fullsend-dir" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "fullsend-create test-org/other-repo" "${GH_LOG}" || grep -qF -- "--fullsend-dir" "${GH_LOG}"; then
  failure="expected a create with no --fullsend-dir"
fi
cli_case_result "cli-no-config-omits-fullsend-dir" "${failure}"

FULLSEND_DIR="${TMPDIR}/explicit-dot-fullsend" run_cli_case "cli-prefers-fullsend-dir" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF -- "--body - --fullsend-dir ${TMPDIR}/explicit-dot-fullsend" "${GH_LOG}"; then
  failure="FULLSEND_DIR was not passed as --fullsend-dir"
fi
cli_case_result "cli-prefers-fullsend-dir" "${failure}"

# The agent job runs in the .fullsend repo, so GITHUB_REPOSITORY names it;
# the CLI must see the triaged repo as its source repository instead.
GITHUB_REPOSITORY="test-org/.fullsend" run_cli_case "cli-source-repo-is-triaged-repo" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "source-github=test-org/test-repo " "${FULLSEND_ENV_LOG}"; then
  failure="CLI did not get the triaged repo as GITHUB_REPOSITORY"
  cat "${FULLSEND_ENV_LOG}"
fi
cli_case_result "cli-source-repo-is-triaged-repo" "${failure}"

# The post-script does not parse the policy: a config it cannot read is the
# CLI's to judge, and produces no script-side allowlist warning.
INVALID_WS="${TMPDIR}/invalid-workspace"
mkdir -p "${INVALID_WS}"
printf 'version: "1"\ntracker: [unclosed\n' > "${INVALID_WS}/config.yaml"
GITHUB_WORKSPACE="${INVALID_WS}" run_cli_case "cli-config-not-parsed-by-script" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "fullsend-create test-org/other-repo" "${GH_LOG}"; then
  failure="create was not delegated to the CLI"
elif grep -qiE "cannot parse|allowed_targets|yq" "${TMPDIR}/stdout.log"; then
  failure="the script read the allowlist itself"
fi
cli_case_result "cli-config-not-parsed-by-script" "${failure}"

# A refused create and a failed create are reported in separate sections,
# and neither stops the remaining work.
touch "${MOCK_CLI_CREATE_FAIL}"
run_cli_case "cli-denied-and-failed-creates-distinct" \
  '{"action":"prerequisites","reasoning":"needs upstream fixes","prerequisites":{"existing":[],"create":[{"repo":"disallowed-org/lib","title":"Need A","body":"We need A."},{"repo":"test-org/other-repo","title":"Need B","body":"We need B."}]},"comment":"Blocked on upstream work."}'
rm -f "${MOCK_CLI_CREATE_FAIL}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "**Not created: destination not allowed**" "${GH_LOG}" \
     || ! grep -qF "Prerequisite: disallowed-org/lib — Need A" "${GH_LOG}"; then
  failure="refused create not reported as not allowed"
elif ! grep -qF "**Could not create automatically** (file manually; see the post-triage logs for the error):" "${GH_LOG}" \
     || ! grep -qF "Prerequisite: test-org/other-repo — Need B" "${GH_LOG}"; then
  failure="failed create not reported as a failure"
elif ! grep -qF "::warning::Failed to create issue in 'test-org/other-repo'" "${TMPDIR}/stdout.log"; then
  failure="failed create not logged as a failure"
elif ! grep -qF "fullsend-label-add test-org/test-repo#42 [fs:triage:blocked]" "${GH_LOG}"; then
  failure="remaining post-script work did not run"
fi
cli_case_result "cli-denied-and-failed-creates-distinct" "${failure}"

# A refused label change is reported in the comment, is not counted as an
# applied label, and does not stop the run.
printf '%s\n' "area/api" > "${MOCK_CLI_DENY_LABELS}"
run_cli_case "cli-denied-label-reported" "${AREA_LABEL_FIXTURE}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "**Label changes not made**" "${GH_LOG}" || ! grep -qF '`area/api` (add)' "${GH_LOG}"; then
  failure="refused label not listed in the comment"
elif grep -qF "**Labels:** API crash matches area/api label." "${GH_LOG}"; then
  failure="the refused label was reported as applied"
elif ! grep -qF "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" "${GH_LOG}"; then
  failure="later label changes did not run"
elif ! grep -qF "::warning::Did not add label 'area/api'" "${TMPDIR}/stdout.log"; then
  failure="refusal not logged"
fi
cli_case_result "cli-denied-label-reported" "${failure}"

# A refused ready-to-code is not announced as applied.
printf '%s\n' "fs:code:ready" > "${MOCK_CLI_DENY_LABELS}"
run_cli_case "cli-denied-ready-to-code-not-announced" "${AUTO_CODE_BUG_FIXTURE}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif grep -qF "label was applied and a code agent was dispatched" "${GH_LOG}" \
     || ! grep -qF '`/fs-code` — agent creates a PR' "${GH_LOG}"; then
  failure="footer claims ready-to-code was applied"
fi
cli_case_result "cli-denied-ready-to-code-not-announced" "${failure}"
rm -f "${MOCK_CLI_DENY_LABELS}"

# Any other label failure fails the step.
touch "${MOCK_CLI_LABEL_FAIL}"
run_cli_case "cli-label-failure-fails-step" "${AUTO_CODE_BUG_FIXTURE}"
rm -f "${MOCK_CLI_LABEL_FAIL}"
failure=""
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif ! grep -qF "failed to remove label 'triaged'" "${TMPDIR}/stdout.log"; then
  failure="missing label failure error"
fi
cli_case_result "cli-label-failure-fails-step" "${failure}"

# A split whose sub-issues are all refused keeps the original issue open, but
# still reports the refused entries and finishes the remaining post-processing.
run_cli_case "cli-split-all-denied-keeps-issue-open" \
  '{"action":"split","reasoning":"spans repos","sub_issues":[{"repo":"disallowed-org/a","title":"A","body":"a"},{"repo":"disallowed-org/b","title":"B","body":"b"}],"comment":"Split across repos."}'
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif grep -qF "gh issue close" "${GH_LOG}"; then
  failure="original issue was closed"
elif ! grep -qF "**Not created: destination not allowed**" "${GH_LOG}" \
     || ! grep -qF "Sub-issue: disallowed-org/a — A" "${GH_LOG}" \
     || ! grep -qF "Sub-issue: disallowed-org/b — B" "${GH_LOG}"; then
  failure="refused sub-issues not reported in the comment"
elif grep -qF "**Split into:**" "${GH_LOG}"; then
  failure="comment claims the issue was split"
elif ! grep -qF "**Not split: no sub-issue could be created.**" "${GH_LOG}"; then
  failure="comment does not say the issue was not split"
elif grep -qF "fullsend-label-remove test-org/test-repo#42 [ready-to-code]" "${GH_LOG}"; then
  failure="split labels were cleared although nothing was split"
fi
cli_case_result "cli-split-all-denied-keeps-issue-open" "${failure}"

# A create result without a URL is a failed create.
MOCK_CLI_CREATE_NO_URL=1 run_cli_case "cli-create-without-url-fails" "${PREREQ_OTHER_TARGET}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif ! grep -qF "::warning::Failed to create issue in 'test-org/other-repo'" "${TMPDIR}/stdout.log"; then
  failure="create without a URL not reported as a failure"
fi
cli_case_result "cli-create-without-url-fails" "${failure}"

# ---------------------------------------------------------------------------
# Move action (#2462)
# `move` goes through `fullsend issues move`, which checks allowed_targets,
# creates the destination and closes the source. The post-script rejects
# targets that cannot be a move on this tracker before calling the CLI,
# never closes the source itself, and never applies ready-to-code.
# ---------------------------------------------------------------------------

# move_fixture TARGET — a move result for TARGET.
move_fixture() {
  jq -cn --arg t "$1" '{action:"move",reasoning:"The code lives elsewhere.",move_to:{target:$t,evidence:["internal/cli is in the other repo."]},comment:"This belongs in another repository."}'
}

# move_common_failure — print why a move run broke an invariant that holds
# on every path: the post-script closes nothing, applies no ready-to-code,
# and calls the CLI at most once with no other move strategy.
move_common_failure() {
  if grep -qF "gh issue close" "${GH_LOG}"; then
    echo "post-script closed the source issue"
  elif grep -qF "fullsend-label-add test-org/test-repo#42 [ready-to-code]" "${GH_LOG}" \
      || grep -qF "fullsend-label-add test-org/test-repo#42 [fs:code:ready]" "${GH_LOG}"; then
    echo "ready-to-code was applied"
  elif [[ "$(grep -c "^fullsend-move " "${GH_LOG}")" -gt 1 ]]; then
    echo "fullsend issues move called more than once"
  elif grep -qF "fullsend-create " "${GH_LOG}" || grep -qF "gh api" "${GH_LOG}"; then
    echo "another move strategy was used"
  elif grep -qF "unknown action" "${TMPDIR}/stdout.log"; then
    echo "move reported as an unknown action"
  fi
}

run_cli_case "move-success" "$(move_fixture "allowed-org/allowed-repo")"
failure="$(move_common_failure)"
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif [[ -n "${failure}" ]]; then
  :
elif ! grep -qF "fullsend issues move --tracker github --source test-org/test-repo#42 --target allowed-org/allowed-repo --fullsend-dir ${WORKSPACE}" "${GH_LOG}"; then
  failure="fullsend issues move not called with the source, target and config dir"
elif ! grep -qF "source-github=test-org/test-repo " "${FULLSEND_ENV_LOG}"; then
  failure="triaged repo not passed as the CLI source repository"
elif ! grep -qF "**Moved to:** https://github.com/allowed-org/allowed-repo/issues/7" "${GH_LOG}"; then
  failure="comment does not link the destination issue"
elif ! grep -qF "This belongs in another repository." "${GH_LOG}"; then
  failure="agent comment not posted"
elif ! grep -qF "fullsend-label-remove test-org/test-repo#42 [ready-to-code]" "${GH_LOG}"; then
  failure="stale ready-to-code not cleared on the moved issue"
fi
cli_case_result "move-success" "${failure}"

# A destination the CLI refuses (exit 12) is reported; the source stays open
# and the rest of the post-processing finishes.
run_cli_case "move-denied-keeps-issue-open" "$(move_fixture "disallowed-org/other-repo")"
failure="$(move_common_failure)"
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif [[ -n "${failure}" ]]; then
  :
elif ! grep -qF "fullsend-move test-org/test-repo#42 -> disallowed-org/other-repo" "${GH_LOG}"; then
  failure="fullsend issues move not called"
elif ! grep -qF "**Not moved: destination \`disallowed-org/other-repo\` not allowed**" "${GH_LOG}"; then
  failure="refused move not reported in the comment"
elif grep -qF "**Moved to:**" "${GH_LOG}"; then
  failure="comment claims the issue was moved"
elif grep -qF "fullsend-label-remove test-org/test-repo#42 [ready-to-code]" "${GH_LOG}"; then
  failure="labels were cleared although nothing was moved"
elif ! grep -qF "::warning::Did not move issue to 'disallowed-org/other-repo'" "${TMPDIR}/stdout.log"; then
  failure="refused move not logged"
fi
cli_case_result "move-denied-keeps-issue-open" "${failure}"

# Any other CLI failure posts an error comment and fails the step, with no
# fallback to another move strategy.
MOCK_CLI_MOVE_FAIL=1 run_cli_case "move-failure-fails-step" "$(move_fixture "allowed-org/allowed-repo")"
failure="$(move_common_failure)"
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif [[ -n "${failure}" ]]; then
  :
elif ! grep -qF "fullsend-move test-org/test-repo#42 -> allowed-org/allowed-repo" "${GH_LOG}"; then
  failure="fullsend issues move not called"
elif ! grep -qF "**Move failed:** the move to \`allowed-org/allowed-repo\` did not complete" "${GH_LOG}"; then
  failure="no error comment posted"
elif ! grep -qF "Run \`/fs-triage\` to retry" "${GH_LOG}"; then
  failure="GitHub retry instruction missing from the comment"
elif ! grep -qF "fullsend issues move exited 1" "${TMPDIR}/stdout.log"; then
  failure="move failure not logged"
fi
cli_case_result "move-failure-fails-step" "${failure}"

# A move result without a destination URL is a failed move.
MOCK_CLI_MOVE_NO_URL=1 run_cli_case "move-without-url-fails" "$(move_fixture "allowed-org/allowed-repo")"
failure="$(move_common_failure)"
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif [[ -n "${failure}" ]]; then
  :
elif ! grep -qF "**Move failed:**" "${GH_LOG}"; then
  failure="no error comment posted"
fi
cli_case_result "move-without-url-fails" "${failure}"

# Keep the link intact in the comment and escape workflow commands in the log.
MOCK_CLI_MOVE_URL="https://example.org/issues/7?q=a%20b::c" \
  run_cli_case "move-encoded-url" "$(move_fixture "allowed-org/allowed-repo")"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]] || ! grep -qF "**Moved to:** https://example.org/issues/7?q=a%20b::c" "${GH_LOG}"; then
  failure="destination URL was changed in the comment"
elif ! grep -qF "Moved: https://example.org/issues/7?q=a%2520b%3A%3Ac" "${TMPDIR}/stdout.log"; then
  failure="destination URL was not sanitized in the log"
fi
cli_case_result "move-encoded-url" "${failure}"

MOCK_CLI_MOVE_URL=$'https://example.org/issues/7\n::warning::injected' \
  run_cli_case "move-multiline-url-fails" "$(move_fixture "allowed-org/allowed-repo")"
failure=""
if [[ ${CLI_CASE_RC} -eq 0 ]] || ! grep -qF "**Move failed:**" "${GH_LOG}"; then
  failure="accepted a multiline destination URL"
elif grep -qF "injected" "${GH_LOG}" "${TMPDIR}/stdout.log"; then
  failure="multiline destination reached the comment or log"
fi
cli_case_result "move-multiline-url-fails" "${failure}"

# Untrusted targets that cannot be a move on this tracker are rejected
# before the CLI is called, and nothing is posted.
for move_case in "empty|" "same-as-source|test-org/test-repo" "same-as-source-case|Test-Org/Test-Repo" \
    "jira-key|OTHERPROJ" "dot-segment|test-org/.." "url|https://github.com/a/b" "space|test-org/other repo"; do
  move_name="move-rejects-target-${move_case%%|*}"
  run_cli_case "${move_name}" "$(move_fixture "${move_case#*|}")"
  failure=""
  if [[ ${CLI_CASE_RC} -eq 0 ]]; then
    failure="expected failure but got success"
  elif grep -qF "fullsend-move " "${GH_LOG}"; then
    failure="fullsend issues move was called"
  elif grep -qF "issues post-comment" "${GH_LOG}"; then
    failure="a comment was posted"
  elif ! grep -qE "ERROR: (move_to.target|action is 'move' but no move_to.target)" "${TMPDIR}/stdout.log"; then
    failure="target not rejected by the move handler"
  fi
  cli_case_result "${move_name}" "${failure}"
done

run_cli_case "move-rejects-missing-move-to" \
  '{"action":"move","reasoning":"elsewhere","comment":"This belongs elsewhere."}'
failure=""
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif grep -qF "fullsend-move " "${GH_LOG}"; then
  failure="fullsend issues move was called"
elif ! grep -qF "action is 'move' but no move_to.target provided" "${TMPDIR}/stdout.log"; then
  failure="missing move_to not rejected by the move handler"
fi
cli_case_result "move-rejects-missing-move-to" "${failure}"

run_cli_case "move-missing-comment-fails" \
  '{"action":"move","reasoning":"elsewhere","move_to":{"target":"allowed-org/allowed-repo"}}'
failure=""
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif grep -qF "fullsend-move " "${GH_LOG}"; then
  failure="fullsend issues move was called"
elif ! grep -qF "action is 'move' but no comment provided" "${TMPDIR}/stdout.log"; then
  failure="missing comment not rejected by the move handler"
fi
cli_case_result "move-missing-comment-fails" "${failure}"

# ---------------------------------------------------------------------------
# FULLSEND_FORGE backward-compat fallback test
# Verify that post-triage.sh still dispatches correctly when only the legacy
# FULLSEND_FORGE is set (FULLSEND_TRACKER unset).
# ---------------------------------------------------------------------------

unset FULLSEND_TRACKER
export FULLSEND_FORGE="github"
run_test "fullsend-forge-fallback-still-dispatches-github" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend issues post-comment --tracker github --project test-org/test-repo --number 42 --marker <!-- fullsend:triage-"
unset FULLSEND_FORGE
export FULLSEND_TRACKER="github"

# ---------------------------------------------------------------------------
# GitLab tracker tests
# Verify that post-triage.sh works correctly with FULLSEND_TRACKER=gitlab.
# ---------------------------------------------------------------------------

# Switch to GitLab tracker. Replace mock curl to handle GitLab API patterns.
export FULLSEND_TRACKER="gitlab"
export ISSUE_URL="https://gitlab.com/test-group/test-project/-/issues/42"
export GITLAB_TOKEN="fake-gitlab-token"
export CI_SERVER_HOST="gitlab.com"
unset GH_TOKEN

# GitLab mock curl: record calls and return appropriate responses.
CURL_LOG="${TMPDIR}/curl-calls.log"
printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'

# Parse the URL from args (last non-flag argument or after --request METHOD).
URL=""
METHOD="GET"
WRITE_OUT=""
for arg in "$@"; do
  case "${arg}" in
    --request) shift_next=method ;;
    --fail|--silent|--show-error) ;;
    --header|--connect-timeout|--max-time) shift_next=skip ;;
    --data-urlencode) shift_next=data ;;
    --write-out) shift_next=writeout ;;
    *)
      if [[ "${shift_next:-}" == "method" ]]; then
        METHOD="${arg}"
        shift_next=""
      elif [[ "${shift_next:-}" == "skip" ]]; then
        shift_next=""
      elif [[ "${shift_next:-}" == "data" ]]; then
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

# Accept PUT/POST calls silently.
if [[ "${METHOD}" == "PUT" ]] || [[ "${METHOD}" == "POST" ]]; then
  if [[ -n "${WRITE_OUT}" ]]; then
    printf '\n200'
  fi
  exit 0
fi

exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

# GitLab test runner — matches the curl log and the fullsend CLI calls in the
# gh log.
run_gitlab_test() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${CURL_LOG}"
  : > "${GH_LOG}"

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

  if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${CURL_LOG}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — expected call pattern '${expected_pattern}' not found"
    echo "Actual curl calls:"
    cat "${CURL_LOG}"
    echo "Actual fullsend calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_gitlab_test_stdout() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_gitlab_test_no_gh() {
  local test_name="$1"
  local json_content="$2"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if grep -q '^gh ' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — gh was called but should not be on gitlab tracker"
    echo "gh calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Core test: GitLab tracker uses curl and the fullsend CLI, not gh.
run_gitlab_test_no_gh "gitlab-no-gh-calls" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}'

# GitLab insufficient action posts a comment through the CLI.
run_gitlab_test "gitlab-insufficient-posts-comment" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend issues post-comment --tracker gitlab --project test-group/test-project --number 42 --marker <!-- fullsend:triage-"

# GitLab insufficient action adds needs-info label through the CLI.
run_gitlab_test "gitlab-insufficient-adds-needs-info" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend-label-add test-group/test-project#42 [fs:triage:needs-info]"

# GitLab sufficient action applies labels.
run_gitlab_test "gitlab-sufficient-applies-labels" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend-label-add test-group/test-project#42 [fs:code:ready]"

# GitLab keeps both "Next steps" footers; only Jira asks for the label.
run_gitlab_test "gitlab-promoted-footer-keeps-dispatch-note" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  'The `fs:code:ready` label was applied and a code agent was dispatched'
run_gitlab_test "gitlab-triaged-footer-keeps-fs-code" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature."}' \
  '`/fs-code` — agent creates a PR'

# The CLI sees the triaged project as its source repository, not the
# config repository the job runs in.
: > "${FULLSEND_ENV_LOG}"
CI_PROJECT_PATH="test-group/.fullsend" run_gitlab_test "gitlab-cli-source-repo-is-triaged-project" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend issues add-label --tracker gitlab --project test-group/test-project --number 42 --label fs:triage:needs-info"
if grep -qF "source-gitlab=test-group/test-project" "${FULLSEND_ENV_LOG}"; then
  echo "PASS: gitlab-cli-gets-ci-project-path"
else
  echo "FAIL: gitlab-cli-gets-ci-project-path — CLI did not get the triaged project as CI_PROJECT_PATH"
  cat "${FULLSEND_ENV_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# GitLab duplicate action closes the issue.
run_gitlab_test "gitlab-duplicate-closes-issue" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "fullsend issues transition --tracker gitlab --project test-group/test-project --number 42 --state closed"

# GitLab question action posts a comment.
run_gitlab_test "gitlab-question-posts-comment" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the docs, this is not currently supported."}' \
  "fullsend issues post-comment --tracker gitlab --project test-group/test-project --number 42 --marker <!-- fullsend:triage-"

# GitLab not-planned action closes the issue.
run_gitlab_test "gitlab-not-planned-closes-issue" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "fullsend issues transition --tracker gitlab --project test-group/test-project --number 42 --state closed"

# GitLab completed action closes the issue.
run_gitlab_test "gitlab-completed-closes-issue" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker gitlab --project test-group/test-project --number 42 --state closed"

# GitLab label_actions are processed.
run_gitlab_test "gitlab-label-actions-applied" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Area label applies.","actions":[{"action":"add","label":"area/api"}]}}' \
  "fullsend-label-add test-group/test-project#42 [area/api]"

# GitLab control label refused.
run_gitlab_test_stdout "gitlab-control-label-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Tried to set control label.","actions":[{"action":"add","label":"ready-to-code"}]}}' \
  "::warning::Refused to add control label 'ready-to-code' -- control labels are managed by the triage pipeline"

# GitLab: ready-for-triage refused (#2082).
run_gitlab_test_stdout "gitlab-ready-for-triage-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Re-run triage.","actions":[{"action":"add","label":"ready-for-triage"}]}}' \
  "::warning::Refused to add control label 'ready-for-triage' -- control labels are managed by the triage pipeline"

# GitLab in-progress action.
run_gitlab_test "gitlab-in-progress-posts-sticky-comment" \
  '{"action":"in-progress","reasoning":"MR !50 fixes the reported bug","pull_requests":[{"url":"https://gitlab.com/test-group/test-project/-/merge_requests/50"}],"comment":"An open MR is already addressing this issue."}' \
  "fullsend issues post-comment --tracker gitlab --project test-group/test-project --number 42 --marker <!-- fullsend:triage-"

# A repeat in-progress run posts a new note; nothing is edited in place.
run_gitlab_test "gitlab-in-progress-repeat-posts-new-note" \
  '{"action":"in-progress","reasoning":"MR !50 fixes the reported bug","pull_requests":[{"url":"https://gitlab.com/test-group/test-project/-/merge_requests/50"}],"comment":"An open MR is already addressing this issue."}' \
  "fullsend issues post-comment --tracker gitlab --project test-group/test-project --number 42 --marker <!-- fullsend:triage-in-progress -->"
if grep -qE "notes/[0-9]+|/user" "${CURL_LOG}"; then
  echo "FAIL: gitlab-in-progress-no-note-lookup — curl looked up or edited notes"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: gitlab-in-progress-no-note-lookup"
fi

# Test: the skip-label read goes through the fullsend CLI, not curl.
run_gitlab_test "gitlab-skip-label-read-via-cli" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend issues get --tracker gitlab --project test-group/test-project --number 42"
if [[ -s "${CURL_LOG}" ]]; then
  echo "FAIL: gitlab-skip-label-read-no-curl — curl was called"
  cat "${CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: gitlab-skip-label-read-no-curl"
fi

run_gitlab_test "gitlab-prerequisites-creates-issue" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"test-org/test-project","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "fullsend-create test-org/test-project --title Need X --body We need X for downstream."

touch "${MOCK_CLI_CREATE_FAIL}"
run_gitlab_test_stdout "gitlab-prerequisites-api-error-warns" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"test-org/test-project","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "Failed to create issue"
rm -f "${MOCK_CLI_CREATE_FAIL}"

touch "${MOCK_CLI_LABEL_FAIL}"
run_gitlab_test "gitlab-add-label-api-error-fails" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
rm -f "${MOCK_CLI_LABEL_FAIL}"

# GitLab: a destination the CLI refuses is reported as not allowed.
run_gitlab_test_stdout "gitlab-prerequisites-skips-disallowed-target" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"disallowed-org/other-repo","title":"Need Y","body":"We need Y."}]},"comment":"Blocked on upstream work."}' \
  "::warning::Did not create issue in 'disallowed-org/other-repo' — destination not allowed"

# GitLab: a nested project path reaches the CLI unchanged.
run_gitlab_test "gitlab-prerequisites-nested-project-path" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"test-org/sub/project","title":"Need Z","body":"We need Z."}]},"comment":"Blocked on upstream work."}' \
  "fullsend issues create --tracker gitlab --project test-org/sub/project --title Need Z --body -"

# GitLab split: triage dispatch adds ready-for-triage label to created sub-issues (#1123).
run_gitlab_test "gitlab-split-dispatches-triage" \
  '{"action":"split","reasoning":"bundles two concerns","sub_issues":[{"title":"Fix A","body":"a"},{"title":"Fix B","body":"b"}],"comment":"Splitting."}' \
  "fullsend-label-add test-group/test-project#999 [fs:triage:ready]"

run_gitlab_test_stdout "gitlab-split-dispatch-logged" \
  '{"action":"split","reasoning":"bundles two concerns","sub_issues":[{"title":"Fix A","body":"a"},{"title":"Fix B","body":"b"}],"comment":"Splitting."}' \
  "Dispatching triage for sub-issue:"
# The split comment of that run has no Jira triage note (#2437).
if ! grep -qF -- "Split into:" "${GH_LOG}" || grep -qF -- "${SPLIT_JIRA_NOTE}" "${GH_LOG}"; then
  echo "FAIL: gitlab-split-comment-has-no-jira-triage-note — expected a split comment without the Jira note"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: gitlab-split-comment-has-no-jira-triage-note"
fi

# GitLab split: a failed triage dispatch keeps the /fs-triage hint; only
# Jira asks for the label.
echo "1" > "${TMPDIR}/mock-dispatch-fail-remaining"
run_gitlab_test "gitlab-split-dispatch-failure-keeps-fs-triage" \
  '{"action":"split","reasoning":"bundles two concerns","sub_issues":[{"title":"Fix A","body":"a"},{"title":"Fix B","body":"b"}],"comment":"Splitting."}' \
  '**Triage dispatch failed** (run `/fs-triage` manually on these issues):'
rm -f "${TMPDIR}/mock-dispatch-fail-remaining"

MOCK_CLI_TRANSITION_FAIL=1 run_gitlab_test "gitlab-close-issue-api-error-fails" \
  '{"action":"duplicate","reasoning":"same as #10","duplicate_of":10,"comment":"This appears to be a duplicate of #10."}' \
  "" \
  "true"
if ! grep -qF "failed to close issue #42 in test-group/test-project" "${TMPDIR}/stdout.log"; then
  echo "FAIL: gitlab-close-issue-api-error-reported — missing close error"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi

# GitLab move (#2462): the full project path, subgroups included, is the
# source and the target; the CLI closes the source, the post-script does not.
: > "${CURL_LOG}"
run_cli_case "gitlab-move-success" "$(move_fixture "test-group/sub/other-project")"
failure="$(move_common_failure)"
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif [[ -n "${failure}" ]]; then
  :
elif ! grep -qF "fullsend issues move --tracker gitlab --source test-group/test-project#42 --target test-group/sub/other-project" "${GH_LOG}"; then
  failure="fullsend issues move not called with the GitLab source and target"
elif ! grep -qF "source-gitlab=test-group/test-project" "${FULLSEND_ENV_LOG}"; then
  failure="triaged project not passed as the CLI source repository"
elif grep -qF "issues transition" "${GH_LOG}"; then
  failure="post-script closed the source issue"
elif ! grep -qF "**Moved to:** https://gitlab.com/test-group/sub/other-project/-/issues/7" "${GH_LOG}"; then
  failure="comment does not link the destination issue"
fi
cli_case_result "gitlab-move-success" "${failure}"

# --- GitLab self-managed origin with a non-default HTTPS port (#1732) ---

export CI_SERVER_URL="https://ce.example.test:34881"
export CI_SERVER_HOST="ce.example.test"
export ISSUE_URL="https://ce.example.test:34881/test-group/test-project/-/issues/42"
run_gitlab_test "gitlab-custom-port-matching-origin-ok" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend issues get --tracker gitlab --project test-group/test-project --number 42"

gitlab_origin_rejected() {
  local test_name="$1" issue_url="$2" expected_error="$3"
  ISSUE_URL="${issue_url}" run_gitlab_test "${test_name}" \
    '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the docs, this is not currently supported."}' \
    "" "true"
  if ! grep -qF -- "${expected_error}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected error '${expected_error}' not found"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
  elif [[ -s "${CURL_LOG}" ]] || grep -q '^fullsend' "${GH_LOG}"; then
    echo "FAIL: ${test_name} — curl or the fullsend CLI was called before origin validation"
    cat "${CURL_LOG}" "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  fi
}

gitlab_origin_rejected "gitlab-custom-port-mismatched-port-fails" \
  "https://ce.example.test:8443/test-group/test-project/-/issues/42" \
  "does not match CI server origin"
gitlab_origin_rejected "gitlab-custom-port-missing-port-fails" \
  "https://ce.example.test/test-group/test-project/-/issues/42" \
  "does not match CI server origin"
gitlab_origin_rejected "gitlab-custom-port-http-scheme-fails" \
  "http://ce.example.test:34881/test-group/test-project/-/issues/42" \
  "does not match expected GitLab pattern"

export CI_SERVER_URL="http://ce.example.test:34881"
gitlab_origin_rejected "gitlab-non-https-ci-server-url-fails" \
  "https://ce.example.test:34881/test-group/test-project/-/issues/42" \
  "CI_SERVER_URL is not an HTTPS origin"

unset CI_SERVER_URL
export CI_SERVER_HOST="gitlab.com"
export ISSUE_URL="https://gitlab.com/test-group/test-project/-/issues/42"

# ---------------------------------------------------------------------------
# Jira tracker tests
# Verify that post-triage.sh works correctly with FULLSEND_TRACKER=jira.
# Comments, close transitions, issue creation, label reads, label and
# component changes shell out to `fullsend issues` (captured by the generic
# fullsend mock into GH_LOG, above); read-only status/transition pre-flight
# checks go through curl against the Jira Cloud REST API (captured into
# JIRA_CURL_LOG by the mock below).
# ---------------------------------------------------------------------------

export FULLSEND_TRACKER="jira"
export ISSUE_URL="https://test.atlassian.net/browse/TESTPROJ-42"
export JIRA_USER_EMAIL="triage@example.com"
export JIRA_TOKEN="fake-jira-token"
export FULLSEND_DIR="${TMPDIR}/dot-fullsend"
export JIRA_COMPLETED_TRANSITION="Closed"
export JIRA_DUPLICATE_TRANSITION="Duplicate"
export JIRA_NOT_PLANNED_TRANSITION="Not Planned"
export JIRA_SPLIT_TRANSITION="Done"
unset GH_TOKEN CI_SERVER_HOST JIRA_API_URL

# Jira mock curl: record calls and return appropriate responses.
JIRA_CURL_LOG="${TMPDIR}/jira-curl-calls.log"
printf '#!/usr/bin/env bash\necho "curl $*" >> %s\n' "${JIRA_CURL_LOG}" > "${MOCK_BIN}/curl"
cat >> "${MOCK_BIN}/curl" <<'CURLMOCK'

# Parse the method and URL from args.
URL=""
METHOD="GET"
for arg in "$@"; do
  case "${arg}" in
    --request) shift_next=method ;;
    --fail|--silent|--show-error) ;;
    --connect-timeout|--max-time|--user|--header|--data|--write-out) shift_next=skip ;;
    *)
      if [[ "${shift_next:-}" == "method" ]]; then
        METHOD="${arg}"
        shift_next=""
      elif [[ "${shift_next:-}" == "skip" ]]; then
        shift_next=""
      elif [[ "${arg}" =~ ^https:// ]]; then
        URL="${arg}"
      fi
      ;;
  esac
done

# List transitions available on the issue.
if [[ "${URL}" =~ /transitions$ ]] && [[ "${METHOD}" == "GET" ]]; then
  if [[ -n "${MOCK_JIRA_TRANSITIONS:-}" ]]; then
    echo "${MOCK_JIRA_TRANSITIONS}"
  else
    echo '{"transitions":[{"id":"31","name":"Duplicate","to":{"statusCategory":{"key":"done"}}},{"id":"41","name":"Not Planned","to":{"statusCategory":{"key":"done"}}},{"id":"51","name":"Done","to":{"statusCategory":{"key":"done"}}},{"id":"61","name":"Closed","to":{"statusCategory":{"key":"done"}}}]}'
  fi
  exit 0
fi

# Return status for the issue (used by idempotency pre-flight check).
if [[ "${URL}" =~ /issue/[A-Z]+-[0-9]+\?fields=status ]] && [[ "${METHOD}" == "GET" ]]; then
  if [[ -n "${MOCK_JIRA_STATUS_OBSOLETE:-}" ]]; then
    echo '{"fields":{"status":{"name":"Obsolete","statusCategory":{"key":"done","name":"Done"}}}}'
  elif [[ -n "${MOCK_JIRA_STATUS_REJECTED:-}" ]]; then
    echo '{"fields":{"status":{"name":"Won'\''t Do","statusCategory":{"key":"done","name":"Done"}}}}'
  elif [[ -n "${MOCK_JIRA_STATUS_DONE:-}" ]]; then
    status_name="${MOCK_JIRA_STATUS_NAME:-Done}"
    jq -nc --arg s "${status_name}" \
      '{fields:{status:{name:$s,statusCategory:{key:"done",name:"Done"}}}}'
  else
    echo '{"fields":{"status":{"name":"In Progress","statusCategory":{"key":"indeterminate","name":"In Progress"}}}}'
  fi
  exit 0
fi

# Everything else (label add/remove PUTs, transition POSTs): accept silently.
exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

run_jira_test() {
  local test_name="$1"
  local json_content="$2"
  local expected_pattern="$3"
  local expect_failure="${4:-false}"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"

  : > "${JIRA_CURL_LOG}"
  : > "${GH_LOG}"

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

  if [[ -n "${expected_pattern}" ]] && ! grep -qF -- "${expected_pattern}" "${JIRA_CURL_LOG}" "${GH_LOG}"; then
    echo "FAIL: ${test_name} — expected call pattern '${expected_pattern}' not found"
    echo "Actual curl calls:"
    cat "${JIRA_CURL_LOG}"
    echo "Actual fullsend calls:"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

run_jira_test_stdout() {
  local test_name="$1"
  local json_content="$2"
  local expected_stdout="$3"

  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${JIRA_CURL_LOG}"
  : > "${GH_LOG}"

  local exit_code=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    echo "FAIL: ${test_name} — exit code ${exit_code}"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! grep -qF -- "${expected_stdout}" "${TMPDIR}/stdout.log"; then
    echo "FAIL: ${test_name} — expected stdout pattern '${expected_stdout}' not found"
    echo "Actual stdout:"
    cat "${TMPDIR}/stdout.log"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# Core test: Jira tracker never invokes gh (only curl and fullsend).
run_dir="${TMPDIR}/run-jira-no-gh-calls"
mkdir -p "${run_dir}/iteration-1/output"
echo '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' > "${run_dir}/iteration-1/output/agent-result.json"
: > "${GH_LOG}"
jira_no_gh_exit=0
(cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || jira_no_gh_exit=$?
if [[ ${jira_no_gh_exit} -ne 0 ]]; then
  echo "FAIL: jira-no-gh-calls — exit code ${jira_no_gh_exit}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif grep -q '^gh ' "${GH_LOG}"; then
  echo "FAIL: jira-no-gh-calls — gh was called but should not be on jira tracker"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-no-gh-calls"
fi

# Jira insufficient action posts a comment via `fullsend issues post-comment --tracker jira`.
run_jira_test "jira-insufficient-posts-comment" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "fullsend issues post-comment --tracker jira"

# Jira insufficient action adds needs-info label via curl PUT.
run_jira_test "jira-insufficient-adds-needs-info" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  'fullsend-label-add TESTPROJ#42 [fs:triage:needs-info]'

# Jira control-label reset: every run clears a stale "triaged" label up front.
run_jira_test "jira-clears-stale-triaged-label" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  'fullsend-label-remove TESTPROJ#42 [triaged]'

# Jira duplicate action transitions the issue via `fullsend issues transition --transition`.
run_jira_test "jira-duplicate-transitions" \
  '{"action":"duplicate","reasoning":"same as TESTPROJ-10","duplicate_of":"TESTPROJ-10","comment":"This appears to be a duplicate of TESTPROJ-10."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Duplicate --fullsend-dir ${FULLSEND_DIR}"

# Jira not-planned action transitions the issue via `fullsend issues transition --transition`.
run_jira_test "jira-not-planned-transitions" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Not Planned --fullsend-dir ${FULLSEND_DIR}"

# Jira completed action transitions the issue via `fullsend issues transition --transition`.
: > "${FULLSEND_ENV_LOG}"
run_jira_test "jira-completed-transitions" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Closed --fullsend-dir ${FULLSEND_DIR}"
jira_env_calls=$(wc -l < "${FULLSEND_ENV_LOG}")
if [[ "${jira_env_calls}" -ge 2 ]] \
  && [[ "$(grep -cF "token=fake-jira-token email=triage@example.com" "${FULLSEND_ENV_LOG}")" -eq "${jira_env_calls}" ]] \
  && grep -qF -- "fullsend issues post-comment --tracker jira" "${GH_LOG}" \
  && grep -qF -- "fullsend issues transition --tracker jira" "${GH_LOG}" \
  && ! grep -qE -- "--(jira-url|jira-email|token)" "${GH_LOG}"; then
  echo "PASS: jira-close-passes-credentials-to-cli"
else
  echo "FAIL: jira-close-passes-credentials-to-cli — expected Jira creds in CLI env for all CLI calls (including post-comment and transition), and not argv"
  cat "${FULLSEND_ENV_LOG}" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
unset jira_env_calls

# Jira completed action falls back to `fullsend issues transition --state closed` ONLY when
# using the un-overridden harness default (JIRA_COMPLETED_TRANSITION unset + JIRA_SPLIT_TRANSITION="Obsolete").
_saved_jira_completed="${JIRA_COMPLETED_TRANSITION:-}"
unset JIRA_COMPLETED_TRANSITION
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
JIRA_SPLIT_TRANSITION="Obsolete" \
run_jira_test "jira-completed-default-fallback-state-closed" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --state closed --fullsend-dir ${FULLSEND_DIR}"
if grep -qF "::warning::Transition 'Obsolete' (from JIRA_SPLIT_TRANSITION) is not available on issue TESTPROJ-42; falling back to 'fullsend issues transition --state closed'" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-completed-default-fallback-state-closed-warning"
else
  echo "FAIL: jira-completed-default-fallback-state-closed-warning — expected fallback warning in stdout"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
if grep -qF -- "--transition Obsolete" "${GH_LOG}"; then
  echo "FAIL: jira-completed-default-fallback-state-closed-no-explicit-call — should not invoke --transition for missing default transition"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-default-fallback-state-closed-no-explicit-call"
fi
if [[ -n "${_saved_jira_completed}" ]]; then
  export JIRA_COMPLETED_TRANSITION="${_saved_jira_completed}"
fi
unset _saved_jira_completed

# Jira completed action with an explicitly configured JIRA_COMPLETED_TRANSITION fails loudly
# when Jira does not offer that transition (no --state closed fallback).
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
JIRA_COMPLETED_TRANSITION="NonExistent" \
run_jira_test "jira-completed-explicit-missing-transition-fails" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "transition 'NonExistent' (from JIRA_COMPLETED_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-explicit-missing-transition-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-explicit-missing-transition-fails-no-cli-call"
fi

# Even if an operator explicitly sets JIRA_COMPLETED_TRANSITION="Obsolete", it is an
# explicit override (harness/triage.yaml leaves JIRA_COMPLETED_TRANSITION unset) and
# must fail loudly when unavailable rather than falling back to --state closed.
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Won'\''t Do","to":{"name":"Won'\''t Do","statusCategory":{"key":"done"}}}]}' \
JIRA_COMPLETED_TRANSITION="Obsolete" \
run_jira_test "jira-completed-explicit-obsolete-missing-fails" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "transition 'Obsolete' (from JIRA_COMPLETED_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-explicit-obsolete-missing-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-explicit-obsolete-missing-fails-no-cli-call"
fi

# Jira split action with an operator-overridden JIRA_SPLIT_TRANSITION fails loudly when
# Jira does not offer that transition (no --state closed fallback).
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Won'\''t Do","to":{"name":"Won'\''t Do","statusCategory":{"key":"done"}}}]}' \
JIRA_SPLIT_TRANSITION="CustomSplit" \
run_jira_test "jira-split-explicit-missing-transition-fails" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "" true
if ! grep -qF "transition 'CustomSplit' (from JIRA_SPLIT_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-split-explicit-missing-transition-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-explicit-missing-transition-fails-no-cli-call"
fi

# Jira completed action falling back to an operator-overridden JIRA_SPLIT_TRANSITION also
# fails loudly when Jira does not offer that custom transition (no --state closed fallback).
_saved_jira_completed="${JIRA_COMPLETED_TRANSITION:-}"
unset JIRA_COMPLETED_TRANSITION
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Won'\''t Do","to":{"name":"Won'\''t Do","statusCategory":{"key":"done"}}}]}' \
JIRA_SPLIT_TRANSITION="CustomSplit" \
run_jira_test "jira-completed-explicit-split-override-missing-fails" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "transition 'CustomSplit' (from JIRA_SPLIT_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-explicit-split-override-missing-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-explicit-split-override-missing-fails-no-cli-call"
fi
if [[ -n "${_saved_jira_completed}" ]]; then
  export JIRA_COMPLETED_TRANSITION="${_saved_jira_completed}"
fi
unset _saved_jira_completed

# Jira duplicate action does NOT fall back to --state closed when its configured transition is missing.
JIRA_DUPLICATE_TRANSITION="NonExistent" \
run_jira_test "jira-duplicate-missing-transition-fails" \
  '{"action":"duplicate","reasoning":"same as TESTPROJ-10","duplicate_of":"TESTPROJ-10","comment":"Duplicate."}' \
  "" true
if ! grep -qF "transition 'NonExistent' (from JIRA_DUPLICATE_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-duplicate-missing-transition-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-duplicate-missing-transition-fails-no-cli-call"
fi

# Jira not-planned action does NOT fall back to --state closed when its configured transition is missing.
JIRA_NOT_PLANNED_TRANSITION="NonExistent" \
run_jira_test "jira-not-planned-missing-transition-fails" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"Out of scope."}' \
  "" true
if ! grep -qF "transition 'NonExistent' (from JIRA_NOT_PLANNED_TRANSITION) is not available on issue TESTPROJ-42" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-not-planned-missing-transition-fails — expected unavailable transition diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-not-planned-missing-transition-fails-no-cli-call"
fi

# Malformed /transitions JSON fails closed without falling back to --state closed.
MOCK_JIRA_TRANSITIONS="not-json" \
run_jira_test "jira-malformed-transitions-fails-closed" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "unexpected transitions response" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-malformed-transitions-fails-closed — expected parse error and zero transition CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-malformed-transitions-fails-closed-verified"
fi

# JSON object missing .transitions array fails closed without falling back to --state closed.
MOCK_JIRA_TRANSITIONS='{}' \
run_jira_test "jira-missing-transitions-key-fails-closed" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "unexpected transitions response" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-missing-transitions-key-fails-closed — expected parse error and zero transition CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-missing-transitions-key-fails-closed-verified"
fi

# Jira transition CLI failure when configured transition IS available must fail loudly and NOT fall back to --state closed.
MOCK_CLI_TRANSITION_FAIL=1 \
run_jira_test "jira-transition-cli-failure-no-fallback" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF -- "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Closed --fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}" \
  || grep -qF -- "--state closed" "${GH_LOG}"; then
  echo "FAIL: jira-transition-cli-failure-no-fallback — expected explicit --transition Closed call and no --state closed fallback"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-transition-cli-failure-no-fallback-verified"
fi

# Older fullsend CLI (<= v0.56.0, Cobra exits 0 printing parent `fullsend issues` help) fails with an actionable upgrade error and zero transition calls.
MOCK_FULLSEND_TRANSITION_NO_HELP="cobra-parent" \
run_jira_test "jira-transition-cobra-parent-help-fails-with-upgrade-hint" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "Jira close requires fullsend v0.56.1+" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-transition-cobra-parent-help-fails-with-upgrade-hint — expected upgrade hint and zero transition calls on Cobra exit-0 parent help"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-transition-cobra-parent-help-fails-with-upgrade-hint-verified"
fi

# Broken/missing fullsend CLI (--help exits non-zero) also fails with an actionable upgrade error and zero transition calls.
MOCK_FULLSEND_TRANSITION_NO_HELP=1 \
run_jira_test "jira-transition-missing-subcommand-fails-with-upgrade-hint" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "Jira close requires fullsend v0.56.1+" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-transition-missing-subcommand-fails-with-upgrade-hint — expected upgrade hint and zero transition calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-transition-missing-subcommand-fails-with-upgrade-hint-verified"
fi

# `_jira_transition` caches both positive and negative `fullsend issues transition --help` probe results across repeated calls.
: > "${FULLSEND_HELP_LOG}"
: > "${GH_LOG}"
probe_cache_exit=0
(
  # shellcheck source=lib/jira-triage-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-triage-ops.lib.sh"
  tracker_parse_issue_url "${ISSUE_URL}"
  _jira_transition --transition Closed
  _jira_transition --state closed
) > "${TMPDIR}/stdout.log" 2>&1 || probe_cache_exit=$?
if [[ ${probe_cache_exit} -ne 0 ]]; then
  echo "FAIL: jira-transition-cli-probe-cached — exit code ${probe_cache_exit}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif [[ "$(wc -l < "${FULLSEND_HELP_LOG}")" -ne 1 ]] \
  || [[ "$(grep -cF "fullsend issues transition --tracker jira" "${GH_LOG}")" -ne 2 ]]; then
  echo "FAIL: jira-transition-cli-probe-cached — expected 1 --help probe and 2 transition calls"
  echo "Help log:"
  cat "${FULLSEND_HELP_LOG}"
  echo "Call log:"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-transition-cli-probe-cached"
fi
unset probe_cache_exit

: > "${FULLSEND_HELP_LOG}"
: > "${GH_LOG}"
neg_probe_rc1=0
(
  # shellcheck source=lib/jira-triage-ops.lib.sh
  source "${SCRIPT_DIR}/lib/jira-triage-ops.lib.sh"
  tracker_parse_issue_url "${ISSUE_URL}"
  MOCK_FULLSEND_TRANSITION_NO_HELP="cobra-parent" _jira_transition --transition Closed && exit 10
  _jira_transition --state closed && exit 11
  exit 0
) > "${TMPDIR}/stdout.log" 2>&1 || neg_probe_rc1=$?
if [[ ${neg_probe_rc1} -ne 0 ]]; then
  echo "FAIL: jira-transition-cli-probe-negative-cached — expected both calls to fail cleanly, got rc=${neg_probe_rc1}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif [[ "$(wc -l < "${FULLSEND_HELP_LOG}")" -ne 1 ]] \
  || [[ "$(grep -cF "Jira close requires fullsend v0.56.1+" "${TMPDIR}/stdout.log")" -ne 2 ]] \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-transition-cli-probe-negative-cached — expected 1 --help probe, 2 upgrade errors, and 0 transition calls"
  cat "${FULLSEND_HELP_LOG}" "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-transition-cli-probe-negative-cached"
fi
unset neg_probe_rc1

# Jira fallback CLI failure (--state closed) propagates non-zero exit when harness default is unavailable.
_saved_jira_completed="${JIRA_COMPLETED_TRANSITION:-}"
unset JIRA_COMPLETED_TRANSITION
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}},{"id":"61","name":"Closed","to":{"name":"Closed","statusCategory":{"key":"done"}}}]}' \
JIRA_SPLIT_TRANSITION="Obsolete" \
MOCK_CLI_TRANSITION_FAIL=1 \
run_jira_test "jira-fallback-state-closed-failure-propagates" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if grep -qF -- "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --state closed --fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}"; then
  echo "PASS: jira-fallback-state-closed-failure-propagates-verified"
else
  echo "FAIL: jira-fallback-state-closed-failure-propagates — expected --state closed invocation before failing"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if [[ -n "${_saved_jira_completed}" ]]; then
  export JIRA_COMPLETED_TRANSITION="${_saved_jira_completed}"
fi
unset _saved_jira_completed

# Jira duplicate action does NOT skip when issue is in a different rejection status (Won't Do).
MOCK_JIRA_STATUS_REJECTED=1 \
run_jira_test "jira-duplicate-on-wont-do-transitions" \
  '{"action":"duplicate","reasoning":"same as TESTPROJ-10","duplicate_of":"TESTPROJ-10","comment":"Duplicate of TESTPROJ-10."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Duplicate --fullsend-dir ${FULLSEND_DIR}"

# Jira not-planned action skips idempotently when issue is already in its matching status (Won't Do).
JIRA_NOT_PLANNED_TRANSITION="Won't Do" \
MOCK_JIRA_STATUS_REJECTED=1 \
run_jira_test_stdout "jira-not-planned-idempotent-wont-do" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"Out of scope."}' \
  "is already in status 'Won't Do' (done); skipping transition for reason 'not planned'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-not-planned-idempotent-wont-do — expected no fullsend issues transition call"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-not-planned-idempotent-wont-do-no-transition"
fi

# Jira completed action falls back to JIRA_SPLIT_TRANSITION when JIRA_COMPLETED_TRANSITION is unset.
_saved_jira_completed="${JIRA_COMPLETED_TRANSITION:-}"
unset JIRA_COMPLETED_TRANSITION
run_jira_test_stdout "jira-completed-fallback-to-split-var" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "falling back to JIRA_SPLIT_TRANSITION"
if grep -qF -- "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Done --fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}"; then
  echo "PASS: jira-completed-fallback-to-split-var-cli-call"
else
  echo "FAIL: jira-completed-fallback-to-split-var-cli-call — expected --transition Done"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
if [[ -n "${_saved_jira_completed}" ]]; then
  export JIRA_COMPLETED_TRANSITION="${_saved_jira_completed}"
fi
unset _saved_jira_completed

# Jira completed action fails loudly when both JIRA_COMPLETED_TRANSITION and JIRA_SPLIT_TRANSITION are unset.
_saved_jira_completed="${JIRA_COMPLETED_TRANSITION:-}"
_saved_jira_split="${JIRA_SPLIT_TRANSITION:-}"
unset JIRA_COMPLETED_TRANSITION JIRA_SPLIT_TRANSITION
run_jira_test "jira-completed-both-vars-unset-fails" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "" true
if ! grep -qF "JIRA_COMPLETED_TRANSITION is not set" "${TMPDIR}/stdout.log" \
  || grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-both-vars-unset-fails — expected unset-var diagnostic and zero CLI calls"
  cat "${TMPDIR}/stdout.log" "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-both-vars-unset-fails-no-cli-call"
fi
if [[ -n "${_saved_jira_completed}" ]]; then
  export JIRA_COMPLETED_TRANSITION="${_saved_jira_completed}"
fi
if [[ -n "${_saved_jira_split}" ]]; then
  export JIRA_SPLIT_TRANSITION="${_saved_jira_split}"
fi
unset _saved_jira_completed _saved_jira_split

# Jira completed action skips idempotently when issue is already in the configured target status ('Closed').
MOCK_JIRA_STATUS_DONE=1 \
MOCK_JIRA_STATUS_NAME="Closed" \
run_jira_test_stdout "jira-completed-idempotent-exact-status" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "is already in status 'Closed' (done); skipping transition for reason 'completed'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-idempotent-exact-status — expected no fullsend issues transition call"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-idempotent-exact-status-no-transition"
fi

# Jira completed action skips idempotently via .to.name when transition name differs from status name.
JIRA_COMPLETED_TRANSITION="Mark Done" \
MOCK_JIRA_STATUS_DONE=1 \
MOCK_JIRA_STATUS_NAME="Done" \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Mark Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
run_jira_test_stdout "jira-completed-idempotent-to-name" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "is already in target status 'Done' (done); skipping transition for reason 'completed'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-completed-idempotent-to-name — expected no fullsend issues transition call"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-completed-idempotent-to-name-no-transition"
fi

# Jira completed action does NOT skip when uniquely offered transition has non-empty .to.name differing from current done status.
JIRA_COMPLETED_TRANSITION="Mark Done" \
MOCK_JIRA_STATUS_REJECTED=1 \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Mark Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
run_jira_test "jira-completed-to-name-mismatch-transitions" \
  '{"action":"completed","reasoning":"re-completing previously rejected issue","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Mark Done --fullsend-dir ${FULLSEND_DIR}"

# Jira completed action does NOT skip via .to.name when multiple transitions share the configured name (ambiguous);
# it delegates to `fullsend issues transition --transition` so fullsend reports ambiguity.
JIRA_COMPLETED_TRANSITION="Mark Done" \
MOCK_JIRA_STATUS_DONE=1 \
MOCK_JIRA_STATUS_NAME="Done" \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Mark Done","to":{"name":"Done","statusCategory":{"key":"done"}}},{"id":"52","name":"Mark Done","to":{"name":"Closed","statusCategory":{"key":"done"}}}]}' \
run_jira_test "jira-ambiguous-matching-transitions-no-skip" \
  '{"action":"completed","reasoning":"all child issues are closed","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Mark Done --fullsend-dir ${FULLSEND_DIR}"

# Jira completed action does not skip if issue is currently in a different Done status (e.g. Won't Do) and configured transition is offered.
MOCK_JIRA_STATUS_REJECTED=1 \
run_jira_test "jira-completed-on-wont-do-transitions" \
  '{"action":"completed","reasoning":"re-completing previously rejected issue","comment":"All tracked work is done."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Closed --fullsend-dir ${FULLSEND_DIR}"

# Jira split action closes the original issue via `fullsend issues transition --transition`
# after creating both sub-issues (defaulting to the source project).
run_jira_test "jira-split-closes-via-transition" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --transition Done --fullsend-dir ${FULLSEND_DIR}"

# Jira split action skips idempotently if issue is already in configured JIRA_SPLIT_TRANSITION ('Obsolete').
JIRA_SPLIT_TRANSITION="Obsolete" \
MOCK_JIRA_STATUS_OBSOLETE=1 \
run_jira_test_stdout "jira-split-idempotent-obsolete" \
  '{"action":"split","reasoning":"already split previously","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "is already in status 'Obsolete' (done); skipping transition for reason 'split'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-split-idempotent-obsolete — expected no fullsend issues transition call when already Obsolete"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-idempotent-obsolete-no-transition"
fi

# Jira split re-run skips idempotently via .to.name when transition name differs from status name (e.g. "Mark Obsolete" -> "Obsolete").
JIRA_SPLIT_TRANSITION="Mark Obsolete" \
MOCK_JIRA_STATUS_DONE=1 \
MOCK_JIRA_STATUS_NAME="Obsolete" \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"71","name":"Mark Obsolete","to":{"name":"Obsolete","statusCategory":{"key":"done"}}},{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
run_jira_test_stdout "jira-split-idempotent-to-name" \
  '{"action":"split","reasoning":"already split previously","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "is already in target status 'Obsolete' (done); skipping transition for reason 'split'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-split-idempotent-to-name — expected no fullsend issues transition call when .to.name matches current status"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-idempotent-to-name-no-transition"
fi

# Jira split action falls back to `fullsend issues transition --state closed` when configured Obsolete transition is unavailable.
JIRA_SPLIT_TRANSITION="Obsolete" \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
run_jira_test "jira-split-fallback-state-closed" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --state closed --fullsend-dir ${FULLSEND_DIR}"
if grep -qF "::warning::Transition 'Obsolete' (from JIRA_SPLIT_TRANSITION) is not available on issue TESTPROJ-42; falling back to 'fullsend issues transition --state closed'" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-split-fallback-state-closed-warning"
else
  echo "FAIL: jira-split-fallback-state-closed-warning — expected fallback warning in stdout"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi

# Jira split on an issue in "Won't Fix" when JIRA_SPLIT_TRANSITION is not offered must NOT take an early bash skip;
# it emits the fallback warning and delegates to `fullsend issues transition --state closed` identically to completed.
JIRA_SPLIT_TRANSITION="Obsolete" \
MOCK_JIRA_STATUS_DONE=1 \
MOCK_JIRA_STATUS_NAME="Won't Fix" \
MOCK_JIRA_TRANSITIONS='{"transitions":[{"id":"51","name":"Done","to":{"name":"Done","statusCategory":{"key":"done"}}}]}' \
run_jira_test "jira-split-on-wont-fix-missing-transition-not-skipped" \
  '{"action":"split","reasoning":"re-triaging wont-fix as split","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "fullsend issues transition --tracker jira --project TESTPROJ --number 42 --state closed --fullsend-dir ${FULLSEND_DIR}"
if grep -qF "skipping transition" "${TMPDIR}/stdout.log"; then
  echo "FAIL: jira-split-on-wont-fix-missing-transition-not-skipped — should not skip in bash pre-flight for Won't Fix"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-on-wont-fix-missing-transition-no-early-skip"
fi
if grep -qF "::warning::Transition 'Obsolete' (from JIRA_SPLIT_TRANSITION) is not available on issue TESTPROJ-42; falling back to 'fullsend issues transition --state closed'" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-split-on-wont-fix-missing-transition-warning"
else
  echo "FAIL: jira-split-on-wont-fix-missing-transition-warning — expected fallback warning in stdout"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi

# Documented setup where all four transition variables share "Done" skips idempotently when already Done.
_saved_comp="${JIRA_COMPLETED_TRANSITION:-}"
_saved_dup="${JIRA_DUPLICATE_TRANSITION:-}"
_saved_np="${JIRA_NOT_PLANNED_TRANSITION:-}"
_saved_split="${JIRA_SPLIT_TRANSITION:-}"
export JIRA_COMPLETED_TRANSITION="Done"
export JIRA_DUPLICATE_TRANSITION="Done"
export JIRA_NOT_PLANNED_TRANSITION="Done"
export JIRA_SPLIT_TRANSITION="Done"
MOCK_JIRA_STATUS_DONE=1 \
run_jira_test_stdout "jira-all-four-done-idempotent-completed" \
  '{"action":"completed","reasoning":"all child issues closed","comment":"Done."}' \
  "is already in status 'Done' (done); skipping transition for reason 'completed'"
if grep -qF "issues transition" "${GH_LOG}"; then
  echo "FAIL: jira-all-four-done-idempotent-completed — expected no fullsend issues transition call"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-all-four-done-idempotent-completed-no-transition"
fi
export JIRA_COMPLETED_TRANSITION="${_saved_comp}"
export JIRA_DUPLICATE_TRANSITION="${_saved_dup}"
export JIRA_NOT_PLANNED_TRANSITION="${_saved_np}"
export JIRA_SPLIT_TRANSITION="${_saved_split}"
unset _saved_comp _saved_dup _saved_np _saved_split

# Jira: ready-for-triage in label_actions is refused like on GitHub and
# GitLab (#2082); the split's own sub-issue label (below) is unaffected.
run_jira_test_stdout "jira-ready-for-triage-refused" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Re-run triage.","actions":[{"action":"add","label":"ready-for-triage"}]}}' \
  "::warning::Refused to add control label 'ready-for-triage' -- control labels are managed by the triage pipeline"

# Jira split: triage dispatch adds ready-for-triage label to created sub-issues (#1123).
run_jira_test "jira-split-dispatches-triage" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  'fullsend-label-add TESTPROJ#999 [fs:triage:ready]'

run_jira_test_stdout "jira-split-dispatch-logged" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "Dispatching triage for sub-issue:"

# Jira split: every dispatch worked, and the comment says when the label
# that triage added starts triage, and when to add it again (#2527).
run_jira_test "jira-split-note-says-what-the-label-does" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  "${SPLIT_JIRA_NOTE}"

# Jira split: a failed triage dispatch asks for the ready-for-triage label,
# since on Jira a label is how to ask for triage (fullsend ADR 0096), but
# only on issues that triage has not commented on, as a failed dispatch may
# still have added the label (#2527).
echo "2" > "${TMPDIR}/mock-dispatch-fail-remaining"
run_jira_test "jira-split-dispatch-failure-asks-for-label" \
  '{"action":"split","reasoning":"bundles two independent features","sub_issues":[{"title":"Feature A","body":"Do A"},{"title":"Feature B","body":"Do B"}],"comment":"Splitting into two sub-issues."}' \
  '**Triage dispatch failed** (add the `fs:triage:ready` label to each of these issues that triage has not commented on):'
rm -f "${TMPDIR}/mock-dispatch-fail-remaining"
if grep -qF -- "/fs-triage" "${GH_LOG}"; then
  echo "FAIL: jira-split-dispatch-failure-omits-fs-triage — /fs-triage found in Jira comment"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-dispatch-failure-omits-fs-triage"
fi
# A failed dispatch keeps the note, which says what to do with a label
# still on a sub-issue (#2527).
if ! grep -qF -- "${SPLIT_JIRA_NOTE}" "${GH_LOG}"; then
  echo "FAIL: jira-split-dispatch-failure-keeps-note — Jira triage note missing"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-dispatch-failure-keeps-note"
fi

# Jira split: a multi-paragraph sub-issue body reaches the CLI unchanged on
# stdin (the CLI converts the Markdown to ADF), with the Jira issue type.
jira_multiline_run_dir="${TMPDIR}/run-jira-split-multiline-body"
mkdir -p "${jira_multiline_run_dir}/iteration-1/output"
printf '{"action":"split","reasoning":"two tasks","sub_issues":[{"title":"Task A","body":"line1\\nline2\\n\\nparagraph two"},{"title":"Task B","body":"simple body"}],"comment":"Splitting."}' \
  > "${jira_multiline_run_dir}/iteration-1/output/agent-result.json"
: > "${JIRA_CURL_LOG}"
: > "${GH_LOG}"
: > "${CLI_BODY_LOG}"
jira_multiline_exit=0
(cd "${jira_multiline_run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || jira_multiline_exit=$?
if [[ ${jira_multiline_exit} -ne 0 ]]; then
  echo "FAIL: jira-split-multiline-body — exit code ${jira_multiline_exit}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif ! grep -qF -- "fullsend issues create --tracker jira --project TESTPROJ --type Task --title Task A --body -" "${GH_LOG}"; then
  echo "FAIL: jira-split-multiline-body — create did not pass the body on stdin with --type Task"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
elif [[ "$(head -4 "${CLI_BODY_LOG}")" != $'line1\nline2\n\nparagraph two' ]]; then
  echo "FAIL: jira-split-multiline-body — body was not passed unchanged"
  cat "${CLI_BODY_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-split-multiline-body"
fi

# Jira uses the issue key as source and the project key as target.
# The CLI closes the source; the post-script does not.
: > "${JIRA_CURL_LOG}"
run_cli_case "jira-move-success" "$(move_fixture "OTHERPROJ")"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]]; then
  failure="exit code ${CLI_CASE_RC}"
elif grep -qF "gh issue close" "${GH_LOG}"; then
  failure="post-script closed the source issue"
elif [[ "$(grep -c "^fullsend-move " "${GH_LOG}")" -gt 1 ]]; then
  failure="fullsend issues move called more than once"
elif grep -qF "fullsend-create " "${GH_LOG}"; then
  failure="another move strategy was used"
elif grep -qE -- "--request (POST|PUT)" "${JIRA_CURL_LOG}"; then
  failure="Jira REST write sent"
elif ! grep -qF "fullsend issues move --tracker jira --source TESTPROJ-42 --target OTHERPROJ --fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}"; then
  failure="fullsend issues move not called with the Jira source, target and config dir"
elif ! grep -qF "**Moved to:** https://test.atlassian.net/browse/OTHERPROJ-7" "${GH_LOG}"; then
  failure="comment does not link the destination issue"
elif ! grep -qF "This belongs in another repository." "${GH_LOG}"; then
  failure="agent comment not posted"
elif ! grep -qF "fullsend-label-remove TESTPROJ#42 [ready-to-code]" "${GH_LOG}"; then
  failure="stale ready-to-code not cleared on the moved issue"
elif ! grep -qF "fullsend-label-remove TESTPROJ#42 [fs:code:ready]" "${GH_LOG}"; then
  failure="stale fs:code:ready not cleared on the moved issue"
fi
cli_case_result "jira-move-success" "${failure}"

# Closed Jira issues may reject edits. A completed move still gets its link,
# and classification actions cannot leak onto either issue.
jira_move_with_edits=$(move_fixture "OTHERPROJ" | jq -c '. + {
  label_actions:{reason:"API",actions:[{action:"add",label:"area/api"}]},
  component_actions:{reason:"Backend",actions:[{action:"add",component:"backend"}]}
}')
MOCK_JIRA_READ_ONLY=1 run_cli_case "jira-move-read-only" "${jira_move_with_edits}"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]] || ! grep -qF "**Moved to:** https://test.atlassian.net/browse/OTHERPROJ-7" "${GH_LOG}"; then
  failure="cleanup prevented the success comment"
elif ! grep -qF "::warning::Moved issue but could not clear needs-info" "${TMPDIR}/stdout.log"; then
  failure="failed cleanup was not reported"
elif grep -qE 'fullsend-label-add|fullsend-component-|issues (get|list-components)|Move failed' "${GH_LOG}"; then
  failure="applied classification edits or reported a failed move"
fi
cli_case_result "jira-move-read-only" "${failure}"

MOCK_FULLSEND_FAIL=1 run_cli_case "jira-move-comment-refused" "$(move_fixture "OTHERPROJ")"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]] || ! grep -qF "::warning::Moved issue but could not post" "${TMPDIR}/stdout.log"; then
  failure="a refused comment should only warn after a successful move"
elif ! grep -qF "Moved: https://test.atlassian.net/browse/OTHERPROJ-7" "${TMPDIR}/stdout.log"; then
  failure="destination missing from logs when comment failed"
fi
cli_case_result "jira-move-comment-refused" "${failure}"

# Both project keys may contain underscores.
ISSUE_URL="https://test.atlassian.net/browse/SRC_TEAM-42" \
  run_cli_case "jira-move-underscore-keys" "$(move_fixture "FOO_BAR")"
failure=""
if [[ ${CLI_CASE_RC} -ne 0 ]] || ! grep -qF "fullsend-move SRC_TEAM-42 -> FOO_BAR" "${GH_LOG}"; then
  failure="underscore keys did not reach the CLI"
elif ! grep -qF "**Moved to:** https://test.atlassian.net/browse/FOO_BAR-7" "${GH_LOG}"; then
  failure="missing destination link"
fi
cli_case_result "jira-move-underscore-keys" "${failure}"

# Exit 12 cannot tell us which project was refused.
for side in source destination; do
  : > "${JIRA_CURL_LOG}"
  if [[ "${side}" == source ]]; then
    target=OTHERPROJ
    MOCK_CLI_MOVE_DENY_SOURCE=1 run_cli_case "jira-move-denied-source" "$(move_fixture "${target}")"
  else
    target=DISALLOWEDPROJ
    run_cli_case "jira-move-denied-destination" "$(move_fixture "${target}")"
  fi
  failure=""
  if [[ ${CLI_CASE_RC} -ne 0 ]]; then
    failure="exit code ${CLI_CASE_RC}"
  elif grep -qE -- "--request (POST|PUT)" "${JIRA_CURL_LOG}"; then
    failure="Jira REST write sent"
  elif ! grep -qF "fullsend-move TESTPROJ-42 -> ${target}" "${GH_LOG}"; then
    failure="fullsend issues move not called"
  elif ! grep -qF "**Not moved: source or destination refused." "${GH_LOG}" \
      || ! grep -qF "source or destination refused" "${TMPDIR}/stdout.log"; then
    failure="refused move not reported in the comment and log"
  elif grep -qE 'add the destination|destination not allowed|Moved to:' "${GH_LOG}" "${TMPDIR}/stdout.log"; then
    failure="comment or log misreported a refused move"
  elif grep -qF -e "fullsend-label-remove TESTPROJ#42 [ready-to-code]" \
      -e "fullsend-label-remove TESTPROJ#42 [fs:code:ready]" "${GH_LOG}"; then
    failure="Code queue label was cleared although nothing was moved"
  fi
  cli_case_result "jira-move-denied-${side}" "${failure}"
done

# Exit 1 covers both permanent refusals and transient errors on Jira.
: > "${JIRA_CURL_LOG}"
MOCK_CLI_MOVE_FAIL=1 run_cli_case "jira-move-failure-fails-step" "$(move_fixture "OTHERPROJ")"
failure=""
if [[ ${CLI_CASE_RC} -eq 0 ]]; then
  failure="expected failure but got success"
elif grep -qE -- "--request (POST|PUT)" "${JIRA_CURL_LOG}"; then
  failure="Jira REST write sent"
elif ! grep -qF "fullsend-move TESTPROJ-42 -> OTHERPROJ" "${GH_LOG}"; then
  failure="fullsend issues move not called"
elif ! grep -qF "**Move failed:** the move to \`OTHERPROJ\` did not complete" "${GH_LOG}"; then
  failure="no error comment posted"
elif ! grep -qF "See the post-triage logs for the reason" "${GH_LOG}"; then
  failure="Jira move failure did not point to the logs"
elif grep -qiE 'ready-for-triage|fs:triage:ready|/fs-triage|retry|resumes' "${GH_LOG}"; then
  failure="promised a retry for a possibly permanent Jira failure"
elif ! grep -qF "fullsend issues move exited 1" "${TMPDIR}/stdout.log"; then
  failure="move failure not logged"
fi
cli_case_result "jira-move-failure-fails-step" "${failure}"

# Untrusted targets that cannot be a Jira project key are rejected before
# the CLI is called, and nothing is posted.
for jira_move_case in "github-path|other-org/other-repo" "same-project|TESTPROJ" "lowercase|otherproj" "leading-underscore|_FOO"; do
  jira_move_name="jira-move-rejects-target-${jira_move_case%%|*}"
  : > "${JIRA_CURL_LOG}"
  run_cli_case "${jira_move_name}" "$(move_fixture "${jira_move_case#*|}")"
  failure=""
  if [[ ${CLI_CASE_RC} -eq 0 ]]; then
    failure="expected failure but got success"
  elif grep -qF "fullsend-move " "${GH_LOG}"; then
    failure="fullsend issues move was called"
  elif grep -qF "issues post-comment" "${GH_LOG}"; then
    failure="a comment was posted"
  elif grep -qE -- "--request (POST|PUT)" "${JIRA_CURL_LOG}"; then
    failure="Jira REST write sent"
  elif ! grep -qE "ERROR: (move_to.target|move_to.target is the issue's own)" "${TMPDIR}/stdout.log"; then
    failure="target not rejected by the move handler"
  fi
  cli_case_result "${jira_move_name}" "${failure}"
done

# JIRA_CREATE_ISSUE_TYPE selects the issue type of created issues.
JIRA_CREATE_ISSUE_TYPE="Story" run_jira_test "jira-create-issue-type-override" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"ALLOWEDPROJ","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "fullsend issues create --tracker jira --project ALLOWEDPROJ --type Story --title Need X --body -"

# Jira prerequisites: cross-project creation goes through the CLI.
run_jira_test "jira-prerequisites-creates-allowed-issue" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"ALLOWEDPROJ","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  'fullsend-create ALLOWEDPROJ --title Need X --body We need X for downstream.'

# A create result carrying no issue URL must be reported as a failed create,
# not announced as created.
export MOCK_CLI_CREATE_NO_URL=1
run_jira_test_stdout "jira-prerequisites-create-without-key-warns" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"ALLOWEDPROJ","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "Failed to create issue"
unset MOCK_CLI_CREATE_NO_URL

# Jira prerequisites: a project the CLI refuses is reported as not allowed.
run_jira_test_stdout "jira-prerequisites-skips-disallowed-target" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"DISALLOWEDPROJ","title":"Need Y","body":"We need Y."}]},"comment":"Blocked on upstream work."}' \
  "::warning::Did not create issue in 'DISALLOWEDPROJ' — destination not allowed"

# --- JIRA_API_URL routing (#1876) ---
# With JIRA_API_URL set (as `fullsend run` exports it), the curl helpers send
# REST calls to the API gateway — trailing slash stripped. Comments, issue
# creation and label changes go through the config-backed fullsend CLI,
# which takes the site and gateway from tracker.jira in --fullsend-dir
# (#1900). The duplicate action's transition is the REST call.
JIRA_DUPLICATE_FIXTURE='{"action":"duplicate","reasoning":"same as TESTPROJ-10","duplicate_of":"TESTPROJ-10","comment":"This appears to be a duplicate of TESTPROJ-10."}'
JIRA_GATEWAY="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
export JIRA_API_URL="${JIRA_GATEWAY}/"
run_jira_test "jira-api-url-routes-rest-calls" \
  "${JIRA_DUPLICATE_FIXTURE}" \
  "${JIRA_GATEWAY}/rest/api/3/issue/TESTPROJ-42/transitions"
if grep -qF "atlassian.net/rest/api/3" "${JIRA_CURL_LOG}"; then
  echo "FAIL: jira-api-url-no-site-rest-calls — REST call sent to the site URL"
  cat "${JIRA_CURL_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-api-url-no-site-rest-calls"
fi
if grep -qF -- "--fullsend-dir ${FULLSEND_DIR} " "${GH_LOG}" \
  && ! grep -qE -- "--(jira-url|jira-email|token)" "${GH_LOG}"; then
  echo "PASS: jira-comment-uses-config-backed-cli"
else
  echo "FAIL: jira-comment-uses-config-backed-cli — expected --fullsend-dir and no --jira-url/--jira-email/--token"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
run_jira_test_stdout "jira-api-url-created-link-uses-site-url" \
  '{"action":"prerequisites","reasoning":"needs upstream fix","prerequisites":{"existing":[],"create":[{"repo":"ALLOWEDPROJ","title":"Need X","body":"We need X for downstream."}]},"comment":"Blocked on upstream work."}' \
  "Created: https://test.atlassian.net/browse/ALLOWEDPROJ-999"
if grep -qF -- "fullsend issues create --tracker jira --project ALLOWEDPROJ --type Task --title Need X --body - --fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}" \
  && ! grep -qE -- "--(jira-url|jira-email|token)" "${GH_LOG}"; then
  echo "PASS: jira-create-uses-config-backed-cli"
else
  echo "FAIL: jira-create-uses-config-backed-cli — expected the create through the CLI with --fullsend-dir"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
fi
unset JIRA_API_URL

# On a date(1) without %N support (BSD/macOS before nanosecond support), the
# comment marker must still be unique to this invocation — a literal "N" would
# repeat for every call in the same second and break the always-create-new
# contract. Self-contained so reordering cannot make it pass vacuously.
cat > "${MOCK_BIN}/date" <<'DATEMOCK'
#!/usr/bin/env bash
# Simulate a date(1) that does not understand %N.
if [[ "$1" == "+%s%N" ]]; then
  echo "$(/bin/date +%s)N"
  exit 0
fi
exec /bin/date "$@"
DATEMOCK
chmod +x "${MOCK_BIN}/date"
marker_dir="${TMPDIR}/run-jira-marker-without-nanoseconds"
# Must be an action that takes the always-create-new path (tracker_post_comment).
# `sufficient` and `in-progress` post sticky comments with fixed markers and
# would never exercise the timestamp marker at all.
marker_json='{"action":"question","reasoning":"this is a support question","comment":"Based on the docs, that mode is unsupported. Would you like to open a feature request?"}'
mkdir -p "${marker_dir}/iteration-1/output"
echo "${marker_json}" > "${marker_dir}/iteration-1/output/agent-result.json"
: > "${GH_LOG}"
marker_exit=0
# A CI run ID selects the run-scoped marker instead; clear it so the
# timestamp fallback is what gets exercised when this suite runs in CI.
(unset GITHUB_RUN_ID CI_PIPELINE_ID; cd "${marker_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || marker_exit=$?
rm -f "${MOCK_BIN}/date"
if [[ ${marker_exit} -ne 0 ]]; then
  echo "FAIL: jira-comment-marker-without-nanoseconds — post script exited ${marker_exit}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif ! grep -qE 'fullsend:triage-[0-9]' "${GH_LOG}"; then
  # Vacuity guard: a timestamp-based marker must actually have been emitted —
  # matching the fixed sticky markers here would make the check meaningless.
  echo "FAIL: jira-comment-marker-without-nanoseconds — no timestamp marker was emitted"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
elif grep -qE 'fullsend:triage-[0-9]*N' "${GH_LOG}"; then
  echo "FAIL: jira-comment-marker-without-nanoseconds — marker kept the literal %N"
  grep -o 'fullsend:triage-[^ ]*' "${GH_LOG}" | head -1
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-comment-marker-without-nanoseconds"
fi

# Jira sufficient action posts a comment and applies labels via curl.
run_jira_test "jira-sufficient-posts-comment" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "fullsend issues post-comment --tracker jira"

# Jira sufficient bug action applies bug label.
run_jira_test "jira-sufficient-bug-adds-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  'fullsend-label-add TESTPROJ#42 [fs:triage:category/bug]'

# Jira sufficient bug action with TRIAGE_AUTO_CODE=on applies ready-to-code.
run_jira_test "jira-sufficient-bug-ready-to-code" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  'fullsend-label-add TESTPROJ#42 [fs:code:ready]'

# The deferred-label path must not shell out to `gh` on Jira: REPO is a project
# key rather than an OWNER/REPO, and Jira has no label registry to create into.
# Self-contained (does not read a previous test's log) so that reordering or
# inserting tests cannot make this assertion pass vacuously.
jira_no_gh_dir="${TMPDIR}/run-jira-ready-to-code-skips-gh-label-create"
jira_no_gh_json='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}'
mkdir -p "${jira_no_gh_dir}/iteration-1/output"
echo "${jira_no_gh_json}" > "${jira_no_gh_dir}/iteration-1/output/agent-result.json"
: > "${JIRA_CURL_LOG}"
: > "${GH_LOG}"
jira_no_gh_exit=0
(cd "${jira_no_gh_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || jira_no_gh_exit=$?
if [[ ${jira_no_gh_exit} -ne 0 ]]; then
  echo "FAIL: jira-ready-to-code-skips-gh-label-create — post script exited ${jira_no_gh_exit}"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
elif ! grep -qF -- 'fullsend-label-add TESTPROJ#42 [fs:code:ready]' "${GH_LOG}"; then
  # Guard against the assertion going vacuous: the deferred label must actually
  # have been applied for "no gh call" to mean anything.
  echo "FAIL: jira-ready-to-code-skips-gh-label-create — deferred ready-to-code label was never applied"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
elif grep -q "label create" "${GH_LOG}"; then
  echo "FAIL: jira-ready-to-code-skips-gh-label-create — gh label create ran on the Jira path"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-ready-to-code-skips-gh-label-create"
fi

# Jira sufficient feature action applies triaged label (not ready-to-code).
run_jira_test "jira-sufficient-feature-gets-triaged" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature."}' \
  'fullsend-label-add TESTPROJ#42 [fs:triage:triaged]'

# Jira: the sufficient footer names no /fs-code (fullsend ADR 0096). When
# triage promoted the issue, it says when the fs:code:ready that triage
# added starts the code agent, and asks for the label again only if it is
# still on the issue 30 minutes later, with no earlier code run going in
# the last 30 minutes and no comment from the code agent since the triage
# comment (#2527).
# Otherwise it asks for the label.
JIRA_PROMOTED_STEP='- Triage added the `fs:code:ready` label. Where labels that triage adds can start the code agent (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the code agent starts within a few minutes, and the label comes off the issue as the run starts.'
JIRA_PROMOTED_RETRY='- If the issue still has the label 30 minutes later, the code agent has not commented since this comment, and no earlier code run is still going or ended less than 30 minutes ago ([check whether it has ended](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#check-whether-a-code-run-has-ended); run-status comments from triage do not count), remove the label and add it again to have the code agent open a pull request for this issue. If there is such a run, wait until 30 minutes after it ends: on a GitLab target, a code run that this label asked for waits for it, with the label still on.'
JIRA_NEXT_STEP='- Add the `fs:code:ready` label to have the code agent open a pull request for this issue. If the issue already has the label, remove it and add it again.'
# check_jira_footer NAME LABEL LINE — the last Jira run asked the CLI to add
# LABEL, and its comment has LINE, names no /fs-code and claims no dispatch.
check_jira_footer() {
  if ! grep -qF -- "fullsend-label-add TESTPROJ#42 [$2]" "${GH_LOG}" \
     || ! grep -qF -- "$3" "${GH_LOG}" \
     || grep -qF -- "/fs-code" "${GH_LOG}" || grep -qF -- "was dispatched" "${GH_LOG}"; then
    echo "FAIL: $1 — expected the $2 label and the footer line, and no /fs-code or dispatch claim"
    cat "${GH_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: $1"
  fi
}
run_jira_test "jira-promoted-footer-says-label-added" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}' \
  "${JIRA_PROMOTED_STEP}"
check_jira_footer "jira-promoted-footer-omits-fs-code" "fs:code:ready" "${JIRA_PROMOTED_RETRY}"
if grep -qF -- 'If the issue already has the label' "${GH_LOG}"; then
  echo "FAIL: jira-promoted-footer-drops-plain-ask — the ask to add the label at once is still there"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-promoted-footer-drops-plain-ask"
fi
run_jira_test "jira-triaged-footer-asks-for-label" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Add dark mode","severity":"medium","category":"feature","problem":"No dark mode","root_cause_hypothesis":"Not implemented","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Add theme toggle","proposed_test_case":"test_dark_mode"},"comment":"## Triage Summary\n\nThis is a feature."}' \
  "${JIRA_NEXT_STEP}"
check_jira_footer "jira-triaged-footer-omits-fs-code" "fs:triage:triaged" "${JIRA_NEXT_STEP}"
# A refused fs:code:ready is not on the issue, so the footer asks for the
# label and does not say that triage added it (#2527).
printf '%s\n' "fs:code:ready" > "${MOCK_CLI_DENY_LABELS}"
run_jira_test "jira-denied-ready-to-code-asks-for-label" \
  "${AUTO_CODE_BUG_FIXTURE}" \
  "${JIRA_NEXT_STEP}"
rm -f "${MOCK_CLI_DENY_LABELS}"
if ! grep -qF -- '`fs:code:ready` (add)' "${GH_LOG}" || grep -qF -- "Triage added" "${GH_LOG}"; then
  echo "FAIL: jira-denied-ready-to-code-not-announced — expected the refusal listed and no claim that triage added the label"
  cat "${GH_LOG}"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: jira-denied-ready-to-code-not-announced"
fi
# A skip label that label_actions adds withholds promotion (#2076), and the
# footer then asks for the label (#2527).
touch "${MOCK_ISSUE_LABELS_PERSIST}"
TRIAGE_SKIP_LABELS=needs-design run_jira_test "jira-skip-label-footer-asks-for-label" \
  "${SKIP_VIA_LABEL_ACTIONS_FIXTURE}" \
  "${JIRA_NEXT_STEP}"
check_jira_footer "jira-skip-label-footer-omits-fs-code" "fs:triage:triaged" "${JIRA_NEXT_STEP}"
rm -f "${MOCK_ISSUE_LABELS_PERSIST}"
: > "${MOCK_ISSUE_LABELS_FILE}"

# Jira in-progress action posts a sticky comment via fullsend.
run_jira_test "jira-in-progress-posts-sticky-comment" \
  '{"action":"in-progress","reasoning":"PR linked to issue","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  "fullsend issues post-comment --tracker jira"

# Jira in-progress action adds pr-open label.
run_jira_test "jira-in-progress-adds-pr-open" \
  '{"action":"in-progress","reasoning":"PR linked to issue","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  'fullsend-label-add TESTPROJ#42 [fs:code:pr-open]'

# Jira in-progress action removes stale labels.
run_jira_test "jira-in-progress-removes-blocked" \
  '{"action":"in-progress","reasoning":"PR linked to issue","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}' \
  'fullsend-label-remove TESTPROJ#42 [blocked]'

# Jira question action posts a comment via fullsend.
run_jira_test "jira-question-posts-comment" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the docs, this is not currently supported."}' \
  "fullsend issues post-comment --tracker jira"

# Jira question action adds question label.
run_jira_test "jira-question-adds-label" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the docs, this is not currently supported."}' \
  'fullsend-label-add TESTPROJ#42 [fs:triage:question]'

# Jira question action removes stale labels.
run_jira_test "jira-question-removes-needs-info" \
  '{"action":"question","reasoning":"issue is asking a question","comment":"Based on the docs, this is not currently supported."}' \
  'fullsend-label-remove TESTPROJ#42 [needs-info]'

# Jira not-planned fails loudly (not silently) when its transition is unconfigured.
unset JIRA_NOT_PLANNED_TRANSITION
run_jira_test "jira-close-transition-not-configured-fails" \
  '{"action":"not-planned","reasoning":"out of scope","comment":"This request is out of scope."}' \
  "" \
  "true"
export JIRA_NOT_PLANNED_TRANSITION="Not Planned"

# Jira duplicate self-reference: duplicate_of matching the current ISSUE_NUMBER
# (TESTPROJ-42) is rejected, just as integer self-references are for GitHub.
run_jira_test "jira-duplicate-self-reference-fails" \
  '{"action":"duplicate","reasoning":"same issue","duplicate_of":"TESTPROJ-42","comment":"Duplicate of itself."}' \
  "" \
  "true"

# Jira label error propagation: when a label change fails for a reason other
# than a refusal, the script fails rather than silently swallowing it.
touch "${MOCK_CLI_LABEL_FAIL}"
run_jira_test "jira-label-put-failure-propagates" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
rm -f "${MOCK_CLI_LABEL_FAIL}"

# A Jira label change the CLI refuses is listed in the comment (Jira users
# do not see workflow annotations) and the run continues.
printf '%s\n' "fs:triage:needs-info" > "${MOCK_CLI_DENY_LABELS}"
run_jira_test "jira-denied-label-reported" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  '`fs:triage:needs-info` (add)'
rm -f "${MOCK_CLI_DENY_LABELS}"

# --- Jira component_actions tests (#1073) ---

# Jira component_actions: add action adds the component through the CLI.
run_jira_test "jira-component-actions-add" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","component_actions":{"reason":"Backend component applies to this API bug.","actions":[{"action":"add","component":"backend"}]}}' \
  'fullsend-component-add TESTPROJ#42 [backend]'

# Jira component_actions: remove action removes the component.
run_jira_test "jira-component-actions-remove" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","component_actions":{"reason":"Removing stale component.","actions":[{"action":"remove","component":"existing-component"}]}}' \
  'fullsend-component-remove TESTPROJ#42 [existing-component]'

# Jira component_actions: reason is appended to comment.
run_jira_test "jira-component-actions-reason-appended" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","component_actions":{"reason":"Backend component applies.","actions":[{"action":"add","component":"backend"}]}}' \
  "Backend component applies."

# Jira component_actions: works alongside label_actions.
run_jira_test "jira-component-actions-with-labels" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Area label.","actions":[{"action":"add","label":"area-api"}]},"component_actions":{"reason":"Backend component.","actions":[{"action":"add","component":"backend"}]}}' \
  'fullsend-component-add TESTPROJ#42 [backend]'

# GitHub ignores component_actions (not supported on GitHub tracker).
export FULLSEND_TRACKER="github"
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
export GH_TOKEN="fake-token"
unset JIRA_USER_EMAIL JIRA_TOKEN JIRA_COMPLETED_TRANSITION JIRA_DUPLICATE_TRANSITION JIRA_NOT_PLANNED_TRANSITION JIRA_SPLIT_TRANSITION

run_test_stdout "github-component-actions-ignored" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","component_actions":{"reason":"Backend component.","actions":[{"action":"add","component":"backend"}]}}' \
  "Ignoring component_actions"

# Restore Jira tracker for subsequent tests.
export FULLSEND_TRACKER="jira"
export ISSUE_URL="https://test.atlassian.net/browse/TESTPROJ-42"
export JIRA_USER_EMAIL="triage@example.com"
export JIRA_TOKEN="fake-jira-token"
export FULLSEND_DIR="${TMPDIR}/dot-fullsend"
export JIRA_COMPLETED_TRANSITION="Closed"
export JIRA_DUPLICATE_TRANSITION="Duplicate"
export JIRA_NOT_PLANNED_TRANSITION="Not Planned"
export JIRA_SPLIT_TRANSITION="Done"
unset GH_TOKEN

# --- Jira credential guard tests (#876, #1900) ---
# Verify that the source-time :? guard rejects an unset/empty JIRA_TOKEN
# before any API call is made. JIRA_USER_EMAIL is optional and selects the
# auth mode.

unset JIRA_TOKEN
run_jira_test "jira-missing-token-fails" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
export JIRA_TOKEN="fake-jira-token"

export JIRA_TOKEN=""
run_jira_test "jira-empty-token-fails" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
export JIRA_TOKEN="fake-jira-token"

# Bot user: Basic auth for REST calls, and the CLI gets FULLSEND_JIRA_EMAIL.
# The duplicate action transitions the issue over REST.
: > "${FULLSEND_ENV_LOG}"
run_jira_test "jira-email-uses-basic-auth" \
  "${JIRA_DUPLICATE_FIXTURE}" \
  "--user triage@example.com:fake-jira-token"
if grep -qF "token=fake-jira-token email=triage@example.com" "${FULLSEND_ENV_LOG}" \
  && ! grep -qF -- "--oauth2-bearer" "${JIRA_CURL_LOG}"; then
  echo "PASS: jira-email-cli-gets-email"
else
  echo "FAIL: jira-email-cli-gets-email — CLI did not get FULLSEND_JIRA_EMAIL, or Bearer was sent"
  cat "${FULLSEND_ENV_LOG}" "${JIRA_CURL_LOG}"
  FAILURES=$((FAILURES + 1))
fi

# Service account: an unset, empty, or blank email selects Bearer auth for
# the REST calls and gives the CLI no FULLSEND_JIRA_EMAIL, even when one is
# inherited; never an empty-user Basic header.
for email_case in unset empty blank; do
  case "${email_case}" in
    unset) unset JIRA_USER_EMAIL ;;
    empty) export JIRA_USER_EMAIL="" ;;
    blank) export JIRA_USER_EMAIL="  " ;;
  esac
  : > "${FULLSEND_ENV_LOG}"
  FULLSEND_JIRA_EMAIL="inherited@example.com" run_jira_test "jira-email-${email_case}-uses-bearer-auth" \
    "${JIRA_DUPLICATE_FIXTURE}" \
    "--oauth2-bearer fake-jira-token"
  if grep -qF -- "--user" "${JIRA_CURL_LOG}" \
    || ! grep -qF "token=fake-jira-token email=unset" "${FULLSEND_ENV_LOG}" \
    || grep -qF "email=inherited" "${FULLSEND_ENV_LOG}"; then
    echo "FAIL: jira-email-${email_case}-no-basic-auth — Basic auth or a CLI email without a configured email"
    cat "${FULLSEND_ENV_LOG}" "${JIRA_CURL_LOG}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: jira-email-${email_case}-no-basic-auth"
  fi
done
export JIRA_USER_EMAIL="triage@example.com"

# --- OAuth 2.0 client credentials (#1926) ---
# With only the client credentials, REST calls send a minted Bearer token to
# JIRA_API_URL, the CLI gets the client variables and no token or email,
# and the secret reaches no command line and no output. The curl mock is
# wrapped to answer the Atlassian token endpoint (body on stdin).
JIRA_CLIENT_SECRET_VALUE="client-secret-DO-NOT-LEAK"
mv "${MOCK_BIN}/curl" "${TMPDIR}/curl-before-client"
cat > "${MOCK_BIN}/curl" <<CURLMOCK
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\${arg}" == "https://auth.atlassian.com/oauth/token" ]]; then
    echo "curl \$*" >> "${JIRA_CURL_LOG}"
    cat > /dev/null
    printf '{"access_token":"minted-access-token","expires_in":3600}\n200'
    exit 0
  fi
done
exec "${TMPDIR}/curl-before-client" "\$@"
CURLMOCK
chmod +x "${MOCK_BIN}/curl"
export JIRA_TOKEN=""
export FULLSEND_JIRA_CLIENT_ID="client-id-1"
export FULLSEND_JIRA_CLIENT_SECRET="${JIRA_CLIENT_SECRET_VALUE}"
export JIRA_API_URL="https://api.atlassian.com/ex/jira/cloud-1"
: > "${FULLSEND_ENV_LOG}"
run_jira_test "jira-client-credentials-uses-minted-token" \
  "${JIRA_DUPLICATE_FIXTURE}" \
  "--oauth2-bearer minted-access-token"
if grep -qF "token=unset email=unset client-id=client-id-1 client-secret=set" "${FULLSEND_ENV_LOG}" \
  && grep -F -- "--oauth2-bearer minted-access-token" "${JIRA_CURL_LOG}" | grep -qF "${JIRA_API_URL}/rest/api/3/" \
  && ! grep -qF -- "--user" "${JIRA_CURL_LOG}" \
  && grep -qx "::add-mask::minted-access-token" "${TMPDIR}/stdout.log" \
  && ! grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${JIRA_CURL_LOG}" "${GH_LOG}" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-client-credentials-cli-env-and-secret-hidden"
else
  echo "FAIL: jira-client-credentials-cli-env-and-secret-hidden — expected client vars for the CLI, a masked Bearer token to JIRA_API_URL, and no secret in argv or output"
  cat "${FULLSEND_ENV_LOG}" "${JIRA_CURL_LOG}" "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
# No JIRA_API_URL: no fallback to JIRA_BASE_URL.
unset JIRA_API_URL
run_jira_test "jira-client-credentials-without-api-url-fails" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
# A token next to client credentials fails.
export JIRA_API_URL="https://api.atlassian.com/ex/jira/cloud-1"
export JIRA_TOKEN="fake-jira-token"
run_jira_test "jira-token-and-client-credentials-fail" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "" \
  "true"
if grep -qF "not both" "${TMPDIR}/stdout.log" && ! grep -qF "${JIRA_CLIENT_SECRET_VALUE}" "${TMPDIR}/stdout.log"; then
  echo "PASS: jira-token-and-client-credentials-error-names-variables"
else
  echo "FAIL: jira-token-and-client-credentials-error-names-variables"
  cat "${TMPDIR}/stdout.log"
  FAILURES=$((FAILURES + 1))
fi
unset FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET JIRA_API_URL
mv "${TMPDIR}/curl-before-client" "${MOCK_BIN}/curl"

# Without FULLSEND_DIR, the comment, like the label changes, uses the config
# checkout in the CI workspace for tracker.jira.
unset FULLSEND_DIR
run_jira_test "jira-missing-fullsend-dir-uses-workspace-config" \
  '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}' \
  "--result - --fullsend-dir ${WORKSPACE}"
export FULLSEND_DIR="${TMPDIR}/dot-fullsend"

# --- Jira work-item output tests (#1841) ---
# Jira-sourced runs get their identity from FULLSEND_WORK_ITEM_SOURCE/KEY/URL.
# These cover routing, retry idempotency, bot identity, write-failure
# visibility, and reporting of updates Jira could not apply.

# Failure switches: the fullsend mock above fails the components read under
# MOCK_JIRA_FAIL_COMPONENTS, label removals under MOCK_JIRA_FAIL_LABEL_REMOVE
# and comment posting under MOCK_FULLSEND_FAIL.
cat > "${MOCK_BIN}/curl" <<CURLMOCK
#!/usr/bin/env bash
echo "curl \$*" >> "${JIRA_CURL_LOG}"
exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

JIRA_INSUFFICIENT_JSON='{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}'

# Run post-triage once with the given result JSON. Leaves the exit code in
# JIRA_CASE_RC and the call logs in GH_LOG / JIRA_CURL_LOG.
run_jira_case() {
  local test_name="$1"
  local json_content="$2"
  local run_dir="${TMPDIR}/run-${test_name}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json_content}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${JIRA_CURL_LOG}"
  : > "${GH_LOG}"
  JIRA_CASE_RC=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || JIRA_CASE_RC=$?
}

# Cases that change env run in subshells, so failures are recorded in a file
# and added to FAILURES after the last case.
JIRA_CASE_FAILURES="${TMPDIR}/jira-case-failures"
: > "${JIRA_CASE_FAILURES}"
jira_case_fail() {
  echo "FAIL: $1 — $2"
  echo "stdout:"; cat "${TMPDIR}/stdout.log"
  echo "fullsend/gh calls:"; cat "${GH_LOG}"
  echo "$1" >> "${JIRA_CASE_FAILURES}"
}

# Identity comes only from the FULLSEND_WORK_ITEM_* contract: no tracker,
# no ISSUE_URL, no ISSUE_NUMBER.
WI_URL="https://test.atlassian.net/browse/TESTPROJ-42"
# shellcheck disable=SC2030
(
  unset FULLSEND_TRACKER ISSUE_URL ISSUE_NUMBER
  export FULLSEND_WORK_ITEM_SOURCE=jira FULLSEND_WORK_ITEM_KEY=TESTPROJ-42 FULLSEND_WORK_ITEM_URL="${WI_URL}"
  run_jira_case "jira-work-item-source-routes-to-jira" "${JIRA_INSUFFICIENT_JSON}"
  if [[ ${JIRA_CASE_RC} -ne 0 ]]; then
    jira_case_fail "jira-work-item-source-routes-to-jira" "exit code ${JIRA_CASE_RC}"
  elif ! grep -qF -- "issues post-comment --tracker jira --project TESTPROJ --number 42" "${GH_LOG}" \
       || ! grep -qF -- "--fullsend-dir ${FULLSEND_DIR}" "${GH_LOG}" \
       || grep -q "^gh " "${GH_LOG}"; then
    jira_case_fail "jira-work-item-source-routes-to-jira" "comment not posted to TESTPROJ-42 via the Jira tracker"
  else
    echo "PASS: jira-work-item-source-routes-to-jira"
  fi
)

# A key that disagrees with the URL, an explicit non-Jira tracker, or an
# ISSUE_URL for a different issue must stop the run before any write.
for case_spec in \
  "jira-work-item-key-mismatch-fails|FULLSEND_WORK_ITEM_KEY=TESTPROJ-7" \
  "jira-work-item-tracker-conflict-fails|FULLSEND_TRACKER=github" \
  "jira-work-item-issue-url-conflict-fails|ISSUE_URL=https://test.atlassian.net/browse/TESTPROJ-43" \
  "jira-work-item-empty-key-fails|FULLSEND_WORK_ITEM_KEY=" \
  "jira-work-item-empty-url-fails|FULLSEND_WORK_ITEM_URL="; do
  case_name="${case_spec%%|*}"
  case_env="${case_spec#*|}"
  # shellcheck disable=SC2030,SC2031
  (
    unset FULLSEND_TRACKER ISSUE_URL
    export FULLSEND_WORK_ITEM_SOURCE=jira FULLSEND_WORK_ITEM_KEY=TESTPROJ-42 FULLSEND_WORK_ITEM_URL="${WI_URL}"
    export "${case_env?}"
    run_jira_case "${case_name}" "${JIRA_INSUFFICIENT_JSON}"
    if [[ ${JIRA_CASE_RC} -eq 0 ]]; then
      jira_case_fail "${case_name}" "expected failure but got success"
    elif [[ -s "${GH_LOG}" || -s "${JIRA_CURL_LOG}" ]]; then
      jira_case_fail "${case_name}" "a tracker write happened before the identity check failed"
    else
      echo "PASS: ${case_name} (expected failure, got exit code ${JIRA_CASE_RC})"
    fi
  )
done

# Extract the --marker value of the single comment write in GH_LOG.
jira_comment_marker() {
  grep -o -- '--marker <!-- fullsend:[^ ]* -->' "${GH_LOG}"
}

# Retry marker: re-running the same CI run reuses the run-scoped marker, so
# it matches no other run's comment.
(
  export GITHUB_RUN_ID=424242
  unset CI_PIPELINE_ID
  run_jira_case "jira-retry-same-run-first" "${JIRA_INSUFFICIENT_JSON}"
  first_marker="$(jira_comment_marker)"
  run_jira_case "jira-retry-same-run-second" "${JIRA_INSUFFICIENT_JSON}"
  second_marker="$(jira_comment_marker)"
  if [[ "${first_marker}" != "--marker <!-- fullsend:triage-run-424242 -->" || "${second_marker}" != "${first_marker}" ]]; then
    jira_case_fail "jira-retry-reuses-run-marker" "markers differ across a retry: '${first_marker}' vs '${second_marker}'"
  else
    echo "PASS: jira-retry-reuses-run-marker"
  fi
)

# GitLab job retries keep CI_PIPELINE_ID.
(
  unset GITHUB_RUN_ID
  export CI_PIPELINE_ID=9001
  run_jira_case "jira-retry-gitlab-pipeline" "${JIRA_INSUFFICIENT_JSON}"
  if [[ "$(jira_comment_marker)" != "--marker <!-- fullsend:triage-run-9001 -->" ]]; then
    jira_case_fail "jira-retry-uses-gitlab-pipeline-marker" "unexpected marker '$(jira_comment_marker)'"
  else
    echo "PASS: jira-retry-uses-gitlab-pipeline-marker"
  fi
)

# Separate triage runs (no shared run ID) still get separate comments.
(
  unset GITHUB_RUN_ID CI_PIPELINE_ID
  run_jira_case "jira-new-run-first" "${JIRA_INSUFFICIENT_JSON}"
  first_marker="$(jira_comment_marker)"
  run_jira_case "jira-new-run-second" "${JIRA_INSUFFICIENT_JSON}"
  second_marker="$(jira_comment_marker)"
  if [[ -z "${first_marker}" || "${first_marker}" == "${second_marker}" ]]; then
    jira_case_fail "jira-separate-runs-get-separate-comments" "markers should differ: '${first_marker}' vs '${second_marker}'"
  else
    echo "PASS: jira-separate-runs-get-separate-comments"
  fi
)

# Bot-loop prevention: every comment is written by the configured fullsend
# Jira account (the identity the Jira poller recognizes as its own) and
# carries a fullsend marker, so it never reads as a human comment.
: > "${FULLSEND_ENV_LOG}"
run_jira_case "jira-comment-uses-bot-identity" "${JIRA_INSUFFICIENT_JSON}"
if [[ ${JIRA_CASE_RC} -ne 0 ]]; then
  jira_case_fail "jira-comment-uses-bot-identity" "exit code ${JIRA_CASE_RC}"
elif ! grep -qF "token=fake-jira-token email=triage@example.com" "${FULLSEND_ENV_LOG}" || [[ -z "$(jira_comment_marker)" ]]; then
  jira_case_fail "jira-comment-uses-bot-identity" "comment not written as the configured Jira account with a fullsend marker"
else
  echo "PASS: jira-comment-uses-bot-identity"
fi

# Write-failure visibility: a failed label removal fails the step before the
# comment is posted, instead of being swallowed.
(
  export MOCK_JIRA_FAIL_LABEL_REMOVE=1
  run_jira_case "jira-label-remove-failure-fails-step" "${JIRA_INSUFFICIENT_JSON}"
  if [[ ${JIRA_CASE_RC} -eq 0 ]]; then
    jira_case_fail "jira-label-remove-failure-fails-step" "expected failure but got success"
  elif ! grep -qF "failed to remove label" "${TMPDIR}/stdout.log"; then
    jira_case_fail "jira-label-remove-failure-fails-step" "missing label-removal error"
  elif grep -qF "Post-triage complete." "${TMPDIR}/stdout.log"; then
    jira_case_fail "jira-label-remove-failure-fails-step" "reported completion despite the failed write"
  else
    echo "PASS: jira-label-remove-failure-fails-step (expected failure, got exit code ${JIRA_CASE_RC})"
  fi
)

# A failed comment write fails the step.
(
  export MOCK_FULLSEND_FAIL=1
  run_jira_case "jira-comment-failure-fails-step" "${JIRA_INSUFFICIENT_JSON}"
  if [[ ${JIRA_CASE_RC} -eq 0 ]]; then
    jira_case_fail "jira-comment-failure-fails-step" "expected failure but got success"
  elif grep -qF "Post-triage complete." "${TMPDIR}/stdout.log"; then
    jira_case_fail "jira-comment-failure-fails-step" "reported completion despite the failed write"
  else
    echo "PASS: jira-comment-failure-fails-step (expected failure, got exit code ${JIRA_CASE_RC})"
  fi
)

# Unsupported mappings are listed in the Jira comment, not just the log.
# area-api is not in the mock CLI's label catalog, so it is not in use on
# the site.
run_jira_case "jira-unapplied-label-reported" \
  '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Area label.","actions":[{"action":"add","label":"area-api"}]}}'
if [[ ${JIRA_CASE_RC} -ne 0 ]]; then
  jira_case_fail "jira-unapplied-label-reported" "exit code ${JIRA_CASE_RC}"
elif ! grep -qF '**Not applied in Jira:**' "${GH_LOG}" || ! grep -qF 'Label `area-api` was not added' "${GH_LOG}"; then
  jira_case_fail "jira-unapplied-label-reported" "skipped label not listed in the Jira comment"
else
  echo "PASS: jira-unapplied-label-reported"
fi

# shellcheck disable=SC2030
(
  export MOCK_JIRA_FAIL_COMPONENTS=1
  run_jira_case "jira-unapplied-components-reported" \
    '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","component_actions":{"reason":"Backend component.","actions":[{"action":"add","component":"backend"}]}}'
  if [[ ${JIRA_CASE_RC} -ne 0 ]]; then
    jira_case_fail "jira-unapplied-components-reported" "exit code ${JIRA_CASE_RC}"
  elif ! grep -qF 'Component changes were not applied' "${GH_LOG}"; then
    jira_case_fail "jira-unapplied-components-reported" "skipped component changes not listed in the Jira comment"
  else
    echo "PASS: jira-unapplied-components-reported"
  fi
)

# Forge-originated output is unchanged: a skipped label on GitHub adds no
# Jira section to the comment.
# shellcheck disable=SC2030
(
  export FULLSEND_TRACKER="github" ISSUE_URL="https://github.com/test-org/test-repo/issues/42" GH_TOKEN="fake-token"
  run_jira_case "github-skipped-label-no-jira-section" \
    '{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady.","label_actions":{"reason":"Area label.","actions":[{"action":"add","label":"not-a-repo-label"}]}}'
  if [[ ${JIRA_CASE_RC} -ne 0 ]]; then
    jira_case_fail "github-skipped-label-no-jira-section" "exit code ${JIRA_CASE_RC}"
  elif grep -qF 'Not applied in Jira' "${GH_LOG}"; then
    jira_case_fail "github-skipped-label-no-jira-section" "GitHub comment gained the Jira-only section"
  else
    echo "PASS: github-skipped-label-no-jira-section"
  fi
)

FAILURES=$((FAILURES + $(wc -l < "${JIRA_CASE_FAILURES}")))

# --- Label modes per tracker (#2349) ---
# The same orchestration runs for GitHub, GitLab and Jira: agent-proposed
# labels use `add-label --only-if-exists` (exit 13 = not applied), managed
# labels pass --description/--color to the CLI's create-if-missing default,
# and no script-side label catalog lookup or label creation happens. The
# mock CLI knows the labels in MOCK_CLI_KNOWN_LABELS.

LABEL_MODES_CURL_LOG="${TMPDIR}/label-modes-curl.log"
cat > "${MOCK_BIN}/curl" <<CURLMOCK
#!/usr/bin/env bash
echo "curl \$*" >> "${LABEL_MODES_CURL_LOG}"
URL=""
for arg in "\$@"; do
  [[ "\${arg}" =~ ^https:// ]] && URL="\${arg}"
done
case "\${URL}" in
  */user) echo '{"username":"fullsend-bot"}' ;;
  */notes\?*) echo '[]' ;;
esac
exit 0
CURLMOCK
chmod +x "${MOCK_BIN}/curl"

LABEL_MODES_FAILURES="${TMPDIR}/label-modes-failures"
: > "${LABEL_MODES_FAILURES}"

# label_modes_case TRACKER NAME JSON — run post-triage for TRACKER. Leaves the
# exit code in LM_RC, the CLI's project in LM_PROJECT, and every comment
# body and call in LM_CALLS. Called only in a per-tracker subshell, so the
# exports do not leak into later tests.
# shellcheck disable=SC2031
label_modes_case() {
  local tracker="$1" name="$2" json="$3"
  case "${tracker}" in
    github)
      export ISSUE_URL="https://github.com/test-org/test-repo/issues/42" GH_TOKEN="fake-token"
      LM_PROJECT="test-org/test-repo"
      ;;
    gitlab)
      export ISSUE_URL="https://gitlab.com/test-group/test-project/-/issues/42"
      export GITLAB_TOKEN="fake-gitlab-token" CI_SERVER_HOST="gitlab.com"
      unset CI_SERVER_URL
      LM_PROJECT="test-group/test-project"
      ;;
    jira)
      export ISSUE_URL="https://test.atlassian.net/browse/TESTPROJ-42"
      export JIRA_TOKEN="fake-jira-token" JIRA_USER_EMAIL="triage@example.com"
      export FULLSEND_DIR="${TMPDIR}/dot-fullsend"
      LM_PROJECT="TESTPROJ"
      ;;
  esac
  export FULLSEND_TRACKER="${tracker}"
  LM_NAME="${tracker}-${name}"
  local run_dir="${TMPDIR}/run-label-modes-${LM_NAME}"
  mkdir -p "${run_dir}/iteration-1/output"
  echo "${json}" > "${run_dir}/iteration-1/output/agent-result.json"
  : > "${GH_LOG}"
  : > "${LABEL_MODES_CURL_LOG}"
  LM_RC=0
  (cd "${run_dir}" && bash "${POST_SCRIPT}") > "${TMPDIR}/stdout.log" 2>&1 || LM_RC=$?
  LM_CALLS="$(cat "${GH_LOG}" "${LABEL_MODES_CURL_LOG}")"
}

label_modes_fail() {
  echo "FAIL: label-modes-${LM_NAME} — $1"
  echo "stdout:"; cat "${TMPDIR}/stdout.log"
  echo "calls:"; printf '%s\n' "${LM_CALLS}"
  echo "${LM_NAME}" >> "${LABEL_MODES_FAILURES}"
}

# Fails when the run looked up the tracker's label catalog or created a label
# itself instead of leaving both to the CLI.
label_modes_no_catalog() {
  if grep -E 'gh api repos/[^ ]+/labels( |$)|gh label create|/labels(\?| |$)|/rest/api/3/label' <<<"${LM_CALLS}" \
      | grep -vE '/issues/[0-9]+/labels' | grep -q .; then
    label_modes_fail "script-side label catalog lookup or label creation"
    return 1
  fi
}

lm_label_json() {
  printf '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?","label_actions":{"reason":"Area label applies.","actions":[{"action":"add","label":"%s"}]}}' "$1"
}
LM_IN_PROGRESS_JSON='{"action":"in-progress","reasoning":"PR linked to issue","pull_requests":[{"url":"https://github.com/test-org/test-repo/pull/50"}],"comment":"An open PR is already addressing this issue."}'

for lm_tracker in github gitlab jira; do
  (
    # Existing label: added with --only-if-exists and reported.
    label_modes_case "${lm_tracker}" "existing-label-applied" "$(lm_label_json area/api)"
    if [[ ${LM_RC} -ne 0 ]]; then
      label_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend issues add-label --tracker ${lm_tracker} --project ${LM_PROJECT} --number 42 --label area/api --only-if-exists" <<<"${LM_CALLS}"; then
      label_modes_fail "area/api not added with --only-if-exists"
    elif ! grep -qF -- "**Labels:** Area label applies." <<<"${LM_CALLS}"; then
      label_modes_fail "label reason not appended to the comment"
    elif label_modes_no_catalog; then
      echo "PASS: label-modes-${LM_NAME}"
    fi

    # Missing label: the CLI skips it (exit 13); warned, not counted as
    # applied, and not reported as a denial.
    label_modes_case "${lm_tracker}" "missing-label-skipped" "$(lm_label_json no-such-label)"
    if [[ ${LM_RC} -ne 0 ]]; then
      label_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "--label no-such-label --only-if-exists" <<<"${LM_CALLS}"; then
      label_modes_fail "no-such-label not tried with --only-if-exists"
    elif ! grep -qF -- "::warning::Skipping label 'no-such-label' -- does not exist in repo (will not auto-create)" "${TMPDIR}/stdout.log"; then
      label_modes_fail "missing skip warning"
    elif grep -qF -- "**Labels:**" <<<"${LM_CALLS}"; then
      label_modes_fail "skipped label counted as applied"
    elif grep -qF -- "Label changes not made" <<<"${LM_CALLS}"; then
      label_modes_fail "skipped label reported as a denial"
    elif [[ "${lm_tracker}" == "jira" ]] && ! grep -qF -- 'Label `no-such-label` was not added' <<<"${LM_CALLS}"; then
      label_modes_fail "skipped label missing from the Jira comment"
    elif [[ "${lm_tracker}" != "jira" ]] && grep -qF -- "Not applied in Jira" <<<"${LM_CALLS}"; then
      label_modes_fail "forge comment gained the Jira-only section"
    elif label_modes_no_catalog; then
      echo "PASS: label-modes-${LM_NAME}"
    fi

    # Managed label: pr-open is passed with its description and color, for
    # the CLI to use only if it creates the label.
    label_modes_case "${lm_tracker}" "managed-label-metadata" "${LM_IN_PROGRESS_JSON}"
    if [[ ${LM_RC} -ne 0 ]]; then
      label_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend issues add-label --tracker ${lm_tracker} --project ${LM_PROJECT} --number 42 --label fs:code:pr-open --description An open PR already addresses this issue --color D4C5F9" <<<"${LM_CALLS}"; then
      label_modes_fail "pr-open not added with --description and --color"
    elif label_modes_no_catalog; then
      echo "PASS: label-modes-${LM_NAME}"
    fi

    # Authorization denied (exit 12): reported as a refused change, not as
    # a skipped label.
    printf 'area/api\n' > "${MOCK_CLI_DENY_LABELS}"
    label_modes_case "${lm_tracker}" "denied-label-reported" "$(lm_label_json area/api)"
    rm -f "${MOCK_CLI_DENY_LABELS}"
    if [[ ${LM_RC} -ne 0 ]]; then
      label_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "Label changes not made" <<<"${LM_CALLS}" || ! grep -qF -- '`area/api` (add)' <<<"${LM_CALLS}"; then
      label_modes_fail "denied label not reported in the comment"
    elif grep -qF -- "Skipping label" "${TMPDIR}/stdout.log"; then
      label_modes_fail "denied label reported as skipped"
    elif grep -qF -- "**Labels:**" <<<"${LM_CALLS}"; then
      label_modes_fail "denied label counted as applied"
    elif label_modes_no_catalog; then
      echo "PASS: label-modes-${LM_NAME}"
    fi
  )
done

FAILURES=$((FAILURES + $(wc -l < "${LABEL_MODES_FAILURES}")))

# --- Comment modes per tracker (#2315) ---
# The same comment orchestration runs for GitHub, GitLab and Jira: every
# comment goes through `fullsend issues post-comment` with a marker, and a
# repeat run posts a new comment instead of looking up or editing an earlier
# one. No gh, GitLab notes or Jira comment REST call is made.

COMMENT_MODES_FAILURES="${TMPDIR}/comment-modes-failures"
: > "${COMMENT_MODES_FAILURES}"

comment_modes_fail() {
  echo "FAIL: comment-modes-${LM_NAME} — $1"
  echo "stdout:"; cat "${TMPDIR}/stdout.log"
  echo "calls:"; printf '%s\n' "${LM_CALLS}"
  echo "${LM_NAME}" >> "${COMMENT_MODES_FAILURES}"
}

# Fails when a comment was read or written outside the CLI.
comment_modes_cli_only() {
  if grep -qE 'gh issue comment|gh api [^ ]*/comments|/notes|/rest/api/3/issue/[^ ]*/comment' <<<"${LM_CALLS}"; then
    comment_modes_fail "comment read or written outside the fullsend CLI"
    return 1
  fi
}

CM_INSUFFICIENT_JSON='{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?"}'
CM_SUFFICIENT_JSON='{"action":"sufficient","reasoning":"all clear","clarity_scores":{"symptom":0.9,"cause":0.85,"reproduction":0.9,"impact":0.8,"overall":0.87},"triage_summary":{"title":"Fix crash","severity":"high","category":"bug","problem":"Crash","root_cause_hypothesis":"Buffer overflow","reproduction_steps":["step 1"],"environment":"Linux","impact":"All users","recommended_fix":"Fix buffer","proposed_test_case":"test_crash"},"comment":"## Triage Summary\n\nReady."}'

for lm_tracker in github gitlab jira; do
  (
    # Plain comment: a run-scoped triage marker.
    label_modes_case "${lm_tracker}" "plain-comment" "${CM_INSUFFICIENT_JSON}"
    if [[ ${LM_RC} -ne 0 ]]; then
      comment_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend issues post-comment --tracker ${lm_tracker} --project ${LM_PROJECT} --number 42 --marker <!-- fullsend:triage-" <<<"${LM_CALLS}"; then
      comment_modes_fail "comment not posted through the CLI"
    elif ! grep -qF -- "Could you share the exact steps to reproduce this?" <<<"${LM_CALLS}"; then
      comment_modes_fail "comment body not passed to the CLI"
    elif comment_modes_cli_only; then
      echo "PASS: comment-modes-${LM_NAME}"
    fi

    # Triage summary: the triage-agent marker.
    label_modes_case "${lm_tracker}" "summary-comment" "${CM_SUFFICIENT_JSON}"
    if [[ ${LM_RC} -ne 0 ]]; then
      comment_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend issues post-comment --tracker ${lm_tracker} --project ${LM_PROJECT} --number 42 --marker <!-- fullsend:triage-agent -->" <<<"${LM_CALLS}"; then
      comment_modes_fail "summary not posted with the triage-agent marker"
    elif comment_modes_cli_only; then
      echo "PASS: comment-modes-${LM_NAME}"
    fi

    # In progress, run twice: each run posts its own comment.
    label_modes_case "${lm_tracker}" "in-progress-first" "${LM_IN_PROGRESS_JSON}"
    first_calls="${LM_CALLS}" first_rc=${LM_RC}
    label_modes_case "${lm_tracker}" "in-progress-repeat" "${LM_IN_PROGRESS_JSON}"
    expected="fullsend issues post-comment --tracker ${lm_tracker} --project ${LM_PROJECT} --number 42 --marker <!-- fullsend:triage-in-progress -->"
    if [[ ${first_rc} -ne 0 || ${LM_RC} -ne 0 ]]; then
      comment_modes_fail "exit code ${first_rc}/${LM_RC}"
    elif ! grep -qF -- "${expected}" <<<"${first_calls}" || ! grep -qF -- "${expected}" <<<"${LM_CALLS}"; then
      comment_modes_fail "a run did not post its in-progress comment through the CLI"
    elif comment_modes_cli_only; then
      echo "PASS: comment-modes-${LM_NAME}"
    fi
  )
done

FAILURES=$((FAILURES + $(wc -l < "${COMMENT_MODES_FAILURES}")))

# --- Component modes per tracker (#2350) ---
# The same component orchestration runs for GitHub, GitLab and Jira through
# the fullsend CLI: list-components (exit 14 = tracker has no components),
# get for the current components, then one add-component or
# remove-component per change. No component REST call is made. On GitHub
# and GitLab every case is an expected skip, never a reported change.

COMPONENT_MODES_FAILURES="${TMPDIR}/component-modes-failures"
: > "${COMPONENT_MODES_FAILURES}"

component_modes_fail() {
  echo "FAIL: component-modes-${LM_NAME} — $1"
  echo "stdout:"; cat "${TMPDIR}/stdout.log"
  echo "calls:"; printf '%s\n' "${LM_CALLS}"
  echo "${LM_NAME}" >> "${COMPONENT_MODES_FAILURES}"
}

# cm_json ACTIONS — a triage result whose component_actions has ACTIONS.
cm_json() {
  printf '{"action":"insufficient","reasoning":"missing repro","clarity_scores":{"symptom":0.6,"cause":0.3,"reproduction":0.1,"impact":0.5,"overall":0.39},"comment":"Could you share the exact steps to reproduce this?","component_actions":{"reason":"Component reason.","actions":%s}}' "$1"
}

# cm_count PATTERN — number of calls containing PATTERN.
cm_count() {
  grep -cF -- "$1" <<<"${LM_CALLS}" || true
}

# cm_skipped — on GitHub and GitLab: check the run skipped the actions as
# unsupported without reading or changing anything. Prints PASS or fails.
cm_skipped() {
  if [[ ${LM_RC} -ne 0 ]]; then
    component_modes_fail "exit code ${LM_RC}"
  elif ! grep -qF -- "fullsend issues list-components --tracker ${FULLSEND_TRACKER}" <<<"${LM_CALLS}"; then
    component_modes_fail "tracker support not checked through the CLI"
  elif [[ "$(cm_count "-component --tracker")" -ne 0 || "$(cm_count "fullsend issues get")" -ne 0 ]]; then
    component_modes_fail "components read or changed on a tracker without components"
  elif ! grep -qF -- "Ignoring component_actions" "${TMPDIR}/stdout.log"; then
    component_modes_fail "unsupported tracker not reported as a skip"
  elif grep -qF -- "**Components:**" <<<"${LM_CALLS}" || grep -qF -- "Failed to read components" "${TMPDIR}/stdout.log"; then
    component_modes_fail "skip reported as a change or a failure"
  else
    echo "PASS: component-modes-${LM_NAME}"
  fi
}

# cm_no_rest — fails when a component went through the Jira REST API.
cm_no_rest() {
  if grep -E '^curl .*components' <<<"${LM_CALLS}" | grep -q .; then
    component_modes_fail "component REST call instead of the fullsend CLI"
    return 1
  fi
}

# shellcheck disable=SC2030,SC2031
for cm_tracker in github gitlab jira; do
  (
    printf '%s\n' "existing-component" > "${MOCK_CLI_ISSUE_COMPONENTS}"

    # Add: one add-component call; the issue's other components untouched.
    label_modes_case "${cm_tracker}" "component-add" "$(cm_json '[{"action":"add","component":"backend"}]')"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend issues add-component --tracker jira --project TESTPROJ --number 42 --component backend" <<<"${LM_CALLS}"; then
      component_modes_fail "backend not added through the CLI"
    elif [[ "$(cm_count "fullsend-component-remove")" -ne 0 ]]; then
      component_modes_fail "another component was removed"
    elif ! grep -qF -- "**Components:** Component reason." <<<"${LM_CALLS}"; then
      component_modes_fail "applied change not reported"
    elif cm_no_rest; then
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Remove: one remove-component call.
    label_modes_case "${cm_tracker}" "component-remove" "$(cm_json '[{"action":"remove","component":"existing-component"}]')"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- "fullsend-component-remove TESTPROJ#42 [existing-component]" <<<"${LM_CALLS}"; then
      component_modes_fail "existing-component not removed through the CLI"
    elif ! grep -qF -- "**Components:** Component reason." <<<"${LM_CALLS}"; then
      component_modes_fail "applied change not reported"
    elif cm_no_rest; then
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Repeated actions in one run: the component is added once.
    label_modes_case "${cm_tracker}" "component-repeat-in-run" \
      "$(cm_json '[{"action":"add","component":"backend"},{"action":"add","component":"backend"}]')"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif [[ "$(cm_count "fullsend-component-add TESTPROJ#42 [backend]")" -ne 1 ]]; then
      component_modes_fail "repeated add not made exactly once"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Changes already in place: nothing is sent or reported as applied.
    label_modes_case "${cm_tracker}" "component-already-in-place" \
      "$(cm_json '[{"action":"add","component":"existing-component"},{"action":"remove","component":"backend"}]')"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif [[ "$(cm_count "fullsend-component-")" -ne 0 ]]; then
      component_modes_fail "a change already in place was sent"
    elif grep -qF -- "**Components:**" <<<"${LM_CALLS}"; then
      component_modes_fail "a change already in place was reported as applied"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Repeated run: the second run finds the component and changes nothing.
    export MOCK_CLI_COMPONENTS_PERSIST=1
    label_modes_case "${cm_tracker}" "component-repeat-run-first" "$(cm_json '[{"action":"add","component":"backend"}]')"
    label_modes_case "${cm_tracker}" "component-repeat-run" "$(cm_json '[{"action":"add","component":"backend"}]')"
    unset MOCK_CLI_COMPONENTS_PERSIST
    printf '%s\n' "existing-component" > "${MOCK_CLI_ISSUE_COMPONENTS}"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif [[ "$(cm_count "fullsend-component-")" -ne 0 ]] || grep -qF -- "**Components:**" <<<"${LM_CALLS}"; then
      component_modes_fail "repeated run changed or reported the component again"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Authorization denied (exit 12): reported as refused, not as applied,
    # and the run continues.
    export MOCK_CLI_COMPONENT_DENY=1
    label_modes_case "${cm_tracker}" "component-denied" "$(cm_json '[{"action":"add","component":"backend"}]')"
    unset MOCK_CLI_COMPONENT_DENY
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif ! grep -qF -- 'Component `backend` was not added: refused' <<<"${LM_CALLS}"; then
      component_modes_fail "denied change not reported in the comment"
    elif grep -qF -- "**Components:**" <<<"${LM_CALLS}"; then
      component_modes_fail "denied change reported as applied"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # Current components cannot be read: no change is attempted, and the
    # skipped changes are listed.
    export MOCK_JIRA_FAIL_COMPONENTS=1
    label_modes_case "${cm_tracker}" "component-read-failure" "$(cm_json '[{"action":"add","component":"backend"}]')"
    unset MOCK_JIRA_FAIL_COMPONENTS
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif [[ "$(cm_count "fullsend-component-")" -ne 0 ]]; then
      component_modes_fail "component changed without a read of the current components"
    elif ! grep -qF -- "Component changes were not applied" <<<"${LM_CALLS}"; then
      component_modes_fail "skipped component changes not listed in the comment"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi

    # A failed change fails the step before the comment is posted, so it is
    # never reported as applied.
    export MOCK_CLI_COMPONENT_FAIL=1
    label_modes_case "${cm_tracker}" "component-change-failure" "$(cm_json '[{"action":"add","component":"backend"}]')"
    unset MOCK_CLI_COMPONENT_FAIL
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -eq 0 ]]; then
      component_modes_fail "expected failure but got success"
    elif ! grep -qF -- "failed to add component 'backend'" "${TMPDIR}/stdout.log"; then
      component_modes_fail "failed change not surfaced"
    elif grep -qF -- "**Components:**" <<<"${LM_CALLS}" || grep -qF -- "Post-triage complete." "${TMPDIR}/stdout.log"; then
      component_modes_fail "failed change reported as applied"
    else
      echo "PASS: component-modes-${LM_NAME} (expected failure, got exit code ${LM_RC})"
    fi

    # Invalid component name: refused before any component change.
    label_modes_case "${cm_tracker}" "component-invalid-name" "$(cm_json '[{"action":"add","component":"bad;name"}]')"
    if [[ "${cm_tracker}" != "jira" ]]; then
      cm_skipped
    elif [[ ${LM_RC} -ne 0 ]]; then
      component_modes_fail "exit code ${LM_RC}"
    elif [[ "$(cm_count "fullsend-component-")" -ne 0 ]]; then
      component_modes_fail "invalid component name passed to the CLI"
    elif ! grep -qF -- "Refused component" "${TMPDIR}/stdout.log"; then
      component_modes_fail "invalid component name not refused"
    else
      echo "PASS: component-modes-${LM_NAME}"
    fi
  )
done

FAILURES=$((FAILURES + $(wc -l < "${COMPONENT_MODES_FAILURES}")))

# Restore GitHub tracker for any subsequent tests.
# shellcheck disable=SC2031
export FULLSEND_TRACKER="github"
# shellcheck disable=SC2031
export ISSUE_URL="https://github.com/test-org/test-repo/issues/42"
# shellcheck disable=SC2031
export GH_TOKEN="fake-token"
unset GITLAB_TOKEN CI_SERVER_HOST
unset JIRA_USER_EMAIL JIRA_TOKEN JIRA_COMPLETED_TRANSITION JIRA_DUPLICATE_TRANSITION JIRA_NOT_PLANNED_TRANSITION JIRA_SPLIT_TRANSITION

# --- Summary ---

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
