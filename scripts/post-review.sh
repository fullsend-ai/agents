#!/usr/bin/env bash
# GENERATED from post-review.src.sh — DO NOT EDIT. Run: make script-build
# Post-script: post the review agent's result to the forge (GitHub/GitLab).
#
# Runs on the GitHub Actions / GitLab CI runner AFTER the sandbox is destroyed.
# CWD is runDir.
#
# This script is the sole enforcement point for protected-path checks:
# if the PR touches sensitive paths, an "approve" action is downgraded
# to "comment" so only a human can grant approval.
#
# Required environment variables:
#   REVIEW_TOKEN                      — token with pull-requests:write on the target repo
#   PR_URL                            — HTML URL of the PR/MR
#   FULLSEND_FORGE                    — "github" or "gitlab"
#   REVIEW_FINDING_SEVERITY_THRESHOLD — minimum severity for findings
#                                       (info|low|medium|high|critical);
#                                       default supplied by harness/review.yaml
#   REVIEW_PROTECTED_PATHS            — comma-separated protected path prefixes,
#                                       or empty string to opt out; required
#                                       (non-empty-or-explicitly-empty) for
#                                       approve actions; default supplied by
#                                       harness/review.yaml
#
# Optional environment variables:
#   FULLSEND_PERSONAS_FILE            — runner-written persona manifest; when
#                                       it is a valid version 1 manifest, new
#                                       findings from unstaged dimensions are
#                                       dropped
#
# Exit codes:
#   0 — review posted
#   1 — error (review not posted, fallback comment posted, or the agent
#       result's action was explicitly "failure" — even though the failure
#       notice itself was published successfully, the review did not
#       complete, so the task outcome must not report Success)
set -euo pipefail

: "${REVIEW_TOKEN:?REVIEW_TOKEN is required}"
: "${PR_URL:?PR_URL must be set}"
: "${FULLSEND_FORGE:?FULLSEND_FORGE must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/review-ops.lib.sh
# BEGIN bundled: lib/review-ops.lib.sh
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
# BEGIN bundled: lib/github-review-ops.lib.sh
# shellcheck shell=bash
# github-review-ops.lib.sh — GitHub forge operations for review scripts.
#
# Bundled into pre-review.sh and post-review.sh via review-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST API.
#
# Expected globals (set by forge_parse_pr_url):
#   REPO         — owner/repo (e.g., "org/repo")
#   PR_NUMBER    — PR number
#
# Expected env vars:
#   PR_URL       — HTML URL of the pull request
#   REVIEW_TOKEN — GitHub token with pull-requests read/write scope

[[ -n "${GITHUB_REVIEW_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_REVIEW_OPS_SH_LOADED=1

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

forge_validate_pr_url() {
  local path
  if ! path=$(_github_url_path "${PR_URL}") \
    || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/pull/[0-9]+$ ]]; then
    echo "ERROR: PR_URL does not match expected GitHub pattern: $(_gha_sanitize "${PR_URL}")" >&2
    return 1
  fi
}

forge_parse_pr_url() {
  REPO=$(_github_url_path "${PR_URL}" | sed 's|/pull/.*||')
  PR_NUMBER=$(basename "${PR_URL}")
}

# --- PR queries ---

forge_get_pr_state() {
  GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json state --jq '.state' 2>/dev/null || true
}

forge_get_pr_author() {
  GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json author --jq '.author.login' 2>/dev/null || true
}

# Fails when the labels cannot be read.
forge_get_pr_labels() {
  GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json labels --jq '.labels[].name' 2>/dev/null
}

forge_get_pr_info() {
  GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json state,isDraft 2>/dev/null || {
    jq -n '{state: "UNKNOWN", isDraft: false}'
    return
  }
}

forge_get_pr_files() {
  # Use the paginated /pulls/{n}/files REST endpoint rather than the
  # `gh pr view --json files` summary field: issue #2093 found empty
  # results correlated with recent merge-commit updates and hypothesized
  # asynchronous diff computation, but GitHub does not document that as
  # an API contract. The files endpoint reflects the computed diff more
  # directly.
  #
  # Prints each changed path once, a rename's old path included (as
  # forge_get_changed_paths_at does): the callers match these paths against
  # protected and security-sensitive prefixes, and a file moved out of such
  # a path changed it.
  local files
  if ! files=$(GH_TOKEN="${REVIEW_TOKEN}" gh api \
    "repos/${REPO}/pulls/${PR_NUMBER}/files" --paginate \
    --jq '.[] | .filename, (.previous_filename // empty)' 2>/dev/null); then
    return 1
  fi
  [[ -n "${files}" ]] && printf '%s\n' "${files}" | awk '!seen[$0]++'
}

# Succeed only when this run was dispatched by a push to the PR head: a
# pull_request or pull_request_target "synchronize" event, the trigger
# fullsend's unchanged-diff dedup also gates on. A /fs-review comment, a
# label, opened or ready events, and an unreadable payload all fail.
forge_is_push_trigger() {
  case "${GITHUB_EVENT_NAME:-}" in
    pull_request|pull_request_target) ;;
    *) return 1 ;;
  esac
  [[ -n "${GITHUB_EVENT_PATH:-}" && -r "${GITHUB_EVENT_PATH}" ]] || return 1
  [[ "$(jq -r '.action // empty' "${GITHUB_EVENT_PATH}" 2>/dev/null)" == "synchronize" ]]
}

forge_get_pr_head_sha() {
  GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json headRefOid --jq '.headRefOid' 2>/dev/null
}

# Print the PR head SHA the dispatching event carried (the commit this run was
# dispatched for), which can differ from the live head after a newer push.
forge_get_event_head_sha() {
  [[ -n "${GITHUB_EVENT_PATH:-}" && -r "${GITHUB_EVENT_PATH}" ]] || return 1
  jq -er '.pull_request.head.sha // empty' "${GITHUB_EVENT_PATH}" 2>/dev/null
}

# Print the id of the review bot's latest formal review when it is still an
# APPROVED review posted on commit $1. Fails when the latest bot review is
# anything else (dismissed, a comment, or posted on another commit) or the
# reviews cannot be read. The bot logins match the trusted reviewers of
# forge_get_human_dismissals.
forge_get_active_approval_id() {
  local sha="$1" org app_set response
  org="${REPO%%/*}"
  app_set="${FULLSEND_APP_SET:-}"
  response="$(GH_TOKEN="${REVIEW_TOKEN}" gh api --paginate --slurp \
    "repos/${REPO}/pulls/${PR_NUMBER}/reviews" 2>/dev/null)" || return 1
  jq -er --arg sha "${sha}" --arg org "${org}" --arg app_set "${app_set}" '
    [ $org + "-review[bot]", "fullsend-ai-review[bot]",
      (if $app_set == "" then empty else $app_set + "-review[bot]" end) ] as $bots
    | [ (add // [])[] | (.user.login // "") as $login
        | select($bots | index($login) != null)
        | select(.state != "PENDING") ]
    | sort_by(.submitted_at) | last
    | select(.state == "APPROVED" and .commit_id == $sha) | .id
  ' <<< "${response}" 2>/dev/null
}

# Dismiss review $1 so a skipped re-review does not leave the bot's approval
# standing on content nobody reviewed. The normal review path dismisses stale
# approvals when it posts a new review; a skip posts nothing.
forge_dismiss_review() {
  GH_TOKEN="${REVIEW_TOKEN}" gh api -X PUT \
    "repos/${REPO}/pulls/${PR_NUMBER}/reviews/$1/dismissals" \
    -f message="Dismissed: a push re-review was skipped, so this approval no longer covers the PR head. Comment /fs-review to review the new head." \
    > /dev/null 2>&1
}

# Print the paths (a rename's old path included) that commit $1 changes
# relative to its merge base with the PR's base branch, as one sorted,
# deduplicated JSON array so a path containing a newline stays one element
# and two sets compare equal only when they hold exactly the same paths. Fails
# when the comparison cannot be read or may be truncated: the compare
# endpoint lists at most 300 files, so a partial set is never returned.
forge_get_changed_paths_at() {
  local sha="$1" base response
  base="$(GH_TOKEN="${REVIEW_TOKEN}" gh pr view "${PR_NUMBER}" \
    --repo "${REPO}" --json baseRefOid --jq '.baseRefOid' 2>/dev/null)" || return 1
  [[ "${base}" =~ ^[0-9a-f]{40,64}$ ]] || return 1
  response="$(GH_TOKEN="${REVIEW_TOKEN}" gh api \
    "repos/${REPO}/compare/${base}...${sha}" 2>/dev/null)" || return 1
  jq -e '(.files | type == "array") and (.files | length) < 300' \
    <<< "${response}" > /dev/null 2>&1 || return 1
  jq -c '[.files[] | .filename, (.previous_filename // empty)] | unique' <<< "${response}"
}

# --- PR mutations ---

forge_post_review() {
  local result_file="$1"
  fullsend post-review \
    --forge github \
    --repo "${REPO}" \
    --pr "${PR_NUMBER}" \
    --token "${REVIEW_TOKEN}" \
    --result "${result_file}"
}

forge_close_pr() {
  local comment="$1"
  GH_TOKEN="${REVIEW_TOKEN}" gh pr close "${PR_NUMBER}" \
    --repo "${REPO}" \
    --comment "${comment}" || true
}

# --- Comments ---

forge_post_comment() {
  local body="$1"
  printf '%s' "${body}" | GH_TOKEN="${REVIEW_TOKEN}" gh issue comment "${PR_NUMBER}" \
    --repo "${REPO}" --body-file -
}

forge_get_recent_redispatch_comments() {
  local marker="$1"
  local window_seconds="$2"
  GH_TOKEN="${REVIEW_TOKEN}" gh api \
    "repos/${REPO}/issues/${PR_NUMBER}/comments" \
    --paginate 2>/dev/null \
    | jq -s --arg marker "${marker}" --argjson window "${window_seconds}" \
    'add // [] | [.[] | select(.body | contains($marker))
          | select(.created_at > (now - $window | strftime("%Y-%m-%dT%H:%M:%SZ")))]
     | length'
}

