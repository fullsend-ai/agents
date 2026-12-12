#!/usr/bin/env bash
# GENERATED from pre-triage.src.sh — DO NOT EDIT. Run: make script-build
# pre-triage.sh — Strip triage-related labels before the agent runs.
#
# Runs on the host via the harness pre_script mechanism. Ensures every
# triage invocation starts from a clean label baseline, preventing
# mutual-exclusion violations (Story 2, #125).
#
# An issue that carries a skip label (skip-triage, or one listed in
# TRIAGE_SKIP_LABELS) is skipped through the pre-script output protocol
# (fullsend docs/normative/prescript-output/v1) before any label changes,
# unless TRIAGE_SKIP_LABEL_OVERRIDE is "true" (#2076).
#
# On GitHub it then stages the issue's authorized images for the sandbox
# (scripts/lib/github-triage-images.lib.sh, #2172). Last, it stages the
# project's and the issue's components for the jira-components skill
# (scripts/lib/triage-components.lib.sh, #2350).
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the issue
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Optional env vars:
#   TRIAGE_SKIP_LABELS          — comma-separated extra skip labels
#   TRIAGE_SKIP_LABEL_OVERRIDE  — "true" for a human /fs-triage request
#   RUNNER_TEMP                 — directory the issue images (GitHub) and the
#                                 component data are staged in
#   FULLSEND_DIR                — .fullsend directory for the `fullsend issues`
#                                 component reads (see lib/issues-cli.lib.sh)
#
# IMPORTANT: Uses the labels API directly (DELETE /issues/{number}/labels/{name})
# instead of gh issue edit. gh issue edit uses PATCH /issues/{number}
# which fires issues.edited, re-triggering the triage dispatch in the shim workflow.

set -euo pipefail

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/prescript-output.lib.sh
# BEGIN bundled: lib/prescript-output.lib.sh
# prescript-output.lib.sh — Write pre-script output protocol lines.
#
# The pre-script output protocol (fullsend docs/normative/prescript-output/v1,
# fullsend-ai/fullsend#4718) is the contract between `fullsend run` and a
# harness pre-script: the CLI exports FULLSEND_PRESCRIPT_OUTPUT naming a
# file, and the script appends key=value lines to it — `skipped=true` (plus
# an optional `reason`) stops the run before sandbox creation. Under a CLI
# that predates the protocol the variable is unset and writes are skipped,
# so the run proceeds — the protocol's version-skew contract.
#
# Source from a pre-script .src.sh:
#   source "${SCRIPT_DIR}/lib/prescript-output.lib.sh"

# shellcheck shell=bash

[[ -n "${PRESCRIPT_OUTPUT_SH_LOADED:-}" ]] && return 0
PRESCRIPT_OUTPUT_SH_LOADED=1

