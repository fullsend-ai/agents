#!/usr/bin/env bash
# shellcheck shell=bash
# review-ops.lib.sh — Forge-dispatch wrapper for review operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${REVIEW_OPS_SH_LOADED:-}" ]] && return 0
REVIEW_OPS_SH_LOADED=1

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

case "${FULLSEND_FORGE:-}" in
  github)
    source "${SCRIPT_DIR}/lib/github-review-ops.lib.sh"
    ;;
  gitlab)
    source "${SCRIPT_DIR}/lib/gitlab-review-ops.lib.sh"
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — pass --forge <github|gitlab> or set FULLSEND_FORGE" >&2
    exit 1
    ;;
esac

# Fetch resolved review threads once per stage and return rich, verified
# records for both pre-review ledger updates and post-review result checks.
# Comment bodies never leave the host: only authors and exact finding-ID
# stamps are retained in the returned records.
forge_get_human_dismissals() {
  local pr_author response trusted_reviewers
  local -a fetch_args

  pr_author="$(forge_get_pr_author)"
  if [[ -z "${pr_author}" ]]; then
    echo "::warning::Could not determine the PR author — human dismissals cannot be verified" >&2
    echo '[]'
    return 0
  fi

  case "${FULLSEND_FORGE}" in
    github)
      local org app_set
      org="${REPO%%/*}"
      app_set="${FULLSEND_APP_SET:-}"
      trusted_reviewers="$(jq -nc \
        --arg org "${org}" \
        --arg app_set "${app_set}" '
          [
            ($org + "-review"), ($org + "-review[bot]"),
            "fullsend-ai-review", "fullsend-ai-review[bot]",
            (if $app_set == "" then empty else ($app_set + "-review"), ($app_set + "-review[bot]") end)
          ] | unique
        ')"
      ;;
    gitlab)
      local review_actor
      review_actor="$(_gitlab_api GET "/user" 2>/dev/null | jq -r '.username // empty' 2>/dev/null)" || review_actor=""
      if [[ -z "${review_actor}" ]]; then
        echo "::warning::Could not determine the GitLab review bot — human dismissals cannot be verified" >&2
        echo '[]'
        return 0
      fi
      trusted_reviewers="$(jq -nc --arg actor "${review_actor}" '[$actor]')"
      ;;
  esac

  fetch_args=(fetch-review-threads --forge "${FULLSEND_FORGE}" --repo "${REPO}" --pr "${PR_NUMBER}")
  if [[ "${FULLSEND_FORGE}" == "gitlab" && -n "${CI_SERVER_URL:-}" ]]; then
    fetch_args+=(--base-url "${CI_SERVER_URL}")
  fi
  if ! response="$(GH_TOKEN="${REVIEW_TOKEN:-${GH_TOKEN:-}}" \
    GITLAB_TOKEN="${REVIEW_TOKEN:-${GITLAB_TOKEN:-}}" \
    fullsend "${fetch_args[@]}" 2>/dev/null)"; then
    echo "::warning::Failed to fetch review threads — human dismissals cannot be verified" >&2
    echo '[]'
    return 0
  fi

  if ! jq -e 'type == "object" and (.threads | type == "array") and (.truncated == false)' \
    <<< "${response}" >/dev/null 2>&1; then
    echo "::warning::Review thread fetch was invalid or truncated — human dismissals cannot be verified" >&2
    echo '[]'
    return 0
  fi

  jq -c --arg author "${pr_author}" --arg forge "${FULLSEND_FORGE}" --argjson trusted "${trusted_reviewers}" '
    [ .threads[]
      | select(type == "object")
      | select(.is_resolved == true)
      | select(.resolved_by_type == "User")
      | select(.resolved_by_role_verified == true)
      | select(.resolved_by_role | IN("write", "maintain", "admin"))
      | select((.resolved_by | ascii_downcase) != ($author | ascii_downcase))
      | select(.comments_truncated == false)
      | . as $thread
      | [ $thread.comments[]?
          | {
              author: (.author // ""),
              author_type: (.author_type // ""),
              finding_ids: [(.body // "" | scan("<!--[[:space:]]+finding:(f_[A-Za-z0-9]+)[[:space:]]+-->") | .[0])] | unique
            }
        ] as $comments
      | [ $comments[]
          | select(
              if $forge == "github" then
                (.author_type == "Bot") and
                (.author as $login | ($trusted | map(ascii_downcase) | index($login | ascii_downcase)) != null)
              else
                (.author as $login | ($trusted | map(ascii_downcase) | index($login | ascii_downcase)) != null)
              end
            )
        ] as $trusted_comments
      | select(($trusted_comments | length) > 0)
      | {
          path: $thread.path,
          line: $thread.line,
          resolved_by: $thread.resolved_by,
          resolved_by_type: $thread.resolved_by_type,
          resolved_by_role: $thread.resolved_by_role,
          resolved_by_role_verified: $thread.resolved_by_role_verified,
          comment_authors: ($comments | map({author, author_type})),
          finding_ids: ([$trusted_comments[].finding_ids[]] | unique)
        }
    ]
  ' <<< "${response}" 2>/dev/null || echo '[]'
}

# Classify one finding id against normalized threads (see the forge libs).
# Input: {complete, head_sha, threads}. Args: $id, $head (the commit this
# review evaluated), $marker (the reply idempotency marker for the current
# thread), $stale_marker (the same for an older duplicate). Output:
# {status, thread_id, url, replied, stale: [{status, thread_id, url, replied}]}
# plus threads: [{thread_id, url}] when status is "ambiguous". Only "ready"
# may be acted on, for the current thread and for each stale entry alike.
#
# The finding's threads are the ones whose first comment is a review-bot
# comment carrying exactly this id's stamp and no other. A stamp in a human
# reply never makes a thread the finding's thread.
#
# Each review run posts an open finding again, so one id can own several
# threads, one per run. The current thread is the one the latest run started:
# the single owned thread (resolved or not) whose first comment is strictly
# newer than every other owned thread's. Every other unresolved owned thread
# is an older copy and is listed in stale. When there is more than one open
# thread and no single newest one (a missing or unreadable time, or a tie),
# nothing is current or stale: the status is "ambiguous" and every open
# thread is listed so a person can decide.
_FINDING_THREAD_CLASSIFY='
  def stamps: [ scan("<!--[[:space:]]+finding:(f_[A-Za-z0-9]+)[[:space:]]+-->") | .[0] ] | unique;
  # [seconds, fraction] of the first comment time (ISO 8601, UTC), or null.
  def started_at:
    (.created_at // "") as $s
    | if ($s | type) == "string" and ($s | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$"))
      then [ ($s | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601),
             ($s | (capture("\\.(?<f>[0-9]+)Z$").f // "0") | ("0." + .) | tonumber) ]
      else null end;
  def thread_status($live):
    if (.comments_complete | not) then "incomplete"
    elif $head == "" or ($live | ascii_downcase) != ($head | ascii_downcase) then "changed-head"
    elif any(.comments[]; (.review_bot or .own) | not) then "other-comment"
    elif .can_resolve == false then "not-resolvable"
    else "ready"
    end;
  def verdict($status; $t; $m):
    {
      status: $status,
      thread_id: ($t.id // null),
      url: ($t.url // ""),
      replied: ($t != null and any($t.comments[]?; .own and (.body | contains($m))))
    };
  (.head_sha // "") as $live
  | [ (.threads // [])[] | select(any(.comments[]?; .body | stamps | index($id) != null)) ] as $cand
  | [ $cand[] | select((.comments[0].review_bot // false) and ((.comments[0].body // "") | stamps) == [$id]) ] as $owned
  | [ $owned[] | select(.resolved | not) ] as $open
  | ([ $owned[] | started_at ]) as $times
  | (if ($times | length) > 0 and all($times[]; . != null)
        and ([ $times[] | select(. == ($times | max)) ] | length) == 1
     then first($owned[] | select(started_at == ($times | max)))
     else null end) as $latest
  | if (.complete | not) then verdict("incomplete"; (if ($owned | length) == 1 then $owned[0] else null end); $marker) + {stale: []}
    elif ($cand | length) == 0 then verdict("missing"; null; $marker) + {stale: []}
    elif ($owned | length) == 0 then verdict("human-owned"; $cand[0]; $marker) + {stale: []}
    elif ($open | length) == 0 then verdict("already-resolved"; $owned[0]; $marker) + {stale: []}
    elif ($open | length) > 1 and $latest == null then
      verdict("ambiguous"; $open[0]; $marker)
      + {stale: [], threads: [ $open[] | {thread_id: .id, url: (.url // "")} ]}
    else (if $latest != null then $latest else $open[0] end) as $t
      | verdict((if $t.resolved then "already-resolved" else ($t | thread_status($live)) end); $t; $marker)
      + {stale: [ $open[] | select(.id != $t.id) | . as $s | verdict(($s | thread_status($live)); $s; $stale_marker) ]}
    end
'

# Settle one finding thread: re-read it, post the explanation once, resolve.
#
# $1 id, $2 thread id, $3 head, $4 the reply marker this thread is checked
# for, $5 the explanation body (led by that marker).
#
# The thread is re-read just before acting and left open when the PR head
# moved, anyone but the review bot commented in it (a person, or another bot
# such as the fix agent), it cannot be read completely, or the forge marks it
# not resolvable. The reply and resolve mutations are attempted and their
# responses decide the outcome. The explanation is posted first, and only
# when the thread has none with this marker yet, so a rerun at the same head
# never posts it twice; when it cannot be posted the thread stays open. A
# thread a concurrent run already resolved counts as done.
#
# Prints the outcome: resolved, already-resolved, fetch-failed, reply-failed,
# resolve-failed, or the re-read status that kept it open. resolve-failed is
# followed by a tab and the forge's sanitized reason when it gave one.
_finding_thread_settle() {
  local id="$1" thread_id="$2" head="$3" marker="$4" body="$5" fresh verdict status url reason

  if ! fresh="$(forge_fetch_finding_thread "${thread_id}")" \
      || ! jq -e 'type == "object" and has("thread")' <<< "${fresh}" >/dev/null 2>&1; then
    echo "::warning::Could not re-read a finding review thread — left open" >&2
    echo "fetch-failed"
    return 0
  fi
  verdict="$(jq -c --arg id "${id}" --arg head "${head}" --arg marker "${marker}" --arg stale_marker "${marker}" \
    '{complete: true, head_sha: .head_sha, threads: ([.thread] | map(select(. != null)))} | '"${_FINDING_THREAD_CLASSIFY}" \
    <<< "${fresh}")"
  status="$(jq -r '.status' <<< "${verdict}")"
  if [[ "${status}" != "ready" ]]; then
    echo "${status}"
    return 0
  fi
  url="$(jq -r '.thread.url // ""' <<< "${fresh}")"

  if [[ "$(jq -r '.replied' <<< "${verdict}")" != "true" ]]; then
    if ! forge_reply_finding_thread "${thread_id}" "${body}"; then
      if fresh="$(forge_fetch_finding_thread "${thread_id}")" \
          && jq -e '.thread.resolved == true' <<< "${fresh}" >/dev/null 2>&1; then
        echo "already-resolved"
      else
        echo "::warning::Could not post the explanation in a finding review thread — left open" >&2
        echo "reply-failed"
      fi
      return 0
    fi
  fi

  if reason="$(forge_resolve_finding_thread "${thread_id}")"; then
    echo "resolved"
  elif fresh="$(forge_fetch_finding_thread "${thread_id}")" \
      && jq -e '.thread.resolved == true' <<< "${fresh}" >/dev/null 2>&1; then
    echo "resolved"
  else
    echo "::warning::Could not resolve finding review thread $(_gha_sanitize "${url:-${PR_URL}}")${reason:+: $(_gha_sanitize "${reason}")} — left open" >&2
    printf 'resolve-failed\t%s\n' "${reason//$'\t'/ }"
  fi
}

# Resolve the review threads of prior findings this review settled, and the
# older duplicate threads of prior findings it carries.
#
# $1 — JSON array of {id, rationale, evidence}: prior ids whose effective
#      ledger status is resolved_by_change (rationale and evidence given, and
#      the id not reported again).
# $2 — the head SHA the review evaluated.
# $3 — JSON array of prior ids this review keeps open (effective status open
#      or reclassified). Optional; defaults to none.
#
# A settled id's current thread (see _FINDING_THREAD_CLASSIFY) gets the
# explanation of the fix and is resolved. For settled and open ids alike,
# each older duplicate the current thread supersedes gets an explanation
# that links the current thread, then is resolved; an open id's current
# thread stays open. Every thread goes through _finding_thread_settle.
# When an open id's newest thread is already resolved, its older open copies
# are left alone (status open-current-resolved) so the finding keeps an open
# thread. The same holds when the newest thread was open in the listing but
# is resolved or gone when re-read just before each older copy is resolved
# (status open-current-resolved; the copies not yet handled are left open),
# or cannot be re-read (status
# open-current-unreadable: the newest thread is not confirmed open).
# When the threads' history does not single out a current thread, nothing is
# resolved and each open thread is listed (status ambiguous for a settled
# id, ambiguous-open for an open one). An open id whose threads cannot be
# read completely, or not at all, is listed too (open-incomplete and
# open-fetch-failed): duplicate copies could not be ruled out. An open id
# with one readable thread is not listed: nothing about it needs a person.
#
# Prints a JSON array of {id, status, url}, plus reason when a resolve failed
# and the forge said why. A duplicate's status is superseded once resolved, or
# stale-<outcome> when it stays open. Forge errors are reported per thread and
# never fail the caller.
forge_reconcile_finding_threads() {
  local settled="$1" head="$2" still_open="${3:-[]}"
  local entries listing item id rationale evidence marker stale_marker verdict status url thread_id body

  entries='[]'
  # $2 is a status, optionally followed by a tab and the failure reason.
  _finding_thread_entry() {
    local entry_status="${2%%$'\t'*}" entry_reason=""
    if [[ "$2" == *$'\t'* ]]; then
      entry_reason="${2#*$'\t'}"
    fi
    entries=$(jq -c --arg id "$1" --arg status "${entry_status}" --arg url "${3:-}" --arg reason "${entry_reason}" \
      --arg pr_url "${PR_URL}" '
      . + [{id: $id, status: $status, url: (if $url == "" then $pr_url else $url end)}
           + (if $reason == "" then {} else {reason: $reason} end)]' <<< "${entries}")
  }
  # List every open thread of an id whose current thread is unclear.
  _finding_thread_ambiguous() {
    local thread_url
    while IFS= read -r thread_url; do
      _finding_thread_entry "$1" "$2" "${thread_url}"
    done < <(jq -r '.threads[]?.url' <<< "$3")
  }
  # Resolve the older duplicates of an id's current thread. $1 id, $2 the
  # classifier verdict, $3 kind (settled or open).
  _finding_thread_supersede() {
    local sid="$1" sverdict="$2" kind="$3" stale current_url stale_id stale_url stale_body outcome
    local current_id current_fresh keep_status=""
    current_url="$(jq -r '.url' <<< "${sverdict}")"
    # An open finding's current thread must still be open right before each
    # of its older copies is resolved: the listing is a snapshot, and another
    # run or a person can resolve or delete the current thread while earlier
    # copies are being handled. Resolving a copy after that would leave the
    # finding with no open thread. So the current thread is re-read before
    # every older copy, not once for all of them. When it cannot be confirmed
    # open, that copy and the ones after it are left alone and listed.
    current_id="$(jq -r '.thread_id // empty' <<< "${sverdict}")"
    while IFS= read -r stale; do
      [[ -z "${stale}" ]] && continue
      stale_id="$(jq -r '.thread_id // empty' <<< "${stale}")"
      stale_url="$(jq -r '.url' <<< "${stale}")"
      if [[ "${kind}" == "open" && -n "${current_id}" && -z "${keep_status}" ]]; then
        if ! current_fresh="$(forge_fetch_finding_thread "${current_id}")" \
            || ! jq -e 'type == "object" and has("thread")' <<< "${current_fresh}" >/dev/null 2>&1; then
          echo "::warning::Could not re-read a finding review thread — older copies left open" >&2
          keep_status="open-current-unreadable"
        elif ! jq -e '.thread != null and .thread.resolved != true' <<< "${current_fresh}" >/dev/null 2>&1; then
          keep_status="open-current-resolved"
        fi
      fi
      if [[ -n "${keep_status}" ]]; then
        _finding_thread_entry "${sid}" "${keep_status}" "${stale_url}"
        continue
      fi
      outcome="$(jq -r '.status' <<< "${stale}")"
      if [[ "${outcome}" == "ready" && -n "${stale_id}" ]]; then
        stale_body="$(jq -rn --arg marker "${stale_marker}" --arg current "${current_url}" \
          --arg sha "${head:0:12}" --arg kind "${kind}" '
          $marker + "\n"
          + "**Resolved by the review agent:** this is an older copy of a finding that a newer review thread also carries"
          + (if $current == "" then "." else ": " + $current end) + "\n\n"
          + (if $kind == "settled"
             then "A later review found this finding fixed at commit " + $sha + "; the newer thread explains why.\n\n"
             else "The finding is still open. Follow up in the newer thread.\n\n" end)
          + "_Resolving this duplicate. Unresolve it if you disagree._"')"
        outcome="$(_finding_thread_settle "${sid}" "${stale_id}" "${head}" "${stale_marker}" "${stale_body}")"
      fi
      if [[ "${outcome}" == "resolved" ]]; then
        _finding_thread_entry "${sid}" "superseded" "${stale_url}"
      else
        _finding_thread_entry "${sid}" "stale-${outcome}" "${stale_url}"
      fi
    done < <(jq -c '.stale[]?' <<< "${sverdict}")
  }

  if ! listing="$(forge_fetch_finding_threads)" \
      || ! jq -e 'type == "object" and (.threads | type) == "array"' <<< "${listing}" >/dev/null 2>&1; then
    echo "::warning::Could not read review threads — finding threads left open" >&2
    listing=""
  fi

  while IFS= read -r item; do
    [[ -z "${item}" ]] && continue
    id="$(jq -r '.id' <<< "${item}")"
    rationale="$(jq -r '.rationale' <<< "${item}")"
    evidence="$(jq -r '.evidence' <<< "${item}")"
    if [[ -z "${listing}" ]]; then
      _finding_thread_entry "${id}" "fetch-failed"
      continue
    fi
    marker="<!-- fullsend:review-resolve finding=${id} head=${head} -->"
    stale_marker="<!-- fullsend:review-stale finding=${id} head=${head} -->"

    verdict="$(jq -c --arg id "${id}" --arg head "${head}" --arg marker "${marker}" --arg stale_marker "${stale_marker}" \
      "${_FINDING_THREAD_CLASSIFY}" <<< "${listing}")"
    status="$(jq -r '.status' <<< "${verdict}")"
    url="$(jq -r '.url' <<< "${verdict}")"
    thread_id="$(jq -r '.thread_id // empty' <<< "${verdict}")"
    if [[ "${status}" == "ambiguous" ]]; then
      _finding_thread_ambiguous "${id}" "ambiguous" "${verdict}"
      continue
    fi
    _finding_thread_supersede "${id}" "${verdict}" "settled"
    if [[ "${status}" != "ready" ]]; then
      _finding_thread_entry "${id}" "${status}" "${url}"
      continue
    fi

    body="$(jq -rn --arg marker "${marker}" --arg id "${id}" --arg sha "${head:0:12}" \
      --arg rationale "${rationale}" --arg evidence "${evidence}" '
      # Untrusted model text: no HTML comments (a stamp or marker could be
      # forged), no finding ids, bounded length.
      # Text-removing steps run first and the "<!--" escape last, so
      # removing an id cannot join its neighbours into a new "<!--".
      def clean:
        gsub("\r\n?"; "\n")
        | gsub("\\b" + $id + "\\b"; "") | gsub("\\bf_[0-9a-f]{16}\\b"; "")
        | gsub("<!--"; "&lt;!--")
        | .[0:1500];
      $marker + "\n"
      + "**Resolved by the review agent:** a later review found this finding fixed at commit " + $sha + ".\n\n"
      + "**Why:** " + ($rationale | clean) + "\n\n"
      + "**Evidence:** " + ($evidence | clean) + "\n\n"
      + "_Resolving this thread. Unresolve it if you disagree._"')"
    _finding_thread_entry "${id}" "$(_finding_thread_settle "${id}" "${thread_id}" "${head}" "${marker}" "${body}")" "${url}"
  done < <(jq -c '.[]?' <<< "${settled}")

  local open_url open_status
  while IFS= read -r id; do
    [[ -z "${id}" ]] && continue
    if [[ -z "${listing}" ]]; then
      _finding_thread_entry "${id}" "open-fetch-failed"
      continue
    fi
    marker="<!-- fullsend:review-resolve finding=${id} head=${head} -->"
    stale_marker="<!-- fullsend:review-stale finding=${id} head=${head} -->"
    verdict="$(jq -c --arg id "${id}" --arg head "${head}" --arg marker "${marker}" --arg stale_marker "${stale_marker}" \
      "${_FINDING_THREAD_CLASSIFY}" <<< "${listing}")"
    open_status="$(jq -r '.status' <<< "${verdict}")"
    if [[ "${open_status}" == "ambiguous" ]]; then
      _finding_thread_ambiguous "${id}" "ambiguous-open" "${verdict}"
      continue
    fi
    # The listing is incomplete, so older copies of this open finding cannot
    # be ruled out: nothing is resolved, and the finding is listed.
    if jq -e '.complete | not' <<< "${listing}" >/dev/null 2>&1; then
      _finding_thread_entry "${id}" "open-incomplete" "$(jq -r '.url' <<< "${verdict}")"
      continue
    fi
    # The newest thread is already resolved while older copies are still
    # open: resolving them would close the finding's last open thread, so
    # leave them all open and list them.
    if [[ "${open_status}" == "already-resolved" ]] \
        && jq -e '(.stale | length) > 0' <<< "${verdict}" >/dev/null 2>&1; then
      while IFS= read -r open_url; do
        _finding_thread_entry "${id}" "open-current-resolved" "${open_url}"
      done < <(jq -r '.stale[]?.url' <<< "${verdict}")
      continue
    fi
    _finding_thread_supersede "${id}" "${verdict}" "open"
  done < <(jq -r '.[]? | select(type == "string")' <<< "${still_open}")

  printf '%s\n' "${entries}"
}

# Account for the finding threads an approving review leaves open.
#
# $1 — the head SHA the review evaluated.
# $2 — JSON array of thread URLs the finding-thread notice already lists
#      (resolved by this run, or left open with a reason and next step);
#      they are skipped.
#
# Every other unresolved thread whose first comment is a review-bot comment
# with one finding stamp gets a short reply saying the approval left it open
# as advisory. The reply carries a hidden marker, so a thread that already
# has one is not replied to again. A thread whose comments were not read
# completely is skipped, because a marker on a later page could not be seen
# (the same rule as thread_status). The reply is attempted and its response
# decides the outcome.
#
# Prints a JSON array of {url, status}: status is advisory when the thread
# carries the reply, reply-failed when it could not be posted. Fails when the
# threads cannot be read completely.
forge_account_open_finding_threads() {
  local head="$1" listed="${2:-[]}" marker listing entries item thread_id url status body

  marker="<!-- fullsend:review-advisory -->"
  if ! listing="$(forge_fetch_finding_threads)" \
      || ! jq -e 'type == "object" and (.threads | type) == "array" and .complete == true' <<< "${listing}" >/dev/null 2>&1; then
    return 1
  fi
  jq -e 'type == "array"' <<< "${listed}" >/dev/null 2>&1 || listed='[]'
  body="$(jq -rn --arg marker "${marker}" --arg sha "${head:0:12}" '
    $marker + "\n"
    + "**Left open as advisory:** the review approved this PR"
    + (if $sha == "" then "" else " at commit " + $sha end)
    + " with this finding open. It does not block merging.\n\n"
    + "_Resolve this thread once the finding is settled._"')"

  entries='[]'
  while IFS= read -r item; do
    [[ -z "${item}" ]] && continue
    thread_id="$(jq -r '.id' <<< "${item}")"
    url="$(jq -r '.url' <<< "${item}")"
    if [[ "$(jq -r '.replied' <<< "${item}")" == "true" ]]; then
      status="advisory"
    elif forge_reply_finding_thread "${thread_id}" "${body}"; then
      status="advisory"
    else
      echo "::warning::Could not post the advisory reply in finding review thread $(_gha_sanitize "${url:-${PR_URL}}")" >&2
      status="reply-failed"
    fi
    entries="$(jq -c --arg url "${url}" --arg status "${status}" --arg pr_url "${PR_URL}" \
      '. + [{url: (if $url == "" then $pr_url else $url end), status: $status}]' <<< "${entries}")"
  done < <(jq -c --argjson listed "${listed}" --arg marker "${marker}" '
    .threads[]
    | select((.resolved | not) and (.comments[0].review_bot // false))
    | select(((.comments[0].body // "") | [ scan("<!--[[:space:]]+finding:(f_[A-Za-z0-9]+)[[:space:]]+-->") ] | length) == 1)
    | select(.comments_complete)
    | select((.url // "") | IN($listed[]) | not)
    | {id, url: (.url // ""), replied: any(.comments[]; .own and ((.body // "") | contains($marker)))}
  ' <<< "${listing}")

  printf '%s\n' "${entries}"
}
