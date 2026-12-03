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
# (scripts/lib/github-triage-images.lib.sh, #2172).
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the issue
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Optional env vars:
#   TRIAGE_SKIP_LABELS          — comma-separated extra skip labels
#   TRIAGE_SKIP_LABEL_OVERRIDE  — "true" for a human /fs-triage request
#   RUNNER_TEMP                 — GitHub: directory the issue images are staged in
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
# All functions use the gh CLI and the GitHub REST API.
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

tracker_add_label() {
  local label="$1"
  local endpoint="repos/${REPO}/issues/${ISSUE_NUMBER}/labels"
  local err_output
  if ! err_output=$(gh api "${endpoint}" -f "labels[]=${label}" --silent 2>&1); then
    echo "ERROR: failed to add label '${label}' to issue #${ISSUE_NUMBER} (POST ${endpoint})" >&2
    [[ -n "${err_output}" ]] && echo "ERROR: ${err_output}" >&2
    return 1
  fi
}

tracker_remove_label() {
  local label="$1"
  local encoded
  encoded=$(printf '%s' "${label}" | jq -sRr @uri)
  gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/labels/${encoded}" -X DELETE --silent 2>/dev/null || true
}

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

tracker_list_repo_labels() {
  gh api "repos/${REPO}/labels" --paginate --jq '.[].name' 2>/dev/null || true
}

tracker_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  gh label create "${name}" --repo "${REPO}" \
    --description "${description}" --color "${color}" \
    --force 2>/dev/null || true
}

# Alias used by labels.lib.sh (forge_ensure_label delegates to forge_create_label).
forge_create_label() {
  tracker_create_label "$@"
}

# --- Comments ---

tracker_post_comment() {
  local body="$1"
  printf '%s' "${body}" | gh issue comment "${ISSUE_NUMBER}" --repo "${REPO}" --body-file -
}

tracker_post_sticky_comment() {
  local body="$1"
  local marker="$2"
  printf '%s' "${body}" | fullsend post-comment --repo "${REPO}" --number "${ISSUE_NUMBER}" --marker "${marker}" --token "${GH_TOKEN}" --result -
}

# --- Issues ---

tracker_close_issue() {
  local reason="$1"
  gh issue close "${ISSUE_NUMBER}" --repo "${REPO}" --reason "${reason}"
}

tracker_create_issue() {
  local target_repo="$1"
  local title="$2"
  local body="$3"
  local err_file
  err_file=$(mktemp)
  local url
  if ! url=$(gh issue create --repo "${target_repo}" --title "${title}" --body "${body}" 2>"${err_file}"); then
    local err_msg
    err_msg=$(cat "${err_file}")
    rm -f "${err_file}"
    echo "GitHub API error: failed to create issue in ${target_repo}: ${err_msg}" >&2
    return 1
  fi
  rm -f "${err_file}"
  echo "${url}"
}

# Apply ready-for-triage to a newly created issue so the dispatch shim
# picks it up. issues.opened from a workflow-driven create may not start
# a new run; issues.labeled does. Failures are non-fatal for the caller.
#
# target_repo must be the same already-allowlisted repo (checked via
# is_target_allowed) that created_url's issue was created in. Mutating
# against target_repo directly — rather than re-deriving the repo by
# parsing created_url — avoids trusting an unvalidated/unanchored parse
# of forge-returned text to pick which repo gets a label mutation.
tracker_dispatch_triage() {
  local created_url="$1"
  local target_repo="$2"
  local saved_repo="${REPO}"
  local saved_number="${ISSUE_NUMBER}"
  REPO="${target_repo}"
  ISSUE_NUMBER=$(basename "${created_url}")
  # Ensure the label exists in the target repo (needed for cross-repo splits).
  tracker_create_label "ready-for-triage" "Triggers triage agent dispatch" "0E8A16"
  local rc=0
  if ! tracker_add_label "ready-for-triage"; then
    echo "::warning::Failed to add ready-for-triage label to $(_gha_sanitize "${created_url}")" >&2
    rc=1
  fi
  REPO="${saved_repo}"
  ISSUE_NUMBER="${saved_number}"
  return "${rc}"
}
# END bundled: lib/github-triage-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-triage-ops.lib.sh
# shellcheck shell=bash
# gitlab-triage-ops.lib.sh — GitLab forge operations for triage scripts.
#
# Bundled into pre-triage.sh and post-triage.sh via triage-ops.lib.sh.
# All functions use curl against the GitLab REST API.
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

