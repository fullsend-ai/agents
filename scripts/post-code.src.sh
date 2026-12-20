#!/usr/bin/env bash
# Post-script: push the agent's commit and create a PR/MR.
#
# Runs on the CI runner AFTER the sandbox is destroyed.
# This script has write access to the target repo — it is the most
# security-sensitive component in the pipeline.
#
# Security layers (defense-in-depth):
#   1. Authoritative secret scan — final gate before any push
#   2. Authoritative pre-commit — run repo hooks on changed files
#   3. Branch validation — refuse to push main/master
#   4. Token isolation — PUSH_TOKEN never enters the sandbox
#
# Pre-commit tool deps are auto-installed from .pre-commit-tools.yaml
# before step 2 to ensure hooks have the binaries they need.
#
# Protected-path enforcement lives in post-review.sh: the review agent
# cannot approve PRs that touch sensitive paths (e.g. .github/, CODEOWNERS,
# agents/). The code agent is free to propose changes to any path.
#
# Required environment variables:
#   PUSH_TOKEN        — token with write scopes on target repo
#                       GitHub: contents:write + issues:write + pull-requests:write
#                       GitLab: api scope (project or personal access token)
#   REPO_FULL_NAME    — owner/repo or group/project path
#   ISSUE_NUMBER      — issue number (GitHub) or IID (GitLab); not required
#                       when the source tracker differs from FULLSEND_FORGE
#   FULLSEND_FORGE    — "github" or "gitlab"
#   REPO_DIR          — path to extracted repo (default: current directory)
#
# Jira-sourced runs (FULLSEND_TRACKER or FULLSEND_WORK_ITEM_SOURCE is "jira")
# also need FULLSEND_WORK_ITEM_URL, JIRA_TOKEN, and FULLSEND_DIR (whose
# config.yaml holds tracker.jira for the fullsend CLI) to write the
# code-stage update and PR/MR URL, or the no-PR or failure outcome, to the
# Jira issue. JIRA_USER_EMAIL is optional: when set, the write uses bot-user
# Basic auth; when unset or empty, service-account Bearer auth.
# FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET can replace
# JIRA_TOKEN (service-account OAuth 2.0 client credentials); setting both
# modes fails the Jira write. JIRA_BASE_URL is optional and
# cross-checked against the work-item URL. GitLab targets take the GitLab
# host from CI_SERVER_HOST.
#
# Optional environment variables:
#   CODE_JIRA_PR_READY_TRANSITION — named Jira transition after an open, non-draft
#                       PR/MR is confirmed; "off" (default) disables it
#   PUSH_TOKEN_SOURCE — "github-app" (for logging; default: unknown)
#   CODE_ALLOWED_TARGET_BRANCHES
#                     — comma-separated list of branches the agent may target,
#                       or "*" for any. When unset, only the repo's default
#                       branch is allowed. (default: auto-detected)
#   POST_FAILURE_DETAIL_MAX_LINES
#                     — max lines of failure detail in issue/PR comments (default: 30)
#   CODE_AUTO_MERGE    — "true" to enable auto-merge on the PR/MR after
#                        creation. (default: "" — disabled)
#   CODE_AUTO_MERGE_METHOD
#                      — merge method for auto-merge: "squash", "rebase", or
#                        "merge". When unset, auto-detected from the repo's
#                        allowed merge methods (prefers squash). Ignored
#                        unless CODE_AUTO_MERGE is "true". Omitted
#                        automatically when target branch uses a merge queue.
#                        (default: auto-detected)
#
# Exit codes:
#   0  — branch pushed and PR/MR created, OR agent determined nothing to do
#   1  — validation failure or error (nothing pushed), including a
#        timeout-killed run that left uncommitted work and no commit;
#        also when a Jira-sourced run cannot write its stage update to Jira
#        (the PR/MR already exists on the code host)
set -euo pipefail

# ---------------------------------------------------------------------------
# Jira credential isolation — must run before any git command.
#
# Repo-controlled code (git hooks, including the reference-transaction hook
# that `git branch -M` triggers, pre-commit tool installs and hooks) runs as
# child processes of this one. Unsetting the credentials part-way through the
# script is not enough: the environment this process started with stays
# readable through /proc/<pid>/environ (for a hook, /proc/$PPID/environ and
# up the parent chain), and an earlier git command would have inherited them.
#
# So on first entry, move the credentials out of the environment: write them
# to an unlinked private file, then re-exec this script with them removed
# from the environment. The re-exec'd process reads them into shell variables
# and closes the file at once, before any repo-controlled code can run. They
# then live only in this process's memory, and reach the trusted CLI for
# Jira comments and optional transitions after all hooks finish. The
# FULLSEND_JIRA_* names are what the harness maps from and what the CLI
# reads, so inherited copies are withheld as well.
#
# This still is not a boundary against a same-user process that can ptrace
# this one; it removes the credentials from every environment and file a
# hook could read without that.
# ---------------------------------------------------------------------------
_jira_token_saved=""
_jira_email_saved=""
_jira_client_id_saved=""
_jira_client_secret_saved=""
# Keep credentials off the trace: xtrace off for the stash, restored after.
_jira_xtrace_was_on=0; [[ $- == *x* ]] && _jira_xtrace_was_on=1; set +x
if [[ -n "${_POST_CODE_JIRA_FD:-}" ]]; then
  _jira_stash_fd="${_POST_CODE_JIRA_FD}"
  unset _POST_CODE_JIRA_FD
  { IFS= read -r -d '' _jira_token_saved || true; IFS= read -r -d '' _jira_email_saved || true
    IFS= read -r -d '' _jira_client_id_saved || true; IFS= read -r -d '' _jira_client_secret_saved || true; } \
    <&"${_jira_stash_fd}"
  exec {_jira_stash_fd}<&-
  unset _jira_stash_fd
elif [[ -n "${JIRA_TOKEN:-}${JIRA_USER_EMAIL:-}${FULLSEND_JIRA_TOKEN:-}${FULLSEND_JIRA_EMAIL:-}${FULLSEND_JIRA_CLIENT_ID:-}${FULLSEND_JIRA_CLIENT_SECRET:-}" ]]; then
  _jira_stash_file="$(mktemp)"
  printf '%s\0%s\0%s\0%s\0' "${JIRA_TOKEN-}" "${JIRA_USER_EMAIL-}" \
    "${FULLSEND_JIRA_CLIENT_ID-}" "${FULLSEND_JIRA_CLIENT_SECRET-}" >"${_jira_stash_file}"
  # Open a fresh reader at offset zero before unlinking. Direct descriptor
  # redirection works on both Linux and macOS without /proc/self/fd.
  exec {_jira_stash_fd}<"${_jira_stash_file}"
  rm -f "${_jira_stash_file}"
  # The child runs traced when the caller is traced: SHELLOPTS is not
  # exported by bash, so -x must be re-applied explicitly across the re-exec.
  # That makes every credential expansion after this point a trace hazard,
  # so each one is guarded — the ::add-mask:: pair below, and
  # the shared Jira writer, which suspends xtrace for every comment call.
  _jira_bash_flags=()
  (( _jira_xtrace_was_on )) && _jira_bash_flags+=(-x)
  exec env -u JIRA_TOKEN -u JIRA_USER_EMAIL -u FULLSEND_JIRA_TOKEN -u FULLSEND_JIRA_EMAIL \
    -u FULLSEND_JIRA_CLIENT_ID -u FULLSEND_JIRA_CLIENT_SECRET \
    _POST_CODE_JIRA_FD="${_jira_stash_fd}" "${BASH}" "${_jira_bash_flags[@]}" "${BASH_SOURCE[0]}" "$@"
fi
(( _jira_xtrace_was_on )) && set -x
unset _jira_xtrace_was_on

# Register the push tokens with the runner's log masker before anything can
# expand them. A traced run echoes expanded arguments, so the mask has to
# exist first, and the echo of the value itself must not be traced either.
# ::add-mask:: is GHA-only; on other runners the echo would print the token.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  _tok_mask_xtrace=0; [[ $- == *x* ]] && _tok_mask_xtrace=1; set +x
  if [ -n "${PUSH_TOKEN:-}" ]; then
    echo "::add-mask::${PUSH_TOKEN}"
  fi
  if [ -n "${GITLAB_TOKEN:-}" ]; then
    echo "::add-mask::${GITLAB_TOKEN}"
  fi
  (( _tok_mask_xtrace )) && set -x
  unset _tok_mask_xtrace
fi

SCRIPT_DIR_POST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/git-graph-policy.lib.sh
source "${SCRIPT_DIR_POST}/lib/git-graph-policy.lib.sh"
# shellcheck source=lib/post-failure-report.lib.sh
source "${SCRIPT_DIR_POST}/lib/post-failure-report.lib.sh"
# shellcheck source=lib/gitleaks-install.lib.sh
source "${SCRIPT_DIR_POST}/lib/gitleaks-install.lib.sh"
# shellcheck source=lib/precommit-gate.lib.sh
source "${SCRIPT_DIR_POST}/lib/precommit-gate.lib.sh"
# shellcheck source=lib/pr-assignee.lib.sh
source "${SCRIPT_DIR_POST}/lib/pr-assignee.lib.sh"
# shellcheck source=lib/branch-guard.lib.sh
source "${SCRIPT_DIR_POST}/lib/branch-guard.lib.sh"
# shellcheck source=lib/jira-auth.lib.sh
source "${SCRIPT_DIR_POST}/lib/jira-auth.lib.sh"
# shellcheck source=lib/trusted-target.lib.sh
source "${SCRIPT_DIR_POST}/lib/trusted-target.lib.sh"

# SCRIPT_DIR is used by code-ops.lib.sh dispatcher to locate forge-specific
# ops libraries. Not directly referenced in this file.
# shellcheck disable=SC2034
SCRIPT_DIR="${SCRIPT_DIR_POST}"
# shellcheck source=lib/code-ops.lib.sh
source "${SCRIPT_DIR_POST}/lib/code-ops.lib.sh"
# shellcheck source=lib/labels.lib.sh
source "${SCRIPT_DIR_POST}/lib/labels.lib.sh"

