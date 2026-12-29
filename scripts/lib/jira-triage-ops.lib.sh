#!/usr/bin/env bash
# shellcheck shell=bash
# jira-triage-ops.lib.sh — Jira Cloud tracker operations for triage scripts.
#
# Bundled into pre-triage.sh, post-triage.sh, and pre-code-jira.sh.
# Read-only status/transition pre-flight checks use curl against the Jira
# Cloud REST API v3. Issue creation, comments, label reads and changes, and
# component changes go through the fullsend CLI (triage-ops.lib.sh), and
# close transitions shell out to `fullsend issues transition --tracker jira`
# (Fullsend v0.56.1+) so triage and core fullsend share one transition and
# resolution policy.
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
#   JIRA_COMPLETED_TRANSITION   — transition name for the "completed" action
#                                 (no default; falls back to
#                                 JIRA_SPLIT_TRANSITION when unset)
#   JIRA_DUPLICATE_TRANSITION   — transition name for the "duplicate" action
#   JIRA_NOT_PLANNED_TRANSITION — transition name for the "not planned" action
#   JIRA_SPLIT_TRANSITION       — transition name for the "split" action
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
source "${SCRIPT_DIR}/lib/jira-auth.lib.sh"
# shellcheck source=issues-cli.lib.sh
source "${SCRIPT_DIR}/lib/issues-cli.lib.sh"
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

# Execute a Jira workflow transition through the fullsend CLI (v0.56.1+),
# which reads the Jira site and API gateway from tracker.jira (or
# connections.jira) in --fullsend-dir and shares the upstream transition
# and resolution policy.
_JIRA_TRANSITION_CLI_SUPPORTED=""
_jira_transition() {
  _jira_require_vars || return 1
  # Preflight: verify once that the installed fullsend binary provides
  # `issues transition` (introduced in v0.56.1 / fullsend#9437) so older
  # deployments fail with an actionable upgrade message. Cobra exits 0 and
  # prints parent `fullsend issues [command]` help for unknown subcommands
  # when `fullsend issues` exists (v0.56.0), so verify the subcommand usage
  # line and flags rather than relying on exit code alone.
  if [[ -z "${_JIRA_TRANSITION_CLI_SUPPORTED:-}" ]]; then
    local help_out=""
    if help_out=$(fullsend issues transition --help 2>&1) \
      && grep -Eq '^[[:space:]]*fullsend issues transition([[:space:]]|$)' <<< "${help_out}" \
      && grep -Eq '^[[:space:]]+--transition([=[:space:]]|$)' <<< "${help_out}" \
      && grep -Eq '^[[:space:]]+--state([=[:space:]]|$)' <<< "${help_out}"; then
      _JIRA_TRANSITION_CLI_SUPPORTED="yes"
    else
      _JIRA_TRANSITION_CLI_SUPPORTED="no"
    fi
  fi
  if [[ "${_JIRA_TRANSITION_CLI_SUPPORTED}" != "yes" ]]; then
    echo "ERROR: 'fullsend issues transition' is not available — Jira close requires fullsend v0.56.1+ (fullsend#9437); upgrade the fullsend CLI" >&2
    return 1
  fi
  FULLSEND_TRACKER=jira issues_cli transition --project "${REPO}" --number "${JIRA_ISSUE_NUM}" "$@"
}
# --- Issues ---