_gitlab_api_with_status() {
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
  local err_file
  err_file=$(mktemp)
  local raw
  raw=$(curl --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --request "${method}" \
    --write-out '\n%{http_code}' \
    "${origin}/api/v4${endpoint}" \
    "$@" 2>"${err_file}") || {
    echo "GitLab API error: curl failed — $(cat "${err_file}")" >&2
    rm -f "${err_file}"
    return 1
  }
  rm -f "${err_file}"
  local http_code
  http_code=$(echo "${raw}" | tail -1)
  local body
  body=$(echo "${raw}" | sed '$d')
  if [[ "${http_code}" -lt 200 || "${http_code}" -ge 300 ]]; then
    echo "GitLab API error (HTTP ${http_code}): ${body}" >&2
    return 1
  fi
  echo "${body}"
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

tracker_add_label() {
  local label="$1"
  if ! _gitlab_api PUT "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" \
    --data-urlencode "add_labels=${label}" > /dev/null; then
    echo "ERROR: failed to add label '${label}' to issue #${ISSUE_NUMBER} via PUT /projects/${REPO}/issues/${ISSUE_NUMBER}" >&2
    return 1
  fi
}

tracker_remove_label() {
  local label="$1"
  _gitlab_api PUT "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" \
    --data-urlencode "remove_labels=${label}" > /dev/null 2>/dev/null || true
}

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

tracker_list_repo_labels() {
  local page=1 max_pages=50
  while [[ "${page}" -le "${max_pages}" ]]; do
    local batch
    batch=$(_gitlab_api GET "/projects/${REPO_ENCODED}/labels?per_page=100&page=${page}" 2>/dev/null) || break
    local count
    count=$(echo "${batch}" | jq 'length') || break
    [[ "${count}" -eq 0 ]] && break
    echo "${batch}" | jq -r '.[].name'
    page=$((page + 1))
  done
}

tracker_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  _gitlab_api POST "/projects/${REPO_ENCODED}/labels" \
    --data-urlencode "name=${name}" \
    --data-urlencode "description=${description}" \
    --data-urlencode "color=#${color}" > /dev/null 2>/dev/null || true
}

# Alias used by labels.lib.sh (forge_ensure_label delegates to forge_create_label).
forge_create_label() {
  tracker_create_label "$@"
}

# --- Bot identity (for sticky-comment author filtering) ---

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

# --- Comments (notes in GitLab) ---

tracker_post_comment() {
  local body="$1"
  _gitlab_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
    --data-urlencode "body=${body}" > /dev/null
}