# The Jira credentials were taken out of the environment at the top of this
# script and are passed only to post_jira_code_comment. Resolve the trusted
# tracker CLI now, before the failure trap or a no-op exit can write to Jira
# and before repo-controlled installs can put a binary of the same name
# earlier on PATH.
_jira_fullsend_bin="$(command -v fullsend 2>/dev/null || true)"
# A relative PATH entry would resolve inside the repo after the cd below.
[[ "${_jira_fullsend_bin}" == /* ]] || _jira_fullsend_bin=""

# ---------------------------------------------------------------------------
# enable_auto_merge — arm auto-merge on a PR/MR (best-effort).
#
# Guards:
#   - GitHub: PR must be in BLOCKED state (requires branch protection)
#   - GitHub: For existing PRs: skips if auto-merge is already enabled
#   - GitLab: Uses merge_when_pipeline_succeeds
#
# Merge method resolution (GitHub-specific):
#   1. If target branch has a merge queue → omit method flag (gh negotiates)
#   2. If CODE_AUTO_MERGE_METHOD is set → use it (warn on unknown values)
#   3. Otherwise → auto-detect from repo's allowed merge methods (prefer squash)
#
# Usage: enable_auto_merge <target_pr> <repo> [existing]
# Note: parameter is target_pr (not pr_number) to avoid SC2153 against PR_NUMBER.
# ---------------------------------------------------------------------------
enable_auto_merge() {
  local target_pr="$1"
  local _repo="$2"  # accepted for interface parity; forge ops use REPO_FULL_NAME
  local is_existing="${3:-}"

  if [ "${CODE_AUTO_MERGE:-}" != "true" ]; then
    return 0
  fi

  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    echo "Auto-merge: enabling merge_when_pipeline_succeeds on MR !${target_pr}..."
    forge_enable_auto_merge "${target_pr}" ""
    return 0
  fi

  # GitHub-specific merge state checks
  local pr_json merge_state
  local _am_attempt
  for _am_attempt in 1 2 3; do
    pr_json="$(forge_get_pr_details "${target_pr}" "mergeStateStatus,autoMergeRequest,baseRefName")" || true
    if [ -z "${pr_json}" ]; then
      gha_echo warning "Auto-merge: could not query PR #${target_pr} — skipping"
      return 0
    fi

    merge_state="$(echo "${pr_json}" | jq -r '.mergeStateStatus // "UNKNOWN"')"
    if [ "${merge_state}" != "UNKNOWN" ]; then
      break
    fi
    if [ "${_am_attempt}" -lt 3 ]; then
      echo "Auto-merge: merge state is UNKNOWN (attempt ${_am_attempt}/3) — retrying in 5s..."
      sleep 5
    fi
  done

  case "${merge_state}" in
    BLOCKED) ;;
    UNKNOWN)
      gha_echo warning "Auto-merge: could not determine PR merge state after 3 attempts — skipping"
      return 0
      ;;
    *)
      gha_echo warning "Auto-merge: PR #${target_pr} is immediately mergeable (state: ${merge_state}) — skipping. Requires branch protection with required reviews or status checks."
      return 0
      ;;
  esac

  # Guard: for existing PRs, don't re-arm if auto-merge is already set.
  if [ "${is_existing}" = "existing" ]; then
    local am_request
    am_request="$(echo "${pr_json}" | jq -r '.autoMergeRequest // empty')"
    if [ -n "${am_request}" ]; then
      echo "Auto-merge already enabled on PR #${target_pr} — skipping"
      return 0
    fi
  fi

  # Resolve merge method flag.
  local method_flag=""
  local base_branch
  base_branch="$(echo "${pr_json}" | jq -r '.baseRefName // "main"')"

  # Check for merge queue on the target branch — omit method flag if present.
  local mq_id
  mq_id="$(forge_check_merge_queue "${base_branch}")"

  if [ -n "${mq_id}" ]; then
    echo "Auto-merge: merge queue detected on ${base_branch} — omitting method flag"
  else
    local method="${CODE_AUTO_MERGE_METHOD:-}"
    if [ -z "${method}" ]; then
      local repo_info
      repo_info="$(forge_get_repo_merge_methods)"
      if [ -n "${repo_info}" ]; then
        if [ "$(echo "${repo_info}" | jq -r '.s')" = "true" ]; then method="squash"
        elif [ "$(echo "${repo_info}" | jq -r '.m')" = "true" ]; then method="merge"
        elif [ "$(echo "${repo_info}" | jq -r '.r')" = "true" ]; then method="rebase"
        else method="merge"
        fi
      else
        method="merge"
      fi
    fi

    case "${method}" in
      squash) method_flag="--squash" ;;
      rebase) method_flag="--rebase" ;;
      merge)  method_flag="--merge"  ;;
      *)
        gha_echo warning "Unknown CODE_AUTO_MERGE_METHOD='${method}' — defaulting to --merge"
        method_flag="--merge"
        ;;
    esac
  fi

  echo "Auto-merge: enabling on PR #${target_pr}${method_flag:+ (${method_flag})}..."
  forge_enable_auto_merge "${target_pr}" "${method_flag}"
}

# ---------------------------------------------------------------------------
# Jira code-agent comment
#
# Writes <body> to the originating Jira issue under <marker>, so a rerun
# edits the comment an earlier run left instead of adding another. The PR/MR
# link uses JIRA_CODE_MARKER; no-op notices use JIRA_OUTCOME_MARKER and
# failures use JIRA_FAILURE_MARKER, so neither replaces an existing link.
# Returns non-zero when the write cannot be made; callers decide whether
# that fails the step.
#
# Usage: post_jira_code_comment <marker> <body>
# ---------------------------------------------------------------------------
JIRA_CODE_MARKER="<!-- fullsend:code-agent -->"
JIRA_OUTCOME_MARKER="<!-- fullsend:code-agent-outcome -->"
JIRA_FAILURE_MARKER="<!-- fullsend:code-agent-failure -->"

post_jira_code_comment() {
  local _comment_xtrace=0 _comment_rc=0
  [[ $- == *x* ]] && _comment_xtrace=1
  set +x
  _post_jira_code_comment_inner "$@" || _comment_rc=$?
  (( _comment_xtrace )) && set -x
  return "${_comment_rc}"
}

# Fails unless the work-item URL is a Jira Cloud issue URL that matches
# WORK_ITEM_KEY and JIRA_BASE_URL. Shared by every Jira write and by the PR/MR
# origin metadata, so an inconsistent identity is never published.
validate_jira_work_item_identity() {
  if [[ ! "${WORK_ITEM_URL}" =~ ^https://([a-zA-Z0-9.-]+\.atlassian\.net)/browse/([A-Z][A-Z0-9_]*)-([0-9]+)$ ]]; then
    gha_echo error "FULLSEND_WORK_ITEM_URL is not a Jira Cloud issue URL"
    return 1
  fi
  local jira_url="https://${BASH_REMATCH[1]}"
  if [ "${BASH_REMATCH[2]}-${BASH_REMATCH[3]}" != "${WORK_ITEM_KEY}" ]; then
    gha_echo error "FULLSEND_WORK_ITEM_KEY does not match the Jira issue in FULLSEND_WORK_ITEM_URL"
    return 1
  fi
  local base_url="${JIRA_BASE_URL:-}"
  while [[ "${base_url}" == */ ]]; do
    base_url="${base_url%/}"
  done
  if [ -n "${base_url}" ] && [ "${base_url}" != "${jira_url}" ]; then
    gha_echo error "JIRA_BASE_URL does not match the Jira host in FULLSEND_WORK_ITEM_URL"
    return 1
  fi
}

_post_jira_code_comment_inner() {
  local marker="$1"
  local body="$2"

  validate_jira_work_item_identity || return 1
  # Validated against WORK_ITEM_URL above.
  local project="${WORK_ITEM_KEY%-*}"
  local number="${WORK_ITEM_KEY##*-}"
  # The credentials were withheld from the environment at the start of the
  # script (see "Jira credential isolation"); they are passed to the trusted
  # CLI below and nowhere else. The email is optional: without it the CLI
  # uses service-account Bearer auth. Client credentials replace the token,
  # and the CLI mints its own access token from them.
  if ! jira_auth_select "${_jira_token_saved:-}" \
    _jira_client_id_saved _jira_client_secret_saved; then
    gha_echo error "Conflicting Jira credentials; cannot write to Jira"
    return 1
  fi
  if [ "${JIRA_AUTH_MODE}" = "none" ]; then
    gha_echo error "JIRA_TOKEN is required to write to Jira (or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET)"
    return 1
  fi
  if [ -z "${FULLSEND_DIR:-}" ]; then
    gha_echo error "FULLSEND_DIR is required to write to Jira (the fullsend CLI reads tracker.jira from its config.yaml)"
    return 1
  fi
  if [ -z "${_jira_fullsend_bin:-}" ]; then
    gha_echo error "fullsend CLI not found; cannot write to Jira"
    return 1
  fi

  # Raw and normalized values the CLI may use; redacted from the body
  # (defense in depth: it may carry agent-written context) and from the
  # CLI output.
  # Whitespace-only values are skipped: they would redact every space.
  local credential credentials=()
  for credential in \
    "${_jira_token_saved}" "${_jira_email_saved:-}" \
    "${_jira_client_id_saved}" "${_JIRA_AUTH_CLIENT_ID:-}" \
    "${_jira_client_secret_saved}" "${_JIRA_AUTH_CLIENT_SECRET:-}"; do
    [ -n "$(_jira_auth_trim "${credential}")" ] || continue
    credentials+=("${credential}" "$(_jira_auth_trim "${credential}")")
  done
  for credential in "${credentials[@]}"; do
    body="$(_redact_literal_token "${body}" "${credential}")"
  done

  # The credentials reach the CLI through FULLSEND_JIRA_TOKEN and, for a
  # bot user only, FULLSEND_JIRA_EMAIL, or through FULLSEND_JIRA_CLIENT_ID
  # and FULLSEND_JIRA_CLIENT_SECRET, never through command-line flags,
  # keeping them out of the process list. The Jira site and API gateway
  # come from tracker.jira in FULLSEND_DIR's config.yaml.
  # One CLI invocation: the Jira client owns HTTP retries, including for
  # no-op and failure comments. A rerun after an ambiguous POST 5xx relies
  # on the CLI's sticky-marker property lookup to find a created comment.
  local output="" write_rc=0
  output="$(printf '%s' "${body}" | jira_auth_fullsend "${_jira_fullsend_bin}" \
    "${_jira_token_saved}" "${_jira_email_saved:-}" \
    issues post-comment --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --project "${project}" --number "${number}" \
    --marker "${marker}" --result - 2>&1)" || write_rc=$?
  # Redact successful output and error diagnostics inside Bash before logging.
  for credential in "${credentials[@]}"; do
    output="$(_redact_literal_token "${output}" "${credential}")"
  done
  if [ -n "${output}" ]; then
    print_sanitized_gha_log "${output}"
  fi
  return "${write_rc}"
}

# Called by the shared failure reporter with a sanitized body. Return failure
# for unsupported trackers or failed writes so it can emit the log fallback.
post_external_failure_comment() {
  local body="$1"

  if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
    return 1
  fi
  post_jira_code_comment "${JIRA_FAILURE_MARKER}" "${body}"
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
REPO_DIR="${REPO_DIR:-repo}"
RUN_DIR="$(pwd)"

: "${PUSH_TOKEN:?PUSH_TOKEN is required}"
: "${REPO_FULL_NAME:?REPO_FULL_NAME is required}"
ISSUE_NUMBER="${ISSUE_NUMBER:-}"
WORK_ITEM_URL="${FULLSEND_WORK_ITEM_URL:-${ISSUE_URL:-}}"
EXTERNAL_WORK_ITEM=false

# `fullsend run` exports FULLSEND_WORK_ITEM_SOURCE for every run; it names the
# source tracker when the harness did not set FULLSEND_TRACKER.
if [ -n "${FULLSEND_TRACKER:-}" ] && [ -n "${FULLSEND_WORK_ITEM_SOURCE:-}" ] \
   && [ "${FULLSEND_TRACKER}" != "${FULLSEND_WORK_ITEM_SOURCE}" ]; then
  gha_echo error "FULLSEND_TRACKER and FULLSEND_WORK_ITEM_SOURCE name different trackers"
  exit 1
fi
WORK_ITEM_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_WORK_ITEM_SOURCE:-}}"

