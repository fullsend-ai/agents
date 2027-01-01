#!/usr/bin/env bash
# harness-jira-test.sh — Verify Jira provider/profile configuration and
# credential boundary in triage, code, prioritize, and repo-finder harness
# files.
#
# Run from the repo root: bash scripts/harness-jira-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FAILURES=0

assert_pass() {
  local test_name="$1"
  echo "PASS: ${test_name}"
}

assert_fail() {
  local test_name="$1"
  local detail="$2"
  echo "FAIL: ${test_name} — ${detail}"
  FAILURES=$((FAILURES + 1))
}

# ---------------------------------------------------------------------------
# Helper: extract a field from the Jira overlay in a harness YAML file.
# Uses yq, which the script-test workflow installs.
#   $1 = harness YAML path
#   $2 = yq expression evaluated on the Jira overlay.
# ---------------------------------------------------------------------------
jira_overlay_field() {
  local harness_file="$1"
  local yq_expr="$2"
  yq -r ".overlays[] | select(.when | contains(\"jira\")) | ${yq_expr}" "${harness_file}"
}

# Search an overlay field's output for a literal string without a pipe.
# `jira_overlay_field ... | grep -qF` races: grep exits at the first match, yq
# takes SIGPIPE while it is still writing, and `set -o pipefail` turns that
# into exit 141 — a passing assertion reported as a failure. The race only
# shows when the match is early in multi-line output, which is why the
# negative and single-line checks never flaked.
jira_overlay_has() {
  local out
  out="$(jira_overlay_field "$1" "$2")"
  grep -qF "$3" <<< "${out}"
}

# ---------------------------------------------------------------------------
# Triage harness tests
# ---------------------------------------------------------------------------
TRIAGE_HARNESS="${REPO_ROOT}/harness/triage.yaml"

