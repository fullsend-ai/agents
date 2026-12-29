#!/usr/bin/env bash
# GENERATED from pre-code-jira.src.sh — DO NOT EDIT. Run: make script-build
# Pre-script for Jira-sourced code agent runs.
#
# Validates the Jira issue URL, skips the run when an open human PR already
# addresses the issue or the issue has child issues (like pre-code.sh), stages
# document attachments from the issue and its immediate parent, and
# auto-installs pre-commit tool dependencies. The sandbox still reads Jira
# work items directly through provider-backed API access.
#
# Runs on the CI runner BEFORE sandbox creation.
#
# Required environment variables:
#   ISSUE_URL          — Jira browse URL (https://<host>.atlassian.net/browse/PROJ-123)
#   REPO_FULL_NAME     — target repo (owner/repo), used for the existing-PR
#                         check and pre-commit tool install
#   FULLSEND_FORGE     — "github" or "gitlab" (the target forge, NOT the source)
#
# Optional environment variables:
#   JIRA_BASE_URL      — Jira instance base URL; derived from ISSUE_URL when unset,
#                         cross-checked when set
#   JIRA_TOKEN         — Jira token for the child-issue check, skip comment
#                         and attachment staging; all are skipped when it
#                         and the client credentials are unset
#   JIRA_USER_EMAIL    — bot-user email (Basic auth); unset means a
#                         service-account token (Bearer auth)
#   FULLSEND_JIRA_CLIENT_ID, FULLSEND_JIRA_CLIENT_SECRET
#                      — service-account OAuth 2.0 client credentials,
#                         instead of JIRA_TOKEN (needs JIRA_API_URL)
#   RUNNER_TEMP        — required for Jira attachment staging; holds per-job
#                         manifest.json and attachments.tar under fullsend-code-jira-attachments/
#   GITHUB_RUN_ID or CI_JOB_ID — required to identify this job for attachment staging
#   GH_TOKEN / GITLAB_TOKEN — target forge token for the existing-PR check;
#                         the check is skipped when unset
#   CODE_JIRA_STARTED_TRANSITION — optional Jira transition after preflight; "off"
#                         (default) disables it; not proof the sandbox started
#   CODE_FORCE         — "true" bypasses the existing-PR and child-issue checks
#   FULLSEND_APP_SET   — GitHub App identity prefix (default "fullsend-ai"),
#                         used to exclude bot-authored PRs
set -euo pipefail

# Withhold Jira credentials before repository dependency tools can run.
# As in post-code, re-exec without them: plain unset leaves the initial
# environment readable through /proc. Existing Jira helpers use the restored
# unexported variables; only trusted API calls receive the token. This is not
# isolation from a same-user process with ptrace access.
_jira_xtrace_was_on=0; [[ $- == *x* ]] && _jira_xtrace_was_on=1; set +x
if [[ -n "${_PRE_CODE_JIRA_FD:-}" ]]; then
  _jira_stash_fd="${_PRE_CODE_JIRA_FD}"
  unset _PRE_CODE_JIRA_FD
  { IFS= read -r -d '' JIRA_TOKEN || true; IFS= read -r -d '' JIRA_USER_EMAIL || true;
    IFS= read -r -d '' FULLSEND_JIRA_CLIENT_ID || true; IFS= read -r -d '' FULLSEND_JIRA_CLIENT_SECRET || true; } \
    <&"${_jira_stash_fd}"
  exec {_jira_stash_fd}<&-
  unset _jira_stash_fd
elif [[ -n "${JIRA_TOKEN:-}${JIRA_USER_EMAIL:-}${FULLSEND_JIRA_TOKEN:-}${FULLSEND_JIRA_EMAIL:-}${FULLSEND_JIRA_CLIENT_ID:-}${FULLSEND_JIRA_CLIENT_SECRET:-}" ]]; then
  _jira_stash_file="$(mktemp)"
  printf '%s\0%s\0%s\0%s\0' "${JIRA_TOKEN-}" "${JIRA_USER_EMAIL-}" \
    "${FULLSEND_JIRA_CLIENT_ID-}" "${FULLSEND_JIRA_CLIENT_SECRET-}" >"${_jira_stash_file}"
  # Open a fresh reader at offset zero before unlinking. Direct descriptor
  # redirection works on both Linux and macOS without /proc/self/fd.
  exec {_jira_stash_fd}<"${_jira_stash_file}"
  rm -f "${_jira_stash_file}"
  # The child runs traced when the caller is traced: SHELLOPTS is not
  # exported by bash, so -x must be re-applied explicitly across the re-exec.
  # That makes every credential expansion after this point a trace hazard,
  # so each one is guarded by suspending xtrace for the whole CLI call.
  _jira_bash_flags=()
  (( _jira_xtrace_was_on )) && _jira_bash_flags+=(-x)
  exec env -u JIRA_TOKEN -u JIRA_USER_EMAIL -u FULLSEND_JIRA_TOKEN -u FULLSEND_JIRA_EMAIL \
    -u FULLSEND_JIRA_CLIENT_ID -u FULLSEND_JIRA_CLIENT_SECRET \
    _PRE_CODE_JIRA_FD="${_jira_stash_fd}" "${BASH}" "${_jira_bash_flags[@]}" "${BASH_SOURCE[0]}" "$@"
fi

(( _jira_xtrace_was_on )) && set -x
unset _jira_xtrace_was_on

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
# shellcheck source=lib/jira-code-attachments.lib.sh
# BEGIN bundled: lib/jira-code-attachments.lib.sh
# shellcheck shell=bash
# jira-code-attachments.lib.sh — Stage Jira documents before
# repository-controlled tools run. Relies on jira-auth.lib.sh and
# jira-triage-ops.lib.sh (jira_auth_curl, jira_auth_mint, _jira_require_vars,
# _jira_api_base) when credentials are available.
#
# Bundled into pre-code-jira.sh by scripts/bundle-sh.sh at build time.
#
# Expected env vars:
#   RUNNER_TEMP      — required; the runner temp root that holds this job's
#                      staging directory
#   GITHUB_RUN_ID or CI_JOB_ID
#                    — required; identifies this CI job in the staging path.
#                      GITHUB_RUN_ATTEMPT and GITHUB_JOB are used when set
#   JIRA_TOKEN       — Jira API token (the code harness maps
#                      FULLSEND_JIRA_TOKEN to it). Or, instead of it:
#   FULLSEND_JIRA_CLIENT_ID, FULLSEND_JIRA_CLIENT_SECRET
#                    — service-account OAuth 2.0 client credentials; REST
#                      calls then use an access token minted on the runner
#                      and need JIRA_API_URL. Setting both modes fails.
#   JIRA_USER_EMAIL  — (optional) bot-user email; with it, requests use Basic
#                      auth, without it Bearer auth. See lib/jira-auth.lib.sh
#   JIRA_CODE_ATTACHMENTS_MAX_FILE_BYTES, JIRA_CODE_ATTACHMENTS_MAX_TOTAL_BYTES,
#   JIRA_CODE_ATTACHMENTS_DEADLINE_SECONDS
#                    — (optional) caps for one staging run; defaults 10 MiB,
#                      25 MiB and 120 seconds

[[ -n "${JIRA_CODE_ATTACHMENTS_SH_LOADED:-}" ]] && return 0
JIRA_CODE_ATTACHMENTS_SH_LOADED=1

# curl exit codes for a timed-out transfer and an exceeded filesize.
readonly _JIRA_CODE_CURL_TIMED_OUT=28
readonly _JIRA_CODE_CURL_FILESIZE_EXCEEDED=63

