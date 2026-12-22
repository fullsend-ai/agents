#!/usr/bin/env bash
# GENERATED from validate-code-output.src.sh — DO NOT EDIT. Run: make script-build
# validate-code-output.src.sh — Validate code/fix agent output: schema + pre-commit.
#
# Wraps validate-output-schema.sh's schema check with an additional pre-commit
# gate run against TARGET_REPO_DIR.  Used as the validation_loop.script for the
# code and fix harnesses so that a lint or type-check failure consumes a retry
# iteration (with feedback) instead of ending the run terminally in the
# post-script.
#
# The pre-commit check runs on the runner (not in the sandbox), so it has
# full network access and the repo's pre-commit tool dependencies are already
# installed by the pre-script.
#
# Required env vars:
#   FULLSEND_OUTPUT_SCHEMA — path to the JSON Schema file
#
# Optional env vars:
#   FULLSEND_OUTPUT_FILE   — filename to validate (default: agent-result.json)
#   TARGET_REPO_DIR        — path to the target repo (empty on sweep path)
#   TARGET_BRANCH          — branch the PR targets (for merge-base derivation)
#
# Category gating:
#   pre-commit-blocked — agent-fixable; consumes a retry iteration
#   signed-off-by      — NOT agent-fixable; soft-pass (post-script strips it)
#   secret-scan        — NOT agent-fixable; soft-pass (post-script handles terminally)
#   infra/transient    — NOT agent-fixable; soft-pass

set -euo pipefail

# shellcheck source=lib/post-failure-report.lib.sh
# BEGIN bundled: lib/post-failure-report.lib.sh
# post-failure-report.lib.sh — Categorized, sanitized failure comments for post-scripts.
#
# Source from post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
#
# Set POST_FAILURE_CATEGORY / POST_FAILURE_DETAIL before exit, or call post_fail.

# shellcheck shell=bash

[[ -n "${POST_FAILURE_REPORT_SH_LOADED:-}" ]] && return 0
POST_FAILURE_REPORT_SH_LOADED=1

