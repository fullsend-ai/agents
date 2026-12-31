#!/usr/bin/env bash
# GENERATED from post-triage.src.sh — DO NOT EDIT. Run: make script-build
# post-triage.sh — Parse triage agent JSON output and perform mutations.
#
# Runs on the host after sandbox cleanup. Working directory is the fullsend
# run output directory (e.g., /tmp/fullsend/agent-triage-<id>/iteration-1/).
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the issue
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Jira-sourced runs: when FULLSEND_WORK_ITEM_SOURCE is "jira", results are
# written to the Jira issue at FULLSEND_WORK_ITEM_URL (exported by
# `fullsend run`), and FULLSEND_WORK_ITEM_KEY must match that URL.
#
# The agent writes its decision to output/agent-result.json (relative to
# the iteration directory). This script finds the most recent iteration's output.
#
# Issue creation, moves and label changes go through `fullsend issues
# create`, `move`, `add-label` and `remove-label`, which enforce the effective
# allowed_targets policy (see lib/issues-cli.lib.sh). A refused destination is
# reported and the run continues; other failures stay visible.
#
# IMPORTANT: Label changes must not use issue edit commands. On GitHub,
# gh issue edit uses PATCH /issues/{number} which fires issues.edited,
# re-triggering the triage dispatch in the shim workflow. The CLI label
# commands use the labels API (POST/DELETE /issues/{number}/labels), which
# only fires issues.labeled/issues.unlabeled, avoiding the re-triage loop.

set -euo pipefail

# Route Jira-sourced runs to the originating Jira issue. Refuse to run when an
# explicit tracker or ISSUE_URL points elsewhere, so results never land on a
# different work item.
if [[ "${FULLSEND_WORK_ITEM_SOURCE:-}" == "jira" ]]; then
  if [[ -n "${FULLSEND_TRACKER:-}" && "${FULLSEND_TRACKER}" != "jira" ]]; then
    echo "ERROR: FULLSEND_WORK_ITEM_SOURCE is jira but FULLSEND_TRACKER selects a different tracker" >&2
    exit 1
  fi
  FULLSEND_TRACKER="jira"
  if [[ -z "${FULLSEND_WORK_ITEM_URL:-}" || -z "${FULLSEND_WORK_ITEM_KEY:-}" ]]; then
    echo "ERROR: FULLSEND_WORK_ITEM_URL and FULLSEND_WORK_ITEM_KEY are required for a Jira-sourced run" >&2
    exit 1
  fi
  if [[ -n "${ISSUE_URL:-}" && "${ISSUE_URL}" != "${FULLSEND_WORK_ITEM_URL}" ]]; then
    echo "ERROR: ISSUE_URL does not match FULLSEND_WORK_ITEM_URL for a Jira-sourced run" >&2
    exit 1
  fi
  ISSUE_URL="${FULLSEND_WORK_ITEM_URL}"
fi

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/triage-ops.lib.sh
# BEGIN bundled: lib/triage-ops.lib.sh
# shellcheck shell=bash
# triage-ops.lib.sh — Tracker-dispatch wrapper for triage operations.
#
# Sources the correct tracker-specific ops based on FULLSEND_TRACKER
# (falling back to FULLSEND_FORGE if FULLSEND_TRACKER is unset).
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${TRIAGE_OPS_SH_LOADED:-}" ]] && return 0
TRIAGE_OPS_SH_LOADED=1

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"

case "${FULLSEND_TRACKER:-}" in
  github)
# BEGIN bundled: lib/github-triage-ops.lib.sh
# shellcheck shell=bash
# github-triage-ops.lib.sh — GitHub forge operations for triage scripts.
#
# Bundled into pre-triage.sh and post-triage.sh via triage-ops.lib.sh.
# Closing uses the gh CLI. Issue creation, comments, label reads and label
# changes on issues go through the fullsend CLI (triage-ops.lib.sh).
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO         — owner/repo (e.g., "org/repo")
#   ISSUE_NUMBER — issue number
#
# Expected env vars:
#   ISSUE_URL    — HTML URL of the issue
#   GH_TOKEN     — GitHub token with issues read/write scope

[[ -n "${GITHUB_TRIAGE_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_TRIAGE_OPS_SH_LOADED=1

# --- URL handling ---

# Prints the GitHub web origin the run executes against, without a trailing
# slash: GITHUB_SERVER_URL (set by GitHub Actions) or https://github.com.
_github_triage_server_url() {
  local server="${GITHUB_SERVER_URL:-https://github.com}"
  printf '%s\n' "${server%/}"
}

tracker_validate_issue_url() {
  local server
  server=$(_github_triage_server_url)
  if [[ ! "${server}" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ]]; then
    echo "ERROR: GITHUB_SERVER_URL is not an HTTPS origin (https://host[:port]): ${server}" >&2
    return 1
  fi
  # Literal prefix match (including the trailing slash) so look-alike hosts
  # that merely start with the configured host are rejected.
  local path="${ISSUE_URL#"${server}/"}"
  if [[ "${path}" == "${ISSUE_URL}" ]] \
      || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/issues/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected pattern: ${ISSUE_URL}" >&2
    return 1
  fi
}

tracker_parse_issue_url() {
  local server path
  server=$(_github_triage_server_url)
  path="${ISSUE_URL#"${server}/"}"
  REPO="${path%%/issues/*}"
  ISSUE_NUMBER=$(basename "${ISSUE_URL}")
}

# --- Issues ---

# `fullsend issues transition` closes GitHub issues without a close reason
# (its --resolution is Jira only), so the duplicate / not planned /
# completed reason still needs gh.
tracker_close_issue() {
  local reason="$1"
  gh issue close "${ISSUE_NUMBER}" --repo "${REPO}" --reason "${reason}"
}
# END bundled: lib/github-triage-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-triage-ops.lib.sh
# shellcheck shell=bash
# gitlab-triage-ops.lib.sh — GitLab forge operations for triage scripts.
#
# Bundled into pre-triage.sh and post-triage.sh via triage-ops.lib.sh.
# Issue creation, comments, closing, label reads and label changes on
# issues go through the fullsend CLI (triage-ops.lib.sh).
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO           — plain project path (e.g., "group/project")
#   ISSUE_NUMBER   — issue IID
#
# Expected env vars:
#   ISSUE_URL      — HTML URL of the issue
#   GITLAB_TOKEN   — GitLab personal/project access token
#   CI_SERVER_HOST — GitLab CI predefined variable (set by runner)
#   CI_SERVER_URL  — GitLab CI predefined variable; API origin, including
#                    any non-default port (falls back to
#                    https://${CI_SERVER_HOST} when unset)
#
# Token scopes: GITLAB_TOKEN requires minimum scopes:
#   - api (read/write issues, labels, notes, merge requests)
#   Prefer project access tokens scoped to the target project over
#   personal access tokens with broader access.
#
# Token identity: GITLAB_TOKEN must resolve to an identity the fullsend
# GitLab dispatcher's bot detection recognizes (project access token or
# configured bot user). Label writes bump the issue's updated_at; the
# dispatcher's isBotEvent filter prevents re-triggering triage only if the
# token owner is recognized as a bot.

[[ -n "${GITLAB_TRIAGE_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_TRIAGE_OPS_SH_LOADED=1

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

# --- URL handling ---

tracker_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^(https://[a-zA-Z0-9._-]+(:[0-9]+)?)(/[a-zA-Z0-9._-]+)+/-/(issues|work_items)/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected GitLab pattern: $(_gha_sanitize "${ISSUE_URL}")" >&2
    return 1
  fi
  local origin="${BASH_REMATCH[1]}"
  _validate_gitlab_origin "${origin}" || return 1
}

tracker_parse_issue_url() {
  # Extract project path and issue IID from URL.
  # e.g., https://gitlab.com/group/subgroup/project/-/issues/42
  # e.g., https://gitlab.com/group/subgroup/project/-/work_items/42
  # The origin, including any port, is checked by tracker_validate_issue_url.
  REPO=$(echo "${ISSUE_URL}" | sed -E 's#^https://[^/]+/(.+)/-/(issues|work_items)/[0-9]+$#\1#')
  ISSUE_NUMBER=$(basename "${ISSUE_URL}")
}

# --- Issues ---

tracker_close_issue() {
  local _reason="$1"  # GitLab has no close reason; accepted for interface parity
  if ! issues_cli transition --project "${REPO}" --number "${ISSUE_NUMBER}" \
    --state closed > /dev/null; then
    echo "ERROR: failed to close issue #${ISSUE_NUMBER} in ${REPO}" >&2
    return 1
  fi
}
# END bundled: lib/gitlab-triage-ops.lib.sh
    ;;
  jira)
# BEGIN bundled: lib/jira-triage-ops.lib.sh
# shellcheck shell=bash
# jira-triage-ops.lib.sh — Jira Cloud tracker operations for triage scripts.
#
# Bundled into pre-triage.sh and post-triage.sh via triage-ops.lib.sh.
# Transitions use curl against the Jira Cloud REST API v3. Issue creation,
# comments, label reads and changes, and component changes go through the
# fullsend CLI (triage-ops.lib.sh).
#
# Jira Cloud only (v1): the issue host must match *.atlassian.net. Jira
# Server/Data Center is not supported.
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO           — Jira project key (e.g., "PROJ")
#   ISSUE_NUMBER   — full Jira issue key (e.g., "PROJ-123")
#   JIRA_ISSUE_NUM — numeric issue suffix (e.g., "123"), for the
#                    `fullsend issues` CLI's --number flag
#   JIRA_BASE_URL  — Jira instance base URL (e.g., "https://myteam.atlassian.net")
#
# Expected env vars:
#   ISSUE_URL       — HTML URL of the issue (https://<host>.atlassian.net/browse/PROJ-123)
#   JIRA_TOKEN      — Jira API token (the triage harness maps
#                     FULLSEND_JIRA_TOKEN to it). Or, instead of it:
#   FULLSEND_JIRA_CLIENT_ID, FULLSEND_JIRA_CLIENT_SECRET
#                   — service-account OAuth 2.0 client credentials. REST
#                     calls then use an access token minted on the runner
#                     and need JIRA_API_URL. Setting both modes fails.
#   JIRA_USER_EMAIL — (optional) bot-user email (the triage harness maps
#                     FULLSEND_JIRA_EMAIL to it). When set, requests use
#                     Basic auth with email and token; when unset or
#                     empty, Bearer auth with a service-account token.
#                     See lib/jira-auth.lib.sh.
#   FULLSEND_DIR    — .fullsend directory whose config.yaml holds
#                     tracker.jira, for the `fullsend issues` shell-outs
#   JIRA_API_URL    — (optional) where REST calls go, e.g. the Atlassian
#                     API gateway https://api.atlassian.com/ex/jira/<cloudId>
#                     that `fullsend run` resolves and exports. Falls back
#                     to JIRA_BASE_URL when unset (older fullsend releases),
#                     except with client credentials, which require it.
#                     Browse links always use JIRA_BASE_URL.
#
# The `fullsend issues` CLI reads its credentials from FULLSEND_JIRA_TOKEN
# and, for a bot user, FULLSEND_JIRA_EMAIL, and its Jira site and API
# gateway from tracker.jira in --fullsend-dir. jira_auth_fullsend passes
# the same token and email to it, or the client credentials, so one set of
# credentials covers both the raw REST calls in this file and the
# `fullsend` shell-outs in triage-ops.lib.sh.
#
# Optional env vars:
#   JIRA_DUPLICATE_TRANSITION   — transition name for the "duplicate" action
#   JIRA_NOT_PLANNED_TRANSITION — transition name for the "not planned" action
#   JIRA_SPLIT_TRANSITION       — transition name for the "split" and
#                                 "completed" actions (both close with
#                                 GitHub reason "completed")
#   JIRA_CREATE_ISSUE_TYPE      — issue type name for cross-project issue
#                                 creation (default: "Task")

[[ -n "${JIRA_TRIAGE_OPS_SH_LOADED:-}" ]] && return 0
JIRA_TRIAGE_OPS_SH_LOADED=1

# Validate credentials at source time — fails once, early, on unredirected
# stderr, before any call site can swallow the diagnostic with 2>/dev/null.
# Matches the idiom pre-triage.src.sh / post-triage.src.sh already use for
# ISSUE_URL and FULLSEND_TRACKER.
# JIRA_USER_EMAIL is optional: without it, requests use Bearer auth.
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
jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || exit 1
if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
  echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
  exit 1
fi
# JIRA_API_URL is optional, but the credentials are sent to it, so refuse
# anything that is not https.
if [[ -n "${JIRA_API_URL:-}" && "${JIRA_API_URL}" != https://* ]]; then
  echo "ERROR: JIRA_API_URL must start with https://" >&2
  exit 1
fi
jira_auth_require_api_url || exit 1
# Client credentials: mint the access token here, in the script's own
# shell, so later REST calls reuse it. A failure is reported here and each
# REST call then fails on its own, keeping the caller's fail-open or
# fail-closed handling.
jira_auth_mint || true

# JIRA_BASE_URL is derived at runtime by tracker_parse_issue_url, so it
# cannot be validated at source time — keep a per-call guard for it.
_jira_require_vars() {
  if [[ -z "${JIRA_BASE_URL:-}" ]]; then echo "ERROR: JIRA_BASE_URL is not set" >&2; return 1; fi
}

# Print the base URL for REST calls: JIRA_API_URL when set, else
# JIRA_BASE_URL, with trailing slash(es) stripped.
_jira_api_base() {
  local base="${JIRA_API_URL:-${JIRA_BASE_URL}}"
  while [[ "${base}" == */ ]]; do
    base="${base%/}"
  done
  printf '%s\n' "${base}"
}

_jira_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift

  _jira_require_vars || return 1
  local api_base
  api_base=$(_jira_api_base) || return 1

  jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "Content-Type: application/json" \
    --request "${method}" \
    "${api_base}/rest/api/3${endpoint}" \
    "$@"
}

_jira_api_with_status() {
  local method="$1"
  shift
  local endpoint="$1"
  shift

  _jira_require_vars || return 1
  local api_base
  api_base=$(_jira_api_base) || return 1

  local err_file
  err_file=$(mktemp)
  local raw
  raw=$(jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "Content-Type: application/json" \
    --request "${method}" \
    --write-out '\n%{http_code}' \
    "${api_base}/rest/api/3${endpoint}" \
    "$@" 2>"${err_file}") || {
    echo "Jira API error: curl failed — $(grep -v '^::add-mask::' "${err_file}")" >&2
    rm -f "${err_file}"
    return 1
  }
  rm -f "${err_file}"
  local http_code
  http_code=$(echo "${raw}" | tail -1)
  local body
  body=$(echo "${raw}" | sed '$d')
  if [[ "${http_code}" -lt 200 || "${http_code}" -ge 300 ]]; then
    echo "Jira API error (HTTP ${http_code}): ${body}" >&2
    return 1
  fi
  echo "${body}"
}

# --- URL handling ---

tracker_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9_]*-[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected Jira pattern: ${ISSUE_URL}" >&2
    return 1
  fi
  local host
  host=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/]+)/.*|\1|')
  case "${host}" in
    *.atlassian.net) ;;
    *) echo "ERROR: Jira host '${host}' is not in the allowed host list" >&2; return 1 ;;
  esac
}