tracker_post_sticky_comment() {
  local body="$1"
  local marker="$2"
  local marked_body="${marker}
${body}"

  local bot_user
  bot_user=$(_gitlab_bot_username) || {
    _gitlab_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
      --data-urlencode "body=${marked_body}" > /dev/null
    return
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
      --data-urlencode "body=${marked_body}" > /dev/null
  else
    _gitlab_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
      --data-urlencode "body=${marked_body}" > /dev/null
  fi
}

# --- Issues ---

tracker_close_issue() {
  local _reason="$1"  # GitLab has no close-reason API; accepted for interface parity
  if ! _gitlab_api PUT "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" \
    --data-urlencode "state_event=close" > /dev/null; then
    echo "ERROR: failed to close issue #${ISSUE_NUMBER} in ${REPO}" >&2
    return 1
  fi
}

tracker_create_issue() {
  local target_repo="$1"
  local title="$2"
  local body="$3"
  local encoded_target
  encoded_target=$(printf '%s' "${target_repo}" | jq -sRr @uri)
  local response
  response=$(_gitlab_api_with_status POST "/projects/${encoded_target}/issues" \
    --data-urlencode "title=${title}" \
    --data-urlencode "description=${body}") || {
    echo "GitLab API error: failed to create issue in ${target_repo}" >&2
    return 1
  }
  echo "${response}" | jq -r '.web_url'
}

# Apply ready-for-triage to a newly created issue so GitLab dispatch
# picks it up. Uses _gitlab_api (host-allowlisted) against target_repo —
# the same already-allowlisted project (checked via is_target_allowed)
# that created_url's issue was created in — rather than re-deriving the
# project by parsing created_url, which would trust an unvalidated parse
# of forge-returned text to pick which project gets a label mutation.
tracker_dispatch_triage() {
  local created_url="$1"
  local target_repo="$2"
  local saved_repo="${REPO}"
  local saved_encoded="${REPO_ENCODED}"
  local saved_number="${ISSUE_NUMBER}"
  REPO="${target_repo}"
  REPO_ENCODED=$(printf '%s' "${REPO}" | jq -sRr @uri)
  ISSUE_NUMBER=$(basename "${created_url}")
  local rc=0
  if ! tracker_add_label "ready-for-triage"; then
    echo "::warning::Failed to add ready-for-triage label to $(_gha_sanitize "${created_url}")" >&2
    rc=1
  fi
  REPO="${saved_repo}"
  REPO_ENCODED="${saved_encoded}"
  ISSUE_NUMBER="${saved_number}"
  return "${rc}"
}
# END bundled: lib/gitlab-triage-ops.lib.sh
    ;;
  jira)
# BEGIN bundled: lib/jira-triage-ops.lib.sh
# shellcheck shell=bash
# jira-triage-ops.lib.sh — Jira Cloud tracker operations for triage scripts.
#
# Bundled into pre-triage.sh and post-triage.sh via triage-ops.lib.sh.
# Labels, transitions, and cross-project issue creation use curl against
# the Jira Cloud REST API v3. Comment posting shells out to
# `fullsend issues post-comment --tracker jira`, which handles Jira's
# markdown-to-ADF conversion and marker-based find-and-update semantics
# that raw REST calls would otherwise have to reimplement.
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
# `fullsend` shell-outs below.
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
  REPO="${ISSUE_NUMBER%-*}"
  JIRA_ISSUE_NUM="${ISSUE_NUMBER##*-}"
}

# --- Labels ---

tracker_add_label() {
  local label="$1"
  if ! _jira_api PUT "/issue/${ISSUE_NUMBER}" \
    --data "$(jq -cn --arg l "${label}" '{update:{labels:[{add:$l}]}}')" > /dev/null; then
    echo "ERROR: failed to add label '${label}' to issue ${ISSUE_NUMBER} via PUT /issue/${ISSUE_NUMBER}" >&2
    return 1
  fi
}

tracker_remove_label() {
  local label="$1"
  # Jira treats removing an absent label as a no-op, so an error here is a
  # real write failure. Fail the step instead of reporting success.
  if ! _jira_api PUT "/issue/${ISSUE_NUMBER}" \
    --data "$(jq -cn --arg l "${label}" '{update:{labels:[{remove:$l}]}}')" > /dev/null; then
    echo "ERROR: failed to remove label '${label}' from issue ${ISSUE_NUMBER} via PUT /issue/${ISSUE_NUMBER}" >&2
    return 1
  fi
}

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

# Jira has no per-project label registry like GitHub/GitLab — any string is
# a valid label with no creation step. As the closest analog to "labels the
# maintainers already established" (which the "will not auto-create" guard
# in post-triage.src.sh relies on), this lists labels already used anywhere
# in the Jira site via the global label-suggestion endpoint.
tracker_list_repo_labels() {
  local start_at=0 max_pages=50
  for _ in $(seq 1 "${max_pages}"); do
    local batch
    batch=$(_jira_api GET "/label?startAt=${start_at}&maxResults=200" 2>/dev/null) || break
    local count
    count=$(echo "${batch}" | jq '.values | length') || break
    [[ "${count}" -eq 0 ]] && break
    echo "${batch}" | jq -r '.values[]'
    if [[ "$(echo "${batch}" | jq -r '.isLast')" == "true" ]]; then
      break
    fi
    start_at=$((start_at + count))
  done
}

# Jira has no label-creation step (see tracker_list_repo_labels) — adding an
# unused label to an issue works without registering it first.
tracker_create_label() {
  :
}