# The Jira overlay lists fullsend's builtin `jira` provider by bare name
# (fullsend-ai/fullsend#9233) and no longer the repo-local jira-ro
# provider or fullsend-jira-ro profile (#1926). The builtin profile ships
# with fullsend, so the overlay lists no Jira profile of its own.
check_builtin_jira_provider() {
  local harness_file="$1" prefix="$2"
  local providers profiles
  providers="$(jira_overlay_field "${harness_file}" "(.providers // []) | .[]")"
  profiles="$(jira_overlay_field "${harness_file}" "(.openshell.profiles // []) | .[]")"
  if grep -qxF "jira" <<< "${providers}"; then
    assert_pass "${prefix}-jira-builtin-provider"
  else
    assert_fail "${prefix}-jira-builtin-provider" "builtin provider 'jira' not in Jira overlay (got: ${providers//$'\n'/ })"
  fi
  if grep -qF "jira-ro" <<< "${providers}${profiles}"; then
    assert_fail "${prefix}-jira-no-jira-ro" "jira-ro provider or fullsend-jira-ro profile still in Jira overlay"
  else
    assert_pass "${prefix}-jira-no-jira-ro"
  fi
}
check_builtin_jira_provider "${TRIAGE_HARNESS}" triage

# JIRA_TOKEN not in sandbox env
if jira_overlay_has "${TRIAGE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_fail "triage-jira-token-not-in-sandbox" "JIRA_TOKEN found in sandbox env"
else
  assert_pass "triage-jira-token-not-in-sandbox"
fi

# JIRA_TOKEN still in runner env (needed for post-script mutations)
if jira_overlay_has "${TRIAGE_HARNESS}" "(.env.runner // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_pass "triage-jira-token-in-runner"
else
  assert_fail "triage-jira-token-in-runner" "JIRA_TOKEN missing from runner env (needed for post-script)"
fi

# JIRA_USER_EMAIL reaches the sandbox through the expanded host file, not
# env.sandbox: it is optional (a service account has none), and an unset
# ${VAR} in env.sandbox fails the run (#1900).
if grep -qF 'export JIRA_USER_EMAIL=' "${REPO_ROOT}/env/jira/triage.env" \
  && ! jira_overlay_has "${TRIAGE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_USER_EMAIL"; then
  assert_pass "triage-jira-email-in-sandbox-host-file"
else
  assert_fail "triage-jira-email-in-sandbox-host-file" "JIRA_USER_EMAIL must come from env/jira/triage.env, not env.sandbox"
fi

# Host-side credentials come from the FULLSEND_JIRA_* repository secrets
# (fullsend#9079), and the fullsend CLI gets the .fullsend directory.
check_runner_mapping() {
  local harness_file="$1" prefix="$2" key="$3" want="$4"
  local got
  got="$(jira_overlay_field "${harness_file}" ".env.runner.${key} // \"\"")"
  if [[ "${got}" == "${want}" ]]; then
    assert_pass "${prefix}-runner-${key}-mapping"
  else
    assert_fail "${prefix}-runner-${key}-mapping" "env.runner.${key} is '${got}', want '${want}'"
  fi
}
check_runner_mapping "${TRIAGE_HARNESS}" triage JIRA_TOKEN '${FULLSEND_JIRA_TOKEN}'
check_runner_mapping "${TRIAGE_HARNESS}" triage JIRA_USER_EMAIL '${FULLSEND_JIRA_EMAIL}'
check_runner_mapping "${TRIAGE_HARNESS}" triage FULLSEND_DIR '${FULLSEND_DIR}'
# OAuth 2.0 client credentials (#1926) reach the host-side scripts under
# their own names, so jira-auth.lib.sh and the fullsend CLI read them.
check_runner_mapping "${TRIAGE_HARNESS}" triage FULLSEND_JIRA_CLIENT_ID '${FULLSEND_JIRA_CLIENT_ID}'
check_runner_mapping "${TRIAGE_HARNESS}" triage FULLSEND_JIRA_CLIENT_SECRET '${FULLSEND_JIRA_CLIENT_SECRET}'

# The real FULLSEND_JIRA_* values (token, email, client ID and secret) must
# never reach the sandbox, so no sandbox env, Jira host file or provider
# entry may reference them. The builtin jira provider reads them inside
# fullsend and gives the sandbox only a placeholder.
for f in "${TRIAGE_HARNESS}" "${REPO_ROOT}/harness/code.yaml" "${REPO_ROOT}/harness/repo-finder.yaml"; do
  name="$(basename "${f}" .yaml)"
  if jira_overlay_field "${f}" "(.env.sandbox // {}) | to_entries | .[] | .key + \"=\" + .value" | grep -qF 'FULLSEND_JIRA_'; then
    assert_fail "${name}-no-fullsend-jira-in-sandbox" "FULLSEND_JIRA_* referenced in env.sandbox"
  else
    assert_pass "${name}-no-fullsend-jira-in-sandbox"
  fi
  if yq -r '[(.env.sandbox // {}), (.overlays[]? | .env.sandbox // {}), (.forge[]? | .env.sandbox // {})] | .[] | to_entries | .[] | .key + "=" + .value' "${f}" \
    | grep -qF 'FULLSEND_JIRA_CLIENT_'; then
    assert_fail "${name}-no-jira-client-credentials-in-any-sandbox" "FULLSEND_JIRA_CLIENT_* referenced in an env.sandbox block"
  else
    assert_pass "${name}-no-jira-client-credentials-in-any-sandbox"
  fi
  if yq -r '[(.providers // []), (.forge[]? | .providers // []), (.overlays[]? | .providers // [])] | flatten | .[] | tostring' "${f}" \
    | grep -qF 'FULLSEND_JIRA_'; then
    assert_fail "${name}-no-fullsend-jira-in-providers" "FULLSEND_JIRA_* referenced in a provider entry"
  else
    assert_pass "${name}-no-fullsend-jira-in-providers"
  fi
  host_srcs="$(yq -r '[(.host_files // []), (.overlays[]? | .host_files // [])] | flatten | .[] | .src' "${f}")"
  leaked=""
  while IFS= read -r src; do
    [[ -n "${src}" && -f "${REPO_ROOT}/${src}" ]] || continue
    if grep -qF 'FULLSEND_JIRA_CLIENT_' "${REPO_ROOT}/${src}"; then
      leaked="${leaked} ${src}"
    fi
  done <<< "${host_srcs}"
  if [[ -n "${leaked}" ]]; then
    assert_fail "${name}-no-jira-client-credentials-in-host-files" "FULLSEND_JIRA_CLIENT_* referenced in host file(s):${leaked}"
  else
    assert_pass "${name}-no-jira-client-credentials-in-host-files"
  fi
done
if grep -hv '^[[:space:]]*#' "${REPO_ROOT}"/env/jira/*.env | grep -qF 'FULLSEND_JIRA_'; then
  assert_fail "no-fullsend-jira-in-host-files" "FULLSEND_JIRA_* referenced in a Jira host file"
else
  assert_pass "no-fullsend-jira-in-host-files"
fi

# No repo-local provider file other than the deprecated jira-ro may carry
# the Jira credentials: the builtin provider replaces it, and fullsend
# refuses a second provider that declares JIRA_TOKEN next to a minted one.
if grep -lE 'JIRA_TOKEN|FULLSEND_JIRA_' "${REPO_ROOT}"/providers/*.yaml 2>/dev/null \
  | grep -v '/providers/jira-ro\.yaml$'; then
  assert_fail "no-repo-provider-declares-jira-credentials" "a providers/*.yaml file declares Jira credentials"
else
  assert_pass "no-repo-provider-declares-jira-credentials"
fi

# JIRA_BASE_URL in sandbox env (non-secret, needed for API URLs)
if jira_overlay_has "${TRIAGE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_BASE_URL"; then
  assert_pass "triage-jira-base-url-in-sandbox"
else
  assert_fail "triage-jira-base-url-in-sandbox" "JIRA_BASE_URL missing from sandbox env"
fi

# env/jira/triage.env does not contain JIRA_TOKEN
TRIAGE_ENV="${REPO_ROOT}/env/jira/triage.env"
if [ -f "${TRIAGE_ENV}" ]; then
  if grep -qF "JIRA_TOKEN" "${TRIAGE_ENV}"; then
    assert_fail "triage-env-file-no-token" "JIRA_TOKEN found in ${TRIAGE_ENV}"
  else
    assert_pass "triage-env-file-no-token"
  fi
else
  assert_fail "triage-env-file-no-token" "${TRIAGE_ENV} not found"
fi

# ---------------------------------------------------------------------------
# Code harness tests
# ---------------------------------------------------------------------------
CODE_HARNESS="${REPO_ROOT}/harness/code.yaml"

# CODE_ALLOWED_TARGET_BRANCHES is optional. It is declared in env.runner as an
# empty literal so a harness: block can override it (ADR 0162) while the
# post-script still falls back to the repository default branch. A ${VAR}
# passthrough would make fullsend reject runs where the host does not define it.
code_allowed_branches="$(yq -r '.env.runner.CODE_ALLOWED_TARGET_BRANCHES // "<unset>"' "${CODE_HARNESS}")"
if [[ "${code_allowed_branches}" == "" ]]; then
  assert_pass "code-optional-target-branches-empty-literal"
else
  assert_fail "code-optional-target-branches-empty-literal" \
    "CODE_ALLOWED_TARGET_BRANCHES must be declared in env.runner as an empty literal, got: ${code_allowed_branches}"
fi

# when: must guard event.source so non-Jira runs skip instead of CEL-erroring.
# Each overlay whose when names jira needs its own guard.
code_jira_when="$(jira_overlay_field "${CODE_HARNESS}" ".when")"
code_jira_unguarded="$(jira_overlay_field "${CODE_HARNESS}" 'select(.when | contains("has(event.source)") | not) | .when')"
if [[ -n "${code_jira_when}" && -z "${code_jira_unguarded}" ]]; then
  assert_pass "code-jira-when-guards-source"
else
  assert_fail "code-jira-when-guards-source" \
    "when expression lacks has(event.source) guard: ${code_jira_unguarded:-no Jira overlay}"
fi

# The label overlay's when also names jira, so the presence checks below
# read it together with the Jira overlay. It must set only
# CODE_STARTED_BY_LABEL, so a Jira value moved into it fails here.
code_label_overlay_keys="$(yq -r '[.overlays[] | select(.env.sandbox.CODE_STARTED_BY_LABEL == "true") | ((keys | sort | .[]), (.env | keys | sort | .[]), (.env.sandbox | keys | sort | .[]))] | join(",")' "${CODE_HARNESS}")"
if [[ "${code_label_overlay_keys}" == "env,when,sandbox,CODE_STARTED_BY_LABEL" ]]; then
  assert_pass "code-started-by-label-overlay-env-only"
else
  assert_fail "code-started-by-label-overlay-env-only" \
    "the CODE_STARTED_BY_LABEL overlay must set only that variable: ${code_label_overlay_keys:-no such overlay}"
fi

check_builtin_jira_provider "${CODE_HARNESS}" code

# JIRA_TOKEN not in sandbox env
if jira_overlay_has "${CODE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_fail "code-jira-token-not-in-sandbox" "JIRA_TOKEN found in sandbox env"
else
  assert_pass "code-jira-token-not-in-sandbox"
fi

# JIRA_TOKEN and JIRA_USER_EMAIL in runner env (post-code writes the
# code-stage update to the Jira issue from the runner)
if jira_overlay_has "${CODE_HARNESS}" "(.env.runner // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_pass "code-jira-token-in-runner"
else
  assert_fail "code-jira-token-in-runner" "JIRA_TOKEN missing from runner env (needed for post-code Jira write)"
fi
if jira_overlay_has "${CODE_HARNESS}" "(.env.runner // {}) | keys | .[]" "JIRA_USER_EMAIL"; then
  assert_pass "code-jira-email-in-runner"
else
  assert_fail "code-jira-email-in-runner" "JIRA_USER_EMAIL missing from runner env (needed for post-code Jira write)"
fi

check_runner_mapping "${CODE_HARNESS}" code JIRA_TOKEN '${FULLSEND_JIRA_TOKEN}'
check_runner_mapping "${CODE_HARNESS}" code JIRA_USER_EMAIL '${FULLSEND_JIRA_EMAIL}'
check_runner_mapping "${CODE_HARNESS}" code FULLSEND_DIR '${FULLSEND_DIR}'
check_runner_mapping "${CODE_HARNESS}" code FULLSEND_JIRA_CLIENT_ID '${FULLSEND_JIRA_CLIENT_ID}'
check_runner_mapping "${CODE_HARNESS}" code FULLSEND_JIRA_CLIENT_SECRET '${FULLSEND_JIRA_CLIENT_SECRET}'

# JIRA_USER_EMAIL reaches the sandbox through the expanded host file, not
# env.sandbox (optional for a service account; #1900).
if grep -qF 'export JIRA_USER_EMAIL=' "${REPO_ROOT}/env/jira/code.env" \
  && ! jira_overlay_has "${CODE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_USER_EMAIL"; then
  assert_pass "code-jira-email-in-sandbox-host-file"
else
  assert_fail "code-jira-email-in-sandbox-host-file" "JIRA_USER_EMAIL must come from env/jira/code.env, not env.sandbox"
fi

# JIRA_BASE_URL in sandbox env (non-secret, needed for API URLs)
if jira_overlay_has "${CODE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_BASE_URL"; then
  assert_pass "code-jira-base-url-in-sandbox"
else
  assert_fail "code-jira-base-url-in-sandbox" "JIRA_BASE_URL missing from sandbox env"
fi

# No .issue-context.json host_file (prefetch removed)
if jira_overlay_has "${CODE_HARNESS}" ".host_files[]?.dest" ".issue-context.json"; then
  assert_fail "code-no-issue-context-host-file" ".issue-context.json still in host_files"
else
  assert_pass "code-no-issue-context-host-file"
fi

# Jira documents travel as two optional, verbatim copies from runner staging.
jira_attachment_stage_dir='fullsend-code-jira-attachments'
jira_attachment_src_dir='${RUNNER_TEMP}/'"${jira_attachment_stage_dir}"'/run-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-${GITHUB_JOB}-${CI_JOB_ID}'
jira_attachment_dest_dir='/tmp/jira-attachments'
jira_attachment_names=(manifest.json attachments.tar)

jira_source_when='event.source.system == "jira"'
jira_source_filter='(.when // "" | contains(strenv(JIRA_SOURCE_WHEN)))'
jira_attachment_filter="select(
  ((.dest // \"\") | test(\"^${jira_attachment_dest_dir}(/|$)\"))
  or ((.src // \"\") | test(\"(^|/)${jira_attachment_stage_dir}(/|$)\")))"
# Sum across every overlay that names the Jira source: the label_changed
# overlay names it too and carries no host_files, so a per-overlay length
# would emit one number per overlay.
jira_attachment_count="$(JIRA_SOURCE_WHEN="${jira_source_when}" yq -r "
  [.overlays[]
   | select(${jira_source_filter})
   | .host_files[]?
   | ${jira_attachment_filter}]
  | length" "${CODE_HARNESS}")"
if [[ "${jira_attachment_count}" == "${#jira_attachment_names[@]}" ]]; then
  assert_pass "code-jira-attachment-mount-count"
else
  assert_fail "code-jira-attachment-mount-count" \
    "expected ${#jira_attachment_names[@]} attachment mounts in the Jira overlay, got '${jira_attachment_count}'"
fi

attachment_mounts=()
for attachment_name in "${jira_attachment_names[@]}"; do
  attachment_src="${jira_attachment_src_dir}/${attachment_name}"
  attachment_dest="${jira_attachment_dest_dir}/${attachment_name}"
  attachment_mount="$(JIRA_SOURCE_WHEN="${jira_source_when}" jira_overlay_field "${CODE_HARNESS}" \
    "select(${jira_source_filter}) | .host_files[]? | select(
      .dest == \"${attachment_dest}\" and .optional == true and (.optional | tag) == \"!!bool\"
      and (has(\"expand\") | not) and (has(\"allow_durable\") | not)) | .src")"
  attachment_mounts+=("${attachment_mount}")
  if [[ "${attachment_mount}" == "${attachment_src}" ]]; then
    assert_pass "code-jira-mounts-${attachment_name}"
  else
    assert_fail "code-jira-mounts-${attachment_name}" \
      "expected ${attachment_src} -> ${attachment_dest} with optional: true and no expansion or durable access"
  fi
done

# Run the staging library against an empty Jira response, then check that the
# harness's expanded sources point at the two files it actually wrote.
# shellcheck disable=SC2317  # stubs are called by the sourced staging library
jira_attachment_mounts_match_staging() (
  RUNNER_TEMP="$(mktemp -d)" || return 1
  trap 'rm -rf "${RUNNER_TEMP}"' EXIT
  export RUNNER_TEMP GITHUB_RUN_ID=1001 GITHUB_RUN_ATTEMPT=2 GITHUB_JOB=code CI_JOB_ID=7001
  export JIRA_AUTH_MODE=token JIRA_TOKEN="" JIRA_USER_EMAIL=""
  unset _JIRA_AUTH_ACCESS_TOKEN _JIRA_AUTH_CLIENT_SECRET
  _jira_require_vars() { return 0; }
  _jira_api_base() { printf '%s\n' 'https://acme.atlassian.net'; }
  jira_auth_curl() { printf '%s\n' '{"fields":{"attachment":[]}}'; }
  # shellcheck source=lib/jira-code-attachments.lib.sh
  source "${SCRIPT_DIR}/lib/jira-code-attachments.lib.sh"
  code_stage_jira_attachments PROJ-42 || return 1

  local src
  for src in "$@"; do
    src=${src//'${RUNNER_TEMP}'/"${RUNNER_TEMP}"}
    src=${src//'${GITHUB_RUN_ID}'/"${GITHUB_RUN_ID}"}
    src=${src//'${GITHUB_RUN_ATTEMPT}'/"${GITHUB_RUN_ATTEMPT}"}
    src=${src//'${GITHUB_JOB}'/"${GITHUB_JOB}"}
    src=${src//'${CI_JOB_ID}'/"${CI_JOB_ID}"}
    [[ -f "${src}" && -s "${src}" ]] || return 1
  done
)
if jira_attachment_mounts_match_staging "${attachment_mounts[@]}"; then
  assert_pass "code-jira-attachment-staging-dir"
else
  assert_fail "code-jira-attachment-staging-dir" "expanded harness sources do not match the files staged by the runner library"
fi

non_jira_attachment_mounts="$(JIRA_SOURCE_WHEN="${jira_source_when}" yq -r \
  "[.host_files[]?, (.overlays[]? | select(${jira_source_filter} | not) | .host_files[]?)]
  | .[] | ${jira_attachment_filter} | .src + \" -> \" + .dest" "${CODE_HARNESS}")"
if [[ -z "${non_jira_attachment_mounts}" ]]; then
  assert_pass "code-jira-attachment-mounts-only-in-jira-overlay"
else
  assert_fail "code-jira-attachment-mounts-only-in-jira-overlay" \
    "found attachment mounts outside the Jira overlay: ${non_jira_attachment_mounts//$'\n'/; }"
fi

# JIRA_ISSUE_CONTEXT_FILE not in runner env (prefetch removed)
if jira_overlay_has "${CODE_HARNESS}" "(.env.runner // {}) | keys | .[]" "JIRA_ISSUE_CONTEXT_FILE"; then
  assert_fail "code-no-issue-context-file-env" "JIRA_ISSUE_CONTEXT_FILE still in runner env"
else
  assert_pass "code-no-issue-context-file-env"
fi

# The code agent reads the Jira parent with the jira-forge Parent Issue
# recipe (#1954), so the Jira overlay must load that skill.
code_jira_skills="$(jira_overlay_field "${CODE_HARNESS}" "(.skills // []) | .[]")"
if grep -qxF "skills/jira-forge" <<< "${code_jira_skills}"; then
  assert_pass "code-jira-forge-skill"
else
  assert_fail "code-jira-forge-skill" "skills/jira-forge not in the code Jira overlay"
fi

# Jira parent depth (#2226): a top-level sandbox literal defaulting to 1, so
# a base: harness overrides it; never a runner variable. The traversal itself
# is simulated in code-jira-parent-depth-test.sh.
code_parent_hops="$(yq -r '.env.sandbox.CODE_JIRA_PARENT_CONTEXT_MAX_HOPS // ""' "${CODE_HARNESS}")"
if [[ "${code_parent_hops}" == "1" ]]; then
  assert_pass "code-parent-hops-default-1"
else
  assert_fail "code-parent-hops-default-1" "env.sandbox.CODE_JIRA_PARENT_CONTEXT_MAX_HOPS is '${code_parent_hops}', want '1'"
fi
code_runner_keys="$(yq -r '.env.runner // {} | keys | .[]' "${CODE_HARNESS}")"
if grep -qxF CODE_JIRA_PARENT_CONTEXT_MAX_HOPS <<< "${code_runner_keys}"; then
  assert_fail "code-parent-hops-sandbox-only" "CODE_JIRA_PARENT_CONTEXT_MAX_HOPS is in env.runner"
else
  assert_pass "code-parent-hops-sandbox-only"
fi

# code-implementation walks Jira parents up to the configured depth and
# names every stop condition.
CODE_SKILL="${REPO_ROOT}/skills/code-implementation/SKILL.md"
missing=""
for phrase in '**Parent Issue**' 'CODE_JIRA_PARENT_CONTEXT_MAX_HOPS' \
  'The immediate parent is level 1' 'the chain repeats' \
  'If this ancestor is level `MAX_HOPS`, stop' '**failed lookup or fetch**' \
  'is not a missing parent' 'ancestor context was unavailable' \
  'Do not quote, paraphrase or summarize details found only in an ancestor'; do
  grep -qF -- "${phrase}" "${CODE_SKILL}" || missing="${missing} [${phrase}]"
done
if [[ -z "${missing}" ]]; then
  assert_pass "code-skill-jira-parent-depth"
else
  assert_fail "code-skill-jira-parent-depth" "code-implementation lacks:${missing}"
fi

CODE_DOC="${REPO_ROOT}/docs/code.md"
if grep -qF '| `CODE_JIRA_PARENT_CONTEXT_MAX_HOPS` |' "${CODE_DOC}" \
  && grep -qF '## Jira parent context' "${CODE_DOC}" \
  && grep -qF 'CODE_JIRA_PARENT_CONTEXT_MAX_HOPS: "2"' "${CODE_DOC}"; then
  assert_pass "code-doc-jira-parent-depth"
else
  assert_fail "code-doc-jira-parent-depth" "docs/code.md lacks the variable row, section or custom-harness example"
fi

# fullsend removes the label that started a Jira run (fullsend ADR 0096), so
# the skill's stop rule must check the overlay's CODE_STARTED_BY_LABEL before
# the label rule, and keep the label rule's triage-complete qualifier for
# /fs-code runs (TestCodeStartedByLabelOverlay checks the overlay). Line
# breaks are folded, so any wrapping passes and any reordering fails.
code_skill_flat="$(tr -s '[:space:]' ' ' < "${CODE_SKILL}")"
# The label clause names fs:code:ready first, then the leftover ready-to-code; keep the
# CODE_STARTED_BY_LABEL-first order and the triage-complete qualifier.
if [[ "${code_skill_flat}" == *'If the sandbox env var `CODE_STARTED_BY_LABEL` is `true`, triage is already complete; go on to step 2. Otherwise, if the issue does not have a `fs:code:ready` (or leftover `ready-to-code`) label (or equivalent signal that triage is complete), follow'* ]]; then
  assert_pass "code-skill-started-by-label-signal"
else
  assert_fail "code-skill-started-by-label-signal" "code-implementation stop rule must check CODE_STARTED_BY_LABEL before the label rule and keep its triage-complete qualifier"
fi

# ---------------------------------------------------------------------------
# Prioritize harness tests (Jira overlay selected by runtime.forge — dark /
# opt-in)
# ---------------------------------------------------------------------------
PRIORITIZE_HARNESS="${REPO_ROOT}/harness/prioritize.yaml"

check_builtin_jira_provider "${PRIORITIZE_HARNESS}" prioritize

if jira_overlay_has "${PRIORITIZE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_fail "prioritize-jira-token-not-in-sandbox" "JIRA_TOKEN found in sandbox env"
else
  assert_pass "prioritize-jira-token-not-in-sandbox"
fi

if jira_overlay_has "${PRIORITIZE_HARNESS}" "(.env.runner // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_pass "prioritize-jira-token-in-runner"
else
  assert_fail "prioritize-jira-token-in-runner" "JIRA_TOKEN missing from runner env"
fi

check_runner_mapping "${PRIORITIZE_HARNESS}" prioritize JIRA_TOKEN '${FULLSEND_JIRA_TOKEN}'
check_runner_mapping "${PRIORITIZE_HARNESS}" prioritize JIRA_USER_EMAIL '${FULLSEND_JIRA_EMAIL}'
check_runner_mapping "${PRIORITIZE_HARNESS}" prioritize FULLSEND_JIRA_CLIENT_ID '${FULLSEND_JIRA_CLIENT_ID}'
check_runner_mapping "${PRIORITIZE_HARNESS}" prioritize FULLSEND_JIRA_CLIENT_SECRET '${FULLSEND_JIRA_CLIENT_SECRET}'
check_runner_mapping "${PRIORITIZE_HARNESS}" prioritize FULLSEND_DIR '${FULLSEND_DIR}'

if jira_overlay_has "${PRIORITIZE_HARNESS}" \
  "(.env.sandbox // {}) | to_entries | .[] | .key + \"=\" + .value" \
  "FULLSEND_JIRA_"; then
  assert_fail "prioritize-no-fullsend-jira-in-sandbox" "FULLSEND_JIRA_* referenced in env.sandbox"
else
  assert_pass "prioritize-no-fullsend-jira-in-sandbox"
fi

PRIORITIZE_ENV="${REPO_ROOT}/env/jira/prioritize.env"
if [ -f "${PRIORITIZE_ENV}" ]; then
  if grep -qF "JIRA_TOKEN" "${PRIORITIZE_ENV}"; then
    assert_fail "prioritize-env-file-no-token" "JIRA_TOKEN found in ${PRIORITIZE_ENV}"
  else
    assert_pass "prioritize-env-file-no-token"
  fi
  if grep -qxF 'export JIRA_API_URL="${JIRA_API_URL}"' "${PRIORITIZE_ENV}"; then
    assert_pass "prioritize-jira-api-url-in-env-file"
  else
    assert_fail "prioritize-jira-api-url-in-env-file" "env/jira/prioritize.env must export JIRA_API_URL"
  fi
  if grep -qF 'export JIRA_USER_EMAIL=' "${PRIORITIZE_ENV}" \
    && ! jira_overlay_has "${PRIORITIZE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_USER_EMAIL"; then
    assert_pass "prioritize-jira-email-in-sandbox-host-file"
  else
    assert_fail "prioritize-jira-email-in-sandbox-host-file" "JIRA_USER_EMAIL must come from env/jira/prioritize.env, not env.sandbox"
  fi
else
  assert_fail "prioritize-env-file-no-token" "${PRIORITIZE_ENV} not found"
fi

if jira_overlay_has "${PRIORITIZE_HARNESS}" \
  '((.env.runner // {}) + (.env.sandbox // {})) | to_entries | .[] | .key + "=" + .value' \
  "JIRA_API_URL"; then
  assert_fail "prioritize-jira-api-url-not-required" "JIRA_API_URL must not be referenced in env.runner/env.sandbox"
else
  assert_pass "prioritize-jira-api-url-not-required"
fi

if jira_overlay_has "${PRIORITIZE_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_BASE_URL"; then
  assert_pass "prioritize-jira-base-url-in-sandbox"
else
  assert_fail "prioritize-jira-base-url-in-sandbox" "JIRA_BASE_URL missing from sandbox env"
fi

# ---------------------------------------------------------------------------
# Repo-finder harness tests (fullsend ADR 0186). The fullsend CLI in the pre-
# and post-script reads the Jira repository secrets under their own names;
# the agent only reads the issue, so the Jira overlay gives it no skill that
# writes labels.
# ---------------------------------------------------------------------------
REPO_FINDER_HARNESS="${REPO_ROOT}/harness/repo-finder.yaml"

check_builtin_jira_provider "${REPO_FINDER_HARNESS}" repo-finder

if jira_overlay_has "${REPO_FINDER_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_TOKEN"; then
  assert_fail "repo-finder-jira-token-not-in-sandbox" "JIRA_TOKEN found in sandbox env"
else
  assert_pass "repo-finder-jira-token-not-in-sandbox"
fi

for key in FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET FULLSEND_DIR; do
  check_runner_mapping "${REPO_FINDER_HARNESS}" repo-finder "${key}" "\${${key}}"
done

repo_finder_skills="$(jira_overlay_field "${REPO_FINDER_HARNESS}" "(.skills // []) | .[]")"
if [[ "${repo_finder_skills}" == "skills/jira-forge" ]]; then
  assert_pass "repo-finder-jira-skills-read-only"
else
  assert_fail "repo-finder-jira-skills-read-only" "Jira overlay skills are '${repo_finder_skills//$'\n'/ }', want only skills/jira-forge"
fi

if jira_overlay_has "${REPO_FINDER_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_BASE_URL"; then
  assert_pass "repo-finder-jira-base-url-in-sandbox"
else
  assert_fail "repo-finder-jira-base-url-in-sandbox" "JIRA_BASE_URL missing from sandbox env"
fi

REPO_FINDER_ENV="${REPO_ROOT}/env/jira/repo-finder.env"
if [ -f "${REPO_FINDER_ENV}" ]; then
  if grep -qF "JIRA_TOKEN" "${REPO_FINDER_ENV}"; then
    assert_fail "repo-finder-env-file-no-token" "JIRA_TOKEN found in ${REPO_FINDER_ENV}"
  else
    assert_pass "repo-finder-env-file-no-token"
  fi
  if grep -qF 'export JIRA_USER_EMAIL=' "${REPO_FINDER_ENV}" \
    && ! jira_overlay_has "${REPO_FINDER_HARNESS}" "(.env.sandbox // {}) | keys | .[]" "JIRA_USER_EMAIL"; then
    assert_pass "repo-finder-jira-email-in-sandbox-host-file"
  else
    assert_fail "repo-finder-jira-email-in-sandbox-host-file" "JIRA_USER_EMAIL must come from env/jira/repo-finder.env, not env.sandbox"
  fi
else
  assert_fail "repo-finder-env-file-no-token" "${REPO_FINDER_ENV} not found"
fi

# ---------------------------------------------------------------------------
# Skill-level tests: sandbox curl commands use the opaque provider
# placeholder with Basic auth (--user "${JIRA_USER_EMAIL}:<token>")
# when JIRA_USER_EMAIL is set, and Bearer auth (--oauth2-bearer) when it
# is empty (#1900). The real token never enters the sandbox; the token in
# these commands (JIRA_TOKEN_NOW, read from /sandbox/fullsend-jira/token or
# else JIRA_TOKEN; #1926) is the provider-supplied placeholder that
# OpenShell replaces at the proxy boundary.
# ---------------------------------------------------------------------------
SKILL_FILES=(
  "${REPO_ROOT}/skills/jira-forge/SKILL.md"
  "${REPO_ROOT}/skills/issue-labels/jira/SKILL.md"
  "${REPO_ROOT}/skills/code-implementation/SKILL.md"
)

for skill_file in "${SKILL_FILES[@]}"; do
  skill_name="$(basename "$(dirname "${skill_file}")")"
  test_name="skill-${skill_name}-basic-auth-placeholder"

  if [ ! -f "${skill_file}" ]; then
    assert_fail "${test_name}" "${skill_file} not found"
    continue
  fi

  # The selection lines trim JIRA_USER_EMAIL into JIRA_EMAIL, then pick
  # Basic auth (--user email:token) only when the trimmed email is
  # non-empty, else Bearer (--oauth2-bearer token), so no curl sends Basic
  # auth with an empty or whitespace-only email.
  if grep -qF -- 'JIRA_EMAIL="${JIRA_USER_EMAIL:-}"; JIRA_EMAIL="${JIRA_EMAIL//[[:space:]]/}"' "${skill_file}" \
    && grep -qF -- 'JIRA_AUTH_FLAG=--oauth2-bearer; test -n "${JIRA_EMAIL}" && JIRA_AUTH_FLAG=--user' "${skill_file}" \
    && grep -qF -- 'JIRA_AUTH="${JIRA_EMAIL:+${JIRA_EMAIL}:}${JIRA_TOKEN_NOW}"' "${skill_file}"; then
    assert_pass "${test_name}"
  else
    assert_fail "${test_name}" "missing the Basic/Bearer selection lines in ${skill_file}"
  fi
done

# The sandbox command hook cannot analyse a command substitution in the
# email trim and blocks the whole snippet (#1995). The trim must stay a
# parameter expansion in every skill.
if cmdsub_files="$(grep -rlF -- 'JIRA_EMAIL="$(' "${REPO_ROOT}/skills")"; then
  assert_fail "skill-jira-email-no-command-substitution" \
    "JIRA_EMAIL=\"\$( found in: ${cmdsub_files//$'\n'/ }"
else
  assert_pass "skill-jira-email-no-command-substitution"
fi

# The same hook blocks the issue-key command substitution, and blocks a
# shell variable inside --data-urlencode, so the Jira skills derive the key
# with parameter expansion and write the project key into JQL literally.
for skill_file in "${SKILL_FILES[@]}"; do
  skill_name="$(basename "$(dirname "${skill_file}")")"
  [ -f "${skill_file}" ] || continue  # already reported above
  if grep -qF -- 'ISSUE_KEY=$(' "${skill_file}"; then
    assert_fail "skill-${skill_name}-issue-key-expansion" "ISSUE_KEY=\$( found in ${skill_file}"
  else
    assert_pass "skill-${skill_name}-issue-key-expansion"
  fi
  if grep -qE -- '--data-urlencode .*\$' "${skill_file}"; then
    assert_fail "skill-${skill_name}-jql-literal" "a shell variable inside --data-urlencode in ${skill_file}"
  else
    assert_pass "skill-${skill_name}-jql-literal"
  fi
done

# Every Jira curl uses the selected auth, and none passes --user directly.
for skill_file in "${SKILL_FILES[@]}"; do
  skill_name="$(basename "$(dirname "${skill_file}")")"
  test_name="skill-${skill_name}-auth-mode-selection"

  if [ ! -f "${skill_file}" ]; then
    continue  # already reported above
  fi

  if grep -qF -- '--user "' "${skill_file}"; then
    assert_fail "${test_name}" "a curl in ${skill_file} passes --user directly instead of the selected auth"
  elif grep -E 'curl ' "${skill_file}" | grep -F 'JIRA_' | grep -qvF '"${JIRA_AUTH_FLAG}" "${JIRA_AUTH}"'; then
    assert_fail "${test_name}" "a Jira curl in ${skill_file} does not use \"\${JIRA_AUTH_FLAG}\" \"\${JIRA_AUTH}\""
  else
    assert_pass "${test_name}"
  fi
done

# The repo-local provider and profile stay for custom harnesses until the
# next release, marked deprecated; the built-in overlays use `jira`.
for f in providers/jira-ro.yaml profiles/fullsend-jira-ro.yaml; do
  if [ -f "${REPO_ROOT}/${f}" ] && grep -q "^# Deprecated:" "${REPO_ROOT}/${f}"; then
    assert_pass "deprecated-${f//\//-}"
  else
    assert_fail "deprecated-${f//\//-}" "${f} is missing or lacks its deprecation note"
  fi
done

# ---------------------------------------------------------------------------
# JIRA_API_URL (#1876): REST calls go to the API URL fullsend provides (the
# Atlassian API gateway), falling back to JIRA_BASE_URL.
# ---------------------------------------------------------------------------
# JIRA_API_URL reaches the sandbox through an expanded .env.d host file and
# never through env.runner/env.sandbox: a ${VAR} there fails the run when the
# host variable is unset, and older fullsend releases do not set it.
for harness_file in "${TRIAGE_HARNESS}" "${CODE_HARNESS}" "${REPO_ROOT}/harness/repo-finder.yaml"; do
  harness_name="$(basename "${harness_file}" .yaml)"
  env_src="$(jira_overlay_field "${harness_file}" \
    '.host_files[]? | select(.dest == "*/.env.d/*" and .expand == true) | .src')"
  found=false
  while IFS= read -r src; do
    [[ -n "${src}" && -f "${REPO_ROOT}/${src}" ]] || continue
    if grep -qxF 'export JIRA_API_URL="${JIRA_API_URL}"' "${REPO_ROOT}/${src}"; then
      found=true
    fi
  done <<< "${env_src}"
  if ${found}; then
    assert_pass "${harness_name}-jira-api-url-in-env-file"
  else
    assert_fail "${harness_name}-jira-api-url-in-env-file" "no expanded .env.d host file exports JIRA_API_URL"
  fi

  if jira_overlay_has "${harness_file}" \
    '((.env.runner // {}) + (.env.sandbox // {})) | to_entries | .[] | .key + "=" + .value' \
    "JIRA_API_URL"; then
    assert_fail "${harness_name}-jira-api-url-not-required" "JIRA_API_URL must not be referenced in env.runner/env.sandbox"
  else
    assert_pass "${harness_name}-jira-api-url-not-required"
  fi
done

# Sandbox skills send REST calls to JIRA_API_URL with the site URL fallback.
for skill_file in "${SKILL_FILES[@]}"; do
  skill_name="$(basename "$(dirname "${skill_file}")")"
  test_name="skill-${skill_name}-uses-jira-api-url"
  [ -f "${skill_file}" ] || continue  # already reported above
  if grep -qF '${JIRA_BASE_URL}/rest/api' "${skill_file}"; then
    assert_fail "${test_name}" "REST call uses \${JIRA_BASE_URL} instead of \${JIRA_API_URL:-\${JIRA_BASE_URL}}"
  elif grep -qF '"${JIRA_API_URL:-${JIRA_BASE_URL}}/rest/api/3/' "${skill_file}"; then
    assert_pass "${test_name}"
  else
    assert_fail "${test_name}" "no REST call through \${JIRA_API_URL:-\${JIRA_BASE_URL}}"
  fi
done

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All harness Jira tests passed"