# prescript_output KEY VALUE — append a protocol line, if the CLI
# supports the protocol. Values must be single-line (protocol grammar).
prescript_output() {
  if [[ -n "${FULLSEND_PRESCRIPT_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "${FULLSEND_PRESCRIPT_OUTPUT}"
  fi
}
# END bundled: lib/prescript-output.lib.sh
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
# All functions use the gh CLI and the GitHub REST API. Issue creation,
# comments and label changes on issues go through the fullsend CLI
# (triage-ops.lib.sh).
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

# --- Labels ---

tracker_strip_labels() {
  local labels=("$@")
  for label in "${labels[@]}"; do
    local encoded
    encoded=$(printf '%s' "${label}" | jq -sRr @uri)
    gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/labels/${encoded}" -X DELETE --silent 2>/dev/null || true
  done
}

tracker_verify_labels_stripped() {
  local labels=("$@")
  local labels_json
  labels_json=$(printf '%s\n' "${labels[@]}" | jq -R . | jq -s .)

  local remaining
  remaining=$(gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/labels" 2>/dev/null \
    | jq -r --argjson check "${labels_json}" \
        '[.[] | select(.name as $n | $check | index($n)) | .name] | join(", ")' \
    || echo "VERIFY_FAILED")

  if [[ "${remaining}" == "VERIFY_FAILED" ]]; then
    echo "ERROR: cannot verify label state — API call failed" >&2
    return 1
  fi
  if [[ -n "${remaining}" ]]; then
    echo "ERROR: triage labels still present after reset: ${remaining}" >&2
    return 1
  fi
}

# Print the issue's labels, one per line. Fails when they cannot be read.
tracker_list_issue_labels() {
  gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/labels" --paginate --jq '.[].name'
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
# Label reads and resets use curl against the GitLab REST API. Issue
# creation, comments, closing and label changes on issues go through the
# fullsend CLI (triage-ops.lib.sh).
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO           — plain project path (e.g., "group/project")
#   REPO_ENCODED   — URL-encoded project path (e.g., "group%2Fproject")
#   ISSUE_NUMBER   — issue IID
#   GITLAB_HOST    — API host (e.g., "gitlab.com")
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
# configured bot user). Label writes use PUT /issues/:iid which bumps
# updated_at; the dispatcher's isBotEvent filter prevents re-triggering
# triage only if the token owner is recognized as a bot.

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

_gitlab_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  if [[ -z "${GITLAB_HOST:-}" ]]; then
    echo "ERROR: GITLAB_HOST is not set — call tracker_parse_issue_url first" >&2
    return 1
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  local origin
  origin=$(_gitlab_trusted_origin) || return 1
  curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --request "${method}" \
    "${origin}/api/v4${endpoint}" \
    "$@"
}

# --- URL handling ---

tracker_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^(https://[a-zA-Z0-9._-]+(:[0-9]+)?)(/[a-zA-Z0-9._-]+)+/-/issues/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected GitLab pattern: $(_gha_sanitize "${ISSUE_URL}")" >&2
    return 1
  fi
  local origin="${BASH_REMATCH[1]}"
  _validate_gitlab_origin "${origin}" || return 1
}

tracker_parse_issue_url() {
  # Extract host, project path, and issue IID from URL.
  # e.g., https://gitlab.com/group/subgroup/project/-/issues/42
  # The port, if any, is checked by tracker_validate_issue_url; GITLAB_HOST
  # holds the hostname only and API requests use the trusted CI origin.
  GITLAB_HOST=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)(:[0-9]+)?/.*|\1|')
  REPO=$(echo "${ISSUE_URL}" | sed -E 's|^https://[^/]+/(.+)/-/issues/[0-9]+$|\1|')
  REPO_ENCODED=$(printf '%s' "${REPO}" | jq -sRr @uri)
  ISSUE_NUMBER=$(basename "${ISSUE_URL}")
}

# --- Labels ---

tracker_strip_labels() {
  local labels=("$@")
  for label in "${labels[@]}"; do
    _gitlab_api PUT "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" \
      --data-urlencode "remove_labels=${label}" > /dev/null 2>/dev/null || true
  done
}

tracker_verify_labels_stripped() {
  local labels=("$@")
  local current_labels
  current_labels=$(_gitlab_api GET "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" 2>/dev/null | jq -r '[.labels[]] | join(",")' 2>/dev/null || echo "VERIFY_FAILED")

  if [[ "${current_labels}" == "VERIFY_FAILED" ]]; then
    echo "ERROR: cannot verify label state — API call failed" >&2
    return 1
  fi

  local remaining=""
  IFS=',' read -ra current_array <<< "${current_labels}"
  for current in "${current_array[@]}"; do
    for check in "${labels[@]}"; do
      if [[ "${current}" == "${check}" ]]; then
        if [[ -n "${remaining}" ]]; then
          remaining="${remaining}, ${current}"
        else
          remaining="${current}"
        fi
      fi
    done
  done

  if [[ -n "${remaining}" ]]; then
    echo "ERROR: triage labels still present after reset: ${remaining}" >&2
    return 1
  fi
}

# Print the issue's labels, one per line. Fails when they cannot be read.
tracker_list_issue_labels() {
  local issue
  issue=$(_gitlab_api GET "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}") || return 1
  printf '%s' "${issue}" | jq -r '.labels[]'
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
# Label reads and transitions use curl against the Jira Cloud REST API v3.
# Issue creation, comments, label and component changes go through the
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
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9]*-[0-9]+$ ]]; then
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

# --- Labels ---

tracker_strip_labels() {
  local labels=("$@")
  for label in "${labels[@]}"; do
    _jira_api PUT "/issue/${ISSUE_NUMBER}" \
      --data "$(jq -cn --arg l "${label}" '{update:{labels:[{remove:$l}]}}')" > /dev/null 2>/dev/null || true
  done
}