# Resolve trusted system filters before repo-installed tools can change PATH.
# Raw diagnostics may contain credentials, including ones redacted by callers.
_post_failure_system_filter() {
  local tool="$1" resolved=""
  if ! resolved="$(command -p -v "${tool}")" || [[ "${resolved}" != /* ]] || [ ! -x "${resolved}" ]; then
    printf 'ERROR: required system filter %s is unavailable in the system default PATH\n' "${tool}" >&2
    return 1
  fi
  printf '%s' "${resolved}"
}
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_SED="$(_post_failure_system_filter sed)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_AWK="$(_post_failure_system_filter awk)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_TAIL="$(_post_failure_system_filter tail)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_CAT="$(_post_failure_system_filter cat)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_GREP="$(_post_failure_system_filter grep)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_POST_FAILURE_TR="$(_post_failure_system_filter tr)" || { return 1 2>/dev/null || exit 1; }

# shellcheck source=forge-transient-retry.lib.sh
# BEGIN bundled: lib/forge-transient-retry.lib.sh
# forge-transient-retry.lib.sh — Retry forge CLI/API calls on 5xx/timeouts.
#
# Usage:
#   forge_retry_transient cmd [args...]
#
# On success, prints the command's stdout. On failure, prints the command's
# combined output to stderr so callers (and workflow logs) can diagnose,
# and stores the same sanitized text in FORGE_RETRY_LAST_ERROR so callers
# can classify the error without capturing stderr (which would buffer
# retry notices).
# Retries only when the output looks like a transient 5xx or timeout.
#
# Environment:
#   FORGE_TRANSIENT_RETRY_ATTEMPTS   — default 3
#   FORGE_TRANSIENT_RETRY_BASE_DELAY — default 2 (seconds; doubles each retry)

# shellcheck shell=bash

[[ -n "${FORGE_TRANSIENT_RETRY_SH_LOADED:-}" ]] && return 0
FORGE_TRANSIENT_RETRY_SH_LOADED=1

# Resolve the filters this lib needs through the system default PATH, like
# post-failure-report.lib.sh's guard — diagnostics pass through these, and
# PATH may include repo-installed tools by this point in the run.
_forge_retry_system_filter() {
  local tool="$1" resolved=""
  if ! resolved="$(command -p -v "${tool}")" || [[ "${resolved}" != /* ]] || [ ! -x "${resolved}" ]; then
    printf 'ERROR: required system filter %s is unavailable in the system default PATH\n' "${tool}" >&2
    return 1
  fi
  printf '%s' "${resolved}"
}
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_FORGE_RETRY_TR="$(_forge_retry_system_filter tr)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_FORGE_RETRY_GREP="$(_forge_retry_system_filter grep)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_FORGE_RETRY_CAT="$(_forge_retry_system_filter cat)" || { return 1 2>/dev/null || exit 1; }

forge_is_transient_error() {
  local text="$1"
  local lower
  lower=$(printf '%s' "${text}" | "${_FORGE_RETRY_TR}" '[:upper:]' '[:lower:]')

  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'http[[:space:]]*5[0-9][0-9]|status([:]|[[:space:]]+code:?)[[:space:]]*5[0-9][0-9]|error:[[:space:]]*5[0-9][0-9]|\(http 5[0-9][0-9]\)'; then
    return 0
  fi
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'internal server error|service unavailable|bad gateway|gateway timeout'; then
    return 0
  fi
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'context deadline exceeded|connection reset|i/o timeout|operation timed out|timed out'; then
    return 0
  fi
  # Go net/http (gh) and curl timeout diagnostics that carry no other marker.
  # Specific phrases only: a bare "timeout" would match branch names such as
  # "agent/42-fix-webhook-timeout".
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'tls handshake timeout|ssl connection timeout|timeout awaiting response headers|connection timeout after|client\.timeout exceeded'; then
    return 0
  fi
  return 1
}

# Duplicate PR/MR create. GitHub CLI, GitHub GraphQL, and GitLab 409 all
# include this phrase; other 422/400 validation errors do not.
forge_is_already_exists_error() {
  local lower
  lower=$(printf '%s' "$1" | "${_FORGE_RETRY_TR}" '[:upper:]' '[:lower:]')
  "${_FORGE_RETRY_GREP}" -qE 'already exists' <<< "${lower}"
}

_forge_retry_notice() {
  local msg="$1"
  # Always stderr so success stdout (e.g. a PR URL) stays clean.
  if declare -F gha_echo >/dev/null 2>&1; then
    gha_echo warning "${msg}" >&2
  else
    echo "${msg}" >&2
  fi
}

# Sanitize captured command output before it reaches the runner log.
# Secret redaction (tokens/PEMs) comes from sanitize_failure_detail when
# post-failure-report.lib.sh is loaded. Whether or not it is, the same
# order-safe escaping runs as the final step on every path: the shared
# sanitizers delete "%0A"/"::" piecemeal, and a nested payload such as
# ":%0%0AA:error" can reassemble into a live "::error" command after one
# deletion pass. Escaping instead of deleting avoids that — "%" is escaped
# first and then "::", so no sequence of the escaped output can form "::",
# "%0A" or "%0D". ANSI escapes and other control characters are dropped
# (newline and tab kept).
_forge_retry_sanitize() {
  local text="$1"
  if declare -F sanitize_failure_detail >/dev/null 2>&1; then
    # max_lines=0 disables truncation — this is diagnostic log output, not a
    # length-limited PR comment.
    text="$(sanitize_failure_detail "${text}" 0)"
  fi
  text="$(printf '%s' "${text}" | LC_ALL=C "${_FORGE_RETRY_TR}" -d '\000-\010\013-\037\177')"
  text="${text//%/%25}"
  text="${text//::/%3A%3A}"
  printf '%s' "${text}"
}

# Run a command, retrying transient 5xx/timeout failures with exponential
# backoff (2s, 4s, 8s by default). Non-transient failures return immediately.
forge_retry_transient() {
  local max_attempts="${FORGE_TRANSIENT_RETRY_ATTEMPTS:-3}"
  local delay="${FORGE_TRANSIENT_RETRY_BASE_DELAY:-2}"
  local attempt=1
  local outfile errfile rc combined

  outfile=$(mktemp)
  errfile=$(mktemp)
  # Read by forge_create_pr after this function returns (same shell).
  # shellcheck disable=SC2034
  FORGE_RETRY_LAST_ERROR=""
  # shellcheck disable=SC2064
  trap "rm -f '${outfile}' '${errfile}'" RETURN

  while [ "${attempt}" -le "${max_attempts}" ]; do
    : >"${outfile}"
    : >"${errfile}"
    rc=0
    "$@" >"${outfile}" 2>"${errfile}" || rc=$?

    if [ "${rc}" -eq 0 ]; then
      # shellcheck disable=SC2034
      FORGE_RETRY_LAST_ERROR=""
      "${_FORGE_RETRY_CAT}" "${outfile}"
      return 0
    fi

    combined=$("${_FORGE_RETRY_CAT}" "${outfile}" "${errfile}")
    if [ "${attempt}" -lt "${max_attempts}" ] && forge_is_transient_error "${combined}"; then
      _forge_retry_notice \
        "Transient forge error (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..."
      sleep "${delay}"
      delay=$((delay * 2))
      attempt=$((attempt + 1))
      continue
    fi

    local sanitized_combined
    sanitized_combined="$(_forge_retry_sanitize "${combined}")"
    # shellcheck disable=SC2034
    FORGE_RETRY_LAST_ERROR="${sanitized_combined}"
    printf '%s' "${sanitized_combined}" >&2
    if [ -n "${sanitized_combined}" ]; then
      printf '\n' >&2
    fi
    return "${rc}"
  done

  return 1
}
# END bundled: lib/forge-transient-retry.lib.sh

POST_FAILURE_CATEGORY="${POST_FAILURE_CATEGORY:-}"
POST_FAILURE_DETAIL="${POST_FAILURE_DETAIL:-}"
# Guard against duplicate posts within one script invocation (e.g. trap + explicit
# call). Intentionally not deduped across workflow re-runs: the user should see
# a fresh comment when they actively retry.
POST_FAILURE_REPORTED=false
POST_FAILURE_SECRET_SCAN_MESSAGE="Secret scan blocked the push. See workflow logs for details."
# Set by an optional post_failure_capture_recovery hook (post-code and
# post-fix each define one) before the failure comment is built. NOTE is
# appended to the comment;
# PATCH is the saved patch path, set only when the patch was written.
POST_FAILURE_RECOVERY_NOTE=""
POST_FAILURE_RECOVERY_PATCH=""

# Maximum lines of sanitized detail to include in issue/PR comments.
POST_FAILURE_DETAIL_MAX_LINES="${POST_FAILURE_DETAIL_MAX_LINES:-30}"

_sanitize_workflow_value() {
  local value="$1"
  # Order matters: strip control characters (keeping newlines), neutralize
  # percent signs, then remove workflow-command markers — no encoding
  # round-trip can reassemble a command from the output.
  value="$(printf '%s' "${value}" | LC_ALL=C "${_POST_FAILURE_TR}" -d '\000-\010\013-\037\177')"
  value="${value//%/%25}"
  value="${value//::/}"
  printf '%s' "${value}"
}

# Neutralize line-start GHA workflow commands in comment bodies without
# stripping mid-string :: (e.g. std::string in compiler output).
sanitize_comment_workflow_commands() {
  local value="$1"
  value="$(printf '%s\n' "${value}" | "${_POST_FAILURE_SED}" -E \
    -e 's/^::(warning|error|notice|debug|group|endgroup):://')"
  value="${value//%0A/}"
  value="${value//%0a/}"
  value="${value//%0D/}"
  value="${value//%0d/}"
  # printf '%s' drops trailing newline added by the pipeline above.
  printf '%s' "${value}"
}

# Strip GitHub Actions workflow-command sequences from runner log output.
sanitize_gha_log_output() {
  _sanitize_workflow_value "$1"
}

# Print sanitized command output to stdout or stderr without SC2005 echo-$(cmd) noise.
print_sanitized_gha_log() {
  local sanitized
  sanitized="$(sanitize_gha_log_output "$1")"
  if [ "${2:-}" = "stderr" ]; then
    printf '%s\n' "${sanitized}" >&2
  else
    printf '%s\n' "${sanitized}"
  fi
}

# Emit a GitHub Actions workflow command with a sanitised message body.
gha_echo() {
  local level="$1"
  shift
  printf '::%s::%s\n' "${level}" "$(sanitize_gha_log_output "$*")"
}

_redact_multiline_pem() {
  "${_POST_FAILURE_AWK}" '
    # OpenSSH/RSA/EC/DSA/PKCS8 PEM headers end in "...private key-----".
    # OpenPGP'"'"'s ASCII-armor format instead ends in "...private key
    # block-----" (issue #239) -- the optional "( block)?" covers both
    # without requiring a separate pattern per key format.
    function is_pem_begin(line) {
      return tolower(line) ~ /-----begin .*private key( block)?-----/
    }
    function is_pem_end(line) {
      return tolower(line) ~ /-----end .*private key( block)?-----/
    }
    is_pem_begin($0) {
      print "[REDACTED PRIVATE KEY]"
      in_pem = 1
      next
    }
    is_pem_end($0) {
      in_pem = 0
      next
    }
    in_pem { next }
    { print }
  '
}

_redact_literal_token() {
  local detail="$1"
  local token="$2"

  if [ -z "${token}" ]; then
    printf '%s' "${detail}"
    return 0
  fi

  # Keep credentials inside Bash: PATH may include repo-installed tools by
  # the time a failure is reported. Quoting the pattern makes glob characters
  # in tokens literal, and replacement text is not scanned again.
  printf '%s' "${detail//"${token}"/[REDACTED]}"
}

# Strip tokens and truncate noisy command output before posting publicly.
sanitize_failure_detail() {
  local detail="$1"
  local max_lines="${2:-${POST_FAILURE_DETAIL_MAX_LINES}}"

  detail="$(printf '%s\n' "${detail}" \
    | "${_POST_FAILURE_SED}" -E \
      -e 's/gh[pousr]_[A-Za-z0-9_]{20,}/[REDACTED]/g' \
      -e 's/github_pat_[A-Za-z0-9_]+/[REDACTED]/g' \
      -e 's/glpat-[A-Za-z0-9_-]{20,}/[REDACTED]/g' \
      -e 's/x-access-token:[^@[:space:]]+/x-access-token:[REDACTED]/g' \
      -e 's/oauth2:[^@[:space:]]+/oauth2:[REDACTED]/g' \
      -e 's/(Bearer|token|PRIVATE-TOKEN:)[[:space:]]*[A-Za-z0-9._-]+/\1 [REDACTED]/gi' \
    | _redact_multiline_pem)"

  if [ -n "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${PUSH_TOKEN}")"
  fi
  if [ -n "${GH_TOKEN:-}" ] && [ "${GH_TOKEN}" != "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${GH_TOKEN}")"
  fi
  if [ -n "${GITLAB_TOKEN:-}" ] && [ "${GITLAB_TOKEN}" != "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${GITLAB_TOKEN}")"
  fi

  detail="$(sanitize_comment_workflow_commands "${detail}")"

  if [ "${max_lines}" -gt 0 ]; then
    detail="$(printf '%s\n' "${detail}" | "${_POST_FAILURE_TAIL}" -n "${max_lines}")"
  fi

  printf '%s' "${detail}"
}

set_post_failure() {
  POST_FAILURE_CATEGORY="$1"
  POST_FAILURE_DETAIL="$2"
}

categorize_push_failure() {
  local push_output="$1"

  if echo "${push_output}" | "${_POST_FAILURE_GREP}" -qiE \
    'workflow.*without.*workflows?[[:space:]]+permission|refusing to allow.*GitHub App.*workflow'; then
    echo "push-workflow-permission"
    return 0
  fi

  if echo "${push_output}" | "${_POST_FAILURE_GREP}" -qiE \
    'non-fast-forward|rejected|fetch first|protected branch|GH006|permission denied|not a fast forward|rule violations'; then
    echo "push-rejected"
    return 0
  fi

  echo "push-failed"
}

post_failure_category_label() {
  case "$1" in
    secret-scan) echo "Secret scan blocked" ;;
    pre-commit-blocked) echo "Pre-commit blocked" ;;
    signed-off-by) echo "Signed-off-by rejected" ;;
    signoff-rewrite-failed) echo "Signed-off-by strip failed" ;;
    push-workflow-permission) echo "Push rejected — workflows permission" ;;
    push-rejected) echo "Push rejected" ;;
    push-failed) echo "Push failed" ;;
    pr-creation-failed) echo "PR creation failed" ;;
    branch-validation) echo "Branch validation failed" ;;
    setup-error) echo "Setup error" ;;
    process-output-failed) echo "Structured output processing failed" ;;
    uncommitted-work) echo "Killed before committing" ;;
    *) echo "Post-script failed" ;;
  esac
}

post_failure_security_note() {
  case "$1" in
    push-workflow-permission)
      "${_POST_FAILURE_CAT}" <<'EOF'
> **Security boundary:** the coder app intentionally lacks `workflows` write permission. Changes to `.github/workflows/` must be made outside the agent (e.g., via a manual PR). Re-run the agent without workflow file changes, or apply those changes separately.
EOF
      ;;
    *)
      printf ''
      ;;
  esac
}

post_failure_workflow_run_url() {
  local repo_full_name="$1"
  if declare -F forge_get_workflow_run_url >/dev/null 2>&1; then
    forge_get_workflow_run_url
    return 0
  fi
  local run_repo="${GITHUB_REPOSITORY:-${repo_full_name}}"
  printf '%s/%s/actions/runs/%s' \
    "${GITHUB_SERVER_URL:-https://github.com}" \
    "${run_repo}" \
    "${GITHUB_RUN_ID:-unknown}"
}

build_post_failure_comment() {
  local agent_kind="$1"       # code | fix
  local exit_code="$2"
  local category="$3"
  local detail="$4"
  local repo_full_name="$5"
  local retry_command="$6"
  # Optional: name this label instead of retry_command, where a label is how
  # to ask for the agent (Jira, fullsend ADR 0096).
  local retry_label="${7:-}"

  local label env_note sanitized_detail run_url detail_block indented_detail
  local retry_hint="Retry with \`${retry_command}\` if appropriate."
  local logs_hint="Please check the workflow logs for full details and retry with \`${retry_command}\` if appropriate."
  if [ -n "${retry_label}" ]; then
    retry_hint="If appropriate, retry by adding the \`${retry_label}\` label again, removing it first if it is still on the issue."
    logs_hint="Please check the workflow logs for full details. ${retry_hint}"
  fi

  label="$(post_failure_category_label "${category}")"
  env_note="$(post_failure_security_note "${category}")"
  run_url="$(post_failure_workflow_run_url "${repo_full_name}")"

  if [ "${category}" = "secret-scan" ]; then
    sanitized_detail="${POST_FAILURE_SECRET_SCAN_MESSAGE}"
  else
    sanitized_detail="$(sanitize_failure_detail "${detail}")"
  fi

  if [ -n "${sanitized_detail}" ]; then
    indented_detail="$(printf '%s\n' "${sanitized_detail}" | "${_POST_FAILURE_SED}" 's/^/    /')"
    detail_block="$("${_POST_FAILURE_CAT}" <<EOF

**Details:**
${indented_detail}
EOF
)"
  else
    detail_block=""
  fi

  if [ -n "${env_note}" ]; then
    env_note="${env_note}

"
  fi

  local recovery_block=""
  if [ -n "${POST_FAILURE_RECOVERY_NOTE:-}" ]; then
    recovery_block="
${POST_FAILURE_RECOVERY_NOTE}
"
  fi

  if [ "${category}" = "uncommitted-work" ]; then
    local outcome="uncommitted work discarded"
    local outcome_sentence="so this work was discarded and no PR was opened"
    if [ -n "${POST_FAILURE_RECOVERY_PATCH:-}" ]; then
      outcome="uncommitted work saved as a recovery patch"
      outcome_sentence="so no PR was opened. The work was saved as a recovery patch (see below)"
    fi
    "${_POST_FAILURE_CAT}" <<EOF
⚠️ **${agent_kind} agent killed before committing** — ${outcome} (exit code ${exit_code})

The ${agent_kind} agent left uncommitted changes in the extracted repo and produced no commit to push. The run was likely killed (timeout) before \`git commit\` executed, ${outcome_sentence}.

This is not a successful no-op: staged or untracked files were present when the sandbox was extracted.

${env_note}**Workflow run:** ${run_url}
${detail_block}${recovery_block}
${retry_hint}
EOF
    return 0
  fi

  "${_POST_FAILURE_CAT}" <<EOF
⚠️ **Post-${agent_kind} script failed** — ${label} (exit code ${exit_code})

The ${agent_kind} agent completed, but the post-${agent_kind} script failed before finishing.

${env_note}**Workflow run:** ${run_url}
${detail_block}${recovery_block}
${logs_hint}
EOF
}

_post_failure_ensure_token() {
  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    if [ -z "${GITLAB_TOKEN:-}" ]; then
      export GITLAB_TOKEN="${PUSH_TOKEN:-}"
    fi
  else
    if [ -z "${GH_TOKEN:-}" ]; then
      export GH_TOKEN="${PUSH_TOKEN:-}"
    fi
  fi
}

# Create the last-resort label directly against the forge API. Deliberately
# does not call forge_create_label: that helper swallows errors
# (`2>/dev/null || true` on every forge), so we would never know whether the
# label actually got created. A create failure here is non-fatal (the label
# may already exist), but it must be visible, not silently eaten.
_post_failure_create_label() {
  local label="$1"
  local description="$2"

  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    if [ -z "${REPO_ENCODED:-}" ]; then
      return 1
    fi
    if declare -F _gitlab_code_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_code_api POST "/projects/${REPO_ENCODED}/labels" \
        --data-urlencode "name=${label}" \
        --data-urlencode "description=${description}" \
        --data-urlencode "color=#B60205" >/dev/null
      return $?
    fi
    if declare -F _gitlab_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_api POST "/projects/${REPO_ENCODED}/labels" \
        --data-urlencode "name=${label}" \
        --data-urlencode "description=${description}" \
        --data-urlencode "color=#B60205" >/dev/null
      return $?
    fi
    return 1
  fi

  forge_retry_transient gh label create "${label}" --repo "${REPO_FULL_NAME}" \
    --description "${description}" --color "B60205" --force >/dev/null
}

# Apply the last-resort label directly against the forge API and report the
# real exit status. Deliberately does not call forge_add_label or
# forge_add_pr_label: those helpers are the best-effort production paths
# (github-code-ops.lib.sh / gitlab-code-ops.lib.sh / github-fix-ops.lib.sh /
# gitlab-fix-ops.lib.sh) and unconditionally swallow forge errors
# (`2>/dev/null || true`), so a failure during the same outage that already
# failed the retried comment would go unnoticed no matter how it's wrapped.
# Always go straight to the direct API calls below, wrapped in
# forge_retry_transient, so a persistent failure is actually surfaced.
_post_failure_add_label() {
  local label="$1"
  local target="$2"
  local number="$3"

  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    if [ -z "${REPO_ENCODED:-}" ]; then
      return 1
    fi
    local endpoint
    if [ "${target}" = "pr" ]; then
      endpoint="/projects/${REPO_ENCODED}/merge_requests/${number}"
    else
      endpoint="/projects/${REPO_ENCODED}/issues/${number}"
    fi
    if declare -F _gitlab_code_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_code_api PUT "${endpoint}" \
        --data-urlencode "add_labels=${label}" >/dev/null
      return $?
    fi
    if declare -F _gitlab_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_api PUT "${endpoint}" \
        --data-urlencode "add_labels=${label}" >/dev/null
      return $?
    fi
    return 1
  fi

  if [ "${target}" = "pr" ]; then
    forge_retry_transient gh pr edit "${number}" --repo "${REPO_FULL_NAME}" \
      --add-label "${label}" >/dev/null
    return $?
  fi
  forge_retry_transient gh api "repos/${REPO_FULL_NAME}/issues/${number}/labels" \
    -f "labels[]=${label}" --silent
}

# Last-resort discoverability when even the retried failure comment fails.
# A label survives when every comment attempt is swallowed by a forge outage.
_post_failure_apply_failed_label() {
  local label="$1"
  local target="${2:-issue}"
  local number description

  if [ "${target}" = "pr" ]; then
    number="${PR_NUMBER:-}"
    description="Fix agent post-script failed"
  else
    number="${ISSUE_NUMBER:-}"
    description="Code agent post-script failed"
  fi

  if [ -z "${number}" ] || [ -z "${REPO_FULL_NAME:-}" ]; then
    gha_echo warning "Cannot apply last-resort ${label} label (missing issue/PR number or repo)"
    return 1
  fi

  gha_echo warning "Applying last-resort ${label} label so the failure is discoverable"

  if ! _post_failure_create_label "${label}" "${description}"; then
    gha_echo warning "Failed to create last-resort ${label} label (may already exist)"
  fi

  if _post_failure_add_label "${label}" "${target}" "${number}"; then
    return 0
  fi

  # `number` may be the unvalidated raw env value on this path; escape it
  # order-safely (not delete-based) before it reaches a workflow-command line.
  local log_number
  log_number="$(_forge_retry_sanitize "${number}")"
  gha_echo warning "Failed to apply last-resort ${label} label to ${target} #${log_number}"
  return 1
}

report_post_failure_to_issue() {
  local exit_code="${1:-$?}"
  local safe_issue_number

  if [ "${POST_FAILURE_REPORTED}" = "true" ]; then
    return 0
  fi
  POST_FAILURE_REPORTED=true

  local category="${POST_FAILURE_CATEGORY:-post-script-error}"

  # Preserve the agent's work before reporting. Called under `||` so a
  # failing step inside the hook cannot abort the report under set -e.
  if declare -F post_failure_capture_recovery >/dev/null 2>&1; then
    post_failure_capture_recovery "${category}" || true
  fi

  local detail="${POST_FAILURE_DETAIL:-Post-code script failed before push or PR creation completed.}"
  local body retry_label=""
  # An external work item's comment can only reach Jira (see below), where
  # a label is how to ask for the code agent (fullsend ADR 0096).
  if [ "${EXTERNAL_WORK_ITEM:-false}" = "true" ]; then
    retry_label="fs:code:ready"
  fi
  # REPO_FULL_NAME is required by post-code.src.sh setup.
  # Reporting must not replace the original failure, even if rendering fails.
  # shellcheck disable=SC2153
  if ! body="$(build_post_failure_comment \
    "code" "${exit_code}" "${category}" "${detail}" \
    "${REPO_FULL_NAME}" "/fs-code" "${retry_label}")"; then
    gha_echo warning "Could not build the post-code failure comment; see workflow logs"
    return 0
  fi

  # An external tracker may have no corresponding target-forge issue. The
  # workflow status notification remains the source-of-truth; do not guess a
  # target issue number and risk commenting on unrelated work. A caller that
  # can write to the tracker defines post_external_failure_comment
  # (post-code does, for Jira); its result never changes this exit path.
  if [ "${EXTERNAL_WORK_ITEM:-false}" = "true" ]; then
    if declare -F post_external_failure_comment >/dev/null 2>&1 \
       && post_external_failure_comment "${body}"; then
      return 0
    fi
    gha_echo warning "Post-code failure for ${WORK_ITEM_KEY:-external work item}; see workflow logs"
    return 0
  fi

  _post_failure_ensure_token

  # ISSUE_NUMBER is required by post-code.src.sh for forge work items.
  # shellcheck disable=SC2153
  safe_issue_number="$(_sanitize_workflow_value "${ISSUE_NUMBER}")"

  gha_echo warning "Posting failure comment to issue #${safe_issue_number}..."
  if declare -F forge_post_issue_comment >/dev/null 2>&1; then
    if ! forge_retry_transient forge_post_issue_comment "${body}"; then
      gha_echo warning "Failed to post error comment to issue #${safe_issue_number}"
      _post_failure_apply_failed_label "fs:code:failed" "issue" || true
    fi
  else
    if ! forge_retry_transient gh issue comment "${ISSUE_NUMBER}" \
      --repo "${REPO_FULL_NAME}" \
      --body "${body}"; then
      gha_echo warning "Failed to post error comment to issue #${safe_issue_number}"
      _post_failure_apply_failed_label "fs:code:failed" "issue" || true
    fi
  fi
}

report_post_failure_to_pr() {
  local exit_code="${1:-$?}"
  local safe_pr_number

  if [ "${POST_FAILURE_REPORTED}" = "true" ]; then
    return 0
  fi
  POST_FAILURE_REPORTED=true

  _post_failure_ensure_token

  local category="${POST_FAILURE_CATEGORY:-post-script-error}"

  # Preserve the agent's work before reporting. Called under `||` so a
  # failing step inside the hook cannot abort the report under set -e.
  if declare -F post_failure_capture_recovery >/dev/null 2>&1; then
    post_failure_capture_recovery "${category}" || true
  fi

  local detail="${POST_FAILURE_DETAIL:-Post-fix script failed before push or PR update completed.}"
  local body
  safe_pr_number="$(_sanitize_workflow_value "${PR_NUMBER}")"
  # PR_NUMBER and REPO_FULL_NAME are required by post-fix.src.sh before sourcing.
  # shellcheck disable=SC2153
  body="$(build_post_failure_comment \
    "fix" "${exit_code}" "${category}" "${detail}" \
    "${REPO_FULL_NAME}" "/fs-fix")"

  gha_echo warning "Posting failure comment to PR #${safe_pr_number}..."
  if declare -F forge_post_pr_comment >/dev/null 2>&1; then
    if ! forge_retry_transient forge_post_pr_comment "${PR_NUMBER}" "${body}"; then
      gha_echo warning "Failed to post error comment to PR #${safe_pr_number}"
      _post_failure_apply_failed_label "fs:fix:failed" "pr" || true
    fi
  else
    if ! forge_retry_transient gh pr comment "${PR_NUMBER}" \
      --repo "${REPO_FULL_NAME}" \
      --body "${body}"; then
      gha_echo warning "Failed to post error comment to PR #${safe_pr_number}"
      _post_failure_apply_failed_label "fs:fix:failed" "pr" || true
    fi
  fi
}

post_fail_to_issue() {
  local category="$1"
  local detail="${2:-}"
  set_post_failure "${category}" "${detail}"
  report_post_failure_to_issue 1
  exit 1
}

post_fail_to_pr() {
  local category="$1"
  local detail="${2:-}"
  set_post_failure "${category}" "${detail}"
  report_post_failure_to_pr 1
  exit 1
}
# END bundled: lib/post-failure-report.lib.sh
# shellcheck source=lib/gitleaks-install.lib.sh
# BEGIN bundled: lib/gitleaks-install.lib.sh
# gitleaks-install.lib.sh — Platform-aware gitleaks download and verification.
#
# Source from post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR_POST}/lib/gitleaks-install.lib.sh"
#
# Provides:
#   resolve_platform   — detect OS/arch and print a platform key (e.g. linux_x64)
#   gitleaks_sha256    — print the SHA-256 checksum for a given platform key
#   verify_checksum    — verify a file against an expected SHA-256 hash
#   install_gitleaks   — select the expected version or checksum-install it; export GITLEAKS_BIN
#
# Uses case statements (not declare -A / mapfile) so the script runs on
# bash 3.2 (macOS system bash).

# shellcheck shell=bash

[[ -n "${GITLEAKS_INSTALL_SH_LOADED:-}" ]] && return 0
GITLEAKS_INSTALL_SH_LOADED=1

GITLEAKS_VERSION="8.30.1"

gitleaks_sha256() {
  case "$1" in
    linux_x64)    echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb" ;;
    linux_arm64)  echo "e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080" ;;
    darwin_x64)   echo "dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709" ;;
    darwin_arm64) echo "b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5" ;;
    *) return 1 ;;
  esac
}

resolve_platform() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"

  case "${os}" in
    Linux)  os="linux" ;;
    Darwin) os="darwin" ;;
    *)
      echo "::error::Unsupported OS for gitleaks: ${os}" >&2
      return 1
      ;;
  esac

  case "${arch}" in
    x86_64|amd64) arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)
      echo "::error::Unsupported architecture for gitleaks: ${arch}" >&2
      return 1
      ;;
  esac

  echo "${os}_${arch}"
}

verify_checksum() {
  local file="$1"
  local expected="$2"

  if command -v sha256sum >/dev/null 2>&1; then
    echo "${expected}  ${file}" | sha256sum -c -
  elif command -v shasum >/dev/null 2>&1; then
    echo "${expected}  ${file}" | shasum -a 256 -c -
  else
    echo "::error::Neither sha256sum nor shasum found — cannot verify gitleaks checksum" >&2
    return 1
  fi
}

install_gitleaks() {
  local install_dir="${HOME}/.local/bin"
  local installed_version path_bin path_dir
  path_bin="$(command -v gitleaks 2>/dev/null || true)"
  case "${path_bin}" in
    /*) ;;
    "") ;;
    *) path_bin="${PWD}/${path_bin}" ;;
  esac

  if [ -n "${path_bin}" ] && [ -x "${path_bin}" ] \
    && installed_version="$("${path_bin}" version 2>/dev/null)" \
    && [ "${installed_version}" = "${GITLEAKS_VERSION}" ]; then
    GITLEAKS_BIN="${path_bin}"
    export GITLEAKS_BIN
    path_dir="${path_bin%/*}"
    export PATH="${path_dir}:${PATH}"
    return 0
  fi

  GITLEAKS_BIN="${install_dir}/gitleaks"
  if [ -x "${GITLEAKS_BIN}" ] \
    && installed_version="$("${GITLEAKS_BIN}" version 2>/dev/null)" \
    && [ "${installed_version}" = "${GITLEAKS_VERSION}" ]; then
    export GITLEAKS_BIN
    export PATH="${install_dir}:${PATH}"
    return 0
  fi

  echo "Installing gitleaks v${GITLEAKS_VERSION}..."
  local platform checksum tarball
  platform="$(resolve_platform)"
  checksum="$(gitleaks_sha256 "${platform}" || true)"
  if [ -z "${checksum}" ]; then
    echo "::error::No gitleaks checksum for platform: ${platform}" >&2
    return 1
  fi
  mkdir -p "${install_dir}"
  tarball="$(mktemp)"
  if ! curl -fsSL \
       "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz" \
       -o "${tarball}" \
     || ! verify_checksum "${tarball}" "${checksum}" \
     || ! tar xzf "${tarball}" -C "${install_dir}" gitleaks; then
    rm -f "${tarball}"
    echo "::error::Failed to download and verify gitleaks v${GITLEAKS_VERSION} (${platform})" >&2
    return 1
  fi
  rm -f "${tarball}"

  if ! installed_version="$("${GITLEAKS_BIN}" version 2>/dev/null)" \
    || [ "${installed_version}" != "${GITLEAKS_VERSION}" ]; then
    echo "::error::Installed gitleaks does not report expected version ${GITLEAKS_VERSION}" >&2
    return 1
  fi

  export GITLEAKS_BIN
  export PATH="${install_dir}:${PATH}"
}
# END bundled: lib/gitleaks-install.lib.sh
# shellcheck source=lib/precommit-gate.lib.sh
# BEGIN bundled: lib/precommit-gate.lib.sh
# precommit-gate.lib.sh — Shared pre-commit gate for validation loop and post-scripts.
#
# Source from validate-code-output.src.sh / post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
#
# Provides:
#   precommit_install_deps     — Auto-install pre-commit tool dependencies
#   precommit_run_gate         — Run pre-commit with optional auto-fix retry
#
# Output contract (set by precommit_run_gate, read by callers):
#   PRECOMMIT_GATE_RESULT       — "pass" | "fail" | "skip"
#   PRECOMMIT_GATE_CATEGORY     — failure category
#   PRECOMMIT_GATE_DETAIL       — failure detail text
#   PRECOMMIT_GATE_SECRET_FAIL  — "true" if secret-scan failed after auto-fix
#   PRECOMMIT_GATE_SIGNOFF_FAIL — "true" if signed-off-by failed after auto-fix
#
# Optional controls (set by callers before calling precommit_run_gate):
#   PRECOMMIT_GATE_AUTOFIX      — "true" (default) to auto-fix + amend;
#                                  "false" to check-only (no git writes)

# shellcheck shell=bash

[[ -n "${PRECOMMIT_GATE_SH_LOADED:-}" ]] && return 0
PRECOMMIT_GATE_SH_LOADED=1

# ---------------------------------------------------------------------------
# Signed-off-by trailer helpers
#
# The post-scripts strip an agent's trailer instead of discarding the run.
# SCAN_RANGE can cover human commits (post-fix widens it to merge-base after a
# rebase), and a human's sign-off is a DCO attestation that must survive, so
# every helper is scoped to agent-authored commits.
# ---------------------------------------------------------------------------

# signoff_bot_email — agent's git identity, exported by the dispatch workflow.
# Empty means unknown: detection stays broad so a trailer is still noticed, but
# signoff_strip_range refuses to rewrite rather than risk a human's sign-off.
signoff_bot_email() {
  printf '%s' "${GIT_BOT_EMAIL:-${GIT_COMMITTER_EMAIL:-}}"
}

# commit_author_identity SHA — prints "name<TAB>email". A commit published
# through the GitHub API (docs/code.md "Signed commits") is authored by the
# App's bot user and carries the sandbox identity in an `Authored-by: name
# <email>` trailer. The trailer is the author only when the git author is
# that bot (name ending in `[bot]`, email GIT_BOT_EMAIL) and the commit
# carries exactly one; anything else is read from the git author fields.
commit_author_identity() {
  local sha="$1" name email trailers
  IFS=$'\t' read -r name email <<< "$(git log -1 --format='%an%x09%ae' "${sha}" 2>/dev/null)"
  if [[ "${name}" == *"[bot]" && "${email}" == "$(signoff_bot_email)" ]]; then
    trailers="$(git log -1 --format='%(trailers:key=Authored-by,valueonly)' "${sha}" 2>/dev/null | sed '/^$/d')"
    if [ "$(printf '%s\n' "${trailers}" | grep -c .)" = "1" ]; then
      case "${trailers}" in
        *" <"*">")
          name="${trailers% <*}"
          email="${trailers##* <}"
          email="${email%>}"
          ;;
      esac
    fi
  fi
  printf '%s\t%s\n' "${name}" "${email}"
}

# signoff_is_bot_commit <sha> — 0 when the commit is in scope for rewriting.
# Author, not committer: a rebase re-stamps the committer onto commits the
# human wrote. Author is also what the DCO app checks when it waives bots.
signoff_is_bot_commit() {
  local _sb_bot _sb_email
  _sb_bot="$(signoff_bot_email)"
  [ -z "${_sb_bot}" ] && return 0
  IFS=$'\t' read -r _ _sb_email <<< "$(commit_author_identity "$1")"
  [ "${_sb_email}" = "${_sb_bot}" ]
}

# signoff_count_range <range> — number of in-scope commits carrying a trailer.
# --first-parent is hardcoded here (not folded into the range string) so a
# forge-conflict merge's second parent (historical target-branch commits)
# is never walked; it's a no-op when the range has no merge commits.
signoff_count_range() {
  local _sc_n=0 _sc_sha
  for _sc_sha in $(git rev-list --first-parent "$1" 2>/dev/null); do
    if signoff_is_bot_commit "${_sc_sha}" \
       && git log -1 --format='%B' "${_sc_sha}" | grep -q '^Signed-off-by:'; then
      _sc_n=$((_sc_n + 1))
    fi
  done
  printf '%s' "${_sc_n}"
}

# signoff_present_in_range <range> — 0 when an in-scope commit carries one.
signoff_present_in_range() {
  [ "$(signoff_count_range "$1")" -gt 0 ]
}

# signoff_strip_range <range> — drop the trailer from in-scope messages.
# Diagnoses to stderr and returns non-zero on rewrite failure so callers fail
# closed. Never touches commits below the range's base.
signoff_strip_range() {
  local _ss_range="$1" _ss_bot _ss_tmp _ss_sed _ss_sha
  local _ss_base="" _ss_tip_n=0 _ss_in_tip=1 _ss_below=0 _ss_shas=""
  _ss_bot="$(signoff_bot_email)"
  # Skip line 1 so a message whose subject IS the trailer keeps a subject.
  _ss_sed='1!{/^Signed-off-by:/d;}'

  # Without an identity every commit looks like the agent's, and the range can
  # hold a human's DCO sign-off. Refuse rather than guess.
  if [ -z "${_ss_bot}" ]; then
    echo "signoff-strip: agent git identity unavailable (GIT_BOT_EMAIL unset)" >&2
    return 1
  fi

  # Narrow the rewrite to the contiguous run of agent commits at the tip.
  # filter-branch re-creates every commit it is handed even when the filter is
  # cat, and commit-tree cannot reproduce gpgsig, so a human commit inside the
  # range would lose its signature and change SHA. Agent commits sit at the
  # tip in practice; an in-scope trailer below a human commit fails closed.
  # --first-parent (hardcoded, not folded into the range string) keeps a
  # forge-conflict merge's second parent out of scope; no-op otherwise.
  for _ss_sha in $(git rev-list --first-parent "${_ss_range}" 2>/dev/null); do
    if [ "${_ss_in_tip}" -eq 1 ] && signoff_is_bot_commit "${_ss_sha}"; then
      _ss_tip_n=$((_ss_tip_n + 1))
      _ss_base="${_ss_sha}"
      _ss_shas="${_ss_shas} ${_ss_sha}"
    else
      _ss_in_tip=0
      if signoff_is_bot_commit "${_ss_sha}" \
         && git log -1 --format='%B' "${_ss_sha}" | grep -q '^Signed-off-by:'; then
        _ss_below=1
      fi
    fi
  done
  if [ "${_ss_below}" -eq 1 ]; then
    echo "signoff-strip: an agent commit with a trailer sits below a non-agent commit; refusing to rewrite past it" >&2
    return 1
  fi
  [ "${_ss_tip_n}" -eq 0 ] && return 0

  # filter-branch refuses on unstaged changes; refresh first because
  # diff-files is stat-based and a fresh checkout can look dirty.
  git update-index -q --refresh >/dev/null 2>&1 || true
  if ! git diff-files --quiet; then
    echo "signoff-strip: worktree has unstaged changes to tracked files" >&2
    return 1
  fi

  if [ "${_ss_tip_n}" -eq 1 ]; then
    _ss_tmp="$(mktemp)"
    if ! git log -1 --format='%B' HEAD | sed "${_ss_sed}" > "${_ss_tmp}"; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: could not read the commit message" >&2
      return 1
    fi
    # --amend re-stamps the committer, so carry the original across.
    # --only keeps it to the message; a bare --amend would sweep staged
    # files in past the secret scan.
    if ! GIT_COMMITTER_NAME="$(git log -1 --format='%cn' HEAD)" \
         GIT_COMMITTER_EMAIL="$(git log -1 --format='%ce' HEAD)" \
         GIT_COMMITTER_DATE="$(git log -1 --format='%cD' HEAD)" \
         git commit --amend --only --no-verify -F "${_ss_tmp}" >/dev/null; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: git commit --amend failed" >&2
      return 1
    fi
    rm -f "${_ss_tmp}"
    return 0
  fi

  # filter-branch also refuses on a dirty index. The single-commit path above
  # tolerates one, because --only keeps staged files out of the commit.
  if ! git diff-index --quiet --cached HEAD; then
    echo "signoff-strip: index has staged changes" >&2
    return 1
  fi

  # The narrowed range is agent-only by construction; as a second line of
  # defence the filter rewrites only the commits the walk selected, which
  # filter-branch names through GIT_COMMIT.
  # --first-parent (passed to the underlying rev-list, same as the walk above)
  # keeps a forge-conflict merge's second parent — historical target-branch
  # commits — out of the rewrite. Without it, filter-branch regenerates every
  # commit it is handed, including that second-parent history, which changes
  # its SHAs and breaks the merge's TRUSTED_TARGET_SHA ancestry.
  if ! FILTER_BRANCH_SQUELCH_WARNING=1 SIGNOFF_SHAS="${_ss_shas} " \
       git filter-branch -f \
       --msg-filter 'case "${SIGNOFF_SHAS}" in *" ${GIT_COMMIT} "*) sed '"'${_ss_sed}'"' ;; *) cat ;; esac' \
       -- --first-parent "${_ss_base}^..HEAD" >/dev/null; then
    echo "signoff-strip: git filter-branch failed" >&2
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# precommit_install_deps <target_branch> [<target_rev>]
#
# Auto-install pre-commit tool dependencies from .pre-commit-tools.yaml.
# The target branch's copy of .pre-commit-tools.yaml is read from
# <target_rev> (default: origin/<target_branch>); publishing callers pass
# the SHA they pinned from a fresh fetch of the target.
# Looks for resolve-precommit-tools.py and install-precommit-tools.sh
# relative to the calling script, then in workspace fallback paths.
# ---------------------------------------------------------------------------
precommit_install_deps() {
  local _pid_target_branch="${1:-main}"
  local _pid_target_rev="${2:-origin/${_pid_target_branch}}"

  if [ ! -f .pre-commit-config.yaml ]; then
    return 0
  fi

  # Locate companion scripts.  The BASH_SOURCE-relative lookup covers the
  # case where the caller (post-code.sh, post-fix.sh) sits next to them;
  # the workspace fallback covers the common CI layout.
  local _pid_resolve="" _pid_install=""
  local _pid_script_dir
  # BASH_SOURCE[1] is the direct caller of this function (the sourcing
  # script).  Fall back to BASH_SOURCE[0] (this lib itself, which the
  # bundler inlines into the caller).
  _pid_script_dir="$(cd "$(dirname "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}")" && pwd)"

  if [ -f "${_pid_script_dir}/resolve-precommit-tools.py" ] \
     && [ -f "${_pid_script_dir}/install-precommit-tools.sh" ]; then
    _pid_resolve="${_pid_script_dir}/resolve-precommit-tools.py"
    _pid_install="${_pid_script_dir}/install-precommit-tools.sh"
  fi

  # Workspace fallback — these companion scripts were never migrated into
  # this repo, so the BASH_SOURCE lookup above usually misses.
  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    local _pid_ws="${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}}"
    if [ -n "${_pid_ws}" ]; then
      local _pid_cand
      for _pid_cand in "${_pid_ws}/scripts" "${_pid_ws}/.fullsend/scripts"; do
        if [ -f "${_pid_cand}/resolve-precommit-tools.py" ] \
           && [ -f "${_pid_cand}/install-precommit-tools.sh" ]; then
          _pid_resolve="${_pid_cand}/resolve-precommit-tools.py"
          _pid_install="${_pid_cand}/install-precommit-tools.sh"
          break
        fi
      done
    fi
  fi

  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    gha_echo warning "Pre-commit tool auto-install skipped: companion scripts not found"
    gha_echo warning "Pre-commit hooks requiring system tools (e.g. lychee) may fail"
    return 0
  fi

  local _pid_manifest _pid_local_reg
  _pid_manifest="$(mktemp)"
  _pid_local_reg="$(mktemp)"
  local _pid_args=(".")
  if git show "${_pid_target_rev}:.pre-commit-tools.yaml" \
       > "${_pid_local_reg}" 2>/dev/null; then
    _pid_args+=("--local-registry" "${_pid_local_reg}")
  fi
  if python3 "${_pid_resolve}" "${_pid_args[@]}" > "${_pid_manifest}"; then
    if [ -s "${_pid_manifest}" ] \
       && jq -e '.tools | length > 0' "${_pid_manifest}" >/dev/null 2>&1; then
      bash "${_pid_install}" "${_pid_manifest}"
    fi
  else
    gha_echo warning "Pre-commit tool resolution failed — continuing without auto-install"
  fi
  rm -f "${_pid_manifest}" "${_pid_local_reg}"
}

# ---------------------------------------------------------------------------
# _precommit_cached_python
#
# pre-commit resolves a hook's language_version through PATH: when
# default_language_version is set, it asks virtualenv for that interpreter
# before it can build any language:python hook environment. The GitHub runner
# images put only the OS python on PATH (3.12 on ubuntu-24.04) and keep newer
# interpreters in the tool cache, which reaches PATH only after
# actions/setup-python or astral-sh/setup-uv has run. Neither runs in a
# harness post-script, so a repo that pins a newer interpreter fails to build
# its hook environments and the gate fails — even for a docs-only change,
# because the text-file hooks (trailing-whitespace, end-of-file-fixer) live in
# a language:python repository.
#
# Prints the cached executable for the explicit pre-commit default Python
# declaration. Exact patch pins must match the executable's version. Project
# metadata does not select pre-commit's hook interpreter.
#
# Uses an interpreter already in the runner's tool cache, on hosted or
# self-hosted runners. Warns rather than downloading one in a post-script.
#
# Never fails the run: no declaration, or an interpreter already on PATH, is a
# silent no-op. An unsatisfiable one warns and leaves the gate to report the
# failure as it does today.
#
# PRECOMMIT_PYTHON_TOOLCACHE_DIR overrides the tool-cache root (tests).
# ---------------------------------------------------------------------------
_precommit_cached_python() {
  local raw="" spec minor arch candidate version version_dir
  local -a version_dirs
  local cache_dir="${PRECOMMIT_PYTHON_TOOLCACHE_DIR:-${RUNNER_TOOL_CACHE:-/opt/hostedtoolcache}/Python}"

  if [ -f .pre-commit-config.yaml ]; then
    if ! raw="$(
      if [[ "$(yq --version 2>/dev/null)" == *mikefarah/yq*" version v4."* ]]; then
        yq -r '.default_language_version.python | select(tag == "!!str")' .pre-commit-config.yaml 2>/dev/null
      elif python3 -P -c 'import yaml' >/dev/null 2>&1; then
        python3 -P - 2>/dev/null <<'PY'
import yaml

with open(".pre-commit-config.yaml", encoding="utf-8") as config_file:
    config = yaml.safe_load(config_file)
if isinstance(config, dict):
    versions = config.get("default_language_version")
    if isinstance(versions, dict) and isinstance(versions.get("python"), str):
        print(versions["python"])
PY
      else
        # Without a YAML parser, recognize only literal block and single-entry
        # flow mappings. Aliases and other YAML forms need a proper parser.
        awk '
          function print_pin(value, quote) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            quote = substr(value, 1, 1)
            if ((quote == "\"" || quote == "\047") && substr(value, length(value), 1) == quote)
              value = substr(value, 2, length(value) - 2)
            if (value ~ /^(python|cpython-)?[0-9]+\.[0-9]+(\.[0-9]+)?$/)
              print value
          }
          { sub(/[[:space:]]+#.*/, ""); sub(/[[:space:]]+$/, "") }
          /^default_language_version:([[:space:]]|$)/ {
            sub(/^default_language_version:[[:space:]]*/, "")
            if ($0 == "") { in_block = 1; next }
            if (sub(/^\{[[:space:]]*python:[[:space:]]+/, "") && sub(/\}$/, ""))
              print_pin($0)
            exit
          }
          in_block && /^(#|$)/ { next }
          in_block && /^[^[:space:]]/ { exit }
          in_block {
            match($0, /^ +/)
            if (!child_indent) child_indent = RLENGTH
            if (RLENGTH == child_indent && sub(/^ +python:[[:space:]]+/, "")) {
              print_pin($0)
              exit
            }
          }
        ' .pre-commit-config.yaml
      fi
)"; then
      gha_echo warning "Could not read the Python declaration in .pre-commit-config.yaml" >&2
      return 0
    fi
  fi
  spec="$(printf '%s' "${raw}" | tr -d '[:space:]')"
  spec="${spec//\"/}"
  spec="${spec//\'/}"
  spec="${spec#cpython-}"
  spec="${spec#python}"
  [[ "${spec}" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] || return 0
  minor="${BASH_REMATCH[1]}"

  [[ "${cache_dir}" == /* ]] || cache_dir="${PWD}/${cache_dir}"
  if [ "${spec}" = "${minor}" ]; then
    if command -v "python${minor}" >/dev/null 2>&1; then
      return 0
    fi
    version_dirs=("${cache_dir}/${minor}".*)
  else
    for candidate in "python${spec}" "python${minor}"; do
      if version="$(command "${candidate}" --version 2>/dev/null)" &&
           [ "${version}" = "Python ${spec}" ]; then
        return 0
      fi
    done
    version_dirs=("${cache_dir}/${spec}")
  fi

  case "${RUNNER_ARCH:-$(uname -m)}" in
    X64|x64|x86_64|amd64) arch=x64 ;;
    ARM64|arm64|aarch64) arch=arm64 ;;
    *)
      gha_echo warning "Pre-commit pins Python ${spec}, but the runner architecture has no supported Python tool-cache layout" >&2
      return 0
      ;;
  esac

  for version_dir in "${version_dirs[@]}"; do
    candidate="${version_dir}/${arch}/bin/python${minor}"
    [ -x "${candidate}" ] || continue
    version="$("${candidate}" --version 2>/dev/null)" || continue
    if [[ "${version}" == "Python ${spec}" ||
          ( "${spec}" == "${minor}" && "${version}" == "Python ${minor}."* ) ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done

  gha_echo warning "Pre-commit pins Python ${spec}, but no matching interpreter was found on PATH or in the ${arch} tool cache" >&2
  return 0
}

# Give virtualenv the versioned executable without shadowing the runner's
# python or pip. The subshell owns both PATH and the temporary directory.
_precommit_run_with_python() (
  local interpreter="$1" link_dir="" hook_path="${PATH}"
  shift
  if [ -n "${interpreter}" ]; then
    if link_dir="$(mktemp -d)"; then
      trap 'rm -rf -- "${link_dir}"' EXIT
    fi
    if [ -n "${link_dir}" ] && ln -s "${interpreter}" "${link_dir}/${interpreter##*/}"; then
      echo "Pre-commit interpreter: using ${interpreter}"
      hook_path="${link_dir}:${PATH}"
    else
      gha_echo warning "Could not expose ${interpreter} to pre-commit"
    fi
  fi
  PATH="${hook_path}" pre-commit run --files "$@"
)

# ---------------------------------------------------------------------------
# precommit_run_gate <changed_files_var> <scan_range> <target_branch> <merge_base> [<target_rev>]
#
# Run pre-commit on changed files with optional auto-fix retry.
#
# Parameters:
#   $1 — name of a bash array variable holding changed file paths (nameref)
#   $2 — gitleaks --log-opts for the re-scan after auto-fix: a plain range
#        (e.g. "abc123..HEAD") or "--first-parent abc123..HEAD" when the
#        caller detected a merge commit in range. The signoff helpers below
#        need a plain git-rev-list range, so any "--first-parent " prefix is
#        stripped before use — they add --first-parent internally instead.
#   $3 — target branch name (for fallback diff derivation)
#   $4 — merge-base commit (for diff derivation after auto-fix)
#   $5 — optional target revision for the fallback diff when $4 is empty
#        (default: origin/<target_branch>); publishing callers pass the SHA
#        they pinned from a fresh fetch of the target
#
# The function always returns 0.  Callers inspect the output variables to
# decide what to do (post_fail_to_issue, exit 1, etc.).
#
# When PRECOMMIT_GATE_AUTOFIX is "false", no git writes occur — the
# function runs pre-commit once and reports the result.  This is the
# mode used by the validation-loop script, where the repo is an
# extracted copy and git amends would be invisible to the sandbox agent.
# ---------------------------------------------------------------------------
precommit_run_gate() {
  local -n _pg_files=$1
  local _pg_scan_range="$2"
  local _pg_target_branch="$3"
  local _pg_merge_base="$4"
  local _pg_target_rev="${5:-origin/${_pg_target_branch}}"
  local _pg_target_pinned="${5:+true}"
  # signoff_* helpers take a plain git-rev-list range and add --first-parent
  # themselves; strip any "--first-parent " prefix a caller folded into $2
  # for the gitleaks --log-opts use below, so the two don't fight over quoting.
  local _pg_plain_range="${_pg_scan_range#--first-parent }"

  # Output contract — callers read these after the function returns.
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="skip"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SECRET_FAIL="false"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SIGNOFF_FAIL="false"

  if [ ! -f .pre-commit-config.yaml ]; then
    echo "No .pre-commit-config.yaml — skipping pre-commit check"
    return 0
  fi

  if ! command -v pre-commit >/dev/null 2>&1; then
    echo "Installing pre-commit..."
    pip install "pre-commit==4.5.1" 2>/dev/null \
      || pip3 install "pre-commit==4.5.1" 2>/dev/null \
      || pipx install "pre-commit==4.5.1" 2>/dev/null \
      || gha_echo warning "Failed to install pre-commit"
  fi

  if ! command -v pre-commit >/dev/null 2>&1; then
    gha_echo warning "pre-commit not available — skipping authoritative check"
    return 0
  fi

  echo "Running pre-commit on changed files..."
  local _pg_output="" _pg_python
  _pg_python="$(_precommit_cached_python)"
  if _pg_output="$(_precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" 2>&1)"; then
    print_sanitized_gha_log "${_pg_output}"
    echo "Pre-commit passed — all hooks clean"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="pass"
    return 0
  fi

  print_sanitized_gha_log "${_pg_output}"

  # --- Auto-fix retry (only when PRECOMMIT_GATE_AUTOFIX is not "false") ---
  if [ "${PRECOMMIT_GATE_AUTOFIX:-true}" != "false" ] \
     && git diff --name-only -- "${_pg_files[@]}" | grep -q .; then
    gha_echo warning "Pre-commit hooks auto-fixed files — re-staging and retrying"
    echo "Auto-fixed files:"
    git diff --name-only -- "${_pg_files[@]}" | sed 's/^/  /'
    git diff --name-only -z -- "${_pg_files[@]}" | xargs -0 -r git add --
    # HEAD can be a forge-conflict resolution merge (issue #1518). Amending
    # it would change the merge's tree, but the per-merge `--pipe` secret
    # scan that covers merge-introduced content (post-fix.src.sh section 1)
    # only runs once, before this gate — the `--log-opts` re-scan just below
    # emits no patch at all for a "Merge:" commit, so an amended merge tree
    # would never be scanned by anything. Create a new non-merge commit for
    # the autofix instead: the merge commit's already-scanned tree stays
    # untouched, and the new commit is an ordinary first-parent commit the
    # `--log-opts` re-scan below can see.
    if git rev-parse -q --verify HEAD^2 >/dev/null 2>&1; then
      git commit -m "pre-commit: autofix forge-conflict resolution"
    else
      git commit --amend --no-edit
    fi

    # Re-run secret scan on the amended commit.
    echo "Re-running secret scan on amended commit..."
    local _pg_gl_output=""
    if ! _pg_gl_output="$(gitleaks detect --source . \
           --log-opts="${_pg_scan_range}" --redact 2>&1)"; then
      print_sanitized_gha_log "${_pg_gl_output}" stderr
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_SECRET_FAIL="true"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="secret-scan"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${POST_FAILURE_SECRET_SCAN_MESSAGE}"
      return 0
    fi

    # Re-check signed-off-by trailers — strip if present (defense-in-depth).
    # The auto-fix amend above can only have re-added a trailer to HEAD (a repo
    # commit-msg hook); section 3b already cleaned the rest of the range.
    if signoff_present_in_range "${_pg_plain_range}"; then
      gha_echo warning "Signed-off-by trailer found after auto-fix amend — stripping"
      if ! signoff_strip_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signoff-rewrite-failed"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Could not strip the Signed-off-by trailer added after pre-commit auto-fix."
        return 0
      fi
      # Re-scan: fail only if a trailer survives a rewrite that reported success
      if signoff_present_in_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signed-off-by"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Signed-off-by trailer persists after rewrite attempt."
        return 0
      fi
      echo "Signed-off-by trailer removed after auto-fix amend"
    fi

    # Re-derive changed files after the amend.
    local _pg_new_changed=""
    if [ -n "${_pg_merge_base}" ]; then
      _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_merge_base}..HEAD")"
    else
      if [ "${_pg_target_pinned}" = "true" ]; then
        # A pinned target leaves no reason to guess a narrower range.
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_target_rev}..HEAD" 2>/dev/null || true)"
      else
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only \
          "${_pg_target_rev}..HEAD" 2>/dev/null \
          || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
      fi
    fi

    if [ -z "${_pg_new_changed}" ]; then
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="Pre-commit hooks removed all changes; commit is now empty."
      return 0
    fi

    # Rebuild the caller's array with the updated file list.
    _pg_files=()
    while IFS= read -r _pg_line; do
      _pg_files+=("${_pg_line}")
    done <<< "${_pg_new_changed}"

    # Single retry.
    local _pg_retry_output=""
    if _pg_retry_output="$(_precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" 2>&1)"; then
      print_sanitized_gha_log "${_pg_retry_output}"
      if git diff --name-only -- "${_pg_files[@]}" | grep -q .; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Retry pre-commit left additional unstaged changes; committed content would diverge from what pre-commit validated."
        return 0
      fi
      echo "Pre-commit passed after auto-fix re-stage"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="pass"
      return 0
    else
      print_sanitized_gha_log "${_pg_retry_output}"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${_pg_retry_output}"
      return 0
    fi
  fi

  # No auto-fix attempted (either disabled or no files were modified by hooks).
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="fail"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL="${_pg_output}"
}
# END bundled: lib/precommit-gate.lib.sh