tracker_parse_issue_url() {
  local host
  host=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/]+)/.*|\1|')
  local parsed_base_url="https://${host}"
  # Strip trailing slash(es) from JIRA_BASE_URL so that a copy-pasted
  # "https://acme.atlassian.net/" matches the parsed "https://acme.atlassian.net".
  # Loop rather than a single ${VAR%/} so that "…net//" normalises too.
  while [[ -n "${JIRA_BASE_URL:-}" && "${JIRA_BASE_URL}" == */ ]]; do
    JIRA_BASE_URL="${JIRA_BASE_URL%/}"
  done
  if [[ -n "${JIRA_BASE_URL:-}" ]] && [[ "${JIRA_BASE_URL}" != "${parsed_base_url}" ]]; then
    echo "ERROR: JIRA_BASE_URL ('${JIRA_BASE_URL}') does not match ISSUE_URL host ('${parsed_base_url}') — refusing to redirect API calls to a different tenant" >&2
    return 1
  fi
  JIRA_BASE_URL="${parsed_base_url}"
  ISSUE_NUMBER=$(echo "${ISSUE_URL}" | sed -E 's|.*/browse/||')
  # shellcheck disable=SC2034 # REPO consumed by triage-ops.lib.sh
  REPO="${ISSUE_NUMBER%-*}"
  # shellcheck disable=SC2034 # JIRA_ISSUE_NUM consumed by triage-ops.lib.sh
  JIRA_ISSUE_NUM="${ISSUE_NUMBER##*-}"
}

