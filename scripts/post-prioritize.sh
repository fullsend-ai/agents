#!/usr/bin/env bash
# GENERATED from post-prioritize.src.sh — DO NOT EDIT. Run: make script-build
# post-prioritize.sh — Write RICE scores to the project board and post a reasoning comment.
#
# Runs on the host after sandbox cleanup. Working directory is the fullsend
# run output directory (e.g., /tmp/fullsend/agent-prioritize-<id>/).
#
# Required env vars:
#   ISSUE_URL      — HTML URL of the issue
#   FULLSEND_FORGE — "github", "gitlab", or "jira"
#
# GitHub-specific env vars (consumed inside github-prioritize-ops.lib.sh):
#   GH_TOKEN       — GitHub token with project write + issues write scope
#   ORG            — GitHub organization
#   PROJECT_NUMBER — Project board number
#
# GitLab-specific env vars (consumed inside gitlab-prioritize-ops.lib.sh):
#   GITLAB_TOKEN   — GitLab personal/project access token
#
# Jira-specific env vars (consumed inside jira-prioritize-ops.lib.sh):
#   JIRA_TOKEN      — Jira API token (from FULLSEND_JIRA_TOKEN)
#                     or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET
#                     (OAuth 2.0 client credentials) instead; not both
#   JIRA_USER_EMAIL — optional bot-user email (from FULLSEND_JIRA_EMAIL)
#   FULLSEND_DIR    — .fullsend dir for tracker.jira: base_url (site for
#                     cloud-ID discovery), api_url (gateway base, default
#                     https://api.atlassian.com), and the sticky comment.
#                     REST goes to <api_url>/ex/jira/<cloudId>/rest/api/3.
#   JIRA_BASE_URL   — Jira site URL; derived from ISSUE_URL when unset

set -euo pipefail

: "${ISSUE_URL:?ISSUE_URL must be set}"
: "${FULLSEND_FORGE:?FULLSEND_FORGE must be set}"

# shellcheck disable=SC2034
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/prioritize-ops.lib.sh
# BEGIN bundled: lib/prioritize-ops.lib.sh
# shellcheck shell=bash
# prioritize-ops.lib.sh — Forge-dispatch wrapper for prioritize operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${PRIORITIZE_OPS_SH_LOADED:-}" ]] && return 0
PRIORITIZE_OPS_SH_LOADED=1

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

case "${FULLSEND_FORGE:-}" in
  github)
# BEGIN bundled: lib/github-prioritize-ops.lib.sh
# shellcheck shell=bash
# github-prioritize-ops.lib.sh — GitHub forge operations for prioritize scripts.
#
# Bundled into pre-prioritize.sh and post-prioritize.sh via prioritize-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST/GraphQL API via CSMA helpers.
#
# Expected globals (set by forge_parse_issue_url):
#   REPO         — owner/repo (e.g., "org/repo")
#   ISSUE_NUMBER — issue number
#
# Expected env vars:
#   ISSUE_URL      — HTML URL of the issue
#   GH_TOKEN       — GitHub token with project write + issues write scope
#   ORG            — GitHub organization
#   PROJECT_NUMBER — Project board number

[[ -n "${GITHUB_PRIORITIZE_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_PRIORITIZE_OPS_SH_LOADED=1

# shellcheck source=github-api-csma.lib.sh
# BEGIN bundled: lib/github-api-csma.lib.sh
# github-api-csma.lib.sh — CSMA/CD-style resilience for GitHub API calls via gh/fullsend.
#
# Source from post-prioritize.src.sh:
#   source "${SCRIPT_DIR}/lib/github-api-csma.lib.sh"
#
# Environment (all optional):
#   GITHUB_CSMA_MAX_ATTEMPTS          — default 8
#   GITHUB_CSMA_MIN_REMAINING_CORE    — default 100
#   GITHUB_CSMA_MIN_REMAINING_GRAPHQL — default 100
#   GITHUB_CSMA_SLOT_MIN_MS           — default 250
#   GITHUB_CSMA_SLOT_MAX_MS           — default 750 (0 disables jitter)
#   GITHUB_CSMA_SPREAD_MAX_SEC        — default 60 (post-reset desync spread)
#   GITHUB_CSMA_BACKOFF_CAP_SEC       — default 120

# shellcheck shell=bash

[[ -n "${GITHUB_API_CSMA_SH_LOADED:-}" ]] && return 0
GITHUB_API_CSMA_SH_LOADED=1

_github_csma_max_attempts() {
  echo "${GITHUB_CSMA_MAX_ATTEMPTS:-8}"
}

_github_csma_min_remaining() {
  local resource="$1"
  case "${resource}" in
    graphql) echo "${GITHUB_CSMA_MIN_REMAINING_GRAPHQL:-100}" ;;
    *) echo "${GITHUB_CSMA_MIN_REMAINING_CORE:-100}" ;;
  esac
}

_github_csma_slot_min_ms() {
  echo "${GITHUB_CSMA_SLOT_MIN_MS:-250}"
}

_github_csma_slot_max_ms() {
  echo "${GITHUB_CSMA_SLOT_MAX_MS:-750}"
}

_github_csma_spread_max_sec() {
  echo "${GITHUB_CSMA_SPREAD_MAX_SEC:-60}"
}

_github_csma_backoff_cap_sec() {
  echo "${GITHUB_CSMA_BACKOFF_CAP_SEC:-120}"
}

# Add a random spread delay after a rate-limit sleep to desynchronize runners.
# Called from both github_csma_sense and _github_csma_sleep_after_rate_limit.
_github_csma_post_reset_spread() {
  local spread_max
  spread_max=$(_github_csma_spread_max_sec)
  if (( spread_max > 0 )); then
    local spread_secs=$(( RANDOM % spread_max ))
    echo "Rate limit reset — spreading ${spread_secs}s to desync from other runners..." >&2
    sleep "${spread_secs}"
  fi
}

_github_csma_emit_failure() {
  printf '%s\n' "$1" >&2
}

