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