if [ -n "${WORK_ITEM_TRACKER}" ] \
   && [ "${WORK_ITEM_TRACKER}" != "${FULLSEND_FORGE}" ]; then
  EXTERNAL_WORK_ITEM=true
  : "${WORK_ITEM_URL:?FULLSEND_WORK_ITEM_URL is required for external-tracker runs}"
  WORK_ITEM_KEY="${FULLSEND_WORK_ITEM_KEY:-${WORK_ITEM_URL%/}}"
  WORK_ITEM_KEY="${WORK_ITEM_KEY##*/}"
  if [[ ! "${WORK_ITEM_KEY}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    gha_echo error "FULLSEND_WORK_ITEM_URL does not contain a valid work-item key"
    exit 1
  fi
else
  : "${ISSUE_NUMBER:?ISSUE_NUMBER is required}"
  [[ "${ISSUE_NUMBER}" =~ ^[1-9][0-9]*$ ]] || \
    post_fail_to_issue setup-error "ISSUE_NUMBER must be numeric, got '${ISSUE_NUMBER}'"
  WORK_ITEM_KEY="${ISSUE_NUMBER}"
fi
# Read by post_failure_capture_recovery: there is nothing to preserve until
# the extracted repo is in place, and nothing at risk once the branch is
# on the remote.
RECOVERY_REPO_READY=false
BRANCH_PUSHED=false

# Reject inconsistent Jira identity before repository processing or any push.
if [ "${WORK_ITEM_TRACKER}" = "jira" ]; then
  validate_jira_work_item_identity || exit 1
fi

trap 'report_post_failure_to_issue' ERR

if [ "${REPO_DIR}" != "." ]; then
  if [ ! -d "${REPO_DIR}" ]; then
    gha_echo error "Extracted repo not found at ${REPO_DIR}" >&2
    post_fail_to_issue setup-error "Extracted repo not found at ${REPO_DIR}"
  fi
  cd "${REPO_DIR}"
fi

# The checkout came from the agent's sandbox and can rewrite ancestry
# (refs/replace, grafts, commit-graph); pin Git to the stored graph first.
# Separate from trust_cfg in uncommitted_work_status: that one blocks code
# execution through repo-local config (fsmonitor, hooks, filters) for its
# own commands; this one is exported for every Git read. Keep both.
git_graph_policy_init

# GitLab needs REPO_ENCODED and GITLAB_HOST for API calls.
# Always derive GITLAB_HOST from the validated ISSUE_URL (CI_SERVER_HOST for
# external work items). If GITLAB_HOST is pre-set in the environment, verify
# it matches that host to prevent token exfiltration to an unintended host.
if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    # The source issue lives on another tracker, so ISSUE_URL is not a GitLab
    # URL. The MR goes to the GitLab instance running this job.
    if ! _validate_gitlab_host "${CI_SERVER_HOST:-}"; then
      gha_echo error "Cannot determine the GitLab host for an external work item"
      exit 1
    fi
    _url_host="${CI_SERVER_HOST}"
  else
    if ! forge_validate_issue_url "${ISSUE_URL:-}"; then
      gha_echo error "ISSUE_URL format invalid for GitLab: '${ISSUE_URL:-}'"
      exit 1
    fi
    # Derive GITLAB_HOST from ISSUE_URL first, then compare against any pre-set
    # value. Using exit 1 (not post_fail_to_issue) avoids sending PRIVATE-TOKEN
    # to the mismatched host.
    _url_host="$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')"
  fi
  # shellcheck disable=SC2034
  REPO_ENCODED="$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)"
  if [[ -n "${GITLAB_HOST:-}" && "${GITLAB_HOST}" != "${_url_host}" ]]; then
    gha_echo error "GITLAB_HOST '${GITLAB_HOST}' does not match issue URL host '${_url_host}'"
    exit 1
  fi
  GITLAB_HOST="${_url_host}"
fi

# A partial clone fetches missing objects on demand through the transport
# its config names. Refuse one before the first repository Git read, on
# every path, and turn lazy fetch off for the rest of the run. Placed after
# the GitLab block so the failure comment has its API host.
trusted_target_require_full_object_store post_fail_to_issue
RECOVERY_REPO_READY=true
MERGE_BASE=""
TARGET_BRANCH=""
DEFAULT_BRANCH=""

# ---------------------------------------------------------------------------
# Scan optional public text with built-in rules, not repository policy.
# A file source skips .gitleaks.toml discovery; the private working directory
# and explicit ignore path prevent .gitleaksignore discovery. The subshell
# keeps these overrides local to public text, leaving commit scans unchanged.
# Return 0 for clean text, 2 for findings, other nonzero for scan/setup errors.
scan_public_text() (
  local scan_dir rc=0
  scan_dir="$(mktemp -d)" || return 1
  trap 'rm -f "${scan_dir}/text"; rmdir "${scan_dir}"' EXIT
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  printf '%s\n' "$1" > "${scan_dir}/text" || return 1
  cd "${scan_dir}" || return 1
  # Suppress both streams: even scanner failures may echo sensitive input.
  "${GITLEAKS_BIN}" detect --source "${scan_dir}/text" --no-git --redact --exit-code 2 \
    --ignore-gitleaks-allow --gitleaks-ignore-path "${scan_dir}" \
    >/dev/null 2>&1 || rc=$?
  return "${rc}"
)

# ---------------------------------------------------------------------------
# No-op comment helper
#
# Posts an informational comment on the source issue when the agent
# determines no changes are needed (no-op exit path). For a Jira work item
# the comment goes to the Jira issue; other external trackers get a log
# notice only. Best-effort — a failure to post does not change the exit code.
# ---------------------------------------------------------------------------
post_noop_comment() {
  local reason="$1"
  local issue_ref
  local retry_hint="Retry with \`/fs-code\` if appropriate."

  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    gha_echo notice "No PR created for ${WORK_ITEM_KEY}: ${reason}"
    if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
      return 0
    fi
    issue_ref="${WORK_ITEM_KEY}"
    # On Jira a label is how to ask for the code agent (fullsend ADR 0096).
    retry_hint="If appropriate, retry by adding the \`fs:code:ready\` label again, removing it first if it is still on the issue."
  else
    issue_ref="issue #$(_sanitize_workflow_value "${ISSUE_NUMBER}")"
    _post_failure_ensure_token
  fi

  local run_url
  run_url="$(forge_get_workflow_run_url)"

  # Prefer the explicit no-PR reason; retain pr_body for older agent outputs.
  # Note: RESULT_FILE is set at the top of the script and may point to a
  # prior iteration's output when the current run exits before producing one.
  # This is acceptable — context is sanitized and the comment is best-effort.
  local agent_context=""
  if [ -n "${RESULT_FILE:-}" ] && [ -f "${RESULT_FILE}" ]; then
    agent_context="$(jq -r '.no_pr_reason // .pr_body // empty' "${RESULT_FILE}" 2>/dev/null || true)"
  fi

  local detail_block=""
  if [ -n "${agent_context}" ]; then
    local sanitized_context
    # Agent explanations put the reason first, unlike command diagnostics.
    # Sanitize and scan the whole explanation before retaining its first lines.
    sanitized_context="$(sanitize_failure_detail "${agent_context}" 0)"
    if ! install_gitleaks || ! scan_public_text "${sanitized_context}"; then
      gha_echo warning "Agent context omitted because its secret scan did not pass"
    else
      sanitized_context="$(printf '%s\n' "${sanitized_context}" | "${_POST_FAILURE_AWK}" '
        NR <= 30 { print }
        END { if (NR > 30) print "... truncated" }
      ')"
      detail_block="

**Agent context:**
${sanitized_context}"
    fi
  fi

  local body
  body="ℹ️ **No PR created** — agent determined no changes needed

The code agent ran and evaluated ${issue_ref}, but did not produce changes to submit as a pull request.

**Reason:** ${reason}
${detail_block}

**Workflow run:** ${run_url}

${retry_hint}"

  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    if ! post_jira_code_comment "${JIRA_OUTCOME_MARKER}" "${body}"; then
      gha_echo warning "Failed to post no-op comment to Jira issue ${WORK_ITEM_KEY}"
    fi
  elif ! forge_retry_transient forge_post_issue_comment "${body}"; then
    gha_echo warning "Failed to post no-op comment to ${issue_ref}"
  fi
}

# ---------------------------------------------------------------------------
# Jira stage update
#
# For Jira-sourced runs, writes a concise code-stage update with the PR/MR
# URL to the originating Jira issue through the runner-side tracker CLI.
# Branch, PR/MR, review, and merge stay on the code host. The fixed marker
# makes a retried run edit its earlier comment instead of adding another.
# Returns non-zero when the write fails so the caller can fail the step.
#
# Usage: post_jira_stage_update <verb phrase> <pr_url>
# ---------------------------------------------------------------------------
# The saved Jira token and email are expanded into arguments inside the inner
# function, to build the trusted CLI's list. A traced run would echo them, and
# tracing reaches here two ways: an explicit `bash -x`, and the -x this script
# re-applies to its own child after the credential re-exec. Suspend xtrace for
# the whole call — the arguments are a verb phrase and a URL, never a secret —
# and restore it on every exit path, including failures, so the caller's
# tracing state is unchanged.
post_jira_stage_update() {
  local _stage_xtrace=0
  [[ $- == *x* ]] && _stage_xtrace=1
  set +x
  local _stage_rc=0
  _post_jira_stage_update_inner "$@" || _stage_rc=$?
  (( _stage_xtrace )) && set -x
  return "${_stage_rc}"
}

_post_jira_stage_update_inner() {
  local verb="$1"
  local pr_url="$2"

  if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
    return 0
  fi

  if [ -z "${pr_url}" ]; then
    gha_echo error "No PR/MR URL to report to the Jira issue"
    return 1
  fi

  local noun="pull request"
  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    noun="merge request"
  fi

  post_jira_code_comment "${JIRA_CODE_MARKER}" "**Code stage:** ${verb} ${noun} ${pr_url} for ${WORK_ITEM_KEY}.

Review and merge happen on the ${noun}." || return $?

  # The shared writer validated WORK_ITEM_KEY against the Jira URL above.
  maybe_transition_jira_pr_ready "${WORK_ITEM_KEY%-*}" "${WORK_ITEM_KEY##*-}" "${pr_url##*/}"
}

# Called only after post_jira_stage_update validates the Jira identity and
# successfully writes its comment. This optional update must not fail an
# otherwise successful code run. Jira owns the allowed source states.
maybe_transition_jira_pr_ready() {
  local project="$1" number="$2" pr_number="$3"
  local transition="${CODE_JIRA_PR_READY_TRANSITION:-off}"
  if [ "${transition}" = "off" ]; then
    return 0
  fi

  local pr_json ready_filter
  if ! pr_json="$(forge_get_pr_details "${pr_number}" "state,isDraft")"; then
    gha_echo warning "Could not verify PR/MR readiness; skipping the optional Jira transition"
    return 0
  fi
  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    ready_filter='.state == "opened" and .draft == false'
  else
    ready_filter='.state == "OPEN" and .isDraft == false'
  fi
  # Require explicit false, not a missing/null draft flag. Closed, merged,
  # draft and malformed responses never cause a transition.
  if ! jq -e "${ready_filter}" <<< "${pr_json}" >/dev/null 2>&1; then
    echo "PR/MR is not confirmed open and non-draft; skipping the optional Jira PR-ready transition"
    return 0
  fi

  local output email transition_xtrace=0
  [[ $- == *x* ]] && transition_xtrace=1
  set +x
  # Do not retry: a Jira transition can have side effects even if it leaves
  # the issue in the same status. Credentials reach only the trusted CLI.
  if ! output="$(jira_auth_fullsend "${_jira_fullsend_bin}" \
    "${_jira_token_saved}" "${_jira_email_saved:-}" \
    issues transition --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --project "${project}" --number "${number}" \
    --transition "${transition}" 2>&1)"; then
    # Repository hooks can shadow PATH utilities. Redact in-process before
    # passing diagnostics to any external sanitizer; never export the token.
    output="${output//"${_jira_token_saved}"/[REDACTED]}"
    email="$(jira_auth_email "${_jira_email_saved:-}")"
    if [ -n "${email}" ]; then
      output="${output//"${email}"/[REDACTED]}"
    fi
    if [ -n "${_JIRA_AUTH_CLIENT_SECRET:-}" ]; then
      output="${output//"${_JIRA_AUTH_CLIENT_SECRET}"/[REDACTED]}"
    fi
    print_sanitized_gha_log "${output}"
    gha_echo warning "Optional Jira PR-ready transition failed; inspect the issue before retrying"
  fi
  (( transition_xtrace )) && set -x
  return 0
}

# ---------------------------------------------------------------------------
# Uncommitted-work detection (timeout-kill / incomplete commit)
#
# A timeout-killed sandbox can leave staged or untracked files in the
# extracted repo with no commit. The no-op paths below would otherwise
# treat that as "agent determined no changes needed" and exit 0, which
# makes the CLI status badge report Success. Fail closed instead so the
# badge is Failure and the issue comment lists the discarded files.
#
# .fullsend-cache/ is fullsend's own fetch cache (e.g.
# .fullsend/.fullsend-cache/), written by `fullsend run`, not agent work.
# ---------------------------------------------------------------------------
AGENT_ARTIFACT_PATTERNS=".agentready/ .fullsend-workspace/ .fullsend-cache/"

is_agent_artifact_path() {
  local file="$1"
  local pattern dir
  for pattern in ${AGENT_ARTIFACT_PATTERNS}; do
    dir="${pattern%/}"
    case "${file}" in
      "${dir}"/*|"${dir}") return 0 ;;
      */"${dir}"/*|*/"${dir}") return 0 ;;
    esac
  done
  return 1
}

# Run git in the extracted repo with trusted config pinned: the extracted
# tree is untrusted, and index/status/add commands would otherwise honor
# repo-local config from that tree (fsmonitor hooks, hidden untracked
# files) while PUSH_TOKEN is present in the environment. Ancestry rewrites
# (replace refs, grafts, commit-graph) are handled separately and globally
# by git_graph_policy_init; do not fold one into the other.
trusted_git() {
  local trust_cfg=(-c core.fsmonitor=false -c core.useBuiltinFSMonitor=false -c core.hooksPath=/dev/null -c status.showUntrackedFiles=all)
  # filter.<name>.clean/smudge/process drivers are a separate config
  # namespace from hooks — core.hooksPath does not neutralize them. If
  # .gitattributes in the untrusted tree maps a tracked file to a filter
  # defined in the tree's own .git/config, update-index/status/add can invoke
  # that filter's arbitrary command when the file's cached stat looks stale
  # (routine after extraction, and certain for dirty files on the
  # timeout-kill path). Discover any repo-local filter drivers, from both
  # the local config and the per-worktree config (config.worktree, read when
  # extensions.worktreeConfig is enabled; --local does not cover it),
  # including ones pulled in through include.path / includeIf in either file
  # (--includes), and neutralize each one; reading config values doesn't
  # execute them, only invoking the filter does. Without
  # extensions.worktreeConfig, --worktree behaves like --local. Overrides go
  # through GIT_CONFIG_KEY_n/VALUE_n rather than -c so a driver name
  # containing "=" cannot split the key. Emptying clean/smudge/process is
  # not enough: filter.<name>.required=true (git lfs install --local sets
  # this) then makes Git treat the empty command as a hard failure, so
  # `git add -A` on the recovery path would abort and drop the patch.
  # Set required=false for each neutralized driver. Fail closed when
  # discovery itself fails in either scope (exit 1 only means no filter
  # is configured).
  local filter_names="" scope_names scope scope_rc filter_key
  for scope in --local --worktree; do
    scope_rc=0
    scope_names="$(git config "${scope}" --includes --name-only \
      --get-regexp '^filter\..*\.(clean|smudge|process)$' 2>/dev/null)" || scope_rc=$?
    if [ "${scope_rc}" -gt 1 ]; then
      echo "trusted_git: could not enumerate filter drivers in the repo config" >&2
      return 1
    fi
    filter_names="${filter_names}${filter_names:+$'\n'}${scope_names}"
  done
  local cfg_count="${GIT_CONFIG_COUNT:-0}"
  [[ "${cfg_count}" =~ ^[0-9]+$ ]] || cfg_count=0
  local cfg_env=() required_seen="" req_key
  while IFS= read -r filter_key; do
    [ -z "${filter_key}" ] && continue
    cfg_env+=("GIT_CONFIG_KEY_${cfg_count}=${filter_key}" "GIT_CONFIG_VALUE_${cfg_count}=")
    cfg_count=$((cfg_count + 1))
    if [[ "${filter_key}" =~ ^filter\.(.+)\.(clean|smudge|process)$ ]]; then
      req_key="filter.${BASH_REMATCH[1]}.required"
      case $'\n'"${required_seen}"$'\n' in
        *$'\n'"${req_key}"$'\n'*) ;;
        *)
          required_seen="${required_seen}${required_seen:+$'\n'}${req_key}"
          cfg_env+=("GIT_CONFIG_KEY_${cfg_count}=${req_key}" "GIT_CONFIG_VALUE_${cfg_count}=false")
          cfg_count=$((cfg_count + 1))
          ;;
      esac
    fi
  done <<< "${filter_names}"
  env "GIT_CONFIG_COUNT=${cfg_count}" ${cfg_env[@]+"${cfg_env[@]}"} git "${trust_cfg[@]}" "$@"
}