tracker_verify_labels_stripped() {
  local labels=("$@")
  local raw_labels
  raw_labels=$(_jira_api GET "/issue/${ISSUE_NUMBER}?fields=labels" 2>/dev/null) || {
    echo "ERROR: cannot verify label state — API call failed" >&2
    return 1
  }

  # An unparseable body must not read as "no labels remaining" — parse it up
  # front so a bad shape fails loudly, matching the GitHub/GitLab sentinel.
  local current_labels
  current_labels=$(echo "${raw_labels}" | jq -r '[.fields.labels[]] | join("\n")' 2>/dev/null) \
    || current_labels="VERIFY_FAILED"
  if [[ "${current_labels}" == "VERIFY_FAILED" ]]; then
    echo "ERROR: cannot verify label state — unexpected response shape" >&2
    return 1
  fi

  local remaining=""
  local current
  while IFS= read -r current; do
    [[ -z "${current}" ]] && continue
    for check in "${labels[@]}"; do
      if [[ "${current}" == "${check}" ]]; then
        if [[ -n "${remaining}" ]]; then
          remaining="${remaining}, ${current}"
        else
          remaining="${current}"
        fi
      fi
    done
  done <<< "${current_labels}"

  if [[ -n "${remaining}" ]]; then
    echo "ERROR: triage labels still present after reset: ${remaining}" >&2
    return 1
  fi
}

# Print the issue's labels, one per line. Fails when they cannot be read.
tracker_list_issue_labels() {
  local issue
  issue=$(_jira_api GET "/issue/${ISSUE_NUMBER}?fields=labels") || return 1
  printf '%s' "${issue}" | jq -r '.fields.labels[]'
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
# issues-cli.lib.sh — Issue creation, label and component changes through the
# fullsend CLI.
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
# request. Every other failure (validation, credentials, API, transport)
# exits with status 1.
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

# tracker_dispatch_triage TARGET NUMBER CREATED_URL — apply ready-for-triage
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
    --label "ready-for-triage" \
    --description "Triggers triage agent dispatch" --color "0E8A16" > /dev/null || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
    echo "::warning::ready-for-triage was not added to $(_gha_sanitize "${created_url}"): refused by allowed_targets or the tracker" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "::warning::Failed to add ready-for-triage label to $(_gha_sanitize "${created_url}")" >&2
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
# skip-triage, plus each label in the comma-separated TRIAGE_SKIP_LABELS.
# Returns 0 when the issue carries one, 1 when it carries none, and 2 when
# its labels cannot be read. Call after tracker_parse_issue_url.
triage_find_skip_labels() {
  local found=1
  local issue_labels
  issue_labels=$(tracker_list_issue_labels) || return 2

  local skip_labels=("skip-triage") extra_labels label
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
# shellcheck source=lib/github-triage-images.lib.sh
# BEGIN bundled: lib/github-triage-images.lib.sh
# shellcheck shell=bash
# github-triage-images.lib.sh — Stage authorized issue images for the triage
# and code agents.
#
# Bundled into pre-triage.sh and pre-code.sh. On GitHub, triage looks at the images attached
# to the issue body and its comments (agents/triage.md Step 1a). Only images
# posted by the issue author, or by a user whose role on the repository is
# admin, maintain or write, may reach the model (#2172). This runs on the
# runner, before the sandbox exists: it checks each poster, downloads the
# allowed images and writes them, with a manifest, to
# ${RUNNER_TEMP}/fullsend-triage-images. harness/triage.yaml copies each file
# into the sandbox with an optional host_files entry; the sandbox itself has
# no route to the image hosts.
#
# An image is left out when its poster lacks the role and when the
# permission lookup fails. The manifest counts those images so the triage
# comment can report them.
#
# The code agent (code_stage_issue_images, #1922) gets the same poster check
# and the same download, and writes to ${RUNNER_TEMP}/fullsend-code-images.
# It keeps a file only when its leading bytes are a PNG, JPEG, GIF or WebP
# signature: the server's content type and the file extension are not trusted,
# so an SVG, or HTML named .png, never reaches the agent. Its manifest says
# what the agent got and what it did not get.
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO         — owner/repo
#   ISSUE_NUMBER — issue number
#
# Expected env vars:
#   GH_TOKEN     — GitHub token that can read the issue and its comments
#   RUNNER_TEMP  — runner temp directory (set by GitHub Actions)

[[ -n "${GITHUB_TRIAGE_IMAGES_SH_LOADED:-}" ]] && return 0
GITHUB_TRIAGE_IMAGES_SH_LOADED=1

# harness/triage.yaml mounts manifest.json and image-1 .. image-10 from this
# directory; keep the names and the limit in sync with it.
TRIAGE_IMAGES_MAX=10

# _triage_image_role_allows ROLE_NAME PERMISSION — succeed for admin,
# maintain and write. The collaborator permission endpoint reports maintain
# as permission "write" and triage as "read", so built-in role names are
# cross-checked against permission and a custom role falls back to its base
# permission, as fullsend's e2e gate does (internal/e2eauth/role.go).
_triage_image_role_allows() {
  local role_name="$1" permission="$2"
  case "${role_name}" in
    admin) [[ "${permission}" == "admin" ]] ;;
    maintain|write) [[ "${permission}" == "write" ]] ;;
    triage|read) return 1 ;;
    *) [[ "${permission}" == "admin" || "${permission}" == "write" ]] ;;
  esac
}