# ============================================================================
# Part 1: Schema validation (inline from validate-output-schema.sh)
# ============================================================================

: "${FULLSEND_OUTPUT_SCHEMA:?FULLSEND_OUTPUT_SCHEMA must be set}"

OUTPUT_DIR="output"
if [[ ! -d "${OUTPUT_DIR}" ]]; then
  echo "FAIL: output directory not found"
  exit 1
fi

_output_file="${FULLSEND_OUTPUT_FILE:-agent-result.json}"
_output_file="$(basename "${_output_file}")"
RESULT_FILE="${OUTPUT_DIR}/${_output_file}"
if [[ ! -f "${RESULT_FILE}" ]]; then
  echo "FAIL: ${RESULT_FILE} not found"
  exit 1
fi
echo "Validating: ${RESULT_FILE} against ${FULLSEND_OUTPUT_SCHEMA}"

if ! python3 -m json.tool "${RESULT_FILE}" > /dev/null 2>&1; then
  echo "FAIL: ${RESULT_FILE} is not valid JSON"
  exit 1
fi

if ! python3 -c "import jsonschema" 2>/dev/null; then
  echo "FAIL: python3 jsonschema package is not installed (required by ADR 0022)"
  exit 1
fi

if ! python3 -c "
import json, sys
from jsonschema import validate, ValidationError