# git status --porcelain for the extracted repo, excluding agent working
# directory artifacts. Empty stdout means a clean tree (or only artifacts).
#
# This runs inside a caller-side command substitution ($(...)), which is a
# subshell — variables set here can't reach the caller. If `git status`
# itself fails (e.g. a leftover .git/index.lock, or a corrupted extracted
# repo), its exit code and stderr are written to $1/$2 instead, so the
# caller can fail closed rather than silently treating a swallowed error as
# an empty (clean) porcelain string.
uncommitted_work_status() {
  local rc_file="$1" err_file="$2"
  trusted_git update-index -q --refresh >/dev/null 2>&1 || true
  local porcelain rc=0
  porcelain="$(trusted_git status --porcelain --untracked-files=all 2>"${err_file}")" || rc=$?
  printf '%s' "${rc}" > "${rc_file}"
  if [ "${rc}" -ne 0 ]; then
    printf ''
    return 0
  fi
  if [ -z "${porcelain}" ]; then
    printf ''
    return 0
  fi

  local filtered="" line path
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -z "${line}" ] && continue
    path="${line#???}"
    case "${path}" in
      *" -> "*) path="${path##* -> }" ;;
    esac
    path="${path#\"}"
    path="${path%\"}"
    if is_agent_artifact_path "${path}"; then
      continue
    fi
    if [ -n "${filtered}" ]; then
      filtered="${filtered}"$'\n'"${line}"
    else
      filtered="${line}"
    fi
  done <<< "${porcelain}"
  printf '%s' "${filtered}"
}

fail_if_uncommitted_work() {
  local context="$1"
  local dirty rc err rc_file err_file
  rc_file="$(mktemp)"
  err_file="$(mktemp)"
  dirty="$(uncommitted_work_status "${rc_file}" "${err_file}")"
  rc="$(cat "${rc_file}")"
  err="$(cat "${err_file}")"
  rm -f "${rc_file}" "${err_file}"
  if [ "${rc}" -ne 0 ]; then
    gha_echo error "git status failed while checking for uncommitted work (${context}, exit ${rc})"
    echo "${err}" | sed 's/^/  /'
    post_fail_to_issue uncommitted-work-status-error \
      "git status failed while checking for uncommitted work (${context}, exit ${rc}):
${err}"
  fi
  if [ -z "${dirty}" ]; then
    return 0
  fi
  gha_echo error "Agent left uncommitted changes — not a no-op (${context})"
  echo "${dirty}" | sed 's/^/  /'
  post_fail_to_issue uncommitted-work \
    "Uncommitted files:
${dirty}"
}

# ---------------------------------------------------------------------------
# Recovery patch (failure path)
#
# Until the branch reaches the remote, the agent's work exists only in the
# extracted repo, which is discarded with the runner. On failure, snapshot
# it (commits, staged, modified and untracked files, minus agent working
# directories) as a binary-safe patch against the starting commit, written
# to ${RUN_DIR}/recovery/. RUN_DIR is inside the run output directory, which
# the workflow uploads as an artifact only when artifacts.content is all
# (metadata and none exclude it). The patch is secret-scanned first;
# when the scan does not pass, or the failure itself was a secret-scan
# block, the patch is withheld and only the changed paths are reported.
#
# post_failure_capture_recovery is the hook report_post_failure_to_issue
# calls under `|| true`, so set -e is not in effect here and every step
# checks its own status. It sets POST_FAILURE_RECOVERY_NOTE and, when the
# patch was written, POST_FAILURE_RECOVERY_PATCH.
# ---------------------------------------------------------------------------
recovery_unavailable() {
  gha_echo warning "Recovery patch not saved: $1"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** not saved — $1. The extracted repo is discarded with the runner."
}

# Indent a path list as a Markdown code block, capped at
# POST_FAILURE_DETAIL_MAX_LINES entries.
recovery_path_block() {
  local paths max total
  paths="$(sanitize_failure_detail "$1" 0)"
  total="$(printf '%s\n' "${paths}" | wc -l | tr -d ' ')"
  max="${POST_FAILURE_DETAIL_MAX_LINES}"
  if [ "${max}" -le 0 ]; then
    max="${total}"
  fi
  printf '%s\n' "${paths}" | head -n "${max}" | sed 's/^/    /'
  if [ "${total}" -gt "${max}" ]; then
    printf '    ... %s more not shown\n' "$((total - max))"
  fi
}

# Copy the patch and README into <out_dir> (${RUN_DIR}/recovery) without
# following repository-controlled symlinks. RUN_DIR can sit inside the
# extracted repo (REPO_DIR=. or ..), so the agent's tree may carry a
# `recovery` symlink, or symlinked agent-work.patch / README.md entries
# inside a real recovery directory, that would redirect these writes outside
# the run output. Refuse a symlinked or escaping directory, and unlink any
# existing destination (rm removes a symlink itself, never its target)
# before copying to a path that is confirmed to be free.
recovery_install_files() {
  local out_dir="$1" patch="$2" readme="$3"
  local real_run real_out name
  real_run="$(cd -P -- "${RUN_DIR}" 2>/dev/null && pwd -P)" || return 1
  [ ! -L "${out_dir}" ] || return 1
  mkdir -p -- "${out_dir}" || return 1
  [ ! -L "${out_dir}" ] || return 1
  real_out="$(cd -P -- "${out_dir}" 2>/dev/null && pwd -P)" || return 1
  [ "${real_out}" = "${real_run%/}/recovery" ] || return 1
  for name in agent-work.patch README.md; do
    rm -f -- "${out_dir}/${name}" 2>/dev/null || true
    if [ -e "${out_dir}/${name}" ] || [ -L "${out_dir}/${name}" ]; then
      return 1
    fi
  done
  cp -- "${patch}" "${out_dir}/agent-work.patch" || return 1
  cp -- "${readme}" "${out_dir}/README.md" || return 1
}

