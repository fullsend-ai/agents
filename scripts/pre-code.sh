#!/usr/bin/env bash
# GENERATED from pre-code.src.sh — DO NOT EDIT. Run: make script-build
# Pre-script: validate workflow_dispatch inputs before the agent runs.
#
# Prevents malformed or malicious event_payload from reaching the sandbox.
# Runs on the CI runner BEFORE sandbox creation.
#
# Skip signalling uses the pre-script output protocol
# (fullsend docs/normative/prescript-output/v1, fullsend-ai/fullsend#4718):
# when an open human PR already addresses the issue, or the issue has
# sub-issues (a tracking/parent issue), this script writes skipped=true
# to the file named by FULLSEND_PRESCRIPT_OUTPUT and fullsend run stops
# before creating the sandbox. Under a CLI that predates the protocol
# the variable is unset and the write is skipped — the run proceeds,
# which matches the pre-protocol behavior.
#
# Required environment variables (set by the workflow):
#   ISSUE_NUMBER       — must be a positive integer
#   REPO_FULL_NAME     — must be owner/repo format
#   ISSUE_URL          — must be a valid issue URL for the forge
#   FULLSEND_FORGE     — "github" or "gitlab"
#
# Optional environment variables:
#   FULLSEND_APP_SET   — GitHub App identity prefix (default "fullsend-ai").
#                         Used to derive the bot/coder bot logins excluded
#                         from the existing-PR check.
#   RUNNER_TEMP        — GitHub: directory the issue images are staged in
set -euo pipefail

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

forge_set_pr_description() {
  local target_pr="$1"
  local body="$2"
  local payload
  payload="$(jq -cn --arg body "${body}" '{body: $body}')" || return 1
  printf '%s' "${payload}" | gh api --method PATCH \
    "repos/${REPO_FULL_NAME}/pulls/${target_pr}" --input - --silent >/dev/null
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

forge_set_pr_description() {
  local mr_iid="$1"
  local body="$2"
  _gitlab_code_api PUT "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}" \
    --data-urlencode "description=${body}" >/dev/null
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
# shellcheck source=lib/github-triage-images.lib.sh
# BEGIN bundled: lib/github-triage-images.lib.sh
# shellcheck shell=bash
# github-triage-images.lib.sh — Stage authorized issue images for the triage
# and code agents.
#
# Bundled into pre-triage.sh and pre-code.sh. On GitHub, triage looks at the images attached
# to the issue body and its comments (agents/triage.md Step 1a). Only images
# posted by the issue author, or by a user whose role on the repository is
# admin, maintain or write, may reach the model (#2172). This runs on the
# runner, before the sandbox exists: it checks each poster, downloads the
# allowed images and writes them, with a manifest, to
# ${RUNNER_TEMP}/fullsend-triage-images. harness/triage.yaml copies each file
# into the sandbox with an optional host_files entry; the sandbox itself has
# no route to the image hosts.
#
# An image is left out when its poster lacks the role and when the
# permission lookup fails. The manifest counts those images so the triage
# comment can report them.
#
# The code agent (code_stage_issue_images, #1922) gets the same poster check
# and the same download, and writes to ${RUNNER_TEMP}/fullsend-code-images.
# It keeps a file only when its leading bytes are a PNG, JPEG, GIF or WebP
# signature: the server's content type and the file extension are not trusted,
# so an SVG, or HTML named .png, never reaches the agent. Its manifest says
# what the agent got and what it did not get.
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO         — owner/repo
#   ISSUE_NUMBER — issue number
#
# Expected env vars:
#   GH_TOKEN     — GitHub token that can read the issue and its comments
#   RUNNER_TEMP  — runner temp directory (set by GitHub Actions)

[[ -n "${GITHUB_TRIAGE_IMAGES_SH_LOADED:-}" ]] && return 0
GITHUB_TRIAGE_IMAGES_SH_LOADED=1

# harness/triage.yaml mounts manifest.json and image-1 .. image-10 from this
# directory; keep the names and the limit in sync with it.
TRIAGE_IMAGES_MAX=10

# _triage_image_role_allows ROLE_NAME PERMISSION — succeed for admin,
# maintain and write. The collaborator permission endpoint reports maintain
# as permission "write" and triage as "read", so built-in role names are
# cross-checked against permission and a custom role falls back to its base
# permission, as fullsend's e2e gate does (internal/e2eauth/role.go).
_triage_image_role_allows() {
  local role_name="$1" permission="$2"
  case "${role_name}" in
    admin) [[ "${permission}" == "admin" ]] ;;
    maintain|write) [[ "${permission}" == "write" ]] ;;
    triage|read) return 1 ;;
    *) [[ "${permission}" == "admin" || "${permission}" == "write" ]] ;;
  esac
}