# Alias used by labels.lib.sh (forge_ensure_label delegates to forge_create_label).
forge_create_label() {
  tracker_create_label "$@"
}

# --- Components ---

# Set components on a Jira issue. Accepts a JSON array of component objects
# (e.g., [{"name":"backend"},{"name":"frontend"}]) and replaces the issue's
# component list with that set.
tracker_set_components() {
  local components_json="$1"
  if ! _jira_api PUT "/issue/${ISSUE_NUMBER}" \
    --data "$(jq -cn --argjson c "${components_json}" '{fields:{components:$c}}')" > /dev/null; then
    echo "ERROR: failed to set components on issue ${ISSUE_NUMBER} via PUT /issue/${ISSUE_NUMBER}" >&2
    return 1
  fi
}

# Get current components on a Jira issue. Returns a JSON array of component
# name strings (e.g., ["backend","frontend"]).
tracker_get_components() {
  local response
  response=$(_jira_api GET "/issue/${ISSUE_NUMBER}?fields=components" 2>/dev/null) || {
    echo "ERROR: failed to get components for issue ${ISSUE_NUMBER}" >&2
    return 1
  }
  echo "${response}" | jq -r '[(.fields.components // [])[].name]'
}

# --- Comments ---

tracker_post_comment() {
  local body="$1"
  _jira_require_vars || return 1
  # `fullsend issues post-comment` always does marker-based find-and-update;
  # there is no "always create new" mode. Each triage run gets a new comment,
  # matching tracker_post_comment's always-new contract on GitHub/GitLab.
  # The marker is scoped to the CI run (GITHUB_RUN_ID survives a workflow
  # re-run, CI_PIPELINE_ID a GitLab job retry), so a retried run edits its
  # own earlier comment instead of posting a duplicate.
  local marker stamp
  local run_id="${GITHUB_RUN_ID:-${CI_PIPELINE_ID:-}}"
  if [[ "${run_id}" =~ ^[0-9]+$ ]]; then
    marker="<!-- fullsend:triage-run-${run_id} -->"
  else
    # No CI run ID: a marker unique to this invocation guarantees no prior
    # comment matches it.
    stamp=$(date +%s%N)
    # BSD date without %N support leaves the literal "N" in place, which would
    # make the marker identical for every invocation within the same second and
    # break the always-create-new contract. Fall back to a random suffix.
    if [[ "${stamp}" == *N* ]]; then
      stamp="$(date +%s)${RANDOM}${RANDOM}"
    fi
    marker="<!-- fullsend:triage-${stamp} -->"
  fi
  _jira_post_comment "${body}" "${marker}"
}

tracker_post_sticky_comment() {
  local body="$1"
  local marker="$2"
  _jira_require_vars || return 1
  _jira_post_comment "${body}" "${marker}"
}