# _jira_own_marked_comments MARKER — print, as a JSON array, every comment
# on the issue (all pages) that the posting account (GET /myself) wrote
# with the comment property fullsend.sticky-marker = {"marker": MARKER},
# each with an "_updated" sort key ([UTC seconds, nanoseconds, numeric
# id]). `fullsend issues post-comment` sets that
# property on the comment it posts: in fullsend v0.56.1-rc.1 (pinned in
# go.mod) and v0.56.1 it edits that comment in place, and on
# fullsend-ai/fullsend#9399 (head 5150c261) every run creates a new comment
# with it (internal/tracker/jira_client.go, CreateCommentWithMarker;
# internal/cli/issues.go, postJiraStickyComment). Jira writes times as
# "2026-11-17T10:00:00.000+0100"; RFC 3339 "Z" and "+01:00" forms, with or
# without fractional seconds, are accepted too (fullsend's
# jiraTimestampFormats). A time that does not parse is an error.
# GET /myself needs the read:jira-user scope on a scoped token (or the
# granular read:application-role:jira, read:group:jira, read:user:jira and
# read:avatar:jira scopes), which the scopes for posting a comment do not
# include.
_jira_own_marked_comments() {
  local marker="$1"
  local self
  if ! self=$(_jira_api_with_status GET "/myself" | jq -r '.accountId // empty'); then
    echo "ERROR: cannot resolve the posting account: GET /myself failed — on a scoped token it needs the read:jira-user scope (or the granular read:application-role:jira, read:group:jira, read:user:jira and read:avatar:jira scopes)" >&2
    return 1
  fi
  if [[ -z "${self}" ]]; then
    echo "ERROR: GET /myself returned no accountId" >&2
    return 1
  fi
  # Pages are collected in a file, never passed as arguments: a long
  # issue's comments would overflow the argument size limit.
  # Paging stops on an empty page, at "total" when the page gives one, and
  # otherwise on a page shorter than its maxResults. More than 100 pages
  # fails rather than reading part of the listing.
  local pages page count total page_size start_at=0 n_pages=0
  pages=$(mktemp) || return 1
  while :; do
    n_pages=$((n_pages + 1))
    if [[ ${n_pages} -gt 100 ]]; then
      echo "ERROR: the comment listing has more than 100 pages" >&2
      rm -f "${pages}"
      return 1
    fi
    if ! page=$(_jira_api_with_status GET "/issue/${ISSUE_NUMBER}/comment?expand=properties&orderBy=-created&maxResults=100&startAt=${start_at}") \
      || ! printf '%s\n' "${page}" >> "${pages}" \
      || ! count=$(jq -r '.comments // [] | length' <<<"${page}") \
      || ! total=$(jq -r '.total // "" | tostring' <<<"${page}") \
      || ! page_size=$(jq -r '.maxResults // 100' <<<"${page}"); then
      rm -f "${pages}"
      return 1
    fi
    start_at=$((start_at + count))
    if [[ ${count} -eq 0 ]]; then
      break
    elif [[ "${total}" =~ ^[0-9]+$ ]]; then
      [[ ${start_at} -lt ${total} ]] || break
    elif [[ ${count} -lt ${page_size} ]]; then
      break
    fi
  done
  jq -cs --arg self "${self}" --arg marker "${marker}" '
    def utc_key:
      . as $t
      | (capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.(?<f>[0-9]{1,9}))?(?<z>Z|(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2}))$")
         // error("unparsable Jira timestamp: \($t)"))
      | [ ((.d + "Z") | fromdateiso8601)
          - (if .z == "Z" then 0
             else (if .s == "+" then 1 else -1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60) end),
          (((.f // "") + "000000000")[0:9] | tonumber) ];
    [ .[] | .comments // [] | .[] | select(.author.accountId == $self)
      | select(any(.properties[]?; .key == "fullsend.sticky-marker" and (.value.marker? == $marker)))
      | (.id | tostring | tonumber? // 0) as $n
      | . + {_updated: (((.updated // .created // "") | utc_key) + [$n])} ]
  ' "${pages}" || { rm -f "${pages}"; return 1; }
  rm -f "${pages}"
}

# tracker_store_triage_state STATE_JSON MARKER — after the post, store the
# triage state on the comment just posted with MARKER, as its entity
# property fullsend.triage-state (ADF has no hidden text). `fullsend issues
# post-comment` prints no comment id, so the comment is the own one with
# MARKER updated last (an edit in place before fullsend-ai/fullsend#9399, a
# new comment after it); a tie goes to the highest comment id. A run with
# no state sets nothing. A time that does not parse, a listing that fails,
# or no matching comment fails the run, like every other Jira write.
tracker_store_triage_state() {
  local state="$1"
  local marker="$2"
  _jira_require_vars || return 1
  [[ -n "${state}" ]] || return 0
  local comments comment_id
  comments=$(_jira_own_marked_comments "${marker}") || {
    echo "ERROR: cannot store the triage state: the comment listing or a timestamp in it could not be read" >&2
    return 1
  }
  comment_id=$(jq -r 'max_by(._updated) | .id // empty' <<<"${comments}") || return 1
  if [[ -z "${comment_id}" ]]; then
    echo "ERROR: cannot store the triage state: no comment by this account carries ${marker}" >&2
    return 1
  fi
  _jira_api_with_status PUT "/comment/${comment_id}/properties/fullsend.triage-state" \
    --data "${state}" > /dev/null || {
    echo "ERROR: cannot store the triage state on comment ${comment_id}; setting a comment property needs the \"Edit own comments\" project permission and, for a scoped token, the write:jira-work scope (granular: write:comment.property:jira)" >&2
    return 1
  }
  echo "Stored the triage state on comment ${comment_id}"
}

# --- Issues ---

tracker_close_issue() {
  local reason="$1"
  local transition_var
  case "${reason}" in
    duplicate) transition_var="JIRA_DUPLICATE_TRANSITION" ;;
    "not planned") transition_var="JIRA_NOT_PLANNED_TRANSITION" ;;
    completed) transition_var="JIRA_SPLIT_TRANSITION" ;;
    *)
      echo "ERROR: unknown close reason '${reason}' — no Jira transition mapping" >&2
      return 1
      ;;
  esac

  local transition_name="${!transition_var:-}"
  if [[ -z "${transition_name}" ]]; then
    echo "ERROR: ${transition_var} is not set — cannot close issue ${ISSUE_NUMBER} via Jira transition for reason '${reason}'" >&2
    return 1
  fi

  local transitions
  transitions=$(_jira_api GET "/issue/${ISSUE_NUMBER}/transitions" 2>/dev/null) || {
    echo "ERROR: failed to list transitions for issue ${ISSUE_NUMBER}" >&2
    return 1
  }
  local transition_id
  transition_id=$(echo "${transitions}" | jq -r --arg name "${transition_name}" \
    '[.transitions[] | select(.name == $name)][0].id // empty')
  if [[ -z "${transition_id}" ]]; then
    echo "ERROR: transition '${transition_name}' (from ${transition_var}) is not available on issue ${ISSUE_NUMBER}" >&2
    return 1
  fi

  if ! _jira_api POST "/issue/${ISSUE_NUMBER}/transitions" \
    --data "$(jq -cn --arg id "${transition_id}" '{transition:{id:$id}}')" > /dev/null; then
    echo "ERROR: failed to transition issue ${ISSUE_NUMBER} via '${transition_name}'" >&2
    return 1
  fi
}
# END bundled: lib/jira-triage-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '${FULLSEND_TRACKER:-}' — pass --tracker <github|gitlab|jira> or set FULLSEND_TRACKER" >&2
    exit 1
    ;;
esac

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

# --- Issue creation and label changes (fullsend CLI) ---
#
# The CLI checks every destination against the effective allowed_targets
# policy. A refused change is reported and the run continues; any other
# failure stays fatal for label changes and is returned to the caller for
# issue creation. Call after tracker_parse_issue_url, with
# ISSUES_CLI_SOURCE_REPO set to REPO.

# Label changes the CLI refused on the triaged issue, one "- ..." line each.
TRIAGE_DENIED_LABELS=""
# "true" when the last label change was refused.
TRIAGE_LABEL_DENIED=false
# "true" when the last tracker_add_existing_label found no such label in the
# tracker and left the issue unchanged.
TRIAGE_LABEL_SKIPPED=false

# Print the CLI --number of the triaged issue: the numeric suffix of the Jira
# key, or the GitHub/GitLab issue number.
_triage_cli_number() {
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    printf '%s\n' "${JIRA_ISSUE_NUM}"
  else
    printf '%s\n' "${ISSUE_NUMBER}"
  fi
}

# _triage_label_change add|remove LABEL [CLI_ARGS...] — change LABEL on the
# triaged issue, passing CLI_ARGS to the CLI. Returns 0 when the change was
# made, refused (a refusal is logged and recorded in TRIAGE_DENIED_LABELS),
# or skipped by --only-if-exists (TRIAGE_LABEL_SKIPPED), 1 on any other
# failure. Adding a label the issue has, or removing one it lacks, succeeds
# without an update.
_triage_label_change() {
  local verb="$1" label="$2" rc=0
  shift 2
  TRIAGE_LABEL_DENIED=false
  TRIAGE_LABEL_SKIPPED=false
  issues_cli "${verb}-label" --project "${REPO}" --number "$(_triage_cli_number)" \
    --label "${label}" "$@" > /dev/null || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    return 0
  fi
  if [[ "${verb}" == "add" && ${rc} -eq ${ISSUES_CLI_SKIPPED_RC} ]]; then
    # shellcheck disable=SC2034 # read by post-triage after a label change
    TRIAGE_LABEL_SKIPPED=true
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    # shellcheck disable=SC2034 # read by post-triage after a label change
    TRIAGE_LABEL_DENIED=true
    echo "::warning::Did not ${verb} label '$(_gha_sanitize "${label}")' on issue $(_gha_sanitize "${ISSUE_NUMBER}"): refused by allowed_targets or the tracker (see stderr for details)"
    TRIAGE_DENIED_LABELS="${TRIAGE_DENIED_LABELS}
- \`${label}\` (${verb})"
    return 0
  fi
  echo "ERROR: failed to ${verb} label '${label}' on issue ${ISSUE_NUMBER} (fullsend issues ${verb}-label exited ${rc})" >&2
  return 1
}

# tracker_add_label LABEL [DESCRIPTION COLOR] — add LABEL, creating it when
# the tracker does not know it. DESCRIPTION and COLOR (six hex digits) apply
# only when the label is created; Jira labels have neither.
tracker_add_label() {
  local label="$1" description="${2:-}" color="${3:-}"
  local meta_args=()
  [[ -n "${description}" ]] && meta_args+=(--description "${description}")
  [[ -n "${color}" ]] && meta_args+=(--color "${color}")
  _triage_label_change add "${label}" ${meta_args[@]+"${meta_args[@]}"}
}

# tracker_add_existing_label LABEL — add LABEL only when the tracker already
# knows it (a repository, project or group label, or one in use on the Jira
# site). Otherwise the issue is left unchanged and TRIAGE_LABEL_SKIPPED is
# set to "true".
tracker_add_existing_label() {
  _triage_label_change add "$1" --only-if-exists
}

tracker_remove_label() {
  _triage_label_change remove "$1"
}

# --- Label reads and reset (fullsend CLI) ---

# tracker_list_issue_labels — print the triaged issue's labels, one per line,
# in the order `fullsend issues get` lists them. Fails when they cannot be
# read or the CLI returns no labels array.
tracker_list_issue_labels() {
  local issue
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || return 1
  if ! jq -e '.labels | type == "array" and all(.[]; type == "string")' \
      <<<"${issue}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues get returned no labels for issue ${ISSUE_NUMBER}" >&2
    return 1
  fi
  jq -r '.labels[]' <<<"${issue}"
}

# tracker_strip_labels LABEL... — remove each LABEL from the triaged issue, in
# order. A refused or failed removal is reported and the remaining labels are
# still removed; tracker_verify_labels_stripped decides whether the reset
# succeeded.
tracker_strip_labels() {
  local label
  for label in "$@"; do
    tracker_remove_label "${label}" || true
  done
}

# tracker_verify_labels_stripped LABEL... — fail when the triaged issue still
# carries any LABEL (exact match), naming those labels in issue order, or when
# its labels cannot be read.
tracker_verify_labels_stripped() {
  local current_labels current label remaining=""
  current_labels=$(tracker_list_issue_labels) || {
    echo "ERROR: cannot verify label state — fullsend issues get failed" >&2
    return 1
  }
  while IFS= read -r current; do
    [[ -z "${current}" ]] && continue
    for label in "$@"; do
      if [[ "${current}" == "${label}" ]]; then
        remaining="${remaining:+${remaining}, }${current}"
        break
      fi
    done
  done <<< "${current_labels}"
  if [[ -n "${remaining}" ]]; then
    echo "ERROR: triage labels still present after reset: ${remaining}" >&2
    return 1
  fi
}

# --- Components (fullsend CLI) ---
#
# Only Jira has project components. The CLI's component commands exit with
# ISSUES_CLI_UNSUPPORTED_RC, sending no request, on GitHub and GitLab, so the
# same calls run on every tracker.

# Outcome of the last tracker_change_component: "changed", "denied" or
# "unsupported".
TRIAGE_COMPONENT_RESULT=""

# tracker_check_components — check that the tracker has project components by
# listing the triaged issue's project components (output discarded). Returns
# 0 when it does, ISSUES_CLI_UNSUPPORTED_RC when the tracker has none, and
# another non-zero status when they cannot be read.
tracker_check_components() {
  issues_cli list-components --project "${REPO}" > /dev/null
}

# tracker_get_components — print the triaged issue's current component names
# as a JSON array. Fails when they cannot be read.
tracker_get_components() {
  local issue
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || return 1
  if ! jq -ce '.components | select(type == "array" and all(.[]; type == "string"))' \
      <<<"${issue}" 2>/dev/null; then
    echo "ERROR: fullsend issues get returned no components for issue ${ISSUE_NUMBER}" >&2
    return 1
  fi
}

# tracker_change_component add|remove COMPONENT — add COMPONENT to the
# triaged issue or remove it, keeping its other components. Sets
# TRIAGE_COMPONENT_RESULT and returns 0 when the change was made, refused by
# allowed_targets or the tracker ("denied", logged), or not supported by the
# tracker ("unsupported"); returns 1 on any other failure.
# shellcheck disable=SC2034 # TRIAGE_COMPONENT_RESULT is read by post-triage
tracker_change_component() {
  local verb="$1" component="$2" rc=0
  TRIAGE_COMPONENT_RESULT=""
  issues_cli "${verb}-component" --project "${REPO}" --number "$(_triage_cli_number)" \
    --component "${component}" > /dev/null || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    TRIAGE_COMPONENT_RESULT="changed"
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_UNSUPPORTED_RC} ]]; then
    TRIAGE_COMPONENT_RESULT="unsupported"
    return 0
  fi
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    TRIAGE_COMPONENT_RESULT="denied"
    echo "::warning::Did not ${verb} component '$(_gha_sanitize "${component}")' on issue $(_gha_sanitize "${ISSUE_NUMBER}"): refused by allowed_targets or the tracker (see stderr for details)"
    return 0
  fi
  echo "ERROR: failed to ${verb} component '${component}' on issue ${ISSUE_NUMBER} (fullsend issues ${verb}-component exited ${rc})" >&2
  return 1
}

# tracker_create_issue TARGET TITLE BODY — create an issue in TARGET (an
# owner/repo, GitLab project path, or Jira project key) and print the CLI's
# JSON result, which carries the new issue's number and url. Returns
# ISSUES_CLI_DENIED_RC when the destination is refused, non-zero otherwise
# on failure.
tracker_create_issue() {
  local target="$1" title="$2" body="$3" response rc=0
  local type_args=()
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    type_args=(--type "${JIRA_CREATE_ISSUE_TYPE:-Task}")
  fi
  response=$(printf '%s' "${body}" | issues_cli create --project "${target}" \
    ${type_args[@]+"${type_args[@]}"} --title "${title}" --body -) || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    return "${rc}"
  fi
  if ! jq -e '(.number | type == "number") and (.url | type == "string" and length > 0)' \
      <<<"${response}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues create returned no issue number and URL for ${target}" >&2
    return 1
  fi
  printf '%s\n' "${response}"
}

# tracker_move_issue TARGET — move the triaged issue to TARGET with
# `fullsend issues move`, and print the CLI's JSON result, which carries the
# destination's dest_number and dest_url. TARGET is owner/repo, the full
# GitLab project path, or a Jira project key. The CLI creates the
# destination, closes the source with a cross-link, and resumes a partly
# finished move from its marker. Returns ISSUES_CLI_DENIED_RC for a
# refused move (either project on Jira), non-zero otherwise on failure.
tracker_move_issue() {
  local target="$1" response rc=0 source
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    source="${ISSUE_NUMBER}"
  else
    source="${REPO}#${ISSUE_NUMBER}"
  fi
  response=$(issues_cli move --source "${source}" --target "${target}") || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    return "${rc}"
  fi
  # Require one result with a single-line link. Preserve URL encoding in
  # the comment; only the Actions log needs _gha_sanitize.
  if ! jq -se 'length == 1 and (.[0] |
      (.dest_number | type == "number") and
      (.dest_url | type == "string" and test("^https?://[^[:space:][:cntrl:]<>]+\\z")))' \
      <<<"${response}" > /dev/null 2>&1; then
    echo "ERROR: fullsend issues move returned an invalid destination number or URL for $(_gha_sanitize "${target}")" >&2
    return 1
  fi
  printf '%s\n' "${response}"
}

# tracker_dispatch_triage TARGET NUMBER CREATED_URL — apply fs:triage:ready
# to an issue this run created, so the dispatch shim picks it up:
# issues.opened from a workflow-driven create may not start a new run, while
# issues.labeled does. TARGET and NUMBER are the create's destination and the
# number the CLI returned, not values parsed from CREATED_URL, which is used
# only in messages. Failures are non-fatal for the caller.
tracker_dispatch_triage() {
  local target="$1" number="$2" created_url="$3" rc=0
  # A label missing from the target (e.g. after a cross-repo split) is
  # created with its dispatch description and color.
  issues_cli add-label --project "${target}" --number "${number}" \
    --label "fs:triage:ready" \
    --description "Triggers triage agent dispatch" --color "0E8A16" > /dev/null || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    echo "::warning::fs:triage:ready was not added to $(_gha_sanitize "${created_url}"): refused by allowed_targets or the tracker" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "::warning::Failed to add fs:triage:ready label to $(_gha_sanitize "${created_url}")" >&2
    return 1
  fi
}

# --- Comments (fullsend CLI) ---
#
# `fullsend issues post-comment` posts on every tracker, converting Markdown
# to ADF for Jira. Every call adds a new comment at the end of the thread;
# nothing is edited in place. Call after tracker_parse_issue_url, with
# ISSUES_CLI_SOURCE_REPO set to REPO.

# tracker_post_marked_comment BODY MARKER — post BODY on the triaged issue,
# identified by the hidden MARKER (e.g. "<!-- fullsend:triage-agent -->").
tracker_post_marked_comment() {
  local body="$1" marker="$2"
  printf '%s' "${body}" | issues_cli post-comment --project "${REPO}" \
    --number "$(_triage_cli_number)" --marker "${marker}" --result -
}

# tracker_post_comment BODY — post BODY on the triaged issue. The CLI
# requires a marker; it is scoped to the CI run (GITHUB_RUN_ID survives a
# workflow re-run, CI_PIPELINE_ID a GitLab job retry), so it matches no
# other run's comment even on a CLI release that still edits a marked
# comment in place.
tracker_post_comment() {
  local body="$1" marker stamp
  local run_id="${GITHUB_RUN_ID:-${CI_PIPELINE_ID:-}}"
  if [[ "${run_id}" =~ ^[0-9]+$ ]]; then
    marker="<!-- fullsend:triage-run-${run_id} -->"
  else
    # No CI run ID: a marker unique to this invocation guarantees no prior
    # comment matches it.
    stamp=$(date +%s%N)
    # BSD date without %N support leaves the literal "N" in place, which would
    # make the marker identical for every invocation within the same second.
    # Fall back to a random suffix.
    if [[ "${stamp}" == *N* ]]; then
      stamp="$(date +%s)${RANDOM}${RANDOM}"
    fi
    marker="<!-- fullsend:triage-${stamp} -->"
  fi
  tracker_post_marked_comment "${body}" "${marker}"
}

# triage_find_skip_labels — print each skip label on the issue (#2076), one
# per line in issue order.
# A skip label keeps an issue with a planning process: the built-in
# skip-triage or fs:triage:skip, plus each label in TRIAGE_SKIP_LABELS.
# Returns 0 when the issue carries one, 1 when it carries none, and 2 when
# its labels cannot be read. Call after tracker_parse_issue_url.
triage_find_skip_labels() {
  local found=1
  local issue_labels
  issue_labels=$(tracker_list_issue_labels) || return 2

  local skip_labels=("skip-triage" "fs:triage:skip") extra_labels label
  IFS=',' read -ra extra_labels <<< "${TRIAGE_SKIP_LABELS:-}"
  for label in "${extra_labels[@]}"; do
    label="${label#"${label%%[![:space:]]*}"}"
    label="${label%"${label##*[![:space:]]}"}"
    [[ -n "${label}" ]] && skip_labels+=("${label}")
  done

  local current
  while IFS= read -r current; do
    for label in "${skip_labels[@]}"; do
      if [[ -n "${current}" && "${current}" == "${label}" ]]; then
        printf '%s\n' "${current}"
        found=0
        break
      fi
    done
  done <<< "${issue_labels}"
  return "${found}"
}

# triage_find_skip_label — print the first skip label on the issue, with
# the return codes of triage_find_skip_labels.
triage_find_skip_label() {
  local labels
  labels="$(triage_find_skip_labels)" || return "$?"
  printf '%s\n' "${labels%%$'\n'*}"
}
# END bundled: lib/triage-ops.lib.sh
# shellcheck source=lib/labels.lib.sh
# BEGIN bundled: lib/labels.lib.sh
# labels.lib.sh — Mandatory label management for fullsend agent scripts.
#
# Provides forge_ensure_label() which creates mandatory dispatch labels
# by delegating to forge_create_label(). Non-mandatory labels are silently
# skipped (no-op).

# shellcheck shell=bash

[[ -n "${LABELS_SH_LOADED:-}" ]] && return 0
LABELS_SH_LOADED=1

MANDATORY_LABELS=(
  "ready-for-review" "ready-to-code" "ready-for-triage"
  "fs:review:ready" "fs:code:ready" "fs:triage:ready"
)

_labels_mandatory_defaults() {
  printf '%s\t%s\t%s\n' \
    "ready-for-review" "Triggers review agent dispatch" "0E8A16" \
    "ready-to-code" "Triggers code agent dispatch" "0E8A16" \
    "ready-for-triage" "Triggers triage agent dispatch" "0E8A16" \
    "fs:review:ready" "Triggers review agent dispatch" "0E8A16" \
    "fs:code:ready" "Triggers code agent dispatch" "0E8A16" \
    "fs:triage:ready" "Triggers triage agent dispatch" "0E8A16"
}

forge_ensure_label() {
  local name="$1"
  local description="${2:-}"
  local color="${3:-}"

  local is_mandatory=false
  local m
  for m in "${MANDATORY_LABELS[@]}"; do
    [[ "${m}" == "${name}" ]] && is_mandatory=true && break
  done
  if [[ "${is_mandatory}" != "true" ]]; then
    return 0
  fi

  if [[ -z "${description}" || -z "${color}" ]]; then
    local line
    line=$(_labels_mandatory_defaults | grep "^${name}	" || true)
    if [[ -n "${line}" ]]; then
      [[ -z "${description}" ]] && description=$(printf '%s' "${line}" | cut -f2)
      [[ -z "${color}" ]] && color=$(printf '%s' "${line}" | cut -f3)
    fi
  fi

  # forge_create_label uses upsert semantics (--force on GitHub, 409-ignore
  # on GitLab).  This intentionally overwrites any admin-customized
  # description/color — mandatory labels are agent-managed.
  forge_create_label "${name}" "${description}" "${color}"
}
# END bundled: lib/labels.lib.sh
# shellcheck source=lib/label-guard.lib.sh
# BEGIN bundled: lib/label-guard.lib.sh
# shellcheck shell=bash
# Shared boundary for model-proposed contextual labels. Deterministic agent
# writers apply their own labels outside this boundary.

[[ -n "${LABEL_GUARD_SH_LOADED:-}" ]] && return 0
LABEL_GUARD_SH_LOADED=1

# Keep one inventory for shell callers and JSON label arrays. Prefixes reserve
# the whole namespace, including unknown fs: owners and malformed budgets.
LABEL_RESERVED_OR_LEGACY_RE='^(fs:|risk/|fullsend-fix-budget/)|^(ready-for-triage|ready-to-code|ready-for-review|skip-triage|needs-info|duplicate|blocked|triaged|question|not-planned|completed|pr-open|ready-for-merge|requires-manual-review|rejected|fullsend-no-fix|fullsend-fix|needs-human|code-agent-failed|fix-agent-failed|meeting-notes|bug|documentation|feature)$'

label_has_edge_whitespace() {
  [[ "$1" =~ (^[[:space:]]|[[:space:]]$) ]]
}

label_has_double_colon() {
  [[ "$1" == *::* ]]
}

label_is_reserved_or_legacy_control() {
  local label="${1,,}"
  [[ "${label}" =~ ${LABEL_RESERVED_OR_LEGACY_RE} ]]
}

# Accept a JSON array; preserve names verbatim until after validation. In
# particular, neither commas nor newlines in one label may become two labels,
# and double quotes are rejected so a quoted "fs:..." cannot slip the ^fs:
# reserved check.
label_filter_untrusted_json() {
  jq -c --arg reserved "${LABEL_RESERVED_OR_LEGACY_RE}" '
    [ .[]? | select(type == "string")
      | select(test("^\\s|\\s$") | not)
      | select(contains("::") | not)
      | select(ascii_downcase | test($reserved) | not)
      | select(length > 0 and (test("[,\"\\x00-\\x1f\\x7f]") | not))
    ]
  ' <<<"$1"
}
# END bundled: lib/label-guard.lib.sh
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

# Find the triage result JSON — prefer the validated iteration when set.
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

echo "Reading triage result from: ${RESULT_FILE}"

# Validate JSON is parseable.
if ! jq empty "${RESULT_FILE}" 2>/dev/null; then
  echo "ERROR: ${RESULT_FILE} is not valid JSON" >&2
  exit 1
fi

ACTION=$(jq -r '.action' "${RESULT_FILE}")
COMMENT=$(jq -r '.comment // empty' "${RESULT_FILE}")

tracker_validate_issue_url
tracker_parse_issue_url

if [[ "${FULLSEND_TRACKER}" == "jira" && -n "${FULLSEND_WORK_ITEM_KEY:-}" \
      && "${FULLSEND_WORK_ITEM_KEY}" != "${ISSUE_NUMBER}" ]]; then
  echo "ERROR: FULLSEND_WORK_ITEM_KEY does not match the Jira issue key in ISSUE_URL" >&2
  exit 1
fi

# The triaged issue's repository is the source repository the CLI always
# allows (lib/issues-cli.lib.sh).
# shellcheck disable=SC2034 # read by issues_cli
ISSUES_CLI_SOURCE_REPO="${REPO}"

echo "Action: ${ACTION}"
echo "Repo: ${REPO}"
echo "Issue: #${ISSUE_NUMBER}"

# Control labels managed by the triage pipeline. The post script refuses to
# add or remove these via label_actions. pre-triage.sh resets needs-info,
# ready-to-code, duplicate, feature, question, not-planned, completed,
# and pr-open before each run; the action handlers below apply the rest.
# pr-open is also created and applied independently by the code agent's
# pre-check (scripts/pre-code.sh) when it finds a human PR before dispatching.
# ready-for-triage dispatches triage, from a human or a bot, so an agent that
# adds it to the issue it is triaging starts its own next run; the
# post-script applies it only to the sub-issues it creates (#2082).
is_control_label() {
  label_is_reserved_or_legacy_control "$1"
}

# Compatibility readers must clear both spellings before canonical writers
# roll out. Keep the existing branch-specific reset sets; bare taxonomy is operator-owned.
triage_remove_control_label() {
  local label="$1" canonical
  case "${label}" in
    ready-to-code) canonical="fs:code:ready" ;;
    pr-open) canonical="fs:code:pr-open" ;;
    ready-for-triage) canonical="fs:triage:ready" ;;
    bug|documentation|feature) canonical="fs:triage:category/${label}" ;;
    *) canonical="fs:triage:${label}" ;;
  esac
  # Bare taxonomy may belong to humans; only the operator can migrate it.
  case "${label}" in
    bug|documentation|feature|question|duplicate) ;;
    *) tracker_remove_label "${label}" || return 1 ;;
  esac
  tracker_remove_label "${canonical}"
}

# --- Action-specific validation and control labels ---

# The triage state (open and ruled-out causes) of a sufficient result, which
# the next triage run starts from, and the agent's own comment, which the
# cause lists follow. Empty for every other action.
TRIAGE_STATE=""
AGENT_COMMENT=""
TRIAGE_MARKER="<!-- fullsend:triage-agent -->"
# Built before any label, comment or property on the issue is changed, so a
# state that cannot be stored fails the run with the issue untouched.
if [[ "${ACTION}" == "sufficient" ]]; then
  if ! TRIAGE_STATE=$(triage_state_json "${RESULT_FILE}"); then
    echo "::error::the triage state cannot be stored (see above); nothing was posted"
    exit 1
  fi
  TRIAGE_DROPPED=$(triage_state_dropped "${RESULT_FILE}" "${TRIAGE_STATE}") || exit 1
  if [[ -z "${TRIAGE_STATE}" ]]; then
    echo "::warning::the result has no open cause with a name — posting without a triage state"
  elif [[ "${TRIAGE_DROPPED}" -gt 0 ]]; then
    echo "::warning::${TRIAGE_DROPPED} cause(s) in the result were not stored: an empty name, or past the 10 open / 25 ruled-out limits"
  fi
fi

# Deferred label: when set, applied after label_actions so it fires last.
# This prevents the ready-to-code webhook event from being superseded by
# subsequent label events in the dispatch concurrency group (see #1752).
DEFERRED_LABEL=""

# Clear a stale "triaged" label from a prior re-triage before dispatching on
# the new action. Every terminal action below resets its own set of control
# labels, but "triaged" is only ever re-applied (never removed) by the
# handlers themselves, so it must be cleared up front rather than per-branch.
triage_remove_control_label "triaged"

# Classification updates the Jira tracker could not apply. Jira users do not
# see workflow annotations, so these are also listed in the Jira comment
# instead of being dropped with only a log warning.
JIRA_UNAPPLIED=""
note_jira_unapplied() {
  [[ "${FULLSEND_TRACKER}" == "jira" ]] || return 0
  JIRA_UNAPPLIED="${JIRA_UNAPPLIED}
- $1"
}

# --- Issues that could not be created (prerequisites and split) ---

# Hints shown above the collapsed entries for issues that were not created.
DENIED_CREATES_HINT="**Not created: destination not allowed** (file manually, or add the destination to the \`allowed_targets\` of the tracker connection in config.yaml):"
FAILED_CREATES_HINT="**Could not create automatically** (file manually; see the post-triage logs for the error):"

# not_created_entry KIND TARGET TITLE BODY — print a collapsed comment entry
# for an issue that was not created, so a human can file it.
not_created_entry() {
  printf '\n<details>\n<summary>%s: %s — %s</summary>\n\n%s\n\n</details>' "$1" "$2" "$3" "$4"
}

case "${ACTION}" in
  insufficient)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'insufficient' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:needs-info"
    ;;

  duplicate)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'duplicate' but no comment provided" >&2
      exit 1
    fi
    DUPLICATE_OF=$(jq -r '.duplicate_of' "${RESULT_FILE}")
    if [[ "${DUPLICATE_OF}" == "${ISSUE_NUMBER}" ]]; then
      echo "ERROR: issue cannot be a duplicate of itself (#${ISSUE_NUMBER})" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:duplicate"
    ;;

  prerequisites)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'prerequisites' but no comment provided" >&2
      exit 1
    fi

    # Process create entries: create issues, collect URLs.
    CREATE_COUNT=$(jq '.prerequisites.create // [] | length' "${RESULT_FILE}")
    CREATED_URLS=""
    DENIED_CREATES=""
    FAILED_CREATES=""

    for i in $(seq 0 $((CREATE_COUNT - 1))); do
      TARGET_REPO=$(jq -r ".prerequisites.create[${i}].repo" "${RESULT_FILE}")
      ISSUE_TITLE=$(jq -r ".prerequisites.create[${i}].title" "${RESULT_FILE}")
      ISSUE_BODY=$(jq -r ".prerequisites.create[${i}].body" "${RESULT_FILE}")

      echo "Creating prerequisite issue in $(_gha_sanitize "${TARGET_REPO}")..."
      CREATE_RC=0
      CREATED_JSON=$(tracker_create_issue "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}") || CREATE_RC=$?
      if [[ ${CREATE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
        echo "::warning::Did not create issue in '$(_gha_sanitize "${TARGET_REPO}")' — destination not allowed (see stderr for details)"
        DENIED_CREATES="${DENIED_CREATES}$(not_created_entry "Prerequisite" "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}")"
        continue
      elif [[ ${CREATE_RC} -ne 0 ]]; then
        echo "::warning::Failed to create issue in '$(_gha_sanitize "${TARGET_REPO}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}$(not_created_entry "Prerequisite" "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}")"
        continue
      fi
      CREATED_URL=$(jq -r '.url' <<<"${CREATED_JSON}")
      echo "Created: ${CREATED_URL}"
      CREATED_URLS="${CREATED_URLS} ${CREATED_URL}"
    done

    # Collect existing URLs.
    EXISTING_COUNT=$(jq '.prerequisites.existing // [] | length' "${RESULT_FILE}")
    EXISTING_URLS=""
    for i in $(seq 0 $((EXISTING_COUNT - 1))); do
      URL=$(jq -r ".prerequisites.existing[${i}].url" "${RESULT_FILE}")
      EXISTING_URLS="${EXISTING_URLS} ${URL}"
    done

    # Merge all blocker URLs for the comment.
    ALL_URLS="${EXISTING_URLS} ${CREATED_URLS}"
    ALL_URLS=$(echo "${ALL_URLS}" | xargs)  # trim whitespace

    if [[ -n "${ALL_URLS}" ]]; then
      BLOCKER_LIST=""
      for url in ${ALL_URLS}; do
        BLOCKER_LIST="${BLOCKER_LIST}
- ${url}"
      done
      COMMENT="${COMMENT}

**Blocked by:**${BLOCKER_LIST}"
    fi

    if [[ -n "${DENIED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${DENIED_CREATES_HINT}
${DENIED_CREATES}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${FAILED_CREATES_HINT}
${FAILED_CREATES}"
    fi

    triage_remove_control_label "ready-to-code"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:blocked"
    ;;

  in-progress)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'in-progress' but no comment provided" >&2
      exit 1
    fi

    # Guard: an in-progress result with no PR to point at is useless — it would
    # apply pr-open and claim a PR addresses the issue without linking one. The
    # schema requires pull_requests here, but re-check rather than trust that
    # validation gated us (the agent is told to emit its best JSON after 3
    # failed validation attempts).
    PR_COUNT=$(jq '.pull_requests // [] | length' "${RESULT_FILE}")
    if [[ "${PR_COUNT}" -eq 0 ]]; then
      echo "ERROR: action is 'in-progress' but no pull_requests provided" >&2
      exit 1
    fi

    # The prompt tells the agent to note separate blockers in comment rather
    # than populating prerequisites alongside pull_requests. Nothing enforces
    # that, so warn when we drop it instead of discarding it silently.
    DROPPED_PREREQS=$(jq '((.prerequisites.existing // []) + (.prerequisites.create // [])) | length' "${RESULT_FILE}")
    if [[ "${DROPPED_PREREQS}" -gt 0 ]]; then
      echo "::warning::Ignoring 'prerequisites' on an 'in-progress' result -- mention separate blockers in 'comment' instead"
    fi

    # Collect PR URLs from pull_requests array. Capture via command
    # substitution rather than process substitution so a jq failure — a
    # pull_requests that passed the count check but is not an array of
    # objects, e.g. a bare string — still trips set -e instead of silently
    # rendering an empty list. -e also rejects a null url.
    PR_URLS=$(jq -er '.pull_requests[].url' "${RESULT_FILE}")
    PR_LIST=""
    while IFS= read -r url; do
      PR_LIST="${PR_LIST}
- ${url}"
    done <<< "${PR_URLS}"

    COMMENT="${COMMENT}

**Addressed by:**${PR_LIST}"

    triage_remove_control_label "blocked"
    triage_remove_control_label "ready-to-code"
    triage_remove_control_label "needs-info"
    tracker_add_label "fs:code:pr-open" "An open PR already addresses this issue" "D4C5F9"
    ;;

  sufficient)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'sufficient' but no comment provided" >&2
      exit 1
    fi

    # Guard: reject sufficient results that contain information_gaps.
    # If the agent identified open questions, it should have used "insufficient".
    GAP_COUNT=$(jq '.triage_summary.information_gaps // [] | length' "${RESULT_FILE}")
    if [[ "${GAP_COUNT}" -gt 0 ]]; then
      echo "ERROR: action is 'sufficient' but triage_summary contains ${GAP_COUNT} information_gaps — open questions must block triage" >&2
      exit 1
    fi

    # Guard: warn and strip label_actions that contradict triage_summary.category.
    # Maps each category to label names that would be inconsistent (e.g., category
    # "documentation" should not apply an "enhancement" label). See #39.
    # Control labels are excluded — they are already handled by is_control_label().
    if [[ "$(jq 'has("label_actions")' "${RESULT_FILE}")" == "true" ]]; then
      CATEGORY_CHECK=$(jq -r '.triage_summary.category // "unknown"' "${RESULT_FILE}")
      CONTRADICTING_LABELS=""
      case "${CATEGORY_CHECK}" in
        bug)           CONTRADICTING_LABELS="enhancement" ;;
        documentation) CONTRADICTING_LABELS="enhancement" ;;
        performance)   CONTRADICTING_LABELS="enhancement" ;;
        security)      CONTRADICTING_LABELS="enhancement" ;;
      esac
      if [[ -n "${CONTRADICTING_LABELS}" ]]; then
        # Build a jq array of labels to strip.
        JQ_ARRAY="["
        first=true
        for cl in ${CONTRADICTING_LABELS}; do
          ${first} || JQ_ARRAY="${JQ_ARRAY},"
          JQ_ARRAY="${JQ_ARRAY}\"${cl}\""
          first=false
        done
        JQ_ARRAY="${JQ_ARRAY}]"

        # Log which labels are being stripped.
        STRIPPED=$(jq -r --argjson bad "${JQ_ARRAY}" \
          '.label_actions.actions[] | select(.label as $l | $bad | index($l)) | .label' \
          "${RESULT_FILE}")
        for lbl in ${STRIPPED}; do
          echo "::warning::Stripping label '$(_gha_sanitize "${lbl}")' from label_actions — contradicts triage_summary.category '$(_gha_sanitize "${CATEGORY_CHECK}")'"
        done

        # Remove contradicting labels from the actions array.
        if [[ -n "${STRIPPED}" ]]; then
          RESULT_FILE_TMP="${RESULT_FILE}.tmp"
          jq --argjson bad "${JQ_ARRAY}" \
            '.label_actions.actions |= [.[] | select(.label as $l | $bad | index($l) | not)]' \
            "${RESULT_FILE}" > "${RESULT_FILE_TMP}" && mv "${RESULT_FILE_TMP}" "${RESULT_FILE}"

          # If all actions were removed, drop label_actions entirely.
          REMAINING=$(jq '.label_actions.actions | length' "${RESULT_FILE}")
          if [[ "${REMAINING}" -eq 0 ]]; then
            RESULT_FILE_TMP="${RESULT_FILE}.tmp"
            jq 'del(.label_actions)' "${RESULT_FILE}" > "${RESULT_FILE_TMP}" && mv "${RESULT_FILE_TMP}" "${RESULT_FILE}"
          fi
        fi
      fi
    fi

    # The cause lists are rendered under the agent's comment when the
    # comment is posted, and the same state is attached as data
    # (lib/triage-state.lib.sh). A result without open causes, which the
    # schema rejects, is posted without a state, and the next run rebuilds
    # it from the comments.
    AGENT_COMMENT="${COMMENT}"

    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"

    # Low-risk categories (bug, documentation, performance) auto-promote to
    # ready-to-code, which triggers the code agent. Feature work and anything
    # else receives the triaged label and waits for human prioritization
    # (per #561, only feature issues should require human review before coding).
    #
    # TRIAGE_AUTO_CODE (#1754, #1250) controls whether auto-promotion happens:
    #   on / always (default) — auto-promote categories listed in
    #                           TRIAGE_AUTO_CODE_CATEGORIES
    #   off / never           — never auto-promote; always apply triaged
    #   discretionary         — promote only when the agent sets
    #                           triage_summary.promote_to_ready_to_code=true
    #                           AND the category is in TRIAGE_AUTO_CODE_CATEGORIES
    #
    # on and off remain supported aliases for always and never. The agent's
    # promote_to_ready_to_code field is consulted only in discretionary mode;
    # legacy modes ignore its presence or absence.
    #
    # TRIAGE_AUTO_CODE_CATEGORIES is a comma-separated category list with no
    # default baked into this script -- harness/triage.yaml and docs/triage.md
    # own the "bug,documentation,performance" default. An absent or unset
    # TRIAGE_AUTO_CODE_CATEGORIES means no categories auto-promote.
    #
    # Workflow-change guard (#325): if triage detected that the fix requires
    # modifying workflow files (.github/workflows/, .fullsend/.github/workflows/,
    # or shim workflows), skip ready-to-code regardless of category. The code
    # agent cannot modify workflow files under current permissions.
    REQUIRES_WORKFLOW=$(jq -r '.triage_summary.requires_workflow_changes // false' "${RESULT_FILE}")
    CATEGORY=$(jq -r '.triage_summary.category // "unknown"' "${RESULT_FILE}")
    echo "Category: ${CATEGORY}"
    # jq's // treats JSON false as missing, so omitted and false both become
    # the string "false" — the intended withhold default for discretionary mode.
    PROMOTE=$(jq -r '.triage_summary.promote_to_ready_to_code // false' "${RESULT_FILE}")

    AUTO_CODE="${TRIAGE_AUTO_CODE:-on}"
    AUTO_CODE="$(printf '%s' "${AUTO_CODE}" | tr '[:upper:]' '[:lower:]')"

    # Check whether CATEGORY appears in the comma-separated TRIAGE_AUTO_CODE_CATEGORIES list.
    category_in_auto_code_list() {
      local categories="${TRIAGE_AUTO_CODE_CATEGORIES:-}"
      categories="${categories//[[:space:]]/}"
      categories="$(printf '%s' "${categories}" | tr '[:upper:]' '[:lower:]')"
      echo ",${categories}," | grep -qF ",${CATEGORY},"
    }

    # Determine whether this category should auto-promote to ready-to-code.
    auto_code_allowed() {
      case "${AUTO_CODE}" in
        off|never) return 1 ;;
        on|always) category_in_auto_code_list ;;
        discretionary)
          if ! category_in_auto_code_list; then
            return 1
          fi
          [[ "${PROMOTE}" == "true" ]]
          ;;
        *)
          echo "::warning::Unrecognized TRIAGE_AUTO_CODE value '$(_gha_sanitize "${AUTO_CODE}")' — falling back to 'on'"
          category_in_auto_code_list
          ;;
      esac
    }

    # Evaluate once — auto_code_allowed() can emit a ::warning:: for
    # unrecognized TRIAGE_AUTO_CODE values, and calling it repeatedly below
    # would duplicate that annotation in the Actions UI.
    if auto_code_allowed; then
      AUTO_CODE_ALLOWED=true
    else
      AUTO_CODE_ALLOWED=false
    fi

    # Skip-label guard (#2076): an issue that carries skip-triage, or a label
    # listed in TRIAGE_SKIP_LABELS, stays with its planning process. A human
    # /fs-triage may still triage it, but triage never promotes it to
    # ready-to-code. Labels that cannot be read also withhold promotion.
    if [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
      skip_rc=0
      SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
      if [[ "${skip_rc}" -eq 0 ]]; then
        echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' — not promoting to fs:code:ready"
        AUTO_CODE_ALLOWED=false
      elif [[ "${skip_rc}" -ne 1 ]]; then
        echo "::warning::Cannot read the issue labels to check for skip labels — not promoting to fs:code:ready"
        AUTO_CODE_ALLOWED=false
      fi
    fi

    # Workflow-change guard: if triage detected workflow file changes, always
    # log the (#325) warning for operational visibility. Only block auto-
    # promotion (apply triaged early) when the category would otherwise
    # auto-promote to ready-to-code.
    WORKFLOW_BLOCKED=false
    if [[ "${REQUIRES_WORKFLOW}" == "true" ]]; then
      echo "::warning::Triage detected workflow file changes required (#325)"
      if [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
        echo "Applying fs:triage:triaged label (workflow changes required)..."
        tracker_add_label "fs:triage:triaged"
        WORKFLOW_BLOCKED=true
      fi
    fi
    # Clear stale category labels from a prior triage run so a re-categorized
    # issue never carries two conflicting category labels (#1725). These are
    # control labels, so label_actions cannot remove them. Skip the current
    # category's own label to avoid remove/re-add churn.
    for category_label in bug documentation feature; do
      if [[ "${category_label}" != "${CATEGORY}" ]]; then
        triage_remove_control_label "${category_label}"
      fi
    done
    case "${CATEGORY}" in
      bug)
        echo "Applying fs:triage:category/bug label..."
        tracker_add_label "fs:triage:category/bug"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      documentation)
        echo "Applying fs:triage:category/documentation label..."
        tracker_add_label "fs:triage:category/documentation"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      performance)
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      feature)
        echo "Applying fs:triage:category/feature + fs:triage:triaged labels..."
        tracker_add_label "fs:triage:category/feature"
        tracker_add_label "fs:triage:triaged"
        ;;
      *)
        echo "Applying fs:triage:triaged label (${CATEGORY})..."
        tracker_add_label "fs:triage:triaged"
        ;;
    esac
    ;;

  split)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'split' but no comment provided" >&2
      exit 1
    fi

    SUB_ISSUE_COUNT=$(jq '.sub_issues // [] | length' "${RESULT_FILE}")
    if [[ "${SUB_ISSUE_COUNT}" -lt 2 ]]; then
      echo "ERROR: action is 'split' but fewer than 2 sub-issues provided" >&2
      exit 1
    fi

    CREATED_URLS=""
    DENIED_CREATES=""
    FAILED_CREATES=""
    FAILED_DISPATCHES=""
    for i in $(seq 0 $((SUB_ISSUE_COUNT - 1))); do
      SUB_TITLE=$(jq -r ".sub_issues[${i}].title" "${RESULT_FILE}")
      SUB_BODY=$(jq -r ".sub_issues[${i}].body" "${RESULT_FILE}")
      TARGET_REPO=$(jq -r ".sub_issues[${i}].repo // empty" "${RESULT_FILE}")
      TARGET_REPO="${TARGET_REPO:-${REPO}}"

      SAFE_TITLE="${SUB_TITLE//$'\n'/ }"
      SAFE_TITLE="${SAFE_TITLE//::/-}"

      echo "Creating sub-issue ${i}: $(_gha_sanitize "${SAFE_TITLE}") (repo: $(_gha_sanitize "${TARGET_REPO}"))..."
      CREATE_RC=0
      CREATED_JSON=$(tracker_create_issue "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}") || CREATE_RC=$?
      if [[ ${CREATE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
        echo "::warning::Did not create sub-issue '$(_gha_sanitize "${SAFE_TITLE}")' in '$(_gha_sanitize "${TARGET_REPO}")' — destination not allowed (see stderr for details)"
        DENIED_CREATES="${DENIED_CREATES}$(not_created_entry "Sub-issue" "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}")"
        continue
      elif [[ ${CREATE_RC} -ne 0 ]]; then
        echo "::warning::Failed to create sub-issue '$(_gha_sanitize "${SAFE_TITLE}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}$(not_created_entry "Sub-issue" "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}")"
        continue
      fi
      CREATED_URL=$(jq -r '.url' <<<"${CREATED_JSON}")
      CREATED_NUMBER=$(jq -r '.number' <<<"${CREATED_JSON}")
      echo "Created: ${CREATED_URL}"
      CREATED_URLS="${CREATED_URLS}
- ${CREATED_URL}"

      # Queue the sub-issue for triage, after the create so the label event
      # starts the run. A dispatch failure must not prevent other sub-issues
      # from being created or dispatched (#1123).
      echo "Dispatching triage for sub-issue: $(_gha_sanitize "${CREATED_URL}")"
      if ! tracker_dispatch_triage "${TARGET_REPO}" "${CREATED_NUMBER}" "${CREATED_URL}"; then
        FAILED_DISPATCHES="${FAILED_DISPATCHES}
- ${CREATED_URL}"
      fi
    done

    # When no sub-issue was created the issue was not actually split: report
    # the refused/failed entries and finish the remaining post-processing, but
    # keep the original issue open (see the close step below).
    if [[ -z "${CREATED_URLS}" ]]; then
      echo "::warning::No sub-issue was created — not closing the original issue"
      COMMENT="${COMMENT}

**Not split: no sub-issue could be created.** The original issue stays open."
    else
      COMMENT="${COMMENT}

**Split into:**${CREATED_URLS}"
      # On Jira the poller drops the create, as it drops every event of
      # fullsend's own account except a label it adds, and whether that
      # label starts triage depends on the repository's Jira setup (fullsend
      # ADR 0172). A label that starts a run comes off as the run starts
      # (fullsend ADR 0096). Until then it stays on, and it also stays on
      # when fullsend cannot remove it, so the note asks for the label again
      # only after 30 minutes, and only where triage has not commented.
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        COMMENT="${COMMENT}

Where labels that triage adds can start triage (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the \`fs:triage:ready\` label that triage adds to a new issue starts triage there within a few minutes and comes off the issue as the run starts. If a new issue still has the label 30 minutes later and triage has not commented on it, remove the label and add it again."
      fi
    fi

    if [[ -n "${DENIED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${DENIED_CREATES_HINT}
${DENIED_CREATES}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${FAILED_CREATES_HINT}
${FAILED_CREATES}"
    fi

    if [[ -n "${FAILED_DISPATCHES}" ]]; then
      DISPATCH_RETRY_HINT="run \`/fs-triage\` manually on these issues"
      # On Jira a label is how to ask for triage (fullsend ADR 0096). A failed
      # dispatch may still have added the label, which can then start triage
      # (see the note above). Adding a label that an issue already has
      # changes nothing, so the hint asks for a plain add on each issue that
      # triage has not commented on.
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        DISPATCH_RETRY_HINT="add the \`fs:triage:ready\` label to each of these issues that triage has not commented on"
      fi
      COMMENT="${COMMENT}

**Triage dispatch failed** (${DISPATCH_RETRY_HINT}):
${FAILED_DISPATCHES}"
    fi

    # Only clear workflow labels when the split really happened; otherwise the
    # issue keeps its current state. Clear both legacy and canonical spellings.
    if [[ -n "${CREATED_URLS}" ]]; then
      triage_remove_control_label "blocked"
      triage_remove_control_label "needs-info"
      triage_remove_control_label "ready-to-code"
      triage_remove_control_label "pr-open"
    fi
    ;;

  move)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'move' but no comment provided" >&2
      exit 1
    fi

    # move_to.target is untrusted agent output. The CLI checks allowed_targets
    # for the move. Here we only reject values that cannot be a move
    # on this tracker (a GitHub/GitLab path, or a Jira project key).
    MOVE_TARGET=$(jq -r '.move_to.target // empty' "${RESULT_FILE}")
    if [[ -z "${MOVE_TARGET}" ]]; then
      echo "ERROR: action is 'move' but no move_to.target provided" >&2
      exit 1
    fi
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      if [[ ! "${MOVE_TARGET}" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
        echo "ERROR: move_to.target '$(_gha_sanitize "${MOVE_TARGET}")' is not a Jira project key" >&2
        exit 1
      fi
    elif [[ ! "${MOVE_TARGET}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]] \
        || [[ "${MOVE_TARGET}" =~ (^|/)\.{1,2}(/|$) ]]; then
      echo "ERROR: move_to.target '$(_gha_sanitize "${MOVE_TARGET}")' is not a GitHub owner/repo or GitLab project path" >&2
      exit 1
    fi
    if [[ "$(printf '%s' "${MOVE_TARGET}" | tr '[:upper:]' '[:lower:]')" \
        == "$(printf '%s' "${REPO}" | tr '[:upper:]' '[:lower:]')" ]]; then
      echo "ERROR: move_to.target is the issue's own repository or project (${REPO})" >&2
      exit 1
    fi

    echo "Moving issue to $(_gha_sanitize "${MOVE_TARGET}")..."
    MOVE_RC=0
    MOVED_JSON=$(tracker_move_issue "${MOVE_TARGET}") || MOVE_RC=$?
    if [[ ${MOVE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        echo "::warning::Did not move issue to '$(_gha_sanitize "${MOVE_TARGET}")' — source or destination refused (see stderr for details)"
        COMMENT="${COMMENT}

**Not moved: source or destination refused.** See the post-triage logs for the reason. Check Jira permissions and whether \`allowed_targets.projects\` allows both the source and \`${MOVE_TARGET}\`. The issue stays open."
      else
        echo "::warning::Did not move issue to '$(_gha_sanitize "${MOVE_TARGET}")' — destination not allowed (see stderr for details)"
        COMMENT="${COMMENT}

**Not moved: destination \`${MOVE_TARGET}\` not allowed** (move the issue manually, or add the destination to the \`allowed_targets\` of the tracker connection in config.yaml). The issue stays open."
      fi
    elif [[ ${MOVE_RC} -ne 0 ]]; then
      # Jira also returns 1 for permanent failures (sub-tasks and issues
      # with security levels). Don't promise that a retry can finish them.
      MOVE_FAILURE_HINT="See the post-triage logs for the reason."
      if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
        MOVE_FAILURE_HINT+=" Run \`/fs-triage\` to retry; the move resumes where it stopped instead of opening a second issue."
      fi
      echo "ERROR: failed to move issue to '$(_gha_sanitize "${MOVE_TARGET}")' (fullsend issues move exited ${MOVE_RC})" >&2
      # This early exit skips the neutralize the tail applies, so escape the
      # agent text here: the comment is posted under the run-scoped sticky
      # marker and passes every step 2e trust check.
      COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1
      if ! tracker_post_comment "${COMMENT}

**Move failed:** the move to \`${MOVE_TARGET}\` did not complete. ${MOVE_FAILURE_HINT}"; then
        echo "::warning::Failed to post the move failure comment"
      fi
      exit 1
    else
      MOVED_URL=$(jq -r '.dest_url' <<<"${MOVED_JSON}")
      echo "Moved: $(_gha_sanitize "${MOVED_URL}")"
      COMMENT="${COMMENT}

**Moved to:** ${MOVED_URL}"
      # The CLI has already linked and closed the source. Jira workflows
      # can make it read-only, so cleanup must not turn success into failure.
      for control in blocked needs-info ready-to-code pr-open; do
        if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
          triage_remove_control_label "${control}" || echo "::warning::Moved issue but could not clear ${control} on the closed Jira source"
        else
          triage_remove_control_label "${control}"
        fi
      done
    fi
    ;;

  question)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'question' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:question"
    ;;

  not-planned)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'not-planned' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:not-planned"
    ;;

  completed)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'completed' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:completed"
    ;;

  *)
    echo "ERROR: unknown action '${ACTION}' — this may be a newer action that post-triage.sh does not handle yet" >&2
    exit 1
    ;;
esac

# A move is terminal. Never apply classification edits to the source or
# reinterpret them in a different project, even if the agent supplied them.

HAS_LABEL_ACTIONS=$(jq 'has("label_actions")' "${RESULT_FILE}")
if [[ "${ACTION}" != "move" && "${HAS_LABEL_ACTIONS}" == "true" ]]; then
  LABEL_REASON=$(jq -r '.label_actions.reason' "${RESULT_FILE}")
  LABEL_COUNT=$(jq '.label_actions.actions | length' "${RESULT_FILE}")

  echo "Processing ${LABEL_COUNT} label action(s)..."

  LABELS_APPLIED=0
  for i in $(seq 0 $((LABEL_COUNT - 1))); do
    LA_ACTION=$(jq -r ".label_actions.actions[${i}].action" "${RESULT_FILE}")
    LA_LABEL=$(jq -r ".label_actions.actions[${i}].label" "${RESULT_FILE}")

    # Validate label name to prevent path injection from untrusted agent output.
    if label_has_edge_whitespace "${LA_LABEL}" || label_has_double_colon "${LA_LABEL}" \
        || [[ ! "${LA_LABEL}" =~ ^[a-zA-Z0-9._/:\ +\-]+$ ]]; then
      echo "::warning::Refused label '$(_gha_sanitize "${LA_LABEL}")' -- contains invalid characters"
      continue
    fi

    if is_control_label "${LA_LABEL}"; then
      echo "::warning::Refused to $(_gha_sanitize "${LA_ACTION}") control label '$(_gha_sanitize "${LA_LABEL}")' -- control labels are managed by the triage pipeline"
      continue
    fi

    case "${LA_ACTION}" in
      add)
        echo "Adding label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_add_existing_label "${LA_LABEL}"
        if [[ "${TRIAGE_LABEL_SKIPPED}" == "true" ]]; then
          echo "::warning::Skipping label '$(_gha_sanitize "${LA_LABEL}")' -- does not exist in repo (will not auto-create)"
          note_jira_unapplied "Label \`${LA_LABEL}\` was not added: it is not in use on this Jira site, and labels are not auto-created."
          continue
        fi
        [[ "${TRIAGE_LABEL_DENIED}" == "true" ]] || LABELS_APPLIED=$((LABELS_APPLIED + 1))
        ;;
      remove)
        echo "Removing label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_remove_label "${LA_LABEL}"
        [[ "${TRIAGE_LABEL_DENIED}" == "true" ]] || LABELS_APPLIED=$((LABELS_APPLIED + 1))
        ;;
      *)
        echo "::warning::Unknown label action '$(_gha_sanitize "${LA_ACTION}")' for label '$(_gha_sanitize "${LA_LABEL}")'"
        ;;
    esac
  done

  # Append the label reason to the comment only if at least one label was applied.
  if [[ "${LABELS_APPLIED}" -gt 0 ]]; then
    COMMENT="${COMMENT}

---
**Labels:** ${LABEL_REASON}"
  fi
fi

# --- Process component_actions ---

# Only Jira has project components. The fullsend CLI reports any other
# tracker as unsupported (ISSUES_CLI_UNSUPPORTED_RC), so the actions are
# skipped there. Each change adds or removes one component, keeping the
# issue's other components, including ones changed concurrently.
HAS_COMPONENT_ACTIONS=$(jq 'has("component_actions")' "${RESULT_FILE}")
if [[ "${ACTION}" != "move" && "${HAS_COMPONENT_ACTIONS}" == "true" ]]; then
  COMPONENT_REASON=$(jq -r '.component_actions.reason' "${RESULT_FILE}")
  COMPONENT_COUNT=$(jq '.component_actions.actions | length' "${RESULT_FILE}")

  echo "Processing ${COMPONENT_COUNT} component action(s)..."

  COMPONENTS_RC=0
  tracker_check_components || COMPONENTS_RC=$?
  if [[ "${COMPONENTS_RC}" -eq "${ISSUES_CLI_UNSUPPORTED_RC}" ]]; then
    echo "Ignoring component_actions — not supported on ${FULLSEND_TRACKER} tracker"
  elif [[ "${COMPONENTS_RC}" -ne 0 ]] || ! CURRENT_COMPONENTS=$(tracker_get_components); then
    # Without the current components, a change that is already in place
    # would be reported as made, so none is attempted.
    echo "::warning::Failed to read components — skipping component changes"
    note_jira_unapplied "Component changes were not applied: the issue's current components could not be read."
  else
    COMPONENTS_APPLIED=0
    for i in $(seq 0 $((COMPONENT_COUNT - 1))); do
      CA_ACTION=$(jq -r ".component_actions.actions[${i}].action" "${RESULT_FILE}")
      CA_COMPONENT=$(jq -r ".component_actions.actions[${i}].component" "${RESULT_FILE}")

      # Validate component name to prevent injection from untrusted agent output.
      # More permissive than label regex — Jira component names may contain
      # parentheses, ampersands, commas, and apostrophes.
      if [[ ! "${CA_COMPONENT}" =~ ^[a-zA-Z0-9\ _./:+\(\)\&,\'\-]+$ ]]; then
        echo "::warning::Refused component '$(_gha_sanitize "${CA_COMPONENT}")' -- contains invalid characters"
        continue
      fi

      case "${CA_ACTION}" in
        add|remove) ;;
        *)
          echo "::warning::Unknown component action '$(_gha_sanitize "${CA_ACTION}")' for component '$(_gha_sanitize "${CA_COMPONENT}")'"
          continue
          ;;
      esac

      # A change already in place is not made again or reported as applied.
      CA_PRESENT=$(jq --arg c "${CA_COMPONENT}" 'any(.[]; . == $c)' <<<"${CURRENT_COMPONENTS}")
      if [[ "${CA_ACTION}" == "add" && "${CA_PRESENT}" == "true" ]]; then
        echo "Component '$(_gha_sanitize "${CA_COMPONENT}")' is already on the issue"
        continue
      fi
      if [[ "${CA_ACTION}" == "remove" && "${CA_PRESENT}" != "true" ]]; then
        echo "Component '$(_gha_sanitize "${CA_COMPONENT}")' is not on the issue"
        continue
      fi

      if [[ "${CA_ACTION}" == "add" ]]; then
        echo "Adding component '$(_gha_sanitize "${CA_COMPONENT}")'..."
      else
        echo "Removing component '$(_gha_sanitize "${CA_COMPONENT}")'..."
      fi
      tracker_change_component "${CA_ACTION}" "${CA_COMPONENT}"
      case "${TRIAGE_COMPONENT_RESULT}" in
        changed)
          if [[ "${CA_ACTION}" == "add" ]]; then
            CURRENT_COMPONENTS=$(jq -c --arg c "${CA_COMPONENT}" '. + [$c]' <<<"${CURRENT_COMPONENTS}")
          else
            CURRENT_COMPONENTS=$(jq -c --arg c "${CA_COMPONENT}" '[.[] | select(. != $c)]' <<<"${CURRENT_COMPONENTS}")
          fi
          COMPONENTS_APPLIED=$((COMPONENTS_APPLIED + 1))
          ;;
        denied)
          if [[ "${CA_ACTION}" == "add" ]]; then
            note_jira_unapplied "Component \`${CA_COMPONENT}\` was not added: refused by the Jira connection's \`allowed_targets\` or by Jira."
          else
            note_jira_unapplied "Component \`${CA_COMPONENT}\` was not removed: refused by the Jira connection's \`allowed_targets\` or by Jira."
          fi
          ;;
        unsupported)
          echo "Ignoring component_actions — not supported on ${FULLSEND_TRACKER} tracker"
          break
          ;;
      esac
    done

    # Append the component reason only if at least one change was made.
    if [[ "${COMPONENTS_APPLIED}" -gt 0 ]]; then
      COMMENT="${COMMENT}

---
**Components:** ${COMPONENT_REASON}"
    fi
  fi
fi

# --- Apply deferred label (must be last label mutation) ---

if [[ "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
  # Re-check skip labels (#2076): label_actions may have added one since the
  # earlier guard ran. A skip label, or labels that cannot be read, withhold
  # promotion; the issue still gets triaged.
  skip_rc=0
  SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' after label_actions — not promoting to fs:code:ready"
    DEFERRED_LABEL="fs:triage:triaged"
  elif [[ "${skip_rc}" -ne 1 ]]; then
    echo "::warning::Cannot read the issue labels to re-check skip labels — not promoting to fs:code:ready"
    DEFERRED_LABEL="fs:triage:triaged"
  fi
fi

if [[ -n "${DEFERRED_LABEL}" ]]; then
  echo "Applying deferred label '${DEFERRED_LABEL}'..."
  # A missing dispatch label is created with its description and color; any
  # other deferred label gets the tracker's defaults.
  DEFERRED_DESCRIPTION="" DEFERRED_COLOR=""
  DEFERRED_META=$(_labels_mandatory_defaults | awk -F'\t' -v name="${DEFERRED_LABEL}" '$1 == name')
  if [[ -n "${DEFERRED_META}" ]]; then
    IFS=$'\t' read -r _ DEFERRED_DESCRIPTION DEFERRED_COLOR <<< "${DEFERRED_META}"
  fi
  tracker_add_label "${DEFERRED_LABEL}" "${DEFERRED_DESCRIPTION}" "${DEFERRED_COLOR}"
  # A refused label was not applied, so the footer must not claim it was.
  if [[ "${TRIAGE_LABEL_DENIED}" == "true" ]]; then
    DEFERRED_LABEL=""
  fi
fi

if [[ -n "${TRIAGE_DENIED_LABELS}" ]]; then
  COMMENT="${COMMENT}

---
**Label changes not made** (refused by the tracker connection's \`allowed_targets\` or by the tracker):${TRIAGE_DENIED_LABELS}"
fi

if [[ -n "${JIRA_UNAPPLIED}" ]]; then
  COMMENT="${COMMENT}

---
**Not applied in Jira:**${JIRA_UNAPPLIED}"
fi

# --- Append action-hints footer (sufficient only) ---

if [[ "${ACTION}" == "sufficient" ]]; then
  if [[ "${FULLSEND_TRACKER}" == "jira" && "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
    # On Jira a label is how to ask for the code agent (fullsend ADR 0096).
    # Whether the fs:code:ready that triage added starts it depends on the
    # repository's Jira setup (fullsend ADR 0172). A label that starts a run
    # comes off as the run starts. Until then it stays on, and it also stays
    # on when fullsend cannot remove it. On a GitLab target the run also
    # waits for an earlier code run on the issue. So the footer asks for the
    # label again only if it is still on 30 minutes later, with no earlier
    # code run going in the last 30 minutes and no comment from the code
    # agent since the triage comment.
    NEXT_STEPS='- Triage added the `fs:code:ready` label. Where labels that triage adds can start the code agent (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the code agent starts within a few minutes, and the label comes off the issue as the run starts.
- If the issue still has the label 30 minutes later, the code agent has not commented since this comment, and no earlier code run is still going or ended less than 30 minutes ago ([check whether it has ended](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#check-whether-a-code-run-has-ended); run-status comments from triage do not count), remove the label and add it again to have the code agent open a pull request for this issue. If there is such a run, wait until 30 minutes after it ends: on a GitLab target, a code run that this label asked for waits for it, with the label still on.'
  elif [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    NEXT_STEPS='- Add the `fs:code:ready` label to have the code agent open a pull request for this issue. If the issue already has the label, remove it and add it again.'
  elif [[ "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
    NEXT_STEPS='- The `fs:code:ready` label was applied and a code agent was dispatched. No command is needed.
- Use `/fs-code <your instruction>` only if you want to start over with different instructions. This can cancel the current code run.'
  else
    NEXT_STEPS='- `/fs-code` — agent creates a PR to implement this issue
- `/fs-code <your instruction>` — agent implements with your specific guidance'
  fi
  COMMENT="${COMMENT}

---
**Next steps:**
${NEXT_STEPS}"
fi

# --- Post comment ---

# Only the post-script's own state marker may be live in a triage comment.
# With a state, everything after the agent's comment is the footers: the
# lists go between the two, and the readable text is held to the cap.
if [[ -n "${TRIAGE_STATE}" ]]; then
  # A literal split by length: the agent's text is never used as a pattern.
  if [[ "${COMMENT:0:${#AGENT_COMMENT}}" != "${AGENT_COMMENT}" ]]; then
    echo "::error::the comment no longer starts with the agent's comment; cannot place the cause lists"
    exit 1
  fi
  FOOTER="${COMMENT:${#AGENT_COMMENT}}"
  NEUTRAL_AGENT=$(triage_state_neutralize "${AGENT_COMMENT}") || exit 1
  NEUTRAL_FOOTER=$(triage_state_neutralize "${FOOTER}") || exit 1
  COMMENT=$(triage_state_compose "${TRIAGE_STATE}" "${NEUTRAL_AGENT}" "${NEUTRAL_FOOTER}") || exit 1
  if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
    COMMENT="${COMMENT}

$(triage_state_marker "${TRIAGE_STATE}")"
  fi
else
  COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1
fi

echo "Posting comment..."
if [[ "${ACTION}" == "sufficient" ]]; then
  tracker_post_marked_comment "${COMMENT}" "${TRIAGE_MARKER}"
  # On Jira the state is a property of the comment, set after it is posted.
  if [[ -n "${TRIAGE_STATE}" && "${FULLSEND_TRACKER}" == "jira" ]]; then
    tracker_store_triage_state "${TRIAGE_STATE}" "${TRIAGE_MARKER}"
  fi
elif [[ "${ACTION}" == "in-progress" ]]; then
  tracker_post_marked_comment "${COMMENT}" "<!-- fullsend:triage-in-progress -->"
elif [[ "${ACTION}" == "move" && "${FULLSEND_TRACKER}" == "jira" && ${MOVE_RC} -eq 0 ]]; then
  # Some workflows also disallow comments once the source is closed.
  tracker_post_comment "${COMMENT}" || echo "::warning::Moved issue but could not post the destination link on the closed Jira source"
else
  tracker_post_comment "${COMMENT}"
fi

# --- Post-action: close issues ---

if [[ "${ACTION}" == "duplicate" ]]; then
  tracker_close_issue "duplicate"
fi

if [[ "${ACTION}" == "not-planned" ]]; then
  tracker_close_issue "not planned"
fi

if [[ "${ACTION}" == "completed" ]]; then
  tracker_close_issue "completed"
fi

if [[ "${ACTION}" == "split" && -n "${CREATED_URLS}" ]]; then
  tracker_close_issue "completed"
fi

echo "Post-triage complete."
