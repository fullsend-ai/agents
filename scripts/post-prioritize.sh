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
#   FULLSEND_DIR    — .fullsend dir passed to `fullsend issues set-fields`
#                     and `fullsend issues post-comment`, which resolve the
#                     Jira connection, gateway and credentials themselves.
#   JIRA_BASE_URL   — the Jira connection's site URL, exported by
#                     fullsend run; must match the ISSUE_URL host. Field
#                     writes fail closed when it is unset.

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
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+/-/(issues|work_items)/[0-9]+$ ]]; then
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
  # e.g., https://gitlab.com/group/subgroup/project/-/work_items/42
  GITLAB_HOST=$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  REPO=$(echo "${ISSUE_URL}" | sed -E 's#^https://[^/]+/(.+)/-/(issues|work_items)/[0-9]+$#\1#')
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
# Field writes shell out to `fullsend issues set-fields --tracker jira`, and
# sticky comments to `fullsend issues post-comment --tracker jira`. The CLI
# resolves the Jira connection (connections.jira or the legacy tracker.jira
# block, layered over config.base.yaml), the gateway, the credentials, the
# field IDs and their encoding, and checks allowed_targets before it writes.
# This library reads no fullsend configuration and calls no Jira REST API.
#
# This forge is dark: GitHub and GitLab /fs-prioritize dispatch is unchanged.
# These functions run only when FULLSEND_FORGE=jira.
#
# Writes five fields, named exactly:
#   Reach, Impact, Effort, RICE Score — number
#   Confidence — select list (shared Jira field; not a number), written as
#                the option's value
# GitHub and GitLab /fs-prioritize are unchanged. The sticky comment still
# prints the agent floats and the RICE formula. Confidence is mapped onto
# the select options only for the Jira field write; the mapped label is
# never used to compute RICE Score. Never writes Rank, Priority, status,
# assignee, or any other Jira field.
#
# Confidence is requested as `string/select`, so the CLI itself refuses a
# Confidence field that is not a Jira select (exit 16) and writes nothing.
#
# The write passes the original ISSUE_URL as --from-url, so the CLI itself
# checks that the issue is on the site of the connection it loads from
# --fullsend-dir and refuses another tenant (exit 12).
#
# Needs the fullsend CLI release after v0.59.0, the first with
# `issues set-fields`, and a build that includes fullsend-ai/fullsend#10456
# (typed field disambiguation: Impact is written by name, and a same-named
# field of another type must not make it ambiguous) and
# fullsend-ai/fullsend#10461 (the `string/select` field type).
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
#   FULLSEND_DIR    — .fullsend dir passed to the CLI as --fullsend-dir
#   JIRA_BASE_URL   — the Jira connection's base_url, which `fullsend run`
#                     exports for a Jira-sourced run. It must match the
#                     ISSUE_URL host, so the CLI, which writes to the
#                     configured site, never writes to an issue of the same
#                     key on another tenant. Field writes fail closed
#                     without it.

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

_jira_require_vars() {
  if [[ -z "${JIRA_BASE_URL:-}" ]]; then
    echo "ERROR: JIRA_BASE_URL is not set" >&2
    return 1
  fi
}

# Select the credential mode once, before any `fullsend issues` call, the
# way the triage and scribe libraries do: a token, or the client
# credentials, but never both and never neither. The CLI mints its own
# access token from the client credentials. Not called at source time,
# because pre-prioritize bundles this library and only validates the URL.
_jira_auth_init() {
  [[ -n "${_JIRA_PRIORITIZE_AUTH_READY:-}" ]] && return 0
  jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || return 1
  if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
    echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
    return 1
  fi
  _JIRA_PRIORITIZE_AUTH_READY=1
}

# --- URL handling ---

forge_validate_issue_url() {
  if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9_]*-[0-9]+$ ]]; then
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
  # Whether the run supplied the connection's site, before it is derived
  # from ISSUE_URL below; field writes need it for the tenant check.
  _JIRA_RUN_SITE="${JIRA_BASE_URL:-}"
  JIRA_BASE_URL="${parsed_base_url}"
  ISSUE_NUMBER=$(echo "${ISSUE_URL}" | sed -E 's|.*/browse/||')
  REPO="${ISSUE_NUMBER%-*}"
  JIRA_ISSUE_NUM="${ISSUE_NUMBER##*-}"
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
  if [[ -z "${_JIRA_RUN_SITE:-}" ]]; then
    echo "ERROR: JIRA_BASE_URL is not set; fullsend run exports it from the Jira connection's base_url, and it is needed to confirm that ${ISSUE_NUMBER} is on the configured Jira site before writing" >&2
    return 1
  fi
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the Jira connection settings" >&2
    return 1
  fi

  local conf_option
  conf_option=$(_jira_map_confidence_select "${confidence}") || return 1

  echo "Writing RICE fields on ${ISSUE_NUMBER} (Confidence select=${conf_option}; RICE Score uses unmapped Confidence ${confidence})..."
  local rc=0
  jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues set-fields --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --from-url "${ISSUE_URL}" \
    --field "Reach:number=${reach}" \
    --field "Impact:number=${impact}" \
    --field "Effort:number=${effort}" \
    --field "RICE Score:number=${score}" \
    --field "Confidence:string/select=${conf_option}" >/dev/null || rc=$?
  case "${rc}" in
    0)
      echo "Jira RICE fields updated."
      return 0
      ;;
    12)
      echo "ERROR: writing RICE fields on ${ISSUE_NUMBER} was denied: project ${REPO} is not an allowed target of the Jira connection, or Jira refused access" >&2
      ;;
    14)
      echo "ERROR: the fullsend CLI does not support Jira field writes; prioritize needs the fullsend release after v0.59.0" >&2
      ;;
    15)
      echo "ERROR: a RICE field is not defined for ${ISSUE_NUMBER}: a Jira administrator must create the Reach, Impact, Effort and RICE Score number fields and the Confidence select, and add them to the issue's edit screen" >&2
      ;;
    16)
      echo "ERROR: a RICE field on ${ISSUE_NUMBER} is ambiguous, has the wrong type, or Jira rejected its value" >&2
      ;;
    *)
      echo "ERROR: failed to write RICE fields on ${ISSUE_NUMBER} with fullsend issues set-fields (exit ${rc}); prioritize needs the fullsend release after v0.59.0" >&2
      ;;
  esac
  return 1
}

# --- Comments ---

forge_post_sticky_comment() {
  local body="$1"
  local marker="$2"
  _jira_auth_init || return 1
  _jira_require_vars || return 1
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the Jira connection settings" >&2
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

# Only the triage post-script may post a live triage-state marker: on GitLab
# one Analyst token serves the review, triage, prioritize, retro and scribe
# roles, so a prioritize note from the same account would pass
# agents/triage.md step 2e's author check. Escape every state marker the
# agent reasoning carries; the sticky marker below stays live.
COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1

echo "Posting RICE comment..."
forge_post_sticky_comment "${COMMENT}" "<!-- fullsend:prioritize-agent -->"
echo "Post-prioritize complete."
