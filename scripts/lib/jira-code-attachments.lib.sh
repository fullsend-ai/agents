#!/usr/bin/env bash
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