# Return a JSON object mapping finding ids to the review-comment URL of the
# review agent's original inline comment. This is best-effort context for
# carried blockers; the ledger itself remains metadata-only. Only comments
# authored by the current viewer are considered, so a human cannot forge a
# finding link by mentioning an id in a reply.
forge_get_finding_comment_links() {
  local owner name query cursor has_next page response page_nodes nodes_json links
  local -a gh_args

  owner="${REPO%%/*}"
  name="${REPO##*/}"
  cursor=""
  has_next="true"
  page=0
  nodes_json="[]"

  query='query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        reviewThreads(first: 100, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            comments(first: 100) {
              pageInfo { hasNextPage }
              nodes { body viewerDidAuthor url }
            }
          }
        }
      }
    }
  }'

  while [[ "${has_next}" == "true" ]]; do
    page=$((page + 1))
    if [[ "${page}" -gt 20 ]]; then
      echo "::warning::Review thread pagination hit page cap — finding links may be incomplete" >&2
      break
    fi

    gh_args=(api graphql
      -f owner="${owner}"
      -f name="${name}"
      -F number="${PR_NUMBER}"
      -f query="${query}")
    if [[ -n "${cursor}" ]]; then
      gh_args+=(-f cursor="${cursor}")
    fi

    if ! response=$(GH_TOKEN="${REVIEW_TOKEN}" gh "${gh_args[@]}" 2>/dev/null); then
      echo "::warning::Failed to fetch review threads — blocking finding links unavailable" >&2
      echo '{}'
      return 0
    fi
    if echo "${response}" | jq -e '.errors | type == "array" and length > 0' >/dev/null 2>&1; then
      echo "::warning::Review thread query returned errors — blocking finding links unavailable" >&2
      echo '{}'
      return 0
    fi

    page_nodes=$(echo "${response}" | jq -c '.data.repository.pullRequest.reviewThreads.nodes // []' 2>/dev/null) || {
      echo "::warning::Failed to parse review threads — blocking finding links unavailable" >&2
      echo '{}'
      return 0
    }
    # Merge through stdin, not argv (128 KiB single-argument limit).
    nodes_json=$(printf '%s\n%s\n' "${nodes_json}" "${page_nodes}" | jq -cs 'add' 2>/dev/null) || {
      echo "::warning::Failed to merge review thread pages — blocking finding links unavailable" >&2
      echo '{}'
      return 0
    }

    has_next=$(echo "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false' 2>/dev/null) || has_next="false"
    cursor=$(echo "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty' 2>/dev/null) || cursor=""
    if [[ "${has_next}" == "true" && -z "${cursor}" ]]; then
      echo "::warning::Review thread page missing cursor — blocking finding links may be incomplete" >&2
      break
    fi
  done

  links=$(jq -c --arg base "${PR_URL}" '
    [ .[]
      | (.comments.nodes // [])[]
      | select(.viewerDidAuthor == true)
      | . as $comment
      | (($comment.body // "") | scan("finding:(f_[A-Za-z0-9]+)") | .[0]) as $id
      | select(($id | type) == "string")
      | select(($comment.url // "") | startswith($base + "#discussion_r"))
      | select(($comment.url // "") | test("#discussion_r[0-9]+$"))
      | {id: $id, url: $comment.url}
    ]
    | reduce .[] as $match ({}; .[$match.id] //= $match.url)
  ' <<< "${nodes_json}" 2>/dev/null) || links='{}'
  jq -e 'type == "object"' <<< "${links}" >/dev/null 2>&1 || links='{}'
  printf '%s\n' "${links}"
}

# --- Review threads ---

# Select GitHub review-thread node IDs that are safe to auto-resolve.
# Reads a JSON array of reviewThreads.nodes from stdin; prints one ID per line.
#
# A thread is eligible when all of the following hold:
#   - still unresolved
#   - the thread is outdated (the diff position no longer exists)
#   - every fetched comment is outdated and authored by the viewer
#     (human / other-bot comments are left alone, even if outdated)
#   - there is at least one comment
#   - comment pagination is complete — an incomplete page might hide a
#     human comment, so skip rather than guess
# viewerCanResolve is not consulted: it is an unreliable proxy for bot
# tokens, so the resolve mutation's response decides instead.
_select_outdated_review_thread_ids() {
  jq -r '
    .[]
    | select(.id != null)
    | select(.isResolved == false)
    | select(.isOutdated == true)
    | select((.comments.pageInfo.hasNextPage // false) == false)
    | select((.comments.nodes // [] | length) > 0)
    | select(.comments.nodes // [] | all(.outdated == true))
    | select(.comments.nodes // [] | all(.viewerDidAuthor == true))
    | .id
  '
}

# Resolve still-open review threads whose only comments are outdated
# inline comments authored by this token (the review agent). Best-effort:
# fetch or mutation failures log a warning and return success so they
# cannot block posting the new review.
forge_resolve_outdated_review_threads() {
  local owner name query
  local cursor has_next page response page_nodes nodes_json ids
  local id url reason resolved failed
  local -a gh_args

  owner="${REPO%%/*}"
  name="${REPO##*/}"
  cursor=""
  has_next="true"
  page=0
  nodes_json="[]"
  resolved=0
  failed=0

  query='query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        reviewThreads(first: 100, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id
            isResolved
            isOutdated
            comments(first: 100) {
              pageInfo { hasNextPage }
              nodes {
                url
                outdated
                viewerDidAuthor
              }
            }
          }
        }
      }
    }
  }'

  while [[ "${has_next}" == "true" ]]; do
    page=$((page + 1))
    if [[ "${page}" -gt 20 ]]; then
      echo "::warning::Review thread pagination hit page cap — remaining threads skipped"
      break
    fi

    gh_args=(api graphql
      -f owner="${owner}"
      -f name="${name}"
      -F number="${PR_NUMBER}"
      -f query="${query}")
    if [[ -n "${cursor}" ]]; then
      gh_args+=(-f cursor="${cursor}")
    fi

    if ! response=$(GH_TOKEN="${REVIEW_TOKEN}" gh "${gh_args[@]}" 2>/dev/null); then
      echo "::warning::Failed to fetch review threads — skipping outdated-thread resolution"
      return 0
    fi

    if echo "${response}" | jq -e '.errors | type == "array" and length > 0' >/dev/null 2>&1; then
      echo "::warning::Review thread query returned errors — skipping outdated-thread resolution"
      return 0
    fi

    page_nodes=$(echo "${response}" | jq -c '.data.repository.pullRequest.reviewThreads.nodes // []' 2>/dev/null) || {
      echo "::warning::Failed to parse review threads — skipping outdated-thread resolution"
      return 0
    }
    # Merge through stdin, not argv (128 KiB single-argument limit).
    nodes_json=$(printf '%s\n%s\n' "${nodes_json}" "${page_nodes}" | jq -cs 'add' 2>/dev/null) || {
      echo "::warning::Failed to merge review thread pages — skipping outdated-thread resolution"
      return 0
    }

    has_next=$(echo "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false' 2>/dev/null) || has_next="false"
    cursor=$(echo "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty' 2>/dev/null) || cursor=""
    if [[ "${has_next}" == "true" && -z "${cursor}" ]]; then
      echo "::warning::Review thread page missing cursor — stopping pagination"
      break
    fi
  done

  ids=$(echo "${nodes_json}" | _select_outdated_review_thread_ids 2>/dev/null) || ids=""
  if [[ -z "${ids}" ]]; then
    return 0
  fi

  while IFS= read -r id; do
    [[ -z "${id}" ]] && continue
    if reason="$(forge_resolve_finding_thread "${id}")"; then
      resolved=$((resolved + 1))
    else
      failed=$((failed + 1))
      url=$(jq -r --arg id "${id}" 'first(.[] | select(.id == $id) | .comments.nodes[0].url // empty) // ""' \
        <<< "${nodes_json}" 2>/dev/null) || url=""
      echo "::warning::Failed to resolve review thread $(_gha_sanitize "${url:-${id}}")${reason:+: $(_gha_sanitize "${reason}")}"
      # Keep the failure so the caller can list it in the PR notice.
      OUTDATED_THREAD_FAILURES="$(jq -c --arg url "${url}" --arg reason "${reason}" \
        '. + [{url: $url, reason: $reason}]' <<< "${OUTDATED_THREAD_FAILURES:-[]}" 2>/dev/null)" \
        || OUTDATED_THREAD_FAILURES='[]'
    fi
  done <<< "${ids}"

  if [[ "${resolved}" -gt 0 ]]; then
    echo "Resolved ${resolved} outdated review-agent thread(s)"
  fi
  if [[ "${failed}" -gt 0 ]]; then
    echo "::warning::Failed to resolve ${failed} outdated review thread(s)"
  fi
  return 0
}

# --- Finding threads ---
#
# Normalized thread shape shared with gitlab-review-ops.lib.sh and read by
# forge_reconcile_finding_threads in review-ops.lib.sh:
#   {id, url, resolved, can_resolve, comments_complete, created_at,
#    comments: [{body, review_bot, own}]}
# can_resolve is GitLab-only (whether the discussion is resolvable at all).
# GitHub threads omit it: viewerCanResolve is an unreliable proxy for bot
# tokens, so the resolve mutation's response decides instead.
# review_bot: written by a trusted review-bot login (a Bot account), the same
# logins post-review trusts for stamps. own: written by this token's own Bot
# account, so a person's PAT never makes their replies count as the bot's.
# created_at: when the thread's first comment was posted (ISO 8601, UTC), so
# the review run that started each thread can be told apart.

_FINDING_THREAD_FIELDS='id isResolved
  comments(first: 100) {
    pageInfo { hasNextPage }
    nodes { url body createdAt viewerDidAuthor author { __typename login } }
  }'

# Run a jq program with norm (raw GraphQL thread -> normalized thread) in
# scope. $1 is the program; any further arguments go to jq.
_github_finding_thread_jq() {
  local program="$1"
  shift
  jq -c --arg org "${REPO%%/*}" --arg app_set "${FULLSEND_APP_SET:-}" "$@" '
    ([ ($org + "-review"), ($org + "-review[bot]"),
       "fullsend-ai-review", "fullsend-ai-review[bot]",
       (if $app_set == "" then empty else ($app_set + "-review"), ($app_set + "-review[bot]") end)
     ] | map(ascii_downcase)) as $trusted
    | def norm:
        if type != "object" or (.id | type) != "string" then null else
        {
          id,
          url: ((.comments.nodes // [])[0].url // ""),
          created_at: ((.comments.nodes // [])[0].createdAt // ""),
          resolved: (.isResolved == true),
          comments_complete: ((.comments.pageInfo.hasNextPage // false) == false),
          comments: [ (.comments.nodes // [])[] | select(type == "object")
                      | (.author.__typename // "") as $type
                      | {
                          body: (.body // ""),
                          review_bot: ($type == "Bot" and (((.author.login // "") | ascii_downcase) as $a | ($trusted | index($a)) != null)),
                          own: (.viewerDidAuthor == true and $type == "Bot")
                        } ]
        } end;
    '"${program}"
}

# Print {complete, head_sha, threads} for every review thread on the PR.
# Fails when a page cannot be read; a page cap or missing cursor reports
# complete: false instead.
forge_fetch_finding_threads() {
  local owner name query cursor has_next page response nodes_json head complete
  local -a gh_args

  owner="${REPO%%/*}"
  name="${REPO##*/}"
  cursor=""
  has_next="true"
  page=0
  nodes_json="[]"
  head=""
  complete=true

  query='query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        headRefOid
        reviewThreads(first: 100, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes { '"${_FINDING_THREAD_FIELDS}"' }
        }
      }
    }
  }'

  while [[ "${has_next}" == "true" ]]; do
    page=$((page + 1))
    if [[ "${page}" -gt 20 ]]; then
      complete=false
      break
    fi
    gh_args=(api graphql -f owner="${owner}" -f name="${name}" -F number="${PR_NUMBER}" -f query="${query}")
    if [[ -n "${cursor}" ]]; then
      gh_args+=(-f cursor="${cursor}")
    fi
    response=$(GH_TOKEN="${REVIEW_TOKEN}" gh "${gh_args[@]}" 2>/dev/null) || return 1
    jq -e '(.errors | type == "array" and length > 0) | not' <<< "${response}" >/dev/null 2>&1 || return 1
    jq -e '.data.repository.pullRequest.reviewThreads.nodes | type == "array"' <<< "${response}" >/dev/null 2>&1 || return 1
    # Merge through stdin, not argv (128 KiB single-argument limit).
    nodes_json=$({ printf '%s\n' "${nodes_json}"
      jq -c '.data.repository.pullRequest.reviewThreads.nodes' <<< "${response}"; } | jq -cs 'add') || return 1
    head=$(jq -r '.data.repository.pullRequest.headRefOid // empty' <<< "${response}")
    has_next=$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false' <<< "${response}")
    cursor=$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty' <<< "${response}")
    if [[ "${has_next}" == "true" && -z "${cursor}" ]]; then
      complete=false
      break
    fi
  done

  _github_finding_thread_jq \
    '{complete: $complete, head_sha: $head, threads: [ .[] | norm | select(. != null) ]}' \
    --arg head "${head}" --argjson complete "${complete}" <<< "${nodes_json}"
}

# Print {head_sha, thread} for one thread, re-read just before acting on it.
# thread is null when the thread no longer exists. Fails when it cannot be read.
forge_fetch_finding_thread() {
  local thread_id="$1" query response
  query='query($threadId: ID!) {
    node(id: $threadId) {
      ... on PullRequestReviewThread {
        pullRequest { headRefOid }
        '"${_FINDING_THREAD_FIELDS}"'
      }
    }
  }'
  response=$(GH_TOKEN="${REVIEW_TOKEN}" gh api graphql -f threadId="${thread_id}" -f query="${query}" 2>/dev/null) || return 1
  jq -e '(.errors | type == "array" and length > 0) | not' <<< "${response}" >/dev/null 2>&1 || return 1
  _github_finding_thread_jq \
    '.data.node as $n | {head_sha: ($n.pullRequest.headRefOid // ""), thread: ($n | norm)}' \
    <<< "${response}"
}

forge_reply_finding_thread() {
  local thread_id="$1" body="$2" response
  response=$(GH_TOKEN="${REVIEW_TOKEN}" gh api graphql \
    -f threadId="${thread_id}" \
    -f body="${body}" \
    -f query='mutation($threadId: ID!, $body: String!) {
      addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) {
        comment { id }
      }
    }' 2>/dev/null) || return 1
  jq -e '(.errors | type == "array" and length > 0) | not' <<< "${response}" >/dev/null 2>&1
}

# Print a one-line, credential-free reason for a failed gh api graphql call.
# gh exits non-zero on GraphQL errors and still prints the response, so its
# errors ("TYPE: message", such as FORBIDDEN) come first; otherwise what gh
# printed on stderr (an HTTP status or transport error). Prints nothing when
# neither has any detail. $1 the response (stdout), $2 stderr.
_github_graphql_failure_reason() {
  local reason
  reason="$(jq -r '[.errors[]? | select(type == "object" and (.message // "") != "")
      | (if (.type | type) == "string" and .type != "" then .type + ": " else "" end)
        + (.message | tostring)] | join("; ")' <<< "$1" 2>/dev/null)" || reason=""
  [[ -n "${reason}" ]] || reason="$2"
  # Control characters become spaces rather than being deleted: deleting one
  # could join the halves of a token the redaction below would then miss.
  reason="$(printf '%s' "${reason}" | LC_ALL=C tr '\000-\037\177' ' ' \
    | sed -E -e 's/[[:space:]]+/ /g' -e 's/^ //' -e 's/ $//' -e 's/^gh: //' \
      -e 's/-----BEGIN [A-Za-z ]*PRIVATE KEY( BLOCK)?-----.*/[REDACTED PRIVATE KEY]/I' \
      -e 's/gh[pousr]_[A-Za-z0-9_]{20,}/[REDACTED]/g' \
      -e 's/github_pat_[A-Za-z0-9_]+/[REDACTED]/g' \
      -e 's/glpat-[A-Za-z0-9_-]{20,}/[REDACTED]/g' \
      -e 's/(x-access-token|oauth2):[^@[:space:]]+/\1:[REDACTED]/g' \
      -e 's|(://[^/:@[:space:]]+):[^@[:space:]/]+@|\1:[REDACTED]@|g' \
      -e 's/(^|[^A-Za-z0-9_])(Bearer|Basic)[[:space:]]+[^[:space:]]+/\1\2 [REDACTED]/gI' \
      -e 's/(^|[^A-Za-z0-9_])(token)[[:space:]]+[A-Za-z0-9._-]{20,}/\1\2 [REDACTED]/gI')"
  if [[ -n "${REVIEW_TOKEN:-}" ]]; then
    reason="${reason//"${REVIEW_TOKEN}"/[REDACTED]}"
  fi
  if [[ -n "${GH_TOKEN:-}" ]]; then
    reason="${reason//"${GH_TOKEN}"/[REDACTED]}"
  fi
  if [[ "${#reason}" -gt 300 ]]; then
    reason="${reason:0:300}..."
  fi
  printf '%s' "${reason}"
}

# Resolve a review thread. The mutation response decides the outcome: on
# failure, prints the reason (see _github_graphql_failure_reason) and fails.
forge_resolve_finding_thread() {
  local thread_id="$1" response="" err_file err=""
  err_file="$(mktemp)" || return 1
  if response=$(GH_TOKEN="${REVIEW_TOKEN}" gh api graphql \
      -f threadId="${thread_id}" \
      -f query='mutation($threadId: ID!) {
        resolveReviewThread(input: {threadId: $threadId}) {
          thread { isResolved }
        }
      }' 2>"${err_file}") \
      && jq -e '(.errors | type == "array" and length > 0) | not' <<< "${response}" >/dev/null 2>&1; then
    rm -f "${err_file}"
    return 0
  fi
  err="$(cat "${err_file}")"
  rm -f "${err_file}"
  _github_graphql_failure_reason "${response}" "${err}"
  return 1
}

# --- Human dismissals ---

# --- Labels ---

forge_add_label() {
  local label="$1"
  GH_TOKEN="${REVIEW_TOKEN}" gh api "repos/${REPO}/issues/${PR_NUMBER}/labels" \
    -f "labels[]=${label}" --silent || \
    echo "::warning::Failed to add label '$(_gha_sanitize "${label}")'"
}

forge_remove_label() {
  local label="$1"
  local encoded
  encoded=$(printf '%s' "${label}" | jq -sRr @uri)
  GH_TOKEN="${REVIEW_TOKEN}" gh api "repos/${REPO}/issues/${PR_NUMBER}/labels/${encoded}" \
    -X DELETE --silent 2>/dev/null || true
}

# Succeeds when the label is gone afterwards; 404 means it was already absent.
forge_remove_label_checked() {
  local label="$1"
  local encoded err
  encoded=$(printf '%s' "${label}" | jq -sRr @uri)
  err=$(GH_TOKEN="${REVIEW_TOKEN}" gh api "repos/${REPO}/issues/${PR_NUMBER}/labels/${encoded}" \
    -X DELETE --silent 2>&1) && return 0
  [[ "${err}" == *"HTTP 404"* ]]
}

forge_remove_label_edit() {
  local label="$1"
  GH_TOKEN="${REVIEW_TOKEN}" gh pr edit "${PR_NUMBER}" --repo "${REPO}" \
    --remove-label "${label}" 2>/dev/null || true
}

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  GH_TOKEN="${REVIEW_TOKEN}" gh label create "${name}" --repo "${REPO}" \
    --description "${description}" --color "${color}" \
    --force 2>/dev/null || true
}

forge_add_label_edit() {
  local label="$1"
  GH_TOKEN="${REVIEW_TOKEN}" gh pr edit "${PR_NUMBER}" --repo "${REPO}" \
    --add-label "${label}" || true
}

forge_list_repo_labels() {
  GH_TOKEN="${REVIEW_TOKEN}" gh api "repos/${REPO}/labels" --paginate --jq '.[].name' 2>/dev/null || true
}
# END bundled: lib/github-review-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-review-ops.lib.sh
# shellcheck shell=bash
# gitlab-review-ops.lib.sh — GitLab forge operations for review scripts.
#
# Bundled into pre-review.sh and post-review.sh via review-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected globals (set by forge_parse_pr_url):
#   REPO           — plain project path (e.g., "group/project")
#   REPO_ENCODED   — URL-encoded project path (e.g., "group%2Fproject")
#   PR_NUMBER      — merge request IID
#   GITLAB_HOST    — API host (e.g., "gitlab.com")
#
# Expected env vars:
#   PR_URL         — HTML URL of the merge request
#   REVIEW_TOKEN   — GitLab personal/project access token
#
# Token scopes: REVIEW_TOKEN requires minimum scopes:
#   - api (read/write merge requests, labels, notes)
#   Prefer project access tokens scoped to the target project over
#   personal access tokens with broader access.

[[ -n "${GITLAB_REVIEW_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_REVIEW_OPS_SH_LOADED=1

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

_gitlab_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  if [[ -z "${GITLAB_HOST:-}" ]]; then
    echo "ERROR: GITLAB_HOST is not set — call forge_parse_pr_url first" >&2
    return 1
  fi
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${REVIEW_TOKEN}" \
    --request "${method}" \
    "https://${GITLAB_HOST}/api/v4${endpoint}" \
    "$@"
}

# --- URL handling ---

forge_validate_pr_url() {
  if [[ ! "${PR_URL}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+/-/merge_requests/[0-9]+$ ]]; then
    echo "ERROR: PR_URL does not match expected GitLab MR pattern: $(_gha_sanitize "${PR_URL}")" >&2
    return 1
  fi
  local host
  host=$(echo "${PR_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  _validate_gitlab_host "${host}" || return 1
}

forge_parse_pr_url() {
  # Extract host, project path, and MR IID from URL.
  # e.g., https://gitlab.com/group/subgroup/project/-/merge_requests/42
  GITLAB_HOST=$(echo "${PR_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  REPO=$(echo "${PR_URL}" | sed -E 's|^https://[^/]+/(.+)/-/merge_requests/[0-9]+$|\1|')
  REPO_ENCODED=$(printf '%s' "${REPO}" | jq -sRr @uri)
  PR_NUMBER=$(basename "${PR_URL}")
}

# --- PR queries ---

forge_get_pr_state() {
  local mr_data
  mr_data=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" 2>/dev/null) || { echo ""; return; }
  local state
  state=$(echo "${mr_data}" | jq -r '.state // empty')
  # Normalize to GitHub-style states for script compatibility
  case "${state}" in
    opened) echo "OPEN" ;;
    closed) echo "CLOSED" ;;
    merged) echo "MERGED" ;;
    locked) echo "CLOSED" ;;
    *) echo "UNKNOWN" ;;
  esac
}

forge_get_pr_author() {
  local mr_data
  mr_data=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" 2>/dev/null) || { echo ""; return; }
  echo "${mr_data}" | jq -r '.author.username // empty'
}

# Fails when the labels cannot be read.
forge_get_pr_labels() {
  local mr_data
  mr_data=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" 2>/dev/null) || return 1
  jq -r '.labels[]? // empty' <<< "${mr_data}"
}

forge_get_pr_info() {
  local mr_data
  mr_data=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" 2>/dev/null) || {
    jq -n '{state: "UNKNOWN", isDraft: false}'
    return
  }
  local state is_draft
  state=$(echo "${mr_data}" | jq -r '.state // empty')
  is_draft=$(echo "${mr_data}" | jq -r '.draft // false')
  if [[ -z "${state}" ]]; then
    jq -n '{state: "UNKNOWN", isDraft: false}'
    return
  fi
  # Normalize to GitHub-compatible JSON shape
  case "${state}" in
    opened) state="OPEN" ;;
    closed) state="CLOSED" ;;
    merged) state="MERGED" ;;
    locked) state="CLOSED" ;;
  esac
  jq -n --arg state "${state}" --argjson isDraft "${is_draft}" \
    '{state: $state, isDraft: $isDraft}'
}

# Prints each changed path once, a rename's old path included, as the GitHub
# implementation does. old_path differs from new_path only for a rename.
forge_get_pr_files() {
  local response
  response=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/changes" 2>/dev/null) || return
  if echo "${response}" | jq -e '.overflow == true' > /dev/null 2>&1; then
    echo "::warning::MR has too many changes — file list may be truncated (overflow)" >&2
    return 1
  fi
  echo "${response}" | jq -r '.changes[]? | (.new_path, .old_path) // empty' | sort -u
}

# GitLab dispatch reviews an MR when it opens and on /fs-review notes, not
# on pushes, so no run is push-triggered and the clean-approval re-review
# skip in pre-review.sh never applies.
forge_is_push_trigger() {
  return 1
}

# --- PR mutations ---

forge_post_review() {
  local result_file="$1"
  fullsend post-review \
    --forge gitlab \
    --repo "${REPO}" \
    --pr "${PR_NUMBER}" \
    --token "${REVIEW_TOKEN}" \
    --result "${result_file}"
}

forge_close_pr() {
  local comment="$1"
  # Post the close comment as a note first
  _gitlab_api POST "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/notes" \
    --data-urlencode "body=${comment}" > /dev/null 2>/dev/null || true
  # Then close the MR
  _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" \
    --data-urlencode "state_event=close" > /dev/null 2>/dev/null || true
}

# --- Comments (notes in GitLab) ---

forge_post_comment() {
  local body="$1"
  _gitlab_api POST "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/notes" \
    --data-urlencode "body=${body}" > /dev/null
}

forge_get_recent_redispatch_comments() {
  local marker="$1"
  local window_seconds="$2"
  local notes
  notes=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/notes?per_page=100&sort=desc" 2>/dev/null) || notes="[]"
  echo "${notes}" | jq --arg marker "${marker}" --argjson window "${window_seconds}" \
    '[.[] | select(.body | contains($marker))
          | select(.created_at | fromdateiso8601 > (now - $window))]
     | length'
}

# GitLab notes do not expose the same GitHub review-comment URL shape. Keep
# the caller forge-neutral and let it fall back to the finding context.
forge_get_finding_comment_links() {
  echo '{}'
}

# GitHub-only: GitLab discussions have no isOutdated equivalent in this
# issue's scope. No-op so post-review can call this unconditionally.
forge_resolve_outdated_review_threads() {
  return 0
}

# --- Finding threads ---
#
# Merge-request discussions in the normalized thread shape that
# forge_reconcile_finding_threads (review-ops.lib.sh) reads; see
# github-review-ops.lib.sh for the field list. The review bot is the
# authenticated review-token user, as for human dismissals. System notes are
# not comments. GitLab returns every note of a discussion, so a thread's
# comments are always complete.

_GITLAB_FINDING_THREAD_NORM='
  def norm:
    if type != "object" or (.id | type) != "string" then null else
    ([ (.notes // [])[] | select(type == "object" and (.system // false) == false) ]) as $notes
    | {
        id,
        url: (if ($notes[0].id | type) == "number" then $pr_url + "#note_" + ($notes[0].id | tostring) else $pr_url end),
        created_at: ($notes[0].created_at // ""),
        resolved: ($notes[0].resolved == true),
        can_resolve: ($notes[0].resolvable == true),
        comments_complete: true,
        comments: [ $notes[]
                    | ((.author.username // "") | ascii_downcase) as $a
                    | {body: (.body // ""), review_bot: ($a == $actor), own: ($a == $actor)} ]
      } end;
'

_gitlab_review_actor() {
  _gitlab_api GET "/user" 2>/dev/null | jq -r '.username // empty' 2>/dev/null
}

_gitlab_mr_head_sha() {
  _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" 2>/dev/null \
    | jq -r '.sha // empty' 2>/dev/null
}

forge_fetch_finding_threads() {
  local actor head page batch count all complete
  actor="$(_gitlab_review_actor)" || return 1
  [[ -n "${actor}" ]] || return 1
  head="$(_gitlab_mr_head_sha)" || return 1
  all='[]'
  complete=false
  page=1
  while [[ "${page}" -le 20 ]]; do
    batch=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/discussions?per_page=100&page=${page}" 2>/dev/null) || return 1
    jq -e 'type == "array"' <<< "${batch}" >/dev/null 2>&1 || return 1
    # Merge through stdin, not argv (128 KiB single-argument limit).
    all=$(printf '%s\n%s\n' "${all}" "${batch}" | jq -cs 'add') || return 1
    count=$(jq 'length' <<< "${batch}")
    if [[ "${count}" -lt 100 ]]; then
      complete=true
      break
    fi
    page=$((page + 1))
  done
  jq -c --arg pr_url "${PR_URL}" --arg actor "${actor,,}" --arg head "${head}" --argjson complete "${complete}" \
    "${_GITLAB_FINDING_THREAD_NORM}"'{complete: $complete, head_sha: $head, threads: [ .[] | norm | select(. != null) ]}' \
    <<< "${all}"
}

forge_fetch_finding_thread() {
  local thread_id="$1" actor head response
  actor="$(_gitlab_review_actor)" || return 1
  [[ -n "${actor}" ]] || return 1
  head="$(_gitlab_mr_head_sha)" || return 1
  if ! response=$(_gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/discussions/${thread_id}" 2>&1); then
    # A discussion deleted since the first read is gone, not unreadable.
    if [[ "${response}" == *"error: 404"* ]]; then
      jq -nc --arg head "${head}" '{head_sha: $head, thread: null}'
      return 0
    fi
    return 1
  fi
  jq -c --arg pr_url "${PR_URL}" --arg actor "${actor,,}" --arg head "${head}" \
    "${_GITLAB_FINDING_THREAD_NORM}"'{head_sha: $head, thread: norm}' <<< "${response}"
}

forge_reply_finding_thread() {
  local thread_id="$1" body="$2" line safe=""
  # GitLab runs a quick action (/close, /label, ...) from any note line that
  # starts with "/", with the posting token's permissions. The body carries
  # model text derived from untrusted PR content and keeps its newlines, so a
  # leading backslash on such a line stops it parsing as a command while the
  # text still renders as written.
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^[[:space:]]*/ ]]; then
      line="\\${line}"
    fi
    safe+="${line}"$'\n'
  done <<< "${body}"
  body="${safe%$'\n'}"
  _gitlab_api POST "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/discussions/${thread_id}/notes" \
    --data-urlencode "body=${body}" > /dev/null 2>&1
}

forge_resolve_finding_thread() {
  local thread_id="$1"
  _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}/discussions/${thread_id}" \
    --data-urlencode "resolved=true" > /dev/null 2>&1
}

# --- Labels ---

forge_add_label() {
  local label="$1"
  if ! _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" \
    --data-urlencode "add_labels=${label}" > /dev/null; then
    echo "::warning::Failed to add label '$(_gha_sanitize "${label}")'"
  fi
}

forge_remove_label() {
  local label="$1"
  _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" \
    --data-urlencode "remove_labels=${label}" > /dev/null 2>/dev/null || true
}

forge_remove_label_checked() {
  _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${PR_NUMBER}" \
    --data-urlencode "remove_labels=$1" > /dev/null 2>&1
}

forge_remove_label_edit() {
  # GitLab uses the same API for label management — no separate "edit" path
  forge_remove_label "$1"
}

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  _gitlab_api POST "/projects/${REPO_ENCODED}/labels" \
    --data-urlencode "name=${name}" \
    --data-urlencode "description=${description}" \
    --data-urlencode "color=#${color}" > /dev/null 2>/dev/null || true
}

forge_add_label_edit() {
  # GitLab uses the same API for label management — no separate "edit" path
  forge_add_label "$1"
}

forge_list_repo_labels() {
  local page=1 max_pages=50
  while [[ "${page}" -le "${max_pages}" ]]; do
    local batch
    batch=$(_gitlab_api GET "/projects/${REPO_ENCODED}/labels?per_page=100&page=${page}" 2>/dev/null) || break
    local count
    count=$(echo "${batch}" | jq 'length') || break
    [[ "${count}" -eq 0 ]] && break
    echo "${batch}" | jq -r '.[].name'
    page=$((page + 1))
  done
}
# END bundled: lib/gitlab-review-ops.lib.sh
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
# END bundled: lib/review-ops.lib.sh
# shellcheck source=lib/label-guard.lib.sh
# BEGIN bundled: lib/label-guard.lib.sh
# shellcheck shell=bash
# Shared boundary for model-proposed contextual labels. Deterministic agent
# writers apply their own labels outside this boundary.

[[ -n "${LABEL_GUARD_SH_LOADED:-}" ]] && return 0
LABEL_GUARD_SH_LOADED=1

# Keep one inventory for shell callers and JSON label arrays. Prefixes reserve
# the whole namespace, including unknown fs: owners and malformed budgets.
LABEL_RESERVED_OR_LEGACY_RE='^(fs:|risk/|fullsend-fix-budget/)|^(ready-for-triage|ready-to-code|ready-for-review|skip-triage|needs-info|duplicate|blocked|triaged|question|not-planned|completed|pr-open|ready-for-merge|requires-manual-review|rejected|fullsend-no-fix|fullsend-fix|needs-human|code-agent-failed|fix-agent-failed|meeting-notes|bug|documentation|feature)$'

label_has_edge_whitespace() {
  [[ "$1" =~ (^[[:space:]]|[[:space:]]$) ]]
}

label_has_double_colon() {
  [[ "$1" == *::* ]]
}

label_is_reserved_or_legacy_control() {
  local label="${1,,}"
  [[ "${label}" =~ ${LABEL_RESERVED_OR_LEGACY_RE} ]]
}

# Accept a JSON array; preserve names verbatim until after validation. In
# particular, neither commas nor newlines in one label may become two labels,
# and double quotes are rejected so a quoted "fs:..." cannot slip the ^fs:
# reserved check.
label_filter_untrusted_json() {
  jq -c --arg reserved "${LABEL_RESERVED_OR_LEGACY_RE}" '
    [ .[]? | select(type == "string")
      | select(test("^\\s|\\s$") | not)
      | select(contains("::") | not)
      | select(ascii_downcase | test($reserved) | not)
      | select(length > 0 and (test("[,\"\\x00-\\x1f\\x7f]") | not))
    ]
  ' <<<"$1"
}
# END bundled: lib/label-guard.lib.sh
# shellcheck source=lib/review-categories.lib.sh
# BEGIN bundled: lib/review-categories.lib.sh
# shellcheck shell=bash
# review-categories.lib.sh — Review category table for the host review scripts.
#
# Byte-for-byte copy of skills/pr-review/references/category-dimensions.tsv,
# the single source of the category table. The skill copy reaches the sandbox
# (merge-findings.sh); this copy reaches the bundled pre-review and
# post-review scripts. scripts/merge-findings-test.sh fails when they differ.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${REVIEW_CATEGORIES_SH_LOADED:-}" ]] && return 0
REVIEW_CATEGORIES_SH_LOADED=1

review_category_table() {
  cat <<'TSV'
# pr-review category table: the single source for which review dimension owns
# each finding category. Columns: dimension<TAB>category. A dimension of "-"
# marks a non-dimensional (orchestrator-only) category, never remapped.
# Within a dimension, row order is the persona's declared category order; its
# first row is the step 6b stray-category remap target (merge-findings.sh).
# Mirrored by scripts/lib/review-categories.lib.sh (byte-for-byte), the
# schemas/review-result.schema.json category enum, the re-review.md table,
# upstream persona categories frontmatter, and the challenger.md category
# lists; scripts/merge-findings-test.sh fails when any copy drifts.
correctness	logic-error
correctness	nil-deref
correctness	off-by-one
correctness	edge-case
correctness	api-contract
correctness	missing-test
correctness	test-inadequate
correctness	pattern-violation
correctness	test-weakened
correctness	test-removed
correctness	mock-loosened
correctness	assertion-weakened
correctness	coverage-reduced
correctness	test-poisoning
correctness	split-payload
correctness	stale-reference
security	auth-bypass
security	rbac-violation
security	data-exposure
security	privilege-escalation
security	injection-vuln
security	sandbox-escape
security	xss
security	ssrf
security	insecure-deserialization
security	prompt-injection
security	unicode-steganography
security	bidi-override
security	homoglyph-attack
security	instruction-smuggling
security	fail-open
security	permission-expansion
security	permission-reduction
security	role-escalation
security	workflow-permission
security	secret-exposure
intent-coherence	scope-exceeded
intent-coherence	tier-mismatch
intent-coherence	unauthorized-change
intent-coherence	scope-creep
intent-coherence	missing-authorization
intent-coherence	misleading-label
intent-coherence	design-direction
intent-coherence	complexity-ratio
intent-coherence	misplaced-abstraction
intent-coherence	architectural-conflict
intent-coherence	design-smell
intent-coherence	over-engineering
intent-coherence	under-engineering
intent-coherence	scope-bundling
style-conventions	naming-convention
style-conventions	error-handling-idiom
style-conventions	api-shape
style-conventions	code-organization
style-conventions	doc-style
style-conventions	pattern-inconsistency
docs-currency	stale-doc
docs-currency	missing-doc
docs-currency	incorrect-doc
docs-currency	incomplete-doc
cross-repo-contracts	breaking-api
cross-repo-contracts	breaking-schema
cross-repo-contracts	breaking-config
cross-repo-contracts	breaking-cli
cross-repo-contracts	missing-deprecation
cross-repo-contracts	missing-version-bump
cross-repo-contracts	backward-incompatible
user-experience	uxd-evaluate-code-heuristics
-	protected-path
-	provenance-warning
-	scope-authorization-implicit
-	sub-agent-failure
TSV
}

# JSON array of the closed schema enum's dimension categories (every table row
# whose dimension is not "-"), in table order. Pass it to jq with --argjson.
review_dimension_categories_json() {
  review_category_table | jq -Rnc '
    [inputs | select(length > 0 and (startswith("#") | not))
     | split("\t") | select(.[0] != "-") | .[1]]'
}
# END bundled: lib/review-categories.lib.sh

forge_validate_pr_url
forge_parse_pr_url

# ::add-mask:: is GHA-specific; skip elsewhere to avoid printing the token
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "::add-mask::${REVIEW_TOKEN}"
fi

# Temp file cleanup: accumulate files to remove on exit so later traps
# don't overwrite earlier ones.
CLEANUP_FILES=()
trap 'rm -f "${CLEANUP_FILES[@]}"' EXIT

# REVIEW_UX_ENABLED was removed; tell repositories that still set it how to
# turn off the UX reviewer now. Warning only, no other effect.
if [[ -n "${REVIEW_UX_ENABLED:-}" ]]; then
  echo "::warning::REVIEW_UX_ENABLED is no longer read; to turn off the UX reviewer, remove sub-agents/user-experience.md with a skills override (see docs/review.md)"
fi

# Refuse to post reviews on merged or closed PRs.
# Also fetch draft status — draft PRs must not receive ready-for-merge.
PR_INFO=$(forge_get_pr_info)
PR_STATE=$(echo "${PR_INFO}" | jq -r '.state')
PR_IS_DRAFT=$(echo "${PR_INFO}" | jq -r '.isDraft')
if [ "${PR_STATE}" != "OPEN" ]; then
  if [ "${PR_STATE}" = "UNKNOWN" ]; then
    echo "::warning::Could not determine PR state (API failure) — skipping review"
    exit 0
  fi
  echo "PR is ${PR_STATE}, skipping review"

  STATE_LOWER="$(echo "${PR_STATE}" | tr '[:upper:]' '[:lower:]')"
  COMMENT_BODY="Review skipped — this PR is already **${STATE_LOWER}**.

The \`/fs-review\` command only reviews open PRs/MRs.

<sub>Posted by <a href=\"https://github.com/fullsend-ai/fullsend\">fullsend</a> post-review check</sub>"

  forge_post_comment "${COMMENT_BODY}" 2>/dev/null || true

  exit 0
fi

# Resolve still-open GitHub review threads whose only comments are
# outdated inline comments authored by the review agent. A later push
# marks those threads isOutdated; leaving them unresolved keeps them
# in the PR's unresolved-review state. Best-effort (GitLab no-op). A thread
# that cannot be resolved is kept in OUTDATED_THREAD_FAILURES ({url, reason})
# and listed in the PR notice once the review is published.
OUTDATED_THREAD_FAILURES='[]'
forge_resolve_outdated_review_threads

# Find the agent result — prefer the validated iteration when set.
# Trust boundary: FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI
# on the runner — not by the sandbox or the agent. No containment check
# (realpath / prefix guard) is applied here; the value is trusted from the
# external harness. If the trust model changes, add a realpath prefix check.
if [[ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]]; then
  if [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  elif [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/result.json"
  else
    echo "::error::FULLSEND_VALIDATED_ITERATION_DIR is set but contains neither agent-result.json nor result.json" >&2
    exit 1
  fi
else
  RESULT_FILE=$(find .  -maxdepth 4 -path '*/iteration-*/output/agent-result.json' | sort -V | tail -1)
fi

if [ -z "${RESULT_FILE}" ] || [ ! -f "${RESULT_FILE}" ]; then
  echo "::error::No agent-result.json found — posting failure notice"
  echo '{"action":"failure","reason":"agent-no-output"}' | \
    forge_post_review -
  exit 1
fi

echo "Using result: ${RESULT_FILE}"
# The severity filter below can drop an info-level sub-agent-failure. Keep the
# unfiltered result so the projection still sees every failed dimension.
UNFILTERED_RESULT_FILE="${RESULT_FILE}"

# Assign ids on the unfiltered result so the ledger can keep a
# reclassified row the severity filter later drops from the posted review.
# ---------------------------------------------------------------------------
# Finding ledger: stable ids and dispositions.
#
# Every finding carries an opaque id (f_ plus random hex). On a re-review the
# prior ledger arrives as PRIOR_REVIEW_FILE, the JSON pre-review validated.
# A prior id is OPEN when its last disposition is absent, open, or
# reclassified, and CLOSED when it is resolved_by_change or
# dismissed_by_human. Open ids must be answered by this review; closed ids
# are carried forward unchanged, anchor and all, so a later review can
# recognise the same finding and not raise it again. Nothing is dropped for
# being outside the latest diff. Ids are never derived from the path or text.
# ---------------------------------------------------------------------------
PRIOR_JSON='{"findings":[]}'
HAS_VALID_PRIOR_REVIEW=false
PRIOR_ACTION=""
LEGACY_UNKNOWN_MEDIUM_HOLD=false
PRIOR_REJECT_HOLD=false
REREVIEW_SAFETY_CHECK_FAILED=false
if [[ -n "${PRIOR_REVIEW_FILE:-}" && -f "${PRIOR_REVIEW_FILE}" ]]; then
  if parsed_prior="$(jq -ce 'select(type == "object" and (.findings | type) == "array")' "${PRIOR_REVIEW_FILE}" 2>/dev/null)"; then
    PRIOR_JSON="${parsed_prior}"
    HAS_VALID_PRIOR_REVIEW=true
    PRIOR_ACTION="$(jq -r '.action // empty' <<< "${PRIOR_JSON}")"
  fi
fi
# Mint one 16-hex-char id per current and prior finding (at least 128) from
# /dev/urandom so the pool can never run dry and abort the post.
FINDING_COUNT="$(jq '.findings | if type == "array" then length else 0 end' "${RESULT_FILE}" 2>/dev/null || echo 0)"
PRIOR_COUNT="$(jq '.findings | length' <<< "${PRIOR_JSON}")"
MINT_COUNT=128
if [[ "${FINDING_COUNT}" =~ ^[0-9]+$ && "${PRIOR_COUNT}" =~ ^[0-9]+$ ]] && (( FINDING_COUNT + PRIOR_COUNT > MINT_COUNT )); then
  MINT_COUNT=$(( FINDING_COUNT + PRIOR_COUNT ))
fi
MINT_IDS="$(
  od -An -N"$((MINT_COUNT * 8))" -tx1 /dev/urandom | tr -d ' \n' | fold -w16 | head -n "${MINT_COUNT}" | sed 's/^/f_/' \
    | jq -R . | jq -sc .
)"

# Prior ledger: give legacy prior findings (written before ids existed) an id
# so they enter the ledger instead of vanishing, and split prior ids into
# open and closed. Minted ids used here are removed from the pool below.
PRIOR_LEDGER="$(jq -c --argjson mints "${MINT_IDS}" '
  def valid_id: type == "string" and test("^f_[A-Za-z0-9]+$");
  def closed_status: IN("resolved_by_change", "dismissed_by_human");
  ([ (.dispositions // [])[] | select(type == "object" and (.id | valid_id) and (.status | type == "string")) ]) as $disp
  | (reduce (.findings // [])[] as $f ({findings: [], mint_i: 0};
      if ($f.id | valid_id) then .findings += [$f]
      else .findings += [$f + {id: $mints[.mint_i]}] | .mint_i += 1
      end
    )) as $r
  | ($r.findings) as $fs
  | {
      findings: $fs,
      closed: [ $fs[] | .id as $id | ($disp | map(select(.id == $id)) | last) as $d
                | select($d != null and ($d.status | closed_status)) | . + {status: $d.status} ],
      open_ids: [ $fs[] | .id as $id | ($disp | map(select(.id == $id)) | last) as $d
                  | select($d == null or ($d.status | closed_status | not))
                  | .id ],
      used_mints: $r.mint_i
    }
' <<< "${PRIOR_JSON}")"
MINT_IDS="$(jq -c --argjson prior "${PRIOR_LEDGER}" '.[$prior.used_mints:]' <<< "${MINT_IDS}")"

# Ids the model wrote, captured before remint. A first-review supplied id
# is foreign and replaced below; the original string can still appear in
# body/description/remediation and must be in the scrub set.
SUPPLIED_FINDING_IDS="$(jq -c '
  [ .findings[]?.id?, .dispositions[]?.id? ]
  | map(select(type == "string" and test("^f_[A-Za-z0-9]+$"))) | unique
' "${RESULT_FILE}" 2>/dev/null || echo '[]')"

# Human dismissals are the runner's to verify, not the model's to assert:
# a dismissed_by_human disposition counts only against a resolved review
# thread from an eligible reviewer (not the PR author, write or above).
# Fetched once, and only when the model used that status or, on GitHub, a
# prior human-dismissed finding has a line its thread may still anchor.
HUMAN_DISMISSALS='[]'
if jq -e '[.dispositions[]? | select(type == "object" and .status == "dismissed_by_human")] | length > 0' "${RESULT_FILE}" >/dev/null 2>&1 \
    || { [[ "${FULLSEND_FORGE}" = "github" ]] \
         && jq -e '[.closed[] | select(.status == "dismissed_by_human" and (.line | type) == "number")] | length > 0' <<< "${PRIOR_LEDGER}" >/dev/null 2>&1; }; then
  HUMAN_DISMISSALS="$(forge_get_human_dismissals)" || HUMAN_DISMISSALS='[]'
  if ! jq -e 'type == "array"' <<< "${HUMAN_DISMISSALS}" >/dev/null 2>&1; then
    HUMAN_DISMISSALS='[]'
  fi
fi

# Where a prior human-dismissed finding still sits unchanged: its verified
# dismissal thread carries the finding's exact stamp, is on the same file,
# and still has a line. GitHub reports a thread's current line and nulls it
# once a push changes that line (the thread goes outdated). GitLab keeps the
# line the note was written on, so it cannot show the line is unchanged and
# gets no anchors. A finding with no line (file-level or PR-level) has nothing
# to anchor, so it gets no anchor either and still mints on a category change.
# summarized records whether the ledger kept the dismissed concern's summary:
# without it the model had nothing to recognise that concern by (#2520).
DISMISSED_ANCHORS='[]'
if [[ "${FULLSEND_FORGE}" = "github" ]]; then
  DISMISSED_ANCHORS="$(jq -c --argjson dismissals "${HUMAN_DISMISSALS}" '
    [ .closed[]
      | select(.status == "dismissed_by_human" and (.file | type) == "string")
      | . as $p
      | first($dismissals[]?
          | select(.path == $p.file and (.line | type) == "number")
          | select(any(.finding_ids[]?; . == $p.id))) as $t
      | {id: $p.id, file: $p.file, line: $t.line, severity: $p.severity,
         summarized: (($p.summary | type) == "string")}
    ]
  ' <<< "${PRIOR_LEDGER}")"
fi

# Where each open prior finding sits now, from the review agent's stamped
# inline threads (resolved or not). The <!-- finding:f_... --> stamp on a
# review-bot comment binds that thread to the id, and GitHub moves the
# thread's line with the code and nulls it once a push changes that line.
# The same review-thread fetch and stamp match as forge_get_human_dismissals;
# only comments from the review bot count, so a reply cannot forge a stamp.
# A failed or truncated fetch, or any thread whose comments are truncated,
# maps nothing (a stamp hidden past the first comment page would make an
# id look unambiguous). A thread on the LEFT (removed) side of the diff is
# kept in the map but has no usable line: its line numbers the old file, not
# the code a row is anchored to, so it is mapped-but-unusable. Only RIGHT-side
# (or side-absent) threads give a line. A file-level thread (fullsend posts a
# finding whose line is outside the diff hunks that way) has no line and never
# had one, so it says nothing about where the finding sits: it is left out of
# the map and the id falls back to its recorded coordinates. GitLab keeps the
# line a note was written on, so it gets no map.
STAMPED_THREADS='[]'
if [[ "${FULLSEND_FORGE}" = "github" ]] \
    && jq -e '.open_ids | length > 0' <<< "${PRIOR_LEDGER}" >/dev/null 2>&1; then
  if STAMPED_THREADS_RESPONSE="$(GH_TOKEN="${REVIEW_TOKEN:-${GH_TOKEN:-}}" \
      fullsend fetch-review-threads --forge github --repo "${REPO}" --pr "${PR_NUMBER}" 2>/dev/null)" \
    && STAMPED_THREADS="$(jq -ce --arg org "${REPO%%/*}" --arg app_set "${FULLSEND_APP_SET:-}" '
      ([ ($org + "-review"), ($org + "-review[bot]"),
         "fullsend-ai-review", "fullsend-ai-review[bot]",
         (if $app_set == "" then empty else ($app_set + "-review"), ($app_set + "-review[bot]") end)
       ] | map(ascii_downcase)) as $trusted
      | select(type == "object" and (.threads | type == "array") and .truncated == false)
      | select(all(.threads[]; type == "object" and .comments_truncated == false))
      | [ .threads[]
          | select(type == "object" and (.path | type) == "string")
          | select((.line | type) == "number" or (.original_line | type) == "number")
          | . as $t
          | $t.comments[]?
          | select(.author_type == "Bot")
          | select(((.author // "") | ascii_downcase) as $a | ($trusted | index($a)) != null)
          | (.body // "" | scan("<!--[[:space:]]+finding:(f_[A-Za-z0-9]+)[[:space:]]+-->") | .[0]) as $id
          | {id: $id, path: $t.path,
             line: (if ($t.line | type) == "number"
                       and (($t.side // "" | ascii_upcase) | IN("", "RIGHT"))
                    then $t.line else null end)}
        ] | unique
    ' <<< "${STAMPED_THREADS_RESPONSE}" 2>/dev/null)"; then
    :
  else
    echo "::warning::Review thread fetch failed or was truncated — finding ids are not mapped to their threads"
    STAMPED_THREADS='[]'
  fi
fi

# Set when every finding is dropped before the severity filter (dismissal
# suppression below or the severity filter itself); read by the re-review gates.
REREVIEW_FILTERED_TO_ZERO=false
REREVIEW_FILTER_ORIGINAL_ACTION=""

# Id assignment for this review. A supplied id is kept only when it is an
# open prior id no earlier row already took, this review is not resolving,
# and the row is at a place the id sits (its stamped thread's file and line):
# a row anywhere else or an id whose stamped threads are all outdated is not
# provably the same finding and mints, and the prior id stays open. An
# anchored id with no stamped thread (thread fetch failed or truncated,
# GitLab, no trusted stamp) is kept only on a row at its exact recorded file,
# line and category (a different category only with a supported reclassified
# disposition for that id), and mints anywhere else. An id whose only stamped
# threads are on the LEFT side of the diff is mapped but has no usable place,
# so it mints and never falls back to the recorded coordinates; a closed, resolving, foreign, or duplicate id is replaced (a
# reclassified id must stay on its row, so it is kept). A prior finding with
# no inline anchor (PR-level or file-level) has no place, so its supplied id
# is kept on a row with the same file and category, or, for a supported
# reclassification of that id, the same file in any category; an anchored
# record is matched by its recorded file, line and category only when it has
# no stamped thread. An id stamped
# on several distinct live locations is ambiguous and mints rather than
# landing on whichever row comes first. Without a usable id, copy the open prior id whose file and
# category match at the exact line of its stamped thread; else keep the
# human-dismissed id the row supplied when it is the only dismissed id
# anchored at the row's exact file and line and its ledger entry kept a
# summary, whatever the category (#1709), unless the row is
# high or critical, a runner safety signal (protected-path or
# sub-agent-failure), or more severe than the dismissed finding; a dismissal
# never covers those. Location alone never copies a dismissed id: an id-less
# row at a dismissed place is a different concern the model judged new, and
# a legacy entry without a summary or several dismissed ids at one place
# cannot show which concern the row is, so the row stays visible (#2520).
# Otherwise mint. The exact line is where the id's
# stamped thread sits now (STAMPED_THREADS), so a shifted line keeps its id;
# a stamped id whose every thread is outdated has no line and mints, as does
# an id-less row whose prior finding has no stamped thread: the recorded line
# is never an identity map for copying an id onto an id-less row.
# Copy an id the model answered (open, reclassified, resolved or dismissed)
# only back onto a row that supplied that same id: the answer is the model's
# decision about that concern, so a row at its place without the id is a
# different defect the model judged new (#2332) and must not take it. A row
# that supplied the id it resolves still keeps it at its stamped thread: that
# concern is still present and its id stays open. Never copy an id only
# because it is the one prior finding with that file and category. A missing
# file (null or N/A) is not a place, so those rows mint instead of
# inheriting. Supplied open ids of later rows are reserved for them.
if jq -e '.findings | type == "array"' "${RESULT_FILE}" >/dev/null 2>&1; then
  ID_RESULT="$(mktemp)"
  CLEANUP_FILES+=("${ID_RESULT}")
  jq --argjson prior "${PRIOR_LEDGER}" --argjson mints "${MINT_IDS}" --argjson dismissed "${DISMISSED_ANCHORS}" --argjson stamped "${STAMPED_THREADS}" '
    def valid_id: type == "string" and test("^f_[A-Za-z0-9]+$");
    def anchor_line: if type == "number" then . else null end;
    def anchor_file: if . == "N/A" or . == null then null else . end;
    def sev_rank: if type == "string" then ({"info": 0, "low": 1, "medium": 2, "high": 3, "critical": 4})[.] // 99 else 99 end;
    def closed_status: IN("resolved_by_change", "dismissed_by_human");
    def resolving:
      (.status | closed_status)
      and (.rationale | type == "string" and length > 0)
      and (.evidence | type == "string" and length > 0);
    def reclassified:
      .status == "reclassified"
      and (.rationale | type == "string" and length > 0)
      and (.evidence | type == "string" and length > 0);
    # Whether a row sits at a place its supplied id sits: same file and line
    # of its stamped thread, and either its category or, for a supported
    # reclassification of that id, any category. A prior finding recorded without an inline anchor (a PR-level or
    # file-level finding) has no place and no stamped thread; a supplied id
    # stays on a row with the same file as that record and either its
    # category or, for a supported reclassification of that id, any category.
    # A prior finding whose stamped threads are all outdated is mapped and not
    # matched here, so it still mints. An id stamped on several distinct live
    # locations is ambiguous and matches nowhere, so it mints too. An anchored
    # prior finding with no stamped thread at all (no trusted stamp map) keeps
    # its supplied id only on a row at its exact recorded file, line and
    # category, or, for a supported reclassification of that id, any category.
    # A thread that exists but only on the LEFT side is mapped with no place,
    # so it never reaches that recorded-coordinate fallback.
    def at_place($open_findings; $reclassified_ids):
      . as $row
      | any($open_findings[];
          .id == $row.id
          and (((.places | length) < 2
                and (.category == $row.category or ($reclassified_ids | index($row.id)) != null)
                and any(.places[]; .file == ($row.file | anchor_file) and .line == ($row.line | anchor_line)))
               or ((.mapped | not)
                   and .anchored
                   and .category == $row.category
                   and (.file | anchor_file) == ($row.file | anchor_file)
                   and (.line | anchor_line) == ($row.line | anchor_line))
               or ((.mapped | not)
                   and .anchored
                   and ($reclassified_ids | index($row.id)) != null
                   and (.file | anchor_file) == ($row.file | anchor_file)
                   and (.line | anchor_line) == ($row.line | anchor_line))
               or ((.mapped | not)
                   and (.anchored | not)
                   and (.category == $row.category or ($reclassified_ids | index($row.id)) != null)
                   and (.file | anchor_file) == ($row.file | anchor_file))));
    ($prior.open_ids) as $open
    | ([ (.dispositions // [])[] | select(resolving) | .id | select(valid_id) ]) as $resolving_ids
    | ([ (.dispositions // [])[] | select(reclassified) | .id | select(valid_id) ]) as $reclassified_ids
    | ([ (.dispositions // [])[]
         | select(type == "object" and (.status | IN("open", "reclassified", "resolved_by_change", "dismissed_by_human")))
         | .id | select(valid_id) ]) as $answered_ids
    | ([ $prior.findings[] | select(.id as $pid | $open | index($pid) != null)
         | .id as $pid
         | ([ $stamped[] | select(.id == $pid) ]) as $threads
         | if ($threads | length) == 0 then
             . + {mapped: false,
                  anchored: ((.file | anchor_file) != null and (.line | anchor_line) != null),
                  places: []}
           else
             . + {mapped: true,
                  places: [ $threads[] | select(.line != null) | {file: .path, line} ] | unique}
           end
       ]) as $open_findings
    | (.findings // []) as $rows
    | .findings = (
        reduce range(0; ($rows | length)) as $i (
          {done: [], mint_i: 0};
          . as $state
          | $rows[$i] as $f
          | ([ $state.done[].id ]) as $taken
          | (
              if ($f.id | valid_id) and ($open | index($f.id)) != null and ($taken | index($f.id)) == null
                 and ($resolving_ids | index($f.id)) == null
                 and ($f | at_place($open_findings; $reclassified_ids))
              then {id: $f.id, mint_i: $state.mint_i}
              else
                ([ $rows[($i + 1):][]
                   | select(.id as $rid | ($rid | valid_id) and ($open | index($rid)) != null and ($resolving_ids | index($rid)) == null)
                   | select(at_place($open_findings; $reclassified_ids))
                   | .id
                 ]) as $reserved
                | ([ $open_findings[]
                     | select(.id as $pid | ($taken + $reserved) | index($pid) == null)
                     | select(.id as $pid | $pid == $f.id or ($answered_ids | index($pid)) == null)
                     | select(.category == $f.category)
                     | select((.places | length) < 2)
                     | select(($f.file | anchor_file) != null and ($f.line | anchor_line) != null)
                     | select(any(.places[]; .file == ($f.file | anchor_file) and .line == ($f.line | anchor_line)))
                   ]) as $exact
                | ([ $dismissed[]
                     | select(.file == ($f.file | anchor_file) and .line == ($f.line | anchor_line))
                   ]) as $dismissed_at
                | ([ $dismissed_at[]
                     | select(.id == $f.id and .summarized)
                     | select(.id as $pid | $taken | index($pid) == null)
                     | select(($f.severity | IN("high", "critical")) | not)
                     | select(($f.category | IN("protected-path", "sub-agent-failure")) | not)
                     | select((($f.severity | sev_rank) <= (.severity | sev_rank)) and ((.severity | sev_rank) < 99))
                   ]) as $dismissed_here
                | if ($exact | length) == 1 then {id: $exact[0].id, mint_i: $state.mint_i}
                  elif ($dismissed_at | length) == 1 and ($dismissed_here | length) == 1 then {id: $dismissed_here[0].id, mint_i: $state.mint_i}
                  elif ($mints[$state.mint_i] | valid_id | not) then error("ran out of finding ids")
                  else {id: $mints[$state.mint_i], mint_i: ($state.mint_i + 1)}
                  end
              end
            ) as $picked
          | .done += [$f + {id: $picked.id}]
          | .mint_i = $picked.mint_i
        )
        | .done
      )
  ' "${RESULT_FILE}" > "${ID_RESULT}"
  mv "${ID_RESULT}" "${RESULT_FILE}"

  # A row that took a human-dismissed id raises that finding again on a line
  # no push has changed. The dismissal holds: keep the id closed in the
  # ledger and do not post the row or let it count toward the verdict.
  REDISMISSED_IDS="$(jq -r --argjson dismissed "${DISMISSED_ANCHORS}" '
    [ .findings[] | .id | select(. as $id | any($dismissed[]; .id == $id)) ] | join(", ")
  ' "${RESULT_FILE}")"
  if [[ -n "${REDISMISSED_IDS}" ]]; then
    echo "::notice::Finding(s) on an unchanged human-dismissed line keep dismissed id(s) ${REDISMISSED_IDS}; not raised again"
    REDISMISSED_RESULT="$(mktemp)"
    CLEANUP_FILES+=("${REDISMISSED_RESULT}")
    jq --argjson dismissed "${DISMISSED_ANCHORS}" '
      .findings |= map(select(.id as $id | any($dismissed[]; .id == $id) | not))
      | if (.findings | length) == 0 then del(.findings) else . end
    ' "${RESULT_FILE}" > "${REDISMISSED_RESULT}"
    mv "${REDISMISSED_RESULT}" "${RESULT_FILE}"
    # Suppression that empties the findings leaves a blocking verdict with no
    # findings. Downgrade it to comment as the severity filter does, and record
    # it so the re-review gates see the filtered-to-zero state.
    if ! jq -e '.findings' "${RESULT_FILE}" >/dev/null 2>&1; then
      REREVIEW_FILTERED_TO_ZERO=true
      REREVIEW_FILTER_ORIGINAL_ACTION="$(jq -r '.action' "${RESULT_FILE}")"
      if [[ "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "request-changes" || "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "reject" ]]; then
        echo "All findings removed by human dismissal — downgrading '${REREVIEW_FILTER_ORIGINAL_ACTION}' to 'comment'"
        REDISMISSED_DOWNGRADE="$(mktemp)"
        CLEANUP_FILES+=("${REDISMISSED_DOWNGRADE}")
        jq '.action = "comment"' "${RESULT_FILE}" > "${REDISMISSED_DOWNGRADE}"
        mv "${REDISMISSED_DOWNGRADE}" "${RESULT_FILE}"
      fi
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Drop findings from dimensions the runner did not stage. The runner writes a
# persona manifest (FULLSEND_PERSONAS_FILE) listing the pr-review personas it
# staged from the trusted base config. A new finding is dropped only when all
# of these hold:
#   - the manifest exists, parses as version 1, and lists at least one persona;
#   - the finding names a dimension, and that dimension is not a staged persona;
#   - its severity is below high (info, low or medium);
#   - it does not carry an open prior id;
#   - its category is not in drop_exempt_category.
# High and critical findings are always kept, so disabling a persona cannot
# hide a serious finding. Without a manifest (an older runner) nothing is
# dropped, and a finding with no dimension is always kept. Runs after id
# assignment so a row answering an open prior id keeps it; prior dispositions
# are never touched. Orchestrator findings (protected-path, sub-agent-failure,
# scope-authorization-implicit, provenance-warning) are exempt whatever their
# dimension: the drop rewrites the same file UNFILTERED_RESULT_FILE points at,
# so dropping a protected-path finding would bypass the protected-path gate.
# One ::warning:: names each dropped dimension with its count.
# ---------------------------------------------------------------------------
REREVIEW_DIMENSION_DROP_ORIGINAL_ACTION=""
STAGED_PERSONAS=""
if [[ -n "${FULLSEND_PERSONAS_FILE:-}" && -f "${FULLSEND_PERSONAS_FILE}" ]]; then
  if ! STAGED_PERSONAS="$(jq -ce '
      select(type == "object" and .version == 1 and (.personas | type) == "array"
             and (.personas | length) > 0
             and all(.personas[]; type == "object" and (.name | type) == "string"))
      | [.personas[].name]
    ' "${FULLSEND_PERSONAS_FILE}" 2>/dev/null)"; then
    STAGED_PERSONAS=""
    echo "::warning::Persona manifest is not a valid version 1 manifest; no findings dropped by dimension"
  fi
fi
if [[ -n "${STAGED_PERSONAS}" ]] && jq -e '.findings | type == "array"' "${RESULT_FILE}" >/dev/null 2>&1; then
  DIMENSION_ORIGINAL_ACTION="$(jq -r '.action // empty' "${RESULT_FILE}")"
  DIMENSION_DROP_RESULT="$(mktemp)"
  CLEANUP_FILES+=("${DIMENSION_DROP_RESULT}")
  jq --argjson staged "${STAGED_PERSONAS}" --argjson prior "${PRIOR_LEDGER}" '
    def drop_exempt_category:
      IN("protected-path", "sub-agent-failure", "scope-authorization-implicit", "provenance-warning");
    def keep:
      (.category | drop_exempt_category)
      or (.dimension | type) != "string"
      or (.dimension as $d | $staged | index($d) != null)
      or (.severity | IN("high", "critical"))
      or (.id as $id | $prior.open_ids | index($id) != null);
    [.findings[] | select(keep | not) | .dimension] as $dropped
    | .findings |= map(select(keep))
    | if ($dropped | length) == 0 then .
      else
        if .action == "request-changes" or .action == "reject" then
          if ([.findings[]
               | select((.severity | IN("medium", "high", "critical"))
                        or (.actionable // false))] | length) == 0 then
            .action = "comment"
          else .
          end
        else .
        end
        | if (.findings | length) == 0 then del(.findings) else . end
      end
    | {result: ., dropped: $dropped}
  ' "${RESULT_FILE}" > "${DIMENSION_DROP_RESULT}"
  DIMENSION_DROP_COUNT="$(jq '.dropped | length' "${DIMENSION_DROP_RESULT}")"
  if [[ "${DIMENSION_DROP_COUNT}" -gt 0 ]]; then
    DIMENSION_DROP_SUMMARY="$(jq -r '
      .dropped | group_by(.) | map("\(.[0]) (\(length))") | join(", ")
    ' "${DIMENSION_DROP_RESULT}")"
    jq '.result' "${DIMENSION_DROP_RESULT}" > "${RESULT_FILE}"
    if [[ "${DIMENSION_ORIGINAL_ACTION}" = "request-changes" || "${DIMENSION_ORIGINAL_ACTION}" = "reject" ]] \
        && [[ "$(jq '[.findings[]? | select(.severity | IN("medium", "high", "critical"))] | length' "${RESULT_FILE}")" -eq 0 ]]; then
      REREVIEW_DIMENSION_DROP_ORIGINAL_ACTION="${DIMENSION_ORIGINAL_ACTION}"
    fi
    echo "::warning::Dropped ${DIMENSION_DROP_COUNT} finding(s) from dimensions the runner did not stage: $(_gha_sanitize "${DIMENSION_DROP_SUMMARY}")"
  fi
fi

# A legacy projection may have valid findings but no prior verdict. Do not
# reinterpret that missing metadata as request-changes: hold automatic
# promotion for human review instead. A prior reject likewise requires a
# human decision while its medium-or-higher findings remain open. Evaluate
# this after id assignment so a valid current resolution is not mistaken for
# an unresolved carried finding.
CURRENT_SETTLED_IDS="$(jq -c '
  ([.findings[]?.id | select(type == "string")]) as $current_ids
  | [.dispositions[]?
     | select(type == "object")
     | . as $d
     | select(
         ($d.status == "resolved_by_change"
          and ($d.rationale | type == "string" and length > 0)
          and ($d.evidence | type == "string" and length > 0)
          and ($current_ids | index($d.id) == null))
         or ($d.status == "reclassified"
          and ($d.rationale | type == "string" and length > 0)
          and ($d.evidence | type == "string" and length > 0)
          and ($current_ids | index($d.id) != null))
       )
     | $d.id
     | select(type == "string")]
' "${RESULT_FILE}")"
PRIOR_OPEN_MEDIUM_PLUS_COUNT="$(jq -r --argjson settled "${CURRENT_SETTLED_IDS}" '
  (.open_ids // []) as $open_ids
  | [ .findings[]
      | select(.id as $id | ($open_ids | index($id) != null))
      | select(.id as $id | ($settled | index($id) == null))
      | select(.severity | IN("medium", "high", "critical"))
    ] | length
' <<< "${PRIOR_LEDGER}")"
if [[ "${HAS_VALID_PRIOR_REVIEW}" = "true" && -z "${PRIOR_ACTION}" && "${PRIOR_OPEN_MEDIUM_PLUS_COUNT}" -gt 0 ]]; then
  LEGACY_UNKNOWN_MEDIUM_HOLD=true
fi
if [[ "${HAS_VALID_PRIOR_REVIEW}" = "true" && "${PRIOR_ACTION}" = "reject" ]]; then
  PRIOR_REJECT_HOLD=true
fi


# ---------------------------------------------------------------------------
# Severity filtering: drop findings below the configured threshold.
# Defense-in-depth — the agent should already have filtered, but the
# post-script enforces it. The filter runs before ACTION is read so
# that verdict recalculation (if all findings are removed) is possible.
# ---------------------------------------------------------------------------
REVIEW_FINDING_SEVERITY_THRESHOLD="${REVIEW_FINDING_SEVERITY_THRESHOLD:-}"
case "${REVIEW_FINDING_SEVERITY_THRESHOLD}" in
  info|low|medium|high|critical) ;;
  *) # Sanitize before interpolating into a workflow command. Strip raw
     # newlines, then strip every '%' and ':' character outright rather than
     # matching specific multi-char tokens (e.g. "%0A", "::") — matching
     # fixed-width tokens is not idempotent and can be bypassed by adjacent
     # fragments reassembling after a single pass (e.g. "%0%0aA" -> "%0A",
     # ':::error:::' -> '::error::'). Removing every occurrence of a single
     # character in one pass can't reassemble into that character.
     sanitized="${REVIEW_FINDING_SEVERITY_THRESHOLD//$'\n'/}"
     sanitized="${sanitized//$'\r'/}"
     sanitized="${sanitized//%/}"
     sanitized="${sanitized//:/}"
     echo "::error::REVIEW_FINDING_SEVERITY_THRESHOLD='${sanitized}' is invalid (expected info|low|medium|high|critical)"
     echo '{"action":"failure","reason":"tool-failure"}' | \
       forge_post_review -
     exit 1 ;;
esac

# ---------------------------------------------------------------------------
# REVIEW_CLOSE_ON_REJECT — whether the reject verdict closes the PR.
# Default "true" (historic behavior). "false" leaves the PR open: the
# rejected label and the sticky prior-reject ledger hold still apply,
# but a human decides the fate of the PR. Fail closed on any other
# value. Unset-only default: an explicitly empty value fails validation,
# consistent with the documented fail-closed behavior.
# ---------------------------------------------------------------------------
CLOSE_ON_REJECT="${REVIEW_CLOSE_ON_REJECT-true}"
if [[ ! "${CLOSE_ON_REJECT}" =~ ^(true|false)$ ]]; then
  SAFE_CLOSE_ON_REJECT=$(printf '%s' "${CLOSE_ON_REJECT}" | tr -dc '[:print:]')
  SAFE_CLOSE_ON_REJECT="${SAFE_CLOSE_ON_REJECT//::/}"
  SAFE_CLOSE_ON_REJECT="${SAFE_CLOSE_ON_REJECT//%/%25}"
  echo "::error::REVIEW_CLOSE_ON_REJECT='${SAFE_CLOSE_ON_REJECT}' is invalid (expected true|false)"
  exit 1
fi

severity_rank() {
  case "$1" in
    info)     echo 0 ;;
    low)      echo 1 ;;
    medium)   echo 2 ;;
    high)     echo 3 ;;
    critical) echo 4 ;;
    *)        echo 1 ;;
  esac
}

EFFECTIVE_FINDING_SEVERITY_THRESHOLD="${REVIEW_FINDING_SEVERITY_THRESHOLD}"
threshold_rank=$(severity_rank "$EFFECTIVE_FINDING_SEVERITY_THRESHOLD")

if jq -e '.findings' "${RESULT_FILE}" >/dev/null 2>&1; then
  original_count=$(jq '.findings | length' "${RESULT_FILE}")
  FILTERED_RESULT=$(mktemp)
  CLEANUP_FILES+=("${FILTERED_RESULT}")
  jq --argjson rank "$threshold_rank" '
    .findings |= [.[] | select(
      (if .severity == "info" then 0
       elif .severity == "low" then 1
       elif .severity == "medium" then 2
       elif .severity == "high" then 3
       elif .severity == "critical" then 4
       else 1 end) >= $rank
    )]
  ' "${RESULT_FILE}" > "${FILTERED_RESULT}"
  filtered_count=$(jq '.findings | length' "${FILTERED_RESULT}")

  if [ "${filtered_count}" -lt "${original_count}" ]; then
    echo "Severity filter (threshold=${EFFECTIVE_FINDING_SEVERITY_THRESHOLD}): kept ${filtered_count}/${original_count} findings"

    # Record what the filter dropped so the disclosure below can be reconciled
    # against the findings actually posted (#1800). It cannot be counted here:
    # the re-review gate restores prior open blocking findings regardless of
    # the threshold, so a finding dropped now may still be published.
    #
    # Ids only: that is all the reconciliation reads, and carrying whole rows
    # would push descriptions and remediations through a single jq argv slot.
    # A row with no id keeps a null entry so it still counts as withheld.
    THRESHOLD_HIDDEN_IDS="$(jq -c --argjson rank "$threshold_rank" '
      [ .findings[] | select(
          (if .severity == "info" then 0
           elif .severity == "low" then 1
           elif .severity == "medium" then 2
           elif .severity == "high" then 3
           elif .severity == "critical" then 4
           else 1 end) < $rank
        ) | .id ]
    ' "${RESULT_FILE}")"

    RESULT_FILE="${FILTERED_RESULT}"

    # If filtering removed all findings, delete the empty findings array
    # (minItems: 1 in the schema). For request-changes/reject, also
    # downgrade to comment — zero findings with a blocking verdict is
    # semantically wrong. The threshold is absolute: even actionable
    # findings are filtered (#1046). Use "comment" (not "approve") so
    # the PR gets requires-manual-review, not ready-for-merge.
    if [ "${filtered_count}" -eq 0 ]; then
      REREVIEW_FILTERED_TO_ZERO=true
      REREVIEW_FILTER_ORIGINAL_ACTION=$(jq -r '.action' "${FILTERED_RESULT}")
      DOWNGRADE_RESULT=$(mktemp)
      CLEANUP_FILES+=("${DOWNGRADE_RESULT}")
      if [ "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "request-changes" ] || [ "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "reject" ]; then
        echo "All findings removed by severity filter — downgrading '${REREVIEW_FILTER_ORIGINAL_ACTION}' to 'comment'"
        jq 'del(.findings) | .action = "comment"' "${FILTERED_RESULT}" > "${DOWNGRADE_RESULT}"
      else
        jq 'del(.findings)' "${FILTERED_RESULT}" > "${DOWNGRADE_RESULT}"
      fi
      RESULT_FILE="${DOWNGRADE_RESULT}"
    fi

  else
    rm -f "${FILTERED_RESULT}"
  fi
fi

ACTION=$(jq -r '.action' "${RESULT_FILE}")
# ACTION retains the original value for the entire script — not re-read after protected-path downgrade.

# A re-review that may be promoted from a non-approval must pass the same
# protected-path and risk gates as a direct approval. Temporarily run those
# gates as an approval, then restore the original action until the ledger
# decision below determines whether promotion is actually allowed.
REREVIEW_SAFETY_CANDIDATE=false
REREVIEW_ORIGINAL_ACTION="${ACTION}"
REREVIEW_BLOCKING_RANK="${threshold_rank}"
if [[ "${REREVIEW_BLOCKING_RANK}" -lt "$(severity_rank medium)" ]]; then
  REREVIEW_BLOCKING_RANK="$(severity_rank medium)"
fi
REREVIEW_CURRENT_MEDIUM_PLUS_COUNT="$(jq -r '[.findings[]? | select(.severity | IN("medium", "high", "critical"))] | length' "${UNFILTERED_RESULT_FILE}")"
rereview_action_can_promote() {
  [[ "$1" = "request-changes" ]] && return 0
  [[ "$1" = "comment" ]] || return 1
  if [[ "${REREVIEW_FILTERED_TO_ZERO}" = "true" ]] \
      && [[ "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "request-changes" || \
           "${REREVIEW_FILTER_ORIGINAL_ACTION}" = "reject" ]]; then
    return 0
  fi
  if [[ "${REREVIEW_DIMENSION_DROP_ORIGINAL_ACTION}" = "request-changes" || \
        "${REREVIEW_DIMENSION_DROP_ORIGINAL_ACTION}" = "reject" ]]; then
    return 0
  fi
  return 1
}
if [[ "${HAS_VALID_PRIOR_REVIEW}" = "true" ]] \
    && [[ "${REREVIEW_CURRENT_MEDIUM_PLUS_COUNT}" -eq 0 ]] \
    && [[ "${LEGACY_UNKNOWN_MEDIUM_HOLD}" != "true" ]] \
    && [[ "${PRIOR_REJECT_HOLD}" != "true" ]] \
    && rereview_action_can_promote "${ACTION}"; then
  REREVIEW_SAFETY_CANDIDATE=true
  ACTION="approve"
fi

# ---------------------------------------------------------------------------
# Protected-path check: the review agent must not approve PRs that touch
# sensitive paths. If the PR modifies any of these, downgrade "approve" to
# "comment" so only a human can grant approval. This is the sole enforcement
# point — the code agent is free to propose changes to any path.
# ---------------------------------------------------------------------------
DOWNGRADED=false
fail_rereview_safety_check() {
  local detail="$1"
  local task_failure="${2:-false}"
  local notice
  local modified_result

  if [[ "${task_failure}" = "true" ]]; then
    echo "::error::${detail} — automatic re-review approval unavailable; requiring human review" >&2
    REREVIEW_SAFETY_CHECK_FAILED=true
  else
    echo "::warning::${detail} — automatic re-review approval unavailable; requiring human review" >&2
  fi
  notice=$'\n\n---\n\n> **Automatic re-review approval unavailable** — required safety checks could not be completed.\n> A human reviewer must evaluate this PR.'
  modified_result=$(mktemp)
  CLEANUP_FILES+=("${modified_result}")
  jq --arg notice "${notice}" \
    '.action = "comment" | .body = ((.body // "") + $notice)' \
    "${RESULT_FILE}" > "${modified_result}"
  RESULT_FILE="${modified_result}"
  ACTION="comment"
  DOWNGRADED=true
}

# A protected-path finding is never eligible for automatic approval, even when
# severity filtering would otherwise remove it or the configured path list is
# empty. The finding category is the agent's explicit safety signal.
if [[ "${ACTION}" = "approve" ]] \
    && jq -e '[.findings[]? | select(.category == "protected-path")] | length > 0' "${UNFILTERED_RESULT_FILE}" >/dev/null; then
  fail_rereview_safety_check "Protected-path finding present in review result"
fi

if [ "${ACTION}" = "approve" ]; then
  REREVIEW_SAFETY_CHECK_READY=true
  REVIEW_ACTIVE_PROTECTED_PATHS=()
  # harness/review.yaml always sets REVIEW_PROTECTED_PATHS (with a default,
  # overridable per-repo via harness composition), so an unset value here
  # indicates a genuine misconfiguration rather than an intentional opt-out.
  if [[ "${REVIEW_PROTECTED_PATHS+set}" != "set" ]]; then
    if [[ "${REREVIEW_SAFETY_CANDIDATE}" = "true" ]]; then
      fail_rereview_safety_check "REVIEW_PROTECTED_PATHS is not set" true
      REREVIEW_SAFETY_CHECK_READY=false
    else
      echo "::error::REVIEW_PROTECTED_PATHS is not set — check harness/review.yaml" >&2
      exit 1
    fi
  fi

  if [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" && -z "${REVIEW_PROTECTED_PATHS:-}" ]]; then
    # Explicitly empty — operator has opted out of protected-path
    # enforcement for this repo. Distinct from comma-noise below, which
    # is treated as a likely misconfiguration rather than an intentional
    # opt-out.
    echo "::notice::REVIEW_PROTECTED_PATHS is explicitly empty — protected-path enforcement disabled"
    REVIEW_ACTIVE_PROTECTED_PATHS=()
  elif [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" ]]; then
    IFS=',' read -ra REVIEW_ACTIVE_PROTECTED_PATHS <<< "${REVIEW_PROTECTED_PATHS}"
    # Trim leading/trailing whitespace and drop empty entries.
    trimmed=()
    for entry in "${REVIEW_ACTIVE_PROTECTED_PATHS[@]}"; do
      entry="$(echo "${entry}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -n "${entry}" ]] && trimmed+=("${entry}")
    done
    REVIEW_ACTIVE_PROTECTED_PATHS=()
    [[ ${#trimmed[@]} -gt 0 ]] && REVIEW_ACTIVE_PROTECTED_PATHS=("${trimmed[@]}")
    unset trimmed entry
    if [[ ${#REVIEW_ACTIVE_PROTECTED_PATHS[@]} -eq 0 ]]; then
      # Sanitize before interpolating into a workflow command.
      sanitized_paths="${REVIEW_PROTECTED_PATHS//$'\n'/}"
      sanitized_paths="${sanitized_paths//$'\r'/}"
      sanitized_paths="${sanitized_paths//%/}"
      sanitized_paths="${sanitized_paths//:/}"
      invalid_paths_message="REVIEW_PROTECTED_PATHS=\"${sanitized_paths}\" contains no valid path entries after trimming"
      unset sanitized_paths
      if [[ "${REREVIEW_SAFETY_CANDIDATE}" = "true" ]]; then
        fail_rereview_safety_check "${invalid_paths_message}" true
        REREVIEW_SAFETY_CHECK_READY=false
      else
        echo "::error::${invalid_paths_message} — likely misconfigured (stray/consecutive commas?). Refusing to continue (fail-closed)." >&2
        exit 1
      fi
      unset invalid_paths_message
    fi
  fi

  # PR-files fetch and the empty-result guard are an independent safety
  # net (refuse to approve if we can't establish what changed) and must
  # run regardless of whether protected-path enforcement itself is
  # enabled — only the pattern-matching loop below is gated on a
  # non-empty REVIEW_ACTIVE_PROTECTED_PATHS.
  if [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" ]]; then
    if PR_FILES=$(forge_get_pr_files); then
      PR_FILES_FETCH_FAILED=false
    else
      PR_FILES_FETCH_FAILED=true
      PR_FILES=""
    fi
  fi
  if [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" ]] \
      && { [ "${PR_FILES_FETCH_FAILED}" = true ] || [ -z "${PR_FILES}" ]; }; then
    # An empty file list may be a transient forge data race. Issue #2093
    # found empty results correlated with recent merge-commit updates and
    # hypothesized asynchronous diff computation, but the exact mechanism
    # is not an established forge API contract. Retry once before refusing
    # to approve, so we don't fail a genuinely non-empty PR.
    echo "::notice::PR files came back empty; retrying once in case of a transient forge data race (forge_get_pr_files)" >&2
    sleep 10
    if PR_FILES=$(forge_get_pr_files); then
      PR_FILES_FETCH_FAILED=false
    else
      PR_FILES_FETCH_FAILED=true
      PR_FILES=""
    fi
  fi
  if [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" ]] \
      && { [ "${PR_FILES_FETCH_FAILED}" = true ] || [ -z "${PR_FILES}" ]; }; then
    if [[ "${REREVIEW_SAFETY_CANDIDATE}" = "true" ]]; then
      fail_rereview_safety_check "Failed to fetch PR files or PR has no changed files" true
      REREVIEW_SAFETY_CHECK_READY=false
    else
      echo "::error::Failed to fetch PR files or PR has no changed files — refusing to approve (forge_get_pr_files)" >&2
      exit 1
    fi
  fi

  if [[ "${REREVIEW_SAFETY_CHECK_READY}" = "true" && ${#REVIEW_ACTIVE_PROTECTED_PATHS[@]} -gt 0 ]]; then
    PROTECTED_MATCHES=""
    while IFS= read -r file; do
      [ -z "${file}" ] && continue
      for pattern in "${REVIEW_ACTIVE_PROTECTED_PATHS[@]}"; do
        if [[ "${file}" == "${pattern}"* ]]; then
          PROTECTED_MATCHES="${PROTECTED_MATCHES}${file}"$'\n'
          break
        fi
      done
    done <<< "${PR_FILES}"

    if [ -n "${PROTECTED_MATCHES}" ]; then
      echo "PR touches protected paths — downgrading approve to comment"
      echo "${PROTECTED_MATCHES}" | sed '/^$/d' | sed 's/^/  /'

      PROTECTED_NOTICE=$'\n\n---\n\n'
      PROTECTED_NOTICE+=$'> **Protected paths detected** — this PR modifies files under one or more\n'
      PROTECTED_NOTICE+=$'> protected paths. The review agent cannot approve PRs that touch these paths.\n'
      PROTECTED_NOTICE+=$'> A human reviewer must approve this PR.\n'
      PROTECTED_NOTICE+=$'>\n'
      PROTECTED_NOTICE+=$'> Protected files in this PR:\n'
      while IFS= read -r f; do
        [ -z "${f}" ] && continue
        PROTECTED_NOTICE+="> - \`${f}\`"$'\n'
      done <<< "${PROTECTED_MATCHES}"

      # Rewrite the result file with downgraded action and appended notice.
      MODIFIED_RESULT=$(mktemp)
      CLEANUP_FILES+=("${MODIFIED_RESULT}")
      jq --arg notice "${PROTECTED_NOTICE}" \
        '.action = "comment" | .body = (.body + $notice)' \
        "${RESULT_FILE}" > "${MODIFIED_RESULT}"
      RESULT_FILE="${MODIFIED_RESULT}"
      DOWNGRADED=true
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Security floor: a PR that touches a security-sensitive path never scores
# below 2 (moderate). A file added, changed or deleted under such a path
# touches it, and so does one renamed into or out of it: PR_FILES lists a
# rename's old path beside the new one. The floor is computed here from the
# changed files, so it does not depend on the sub-agent, and is written into
# the result before the risk verdict gate, so the gate, the risk label and
# the sticky comment all use the same score. Same list and match as
# risk-tier1.sh (post-review-test.sh pins the two lists equal). PR_FILES is
# already fetched on the approve path; other actions fetch it here, with the
# same single retry for the transient empty list (#2093).
# ---------------------------------------------------------------------------
if jq -e '.risk_assessment | type == "object"' "${RESULT_FILE}" >/dev/null 2>&1; then
  RISK_FLOOR=1
  SECURITY_PATTERNS=(
    "mint/" "auth/" "oidc/" "rbac/" "permissions/"
    "secrets/" "crypto/" "token/" "tokens/" "trust/"
    "policies/"
  )
  if [ -z "${PR_FILES:-}" ]; then
    PR_FILES=$(forge_get_pr_files) || PR_FILES=""
    if [ -z "${PR_FILES}" ]; then
      echo "::notice::PR files came back empty; retrying once in case of a transient forge data race (forge_get_pr_files)" >&2
      sleep 10
      PR_FILES=$(forge_get_pr_files) || PR_FILES=""
    fi
  fi
  if [ -z "${PR_FILES}" ]; then
    # Fail closed, as risk-tier1.sh does: no file list means nothing was
    # measured, never a PR with zero risky files. The review is still
    # posted — only the score is held at the security floor.
    echo "::warning::Could not fetch PR files — treating the change as security-sensitive (risk floor 2)"
    RISK_FLOOR=2
  else
    while IFS= read -r file; do
      [ -z "${file}" ] && continue
      for pattern in "${SECURITY_PATTERNS[@]}"; do
        if [[ "/${file}" == *"/${pattern}"* ]]; then
          RISK_FLOOR=2
          break 2
        fi
      done
    done <<< "${PR_FILES}"
  fi
  # The level is held as well as the score: the label follows the level, and
  # this script also runs on results the schema did not validate, where
  # "low" can sit beside an invalid score or one already at the floor.
  if [[ "${RISK_FLOOR}" -eq 2 ]] \
      && jq -e '.risk_assessment | .score == 1 or .level == "low"' "${RESULT_FILE}" >/dev/null; then
    echo "Risk raised to the security floor: moderate (2/5)"
    FLOORED_RESULT=$(mktemp)
    CLEANUP_FILES+=("${FLOORED_RESULT}")
    jq '.risk_assessment |= ((if .score == 1 then .score = 2 else . end) | .level = "moderate")' \
      "${RESULT_FILE}" > "${FLOORED_RESULT}"
    RESULT_FILE="${FLOORED_RESULT}"
  fi
fi

# ---------------------------------------------------------------------------
# Risk verdict gate: when risk assessment is enabled, downgrade approve to
# comment if the risk score exceeds the threshold, the score is missing,
# or the assessment is degraded. Runs after protected-path check so both
# notices are appended when both gates trigger. The threshold is coerced
# to a number via --argjson for safe numeric comparison (--arg creates a
# string that compares as false with numbers in jq).
# ---------------------------------------------------------------------------
REVIEW_RISK_ASSESSMENT_ENABLED_RAW="${REVIEW_RISK_ASSESSMENT_ENABLED:-}"
if [[ "${REVIEW_RISK_ASSESSMENT_ENABLED_RAW}" =~ [[:cntrl:]] ]]; then
  echo "::error::REVIEW_RISK_ASSESSMENT_ENABLED contains control characters (only printable ASCII allowed)"
  exit 1
fi
case "${REVIEW_RISK_ASSESSMENT_ENABLED_RAW}" in
  true) ;;
  false) echo "Risk assessment disabled (REVIEW_RISK_ASSESSMENT_ENABLED=false)" ;;
  "") ;;
  *)
    SAFE_ENABLED=$(printf '%s' "${REVIEW_RISK_ASSESSMENT_ENABLED_RAW}" | tr -dc '[:print:]')
    SAFE_ENABLED="${SAFE_ENABLED//::/}"
    SAFE_ENABLED="${SAFE_ENABLED//%/%25}"
    echo "::error::REVIEW_RISK_ASSESSMENT_ENABLED='${SAFE_ENABLED}' is unrecognized (expected 'true' or 'false')"
    exit 1
  ;;
esac
if [ "${REVIEW_RISK_ASSESSMENT_ENABLED_RAW}" = "true" ]; then
  THRESHOLD="${REVIEW_RISK_VERDICT_THRESHOLD:-4}"
  # Validate threshold is an integer 1-6; 6 disables the gate entirely (opt-out)
  if [[ ! "${THRESHOLD}" =~ ^[1-6]$ ]]; then
    SAFE_THRESHOLD=$(printf '%s' "${THRESHOLD}" | tr -dc '[:print:]')
    SAFE_THRESHOLD="${SAFE_THRESHOLD//::/}"
    SAFE_THRESHOLD="${SAFE_THRESHOLD//%/%25}"
    echo "::error::REVIEW_RISK_VERDICT_THRESHOLD='${SAFE_THRESHOLD}' is invalid (expected integer 1-6)"
    exit 1
  fi

  HAS_RISK_ASSESSMENT=$(jq 'has("risk_assessment")' "${RESULT_FILE}")

  # Defense-in-depth: normalize structurally invalid risk_assessment to
  # absent. The harness validation_loop (review-result.schema.json) runs
  # before this post-script executes, so well-formed pipelines reject
  # malformed assessments during validation. This block guards against
  # direct script invocation (tests, debugging) and future schema changes
  # that might relax the risk_assessment constraint.
  if [ "${HAS_RISK_ASSESSMENT}" = "true" ]; then
    RISK_STRUCT_VALID=$(jq '
      .risk_assessment | type == "object"
      and has("score") and (.score | type == "number" and floor == . and . >= 1 and . <= 5)
      and has("level") and (.level | type == "string")
      and has("rationale") and (.rationale | type == "string")
    ' "${RESULT_FILE}")
    if [ "${RISK_STRUCT_VALID}" != "true" ]; then
      echo "::warning::risk_assessment is structurally invalid — normalizing to absent for fail-closed handling"
      NORMALIZED_RESULT=$(mktemp)
      CLEANUP_FILES+=("${NORMALIZED_RESULT}")
      jq 'del(.risk_assessment)' "${RESULT_FILE}" > "${NORMALIZED_RESULT}"
      RESULT_FILE="${NORMALIZED_RESULT}"
      HAS_RISK_ASSESSMENT="false"
    fi
  fi

  # Detect a failed Tier 2 deepen independently of the sub-agent, which
  # cannot see REVIEW_GIT_FETCH_DEPTH. Unset-only default (not `:-`),
  # mirroring pre-review.src.sh: an explicit empty value skips deepening.
  # Checked at every threshold: the gate uses it only when it is on, but the
  # risk label and sticky comment mark the score as degraded either way.
  TIER2_DEEPEN_FAILED=false
  if [ "${REVIEW_GIT_FETCH_DEPTH-0}" = "0" ]; then
    RISK_TARGET_DIR="${REPO_DIR:-${GITHUB_WORKSPACE:-.}/target-repo}"
    if [ -d "${RISK_TARGET_DIR}" ]; then
      RISK_SHALLOW_STATUS=0
      RISK_SHALLOW_OUTPUT=$(git -C "${RISK_TARGET_DIR}" rev-parse --is-shallow-repository 2>/dev/null) || RISK_SHALLOW_STATUS=$?
      # Only exit 0 with exactly "false" proves full history; fail closed.
      if [ "${RISK_SHALLOW_STATUS}" -ne 0 ] || [ "${RISK_SHALLOW_OUTPUT}" != "false" ]; then
        TIER2_DEEPEN_FAILED=true
      fi
    fi
  fi

  # Threshold=6 disables the verdict gate entirely (informational scoring only).
  # Missing, degraded, invalid, and high scores all pass through as-is when
  # disabled — risk labels and comments still apply but do not gate the verdict.
  if [ "${THRESHOLD}" = "6" ]; then
    echo "Risk verdict gate disabled (REVIEW_RISK_VERDICT_THRESHOLD=6) — informational scoring only"
  else
    # -----------------------------------------------------------------------
    # Evaluate risk status once — shared between approve and comment actions.
    # -----------------------------------------------------------------------
    RISK_STATUS="ok"
    RISK_NOTICE=""

    if [ "${HAS_RISK_ASSESSMENT}" != "true" ]; then
      RISK_STATUS="missing"
      RISK_NOTICE=$'\n\n---\n\n'
      RISK_NOTICE+=$'> **Risk assessment missing** — risk assessment is enabled but no score was\n'
      RISK_NOTICE+=$'> produced. A human reviewer must evaluate this PR.\n'
    else
      RISK_HAS_DEGRADED=$(jq '.risk_assessment | has("degraded")' "${RESULT_FILE}")
      RISK_HAS_SCORE=$(jq '.risk_assessment | has("score")' "${RESULT_FILE}")

      if [ "${TIER2_DEEPEN_FAILED}" = "true" ]; then
        RISK_STATUS="degraded"
        RISK_NOTICE=$'\n\n---\n\n'
        RISK_NOTICE+=$'> **Risk assessment degraded** — the risk score was not fully computed\n'
        RISK_NOTICE+="> (tier2-deepen-failed). A human reviewer must evaluate this PR."$'\n'
      elif [ "${RISK_HAS_DEGRADED}" = "true" ]; then
        # Same rule as the label and the sticky header below: the reason is
        # the sub-agent's text, so it is shown only when it is a plain slug.
        RISK_DEGRADED_REASON=$(jq -r '.risk_assessment.degraded | strings' "${RESULT_FILE}")
        [[ "${RISK_DEGRADED_REASON}" =~ ^[a-z0-9-]{1,32}$ ]] || RISK_DEGRADED_REASON="unspecified"
        RISK_STATUS="degraded"
        RISK_NOTICE=$'\n\n---\n\n'
        RISK_NOTICE+=$'> **Risk assessment degraded** — the risk score was not fully computed\n'
        RISK_NOTICE+="> (${RISK_DEGRADED_REASON}). A human reviewer must evaluate this PR."$'\n'
      elif [ "${RISK_HAS_SCORE}" != "true" ]; then
        RISK_STATUS="missing_score"
        RISK_NOTICE=$'\n\n---\n\n'
        RISK_NOTICE+=$'> **Risk score missing** — risk assessment is present but contains no\n'
        RISK_NOTICE+=$'> score. A human reviewer must evaluate this PR.\n'
      else
        # Validate score type in jq to prevent bash $(jq -r) re-canonicalization:
        # strings ("1\n"), arrays, objects, null, booleans, and floats (1.5) are
        # all rejected before they reach bash. Only integer numbers 1–5 pass.
        SCORE_VALID=$(jq '.risk_assessment | has("score") and (.score | type == "number" and floor == . and . >= 1 and . <= 5)' "${RESULT_FILE}")
        if [ "${SCORE_VALID}" != "true" ]; then
          RISK_STATUS="invalid"
          echo "::warning::Risk assessment score is invalid (expected integer 1-5)"
          RISK_NOTICE=$'\n\n---\n\n'
          RISK_NOTICE+="> **Risk score invalid** — the risk assessment produced an invalid"$'\n'
          RISK_NOTICE+=$'> score. A human reviewer must evaluate this PR.\n'
        else
          RISK_SCORE=$(jq -r '.risk_assessment.score' "${RESULT_FILE}")
          THRESHOLD_CHECK=$(jq -n --argjson score "${RISK_SCORE}" --argjson threshold "${THRESHOLD}" '$score >= $threshold')
          if [ "${THRESHOLD_CHECK}" = "true" ]; then
            RISK_STATUS="high"
            RISK_NOTICE=$'\n\n---\n\n'
            RISK_NOTICE+="> **Risk score ${RISK_SCORE}/5** — this PR has a risk score at or above the"$'\n'
            RISK_NOTICE+="> threshold (${THRESHOLD}). Automatic approval is not permitted for high-risk PRs."$'\n'
            RISK_NOTICE+=$'> A human reviewer must evaluate this PR.\n'
          fi
        fi
      fi
    fi

    # Apply risk gate or notice based on action
    if [ -n "${RISK_NOTICE}" ]; then
      if [ "${ACTION}" = "approve" ]; then
        echo "Risk gate triggered (${RISK_STATUS}) — downgrading approve to comment"
        RISK_MODIFIED_RESULT=$(mktemp)
        CLEANUP_FILES+=("${RISK_MODIFIED_RESULT}")
        jq --arg notice "${RISK_NOTICE}" \
          '.action = "comment" | .risk_gated = true | .body = (.body + $notice)' \
          "${RESULT_FILE}" > "${RISK_MODIFIED_RESULT}"
        RESULT_FILE="${RISK_MODIFIED_RESULT}"
        DOWNGRADED=true
      elif [ "${ACTION}" = "comment" ]; then
        echo "Agent chose comment — appending risk notice (${RISK_STATUS}) to review body"
        COMMENT_MODIFIED=$(mktemp)
        CLEANUP_FILES+=("${COMMENT_MODIFIED}")
        jq --arg notice "${RISK_NOTICE}" \
          '.body = (.body + $notice)' \
          "${RESULT_FILE}" > "${COMMENT_MODIFIED}"
        RESULT_FILE="${COMMENT_MODIFIED}"
      fi
    fi

  fi
fi

if [[ "${REREVIEW_SAFETY_CANDIDATE}" = "true" ]]; then
  if [[ "${DOWNGRADED}" = "true" ]]; then
    ACTION="$(jq -r '.action // "comment"' "${RESULT_FILE}")"
  else
    ACTION="${REREVIEW_ORIGINAL_ACTION}"
  fi
fi

# ---------------------------------------------------------------------------
# Label-actions validation: the review agent may recommend contextual labels
# (e.g. area/api, priority/high). Validate them here so the label reason
# appears in the review body. Actual label API calls happen after posting.
# ---------------------------------------------------------------------------
is_control_label() {
  label_is_reserved_or_legacy_control "$1"
}

remove_stale_risk_labels() {
  local keep="${1:-}"
  local keep_degraded="${2:-}"
  for stale_risk in "risk/low" "risk/moderate" "risk/elevated" "risk/high" "risk/critical" \
    "fs:review:risk/low" "fs:review:risk/moderate" "fs:review:risk/elevated" \
    "fs:review:risk/high" "fs:review:risk/critical" "fs:review:risk/degraded"; do
    [[ -n "${keep}" && ( "risk/${keep}" == "${stale_risk}" || "fs:review:risk/${keep}" == "${stale_risk}" ) ]] && continue
    [[ -n "${keep_degraded}" && "fs:review:risk/degraded" == "${stale_risk}" ]] && continue
    forge_remove_label_edit "${stale_risk}"
  done
}

VALIDATED_LABEL_ADDS=()
VALIDATED_LABEL_REMOVES=()
LABEL_REASON=""

HAS_LABEL_ACTIONS=$(jq 'has("label_actions")' "${RESULT_FILE}")
if [[ "${HAS_LABEL_ACTIONS}" == "true" ]]; then
  LABEL_REASON=$(jq -r '.label_actions.reason' "${RESULT_FILE}")
  LABEL_COUNT=$(jq '.label_actions.actions | length' "${RESULT_FILE}")

  echo "Validating ${LABEL_COUNT} label action(s)..."

  # Fetch existing repo labels once.
  EXISTING_LABELS=$(forge_list_repo_labels)

  label_exists() {
    local label="$1"
    echo "${EXISTING_LABELS}" | grep -qFx "${label}"
  }

  for i in $(seq 0 $((LABEL_COUNT - 1))); do
    LA_ACTION=$(jq -r ".label_actions.actions[${i}].action" "${RESULT_FILE}")
    LA_LABEL=$(jq -r ".label_actions.actions[${i}].label" "${RESULT_FILE}")

    # Decide on the values as given; print only _gha_sanitize copies.
    LA_ACTION_SHOWN=$(_gha_sanitize "${LA_ACTION}")
    LA_LABEL_SHOWN=$(_gha_sanitize "${LA_LABEL}")

    # Leading/trailing whitespace is rejected: forges (notably GitLab) trim
    # it, so " fullsend-fix-budget/2" would evade is_control_label yet still
    # act on the real control label.
    if label_has_edge_whitespace "${LA_LABEL}" || label_has_double_colon "${LA_LABEL}" \
        || [[ ! "${LA_LABEL}" =~ ^[a-zA-Z0-9._/:\ +\-]+$ ]]; then
      echo "::warning::Refused label '${LA_LABEL_SHOWN}' -- contains invalid characters, a double colon, or leading/trailing whitespace"
      continue
    fi

    if is_control_label "${LA_LABEL}"; then
      echo "::warning::Refused to ${LA_ACTION_SHOWN} control label '${LA_LABEL}' -- control labels are managed by the review pipeline"
      continue
    fi

    case "${LA_ACTION}" in
      add)
        if ! label_exists "${LA_LABEL}"; then
          echo "::warning::Skipping label '${LA_LABEL}' -- does not exist in repo (will not auto-create)"
          continue
        fi
        VALIDATED_LABEL_ADDS+=("${LA_LABEL}")
        ;;
      remove)
        VALIDATED_LABEL_REMOVES+=("${LA_LABEL}")
        ;;
      *)
        echo "::warning::Unknown label action '${LA_ACTION_SHOWN}' for label '${LA_LABEL}'"
        ;;
    esac
  done

  # Append label reason to body if any labels validated.
  VALIDATED_COUNT=$(( ${#VALIDATED_LABEL_ADDS[@]} + ${#VALIDATED_LABEL_REMOVES[@]} ))
  if [[ "${VALIDATED_COUNT}" -gt 0 ]]; then
    LABEL_NOTICE=$'\n\n---\n'"**Labels:** ${LABEL_REASON}"
    LABEL_MODIFIED_RESULT=$(mktemp)
    CLEANUP_FILES+=("${LABEL_MODIFIED_RESULT}")
    jq --arg notice "${LABEL_NOTICE}" \
      '.body = (.body + $notice)' \
      "${RESULT_FILE}" > "${LABEL_MODIFIED_RESULT}"
    RESULT_FILE="${LABEL_MODIFIED_RESULT}"
  fi
fi

# ---------------------------------------------------------------------------
# Append action-hints footer (request-changes only)
# ---------------------------------------------------------------------------

if [ "${ACTION}" = "request-changes" ] \
    && [[ "${LEGACY_UNKNOWN_MEDIUM_HOLD}" != "true" ]] \
    && [[ "${PRIOR_REJECT_HOLD}" != "true" ]]; then
  ACTION_HINTS_FOOTER=$'\n\n---\n**Next steps:**\n- `/fs-fix` — agent addresses review findings automatically\n- `/fs-fix <your instruction>` — agent fixes with your specific guidance\n- Push commits directly — review re-runs automatically on push\n- `/fs-fix-stop` — disable automatic fix runs for this PR'
  FOOTER_RESULT=$(mktemp)
  CLEANUP_FILES+=("${FOOTER_RESULT}")
  jq --arg footer "${ACTION_HINTS_FOOTER}" \
    '.body = (.body + $footer)' \
    "${RESULT_FILE}" > "${FOOTER_RESULT}"
  RESULT_FILE="${FOOTER_RESULT}"
fi

# ---------------------------------------------------------------------------
# Risk assessment: apply risk/* label and post breakdown comment.
# Risk level gates the review outcome when REVIEW_RISK_ASSESSMENT_ENABLED
# is true (see risk verdict gate above). Labels are applied regardless so
# the risk level is visible even when the gate downgrades the verdict.
# Applied BEFORE forge_post_review so labels land even when the review
# submission fails (e.g. 422 self-review in eval environments).
# Label logic is mirrored in post-review-test.sh — update both.
# ---------------------------------------------------------------------------
HAS_RISK=$(jq 'has("risk_assessment")' "${RESULT_FILE}")
if [[ "${HAS_RISK}" == "true" ]]; then
  RISK_LEVEL=$(jq -r '.risk_assessment.level' "${RESULT_FILE}")
  RISK_SCORE=$(jq -r '.risk_assessment.score' "${RESULT_FILE}")

  # Validate score is an integer 1-5.  Do NOT interpolate the raw value
  # into the workflow command — it failed validation and may contain
  # control sequences.
  if [[ ! "${RISK_SCORE}" =~ ^[1-5]$ ]]; then
    echo "::warning::Invalid risk score, defaulting to level-only"
    RISK_SCORE="?"
  fi

  # Sanitize level value (same pattern as lines 108-116)
  RISK_LEVEL="${RISK_LEVEL//$'\n'/}"
  RISK_LEVEL="${RISK_LEVEL//$'\r'/}"
  RISK_LEVEL="${RISK_LEVEL//%/}"
  RISK_LEVEL="${RISK_LEVEL//:/}"

  case "${RISK_LEVEL}" in
    low|moderate|elevated|high|critical) ;;
    *)
      echo "::warning::Invalid risk level '${RISK_LEVEL}', skipping risk label"
      RISK_LEVEL=""
      ;;
  esac

  # Degraded has the verdict gate's two sources, in the gate's order: the
  # runner's own failed Tier 2 deepen, then the field being present
  # (has("degraded")). The sub-agent's reason is never interpolated raw: it is
  # shown only when it is a plain slug, and replaced by a fixed one otherwise.
  RISK_DEGRADED=""
  if [[ "${TIER2_DEEPEN_FAILED:-false}" == "true" ]]; then
    RISK_DEGRADED="tier2-deepen-failed"
  elif jq -e '.risk_assessment | has("degraded")' "${RESULT_FILE}" >/dev/null 2>&1; then
    RISK_DEGRADED=$(jq -r '.risk_assessment.degraded | strings' "${RESULT_FILE}")
    [[ "${RISK_DEGRADED}" =~ ^[a-z0-9-]{1,32}$ ]] || RISK_DEGRADED="unspecified"
  fi

  if [[ -n "${RISK_LEVEL}" ]]; then
    # A marker that still applies stays on, like the level label: removing
    # and re-adding it would fire label events on every degraded review.
    remove_stale_risk_labels "${RISK_LEVEL}" "${RISK_DEGRADED}"

    # A degraded score is not a fully computed score. Mark it so consumers
    # that route or gate on risk can treat it as "no score" — the level
    # label alone is byte-identical to a fully computed one. The marker goes
    # on first, so a consumer triggered by the level label's event sees it.
    if [[ -n "${RISK_DEGRADED}" ]]; then
      echo "Applying fs:review:risk/degraded marker (${RISK_DEGRADED})"
      forge_create_label "fs:review:risk/degraded" "PR risk score is degraded (fallback)" "EDEDED"
      forge_add_label_edit "fs:review:risk/degraded"
    fi

    # Label color by level
    case "${RISK_LEVEL}" in
      low)      RISK_COLOR="0E8A16" ;;
      moderate) RISK_COLOR="FBCA04" ;;
      elevated) RISK_COLOR="E4A221" ;;
      high)     RISK_COLOR="D93F0B" ;;
      critical) RISK_COLOR="B60205" ;;
    esac

    echo "Applying fs:review:risk/${RISK_LEVEL} label"
    forge_create_label "fs:review:risk/${RISK_LEVEL}" "PR risk: ${RISK_LEVEL}" "${RISK_COLOR}"
    forge_add_label_edit "fs:review:risk/${RISK_LEVEL}"

    # Label writes are best effort. Retire the same-tier legacy label only
    # after the forge confirms that its replacement is on the PR.
    if risk_labels=$(forge_get_pr_labels) &&
      grep -Fxq "fs:review:risk/${RISK_LEVEL}" <<< "${risk_labels}" &&
      grep -Fxq "risk/${RISK_LEVEL}" <<< "${risk_labels}"; then
      forge_remove_label_edit "risk/${RISK_LEVEL}"
    fi

    # Post sticky risk comment
    RISK_RATIONALE=$(jq -r '(.risk_assessment.rationale // "No rationale provided.")[0:2000]' "${RESULT_FILE}" \
      | sed 's/<[^>]*>//g; s/!\[[^]]*\]([^)]*)//g; s/\[\([^]]*\)\]([^)]*)/\1/g; s/|/\\|/g')

    RISK_META=""
    [[ -n "${RISK_DEGRADED}" ]] && RISK_META+=" · degraded: ${RISK_DEGRADED}"

    RISK_COMMENT=$(jq -n \
      --arg score "${RISK_SCORE}" \
      --arg level "${RISK_LEVEL}" \
      --arg meta "${RISK_META}" \
      --arg rationale "${RISK_RATIONALE}" \
      -r '"**Risk Assessment: \($level) (\($score)/5)**\($meta)\n\n<details>\n<summary>Details</summary>\n\n\($rationale)\n\n</details>"')

    printf '%s' "${RISK_COMMENT}" | fullsend post-comment \
      --repo "${REPO}" \
      --number "${PR_NUMBER}" \
      --marker "<!-- fullsend:risk-assessment -->" \
      --token "${REVIEW_TOKEN}" \
      --result - >/dev/null 2>&1 || echo "::warning::Failed to post risk comment"
  else
    remove_stale_risk_labels
  fi
else
  remove_stale_risk_labels
fi


# Ledger accounting. Each open prior id gets one effective status, decided
# here and used by both the approval guard and the projection:
#   resolved_by_change  — rationale and evidence given, and no current
#                         finding carries the id. A finding that still
#                         carries the id at its stamped thread means the
#                         concern is still present, so the id stays open.
#   reclassified        — rationale and evidence given, and this review
#                         re-emits a finding with the same id (at its new
#                         severity or category, below threshold or not).
#                         Without that finding the id stays open: nothing
#                         else carries the new classification.
#   dismissed_by_human  — rationale and evidence given, the prior finding is
#                         not high or critical, and a verified dismissal
#                         thread contains its exact finding ID stamp.
#   open                — everything else, including a disposition aimed at
#                         a closed id (a human dismissal or a recorded fix is
#                         not the model's to undo).
# An open prior high or critical id always blocks approval, regardless of the
# configured finding-posting threshold. Re-emitting it lower without a
# supported reclassification is not a fix. The threshold controls what is
# posted, not whether an unresolved high/critical finding can be approved.
LEDGER_APPROVAL_BLOCKING_RANK="$(severity_rank high)"
LEDGER_REPORT="$(jq -c --argjson prior "${PRIOR_LEDGER}" --argjson dismissals "${HUMAN_DISMISSALS}" --argjson blocking_rank "${LEDGER_APPROVAL_BLOCKING_RANK}" --slurpfile unfiltered "${UNFILTERED_RESULT_FILE}" '
  def valid_id: type == "string" and test("^f_[A-Za-z0-9]+$");
  def nonempty: type == "string" and length > 0;
  def severity_rank:
    if . == "info" then 0
    elif . == "low" then 1
    elif . == "medium" then 2
    elif . == "high" then 3
    elif . == "critical" then 4
    else 1 end;
  def well_formed_disposition:
    type == "object"
    and (.id | valid_id)
    and (.status | IN("open", "resolved_by_change", "reclassified", "dismissed_by_human"))
    and (.rationale | type == "string")
    and (.evidence | type == "string");
  def supported: (.rationale | nonempty) and (.evidence | nonempty);
  def dismissal_verified($f):
    any($dismissals[]?.finding_ids[]?; . == $f.id);
  ($prior.open_ids) as $open
  | ([ $prior.closed[].id ]) as $closed
  | ([ (.dispositions // [])[] | select(well_formed_disposition) ]) as $given
  | ([ ($unfiltered[0].findings // [])[] | .id | select(valid_id) ]) as $current_ids
  | ([
      $open[]
      | . as $id
      | (($prior.findings | map(select(.id == $id)) | first) // {id: $id}) as $f
      | ($given | map(select(.id == $id)) | last) as $got
      | if $got == null then {id: $id, status: "open", why: "unanswered"}
        elif $got.status == "resolved_by_change" and ($got | supported) then
          if ($current_ids | index($id)) != null then {id: $id, status: "open", why: "resolved-still-reported"}
          else {id: $id, status: "resolved_by_change"} end
        elif $got.status == "reclassified" and ($got | supported) then
          if ($current_ids | index($id)) != null then {id: $id, status: "reclassified"}
          else {id: $id, status: "open", why: "reclassified-without-finding"} end
        elif $got.status == "dismissed_by_human" and ($got | supported) then
          if ($f.severity | IN("high", "critical")) then {id: $id, status: "open", why: "dismissed-high"}
          elif dismissal_verified($f) then {id: $id, status: "dismissed_by_human"}
          else {id: $id, status: "open", why: "dismissed-unverified"} end
        else {id: $id, status: "open"}
        end
    ]) as $effective
  | ([ $effective[] | select(.status == "open") | .id ]) as $still_open
  | {
      effective: [ $effective[] | {id, status} ],
      unanswered: [ $effective[] | select(.why == "unanswered") | .id ],
      reclassified_without_finding: [ $effective[] | select(.why == "reclassified-without-finding") | .id ],
      resolved_still_reported: [ $effective[] | select(.why == "resolved-still-reported") | .id ],
      dismissed_high: [ $effective[] | select(.why == "dismissed-high") | .id ],
      dismissed_unverified: [ $effective[] | select(.why == "dismissed-unverified") | .id ],
      blocking: [ $prior.findings[]
                  | select((.severity | severity_rank) >= $blocking_rank)
                  | select(.id as $id | $still_open | index($id) != null)
                  | .id ],
      ignored_closed: [ (.dispositions // [])[] | select(type == "object") | .id
                        | select(type == "string") | select(. as $id | $closed | index($id) != null) ] | unique
    }
' "${RESULT_FILE}")"
LEDGER_EFFECTIVE="$(jq -c '.effective' <<< "${LEDGER_REPORT}")"
UNANSWERED_IDS="$(jq -r '.unanswered | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${UNANSWERED_IDS}" ]]; then
  echo "::warning::No disposition recorded for prior finding id(s) ${UNANSWERED_IDS}; recorded as open"
fi
RECLASSIFIED_WITHOUT_FINDING_IDS="$(jq -r '.reclassified_without_finding | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${RECLASSIFIED_WITHOUT_FINDING_IDS}" ]]; then
  echo "::warning::Reclassified prior finding id(s) ${RECLASSIFIED_WITHOUT_FINDING_IDS} have no current finding with that id; recorded as open"
fi
RESOLVED_STILL_REPORTED_IDS="$(jq -r '.resolved_still_reported | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${RESOLVED_STILL_REPORTED_IDS}" ]]; then
  echo "::warning::Prior finding id(s) $(_gha_sanitize "${RESOLVED_STILL_REPORTED_IDS}") marked resolved_by_change are still reported at their review thread; recorded as open"
fi
DISMISSED_HIGH_IDS="$(jq -r '.dismissed_high | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${DISMISSED_HIGH_IDS}" ]]; then
  echo "::warning::dismissed_by_human is not accepted for high or critical prior finding id(s) ${DISMISSED_HIGH_IDS}; recorded as open"
fi
DISMISSED_UNVERIFIED_IDS="$(jq -r '.dismissed_unverified | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${DISMISSED_UNVERIFIED_IDS}" ]]; then
  echo "::warning::No resolved review thread from an eligible reviewer matches dismissed prior finding id(s) ${DISMISSED_UNVERIFIED_IDS}; recorded as open"
fi
IGNORED_CLOSED_IDS="$(jq -r '.ignored_closed | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${IGNORED_CLOSED_IDS}" ]]; then
  echo "::warning::Ignoring disposition for closed prior finding id(s) ${IGNORED_CLOSED_IDS}; a resolved or human-dismissed finding stays closed"
fi
BLOCKING_IDS="$(jq -r '.blocking | join(", ")' <<< "${LEDGER_REPORT}")"
if [[ -n "${BLOCKING_IDS}" && "${ACTION}" = "approve" ]]; then
  echo "::warning::Approval withheld: prior high/critical finding id(s) ${BLOCKING_IDS} are still open"
  LEDGER_NOTICE=$'\n\n> **Note:** Approval withheld. Earlier high or critical finding(s) are still open.'
  LEDGER_RESULT="$(mktemp)"
  CLEANUP_FILES+=("${LEDGER_RESULT}")
  jq --arg notice "${LEDGER_NOTICE}" \
    '.action = "comment" | .body = (.body + $notice)' \
    "${RESULT_FILE}" > "${LEDGER_RESULT}"
  RESULT_FILE="${LEDGER_RESULT}"
  ACTION="comment"
  DOWNGRADED=true
fi

# Re-review severity gate. A verified prior ledger means this is a re-review;
# do not let a newly discovered low/info finding start a fix run or block the
# PR. Prior high/critical findings remain blocking regardless of the posting
# threshold; prior medium findings block when they were actionable, or when
# actionable metadata is absent and the prior verdict requested changes.
# Explicitly advisory medium findings stay advisory. Carried actionable
# low/info findings remain blocking when they meet the configured threshold.
PRIOR_OPEN_BLOCKING_FINDINGS="$(jq -c --argjson effective "${LEDGER_EFFECTIVE}" --argjson rank "${REREVIEW_BLOCKING_RANK}" --argjson threshold "${threshold_rank}" --arg prior_action "${PRIOR_ACTION}" '
  def severity_rank:
    if . == "info" then 0
    elif . == "low" then 1
    elif . == "medium" then 2
    elif . == "high" then 3
    elif . == "critical" then 4
    else 1 end;
  [ .findings[]
    | select((.severity == "high" or .severity == "critical")
             or ((.severity | severity_rank) >= $rank)
             or ((.actionable // false) == true and (.severity | severity_rank) >= $threshold))
    | select(.id as $id | any($effective[]; .id == $id and .status == "open"))
    | select((.severity == "high" or .severity == "critical")
             or (.severity == "medium" and (
                   (.actionable // false) == true
                   or ((.actionable | type) != "boolean" and $prior_action == "request-changes")
                 ))
             or ((.actionable // false) == true and (.severity | severity_rank) >= $threshold))
    | {
        severity,
        category,
        file: (.file // "N/A"),
        description: (
          if (.description | type == "string" and length > 0) then .description
          else ("Previously reported finding remains open: "
            + .severity + " " + .category + " in " + (.file // "PR-level")
            + (if (.line | type) == "number" then ":" + (.line | tostring) else "" end) + ".")
          end
        ),
        id
      } + (if (.line | type) == "number" then {line} else {} end)
        + (if (.remediation | type == "string" and length > 0) then {remediation: .remediation} else {} end)
        + (if (.actionable | type) == "boolean" then {actionable} else {} end)
  ]
' <<< "${PRIOR_LEDGER}")"
PRIOR_OPEN_BLOCKING_COUNT="$(jq 'length' <<< "${PRIOR_OPEN_BLOCKING_FINDINGS}")"
PRIOR_OPEN_MEDIUM_PLUS_COUNT="$(jq '[.[] | select(.severity | IN("medium", "high", "critical"))] | length' <<< "${PRIOR_OPEN_BLOCKING_FINDINGS}")"
FINDING_COMMENT_LINKS='{}'
if [[ "${PRIOR_OPEN_BLOCKING_COUNT}" -gt 0 ]]; then
  FINDING_COMMENT_LINKS="$(forge_get_finding_comment_links)" || FINDING_COMMENT_LINKS='{}'
  if ! jq -e 'type == "object"' <<< "${FINDING_COMMENT_LINKS}" >/dev/null 2>&1; then
    FINDING_COMMENT_LINKS='{}'
  fi
fi
PRIOR_BLOCKING_SUMMARY="$(jq -r --argjson links "${FINDING_COMMENT_LINKS}" '
  map("- " + .severity + " " + .category + " at "
      + (.file // "PR-level")
      + (if (.line | type) == "number" then ":" + (.line | tostring) else "" end)
      + (if ($links[.id] | type) == "string" then
           " ([original inline comment](" + $links[.id] + "))"
         else ""
         end))
  | join("\n")
' <<< "${PRIOR_OPEN_BLOCKING_FINDINGS}")"
CURRENT_HIGH_CRITICAL_COUNT="$(jq -r '[.findings[]? | select(.severity | IN("high", "critical"))] | length' "${RESULT_FILE}")"

if [[ "${HAS_VALID_PRIOR_REVIEW}" = "true" ]]; then
  if [[ "${ACTION}" = "approve" || "${ACTION}" = "request-changes" ]] \
      && [[ "${CURRENT_HIGH_CRITICAL_COUNT}" -eq 0 ]] \
      && { [[ "${ACTION}" = "approve" ]] || [[ "${REREVIEW_CURRENT_MEDIUM_PLUS_COUNT}" -eq 0 ]]; } \
      && [[ "${PRIOR_OPEN_BLOCKING_COUNT}" -eq 0 ]] \
      && [[ "${DOWNGRADED}" = "false" ]] \
      && { [[ "${LEGACY_UNKNOWN_MEDIUM_HOLD}" = "true" ]] || [[ "${PRIOR_REJECT_HOLD}" = "true" ]]; }; then
    if [[ "${LEGACY_UNKNOWN_MEDIUM_HOLD}" = "true" ]]; then
      HOLD_NOTICE=$'\n\n> **Automatic re-review promotion withheld** — the prior projection has open medium-or-higher findings but no recorded prior verdict. A human reviewer must decide whether this PR is ready to merge; this legacy state will not start a fix loop.'
    else
      HOLD_NOTICE=$'\n\n> **Automatic re-review promotion withheld** — the prior review rejected this approach. A human reviewer must decide whether this PR is ready to merge.'
    fi
    HOLD_RESULT=$(mktemp)
    CLEANUP_FILES+=("${HOLD_RESULT}")
    jq --arg notice "${HOLD_NOTICE}" \
      '.action = "comment" | .body = ((.body // "") + $notice)' \
      "${RESULT_FILE}" > "${HOLD_RESULT}"
    RESULT_FILE="${HOLD_RESULT}"
    ACTION="comment"
    DOWNGRADED=true
  elif rereview_action_can_promote "${ACTION}" \
      && { [[ "${ACTION}" != "comment" ]] \
           || { [[ "${LEGACY_UNKNOWN_MEDIUM_HOLD}" != "true" ]] \
                && [[ "${PRIOR_REJECT_HOLD}" != "true" ]]; }; } \
      && [[ "${DOWNGRADED}" = "false" ]] \
      && [[ "${PRIOR_OPEN_BLOCKING_COUNT}" -eq 0 ]] \
      && [[ "${REREVIEW_CURRENT_MEDIUM_PLUS_COUNT}" -eq 0 ]]; then
    echo "New findings on a re-review are low/info only — changing '${ACTION}' to 'approve'"
    REREVIEW_RESULT=$(mktemp)
    CLEANUP_FILES+=("${REREVIEW_RESULT}")
    REREVIEW_NOTICE=$'\n\n> **Re-review note:** No findings at or above the effective blocking threshold remain open. New low/info findings do not block this review or start a fix run.'
    jq --arg notice "${REREVIEW_NOTICE}" --arg footer "${ACTION_HINTS_FOOTER:-}" --argjson prior_blocking "${PRIOR_OPEN_BLOCKING_FINDINGS}" \
      '.action = "approve"
       | if has("findings") then
           .findings |= map(
             . as $row
             | if ($row.severity | IN("low", "info"))
                  and ([ $prior_blocking[]?.id ] | index($row.id) == null)
               then $row | .actionable = false
               else $row
               end
           )
         else . end
       | .body = (((.body // "")
           | if $footer == "" then . else (split($footer) | join("")) end)
          + $notice)' \
      "${RESULT_FILE}" > "${REREVIEW_RESULT}"
    RESULT_FILE="${REREVIEW_RESULT}"
    ACTION="approve"
  elif [[ "${ACTION}" = "approve" || "${ACTION}" = "comment" ]] \
      && { [[ "${PRIOR_OPEN_BLOCKING_COUNT}" -gt 0 ]] || [[ "${CURRENT_HIGH_CRITICAL_COUNT}" -gt 0 ]]; }; then
    echo "Blocking current or prior findings remain — changing '${ACTION}' to 'request-changes'"
    REREVIEW_RESULT=$(mktemp)
    CLEANUP_FILES+=("${REREVIEW_RESULT}")
    if [[ "${CURRENT_HIGH_CRITICAL_COUNT}" -gt 0 && "${PRIOR_OPEN_BLOCKING_COUNT}" -gt 0 ]]; then
      REREVIEW_NOTICE=$'\n\n> **Re-review note:** Current high/critical findings and prior blocking findings must still be addressed.'
    elif [[ "${CURRENT_HIGH_CRITICAL_COUNT}" -gt 0 ]]; then
      REREVIEW_NOTICE=$'\n\n> **Re-review note:** Current high or critical findings must be addressed.'
    elif [[ "${PRIOR_OPEN_MEDIUM_PLUS_COUNT}" -gt 0 ]]; then
      REREVIEW_NOTICE=$'\n\n> **Re-review note:** One or more prior medium-or-higher findings remain open and must still be addressed.'
    else
      REREVIEW_NOTICE=$'\n\n> **Re-review note:** One or more prior blocking findings remain open and must still be addressed.'
    fi
    if [[ "${PRIOR_OPEN_BLOCKING_COUNT}" -gt 0 ]]; then
      REREVIEW_NOTICE+=$'\n\nBlocking prior findings:\n'
      REREVIEW_NOTICE+="${PRIOR_BLOCKING_SUMMARY}"
    fi
    if [[ -n "${ACTION_HINTS_FOOTER:-}" ]]; then
      REREVIEW_FOOTER="${ACTION_HINTS_FOOTER}"
    else
      REREVIEW_FOOTER=$'\n\n---\n**Next steps:**\n- `/fs-fix` — agent addresses review findings automatically\n- `/fs-fix <your instruction>` — agent fixes with your specific guidance\n- Push commits directly — review re-runs automatically on push\n- `/fs-fix-stop` — disable automatic fix runs for this PR'
    fi
    jq --arg notice "${REREVIEW_NOTICE}" --arg footer "${REREVIEW_FOOTER}" --argjson prior "${PRIOR_OPEN_BLOCKING_FINDINGS}" \
      '(.findings // []) as $current
       | .action = "request-changes"
       | .findings = ($current + [
           $prior[]
           | select(.id as $id | [$current[]?.id] | index($id) == null)
         ])
       | .body = ((.body // "") + $notice + $footer)' \
      "${RESULT_FILE}" > "${REREVIEW_RESULT}"
    RESULT_FILE="${REREVIEW_RESULT}"
    ACTION="request-changes"
  fi
fi

# Disclose findings the severity threshold withheld, so a filtered review is
# not mistaken for a clean pass (#1800). Runs after the re-review gate: a
# dropped finding the gate restored is published, so it is reconciled out of
# the count rather than reported as withheld.
if [[ -n "${THRESHOLD_HIDDEN_IDS:-}" ]]; then
  THRESHOLD_HIDDEN_COUNT="$(jq --argjson hidden "${THRESHOLD_HIDDEN_IDS}" '
    [ (.findings // [])[].id ] as $posted
    | [ $hidden[]
        | . as $id
        | select($id == null or ($posted | index($id) == null)) ]
    | length
  ' "${RESULT_FILE}")"
  if [[ "${THRESHOLD_HIDDEN_COUNT}" -gt 0 ]]; then
    if [[ "$(jq '(.findings // []) | length' "${RESULT_FILE}")" -eq 0 ]]; then
      THRESHOLD_NOTICE=$'\n\n---\n'"No findings at or above \`${EFFECTIVE_FINDING_SEVERITY_THRESHOLD}\` severity; ${THRESHOLD_HIDDEN_COUNT} lower-severity finding(s) were not posted."
    else
      THRESHOLD_NOTICE=$'\n\n---\n'"${THRESHOLD_HIDDEN_COUNT} finding(s) below the \`${EFFECTIVE_FINDING_SEVERITY_THRESHOLD}\` severity threshold were not posted."
    fi
    THRESHOLD_NOTICE_RESULT=$(mktemp)
    CLEANUP_FILES+=("${THRESHOLD_NOTICE_RESULT}")
    jq --arg notice "${THRESHOLD_NOTICE}" \
      '.body = ((.body // "") + $notice)' \
      "${RESULT_FILE}" > "${THRESHOLD_NOTICE_RESULT}"
    RESULT_FILE="${THRESHOLD_NOTICE_RESULT}"
  fi
fi

# Append a machine-readable projection only when every schema-validated finding
# can be represented safely. A lossy projection could turn a failed sub-agent
# into an apparently clean dimension on the next re-review. Challenger failures
# are non-dimensional and retain the pre-challenger findings. They are told
# apart by the failed sub-agent's name, which the pr-review skill puts at the
# start of the description ("The challenger sub-agent did not return
# findings: ..."), never by severity. Every other sub-agent-failure, at any
# severity and including one that names no sub-agent, suppresses the
# projection, even when the severity filter removed it (Sonnet-tier failures
# are recorded at info).
#
# The projection is the ledger: every current finding plus every prior
# finding not re-emitted, each with its id, and one {id, status} per prior
# id. A prior id whose disposition stays open keeps its prior severity and
# category; only a supported reclassification changes them. Closed
# findings keep their anchor so the next review can recognise
# them; the oldest closed entries are dropped past 100. Rationale and
# evidence stay in the human-readable comment and never enter the marker.
# Each finding carries a bounded summary of its concern so the next review
# can tell it apart from another defect at the same place (#2332). The
# summary is set when the id is first recorded and kept for the life of the
# id: a rewording, reclassification, or wrongly reused id does not replace it.
# Resolved entries drop it: a resolved id is never copied again, and the marker
# must stay small enough for the sticky comment. A human-dismissed entry keeps
# it: the next review copies that id only onto the same concern, and the
# dismissal holds only for a row that supplied it (#2520).
# A prior reject is a human-decision hold. The posted review may be changed to
# comment so it cannot itself reject the PR, but the ledger must retain reject
# until a human acts; otherwise the hold disappears on the next round.
LEDGER_ACTION="${ACTION}"
case "${ACTION}" in
  approve|request-changes|comment|reject)
    if [[ "${PRIOR_REJECT_HOLD}" = "true" ]]; then
      LEDGER_ACTION="reject"
    fi
    ;;
esac
PRIOR_FINDINGS_PROJECTION="$(jq -c --slurpfile unfiltered "${UNFILTERED_RESULT_FILE}" --argjson prior "${PRIOR_LEDGER}" --argjson effective "${LEDGER_EFFECTIVE}" --arg ledger_action "${LEDGER_ACTION}" --argjson allowed_categories "$(review_dimension_categories_json)" '
  def allowed_category: IN($allowed_categories[]);
  def safe_path:
    type == "string" and length > 0 and . != "N/A" and
    test("^[ -~]+$") and
    (test("(^/|/$|//|(^|/)\\.\\.?(/|$)|[\\\\\\r\\n<>])") | not);
  def non_dimensional_category:
    type == "string" and IN(
      "protected-path", "provenance-warning", "scope-authorization-implicit"
    );
  def challenger_failure:
    .category == "sub-agent-failure" and
    (.description | type == "string" and startswith("The challenger sub-agent did not return findings:"));
  def non_dimensional_finding:
    (.category | non_dimensional_category) or challenger_failure;
  def projectable:
    (.category | type == "string" and allowed_category) and (.file == "N/A" or (.file | safe_path));
  def closed_status: IN("resolved_by_change", "dismissed_by_human");
  ([ $prior.findings[]?.id?, ($unfiltered[0].findings // [])[]?.id?, (.dispositions // [])[]?.id? ]
    | map(select(type == "string" and test("^f_[A-Za-z0-9]+$"))) | unique) as $known_ids
  |
  # Bounded concern summary: printable ASCII without angle brackets or
  # finding ids (known or minted-shaped), whitespace collapsed, at most 160
  # characters. pre-review accepts nothing else, so the marker stays valid.
  def concern_summary:
    if type != "string" then null else
      gsub("[^ -~]"; " ") | gsub("[<>]"; " ")
      | reduce $known_ids[] as $k (.; gsub("\\b" + $k + "\\b"; " "))
      | gsub("\\bf_[0-9a-f]{16}\\b"; " ")
      | gsub(" +"; " ") | sub("^ "; "") | .[0:160] | sub(" $"; "")
      | if length == 0 then null else . end
    end;
  def project_finding:
    {
      severity,
      category,
      file: (if .file == "N/A" then null else .file end),
      id
    } + (if (.line | type) == "number" then {line} else {} end)
      + (if (.actionable | type) == "boolean" then {actionable} else {} end)
      + (if (.dimension | type == "string" and test("^[a-z0-9][a-z0-9-]{0,63}$")) then {dimension} else {} end)
      + ((.summary | concern_summary) as $s | if $s == null then {} else {summary: $s} end);
  def is_closed($accounted; $id):
    [$accounted[] | select(.id == $id and (.status | closed_status))] | length > 0;
  def is_dismissed($accounted; $id):
    any($accounted[]; .id == $id and .status == "dismissed_by_human");
  (.findings // []) as $findings
  | ($findings | map(select(non_dimensional_finding | not))) as $dimension_findings
  | (($unfiltered[0].findings // [])
      | any(.[]; .category == "sub-agent-failure" and (non_dimensional_finding | not))) as $dimension_failed
  | (($unfiltered[0].findings // [])
      | map(select((non_dimensional_finding | not) and projectable))
      | map(
          . as $raw
          | (($findings | map(select(.id == $raw.id)) | first) // null) as $normalized
          | if $normalized != null then
              $raw + (if ($normalized.actionable | type) == "boolean" then {actionable: $normalized.actionable} else {} end)
            else $raw
            end
        )) as $ledger_findings
  | if (.action | IN("approve", "request-changes", "comment", "reject"))
      and ($dimension_findings | all(.[]; projectable))
      and ($dimension_failed | not) then
      ($effective) as $answered
      | ([ $prior.closed[] | {id, status} ]) as $carried
      | ($answered + $carried) as $accounted
      | ([ $ledger_findings[] | select(is_closed($accounted; .id) | not)
           | . as $row
           | (($prior.findings | map(select(.id == $row.id)) | first) // null) as $p
           | (($answered | map(select(.id == $row.id)) | first) // null) as $a
           | if $p != null and ($a == null or $a.status == "open")
             then $row + {severity: $p.severity, category: $p.category}
               + (if ($p.actionable | type) == "boolean" then {actionable: $p.actionable} else {} end)
             else $row end
           | .summary = (if ($p.summary | concern_summary) != null then $p.summary else .description end)
           | project_finding ]) as $current
      | ([ $current[].id ]) as $current_ids
      | ([ $prior.findings[] | select(.id as $id | $current_ids | index($id) == null) | project_finding ]) as $carried_findings
      | ([ $carried_findings[] | select(is_closed($accounted; .id) | not) ]) as $carried_open
      | ([ $prior.closed[] | select(.id as $id | $current_ids | index($id) == null) | project_finding ]) as $older_closed
      | ([ $carried_findings[] | select(is_closed($accounted; .id)) | select(.id as $id | [$prior.closed[].id] | index($id) == null) ]) as $newly_closed
      | ($older_closed + $newly_closed | if length > 100 then .[(length - 100):] else . end
         | map(if is_dismissed($accounted; .id) then . else del(.summary) end)) as $carried_closed
      | ([ $carried_closed[].id ]) as $kept_closed
      | {
          version: 2,
          action: $ledger_action,
          findings: ($current + $carried_open + $carried_closed)
        }
        + (if ($accounted | length) > 0 then
             {dispositions: [ $accounted[] | select((.status | closed_status | not) or (.id as $id | $kept_closed | index($id) != null)) ]}
           else {} end)
    else empty
    end
' "${RESULT_FILE}")"
PROJECTION_MARKER=""
if [[ -n "${PRIOR_FINDINGS_PROJECTION}" ]]; then
  PRIOR_FINDINGS_ENCODED="$(printf '%s' "${PRIOR_FINDINGS_PROJECTION}" | base64 | tr -d '\n')"
  PROJECTION_MARKER="<!-- fullsend:review-findings-v2:${PRIOR_FINDINGS_ENCODED} -->"
fi
# Finding ids are ledger keys, not prose. The skill tells the model not to
# print them, and this pass makes that true regardless: every id this run
# knows (prior ledger, current findings, dispositions) and anything shaped
# like a minted id is removed from the visible body and from each finding's
# description and remediation, which fullsend posts as inline comments. The
# projection marker below and the inline stamps fullsend adds are built
# from the JSON ids, not from this text, so they keep them.
KNOWN_FINDING_IDS="$(jq -c --argjson prior "${PRIOR_LEDGER}" --argjson supplied "${SUPPLIED_FINDING_IDS}" '
  [ $prior.findings[]?.id?, .findings[]?.id?, .dispositions[]?.id?, $supplied[]? ]
  | map(select(type == "string" and test("^f_[A-Za-z0-9]+$"))) | unique
' "${RESULT_FILE}")"
LEAKED_FINDING_IDS="$(jq -r --argjson known "${KNOWN_FINDING_IDS}" '
  [ (.body // ""), (.findings[]? | .description // "", .remediation // "") ]
  | map(select(type == "string"))
  | map([ scan("\\b(f_[A-Za-z0-9]+)\\b|(?<![A-Za-z0-9_])_(f_[A-Za-z0-9]+)_(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])__(f_[A-Za-z0-9]+)__(?![A-Za-z0-9_])") | .[] | select(. != null) ] | .[])
  | map(select(. as $id | ($known | index($id)) != null or test("^f_[0-9a-f]{16}$")))
  | unique | join(", ")
' "${RESULT_FILE}")"
if [[ -n "${LEAKED_FINDING_IDS}" ]]; then
  echo "::warning::Removed finding id(s) ${LEAKED_FINDING_IDS} from the posted review text; ids stay in the ledger only"
fi

# Work out the review threads of prior findings this review settled: an open
# prior id whose effective status is resolved_by_change (rationale and
# evidence given, and no current finding carries the id). open and
# reclassified ids keep their threads open. Only when the projection is
# written, so the ledger records the closure the thread reply explains.
# The threads are NOT touched here: they are reconciled only after
# forge_post_review succeeds (see below), so a failed or stale-head
# publication never leaves threads closed while the published ledger
# still lists the findings as open. The prior ids this review keeps open
# are collected too: each review run posts an open finding again, so their
# older duplicate threads are reconciled as well. An id reclassified in this
# run is left out: the post-script cannot confirm the new text describes the
# same concern, so its older threads stay open for a human to compare rather
# than being resolved as copies of the new one (#2332). The next run, which
# records the id open, reconciles them as usual.
FINDING_THREADS_SETTLED='[]'
FINDING_THREADS_OPEN='[]'
if [[ -n "${PRIOR_FINDINGS_PROJECTION}" ]]; then
  FINDING_THREADS_SETTLED="$(jq -c --argjson effective "${LEDGER_EFFECTIVE}" '
    (.dispositions // []) as $given
    | [ $effective[] | select(.status == "resolved_by_change") | .id as $id
        | ($given | map(select(type == "object" and .id == $id)) | last) as $d
        | {id: $id, rationale: ($d.rationale // ""), evidence: ($d.evidence // "")} ]
  ' "${RESULT_FILE}")"
  FINDING_THREADS_OPEN="$(jq -c '[ .[] | select(.status == "open") | .id ]' <<< "${LEDGER_EFFECTIVE}")"
fi

TMP_RESULT="$(mktemp)"
CLEANUP_FILES+=("${TMP_RESULT}")
jq --arg marker "${PROJECTION_MARKER}" --argjson known_ids "${KNOWN_FINDING_IDS}" '
  # Closed list of id frames only. Do not tidy unrelated whitespace.
  # $ids is an alternation of every id. A run of ids separated by commas or
  # blanks leaves one hole, and a list item, heading or line that starts
  # with ids loses them and the colon after them. A wrapper (~~, **, `, [],
  # (), _, __) wraps the whole id run, not one id: ~~f_x, f_y~~ must go whole,
  # since a leftover ~~~~ opens a code fence, **** is a rule and `` an empty
  # code span. Runs are atomic so ids that match two alternatives cannot
  # backtrack exponentially.
  def id_run($item):
    "(?>" + $item + "(?:[ \\t]*,[ \\t]*" + $item + "|[ \\t]+" + $item + ")*)";
  def scrub_id($ids):
    ("(?:" + $ids + ")") as $id
    | id_run($id) as $inner
    | ("(?:\\*\\*" + $inner + "\\*\\*|`" + $inner + "`|~~" + $inner + "~~"
      + "|\\[" + $inner + "\\]\\([^)]*\\)|\\(" + $inner + "\\)"
      + "|(?<![A-Za-z0-9_])__" + $inner + "__(?![A-Za-z0-9_])"
      + "|(?<![A-Za-z0-9_])_" + $inner + "_(?![A-Za-z0-9_])|\\b" + $id + "\\b)") as $frame
    | id_run($frame) as $run
    | gsub("(?m)^(?<pfx>[ \\t]*(?:[-*+]|\\d+[.)]|#{1,6})[ \\t]+)" + $run + "[ \\t]*:[ \\t]*"; .pfx)
    | gsub("(?m)^" + $run + "[ \\t]*(?::[ \\t]*)?"; "")
    | gsub($run; "");
  def scrub_ids:
    if type != "string" then . else
      # Minted ids already match f_[0-9a-f]{16}; listing them again gives each
      # id two ways to match.
      # Longest first: the atomic run never backtracks, so a shorter id that
      # prefixes a longer one (f_hi1, f_hi10) must not win the alternation.
      scrub_id(($known_ids | map(select(test("^f_[0-9a-f]{16}$") | not)) | sort_by(-length)) + ["f_[0-9a-f]{16}"] | join("|"))
    end;
    .body |= scrub_ids
  | if (.findings | type) == "array" then
      .findings |= map(
        .description |= scrub_ids
        | if (.description | type) == "string" and (.description | length) == 0
          then .description = "Previously reported finding remains open." else . end
        | if has("remediation") then .remediation |= scrub_ids else . end
      )
    else . end
  |
  # pre-review ends the current section at the first line containing a
  # history delimiter, so any copy in the agent body would hide the marker.
  def strip_reserved:
    gsub("(?m)^<!-- fullsend:review-findings-v[12]:[A-Za-z0-9+/=]+ -->\\r?$"; "")
    | gsub("<!-- sticky:history-(start|end) -->"; "")
    | gsub("(?m)^<summary>Previous run( \\([0-9]+\\))?</summary>\\r?$"; "");
  # Removing a substring can join its neighbours into a new reserved string,
  # so repeat until nothing changes. Each changing pass shortens the body.
  def strip_reserved_fixpoint:
    . as $in | strip_reserved | if . == $in then . else strip_reserved_fixpoint end;
  .body = (
    if (.body | type) == "string" then .body else "" end
    | strip_reserved_fixpoint
  )
  # The marker leads the body: sticky truncation cuts from the end, so a
  # very long review must never lose its ledger.
  | if $marker == "" then . else .body = ($marker + "\n\n" + .body) end
' \
  "${RESULT_FILE}" > "${TMP_RESULT}"
mv "${TMP_RESULT}" "${RESULT_FILE}"

# ---------------------------------------------------------------------------
# Post the review. Exit code 10 = stale-head: the PR HEAD moved after the
# agent reviewed it. When this happens, post a /fs-review comment to
# re-dispatch a fresh review for the current HEAD.
# ---------------------------------------------------------------------------
POST_REVIEW_EXIT=0
forge_post_review "${RESULT_FILE}" || POST_REVIEW_EXIT=$?

if [ "${POST_REVIEW_EXIT}" -eq 10 ]; then
  echo "Stale-head detected — checking whether to re-dispatch review"

  # Loop guard: if a stale-head re-dispatch comment was posted recently
  # (within the last 5 minutes), skip to avoid cascading dispatches from
  # rapid force-pushes. The next synchronize event will pick it up.
  REDISPATCH_MARKER="<!-- fullsend:stale-head-redispatch -->"
  RECENT_REDISPATCH=$(forge_get_recent_redispatch_comments "${REDISPATCH_MARKER}" 300) || RECENT_REDISPATCH=0

  if [ "${RECENT_REDISPATCH}" -gt 0 ]; then
    echo "Recent stale-head re-dispatch already exists — skipping"
  else
    echo "Re-dispatching review for current HEAD"
    forge_post_comment "/fs-review
${REDISPATCH_MARKER}" || echo "::warning::Failed to post re-dispatch comment"
  fi

  # Stale-head is handled gracefully — exit 0 so the workflow does not
  # appear as a failure.
  exit 0
elif [ "${POST_REVIEW_EXIT}" -ne 0 ]; then
  echo "::error::fullsend post-review failed with exit code ${POST_REVIEW_EXIT} (PR #${PR_NUMBER} in ${REPO})" >&2
  exit "${POST_REVIEW_EXIT}"
fi

# ---------------------------------------------------------------------------
# Finding threads: resolve the threads of prior findings this review settled,
# only now that the review carrying the matching ledger is published. A
# failed or stale-head publication exits above, so it never leaves threads
# closed while the published ledger still lists those findings as open; a
# rerun settles them against that ledger. forge_reconcile_finding_threads
# re-reads each thread, posts an explanation, then resolves it. When one
# finding owns several open threads (each review run posts an open finding
# again), the thread the latest run started is the current one: the older
# copies are explained and resolved as superseded, and an open finding's
# current thread stays open. When the threads' history does not single out
# the current one, none is resolved. It leaves open human-owned matches,
# those unclear duplicates, changed-head threads, and threads anyone else
# commented in. Those are listed, each with a link and a next step and
# without ids, in a separate comment. Forge errors never fail the review.
# ---------------------------------------------------------------------------
if jq -e 'length > 0' <<< "${FINDING_THREADS_SETTLED}" >/dev/null 2>&1 \
    || jq -e 'length > 0' <<< "${FINDING_THREADS_OPEN}" >/dev/null 2>&1; then
  FINDING_THREAD_ENTRIES="$(forge_reconcile_finding_threads "${FINDING_THREADS_SETTLED}" "$(jq -r '.head_sha // empty' "${RESULT_FILE}")" "${FINDING_THREADS_OPEN}")" \
    || FINDING_THREAD_ENTRIES='[]'
  jq -e 'type == "array"' <<< "${FINDING_THREAD_ENTRIES}" >/dev/null 2>&1 || FINDING_THREAD_ENTRIES='[]'
  FINDING_THREADS_LOG="$(jq -r 'group_by(.status) | map("\(.[0].status) (\(length))") | join(", ")' <<< "${FINDING_THREAD_ENTRIES}")"
  if [[ -n "${FINDING_THREADS_LOG}" ]]; then
    echo "Finding threads of prior findings: ${FINDING_THREADS_LOG}"
  fi
  FINDING_THREADS_NOTICE="$(jq -r '
    def what:
      {
        "fetch-failed": ["the review threads could not be read", "resolve the thread manually if the change fixed the finding"],
        "incomplete": ["the thread could not be read completely", "check the thread and resolve it manually if the change fixed the finding"],
        "human-owned": ["the thread was not started by the review bot", "resolve it manually if the change fixed the finding"],
        "ambiguous": ["more than one open thread carries this finding, and their history does not show which one is current", "resolve the threads the change fixed manually"],
        "ambiguous-open": ["more than one open thread carries this open finding, and their history does not show which one is current", "keep one thread open for the finding and resolve the other copies manually"],
        "open-current-resolved": ["the newest thread of this open finding is already resolved, so this older open copy was left alone", "reopen the newest thread, or keep this one open and resolve the other copies manually"],
        "open-current-unreadable": ["the newest thread of this open finding could not be re-read, so this older open copy was left alone", "confirm the newest thread is open before resolving this copy; if it is resolved, reopen it or keep this one open"],
        "open-fetch-failed": ["the review threads could not be read, so older copies of this open finding could not be checked", "look for older copies of this finding, keep one thread open and resolve the other copies manually"],
        "open-incomplete": ["the review threads could not be read completely, so older copies of this open finding could not be checked", "look for older copies of this finding, keep one thread open and resolve the other copies manually"],
        "changed-head": ["the PR head moved after this review", "confirm the latest commit keeps the fix, then resolve the thread manually"],
        "other-comment": ["someone other than the review bot commented in the thread", "answer the comment, then resolve the thread when settled"],
        "not-resolvable": ["the review bot cannot resolve this thread", "resolve it manually"],
        "reply-failed": ["the explanation could not be posted, so the thread was left open", "resolve it manually"],
        "resolve-failed": ["the explanation was posted, but the thread could not be resolved", "resolve it manually"],
        "stale-fetch-failed": ["this older copy of a finding thread could not be re-read", "resolve it manually; a newer thread carries the same finding"],
        "stale-incomplete": ["this older copy of a finding thread could not be read completely", "check it, then resolve it manually; a newer thread carries the same finding"],
        "stale-changed-head": ["this older copy of a finding thread was left open because the PR head moved after this review", "resolve it manually; a newer thread carries the same finding"],
        "stale-other-comment": ["someone other than the review bot commented in this older copy of a finding thread", "answer the comment, then resolve the thread; a newer thread carries the same finding"],
        "stale-not-resolvable": ["the review bot cannot resolve this older copy of a finding thread", "resolve it manually; a newer thread carries the same finding"],
        "stale-reply-failed": ["the explanation could not be posted in this older copy of a finding thread, so it was left open", "resolve it manually; a newer thread carries the same finding"],
        "stale-resolve-failed": ["the explanation was posted in this older copy of a finding thread, but it could not be resolved", "resolve it manually"]
      }[.status];
    ([ .[] | select(.status == "resolved") ]) as $done
    | ([ .[] | select(.status == "superseded") ]) as $superseded
    | ([ .[] | select(what != null) ]) as $open
    | [ (if ($done | length) > 0 then
           "**Finding threads:** resolved \($done | length) earlier finding thread(s) this change fixed: "
           + ([ $done | to_entries[] | "[\(.key + 1)](\(.value.url))" ] | join(", ")) + "."
         else empty end),
        (if ($superseded | length) > 0 then
           "**Duplicate finding threads:** resolved \($superseded | length) older copy(ies) of a finding that a newer thread carries: "
           + ([ $superseded | to_entries[] | "[\(.key + 1)](\(.value.url))" ] | join(", ")) + "."
         else empty end),
        (if ($open | length) > 0 then
           "**Finding threads left open (\($open | length)):**\n"
           + ([ $open | to_entries[] | (.value | what) as $w
                # A code span keeps the forge error text from rendering as Markdown or HTML.
                | ((.value.reason // "") | gsub("`"; "\u0027")) as $reason
                | "\(.key + 1). [Thread](\(.value.url)): \($w[0])."
                  + (if $reason == "" then "" else " **Reason:** `\($reason)`." end)
                  + " **Next step:** \($w[1])." ] | join("\n"))
         else empty end) ]
    | join("\n\n")
  ' <<< "${FINDING_THREAD_ENTRIES}")"
fi

# Outdated threads the sweep above could not resolve. The finding threads
# notice does not cover them, so list each one here with its link, the
# sanitized reason and the manual next step.
jq -e 'type == "array"' <<< "${OUTDATED_THREAD_FAILURES}" >/dev/null 2>&1 || OUTDATED_THREAD_FAILURES='[]'
OUTDATED_THREADS_NOTICE="$(jq -r --arg pr_url "${PR_URL}" '
  if length == 0 then empty else
    "**Outdated review threads left open (\(length)):**\n"
    + ([ to_entries[]
         # A code span keeps the forge error text from rendering as Markdown or HTML.
         | ((.value.reason // "") | gsub("`"; "\u0027")) as $reason
         | "\(.key + 1). [Thread](\(if (.value.url // "") == "" then $pr_url else .value.url end)): the review bot could not resolve this outdated thread."
           + (if $reason == "" then "" else " **Reason:** `\($reason)`." end)
           + " **Next step:** resolve it manually." ] | join("\n"))
  end
' <<< "${OUTDATED_THREAD_FAILURES}")"
if [[ -n "${OUTDATED_THREADS_NOTICE}" ]]; then
  FINDING_THREADS_NOTICE="${FINDING_THREADS_NOTICE:+${FINDING_THREADS_NOTICE}$'\n\n'}${OUTDATED_THREADS_NOTICE}"
fi
if [[ -n "${FINDING_THREADS_NOTICE:-}" ]]; then
  forge_post_comment "${FINDING_THREADS_NOTICE}" \
    || echo "::warning::Failed to post the finding thread notice"
fi

# ---------------------------------------------------------------------------
# Outcome labels: apply labels based on the review action.
# Labels are created if missing, matching the needs-human pattern in
# post-fix.sh.
# Label logic is mirrored in post-review-test.sh — update both.
# ---------------------------------------------------------------------------

# Determine the target outcome label before mutating anything so we can
# skip no-op remove/re-add cycles that generate timeline noise. An explicit
# failure result (handled below) gets no outcome label, so OUTCOME_LABEL
# stays empty in that case — which correctly removes all three stale
# labels in the loop that follows.
OUTCOME_LABEL=""
if [ "${ACTION}" = "approve" ] && [ "${DOWNGRADED}" = "false" ] && [ "${PR_IS_DRAFT}" != "true" ]; then
  OUTCOME_LABEL="fs:review:ready-for-merge"
elif { [ "${ACTION}" = "approve" ] && { [ "${DOWNGRADED}" = "true" ] || [ "${PR_IS_DRAFT}" = "true" ]; }; } || \
     [ "${ACTION}" = "comment" ]; then
  OUTCOME_LABEL="fs:review:manual-review"
elif [ "${ACTION}" = "reject" ]; then
  OUTCOME_LABEL="fs:review:rejected"
fi

# Remove stale outcome labels from prior runs, skipping the label we are
# about to apply so we don't create a pointless unlabel/relabel cycle.
# 2>/dev/null is intentional: removal of a non-existent label is the
# common case and not worth logging.
#
# This must run before the action=failure exit below: a PR can carry a
# stale ready-for-merge/requires-manual-review/rejected label from an
# earlier run whose review did complete, and a failed run must not leave
# that stale label in place (#1612).
for stale_label in "ready-for-merge" "requires-manual-review" "rejected" \
  "fs:review:ready-for-merge" "fs:review:manual-review" "fs:review:rejected"; do
  [ "${stale_label}" = "${OUTCOME_LABEL}" ] && continue
  forge_remove_label_edit "${stale_label}"
done

# ---------------------------------------------------------------------------
# Explicit failure result: the agent could not complete a real review (e.g.
# tool-failure, missing-context). forge_post_review above already published
# the failure notice successfully — that is publication success, not review
# success. Without this check the script falls through to the success exit
# at the bottom, so the runner reports Success for a review that never
# happened. Propagate a failed task outcome instead. (#1612)
# ---------------------------------------------------------------------------
if [ "${ACTION}" = "failure" ]; then
  FAILURE_REASON=$(jq -r '.reason // "unknown"' "${RESULT_FILE}")
  echo "::error::Review result reported action=failure (reason: ${FAILURE_REASON}) — failure notice was published, but propagating a failed task outcome (PR #${PR_NUMBER} in ${REPO})" >&2
  exit 1
fi

if [ "${OUTCOME_LABEL}" = "fs:review:ready-for-merge" ]; then
  echo "Approve disposition — applying fs:review:ready-for-merge label"
  forge_create_label "fs:review:ready-for-merge" "All reviewers approved — ready to merge" "0E8A16"
  forge_add_label_edit "fs:review:ready-for-merge"
elif [ "${OUTCOME_LABEL}" = "fs:review:manual-review" ]; then
  if [ "${PR_IS_DRAFT}" = "true" ] && [ "${ACTION}" = "approve" ]; then
    echo "PR is a draft — skipping fs:review:ready-for-merge, applying fs:review:manual-review"
  else
    echo "Review requires human judgment — applying fs:review:manual-review label"
  fi
  forge_create_label "fs:review:manual-review" "Review requires human judgment" "FBCA04"
  forge_add_label_edit "fs:review:manual-review"
elif [ "${OUTCOME_LABEL}" = "fs:review:rejected" ]; then
  if [ "${CLOSE_ON_REJECT}" = "true" ]; then
    echo "Reject disposition — closing PR and applying label"
  else
    echo "Reject disposition — leaving PR open (REVIEW_CLOSE_ON_REJECT=false)"
  fi
  forge_create_label "fs:review:rejected" "Approach rejected by review agent" "B60205"
  if [ "${CLOSE_ON_REJECT}" = "true" ]; then
    forge_close_pr "Closed by review agent: approach rejected."
  fi
  forge_add_label_edit "fs:review:rejected"
elif [ "${ACTION}" = "request-changes" ]; then
  echo "Request-changes disposition — no outcome label (fix agent triggers on event)"
fi

# ---------------------------------------------------------------------------
# Contextual labels: apply validated label mutations from label_actions.
# ---------------------------------------------------------------------------
for label in "${VALIDATED_LABEL_ADDS[@]}"; do
  echo "Adding contextual label '${label}'..."
  forge_add_label "${label}"
done

for label in "${VALIDATED_LABEL_REMOVES[@]}"; do
  echo "Removing contextual label '${label}'..."
  forge_remove_label "${label}"
done

echo "Review posted on ${REPO}#${PR_NUMBER}"
if [[ "${REREVIEW_SAFETY_CHECK_FAILED}" = "true" ]]; then
  echo "::error::Review was posted as comment, but automatic re-review safety checks failed" >&2
  exit 1
fi