# _triage_image_poster_allowed LOGIN — succeed when LOGIN has the admin,
# maintain or write role on REPO. A login that is not a plain user name
# (empty for a deleted account, or a bot) and a failed lookup both fail.
_triage_image_poster_allowed() {
  local login="$1" fields role_name permission
  [[ "${login}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  fields=$(gh api "repos/${REPO}/collaborators/${login}/permission" \
    --jq '[(.role_name // ""), (.permission // "")] | @tsv' 2>/dev/null) || return 1
  IFS=$'\t' read -r role_name permission <<< "${fields}"
  _triage_image_role_allows "${role_name}" "${permission}"
}

# _triage_image_poster_ok POSTER AUTHOR — succeed when POSTER is the issue
# author or has the admin, maintain or write role. Each login is looked up
# once: the caller declares the newline-delimited lists allowed_logins and
# denied_logins (both starting as $'\n') that this function appends to.
_triage_image_poster_ok() {
  local poster="$1" author="$2"
  [[ -n "${author}" && "${poster}" == "${author}" ]] && return 0
  [[ "${denied_logins}" == *$'\n'"${poster}"$'\n'* ]] && return 1
  if [[ "${allowed_logins}" != *$'\n'"${poster}"$'\n'* ]]; then
    if _triage_image_poster_allowed "${poster}"; then
      allowed_logins+="${poster}"$'\n'
    else
      denied_logins+="${poster}"$'\n'
      return 1
    fi
  fi
  return 0
}

# _triage_image_list_posts WORK COMMENT_SOURCE_JQ — fetch the rendered issue
# and comments and write WORK/posts.tsv (poster, source, URL; a deleted
# account's empty login is written as "-" so the fields stay aligned). The
# source of a body image is "issue body"; COMMENT_SOURCE_JQ is the jq
# expression for a comment's source, evaluated with the comment as $c. Sets
# the caller's local `author` to the issue author. Fails when the issue or
# its comments cannot be read.
_triage_image_list_posts() {
  local work="$1" comment_source="$2"
  local issue_json="${work}/issue.json" comments_json="${work}/comments.json"
  local posts="${work}/posts.tsv"
  local imgs='def imgs: [(.body_html // "") | scan("src=\"(https://(?:private-)?user-images\\.githubusercontent\\.com/[A-Za-z0-9._~%&;=?/:+-]+)\"") | .[0] | gsub("&amp;"; "&")] | unique | .[];'
  gh api -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}" > "${issue_json}" 2>/dev/null \
    && gh api --paginate -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" > "${comments_json}" 2>/dev/null \
    && author=$(jq -r '.user.login // ""' "${issue_json}" 2>/dev/null) \
    && jq -r "${imgs}"' . as $i | ($i | imgs) | [(if ($i.user.login // "") == "" then "-" else $i.user.login end), "issue body", .] | @tsv' \
      "${issue_json}" > "${posts}" 2>/dev/null \
    && jq -r "${imgs}"' .[] | . as $c | ($c | imgs) | [(if ($c.user.login // "") == "" then "-" else $c.user.login end), '"${comment_source}"', .] | @tsv' \
      "${comments_json}" >> "${posts}" 2>/dev/null
}

# _triage_image_download URL OUT — download URL to OUT without credentials
# and print its content type. Never prints the URL: private image URLs carry
# a signed token.
_triage_image_download() {
  local url="$1" out="$2"
  curl --fail --silent --proto '=https' --max-time 60 --max-filesize 20000000 \
    --output "${out}" --write-out '%{content_type}' "${url}" 2>/dev/null
}

# triage_stage_issue_images — write the allowed images and manifest.json to
# ${RUNNER_TEMP}/fullsend-triage-images. Never fails the run: when the images
# cannot be listed, no manifest is written and triage runs without images.
triage_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for triage"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-triage-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for triage"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for triage"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '"comment"'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for triage"
    rm -rf "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local omitted=0 unreadable=0 attempted=0 staged=0
  local poster source url path ext ctype out
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"
    ext="${path##*.}"
    case "$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')" in
      svg|mp4|mov|webm) continue ;;
    esac

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      omitted=$((omitted + 1))
      continue
    fi

    [[ "${attempted}" -lt "${TRIAGE_IMAGES_MAX}" ]] || continue
    attempted=$((attempted + 1))
    out="${dir}/image-${attempted}"
    ctype=""
    if ctype=$(_triage_image_download "${url}" "${out}"); then
      ctype="$(printf '%s' "${ctype%%;*}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    else
      ctype=""
    fi
    case "${ctype}" in
      image/png|image/jpeg|image/gif|image/webp)
        jq -nc --arg file "image-${attempted}" --arg source "${source}" \
          --arg posted_by "${poster}" --arg content_type "${ctype}" \
          '{file: $file, source: $source, posted_by: $posted_by, content_type: $content_type}' >> "${entries}"
        staged=$((staged + 1))
        ;;
      *)
        rm -f "${out}"
        unreadable=$((unreadable + 1))
        ;;
    esac
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson omitted "${omitted}" \
      --argjson unreadable "${unreadable}" \
      '{images: $images, omitted: $omitted, unreadable: $unreadable}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for triage"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${omitted} left out (poster not authorized), ${unreadable} unreadable"
}

