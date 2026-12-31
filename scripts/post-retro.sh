#!/usr/bin/env bash
# GENERATED from post-retro.src.sh — DO NOT EDIT. Run: make script-build
# post-retro.sh — File issues from retro agent proposals and post summary.
#
# Runs on the host after sandbox cleanup. Working directory is the fullsend
# run output directory.
#
# Required env vars:
#   ORIGINATING_URL — HTML URL of the originating PR or issue. With
#                     FULLSEND_TRACKER=jira, a URL that is not a GitHub or
#                     GitLab one is the Jira issue's browse URL, passed whole
#                     to `fullsend issues post-comment --from-url`, which
#                     refuses a URL that is not on the Jira instance
#                     configured under FULLSEND_DIR.
#   FULLSEND_FORGE  — "github" or "gitlab"
#
# Optional env vars:
#   FULLSEND_TRACKER    — "jira", or the same value as FULLSEND_FORGE
#                         (defaults to FULLSEND_FORGE)
#   RETRO_MODE          — "all" (default), "summary_only", or "issues_only"
#   RETRO_JIRA_PROJECT  — Jira project key for created issues (when FULLSEND_TRACKER=jira)
#   FULLSEND_DIR        — .fullsend directory (when FULLSEND_TRACKER=jira)
#
# Forge-specific token env vars:
#   GH_TOKEN      — GitHub token (when FULLSEND_FORGE=github)
#   GITLAB_TOKEN  — GitLab token (when FULLSEND_FORGE=gitlab)
#   JIRA_TOKEN    — Jira token (when FULLSEND_TRACKER=jira)
#
# The agent writes its result to output/agent-result.json (relative to
# the iteration directory). This script finds the most recent iteration's output.

set -euo pipefail

: "${ORIGINATING_URL:?ORIGINATING_URL is required}"
: "${FULLSEND_FORGE:?FULLSEND_FORGE must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/retro-ops.lib.sh
# BEGIN bundled: lib/retro-ops.lib.sh
# shellcheck shell=bash
# retro-ops.lib.sh — Forge-dispatch wrapper for retro operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${RETRO_OPS_SH_LOADED:-}" ]] && return 0
RETRO_OPS_SH_LOADED=1

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

_gha_mask() {
  local value="$1"
  value="${value//%/%25}"
  value="${value//$'\r'/%0D}"
  value="${value//$'\n'/%0A}"
  printf '::add-mask::%s\n' "${value}"
}

# RETRO_MODE is validated here, before the tracker library is sourced, because
# jira-retro-ops.lib.sh branches on it at source time: a typo such as
# `summary-only` would otherwise take the full path and fail later with a
# misleading missing-credential error, and pre-retro, which also sources this
# file, would never reject it at all.
RETRO_MODE="${RETRO_MODE:-all}"
case "${RETRO_MODE}" in
  all|summary_only|issues_only) ;;
  *)
    echo "ERROR: RETRO_MODE must be 'all', 'summary_only', or 'issues_only' (got: $(_gha_sanitize "${RETRO_MODE}"))" >&2
    exit 1
    ;;
esac

case "${FULLSEND_FORGE:-}" in
  github)
# BEGIN bundled: lib/github-retro-ops.lib.sh
# shellcheck shell=bash
# github-retro-ops.lib.sh — GitHub forge operations for retro scripts.
#
# Bundled into pre-retro.sh and post-retro.sh via retro-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST API.
#
# Expected globals (set by forge_parse_originating_url):
#   ORIGINATING_REPO   — owner/repo (e.g., "org/repo")
#   ORIGINATING_NUMBER — issue or PR number
#
# Expected env vars:
#   ORIGINATING_URL — HTML URL of the originating PR or issue
#   GH_TOKEN        — GitHub token with issues:write and pull_requests:write scope

[[ -n "${GITHUB_RETRO_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_RETRO_OPS_SH_LOADED=1

# shellcheck source=github-host.lib.sh
# BEGIN bundled: lib/github-host.lib.sh
# shellcheck shell=bash
# github-host.lib.sh — Shared GitHub host handling for GitHub ops.
#
# Derives the GitHub origin the run executes against from GITHUB_SERVER_URL,
# a GitHub Actions default variable (https://github.com on github.com, the
# instance URL on GitHub Enterprise Server). Defaults to https://github.com
# when unset. Issue/PR URL validation, URL parsing and generated links use
# this origin instead of a hard-coded github.com.
#
# Sourced by the github-*-ops.lib.sh files and inlined by the bundler.

[[ -n "${GITHUB_HOST_SH_LOADED:-}" ]] && return 0
GITHUB_HOST_SH_LOADED=1

# Prints the GitHub origin (https://host[:port]) without a trailing slash.
# Fails closed when GITHUB_SERVER_URL is not an HTTPS origin.
_github_server_url() {
  local origin="${GITHUB_SERVER_URL:-https://github.com}"
  origin="${origin%/}"
  if [[ ! "${origin}" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ]]; then
    echo "ERROR: GITHUB_SERVER_URL is not an HTTPS origin (https://host[:port]): $(printf '%s' "${origin}" | tr -d '\n\r')" >&2
    return 1
  fi
  printf '%s\n' "${origin}"
}

# Prints the remainder of a URL after "<origin>/" when the URL is on the
# GitHub origin; fails (printing nothing) when it is on another host.
_github_url_path() {
  local url="$1" base
  base="$(_github_server_url)/" || return 1
  [[ "${url}" == "${base}"* ]] || return 1
  printf '%s\n' "${url#"${base}"}"
}
# END bundled: lib/github-host.lib.sh

# --- URL handling ---

_forge_validate_originating_url() {
  local path
  if ! path=$(_github_url_path "${ORIGINATING_URL}") \
    || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/(issues|pull)/[0-9]+$ ]]; then
    echo "ERROR: ORIGINATING_URL does not match expected pattern: $(_gha_sanitize "${ORIGINATING_URL}")" >&2
    return 1
  fi
}
forge_validate_originating_url() {
  _forge_validate_originating_url
}

_forge_parse_originating_url() {
  # shellcheck disable=SC2034 # ORIGINATING_REPO consumed by callers after function returns
  ORIGINATING_REPO=$(_github_url_path "${ORIGINATING_URL}" | sed -E 's#/(issues|pull)/.*##')
  # shellcheck disable=SC2034 # ORIGINATING_NUMBER consumed by callers after function returns
  ORIGINATING_NUMBER=$(basename "${ORIGINATING_URL}")
}
forge_parse_originating_url() {
  _forge_parse_originating_url
}

# --- Token handling ---

_forge_mask_token() {
  if [[ -n "${GITHUB_ACTIONS:-}" && -n "${GH_TOKEN:-}" ]]; then
    _gha_mask "${GH_TOKEN}"
  fi
}
forge_mask_token() {
  _forge_mask_token
}

_forge_require_token() {
  : "${GH_TOKEN:?GH_TOKEN is required}"
}
forge_require_token() {
  _forge_require_token
}

# --- Comment limits ---

_forge_get_comment_max_len() {
  echo "65000"
}
forge_get_comment_max_len() {
  _forge_get_comment_max_len
}

# --- Comments ---

_forge_post_comment() {
  local repo="$1" number="$2" body="$3"
  jq -nc --arg body "${body}" '{body: $body}' | gh api \
    "repos/${repo}/issues/${number}/comments" \
    --input - 2>&1
}
forge_post_comment() {
  _forge_post_comment "$@"
}
# END bundled: lib/github-retro-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-retro-ops.lib.sh
# shellcheck shell=bash
# gitlab-retro-ops.lib.sh — GitLab forge operations for retro scripts.
#
# Bundled into pre-retro.sh and post-retro.sh via retro-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected globals (set by forge_parse_originating_url):
#   GITLAB_HOST             — API host (e.g., "gitlab.com")
#   ORIGINATING_REPO        — plain project path (e.g., "group/project")
#   ORIGINATING_NUMBER      — issue IID or MR IID
#   ORIGINATING_RESOURCE    — "issues" or "merge_requests"
#
# Expected env vars:
#   ORIGINATING_URL — HTML URL of the originating MR or issue
#   GITLAB_TOKEN    — GitLab personal/project access token

