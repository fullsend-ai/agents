#!/usr/bin/env bash
# shellcheck shell=bash
# jira-retro-ops.lib.sh — Jira Cloud tracker operations for retro scripts.
#
# Bundled into pre-retro.sh and post-retro.sh via retro-ops.lib.sh, which
# sources this file AFTER the GitHub/GitLab forge library when
# FULLSEND_TRACKER=jira.
#
# Allows retro to run against Jira-originated work items and/or GitHub PRs
# or GitLab MRs associated with Jira work, filing proposal issues into
# an operator-configured Jira project (RETRO_JIRA_PROJECT) with idempotency
# protection and summary comments.
#
# All writes happen host-side in post-retro.sh with operator-provided
# credentials; the sandbox never receives the Jira token.
#
# Jira Cloud only. The Jira site is not an environment setting: fullsend's
# resolved configuration (the connection under FULLSEND_DIR) selects it, and
# every issue URL this file prints is the one the CLI returned.
#
# Expected env vars:
#   JIRA_TOKEN             — Jira API token. Or, instead of it:
#   FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET — OAuth client
#                            credentials, mutually exclusive with JIRA_TOKEN
#   FULLSEND_DIR           — .fullsend directory whose config.yaml holds the
#                            Jira connection, for fullsend issues shell-outs
#   RETRO_JIRA_PROJECT     — Jira project key for proposal issues (e.g. "PROJ")
#
# A Jira-originated run is one whose ORIGINATING_URL is not a GitHub or GitLab
# URL (FULLSEND_TRACKER=jira): the URL is the Jira issue's browse URL. This file
# does not parse it or check its host. It is passed whole to
# `fullsend issues get --from-url` and `post-comment --from-url`, and the CLI
# resolves the issue and refuses a URL that is not on the instance configured
# under FULLSEND_DIR.
#
# Optional env vars:
#   JIRA_USER_EMAIL      — bot-user email. When set, requests use Basic
#                            auth with email and token; when unset or empty,
#                            Bearer auth with a service-account token.
#   RETRO_JIRA_ISSUE_TYPE  — issue type name for created issues (default: "Task")
#   RETRO_JIRA_LABELS      — comma-separated allowlist of labels that retro may
#                            apply to Jira issues (default: "ready-for-triage").
#                            Labels are added by an issue update, which Jira
#                            checks against the issue edit screen, so an issue
#                            type whose edit screen has no Labels field gets no
#                            labels and a warning.
#   RETRO_JIRA_MAX_PAGES   — bound on the duplicate search, in pages of 100
#                            candidates (default: 50; the CLI reads at most
#                            10,000)
#   RETRO_MODE             — "all" (default), "summary_only", or "issues_only"
#   RETRO_JIRA_CONTEXT_FILE — absolute host path the pre-script writes the
#                            originating Jira issue context to. Required for a
#                            Jira-originated run: harness/retro.yaml mounts
#                            exactly this path into the sandbox (host_files
#                            src), and a ${VAR}-expanded src is the only form
#                            fullsend accepts when the harness is loaded from a
#                            URL or used as a `base:`.
#   RETRO_JIRA_CONTEXT_MAX_BYTES — byte cap for the context file; the oldest
#                            comments are dropped first (default: 262144)
#   RETRO_JIRA_CONTEXT_MAX_PAGES — comments kept in the context file, in pages
#                            of 100; the oldest beyond it are dropped
#                            (default: 10; the CLI reads at most 10,000)
#   RETRO_JIRA_CONTEXT_COMMENT_CHARS — per-comment character cap in the
#                            context file (default: 4000)
#   RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS — description character cap in the
#                            context file (default: 20000)
#
# Every Jira read and write is a `fullsend issues` command (get,
# find-duplicates, create, add-label, post-comment). This file makes no Jira
# REST call and reads no Jira configuration: the CLI takes the site, the API
# gateway and the allowed_targets policy from connections.jira (or the legacy
# tracker.jira) under FULLSEND_DIR, discovers the cloud ID, and mints a
# client-credentials token itself. It needs a fullsend build that includes
# `issues find-duplicates`, the bounded `issues get` (fullsend#10187, merged
# in fullsend#10248) and `--from-url` on `issues get` and `issues post-comment`
# (fullsend#10442); _retro_jira_cli_supports refuses an older CLI before the
# first call, and retro never falls back to a key-based call that would skip
# the CLI's instance check.