# harness/code.yaml mounts manifest.json and image-1 .. image-10 from
# ${RUNNER_TEMP}/fullsend-code-images; keep the names and the limit in sync
# with it.
CODE_IMAGES_MAX=10
# At most this many downloads are tried in total, kept or failed, so an
# issue author cannot make the runner download any number of files that fail
# the type check.
CODE_IMAGES_MAX_ATTEMPTS=20

# _code_image_type FILE — print the image type found from FILE's leading
# bytes and succeed for PNG, JPEG, GIF and WebP only. Neither the server's
# content type nor the file name is consulted, so SVG, HTML named .png and an
# empty file all fail.
_code_image_type() {
  local sig
  sig=$(od -An -tx1 -N12 -v "$1" 2>/dev/null | tr -d ' \n') || return 1
  if [[ "${sig}" =~ ^89504e470d0a1a0a ]]; then
    echo image/png
  elif [[ "${sig}" =~ ^ffd8ff ]]; then
    echo image/jpeg
  elif [[ "${sig}" =~ ^474946383[79]61 ]]; then
    echo image/gif
  elif [[ "${sig}" =~ ^52494646.{8}57454250 ]]; then
    echo image/webp
  else
    return 1
  fi
}

# code_stage_issue_images — write the allowed raster images and manifest.json
# to ${RUNNER_TEMP}/fullsend-code-images for the code agent. Expects REPO and
# ISSUE_NUMBER like triage_stage_issue_images. Never fails the run: when the
# images cannot be listed, no manifest is written and the agent works without
# images.
#
# manifest.json: {images: [{file, source, posted_by, type, attachment_id}],
# not_authorized, failed, over_limit}. source is "issue body" or the
# comment's link; type comes from the file's bytes; attachment_id is the last
# part of the image URL's path (no query), which maps the file back to its
# link in the issue. not_authorized counts images left out because of who
# posted them (or a failed role lookup), failed counts downloads that failed
# or files that are not PNG, JPEG, GIF or WebP, and over_limit counts
# authorized images beyond the first CODE_IMAGES_MAX kept or after
# CODE_IMAGES_MAX_ATTEMPTS downloads were tried. Signed URLs are
# never written to the manifest or the log.
code_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for the code agent"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-code-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for the code agent"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for the code agent"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '($c.html_url // "comment")'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local not_authorized=0 failed=0 over_limit=0 staged=0 attempted=0
  local poster source url path out type
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      not_authorized=$((not_authorized + 1))
      continue
    fi
    if [[ "${staged}" -ge "${CODE_IMAGES_MAX}" \
        || "${attempted}" -ge "${CODE_IMAGES_MAX_ATTEMPTS}" ]]; then
      over_limit=$((over_limit + 1))
      continue
    fi

    attempted=$((attempted + 1))
    out="${dir}/image-$((staged + 1))"
    if _triage_image_download "${url}" "${out}" > /dev/null \
        && type=$(_code_image_type "${out}"); then
      staged=$((staged + 1))
      jq -nc --arg file "image-${staged}" --arg source "${source}" \
        --arg posted_by "${poster}" --arg type "${type}" \
        --arg attachment_id "${path##*/}" \
        '{file: $file, source: $source, posted_by: $posted_by, type: $type, attachment_id: $attachment_id}' >> "${entries}"
    else
      rm -f "${out}"
      failed=$((failed + 1))
    fi
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson not_authorized "${not_authorized}" \
      --argjson failed "${failed}" --argjson over_limit "${over_limit}" \
      '{images: $images, not_authorized: $not_authorized, failed: $failed, over_limit: $over_limit}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${not_authorized} left out (poster not authorized), ${failed} failed, ${over_limit} over the limit"
}
# END bundled: lib/github-triage-images.lib.sh
# shellcheck source=lib/triage-components.lib.sh
# BEGIN bundled: lib/triage-components.lib.sh
# shellcheck shell=bash
# triage-components.lib.sh — Stage the triaged issue's component data for
# the jira-components skill.
#
# Bundled into pre-triage.sh (#2350). The triage sandbox has no fullsend CLI
# access to the tracker, so this runs on the runner, before the sandbox
# exists. It reads the project's components (`fullsend issues
# list-components`) and the issue's current components (`fullsend issues
# get`) through issues_cli (lib/issues-cli.lib.sh), which brings the
# connection, credentials and allowed_targets checks. It writes the result,
# with a status, to components.json in a directory specific to this CI job
# (see _triage_components_dir). harness/triage.yaml copies that file into the
# sandbox, where skills/jira-components reads it. The file holds only tracker
# data, never credentials or configuration.
#
# components.json is one of:
#   {"status":"ok","available":[{"name":"...","description":"..."}],"current":["..."]}
#       Both reads succeeded. "available" is [] when the project defines no
#       components; "description" is present only when set.
#   {"status":"unsupported"}
#       The tracker has no components (CLI exit ISSUES_CLI_UNSUPPORTED_RC);
#       GitHub and GitLab, where no request is sent.
#   {"status":"denied","read":"available"|"current"}
#       The read was refused by allowed_targets or the tracker (CLI exit
#       ISSUES_CLI_DENIED_RC). Needs a fullsend CLI whose `issues get` and
#       `issues list-components` exit 12 for a read refusal; a CLI that
#       exits 1 for it is staged as "failed" instead (see docs/triage.md).
#   {"status":"failed","read":"available"|"current"}
#       Any other failure, including output that is not the expected shape.
#
# Expected globals (set by tracker_parse_issue_url and triage-ops.lib.sh):
#   FULLSEND_TRACKER, REPO, ISSUE_NUMBER, JIRA_ISSUE_NUM (Jira),
#   ISSUES_CLI_SOURCE_REPO
#
# Expected env vars:
#   RUNNER_TEMP — runner temp directory (set by GitHub Actions)
#   GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_JOB (GitHub Actions) or
#   CI_JOB_ID (GitLab CI) — identify this job; at least GITHUB_RUN_ID or
#   CI_JOB_ID must be set