# jq definition: normalize a Jira ISO-8601 timestamp such as
# 2026-11-19T21:50:20.347+0000 to UTC with millisecond precision
# (2026-11-19T21:50:20.347Z), or null when it cannot be parsed. Values in
# this fixed-width form compare correctly as strings; raw values with
# different offsets do not.
readonly _JIRA_CODE_JQ_TIME='
  def jira_time:
    (try (
      capture("\\A(?<dt>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.(?<frac>[0-9]{1,9}))?(?<tz>Z|[+-][0-9]{2}:?[0-9]{2})\\z")
      | (if .tz == "Z" then 0
         else (.tz | sub(":"; "")) as $tz
           | ((($tz[1:3] | tonumber) * 3600 + ($tz[3:5] | tonumber) * 60)
              * (if $tz[0:1] == "-" then -1 else 1 end))
         end) as $offset
      | (((.frac // "") + "000")[0:3]) as $ms
      | ((.dt + "Z") | fromdateiso8601) - $offset
      | todate
      | sub("Z\\z"; ".\($ms)Z")
    ) catch null) // null;
'

_jira_code_attachment_warning() {
  printf '::warning::Could not stage Jira attachments (%s)\n' "$1"
}

# GitLab jobs can share RUNNER_TEMP. Keep this job-specific path in step
# with harness/code.yaml, and never use a shared fallback without a job ID.
_jira_code_attachments_dir() {
  [[ -n "${RUNNER_TEMP:-}" ]] || return 1
  [[ -n "${GITHUB_RUN_ID:-}${CI_JOB_ID:-}" ]] || return 1
  printf '%s/fullsend-code-jira-attachments/run-%s-%s-%s-%s\n' "${RUNNER_TEMP}" \
    "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-}" "${GITHUB_JOB:-}" "${CI_JOB_ID:-}"
}

# code_clear_jira_attachments — remove this job's staging directory so a
# rerun cannot deliver an earlier run's files. Needs RUNNER_TEMP and a job
# identifier; returns 0 when either is unset (nothing can have been staged)
# and 1 when the directory can neither be removed nor moved aside, which
# makes the caller skip staging.
code_clear_jira_attachments() {
  local dir
  dir=$(_jira_code_attachments_dir) || return 0
  if ! rm -rf -- "${dir}" >/dev/null 2>&1; then
    # A directory that cannot be deleted can often still be renamed, and the
    # harness mounts this exact path: moving it aside keeps the previous
    # run's files out of reach even when they cannot be removed.
    mv -- "${dir}" "${dir}.stale.$$-${RANDOM}" 2>/dev/null || {
      _jira_code_attachment_warning cleanup
      return 1
    }
  fi
}

# Print tab-separated candidates. The original filename is JSON-encoded
# because Jira filenames can contain tab, newline and other control bytes.
# Versions of one document are matched on the case-folded basename of the
# original Jira filename: case-only differences count as the same name, and
# directory parts are dropped so archive paths stay relative. The archive
# name is ASCII-only (to avoid filesystem Unicode normalization) and gains
# ~<id> when two selected documents sanitize to it. created is the selected
# version's Jira created time, normalized by jira_time, or "-".
_jira_code_attachment_candidates() {
  jq -r --argjson ceiling "$2" "${_JIRA_CODE_JQ_TIME}"'
    def filename: (.filename | strings // "");
    def basename: (filename | split("/") | last // "");
    def sanitize:
      basename
      | gsub("[^A-Za-z0-9_.() -]"; "_")
      | if . == "" or . == "." or . == ".." then "unnamed" else . end;
    def metadata_size:
      ((.size | tonumber?) // 0) | floor
      | if . < 0 then 0 elif . > $ceiling then $ceiling else . end;
    def version_key: [(.created // ""), ((.id | tonumber?) // -1), (.content // "")];
    def numeric_id: (.id | tostring | if test("\\A[0-9]+\\z") then . else "-" end);
    def unique_name($name; $id):
      # "~" cannot survive sanitize: the allow-list has no "~", so no original
      # name collides with a disambiguated one, and ids are unique.
      $name
      | if test("\\.[^./]+$") then
          capture("(?<stem>.*)(?<ext>\\.[^./]+)$") as $m
          | $m.stem + "~" + $id + $m.ext
        else
          . + "~" + $id
        end;
    (.fields.attachment | if type == "array" then . else error("invalid attachments") end) as $attachments
    | (
        (
          $attachments[:200]
          | map(. + {original: basename})
          | group_by(.original | ascii_downcase)
          | map((length - 1) as $duplicates
                | max_by(version_key)
                | {name: sanitize,
                   reason: (if (sanitize | test("\\.(md|txt|yaml|yml)\\z"; "i")) then "-" else "unsupported format" end),
                   id: numeric_id,
                   size: metadata_size,
                   duplicates: $duplicates,
                   created: ((.created | jira_time) // "-"),
                   filename: (filename | @json)})
          | . as $documents
          | ($documents | group_by(.name | ascii_downcase)) as $groups
          | [ $groups[]
              | if length == 1 then .[0]
                else (to_entries[]
                      | .key as $index
                      | .value
                      | .name = unique_name(.name; (if .id == "-" then "x\($index)" else .id end)))
                end ]
          | sort_by(.name)[]
          | [.name, .reason, .id, .size, .duplicates, .created, .filename]
        ),
        ($attachments[200:][] | ["unnamed", "over limit", "-", 0, 0, "-", (filename | @json)])
      )
    | join("\t")
  ' "$1"
}

# Same URL and request flags as _jira_api from jira-triage-ops.lib.sh, but
# inside _jira_code_stage_attachments: client-credentials mode sends the
# pinned bearer token directly (see below), so no staging request can
# trigger a token refresh, while token mode keeps jira_auth_curl.
_jira_code_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift

  _jira_require_vars || return 1
  local api_base
  api_base=$(_jira_api_base) || return 1
  local args=(
    --fail --silent --show-error
    --connect-timeout 10 --max-time 30
    --header "Content-Type: application/json"
    --request "${method}"
    "${api_base}/rest/api/3${endpoint}"
    "$@"
  )

  if [[ -n "${_jira_code_pinned_token}" ]]; then
    # Hand the pinned token to curl through a config file on a file
    # descriptor: argv is readable by other users on a shared runner through
    # ps and /proc/<pid>/cmdline.
    curl --config \
      <(printf 'oauth2-bearer = "%s"\n' "${_jira_code_pinned_token}") "${args[@]}"
  else
    jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" "${args[@]}"
  fi
}

# Print the actual byte count, preserving the deadline and filesize exit codes.
# Older curl versions only enforce --max-filesize with a known Content-Length.
# Bound the stream as well, keeping at most one byte beyond the cap.
_jira_code_download_attachment() {
  local id="$1" file="$2" limit="$3" size
  local pipe_status=(0 0)
  # The pipeline below needs pipefail: without it head's exit hides a curl
  # failure and a truncated file would stage as valid. Assert the option
  # instead of setting it, which would leak into the caller's shell.
  [[ -o pipefail ]] || return 1
  _jira_code_api GET "/attachment/content/${id}?redirect=false" --max-filesize "$((limit > 0 ? limit : 1))" |
    head -c "$((limit + 1))" > "${file}" || pipe_status=("${PIPESTATUS[@]}")
  [[ "${pipe_status[1]}" -eq 0 ]] || return 1
  size="$(wc -c < "${file}")" || return 1
  # head reaching the bound can close the pipe before curl exits successfully.
  if (( size > limit || pipe_status[0] == _JIRA_CODE_CURL_FILESIZE_EXCEEDED )); then
    return "${_JIRA_CODE_CURL_FILESIZE_EXCEEDED}"
  fi
  [[ "${pipe_status[0]}" -eq 0 ]] || return "${pipe_status[0]}"
  printf '%d\n' "$((size))"
}

# _jira_code_description_updated KEY PAGE_FILE — print the time of KEY's
# latest description edit, normalized by jira_time, or nothing when the
# description was never edited. Walks every changelog page (startAt paging,
# as in jira-scribe-ops.lib.sh): entries come oldest first, so the latest
# edit can be on the last page. Fails when a page cannot be read or parsed,
# including when the staging deadline expires mid-walk: a partial walk
# cannot tell which edit is the latest.
_jira_code_description_updated() {
  local key="$1" page="$2" start=0 line count last total page_latest latest=""
  # The [[ > ]] comparison below collates by locale; the normalized times
  # are ASCII and must compare byte-wise.
  local LC_ALL=C
  while :; do
    _jira_code_api GET "/issue/${key}/changelog?startAt=${start}&maxResults=100" > "${page}" || return 1
    line="$(jq -er "${_JIRA_CODE_JQ_TIME}"'
      (.values | if type == "array" then . else error("invalid changelog") end) as $values
      | [$values[]
         | select(any(.items[]?; .field == "description" or .fieldId == "description"))
         | .created | jira_time] as $edits
      | if any($edits[]; . == null) then error("invalid created") else . end
      | [($values | length),
         (if has("isLast") then (.isLast | tostring) else "absent" end),
         ((.total | numbers | floor) // "-"),
         ($edits | max // "-")]
      | map(tostring) | join("\t")
    ' "${page}")" || return 1
    IFS=$'\t' read -r count last total page_latest <<< "${line}"
    if [[ "${page_latest}" != "-" && "${page_latest}" > "${latest}" ]]; then
      latest="${page_latest}"
    fi
    start=$((start + count))
    # Without a total or isLast marker the response is a single page.
    if (( count == 0 )) || [[ "${last}" == true ]] ||
       [[ "${total}" == "-" && "${last}" == absent ]] ||
       { [[ "${total}" != "-" ]] && (( start >= total )); }; then
      break
    fi
  done
  printf '%s\n' "${latest}"
}

_jira_code_contains_private_key() {
  # On macOS, Bash locale updates in a forked subshell can crash in CoreFoundation.
  env LC_ALL=C grep -aEq -- '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----' "$@"
}

# Pass literal patterns on an fd rather than in an external command's argv.
# Reads the caller's secrets (JIRA_TOKEN, _jira_code_pinned_token,
# _JIRA_AUTH_CLIENT_SECRET, preflight_token) from the calling scope;
# _jira_code_stage_attachments sets all four.
_jira_code_contains_credential() {
  local secret
  env LC_ALL=C grep -aFq -f <(
    for secret in "${JIRA_TOKEN:-}" "${_jira_code_pinned_token:-}" "${_JIRA_AUTH_CLIENT_SECRET:-}" "${preflight_token:-}"; do
      [[ -z "${secret}" ]] || printf '%s\n' "${secret}"
    done
  ) -- "$@"
}

# EXIT trap of _jira_code_stage_attachments, where `work` and `phase` are the
# staging subshell's locals: remove the scratch directory and report the
# phase that failed on a non-zero exit.
_jira_code_stage_cleanup() {
  local rc=$?
  [[ -z "${work}" ]] || rm -rf -- "${work}"
  if (( rc != 0 )); then _jira_code_attachment_warning "${phase}"; fi
}

# Keep scratch files and tracing changes private to the staging operation.
# No raw curl, jq or filesystem diagnostics reach the log.
_jira_code_stage_attachments() (
  set +x
  local issue_key="$1" dir="$2"
  local phase=setup work=""
  trap '_jira_code_stage_cleanup' EXIT

  local max_file="${JIRA_CODE_ATTACHMENTS_MAX_FILE_BYTES:-10485760}"
  local max_total="${JIRA_CODE_ATTACHMENTS_MAX_TOTAL_BYTES:-26214400}"
  local duration="${JIRA_CODE_ATTACHMENTS_DEADLINE_SECONDS:-120}"
  [[ "${max_file}" =~ ^[0-9]{1,12}$ && "${max_total}" =~ ^[0-9]{1,12}$ &&
     "${duration}" =~ ^[0-9]{1,12}$ ]] || return 1
  max_file=$((10#${max_file}))
  max_total=$((10#${max_total}))
  local deadline=$((SECONDS + 10#${duration}))

  work="$(mktemp -d "${RUNNER_TEMP}/fullsend-code-jira-attachments.XXXXXX")" || return 1
  local response="${work}/response.json" candidates="${work}/candidates"
  local documents="${work}/documents" unavailable="${work}/unavailable"
  local lookup_errors="${work}/lookup_errors" members="${work}/members"
  mkdir -- "${work}/files" || return 1
  : > "${documents}" && : > "${unavailable}" && : > "${lookup_errors}" && : > "${members}" || return 1

  # Ignore runner curl config (-q must be first). A redirect fails without
  # making a second request. Keep the usual 30s request cap within the budget.
  curl() {
    local remaining=$((deadline - SECONDS)) curl_status=0
    (( remaining > 0 )) || return "${_JIRA_CODE_CURL_TIMED_OUT}"
    command curl -q --proto '=https' --location --max-redirs 0 "$@" \
      --max-time "$((remaining < 30 ? remaining : 30))" || curl_status=$?
    # A connect or request timeout may leave time for later downloads.
    if (( curl_status == _JIRA_CODE_CURL_TIMED_OUT && SECONDS < deadline )); then
      return 1
    fi
    return "${curl_status}"
  }

  phase=lookup
  local preflight_token="${_JIRA_AUTH_ACCESS_TOKEN:-}"
  # Client-credentials mode pins the bearer token for the whole staging run:
  # _jira_code_api sends it directly, so jira_auth_curl cannot refresh the
  # token in a pipeline mid-staging and leave the credential scan checking
  # the wrong one. The token modes leave it empty and use jira_auth_curl.
  local _jira_code_pinned_token=""
  if [[ "${JIRA_AUTH_MODE}" == client ]]; then
    # Mint inside the staging subshell so it holds a usable token even when
    # the source-time mint failed. Suppress the GitHub Actions mask
    # registration for this mint only (by scoping GITHUB_ACTIONS=false to
    # the call, restored on return): the subshell's stdout is prescript
    # output or captured files, not the runner's workflow-command stream,
    # and a ::add-mask:: line there would print the raw token.
    GITHUB_ACTIONS=false jira_auth_mint || return 1
    _jira_code_pinned_token="${_JIRA_AUTH_ACCESS_TOKEN}"
  fi

  # Read both lists before starting downloads so known parent documents can
  # still be reported if issue downloads exhaust the remaining time.
  local source key fields parent="" parent_key=""
  for source in issue parent; do
    if [[ "${source}" == issue ]]; then
      key="${issue_key}"
      fields=attachment,parent
    else
      [[ -n "${parent}" ]] || break
      key="${parent}"
      fields=attachment
    fi

    if _jira_code_api GET "/issue/${key}?fields=${fields}" > "${response}" &&
       jq -se 'length == 1 and (.[0].fields | type == "object")' "${response}" > /dev/null; then
      if [[ "${source}" == issue ]] && ! parent="$(jq -er '
        .fields.parent
        | if . == null then ""
          elif type == "object" then .key | strings | select(test("\\A[A-Z][A-Z0-9_]*-[0-9]+\\z"))
          else empty end
      ' "${response}")"; then
        parent=""
        jq -cn --arg key "${issue_key}" '{source: "parent", key: $key}' >> "${lookup_errors}" || return 1
      fi
      if _jira_code_attachment_candidates "${response}" "$((max_file + 1))" > "${candidates}.${source}"; then
        if [[ "${source}" == parent ]]; then
          parent_key="${key}"
        fi
        continue
      fi
    fi
    : > "${candidates}.${source}" || return 1
    jq -cn --arg source "${source}" --arg key "${key}" \
      '{source: $source, key: $key}' >> "${lookup_errors}" || return 1
  done

  phase=archive
  local prefix total=0
  local name reason id metadata_size duplicates created filename path size lines limit cap_reason
  local download="${work}/download" without_nuls scan_status=0
  for source in issue parent; do
    if [[ "${source}" == issue ]]; then
      key="${issue_key}"
      prefix=issue
    else
      [[ -n "${parent_key}" ]] || break
      key="${parent_key}"
      prefix="parent/${key}"
    fi

    mkdir -p -- "${work}/files/${prefix}" || return 1
    while IFS=$'\t' read -r name reason id metadata_size duplicates created filename; do
      if [[ "${reason}" == "-" ]] && (( SECONDS >= deadline )); then
        reason="time limit"
      elif [[ "${reason}" == "-" ]]; then
        path="${prefix}/${name}"
        limit=$((max_total - total))
        cap_reason="over total limit"
        if (( max_file <= limit )); then
          limit="${max_file}"
          cap_reason="too large"
        fi

        if (( metadata_size > max_file )); then
          reason="too large"
        elif (( metadata_size > limit )); then
          reason="over total limit"
        elif [[ "${id}" == "-" ]]; then
          reason="invalid attachment ID"
        elif size="$(_jira_code_download_attachment "${id}" "${download}" "${limit}")"; then
          phase=credential-check
          if _jira_code_contains_private_key "${download}"; then
            reason="contains private key"
          else
            scan_status=$?
            [[ "${scan_status}" -eq 1 ]] || return 1
            if _jira_code_contains_credential "${download}"; then
              reason="contains Jira credential"
            else
              scan_status=$?
              [[ "${scan_status}" -eq 1 ]] || return 1
            fi
          fi
          phase=archive
          if [[ "${reason}" == "-" ]]; then
            without_nuls="$(env LC_ALL=C tr -d '\000' < "${download}" | wc -c)" || return 1
            if (( without_nuls != size )); then
              reason="not text"
            elif command -v iconv >/dev/null 2>&1 &&
                 ! env LC_ALL=C iconv -f UTF-8 -t UTF-8 "${download}" >/dev/null 2>&1; then
              # NUL-free is not enough: a binary or mis-encoded file would reach
              # the agent as mojibake. Skip the check when iconv is absent.
              reason="not text"
            elif (( SECONDS >= deadline )); then
              reason="time limit"
            elif ! mv -- "${download}" "${work}/files/${path}"; then
              reason="download failed"
            else
              lines="$(env LC_ALL=C awk 'END { print NR + 0 }' "${work}/files/${path}")" || return 1
              printf '%s\n' "${path}" >> "${members}" || return 1
              jq -cn --arg source "${source}" --arg key "${key}" --argjson filename "${filename}" \
                --arg path "${path}" --argjson size "${size}" --argjson lines "${lines}" --argjson duplicates "${duplicates}" \
                --arg created "${created}" \
                '{source: $source, key: $key, filename: $filename, path: $path,
                  size: $size, line_count: $lines, duplicates_skipped: $duplicates,
                  created: (if $created == "-" then null else $created end)}' >> "${documents}" || return 1
              total=$((total + size))
              continue
            fi
          fi
        else
          case "$?" in
            "${_JIRA_CODE_CURL_TIMED_OUT}") reason="time limit" ;;
            "${_JIRA_CODE_CURL_FILESIZE_EXCEEDED}") reason="${cap_reason}" ;;
            *) reason="download failed" ;;
          esac
        fi
      fi
      jq -cn --arg source "${source}" --arg key "${key}" --argjson filename "${filename}" --arg reason "${reason}" \
        '{source: $source, key: $key, filename: $filename, reason: $reason}' >> "${unavailable}" || return 1
    done < "${candidates}.${source}"
  done

  # Description edit times come after the downloads, so a long changelog
  # never costs a document its share of the deadline. Each side compares
  # against its own description, and a side's changelog is read only when it
  # has a staged document with a created time: with none, there is nothing to
  # compare. A failed or timed-out lookup only warns and leaves the value
  # null: it is not a lookup error, which would report good staged documents
  # as unavailable context.
  phase=changelog
  local description_updated="" parent_description_updated="" has_created
  if has_created="$(jq -s --arg source issue 'any(.[]; .source == $source and .created != null)' "${documents}")" &&
     [[ "${has_created}" == true ]] &&
     ! description_updated="$(_jira_code_description_updated "${issue_key}" "${work}/changelog.json")"; then
    description_updated=""
    _jira_code_attachment_warning "issue description changelog"
  fi
  if [[ -n "${parent_key}" ]] &&
     has_created="$(jq -s --arg source parent 'any(.[]; .source == $source and .created != null)' "${documents}")" &&
     [[ "${has_created}" == true ]] &&
     ! parent_description_updated="$(_jira_code_description_updated "${parent_key}" "${work}/changelog.json")"; then
    parent_description_updated=""
    _jira_code_attachment_warning "parent description changelog"
  fi

  phase=archive
  jq -n --arg issue_key "${issue_key}" --arg parent_key "${parent_key}" \
    --arg description_updated "${description_updated}" \
    --arg parent_description_updated "${parent_description_updated}" \
    --slurpfile documents "${documents}" --slurpfile unavailable "${unavailable}" \
    --slurpfile lookup_errors "${lookup_errors}" \
    'def nullable: if . == "" then null else . end;
     {issue_key: $issue_key, parent_key: ($parent_key | nullable),
      description_updated: ($description_updated | nullable),
      parent_description_updated: ($parent_description_updated | nullable),
      documents: $documents, unavailable: $unavailable, lookup_errors: $lookup_errors}' > "${work}/manifest.json" || return 1
  # Archive only explicit, regular files from our private tree. No directory
  # entries or host-specific AppleDouble files, even with BSD tar on macOS.
  # An empty member list intentionally produces a zero-member archive.
  TAR_OPTIONS='' COPYFILE_DISABLE=1 tar -cf "${work}/attachments.tar" -C "${work}/files" -T "${members}" || return 1

  # Metadata can also echo credentials or contain a PEM header in a filename.
  phase=credential-check
  local scan
  for scan in _jira_code_contains_credential _jira_code_contains_private_key; do
    if "${scan}" "${work}/manifest.json" "${work}/attachments.tar"; then
      return 1
    else
      [[ "$?" -eq 1 ]] || return 1
    fi
  done

  # Publish only into a parent this user owns and that is not a symlink: the
  # harness mounts this path, so a swapped parent would deliver foreign files.
  phase=publish
  local parent="${dir%/*}"
  # A shared temp root lets another local user own or symlink the staging
  # parent; the per-job leaf protects nothing if its parent is theirs.
  # The chmod below sets the mode on an existing parent too; -m with -p only
  # applies to the deepest directory it creates.
  mkdir -p -- "${parent}" || return 1
  [[ -d "${parent}" && ! -L "${parent}" && -O "${parent}" ]] || return 1
  # BSD chmod has no `--` terminator; the path is absolute and ours.
  chmod 700 "${parent}" || return 1
  mkdir -m 700 -- "${dir}" || return 1
  if ! mv -- "${work}/attachments.tar" "${work}/manifest.json" "${dir}/"; then
    rm -rf -- "${dir}"
    return 1
  fi
)

# code_stage_jira_attachments ISSUE_KEY — fetch the issue's documents and its
# immediate parent's, with each side's last description edit time, then
# publish manifest.json and attachments.tar for this
# CI job under RUNNER_TEMP; harness/code.yaml mounts both into the sandbox.
# Never fails the run: failures warn and leave no staging directory.
code_stage_jira_attachments() {
  local dir
  if ! dir=$(_jira_code_attachments_dir); then
    echo "::warning::RUNNER_TEMP or the CI job identifier is not set — no Jira attachments staged for the code agent"
  else
    _jira_code_stage_attachments "$1" "${dir}" 2>/dev/null || true
  fi
}
# END bundled: lib/jira-code-attachments.lib.sh
# shellcheck source=lib/runner-usr-owner.lib.sh
# BEGIN bundled: lib/runner-usr-owner.lib.sh
# shellcheck shell=bash
# runner-usr-owner.lib.sh — Pre-script workaround restoring root ownership of /usr.

[[ -n "${RUNNER_USR_OWNER_SH_LOADED:-}" ]] && return 0
RUNNER_USR_OWNER_SH_LOADED=1

# Covers fullsend versions whose podman install step changed the owner of /usr.
# Remove once the minimum supported fullsend version includes the fix for
# fullsend-ai/fullsend#10669.
_runner_restore_owner_of() {
  local target="$1"
  local sudo_bin="$2"
  local stat_bin="$3"
  local os_type="$4"
  local cur_euid="$5"

  [[ "${os_type}" == linux* ]] || return 0
  [[ "${GITHUB_ACTIONS:-}" == "true" ]] || return 0
  (( cur_euid != 0 )) || return 0
  [[ -d "${target}" && ! -L "${target}" ]] || return 0
  [[ -n "${stat_bin}" && -x "${stat_bin}" ]] || return 0

  local owner=""
  owner="$("${stat_bin}" -c %u -- "${target}" 2>/dev/null || true)"
  [[ "${owner}" =~ ^[0-9]+$ && "${owner}" != "0" ]] || return 0

  if [[ -z "${sudo_bin}" || ! -x "${sudo_bin}" ]] || ! "${sudo_bin}" -n true >/dev/null 2>&1; then
    printf '::warning::%s is owned by uid %s (expected root) and passwordless sudo is unavailable; run: sudo chown root:root /usr\n' "${target}" "${owner}"
    return 0
  fi

  if ! "${sudo_bin}" -n chown root:root "${target}" >/dev/null 2>&1; then
    printf '::warning::Failed to restore root ownership of %s (uid %s); run: sudo chown root:root /usr\n' "${target}" "${owner}"
    return 0
  fi

  local new_owner=""
  new_owner="$("${stat_bin}" -c %u -- "${target}" 2>/dev/null || true)"
  if [[ "${new_owner}" != "0" ]]; then
    printf '::warning::%s is still owned by uid %s after chown; run: sudo chown root:root /usr\n' "${target}" "${new_owner:-unknown}"
    return 0
  fi

  printf '::notice::%s was owned by uid %s; restored to root\n' "${target}" "${owner}"
}

runner_restore_usr_owner() {
  local sudo_bin="" stat_bin=""
  stat_bin="$(command -p -v stat 2>/dev/null || true)"
  sudo_bin="$(command -p -v sudo 2>/dev/null || true)"
  _runner_restore_owner_of /usr "${sudo_bin}" "${stat_bin}" "${OSTYPE:-}" "${EUID}"
}
# END bundled: lib/runner-usr-owner.lib.sh

JIRA_ATTACHMENT_CLEANUP_OK=1
code_clear_jira_attachments || JIRA_ATTACHMENT_CLEANUP_OK=0

: "${ISSUE_URL:?ISSUE_URL must be set}"
: "${REPO_FULL_NAME:?REPO_FULL_NAME must be set}"

# Sanitize a value for safe use in GHA workflow commands (::error::, etc.).
# Strips ANSI escapes, newlines/carriage returns, and escapes :: to prevent injection.
_gha_sanitize() {
  printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'
}

# ---------------------------------------------------------------------------
# Validate Jira issue URL
# ---------------------------------------------------------------------------
if [[ ! "${ISSUE_URL}" =~ ^https://[a-zA-Z0-9.-]+/browse/[A-Z][A-Z0-9_]*-[0-9]+$ ]]; then
  echo "::error::ISSUE_URL does not match expected Jira pattern: $(_gha_sanitize "${ISSUE_URL}")"
  exit 1
fi

JIRA_HOST="$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/]+)/.*|\1|')"
case "${JIRA_HOST}" in
  *.atlassian.net) ;;
  *)
    echo "::error::Jira host '${JIRA_HOST}' is not in the allowed host list (*.atlassian.net)"
    exit 1
    ;;
esac

# Derive JIRA_BASE_URL from the issue URL and cross-check the env var.
PARSED_BASE_URL="https://${JIRA_HOST}"
while [[ -n "${JIRA_BASE_URL:-}" && "${JIRA_BASE_URL}" == */ ]]; do
  JIRA_BASE_URL="${JIRA_BASE_URL%/}"
done
if [[ -n "${JIRA_BASE_URL:-}" ]] && [[ "${JIRA_BASE_URL}" != "${PARSED_BASE_URL}" ]]; then
  echo "::error::JIRA_BASE_URL ('$(_gha_sanitize "${JIRA_BASE_URL}")') does not match ISSUE_URL host ('${PARSED_BASE_URL}')"
  exit 1
fi
JIRA_BASE_URL="${PARSED_BASE_URL}"

runner_restore_usr_owner

# Parse issue key and project from the URL.
ISSUE_KEY="$(echo "${ISSUE_URL}" | sed -E 's|.*/browse/||')"
PROJECT_KEY="${ISSUE_KEY%-*}"

echo "::notice::🔗 Jira source: $(_gha_sanitize "${ISSUE_URL}") (project=$(_gha_sanitize "${PROJECT_KEY}"), key=$(_gha_sanitize "${ISSUE_KEY}"))"

# shellcheck source=lib/code-ops.lib.sh
# BEGIN bundled: lib/code-ops.lib.sh
# shellcheck shell=bash
# code-ops.lib.sh — Forge-dispatch wrapper for code agent operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${CODE_OPS_SH_LOADED:-}" ]] && return 0
CODE_OPS_SH_LOADED=1

# Load the transient-retry helper unconditionally, before forge dispatch, so
# forge_retry_transient is defined for every forge (including callers in the
# pre-code scripts that wrap commands outside the forge-specific libs).
# shellcheck source=forge-transient-retry.lib.sh
# BEGIN bundled: lib/forge-transient-retry.lib.sh
# forge-transient-retry.lib.sh — Retry forge CLI/API calls on 5xx/timeouts.
#
# Usage:
#   forge_retry_transient cmd [args...]
#
# On success, prints the command's stdout. On failure, prints the command's
# combined output to stderr so callers (and workflow logs) can diagnose,
# and stores the same sanitized text in FORGE_RETRY_LAST_ERROR so callers
# can classify the error without capturing stderr (which would buffer
# retry notices).
# Retries only when the output looks like a transient 5xx or timeout.
#
# Environment:
#   FORGE_TRANSIENT_RETRY_ATTEMPTS   — default 3
#   FORGE_TRANSIENT_RETRY_BASE_DELAY — default 2 (seconds; doubles each retry)

# shellcheck shell=bash

[[ -n "${FORGE_TRANSIENT_RETRY_SH_LOADED:-}" ]] && return 0
FORGE_TRANSIENT_RETRY_SH_LOADED=1

# Resolve the filters this lib needs through the system default PATH, like
# post-failure-report.lib.sh's guard — diagnostics pass through these, and
# PATH may include repo-installed tools by this point in the run.
_forge_retry_system_filter() {
  local tool="$1" resolved=""
  if ! resolved="$(command -p -v "${tool}")" || [[ "${resolved}" != /* ]] || [ ! -x "${resolved}" ]; then
    printf 'ERROR: required system filter %s is unavailable in the system default PATH\n' "${tool}" >&2
    return 1
  fi
  printf '%s' "${resolved}"
}
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_FORGE_RETRY_TR="$(_forge_retry_system_filter tr)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_FORGE_RETRY_GREP="$(_forge_retry_system_filter grep)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_FORGE_RETRY_CAT="$(_forge_retry_system_filter cat)" || { return 1 2>/dev/null || exit 1; }

forge_is_transient_error() {
  local text="$1"
  local lower
  lower=$(printf '%s' "${text}" | "${_FORGE_RETRY_TR}" '[:upper:]' '[:lower:]')

  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'http[[:space:]]*5[0-9][0-9]|status([:]|[[:space:]]+code:?)[[:space:]]*5[0-9][0-9]|error:[[:space:]]*5[0-9][0-9]|\(http 5[0-9][0-9]\)'; then
    return 0
  fi
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'internal server error|service unavailable|bad gateway|gateway timeout'; then
    return 0
  fi
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'context deadline exceeded|connection reset|i/o timeout|operation timed out|timed out'; then
    return 0
  fi
  # Go net/http (gh) and curl timeout diagnostics that carry no other marker.
  # Specific phrases only: a bare "timeout" would match branch names such as
  # "agent/42-fix-webhook-timeout".
  if echo "${lower}" | "${_FORGE_RETRY_GREP}" -qE \
    'tls handshake timeout|ssl connection timeout|timeout awaiting response headers|connection timeout after|client\.timeout exceeded'; then
    return 0
  fi
  return 1
}

# Duplicate PR/MR create. GitHub CLI, GitHub GraphQL, and GitLab 409 all
# include this phrase; other 422/400 validation errors do not.
forge_is_already_exists_error() {
  local lower
  lower=$(printf '%s' "$1" | "${_FORGE_RETRY_TR}" '[:upper:]' '[:lower:]')
  "${_FORGE_RETRY_GREP}" -qE 'already exists' <<< "${lower}"
}

_forge_retry_notice() {
  local msg="$1"
  # Always stderr so success stdout (e.g. a PR URL) stays clean.
  if declare -F gha_echo >/dev/null 2>&1; then
    gha_echo warning "${msg}" >&2
  else
    echo "${msg}" >&2
  fi
}

# Sanitize captured command output before it reaches the runner log.
# Secret redaction (tokens/PEMs) comes from sanitize_failure_detail when
# post-failure-report.lib.sh is loaded. Whether or not it is, the same
# order-safe escaping runs as the final step on every path: the shared
# sanitizers delete "%0A"/"::" piecemeal, and a nested payload such as
# ":%0%0AA:error" can reassemble into a live "::error" command after one
# deletion pass. Escaping instead of deleting avoids that — "%" is escaped
# first and then "::", so no sequence of the escaped output can form "::",
# "%0A" or "%0D". ANSI escapes and other control characters are dropped
# (newline and tab kept).
_forge_retry_sanitize() {
  local text="$1"
  if declare -F sanitize_failure_detail >/dev/null 2>&1; then
    # max_lines=0 disables truncation — this is diagnostic log output, not a
    # length-limited PR comment.
    text="$(sanitize_failure_detail "${text}" 0)"
  fi
  text="$(printf '%s' "${text}" | LC_ALL=C "${_FORGE_RETRY_TR}" -d '\000-\010\013-\037\177')"
  text="${text//%/%25}"
  text="${text//::/%3A%3A}"
  printf '%s' "${text}"
}

# Run a command, retrying transient 5xx/timeout failures with exponential
# backoff (2s, 4s, 8s by default). Non-transient failures return immediately.
forge_retry_transient() {
  local max_attempts="${FORGE_TRANSIENT_RETRY_ATTEMPTS:-3}"
  local delay="${FORGE_TRANSIENT_RETRY_BASE_DELAY:-2}"
  local attempt=1
  local outfile errfile rc combined

  outfile=$(mktemp)
  errfile=$(mktemp)
  # Read by forge_create_pr after this function returns (same shell).
  # shellcheck disable=SC2034
  FORGE_RETRY_LAST_ERROR=""
  # shellcheck disable=SC2064
  trap "rm -f '${outfile}' '${errfile}'" RETURN

  while [ "${attempt}" -le "${max_attempts}" ]; do
    : >"${outfile}"
    : >"${errfile}"
    rc=0
    "$@" >"${outfile}" 2>"${errfile}" || rc=$?

    if [ "${rc}" -eq 0 ]; then
      # shellcheck disable=SC2034
      FORGE_RETRY_LAST_ERROR=""
      "${_FORGE_RETRY_CAT}" "${outfile}"
      return 0
    fi

    combined=$("${_FORGE_RETRY_CAT}" "${outfile}" "${errfile}")
    if [ "${attempt}" -lt "${max_attempts}" ] && forge_is_transient_error "${combined}"; then
      _forge_retry_notice \
        "Transient forge error (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..."
      sleep "${delay}"
      delay=$((delay * 2))
      attempt=$((attempt + 1))
      continue
    fi

    local sanitized_combined
    sanitized_combined="$(_forge_retry_sanitize "${combined}")"
    # shellcheck disable=SC2034
    FORGE_RETRY_LAST_ERROR="${sanitized_combined}"
    printf '%s' "${sanitized_combined}" >&2
    if [ -n "${sanitized_combined}" ]; then
      printf '\n' >&2
    fi
    return "${rc}"
  done

  return 1
}
# END bundled: lib/forge-transient-retry.lib.sh
# shellcheck source=forge-push-url.lib.sh
# BEGIN bundled: lib/forge-push-url.lib.sh
# shellcheck shell=bash
# forge-push-url.lib.sh — Push URL builder, per-command git auth, cred_set.

[[ -n "${FORGE_PUSH_URL_SH_LOADED:-}" ]] && return 0
FORGE_PUSH_URL_SH_LOADED=1
_GIT_NET_AUTH_KEY="" _GIT_NET_AUTH_VAL=""

_forge_push_url_build() {
  printf '%s\n' "https://${1}:${3}@${2}/${REPO_FULL_NAME}.git"
}

cred_set() {
  local _x=0
  if [[ $- == *x* ]]; then _x=1; set +x; fi
  printf -v "$1" '%s' "$2"
  if [[ -z "${_CLEAN_ROOM_ACTIVE:-}" ]]; then export "${1?}"; fi
  if (( _x && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
}

git_net_auth() {
  local _x=0 b64=""
  if [[ $- == *x* ]]; then _x=1; set +x; fi
  if [[ -z "$1" || -z "$2" || -z "${3%/}" ]]; then
    _GIT_NET_AUTH_KEY="" _GIT_NET_AUTH_VAL=""
  else
    b64="$(printf '%s:%s' "$1" "$2" | base64 | tr -d '\r\n')"
    _GIT_NET_AUTH_KEY="http.${3%/}/.extraHeader"
    _GIT_NET_AUTH_VAL="Authorization: Basic ${b64}"
  fi
  if (( _x && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
}

git_net() {
  local _x=0 _rc=0
  if [[ $- == *x* ]]; then _x=1; set +x; fi
  if [[ -n "${_GIT_NET_AUTH_KEY:-}" && -n "${_GIT_NET_AUTH_VAL:-}" ]]; then
    (
      set +x
      local c="${GIT_CONFIG_COUNT:-0}"
      [[ "${c}" =~ ^[0-9]+$ ]] || c=0
      export "GIT_CONFIG_KEY_${c}=${_GIT_NET_AUTH_KEY}" "GIT_CONFIG_VALUE_${c}=${_GIT_NET_AUTH_VAL}" "GIT_CONFIG_COUNT=$((c + 1))"
      exec git "$@"
    ) || _rc=$?
  else git "$@" || _rc=$?; fi
  if (( _x && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
  return "${_rc}"
}

_forge_set_push_auth() {
  local user="$1" origin="${2%/}" token="$3" url=""
  url="${origin}/${REPO_FULL_NAME}.git"
  git_net_auth "${user}" "${token}" "${origin}"
  git config --replace-all remote.origin.url "${url}" || return 1
  git config --get remote.origin.fetch >/dev/null 2>&1 \
    || git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*' || return 1
}

_forge_require_head_branch() {
  local branch="$1" cur=""
  cur="$(git symbolic-ref -q HEAD 2>/dev/null || true)"
  if [[ "${cur}" != "refs/heads/${branch}" ]]; then
    echo "error: HEAD is '${cur:-detached}', expected refs/heads/${branch}" >&2
    return 1
  fi
}

_forge_plain_push_branch() {
  local branch="$1" sha="" lease=""
  shift
  _forge_require_head_branch "${branch}" || return 1
  sha="$(git rev-parse HEAD)" || return 1
  if [[ "${1:-}" == "--force-with-lease" ]]; then
    lease="$(git rev-parse -q --verify "refs/remotes/origin/${branch}")" || {
      echo "error: no remote-tracking ref origin/${branch} to lease on; refusing the non-fast-forward update" >&2
      return 1
    }
    git_net push --force-with-lease="refs/heads/${branch}:${lease}" origin "${sha}:refs/heads/${branch}" || return
  else
    git_net push "$@" origin "${sha}:refs/heads/${branch}" || return
  fi
  git update-ref --no-deref "refs/remotes/origin/${branch}" "${sha}" 2>/dev/null || true
  git config "branch.${branch}.remote" origin || return 1
  git config "branch.${branch}.merge" "refs/heads/${branch}" || return 1
}
# END bundled: lib/forge-push-url.lib.sh

case "${FULLSEND_FORGE:-}" in
  github)
# BEGIN bundled: lib/github-code-ops.lib.sh
# shellcheck shell=bash
# github-code-ops.lib.sh — GitHub forge operations for code agent scripts.
#
# Bundled into pre-code.sh and post-code.sh via code-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST API.
#
# Expected globals (set by caller or forge_parse_issue_url):
#   REPO_FULL_NAME — owner/repo (e.g., "org/repo")
#   ISSUE_NUMBER   — issue number
#
# Expected env vars:
#   GH_TOKEN       — GitHub token with appropriate scopes

[[ -n "${GITHUB_CODE_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_CODE_OPS_SH_LOADED=1

# shellcheck source=forge-transient-retry.lib.sh
# (already bundled: lib/forge-transient-retry.lib.sh)
# shellcheck source=forge-push-url.lib.sh
# (already bundled: lib/forge-push-url.lib.sh)
# forge_push_branch: a plain git push, or with GITHUB_SIGNED_COMMITS=true the
# API publish that gets the commits signed by GitHub.
# shellcheck source=github-signed-push.lib.sh
# BEGIN bundled: lib/github-signed-push.lib.sh
# shellcheck shell=bash
# github-signed-push.lib.sh — Publish local commits through the GitHub Git
# Data API so GitHub signs them.
#
# The sandbox has no signing key, so a pushed commit is unsigned and a
# ruleset that requires signatures rejects it. GitHub signs the commits it
# creates for an App installation token itself, as long as the request sets
# no author, committer or signature. forge_push_branch rebuilds each commit
# origin lacks (blobs, tree, commit, ref) and moves the local branch onto
# the result. It takes this path only when GITHUB_SIGNED_COMMITS is "true";
# otherwise it is a plain `git push`.
#
# The rebuilt commit's author is therefore the App's bot user; the sandbox
# identity survives in an `Authored-by: name <email>` trailer, which
# post-fix and the fix-history-rewrite skill read.
#
# Each blob, tree and commit is one content-creating request, against
# GitHub's secondary limit of about 80 per minute and 500 per hour.
#
# Approach prototyped by Hector Martinez Lopez (@rh-hemartin) in
# fullsend-ai/agents#357.
#
# Expected globals:
#   GITHUB_SIGNED_COMMITS — "true" publishes through the API; anything else
#                    is a plain git push
#   REPO_FULL_NAME — owner/repo
#   PUSH_TOKEN     — GitHub App installation token (GH_TOKEN as fallback)
#   GIT_BOT_EMAIL  — the App bot's noreply address; only a commit it
#                    authored keeps an existing Authored-by trailer
#   FORGE_PUSHED_SHA_FILE — optional; after a successful push, receives the
#                    commit origin/BRANCH was published at, which can differ
#                    from HEAD when the local branch could not be moved
# origin must carry push credentials (forge_set_push_remote) for the final
# fetch.

[[ -n "${GITHUB_SIGNED_PUSH_SH_LOADED:-}" ]] && return 0
GITHUB_SIGNED_PUSH_SH_LOADED=1

# shellcheck source=forge-push-url.lib.sh
# (already bundled: lib/forge-push-url.lib.sh)

_SIGNED_PUSH_ZERO="0000000000000000000000000000000000000000"

# _signed_push_api METHOD PATH PAYLOAD_FILE — prints the response body. PATH
# is relative to the repository, or `graphql`. Retries rate-limit and 5xx
# responses.
_signed_push_api() {
  local method="$1" path="$2" payload="$3"
  local attempt body endpoint err rc
  err="${_SIGNED_PUSH_DIR}/stderr"
  case "${path}" in
    graphql) endpoint="graphql" ;;
    *) endpoint="repos/${REPO_FULL_NAME}/${path}" ;;
  esac
  for attempt in 1 2 3; do
    rc=0
    body="$(GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh api -X "${method}" \
      "${endpoint}" --input "${payload}" 2>"${err}")" || rc=$?
    if [ "${rc}" -eq 0 ]; then
      printf '%s' "${body}"
      return 0
    fi
    if [ "${attempt}" -eq 3 ] || ! grep -qiE 'rate limit|HTTP 5[0-9][0-9]' "${err}"; then
      break
    fi
    sleep $((attempt * 30))
  done
  cat "${err}" >&2
  # gh prints only the top-level message; errors[] names the rule or object.
  printf '%s' "${body}" \
    | jq -r 'select(.message != null) | (.errors // [])[] | .message // tojson' >&2 2>/dev/null
  return 1
}

# _signed_push_blob SHA — uploads the local blob SHA and checks that GitHub
# stored it under the same SHA.
_signed_push_blob() {
  local sha="$1" payload="${_SIGNED_PUSH_DIR}/payload" resp got
  if ! git cat-file blob "${sha}" | base64 | tr -d '\n' \
      | jq -Rs '{content: ., encoding: "base64"}' > "${payload}"; then
    echo "error: could not read blob ${sha}" >&2
    return 1
  fi
  resp="$(_signed_push_api POST git/blobs "${payload}")" || return 1
  got="$(printf '%s' "${resp}" | jq -r '.sha // empty')"
  if [ "${got}" != "${sha}" ]; then
    echo "error: GitHub stored blob ${sha} as '${got}'" >&2
    return 1
  fi
}

# _signed_push_mapped SHA — prints the SHA GitHub created for the local
# commit SHA, or SHA itself when it was not rebuilt (it is on origin).
_signed_push_mapped() {
  awk -v sha="$1" '$1 == sha { print $2; found = 1; exit } END { if (!found) print sha }' \
    "${_SIGNED_PUSH_MAP}"
}

# _signed_push_base_parent COMMIT — prints the parent whose tree differs
# from COMMIT's in the fewest paths, so a merge uploads the smaller side.
# Any parent's tree is already on GitHub (origin, or rebuilt and verified).
_signed_push_base_parent() {
  local commit="$1" parent best="" best_n="" n
  for parent in $(git rev-parse -q "${commit}^@"); do
    n="$(git diff-tree -r --no-renames --raw "${parent}" "${commit}" | wc -l | tr -d ' ')"
    if [ -z "${best}" ] || [ "${n}" -lt "${best_n}" ]; then
      best="${parent}"
      best_n="${n}"
    fi
  done
  [ -n "${best}" ] && echo "${best}"
}

# _signed_push_commit COMMIT — rebuilds COMMIT on its rebuilt parents and
# prints the SHA GitHub created.
_signed_push_commit() {
  local commit="$1"
  local entries="${_SIGNED_PUSH_DIR}/entries" payload="${_SIGNED_PUSH_DIR}/payload"
  local local_parent base_tree tree new_tree known meta path src_mode dst_mode dst_sha status
  local parent parents author keep resp sha reason
  local_parent="$(_signed_push_base_parent "${commit}")" || {
    echo "error: no commit on origin to build ${commit} on" >&2
    return 1
  }
  base_tree="$(git rev-parse "${local_parent}^{tree}")"
  tree="$(git rev-parse "${commit}^{tree}")"

  # Blobs GitHub already has: the base tree's, and this push's uploads.
  known="${_SIGNED_PUSH_DIR}/known-blobs"
  git ls-tree -r "${base_tree}" | awk '$2 == "blob" { print $3 }' > "${known}"

  # --raw -z entries: ":<src mode> <dst mode> <src sha> <dst sha> <status>\0<path>\0"
  : > "${entries}"
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r src_mode dst_mode _ dst_sha status <<< "${meta#:}"
    if [ "${status}" = "D" ]; then
      jq -nc --arg p "${path}" --arg m "${src_mode}" \
        '{path: $p, mode: $m, type: (if $m == "160000" then "commit" else "blob" end), sha: null}'
    elif [ "${dst_mode}" = "160000" ]; then
      jq -nc --arg p "${path}" --arg s "${dst_sha}" \
        '{path: $p, mode: "160000", type: "commit", sha: $s}'
    else
      if ! grep -qxF "${dst_sha}" "${known}" "${_SIGNED_PUSH_BLOBS}"; then
        _signed_push_blob "${dst_sha}" || return 1
        echo "${dst_sha}" >> "${_SIGNED_PUSH_BLOBS}"
      fi
      jq -nc --arg p "${path}" --arg m "${dst_mode}" --arg s "${dst_sha}" \
        '{path: $p, mode: $m, type: "blob", sha: $s}'
    fi >> "${entries}"
  done < <(git diff-tree -r --no-renames -z --raw "${local_parent}" "${commit}")

  if [ -s "${entries}" ]; then
    jq -sc --arg b "${base_tree}" '{base_tree: $b, tree: .}' "${entries}" > "${payload}"
    resp="$(_signed_push_api POST git/trees "${payload}")" || return 1
    new_tree="$(printf '%s' "${resp}" | jq -r '.sha // empty')"
  else
    new_tree="${base_tree}"
  fi
  if [ "${new_tree}" != "${tree}" ]; then
    echo "error: tree rebuilt for ${commit} is '${new_tree}', expected ${tree}" >&2
    return 1
  fi

  parents="$(for parent in $(git rev-parse "${commit}^@"); do
    _signed_push_mapped "${parent}"
  done | jq -Rn '[inputs]')"
  # A commit the App bot authored came back from GitHub and keeps the
  # trailer it was published with; any other commit loses every Authored-by
  # line first, so a crafted one cannot survive. interpret-trailers runs
  # outside the checkout so a repo-local trailer.*.cmd cannot run here.
  author="$(git log -1 --format='%an <%ae>' "${commit}")"
  if [[ "${author}" == *"[bot] <${GIT_BOT_EMAIL:-}>" ]]; then
    keep=1
  else
    # shellcheck disable=SC2016  # awk program, not shell expansion
    keep='tolower($0) !~ /^authored-by:/'
  fi
  git cat-file commit "${commit}" | sed '1,/^$/d' | awk "${keep}" \
    | git -C "${_SIGNED_PUSH_DIR}" interpret-trailers --no-divider \
        --if-exists doNothing --trailer "Authored-by: ${author}" \
    > "${payload}.msg" || {
    echo "error: could not read the message of ${commit}" >&2
    return 1
  }
  jq -n --rawfile m "${payload}.msg" --arg t "${tree}" --argjson p "${parents}" \
    '{message: $m, tree: $t, parents: $p}' > "${payload}"
  resp="$(_signed_push_api POST git/commits "${payload}")" || return 1
  sha="$(printf '%s' "${resp}" | jq -r '.sha // empty')"
  if [ -z "${sha}" ]; then
    echo "error: no sha in the commit response" >&2
    return 1
  fi
  if [ "$(printf '%s' "${resp}" | jq -r '.verification.verified')" != "true" ]; then
    reason="$(printf '%s' "${resp}" | jq -r '.verification.reason // "unknown"')"
    # An App installation token always gets a signature; a PAT (eval
    # harness, local runs) never does.
    if [ "${PUSH_TOKEN_SOURCE:-}" = "github-app" ]; then
      echo "error: GitHub did not sign ${sha} (${reason})" >&2
      return 1
    fi
    echo "warning: GitHub did not sign ${sha} (${reason})" >&2
  fi
  echo "${sha}"
}

# _signed_push_repo_id — prints the GraphQL node id of REPO_FULL_NAME.
_signed_push_repo_id() {
  local payload="${_SIGNED_PUSH_DIR}/payload" resp id
  jq -n --arg o "${REPO_FULL_NAME%%/*}" --arg n "${REPO_FULL_NAME#*/}" \
    '{query: "query($o: String!, $n: String!) { repository(owner: $o, name: $n) { id } }",
      variables: {o: $o, n: $n}}' > "${payload}"
  resp="$(_signed_push_api POST graphql "${payload}")" || return 1
  id="$(printf '%s' "${resp}" | jq -r '.data.repository.id // empty')"
  if [ -z "${id}" ]; then
    echo "error: no repository id in the response for ${REPO_FULL_NAME}" >&2
    return 1
  fi
  echo "${id}"
}

# _forge_record_pushed SHA — writes SHA to FORGE_PUSHED_SHA_FILE when set.
_forge_record_pushed() {
  [ -z "${FORGE_PUSHED_SHA_FILE:-}" ] || printf '%s\n' "$1" > "${FORGE_PUSHED_SHA_FILE}"
}

# _signed_push_update_ref BRANCH BEFORE AFTER FORCE — moves refs/heads/BRANCH
# from BEFORE (all zeros: create) to AFTER. updateRefs applies it only while
# the ref is still at BEFORE, the compare-and-swap --force-with-lease needs,
# and without FORCE only as a fast-forward. A retried request that had
# already been applied leaves the ref at AFTER, which counts as success.
_signed_push_update_ref() {
  local branch="$1" before="$2" after="$3" force="$4"
  local payload="${_SIGNED_PUSH_DIR}/payload" repo_id current
  repo_id="$(_signed_push_repo_id)" || return 1
  jq -n --arg r "${repo_id}" --arg n "refs/heads/${branch}" \
    --arg b "${before}" --arg a "${after}" --argjson f "${force}" \
    '{query: "mutation($r: ID!, $u: [RefUpdate!]!) { updateRefs(input: {repositoryId: $r, refUpdates: $u}) { clientMutationId } }",
      variables: {r: $r, u: [{name: $n, beforeOid: $b, afterOid: $a, force: $f}]}}' > "${payload}"
  if _signed_push_api POST graphql "${payload}" > /dev/null; then
    return 0
  fi
  current="$(git_net ls-remote --heads origin "refs/heads/${branch}")" || return 1
  current="${current%%[[:space:]]*}"
  current="${current:-${_SIGNED_PUSH_ZERO}}"
  if [ "${current}" = "${after}" ]; then
    return 0
  fi
  if [ "${current}" != "${before}" ]; then
    echo "error: origin/${branch} moved from ${before} to ${current} (non-fast-forward)" >&2
  fi
  return 1
}

# forge_push_branch BRANCH [--force-with-lease]
#
# Drop-in for `git push -u origin BRANCH`: publishes the current branch's
# commits that origin lacks through the API, updates origin/BRANCH, and
# moves the local branch and its upstream onto the commits GitHub created.
# Unless GITHUB_SIGNED_COMMITS is "true", it is that git push.
# A non-fast-forward update needs --force-with-lease and, as with git, is
# refused once origin/BRANCH differs from the remote-tracking ref.
forge_push_branch() {
  local rc=0 _SIGNED_PUSH_DIR _SIGNED_PUSH_MAP _SIGNED_PUSH_BLOBS
  if [ "${GITHUB_SIGNED_COMMITS:-false}" != "true" ]; then
    _forge_plain_push_branch "$@" || return
    _forge_record_pushed "$(git rev-parse HEAD)"
    return
  fi
  _SIGNED_PUSH_DIR="$(mktemp -d)"
  _SIGNED_PUSH_MAP="${_SIGNED_PUSH_DIR}/commits"
  _SIGNED_PUSH_BLOBS="${_SIGNED_PUSH_DIR}/blobs"
  touch "${_SIGNED_PUSH_MAP}" "${_SIGNED_PUSH_BLOBS}"
  _forge_push_branch "$@" || rc=$?
  rm -rf "${_SIGNED_PUSH_DIR}"
  return "${rc}"
}

_forge_push_branch() {
  local branch="$1" mode="${2:-}"
  local remote_sha lease tip commit commits fetched
  _forge_require_head_branch "${branch}" || return 1
  remote_sha="$(git_net ls-remote --heads origin "refs/heads/${branch}")" || {
    echo "error: could not read origin/${branch}" >&2
    return 1
  }
  remote_sha="${remote_sha%%[[:space:]]*}"
  if [ "${mode}" = "--force-with-lease" ]; then
    lease="$(git rev-parse -q --verify "refs/remotes/origin/${branch}")" || {
      echo "error: no remote-tracking ref origin/${branch} to lease on; refusing the non-fast-forward update" >&2
      return 1
    }
  elif [ -n "${remote_sha}" ] \
       && ! { git cat-file -e "${remote_sha}^{commit}" 2>/dev/null \
              && git merge-base --is-ancestor "${remote_sha}" HEAD; }; then
    # A commit this clone has never fetched cannot be an ancestor of HEAD.
    echo "error: origin/${branch} is at ${remote_sha}, not an ancestor of HEAD (non-fast-forward)" >&2
    return 1
  fi

  # Parents before children: each parent is on origin or already rebuilt.
  commits="$(git rev-list --reverse --topo-order HEAD --not --remotes=origin)" || return 1
  tip="$(git rev-parse HEAD)"
  for commit in ${commits}; do
    tip="$(_signed_push_commit "${commit}")" || return 1
    echo "Created signed commit ${tip} for ${commit}"
    echo "${commit} ${tip}" >> "${_SIGNED_PUSH_MAP}"
  done

  if [ "${mode}" = "--force-with-lease" ]; then
    _signed_push_update_ref "${branch}" "${lease}" "${tip}" true || return 1
  elif [ "${remote_sha}" = "${tip}" ]; then
    echo "Everything up-to-date"
  else
    _signed_push_update_ref "${branch}" "${remote_sha:-${_SIGNED_PUSH_ZERO}}" "${tip}" false || return 1
  fi
  _forge_record_pushed "${tip}"

  # The push is complete once the ref moved; failing to move the local
  # branch is a warning, not a failed push.
  git_net fetch -q origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" || {
    echo "warning: origin/${branch} is at ${tip} but could not be fetched; the local branch was not moved" >&2
    return 0
  }
  fetched="$(git rev-parse "refs/remotes/origin/${branch}")"
  if [ "${fetched}" != "${tip}" ]; then
    echo "warning: origin/${branch} is at ${fetched} right after the update to ${tip}; the local branch was not moved" >&2
    return 0
  fi
  git reset -q --soft "${tip}" || return 1
  # Set the upstream as `git push -u` does: --set-upstream-to refuses a
  # remote-tracking ref outside the fetch refspec, as in a single-branch
  # clone.
  git config "branch.${branch}.remote" origin || return 1
  git config "branch.${branch}.merge" "refs/heads/${branch}" || return 1
  echo "Branch ${branch} is at ${tip} on origin"
}
# END bundled: lib/github-signed-push.lib.sh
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
  local url="${1:-${ISSUE_URL:-}}" path
  if ! path=$(_github_url_path "${url}") \
    || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/issues/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected GitHub pattern: ${url}" >&2
    return 1
  fi
}

forge_parse_issue_url() {
  local url="${1:-${ISSUE_URL:-}}"
  REPO_FULL_NAME=$(_github_url_path "${url}" | sed 's|/issues/.*||')
  ISSUE_NUMBER=$(basename "${url}")
}

forge_extract_repo_from_url() {
  local url="$1"
  _github_url_path "${url}" | sed -E 's|^([^/]+/[^/]+)/issues/.*|\1|'
}

forge_extract_issue_from_url() {
  local url="$1"
  echo "${url}" | sed -E 's|.*/issues/([0-9]+)$|\1|'
}

# --- Label operations ---

forge_add_label() {
  local label="$1"
  local target="${2:-issue}"
  local number="${3:-${ISSUE_NUMBER}}"
  if [ "${target}" = "pr" ]; then
    gh api "repos/${REPO_FULL_NAME}/issues/${number}/labels" \
      -f "labels[]=${label}" --silent 2>/dev/null || \
      gha_echo warning "Failed to apply ${label} label to PR #${number}"
  else
    gh api "repos/${REPO_FULL_NAME}/issues/${number}/labels" \
      -f "labels[]=${label}" --silent 2>/dev/null || true
  fi
}

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  gh label create "${name}" --repo "${REPO_FULL_NAME}" \
    --description "${description}" --color "${color}" \
    --force 2>/dev/null || true
}

# --- Comment operations ---

forge_post_issue_comment() {
  local body="$1"
  printf '%s' "${body}" | gh issue comment "${ISSUE_NUMBER}" \
    --repo "${REPO_FULL_NAME}" --body-file -
}

forge_post_pr_comment() {
  local target_pr="$1"
  local body="$2"
  gh pr comment "${target_pr}" \
    --repo "${REPO_FULL_NAME}" \
    --body "${body}"
}

# --- PR/MR lifecycle ---

forge_list_prs_for_issue() {
  local issue_number="$1"
  local bot_login="${2:-fullsend-ai[bot]}"
  local coder_bot_login="${3:-fullsend-ai-coder[bot]}"
  local owner="${REPO_FULL_NAME%%/*}"
  local name="${REPO_FULL_NAME##*/}"
  # Use closedByPullRequestsReferences to find only PRs with closing keywords
  # (Fixes #N, Closes #N, etc.) for this issue. This avoids false positives
  # from text-search matching (e.g., #1 matching #12 in a PR title).
  #
  # GraphQL's Bot.login has no "[bot]" suffix, so strip it and check
  # __typename == "Bot" to avoid false bot matches. `gh api` lacks --arg,
  # so pipe the JSON through a standalone `jq -r --arg ...` filter.
  gh api graphql \
    -f owner="${owner}" -f name="${name}" -F number="${issue_number}" \
    -f query='
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        issue(number: $number) {
          closedByPullRequestsReferences(first: 50) {
            nodes {
              number
              url
              author { login __typename }
              state
            }
          }
        }
      }
    }' 2>/dev/null \
    | jq -r --arg bot "${bot_login%\[bot\]}" --arg coder "${coder_bot_login%\[bot\]}" '
    .data.repository.issue.closedByPullRequestsReferences.nodes
    | [.[] | select(.state == "OPEN")
           | select(.author.__typename != "Bot"
               or (.author.login != $bot
                   and .author.login != $coder))]
    | .[] | "\(.number)\t\(.author.login)\t\(.url)"
  ' 2>/dev/null || true
}

forge_list_prs_for_branch() {
  local branch="$1"
  local owner="${REPO_FULL_NAME%%/*}"
  gh pr list --repo "${REPO_FULL_NAME}" --head "${branch}" \
    --state open --json number,headRepositoryOwner \
    --jq "[.[] | select((.headRepositoryOwner.login | ascii_downcase) == (\"${owner}\" | ascii_downcase))] | .[0].number // empty" \
    2>/dev/null
}

# Single open same-repo PR for this head and base. Zero or multiple
# matches fail closed — adopting the wrong PR is worse than reporting
# failure.
_forge_resolve_existing_pr_url() {
  local head="$1"
  local base="$2"
  local owner="${REPO_FULL_NAME%%/*}"
  local json matches count url
  json=$(forge_retry_transient gh pr list \
    --repo "${REPO_FULL_NAME}" \
    --head "${head}" \
    --base "${base}" \
    --state open \
    --json number,url,headRepositoryOwner,headRefName,baseRefName) || return 1
  matches=$(printf '%s' "${json}" | jq -c \
    --arg owner "${owner}" --arg head "${head}" --arg base "${base}" \
    '[.[]
      | select((.headRepositoryOwner.login | ascii_downcase) == ($owner | ascii_downcase))
      | select(.headRefName == $head)
      | select(.baseRefName == $base)
      | .url] | unique') || return 1
  count=$(printf '%s' "${matches}" | jq 'length') || return 1
  url=$(printf '%s' "${matches}" | jq -r '.[0] // empty') || return 1
  if [ "${count}" -ne 1 ] || [ -z "${url}" ]; then
    return 1
  fi
  printf '%s\n' "${url}"
}

forge_create_pr() {
  local base="$1"
  local head="$2"
  local title="$3"
  local body="$4"
  local urlfile rc=0
  # Call retry in this shell so FORGE_RETRY_LAST_ERROR survives; $(...)
  # would run it in a subshell and drop the error text.
  urlfile=$(mktemp) || return 1
  forge_retry_transient gh pr create \
    --repo "${REPO_FULL_NAME}" \
    --head "${head}" \
    --base "${base}" \
    --title "${title}" \
    --body "${body}" >"${urlfile}" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    cat "${urlfile}"
    rm -f "${urlfile}"
    return 0
  fi
  rm -f "${urlfile}"
  if ! forge_is_already_exists_error "${FORGE_RETRY_LAST_ERROR-}"; then
    return "${rc}"
  fi
  local resolved
  if ! resolved="$(_forge_resolve_existing_pr_url "${head}" "${base}")"; then
    echo "PR already exists but could not be resolved for head '${head}' into base '${base}'" >&2
    return "${rc}"
  fi
  _forge_retry_notice "PR create reported already-exists; recovered ${resolved}"
  printf '%s\n' "${resolved}"
}

forge_get_pr_url() {
  local target_pr="$1"
  gh pr view "${target_pr}" --repo "${REPO_FULL_NAME}" \
    --json url --jq '.url' 2>/dev/null || true
}

forge_get_pr_details() {
  local target_pr="$1"
  local fields="$2"
  gh pr view "${target_pr}" --repo "${REPO_FULL_NAME}" \
    --json "${fields}" 2>/dev/null
}

forge_assign_pr() {
  local target_pr="$1"
  local assignee="$2"
  local assign_err
  assign_err="$(gh pr edit "${target_pr}" --repo "${REPO_FULL_NAME}" \
    --add-assignee "${assignee}" 2>&1)" || {
    _pr_assignee_warn "Failed to assign PR #${target_pr} to ${assignee} — continuing"
    if [[ -n "${assign_err}" ]]; then
      _pr_assignee_warn "${assign_err}"
    fi
  }
}

# --- Repository operations ---

forge_get_default_branch() {
  local token="${1:-${PUSH_TOKEN:-}}"
  GH_TOKEN="${token}" gh api "repos/${REPO_FULL_NAME}" --jq '.default_branch' 2>/dev/null || echo 'main'
}

# forge_push_remote_url — print the push URL without userinfo.
forge_push_remote_url() {
  local server
  server=$(_github_server_url) || return 1
  printf '%s\n' "${server}/${REPO_FULL_NAME}.git"
}

forge_set_push_auth() {
  local server
  server=$(_github_server_url) || return 1
  _forge_set_push_auth x-access-token "${server}" "$1"
}

forge_set_push_remote() {
  local server url
  server=$(_github_server_url) || return 1
  url="$(_forge_push_url_build x-access-token "${server#https://}" "$1")" || return 1
  git remote set-url origin "${url}"
}

forge_check_remote_branch() {
  local branch="$1"
  git_net ls-remote origin "refs/heads/${branch}" 2>/dev/null | head -1 || true
}

forge_delete_remote_branch() {
  local branch="$1"
  local _del_output
  _del_output="$(git_net push origin --delete "${branch}" 2>&1)" || {
    if declare -F print_sanitized_gha_log >/dev/null 2>&1; then
      print_sanitized_gha_log "${_del_output}"
    fi
    gha_echo warning "Failed to delete stale remote branch ${branch}"
  }
}

# --- Merge queue / auto-merge ---

forge_check_merge_queue() {
  local base_branch="$1"
  local owner="${REPO_FULL_NAME%%/*}"
  local name="${REPO_FULL_NAME##*/}"
  gh api graphql -f query="
    query { repository(owner: \"${owner}\", name: \"${name}\") {
      mergeQueue(branch: \"${base_branch}\") { id }
    }}" --jq '.data.repository.mergeQueue.id // empty' 2>/dev/null || true
}

forge_get_repo_merge_methods() {
  gh api "repos/${REPO_FULL_NAME}" \
    --jq '{s:.allow_squash_merge,m:.allow_merge_commit,r:.allow_rebase_merge}' 2>/dev/null || true
}

forge_enable_auto_merge() {
  local target_pr="$1"
  local method_flag="$2"
  local merge_output
  # shellcheck disable=SC2086
  if ! merge_output="$(gh pr merge "${target_pr}" --auto ${method_flag} \
    --repo "${REPO_FULL_NAME}" 2>&1)"; then
    print_sanitized_gha_log "${merge_output}"
    gha_echo warning "Failed to enable auto-merge on PR #${target_pr} — continuing"
  else
    print_sanitized_gha_log "${merge_output}"
  fi
}

# --- Issue operations ---

# forge_has_sub_issues — whether the GitHub issue has sub-issues (children).
# Prints a non-negative integer that is non-zero iff children exist. GitHub
# exposes an exact child count, but callers must treat the result as a
# truthy/falsy signal only — GitLab's implementation of this same contract
# can only report 0 or 1 — and must not display it as an exact count in
# shared (forge-agnostic) messages. Fail-open: prints 0 on API errors so a
# missing sub-issues field (older GHES) does not skip legitimate leaf work.
forge_has_sub_issues() {
  local issue_number="${1:-${ISSUE_NUMBER}}"
  local owner="${REPO_FULL_NAME%%/*}"
  local name="${REPO_FULL_NAME##*/}"
  local count
  count="$(gh api graphql \
    -f owner="${owner}" -f name="${name}" -F number="${issue_number}" \
    -f query='
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        issue(number: $number) {
          subIssues(first: 1) {
            totalCount
          }
        }
      }
    }' --jq '.data.repository.issue.subIssues.totalCount // 0' 2>/dev/null || true)"
  if [[ ! "${count}" =~ ^[0-9]+$ ]]; then
    echo 0
    return 0
  fi
  echo "${count}"
}

forge_get_issue_comments() {
  local raw
  if ! raw="$(gh api --paginate \
    "repos/${REPO_FULL_NAME}/issues/${ISSUE_NUMBER}/comments" 2>/dev/null)"; then
    echo '[]'
    return 0
  fi
  if [[ -z "${raw}" ]]; then
    echo '[]'
    return 0
  fi
  echo "${raw}" | jq -s 'add // []' 2>/dev/null || echo '[]'
}

forge_get_issue_details() {
  gh issue view "${ISSUE_NUMBER}" --repo "${REPO_FULL_NAME}" \
    --json assignees,author 2>/dev/null || true
}

# --- CI operations ---

forge_get_workflow_run_url() {
  local run_repo="${GITHUB_REPOSITORY:-${REPO_FULL_NAME}}"
  printf '%s/%s/actions/runs/%s' \
    "${GITHUB_SERVER_URL:-https://github.com}" \
    "${run_repo}" \
    "${GITHUB_RUN_ID:-unknown}"
}

# --- Output operations ---

forge_write_output() {
  local key="$1"
  local value="$2"
  echo "${key}=${value}" >> "${GITHUB_OUTPUT:-/dev/null}"
}

# --- Workspace operations ---

forge_get_workspace_dir() {
  echo "${GITHUB_WORKSPACE:-}"
}

forge_get_repo_dir() {
  echo "${REPO_DIR:-${GITHUB_WORKSPACE:-}/target-repo}"
}

forge_append_path() {
  local dir="$1"
  echo "${dir}" >> "${GITHUB_PATH:-/dev/null}"
}
# END bundled: lib/github-code-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-code-ops.lib.sh
# shellcheck shell=bash
# gitlab-code-ops.lib.sh — GitLab forge operations for code agent scripts.
#
# Bundled into pre-code.sh and post-code.sh via code-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected globals (set by caller or forge_parse_issue_url):
#   REPO_FULL_NAME — plain project path (e.g., "group/project")
#   REPO_ENCODED   — URL-encoded project path (e.g., "group%2Fproject")
#   ISSUE_NUMBER   — issue IID
#   GITLAB_HOST    — API host (e.g., "gitlab.com")
#
# Expected env vars:
#   ISSUE_URL      — HTML URL of the issue
#   GITLAB_TOKEN   — GitLab personal/project access token
#
# Token scopes: GITLAB_TOKEN requires minimum scopes:
#   - api (read/write issues, labels, notes, merge requests)

[[ -n "${GITLAB_CODE_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_CODE_OPS_SH_LOADED=1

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
# shellcheck source=forge-push-url.lib.sh
# (already bundled: lib/forge-push-url.lib.sh)
# shellcheck source=forge-transient-retry.lib.sh
# (already bundled: lib/forge-transient-retry.lib.sh)

if ! declare -F gha_echo >/dev/null 2>&1; then
  gha_echo() { echo "::${1}::${2:-}"; }
fi

_gitlab_code_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  if [[ -z "${GITLAB_HOST:-}" ]]; then
    echo "ERROR: GITLAB_HOST is not set — call forge_parse_issue_url first" >&2
    return 1
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  (
    set +x
    exec curl --fail --silent --show-error \
      --connect-timeout 10 --max-time 30 \
      --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
      --request "${method}" \
      "https://${GITLAB_HOST}/api/v4${endpoint}" \
      "$@"
  )
}

_gitlab_code_api_with_status() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  if [[ -z "${GITLAB_HOST:-}" ]]; then
    echo "ERROR: GITLAB_HOST is not set — call forge_parse_issue_url first" >&2
    return 1
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  local err_file
  err_file=$(mktemp)
  local raw
  raw=$(set +x; curl --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --request "${method}" \
    --write-out '\n%{http_code}' \
    "https://${GITLAB_HOST}/api/v4${endpoint}" \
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
    local _truncated
    _truncated=$(printf '%.200s' "${body}")
    echo "GitLab API error (HTTP ${http_code}): ${_truncated}" >&2
    return 1
  fi
  echo "${body}"
}

# --- URL handling ---

forge_validate_issue_url() {
  local url="${1:-${ISSUE_URL:-}}"
  if [[ ! "${url}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+/-/(issues|work_items)/[0-9]+$ ]]; then
    echo "ERROR: ISSUE_URL does not match expected GitLab pattern: $(_gha_sanitize "${url}")" >&2
    return 1
  fi
  local host
  host=$(echo "${url}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  _validate_gitlab_host "${host}" || return 1
}

forge_parse_issue_url() {
  local url="${1:-${ISSUE_URL:-}}"
  GITLAB_HOST=$(echo "${url}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  REPO_FULL_NAME=$(echo "${url}" | sed -E 's#^https://[^/]+/(.+)/-/(issues|work_items)/[0-9]+$#\1#')
  REPO_ENCODED=$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)
  ISSUE_NUMBER=$(basename "${url}")
}

forge_extract_repo_from_url() {
  local url="$1"
  echo "${url}" | sed -E 's#^https://[^/]+/(.+)/-/(issues|work_items)/[0-9]+$#\1#'
}

forge_extract_issue_from_url() {
  local url="$1"
  echo "${url}" | sed -E 's#.*/(issues|work_items)/([0-9]+)$#\2#'
}

# --- Label operations ---

forge_add_label() {
  local label="$1"
  local target="${2:-issue}"
  local number="${3:-${ISSUE_NUMBER}}"
  if [ "${target}" = "pr" ]; then
    # On GitLab, MRs use the same label update mechanism
    local mr_iid="${number}"
    _gitlab_code_api PUT "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" \
      --data-urlencode "add_labels=${label}" > /dev/null 2>/dev/null || \
      gha_echo warning "Failed to apply ${label} label to MR !${mr_iid}"
  else
    _gitlab_code_api PUT "/projects/${REPO_ENCODED}/issues/${number}" \
      --data-urlencode "add_labels=${label}" > /dev/null 2>/dev/null || true
  fi
}

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  local clean_color="${color#\#}"
  _gitlab_code_api POST "/projects/${REPO_ENCODED}/labels" \
    --data-urlencode "name=${name}" \
    --data-urlencode "description=${description}" \
    --data-urlencode "color=#${clean_color}" > /dev/null 2>/dev/null || true
}

# --- Comment operations ---

forge_post_issue_comment() {
  local body="$1"
  _gitlab_code_api POST "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes" \
    --data-urlencode "body=${body}" > /dev/null
}

forge_post_pr_comment() {
  local mr_iid="$1"
  local body="$2"
  _gitlab_code_api POST "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}/notes" \
    --data-urlencode "body=${body}" > /dev/null
}

# --- MR lifecycle ---

forge_list_prs_for_issue() {
  local issue_number="$1"
  local bot_login="${2:-}"
  local coder_bot_login="${3:-}"
  # GitLab API: search MRs referencing the issue. Best-effort — GitLab does not
  # have a direct "MRs linked to issue" endpoint. Fetch open MRs and filter for
  # closing keywords (Close, Fix, Resolve variants) targeting #<IID>. Plain
  # mentions without closing keywords are excluded to avoid false positives.
  local all_mrs="[]"
  local page=1 max_pages=10
  while [[ "${page}" -le "${max_pages}" ]]; do
    local batch
    batch=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests?state=opened&per_page=100&page=${page}" 2>/dev/null) || {
      # Fail open on API errors. Warn on stderr, not via gha_echo's stdout —
      # this function's stdout is captured as the caller's return value.
      gha_echo warning "forge_list_prs_for_issue: GitLab API failed on page ${page} — failing open (treating as no existing PRs)" >&2
      break
    }
    local count
    count=$(echo "${batch}" | jq 'length' 2>/dev/null) || break
    [[ "${count}" -eq 0 ]] && break
    all_mrs=$(echo "${all_mrs}" "${batch}" | jq -s 'add') || break
    page=$((page + 1))
  done
  # Filter for MRs with closing keywords (Closes, Fixes, Resolves, etc.)
  # targeting #<IID>. Plain mentions without closing keywords are excluded
  # to avoid false positives (e.g., "Related: #42" should not block).
  echo "${all_mrs}" | jq -r --arg issue_number "${issue_number}" \
    --arg bot1 "${bot_login}" --arg bot2 "${coder_bot_login}" '
    [.[] | select(
      ((.title // "") | test("\\b(?:close[sd]?|closing|fix(?:e[sd])?|fixing|resolve[sd]?|resolving):?\\s+(?:(?:[a-zA-Z0-9._/-]+)?#\\d+(?:\\s+and\\s+|\\s*,\\s*|\\s+))*(?:[a-zA-Z0-9._/-]+)?#" + $issue_number + "(?:$|\\W)"; "i")) or
      ((.description // "") | test("\\b(?:close[sd]?|closing|fix(?:e[sd])?|fixing|resolve[sd]?|resolving):?\\s+(?:(?:[a-zA-Z0-9._/-]+)?#\\d+(?:\\s+and\\s+|\\s*,\\s*|\\s+))*(?:[a-zA-Z0-9._/-]+)?#" + $issue_number + "(?:$|\\W)"; "i"))
    ) | select(
      ((.source_branch // "") | test("^agent/" + $issue_number + "-") | not)
    ) | select(
      (if $bot1 != "" then (.author.username // "") != $bot1 else true end) and
      (if $bot2 != "" then (.author.username // "") != $bot2 else true end) and
      (.author.username // "" | test("\\[bot\\]$") | not) and
      (.author.username // "" | test("^fullsend") | not) and
      (.author.username // "" | test("_bot$") | not)
    )] | .[] | "\(.iid)\t\(.author.username)\t\(.web_url)"
  ' 2>/dev/null || true
}

forge_list_prs_for_branch() {
  local branch="$1"
  local branch_encoded
  branch_encoded=$(printf '%s' "${branch}" | jq -sRr @uri)
  local mrs
  mrs=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests?state=opened&source_branch=${branch_encoded}" 2>/dev/null) || return 1
  # Filter to same-project MRs only (exclude fork MRs) — mirrors the GitHub
  # implementation which filters by headRepositoryOwner.
  local project_id
  project_id=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}" 2>/dev/null | jq -r '.id // empty') || true
  if [[ -z "${project_id}" ]]; then
    gha_echo warning "Could not resolve project ID for fork-MR filtering — failing closed"
    return 1
  fi
  echo "${mrs}" | jq -r --arg pid "${project_id}" \
    '[.[] | select(.source_project_id == ($pid | tonumber))] | .[0].iid // empty'
}

# Single open same-project MR for this source and target. Zero or
# multiple matches fail closed — adopting the wrong MR is worse than
# reporting failure.
_forge_resolve_existing_pr_url() {
  local head="$1"
  local base="$2"
  local head_encoded base_encoded mrs project_json project_id matches count url
  head_encoded=$(printf '%s' "${head}" | jq -sRr @uri)
  base_encoded=$(printf '%s' "${base}" | jq -sRr @uri)
  mrs=$(forge_retry_transient _gitlab_code_api_with_status GET \
    "/projects/${REPO_ENCODED}/merge_requests?state=opened&source_branch=${head_encoded}&target_branch=${base_encoded}") || return 1
  project_json=$(forge_retry_transient _gitlab_code_api_with_status GET \
    "/projects/${REPO_ENCODED}") || return 1
  project_id=$(printf '%s' "${project_json}" | jq -r '.id // empty') || return 1
  if [[ -z "${project_id}" ]]; then
    return 1
  fi
  matches=$(printf '%s' "${mrs}" | jq -c \
    --arg pid "${project_id}" --arg head "${head}" --arg base "${base}" \
    '[.[]
      | select(.source_project_id == ($pid | tonumber))
      | select(.source_branch == $head)
      | select(.target_branch == $base)
      | .web_url] | unique') || return 1
  count=$(printf '%s' "${matches}" | jq 'length') || return 1
  url=$(printf '%s' "${matches}" | jq -r '.[0] // empty') || return 1
  if [ "${count}" -ne 1 ] || [ -z "${url}" ]; then
    return 1
  fi
  printf '%s\n' "${url}"
}

forge_create_pr() {
  local base="$1"
  local head="$2"
  local title="$3"
  local body="$4"
  local responsefile rc=0
  # Call retry in this shell so FORGE_RETRY_LAST_ERROR survives; $(...)
  # would run it in a subshell and drop the error text.
  responsefile=$(mktemp) || return 1
  forge_retry_transient _gitlab_code_api_with_status POST "/projects/${REPO_ENCODED}/merge_requests" \
    --data-urlencode "source_branch=${head}" \
    --data-urlencode "target_branch=${base}" \
    --data-urlencode "title=${title}" \
    --data-urlencode "description=${body}" >"${responsefile}" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    local url
    url=$(jq -r '.web_url // empty' "${responsefile}")
    rm -f "${responsefile}"
    if [[ -z "${url}" ]]; then
      echo "GitLab API error: MR created but response missing web_url" >&2
      return 1
    fi
    echo "${url}"
    return 0
  fi
  rm -f "${responsefile}"
  if ! forge_is_already_exists_error "${FORGE_RETRY_LAST_ERROR-}"; then
    return 1
  fi
  local resolved
  if ! resolved="$(_forge_resolve_existing_pr_url "${head}" "${base}")"; then
    echo "MR already exists but could not be resolved for source '${head}' into target '${base}'" >&2
    return 1
  fi
  _forge_retry_notice "MR create reported already-exists; recovered ${resolved}"
  echo "${resolved}"
}

forge_get_pr_url() {
  local mr_iid="$1"
  local mr_json
  mr_json=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" 2>/dev/null) || {
    echo ""
    return 0
  }
  echo "${mr_json}" | jq -r '.web_url // empty' 2>/dev/null || true
}

forge_get_pr_details() {
  local mr_iid="$1"
  local _fields="$2"  # accepted for interface parity but GitLab returns all fields
  _gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" 2>/dev/null
}

forge_assign_pr() {
  local mr_iid="$1"
  local assignee="$2"
  # Resolve assignee username to user ID for GitLab
  local user_json user_id
  local assignee_encoded
  assignee_encoded=$(printf '%s' "${assignee}" | jq -sRr @uri)
  user_json=$(_gitlab_code_api GET "/users?username=${assignee_encoded}" 2>/dev/null) || {
    _pr_assignee_warn "Failed to resolve GitLab user '${assignee}' — skipping assignment"
    return 0
  }
  user_id=$(echo "${user_json}" | jq -r '.[0].id // empty' 2>/dev/null)
  if [[ -z "${user_id}" ]]; then
    _pr_assignee_warn "GitLab user '${assignee}' not found — skipping assignment"
    return 0
  fi
  if ! _gitlab_code_api PUT "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" \
    --data-urlencode "assignee_ids[]=${user_id}" > /dev/null 2>/dev/null; then
    _pr_assignee_warn "Failed to assign MR !${mr_iid} to ${assignee} — continuing"
  fi
}

# --- Repository operations ---

forge_get_default_branch() {
  local token="${1:-${GITLAB_TOKEN:-}}"
  local project_json
  project_json=$(GITLAB_TOKEN="${token}" _gitlab_code_api GET "/projects/${REPO_ENCODED}" 2>/dev/null) || {
    echo 'main'
    return 0
  }
  echo "${project_json}" | jq -r '.default_branch // "main"' 2>/dev/null || echo 'main'
}

# forge_push_remote_url — print the push URL without userinfo.
forge_push_remote_url() {
  local origin
  origin="$(_gitlab_trusted_origin)" || return 1
  printf '%s\n' "${origin}/${REPO_FULL_NAME}.git"
}

forge_set_push_auth() {
  local origin
  origin="$(_gitlab_trusted_origin)" || return 1
  _forge_set_push_auth oauth2 "${origin}" "$1"
}

forge_set_push_remote() {
  local origin url
  origin="$(_gitlab_trusted_origin)" || return 1
  url="$(_forge_push_url_build oauth2 "${origin#https://}" "$1")" || return 1
  git remote set-url origin "${url}"
}

forge_push_branch() {
  _forge_plain_push_branch "$@"
}

forge_check_remote_branch() {
  local branch="$1"
  git_net ls-remote origin "refs/heads/${branch}" 2>/dev/null | head -1 || true
}

forge_delete_remote_branch() {
  local branch="$1"
  local _del_output
  _del_output="$(git_net push origin --delete "${branch}" 2>&1)" || {
    if declare -F print_sanitized_gha_log >/dev/null 2>&1; then
      print_sanitized_gha_log "${_del_output}"
    fi
    gha_echo warning "Failed to delete stale remote branch ${branch}"
  }
}

# --- Auto-merge ---

forge_check_merge_queue() {
  # GitLab does not have a merge queue equivalent; merge trains are configured
  # per-project but have no API query like GitHub's mergeQueue.
  echo ""
}

forge_get_repo_merge_methods() {
  local project_json
  project_json=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}" 2>/dev/null) || {
    echo ""
    return 0
  }
  local method
  method=$(echo "${project_json}" | jq -r '.merge_method // "merge"' 2>/dev/null)
  # Map GitLab merge_method to the same JSON shape as GitHub for compat
  case "${method}" in
    merge) echo '{"s":false,"m":true,"r":false}' ;;
    rebase_merge) echo '{"s":false,"m":false,"r":true}' ;;
    ff)    echo '{"s":false,"m":false,"r":true}' ;;
    *)     echo '{"s":false,"m":true,"r":false}' ;;
  esac
}

forge_enable_auto_merge() {
  local mr_iid="$1"
  local _method_flag="$2"

  # Safety guard: merge_when_pipeline_succeeds merges immediately when the
  # pipeline has already passed or no pipeline exists.  Match the GitHub path's
  # BLOCKED-state guard by requiring that the MR is not immediately mergeable.
  # Retry up to 3 times — new MRs may report "none" briefly.
  local mr_json pipeline_status _am_attempt
  for _am_attempt in 1 2 3; do
    mr_json=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" 2>/dev/null) || {
      gha_echo warning "Auto-merge: could not query MR !${mr_iid} — skipping"
      return 0
    }
    pipeline_status=$(echo "${mr_json}" | jq -r '.head_pipeline.status // "none"')

    case "${pipeline_status}" in
      running|pending|created|preparing|waiting_for_resource|scheduled)
        break
        ;;
      none)
        if [ "${_am_attempt}" -lt 3 ]; then
          echo "Auto-merge: MR !${mr_iid} pipeline status is 'none' (attempt ${_am_attempt}/3) — retrying in 5s..."
          sleep 5
          continue
        fi
        gha_echo warning "Auto-merge: MR !${mr_iid} has no pipeline after 3 attempts — skipping (would merge immediately)"
        return 0
        ;;
      success)
        break
        ;;
      failed|canceled)
        gha_echo warning "Auto-merge: MR !${mr_iid} pipeline status '${pipeline_status}' — skipping"
        return 0
        ;;
      *)
        gha_echo warning "Auto-merge: MR !${mr_iid} unrecognized pipeline status '${pipeline_status}' — skipping"
        return 0
        ;;
    esac
  done

  # BLOCKED guard (parity with GitHub's mergeStateStatus check)
  local merge_status
  merge_status=$(echo "${mr_json}" | jq -r '.detailed_merge_status // .merge_status // "unknown"')
  case "${merge_status}" in
    mergeable|can_be_merged)
      gha_echo warning "Auto-merge: MR !${mr_iid} is immediately mergeable — skipping. Requires merge request approvals or pipeline checks."
      return 0
      ;;
    not_approved|ci_must_pass|ci_still_running|discussions_not_resolved|blocked_status|need_rebase)
      ;;
    checking|unchecked|preparing)
      if [ "${pipeline_status}" = "success" ]; then
        gha_echo warning "Auto-merge: MR !${mr_iid} merge status '${merge_status}' not settled but pipeline passed — skipping (could merge immediately)"
        return 0
      fi
      ;;
    *)
      gha_echo warning "Auto-merge: MR !${mr_iid} unrecognized merge status '${merge_status}' — skipping"
      return 0
      ;;
  esac

  if [ "${pipeline_status}" = "success" ]; then
    echo "Auto-merge: MR !${mr_iid} pipeline passed but MR is blocked (${merge_status}) — arming auto-merge"
  fi

  if ! _gitlab_code_api PUT "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}/merge" \
    --data-urlencode "merge_when_pipeline_succeeds=true" > /dev/null 2>/dev/null; then
    gha_echo warning "Failed to enable auto-merge on MR !${mr_iid} — continuing"
  fi
}

# --- Issue operations ---

# forge_has_sub_issues — 1 if the GitLab work item has child items, else 0.
# Uses the work-item hierarchy widget (GitLab's analogue of GitHub sub-issues).
# This only signals presence, not an exact child count (GitLab's hierarchy
# widget here exposes hasChildren, not a count) — matches the GitHub
# implementation's truthy/falsy contract; callers must not display this
# value as an exact count in shared (forge-agnostic) messages.
# Fail-open: prints 0 on API errors or older GitLab versions without the field.
forge_has_sub_issues() {
  local issue_number="${1:-${ISSUE_NUMBER}}"
  if [[ -z "${GITLAB_HOST:-}" || -z "${REPO_FULL_NAME:-}" || -z "${issue_number}" ]]; then
    echo 0
    return 0
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || {
    echo 0
    return 0
  }
  local payload
  payload="$(jq -n \
    --arg path "${REPO_FULL_NAME}" \
    --arg iid "${issue_number}" \
    --arg query 'query($path: ID!, $iid: String!) { project(fullPath: $path) { workItem(iid: $iid) { widgets { ... on WorkItemWidgetHierarchy { hasChildren } } } } }' \
    '{query: $query, variables: {path: $path, iid: $iid}}')" || {
    echo 0
    return 0
  }
  local body
  body="$(set +x; curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --header "Content-Type: application/json" \
    --data "${payload}" \
    "https://${GITLAB_HOST}/api/graphql" 2>/dev/null)" || {
    echo 0
    return 0
  }
  local count
  count="$(printf '%s' "${body}" | jq -r '[.data.project.workItem.widgets[]? | select(.hasChildren == true)] | if length > 0 then 1 else 0 end' 2>/dev/null || true)"
  if [[ ! "${count}" =~ ^[0-9]+$ ]]; then
    echo 0
    return 0
  fi
  echo "${count}"
}

forge_get_issue_comments() {
  local notes="[]"
  local page=1 max_pages=50
  while [[ "${page}" -le "${max_pages}" ]]; do
    local batch
    batch=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}/notes?per_page=100&sort=asc&page=${page}" 2>/dev/null) || break
    local count
    count=$(echo "${batch}" | jq 'length') || break
    [[ "${count}" -eq 0 ]] && break
    notes=$(echo "${notes}" "${batch}" | jq -s 'add') || break
    page=$((page + 1))
  done
  # Remap GitLab shape to match GitHub expected shape for pr-assignee.lib.sh;
  # exclude system notes (timeline events GitHub doesn't return).
  echo "${notes}" | jq '[.[] | select(.system != true) | {user: {login: .author.username}, body: .body}]' 2>/dev/null || echo '[]'
}

forge_get_issue_details() {
  local issue_json
  issue_json=$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/issues/${ISSUE_NUMBER}" 2>/dev/null) || {
    echo ""
    return 0
  }
  # Remap GitLab shape to match GitHub expected shape for pr-assignee.lib.sh
  echo "${issue_json}" | jq '{
    assignees: [(.assignees // [])[] | {login: .username}],
    author: {login: (.author.username // "")}
  }' 2>/dev/null || true
}

# --- CI operations ---

forge_get_workflow_run_url() {
  if [[ -n "${GITHUB_RUN_ID:-}" ]]; then
    local run_repo="${GITHUB_REPOSITORY:-${REPO_FULL_NAME}}"
    printf '%s/%s/actions/runs/%s' \
      "${GITHUB_SERVER_URL:-https://github.com}" "${run_repo}" "${GITHUB_RUN_ID}"
    return 0
  fi
  local server_url="${CI_SERVER_URL:-https://gitlab.com}"
  local project_path="${CI_PROJECT_PATH:-${REPO_FULL_NAME}}"
  local pipeline_id="${CI_PIPELINE_ID:-unknown}"
  local job_id="${CI_JOB_ID:-}"
  if [[ -n "${job_id}" ]]; then
    printf '%s/%s/-/jobs/%s' "${server_url}" "${project_path}" "${job_id}"
  else
    printf '%s/%s/-/pipelines/%s' "${server_url}" "${project_path}" "${pipeline_id}"
  fi
}

# --- Output operations ---

forge_write_output() {
  local key="$1"
  local value="$2"
  # GitLab CI uses artifacts or dotenv for output; write to GITHUB_OUTPUT
  # if available (hybrid compatibility), otherwise no-op.
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${key}=${value}" >> "${GITHUB_OUTPUT}"
  fi
}

# --- Workspace operations ---

forge_get_workspace_dir() {
  echo "${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}}"
}

forge_get_repo_dir() {
  echo "${REPO_DIR:-${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}/target-repo}}"
}

forge_append_path() {
  local dir="$1"
  if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "${dir}" >> "${GITHUB_PATH}"
  fi
  # On GitLab CI, PATH is modified directly (already done by caller)
}
# END bundled: lib/gitlab-code-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — pass --forge <github|gitlab> or set FULLSEND_FORGE" >&2
    exit 1
    ;;
esac
# END bundled: lib/code-ops.lib.sh

# ---------------------------------------------------------------------------
# Clear staged issue images
# ---------------------------------------------------------------------------
# This script replaces pre-code.sh for Jira work items, but on a GitHub target
# the harness overlay still copies the image slots under
# ${RUNNER_TEMP}/fullsend-code-images into the sandbox. A runner that reuses
# its host could hold an earlier GitHub issue run's manifest and images there;
# Jira work items have none, so remove them.
if [[ "${FULLSEND_FORGE}" == "github" && -n "${RUNNER_TEMP:-}" ]]; then
  rm -rf "${RUNNER_TEMP}/fullsend-code-images"
fi

# ---------------------------------------------------------------------------
# Existing human-PR and child-issue checks, unless bypassed
# ---------------------------------------------------------------------------
# Mirrors pre-code.src.sh for Jira-sourced runs:
#   - an open human PR/MR on the target repo whose title or body names the
#     Jira key as a whole word (this covers the "Related to <url>" line
#     post-code.sh writes) skips the run; bot PRs do not;
#   - an issue with child issues (JQL "parent = KEY", subtasks excluded,
#     so a story split into subtasks still runs) skips the run;
#     a failed child query logs a warning and proceeds (fail open);
#   - CODE_FORCE=true bypasses both checks. Unlike pre-code.src.sh there is
#     no `/fs-code --force` (fullsend ADR 0096).
# A skip writes skipped=true through prescript_output and posts one sticky
# comment on the Jira issue; a failed Jira write still skips. A missing
# forge token skips the PR check; missing Jira credentials skip the child
# check and the comment.
#
# The child check and the comment use jira-triage-ops.lib.sh: Basic auth
# when JIRA_USER_EMAIL is set (bot user), Bearer when it is not (service
# account), sent to JIRA_API_URL or else JIRA_BASE_URL (#1900, #1876).
# With client credentials, REST calls send a minted Bearer token to
# JIRA_API_URL only (#1926).
#
# The GitHub check reads the newest 500 open PRs.

# jira-triage-ops.lib.sh exits at load time without Jira credentials, so
# load it only when a token or a client credential is set. It also exits
# when both modes are set, or only one client variable. JIRA_USER_EMAIL is
# optional.
JIRA_CREDS_OK=0
# Test the credentials with xtrace off so the secret is not traced.
_jira_xtrace_was_on=0; [[ $- == *x* ]] && _jira_xtrace_was_on=1; set +x
_jira_creds_set=0
[[ -n "${JIRA_TOKEN:-}${FULLSEND_JIRA_CLIENT_ID:-}${FULLSEND_JIRA_CLIENT_SECRET:-}" ]] && _jira_creds_set=1
(( _jira_xtrace_was_on )) && set -x
unset _jira_xtrace_was_on
if (( _jira_creds_set )); then
  # The library expands token credentials during initialization. Suspend
  # tracing in the caller, before those arguments can be printed.
  _jira_load_xtrace=0; [[ $- == *x* ]] && _jira_load_xtrace=1; set +x
  # shellcheck source=lib/jira-triage-ops.lib.sh
# BEGIN bundled: lib/jira-triage-ops.lib.sh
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
# shellcheck source=issues-cli.lib.sh
# BEGIN bundled: lib/issues-cli.lib.sh
# shellcheck shell=bash
# issues-cli.lib.sh — Issue reads, duplicate search, creation, label and
# component changes through the fullsend CLI.
#
# Bundled into the triage and retro scripts. The `fullsend issues create`,
# `add-label` and `remove-label` commands check the destination against the
# effective allowed_targets policy at the point of the write: a
# connections.<name> entry or the legacy tracker.<provider> block, layered
# over config.base.yaml. The scripts do not read that policy themselves.
#
# A destination the policy or the tracker refuses exits with
# ISSUES_CLI_DENIED_RC (12). `add-label --only-if-exists` exits with
# ISSUES_CLI_SKIPPED_RC (13) when the tracker does not know the label and
# leaves the issue unchanged. Otherwise `add-label` creates a missing label,
# with --color and --description when given; an existing label's metadata
# is never changed. The component commands (`list-components`,
# `add-component`, `remove-component`) exit with ISSUES_CLI_UNSUPPORTED_RC
# (14) on a tracker without components (GitHub, GitLab) and send no
# request. `find-duplicates` exits with ISSUES_CLI_INCOMPLETE_RC (15) when it
# found no match but could not finish the search, so the absence of a match
# proves nothing. Every other failure (validation, credentials, API,
# transport) exits with status 1.
#
# Expected globals:
#   FULLSEND_TRACKER       — github, gitlab, or jira
#   ISSUES_CLI_SOURCE_REPO — GitHub/GitLab repository the run is for. The CLI
#                            always allows its source repository, which it
#                            reads from GITHUB_REPOSITORY or CI_PROJECT_PATH.
#                            Agent jobs run in the .fullsend config
#                            repository, so those name that repository; each
#                            call sets them to this value instead.
#
# Optional env vars:
#   FULLSEND_DIR           — .fullsend directory holding config.yaml
#   JIRA_TOKEN, JIRA_USER_EMAIL — Jira credentials (see jira-auth.lib.sh)

[[ -n "${ISSUES_CLI_SH_LOADED:-}" ]] && return 0
ISSUES_CLI_SH_LOADED=1

# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_DENIED_RC=12
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_SKIPPED_RC=13
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_UNSUPPORTED_RC=14
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_INCOMPLETE_RC=15

# Print the directory to pass as --fullsend-dir: FULLSEND_DIR when set,
# otherwise the config checkout in the CI workspace (the workspace itself for
# an org config repository, its .fullsend/ directory for a per-repo config).
# Prints nothing when no config is found; the CLI then allows only the source
# repository.
issues_cli_fullsend_dir() {
  if [[ -n "${FULLSEND_DIR:-}" ]]; then
    printf '%s\n' "${FULLSEND_DIR}"
    return 0
  fi
  local workspace="${GITHUB_WORKSPACE:-${CI_PROJECT_DIR:-/tmp}}" dir
  for dir in "${workspace}" "${workspace}/.fullsend"; do
    if [[ -f "${dir}/config.yaml" || -f "${dir}/config.base.yaml" ]]; then
      printf '%s\n' "${dir}"
      return 0
    fi
  done
}

# issues_cli SUBCOMMAND [ARGS...] — run `fullsend issues SUBCOMMAND` against
# FULLSEND_TRACKER and return its exit status. Tokens come from the
# environment (GH_TOKEN, GITLAB_TOKEN, or the Jira credentials), never argv.
issues_cli() {
  local subcommand="$1"
  shift
  local args=(issues "${subcommand}" --tracker "${FULLSEND_TRACKER}" "$@")
  local dir
  dir=$(issues_cli_fullsend_dir)
  if [[ -n "${dir}" ]]; then
    args+=(--fullsend-dir "${dir}")
  fi
  case "${FULLSEND_TRACKER}" in
    jira)
      jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" "${args[@]}"
      ;;
    github)
      GITHUB_REPOSITORY="${ISSUES_CLI_SOURCE_REPO:-${GITHUB_REPOSITORY:-}}" fullsend "${args[@]}"
      ;;
    gitlab)
      CI_PROJECT_PATH="${ISSUES_CLI_SOURCE_REPO:-${CI_PROJECT_PATH:-}}" fullsend "${args[@]}"
      ;;
    *)
      echo "ERROR: issues_cli: unsupported tracker '${FULLSEND_TRACKER}'" >&2
      return 1
      ;;
  esac
}
# END bundled: lib/issues-cli.lib.sh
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
# END bundled: lib/jira-triage-ops.lib.sh
  (( _jira_load_xtrace )) && set -x
  unset _jira_load_xtrace
  JIRA_CREDS_OK=1
  # Project and issue number for the skip comment.
  # shellcheck disable=SC2034
  REPO="${PROJECT_KEY}"
  # shellcheck disable=SC2034
  JIRA_ISSUE_NUM="${ISSUE_KEY##*-}"
else
  echo "No Jira credentials set — skipping child-issue check, skip comment and attachment staging"
fi

SKIP_COMMENT_MARKER="<!-- fullsend:pre-code-jira-skip -->"

# _jira_post_skip_comment BODY — post the skip comment through
# `fullsend issues post-comment`, which takes the Jira site and API gateway
# from tracker.jira in FULLSEND_DIR's config.yaml. Never fails: a skip must
# stay a skip when the Jira write fails.
_jira_post_skip_comment() {
  if [[ "${JIRA_CREDS_OK}" -ne 1 ]]; then
    echo "No Jira credentials set — not commenting on ${ISSUE_KEY}"
    return 0
  fi
  local skip_xtrace=0
  [[ $- == *x* ]] && skip_xtrace=1
  set +x
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    echo "::warning::Failed to post the skip comment on Jira issue ${ISSUE_KEY} — skipping the run anyway"
  elif ! printf '%s' "$1" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
      issues post-comment --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
      --project "${REPO}" --number "${JIRA_ISSUE_NUM}" \
      --marker "${SKIP_COMMENT_MARKER}" --result - > /dev/null; then
    echo "::warning::Failed to post the skip comment on Jira issue ${ISSUE_KEY} — skipping the run anyway"
  fi
  (( skip_xtrace )) && set -x
  return 0
}

# _jira_list_human_prs KEY BOT_LOGIN CODER_BOT_LOGIN — print one
# "number<TAB>author<TAB>url" line per open human PR/MR on the target repo
# whose title or body contains KEY as a whole word (PROJ-12 does not match
# PROJ-123). Fails open: an API error prints a warning and no lines.
_jira_list_human_prs() {
  local key="$1"
  local bot="${2%\[bot\]}"
  local coder="${3%\[bot\]}"
  local prs=""
  case "${FULLSEND_FORGE}" in
    github)
      prs="$(gh pr list --repo "${REPO_FULL_NAME}" --state open --limit 500 \
        --json number,title,body,url,author 2>/dev/null \
        | jq -c '[.[] | {number, title, body, url, author: (.author.login // ""), is_bot: (.author.is_bot // false)}]' 2>/dev/null)" \
        || prs=""
      ;;
    gitlab)
      # An external work item has no GitLab issue URL to derive the host from;
      # the MR target is the GitLab instance running this job (as post-code.sh).
      # shellcheck disable=SC2034
      GITLAB_HOST="${CI_SERVER_HOST:-}"
      REPO_ENCODED="$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)"
      local all_mrs="[]" page=1 batch count
      while [[ "${page}" -le 10 ]]; do
        batch="$(_gitlab_code_api GET "/projects/${REPO_ENCODED}/merge_requests?state=opened&per_page=100&page=${page}" 2>/dev/null)" \
          || { all_mrs=""; break; }
        count="$(printf '%s' "${batch}" | jq 'length' 2>/dev/null)" || { all_mrs=""; break; }
        [[ "${count}" -eq 0 ]] && break
        all_mrs="$(printf '%s\n%s' "${all_mrs}" "${batch}" | jq -s 'add')" || { all_mrs=""; break; }
        page=$((page + 1))
      done
      # Same bot-username patterns as forge_list_prs_for_issue on GitLab.
      if [[ -n "${all_mrs}" ]]; then
        prs="$(printf '%s' "${all_mrs}" | jq -c '[.[]
          | {number: .iid, title, body: .description, url: .web_url, author: (.author.username // "")}
          | select((.author | test("\\[bot\\]$|^fullsend|_bot$")) | not)]' 2>/dev/null)" || prs=""
      fi
      ;;
  esac
  if [[ -z "${prs}" ]]; then
    echo "::warning::Could not list open PRs on $(_gha_sanitize "${REPO_FULL_NAME}") — failing open (treating as no existing PRs)" >&2
    return 0
  fi
  # Case-insensitive, so "fix/proj-42-..." matches PROJ-42. Any bot author
  # is dropped (as pre-code.sh does), plus the app-set logins.
  printf '%s' "${prs}" | jq -r --arg key "${key}" --arg bot "${bot}" --arg coder "${coder}" '
    ("(^|[^A-Za-z0-9_])" + $key + "($|[^A-Za-z0-9_])") as $re
    | .[]
    | select(((.title // "") | test($re; "i")) or ((.body // "") | test($re; "i")))
    | select((.is_bot // false) | not)
    | select((.author | sub("^app/"; "") | sub("\\[bot\\]$"; "")) as $login
        | $login != $bot and $login != $coder)
    | "\(.number)\t\(.author)\t\(.url)"' 2>/dev/null || true
}

# _jira_child_count — print the number of children found for ISSUE_KEY
# (0 or 1: one result is enough to know the issue is a parent). Returns
# non-zero when the count cannot be read.
_jira_child_count() {
  local resp
  resp="$(set +x; _jira_api POST "/search/jql" \
    --data "$(jq -cn --arg jql "parent = ${ISSUE_KEY} AND issuetype not in subTaskIssueTypes()" '{jql: $jql, maxResults: 1, fields: ["key"]}')" 2>/dev/null)" \
    || return 1
  printf '%s' "${resp}" | jq -er '.issues | length' 2>/dev/null
}

SKIP_EXISTING_CHECKS=0
if [[ "${CODE_FORCE:-}" == "true" ]]; then
  echo "Force override — skipping existing-PR and child-issue checks"
  SKIP_EXISTING_CHECKS=1
fi

if [[ "${SKIP_EXISTING_CHECKS}" -eq 0 ]]; then
  if { [ "${FULLSEND_FORGE}" = "github" ] && [ -z "${GH_TOKEN:-}" ]; } || \
     { [ "${FULLSEND_FORGE}" = "gitlab" ] && [ -z "${GITLAB_TOKEN:-}" ]; }; then
    echo "No ${FULLSEND_FORGE} token set — skipping existing-PR check"
  else
    APP_SET="${FULLSEND_APP_SET:-fullsend-ai}"
    echo "Checking for existing open PRs that reference ${ISSUE_KEY}..."
    HUMAN_PR_LINES="$(_jira_list_human_prs "${ISSUE_KEY}" "${APP_SET}[bot]" "${APP_SET}-coder[bot]")"

    if [[ -n "${HUMAN_PR_LINES}" ]]; then
      _pr_prefix="#"
      if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
        _pr_prefix="!"
      fi
      FIRST_PR_NUM="$(printf '%s\n' "${HUMAN_PR_LINES}" | head -1 | cut -f1)"
      FIRST_PR_AUTHOR="$(printf '%s\n' "${HUMAN_PR_LINES}" | head -1 | cut -f2)"
      echo "::notice::Found existing human PR ${_pr_prefix}${FIRST_PR_NUM} by @${FIRST_PR_AUTHOR}"

      PR_LIST_MD=""
      while IFS=$'\t' read -r _pr_num _pr_author pr_url; do
        PR_LIST_MD="${PR_LIST_MD}
- ${pr_url}"
      done <<< "${HUMAN_PR_LINES}"

      _jira_post_skip_comment "An open pull request already addresses ${ISSUE_KEY} — skipping automated implementation.
${PR_LIST_MD}

To run the code agent anyway, close every pull request listed above, then add the \`fs:code:ready\` label again. If the label is still on the issue, remove it first."

      echo "Skipping code agent — existing PR(s) found for ${ISSUE_KEY}"
      code_clear_jira_attachments || true
      prescript_output "skipped" "true"
      prescript_output "reason" "open PR ${_pr_prefix}${FIRST_PR_NUM} by @${FIRST_PR_AUTHOR} already addresses ${ISSUE_KEY}"
      exit 0
    fi
    echo "No existing human PRs found"
  fi

  if [[ "${JIRA_CREDS_OK}" -eq 1 ]]; then
    echo "Checking for child issues of ${ISSUE_KEY}..."
    if ! CHILD_COUNT="$(_jira_child_count)" || [[ ! "${CHILD_COUNT}" =~ ^[0-9]+$ ]]; then
      echo "::warning::Could not read child issues of ${ISSUE_KEY} — proceeding with code agent"
    elif [[ "${CHILD_COUNT}" -gt 0 ]]; then
      echo "::notice::${ISSUE_KEY} has child issue(s) — skipping code agent"

      _jira_post_skip_comment "${ISSUE_KEY} has child issues — skipping automated implementation.

The code agent implements leaf work items. Add the \`fs:code:ready\` label to the child issues instead. If a child already has it, remove it first."

      code_clear_jira_attachments || true
      prescript_output "skipped" "true"
      prescript_output "reason" "${ISSUE_KEY} has child issue(s); implement the child issues instead"
      exit 0
    else
      echo "No child issues found"
    fi
  fi
fi

if [[ "${JIRA_ATTACHMENT_CLEANUP_OK}" -eq 0 ]]; then
  # The mounts are static optional host_files: if a previous handoff cannot be
  # cleared, anything left at the per-job path is copied into the sandbox and
  # the manifest's issue_key check accepts a same-issue stale or planted file.
  # Refusing to continue is the only way to guarantee the mounts stay empty.
  echo "::error::Previous Jira attachment handoff could not be cleared; refusing to create the sandbox with a stale manifest and archive still mounted"
  exit 1
fi

if [[ "${JIRA_CREDS_OK}" -eq 1 ]]; then
  code_stage_jira_attachments "${ISSUE_KEY}"
fi

# Resolve the trusted CLI before repository-controlled tool installation or
# the ~/.local/bin PATH prepend. The optional write happens only at the end.
_JIRA_STARTED_FULLSEND_BIN="$(command -v fullsend 2>/dev/null || true)"

# ---------------------------------------------------------------------------
# Auto-detect and install pre-commit tool dependencies
# ---------------------------------------------------------------------------
# This section is shared with the forge pre-script — the target repo is
# the same regardless of whether the source issue is Jira or a forge.

TARGET_REPO="$(forge_get_repo_dir)"
RESOLVE_SCRIPT="${SCRIPT_DIR}/resolve-precommit-tools.py"
INSTALL_SCRIPT="${SCRIPT_DIR}/install-precommit-tools.sh"

WORKSPACE_DIR="$(forge_get_workspace_dir)"
if [ ! -f "${RESOLVE_SCRIPT}" ] || [ ! -f "${INSTALL_SCRIPT}" ]; then
  if [ -n "${WORKSPACE_DIR}" ]; then
    for _ws_candidate in "${WORKSPACE_DIR}/scripts" "${WORKSPACE_DIR}/.fullsend/scripts"; do
      if [ -f "${_ws_candidate}/resolve-precommit-tools.py" ] \
         && [ -f "${_ws_candidate}/install-precommit-tools.sh" ]; then
        RESOLVE_SCRIPT="${_ws_candidate}/resolve-precommit-tools.py"
        INSTALL_SCRIPT="${_ws_candidate}/install-precommit-tools.sh"
        break
      fi
    done
  fi
fi

if [ -f "${TARGET_REPO}/.pre-commit-config.yaml" ] \
   && { [ ! -f "${RESOLVE_SCRIPT}" ] || [ ! -f "${INSTALL_SCRIPT}" ]; }; then
  echo "::warning::Pre-commit tool auto-install skipped: companion scripts not found"
  echo "::warning::Expected ${RESOLVE_SCRIPT} and ${INSTALL_SCRIPT}"
  echo "::warning::Pre-commit hooks requiring system tools (e.g. lychee) may fail"
fi

if [ -f "${TARGET_REPO}/.pre-commit-config.yaml" ] \
   && [ -f "${RESOLVE_SCRIPT}" ] \
   && [ -f "${INSTALL_SCRIPT}" ]; then
  echo "Resolving pre-commit tool dependencies..."
  MANIFEST="$(mktemp)"
  LOCAL_REG="$(mktemp)"
  RESOLVE_ARGS=("${TARGET_REPO}")
  DEFAULT_BR="$(git -C "${TARGET_REPO}" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||')" || DEFAULT_BR=""
  if [ -n "${DEFAULT_BR}" ] \
     && git -C "${TARGET_REPO}" show "origin/${DEFAULT_BR}:.pre-commit-tools.yaml" > "${LOCAL_REG}" 2>/dev/null; then
    RESOLVE_ARGS+=("--local-registry" "${LOCAL_REG}")
  fi
  if python3 "${RESOLVE_SCRIPT}" "${RESOLVE_ARGS[@]}" > "${MANIFEST}"; then
    if [ -s "${MANIFEST}" ] && jq -e '.tools | length > 0' "${MANIFEST}" >/dev/null 2>&1; then
      bash "${INSTALL_SCRIPT}" "${MANIFEST}"
    else
      echo "No additional pre-commit tools needed"
    fi
  else
    echo "::warning::Pre-commit tool resolution failed — continuing without auto-install"
  fi
  rm -f "${MANIFEST}" "${LOCAL_REG}"
fi
export PATH="${HOME}/.local/bin:${PATH}"
forge_append_path "${HOME}/.local/bin"

# Preflight accepted: this is still before sandbox creation. A later sandbox
# failure does not roll back the workflow transition. Skip/failure exits above
# never reach this optional write, including a failed dependency installer.
_jira_transition_started() {
  local transition="${CODE_JIRA_STARTED_TRANSITION:-off}"
  if [[ "${transition}" == "off" ]]; then
    return 0
  fi
  if [[ ( -n "${FULLSEND_TRACKER:-}" && "${FULLSEND_TRACKER}" != jira ) \
     || ( -n "${FULLSEND_WORK_ITEM_SOURCE:-}" && "${FULLSEND_WORK_ITEM_SOURCE}" != jira ) \
     || ( -n "${FULLSEND_WORK_ITEM_KEY:-}" && "${FULLSEND_WORK_ITEM_KEY}" != "${ISSUE_KEY}" ) \
     || ( -n "${FULLSEND_WORK_ITEM_URL:-}" && "${FULLSEND_WORK_ITEM_URL}" != "${ISSUE_URL}" ) ]]; then
    echo "::warning::Jira source identity does not match ISSUE_URL; skipping the optional started transition"
    return 0
  fi
  if [[ "${JIRA_CREDS_OK}" != 1 || -z "${FULLSEND_DIR:-}" || -z "${_JIRA_STARTED_FULLSEND_BIN}" ]]; then
    echo "::warning::Optional Jira started transition requires Jira credentials, FULLSEND_DIR and the fullsend CLI; skipping"
    return 0
  fi
  # No retry: transitions can have side effects even when the status stays
  # the same. Redact in-process before passing diagnostics to PATH utilities.
  local output line email transition_xtrace=0
  [[ $- == *x* ]] && transition_xtrace=1
  set +x
  if ! output="$(jira_auth_fullsend "${_JIRA_STARTED_FULLSEND_BIN}" "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues transition --tracker jira --fullsend-dir "${FULLSEND_DIR}" \
    --project "${PROJECT_KEY}" --number "${ISSUE_KEY##*-}" \
    --transition "${transition}" 2>&1)"; then
    if [[ -n "${JIRA_TOKEN:-}" ]]; then
      output="${output//"${JIRA_TOKEN}"/[REDACTED]}"
    fi
    if [[ -n "${_JIRA_AUTH_CLIENT_SECRET:-}" ]]; then
      output="${output//"${_JIRA_AUTH_CLIENT_SECRET}"/[REDACTED]}"
    fi
    email="$(jira_auth_email "${JIRA_USER_EMAIL:-}")"
    if [[ -n "${email}" ]]; then
      output="${output//"${email}"/[REDACTED]}"
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
      printf '%s\n' "$(_gha_sanitize "${line}")"
    done <<< "${output}"
    echo "::warning::Optional Jira started transition failed; coding will proceed. Inspect the issue before retrying"
  fi
  (( transition_xtrace )) && set -x
  return 0
}
_jira_transition_started