[[ -n "${JIRA_RETRO_OPS_SH_LOADED:-}" ]] && return 0
JIRA_RETRO_OPS_SH_LOADED=1

RETRO_JIRA_PROJECT="${RETRO_JIRA_PROJECT:-}"
RETRO_MODE="${RETRO_MODE:-all}"
if [[ "${RETRO_MODE}" != "summary_only" ]]; then
  : "${RETRO_JIRA_PROJECT:?RETRO_JIRA_PROJECT must be set}"
fi

# shellcheck source=jira-auth.lib.sh
source "${SCRIPT_DIR}/lib/jira-auth.lib.sh"

# Credentials are expanded into the CLI's environment below. Turn xtrace
# off around those expansions so `bash -x` / `set -x` never writes the token
# to the trace, then restore the caller's setting.
_RETRO_JIRA_XTRACE=0
_retro_jira_xtrace_off() {
  _RETRO_JIRA_XTRACE=0
  if [[ $- == *x* ]]; then
    _RETRO_JIRA_XTRACE=1
    set +x
  fi
}
_retro_jira_xtrace_restore() {
  if [[ "${_RETRO_JIRA_XTRACE}" -eq 1 ]]; then
    set -x
  fi
}

_retro_jira_select_rc=0
_retro_jira_xtrace_off
jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || _retro_jira_select_rc=$?
_retro_jira_xtrace_restore
if [[ "${_retro_jira_select_rc}" -ne 0 ]]; then
  exit 1
fi

if [[ "${RETRO_MODE}" != "summary_only" && "${JIRA_AUTH_MODE}" == "none" ]]; then
  echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
  exit 1
fi
# Client credentials go to the CLI, which mints its own access token and
# sends it through the configured Atlassian API gateway.

if [[ "${RETRO_MODE}" != "summary_only" ]]; then
  [[ -n "${FULLSEND_DIR:-}" ]] || {
    echo "ERROR: FULLSEND_DIR must be set when FULLSEND_TRACKER=jira" >&2
    exit 1
  }
fi