tracker_close_issue() {
  local reason="$1"
  local transition_var
  case "${reason}" in
    duplicate) transition_var="JIRA_DUPLICATE_TRANSITION" ;;
    "not planned") transition_var="JIRA_NOT_PLANNED_TRANSITION" ;;
    completed) transition_var="JIRA_COMPLETED_TRANSITION" ;;
    split) transition_var="JIRA_SPLIT_TRANSITION" ;;
    *)
      echo "ERROR: unknown close reason '${reason}' — no Jira transition mapping" >&2
      return 1
      ;;
  esac

  local transition_name="${!transition_var:-}"
  if [[ -z "${transition_name}" && "${reason}" == "completed" && -n "${JIRA_SPLIT_TRANSITION:-}" ]]; then
    transition_var="JIRA_SPLIT_TRANSITION"
    transition_name="${JIRA_SPLIT_TRANSITION}"
    echo "NOTICE: JIRA_COMPLETED_TRANSITION is not set; falling back to JIRA_SPLIT_TRANSITION ('$(_gha_sanitize "${transition_name}")')"
  fi

  if [[ -z "${transition_name}" ]]; then
    echo "ERROR: ${transition_var} is not set — cannot close issue ${ISSUE_NUMBER} via Jira transition for reason '${reason}'" >&2
    return 1
  fi

  # Idempotency pre-flight: skip when the issue is already in the configured
  # terminal status (matching the configured transition name directly).
  local current_status_json current_category="" current_status_name=""
  current_status_json=$(_jira_api GET "/issue/${ISSUE_NUMBER}?fields=status" 2>/dev/null) || true
  if [[ -n "${current_status_json}" ]]; then
    current_category=$(echo "${current_status_json}" | jq -r '.fields.status.statusCategory.key // empty' 2>/dev/null) || current_category=""
    current_status_name=$(echo "${current_status_json}" | jq -r '.fields.status.name // empty' 2>/dev/null) || current_status_name=""
    if [[ "${current_category}" == "done" && -n "${current_status_name}" && "${current_status_name,,}" == "${transition_name,,}" ]]; then
      echo "Issue ${ISSUE_NUMBER} is already in status '$(_gha_sanitize "${current_status_name}")' (${current_category}); skipping transition for reason '${reason}'"
      return 0
    fi
  fi

  local transitions
  transitions=$(_jira_api GET "/issue/${ISSUE_NUMBER}/transitions" 2>/dev/null) || {
    echo "ERROR: failed to list transitions for issue ${ISSUE_NUMBER}" >&2
    return 1
  }
  local matching_count target_status_name=""
  matching_count=$(echo "${transitions}" | jq -r --arg name "${transition_name}" \
    'if (type == "object" and (.transitions | type) == "array") then [.transitions[] | select(.name == $name)] | length else error("expected transitions array") end' 2>/dev/null) || {
    echo "ERROR: unexpected transitions response for issue ${ISSUE_NUMBER}" >&2
    return 1
  }
  if [[ ! "${matching_count}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: unexpected transitions response for issue ${ISSUE_NUMBER}" >&2
    return 1
  fi

  if [[ "${matching_count}" -eq 1 && "${current_category:-}" == "done" && -n "${current_status_name:-}" ]]; then
    target_status_name=$(echo "${transitions}" | jq -r --arg name "${transition_name}" \
      '[.transitions[] | select(.name == $name)][0].to.name // empty' 2>/dev/null) || target_status_name=""
    if [[ -n "${target_status_name}" && "${target_status_name,,}" == "${current_status_name,,}" ]]; then
      echo "Issue ${ISSUE_NUMBER} is already in target status '$(_gha_sanitize "${current_status_name}")' (done); skipping transition for reason '${reason}'"
      return 0
    fi
  fi

  if [[ "${matching_count}" -gt 0 ]]; then
    if ! _jira_transition --transition "${transition_name}"; then
      echo "ERROR: failed to transition issue ${ISSUE_NUMBER} via '$(_gha_sanitize "${transition_name}")'" >&2
      return 1
    fi
    return 0
  fi

  # Fall back to `--state closed` only when the transition name came from the
  # un-overridden harness default (JIRA_SPLIT_TRANSITION="Obsolete" in
  # harness/triage.yaml, including when `completed` fell back to it because
  # JIRA_COMPLETED_TRANSITION was unset). Any operator-configured transition
  # name that Jira does not offer fails loudly below.
  local default_split_transition="Obsolete"
  if [[ ( "${reason}" == "completed" || "${reason}" == "split" ) \
    && "${transition_var}" == "JIRA_SPLIT_TRANSITION" \
    && "${transition_name}" == "${default_split_transition}" ]]; then
    echo "::warning::Transition '$(_gha_sanitize "${transition_name}")' (from ${transition_var}) is not available on issue ${ISSUE_NUMBER}; falling back to 'fullsend issues transition --state closed'"
    if ! _jira_transition --state closed; then
      echo "ERROR: failed to close issue ${ISSUE_NUMBER} via 'fullsend issues transition --state closed'" >&2
      return 1
    fi
    return 0
  fi

  echo "ERROR: transition '$(_gha_sanitize "${transition_name}")' (from ${transition_var}) is not available on issue ${ISSUE_NUMBER}" >&2
  return 1
}