recovery_snapshot() {
  local category="$1" base="$2" work_dir="$3"
  local index="${work_dir}/index" patch="${work_dir}/agent-work.patch"
  local path tree rc artifacts=()

  # Seed the temporary index from the repo's real index, not HEAD, so a
  # force-added ignored file (git add -f) stays tracked and `add -A` keeps
  # it. Fall back to HEAD when there is no usable index to copy.
  local real_index
  real_index="$(trusted_git rev-parse --git-path index 2>/dev/null)" || real_index=""
  if [ -z "${real_index}" ] || [ ! -f "${real_index}" ] || ! cp "${real_index}" "${index}" 2>/dev/null; then
    rm -f "${index}"
    if ! GIT_INDEX_FILE="${index}" trusted_git read-tree HEAD >/dev/null 2>&1; then
      recovery_unavailable "git could not snapshot the working tree"
      return 0
    fi
  fi
  if ! GIT_INDEX_FILE="${index}" trusted_git add -A -- . >/dev/null 2>&1; then
    recovery_unavailable "git could not snapshot the working tree"
    return 0
  fi
  while IFS= read -r -d '' path; do
    if is_agent_artifact_path "${path}"; then
      artifacts+=("${path}")
    fi
  done < <(GIT_INDEX_FILE="${index}" trusted_git diff-index --cached --name-only -z "${base}" 2>/dev/null)
  if [ "${#artifacts[@]}" -gt 0 ] \
     && ! GIT_INDEX_FILE="${index}" GIT_LITERAL_PATHSPECS=1 trusted_git rm --cached -r -q \
       --ignore-unmatch -- "${artifacts[@]}" >/dev/null 2>&1; then
    recovery_unavailable "git could not exclude agent working directories"
    return 0
  fi
  if ! tree="$(GIT_INDEX_FILE="${index}" trusted_git write-tree 2>/dev/null)"; then
    recovery_unavailable "git could not snapshot the working tree"
    return 0
  fi

  rc=0
  git diff-tree --quiet "${base}" "${tree}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    echo "No agent changes relative to ${base} — no recovery patch needed"
    return 0
  fi
  if [ "${rc}" -ne 1 ] \
     || ! git diff-tree -r -p --binary --full-index --src-prefix=a/ --dst-prefix=b/ \
       "${base}" "${tree}" > "${patch}" 2>/dev/null; then
    recovery_unavailable "git could not write the patch"
    return 0
  fi

  local changed untracked="" line
  changed="$(git diff-tree -r --name-status "${base}" "${tree}")"
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    path="${line#\"}"
    path="${path%\"}"
    is_agent_artifact_path "${path}" && continue
    untracked="${untracked}${untracked:+$'\n'}${line}"
  done < <(trusted_git ls-files --others --exclude-standard 2>/dev/null)

  # Paths reach the public comment, log and README even when the patch is
  # withheld, and sanitize_failure_detail only redacts forge tokens. Scan the
  # joined path text with the same built-in rules and fall back to counts
  # only when it has a finding or the scan cannot run.
  local paths_listed=true paths_scan_rc=0
  if ! install_gitleaks; then
    paths_listed=false
  else
    scan_public_text "${changed}${untracked:+$'\n'}${untracked}" || paths_scan_rc=$?
    [ "${paths_scan_rc}" -eq 0 ] || paths_listed=false
  fi

  local paths_block untracked_block="" changed_list untracked_list=""
  if [ "${paths_listed}" = "true" ]; then
    changed_list="$(recovery_path_block "${changed}")"
    [ -z "${untracked}" ] || untracked_list="$(recovery_path_block "${untracked}")"
  else
    changed_list="    (path list omitted: it could not be confirmed free of secrets)"
    untracked_list="${changed_list}"
  fi
  paths_block="**Starting commit:** \`${base}\`

**Changed paths ($(printf '%s\n' "${changed}" | wc -l | tr -d ' ')):**

${changed_list}"
  if [ -n "${untracked}" ]; then
    untracked_block="

**Untracked files included ($(printf '%s\n' "${untracked}" | wc -l | tr -d ' ')):**

${untracked_list}"
  fi

  # The patch encodes binary payloads (NUL-containing files, or files the
  # tree's attributes mark -diff) as compressed base85, which the text scan
  # cannot see through. Withhold the patch rather than risk shipping an
  # unscanned credential in the uploaded artifact. numstat reports "-" for
  # both counts on binary files. A binary deletion also encodes the old blob.
  local withheld="" scan_rc=0 patch_text="" numstat_out numstat_added numstat_deleted has_binary=false
  if ! numstat_out="$(git diff-tree -r --numstat "${base}" "${tree}" 2>/dev/null)"; then
    withheld="the patch could not be checked for binary content"
  else
    while IFS=$'\t' read -r numstat_added numstat_deleted _; do
      if [ "${numstat_added}" = "-" ] && [ "${numstat_deleted}" = "-" ]; then
        has_binary=true
      fi
    done <<< "${numstat_out}"
  fi
  if [ -n "${withheld}" ]; then
    :
  elif [ "${category}" = "secret-scan" ]; then
    withheld="the secret scan blocked the push"
  elif [ "${has_binary}" = "true" ]; then
    withheld="they include binary files that the secret scan cannot inspect"
  elif ! install_gitleaks; then
    withheld="the secret scan could not run"
  else
    # Read the patch explicitly: a failed read must not hand the scanner
    # empty or partial text while the original patch is still saved.
    if ! patch_text="$(cat -- "${patch}")"; then
      withheld="the patch could not be read for the secret scan"
    else
      scan_public_text "${patch_text}" || scan_rc=$?
      if [ "${scan_rc}" -eq 2 ]; then
        withheld="the secret scan found a possible secret in them"
      elif [ "${scan_rc}" -ne 0 ]; then
        withheld="the secret scan could not complete"
      fi
    fi
    patch_text=""
  fi
  if [ -n "${withheld}" ]; then
    gha_echo warning "Recovery patch withheld: ${withheld}"
    POST_FAILURE_RECOVERY_NOTE="**Recovered work withheld:** the branch was not pushed, and the agent's changes were not saved as a patch because ${withheld}.

${paths_block}${untracked_block}"
    return 0
  fi

  local out_dir="${RUN_DIR}/recovery"
  local recover_branch="recover-${WORK_ITEM_KEY}"
  local apply_steps="    git checkout -b ${recover_branch} ${base}
    git apply --index agent-work.patch
    git commit"
  if ! cat > "${work_dir}/README.md" <<EOF
# Recovered agent work

The post-code step failed before the branch was pushed
($(post_failure_category_label "${category}"), category \`${category}\`).
This patch holds the agent's changes for work item ${WORK_ITEM_KEY}.

${paths_block}${untracked_block}

To apply the patch from a clone of the repository:

${apply_steps}

Then push the branch and open a pull request.
EOF
  then
    recovery_unavailable "the recovery files could not be written"
    return 0
  fi
  if ! recovery_install_files "${out_dir}" "${patch}" "${work_dir}/README.md"; then
    recovery_unavailable "the recovery files could not be written safely"
    return 0
  fi

  local workflow_note=""
  if [ "${category}" = "push-workflow-permission" ]; then
    workflow_note="

**Workflow files:** the agent's app cannot push changes to \`.github/workflows/\`. Apply the patch and open the pull request manually, or remove the workflow changes before retrying."
  fi

  POST_FAILURE_RECOVERY_PATCH="${out_dir}/agent-work.patch"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** the branch was not pushed, so the agent's changes were saved as \`${RUN_DIR##*/}/recovery/agent-work.patch\` in the run output directory.

**Availability:** the patch can be downloaded from the workflow run's artifacts only when the artifact policy uploads the full run output (\`artifacts.content: all\`). With \`artifacts.content: metadata\` or \`none\` the patch is saved on the runner but not uploaded, and it is discarded with the runner.

${paths_block}${untracked_block}

To apply the patch from a clone of this repository:

${apply_steps}

Then push the branch and open a pull request.${workflow_note}"
  gha_echo notice "Recovery patch saved to ${POST_FAILURE_RECOVERY_PATCH}"
}

# Never take a recovery baseline from the sandbox's origin refs or HEAD.
# The pin helper requires a failure handler that exits.
recovery_target_pin() (
  TARGET_BRANCH="${TARGET_BRANCH:-${DEFAULT_BRANCH:-}}"
  [ -n "${TARGET_BRANCH}" ] || exit 1
  # shellcheck disable=SC2317  # Called by name inside trusted_target_fetch_pin.
  recovery_pin_failed() { exit 1; }
  trusted_target_fetch_pin recovery_pin_failed >/dev/null || exit 1
  printf '%s' "${TRUSTED_TARGET_SHA}"
)

post_failure_capture_recovery() {
  local category="$1" base="${MERGE_BASE:-}" work_dir
  POST_FAILURE_RECOVERY_NOTE=""
  POST_FAILURE_RECOVERY_PATCH=""
  if [ "${RECOVERY_REPO_READY}" != "true" ] || [ "${BRANCH_PUSHED}" = "true" ]; then
    return 0
  fi

  # Early validation or a timeout can leave work before the normal pin.
  # Use the same trusted lookup in a subshell. Its failure must neither
  # recurse into reporting nor replace the original failure.
  if [ -z "${base}" ]; then
    local pin="${TRUSTED_TARGET_SHA:-}"
    if [ -z "${pin}" ] && [[ "${category}" == uncommitted-work || "${category}" == branch-validation ]]; then
      pin="$(recovery_target_pin)" || pin=""
    fi
    if [ -n "${pin}" ]; then
      base="$(trusted_git merge-base "${pin}" HEAD 2>/dev/null)" || base="${pin}"
    fi
  fi
  if [ -z "${base}" ]; then
    recovery_unavailable "the starting commit could not be determined, so committed work cannot be captured as a patch"
    return 0
  fi

  if ! work_dir="$(mktemp -d)"; then
    recovery_unavailable "a temporary directory could not be created"
    return 0
  fi
  # The snapshot handles unscanned patch contents and paths. Keep
  # them out of the shell trace even when the scanner rejects the patch.
  local restore_trace=false
  [[ $- == *x* ]] && restore_trace=true
  set +x
  recovery_snapshot "${category}" "${base}" "${work_dir}"
  if [ "${restore_trace}" = true ]; then set -x; fi
  rm -rf "${work_dir}"
  if [ -n "${POST_FAILURE_RECOVERY_NOTE}" ]; then
    print_sanitized_gha_log "${POST_FAILURE_RECOVERY_NOTE}"
  fi
}

# ---------------------------------------------------------------------------
# Resolve target branch (ADR 0053)
#
# Priority: agent output > allowed-list validation > auto-detect default
# The agent writes its chosen branch to agent-result.json. The post-script
# validates it against CODE_ALLOWED_TARGET_BRANCHES (comma-separated list
# or "*" for any). When unset, only the auto-detected default branch is
# allowed. Falls back to "main" if the API call fails.
# ---------------------------------------------------------------------------
AGENT_TARGET=""
# Prefer the validated iteration when set. Trust boundary:
# FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI on the runner —
# not by the sandbox or the agent. No containment check (realpath / prefix
# guard) is applied here; the value is trusted from the external harness.
# If the trust model changes, add a realpath prefix check.
if [ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]; then
  if [ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  else
    # No silent rescan: an env var pointing at a dir without the expected
    # filename must not fall back to scanning other iterations, which could
    # pick up a different (possibly invalid) iteration's output. Degrade to
    # no result the same as the "nothing found" case below — this script
    # already falls back to the auto-detected default branch when
    # RESULT_FILE is empty, so this isn't a hard failure.
    RESULT_FILE=""
  fi
else
  # Backward compatibility: scan iteration-N/ subdirectories for the last
  # iteration's output (glob order = naturally ascending iteration numbers).
  RESULT_FILE=""
  for dir in "${RUN_DIR}"/iteration-*/output; do
    if [ -f "${dir}/agent-result.json" ]; then
      RESULT_FILE="${dir}/agent-result.json"
    fi
  done
fi
CLOSES_ISSUE="true"
INJECT_ISSUE_SCOPE="true"
if [ -n "${RESULT_FILE}" ]; then
  AGENT_TARGET="$(jq -r '.target_branch // empty' "${RESULT_FILE}" 2>/dev/null || true)"
  # Do not use jq `//` for the boolean opt-outs: it treats JSON false as
  # missing, so `closes_issue: false` / `inject_issue_scope: false` would
  # silently read as the default. Only the literal string "false" opts out.
  AGENT_CLOSES="$(jq -r '.closes_issue' "${RESULT_FILE}" 2>/dev/null || true)"
  AGENT_INJECT="$(jq -r '.inject_issue_scope' "${RESULT_FILE}" 2>/dev/null || true)"
  if [ "${AGENT_CLOSES}" = "false" ]; then
    CLOSES_ISSUE="false"
  fi
  if [ "${AGENT_INJECT}" = "false" ]; then
    INJECT_ISSUE_SCOPE="false"
  fi
fi
if [[ -n "${AGENT_TARGET}" && ! "${AGENT_TARGET}" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
  post_fail_to_issue branch-validation \
    "Invalid branch name from agent output: '${AGENT_TARGET}'"
fi

DEFAULT_BRANCH="$(forge_get_default_branch "${PUSH_TOKEN}")"

if [ -n "${AGENT_TARGET}" ]; then
  if [ -n "${CODE_ALLOWED_TARGET_BRANCHES:-}" ]; then
    # Explicit allowed list — hard-fail if agent's choice is not in it.
    if [ "${CODE_ALLOWED_TARGET_BRANCHES}" = "*" ] \
       || echo ",${CODE_ALLOWED_TARGET_BRANCHES}," | grep -qF ",${AGENT_TARGET},"; then
      TARGET_BRANCH="${AGENT_TARGET}"
      echo "Agent requested branch '${TARGET_BRANCH}' — allowed"
    else
      post_fail_to_issue branch-validation \
        "Agent requested branch '${AGENT_TARGET}' but allowed branches are: ${CODE_ALLOWED_TARGET_BRANCHES}"
    fi
  else
    # No explicit list — auto-correct to API-discovered default when mismatched.
    if [ "${AGENT_TARGET}" = "${DEFAULT_BRANCH}" ]; then
      TARGET_BRANCH="${AGENT_TARGET}"
      echo "Agent requested branch '${TARGET_BRANCH}' — matches default"
    else
      TARGET_BRANCH="${DEFAULT_BRANCH}"
      gha_echo warning "Agent requested branch '${AGENT_TARGET}' but default branch is '${DEFAULT_BRANCH}' — auto-correcting"
    fi
  fi
else
  TARGET_BRANCH="${DEFAULT_BRANCH}"
  echo "No agent branch preference — using repo default: ${TARGET_BRANCH}"
fi

# ---------------------------------------------------------------------------
# 1. Verify feature branch
# ---------------------------------------------------------------------------
BRANCH="$(git branch --show-current)"

if [ -z "${BRANCH}" ] || [ "${BRANCH}" = "main" ] || [ "${BRANCH}" = "master" ]; then
  fail_if_uncommitted_work "no feature branch (current: '${BRANCH:-detached HEAD}')"
  gha_echo notice "Agent did not create a feature branch (current: '${BRANCH:-detached HEAD}') — nothing to do"
  post_noop_comment "Agent did not create a feature branch (current: '${BRANCH:-detached HEAD}')"
  exit 0
fi

# ---------------------------------------------------------------------------
# 1b. Enforce agent/<WORK_ITEM_KEY>-* branch namespace
#
# The agent chooses its own branch name inside the sandbox. Rename it
# deterministically using the trusted work-item identifier so agent-authored pushes are
# confined to this issue's namespace.
# ---------------------------------------------------------------------------
SAFE_BRANCH="$(enforce_branch_namespace "${BRANCH}" "${WORK_ITEM_KEY}")"
if [ "${BRANCH}" != "${SAFE_BRANCH}" ]; then
  gha_echo warning "Renaming agent branch '${BRANCH}' to '${SAFE_BRANCH}'"
  git branch -M "${SAFE_BRANCH}"
fi
BRANCH="${SAFE_BRANCH}"

echo "Branch: ${BRANCH}"
echo "Token source: ${PUSH_TOKEN_SOURCE:-unknown}"

# ---------------------------------------------------------------------------
# 2. Compute changed files
#
# origin/${TARGET_BRANCH} came down with the sandbox's repository, so it is
# whatever the sandbox left there. MERGE_BASE sizes the changed-file list,
# the secret scan range and the pre-commit file list, so pin the target from
# a fresh fetch first (lib/trusted-target.lib.sh) and use only the pinned
# SHA below. Without a merge-base against it there is no trustworthy range
# to scan, so fail closed rather than guess one; post-fix deliberately
# widens here instead — the secret scan is the hard gate.
# ---------------------------------------------------------------------------
trusted_target_fetch_pin post_fail_to_issue
MERGE_BASE="$(git merge-base "${TRUSTED_TARGET_SHA}" HEAD 2>/dev/null)" || MERGE_BASE=""
if [ -z "${MERGE_BASE}" ]; then
  _mb_detail="Could not determine the merge-base of the agent branch and $(sanitize_gha_log_output "${TARGET_BRANCH}") (${TRUSTED_TARGET_SHA}) — refusing to pick a narrower secret scan range."
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = "true" ]; then
    _mb_detail="${_mb_detail} The checkout is shallow; its history may not reach the commit the branch started from."
  fi
  post_fail_to_issue setup-error "${_mb_detail}"
fi
CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"

if [ -z "${CHANGED_FILES}" ]; then
  fail_if_uncommitted_work "no changed files in agent's commit(s)"
  gha_echo notice "No changed files in agent's commit(s) — nothing to do"
  post_noop_comment "No changed files in agent's commit(s)"
  exit 0
fi

echo "Changed files:"
echo "${CHANGED_FILES}" | sed 's/^/  /'

# ---------------------------------------------------------------------------
# 2b. Strip agent working directories (defense-in-depth)
#
# Agent working dirs (.agentready/, .fullsend-workspace/) should never
# appear in commits. The harness excludes them via .git/info/exclude, but
# if an agent manages to stage them anyway, strip them here before push.
# ---------------------------------------------------------------------------
STRIPPED_FILES=""
for file in ${CHANGED_FILES}; do
  if is_agent_artifact_path "${file}"; then
    gha_echo warning "Stripping agent artifact from commit: ${file}"
    STRIPPED_FILES="${STRIPPED_FILES} ${file}"
  fi
done

if [ -n "${STRIPPED_FILES}" ]; then
  gha_echo warning "Agent committed working directory artifacts — stripping before push"
  # shellcheck disable=SC2086
  git rm --cached --quiet ${STRIPPED_FILES}
  git commit --amend --no-edit

  # Rebuild CHANGED_FILES without the stripped artifacts.
  CLEAN_FILES=""
  for file in ${CHANGED_FILES}; do
    is_stripped=false
    for sf in ${STRIPPED_FILES}; do
      if [ "${file}" = "${sf}" ]; then
        is_stripped=true
        break
      fi
    done
    if [ "${is_stripped}" = "false" ]; then
      CLEAN_FILES="${CLEAN_FILES}${CLEAN_FILES:+
}${file}"
    fi
  done
  CHANGED_FILES="${CLEAN_FILES}"

  if [ -z "${CHANGED_FILES}" ]; then
    fail_if_uncommitted_work "all committed files were agent artifacts"
    gha_echo notice "All changed files were agent artifacts — nothing to push"
    post_noop_comment "All changed files were agent artifacts — only working directory files were present"
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# 3. Authoritative secret scan
# ---------------------------------------------------------------------------
echo "Running authoritative secret scan on agent's commit..."

if ! install_gitleaks; then
  post_fail_to_issue setup-error "Failed to install gitleaks v${GITLEAKS_VERSION}"
fi

SCAN_RANGE="${MERGE_BASE}..HEAD"

if ! GITLEAKS_OUTPUT="$(gitleaks detect --source . --log-opts="${SCAN_RANGE}" --redact 2>&1)"; then
  print_sanitized_gha_log "${GITLEAKS_OUTPUT}" stderr
  post_fail_to_issue secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
fi
echo "Secret scan passed — no leaks in agent's commit(s)"

# ---------------------------------------------------------------------------
# 3b. Strip Signed-off-by trailers
#
# Agents must not sign off: DCO waives bot authors, and the bot noreply
# address makes the trailer ~90 chars, failing gitlint body-max-line-length.
# Strip it and continue; fail only if one survives the rewrite.
# ---------------------------------------------------------------------------
echo "Checking for Signed-off-by trailers in agent's commit(s)..."
SIGNOFF_STRIPPED=false
SIGNOFF_STRIPPED_COUNT=0
_signoff_count="$(signoff_count_range "${SCAN_RANGE}")"
if [ "${_signoff_count}" -gt 0 ]; then
  gha_echo warning "Found Signed-off-by trailer(s) in ${_signoff_count} agent commit(s) — stripping"

  if ! SIGNOFF_STRIP_ERROR="$(signoff_strip_range "${SCAN_RANGE}" 2>&1 >/dev/null)"; then
    post_fail_to_issue signoff-rewrite-failed \
      "Failed to strip Signed-off-by trailer(s) from agent commit(s): ${SIGNOFF_STRIP_ERROR}"
  fi

  # Re-scan: fail only if a trailer survives a rewrite that reported success
  if signoff_present_in_range "${SCAN_RANGE}"; then
    post_fail_to_issue signed-off-by \
      "Signed-off-by trailer persists after rewrite attempt. Manual intervention required."
  fi
  SIGNOFF_STRIPPED=true
  SIGNOFF_STRIPPED_COUNT="${_signoff_count}"
  echo "Signed-off-by trailer(s) removed from ${_signoff_count} agent commit(s)"
else
  echo "Signed-off-by scan passed — no trailers in agent's commit(s)"
fi

# ---------------------------------------------------------------------------
# 4. Auto-install pre-commit tool dependencies
# ---------------------------------------------------------------------------
precommit_install_deps "${TARGET_BRANCH}" "${TRUSTED_TARGET_SHA}"
export PATH="${HOME}/.local/bin:${PATH}"

# ---------------------------------------------------------------------------
# 5. Authoritative pre-commit check
# ---------------------------------------------------------------------------
echo "Running authoritative pre-commit on agent's changed files..."

changed_array=()
while IFS= read -r _changed_line; do
  changed_array+=("${_changed_line}")
done <<< "${CHANGED_FILES}"

precommit_run_gate changed_array "${SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}" "${TRUSTED_TARGET_SHA}"

if [ "${PRECOMMIT_GATE_SECRET_FAIL}" = "true" ]; then
  post_fail_to_issue secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
fi
if [ "${PRECOMMIT_GATE_SIGNOFF_FAIL}" = "true" ]; then
  post_fail_to_issue "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
fi
if [ "${PRECOMMIT_GATE_RESULT}" = "fail" ]; then
  post_fail_to_issue "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
fi

# ---------------------------------------------------------------------------
# 6. Push branch
# ---------------------------------------------------------------------------
forge_set_push_remote "${PUSH_TOKEN}"

# Set token for forge CLI (GitHub uses GH_TOKEN, GitLab uses GITLAB_TOKEN)
if [ "${FULLSEND_FORGE}" = "github" ]; then
  export GH_TOKEN="${PUSH_TOKEN}"
else
  export GITLAB_TOKEN="${PUSH_TOKEN}"
fi

# ---------------------------------------------------------------------------
# 7a. Delete stale remote branch if it exists with no open PR/MR.
#
# When a human closes a code agent PR/MR and re-triggers /fs-code, the old
# remote branch still exists. A plain push will fail with non-fast-forward
# because the local branch was created fresh from origin/main. Delete the
# stale remote branch so the push succeeds.
# ---------------------------------------------------------------------------
REMOTE_REF_LINE="$(forge_check_remote_branch "${BRANCH}")"
if [ -n "${REMOTE_REF_LINE}" ]; then
  echo "Remote branch ${BRANCH} already exists — checking for open PRs..."
  PR_LIST_RC=0
  OPEN_PR="$(forge_list_prs_for_branch "${BRANCH}")" || PR_LIST_RC=$?
  if [ "${PR_LIST_RC}" -ne 0 ]; then
    post_fail_to_issue api-error \
      "Could not query open PRs for branch '${BRANCH}' — refusing to push."
  fi
  if [ -z "${OPEN_PR}" ]; then
    if [[ "${BRANCH}" != agent/${WORK_ITEM_KEY}-* ]]; then
      post_fail_to_issue branch-namespace-violation \
        "Branch '${BRANCH}' is outside agent/${WORK_ITEM_KEY}-* namespace — refusing to delete."
    fi
    echo "No open PR uses ${BRANCH} — deleting stale remote branch"
    forge_delete_remote_branch "${BRANCH}"
  else
    # Verify the open PR belongs to this issue. With deterministic branch
    # naming (agent/<WORK_ITEM_KEY>-*) this should always hold, but check
    # anyway as defense-in-depth against cross-issue commit injection.
    PR_BODY_TEXT="$(forge_get_pr_details "${OPEN_PR}" "body" | jq -r '.body // .description // empty' 2>/dev/null || true)"
    PR_CLOSES_THIS_ISSUE=false
    if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
      if printf '%s\n' "${PR_BODY_TEXT}" | grep -qwF -- "${WORK_ITEM_URL}"; then
        PR_CLOSES_THIS_ISSUE=true
      fi
    elif pr_body_refs_issue "${PR_BODY_TEXT}" "${ISSUE_NUMBER}"; then
      PR_CLOSES_THIS_ISSUE=true
    fi
    if [ "${PR_CLOSES_THIS_ISSUE}" = "false" ]; then
      post_fail_to_issue branch-collision \
        "Remote branch '${BRANCH}' backs open PR #${OPEN_PR}, which does not reference work item ${WORK_ITEM_KEY}. Refusing to push to avoid cross-work-item commit injection."
    fi
    echo "Open PR #${OPEN_PR} uses ${BRANCH} and references ${WORK_ITEM_KEY} — keeping remote branch"
  fi
fi

# ---------------------------------------------------------------------------
# 7b. Push, with --force-with-lease fallback for non-fast-forward errors.
# ---------------------------------------------------------------------------

# The code agent's git author name; harness/code.yaml sets it in the sandbox.
CODE_AGENT_AUTHOR_NAME="fullsend-code"

# refuse_unless_agent_commits — the forced retry drops every commit on the
# fetched origin/BRANCH that HEAD lacks; fail unless the code agent wrote
# each one, so a person's or the fix agent's work is never replaced (#342).
refuse_unless_agent_commits() {
  local bot_email dropped sha name email committer committer_email short pr_note=""
  bot_email="$(signoff_bot_email)"
  if [ -z "${bot_email}" ]; then
    post_fail_to_issue push-rejected \
      "Cannot tell whether the commits on '${BRANCH}' are the code agent's (no bot email set) — refusing to replace them."
  fi
  if ! dropped="$(git rev-list "refs/remotes/origin/${BRANCH}" --not HEAD)"; then
    post_fail_to_issue push-rejected \
      "Could not list the commits on '${BRANCH}' that a forced push would replace — refusing to push."
  fi
  for sha in ${dropped}; do
    IFS=$'\t' read -r name email <<< "$(commit_author_identity "${sha}")"
    IFS=$'\t' read -r committer committer_email <<< "$(git log -1 --format='%cn%x09%ce' "${sha}")"
    # Amending an agent commit keeps its author, so the committer must match
    # too. GitHub is the committer of API-signed commits.
    if [ "${name}" != "${CODE_AGENT_AUTHOR_NAME}" ] || [ "${email}" != "${bot_email}" ] \
       || { [ "${committer_email}" != "${bot_email}" ] && [ "${committer_email}" != "noreply@github.com" ]; }; then
      short="$(git rev-parse --short "${sha}")"
      if [ -n "${OPEN_PR:-}" ]; then
        pr_note=" (open PR #${OPEN_PR})"
      fi
      post_fail_to_issue push-rejected \
        "Branch '${BRANCH}'${pr_note} holds commit ${short} by ${name:-unknown} (committed by ${committer:-unknown}), which is not the code agent's own; refusing to replace it. Close the pull request and run the code agent again, or ask for changes on the existing pull request instead."
    fi
  done
}

echo "Pushing branch ${BRANCH}..."
PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" 2>&1)" && PUSH_RC=0 || PUSH_RC=$?
print_sanitized_gha_log "${PUSH_OUTPUT}"

if [ "${PUSH_RC}" -ne 0 ]; then
  if echo "${PUSH_OUTPUT}" | "${_POST_FAILURE_GREP}" -qi "non-fast-forward\|rejected\|fetch first\|not a fast forward"; then
    gha_echo warning "Plain push failed (non-fast-forward) — retrying with --force-with-lease"
    # The lease and the commit check need the current remote tip (#409, #342).
    # In a shallow clone a plain fetch pulls in old target-branch history,
    # which the check would count as commits to replace; in a full clone
    # --shallow-exclude would make the clone shallow.
    SHALLOW_EXCLUDE_ARG=""
    if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
      SHALLOW_EXCLUDE_ARG="--shallow-exclude=refs/heads/${TARGET_BRANCH}"
    fi
    echo "Fetching remote branch ${BRANCH} before the forced retry..."
    BRANCH_FETCH_OUTPUT="$(git fetch ${SHALLOW_EXCLUDE_ARG:+"${SHALLOW_EXCLUDE_ARG}"} origin \
      "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" 2>&1)" && BRANCH_FETCH_RC=0 || BRANCH_FETCH_RC=$?
    # The push remote URL carries PUSH_TOKEN.
    BRANCH_FETCH_OUTPUT="$(_redact_literal_token "${BRANCH_FETCH_OUTPUT}" "${PUSH_TOKEN}")"
    print_sanitized_gha_log "${BRANCH_FETCH_OUTPUT}"
    if [ "${BRANCH_FETCH_RC}" -ne 0 ]; then
      PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}
${BRANCH_FETCH_OUTPUT}")"
      post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}