[[ -n "${TRIAGE_COMPONENTS_SH_LOADED:-}" ]] && return 0
TRIAGE_COMPONENTS_SH_LOADED=1

# _triage_components_dir — print this job's staging directory:
#   ${RUNNER_TEMP}/fullsend-triage-components/run-<GITHUB_RUN_ID>-<GITHUB_RUN_ATTEMPT>-<GITHUB_JOB>-<CI_JOB_ID>
# GitLab jobs default RUNNER_TEMP to /tmp, which concurrent jobs can share, so
# the directory is named for the job. harness/triage.yaml expands the same
# template from the same variables; keep the two in step. Fails, printing
# nothing, without RUNNER_TEMP or a job identifier, so that jobs without an
# identity never share a directory.
_triage_components_dir() {
  [[ -n "${RUNNER_TEMP:-}" ]] || return 1
  [[ -n "${GITHUB_RUN_ID:-}${CI_JOB_ID:-}" ]] || return 1
  printf '%s/fullsend-triage-components/run-%s-%s-%s-%s\n' "${RUNNER_TEMP}" \
    "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-}" "${GITHUB_JOB:-}" "${CI_JOB_ID:-}"
}

# _triage_components_write FILE JQ_FILTER [JQ_ARGS...] — write the status
# document built by JQ_FILTER (jq -n) to FILE. Fails when jq fails.
_triage_components_write() {
  local file="$1" filter="$2"
  shift 2
  jq -nc "$@" "${filter}" > "${file}"
}