[[ -n "${GITLAB_RETRO_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_RETRO_OPS_SH_LOADED=1

# shellcheck source=gitlab-host-validation.lib.sh
# BEGIN bundled: lib/gitlab-host-validation.lib.sh
# shellcheck shell=bash
# gitlab-host-validation.lib.sh — Shared host validation for GitLab ops.
#
# Validates a hostname against CI_SERVER_HOST, a GitLab CI predefined
# variable set automatically by the runner.
#
# Fails closed: rejects when CI_SERVER_HOST is not set.
#
# Also derives the trusted origin (scheme, host, and optional port) from
# CI_SERVER_URL so self-managed instances on non-default HTTPS ports work.
#
# Sourced by all gitlab-*-ops.lib.sh files and inlined by the bundler.

[[ -n "${GITLAB_HOST_VALIDATION_SH_LOADED:-}" ]] && return 0
GITLAB_HOST_VALIDATION_SH_LOADED=1

if ! declare -F _gha_sanitize >/dev/null 2>&1; then
  _gha_sanitize() {
    printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'
  }
fi

_validate_gitlab_host() {
  local host="$1"
  if [[ -z "${CI_SERVER_HOST:-}" ]]; then
    echo "ERROR: CI_SERVER_HOST is not set (set by GitLab CI runner)" >&2
    return 1
  fi
  if [[ ! "${CI_SERVER_HOST}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "ERROR: CI_SERVER_HOST contains invalid characters" >&2
    return 1
  fi
  if [[ "${host,,}" != "${CI_SERVER_HOST,,}" ]]; then
    echo "ERROR: GitLab host '$(_gha_sanitize "${host}")' does not match CI_SERVER_HOST" >&2
    return 1
  fi
}

# Prints the trusted GitLab origin (https://host[:port]) for API requests
# and generated links. Derived from CI_SERVER_URL, a GitLab CI predefined
# variable that carries any non-default port; falls back to
# https://${CI_SERVER_HOST} when CI_SERVER_URL is unset. Fails closed when
# the origin is not HTTPS or its host does not match CI_SERVER_HOST.
_gitlab_trusted_origin() {
  _validate_gitlab_host "${CI_SERVER_HOST:-}" || return 1
  local origin="${CI_SERVER_URL:-https://${CI_SERVER_HOST}}"
  if [[ ! "${origin}" =~ ^https://([a-zA-Z0-9._-]+)(:[0-9]+)?$ ]]; then
    echo "ERROR: CI_SERVER_URL is not an HTTPS origin (https://host[:port]): $(_gha_sanitize "${origin}")" >&2
    return 1
  fi
  local host="${BASH_REMATCH[1]}"
  _validate_gitlab_host "${host}" || return 1
  printf '%s\n' "${origin}"
}

# Validates an origin (https://host[:port]) parsed from an untrusted URL
# against the trusted CI server origin. Scheme, host, and port must all
# match: a URL without a port only matches a trusted origin without one.
_validate_gitlab_origin() {
  local origin="$1" trusted
  trusted=$(_gitlab_trusted_origin) || return 1
  if [[ "${origin,,}" != "${trusted,,}" ]]; then
    echo "ERROR: GitLab origin '$(_gha_sanitize "${origin}")' does not match CI server origin '$(_gha_sanitize "${trusted}")'" >&2
    return 1
  fi
}
# END bundled: lib/gitlab-host-validation.lib.sh

_gitlab_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  if [[ -z "${GITLAB_HOST:-}" ]]; then
    echo "ERROR: GITLAB_HOST is not set — call forge_parse_originating_url first" >&2
    return 1
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --request "${method}" \
    "https://${GITLAB_HOST}/api/v4${endpoint}" \
    "$@"
}

# --- URL handling ---

_forge_validate_originating_url() {
  if [[ ! "${ORIGINATING_URL}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+){2,}/-/(issues|work_items|merge_requests)/[0-9]+$ ]]; then
    echo "ERROR: ORIGINATING_URL does not match expected GitLab pattern: $(_gha_sanitize "${ORIGINATING_URL}")" >&2
    return 1
  fi
  local host
  host=$(echo "${ORIGINATING_URL}" | sed -E 's#^https://([^/:]+)/.*#\1#')
  _validate_gitlab_host "${host}" || return 1
}
forge_validate_originating_url() {
  _forge_validate_originating_url
}

_forge_parse_originating_url() {
  # Extract host, project path, resource type, and number from URL.
  # e.g., https://gitlab.com/group/subgroup/project/-/issues/42
  # e.g., https://gitlab.com/group/subgroup/project/-/work_items/42
  # e.g., https://gitlab.com/group/project/-/merge_requests/10
  # shellcheck disable=SC2034 # GITLAB_HOST consumed by _gitlab_api and callers
  GITLAB_HOST=$(echo "${ORIGINATING_URL}" | sed -E 's#^https://([^/:]+)/.*#\1#')
  # shellcheck disable=SC2034 # ORIGINATING_REPO consumed by callers after function returns
  ORIGINATING_REPO=$(echo "${ORIGINATING_URL}" | sed -E 's#^https://[^/]+/(.+)/-/(issues|work_items|merge_requests)/[0-9]+$#\1#')
  # shellcheck disable=SC2034 # ORIGINATING_NUMBER consumed by callers after function returns
  ORIGINATING_NUMBER=$(basename "${ORIGINATING_URL}")
  # Detect resource type: issues or merge_requests. Work item URLs are
  # issues and use the issues notes endpoint.
  if [[ "${ORIGINATING_URL}" == *"/-/merge_requests/"* ]]; then
    # shellcheck disable=SC2034 # ORIGINATING_RESOURCE consumed by forge_post_comment
    ORIGINATING_RESOURCE="merge_requests"
  else
    # shellcheck disable=SC2034 # ORIGINATING_RESOURCE consumed by forge_post_comment
    ORIGINATING_RESOURCE="issues"
  fi
}
forge_parse_originating_url() {
  _forge_parse_originating_url
}

# --- Token handling ---

_forge_mask_token() {
  # ::add-mask:: is GHA-only; on non-GHA runners the echo would leak the token.
  if [[ -n "${GITHUB_ACTIONS:-}" && -n "${GITLAB_TOKEN:-}" ]]; then
    _gha_mask "${GITLAB_TOKEN}"
  fi
}
forge_mask_token() {
  _forge_mask_token
}

_forge_require_token() {
  : "${GITLAB_TOKEN:?GITLAB_TOKEN is required}"
}
forge_require_token() {
  _forge_require_token
}

# --- Comment limits ---

_forge_get_comment_max_len() {
  echo "1000000"
}
forge_get_comment_max_len() {
  _forge_get_comment_max_len
}

# --- Comments ---

# Requires ORIGINATING_RESOURCE (set by forge_parse_originating_url) to
# resolve the correct GitLab notes endpoint (merge_requests vs issues).
_forge_post_comment() {
  : "${ORIGINATING_RESOURCE:?forge_parse_originating_url must be called before forge_post_comment}"
  local repo="$1" number="$2" body="$3"
  local repo_encoded body_file rc=0
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  body_file=$(mktemp)
  printf '%s' "${body}" > "${body_file}"
  _gitlab_api POST "/projects/${repo_encoded}/${ORIGINATING_RESOURCE}/${number}/notes" \
    --data-urlencode "body@${body_file}" 2>&1 || rc=$?
  rm -f "${body_file}"
  return "${rc}"
}
forge_post_comment() {
  _forge_post_comment "$@"
}
# END bundled: lib/gitlab-retro-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — set FULLSEND_FORGE to github or gitlab" >&2
    exit 1
    ;;
esac

FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE}}"

# shellcheck source=issues-cli.lib.sh
# BEGIN bundled: lib/issues-cli.lib.sh
# shellcheck shell=bash
# issues-cli.lib.sh — Issue reads, duplicate search, creation, label and
# component changes through the fullsend CLI.
#
# Bundled into the triage and retro scripts. The `fullsend issues create`,
# `add-label` and `remove-label` commands check the destination against the
# effective allowed_targets policy at the point of the write: a
# connections.<name> entry or the legacy tracker.<provider> block, layered
# over config.base.yaml. The scripts do not read that policy themselves.
#
# A destination the policy or the tracker refuses exits with
# ISSUES_CLI_DENIED_RC (12). `add-label --only-if-exists` exits with
# ISSUES_CLI_SKIPPED_RC (13) when the tracker does not know the label and
# leaves the issue unchanged. Otherwise `add-label` creates a missing label,
# with --color and --description when given; an existing label's metadata
# is never changed. The component commands (`list-components`,
# `add-component`, `remove-component`) exit with ISSUES_CLI_UNSUPPORTED_RC
# (14) on a tracker without components (GitHub, GitLab) and send no
# request. `find-duplicates` exits with ISSUES_CLI_INCOMPLETE_RC (15) when it
# found no match but could not finish the search, so the absence of a match
# proves nothing. Every other failure (validation, credentials, API,
# transport) exits with status 1.
#
# Expected globals:
#   FULLSEND_TRACKER       — github, gitlab, or jira
#   ISSUES_CLI_SOURCE_REPO — GitHub/GitLab repository the run is for. The CLI
#                            always allows its source repository, which it
#                            reads from GITHUB_REPOSITORY or CI_PROJECT_PATH.
#                            Agent jobs run in the .fullsend config
#                            repository, so those name that repository; each
#                            call sets them to this value instead.
#
# Optional env vars:
#   FULLSEND_DIR           — .fullsend directory holding config.yaml
#   JIRA_TOKEN, JIRA_USER_EMAIL — Jira credentials (see jira-auth.lib.sh)

[[ -n "${ISSUES_CLI_SH_LOADED:-}" ]] && return 0
ISSUES_CLI_SH_LOADED=1

# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_DENIED_RC=12
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_SKIPPED_RC=13
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_UNSUPPORTED_RC=14
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_INCOMPLETE_RC=15

# Print the directory to pass as --fullsend-dir: FULLSEND_DIR when set,
# otherwise the config checkout in the CI workspace (the workspace itself for
# an org config repository, its .fullsend/ directory for a per-repo config).
# Prints nothing when no config is found; the CLI then allows only the source
# repository.
issues_cli_fullsend_dir() {
  if [[ -n "${FULLSEND_DIR:-}" ]]; then
    printf '%s\n' "${FULLSEND_DIR}"
    return 0
  fi
  local workspace="${GITHUB_WORKSPACE:-${CI_PROJECT_DIR:-/tmp}}" dir
  for dir in "${workspace}" "${workspace}/.fullsend"; do
    if [[ -f "${dir}/config.yaml" || -f "${dir}/config.base.yaml" ]]; then
      printf '%s\n' "${dir}"
      return 0
    fi
  done
}

# issues_cli SUBCOMMAND [ARGS...] — run `fullsend issues SUBCOMMAND` against
# FULLSEND_TRACKER and return its exit status. Tokens come from the
# environment (GH_TOKEN, GITLAB_TOKEN, or the Jira credentials), never argv.
issues_cli() {
  local subcommand="$1"
  shift
  local args=(issues "${subcommand}" --tracker "${FULLSEND_TRACKER}" "$@")
  local dir
  dir=$(issues_cli_fullsend_dir)
  if [[ -n "${dir}" ]]; then
    args+=(--fullsend-dir "${dir}")
  fi
  case "${FULLSEND_TRACKER}" in
    jira)
      jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" "${args[@]}"
      ;;
    github)
      GITHUB_REPOSITORY="${ISSUES_CLI_SOURCE_REPO:-${GITHUB_REPOSITORY:-}}" fullsend "${args[@]}"
      ;;
    gitlab)
      CI_PROJECT_PATH="${ISSUES_CLI_SOURCE_REPO:-${CI_PROJECT_PATH:-}}" fullsend "${args[@]}"
      ;;
    *)
      echo "ERROR: issues_cli: unsupported tracker '${FULLSEND_TRACKER}'" >&2
      return 1
      ;;
  esac
}
# END bundled: lib/issues-cli.lib.sh

# --- Issues (GitHub/GitLab; jira-retro-ops.lib.sh replaces both) ---

# forge_create_issue REPO TITLE BODY — create an issue in REPO through the
# fullsend CLI and print its URL. Labels are applied afterwards with
# tracker_apply_labels. Returns ISSUES_CLI_DENIED_RC when allowed_targets or
# the forge refuses the destination, non-zero otherwise on failure; the
# CLI's error goes to stderr.
forge_create_issue() {
  local repo="$1" title="$2" body="$3" response url rc=0
  response=$(printf '%s' "${body}" | issues_cli create --project "${repo}" \
    --title "${title}" --body -) || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    return "${rc}"
  fi
  url=$(jq -r '.url // empty' <<<"${response}" 2>/dev/null || true)
  if [[ -z "${url}" ]]; then
    echo "ERROR: fullsend issues create returned no issue URL for ${repo}" >&2
    return 1
  fi
  printf '%s\n' "${url}"
}

# tracker_apply_labels ISSUE_URL LABEL REPO — add LABEL to the issue this run
# just created in REPO. A label missing from REPO is created with its
# dispatch description and color. Applied after the create so the label
# event starts triage. The issue number is the last path segment of the URL
# the CLI returned; REPO is the create's destination, not a value parsed
# from the URL.
tracker_apply_labels() {
  local url="$1" label="$2" repo="$3" number
  number="${url##*/}"
  if [[ ! "${number}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: tracker_apply_labels: cannot read an issue number from '$(_gha_sanitize "${url}")'" >&2
    return 1
  fi
  issues_cli add-label --project "${repo}" --number "${number}" --label "${label}" \
    --description "Triggers triage agent dispatch" --color "0E8A16" > /dev/null
}

case "${FULLSEND_TRACKER}" in
  "${FULLSEND_FORGE}") ;;
  jira)
# BEGIN bundled: lib/jira-retro-ops.lib.sh
# shellcheck shell=bash
# jira-retro-ops.lib.sh — Jira Cloud tracker operations for retro scripts.
#
# Bundled into pre-retro.sh and post-retro.sh via retro-ops.lib.sh, which
# sources this file AFTER the GitHub/GitLab forge library when
# FULLSEND_TRACKER=jira.
#
# Allows retro to run against Jira-originated work items and/or GitHub PRs
# or GitLab MRs associated with Jira work, filing proposal issues into
# an operator-configured Jira project (RETRO_JIRA_PROJECT) with idempotency
# protection and summary comments.
#
# All writes happen host-side in post-retro.sh with operator-provided
# credentials; the sandbox never receives the Jira token.
#
# Jira Cloud only. The Jira site is not an environment setting: fullsend's
# resolved configuration (the connection under FULLSEND_DIR) selects it, and
# every issue URL this file prints is the one the CLI returned.
#
# Expected env vars:
#   JIRA_TOKEN             — Jira API token. Or, instead of it:
#   FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET — OAuth client
#                            credentials, mutually exclusive with JIRA_TOKEN
#   FULLSEND_DIR           — .fullsend directory whose config.yaml holds the
#                            Jira connection, for fullsend issues shell-outs
#   RETRO_JIRA_PROJECT     — Jira project key for proposal issues (e.g. "PROJ")
#
# A Jira-originated run is one whose ORIGINATING_URL is not a GitHub or GitLab
# URL (FULLSEND_TRACKER=jira): the URL is the Jira issue's browse URL. This file
# does not parse it or check its host. It is passed whole to
# `fullsend issues get --from-url` and `post-comment --from-url`, and the CLI
# resolves the issue and refuses a URL that is not on the instance configured
# under FULLSEND_DIR.
#
# Optional env vars:
#   JIRA_USER_EMAIL      — bot-user email. When set, requests use Basic
#                            auth with email and token; when unset or empty,
#                            Bearer auth with a service-account token.
#   RETRO_JIRA_ISSUE_TYPE  — issue type name for created issues (default: "Task")
#   RETRO_JIRA_LABELS      — comma-separated allowlist of labels that retro may
#                            apply to Jira issues (default: "fs:triage:ready").
#                            Labels are added by an issue update, which Jira
#                            checks against the issue edit screen, so an issue
#                            type whose edit screen has no Labels field gets no
#                            labels and a warning.
#   RETRO_JIRA_MAX_PAGES   — bound on the duplicate search, in pages of 100
#                            candidates (default: 50; the CLI reads at most
#                            10,000)
#   RETRO_MODE             — "all" (default), "summary_only", or "issues_only"
#   RETRO_JIRA_CONTEXT_FILE — absolute host path the pre-script writes the
#                            originating Jira issue context to. Required for a
#                            Jira-originated run: harness/retro.yaml mounts
#                            exactly this path into the sandbox (host_files
#                            src), and a ${VAR}-expanded src is the only form
#                            fullsend accepts when the harness is loaded from a
#                            URL or used as a `base:`.
#   RETRO_JIRA_CONTEXT_MAX_BYTES — byte cap for the context file; the oldest
#                            comments are dropped first (default: 262144)
#   RETRO_JIRA_CONTEXT_MAX_PAGES — comments kept in the context file, in pages
#                            of 100; the oldest beyond it are dropped
#                            (default: 10; the CLI reads at most 10,000)
#   RETRO_JIRA_CONTEXT_COMMENT_CHARS — per-comment character cap in the
#                            context file (default: 4000)
#   RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS — description character cap in the
#                            context file (default: 20000)
#
# Every Jira read and write is a `fullsend issues` command (get,
# find-duplicates, create, add-label, post-comment). This file makes no Jira
# REST call and reads no Jira configuration: the CLI takes the site, the API
# gateway and the allowed_targets policy from connections.jira (or the legacy
# tracker.jira) under FULLSEND_DIR, discovers the cloud ID, and mints a
# client-credentials token itself. It needs a fullsend build that includes
# `issues find-duplicates`, the bounded `issues get` (fullsend#10187, merged
# in fullsend#10248) and `--from-url` on `issues get` and `issues post-comment`
# (fullsend#10442); _retro_jira_cli_supports refuses an older CLI before the
# first call, and retro never falls back to a key-based call that would skip
# the CLI's instance check.

[[ -n "${JIRA_RETRO_OPS_SH_LOADED:-}" ]] && return 0
JIRA_RETRO_OPS_SH_LOADED=1

RETRO_JIRA_PROJECT="${RETRO_JIRA_PROJECT:-}"
RETRO_MODE="${RETRO_MODE:-all}"
if [[ "${RETRO_MODE}" != "summary_only" ]]; then
  : "${RETRO_JIRA_PROJECT:?RETRO_JIRA_PROJECT must be set}"
fi

# shellcheck source=jira-auth.lib.sh
# BEGIN bundled: lib/jira-auth.lib.sh
# shellcheck shell=bash
# jira-auth.lib.sh — Jira credential-mode selection for host-side scripts.
#
# Shared by the Jira triage and scribe ops libraries and post-code.sh, and
# bundled into each script that sources it. Three credential modes
# (fullsend#9007, agents#1926):
#
#   token + email      — bot user: Basic auth with email:token
#   token only         — service account: Bearer auth with the token
#   client credentials — service account OAuth 2.0 client credentials
#                        (FULLSEND_JIRA_CLIENT_ID and
#                        FULLSEND_JIRA_CLIENT_SECRET): REST calls use a
#                        Bearer access token minted on the runner, and the
#                        fullsend CLI gets the client credentials and mints
#                        for itself
#
# An email that is empty or only whitespace counts as absent. A harness
# that maps an unset FULLSEND_JIRA_EMAIL to JIRA_USER_EMAIL yields an empty
# string, and that must select Bearer, never an empty-user Basic header.
#
# Every helper takes the token and email as arguments, so callers that
# withhold the credentials from their environment can pass saved copies.
# jira_auth_select chooses the mode once; until it is called, the helpers
# use the token and email they are given (the token modes).
#
# The client secret is kept in shell variables only. It never reaches a
# command line, a file, the output, or an xtrace line: jira_auth_select
# takes the names of the client ID and secret variables and reads them
# with xtrace off, jq builds the token request body from its environment
# and sends it to curl on stdin, and a failed request reports its HTTP
# status, never the response body.

[[ -n "${JIRA_AUTH_SH_LOADED:-}" ]] && return 0
JIRA_AUTH_SH_LOADED=1

# Emit a GitHub Actions masking command for a secret. Defined here rather
# than in a caller's library so every bundle that sources Jira auth can mask
# a minted token, whatever the agent. Percent signs, CR and LF are escaped
# because an unescaped line break would end the workflow command.
_jira_auth_gha_mask() {
  local value="$1"
  value="${value//%/%25}"
  value="${value//$'\r'/%0D}"
  value="${value//$'\n'/%0A}"
  printf '::add-mask::%s\n' "${value}"
}

# Selected mode: "token", "client", or "none". Empty until jira_auth_select.
JIRA_AUTH_MODE=""
_JIRA_AUTH_CLIENT_ID=""
_JIRA_AUTH_CLIENT_SECRET=""
_JIRA_AUTH_ACCESS_TOKEN=""
_JIRA_AUTH_EXPIRES_AT=0

# Print the argument with surrounding whitespace removed.
_jira_auth_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

# Print the email with surrounding whitespace removed. Empty output means
# no email, which selects Bearer auth.
#
# Usage: jira_auth_email <email>
jira_auth_email() {
  local email="$1"
  email="${email#"${email%%[![:space:]]*}"}"
  email="${email%"${email##*[![:space:]]}"}"
  printf '%s' "${email}"
}

# Select the credential mode and set JIRA_AUTH_MODE:
#   token  — a token is set (the email decides Basic or Bearer per call)
#   client — the client ID and secret are both set and no token is
#   none   — nothing is set
# The client ID and secret are passed as variable names, never values, so
# a traced call line shows only the names; they are read with xtrace off.
# Fails, naming the variables but never their values, when a token and
# client credentials are both set, only one client variable is, or a name
# is not a shell identifier. Values are trimmed, so one that is only
# whitespace counts as unset.
#
# Usage: jira_auth_select <token> <client-id-var> <client-secret-var>
jira_auth_select() {
  local _jas_xtrace=0 _jas_rc=0
  if [[ $- == *x* ]]; then
    _jas_xtrace=1
    set +x
  fi
  _jira_auth_select_now "$@" || _jas_rc=$?
  if [[ "${_jas_xtrace}" -eq 1 ]]; then
    set -x
  fi
  return "${_jas_rc}"
}

# Locals use a _jas_ prefix, and such names are refused, so the indirect
# reads see the caller's variables, not these.
_jira_auth_select_now() {
  local _jas_name
  for _jas_name in "$2" "$3"; do
    if [[ ! "${_jas_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ || "${_jas_name}" == _jas_* ]]; then
      echo "ERROR: jira_auth_select needs the names of the client ID and secret variables" >&2
      return 1
    fi
  done
  local _jas_token _jas_id _jas_secret
  _jas_token="$(_jira_auth_trim "$1")"
  _jas_id="$(_jira_auth_trim "${!2:-}")"
  _jas_secret="$(_jira_auth_trim "${!3:-}")"
  if [[ -n "${_jas_token}" && ( -n "${_jas_id}" || -n "${_jas_secret}" ) ]]; then
    echo "ERROR: set either FULLSEND_JIRA_TOKEN (JIRA_TOKEN) or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET, not both" >&2
    return 1
  fi
  if [[ -n "${_jas_id}" && -z "${_jas_secret}" ]] || [[ -z "${_jas_id}" && -n "${_jas_secret}" ]]; then
    echo "ERROR: FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET must be set together" >&2
    return 1
  fi
  _JIRA_AUTH_ACCESS_TOKEN=""
  _JIRA_AUTH_EXPIRES_AT=0
  if [[ -n "${_jas_token}" ]]; then
    JIRA_AUTH_MODE="token"
  elif [[ -n "${_jas_id}" ]]; then
    JIRA_AUTH_MODE="client"
    _JIRA_AUTH_CLIENT_ID="${_jas_id}"
    _JIRA_AUTH_CLIENT_SECRET="${_jas_secret}"
  else
    JIRA_AUTH_MODE="none"
  fi
}

# In client-credentials mode, fail unless JIRA_API_URL is set. A minted
# access token works only through the Atlassian API gateway
# (https://api.atlassian.com/ex/jira/<cloudId>); the site URL in
# JIRA_BASE_URL rejects it, so there is no fallback.
#
# Usage: jira_auth_require_api_url
jira_auth_require_api_url() {
  if [[ "${JIRA_AUTH_MODE}" == "client" && -z "${JIRA_API_URL:-}" ]]; then
    echo "ERROR: JIRA_API_URL (the Atlassian API gateway URL) must be set when FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET are used; JIRA_BASE_URL does not accept their access tokens" >&2
    return 1
  fi
}

# In client-credentials mode, make sure a usable access token is held:
# mint one when there is none or it expires within 5 minutes. A no-op in
# the other modes. The token is kept in a shell variable only and masked
# before anything else is printed. Mint once in the script's own shell,
# with stdout not redirected, so the mask line reaches the log and later
# calls, including those in command substitutions, reuse the token.
#
# Usage: jira_auth_mint
jira_auth_mint() {
  [[ "${JIRA_AUTH_MODE}" == "client" ]] || return 0
  local now
  now="$(date +%s)"
  if [[ -n "${_JIRA_AUTH_ACCESS_TOKEN}" ]] && (( now < _JIRA_AUTH_EXPIRES_AT - 300 )); then
    return 0
  fi
  local xtrace=0 rc=0
  if [[ $- == *x* ]]; then
    xtrace=1
    set +x
  fi
  _jira_auth_mint_now "${now}" || rc=$?
  if [[ "${xtrace}" -eq 1 ]]; then
    set -x
  fi
  return "${rc}"
}

# Request an access token the way fullsend does
# (internal/forge/jira/oauth.go). Called by jira_auth_mint with xtrace off.
# jq builds the body from the trimmed ID and secret in its environment and
# curl reads it on stdin; curl -q ignores curl config files.
_jira_auth_mint_now() {
  local now="$1"
  local raw rc=0
  raw="$(_JIRA_AUTH_ID="${_JIRA_AUTH_CLIENT_ID}" \
    _JIRA_AUTH_SECRET="${_JIRA_AUTH_CLIENT_SECRET}" \
    jq -cn '{grant_type: "client_credentials", client_id: env._JIRA_AUTH_ID, client_secret: env._JIRA_AUTH_SECRET}' \
    | curl -q --proto =https --silent --connect-timeout 10 --max-time 30 \
      --header "Content-Type: application/json" \
      --data @- \
      --write-out '\n%{http_code}' \
      "https://auth.atlassian.com/oauth/token" 2>/dev/null)" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    echo "ERROR: Jira OAuth token request failed (curl exit ${rc})" >&2
    return 1
  fi
  local http_code="${raw##*$'\n'}"
  local body="${raw%$'\n'*}"
  [[ "${http_code}" =~ ^[0-9]{3}$ ]] || http_code="unknown"
  if [[ "${http_code}" != 2?? ]]; then
    echo "ERROR: Jira OAuth token request failed (HTTP ${http_code})" >&2
    return 1
  fi
  local token expires_in
  token="$(printf '%s' "${body}" | jq -r '.access_token // empty' 2>/dev/null)" || token=""
  expires_in="$(printf '%s' "${body}" | jq -r '.expires_in // empty' 2>/dev/null)" || expires_in=""
  # Atlassian access tokens are JWTs. Anything outside this charset could
  # break or inject into the workflow command, so it is refused unprinted.
  if [[ ! "${token}" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    echo "ERROR: Jira OAuth token response has no usable access_token" >&2
    return 1
  fi
  # ::add-mask:: is a GitHub Actions workflow command. On any other runner
  # the line is ordinary log output and would print the token, so the mask
  # is emitted only when GITHUB_ACTIONS is "true".
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    # In the script's own shell the mask goes to stdout. In a subshell, such
    # as a command substitution, stdout may be captured, so it goes to the
    # main shell's current stdout through /proc when that is a pipe or a
    # terminal (the runner log), else to stderr. A file or /dev/null there
    # means the caller redirected stdout around the call.
    local main_out="/proc/$$/fd/1"
    if (( BASH_SUBSHELL == 0 )); then
      _jira_auth_gha_mask "${token}"
    elif [[ -w "${main_out}" ]] && [[ -p "${main_out}" || -c "${main_out}" ]] \
      && ! [[ "${main_out}" -ef /dev/null ]]; then
      _jira_auth_gha_mask "${token}" >> "${main_out}"
    else
      _jira_auth_gha_mask "${token}" >&2
    fi
  fi
  [[ "${expires_in}" =~ ^[0-9]+$ ]] || expires_in=3600
  _JIRA_AUTH_ACCESS_TOKEN="${token}"
  _JIRA_AUTH_EXPIRES_AT=$((now + expires_in))
}

# Run curl with the Authorization for the selected mode, followed by the
# caller's arguments. In client-credentials mode the token and email
# arguments are ignored and the minted access token is sent as Bearer.
# Otherwise fails without calling curl when the token is empty.
#
# Usage: jira_auth_curl <token> <email> [curl args...]
jira_auth_curl() {
  local token="$1"
  local email
  email="$(jira_auth_email "$2")"
  shift 2
  if [[ "${JIRA_AUTH_MODE}" == "client" ]]; then
    jira_auth_mint || return 1
    curl --oauth2-bearer "${_JIRA_AUTH_ACCESS_TOKEN}" "$@"
    return
  fi
  if [[ -z "${token}" ]]; then
    echo "ERROR: Jira token is empty" >&2
    return 1
  fi
  if [[ -n "${email}" ]]; then
    curl --user "${email}:${token}" "$@"
  else
    curl --oauth2-bearer "${token}" "$@"
  fi
}

# Run the fullsend CLI with the Jira credentials it reads from its
# environment: FULLSEND_JIRA_TOKEN always, FULLSEND_JIRA_EMAIL only for a
# bot user. In Bearer mode an inherited FULLSEND_JIRA_EMAIL is removed, so
# the CLI cannot pick Basic auth. In client-credentials mode the CLI gets
# FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET, with
# FULLSEND_JIRA_TOKEN and FULLSEND_JIRA_EMAIL removed, and mints for
# itself, with xtrace off. The values go through the environment, never
# the command line.
#
# Usage: jira_auth_fullsend <fullsend-bin> <token> <email> [cli args...]
jira_auth_fullsend() {
  local bin="$1"
  local token="$2"
  local email
  email="$(jira_auth_email "$3")"
  shift 3
  if [[ "${JIRA_AUTH_MODE}" == "client" ]]; then
    local xtrace=0 rc=0
    if [[ $- == *x* ]]; then
      xtrace=1
      set +x
    fi
    (
      unset FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL
      FULLSEND_JIRA_CLIENT_ID="${_JIRA_AUTH_CLIENT_ID}" \
        FULLSEND_JIRA_CLIENT_SECRET="${_JIRA_AUTH_CLIENT_SECRET}" "${bin}" "$@"
    ) || rc=$?
    if [[ "${xtrace}" -eq 1 ]]; then
      set -x
    fi
    return "${rc}"
  fi
  if [[ -z "${token}" ]]; then
    echo "ERROR: Jira token is empty" >&2
    return 1
  fi
  if [[ -n "${email}" ]]; then
    FULLSEND_JIRA_TOKEN="${token}" FULLSEND_JIRA_EMAIL="${email}" "${bin}" "$@"
  else
    (
      unset FULLSEND_JIRA_EMAIL
      FULLSEND_JIRA_TOKEN="${token}" "${bin}" "$@"
    )
  fi
}
# END bundled: lib/jira-auth.lib.sh

# Credentials are expanded into the CLI's environment below. Turn xtrace
# off around those expansions so `bash -x` / `set -x` never writes the token
# to the trace, then restore the caller's setting.
_RETRO_JIRA_XTRACE=0
_retro_jira_xtrace_off() {
  _RETRO_JIRA_XTRACE=0
  if [[ $- == *x* ]]; then
    _RETRO_JIRA_XTRACE=1
    set +x
  fi
}
_retro_jira_xtrace_restore() {
  if [[ "${_RETRO_JIRA_XTRACE}" -eq 1 ]]; then
    set -x
  fi
}

_retro_jira_select_rc=0
_retro_jira_xtrace_off
jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || _retro_jira_select_rc=$?
_retro_jira_xtrace_restore
if [[ "${_retro_jira_select_rc}" -ne 0 ]]; then
  exit 1
fi

if [[ "${RETRO_MODE}" != "summary_only" && "${JIRA_AUTH_MODE}" == "none" ]]; then
  echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
  exit 1
fi
# Client credentials go to the CLI, which mints its own access token and
# sends it through the configured Atlassian API gateway.

if [[ "${RETRO_MODE}" != "summary_only" ]]; then
  [[ -n "${FULLSEND_DIR:-}" ]] || {
    echo "ERROR: FULLSEND_DIR must be set when FULLSEND_TRACKER=jira" >&2
    exit 1
  }
fi

if [[ -n "${RETRO_JIRA_PROJECT}" && ! "${RETRO_JIRA_PROJECT}" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
  echo "ERROR: RETRO_JIRA_PROJECT must be a Jira project key (e.g. PROJ)" >&2
  exit 1
fi

RETRO_JIRA_ISSUE_TYPE="${RETRO_JIRA_ISSUE_TYPE:-Task}"
RETRO_JIRA_LABELS="${RETRO_JIRA_LABELS-fs:triage:ready}"
RETRO_JIRA_LABELS_CONFIGURED="${RETRO_JIRA_LABELS}"
if [[ -z "${RETRO_JIRA_LABELS}" ]]; then
  echo "INFO: RETRO_JIRA_LABELS is empty — Jira issues will be created without labels" >&2
fi
RETRO_JIRA_MAX_PAGES="${RETRO_JIRA_MAX_PAGES:-50}"
# Used as an arithmetic bound, so anything outside a plain positive integer is
# refused: 0 would make every duplicate search incomplete, and bash arithmetic
# would evaluate the contents of the value.
if [[ ! "${RETRO_JIRA_MAX_PAGES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_MAX_PAGES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_MAX_PAGES}"))" >&2
  exit 1
fi

# --- fullsend CLI ---

# The CLI reads at most 10,000 comments (Jira's listing cap) and accepts at
# most 10,000 duplicate-search candidates, so the page-based settings are
# translated into item counts no larger than that.
RETRO_JIRA_CLI_MAX_ITEMS=10000

# Print $1 pages of 100 items, capped at RETRO_JIRA_CLI_MAX_ITEMS. $1 is a
# validated positive integer; a long value is capped before the arithmetic so
# it cannot overflow.
_retro_jira_pages_to_items() {
  local pages="$1"
  if [[ ${#pages} -gt 3 ]] || (( pages * 100 > RETRO_JIRA_CLI_MAX_ITEMS )); then
    printf '%s' "${RETRO_JIRA_CLI_MAX_ITEMS}"
  else
    printf '%s' "$((pages * 100))"
  fi
}

# _retro_jira_cli_supports SUBCOMMAND FLAG... — succeed when the installed
# CLI documents `fullsend issues SUBCOMMAND` and every FLAG. Cobra prints
# "Usage:" and the command path on separate lines, and prints the parent's
# help for an unknown subcommand, so the command path itself must appear.
# Run before the first use so an older CLI fails with an upgrade message
# instead of an unknown-command or unknown-flag error on every call.
_retro_jira_cli_supports() {
  local subcommand="$1" help_text flag
  shift
  help_text=$(fullsend issues "${subcommand}" --help 2>&1) || return 1
  [[ "${help_text}" == *"fullsend issues ${subcommand}"* ]] || return 1
  for flag in "$@"; do
    [[ "${help_text}" == *"${flag}"* ]] || return 1
  done
}

# --- Originating-issue context for the sandbox ---
#
# A Jira-originated retro runs in a sandbox with no route to Atlassian and no
# Jira credential, so pre-retro fetches the originating issue and its comments
# here, on the host, and the harness mounts the result into the sandbox
# (harness/retro.yaml host_files -> /sandbox/workspace/jira-origin.json, read
# by the agent as RETRO_JIRA_CONTEXT). Nothing in the sandbox talks to Jira.
#
# The path is the runner's, not a default: harness/retro.yaml declares it as
# the host_files src, so the path written here and the path mounted there must
# be the same value. pre-retro refuses a Jira-originated run without it.
RETRO_JIRA_CONTEXT_FILE="${RETRO_JIRA_CONTEXT_FILE:-}"
RETRO_JIRA_CONTEXT_MAX_BYTES="${RETRO_JIRA_CONTEXT_MAX_BYTES:-262144}"
RETRO_JIRA_CONTEXT_MAX_PAGES="${RETRO_JIRA_CONTEXT_MAX_PAGES:-10}"
RETRO_JIRA_CONTEXT_COMMENT_CHARS="${RETRO_JIRA_CONTEXT_COMMENT_CHARS:-4000}"
RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS="${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS:-20000}"
# Used as arithmetic or jq bounds, so refuse anything but a positive integer,
# as RETRO_JIRA_MAX_PAGES does.
if [[ ! "${RETRO_JIRA_CONTEXT_MAX_BYTES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_MAX_BYTES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_MAX_BYTES}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_MAX_PAGES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_MAX_PAGES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_MAX_PAGES}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_COMMENT_CHARS must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}"))" >&2
  exit 1
fi

# Build the sandbox context file for the originating Jira issue from one
# `fullsend issues get` call. Prints the path written. Fails closed: the agent
# must not run a retrospective it cannot read.
#
# The CLI lists comments oldest first, keeps the newest --max-comments of
# them, clips each body and the description by characters, and converts ADF
# to Markdown. Its comments_truncated is true when any comment is missing,
# whether --max-comments dropped it or the tracker's listing cap stopped the
# read (comments_complete false), so an incomplete list is never passed to
# the agent as complete.
_retro_jira_write_context() {
  local file="${RETRO_JIRA_CONTEXT_FILE}"
  local raw_file key url tmp rc=0
  if [[ -z "${ORIGINATING_URL:-}" ]]; then
    echo "ERROR: ORIGINATING_URL is not set; it names the Jira issue to read" >&2
    return 1
  fi
  if [[ -z "${file}" ]]; then
    echo "ERROR: RETRO_JIRA_CONTEXT_FILE is not set — harness/retro.yaml mounts that path into the sandbox as RETRO_JIRA_CONTEXT" >&2
    return 1
  fi
  # The harness mounts this path as a host path, so a relative value would
  # write a file under this script's working directory and pass the -s check
  # below while the sandbox mount expands to something else, running the agent
  # without its context. Docs and the overlay example require an absolute path.
  if [[ "${file}" != /* ]]; then
    echo "ERROR: RETRO_JIRA_CONTEXT_FILE must be an absolute path (got: $(_gha_sanitize "${file}")) — harness/retro.yaml mounts it as a host path" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports get --from-url --max-comments --max-body-chars --max-comment-chars; then
    echo "ERROR: installed fullsend does not support 'issues get --from-url' with the bounded-read options (--max-comments, --max-body-chars, --max-comment-chars); upgrade to a fullsend build that includes fullsend#10442. Retro does not fall back to a key-based read, which would skip the CLI's check that the URL is on the configured Jira instance" >&2
    return 1
  fi
  # The response goes to a file, not a shell variable or argv: Linux caps a
  # single argument at 128 KiB (MAX_ARG_STRLEN), so passing a long issue to jq
  # as an argument fails with E2BIG. macOS has no such limit, so a local run
  # would not show it.
  raw_file=$(mktemp)
  _retro_jira_xtrace_off
  # --from-url hands the whole URL to the CLI, which resolves the issue and
  # refuses a URL that is not on the Jira instance configured under
  # FULLSEND_DIR (exit 12, no request sent).
  issues_cli get --from-url "${ORIGINATING_URL}" \
    --max-comments "$(_retro_jira_pages_to_items "${RETRO_JIRA_CONTEXT_MAX_PAGES}")" \
    --max-body-chars "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}" \
    --max-comment-chars "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}" > "${raw_file}" || rc=$?
  _retro_jira_xtrace_restore
  if [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]]; then
    rm -f "${raw_file}"
    echo "ERROR: the fullsend CLI refused to read ORIGINATING_URL (exit ${rc}): either the URL is not on the Jira instance configured under FULLSEND_DIR, or Jira refused the read with HTTP 403 (the Jira credential needs the Browse Projects permission in the issue's project)" >&2
    return 1
  elif [[ "${rc}" -ne 0 ]]; then
    rm -f "${raw_file}"
    echo "ERROR: fullsend issues get --from-url failed for ORIGINATING_URL (exit ${rc}); with FULLSEND_TRACKER=jira, a URL that is not a GitHub or GitLab issue, PR or MR URL is read as a Jira issue URL" >&2
    return 1
  fi
  if ! jq -e 'type == "object" and (.comments | type) == "array"
      and (.key | type) == "string" and .key != ""
      and (.url | type) == "string" and .url != ""' \
    "${raw_file}" >/dev/null 2>&1; then
    rm -f "${raw_file}"
    echo "ERROR: fullsend issues get returned a malformed response for ORIGINATING_URL (no issue key or URL)" >&2
    return 1
  fi
  # The issue's key, project and URL are the ones the CLI resolved.
  key=$(jq -r '.key' "${raw_file}")
  url=$(jq -r '.url' "${raw_file}")
  tmp=$(mktemp)
  if ! jq \
    --arg key "${key}" \
    --arg url "${url}" \
    --arg generated_by "retro pre-script (host-side fetch; the sandbox has no Jira access)" '
    def clip_marker(t): if t then "\n…(truncated)" else "" end;
    def text: if type == "string" then . else "" end;
    {
      source: "jira",
      generated_by: $generated_by,
      issue: {
        key: $key,
        url: $url,
        summary: (.title | text),
        project: (.project | text),
        issue_type: (.issue_type | text),
        status: (.status | text),
        labels: ((.labels // []) | map(select(type == "string"))),
        created: (.created_at | text),
        updated: (.updated_at | text),
        reporter: (.reporter.name? | text),
        assignee: ((.assignees // [])[0].name? | text),
        parent: (.parent.key? | text),
        links: ((.links // [])
          | map({type: (.type | text), key: (.key | text)})
          | map(select(.key != ""))),
        description: ((.body | text) + clip_marker(.body_truncated == true)),
        description_truncated: (.body_truncated == true)
      },
      comments: (.comments
        | map({
            id: (.id | text),
            author: (.author | text),
            created: (.created_at | text),
            body: ((.body | text) + clip_marker(.truncated == true))
          })),
      comments_truncated: (.comments_truncated != false)
    }' "${raw_file}" > "${tmp}"; then
    rm -f "${raw_file}" "${tmp}"
    echo "ERROR: failed to assemble the Jira context file" >&2
    return 1
  fi
  rm -f "${raw_file}"
  # Keep the file under the size cap by dropping the oldest comments first:
  # the newest discussion is what a retrospective needs most.
  while [[ "$(wc -c < "${tmp}" | tr -d '[:space:]')" -gt "${RETRO_JIRA_CONTEXT_MAX_BYTES}" ]] \
    && [[ "$(jq '.comments | length' "${tmp}")" -gt 0 ]]; do
    if ! jq '(.comments | length) as $n
      | .comments = .comments[(if $n > 4 then ($n / 4 | floor) else 1 end):]
      | .comments_truncated = true' "${tmp}" > "${tmp}.cut"; then
      rm -f "${tmp}" "${tmp}.cut"
      echo "ERROR: failed to trim the Jira context file" >&2
      return 1
    fi
    # The while condition re-reads "${tmp}": an unchecked failure to replace it
    # would leave the file over the cap and loop forever.
    if ! mv "${tmp}.cut" "${tmp}"; then
      rm -f "${tmp}" "${tmp}.cut"
      echo "ERROR: failed to rewrite the trimmed Jira context file" >&2
      return 1
    fi
  done
  chmod 600 "${tmp}"
  # The caller reads this function's return status through `if !`, which turns
  # errexit off for the whole body, so each step needs an explicit check: a
  # silent mkdir/mv failure would report success and leave the run without the
  # context file it needs.
  mkdir -p "$(dirname "${file}")" || {
    rm -f "${tmp}"
    echo "ERROR: cannot create the directory for RETRO_JIRA_CONTEXT_FILE: $(dirname "${file}")" >&2
    return 1
  }
  mv "${tmp}" "${file}" || {
    rm -f "${tmp}"
    echo "ERROR: cannot move the Jira context file into place: ${file}" >&2
    return 1
  }
  printf '%s' "${file}"
}

# Jira Cloud rejects a summary longer than 255 characters or one that contains a
# line break, and fullsend's `issues create --tracker jira` sends the title as
# in.Summary unchanged. The retro schema allows a 256-character title and does
# not forbid newlines (schemas/retro-result.schema.json), so a schema-valid
# title can fail to file. Normalize it once in post-retro, before the in-run
# title set, the duplicate search and the create, so dedupe compares the same
# value Jira stores. jq slices by code point, so a multi-byte character is never
# split.
RETRO_JIRA_SUMMARY_MAX_CHARS=255
_retro_jira_normalize_summary() {
  printf '%s' "$1" | jq -Rrs --argjson max "${RETRO_JIRA_SUMMARY_MAX_CHARS}" \
    'gsub("\\s+"; " ") | sub("^ +"; "") | sub(" +$"; "") | .[0:$max]'
}

_retro_jira_filter_labels() {
  local raw="$1"
  jq -cn \
    --arg raw "${raw}" \
    --arg allowlist "${RETRO_JIRA_LABELS_CONFIGURED}" '
    def valid_label:
      test("^[A-Za-z0-9._:/-]{1,64}$") and (contains("::") | not);
    def parse_list:
      if (type == "array") then .
      elif (type == "string") then split(",") | map(gsub("^\\s+|\\s+$"; ""))
      else [] end;
    def parse_raw:
      ($raw | try fromjson catch $raw) | parse_list;
    def parse_allowlist:
      $allowlist | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(valid_label)) |
      map(if . == "ready-for-triage" or . == "fs:triage:ready"
          then ["ready-for-triage", "fs:triage:ready"] else [.] end) | add // [];
    (parse_allowlist) as $allowed |
    [parse_raw[]?
      | select(type == "string")
      | select(valid_label)
      | select(. as $item | $allowed | index($item))
    ] | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
    # Emit one queue spelling per issue: the legacy one wins, and it takes
    # the position of the first queue entry so the cap below cannot drop the
    # only label that dispatches triage. Canonical-only input is left alone.
    | if (index("ready-for-triage") and index("fs:triage:ready"))
      then map(if . == "fs:triage:ready" then "ready-for-triage" else . end)
        | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
      else . end
    | .[0:10]
  '
}

# Each label is added by an issue update, which Jira checks against the
# issue's edit screen. The update is attempted and its outcome decides: no
# edit metadata is read first. A refused update leaves the issue filed and is
# reported with the likely fix.
_retro_jira_add_labels() {
  local key="$1" labels="$2"
  local labels_json label rc=0
  if [[ "${RETRO_JIRA_LABELS_CONFIGURED}" == "" ]]; then
    return 0
  fi
  labels_json=$(_retro_jira_filter_labels "${labels}")
  if [[ "$(printf '%s' "${labels_json}" | jq 'length')" -eq 0 ]]; then
    if [[ -n "${labels}" && -n "${RETRO_JIRA_LABELS}" ]]; then
      echo "WARNING: no requested Jira labels are allowed by RETRO_JIRA_LABELS; issue will be created without labels" >&2
    fi
    return 0
  fi
  # Each label goes through `fullsend issues add-label`, which checks the
  # issue's project against allowed_targets like the create did.
  while IFS= read -r label; do
    _retro_jira_xtrace_off
    issues_cli add-label --project "${RETRO_JIRA_PROJECT}" --number "${key##*-}" \
      --label "${label}" > /dev/null || rc=$?
    _retro_jira_xtrace_restore
    if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
      return "${rc}"
    elif [[ ${rc} -ne 0 ]]; then
      echo "WARNING: Jira did not add label '$(_gha_sanitize "${label}")' to ${key} (see the CLI error above). If issue type '$(_gha_sanitize "${RETRO_JIRA_ISSUE_TYPE}")' in project ${RETRO_JIRA_PROJECT} has no Labels field on its edit screen, add the field or set RETRO_JIRA_LABELS empty; the issue is still filed." >&2
      return "${rc}"
    fi
  done < <(printf '%s' "${labels_json}" | jq -r '.[]')
}

# Check, once before the first create, that the installed CLI has every
# command and option filing uses. Jira's create metadata is not read: the
# create is attempted, and Jira's reason for refusing it (an issue type the
# project does not offer, a required field retro does not set) is reported
# by forge_create_issue from the CLI's error.
tracker_validate_create() {
  if ! _retro_jira_cli_supports create --fullsend-dir --tracker; then
    echo "ERROR: installed fullsend does not support 'issues create --tracker jira --fullsend-dir'; upgrade to a version with config-backed Jira issue creation (fullsend#7083 / fullsend#9078)" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports find-duplicates --title --max-candidates; then
    echo "ERROR: installed fullsend does not support 'issues find-duplicates'; upgrade to a fullsend release that includes fullsend#10187" >&2
    return 1
  fi
}

# Print the URL of an issue in RETRO_JIRA_PROJECT whose summary is exactly
# TITLE, or nothing when the search was complete and found none. Fails when
# the search fails or stops early without a match, so an incomplete search is
# never read as "no duplicate". The CLI picks the search terms, quotes them,
# pages through the results and compares summaries after collapsing white
# space; RETRO_JIRA_MAX_PAGES bounds the candidates it reads.
#
# Usage: tracker_find_existing_issue <title>
#
# Tracing stays off for the whole search, response validation and field
# extraction: the response carries issue keys, URLs and titles that must not
# reach the runner logs. The caller's tracing state is restored on every
# return path by this wrapper.
tracker_find_existing_issue() {
  local rc=0
  _retro_jira_xtrace_off
  _retro_jira_find_existing_issue "$1" || rc=$?
  _retro_jira_xtrace_restore
  return "${rc}"
}

# Body of tracker_find_existing_issue; runs with tracing already off.
_retro_jira_find_existing_issue() {
  local title="$1" response key url rc=0
  response=$(issues_cli find-duplicates --project "${RETRO_JIRA_PROJECT}" \
    --title "${title}" \
    --max-candidates "$(_retro_jira_pages_to_items "${RETRO_JIRA_MAX_PAGES}")") || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_INCOMPLETE_RC} ]]; then
    echo "ERROR: Jira duplicate check was incomplete (stopped by the candidate bound or the tracker); cannot rule out an existing issue" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "ERROR: Jira duplicate check failed (fullsend issues find-duplicates exit ${rc})" >&2
    return 1
  fi
  if ! printf '%s' "${response}" | jq -e 'type == "object" and (.found | type) == "boolean"
      and (.complete | type) == "boolean" and (.matches | type) == "array"' >/dev/null 2>&1; then
    echo "ERROR: Jira duplicate check returned a malformed response" >&2
    return 1
  fi
  key=$(printf '%s' "${response}" | jq -r '.matches[0].key // empty')
  url=$(printf '%s' "${response}" | jq -r '.matches[0].url // empty')
  if [[ -n "${key}" ]]; then
    if [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
      echo "ERROR: Jira duplicate check returned an issue key outside ${RETRO_JIRA_PROJECT}: $(_gha_sanitize "${key}")" >&2
      return 1
    fi
    if [[ -z "${url}" ]]; then
      echo "ERROR: Jira duplicate check returned no URL for ${key}" >&2
      return 1
    fi
    echo "${url}"
  elif [[ "$(printf '%s' "${response}" | jq -r '.complete')" != "true" ]]; then
    echo "ERROR: Jira duplicate check was incomplete; cannot rule out an existing issue" >&2
    return 1
  fi
}

# Titles filed, or matched as already filed, earlier in this run, with their
# issue URLs. The duplicate search above is the only rerun protection and the
# tracker's search index lags behind writes: a second proposal with the
# same summary, or a retry moments after a create, would not see the issue the
# earlier iteration just filed. Checking this set first closes that gap. It
# lives in the calling shell (post-retro's proposal loop), which is also where
# the create runs.
_RETRO_JIRA_RUN_TITLES='[]'
_retro_jira_title_seen() {
  jq -e --arg t "$1" 'map(select(.title == $t)) | length > 0' <<<"${_RETRO_JIRA_RUN_TITLES}" >/dev/null 2>&1
}
_retro_jira_title_url() {
  jq -r --arg t "$1" '[.[] | select(.title == $t)][0].url // empty' <<<"${_RETRO_JIRA_RUN_TITLES}" 2>/dev/null
}
_retro_jira_record_title() {
  _RETRO_JIRA_RUN_TITLES=$(jq -c --arg t "$1" --arg u "${2:-}" '. + [{title: $t, url: $u}]' <<<"${_RETRO_JIRA_RUN_TITLES}")
}

forge_create_issue() {
  # Labels are not an argument: post-retro applies them with
  # tracker_apply_labels after the create (labels are an edit-screen field).
  # shellcheck disable=SC2034
  local _repo="$1" title="$2" body="$3"
  if [[ -z "${body}" || "${body}" == "-" ]]; then
    body=$(cat)
  fi
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: forge_create_issue: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  local response key url rc=0
  _retro_jira_xtrace_off
  response=$(printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues create \
    --tracker jira \
    --fullsend-dir "${FULLSEND_DIR}" \
    --project "${RETRO_JIRA_PROJECT}" \
    --type "${RETRO_JIRA_ISSUE_TYPE}" \
    --title "${title}" \
    --body -) || rc=$?
  _retro_jira_xtrace_restore
  if [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]]; then
    echo "ERROR: forge_create_issue: Jira project ${RETRO_JIRA_PROJECT} is not an allowed destination" >&2
    return "${rc}"
  elif [[ "${rc}" -ne 0 ]]; then
    # The CLI's error above carries Jira's reason. Retro sets only the
    # summary and description, so an issue type the project does not offer
    # or a required field without a default refuses every proposal.
    echo "ERROR: forge_create_issue: fullsend issues create failed in Jira project ${RETRO_JIRA_PROJECT} with issue type '$(_gha_sanitize "${RETRO_JIRA_ISSUE_TYPE}")' (see the CLI error above). If Jira names the issue type or a required field, set RETRO_JIRA_ISSUE_TYPE to a type the project offers, or give that field a default." >&2
    return 1
  fi
  key=$(printf '%s' "${response}" | jq -r '.key // empty' 2>/dev/null)
  url=$(printf '%s' "${response}" | jq -r '.url // empty' 2>/dev/null)
  if [[ -z "${key}" ]] || [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
    echo "ERROR: forge_create_issue: fullsend issues create returned no valid issue key" >&2
    return 1
  fi
  if [[ -z "${url}" ]]; then
    echo "ERROR: forge_create_issue: fullsend issues create returned no issue URL for ${key}" >&2
    return 1
  fi
  echo "${url}"
}

# Apply RETRO_JIRA_LABELS to a created issue. post-retro calls this after a
# successful create; a failed label update leaves the issue filed.
#
# Usage: tracker_apply_labels <issue-url> <labels> [<target-repo>]
# The target repository is accepted for parity with the forge version and
# ignored: Jira issues are filed in RETRO_JIRA_PROJECT.
tracker_apply_labels() {
  local url="$1" labels="$2" key
  key="${url##*/}"
  if [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
    echo "ERROR: tracker_apply_labels: cannot read a ${RETRO_JIRA_PROJECT} issue key from '$(_gha_sanitize "${url}")'" >&2
    return 1
  fi
  _retro_jira_add_labels "${key}" "${labels}"
}

# --- Originating URL handling and comments ---

# True when ORIGINATING_URL is a GitHub or GitLab PR, MR or issue URL, judged
# by the forge library alone (in a subshell, so it prints and changes nothing).
_retro_jira_origin_is_forge_url() {
  declare -f _forge_validate_originating_url >/dev/null 2>&1 \
    && (_forge_validate_originating_url) >/dev/null 2>&1
}

# With FULLSEND_TRACKER=jira, a forge URL is a forge-originated run (its
# follow-up proposals go to Jira) and any other ORIGINATING_URL names the
# Jira-originated issue. This file does not check the Jira URL's shape or host:
# the fullsend CLI parses it, selects the connection and refuses a URL that is
# not on the configured instance (see the --from-url calls below).
forge_validate_originating_url() {
  if [[ -z "${ORIGINATING_URL:-}" ]]; then
    echo "ERROR: ORIGINATING_URL is required" >&2
    return 1
  fi
  return 0
}

# Sets JIRA_ORIGINATING. A forge URL is parsed by the forge library. A Jira
# issue's key, project and URL are the ones the CLI returns (see
# _retro_jira_write_context), so ORIGINATING_REPO and ORIGINATING_NUMBER stay
# empty here.
forge_parse_originating_url() {
  if _retro_jira_origin_is_forge_url; then
    # shellcheck disable=SC2034 # consumed by post-retro
    JIRA_ORIGINATING="false"
    _forge_parse_originating_url
  else
    # shellcheck disable=SC2034 # consumed by post-retro
    JIRA_ORIGINATING="true"
    # shellcheck disable=SC2034 # consumed by post-retro
    ORIGINATING_REPO=""
    # shellcheck disable=SC2034 # consumed by post-retro
    ORIGINATING_NUMBER=""
  fi
}

# Post the summary comment on the originating Jira issue. The whole
# ORIGINATING_URL goes to the CLI, which resolves the issue and refuses a URL
# that is not on the configured Jira instance. The repo and number arguments
# are accepted for parity with the forge version and ignored.
_retro_jira_post_comment() {
  local body="$3"
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
    echo "ERROR: Jira credentials must be set to post comments to Jira" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports post-comment --from-url --fullsend-dir; then
    echo "ERROR: installed fullsend does not support 'issues post-comment --from-url'; upgrade to a fullsend build that includes fullsend#10442. Retro does not fall back to a key-based post, which would skip the CLI's check that the URL is on the configured Jira instance" >&2
    return 1
  fi
  local rc=0
  _retro_jira_xtrace_off
  printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues post-comment --tracker jira \
    --from-url "${ORIGINATING_URL}" --fullsend-dir "${FULLSEND_DIR}" \
    --marker "<!-- fullsend:retro-agent -->" \
    --result - 2>&1 || rc=$?
  _retro_jira_xtrace_restore
  return "${rc}"
}

forge_post_comment() {
  local repo="$1" number="$2" body="$3"
  if [[ "${JIRA_ORIGINATING:-false}" == "true" ]]; then
    _retro_jira_post_comment "${repo}" "${number}" "${body}"
  elif declare -f _forge_post_comment >/dev/null 2>&1; then
    _forge_post_comment "${repo}" "${number}" "${body}"
  else
    echo "ERROR: no forge_post_comment defined" >&2
    return 1
  fi
}

forge_require_token() {
  local jira_origin="${JIRA_ORIGINATING:-false}"
  if [[ "${RETRO_MODE}" != "summary_only" || "${jira_origin}" == "true" ]]; then
    if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
      echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
      return 1
    fi
  fi
  if [[ "${jira_origin}" == "true" ]]; then
    return 0
  fi
  # issues_only posts no forge comment, so a forge token is not required for
  # a Jira-backed run that only files issues.
  if [[ "${RETRO_MODE}" == "issues_only" ]]; then
    return 0
  fi
  if declare -f _forge_require_token >/dev/null 2>&1; then
    _forge_require_token
  fi
}

forge_mask_token() {
  local jira_origin="${JIRA_ORIGINATING:-false}"
  if [[ "${jira_origin}" != "true" ]] && declare -f _forge_mask_token >/dev/null 2>&1; then
    _forge_mask_token
  fi
  # The test below and the mask itself both expand the token, so keep them
  # out of any xtrace.
  _retro_jira_xtrace_off
  if [[ -n "${GITHUB_ACTIONS:-}" && -n "${JIRA_TOKEN:-}" ]]; then
    _gha_mask "${JIRA_TOKEN}"
  fi
  _retro_jira_xtrace_restore
}

forge_get_comment_max_len() {
  # The Jira comment limit is not exposed here: post-retro applies it with
  # _retro_jira_fit_comment (RETRO_JIRA_COMMENT_MAX_BYTES) for a Jira-originated
  # run and only reaches this function for a forge comment.
  if declare -f _forge_get_comment_max_len >/dev/null 2>&1; then
    _forge_get_comment_max_len
  else
    echo "65000"
  fi
}
# END bundled: lib/jira-retro-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '$(_gha_sanitize "${FULLSEND_TRACKER}")' — must be 'jira' or match FULLSEND_FORGE" >&2
    exit 1
    ;;
esac
# END bundled: lib/retro-ops.lib.sh
# shellcheck source=lib/retro-inflight.lib.sh
# BEGIN bundled: lib/retro-inflight.lib.sh
# shellcheck shell=bash
# Per-entry validation of optional retro findings. Bundled into post-retro.
# API checks establish identity and freshness, not semantic overlap: that
# judgment remains the agent's, with its evidence preserved for review.

[[ -n "${RETRO_INFLIGHT_SH_LOADED:-}" ]] && return 0
RETRO_INFLIGHT_SH_LOADED=1

retro_inflight_report() {
  local origin
  if [[ "${FULLSEND_FORGE}" == "github" ]]; then
    origin=$(_github_server_url)
  else
    # A Jira-only origin can have no forge host configured. Keep legacy
    # output working; new governing links will be unverified without a host.
    origin=$(_gitlab_trusted_origin 2>/dev/null || true)
  fi
  python3 - "$1" "${FULLSEND_FORGE}" "${origin}" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlsplit

result = json.loads(Path(sys.argv[1]).read_text())
forge, origin = sys.argv[2:]
now = dt.datetime.now(dt.timezone.utc)
started = time.monotonic()
cache = {}
requests = 0
config_gaps = []
policy_error = ""


def integer(name, default, maximum):
    # Absent settings use the default. A present but empty, malformed or
    # out-of-range value fails closed: suppressions stay unverified.
    global policy_error
    value = os.environ.get(name, str(default))
    if not re.fullmatch(r"[0-9]+", value) or not 1 <= int(value) <= maximum:
        config_gaps.append(f"{name} must be between 1 and {maximum}; using {default} for the report")
        policy_error = policy_error or f"Invalid {name} runner policy; suppressions cannot be verified"
        return default
    return int(value)


def timestamp(value):
    if not isinstance(value, str):
        raise ValueError("missing activity timestamp")
    parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None or parsed > now + dt.timedelta(minutes=5):
        raise ValueError("invalid activity timestamp")
    return parsed


def recent(value, days):
    return now - timestamp(value) <= dt.timedelta(days=days)


def api(endpoint):
    global requests
    if endpoint in cache:
        return cache[endpoint]
    if requests >= 24 or time.monotonic() - started >= 120:
        raise ValueError("host verification budget exhausted")
    requests += 1
    if forge == "github":
        command = ["gh", "api", "--hostname", urlsplit(origin).netloc, endpoint]
        curl_config = None
    else:
        # Keep GITLAB_TOKEN out of argv (readable in /proc). File-based curl
        # config matches the gitlab skill recipe: header never lands in ps.
        curl_config = tempfile.NamedTemporaryFile("w", delete=False)
        try:
            curl_config.write('header = "PRIVATE-TOKEN: '
                              + os.environ.get("GITLAB_TOKEN", "").replace("\\", "\\\\").replace('"', '\\"')
                              + '"\n')
            curl_config.close()
            command = ["curl", "--fail", "--silent", "--show-error",
                       "--connect-timeout", "5", "--max-time", "10",
                       "--max-filesize", "262144", "-K", curl_config.name,
                       origin + "/api/v4/" + endpoint]
        except Exception:
            Path(curl_config.name).unlink(missing_ok=True)
            raise
    # Never follow a model-provided URL with host credentials. Endpoints are
    # constructed below from validated repository, number and pinned path.
    with tempfile.TemporaryFile() as output:
        try:
            completed = subprocess.run(command, stdout=output, stderr=subprocess.DEVNULL,
                                       timeout=min(12, max(1, 120 - (time.monotonic() - started))),
                                       check=False)
            if completed.returncode or output.tell() > 262144:
                raise ValueError("governing link unreadable or response too large")
            output.seek(0)
            value = json.load(output)
            if not isinstance(value, dict):
                raise ValueError("unexpected forge response")
        except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as error:
            raise ValueError("governing link could not be verified") from error
        finally:
            if curl_config is not None:
                Path(curl_config.name).unlink(missing_ok=True)
    cache[endpoint] = value
    return value


def text_field(item, name, limit):
    value = item.get(name)
    if not isinstance(value, str) or not value.strip() or len(value) > limit:
        raise ValueError(f"missing or invalid {name}")
    return value.strip()


def gitlab_issue_url(value):
    # The issues API may use either route for the same issue. Keep the
    # repository, origin and query intact for the identity check.
    parsed = urlsplit(value)
    path = re.sub(r"/-/work_items/([1-9][0-9]*)\Z", r"/-/issues/\1", parsed.path)
    return parsed._replace(path=path).geturl()


def default_port(scheme):
    scheme = (scheme or "").lower()
    if scheme == "https":
        return 443
    if scheme == "http":
        return 80
    return None


def origin_key(value):
    parsed = urlsplit(value)
    scheme = (parsed.scheme or "").lower()
    return scheme, parsed.hostname or "", parsed.port or default_port(scheme)


def same_origin(left, right):
    return origin_key(left) == origin_key(right)


def strip_repo_prefix(path, repo):
    # GitHub and GitLab match owner, group and repository segments without
    # regard to case. The rest (numbers, git file paths) must match exactly.
    # Only ASCII is case-folded, so a Unicode look-alike cannot match.
    prefix = "/" + repo + "/"
    head = path[:len(prefix)]
    if not head.isascii() or head.lower() != prefix.lower():
        return None
    return path[len(prefix):]


def same_resource_url(left, right, repo):
    a, b = urlsplit(left), urlsplit(right)
    rest = strip_repo_prefix(a.path, repo)
    return (same_origin(left, right) and rest is not None and
            rest == strip_repo_prefix(b.path, repo) and a.query == b.query)


def repo_relative_path(url, trusted_origin, repo):
    parsed = urlsplit(url)
    if not same_origin(url, trusted_origin):
        raise ValueError("governing link host or repository does not match target_repo")
    rest = strip_repo_prefix(parsed.path, repo)
    if rest is None:
        raise ValueError("governing link host or repository does not match target_repo")
    return rest


def check_link(link, finding):
    if not isinstance(link, dict):
        raise ValueError("invalid governing link")
    url = text_field(link, "url", 1024)
    if len(quote(url, safe=":/?.=&%_-").encode()) > 512:
        raise ValueError("governing URL exceeds the report link budget")
    kind = link.get("kind")
    repo = finding["target_repo"]
    gitlab_issue = forge == "gitlab" and kind == "issue"
    if gitlab_issue:
        url = gitlab_issue_url(url)
    path = repo_relative_path(url, origin, repo)
    prefix = "" if forge == "github" else "-/"
    pr_path = "pull" if forge == "github" else "merge_requests"
    resource = "issues" if kind == "issue" else pr_path
    if kind in ("open_pr", "merged_pr", "issue"):
        match = re.fullmatch(re.escape(prefix + resource) + r"/([1-9][0-9]*)", path)
        if not match:
            raise ValueError("governing link kind does not match URL")
        number = match[1]
        if forge == "github":
            endpoint = f"repos/{repo}/{'issues' if kind == 'issue' else 'pulls'}/{number}"
        else:
            endpoint = f"projects/{quote(repo, safe='')}/{resource}/{number}"
        data = api(endpoint)
        if gitlab_issue and isinstance(data.get("web_url"), str):
            data = {**data, "web_url": gitlab_issue_url(data["web_url"])}
        returned = data.get("html_url" if forge == "github" else "web_url")
        if not isinstance(returned, str) or not same_resource_url(returned, url, repo):
            raise ValueError("forge response identity does not match governing link")
        if kind == "issue" and "pull_request" in data:
            raise ValueError("issue link resolves to a pull request")
        if kind == "merged_pr":
            merged = data.get("merged_at")
            if not recent(merged, doc_days):
                raise ValueError("merged implementation is outside the recent window")
            if timestamp(finding.get("observed_at")) > timestamp(merged):
                raise ValueError("finding recurred after the implementation merged")
        elif data.get("state") not in ("open", "opened") or not recent(data.get("updated_at"), pr_days):
            raise ValueError("governing work is closed or stale")
        return True
    if kind not in ("adr", "problem_doc"):
        raise ValueError("unknown governing link kind")
    match = re.fullmatch(re.escape(prefix + "blob/") + r"([0-9a-f]{40})/(.+)", path)
    if not match:
        raise ValueError("architecture link must pin a full commit SHA")
    ref, doc_path = match.groups()
    if any(part in ("", ".", "..") for part in doc_path.split("/")) or not any(
            doc_path.startswith(root + "/") for root in doc_paths):
        raise ValueError("document is outside configured architecture paths")
    if forge == "github":
        data = api(f"repos/{repo}/contents/{quote(doc_path, safe='/')}?ref={ref}")
        if data.get("type") != "file" or data.get("path") != doc_path:
            raise ValueError("architecture link does not resolve to a file")
    else:
        data = api(f"projects/{quote(repo, safe='')}/repository/files/{quote(doc_path, safe='')}?ref={ref}")
        if data.get("file_path") != doc_path:
            raise ValueError("architecture link does not resolve to a file")
    # An architecture document alone is not evidence of unfinished work.
    return False


report = {"covered": [], "supporting_evidence": [], "unverified": [], "read_gaps": []}
pr_days = integer("RETRO_INFLIGHT_PR_FRESHNESS_DAYS", 30, 3650)
doc_days = integer("RETRO_ARCH_DOC_WINDOW_DAYS", 90, 3650)
max_candidates = integer("RETRO_INFLIGHT_MAX_CANDIDATES", 6, 12)
doc_paths = [part.strip().rstrip("/") for part in os.environ.get(
    "RETRO_ARCH_DOC_PATHS", "docs/ADRs,docs/problems").split(",") if part.strip()]
if any(not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", root) or
       any(part in (".", "..") for part in root.split("/")) for root in doc_paths):
    config_gaps.append("Invalid RETRO_ARCH_DOC_PATHS; using docs/ADRs,docs/problems for the report")
    policy_error = policy_error or "Invalid RETRO_ARCH_DOC_PATHS runner policy; suppressions cannot be verified"
    doc_paths = ["docs/ADRs", "docs/problems"]
report["read_gaps"].extend(config_gaps)
report["policy"] = {"pr_freshness_days": pr_days, "arch_doc_window_days": doc_days,
                    "max_candidates": max_candidates, "arch_doc_paths": doc_paths}
receipt = result.get("in_flight_check")
if not isinstance(receipt, dict):
    policy_error = policy_error or "Missing or malformed in_flight_check policy receipt"
if receipt is not None:
    if not isinstance(receipt, dict):
        report["read_gaps"].append("Malformed in_flight_check receipt")
    else:
        gaps = receipt.get("read_gaps", [])
        if isinstance(gaps, list):
            report["read_gaps"].extend(str(gap)[:512] for gap in gaps[:8])
        else:
            report["read_gaps"].append("Malformed read_gaps receipt")
        if receipt.get("budget_exhausted") is True:
            report["read_gaps"].append("Sandbox retrieval budget exhausted; coverage is incomplete")
        report["agent_reported"] = {key: receipt[key] for key in (
            "candidates_scanned", "candidates_inspected", "requests")
            if type(receipt.get(key)) is int and 0 <= receipt[key] <= 10000}
        if json.dumps(receipt.get("policy"), sort_keys=True) != json.dumps(report["policy"], sort_keys=True):
            policy_error = policy_error or "Sandbox policy receipt is missing or differs from runner policy; configure both env sections identically"
findings = result.get("suppressed_findings", [])
if not isinstance(findings, list):
    report["unverified"].append({"title": "suppressed_findings", "reason": "Expected an array; inspect agent-result.json"})
    findings = []
if len(findings) > max_candidates:
    report["unverified"].append({"title": "Additional findings", "count": len(findings) - max_candidates,
                                 "reason": f"{len(findings) - max_candidates} entries exceed the run-wide limit; inspect agent-result.json"})
for index, finding in enumerate(findings[:max_candidates]):
    title = f"Finding {index + 1}"
    try:
        if not isinstance(finding, dict):
            raise ValueError("finding is not an object")
        title = text_field(finding, "title", 256)
        repo = text_field(finding, "target_repo", 256)
        if not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+", repo) or any(
                part in (".", "..") for part in repo.split("/")):
            raise ValueError("invalid target_repo")
        disposition = finding.get("disposition")
        if disposition not in ("covered", "supporting_evidence"):
            raise ValueError("invalid disposition")
        reason = text_field(finding, "overlap_reason", 2048)
        evidence = text_field(finding, "evidence_summary", 2048)
        if len(reason) < 10 or len(evidence) < 10:
            raise ValueError("concrete overlap reason and evidence are required")
        links = finding.get("governing_links")
        if not isinstance(links, list) or not 1 <= len(links) <= 4:
            raise ValueError("one to four direct governing links are required")
        if policy_error:
            raise ValueError(policy_error)
        # Do not short-circuit: every supplied link must resolve correctly.
        verified = [check_link(link, finding) for link in links]
        if not any(verified):
            raise ValueError("architecture-only suppression lacks active linked implementation")
        if any(link["kind"] in ("adr", "problem_doc") for link in links) and not any(
                link["kind"] in ("open_pr", "issue") for link in links):
            raise ValueError("architecture suppression requires open linked implementation")
        report[disposition].append({"title": title, "target_repo": repo,
                                    "governing_links": [{"url": link["url"], "kind": link["kind"]} for link in links],
                                    "overlap_reason": reason,
                                    "evidence_summary": evidence})
    except (ValueError, TypeError, OverflowError) as error:
        pending = {"title": title, "reason": str(error)}
        # Preserve the observation even when the API is inaccessible. These
        # fields are explicitly unverified, not links the host vouched for.
        if isinstance(finding, dict):
            for key in ("target_repo", "overlap_reason", "evidence_summary", "observed_at"):
                if isinstance(finding.get(key), str):
                    pending[key] = finding[key][:2048]
            if isinstance(finding.get("governing_links"), list):
                pending["governing_links"] = [
                    {key: link[key][:512] for key in ("url", "kind") if isinstance(link.get(key), str)}
                    for link in finding["governing_links"][:4] if isinstance(link, dict)]
        report["unverified"].append(pending)
report["verification_requests"] = requests
Path("retro-inflight-report.json").write_text(json.dumps(report, indent=2) + "\n")


def markdown(value, limit):
    # Keep each entry readable and bounded even with hostile Markdown/control
    # text. Complete reasons remain in the JSON report and original output.
    value = re.sub(r"[\x00-\x1f\x7f]", " ", value)
    value = re.sub(r"([\\`*_{}\[\]()<>#!|])", r"\\\1", value)
    encoded = value.encode(errors="replace")
    return encoded[:limit].decode(errors="ignore") + ("…" if len(encoded) > limit else "")


lines = []
for disposition, heading in (("covered", "Covered by in-flight or existing work (not filed)"),
                             ("supporting_evidence", "Supporting evidence (not filed)")):
    if report[disposition]:
        lines.extend(["### " + heading, ""])
        for finding in report[disposition]:
            lines.append("- **" + markdown(finding["title"], 96) + "** — " +
                         markdown(finding["overlap_reason"], 160) + " Evidence: " +
                         markdown(finding["evidence_summary"], 160))
            link = finding["governing_links"][0]
            lines.append("  [" + link["kind"] + "](" + quote(link["url"], safe=":/?.=&%_-") + ")" +
                         (" (additional governing links in the report)" if len(finding["governing_links"]) > 1 else ""))
        lines.append("")
for key, heading in (("unverified", "Unverified suppressions — needs review"),
                     ("read_gaps", "In-flight search gaps")):
    if report[key]:
        lines.extend(["### " + heading, ""])
        for entry in report[key]:
            message = (entry["title"] + ": " + entry["reason"]) if isinstance(entry, dict) else entry
            lines.append("- " + markdown(message, 200))
        lines.append("")
if lines:
    lines.append("Full findings and evidence: `retro-inflight-report.json` and `agent-result.json` in the run output. "
                 "Coverage is agent judgment; link identity and freshness are checked on the host.")
Path("retro-inflight-summary.md").write_text("\n".join(lines) + ("\n" if lines else ""))
# JSON is one physical log line; model text cannot inject workflow commands.
print("RETRO_INFLIGHT_REPORT=" + json.dumps(report, ensure_ascii=True, separators=(",", ":")))
PY
}

retro_outcome_metrics() {
  local exit_status="$1"
  # Metrics are emitted even when comment publication fails. They are local
  # run output + logs, not part of fullsend's metadata-only artifact allowlist.
  python3 - "${exit_status}" "${PROPOSAL_COUNT:-0}" "${FILED_COUNT:-0}" \
    "${FILTERED_COUNT:-0}" "${EXISTING_COUNT:-0}" "${FAILED_COUNT:-0}" \
    "${ALLOWLIST_COUNT:-0}" "${RECEIPT_COUNT:-0}" "${INFLIGHT_COUNT:-0}" \
    "${SUMMARY_ONLY_COUNT:-0}" <<'PY' || true
import json
from pathlib import Path
import sys


def read_object(path):
    try:
        value = json.loads(Path(path).read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


report = read_object("retro-inflight-report.json")
metrics = read_object("metrics.json")
outcome = dict(zip(("post_exit_status", "proposals_emitted", "proposals_filed",
                    "proposals_filtered_evidence_title", "proposals_existing",
                    "proposals_failed", "proposals_skipped_allowlist",
                    "proposals_skipped_receipt", "proposals_skipped_inflight",
                    "proposals_summary_only"),
                   map(int, sys.argv[1:])))
for key in ("covered", "supporting_evidence", "unverified"):
    outcome["suppressed_" + key] = sum(entry.get("count", 1) for entry in report.get(key, []))
outcome["verification_requests"] = report.get("verification_requests", 0)
outcome["agent_reported"] = report.get("agent_reported", {})
outcome["read_gap_count"] = len(report.get("read_gaps", []))
outcome["policy"] = report.get("policy", {})
outcome["run_metrics"] = {"present": bool(metrics)}
for key in ("total_cost_usd", "num_turns", "tool_calls", "token_usage", "per_model_usage"):
    if key in metrics:
        outcome["run_metrics"][key] = metrics[key]
Path("retro-outcome-metrics.json").write_text(json.dumps(outcome, indent=2) + "\n")
print("RETRO_OUTCOME_METRICS=" + json.dumps(outcome, separators=(",", ":")))
PY
}
# END bundled: lib/retro-inflight.lib.sh
# shellcheck source=lib/triage-state.lib.sh
# BEGIN bundled: lib/triage-state.lib.sh
# shellcheck shell=bash
# triage-state.lib.sh — The triage state a re-triage run starts from
# (fullsend-ai/agents#2042).
#
# A sufficient result carries triage_summary.open_causes and
# triage_summary.ruled_out, each a list of {cause, evidence, verified}. The
# post-script lists them in the comment for people and stores them as data
# for the next run: on GitHub and GitLab as a hidden HTML comment at the end
# of the comment body,
#
#   <!-- triage-state-v1:<base64 of {"open_causes":[...],"ruled_out":[...]}> -->
#
# and on Jira, which has no hidden text in ADF, as the comment entity
# property fullsend.triage-state (see jira-triage-ops.lib.sh).
#
# The marker is not in fullsend's "<!-- fullsend:" namespace on purpose:
# `fullsend post-comment` escapes every such marker in the body it is given,
# so only its own marker stays live. Trust in this one comes from the
# comment's author, which the agent checks (agents/triage.md step 2e), and
# from triage_state_neutralize, which escapes any copy the agent wrote.
#
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${TRIAGE_STATE_SH_LOADED:-}" ]] && return 0
TRIAGE_STATE_SH_LOADED=1

# The readable comment cap from agents/triage.md. It applies to everything
# posted except the hidden state marker: the agent's comment, the lists and
# the footers (see triage_state_compose).
TRIAGE_STATE_READABLE_CAP=4000
# Jira caps an entity property value at 32768 characters of JSON
# (Atlassian's "Set comment property" reference). The state is measured as
# its escaped JSON serialisation as tojson writes it: quotes and
# backslashes already doubled there and control codepoints already \uXXXX,
# so every ASCII character of the output counts once and never re-escapes
# into a double count; a non-ASCII character counts as 6 and one outside
# the BMP as 12 — their escaped form, the longest Jira may store — and it
# is kept under 30000, so it fits whether Jira counts the characters sent
# or an escaped serialisation. Text rich in non-ASCII characters can come
# near it. TRIAGE_STATE_MAX_CHARS may lower the cap (tests do), never
# raise it.
if [[ "${TRIAGE_STATE_MAX_CHARS:-}" =~ ^[0-9]{1,9}$ ]] && (( 10#${TRIAGE_STATE_MAX_CHARS} <= 30000 )); then
  TRIAGE_STATE_MAX_CHARS=$((10#${TRIAGE_STATE_MAX_CHARS}))
else
  TRIAGE_STATE_MAX_CHARS=30000
fi
# Footers other than "Next steps" (label and component reasons, unapplied
# Jira updates) are cut to this many characters, so "Next steps" always fits.
TRIAGE_STATE_MAX_EXTRA_FOOTER=1000

# The opener of a <summary> whose text reads "Previous run" (any case, with
# whitespace, a hyphen, &nbsp;, a numeric entity or inline tags before or
# between the words), which is what makes a <details> block a history fold
# to step 2e. Agent text has it escaped, so the next run never takes text
# above the state marker for history; the post-script's own <details>
# blocks (prerequisites, split) keep working.
TRIAGE_STATE_FOLD_RE='(?i)<(?=summary\b[^>]*>(?:\s|&nbsp;|&#x?[0-9a-f]+;|<[^>]*>)*previous(?:\s|-|&nbsp;|&#x?[0-9a-f]+;|<[^>]*>)*run)'

# triage_state_json RESULT_FILE — print the state as compact JSON, bounded
# to the schema's limits (whitespace runs folded to one space, strings and
# lists cut, ruled_out keeping its newest entries), or nothing when the
# result has no open cause. Over TRIAGE_STATE_MAX_CHARS (measured escaped)
# it never drops a cause: it empties ruled-out evidence, then open evidence,
# then cuts cause text (whole characters only), and fails, so nothing is
# posted, if the names alone still do not fit. The evidence of an "Other
# open candidates" entry (agents/triage.md) names the causes past the ninth,
# so it is never emptied or cut, not even to the 300 characters other
# evidence keeps: those names are causes too. That entry's evidence is
# bounded at validation (the triage result schema caps it at 4000
# characters, so the agent is asked to merge the names and retry); when it
# is still what does not fit the escaped-length cap, the failure names it,
# so the log points at the evidence rather than the cause names.
triage_state_json() {
  jq -c '
    def text($n):
      (if type == "string" then . else "" end)
      | gsub("\\s+"; " ") | gsub("^ +| +$"; "")
      | if $n != null and length > $n then .[0:($n - 1)] + "…" else . end;
    def causes:
      (if type == "array" then . else [] end)
      | map(select(type == "object")
            | (.cause | text(200)) as $c
            | {cause: $c, evidence: (.evidence | text(if $c == "Other open candidates" then null else 300 end)),
               verified: (.verified == true)}
            | select(.cause != ""));
    (.triage_summary | if type == "object" then . else {} end) as $s
    | {open_causes: ($s.open_causes | causes | .[0:10]),
       ruled_out: ($s.ruled_out | causes | if length > 25 then .[(length - 25):] else . end)}
    | if (.open_causes | length) == 0 then empty else . end
    # The length as the escaped serialisation tojson writes it: a quote or
    # backslash of the text is already doubled there and a control
    # codepoint already \uXXXX, so every ASCII character of the output
    # counts once and never re-escapes into a double count; a non-ASCII
    # BMP character counts as 6 and one outside the BMP as 12, their
    # escaped form, so it is never undercounted. On a raw string (the
    # charcut cuts) quotes and backslashes count once where escaping
    # doubles them, so a cut can stop short; the fits check on the whole
    # state then decides, and it fails closed. jq slices whole characters,
    # so a cut never splits one.
    | def esclen: explode | map(if . < 128 then 1 elif . < 65536 then 6 else 12 end) | add // 0;
      def fits: (tojson | esclen) <= $max_chars;
      def charcut($n): until(esclen <= $n; .[0:(length - 1)]);
      if fits then . else
        .ruled_out |= map(.evidence = "")
        | if fits then . else
            .open_causes |= map(if .cause == "Other open candidates" then . else .evidence = "" end)
            | if fits then . else
                . as $bare
                | ([600, 400, 300, 200, 120, 80, 40]
                   | map(. as $n | $bare | (.open_causes, .ruled_out) |= map(.cause |= charcut($n)) | select(fits))
                   | first)
                  // (($bare
                      | (.open_causes, .ruled_out) |= map(if .cause == "Other open candidates" then .evidence = "" else . end)
                      | fits) as $fits_without_other
                     | error("the triage state does not fit \($max_chars) characters of escaped JSON even with its cause names cut"
                             + (if $fits_without_other
                                then "; the \"Other open candidates\" evidence (kept whole here, capped at 4000 characters by the triage result schema) is what does not fit: merge the names it lists into fewer, broader causes"
                                else "" end)))
              end
          end
      end
  ' --argjson max_chars "${TRIAGE_STATE_MAX_CHARS}" "$1"
}

# triage_state_dropped RESULT_FILE STATE_JSON — print how many causes the
# result listed that the state does not keep: entries that are not objects
# or have an empty name, and entries past the 10 open / 25 ruled-out limits.
triage_state_dropped() {
  jq -r --arg s "$2" '
    def n: if type == "array" then length else 0 end;
    (if $s == "" then {} else ($s | fromjson) end) as $state
    | (.triage_summary | if type == "object" then . else {} end) as $ts
    | (($ts.open_causes | n) + ($ts.ruled_out | n))
    - (($state.open_causes | n) + ($state.ruled_out | n))
  ' "$1"
}

# triage_state_compose STATE_JSON AGENT_COMMENT FOOTER — print the readable
# comment that is posted: AGENT_COMMENT, the lists, then FOOTER (the labels,
# components and next-steps sections the post-script appended), within
# TRIAGE_STATE_READABLE_CAP characters. The lists are one line per cause,
# unverified causes marked, "Ruled out" left out when empty. When the whole
# does not fit, the lists are condensed in this order: ruled-out evidence,
# all evidence, the oldest ruled-out lines (counted in one line), then the
# open cause names are cut to 80 characters. If it still does not fit, the
# agent's comment is cut at a line end with a note saying so. Footers other
# than "Next steps" are first held to TRIAGE_STATE_MAX_EXTRA_FOOTER
# characters, so "Next steps" is never cut. The stored state always keeps
# every entry. Every <summary> and <details> opener in the agent's comment,
# the footers and the cause lists is escaped, as is every "<!--": this
# comment carries the state, and step 2e reads a <details> block whose
# summary reads "Previous run" as history, so no spelling of one may appear
# above the marker; a <details> left open would fold the lists and "Next
# steps" out of sight, and an HTML comment left open would hide them.
# Lines inside a fenced code block (``` or ~~~) are left as written: the
# forges render as code there, inert on every tracker, and escaping them
# would corrupt the quoted code the comment shows (and the code agent
# reads). None of this text holds a <details> block or an HTML
# comment of the post-script's own.
triage_state_compose() {
  # The agent comment and the footer are read from temp files, never passed
  # as arguments: Linux caps one argv string at 128 KiB (MAX_ARG_STRLEN),
  # and an agent comment carrying an issue body can be longer.
  local agent_file footer_file
  agent_file=$(mktemp) || return 1
  footer_file=$(mktemp) || { rm -f "${agent_file}"; return 1; }
  printf '%s' "$2" > "${agent_file}" || { rm -f "${agent_file}" "${footer_file}"; return 1; }
  printf '%s' "$3" > "${footer_file}" || { rm -f "${agent_file}" "${footer_file}"; return 1; }
  jq -rn --argjson state "$1" --rawfile agent_in "${agent_file}" --rawfile footer_raw "${footer_file}" \
    --argjson cap "${TRIAGE_STATE_READABLE_CAP}" \
    --argjson extra_max "${TRIAGE_STATE_MAX_EXTRA_FOOTER}" '
    # The escape for one line outside a fenced code block: every "<!--" and
    # every <summary>/<details> opener (the marker, fold and hiding rules
    # in the comment above).
    def esc_line: gsub("<!--"; "&lt;!--") | gsub("(?i)<(?=(summary|details)\\b)"; "&lt;");
    # safe applies esc_line to every line outside a fenced code block
    # (``` or ~~~, up to three spaces in, closed by a run at least as long,
    # as open_fence reads them) and leaves the lines inside one as written:
    # there the openers render as code, inert on every tracker, and escaping
    # them corrupts the quoted code.
    def safe:
      split("\n") as $ls
      | (reduce $ls[] as $l
          ({f: null, out: []};
           . as $st
           | (if $st.f != null then
               (if ($l | test("^ {0,3}" + $st.f[0:1] + "{" + ($st.f | length | tostring) + ",}\\s*$"))
                then null else $st.f end)
             else
               (($l | (capture("^ {0,3}(?<f>`{3,})[^`]*$") // capture("^ {0,3}(?<f>~{3,})")) | .f) // null)
             end) as $nf
           | {f: $nf, out: ($st.out + [($l | if $st.f == null then esc_line else . end)])})) as $esc
      | ($esc.out | join("\n"));
    ($agent_in | safe) as $agent | ($footer_raw | safe) as $footer_in |
    def clip($n): if length > $n then .[0:($n - 1)] + "…" else . end;
    def line($full; $name_max):
      "- " + (.cause | clip($name_max) | safe)
      + (if .verified then "" else " _(unverified)_" end)
      + (if $full and .evidence != "" then " — " + (.evidence | clip(160) | safe) else "" end);
    def render($o; $r; $full_open; $full_ruled; $hidden; $name_max):
      "**Open causes:**\n" + ($o | map(line($full_open; $name_max)) | join("\n"))
      + (if ($r | length) + $hidden > 0 then
           "\n\n**Ruled out:**\n"
           + ((if $hidden > 0 then ["- \($hidden) earlier ruled-out cause(s) not listed here; the triage state keeps them"] else [] end)
              + ($r | map(line($full_ruled; $name_max))) | join("\n"))
         else "" end);
    def note: "\n\n_(Cut to fit the comment limit; the triage state keeps every cause.)_";
    # The character offset of the last $d, or null. jq before 1.8.0
    # (1.7.1, the default runner image, included) returns byte offsets from
    # index/rindex while slices count characters (jq #3065), so they are
    # not used.
    def last_at($d):
      split($d) as $p
      | if ($p | length) < 2 then null else ($p[:-1] | join($d) | length) end;
    # Cut to $n characters, at a line end when one is in the second half.
    def cutline($n):
      if length <= $n then .
      elif $n <= 0 then ""
      else .[0:($n - 1)] as $c
        | ($c | last_at("\n")) as $i
        | (if ($i // 0) > $n / 2 then $c[0:$i] else $c end) + "…"
      end;
    # The fence run that opens a code block on this line (``` or ~~~, up to
    # three spaces in), or nothing. A backtick run opens one only when the
    # rest of the line has no backtick (CommonMark): "```make test``` …" is
    # an inline code span, not a fence.
    def opener: (capture("^ {0,3}(?<f>`{3,})[^`]*$") // capture("^ {0,3}(?<f>~{3,})")) | .f;
    # The fence a Markdown code block opened in this text and did not close,
    # or null.
    def open_fence:
      reduce (split("\n")[]) as $l (null;
        if . == null then ([$l | opener] | .[0] // null)
        elif (. as $f | $l | test("^ {0,3}" + $f[0:1] + "{" + ($f | length | tostring) + ",}\\s*$")) then null
        else . end);
    # The longest leading backtick or tilde run in this text, plus one, so a
    # closing fence always has room. Every such run counts, inline code
    # spans too: a cut inside "```make test```" leaves "```make…", which
    # does open a fence.
    def fence_room:
      [split("\n")[] | capture("^ {0,3}(?<f>`{3,}|~{3,})") | .f | length] | (max // 0) + 1;
    # Cut to $n characters like cutline, then close a code block the cut
    # left open, so the lists after it render as Markdown.
    def cut_closed($n):
      fence_room as $room
      | cutline($n - $room) as $c
      | ($c | open_fence) as $f
      | if $f == null then $c else $c + "\n" + $f end;
    ("\n\n---\n**Next steps:**") as $ns_head
    | ("\n\n---\n**Not applied in Jira:**") as $na_head
    | ($footer_in | (last_at($ns_head) // length)) as $ns_at
    # The other footers keep "Not applied in Jira" whole where they can, and
    # cut the label and component reasons first.
    | ($footer_in[0:$ns_at]) as $pre
    | ($pre | (last_at($na_head) // length)) as $na_at
    | ($pre[$na_at:] | cutline($extra_max)) as $notice
    | (($pre[0:$na_at] | cutline($extra_max - ($notice | length))) + $notice) as $extra
    | ($extra + $footer_in[$ns_at:]) as $footer
    # The agent comment with a code block it left open closed, so the lists
    # after it render as Markdown even when nothing is cut.
    | ($agent | open_fence) as $agent_fence
    | ((if $agent_fence == null then $agent else $agent + "\n" + $agent_fence end) + "\n\n") as $head
    | ($cap - ($head | length) - ($footer | length)) as $budget
    | $state.open_causes as $o | $state.ruled_out as $r
    | ([ render($o; $r; true; true; 0; 200),
         render($o; $r; true; false; 0; 200),
         render($o; $r; false; false; 0; 200),
         (range(1; ($r | length) + 1) as $k | render($o; $r[$k:]; false; false; $k; 200)),
         render($o; []; false; false; ($r | length); 80) ]
       | (map(select(length <= $budget)) | first) // last) as $lists
    | ($head + $lists + $footer) as $all
    | if ($all | length) <= $cap then $all
      else
        # The lists (at most about 1200 characters) and the bounded footers
        # leave room for the agent comment, so only it is cut.
        ($cap - ($lists | length) - ($footer | length) - 2 - (note | length)) as $keep
        | ($agent | cut_closed($keep)) + note + "\n\n" + $lists + $footer
      end
  ' || { rm -f "${agent_file}" "${footer_file}"; return 1; }
  rm -f "${agent_file}" "${footer_file}"
}

# triage_state_marker STATE_JSON — print the hidden marker for GitHub/GitLab.
triage_state_marker() {
  local encoded
  encoded="$(printf '%s' "$1" | base64 | tr -d '\n')"
  printf '<!-- triage-state-v1:%s -->' "${encoded}"
}

# triage_state_neutralize TEXT — escape every state marker opener in TEXT
# (any case, "<!--" with any number of extra dashes and any whitespace) and
# every triage sticky opener ("<!-- fullsend:triage-"), so the only live
# marker in a posted comment is the one the post-script adds (on GitLab one
# Analyst token serves the review, triage, prioritize, retro and scribe
# roles, so agent text must not be able to forge the first-line marker the
# trust rule in agents/triage.md step 2e requires; the legitimate sticky
# marker is prepended afterwards, never taken from agent text), and every
# "Previous run" fold summary (TRIAGE_STATE_FOLD_RE).
triage_state_neutralize() {
  # The text reaches jq on stdin; the function argument is shell memory,
  # not exec argv, so the 128 KiB MAX_ARG_STRLEN cap never applies (printf
  # is a builtin, and the pipe carries an agent comment that may hold an
  # issue body longer than the cap).
  printf '%s' "$1" | jq -rRs --arg fold_re "${TRIAGE_STATE_FOLD_RE}" \
    'gsub("(?i)<(?=!--+\\s*(triage-state|fullsend\\s*:\\s*triage-))"; "&lt;") | gsub($fold_re; "&lt;")'
}
# END bundled: lib/triage-state.lib.sh

# The context file carries originating Jira issue text. Remove it on every
# exit so a reused runner does not keep Jira content between runs. pre-retro
# also drops any stale file at the start of the next run.
_cleanup_retro_jira_context() {
  if [[ -n "${RETRO_JIRA_CONTEXT_FILE:-}" ]]; then
    rm -f "${RETRO_JIRA_CONTEXT_FILE}" || true
  fi
}
trap '_cleanup_retro_jira_context' EXIT

forge_validate_originating_url
forge_parse_originating_url

# What logs and warnings call the originating item: owner/repo#N for a forge
# run, the URL for a Jira-originated one (the CLI resolves its key).
if [[ "${JIRA_ORIGINATING:-false}" == "true" ]]; then
  ORIGIN_LABEL=$(_gha_sanitize "${ORIGINATING_URL}")
else
  ORIGIN_LABEL="${ORIGINATING_REPO}#${ORIGINATING_NUMBER}"
fi

forge_require_token
forge_mask_token

# Find the retro result JSON — prefer the validated iteration when set.
# Trust boundary: FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI
# on the runner — not by the sandbox or the agent. No containment check
# (realpath / prefix guard) is applied here; the value is trusted from the
# external harness. If the trust model changes, add a realpath prefix check.
if [[ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]]; then
  if [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  elif [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/result.json"
  else
    echo "ERROR: FULLSEND_VALIDATED_ITERATION_DIR is set but contains neither agent-result.json nor result.json" >&2
    exit 1
  fi
else
  # Backward compatibility: scan iteration-N/ subdirectories for the last one's output.
  RESULT_FILE=""
  for dir in iteration-*/output; do
    if [[ -f "${dir}/agent-result.json" ]]; then
      RESULT_FILE="${dir}/agent-result.json"
    fi
  done
fi

if [[ -z "${RESULT_FILE}" ]]; then
  echo "ERROR: agent-result.json not found in any iteration output directory" >&2
  exit 1
fi

echo "Reading retro result from: ${RESULT_FILE}"

# Validate JSON is parseable.
if ! jq empty "${RESULT_FILE}" 2>/dev/null; then
  echo "ERROR: ${RESULT_FILE} is not valid JSON" >&2
  exit 1
fi

echo "Originating: ${ORIGIN_LABEL}"

echo "Mode: ${RETRO_MODE}"

# Issues are created and labeled through the fullsend CLI, which enforces the
# effective allowed_targets policy (lib/issues-cli.lib.sh). The originating
# repo is the source repository the CLI always allows.
# shellcheck disable=SC2034 # read by issues_cli
ISSUES_CLI_SOURCE_REPO="${ORIGINATING_REPO}"

# File an issue for each proposal.
PROPOSAL_COUNT=$(jq '.proposals | length' "${RESULT_FILE}")
echo "Found ${PROPOSAL_COUNT} proposal(s)"

# Validate all proposals before filing any to avoid partial state.
# Guard on PROPOSAL_COUNT > 0: `seq 0 $((PROPOSAL_COUNT - 1))` with
# PROPOSAL_COUNT=0 becomes `seq 0 -1`, which some seq implementations treat
# as a descending range (0, -1) rather than empty, causing an out-of-bounds
# proposals[0] access when there are no proposals.
if [[ "${PROPOSAL_COUNT}" -gt 0 ]]; then
  for i in $(seq 0 $((PROPOSAL_COUNT - 1))); do
    TR=$(jq -r ".proposals[$i].target_repo" "${RESULT_FILE}")
    if [[ ! "${TR}" =~ ^[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+$ ]]; then
      echo "ERROR: proposal[$i].target_repo is not a valid repo path: $(_gha_sanitize "${TR}")" >&2
      exit 1
    fi
    TI=$(jq -r ".proposals[$i].title // empty" "${RESULT_FILE}")
    if [[ -z "${TI}" ]]; then
      echo "ERROR: proposal[$i].title is missing or empty" >&2
      exit 1
    fi
    # The schema allows a whitespace-only title (minLength 1, no pattern), and
    # Jira normalization collapses it to "", which the filing loop rejects. Run
    # the same normalization here so that rejection happens before any proposal
    # is filed, not mid-loop after earlier proposals already exist in Jira.
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      if ! NORMALIZED_TITLE=$(_retro_jira_normalize_summary "${TI}"); then
        echo "ERROR: proposal[$i].title could not be normalized for the Jira summary limit" >&2
        exit 1
      fi
      if [[ -z "${NORMALIZED_TITLE}" ]]; then
        echo "ERROR: proposal[$i].title is empty after trimming for Jira" >&2
        exit 1
      fi
    fi
    jq -e ".proposals[$i] | .what_happened and .what_could_go_better and .proposed_change and .validation_criteria" "${RESULT_FILE}" >/dev/null 2>&1 || {
      echo "ERROR: proposal[$i] is missing required fields" >&2
      exit 1
    }
  done
fi
echo "All ${PROPOSAL_COUNT} proposal(s) validated"

# Validate extensions per finding: a bad suppression must not discard the
# summary or valid proposals. Record metrics even if later publication fails.
FILED_COUNT=0
EXISTING_COUNT=0
FAILED_COUNT=0
ALLOWLIST_COUNT=0
RECEIPT_COUNT=0
INFLIGHT_COUNT=0
SUMMARY_ONLY_COUNT=0
FILTERED_COUNT=0
trap 'retro_outcome_metrics "$?"; _cleanup_retro_jira_context' EXIT
retro_inflight_report "${RESULT_FILE}"
INFLIGHT_SUMMARY=$(cat retro-inflight-summary.md)
UNVERIFIED_COUNT=$(jq '[.unverified[] | .count // 1] | add // 0' retro-inflight-report.json)
SUPPRESSED_COUNT=$(jq '(.covered | length) + (.supporting_evidence | length)' retro-inflight-report.json)

# Three-state: "unknown" until tracker_validate_create checks the installed
# fullsend CLI, then "ok" or "failed". A failed check is not retried for the
# remaining proposals, so an outdated CLI costs one probe per run, not one
# per proposal.
JIRA_PREFLIGHT_STATE="unknown"

# fullsend's `issues create --tracker jira` rejects a body over
# jira.MaxMarkdownBytes (32 KiB, checked as len(body) > 32768) before it
# converts the Markdown to ADF, and nothing trims the body first. The schema
# allows 8192 characters in each of four sections, so a schema-valid proposal
# can exceed the cap once the headings, the dedup receipt and the footer are
# added, and the create then fails with no issue filed.
RETRO_JIRA_BODY_MAX_BYTES=32768

# fullsend's `issues post-comment --tracker jira` caps a comment at
# jira.MaxMarkdownBytes (32768 bytes) too, but only on the update path: a new
# comment is neutralized (NeutralizeMarkersADF, which grows every fullsend
# marker opener by four bytes) and then converted with MarkdownToADF, which
# refuses a body over the limit. That error is not a 401/403, so an oversized
# summary fails the post after the issues were already filed. Stay under the
# cap with headroom for neutralization.
RETRO_JIRA_COMMENT_MAX_BYTES=32000

# Print $1 truncated to $2 bytes and append $3 (the truncation marker). The
# limits callers enforce are in bytes, so the over-limit test measures under
# LC_ALL=C, where string length counts bytes rather than characters. The cut
# itself steps over whole code points in jq, so a multi-byte character is
# never split.
_retro_fit_bytes() {
  local LC_ALL=C
  local text="$1" budget="$2" marker="$3" kept
  if [[ "${#text}" -le ${budget} ]]; then
    printf '%s' "${text}"
    return 0
  fi
  kept=$(printf '%s' "${text}" | jq -Rrs --argjson budget "${budget}" '
    # Keep the longest prefix whose UTF-8 encoding fits in $budget bytes. The
    # cumulative widths increase strictly, so counting the offsets inside the
    # budget gives the number of code points that fit; jq then slices strings
    # by code point, so the result is always valid UTF-8.
    . as $s
    | ([$s | explode[]
        | if . < 128 then 1 elif . < 2048 then 2 elif . < 65536 then 3 else 4 end]
       | [foreach .[] as $w (0; . + $w)]
       | map(select(. <= $budget))
       | length) as $n
    | $s[0:$n]')
  printf '%s%s' "${kept}" "${marker}"
}

# Print $1 truncated to RETRO_JIRA_BODY_MAX_BYTES bytes, re-appending $2 (the
# originating-URL footer) verbatim and marking where the text was cut.
_retro_jira_fit_body() {
  local LC_ALL=C
  local body="$1" footer="$2" marker budget
  if [[ "${#body}" -le "${RETRO_JIRA_BODY_MAX_BYTES}" ]]; then
    printf '%s' "${body}"
    return 0
  fi
  marker=$'\n\n_(truncated to fit the Jira issue body limit; see the originating PR/issue for the full text)_'
  budget=$((RETRO_JIRA_BODY_MAX_BYTES - ${#marker} - ${#footer}))
  _retro_fit_bytes "${body}" "${budget}" "${marker}"
  printf '%s' "${footer}"
}

# Print $1 truncated to RETRO_JIRA_COMMENT_MAX_BYTES bytes, appending $2 (the
# truncation suffix).
_retro_jira_fit_comment() {
  local LC_ALL=C
  local comment="$1" suffix="$2"
  _retro_fit_bytes "${comment}" "$((RETRO_JIRA_COMMENT_MAX_BYTES - ${#suffix}))" "${suffix}"
}

ISSUE_LINKS=""
EXISTING_ISSUES=""
EVIDENCE_NOTES=""
FILTERED_COUNT=0
SKIPPED_TARGETS=""
RECEIPT_SKIPPED=""
INFLIGHT_SKIPPED=""
FAILED_PROPOSALS=""
SUMMARY_ONLY_PROPOSALS=""
if [[ "${PROPOSAL_COUNT}" -gt 0 ]]; then
  for i in $(seq 0 $((PROPOSAL_COUNT - 1))); do
    TARGET_REPO=$(jq -r ".proposals[$i].target_repo" "${RESULT_FILE}")
    TITLE=$(jq -r ".proposals[$i].title" "${RESULT_FILE}")
    # Jira Cloud rejects a summary over 255 characters or containing a line
    # break, and the schema permits both (maxLength 256, newlines allowed), so
    # normalize once here: the in-run title set, the duplicate search and the
    # create all then use the value Jira stores.
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      TITLE_RAW="${TITLE}"
      if ! TITLE=$(_retro_jira_normalize_summary "${TITLE_RAW}"); then
        echo "ERROR: proposal[$i].title could not be normalized for the Jira summary limit" >&2
        exit 1
      fi
      if [[ -z "${TITLE}" ]]; then
        echo "ERROR: proposal[$i].title is empty after trimming for Jira" >&2
        exit 1
      fi
      if [[ "${TITLE}" != "${TITLE_RAW}" ]]; then
        echo "::warning::proposal[$i] title normalized to the Jira summary limit (${RETRO_JIRA_SUMMARY_MAX_CHARS} characters, single line)"
      fi
    fi
    SAFE_TITLE=$(_gha_sanitize "${TITLE}")

    # Deterministic gate: reject "Evidence for" proposals.
    # The retro-analysis skill instructs the agent not to file these, but the
    # agent ignores the instruction frequently enough that a post-script gate
    # is needed. See fullsend-ai/fullsend#3881.
    TITLE_LOWER=$(printf '%s' "${TITLE}" | tr '[:upper:]' '[:lower:]')
    if [[ "${TITLE_LOWER}" =~ ^evidence[[:space:]]+(for|of)[[:space:]]+([\#!]) ]] || \
       [[ "${TITLE_LOWER}" =~ ^evidence: ]] || \
       [[ "${TITLE_LOWER}" =~ ^additional[[:space:]]+evidence ]]; then
      echo "::warning::proposal[$i] rejected — title matches evidence-for pattern: ${SAFE_TITLE}. Folding into summary."
      EVIDENCE_NOTES="${EVIDENCE_NOTES}
- **${TITLE}** (${TARGET_REPO}): $(jq -r ".proposals[$i].what_happened | split(\"\\n\")[0]" "${RESULT_FILE}")"
      FILTERED_COUNT=$((FILTERED_COUNT + 1))
      continue
    fi

    if [[ "${RETRO_MODE}" == "summary_only" ]]; then
      echo "Mode is summary_only — skipping issue creation for proposal[$i] (${SAFE_TITLE})"
      SUMMARY_ONLY_PROPOSALS="${SUMMARY_ONLY_PROPOSALS}
- **${TITLE}** (\`${TARGET_REPO}\`): $(jq -r ".proposals[$i].what_happened | split(\"\\n\")[0]" "${RESULT_FILE}")"
      SUMMARY_ONLY_COUNT=$((SUMMARY_ONLY_COUNT + 1))
      continue
    fi

    # Dedup-receipt gate: skip proposals without a well-formed duplicate-search
    # receipt. This is the enforcement for #1730 — related_issues is optional in
    # the schema (a missing/weak receipt must skip only its own proposal, not
    # fail whole-result validation and drop valid siblings and the summary), so
    # the gate validates the full receipt shape here, on both the validated and
    # fallback (no FULLSEND_VALIDATED_ITERATION_DIR) paths. The shape check is
    # exhaustive because the body builder below iterates searched and found and
    # concatenates note: a non-array searched or a non-string note would abort
    # BODY=$(...) under `set -e` mid-loop, after earlier proposals were filed.
    # Requirements: searched is an array of >= 2 distinct, non-blank strings;
    # found (if present) is an array; note (if present) is a string.
    if ! jq -e "
      .proposals[$i].related_issues as \$r |
      (\$r | type) == \"object\"
      and (\$r.searched | type) == \"array\"
      and (\$r.searched | length) >= 2
      and (\$r.searched | map(select(type == \"string\" and (gsub(\"^\\\\s+|\\\\s+\$\"; \"\") | length > 0))) | length) == (\$r.searched | length)
      and (\$r.searched | unique | length) == (\$r.searched | length)
      and ((\$r | has(\"found\") | not) or (\$r.found | type) == \"array\")
      and ((\$r | has(\"note\") | not) or (\$r.note | type) == \"string\")
    " "${RESULT_FILE}" >/dev/null 2>&1; then
      echo "::warning::proposal[$i] not filed — missing or malformed dedup receipt (related_issues.searched must be at least 2 distinct non-empty phrases). Folding into summary."
      RECEIPT_COUNT=$((RECEIPT_COUNT + 1))
      RECEIPT_SKIPPED="${RECEIPT_SKIPPED}
- **${TITLE}** (${TARGET_REPO}): $(jq -r ".proposals[$i].what_happened | split(\"\\n\")[0]" "${RESULT_FILE}")"
      continue
    fi

    # A related in-flight link needs an explanation of why this proposal is
    # orthogonal or conflicting. Malformed data skips only its own proposal.
    if ! jq -e --argjson i "$i" '
      .proposals[$i] |
      ((has("orthogonal_rationale") | not) or
        (.orthogonal_rationale | type == "string" and length >= 10 and length <= 2048)) and
      ((.related_issues | has("related_in_flight") | not) or
        ((.related_issues.related_in_flight | type == "array") and
         (.related_issues.related_in_flight | length <= 4) and
         all(.related_issues.related_in_flight[];
           type == "string" and test("^https://[A-Za-z0-9./_%?=&:#-]+$") and length <= 512) and
         ((.related_issues.related_in_flight | length == 0) or
          (.orthogonal_rationale | type == "string" and length >= 10))))
    ' "${RESULT_FILE}" >/dev/null 2>&1; then
      echo "::warning::proposal[$i] not filed — invalid in-flight context or missing orthogonal rationale"
      INFLIGHT_SKIPPED="${INFLIGHT_SKIPPED}
- **${TITLE}** (${TARGET_REPO}): invalid in-flight context; review agent-result.json"
      INFLIGHT_COUNT=$((INFLIGHT_COUNT + 1))
      continue
    fi

    # Build the issue body from the four sections, plus the dedup receipt.
    # Numeric forge references become full URLs. On GitHub use the run's
    # server origin (GITHUB_SERVER_URL), so a GitHub Enterprise deployment
    # links to its own repos rather than github.com.
    GH_ORIGIN=""
    if [[ "${FULLSEND_FORGE}" == "github" ]]; then
      GH_ORIGIN=$(_github_server_url 2>/dev/null || echo "https://github.com")
    fi
    # Kept out of the jq program so the Jira size cap below can re-append the
    # same footer after truncating.
    BODY_FOOTER=$(printf '\n\n---\n_Generated by retro agent from %s_' "${ORIGINATING_URL}")
    BODY=$(jq -r --arg footer "${BODY_FOOTER}" --arg tracker "${FULLSEND_TRACKER}" --arg tr "${TARGET_REPO}" --arg forge "${FULLSEND_FORGE}" --arg gl_host "${GITLAB_HOST:-${CI_SERVER_HOST:-}}" --arg gh_origin "${GH_ORIGIN}" "
      .proposals[$i] |
      \"## What happened\n\n\" + .what_happened +
      \"\n\n## What could go better\n\n\" + .what_could_go_better +
      \"\n\n## Proposed change\n\n\" + .proposed_change +
      (if \$tracker == \"jira\" then \"\n\n**Target repository:** \" + \$tr else \"\" end) +
      \"\n\n## Validation criteria\n\n\" + .validation_criteria +
      (if .orthogonal_rationale then
        \"\n\n## Active architectural context\n\n\" + .orthogonal_rationale +
        (if (.related_issues.related_in_flight // []) | length > 0 then
          \"\n\nRelated work: \" + (.related_issues.related_in_flight | join(\", \"))
         else \"\" end)
       else \"\" end) +
      \"\n\n## Related issues checked\n\nSearched: \" +
      (.related_issues.searched | join(\"; \")) +
      (if (.related_issues.found // []) | length > 0 then
        \"\nConsidered: \" + (.related_issues.found | map(
          if type == \"number\" then
            (if \$tracker == \"jira\" then
              (if \$forge == \"gitlab\" then
                (if (\$gl_host // \"\") != \"\" then \"https://\" + \$gl_host + \"/\" + \$tr + \"/-/issues/\" + tostring
                 else \$tr + \"#\" + tostring end)
               else (if \$gh_origin != \"\" then \$gh_origin else \"https://github.com\" end) + \"/\" + \$tr + \"/issues/\" + tostring end)
             else \"#\" + tostring end)
          else tostring end
        ) | join(\", \")) +
        (if .related_issues.note then \"\n\" + .related_issues.note else \"\" end)
      else
        \"\nNo overlapping issues found.\"
      end) +
      \$footer
    " "${RESULT_FILE}")

    # A body the CLI refuses is a proposal that never gets filed, so cap it at
    # the limit the CLI enforces rather than letting the create fail.
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      FITTED_BODY=$(_retro_jira_fit_body "${BODY}" "${BODY_FOOTER}")
      if [[ "${FITTED_BODY}" != "${BODY}" ]]; then
        echo "::warning::proposal[$i] body exceeded the Jira ${RETRO_JIRA_BODY_MAX_BYTES}-byte limit and was truncated (${SAFE_TITLE})"
      fi
      BODY="${FITTED_BODY}"
    fi

    # TODO(#833): Remove this warning once per-repo customization is stable.
    # Depends on: #195, #179, #419, PR #792, PR #799.
    if [[ "${TARGET_REPO}" == */.fullsend ]]; then
      echo "::warning::proposal[$i] targets a .fullsend repo (${TARGET_REPO}). Filing in .fullsend repos is discouraged until per-repo customization patterns are stable. Consider filing in the source repo or fullsend-ai/fullsend upstream instead."
    fi

    # Jira rerun protection: skip if an issue with the same summary exists.
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      if [[ "${JIRA_PREFLIGHT_STATE}" == "unknown" ]]; then
        if tracker_validate_create; then
          JIRA_PREFLIGHT_STATE="ok"
        else
          JIRA_PREFLIGHT_STATE="failed"
        fi
      fi
      if [[ "${JIRA_PREFLIGHT_STATE}" != "ok" ]]; then
        FAILED_COUNT=$((FAILED_COUNT + 1))
        echo "::warning::fullsend CLI preflight failed for Jira project ${RETRO_JIRA_PROJECT} — cannot create issues"
        FAILED_PROPOSALS="${FAILED_PROPOSALS}
- **${TITLE}** (\`${RETRO_JIRA_PROJECT}\`)"
        continue
      fi

      # An issue this run already filed (or already found) is the one case the
      # duplicate search cannot see: the tracker's search index lags behind
      # writes.
      if _retro_jira_title_seen "${TITLE}"; then
        EXISTING_COUNT=$((EXISTING_COUNT + 1))
        EXISTING_URL=$(_retro_jira_title_url "${TITLE}")
        echo "Skipping proposal[$i] (${SAFE_TITLE}) — an issue with this summary was already filed or found in this run: ${EXISTING_URL}"
        EXISTING_ISSUES="${EXISTING_ISSUES}- [${TITLE}](${EXISTING_URL}) (in \`${RETRO_JIRA_PROJECT}\`)
"
        continue
      fi
      if ! EXISTING_URL=$(tracker_find_existing_issue "${TITLE}"); then
        FAILED_COUNT=$((FAILED_COUNT + 1))
        echo "::warning::Jira duplicate check failed for proposal[$i] (${SAFE_TITLE}) — refusing to create issue"
        FAILED_PROPOSALS="${FAILED_PROPOSALS}
- **${TITLE}** (\`${RETRO_JIRA_PROJECT}\`)"
        continue
      fi
      if [[ -n "${EXISTING_URL}" ]]; then
        EXISTING_COUNT=$((EXISTING_COUNT + 1))
        echo "Skipping proposal[$i] (${SAFE_TITLE}) — already exists in Jira: ${EXISTING_URL}"
        _retro_jira_record_title "${TITLE}" "${EXISTING_URL}"
        EXISTING_ISSUES="${EXISTING_ISSUES}- [${TITLE}](${EXISTING_URL}) (in \`${RETRO_JIRA_PROJECT}\`)
"
        continue
      fi
    fi

    SAFE_TITLE=$(_gha_sanitize "${TITLE}")
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      ISSUE_TARGET="${RETRO_JIRA_PROJECT}"
      echo "Filing issue in Jira ${RETRO_JIRA_PROJECT}: ${SAFE_TITLE}"
    else
      ISSUE_TARGET="${TARGET_REPO}"
      echo "Filing issue in ${TARGET_REPO}: ${SAFE_TITLE}"
    fi

    # A refused destination or a failed creation is non-fatal: record it,
    # keep filing the remaining proposals, and report it in the summary
    # comment. The CLI exits ISSUES_CLI_DENIED_RC when allowed_targets or the
    # tracker refuses the destination; that proposal is reported as skipped,
    # and any other failure as a failed creation.
    CREATE_RC=0
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      ISSUE_LABELS="${RETRO_JIRA_LABELS-fs:triage:ready}"
    else
      ISSUE_LABELS="fs:triage:ready"
    fi
    ISSUE_URL=$(forge_create_issue "${TARGET_REPO}" "${TITLE}" "${BODY}") || CREATE_RC=$?
    if [[ ${CREATE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
      ALLOWLIST_COUNT=$((ALLOWLIST_COUNT + 1))
      echo "::warning::Did not create an issue in '$(_gha_sanitize "${ISSUE_TARGET}")' for proposal[$i] (${SAFE_TITLE}) — destination not allowed (see stderr for details)"
      SKIPPED_TARGETS="${SKIPPED_TARGETS}
- **${TITLE}** (\`${ISSUE_TARGET}\`)"
      continue
    elif [[ ${CREATE_RC} -ne 0 ]]; then
      FAILED_COUNT=$((FAILED_COUNT + 1))
      SAFE_OUTPUT=$(_gha_sanitize "${ISSUE_URL}")
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        echo "::warning::Failed to create Jira issue in ${RETRO_JIRA_PROJECT} for proposal[$i] (${SAFE_TITLE}): ${SAFE_OUTPUT}"
      else
        echo "::warning::Failed to create issue in ${TARGET_REPO} for proposal[$i] (${SAFE_TITLE}): ${SAFE_OUTPUT}"
      fi
      FAILED_PROPOSALS="${FAILED_PROPOSALS}
- **${TITLE}** (\`${ISSUE_TARGET}\`)"
      continue
    fi

    # Labels are applied after the create: the label event is what
    # dispatches triage for the new issue. A failed label update leaves the
    # issue filed, so it is only a warning.
    if ! tracker_apply_labels "${ISSUE_URL}" "${ISSUE_LABELS}" "${TARGET_REPO}"; then
      SAFE_URL=$(_gha_sanitize "${ISSUE_URL}")
      echo "::warning::Issue created but failed to apply label for proposal[$i] (${SAFE_TITLE}): ${SAFE_URL}"
    fi

    echo "Created: ${ISSUE_URL}"
    FILED_COUNT=$((FILED_COUNT + 1))
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      _retro_jira_record_title "${TITLE}" "${ISSUE_URL}"
      ISSUE_LINKS="${ISSUE_LINKS}- [${TITLE}](${ISSUE_URL}) (in \`${RETRO_JIRA_PROJECT}\`)
"
    else
      ISSUE_LINKS="${ISSUE_LINKS}- [${TITLE}](${ISSUE_URL}) (in \`${TARGET_REPO}\`)
"
    fi
  done
fi

# Post summary comment on the originating PR/issue.
SUMMARY=$(jq -r '.summary // empty' "${RESULT_FILE}")
if [[ -z "${SUMMARY}" ]]; then
  echo "ERROR: .summary is missing or empty in agent result" >&2
  exit 1
fi

if [[ ${FILTERED_COUNT} -gt 0 ]]; then
  echo "${FILTERED_COUNT} proposal(s) filtered (evidence-for pattern)"
fi

COMMENT="${SUMMARY}"
if [[ -n "${ISSUE_LINKS}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals filed\n\n%s' "${COMMENT}" "${ISSUE_LINKS}")
fi
if [[ -n "${EXISTING_ISSUES}" ]]; then
  # No issue was created for these: the duplicate check found an existing one,
  # or an earlier proposal in this run already filed the same summary.
  COMMENT=$(printf '%s\n\n### Already filed (existing issue)\n\nNo new issue was created for these; an issue with the same summary already exists:\n%s' "${COMMENT}" "${EXISTING_ISSUES}")
fi
if [[ -n "${SUMMARY_ONLY_PROPOSALS}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals (issue creation disabled)\n%s' "${COMMENT}" "${SUMMARY_ONLY_PROPOSALS}")
fi
if [[ -n "${FAILED_PROPOSALS}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals not filed (issue creation failed)\n\nFile manually; see the post-retro logs for the error:\n%s' "${COMMENT}" "${FAILED_PROPOSALS}")
fi
if [[ -n "${EVIDENCE_NOTES}" ]]; then
  COMMENT=$(printf '%s\n\n### Evidence notes (not filed as issues)\n%s' "${COMMENT}" "${EVIDENCE_NOTES}")
fi
if [[ -n "${SKIPPED_TARGETS}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals skipped (target repo not allowed)\n\nFile manually, or add the destination to the `allowed_targets` of the tracker connection in config.yaml:\n%s' "${COMMENT}" "${SKIPPED_TARGETS}")
fi
if [[ -n "${RECEIPT_SKIPPED}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals skipped (no dedup receipt)\n\nNot filed because they did not record a valid duplicate search (`related_issues`). Re-run retro, or search for duplicates and file manually:\n%s' "${COMMENT}" "${RECEIPT_SKIPPED}")
fi
if [[ -n "${INFLIGHT_SKIPPED}" ]]; then
  COMMENT=$(printf '%s\n\n### Proposals skipped (invalid in-flight context)\n\nNot filed because related in-flight links were missing an orthogonal rationale or were malformed. Re-run retro after recording why the active work does not cover this finding:\n%s' "${COMMENT}" "${INFLIGHT_SKIPPED}")
fi

if [[ -n "${INFLIGHT_SUMMARY}" ]]; then
  # The helper budgets each entry in bytes. Put dispositions first so even
  # a long narrative cannot erase them from a size-limited Jira comment.
  COMMENT=$(printf '%s\n\n%s' "${INFLIGHT_SUMMARY}" "${COMMENT}")
fi
# Only the triage post-script may post a live triage-state marker: on GitLab
# one Analyst token serves the review, triage, prioritize, retro and scribe
# roles, so a retro note from the same account would pass agents/triage.md
# step 2e's author check. Escape every state marker and "Previous run" fold
# summary the agent text carries, before the truncation measures the limit.
COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1
printf '%s\n' "${COMMENT}" > retro-summary.md

if [[ "${RETRO_MODE}" != "issues_only" ]]; then
  # Truncate to the forge-specific comment limit. Jira's limit is enforced by
  # the CLI in bytes, so that path measures bytes and cuts on a code-point
  # boundary; the forge limits count characters.
  TRUNCATION_SUFFIX=$'\n\n...(truncated)'
  if [[ "${JIRA_ORIGINATING:-false}" == "true" ]]; then
    COMMENT=$(_retro_jira_fit_comment "${COMMENT}" "${TRUNCATION_SUFFIX}")
  else
    MAX_COMMENT_LEN=$(forge_get_comment_max_len)
    if [[ ${#COMMENT} -gt ${MAX_COMMENT_LEN} ]]; then
      COMMENT="${COMMENT:0:$((MAX_COMMENT_LEN - ${#TRUNCATION_SUFFIX}))}"${TRUNCATION_SUFFIX}
    fi
  fi

  echo "Posting summary comment on ${ORIGIN_LABEL}"
  # Note: we handle 401/403 inline rather than relying on github-api-csma.sh
  # because the intent is different. CSMA retries rate-limited requests; here
  # we want graceful degradation when the token permanently lacks permission
  # to comment on a specific repo. Retrying a 403 permission error is futile.
  COMMENT_OUTPUT=""
  COMMENT_EXIT=0
  COMMENT_OUTPUT=$(forge_post_comment "${ORIGINATING_REPO}" "${ORIGINATING_NUMBER}" "${COMMENT}") || COMMENT_EXIT=$?

  if [[ ${COMMENT_EXIT} -ne 0 ]]; then
    # Treat 401/403 as non-fatal — the token lacks permission to comment on
    # this repo, but the core deliverables (analysis + proposal issues) are
    # already complete. See #2305.
    #
    # The forge helpers prefix the status code ("HTTP 403", "error: 401"), so
    # keep that match narrow: an unrelated forge failure that merely contains
    # the word "forbidden" stays fatal. The fullsend Jira CLI instead reports
    # permission failures as words or a bare status code, so widen the match —
    # ignoring -NNN issue-key suffixes and digit runs — only when the comment
    # target is Jira.
    PERMISSION_DENIED=false
    if [[ "${JIRA_ORIGINATING:-false}" == "true" ]]; then
      if echo "${COMMENT_OUTPUT}" | grep -qiE '(^|[^A-Za-z0-9-])40[13]([^0-9]|$)|unauthorized|forbidden'; then
        PERMISSION_DENIED=true
      fi
    elif echo "${COMMENT_OUTPUT}" | grep -qE "HTTP (401|403)|error: (401|403)"; then
      PERMISSION_DENIED=true
    fi

    if [[ "${PERMISSION_DENIED}" == "true" ]]; then
      # Sanitize before interpolating into GHA workflow command to prevent
      # injecting ::set-output or ::save-state directives via crafted responses.
      SAFE_OUTPUT=$(_gha_sanitize "${COMMENT_OUTPUT}")
      echo "::warning::Could not post summary comment to ${ORIGIN_LABEL}: insufficient permissions (${SAFE_OUTPUT}). Skipping."
      if [[ $((SUPPRESSED_COUNT + UNVERIFIED_COUNT)) -gt 0 ]]; then
        echo "ERROR: findings were not published; inspect retro-summary.md and RETRO_INFLIGHT_REPORT in the run logs" >&2
        exit 1
      fi
    else
      # Sanitize before echoing to prevent GHA workflow command injection.
      SAFE_OUTPUT=$(_gha_sanitize "${COMMENT_OUTPUT}")
      echo "ERROR: failed to post summary comment on ${ORIGIN_LABEL}: ${SAFE_OUTPUT}"
      exit 1
    fi
  fi
else
  echo "Mode is issues_only — skipping summary comment posting"
  if [[ -n "${INFLIGHT_SUMMARY}" ]]; then
    echo "In-flight findings retained in retro-summary.md, retro-inflight-report.json and RETRO_INFLIGHT_REPORT logs (issues_only does not publish comments)"
  fi
  if [[ -n "${FAILED_PROPOSALS}" || -n "${SKIPPED_TARGETS}" || -n "${RECEIPT_SKIPPED}" || -n "${INFLIGHT_SKIPPED}" ]]; then
    echo "ERROR: issues_only mode encountered proposal failures or skipped targets without summary report" >&2
    exit 1
  fi
fi

if [[ "${UNVERIFIED_COUNT}" -gt 0 ]]; then
  echo "ERROR: ${UNVERIFIED_COUNT} unverified suppression(s) need review; re-run retro or inspect the preserved findings" >&2
  exit 1
fi

echo "Post-retro complete."