with open(sys.argv[1]) as f:
    instance = json.load(f)
with open(sys.argv[2]) as f:
    schema = json.load(f)
try:
    validate(instance=instance, schema=schema)
    print('PASS: output validated against schema')
except ValidationError as e:
    print(f'FAIL: schema validation error: {e.message}')
    if e.path:
        print(f'  at: {\".\".join(str(p) for p in e.path)}')
    if 'properties' in e.schema:
        allowed = ', '.join(sorted(e.schema['properties'].keys()))
        print(f'  allowed properties: {allowed}')
    sys.exit(1)
" "${RESULT_FILE}" "${FULLSEND_OUTPUT_SCHEMA}"; then
  exit 1
fi

# ============================================================================
# Part 2: Pre-commit gate against TARGET_REPO_DIR
# ============================================================================

# Soft-pass when TARGET_REPO_DIR is empty or absent.  The post-loop sweep
# re-validates earlier iterations with the repo dir unavailable — the
# schema half is still valuable, but the pre-commit half has nothing to
# check.
if [ -z "${TARGET_REPO_DIR:-}" ] || [ ! -d "${TARGET_REPO_DIR}" ]; then
  echo "TARGET_REPO_DIR empty or absent — skipping pre-commit gate (sweep path)"
  exit 0
fi