# _triage_components_read_failed FILE READ RC [MESSAGE] — log MESSAGE (by
# default the CLI exit status) and write the denied status for READ
# ("available" or "current") when RC is ISSUES_CLI_DENIED_RC, else the
# failed status.
_triage_components_read_failed() {
  local file="$1" read="$2" rc="$3" status=failed
  local message="${4:-fullsend issues exited ${rc}}"
  [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]] && status=denied
  echo "::warning::Cannot read the ${read} components (${message}; status ${status}) — triage will recommend no component changes"
  _triage_components_write "${file}" '{status: $s, read: $r}' --arg s "${status}" --arg r "${read}"
}

# triage_stage_components — write components.json to this job's directory
# (_triage_components_dir). Never fails the run: when the file cannot be
# written, none is left and the skill treats the data as unavailable.
triage_stage_components() {
  local dir
  if ! dir=$(_triage_components_dir); then
    echo "RUNNER_TEMP or the CI job identifier is not set — no component data staged for triage"
    return 0
  fi
  local file="${dir}/components.json"
  # A re-run of this job on a reused host could keep its earlier file. Only
  # this job's directory is removed, never another job's.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the component data directory — no component data staged for triage"
    return 0
  fi

  local rc=0 listed available current issue
  listed=$(issues_cli list-components --project "${REPO}") || rc=$?
  if [[ "${rc}" -eq "${ISSUES_CLI_UNSUPPORTED_RC}" ]]; then
    echo "Components are not supported on the ${FULLSEND_TRACKER} tracker"
    _triage_components_write "${file}" '{status: "unsupported"}' || rm -f "${file}"
    return 0
  fi
  if [[ "${rc}" -ne 0 ]]; then
    _triage_components_read_failed "${file}" available "${rc}" || rm -f "${file}"
    return 0
  fi
  if ! available=$(jq -ce '
      select(type == "array" and all(.[]; type == "object"
        and (.name | type == "string" and length > 0)
        and ((.description // "") | type == "string")))
      | map({name} + (if (.description // "") != "" then {description} else {} end))' \
      <<<"${listed}" 2>/dev/null); then
    _triage_components_read_failed "${file}" available 1 \
      "fullsend issues list-components returned invalid data" || rm -f "${file}"
    return 0
  fi

  rc=0
  issue=$(issues_cli get --project "${REPO}" --number "$(_triage_cli_number)") || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    _triage_components_read_failed "${file}" current "${rc}" || rm -f "${file}"
    return 0
  fi
  if ! current=$(jq -ce '.components | select(type == "array" and all(.[]; type == "string"))' \
      <<<"${issue}" 2>/dev/null); then
    _triage_components_read_failed "${file}" current 1 \
      "fullsend issues get returned no components" || rm -f "${file}"
    return 0
  fi

  if ! _triage_components_write "${file}" '{status: "ok", available: $a, current: $c}' \
      --argjson a "${available}" --argjson c "${current}"; then
    echo "::warning::Cannot write the component data — no component data staged for triage"
    rm -f "${file}"
    return 0
  fi
  echo "Components: $(jq -r '.available | length' "${file}") available, $(jq -r '.current | length' "${file}") on the issue"
}
# END bundled: lib/triage-components.lib.sh

tracker_validate_issue_url
echo "::notice::🔗 Triage target: $(_gha_sanitize "${ISSUE_URL}")"
tracker_parse_issue_url

# Skip labels (#2076): skip-triage, or a label listed in TRIAGE_SKIP_LABELS,
# keeps the issue with a planning process. Skip before the label reset so a
# skipped run changes no labels and posts no comment. A human /fs-triage
# overrides the skip: harness/triage.yaml sets TRIAGE_SKIP_LABEL_OVERRIDE for
# that event.
if [[ "${TRIAGE_SKIP_LABEL_OVERRIDE:-}" == "true" ]]; then
  echo "Human /fs-triage request — skip labels do not apply"
else
  skip_rc=0
  SKIP_LABELS="$(triage_find_skip_labels)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    SAFE_SKIP_LABEL="$(_gha_sanitize "${SKIP_LABELS%%$'\n'*}")"
    echo "::notice::Issue carries skip label '${SAFE_SKIP_LABEL}' — skipping triage"
    prescript_output "skipped" "true"
    SKIP_WHAT="skip label '${SAFE_SKIP_LABEL}'"
    SKIP_HINT="comment /fs-triage to triage it anyway"
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      # The person removes the labels by name, so they skip the log escaping.
      # fullsend turns this reason from Markdown into Jira's ADF, so \ ` * _ &
      # get a backslash; [ and < none, since its sanitizeDetail escapes them.
      SKIP_LABELS="$(sed 's/[\\`*_&]/\\&/g' <<< "${SKIP_LABELS}")"
      # Name every skip label: while one stays on the issue, adding
      # ready-for-triage again does not triage it. The names go last,
      # because fullsend's status comment shortens a long reason.
      SKIP_NAMES=""
      while IFS= read -r label; do
        SKIP_NAMES+="${SKIP_NAMES:+, }'${label}'"
      done <<< "${SKIP_LABELS}"
      SKIP_WHAT="a skip label"
      SKIP_HINT="to triage it, remove it (and ready-for-triage if present), then add ready-for-triage. Skip label: ${SKIP_NAMES}"
      if [[ "${SKIP_LABELS}" == *$'\n'* ]]; then
        SKIP_WHAT="skip labels"
        SKIP_HINT="to triage it, remove all of them (and ready-for-triage if present), then add ready-for-triage. Skip labels: ${SKIP_NAMES}"
      fi
    fi
    prescript_output "reason" "issue carries ${SKIP_WHAT}; ${SKIP_HINT}"
    exit 0
  elif [[ "${skip_rc}" -ne 1 ]]; then
    echo "::error::Cannot read the issue labels to check for skip labels" >&2
    exit 1
  fi
fi

echo "Resetting triage labels on ${REPO}#${ISSUE_NUMBER}"

TRIAGE_LABELS=(needs-info ready-to-code duplicate feature question not-planned completed pr-open)

tracker_strip_labels "${TRIAGE_LABELS[@]}"
tracker_verify_labels_stripped "${TRIAGE_LABELS[@]}"

echo "Label reset complete."

# Issue images (#2172): on GitHub, stage the images posted by the issue author
# or by a user with the admin, maintain or write role, for harness/triage.yaml
# to copy into the sandbox. Images from anyone else never reach the model.
if [[ "${FULLSEND_TRACKER}" == "github" ]]; then
  triage_stage_issue_images
fi

# Components (#2350): read the project's components and the issue's current
# components with the fullsend CLI on the runner, for harness/triage.yaml to
# copy into the sandbox. The jira-components skill reads that file; the
# sandbox has no tracker access for it. Never fails the run.
# The triaged issue's repository is the source repository the CLI always
# allows (lib/issues-cli.lib.sh).
# shellcheck disable=SC2034 # read by issues_cli
ISSUES_CLI_SOURCE_REPO="${REPO}"
triage_stage_components