Could not fetch '${BRANCH}' before the forced retry:
${BRANCH_FETCH_OUTPUT}"
    fi
    refuse_unless_agent_commits
    FORCE_PUSH_OUTPUT=""
    if ! FORCE_PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" --force-with-lease 2>&1)"; then
      print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
      PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}")"
      post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}"
    fi
    print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
  else
    PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}")"
    post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}"
  fi
fi
BRANCH_PUSHED=true

# ---------------------------------------------------------------------------
# 8. Create PR/MR
# ---------------------------------------------------------------------------

EXISTING_PR_NUM="$(forge_list_prs_for_branch "${BRANCH}")" || true

if [ -n "${EXISTING_PR_NUM}" ]; then
  EXISTING_PR_URL="$(forge_get_pr_url "${EXISTING_PR_NUM}")"
  echo "PR #${EXISTING_PR_NUM} already exists — branch updated with new commits"
  echo "PR: ${EXISTING_PR_URL}"
  forge_write_output "pr_url" "${EXISTING_PR_URL}"

  # This path exits before the PR body is assembled, so the note goes here.
  if [ "${SIGNOFF_STRIPPED}" = "true" ] && declare -F forge_post_pr_comment >/dev/null; then
    forge_retry_transient forge_post_pr_comment "${EXISTING_PR_NUM}" \
      "Removed a Signed-off-by trailer from ${SIGNOFF_STRIPPED_COUNT} agent commit(s) on this branch." \
      || gha_echo warning "Could not post the Signed-off-by strip note to PR #${EXISTING_PR_NUM}"
  fi

  enable_auto_merge "${EXISTING_PR_NUM}" "${REPO_FULL_NAME}" existing
  if [ "${EXTERNAL_WORK_ITEM}" != "true" ]; then
    maybe_assign_pr "${EXISTING_PR_NUM}"
  fi
  if ! post_jira_stage_update "pushed new commits to" "${EXISTING_PR_URL}"; then
    gha_echo error "Failed to write the code-stage update to Jira issue ${WORK_ITEM_KEY}"
    exit 1
  fi
  exit 0