# Wait until the named rate_limit resource has enough quota (carrier sense).
# Usage: github_csma_sense [core|graphql] [min_remaining]
github_csma_sense() {
  local resource="${1:-core}"
  local min_remaining="${2:-$(_github_csma_min_remaining "${resource}")}"

  local info remaining reset now wait_secs
  if ! info=$(gh api rate_limit 2>/dev/null); then
    echo "WARNING: github_csma_sense: could not read rate_limit; proceeding" >&2
    return 0
  fi

  remaining=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].remaining // empty')
  reset=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].reset // empty')

  if [[ -z "${remaining}" || "${remaining}" == "null" ]]; then
    echo "WARNING: github_csma_sense: no .resources.${resource} in rate_limit; proceeding" >&2
    return 0
  fi

  if (( remaining >= min_remaining )); then
    return 0
  fi

  now=$(date +%s)
  wait_secs=$(( reset - now + 1 ))
  if (( wait_secs < 1 )); then
    wait_secs=1
  fi
  cap=$(_github_csma_backoff_cap_sec)
  if (( wait_secs > cap )); then
    wait_secs="${cap}"
  fi

  echo "Rate limit sense: ${resource} remaining=${remaining} (min=${min_remaining}); waiting ${wait_secs}s until reset..." >&2
  sleep "${wait_secs}"

  # After a rate-limit sleep, all runners wake at the same reset timestamp.
  # Spread them over a wide window to avoid a thundering herd.
  _github_csma_post_reset_spread
}

# Random inter-call delay (slot time) to reduce synchronized collisions.
github_csma_slot() {
  local max_ms min_ms span_ms delay_ms
  max_ms=$(_github_csma_slot_max_ms)
  if (( max_ms <= 0 )); then
    return 0
  fi
  min_ms=$(_github_csma_slot_min_ms)
  if (( min_ms > max_ms )); then
    min_ms="${max_ms}"
  fi
  span_ms=$(( max_ms - min_ms + 1 ))
  delay_ms=$(( min_ms + RANDOM % span_ms ))
  sleep "$(awk -v ms="${delay_ms}" 'BEGIN { printf "%.3f", ms / 1000 }')"
}

# Return 0 if combined output looks like a retryable GitHub rate limit error.
github_csma_is_rate_limit() {
  local text="$1"
  local lower
  lower=$(echo "${text}" | tr '[:upper:]' '[:lower:]')

  if echo "${lower}" | grep -qE 'http 429|status: 429'; then
    return 0
  fi
  if echo "${lower}" | grep -qE 'secondary rate limit|rate limit exceeded|api rate limit'; then
    return 0
  fi
  if echo "${lower}" | grep -qE 'http 403|status: 403'; then
    if echo "${lower}" | grep -qE 'secondary|rate limit|abuse|retry.after'; then
      return 0
    fi
  fi
  return 1
}

# Compute backoff seconds for attempt (0-based). Writes to stdout.
github_csma_backoff() {
  local attempt="$1"
  local cap base delay
  cap=$(_github_csma_backoff_cap_sec)
  base=$(( 1 << attempt ))
  if (( base > cap )); then
    base="${cap}"
  fi
  delay=$(( RANDOM % (base + 1) ))
  if (( delay < 1 )); then
    delay=1
  fi
  echo "${delay}"
}

_github_csma_sleep_after_rate_limit() {
  local attempt="$1"
  local resource="${2:-core}"
  local delay wait_secs now reset info cap

  delay=$(github_csma_backoff "${attempt}")
  if info=$(gh api rate_limit 2>/dev/null); then
    now=$(date +%s)
    reset=$(echo "${info}" | jq -r --arg r "${resource}" '.resources[$r].reset // empty')
    if [[ -n "${reset}" && "${reset}" != "null" ]]; then
      wait_secs=$(( reset - now + 1 ))
      cap=$(_github_csma_backoff_cap_sec)
      if (( wait_secs > cap )); then
        wait_secs="${cap}"
      fi
      if (( wait_secs > delay && wait_secs > 0 )); then
        delay="${wait_secs}"
      fi
    fi
  fi
  echo "GitHub API rate limit (attempt $(( attempt + 1 ))); backing off ${delay}s..." >&2
  sleep "${delay}"

  # After backing off, spread runners to avoid thundering herd on wake.
  _github_csma_post_reset_spread
}

# Run gh with CSMA/CD. First argument: rate_limit resource (core|graphql).
# Remaining arguments are passed to gh. Prints gh stdout on success.
github_csma_run() {
  local resource="${1:-core}"
  shift

  local max_attempts attempt outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  outfile=$(mktemp)
  errfile=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    gh "$@" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}

