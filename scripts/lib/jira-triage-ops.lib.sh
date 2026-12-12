#!/usr/bin/env bash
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
source "${SCRIPT_DIR}/lib/jira-auth.lib.sh"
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