fi

echo "Creating PR..."

# When the agent made multiple commits, the first commit is typically the
# primary work and the last may be a minor follow-up (e.g. lint fix). Use
# the first commit's subject for the PR title in that case.
COMMIT_COUNT="$(git rev-list --count "${MERGE_BASE}..HEAD")"
if [ "${COMMIT_COUNT}" -gt 1 ]; then
  COMMIT_SUBJECT="$(git log --format='%s' --reverse "${MERGE_BASE}..HEAD" | sed -n '1p')"
else
  COMMIT_SUBJECT="$(git log -1 --format='%s' HEAD)"
fi

# Read pr_body from agent output. Fall back to commit body if absent.
PR_BODY_FROM_RESULT=""
if [ -n "${RESULT_FILE}" ]; then
  if ! PR_BODY_FROM_RESULT="$(jq -r '.pr_body // empty' "${RESULT_FILE}" 2>/dev/null)"; then
    gha_echo notice "Failed to parse pr_body from result file; using commit body"
    PR_BODY_FROM_RESULT=""
  fi
fi

# Secret-scan pr_body — it lives outside the git tree so gitleaks (step 3)
# never sees it, but it becomes a public PR description.
PR_BODY_SCAN_STATUS="skipped"
if [ -n "${PR_BODY_FROM_RESULT}" ]; then
  GL_RC=0
  scan_public_text "${PR_BODY_FROM_RESULT}" || GL_RC=$?
  if [ "${GL_RC}" -eq 0 ]; then
    PR_BODY_SCAN_STATUS="passed"
  elif [ "${GL_RC}" -eq 2 ]; then
    gha_echo warning "BLOCKED — secret detected in pr_body; checking commit-body fallback"
    PR_BODY_FROM_RESULT=""
    PR_BODY_SCAN_STATUS="blocked"
  else
    gha_echo warning "gitleaks scan failed (exit ${GL_RC}); checking commit-body fallback"
    PR_BODY_FROM_RESULT=""
    PR_BODY_SCAN_STATUS="error"
  fi
fi