# _triage_image_poster_allowed LOGIN — succeed when LOGIN has the admin,
# maintain or write role on REPO. A login that is not a plain user name
# (empty for a deleted account, or a bot) and a failed lookup both fail.
_triage_image_poster_allowed() {
  local login="$1" fields role_name permission
  [[ "${login}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  fields=$(gh api "repos/${REPO}/collaborators/${login}/permission" \
    --jq '[(.role_name // ""), (.permission // "")] | @tsv' 2>/dev/null) || return 1
  IFS=$'\t' read -r role_name permission <<< "${fields}"
  _triage_image_role_allows "${role_name}" "${permission}"
}

# _triage_image_poster_ok POSTER AUTHOR — succeed when POSTER is the issue
# author or has the admin, maintain or write role. Each login is looked up
# once: the caller declares the newline-delimited lists allowed_logins and
# denied_logins (both starting as $'\n') that this function appends to.
_triage_image_poster_ok() {
  local poster="$1" author="$2"
  [[ -n "${author}" && "${poster}" == "${author}" ]] && return 0
  [[ "${denied_logins}" == *$'\n'"${poster}"$'\n'* ]] && return 1
  if [[ "${allowed_logins}" != *$'\n'"${poster}"$'\n'* ]]; then
    if _triage_image_poster_allowed "${poster}"; then
      allowed_logins+="${poster}"$'\n'
    else
      denied_logins+="${poster}"$'\n'
      return 1
    fi
  fi
  return 0
}

# _triage_image_list_posts WORK COMMENT_SOURCE_JQ — fetch the rendered issue
# and comments and write WORK/posts.tsv (poster, source, URL; a deleted
# account's empty login is written as "-" so the fields stay aligned). The
# source of a body image is "issue body"; COMMENT_SOURCE_JQ is the jq
# expression for a comment's source, evaluated with the comment as $c. Sets
# the caller's local `author` to the issue author. Fails when the issue or
# its comments cannot be read.
_triage_image_list_posts() {
  local work="$1" comment_source="$2"
  local issue_json="${work}/issue.json" comments_json="${work}/comments.json"
  local posts="${work}/posts.tsv"
  local imgs='def imgs: [(.body_html // "") | scan("src=\"(https://(?:private-)?user-images\\.githubusercontent\\.com/[A-Za-z0-9._~%&;=?/:+-]+)\"") | .[0] | gsub("&amp;"; "&")] | unique | .[];'
  gh api -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}" > "${issue_json}" 2>/dev/null \
    && gh api --paginate -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" > "${comments_json}" 2>/dev/null \
    && author=$(jq -r '.user.login // ""' "${issue_json}" 2>/dev/null) \
    && jq -r "${imgs}"' . as $i | ($i | imgs) | [(if ($i.user.login // "") == "" then "-" else $i.user.login end), "issue body", .] | @tsv' \
      "${issue_json}" > "${posts}" 2>/dev/null \
    && jq -r "${imgs}"' .[] | . as $c | ($c | imgs) | [(if ($c.user.login // "") == "" then "-" else $c.user.login end), '"${comment_source}"', .] | @tsv' \
      "${comments_json}" >> "${posts}" 2>/dev/null
}

# _triage_image_download URL OUT — download URL to OUT without credentials
# and print its content type. Never prints the URL: private image URLs carry
# a signed token.
_triage_image_download() {
  local url="$1" out="$2"
  curl --fail --silent --proto '=https' --max-time 60 --max-filesize 20000000 \
    --output "${out}" --write-out '%{content_type}' "${url}" 2>/dev/null
}

# triage_stage_issue_images — write the allowed images and manifest.json to
# ${RUNNER_TEMP}/fullsend-triage-images. Never fails the run: when the images
# cannot be listed, no manifest is written and triage runs without images.
triage_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for triage"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-triage-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for triage"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for triage"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '"comment"'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for triage"
    rm -rf "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local omitted=0 unreadable=0 attempted=0 staged=0
  local poster source url path ext ctype out
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"
    ext="${path##*.}"
    case "$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')" in
      svg|mp4|mov|webm) continue ;;
    esac

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      omitted=$((omitted + 1))
      continue
    fi

    [[ "${attempted}" -lt "${TRIAGE_IMAGES_MAX}" ]] || continue
    attempted=$((attempted + 1))
    out="${dir}/image-${attempted}"
    ctype=""
    if ctype=$(_triage_image_download "${url}" "${out}"); then
      ctype="$(printf '%s' "${ctype%%;*}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    else
      ctype=""
    fi
    case "${ctype}" in
      image/png|image/jpeg|image/gif|image/webp)
        jq -nc --arg file "image-${attempted}" --arg source "${source}" \
          --arg posted_by "${poster}" --arg content_type "${ctype}" \
          '{file: $file, source: $source, posted_by: $posted_by, content_type: $content_type}' >> "${entries}"
        staged=$((staged + 1))
        ;;
      *)
        rm -f "${out}"
        unreadable=$((unreadable + 1))
        ;;
    esac
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson omitted "${omitted}" \
      --argjson unreadable "${unreadable}" \
      '{images: $images, omitted: $omitted, unreadable: $unreadable}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for triage"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${omitted} left out (poster not authorized), ${unreadable} unreadable"
}

