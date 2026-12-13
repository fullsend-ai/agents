#!/usr/bin/env bash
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
    source "${SCRIPT_DIR}/lib/github-retro-ops.lib.sh"
    ;;
  gitlab)
    source "${SCRIPT_DIR}/lib/gitlab-retro-ops.lib.sh"
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — set FULLSEND_FORGE to github or gitlab" >&2
    exit 1
    ;;
esac

FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE}}"

# shellcheck source=issues-cli.lib.sh
source "${SCRIPT_DIR}/lib/issues-cli.lib.sh"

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
    source "${SCRIPT_DIR}/lib/jira-retro-ops.lib.sh"
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '$(_gha_sanitize "${FULLSEND_TRACKER}")' — must be 'jira' or match FULLSEND_FORGE" >&2
    exit 1
    ;;
esac

# --- Origin input ---

# A forge-originated retro takes the PR, MR or issue URL in ORIGINATING_URL. A
# Jira-originated retro takes the issue key in ORIGINATING_JIRA_ISSUE_KEY and
# nothing else: ORIGINATING_URL does not accept a Jira URL, so the Jira site is
# never a caller-supplied value. The URL retro records for a Jira issue is the
# one the fullsend CLI returns (see jira-retro-ops.lib.sh).
#
# Sets ORIGINATING_URL (possibly empty), ORIGINATING_JIRA_ISSUE_KEY,
# JIRA_ORIGINATING and, for a Jira key, ORIGINATING_REPO (the project key) and
# ORIGINATING_NUMBER (the issue key). RETRO_ORIGIN_URL is the URL that proposal
# footers cite; a forge run sets it here, a Jira run sets it once the CLI has
# returned the issue URL.
retro_check_origin_inputs() {
  local jira_url_re='^https://[a-zA-Z0-9.-]+/browse/([A-Z][A-Z0-9_]*-[0-9]+)$'
  ORIGINATING_URL="${ORIGINATING_URL:-}"
  ORIGINATING_JIRA_ISSUE_KEY="${ORIGINATING_JIRA_ISSUE_KEY:-}"
  RETRO_ORIGIN_URL=""
  JIRA_ORIGINATING="false"

  if [[ "${ORIGINATING_URL}" =~ ${jira_url_re} ]]; then
    echo "ERROR: ORIGINATING_URL no longer accepts a Jira issue URL. Set ORIGINATING_JIRA_ISSUE_KEY=${BASH_REMATCH[1]} (the issue key at the end of the URL), set FULLSEND_TRACKER=jira, and leave ORIGINATING_URL empty. The Jira site comes from the fullsend connection under FULLSEND_DIR, not from the caller." >&2
    return 1
  fi

  if [[ -z "${ORIGINATING_JIRA_ISSUE_KEY}" ]]; then
    if [[ -z "${ORIGINATING_URL}" ]]; then
      echo "ERROR: ORIGINATING_URL is required (or ORIGINATING_JIRA_ISSUE_KEY for a Jira-originated retro)" >&2
      return 1
    fi
    # shellcheck disable=SC2034 # consumed by post-retro
    RETRO_ORIGIN_URL="${ORIGINATING_URL}"
    return 0
  fi

  if [[ -n "${ORIGINATING_URL}" ]]; then
    echo "ERROR: set either ORIGINATING_URL (a GitHub or GitLab URL) or ORIGINATING_JIRA_ISSUE_KEY, not both" >&2
    return 1
  fi
  if [[ ! "${ORIGINATING_JIRA_ISSUE_KEY}" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]]; then
    echo "ERROR: ORIGINATING_JIRA_ISSUE_KEY must be a Jira issue key such as PROJ-123 (got: $(_gha_sanitize "${ORIGINATING_JIRA_ISSUE_KEY}"))" >&2
    return 1
  fi
  if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
    echo "ERROR: ORIGINATING_JIRA_ISSUE_KEY requires FULLSEND_TRACKER=jira" >&2
    return 1
  fi
  # shellcheck disable=SC2034 # consumed by pre-retro and post-retro
  JIRA_ORIGINATING="true"
  # shellcheck disable=SC2034 # consumed by post-retro
  ORIGINATING_REPO="${ORIGINATING_JIRA_ISSUE_KEY%-*}"
  # shellcheck disable=SC2034 # consumed by post-retro
  ORIGINATING_NUMBER="${ORIGINATING_JIRA_ISSUE_KEY}"
}