# Resolve the branch to diff against BEFORE leaving the iteration directory.
# The agent declares its target in the structured output Part 1 just
# validated, and that is the branch post-code.src.sh will gate against; the
# TARGET_BRANCH env var is the workflow's default (hard-coded "main" for the
# code harness) and only a fallback. Diffing against the wrong base here
# would lint a different file set from the authoritative post-script gate,
# and the two must agree. Allowlist policy stays in post-code — this is
# just "which ref do I diff against", and an unknown ref falls through the
# merge-base fallback chain below.
AGENT_TARGET="$(jq -r '.target_branch // empty' "${RESULT_FILE}" 2>/dev/null || true)"
TARGET_BRANCH="${AGENT_TARGET:-${TARGET_BRANCH:-main}}"

# The validation script starts in the iteration directory, not the repo.
cd "${TARGET_REPO_DIR}"

# --- Derive changed files (merge-base fallback chain per post-code.src.sh) ---

MERGE_BASE="$(git merge-base "origin/${TARGET_BRANCH}" HEAD 2>/dev/null)" \
  || MERGE_BASE=""
if [ -n "${MERGE_BASE}" ]; then
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"
  SCAN_RANGE="${MERGE_BASE}..HEAD"
else
  gha_echo warning "Could not determine merge-base — trying origin/${TARGET_BRANCH}..HEAD"
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "origin/${TARGET_BRANCH}..HEAD" 2>/dev/null \
    || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
  SCAN_RANGE="HEAD~1..HEAD"