if [[ -n "${RETRO_JIRA_PROJECT}" && ! "${RETRO_JIRA_PROJECT}" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
  echo "ERROR: RETRO_JIRA_PROJECT must be a Jira project key (e.g. PROJ)" >&2
  exit 1
fi

RETRO_JIRA_ISSUE_TYPE="${RETRO_JIRA_ISSUE_TYPE:-Task}"
RETRO_JIRA_LABELS="${RETRO_JIRA_LABELS-ready-for-triage}"
RETRO_JIRA_LABELS_CONFIGURED="${RETRO_JIRA_LABELS}"
if [[ -z "${RETRO_JIRA_LABELS}" ]]; then
  echo "INFO: RETRO_JIRA_LABELS is empty — Jira issues will be created without labels" >&2
fi
RETRO_JIRA_MAX_PAGES="${RETRO_JIRA_MAX_PAGES:-50}"
# Used as an arithmetic bound, so anything outside a plain positive integer is
# refused: 0 would make every duplicate search incomplete, and bash arithmetic
# would evaluate the contents of the value.
if [[ ! "${RETRO_JIRA_MAX_PAGES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_MAX_PAGES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_MAX_PAGES}"))" >&2
  exit 1
fi

# --- fullsend CLI ---

# The CLI reads at most 10,000 comments (Jira's listing cap) and accepts at
# most 10,000 duplicate-search candidates, so the page-based settings are
# translated into item counts no larger than that.
RETRO_JIRA_CLI_MAX_ITEMS=10000

# Print $1 pages of 100 items, capped at RETRO_JIRA_CLI_MAX_ITEMS. $1 is a
# validated positive integer; a long value is capped before the arithmetic so
# it cannot overflow.
_retro_jira_pages_to_items() {
  local pages="$1"
  if [[ ${#pages} -gt 3 ]] || (( pages * 100 > RETRO_JIRA_CLI_MAX_ITEMS )); then
    printf '%s' "${RETRO_JIRA_CLI_MAX_ITEMS}"
  else
    printf '%s' "$((pages * 100))"
  fi
}

# _retro_jira_cli_supports SUBCOMMAND FLAG... — succeed when the installed
# CLI documents `fullsend issues SUBCOMMAND` and every FLAG. Cobra prints
# "Usage:" and the command path on separate lines, and prints the parent's
# help for an unknown subcommand, so the command path itself must appear.
# Run before the first use so an older CLI fails with an upgrade message
# instead of an unknown-command or unknown-flag error on every call.
_retro_jira_cli_supports() {
  local subcommand="$1" help_text flag
  shift
  help_text=$(fullsend issues "${subcommand}" --help 2>&1) || return 1
  [[ "${help_text}" == *"fullsend issues ${subcommand}"* ]] || return 1
  for flag in "$@"; do
    [[ "${help_text}" == *"${flag}"* ]] || return 1
  done
}

# --- Originating-issue context for the sandbox ---
#
# A Jira-originated retro runs in a sandbox with no route to Atlassian and no
# Jira credential, so pre-retro fetches the originating issue and its comments
# here, on the host, and the harness mounts the result into the sandbox
# (harness/retro.yaml host_files -> /sandbox/workspace/jira-origin.json, read
# by the agent as RETRO_JIRA_CONTEXT). Nothing in the sandbox talks to Jira.
#
# The path is the runner's, not a default: harness/retro.yaml declares it as
# the host_files src, so the path written here and the path mounted there must
# be the same value. pre-retro refuses a Jira-originated run without it.
RETRO_JIRA_CONTEXT_FILE="${RETRO_JIRA_CONTEXT_FILE:-}"
RETRO_JIRA_CONTEXT_MAX_BYTES="${RETRO_JIRA_CONTEXT_MAX_BYTES:-262144}"
RETRO_JIRA_CONTEXT_MAX_PAGES="${RETRO_JIRA_CONTEXT_MAX_PAGES:-10}"
RETRO_JIRA_CONTEXT_COMMENT_CHARS="${RETRO_JIRA_CONTEXT_COMMENT_CHARS:-4000}"
RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS="${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS:-20000}"
# Used as arithmetic or jq bounds, so refuse anything but a positive integer,
# as RETRO_JIRA_MAX_PAGES does.
if [[ ! "${RETRO_JIRA_CONTEXT_MAX_BYTES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_MAX_BYTES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_MAX_BYTES}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_MAX_PAGES}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_MAX_PAGES must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_MAX_PAGES}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_COMMENT_CHARS must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}"))" >&2
  exit 1
fi
if [[ ! "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS must be a positive integer (got: $(_gha_sanitize "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}"))" >&2
  exit 1
fi

# Build the sandbox context file for the originating Jira issue from one
# `fullsend issues get` call. Prints the path written. Fails closed: the agent
# must not run a retrospective it cannot read.
#
# The CLI lists comments oldest first, keeps the newest --max-comments of
# them, clips each body and the description by characters, and converts ADF
# to Markdown. Its comments_truncated is true when any comment is missing,
# whether --max-comments dropped it or the tracker's listing cap stopped the
# read (comments_complete false), so an incomplete list is never passed to
# the agent as complete.
_retro_jira_write_context() {
  local file="${RETRO_JIRA_CONTEXT_FILE}"
  local raw_file key url tmp rc=0
  if [[ -z "${ORIGINATING_URL:-}" ]]; then
    echo "ERROR: ORIGINATING_URL is not set; it names the Jira issue to read" >&2
    return 1
  fi
  if [[ -z "${file}" ]]; then
    echo "ERROR: RETRO_JIRA_CONTEXT_FILE is not set — harness/retro.yaml mounts that path into the sandbox as RETRO_JIRA_CONTEXT" >&2
    return 1
  fi
  # The harness mounts this path as a host path, so a relative value would
  # write a file under this script's working directory and pass the -s check
  # below while the sandbox mount expands to something else, running the agent
  # without its context. Docs and the overlay example require an absolute path.
  if [[ "${file}" != /* ]]; then
    echo "ERROR: RETRO_JIRA_CONTEXT_FILE must be an absolute path (got: $(_gha_sanitize "${file}")) — harness/retro.yaml mounts it as a host path" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports get --from-url --max-comments --max-body-chars --max-comment-chars; then
    echo "ERROR: installed fullsend does not support 'issues get --from-url' with the bounded-read options (--max-comments, --max-body-chars, --max-comment-chars); upgrade to a fullsend build that includes fullsend#10442. Retro does not fall back to a key-based read, which would skip the CLI's check that the URL is on the configured Jira instance" >&2
    return 1
  fi
  # The response goes to a file, not a shell variable or argv: Linux caps a
  # single argument at 128 KiB (MAX_ARG_STRLEN), so passing a long issue to jq
  # as an argument fails with E2BIG. macOS has no such limit, so a local run
  # would not show it.
  raw_file=$(mktemp)
  _retro_jira_xtrace_off
  # --from-url hands the whole URL to the CLI, which resolves the issue and
  # refuses a URL that is not on the Jira instance configured under
  # FULLSEND_DIR (exit 12, no request sent).
  issues_cli get --from-url "${ORIGINATING_URL}" \
    --max-comments "$(_retro_jira_pages_to_items "${RETRO_JIRA_CONTEXT_MAX_PAGES}")" \
    --max-body-chars "${RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS}" \
    --max-comment-chars "${RETRO_JIRA_CONTEXT_COMMENT_CHARS}" > "${raw_file}" || rc=$?
  _retro_jira_xtrace_restore
  if [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]]; then
    rm -f "${raw_file}"
    echo "ERROR: the fullsend CLI refused to read ORIGINATING_URL (exit ${rc}): either the URL is not on the Jira instance configured under FULLSEND_DIR, or Jira refused the read with HTTP 403 (the Jira credential needs the Browse Projects permission in the issue's project)" >&2
    return 1
  elif [[ "${rc}" -ne 0 ]]; then
    rm -f "${raw_file}"
    echo "ERROR: fullsend issues get --from-url failed for ORIGINATING_URL (exit ${rc}); with FULLSEND_TRACKER=jira, a URL that is not a GitHub or GitLab issue, PR or MR URL is read as a Jira issue URL" >&2
    return 1
  fi
  if ! jq -e 'type == "object" and (.comments | type) == "array"
      and (.key | type) == "string" and .key != ""
      and (.url | type) == "string" and .url != ""' \
    "${raw_file}" >/dev/null 2>&1; then
    rm -f "${raw_file}"
    echo "ERROR: fullsend issues get returned a malformed response for ORIGINATING_URL (no issue key or URL)" >&2
    return 1
  fi
  # The issue's key, project and URL are the ones the CLI resolved.
  key=$(jq -r '.key' "${raw_file}")
  url=$(jq -r '.url' "${raw_file}")
  tmp=$(mktemp)
  if ! jq \
    --arg key "${key}" \
    --arg url "${url}" \
    --arg generated_by "retro pre-script (host-side fetch; the sandbox has no Jira access)" '
    def clip_marker(t): if t then "\n…(truncated)" else "" end;
    def text: if type == "string" then . else "" end;
    {
      source: "jira",
      generated_by: $generated_by,
      issue: {
        key: $key,
        url: $url,
        summary: (.title | text),
        project: (.project | text),
        issue_type: (.issue_type | text),
        status: (.status | text),
        labels: ((.labels // []) | map(select(type == "string"))),
        created: (.created_at | text),
        updated: (.updated_at | text),
        reporter: (.reporter.name? | text),
        assignee: ((.assignees // [])[0].name? | text),
        parent: (.parent.key? | text),
        links: ((.links // [])
          | map({type: (.type | text), key: (.key | text)})
          | map(select(.key != ""))),
        description: ((.body | text) + clip_marker(.body_truncated == true)),
        description_truncated: (.body_truncated == true)
      },
      comments: (.comments
        | map({
            id: (.id | text),
            author: (.author | text),
            created: (.created_at | text),
            body: ((.body | text) + clip_marker(.truncated == true))
          })),
      comments_truncated: (.comments_truncated != false)
    }' "${raw_file}" > "${tmp}"; then
    rm -f "${raw_file}" "${tmp}"
    echo "ERROR: failed to assemble the Jira context file" >&2
    return 1
  fi
  rm -f "${raw_file}"
  # Keep the file under the size cap by dropping the oldest comments first:
  # the newest discussion is what a retrospective needs most.
  while [[ "$(wc -c < "${tmp}" | tr -d '[:space:]')" -gt "${RETRO_JIRA_CONTEXT_MAX_BYTES}" ]] \
    && [[ "$(jq '.comments | length' "${tmp}")" -gt 0 ]]; do
    if ! jq '(.comments | length) as $n
      | .comments = .comments[(if $n > 4 then ($n / 4 | floor) else 1 end):]
      | .comments_truncated = true' "${tmp}" > "${tmp}.cut"; then
      rm -f "${tmp}" "${tmp}.cut"
      echo "ERROR: failed to trim the Jira context file" >&2
      return 1
    fi
    # The while condition re-reads "${tmp}": an unchecked failure to replace it
    # would leave the file over the cap and loop forever.
    if ! mv "${tmp}.cut" "${tmp}"; then
      rm -f "${tmp}" "${tmp}.cut"
      echo "ERROR: failed to rewrite the trimmed Jira context file" >&2
      return 1
    fi
  done
  chmod 600 "${tmp}"
  # The caller reads this function's return status through `if !`, which turns
  # errexit off for the whole body, so each step needs an explicit check: a
  # silent mkdir/mv failure would report success and leave the run without the
  # context file it needs.
  mkdir -p "$(dirname "${file}")" || {
    rm -f "${tmp}"
    echo "ERROR: cannot create the directory for RETRO_JIRA_CONTEXT_FILE: $(dirname "${file}")" >&2
    return 1
  }
  mv "${tmp}" "${file}" || {
    rm -f "${tmp}"
    echo "ERROR: cannot move the Jira context file into place: ${file}" >&2
    return 1
  }
  printf '%s' "${file}"
}

# Jira Cloud rejects a summary longer than 255 characters or one that contains a
# line break, and fullsend's `issues create --tracker jira` sends the title as
# in.Summary unchanged. The retro schema allows a 256-character title and does
# not forbid newlines (schemas/retro-result.schema.json), so a schema-valid
# title can fail to file. Normalize it once in post-retro, before the in-run
# title set, the duplicate search and the create, so dedupe compares the same
# value Jira stores. jq slices by code point, so a multi-byte character is never
# split.
RETRO_JIRA_SUMMARY_MAX_CHARS=255
_retro_jira_normalize_summary() {
  printf '%s' "$1" | jq -Rrs --argjson max "${RETRO_JIRA_SUMMARY_MAX_CHARS}" \
    'gsub("\\s+"; " ") | sub("^ +"; "") | sub(" +$"; "") | .[0:$max]'
}

_retro_jira_filter_labels() {
  local raw="$1"
  jq -cn \
    --arg raw "${raw}" \
    --arg allowlist "${RETRO_JIRA_LABELS_CONFIGURED}" '
    def valid_label:
      test("^[A-Za-z0-9._:/-]{1,64}$") and (contains("::") | not);
    def parse_list:
      if (type == "array") then .
      elif (type == "string") then split(",") | map(gsub("^\\s+|\\s+$"; ""))
      else [] end;
    def parse_raw:
      ($raw | try fromjson catch $raw) | parse_list;
    def parse_allowlist:
      $allowlist | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(valid_label)) |
      map(if . == "ready-for-triage" or . == "fs:triage:ready"
          then ["ready-for-triage", "fs:triage:ready"] else [.] end) | add // [];
    (parse_allowlist) as $allowed |
    [parse_raw[]?
      | select(type == "string")
      | select(valid_label)
      | select(. as $item | $allowed | index($item))
    ] | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
    # Emit one queue spelling per issue: the legacy one wins, and it takes
    # the position of the first queue entry so the cap below cannot drop the
    # only label that dispatches triage. Canonical-only input is left alone.
    | if (index("ready-for-triage") and index("fs:triage:ready"))
      then map(if . == "fs:triage:ready" then "ready-for-triage" else . end)
        | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
      else . end
    | .[0:10]
  '
}

# Each label is added by an issue update, which Jira checks against the
# issue's edit screen. The update is attempted and its outcome decides: no
# edit metadata is read first. A refused update leaves the issue filed and is
# reported with the likely fix.
_retro_jira_add_labels() {
  local key="$1" labels="$2"
  local labels_json label rc=0
  if [[ "${RETRO_JIRA_LABELS_CONFIGURED}" == "" ]]; then
    return 0
  fi
  labels_json=$(_retro_jira_filter_labels "${labels}")
  if [[ "$(printf '%s' "${labels_json}" | jq 'length')" -eq 0 ]]; then
    if [[ -n "${labels}" && -n "${RETRO_JIRA_LABELS}" ]]; then
      echo "WARNING: no requested Jira labels are allowed by RETRO_JIRA_LABELS; issue will be created without labels" >&2
    fi
    return 0
  fi
  # Each label goes through `fullsend issues add-label`, which checks the
  # issue's project against allowed_targets like the create did.
  while IFS= read -r label; do
    _retro_jira_xtrace_off
    issues_cli add-label --project "${RETRO_JIRA_PROJECT}" --number "${key##*-}" \
      --label "${label}" > /dev/null || rc=$?
    _retro_jira_xtrace_restore
    if [[ ${rc} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
      return "${rc}"
    elif [[ ${rc} -ne 0 ]]; then
      echo "WARNING: Jira did not add label '$(_gha_sanitize "${label}")' to ${key} (see the CLI error above). If issue type '$(_gha_sanitize "${RETRO_JIRA_ISSUE_TYPE}")' in project ${RETRO_JIRA_PROJECT} has no Labels field on its edit screen, add the field or set RETRO_JIRA_LABELS empty; the issue is still filed." >&2
      return "${rc}"
    fi
  done < <(printf '%s' "${labels_json}" | jq -r '.[]')
}

# Check, once before the first create, that the installed CLI has every
# command and option filing uses. Jira's create metadata is not read: the
# create is attempted, and Jira's reason for refusing it (an issue type the
# project does not offer, a required field retro does not set) is reported
# by forge_create_issue from the CLI's error.
tracker_validate_create() {
  if ! _retro_jira_cli_supports create --fullsend-dir --tracker; then
    echo "ERROR: installed fullsend does not support 'issues create --tracker jira --fullsend-dir'; upgrade to a version with config-backed Jira issue creation (fullsend#7083 / fullsend#9078)" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports find-duplicates --title --max-candidates; then
    echo "ERROR: installed fullsend does not support 'issues find-duplicates'; upgrade to a fullsend release that includes fullsend#10187" >&2
    return 1
  fi
}

# Print the URL of an issue in RETRO_JIRA_PROJECT whose summary is exactly
# TITLE, or nothing when the search was complete and found none. Fails when
# the search fails or stops early without a match, so an incomplete search is
# never read as "no duplicate". The CLI picks the search terms, quotes them,
# pages through the results and compares summaries after collapsing white
# space; RETRO_JIRA_MAX_PAGES bounds the candidates it reads.
#
# Usage: tracker_find_existing_issue <title>
#
# Tracing stays off for the whole search, response validation and field
# extraction: the response carries issue keys, URLs and titles that must not
# reach the runner logs. The caller's tracing state is restored on every
# return path by this wrapper.
tracker_find_existing_issue() {
  local rc=0
  _retro_jira_xtrace_off
  _retro_jira_find_existing_issue "$1" || rc=$?
  _retro_jira_xtrace_restore
  return "${rc}"
}

# Body of tracker_find_existing_issue; runs with tracing already off.
_retro_jira_find_existing_issue() {
  local title="$1" response key url rc=0
  response=$(issues_cli find-duplicates --project "${RETRO_JIRA_PROJECT}" \
    --title "${title}" \
    --max-candidates "$(_retro_jira_pages_to_items "${RETRO_JIRA_MAX_PAGES}")") || rc=$?
  if [[ ${rc} -eq ${ISSUES_CLI_INCOMPLETE_RC} ]]; then
    echo "ERROR: Jira duplicate check was incomplete (stopped by the candidate bound or the tracker); cannot rule out an existing issue" >&2
    return 1
  elif [[ ${rc} -ne 0 ]]; then
    echo "ERROR: Jira duplicate check failed (fullsend issues find-duplicates exit ${rc})" >&2
    return 1
  fi
  if ! printf '%s' "${response}" | jq -e 'type == "object" and (.found | type) == "boolean"
      and (.complete | type) == "boolean" and (.matches | type) == "array"' >/dev/null 2>&1; then
    echo "ERROR: Jira duplicate check returned a malformed response" >&2
    return 1
  fi
  key=$(printf '%s' "${response}" | jq -r '.matches[0].key // empty')
  url=$(printf '%s' "${response}" | jq -r '.matches[0].url // empty')
  if [[ -n "${key}" ]]; then
    if [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
      echo "ERROR: Jira duplicate check returned an issue key outside ${RETRO_JIRA_PROJECT}: $(_gha_sanitize "${key}")" >&2
      return 1
    fi
    if [[ -z "${url}" ]]; then
      echo "ERROR: Jira duplicate check returned no URL for ${key}" >&2
      return 1
    fi
    echo "${url}"
  elif [[ "$(printf '%s' "${response}" | jq -r '.complete')" != "true" ]]; then
    echo "ERROR: Jira duplicate check was incomplete; cannot rule out an existing issue" >&2
    return 1
  fi
}

# Titles filed, or matched as already filed, earlier in this run, with their
# issue URLs. The duplicate search above is the only rerun protection and the
# tracker's search index lags behind writes: a second proposal with the
# same summary, or a retry moments after a create, would not see the issue the
# earlier iteration just filed. Checking this set first closes that gap. It
# lives in the calling shell (post-retro's proposal loop), which is also where
# the create runs.
_RETRO_JIRA_RUN_TITLES='[]'
_retro_jira_title_seen() {
  jq -e --arg t "$1" 'map(select(.title == $t)) | length > 0' <<<"${_RETRO_JIRA_RUN_TITLES}" >/dev/null 2>&1
}
_retro_jira_title_url() {
  jq -r --arg t "$1" '[.[] | select(.title == $t)][0].url // empty' <<<"${_RETRO_JIRA_RUN_TITLES}" 2>/dev/null
}
_retro_jira_record_title() {
  _RETRO_JIRA_RUN_TITLES=$(jq -c --arg t "$1" --arg u "${2:-}" '. + [{title: $t, url: $u}]' <<<"${_RETRO_JIRA_RUN_TITLES}")
}

forge_create_issue() {
  # Labels are not an argument: post-retro applies them with
  # tracker_apply_labels after the create (labels are an edit-screen field).
  # shellcheck disable=SC2034
  local _repo="$1" title="$2" body="$3"
  if [[ -z "${body}" || "${body}" == "-" ]]; then
    body=$(cat)
  fi
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: forge_create_issue: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  local response key url rc=0
  _retro_jira_xtrace_off
  response=$(printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues create \
    --tracker jira \
    --fullsend-dir "${FULLSEND_DIR}" \
    --project "${RETRO_JIRA_PROJECT}" \
    --type "${RETRO_JIRA_ISSUE_TYPE}" \
    --title "${title}" \
    --body -) || rc=$?
  _retro_jira_xtrace_restore
  if [[ "${rc}" -eq "${ISSUES_CLI_DENIED_RC}" ]]; then
    echo "ERROR: forge_create_issue: Jira project ${RETRO_JIRA_PROJECT} is not an allowed destination" >&2
    return "${rc}"
  elif [[ "${rc}" -ne 0 ]]; then
    # The CLI's error above carries Jira's reason. Retro sets only the
    # summary and description, so an issue type the project does not offer
    # or a required field without a default refuses every proposal.
    echo "ERROR: forge_create_issue: fullsend issues create failed in Jira project ${RETRO_JIRA_PROJECT} with issue type '$(_gha_sanitize "${RETRO_JIRA_ISSUE_TYPE}")' (see the CLI error above). If Jira names the issue type or a required field, set RETRO_JIRA_ISSUE_TYPE to a type the project offers, or give that field a default." >&2
    return 1
  fi
  key=$(printf '%s' "${response}" | jq -r '.key // empty' 2>/dev/null)
  url=$(printf '%s' "${response}" | jq -r '.url // empty' 2>/dev/null)
  if [[ -z "${key}" ]] || [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
    echo "ERROR: forge_create_issue: fullsend issues create returned no valid issue key" >&2
    return 1
  fi
  if [[ -z "${url}" ]]; then
    echo "ERROR: forge_create_issue: fullsend issues create returned no issue URL for ${key}" >&2
    return 1
  fi
  echo "${url}"
}

# Apply RETRO_JIRA_LABELS to a created issue. post-retro calls this after a
# successful create; a failed label update leaves the issue filed.
#
# Usage: tracker_apply_labels <issue-url> <labels> [<target-repo>]
# The target repository is accepted for parity with the forge version and
# ignored: Jira issues are filed in RETRO_JIRA_PROJECT.
tracker_apply_labels() {
  local url="$1" labels="$2" key
  key="${url##*/}"
  if [[ ! "${key}" =~ ^${RETRO_JIRA_PROJECT}-[0-9]+$ ]]; then
    echo "ERROR: tracker_apply_labels: cannot read a ${RETRO_JIRA_PROJECT} issue key from '$(_gha_sanitize "${url}")'" >&2
    return 1
  fi
  _retro_jira_add_labels "${key}" "${labels}"
}

# --- Originating URL handling and comments ---

# True when ORIGINATING_URL is a GitHub or GitLab PR, MR or issue URL, judged
# by the forge library alone (in a subshell, so it prints and changes nothing).
_retro_jira_origin_is_forge_url() {
  declare -f _forge_validate_originating_url >/dev/null 2>&1 \
    && (_forge_validate_originating_url) >/dev/null 2>&1
}

# With FULLSEND_TRACKER=jira, a forge URL is a forge-originated run (its
# follow-up proposals go to Jira) and any other ORIGINATING_URL names the
# Jira-originated issue. This file does not check the Jira URL's shape or host:
# the fullsend CLI parses it, selects the connection and refuses a URL that is
# not on the configured instance (see the --from-url calls below).
forge_validate_originating_url() {
  if [[ -z "${ORIGINATING_URL:-}" ]]; then
    echo "ERROR: ORIGINATING_URL is required" >&2
    return 1
  fi
  return 0
}

# Sets JIRA_ORIGINATING. A forge URL is parsed by the forge library. A Jira
# issue's key, project and URL are the ones the CLI returns (see
# _retro_jira_write_context), so ORIGINATING_REPO and ORIGINATING_NUMBER stay
# empty here.
forge_parse_originating_url() {
  if _retro_jira_origin_is_forge_url; then
    # shellcheck disable=SC2034 # consumed by post-retro
    JIRA_ORIGINATING="false"
    _forge_parse_originating_url
  else
    # shellcheck disable=SC2034 # consumed by post-retro
    JIRA_ORIGINATING="true"
    # shellcheck disable=SC2034 # consumed by post-retro
    ORIGINATING_REPO=""
    # shellcheck disable=SC2034 # consumed by post-retro
    ORIGINATING_NUMBER=""
  fi
}

# Post the summary comment on the originating Jira issue. The whole
# ORIGINATING_URL goes to the CLI, which resolves the issue and refuses a URL
# that is not on the configured Jira instance. The repo and number arguments
# are accepted for parity with the forge version and ignored.
_retro_jira_post_comment() {
  local body="$3"
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
    echo "ERROR: Jira credentials must be set to post comments to Jira" >&2
    return 1
  fi
  if ! _retro_jira_cli_supports post-comment --from-url --fullsend-dir; then
    echo "ERROR: installed fullsend does not support 'issues post-comment --from-url'; upgrade to a fullsend build that includes fullsend#10442. Retro does not fall back to a key-based post, which would skip the CLI's check that the URL is on the configured Jira instance" >&2
    return 1
  fi
  local rc=0
  _retro_jira_xtrace_off
  printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues post-comment --tracker jira \
    --from-url "${ORIGINATING_URL}" --fullsend-dir "${FULLSEND_DIR}" \
    --marker "<!-- fullsend:retro-agent -->" \
    --result - 2>&1 || rc=$?
  _retro_jira_xtrace_restore
  return "${rc}"
}

forge_post_comment() {
  local repo="$1" number="$2" body="$3"
  if [[ "${JIRA_ORIGINATING:-false}" == "true" ]]; then
    _retro_jira_post_comment "${repo}" "${number}" "${body}"
  elif declare -f _forge_post_comment >/dev/null 2>&1; then
    _forge_post_comment "${repo}" "${number}" "${body}"
  else
    echo "ERROR: no forge_post_comment defined" >&2
    return 1
  fi
}

forge_require_token() {
  local jira_origin="${JIRA_ORIGINATING:-false}"
  if [[ "${RETRO_MODE}" != "summary_only" || "${jira_origin}" == "true" ]]; then
    if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
      echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
      return 1
    fi
  fi
  if [[ "${jira_origin}" == "true" ]]; then
    return 0
  fi
  # issues_only posts no forge comment, so a forge token is not required for
  # a Jira-backed run that only files issues.
  if [[ "${RETRO_MODE}" == "issues_only" ]]; then
    return 0
  fi
  if declare -f _forge_require_token >/dev/null 2>&1; then
    _forge_require_token
  fi
}

forge_mask_token() {
  local jira_origin="${JIRA_ORIGINATING:-false}"
  if [[ "${jira_origin}" != "true" ]] && declare -f _forge_mask_token >/dev/null 2>&1; then
    _forge_mask_token
  fi
  # The test below and the mask itself both expand the token, so keep them
  # out of any xtrace.
  _retro_jira_xtrace_off
  if [[ -n "${GITHUB_ACTIONS:-}" && -n "${JIRA_TOKEN:-}" ]]; then
    _gha_mask "${JIRA_TOKEN}"
  fi
  _retro_jira_xtrace_restore
}

forge_get_comment_max_len() {
  # The Jira comment limit is not exposed here: post-retro applies it with
  # _retro_jira_fit_comment (RETRO_JIRA_COMMENT_MAX_BYTES) for a Jira-originated
  # run and only reaches this function for a forge comment.
  if declare -f _forge_get_comment_max_len >/dev/null 2>&1; then
    _forge_get_comment_max_len
  else
    echo "65000"
  fi
}