extract_commit_body() {
  local raw
  raw="$(git log -1 --format='%b' HEAD \
    | sed '/^Signed-off-by:/d' \
    | sed '/^Authored-by:/d' \
    | sed '/^Closes #/d' \
    | sed '/^Related to #/d' \
    | sed -e ':a' -e '/^\n*$/{' -e '$d' -e 'N' -e 'ba' -e '}')"
  echo "${raw}" | awk '
    /^$/           { if (buf) print buf; print; buf=""; next }
    /^[-*#>]|^  /  { if (buf) print buf; buf=""; print; next }
    /^Closes /     { if (buf) print buf; buf=""; print; next }
    /^Related to / { if (buf) print buf; buf=""; print; next }
                   { buf = (buf ? buf " " $0 : $0) }
    END            { if (buf) print buf }
  '
}

if [ -n "${PR_BODY_FROM_RESULT}" ]; then
  # Strip Signed-off-by globally (agents must never produce DCO trailers),
  # then strip trailing closing-keyword footer lines so the script appends
  # them once. Closing keywords mid-body are preserved intentionally.
  # Only exact GitHub auto-close syntax is matched (e.g. "Closes #42",
  # "Fixes org/repo#1"). Variants like "Closes: #42" or "closes(#42)"
  # are intentionally ignored — they don't trigger GitHub auto-close.
  PR_BODY_CLEAN="$(printf '%s\n' "${PR_BODY_FROM_RESULT}" | sed '/^Signed-off-by:/d')"
  COMMIT_BODY="$(printf '%s\n' "${PR_BODY_CLEAN}" | awk '
    { lines[NR] = $0 }
    END {
      end = NR
      while (end > 0) {
        l = lines[end]
        if (l == "" || l ~ /^[Cc]lose[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Ff]ix(e[sd])? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]esolve[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]elated to (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/)
          end--
        else
          break
      }
      for (i = 1; i <= end; i++)
        print lines[i]
    }
  ')"
else
  COMMIT_BODY="$(extract_commit_body)"
fi

# ---------------------------------------------------------------------------
# Ensure PR title includes an issue reference — unless the agent opted out.
#
# Many repos enforce PR title conventions like "type(TICKET): description".
# The code agent may produce a plain "type: description" commit subject that
# omits the issue reference. When the title follows conventional commit format
# (word + colon), inject the issue number as a scope if no scope is present.
# Skip injection when inject_issue_scope is false: the target repo treats
# scope as a codebase-area noun, not a ticket id.
# ---------------------------------------------------------------------------
if echo "${COMMIT_SUBJECT}" | grep -qE '^[a-z]+\('; then
  # Already has a scope — e.g. "fix(#42): ..." or "feat(ui): ..."
  PR_TITLE="${COMMIT_SUBJECT}"
elif echo "${COMMIT_SUBJECT}" | grep -qE '^[a-z]+: '; then
  if [ "${INJECT_ISSUE_SCOPE}" = "false" ]; then
    PR_TITLE="${COMMIT_SUBJECT}"
  elif [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    PR_TITLE="$(echo "${COMMIT_SUBJECT}" | sed "s/^\([a-z]*\): /\1(${WORK_ITEM_KEY}): /")"
  else
    PR_TITLE="$(echo "${COMMIT_SUBJECT}" | sed "s/^\([a-z]*\): /\1(#${ISSUE_NUMBER}): /")"
  fi
else
  # Non-conventional title — leave as-is
  PR_TITLE="${COMMIT_SUBJECT}"
fi

# Injecting the scope runs after the agent validated its subject with gitlint,
# so it can push a compliant subject past T1 (fullsend-ai/fullsend#1626). Keep the subject then.
if [ "${PR_TITLE}" != "${COMMIT_SUBJECT}" ] && [ -f .gitlint ]; then
  TITLE_MAX="$(awk -F= '/^\[/ { s = ($0 == "[title-max-length]") }
    s && $1 ~ /^[[:space:]]*line-length[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' .gitlint)"
  [[ "${TITLE_MAX}" =~ ^[0-9]+$ ]] || TITLE_MAX=72 # gitlint's T1 default
  if [ "$(LC_ALL=C.UTF-8 bash -c 'echo "${#1}"' _ "${PR_TITLE}")" -gt "${TITLE_MAX}" ]; then
    gha_echo warning "PR title would exceed .gitlint title-max-length (${TITLE_MAX}) with the injected scope; using the commit subject"
    PR_TITLE="${COMMIT_SUBJECT}"
  fi
fi

if [ -z "${COMMIT_BODY}" ]; then
  COMMIT_BODY="$(extract_commit_body)"
fi

# The origin record is post-script-owned: drop any work-item comment the agent
# wrote, repeating until stable so removal cannot assemble a new one. An
# unclosed opener would hide the managed footer, so it is removed too. The
# comment may span lines, so the pattern matches newlines explicitly.
# Markdown code renders as literal text, so an example of the comment inside a
# fenced block or an inline code span is kept: the jq pattern consumes code
# first (scanning left to right, so the earliest construct wins as in
# CommonMark) and removes only comments outside it. A backslash-escaped
# backtick opens no span, and an unclosed fence is not treated as code, so
# neither can shelter a comment. An ordinary HTML comment, tag or autolink is
# consumed whole the same way, so a backtick inside one cannot open a span that
# shelters a live comment. An ordinary comment that is unclosed runs to the end
# of the text, or stops before a work-item opener, which is still removed.
# Indented code is not recognized, so a comment there
# is removed.
_WORK_ITEM_STRIP_JQ='gsub(
  "(?<keep>"
  + "\\\\[\\\\`]"
  + "|(?<![^\\n]) {0,3}(?<bf>`{3,})[^\\n`]*\\n(?:[\\s\\S]*?\\n)? {0,3}\\k<bf>`*[ \\t]*(?![^\\n])"
  + "|(?<![^\\n]) {0,3}(?<tf>~{3,})[^\\n]*\\n(?:[\\s\\S]*?\\n)? {0,3}\\k<tf>~*[ \\t]*(?![^\\n])"
  + "|<!--(?!\\s*fullsend:work-item\\b)(?:(?!<!--\\s*fullsend:work-item\\b)[\\s\\S])*?(?:-->|(?=<!--\\s*fullsend:work-item\\b)|\\z)"
  + "|<\\?[\\s\\S]*?\\?>"
  + "|<!\\[CDATA\\[[\\s\\S]*?\\]\\]>"
  + "|<![A-Za-z]+\\s[^>]*>"
  + "|</[A-Za-z][A-Za-z0-9-]*\\s*>"
  + "|<[A-Za-z][A-Za-z0-9-]*(?:\\s+[A-Za-z_:][A-Za-z0-9_.:-]*(?:\\s*=\\s*(?:[^\\s\"\\x27=<>`]+|\\x27[^\\x27]*\\x27|\"[^\"]*\"))?)*\\s*/?>"
  + "|<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\\s<>]*>"
  + "|<[A-Za-z0-9.!#$%&\\x27*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*>"
  + "|(?<!`)(?<t>`+)(?!`)(?:[^\\n]|\\n(?![ \\t]*\\n))*?(?<!`)\\k<t>(?!`)"
  + ")|<!--\\s*fullsend:work-item\\b(?:[\\s\\S]*?-->)?"
  ; (.keep // ""); "i")'
while :; do
  _commit_body_clean="$(printf '%s' "${COMMIT_BODY}" | jq -Rrs "${_WORK_ITEM_STRIP_JQ}")"
  [ "${_commit_body_clean}" = "${COMMIT_BODY}" ] && break
  COMMIT_BODY="${_commit_body_clean}"
done

# Scan the final normalized description after removing trailers and origin
# comments. Removing either can join text that was separate during the earlier
# scan.
COMMIT_BODY_SCAN_STATUS="skipped"
if [ -n "${COMMIT_BODY}" ]; then
  GL_RC=0
  scan_public_text "${COMMIT_BODY}" || GL_RC=$?
  if [ "${GL_RC}" -eq 0 ]; then
    COMMIT_BODY_SCAN_STATUS="passed"
  else
    COMMIT_BODY=""
    if [ "${GL_RC}" -eq 2 ]; then
      COMMIT_BODY_SCAN_STATUS="blocked"
    else
      COMMIT_BODY_SCAN_STATUS="error"
    fi
    gha_echo warning "Commit body secret scan did not pass; using generic description"
  fi
fi

if [ -z "${COMMIT_BODY}" ]; then
  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    DESCRIPTION="Automated implementation for ${WORK_ITEM_KEY}."
  else
    DESCRIPTION="Automated implementation for issue #${ISSUE_NUMBER}."
  fi
else
  DESCRIPTION="${COMMIT_BODY}"
fi

case "${PR_BODY_SCAN_STATUS}" in
  passed)  PR_BODY_SCAN_LINE="- [x] PR body secret scan passed (gitleaks — no-git)" ;;
  blocked) PR_BODY_SCAN_LINE="- [x] PR body secret scan: blocked; commit-body fallback attempted" ;;
  error)   PR_BODY_SCAN_LINE="- [x] PR body secret scan: error; commit-body fallback attempted" ;;
  *)       PR_BODY_SCAN_LINE="- [x] PR body secret scan: N/A (no PR body to scan)" ;;
esac

COMMIT_BODY_SCAN_LINE=""
case "${COMMIT_BODY_SCAN_STATUS}" in
  passed)  COMMIT_BODY_SCAN_LINE="
- [x] Final PR description secret scan passed (gitleaks — no-git)" ;;
  blocked|error) COMMIT_BODY_SCAN_LINE="
- [x] Final PR description secret scan: ${COMMIT_BODY_SCAN_STATUS}; generic description used" ;;
esac

SIGNOFF_STRIPPED_LINE=""
if [ "${SIGNOFF_STRIPPED:-false}" = "true" ]; then
  SIGNOFF_STRIPPED_LINE="
- [x] Removed Signed-off-by trailer from ${SIGNOFF_STRIPPED_COUNT} agent commit(s)"
fi

if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
  ISSUE_REFERENCE="Related to ${WORK_ITEM_URL}"
elif [ "${CLOSES_ISSUE}" = "false" ]; then
  ISSUE_REFERENCE="Related to #${ISSUE_NUMBER}"
else
  ISSUE_REFERENCE="Closes #${ISSUE_NUMBER}"
fi

# Keep the originating work item in the managed footer so later fix runs
# can distinguish Jira-originated work from an incidental link in the body.
WORK_ITEM_ORIGIN=""
if [ "${WORK_ITEM_TRACKER}" = "jira" ]; then
  WORK_ITEM_ORIGIN="$(jq -nr --arg key "${WORK_ITEM_KEY}" --arg url "${WORK_ITEM_URL}" \
    '{source: "jira", key: $key, url: $url} | tojson | gsub("<"; "\\u003c") | gsub(">"; "\\u003e")')"
  WORK_ITEM_ORIGIN=$'\n'"<!-- fullsend:work-item ${WORK_ITEM_ORIGIN} -->"
fi

PR_BODY="${DESCRIPTION}

---

${ISSUE_REFERENCE}

### Post-script verification${WORK_ITEM_ORIGIN}

- [x] Branch is not main/master (\`${BRANCH}\`)
- [x] Secret scan passed (gitleaks — \`${SCAN_RANGE}\`)
${PR_BODY_SCAN_LINE}${COMMIT_BODY_SCAN_LINE}${SIGNOFF_STRIPPED_LINE}"

PR_CREATE_STDERR=$(mktemp)
if ! PR_URL=$(forge_create_pr \
  "${TARGET_BRANCH}" \
  "${BRANCH}" \
  "${PR_TITLE}" \
  "${PR_BODY}" 2>"${PR_CREATE_STDERR}"); then
  PR_CREATE_OUTPUT="$(cat "${PR_CREATE_STDERR}")"
  rm -f "${PR_CREATE_STDERR}"
  print_sanitized_gha_log "${PR_CREATE_OUTPUT}"
  post_fail_to_issue pr-creation-failed "${PR_CREATE_OUTPUT}"
fi
PR_CREATE_OUTPUT="$(cat "${PR_CREATE_STDERR}")"
rm -f "${PR_CREATE_STDERR}"
if [ -n "${PR_CREATE_OUTPUT}" ]; then
  print_sanitized_gha_log "${PR_CREATE_OUTPUT}"
fi

echo "PR created: ${PR_URL}"
forge_write_output "pr_url" "${PR_URL}"

# Apply ready-for-review label so the review agent is dispatched via the
# issues.labeled path. pull_request_target.opened requires the PR author to
# pass authorization checks that often exclude bot accounts; the label path
# is used instead (label application requires repo write access). See
# .github/scripts/check-e2e-authorization-test.sh for trusted-actor rules.
# Note: variable name is PR_NUMBER_FROM_URL (not PR_NUMBER) to avoid SC2153.
PR_NUMBER_FROM_URL="${PR_URL##*/}"
forge_ensure_label "fs:review:ready"
forge_add_label "fs:review:ready" "pr" "${PR_NUMBER_FROM_URL}"

# ---------------------------------------------------------------------------
# 9. Auto-merge
# ---------------------------------------------------------------------------
enable_auto_merge "${PR_NUMBER_FROM_URL}" "${REPO_FULL_NAME}"

if [ "${EXTERNAL_WORK_ITEM}" != "true" ]; then
  maybe_assign_pr "${PR_NUMBER_FROM_URL}"
fi

# ---------------------------------------------------------------------------
# 10. Jira stage update (Jira-sourced runs only)
# ---------------------------------------------------------------------------
if ! post_jira_stage_update "opened" "${PR_URL}"; then
  gha_echo error "Failed to write the code-stage update to Jira issue ${WORK_ITEM_KEY}"
  exit 1
fi