# harness/code.yaml mounts manifest.json and image-1 .. image-10 from
# ${RUNNER_TEMP}/fullsend-code-images; keep the names and the limit in sync
# with it.
CODE_IMAGES_MAX=10
# At most this many downloads are tried in total, kept or failed, so an
# issue author cannot make the runner download any number of files that fail
# the type check.
CODE_IMAGES_MAX_ATTEMPTS=20

# _code_image_type FILE — print the image type found from FILE's leading
# bytes and succeed for PNG, JPEG, GIF and WebP only. Neither the server's
# content type nor the file name is consulted, so SVG, HTML named .png and an
# empty file all fail.
_code_image_type() {
  local sig
  sig=$(od -An -tx1 -N12 -v "$1" 2>/dev/null | tr -d ' \n') || return 1
  if [[ "${sig}" =~ ^89504e470d0a1a0a ]]; then
    echo image/png
  elif [[ "${sig}" =~ ^ffd8ff ]]; then
    echo image/jpeg
  elif [[ "${sig}" =~ ^474946383[79]61 ]]; then
    echo image/gif
  elif [[ "${sig}" =~ ^52494646.{8}57454250 ]]; then
    echo image/webp
  else
    return 1
  fi
}

# code_stage_issue_images — write the allowed raster images and manifest.json
# to ${RUNNER_TEMP}/fullsend-code-images for the code agent. Expects REPO and
# ISSUE_NUMBER like triage_stage_issue_images. Never fails the run: when the
# images cannot be listed, no manifest is written and the agent works without
# images.
#
# manifest.json: {images: [{file, source, posted_by, type, attachment_id}],
# not_authorized, failed, over_limit}. source is "issue body" or the
# comment's link; type comes from the file's bytes; attachment_id is the last
# part of the image URL's path (no query), which maps the file back to its
# link in the issue. not_authorized counts images left out because of who
# posted them (or a failed role lookup), failed counts downloads that failed
# or files that are not PNG, JPEG, GIF or WebP, and over_limit counts
# authorized images beyond the first CODE_IMAGES_MAX kept or after
# CODE_IMAGES_MAX_ATTEMPTS downloads were tried. Signed URLs are
# never written to the manifest or the log.
code_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for the code agent"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-code-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for the code agent"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for the code agent"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '($c.html_url // "comment")'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local not_authorized=0 failed=0 over_limit=0 staged=0 attempted=0
  local poster source url path out type
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      not_authorized=$((not_authorized + 1))
      continue
    fi
    if [[ "${staged}" -ge "${CODE_IMAGES_MAX}" \
        || "${attempted}" -ge "${CODE_IMAGES_MAX_ATTEMPTS}" ]]; then
      over_limit=$((over_limit + 1))
      continue
    fi

    attempted=$((attempted + 1))
    out="${dir}/image-$((staged + 1))"
    if _triage_image_download "${url}" "${out}" > /dev/null \
        && type=$(_code_image_type "${out}"); then
      staged=$((staged + 1))
      jq -nc --arg file "image-${staged}" --arg source "${source}" \
        --arg posted_by "${poster}" --arg type "${type}" \
        --arg attachment_id "${path##*/}" \
        '{file: $file, source: $source, posted_by: $posted_by, type: $type, attachment_id: $attachment_id}' >> "${entries}"
    else
      rm -f "${out}"
      failed=$((failed + 1))
    fi
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson not_authorized "${not_authorized}" \
      --argjson failed "${failed}" --argjson over_limit "${over_limit}" \
      '{images: $images, not_authorized: $not_authorized, failed: $failed, over_limit: $over_limit}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${not_authorized} left out (poster not authorized), ${failed} failed, ${over_limit} over the limit"
}
# END bundled: lib/github-triage-images.lib.sh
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