# Post or update the comment carrying <marker> through the fullsend CLI,
# which takes the Jira site and API gateway from tracker.jira in
# FULLSEND_DIR's config.yaml and the credentials from its environment.
_jira_post_comment() {
  local body="$1"
  local marker="$2"
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues post-comment --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --project "${REPO}" --number "${JIRA_ISSUE_NUM}" \
    --marker "${marker}" --result -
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

_text_to_adf() {
  # Convert plain text to Atlassian Document Format (ADF) JSON.
  # Splits on blank lines into separate paragraphs; within a paragraph,
  # single newlines become hardBreak nodes.
  local text="$1"
  jq -cn --arg text "${text}" '
    # Split into paragraphs on blank lines (two or more consecutive newlines).
    ($text | split("\n\n")) as $paragraphs |
    {
      type: "doc",
      version: 1,
      content: [
        $paragraphs[] |
        select(length > 0) |
        # Split each paragraph on single newlines and interleave hardBreak nodes.
        (split("\n") | map(select(length > 0))) as $lines |
        select(($lines | length) > 0) |
        {
          type: "paragraph",
          content: (
            reduce $lines[] as $line (
              {idx: 0, nodes: []};
              if .idx > 0 then
                .nodes += [{type: "hardBreak"}, {type: "text", text: $line}]
              else
                .nodes += [{type: "text", text: $line}]
              end | .idx += 1
            ) | .nodes
          )
        }
      ]
    }
  '
}

tracker_create_issue() {
  local target_repo="$1"
  local title="$2"
  local body="$3"
  local issue_type="${JIRA_CREATE_ISSUE_TYPE:-Task}"
  # Jira Cloud REST v3 requires the description as Atlassian Document
  # Format, not plain text/markdown. Multi-line bodies are split into
  # ADF paragraphs (on blank lines) with hardBreak nodes for single
  # newlines within a paragraph.
  local description_adf
  description_adf=$(_text_to_adf "${body}")
  local response
  response=$(_jira_api_with_status POST "/issue" \
    --data "$(jq -cn --arg proj "${target_repo}" --arg title "${title}" \
      --arg itype "${issue_type}" --argjson desc "${description_adf}" \
      '{fields:{project:{key:$proj},summary:$title,description:$desc,issuetype:{name:$itype}}}')") || {
    echo "Jira API error: failed to create issue in ${target_repo}" >&2
    return 1
  }
  local key
  key=$(echo "${response}" | jq -r '.key // empty' 2>/dev/null)
  if [[ -z "${key}" ]]; then
    echo "ERROR: Jira create-issue response for ${target_repo} contained no issue key" >&2
    return 1
  fi
  echo "${JIRA_BASE_URL}/browse/${key}"
}

# Apply ready-for-triage to a newly created issue so Jira dispatch can
# pick it up. Failures are non-fatal for the caller.
#
# target_project must be the same already-allowlisted project key (checked
# via is_target_allowed) that created_url's issue was created in. Unlike
# GitHub/GitLab, the issue key used to address the label PUT (not just a
# REPO global) has to be derived from created_url, so this validates the
# URL against the same anchored pattern tracker_validate_issue_url uses and
# then rebuilds the issue key from target_project plus only the numeric
# suffix of created_url — rather than trusting the project name parsed out
# of created_url — before mutating.
tracker_dispatch_triage() {
  local created_url="$1"
  local target_project="$2"
  local saved_number="${ISSUE_NUMBER}"
  if [[ ! "${created_url}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9]*-[0-9]+$ ]]; then
    echo "ERROR: created_url does not match expected Jira pattern: $(_gha_sanitize "${created_url}")" >&2
    return 1
  fi
  local parsed_key="${created_url##*/browse/}"
  if [[ -n "${target_project}" ]]; then
    # Rebuild the issue key from the already-allowlisted target project
    # plus only the numeric suffix from created_url, rather than trusting
    # the project name parsed out of created_url.
    ISSUE_NUMBER="${target_project}-${parsed_key##*-}"
  else
    ISSUE_NUMBER="${parsed_key}"
  fi
  local rc=0
  if ! tracker_add_label "ready-for-triage"; then
    echo "::warning::Failed to add ready-for-triage label to $(_gha_sanitize "${created_url}")" >&2
    rc=1
  fi
  ISSUE_NUMBER="${saved_number}"
  return "${rc}"
}
# END bundled: lib/jira-triage-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '${FULLSEND_TRACKER:-}' — pass --tracker <github|gitlab|jira> or set FULLSEND_TRACKER" >&2
    exit 1
    ;;
esac

# triage_find_skip_label — print the first skip label on the issue (#2076).
# A skip label keeps an issue with a planning process: the built-in
# skip-triage, plus each label in the comma-separated TRIAGE_SKIP_LABELS.
# Returns 0 when the issue carries one, 1 when it carries none, and 2 when
# its labels cannot be read. Call after tracker_parse_issue_url.
triage_find_skip_label() {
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
        return 0
      fi
    done
  done <<< "${issue_labels}"
  return 1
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
  SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    SAFE_SKIP_LABEL="$(_gha_sanitize "${SKIP_LABEL}")"
    echo "::notice::Issue carries skip label '${SAFE_SKIP_LABEL}' — skipping triage"
    prescript_output "skipped" "true"
    prescript_output "reason" "issue carries skip label '${SAFE_SKIP_LABEL}'; comment /fs-triage to triage it anyway"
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