# Run producer | gh with CSMA/CD. First argument: resource; rest are gh args.
# Reads producer output from stdin (save once for retries).
github_csma_run_pipe() {
  local resource="${1:-graphql}"
  shift

  local max_attempts attempt infile outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  infile=$(mktemp)
  outfile=$(mktemp)
  errfile=$(mktemp)
  cat >"${infile}"
  # shellcheck disable=SC2064
  trap "rm -f '${infile}' '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    gh "$@" <"${infile}" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}

# Run an arbitrary command with stdin from caller; retries on rate-limit errors in output.
# First argument: rate_limit resource (core|graphql); remaining args are the command.
github_csma_run_cmd() {
  local resource="${1:-core}"
  shift

  local max_attempts attempt infile outfile errfile combined
  max_attempts=$(_github_csma_max_attempts)
  infile=$(mktemp)
  outfile=$(mktemp)
  errfile=$(mktemp)
  cat >"${infile}"
  # shellcheck disable=SC2064
  trap "rm -f '${infile}' '${outfile}' '${errfile}'" RETURN

  for (( attempt = 0; attempt < max_attempts; attempt++ )); do
    github_csma_sense "${resource}"
    github_csma_slot

    : >"${outfile}"
    : >"${errfile}"
    local rc=0
    "$@" <"${infile}" >"${outfile}" 2>"${errfile}" || rc=$?

    combined=$(cat "${outfile}" "${errfile}")
    if github_csma_is_rate_limit "${combined}"; then
      if (( attempt < max_attempts - 1 )); then
        _github_csma_sleep_after_rate_limit "${attempt}" "${resource}"
        continue
      fi
      _github_csma_emit_failure "${combined}"
      return 1
    fi

    if (( rc != 0 )); then
      _github_csma_emit_failure "${combined}"
      return 1
    fi
    cat "${outfile}"
    return 0
  done

  return 1
}
# END bundled: lib/github-api-csma.lib.sh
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

forge_validate_issue_url() {
  local path
  if ! path=$(_github_url_path "${ISSUE_URL}") \
    || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/issues/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected pattern: $(_gha_sanitize "${ISSUE_URL}")" >&2
    return 1
  fi
}

forge_parse_issue_url() {
  REPO=$(_github_url_path "${ISSUE_URL}" | sed 's|/issues/.*||')
  ISSUE_NUMBER=$(basename "${ISSUE_URL}")
}

# --- Project board operations ---

forge_update_project_scores() {
  local reach="$1"
  local impact="$2"
  local confidence="$3"
  local effort="$4"
  local score="$5"

  if [[ -z "${ORG:-}" || -z "${PROJECT_NUMBER:-}" ]]; then
    echo "::notice::ORG or PROJECT_NUMBER not set — skipping project board update"
    return 0
  fi

  # Resolve project and item IDs.
  local project_id
  project_id=$(github_csma_run graphql project view "${PROJECT_NUMBER}" --owner "${ORG}" --format json | jq -r '.id')

  local issue_node_id
  issue_node_id=$(github_csma_run core api "repos/${REPO}/issues/${ISSUE_NUMBER}" --jq '.node_id')

  # Find the project item ID for this issue via the issue's projectItems connection.
  local item_response
  item_response=$(github_csma_run graphql api graphql -f query='
    query($issueId: ID!) {
      node(id: $issueId) {
        ... on Issue {
          projectItems(first: 10) {
            nodes {
              id
              project { id }
            }
          }
        }
      }
    }
  ' -f issueId="${issue_node_id}")

  local item_id
  item_id=$(echo "${item_response}" | jq -r --arg pid "${project_id}" \
    '(.data.node.projectItems.nodes // [])[] | select(.project.id == $pid) | .id')

  if [[ -z "${item_id}" || "${item_id}" == "null" ]]; then
    echo "ERROR: issue $(_gha_sanitize "${ISSUE_URL}") not found on project board (project: ${PROJECT_NUMBER}, org: ${ORG})" >&2
    return 1
  fi

  # Get field IDs for all RICE fields.
  local fields_json
  fields_json=$(github_csma_run graphql project field-list "${PROJECT_NUMBER}" --owner "${ORG}" --format json)

  _get_field_id() {
    echo "${fields_json}" | jq -r --arg name "$1" '.fields[] | select(.name == $name) | .id'
  }

  local reach_field_id impact_field_id confidence_field_id effort_field_id score_field_id
  reach_field_id=$(_get_field_id "RICE Reach")
  impact_field_id=$(_get_field_id "RICE Impact")
  confidence_field_id=$(_get_field_id "RICE Confidence")
  effort_field_id=$(_get_field_id "RICE Effort")
  score_field_id=$(_get_field_id "RICE Score")

  local fid_var
  for fid_var in reach_field_id impact_field_id confidence_field_id effort_field_id score_field_id; do
    if [[ -z "${!fid_var}" ]]; then
      echo "ERROR: ${fid_var} not found on project board (project: ${PROJECT_NUMBER}, org: ${ORG}). Run scripts/setup-prioritize.sh first." >&2
      return 1
    fi
  done

  # Update each field on the project item.
  _update_field() {
    local field_id="$1"
    local value="$2"
    jq -n \
      --arg pid "${project_id}" \
      --arg iid "${item_id}" \
      --arg fid "${field_id}" \
      --argjson val "${value}" \
      '{
        query: "mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $value: Float!) { updateProjectV2ItemFieldValue(input: { projectId: $projectId, itemId: $itemId, fieldId: $fieldId, value: { number: $value } }) { projectV2Item { id } } }",
        variables: {projectId: $pid, itemId: $iid, fieldId: $fid, value: $val}
      }' | github_csma_run_pipe graphql api graphql --input -
  }

  echo "Writing scores to project board (CSMA-aware)..."
  _update_field "${reach_field_id}" "${reach}"
  _update_field "${impact_field_id}" "${impact}"
  _update_field "${confidence_field_id}" "${confidence}"
  _update_field "${effort_field_id}" "${effort}"
  _update_field "${score_field_id}" "${score}"
  echo "Project fields updated."
}

# --- Comments ---

forge_post_sticky_comment() {
  : "${GH_TOKEN:?GH_TOKEN must be set}"
  local body="$1"
  local marker="$2"
  printf '%s' "${body}" | github_csma_run_cmd core fullsend post-comment \
    --repo "${REPO}" \
    --number "${ISSUE_NUMBER}" \
    --marker "${marker}" \
    --token "${GH_TOKEN}" \
    --result - >/dev/null
}
# END bundled: lib/github-prioritize-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-prioritize-ops.lib.sh
# shellcheck shell=bash
# gitlab-prioritize-ops.lib.sh — GitLab forge operations for prioritize scripts.
#
# Bundled into pre-prioritize.sh and post-prioritize.sh via prioritize-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected globals (set by forge_parse_issue_url):
#   REPO           — plain project path (e.g., "group/project")
#   REPO_ENCODED   — URL-encoded project path (e.g., "group%2Fproject")
#   ISSUE_NUMBER   — issue IID
#   GITLAB_HOST    — API host (e.g., "gitlab.com")
#
# Expected env vars:
#   ISSUE_URL      — HTML URL of the issue
#   GITLAB_TOKEN   — GitLab personal/project access token

[[ -n "${GITLAB_PRIORITIZE_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_PRIORITIZE_OPS_SH_LOADED=1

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
    echo "ERROR: GITLAB_HOST is not set — call forge_parse_issue_url first" >&2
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

_GITLAB_BOT_USERNAME=""

_gitlab_bot_username() {
  if [[ -z "${_GITLAB_BOT_USERNAME}" ]]; then
    _GITLAB_BOT_USERNAME=$(_gitlab_api GET "/user" 2>/dev/null | jq -r '.username // empty')
    if [[ -z "${_GITLAB_BOT_USERNAME}" ]]; then
      echo "ERROR: failed to determine GitLab token owner via GET /user" >&2
      return 1
    fi
  fi
  echo "${_GITLAB_BOT_USERNAME}"
}

# --- URL handling ---

forge_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+/-/issues/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected GitLab pattern: $(_gha_sanitize "${ISSUE_URL}")" >&2
    return 1
  fi
  local host
  host=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  _validate_gitlab_host "${host}" || return 1
}

forge_parse_issue_url() {
  # Extract host, project path, and issue IID from URL.
  # e.g., https://gitlab.com/group/subgroup/project/-/issues/42
  GITLAB_HOST=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  REPO=$(echo "${ISSUE_URL}" | sed -E 's|^https://[^/]+/(.+)/-/issues/[0-9]+$|\1|')
  REPO_ENCODED=$(printf '%s' "${REPO}" | jq -sRr @uri)
  ISSUE_NUMBER=$(basename "${ISSUE_URL}")
}

# --- Project board operations ---

forge_update_project_scores() {
  # GitLab custom fields API integration deferred. The GitLab Issues API
  # ignores unknown top-level keys (returns 200 silently), so writing RICE
  # field names there is a no-op. The correct Custom Fields API requires
  # field IDs resolved at runtime and is only available on Premium/Ultimate.
  # Scores are always available in the reasoning comment.
  echo "::notice::GitLab custom fields not yet implemented — scores are in comment only"
  return 0
}

# --- Comments ---

forge_post_sticky_comment() {
  : "${GITLAB_TOKEN:?GITLAB_TOKEN must be set}"
  local body="$1"
  local marker="$2"
  local marked_body="${marker}
${body}"

  local bot_user
  bot_user=$(_gitlab_bot_username) || {
    echo "::warning::Could not resolve bot username; falling back to non-sticky comment" >&2
    _gitlab_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
      --data-urlencode "body=${marked_body}" > /dev/null \
      || echo "::warning::Failed to post fallback comment" >&2
    return 0
  }

  local notes="[]"
  local page=1 max_pages=50
  while [[ "${page}" -le "${max_pages}" ]]; do
    local batch
    batch=$(_gitlab_api GET "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes?per_page=100&sort=asc&page=${page}" 2>/dev/null) || break
    local count
    count=$(echo "${batch}" | jq 'length') || break
    [[ "${count}" -eq 0 ]] && break
    notes=$(echo "${notes}" "${batch}" | jq -s 'add')
    page=$((page + 1))
  done

  local match
  match=$(echo "${notes}" | jq --arg marker "${marker}" --arg user "${bot_user}" \
    '[.[] | select(.author.username == $user and (.body | startswith($marker)))][0] // empty')

  local note_id
  note_id=$(echo "${match}" | jq -r '.id // empty')

  if [[ -n "${note_id}" ]]; then
    local old_body
    old_body=$(echo "${match}" | jq -r '.body // empty')
    local stripped_old
    local escaped_marker
    escaped_marker=$(printf '%s' "${marker}" | sed 's/[].[*^$()+?{|\\]/\\&/g; s|/|\\/|g')
    stripped_old=$(echo "${old_body}" | sed "1{/^${escaped_marker}$/d;}")
    if [[ -n "${stripped_old}" ]]; then
      local history
      history=$(printf '\n\n<details>\n<summary>Previous run</summary>\n\n%s\n\n</details>' "${stripped_old}")
      local max_len=60000
      if [[ ${#history} -gt ${max_len} ]]; then
        history="${history:0:${max_len}}
...(truncated)"
      fi
      marked_body="${marked_body}${history}"
    fi
    _gitlab_api PUT "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes/${note_id}" \
      --data-urlencode "body=${marked_body}" > /dev/null \
      || { echo "::warning::Failed to update sticky comment (note ${note_id})" >&2; return 1; }
  else
    _gitlab_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
      --data-urlencode "body=${marked_body}" > /dev/null \
      || { echo "::warning::Failed to post comment" >&2; return 1; }
  fi
}
# END bundled: lib/gitlab-prioritize-ops.lib.sh
    ;;
  jira)
# BEGIN bundled: lib/jira-prioritize-ops.lib.sh
# shellcheck shell=bash
# jira-prioritize-ops.lib.sh — Jira Cloud forge operations for prioritize.
#
# Bundled into pre-prioritize.sh and post-prioritize.sh via prioritize-ops.lib.sh.
# Field writes use curl against the Jira Cloud REST API v3. Sticky comments
# shell out to `fullsend issues post-comment --tracker jira`.
#
# This forge is dark: GitHub and GitLab /fs-prioritize dispatch is unchanged.
# These functions run only when FULLSEND_FORGE=jira.
#
# Writes five custom fields, resolved by exact name:
#   Reach, Impact, Effort, RICE Score — number/float
#   Confidence — select list (shared Jira field; not a number)
# GitHub and GitLab /fs-prioritize are unchanged. The sticky comment still
# prints the agent floats and the RICE formula. Confidence is mapped onto
# the select options only for the Jira field write; the mapped label is
# never used to compute RICE Score. Never writes Rank, Priority, status,
# assignee, or any other Jira field.
#
# Jira Cloud only (v1): the issue host must match *.atlassian.net.
#
# Expected globals (set by forge_parse_issue_url):
#   REPO           — Jira project key (e.g., "AISDLC")
#   ISSUE_NUMBER   — full Jira issue key (e.g., "AISDLC-8")
#   JIRA_ISSUE_NUM — numeric issue suffix (e.g., "8")
#   JIRA_BASE_URL  — Jira site URL (e.g., "https://redhat.atlassian.net")
#
# Expected env vars:
#   ISSUE_URL       — HTML URL (https://<host>.atlassian.net/browse/KEY)
#   JIRA_TOKEN      — Jira API token (token modes), or
#   FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET — OAuth 2.0
#                     client credentials, the alternative to the token.
#                     Exactly one mode: both set fails closed, none fails.
#   JIRA_USER_EMAIL — optional bot-user email; empty selects Bearer auth
#   FULLSEND_DIR    — .fullsend dir whose config holds the Jira connection
#                     (connections.jira or the legacy tracker.jira)
#
# REST routing mirrors fullsend's Jira Scoped client
# (internal/forge/jira/scoped.go): the Jira connection's api_url is the
# gateway base (default https://api.atlassian.com), the cloud ID is
# discovered from the site at its base_url (<base_url>/_edge/tenant_info),
# and every REST call goes to
#   <api_url>/ex/jira/<cloudId>/rest/api/3/...
# The site must match the ISSUE_URL host, and credentials are never sent to
# the tenant_info lookup. A JIRA_API_URL environment variable is not read
# here: the gateway comes only from the Jira connection in the config
# (resolved by jira-config.lib.sh), as it does for the `fullsend issues` CLI.

[[ -n "${JIRA_PRIORITIZE_OPS_SH_LOADED:-}" ]] && return 0
JIRA_PRIORITIZE_OPS_SH_LOADED=1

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
# shellcheck source=jira-config.lib.sh
# BEGIN bundled: lib/jira-config.lib.sh
# shellcheck shell=bash
# jira-config.lib.sh — Effective Jira connection settings for host-side scripts.
#
# Bundled into the prioritize and retro scripts through their Jira libraries.
# Their host-side Jira REST calls must reach the same gateway and tenant as
# the `fullsend issues` CLI they also shell out to, so the settings are
# resolved the way fullsend resolves its Jira connection
# (config.EntityConfig.JiraConnection): connections.jira, declared explicitly
# or translated from the legacy tracker.jira block. Only that connection uses
# the FULLSEND_JIRA_* credentials; a Jira connection under another name has
# no credential binding, and fullsend refuses it.
#
# Layering follows fullsend's config loader: config.yaml is layered over
# config.base.yaml. connections entries merge by name, and the more specific
# layer replaces a whole entry. tracker is layered as a whole object: a
# missing, null or bare tracker inherits the base. An effective tracker.jira
# cannot be combined with a Jira connection, even from different layers.
#
# Expected env vars:
#   FULLSEND_DIR — .fullsend directory holding config.yaml / config.base.yaml

[[ -n "${JIRA_CONFIG_SH_LOADED:-}" ]] && return 0
JIRA_CONFIG_SH_LOADED=1

# jira_config_value KEY — print the trimmed effective value of the Jira
# connection setting KEY (base_url or api_url). Prints nothing when no layer
# configures a Jira connection or the key is unset. Fails closed (non-zero)
# when a config layer exists but cannot be read (yq missing or a parse
# error), or when the configuration is one fullsend refuses, so calls are
# never routed to the default gateway or past the tenant check by accident.
jira_config_value() {
  local key="$1" dir="${FULLSEND_DIR:-}" cfg json result
  local tracker="null" base_conns="{}" overlay_conns="{}"
  [[ -n "${dir}" ]] || return 0
  [[ -f "${dir}/config.yaml" || -f "${dir}/config.base.yaml" ]] || return 0
  if ! command -v yq &>/dev/null; then
    echo "ERROR: a config file exists under FULLSEND_DIR but yq is not installed — cannot read the Jira connection ${key}" >&2
    return 1
  fi
  # Base first, so the overlay replaces what it sets.
  for cfg in config.base.yaml config.yaml; do
    [[ -f "${dir}/${cfg}" ]] || continue
    json=$(yq -o=json -I=0 '.tracker' "${dir}/${cfg}" 2>/dev/null) || {
      echo "ERROR: failed to parse the Jira connection settings from ${cfg}" >&2
      return 1
    }
    [[ -n "${json}" && "${json}" != "null" ]] && tracker="${json}"
    json=$(yq -o=json -I=0 '.connections // {}' "${dir}/${cfg}" 2>/dev/null) || {
      echo "ERROR: failed to parse the Jira connection settings from ${cfg}" >&2
      return 1
    }
    [[ -n "${json}" ]] || json="{}"
    if [[ "${cfg}" == "config.yaml" ]]; then
      overlay_conns="${json}"
    else
      base_conns="${json}"
    fi
  done
  # Prints "V<value>" or "E<error>".
  result=$(jq -nr --arg key "${key}" --argjson t "${tracker}" \
    --argjson base "${base_conns}" --argjson overlay "${overlay_conns}" '
    def str: if . == null then "" elif type == "string" then . else tostring end;
    if ($base | type) != "object" or ($overlay | type) != "object" then
      "Econnections must be a mapping"
    else
      ($base + $overlay) as $c
      | [$c | to_entries[] | select(.key != "jira" and (.value | type) == "object" and .value.kind == "jira") | .key] as $others
      | if ($t | type) == "object" and ($t | has("jira")) then
          if ($c | has("jira")) or ($others | length) > 0 then
            "Etracker.jira cannot be combined with a Jira connection (connections.\((([$c | keys[] | select(. == "jira")]) + $others) | join(", connections."))): move the tracker.jira settings to connections.jira and remove tracker"
          else
            "V" + ($t.jira | if type == "object" then .[$key] else null end | str)
          end
        elif $c | has("jira") then
          ($c.jira | if type == "object" then . else {} end) as $j
          | ($j.kind | str) as $kind
          | if $kind != "" and $kind != "jira" then
              "Econnections.jira has kind \($kind), not jira"
            else
              "V" + ($j[$key] | str)
            end
        elif ($others | length) > 0 then
          "EJira connection connections.\($others | join(", connections.")) has no credential binding, because only connections.jira uses the FULLSEND_JIRA_* credentials: rename it to jira"
        else
          "V"
        end
    end') || {
    echo "ERROR: failed to resolve the Jira connection ${key} from the config under FULLSEND_DIR" >&2
    return 1
  }
  if [[ "${result}" != V* ]]; then
    echo "ERROR: $(_gha_sanitize "${result#E}")" >&2
    return 1
  fi
  result="${result#V}"
  result="${result#"${result%%[![:space:]]*}"}"
  result="${result%"${result##*[![:space:]]}"}"
  printf '%s' "${result}"
}
# END bundled: lib/jira-config.lib.sh

_jira_require_vars() {
  if [[ -z "${JIRA_BASE_URL:-}" ]]; then
    echo "ERROR: JIRA_BASE_URL is not set" >&2
    return 1
  fi
}

# Select the credential mode once, before any Jira REST or `fullsend issues`
# call, the way the triage and scribe libraries do: a token, or the client
# credentials, but never both and never neither. Client credentials mint
# the Bearer access token here, in the script's own shell, so the
# $(_jira_api ...) calls reuse it. A mint failure is fatal: prioritize
# writes nothing without a usable credential. Not called at source time,
# because pre-prioritize bundles this library and only validates the URL.
# The gateway comes from the Jira connection's api_url (default
# https://api.atlassian.com), which accepts minted access tokens, so
# JIRA_API_URL is not required in client-credentials mode.
_jira_auth_init() {
  [[ -n "${_JIRA_PRIORITIZE_AUTH_READY:-}" ]] && return 0
  jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || return 1
  if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
    echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
    return 1
  fi
  jira_auth_mint || return 1
  _JIRA_PRIORITIZE_AUTH_READY=1
}

# Validate an https URL that credentials or lookups will be sent to: no
# userinfo, query, fragment, or whitespace. Trailing slashes are stripped.
_jira_clean_https_url() {
  local what="$1" url="$2"
  while [[ "${url}" == */ ]]; do
    url="${url%/}"
  done
  if [[ ! "${url}" =~ ^https:// ]]; then
    echo "ERROR: Jira ${what} must be https, got: $(_gha_sanitize "${url}")" >&2
    return 1
  fi
  if [[ ! "${url}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]]; then
    echo "ERROR: Jira ${what} is not a plain https URL: $(_gha_sanitize "${url}")" >&2
    return 1
  fi
  printf '%s\n' "${url}"
}

# Gateway base: the Jira connection's api_url, default
# https://api.atlassian.com.
_jira_gateway_base() {
  local url
  url=$(jira_config_value api_url) || return 1
  _jira_clean_https_url "REST base" "${url:-https://api.atlassian.com}"
}

# Site URL used for cloud-ID discovery: the Jira connection's base_url when
# set, else JIRA_BASE_URL (already tied to the ISSUE_URL host). It must be
# the tenant that owns the issue, so a config pointing at another site fails
# closed instead of routing writes to a different tenant.
_jira_site_base() {
  local cfg_base site
  _jira_require_vars || return 1
  cfg_base=$(jira_config_value base_url) || return 1
  if [[ -n "${cfg_base}" ]]; then
    cfg_base=$(_jira_clean_https_url "connection base_url" "${cfg_base}") || return 1
    if [[ "${cfg_base}" != "${JIRA_BASE_URL}" ]]; then
      echo "ERROR: Jira connection base_url ('$(_gha_sanitize "${cfg_base}")') does not match ISSUE_URL host ('$(_gha_sanitize "${JIRA_BASE_URL}")') — refusing to route Jira calls to a different tenant" >&2
      return 1
    fi
  fi
  site=$(_jira_clean_https_url "site URL" "${JIRA_BASE_URL}") || return 1
  case "${site#https://}" in
    *.atlassian.net) ;;
    *)
      echo "ERROR: Jira site '$(_gha_sanitize "${site}")' is not in the allowed host list" >&2
      return 1
      ;;
  esac
  printf '%s\n' "${site}"
}

# Resolve the site's cloud ID once from <site>/_edge/tenant_info. The
# lookup is unauthenticated and does not follow redirects. The value must
# be a UUID before it is placed in a URL path.
#
# Sets JIRA_CLOUD_ID and JIRA_CLOUD_ID_SITE in the caller's shell (do not
# call it inside $(...), or the cache is lost).
_jira_resolve_cloud_id() {
  local site resp id
  site=$(_jira_site_base) || return 1
  if [[ "${JIRA_CLOUD_ID_SITE:-}" == "${site}" && -n "${JIRA_CLOUD_ID:-}" ]]; then
    return 0
  fi
  resp=$(curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    "${site}/_edge/tenant_info") || {
    echo "ERROR: failed to discover Jira cloud ID from ${site}/_edge/tenant_info" >&2
    return 1
  }
  id=$(printf '%s' "${resp}" | jq -r '.cloudId // empty' 2>/dev/null) || id=""
  if [[ ! "${id}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
    echo "ERROR: Jira cloud ID discovery from ${site} returned no valid cloudId" >&2
    return 1
  fi
  JIRA_CLOUD_ID="${id}"
  JIRA_CLOUD_ID_SITE="${site}"
}

# REST calls go to <api_url>/ex/jira/<cloudId>/rest/api/3<endpoint>.
_jira_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift

  local gateway rest_root
  gateway=$(_jira_gateway_base) || return 1
  _jira_resolve_cloud_id || return 1
  rest_root="${gateway}/ex/jira/${JIRA_CLOUD_ID}/rest/api/3"

  jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "Content-Type: application/json" \
    --request "${method}" \
    "${rest_root}${endpoint}" \
    "$@"
}

# --- URL handling ---

forge_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9]*-[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected Jira pattern: $(_gha_sanitize "${ISSUE_URL}")" >&2
    return 1
  fi
  local host
  host=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/]+)/.*|\1|')
  case "${host}" in
    *.atlassian.net) ;;
    *)
      echo "ERROR: Jira host '$(_gha_sanitize "${host}")' is not in the allowed host list" >&2
      return 1
      ;;
  esac
}

forge_parse_issue_url() {
  local host
  host=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/]+)/.*|\1|')
  local parsed_base_url="https://${host}"
  while [[ -n "${JIRA_BASE_URL:-}" && "${JIRA_BASE_URL}" == */ ]]; do
    JIRA_BASE_URL="${JIRA_BASE_URL%/}"
  done
  if [[ -n "${JIRA_BASE_URL:-}" ]] && [[ "${JIRA_BASE_URL}" != "${parsed_base_url}" ]]; then
    echo "ERROR: JIRA_BASE_URL ('$(_gha_sanitize "${JIRA_BASE_URL}")') does not match ISSUE_URL host ('$(_gha_sanitize "${parsed_base_url}")') — refusing to redirect API calls to a different tenant" >&2
    return 1
  fi
  JIRA_BASE_URL="${parsed_base_url}"
  ISSUE_NUMBER=$(echo "${ISSUE_URL}" | sed -E 's|.*/browse/||')
  REPO="${ISSUE_NUMBER%-*}"
  JIRA_ISSUE_NUM="${ISSUE_NUMBER##*-}"
}

# Resolve a custom field by exact name and schema type. Another field may
# share the name with a different type (some JIRA instances have a site-wide
# Impact select next to a different Impact number). Uniqueness is among
# matches of the expected type. Never Rank, Priority, or system fields.
_jira_custom_field_id() {
  local fields_json="$1"
  local name="$2"
  local expected_type="$3"
  local named typed count named_count id type found_id found_type
  named=$(echo "${fields_json}" | jq -c --arg n "${name}" '[.[] | select(.name == $n)]') || {
    echo "ERROR: failed to parse Jira field list while looking up '${name}'" >&2
    return 1
  }
  typed=$(echo "${named}" | jq -c --arg t "${expected_type}" '[.[] | select(.schema.type == $t)]') || {
    echo "ERROR: failed to parse Jira field list while looking up '${name}'" >&2
    return 1
  }
  count=$(echo "${typed}" | jq 'length')
  if [[ "${count}" -eq 0 ]]; then
    named_count=$(echo "${named}" | jq 'length')
    if [[ "${named_count}" -eq 0 ]]; then
      echo "ERROR: Jira field '${name}' not found or not unique (matches=0). Create one custom field named exactly '${name}' before running prioritize on Jira." >&2
      return 1
    fi
    found_id=$(echo "${named}" | jq -r '
      ([.[] | select(.id | test("^customfield_[0-9]+$"))] | .[0].id)
      // .[0].id // empty')
    if [[ ! "${found_id}" =~ ^customfield_[0-9]+$ ]]; then
      echo "ERROR: Jira field '${name}' resolved to '${found_id}', which is not a custom field — refusing to write" >&2
      return 1
    fi
    found_type=$(echo "${named}" | jq -r --arg id "${found_id}" \
      '.[] | select(.id == $id) | .schema.type // empty')
    echo "ERROR: Jira field '${name}' (${found_id}) has schema type '${found_type}', expected ${expected_type}" >&2
    return 1
  fi
  if [[ "${count}" -ne 1 ]]; then
    echo "ERROR: Jira field '${name}' not found or not unique (matches=${count}). Create one custom field named exactly '${name}' before running prioritize on Jira." >&2
    return 1
  fi
  id=$(echo "${typed}" | jq -r '.[0].id // empty')
  type=$(echo "${typed}" | jq -r '.[0].schema.type // empty')
  if [[ ! "${id}" =~ ^customfield_[0-9]+$ ]]; then
    echo "ERROR: Jira field '${name}' resolved to '${id}', which is not a custom field — refusing to write" >&2
    return 1
  fi
  if [[ "${type}" != "${expected_type}" ]]; then
    echo "ERROR: Jira field '${name}' (${id}) has schema type '${type}', expected ${expected_type}" >&2
    return 1
  fi
  printf '%s\n' "${id}"
}

_jira_custom_number_field_id() {
  _jira_custom_field_id "$1" "$2" "number"
}

_jira_custom_option_field_id() {
  _jira_custom_field_id "$1" "$2" "option"
}

# Map the agent Confidence float (0.1–1.0) onto the shared Jira select
# options. The agent rubric is Low 0.1–0.3, Medium 0.4–0.6, High 0.7–1.0.
# This label is only written to the Confidence field. RICE Score always
# uses the unmapped float from agent-result.json.
_jira_map_confidence_select() {
  local conf="$1" label
  if ! jq -e 'type == "number"' <<< "${conf}" &>/dev/null; then
    echo "ERROR: Confidence is not a number; cannot map onto the Jira select field" >&2
    return 1
  fi
  label=$(jq -nr --argjson c "${conf}" '
    if $c < 0.4 then "50% (Low)"
    elif $c < 0.7 then "75% (Medium)"
    else "100% (High)"
    end') || {
    echo "ERROR: failed to map Confidence onto the Jira select options" >&2
    return 1
  }
  printf '%s\n' "${label}"
}

_jira_assert_rice_only_payload() {
  local payload="$1"
  local keys key count
  if echo "${payload}" | jq -e '
    .fields
    | (has("priority") or has("rank") or has("assignee") or has("status")
       or has("duedate") or has("issuetype") or has("summary")
       or has("description") or has("parent"))
  ' >/dev/null; then
    echo "ERROR: refusing Jira payload that includes Rank, Priority, or other non-RICE fields" >&2
    return 1
  fi
  keys=$(echo "${payload}" | jq -r '.fields | keys[]')
  count=$(echo "${keys}" | grep -c .)
  if [[ "${count}" -ne 5 ]]; then
    echo "ERROR: refusing Jira payload that does not contain exactly five RICE fields" >&2
    return 1
  fi
  while IFS= read -r key; do
    [[ -z "${key}" ]] && continue
    if [[ ! "${key}" =~ ^customfield_[0-9]+$ ]]; then
      echo "ERROR: refusing to write non-custom Jira field '${key}'" >&2
      return 1
    fi
  done <<< "${keys}"
}

# --- Project / issue field operations ---

# $1–$4 are the agent floats (Reach, Impact, Confidence, Effort). $5 is
# RICE Score, already computed from those floats in post-prioritize.src.sh.
# Confidence is mapped onto the Jira select only in this function.
forge_update_project_scores() {
  local reach="$1"
  local impact="$2"
  local confidence="$3"
  local effort="$4"
  local score="$5"

  _jira_auth_init || return 1

  if [[ -z "${ISSUE_NUMBER:-}" ]]; then
    echo "ERROR: ISSUE_NUMBER is not set — call forge_parse_issue_url first" >&2
    return 1
  fi

  # Validate the gateway, then resolve the cloud ID in this shell so the
  # $(_jira_api ...) calls below reuse the cache.
  _jira_gateway_base >/dev/null || return 1
  _jira_resolve_cloud_id || return 1

  local fields_json
  fields_json=$(_jira_api GET "/field") || {
    echo "ERROR: failed to list Jira fields while resolving the RICE fields" >&2
    return 1
  }

  local reach_id impact_id effort_id score_id conf_id conf_option
  score_id=$(_jira_custom_number_field_id "${fields_json}" "RICE Score") || return 1
  reach_id=$(_jira_custom_number_field_id "${fields_json}" "Reach") || return 1
  impact_id=$(_jira_custom_number_field_id "${fields_json}" "Impact") || return 1
  effort_id=$(_jira_custom_number_field_id "${fields_json}" "Effort") || return 1
  conf_id=$(_jira_custom_option_field_id "${fields_json}" "Confidence") || return 1
  conf_option=$(_jira_map_confidence_select "${confidence}") || return 1

  local payload
  payload=$(jq -n \
    --arg rid "${reach_id}" --argjson r "${reach}" \
    --arg iid "${impact_id}" --argjson i "${impact}" \
    --arg eid "${effort_id}" --argjson e "${effort}" \
    --arg sid "${score_id}" --argjson s "${score}" \
    --arg cid "${conf_id}" --arg copt "${conf_option}" \
    '{fields: {
      ($rid): $r,
      ($iid): $i,
      ($eid): $e,
      ($sid): $s,
      ($cid): {value: $copt}
    }}') || {
    echo "ERROR: failed to build Jira RICE field payload" >&2
    return 1
  }

  _jira_assert_rice_only_payload "${payload}" || return 1

  echo "Writing RICE fields on ${ISSUE_NUMBER} (Confidence select=${conf_option}; RICE Score uses unmapped Confidence ${confidence})..."
  if ! _jira_api PUT "/issue/${ISSUE_NUMBER}" --data "${payload}" >/dev/null; then
    echo "ERROR: failed to write RICE fields on ${ISSUE_NUMBER} via PUT /issue/${ISSUE_NUMBER}" >&2
    return 1
  fi
  echo "Jira RICE fields updated."
}

# --- Comments ---

forge_post_sticky_comment() {
  local body="$1"
  local marker="$2"
  _jira_auth_init || return 1
  _jira_require_vars || return 1
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues post-comment --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --project "${REPO}" --number "${JIRA_ISSUE_NUM}" \
    --marker "${marker}" --result -
}
# END bundled: lib/jira-prioritize-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — pass --forge <github|gitlab|jira> or set FULLSEND_FORGE" >&2
    exit 1
    ;;
esac
# END bundled: lib/prioritize-ops.lib.sh

forge_validate_issue_url
forge_parse_issue_url

# Find the result JSON — prefer the validated iteration when set.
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

echo "Reading RICE result from: ${RESULT_FILE}"

if ! jq empty "${RESULT_FILE}" 2>/dev/null; then
  echo "ERROR: ${RESULT_FILE} is not valid JSON" >&2
  exit 1
fi

# Extract scores.
REACH=$(jq -r '.reach' "${RESULT_FILE}")
IMPACT=$(jq -r '.impact' "${RESULT_FILE}")
CONFIDENCE=$(jq -r '.confidence' "${RESULT_FILE}")
EFFORT=$(jq -r '.effort' "${RESULT_FILE}")

for var_name in REACH IMPACT CONFIDENCE EFFORT; do
  val="${!var_name}"
  if ! jq -e 'type == "number"' <<< "${val}" &>/dev/null; then
    safe_val="${val//::/}"
    safe_val="${safe_val//%0A/}"
    safe_val="${safe_val//%0a/}"
    safe_val="${safe_val//%0D/}"
    safe_val="${safe_val//%0d/}"
    echo "::error::${var_name} is not a valid number: '${safe_val}'" >&2
    exit 1
  fi
done
if jq -e '. == 0' <<< "${EFFORT}" &>/dev/null; then
  echo "::error::EFFORT is 0 — cannot compute RICE score (division by zero)" >&2
  exit 1
fi

# Compute final RICE score: (R * I * C) / E
SCORE=$(jq -n --argjson r "${REACH}" --argjson i "${IMPACT}" \
  --argjson c "${CONFIDENCE}" --argjson e "${EFFORT}" \
  '(($r * $i * $c / $e) * 100 | round) / 100')

echo "RICE scores: R=${REACH} I=${IMPACT} C=${CONFIDENCE} E=${EFFORT} → Score=${SCORE}"

# Extract reasoning — sanitize for markdown table embedding:
#   1. Strip HTML tags to prevent HTML/markdown injection from attacker-controlled issue content.
#   2. Escape pipe characters to avoid breaking the markdown table layout.
REASONING_REACH=$(jq -r '.reasoning.reach' "${RESULT_FILE}" | sed 's/<[^>]*>//g; s/|/\\|/g')
REASONING_IMPACT=$(jq -r '.reasoning.impact' "${RESULT_FILE}" | sed 's/<[^>]*>//g; s/|/\\|/g')
REASONING_CONFIDENCE=$(jq -r '.reasoning.confidence' "${RESULT_FILE}" | sed 's/<[^>]*>//g; s/|/\\|/g')
REASONING_EFFORT=$(jq -r '.reasoning.effort' "${RESULT_FILE}" | sed 's/<[^>]*>//g; s/|/\\|/g')

# --- Write scores to the project board ---

forge_update_project_scores "${REACH}" "${IMPACT}" "${CONFIDENCE}" "${EFFORT}" "${SCORE}"

# Board reranking by RICE Score is deferred — the Projects V2 board supports
# sorting by custom fields natively, avoiding N sequential API mutations and
# secondary rate limit risk. See future work in the PR description.

# --- Post reasoning comment ---

# Build comment body with jq to avoid shell expansion of reasoning strings.
# Reasoning text originates from agent output processing untrusted issue content;
# using jq --arg ensures no shell interpretation of backticks or $(...) sequences.
COMMENT=$(jq -n \
  --arg score "${SCORE}" \
  --arg reach "${REACH}" \
  --arg impact "${IMPACT}" \
  --arg confidence "${CONFIDENCE}" \
  --arg effort "${EFFORT}" \
  --arg r_reach "${REASONING_REACH}" \
  --arg r_impact "${REASONING_IMPACT}" \
  --arg r_confidence "${REASONING_CONFIDENCE}" \
  --arg r_effort "${REASONING_EFFORT}" \
  -r '"**RICE Priority Score: \($score)**

<details>
<summary>Score breakdown</summary>

| Dimension | Score | Reasoning |
|-----------|-------|-----------|
| **Reach** | \($reach) | \($r_reach) |
| **Impact** | \($impact) | \($r_impact) |
| **Confidence** | \($confidence) | \($r_confidence) |
| **Effort** | \($effort) | \($r_effort) |

**Formula:** (\($reach) x \($impact) x \($confidence)) / \($effort) = **\($score)**

</details>"')

# Jira writes Reach, Impact, Effort, and RICE Score as numbers and maps
# Confidence onto a shared select list. The sticky comment still prints the
# agent floats (including unmapped Confidence) and the formula. Jira renders
# markdown, where a <details> block and a table do not survive, so use a
# heading and a bullet list. Reasoning has HTML tags and newlines removed.
if [[ "${FULLSEND_FORGE}" == "jira" ]]; then
  COMMENT=$(jq -r \
    --arg score "${SCORE}" \
    --arg reach "${REACH}" \
    --arg impact "${IMPACT}" \
    --arg confidence "${CONFIDENCE}" \
    --arg effort "${EFFORT}" \
    'def clean: tostring | gsub("<[^>]*>"; "") | gsub("[\r\n]+"; " ");
    "**RICE Score: \($score)**

**Score breakdown**

* **Reach: \($reach)** — \(.reasoning.reach | clean)
* **Impact: \($impact)** — \(.reasoning.impact | clean)
* **Confidence: \($confidence)** — \(.reasoning.confidence | clean)
* **Effort: \($effort)** — \(.reasoning.effort | clean)

**Formula:** (Reach \($reach) x Impact \($impact) x Confidence \($confidence)) / Effort \($effort) = **\($score)**"' \
    "${RESULT_FILE}")
fi

echo "Posting RICE comment..."
forge_post_sticky_comment "${COMMENT}" "<!-- fullsend:prioritize-agent -->"
echo "Post-prioritize complete."
