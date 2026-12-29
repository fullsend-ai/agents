#!/usr/bin/env bash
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
source "${BASH_SOURCE[0]%/*}/gitlab-host-validation.lib.sh"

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
