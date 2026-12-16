#!/usr/bin/env bash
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
source "${SCRIPT_DIR}/lib/jira-auth.lib.sh"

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