fi

if [ -z "${CHANGED_FILES}" ]; then
  echo "No changed files — skipping pre-commit gate"
  exit 0
fi

echo "Changed files for pre-commit gate:"
echo "${CHANGED_FILES}" | sed 's/^/  /'

# --- Check for Signed-off-by trailers ---
#
# Soft-pass, same bucket as secret-scan: the post-scripts strip the trailer,
# so failing here would burn an iteration for something already repaired.
# A rewrite here is impossible anyway — TARGET_REPO_DIR is an extracted copy
# and PRECOMMIT_GATE_AUTOFIX="false" forbids git writes.
echo "Checking for Signed-off-by trailers..."
if git log --format='%B' "${SCAN_RANGE}" | grep -q '^Signed-off-by:'; then
  gha_echo warning "Signed-off-by trailer present — deferring to post-script (strips it); not consuming an iteration"
fi

# --- Install pre-commit tool dependencies ---
precommit_install_deps "${TARGET_BRANCH}"
export PATH="${HOME}/.local/bin:${PATH}"

# --- Run pre-commit gate (check-only, no auto-fix) ---
# The validation loop feeds failures back to the agent via feedback_mode:
# append.  Auto-fix + amend is not appropriate here because TARGET_REPO_DIR
# is an extracted copy — changes would be invisible to the sandbox agent.
# shellcheck disable=SC2034
PRECOMMIT_GATE_AUTOFIX="false"