# Sanitize a value for safe interpolation into logged output. Strips ANSI
# escapes, control chars, and newlines, and escapes :: and % so an
# attacker-controlled value can't inject a workflow command via a line break.
#
# Named distinctly from _gha_sanitize since code-ops.lib.sh transitively
# loads an older, weaker _gha_sanitize that a `declare -F` guard would keep.
_pre_code_sanitize_log() {
  printf '%s' "$1" | tr -d '\n\r' \
    | sed -E 's/\x1b\][^\x1b\x07]*(\x07|\x1b\\)?//g; s/\x1b\[[0-9;]*[a-zA-Z]//g; s/\x1b.?//g' \
    | tr -d '\000-\037\177' \
    | sed 's/%/%25/g; s/::/%3A%3A/g'
}

echo "::notice::🔗 Code target: $(_pre_code_sanitize_log "${ISSUE_URL:-}")"

errors=0

# These are unvalidated workflow inputs, so every echo of a raw value below
# goes through _pre_code_sanitize_log to prevent workflow-command injection
# via an embedded newline.
if [[ ! "${ISSUE_NUMBER:-}" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::ISSUE_NUMBER must be a positive integer, got: '$(_pre_code_sanitize_log "${ISSUE_NUMBER:-}")'"
  errors=$((errors + 1))
fi

if [[ ! "${REPO_FULL_NAME:-}" =~ ^[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+$ ]]; then
  echo "::error::REPO_FULL_NAME must be owner/repo (or group/subgroup/project) format, got: '$(_pre_code_sanitize_log "${REPO_FULL_NAME:-}")'"
  errors=$((errors + 1))
fi

# Suppress the function's own stderr diagnostic — it echoes the raw,
# unsanitized ISSUE_URL; the sanitized "::error::" below covers it.
if ! forge_validate_issue_url "${ISSUE_URL:-}" 2>/dev/null; then
  echo "::error::ISSUE_URL format invalid, got: '$(_pre_code_sanitize_log "${ISSUE_URL:-}")'"
  errors=$((errors + 1))
fi

URL_REPO="$(forge_extract_repo_from_url "${ISSUE_URL:-}" 2>/dev/null || true)"
URL_ISSUE="$(forge_extract_issue_from_url "${ISSUE_URL:-}" 2>/dev/null || true)"

if [[ -n "${URL_REPO}" && "${URL_REPO}" != "${REPO_FULL_NAME:-}" ]]; then
  echo "::error::REPO_FULL_NAME does not match issue URL repo ('$(_pre_code_sanitize_log "${REPO_FULL_NAME:-}")' vs '$(_pre_code_sanitize_log "${URL_REPO}")')"
  errors=$((errors + 1))
fi
if [[ -n "${URL_ISSUE}" && "${URL_ISSUE}" != "${ISSUE_NUMBER:-}" ]]; then
  echo "::error::ISSUE_NUMBER does not match issue URL number ('$(_pre_code_sanitize_log "${ISSUE_NUMBER:-}")' vs '$(_pre_code_sanitize_log "${URL_ISSUE}")')"
  errors=$((errors + 1))
fi

if [[ "${errors}" -gt 0 ]]; then
  echo "::error::Input validation failed with ${errors} error(s). Aborting."
  exit 1
fi

echo "Input validation passed:"
echo "  ISSUE_NUMBER=${ISSUE_NUMBER}"
echo "  REPO_FULL_NAME=${REPO_FULL_NAME}"
echo "  ISSUE_URL=${ISSUE_URL}"

runner_restore_usr_owner

# A GitHub run stages the issue images below, but the skip exits come first,
# and under a CLI that predates the pre-script output protocol a skipped run
# still goes on. A runner that reuses its host could hold an earlier run's
# manifest and images, which the harness would copy into the sandbox, so
# clear them before anything can exit.
if [[ "${FULLSEND_FORGE:-}" == "github" && -n "${RUNNER_TEMP:-}" ]]; then
  rm -rf "${RUNNER_TEMP}/fullsend-code-images"
fi

# GitLab needs REPO_ENCODED and GITLAB_HOST for API calls — set them before
# any forge function that hits the API (forge_list_prs_for_issue, labels, etc.).
# Always derive GITLAB_HOST from the validated ISSUE_URL. If GITLAB_HOST is
# pre-set in the environment, verify it matches the URL host to prevent
# token exfiltration to an unintended host.
if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
  # shellcheck disable=SC2034
  REPO_ENCODED="$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)"
  if [[ -n "${ISSUE_URL:-}" ]]; then
    _url_host="$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')"
    if [[ -n "${GITLAB_HOST:-}" && "${GITLAB_HOST}" != "${_url_host}" ]]; then
      echo "::error::GITLAB_HOST '${GITLAB_HOST}' does not match issue URL host '${_url_host}'"
      exit 1
    fi
    GITLAB_HOST="${_url_host}"
  fi
  GITLAB_HOST="${GITLAB_HOST:-gitlab.com}"
fi

# ---------------------------------------------------------------------------
# Check for existing human PRs and tracking issues, unless bypassed
# ---------------------------------------------------------------------------
# Best-effort checks, bypassable via --force or a missing forge token. A
# bypass must not exit the script — runner setup below still needs to run.
SKIP_EXISTING_CHECKS=0

# Skip if the forge-specific token is not available (best-effort check).
if { [ "${FULLSEND_FORGE}" = "github" ] && [ -z "${GH_TOKEN:-}" ]; } || \
   { [ "${FULLSEND_FORGE}" = "gitlab" ] && [ -z "${GITLAB_TOKEN:-}" ]; }; then
  echo "No ${FULLSEND_FORGE} token set — skipping existing-PR check"
  SKIP_EXISTING_CHECKS=1
fi

# Allow override when the trigger comment is `/fs-code --force` or CODE_FORCE
# is set. --force counts only as the command's flag token on the first line —
# the same first-line tokenization the dispatch router uses — so a comment
# merely mentioning --force (or a pasted log containing it) cannot bypass
# the existing-PR or tracking-issue checks.
FORCE_WORD=""
if [[ -n "${COMMENT_BODY:-}" ]]; then
  # Use parameter expansion instead of piping into `head -1`: a large
  # COMMENT_BODY can trigger SIGPIPE on the upstream `printf`, which
  # `set -euo pipefail` would turn into a script-ending error.
  _COMMENT_FIRST_LINE="${COMMENT_BODY%%$'\n'*}"
  FORCE_WORD="$(printf '%s' "${_COMMENT_FIRST_LINE}" | tr -d '\r' | awk '{print $2}')"
fi
echo "Evaluating force override: CODE_FORCE='$(_pre_code_sanitize_log "${CODE_FORCE:-}")' COMMENT_BODY='$(_pre_code_sanitize_log "${COMMENT_BODY:-}")'"
if [[ "${SKIP_EXISTING_CHECKS}" -eq 0 ]] \
   && { [[ "${CODE_FORCE:-}" == "true" ]] || [[ "${FORCE_WORD}" == "--force" ]]; }; then
  echo "Force override — skipping existing-PR and tracking-issue checks"
  SKIP_EXISTING_CHECKS=1
fi

if [[ "${SKIP_EXISTING_CHECKS}" -eq 0 ]]; then
  # Derive bot identities from FULLSEND_APP_SET so custom app sets (e.g.
  # "custom-app" -> "custom-app[bot]" / "custom-app-coder[bot]") are
  # recognized as bot-authored PRs instead of being misclassified as human.
  # Defaults to "fullsend-ai" to preserve the prior hardcoded identities.
  APP_SET="${FULLSEND_APP_SET:-fullsend-ai}"
  BOT_LOGIN="${APP_SET}[bot]"
  CODER_BOT_LOGIN="${APP_SET}-coder[bot]"

  echo "Checking for existing open PRs linked to issue #${ISSUE_NUMBER}..."

  HUMAN_PR_LINES="$(forge_list_prs_for_issue "${ISSUE_NUMBER}" "${BOT_LOGIN}" "${CODER_BOT_LOGIN}")"

  if [[ -n "${HUMAN_PR_LINES}" ]]; then
    # Parse the first PR for the notice.
    FIRST_PR_NUM="$(echo "${HUMAN_PR_LINES}" | head -1 | cut -f1)"
    FIRST_PR_AUTHOR="$(echo "${HUMAN_PR_LINES}" | head -1 | cut -f2)"

    # GitLab uses ! for MR references; GitHub uses #.
    _pr_prefix="#"
    if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
      _pr_prefix="!"
    fi

    echo "::notice::Found existing human PR ${_pr_prefix}${FIRST_PR_NUM} by @${FIRST_PR_AUTHOR}"

    # Apply pr-open label to signal work is already underway.
    forge_create_label "fs:code:pr-open" "An open PR already addresses this issue" "D4C5F9"
    forge_add_label "fs:code:pr-open"

    # Build a markdown list of existing PRs.
    PR_LIST_MD=""
    while IFS=$'\t' read -r pr_num pr_author _pr_url; do
      PR_LIST_MD="${PR_LIST_MD}
- ${_pr_prefix}${pr_num} by @${pr_author}"
    done <<< "${HUMAN_PR_LINES}"

    SKIP_COMMENT="An open PR already addresses this issue — skipping automated implementation.
${PR_LIST_MD}

To override, comment \`/fs-code --force\` on this issue.

<sub>Posted by <a href=\"https://github.com/fullsend-ai/fullsend\">fullsend</a> pre-code check</sub>"

    forge_retry_transient forge_post_issue_comment "${SKIP_COMMENT}" || true

    echo "Skipping code agent — existing PR(s) found for issue #${ISSUE_NUMBER}"
    prescript_output "skipped" "true"
    prescript_output "reason" "open PR ${_pr_prefix}${FIRST_PR_NUM} by @${FIRST_PR_AUTHOR} already addresses issue #${ISSUE_NUMBER}"
    exit 0
  fi

  echo "No existing human PRs found — proceeding with code agent"

  # ---------------------------------------------------------------------------
  # Skip tracking/parent issues that have sub-issues (child work items)
  # ---------------------------------------------------------------------------
  # GitHub native sub-issues (and GitLab work-item children) mean this is a
  # tracking issue: implementation belongs on the children, not the parent.
  echo "Checking for sub-issues on issue #${ISSUE_NUMBER}..."
  HAS_SUB_ISSUES="$(forge_has_sub_issues "${ISSUE_NUMBER}")"

  if [[ "${HAS_SUB_ISSUES}" =~ ^[1-9][0-9]*$ ]]; then
    echo "::notice::Issue #${ISSUE_NUMBER} has sub-issue(s) — skipping code agent"

    SKIP_COMMENT="This issue has sub-issues — skipping automated implementation.

The code agent implements leaf work items. Use the child issues for implementation, or comment \`/fs-code --force\` to implement this parent issue anyway.

<sub>Posted by <a href=\"https://github.com/fullsend-ai/fullsend\">fullsend</a> pre-code check</sub>"

    forge_retry_transient forge_post_issue_comment "${SKIP_COMMENT}" || true

    echo "Skipping code agent — issue #${ISSUE_NUMBER} is a tracking issue with sub-issue(s)"
    prescript_output "skipped" "true"
    prescript_output "reason" "issue #${ISSUE_NUMBER} has sub-issue(s); implement the child issues instead"
    exit 0
  fi

  echo "No sub-issues found — proceeding with code agent"
fi

# ---------------------------------------------------------------------------
# Issue images (GitHub, #1922)
# ---------------------------------------------------------------------------
# Stage the images attached to the issue body and comments for the sandbox
# (scripts/lib/github-triage-images.lib.sh): only images posted by the issue
# author or by a user with the admin, maintain or write role, only PNG, JPEG,
# GIF and WebP by their leading bytes, up to 10, with a manifest.json.
# harness/code.yaml copies them to /tmp/issue-attachments; the sandbox has no
# route to the image hosts. Staging never fails the run: without a manifest
# the agent works without images.
if [ "${FULLSEND_FORGE}" = "github" ]; then
  if [[ -n "${GH_TOKEN:-}" ]]; then
    REPO="${REPO_FULL_NAME}" code_stage_issue_images
  else
    # A runner that reuses its host could keep an earlier run's images, and
    # the harness copies whatever is there into the sandbox.
    if [[ -n "${RUNNER_TEMP:-}" ]]; then
      rm -rf "${RUNNER_TEMP}/fullsend-code-images"
    fi
    echo "No github token set — no issue images staged for the code agent"
  fi
fi

# ---------------------------------------------------------------------------
# Auto-detect and install pre-commit tool dependencies
# ---------------------------------------------------------------------------
TARGET_REPO="$(forge_get_repo_dir)"
RESOLVE_SCRIPT="${SCRIPT_DIR}/resolve-precommit-tools.py"
INSTALL_SCRIPT="${SCRIPT_DIR}/install-precommit-tools.sh"

# Fallback: these companion scripts were never migrated into this repo
# during the ADR 0058 extraction, so the BASH_SOURCE-relative lookup above
# always misses. The reusable workflow's "Prepare workspace" step always
# materializes the full scripts/ directory (from fullsend's own scaffold)
# at ${GITHUB_WORKSPACE}/scripts/ (per-org) or ${GITHUB_WORKSPACE}/.fullsend/scripts/
# (per-repo). Try those paths when the BASH_SOURCE-relative lookup misses.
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

# Warn instead of silently skipping when the repo needs the auto-install but
# the companions are missing everywhere — a silent skip here surfaces later
# as a confusing "Executable X not found" pre-commit failure.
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