changed_array=()
while IFS= read -r _line; do
  changed_array+=("${_line}")
done <<< "${CHANGED_FILES}"

precommit_run_gate changed_array "${SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}"

# --- Category gating ---
#
# In check-only mode the lib never reaches its auto-fix branch, which is the
# only place it sets a category other than pre-commit-blocked. So the
# classification the header promises (secret-scan and infra soft-pass) has
# to be derived here, from the hook output itself:
#
#   secret-scan — every failed hook is a secret scanner. The agent cannot
#                 usefully act on a gitleaks/detect-secrets verdict inside a
#                 retry, and the post-script owns terminal handling of it.
#   infra       — pre-commit itself failed before running any hook (no
#                 "- hook id:" lines): bad manifest/config, or a hook-repo
#                 fetch failure on the runner. Nothing the agent can fix.
#
# A hook that fails with "Executable ... not found" still carries a hook id
# and is deliberately NOT soft-passed here: it usually sits alongside
# fixable failures, and dropping the whole iteration would lose those.
# That case is #3746's to classify.
classify_checkonly_failure() {
  local detail="$1"
  local hook_ids
  hook_ids="$(printf '%s\n' "${detail}" | sed -n 's/^- hook id: //p')"
  if [ -z "${hook_ids}" ]; then
    if printf '%s' "${detail}" | grep -qE \
         'An unexpected error has occurred|Invalid(Manifest|Config)Error|Could not resolve host|unable to access|Failed to fetch|failed to clone'; then
      echo "infra"; return 0
    fi
    echo "pre-commit-blocked"; return 0
  fi
  if ! printf '%s\n' "${hook_ids}" | grep -qvE 'gitleaks|detect-secrets|detect-private-key|secret'; then
    echo "secret-scan"; return 0
  fi
  echo "pre-commit-blocked"
}

case "${PRECOMMIT_GATE_RESULT}" in
  pass|skip)
    # All good — nothing to gate.
    ;;
  fail)
    CATEGORY="${PRECOMMIT_GATE_CATEGORY}"
    if [ "${CATEGORY}" = "pre-commit-blocked" ]; then
      CATEGORY="$(classify_checkonly_failure "${PRECOMMIT_GATE_DETAIL}")"
    fi
    case "${CATEGORY}" in
      pre-commit-blocked)
        # Agent-fixable: consume a retry iteration with feedback. The lib
        # already printed the sanitised hook output above — do not echo it
        # again: this stream is truncated to 10 KiB before it becomes the
        # next iteration's prompt, and a second copy halves what the agent
        # gets to see of a verbose linter.
        echo "FAIL: ${CATEGORY} — fix the hook failures reported above"
        exit 1
        ;;
      secret-scan)
        gha_echo warning "secret-scan hook failure — deferring to post-script (terminal); not consuming an iteration"
        ;;
      infra)
        gha_echo warning "pre-commit itself failed before running hooks (infra/transient) — soft-pass; not consuming an iteration"
        ;;
    esac
    ;;
esac
