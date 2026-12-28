#!/bin/bash
# GENERATED from post-fix.src.sh — DO NOT EDIT. Run: make script-build
{ # bundle-sh: parse-whole-file — the closing brace is the last line
# bundle-sh: parse-whole-file
# Post-script: push the fix agent's commit and process structured output.
#
# Runs on the GitHub Actions / GitLab CI runner AFTER the sandbox is destroyed.
# This script has write access to the target repo — it is the most
# security-sensitive component in the fix pipeline.
#
# Security layers (defense-in-depth):
#   - Authoritative secret scan — final gate before any push
#   - Auto-install pre-commit tool deps (from .pre-commit-tools.yaml)
#   - Authoritative pre-commit — run repo hooks on changed files
#   - Branch validation — refuse to push main/master
#   - Token isolation — PUSH_TOKEN never enters the sandbox
#
# Protected-path enforcement lives in post-review.sh: the review agent
# cannot approve PRs that touch sensitive paths (e.g. .github/, CODEOWNERS,
# agents/). The fix agent is free to propose changes to any path.
#
# Steps:
#   0. Check for agent commits
#   1. Authoritative secret scan
#   2. Auto-install pre-commit tool deps (from .pre-commit-tools.yaml)
#   3. Authoritative pre-commit check
#   4. Push branch
#   5. Process structured output
#   6. Iteration-cap warning label
#   7. Summary
#
# After pushing, this script processes agent-result.json to:
#   - Post a summary comment on the PR documenting fixes and disagreements
#   - Apply a proposed pr_title / pr_body (after schema validation and the
#     result-file secret scan pass; skipped on a concurrent edit; non-fatal)
#   - Reply to and resolve the review-bot finding threads the agent gave a
#     disposition, and resolve outdated review-bot threads (GitHub; non-fatal)
#   - Apply labels (needs-human) if the iteration cap is approaching
#
# Required environment variables:
#   PUSH_TOKEN        — token with contents:write + issues:write + pull-requests:write
#                       on target repo (GitHub App installation token, PAT,
#                       or GitLab personal/project access token)
#   REPO_FULL_NAME    — owner/repo
#   PR_NUMBER         — PR number
#   REPO_DIR          — path to extracted repo (default: current directory)
#   TRIGGER_SOURCE    — forge username that triggered the fix (GitHub: [bot] suffix; GitLab: _bot suffix or service_account_ prefix)
#
# Optional environment variables:
#   FIX_ITERATION     — current iteration count
#   ITERATION_CAP     — max iterations (default: 5); a live
#                       `fullsend-fix-budget/N` PR label can lower it
#   PUSH_TOKEN_SOURCE — "github-app" (for logging)
#   HUMAN_INSTRUCTION — the harness-captured /fs-fix comment text (only for
#                       human-triggered runs); used to confirm a rebase or
#                       squash/redo was actually requested before trusting
#                       rebased_onto_target / history_rewritten
#   FIX_CONFLICT_UPDATE_STRATEGY
#                     — merge (default) or rebase; how to publish a
#                       forge-reported merge conflict the agent reconciled
#   POST_FAILURE_DETAIL_MAX_LINES
#                     — max lines of failure detail in issue/PR comments (default: 30)
#   RUNNER_TEMP       — GitHub: directory holding the finding-thread manifest
#                       pre-fix wrote for the agent
#   FULLSEND_APP_SET  — GitHub: app-set prefix whose -review bot is also
#                       trusted as a finding-thread author
#
# Exit codes:
#   0  — branch pushed, PR updated
#   1  — validation failure or error (nothing pushed)
set -euo pipefail

# shellcheck source=lib/gate-run.lib.sh
# BEGIN bundled: lib/gate-run.lib.sh
# shellcheck shell=bash
# gate-run.lib.sh — Launcher, resource-limit mark, process reaper, and
# allowlisted environment for repository-controlled commands.

[[ -n "${GATE_RUN_SH_LOADED:-}" ]] && return 0
GATE_RUN_SH_LOADED=1

GATE_MARK_ENABLED=0 GATE_MARK_LOCKS="" GATE_MARK_RSS="" GATE_MARK_RSS_BYTES=""
_GATE_PER_RUN_LOCKS="" _GATE_PER_RUN_RSS_BYTES=""
GATE_ENV=() GATE_ENV_PATH="" GATE_ENV_WITHHELD="" GATE_ENV_NOTES=()
GATE_ENV_READY=0 GATE_ENV_REPORTED=0 GATE_TMP="" GATE_REAP_DETAIL=""
# shellcheck disable=SC2034
GATE_OPEN=0 GATE_RAN=0 GATE_OUTPUT=""
_GATE_MARK_NOTICED=0 _GATE_SETPRIV_WARNED=0

GATE_ENV_ALLOWED_NAMES=(
  USER LOGNAME SHELL TERM TEMP TMP LANG LANGUAGE TZ NO_COLOR CI SKIP GITHUB_ACTIONS
  PRE_COMMIT_HOME GOPATH GOMODCACHE GOCACHE GOROOT GOTOOLCHAIN CARGO_HOME RUSTUP_HOME
  GOPRIVATE GONOSUMDB GONOPROXY VIRTUAL_ENV PIP_CACHE_DIR UV_CACHE_DIR NPM_CONFIG_CACHE
  NODE_PATH SSL_CERT_FILE SSL_CERT_DIR CURL_CA_BUNDLE REQUESTS_CA_BUNDLE
  NODE_EXTRA_CA_CERTS GIT_SSL_CAINFO GIT_SSL_CAPATH
  HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
  PIP_INDEX_URL PIP_EXTRA_INDEX_URL
)

_gate_fatal() {
  if declare -F clean_room_fatal >/dev/null 2>&1; then clean_room_fatal "$1"; fi
  printf '::error::%s\n' "$1" >&2; exit 1
}

_gate_notice_once() {
  [[ -z "${_CLEAN_ROOM_FD:-}" && "${_GATE_MARK_NOTICED}" -eq 0 ]] || return 0
  _GATE_MARK_NOTICED=1; printf 'gate-run: %s\n' "$1" >&2
}

gate_mark_init() {
  local locks_h="" rss_h="" run_id="${PPID:-}"
  GATE_MARK_ENABLED=0 GATE_MARK_LOCKS="" GATE_MARK_RSS="" GATE_MARK_RSS_BYTES=""
  _GATE_PER_RUN_LOCKS="" _GATE_PER_RUN_RSS_BYTES=""
  if [[ ! -r /proc/self/limits ]] || ! locks_h="$(ulimit -Hx 2>/dev/null)" || [[ -z "${locks_h}" ]]; then
    if [[ "${OSTYPE:-}" == linux* && -n "${CI:-}${GITHUB_ACTIONS:-}" ]]; then
      _gate_fatal "gate_mark_init: /proc/self/limits or ulimit -Hx unavailable on Linux in CI"
    fi
    _gate_notice_once "/proc/self/limits or ulimit -x unavailable — process containment disabled"
    return 0
  fi
  rss_h="$(ulimit -Hm 2>/dev/null || true)"
  if [[ "${run_id}" =~ ^[0-9]+$ ]] && (( run_id > 0 && run_id < 4194304 )); then
    _GATE_PER_RUN_LOCKS=$((1048576 + run_id))
    _GATE_PER_RUN_RSS_BYTES=$(((1048576 + 4194304 - run_id) * 1024))
  fi
  if [[ "${locks_h}" == "unlimited" && "${rss_h}" == "unlimited" && -n "${_GATE_PER_RUN_LOCKS}" ]]; then
    GATE_MARK_LOCKS="${_GATE_PER_RUN_LOCKS}"
    GATE_MARK_RSS=$((1048576 + 4194304 - run_id))
    GATE_MARK_RSS_BYTES="${_GATE_PER_RUN_RSS_BYTES}"
    GATE_MARK_ENABLED=1; return 0
  fi
  if [[ "${locks_h}" == "unlimited" ]]; then GATE_MARK_LOCKS=1048576
  elif [[ "${locks_h}" =~ ^[0-9]+$ ]] && (( ${#locks_h} <= 18 && locks_h > 0 )); then GATE_MARK_LOCKS=$((locks_h - 1))
  else
    if [[ -n "${_GATE_PER_RUN_LOCKS}" ]]; then
      GATE_MARK_LOCKS="${_GATE_PER_RUN_LOCKS}" GATE_MARK_RSS_BYTES="${_GATE_PER_RUN_RSS_BYTES}" GATE_MARK_ENABLED=1
      gate_reap || true
    fi
    _gate_fatal "gate_mark_init: hard file-locks limit is zero or unusable (${locks_h})"
  fi
  GATE_MARK_ENABLED=1
  _gate_notice_once "finite resource limit — using shared mark; concurrent jobs under this user are not kept apart"
}

_gate_proc_status() {
  local line="" rest=""
  _GPS_RUID="" _GPS_EUID="" _GPS_STATE="" _GPS_PPID="" _GPS_NAME=""
  {
    while IFS= read -r line; do
      case "${line}" in
        Name:*)  rest="${line#Name:}";  _GPS_NAME="${rest#"${rest%%[![:space:]]*}"}" ;;
        State:*) rest="${line#State:}"; rest="${rest#"${rest%%[![:space:]]*}"}"; _GPS_STATE="${rest:0:1}" ;;
        PPid:*)  read -r _GPS_PPID _ <<< "${line#PPid:}" ;;
        Uid:*)   read -r _GPS_RUID _GPS_EUID _ <<< "${line#Uid:}" ;;
      esac
    done < "/proc/$1/status"
  } 2>/dev/null || return 1
  [[ -n "${_GPS_STATE}" && -n "${_GPS_RUID}" ]]
}

_gate_proc_matches_mark() {
  local line="" _soft="" locks_h="" rss_h=""
  {
    while IFS= read -r line; do
      case "${line}" in
        "Max file locks"*) read -r _soft locks_h _ <<< "${line#Max file locks}" ;;
        "Max resident set"*) read -r _soft rss_h _ <<< "${line#Max resident set}" ;;
      esac
    done < "/proc/$1/limits"
  } 2>/dev/null || return 1
  [[ "${locks_h}" =~ ^[0-9]+$ ]] && (( ${#locks_h} <= 18 )) || return 1
  if (( locks_h <= GATE_MARK_LOCKS )); then
    if [[ -z "${GATE_MARK_RSS_BYTES}" ]]; then return 0; fi
    if [[ "${rss_h}" =~ ^[0-9]+$ ]] && (( ${#rss_h} <= 18 && rss_h <= GATE_MARK_RSS_BYTES )); then return 0; fi
  fi
  if [[ -n "${_GATE_PER_RUN_LOCKS}" && "${rss_h}" =~ ^[0-9]+$ ]] \
     && (( ${#rss_h} <= 18 && locks_h <= _GATE_PER_RUN_LOCKS && rss_h <= _GATE_PER_RUN_RSS_BYTES )); then
    return 0
  fi
  return 1
}

_gate_marked_pids_into() {
  local -n _gmpi_out="$1"
  _gmpi_out=()
  [[ "${GATE_MARK_ENABLED:-0}" == "1" ]] || return 0
  local anc=" $$ ${BASHPID} " cur="${BASHPID}" depth=0 entry="" pid="" tstatus="" line="" rest="" running=0
  while [[ "${cur}" =~ ^[0-9]+$ ]] && (( cur > 1 && depth < 64 )); do
    _gate_proc_status "${cur}" || break
    cur="${_GPS_PPID}"; [[ -n "${cur}" ]] || break
    anc+="${cur} "; depth=$((depth + 1))
  done
  for entry in /proc/[0-9]*; do
    pid="${entry#/proc/}"
    if [[ "${anc}" == *" ${pid} "* ]]; then continue; fi
    _gate_proc_status "${pid}" || continue
    [[ "${_GPS_RUID}" == "${EUID}" || "${_GPS_EUID}" == "${EUID}" ]] || continue
    if [[ "${_GPS_STATE}" == "Z" ]]; then
      running=0
      for tstatus in "/proc/${pid}/task/"*/status; do
        [[ -r "${tstatus}" ]] || continue
        {
          while IFS= read -r line; do
            if [[ "${line}" == State:* ]]; then
              rest="${line#State:}"; rest="${rest#"${rest%%[![:space:]]*}"}"
              if [[ -n "${rest}" && "${rest:0:1}" != "Z" ]]; then running=1; fi
              break
            fi
          done < "${tstatus}"
        } 2>/dev/null || continue
        if (( running )); then break; fi
      done
      if (( ! running )); then continue; fi
    fi
    _gate_proc_matches_mark "${pid}" || continue
    _gmpi_out+=("${pid}")
  done
}

gate_marked_pids() {
  local -a pids=()
  local pid=""
  _gate_marked_pids_into pids
  for pid in ${pids[@]+"${pids[@]}"}; do printf '%s\n' "${pid}"; done
}

_gate_pause() {
  local rc=0
  if [[ -r /proc/self/limits ]]; then
    { read -r -t 0.1 <> <(:); } 2>/dev/null || rc=$?
    if (( rc > 128 )); then return 0; fi
  fi
  command -p sleep 0.1 2>/dev/null || true
}

_gate_sanitized_name() {
  if _gate_proc_status "$1"; then printf '%s' "${_GPS_NAME//[^A-Za-z0-9._-]/_}"; else printf 'unknown'; fi
}

gate_reap() {
  GATE_REAP_DETAIL=""
  [[ "${GATE_MARK_ENABLED:-0}" == "1" ]] || return 0
  local round=0 empty_streak=0 pid="" seen=" "
  local -a pids=() stopped_names=() left_names=()
  for (( round = 1; round <= 50; round++ )); do
    _gate_marked_pids_into pids
    if (( ${#pids[@]} == 0 )); then
      empty_streak=$((empty_streak + 1))
      if (( empty_streak >= 2 )); then
        if (( ${#stopped_names[@]} > 0 )); then printf 'gate_reap: stopped marked process(es): %s\n' "${stopped_names[*]}" >&2; fi
        return 0
      fi
      _gate_pause; continue
    fi
    empty_streak=0
    for pid in "${pids[@]}"; do
      if [[ "${seen}" != *" ${pid} "* ]]; then seen+="${pid} "; stopped_names+=("$(_gate_sanitized_name "${pid}")"); fi
    done
    kill -STOP "${pids[@]}" 2>/dev/null || true
    kill -KILL "${pids[@]}" 2>/dev/null || true
    _gate_pause
  done
  _gate_marked_pids_into pids
  for pid in ${pids[@]+"${pids[@]}"}; do left_names+=("$(_gate_sanitized_name "${pid}")"); done
  GATE_REAP_DETAIL="marked process(es) could not be stopped: ${left_names[*]:-unknown}"
  printf 'gate_reap: %s\n' "${GATE_REAP_DETAIL}" >&2
  return 1
}

_gate_env_allowed() {
  local n=""
  case "$1" in LC_*|XDG_*_HOME|GIT_AUTHOR_*|GIT_COMMITTER_*|PATH|HOME|TMPDIR) return 0 ;; esac
  for n in "${GATE_ENV_ALLOWED_NAMES[@]}"; do if [[ "$1" == "${n}" ]]; then return 0; fi; done
  return 1
}

_gate_env_userinfo_free() {
  local url="$1" allow_path="${2:-}" scheme="" rest="" authority="" suffix="" hostport=""
  local scheme_re='^([A-Za-z][A-Za-z0-9+.-]*://)(.*)$'
  local host_re='^(\[[0-9A-Fa-f:.]+(%25[A-Za-z0-9._-]+)?\]|[A-Za-z0-9][A-Za-z0-9._-]*)(:[0-9]+)?$'
  if [[ "${url}" =~ ${scheme_re} ]]; then scheme="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[2]}"; else rest="${url}"; fi
  authority="${rest%%[/?#]*}"; suffix="${rest#"${authority}"}"
  if [[ -n "${allow_path}" ]]; then [[ -z "${suffix}" || ( "${suffix}" == /* && "${suffix}" != *[@?#]* ) ]] || return 1
  else [[ -z "${suffix}" || "${suffix}" == / ]] || return 1; fi
  hostport="${authority##*@}"
  [[ "${hostport}" =~ ${host_re} ]] || return 1
  printf '%s%s%s' "${scheme}" "${hostport}" "${suffix}"
}

gate_env_build() {
  local orig_home="${_CLEAN_ROOM_HOME:-${HOME:-}}" orig_path="${_CLEAN_ROOM_PATH:-${PATH:-}}"
  local name="" val="" stripped="" u="" out="" ok=1
  local -a withheld_names=() urls=()
  GATE_ENV=() GATE_ENV_NOTES=()
  GATE_ENV_PATH="${orig_home:+${orig_home}/.local/bin:}${orig_path}"
  if [[ -n "${orig_home}" ]]; then GATE_ENV+=("HOME=${orig_home}"); fi
  while IFS= read -r name; do
    case "${name}" in PATH|HOME|TMPDIR|CLEAN_ROOM_*|_CLEAN_ROOM_*) continue ;; esac
    if ! _gate_env_allowed "${name}"; then withheld_names+=("${name}"); continue; fi
    val="${!name}"
    case "${name}" in
      HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|http_proxy|https_proxy|all_proxy)
        if [[ -z "${val}" ]]; then GATE_ENV+=("${name}=")
        elif stripped="$(_gate_env_userinfo_free "${val}")"; then
          [[ "${stripped}" == "${val}" ]] || GATE_ENV_NOTES+=("gate environment: ${name} passed without userinfo")
          GATE_ENV+=("${name}=${stripped}")
        else GATE_ENV_NOTES+=("gate environment: ${name} withheld (not a plain proxy address)"); withheld_names+=("${name}"); fi ;;
      PIP_INDEX_URL|PIP_EXTRA_INDEX_URL)
        if [[ -z "${val}" ]]; then GATE_ENV+=("${name}=")
        else
          ok=1 out=""; read -r -a urls <<< "${val}"
          for u in ${urls[@]+"${urls[@]}"}; do
            if stripped="$(_gate_env_userinfo_free "${u}" path)"; then out+="${out:+ }${stripped}"; else ok=0; fi
          done
          if (( ok )); then
            [[ "${out}" == "${val}" ]] || GATE_ENV_NOTES+=("gate environment: ${name} passed without userinfo")
            GATE_ENV+=("${name}=${out}")
          else GATE_ENV_NOTES+=("gate environment: ${name} withheld (not a plain index URL)"); withheld_names+=("${name}"); fi
        fi ;;
      *) GATE_ENV+=("${name}=${val}") ;;
    esac
  done < <(compgen -e)
  GATE_ENV_WITHHELD="${withheld_names[*]:-}" GATE_ENV_READY=1
}

gate_env_report() {
  if (( GATE_ENV_REPORTED )); then return 0; fi
  GATE_ENV_REPORTED=1
  local note=""
  for note in ${GATE_ENV_NOTES[@]+"${GATE_ENV_NOTES[@]}"}; do printf '%s\n' "${note}" >&2; done
  if [[ -n "${GATE_ENV_WITHHELD}" ]]; then
    printf 'Pre-commit gate environment: these variables are not passed to repository hooks or installers: %s\n' "${GATE_ENV_WITHHELD}"
  fi
}

gate_has() {
  local cmd="$1" dir=""
  local -a dirs=()
  if [[ "${cmd}" == */* ]]; then [[ -f "${cmd}" && -x "${cmd}" ]]; return; fi
  IFS=: read -r -a dirs <<< "${GATE_ENV_PATH:-${PATH:-}}"
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    [[ -n "${dir}" ]] || dir="."
    if [[ -f "${dir}/${cmd}" && -x "${dir}/${cmd}" ]]; then return 0; fi
  done
  return 1
}

_gate_exec_child() {
  local setpriv_bin="$1" env_bin="$2" n_env="$3" entry="" fd="" fd_dir=""
  shift 3
  local -a run_env=("${@:1:${n_env}}")
  shift "${n_env}"
  if [[ "${GATE_MARK_ENABLED}" == "1" ]]; then
    ulimit -x "${GATE_MARK_LOCKS}" || exit 126
    if [[ -n "${GATE_MARK_RSS}" ]]; then ulimit -m "${GATE_MARK_RSS}" || exit 126; fi
  fi
  if [[ -d /proc/self/fd ]]; then fd_dir="/proc/self/fd"; elif [[ -d /dev/fd ]]; then fd_dir="/dev/fd"; fi
  if [[ -n "${fd_dir}" ]]; then
    for entry in "${fd_dir}"/*; do
      fd="${entry##*/}"
      if [[ "${fd}" =~ ^[0-9]+$ ]] && (( fd > 2 )); then eval "exec ${fd}>&-" 2>/dev/null || true; fi
    done
  else
    for (( fd = 3; fd <= 64; fd++ )); do eval "exec ${fd}>&-" 2>/dev/null || true; done
  fi
  if [[ -n "${setpriv_bin}" ]]; then exec "${setpriv_bin}" --no-new-privs "${env_bin}" -i "${run_env[@]}" "$@" </dev/null; fi
  exec "${env_bin}" -i "${run_env[@]}" "$@" </dev/null
}

_gate_find_setpriv() {
  if declare -F trusted_tool_path >/dev/null 2>&1 && [[ -n "${TRUSTED_TOOLS_PATH:-}" ]]; then
    trusted_tool_path setpriv 2>/dev/null || true
  else
    command -v setpriv 2>/dev/null || true
  fi
}

gate_setpriv_missing() {
  [[ "${OSTYPE:-}" == linux* ]] && (( EUID != 0 )) && [[ -z "$(_gate_find_setpriv)" ]]
}

gate_run() {
  (( BASH_SUBSHELL == 0 )) || _gate_fatal "gate_run must not be called inside a subshell or command substitution"
  [[ -z "${GATE_TAMPER:-}" ]] || return 125
  if [[ "${GATE_MARK_ENABLED}" -eq 0 && -r /proc/self/limits ]]; then gate_mark_init; fi
  if (( ! GATE_ENV_READY )); then gate_env_build; fi
  gate_env_report
  if [[ -z "${GATE_TMP}" || ! -d "${GATE_TMP}" || -L "${GATE_TMP}" ]]; then
    local base="${_CLEAN_ROOM_TMPBASE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
    GATE_TMP="$(mktemp -d "${base%/}/gate.XXXXXX")" || _gate_fatal "gate_run: failed to create GATE_TMP"
    chmod 700 "${GATE_TMP}" 2>/dev/null || true
  fi
  local setpriv_bin="" env_bin=""
  if declare -F trusted_tool_path >/dev/null 2>&1 && [[ -n "${TRUSTED_TOOLS_PATH:-}" ]]; then
    env_bin="$(trusted_tool_path env 2>/dev/null || true)"
  else
    env_bin="$(command -v env 2>/dev/null || true)"
  fi
  [[ -n "${env_bin}" ]] || { [[ -x /usr/bin/env ]] && env_bin=/usr/bin/env || env_bin=/bin/env; }
  [[ -x "${env_bin}" ]] || _gate_fatal "gate_run: env binary not found"
  if [[ "${OSTYPE:-}" == linux* ]]; then
    setpriv_bin="$(_gate_find_setpriv)"
    if [[ -z "${setpriv_bin}" ]]; then
      if (( EUID != 0 )); then
        _gate_fatal "setup-error: setpriv is required on Linux for non-root jobs"
      elif (( ! _GATE_SETPRIV_WARNED )); then
        _GATE_SETPRIV_WARNED=1
        printf '::warning::setpriv not found on Linux; running gate without --no-new-privs (root job)\n' >&2
      fi
    fi
  fi
  local hook_path="${GATE_PATH_PREFIX:+${GATE_PATH_PREFIX}:}${GATE_ENV_PATH}"
  local -a run_env=(${GATE_ENV[@]+"${GATE_ENV[@]}"} "PATH=${hook_path}" "TMPDIR=${GATE_TMP}")
  if declare -F gate_baseline >/dev/null 2>&1; then gate_baseline; fi
  # shellcheck disable=SC2034
  GATE_OPEN=1 GATE_RAN=1 GATE_OUTPUT=""
  local cap_file="" rc=0
  if [[ "${GATE_STREAM:-0}" != "1" ]]; then
    cap_file="$(mktemp "${TMPDIR:-/tmp}/gate-out.XXXXXX")" || _gate_fatal "gate_run: failed to create capture file"
    ( _gate_exec_child "${setpriv_bin}" "${env_bin}" "${#run_env[@]}" "${run_env[@]}" "$@" ) >"${cap_file}" 2>&1 &
    wait $! || rc=$?
  else
    ( _gate_exec_child "${setpriv_bin}" "${env_bin}" "${#run_env[@]}" "${run_env[@]}" "$@" ) &
    wait $! || rc=$?
  fi
  if ! gate_reap; then
    if [[ -n "${cap_file}" ]]; then rm -rf -- "${cap_file}" 2>/dev/null || true; fi
    _gate_fatal "gate_run: ${GATE_REAP_DETAIL:-marked process could not be stopped}"
  fi
  if [[ -n "${cap_file}" ]]; then
    # shellcheck disable=SC2034
    if [[ -f "${cap_file}" && ! -L "${cap_file}" ]]; then GATE_OUTPUT="$(<"${cap_file}")"; fi
    rm -rf -- "${cap_file}" 2>/dev/null || true
  fi
  if declare -F gate_barrier >/dev/null 2>&1; then gate_barrier
  else
    # shellcheck disable=SC2034
    GATE_OPEN=0
  fi
  return "${rc}"
}
# END bundled: lib/gate-run.lib.sh
# shellcheck source=lib/clean-room.lib.sh
# BEGIN bundled: lib/clean-room.lib.sh
# shellcheck shell=bash
# clean-room.lib.sh — Entry, barrier, git pins & sanitize, file pins, and gh/git_net helpers.

[[ -n "${CLEAN_ROOM_SH_LOADED:-}" ]] && return 0
CLEAN_ROOM_SH_LOADED=1

_CLEAN_ROOM_ACTIVE=0 _CLEAN_ROOM_NO_XTRACE=0 _CLEAN_ROOM_GIT_PINS_READY=0
# shellcheck disable=SC2034
CLEAN_ROOM_FATAL=0
GATE_TAMPER="" TRUSTED_TOOLS_START_PATH="" TRUSTED_TOOLS_PATH=""
_CR_PRIVATE_HOME="" _CR_REPO_DIR="" _CR_SAFE_DIRS=()
_CR_ID_AUTHOR_NAME="" _CR_ID_AUTHOR_EMAIL="" _CR_ID_COMMITTER_NAME="" _CR_ID_COMMITTER_EMAIL=""
_CR_ID_USER_NAME="" _CR_ID_USER_EMAIL=""
_CR_BASE_SET=0 _CR_BASE_REFS="" _CR_BASE_SYMREF="" _CR_BASE_HEAD="" _CR_BASE_CFG_SHA="" _CR_BASE_OP_STATE=""
_CR_LAST_PRE_CONFIG_SHA="" _CR_LAST_HAD_WORKTREE_CFG=0

_CR_STASH_FIXED=" PUSH_TOKEN GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_WORKFLOW_TOKEN REVIEW_TOKEN GITLAB_TOKEN CI_JOB_TOKEN FULLSEND_JOB_TOKEN FULLSEND_FORGE_TOKEN FULLSEND_GITLAB_POLLER_TOKEN FULLSEND_GITLAB_ANALYST_TOKEN FULLSEND_GITLAB_CODER_TOKEN FULLSEND_BOT_ROLE_TOKEN FULLSEND_DISPATCH_SECRET FULLSEND_ID_TOKEN CI_REPOSITORY_URL CI_REGISTRY_PASSWORD CI_DEPENDENCY_PROXY_PASSWORD ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_RUNTIME_TOKEN GOOGLE_APPLICATION_CREDENTIALS GCP_OIDC_TOKEN_FILE FULLSEND_GCP_OIDC_URL FULLSEND_GCP_OIDC_AUTH_FILE CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE OTEL_EXPORTER_OTLP_HEADERS JIRA_TOKEN JIRA_USER_EMAIL FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET "

clean_room_fatal() {
  trap - ERR
  # shellcheck disable=SC2034
  CLEAN_ROOM_FATAL=1 POST_FAILURE_REPORTED=true
  printf '::error::%s\n' "$1" >&2; exit 1
}

_cr_has_ctrl() { local LC_ALL=C; [[ "$1" =~ [[:cntrl:]] ]]; }

_cr_pin_maps_init() {
  if [[ "$(declare -p _CR_PIN_PATH 2>/dev/null || true)" != "declare -A "* ]]; then
    declare -gA _CR_PIN_PATH=() _CR_PIN_HASH=()
  fi
}

gh() {
  local _x=0 _rc=0
  if [[ $- == *x* ]]; then _x=1; set +x; fi
  (
    if [[ -n "${GH_TOKEN:-}" ]]; then
      export GH_TOKEN
      if [[ -n "${GH_HOST:-}" ]]; then
        # shellcheck disable=SC2030 # enterprise token vars are scoped to this child gh call on purpose
        export GH_ENTERPRISE_TOKEN="${GH_TOKEN}"
        # shellcheck disable=SC2030 # enterprise token vars are scoped to this child gh call on purpose
        export GITHUB_ENTERPRISE_TOKEN="${GH_TOKEN}"
      else
        unset GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
      fi
    else
      unset GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    fi
    command gh "$@"
  ) || _rc=$?
  if (( _x && ! _CLEAN_ROOM_NO_XTRACE )); then set -x; fi
  return "${_rc}"
}

trusted_sha256() {
  local tool="" hash=""
  if tool="$(command -p -v sha256sum 2>/dev/null)" && [[ "${tool}" == /* ]]; then
    read -r hash _ < <("${tool}" -- "$1" 2>/dev/null) || return 1
  elif tool="$(command -p -v shasum 2>/dev/null)" && [[ "${tool}" == /* ]]; then
    read -r hash _ < <("${tool}" -a 256 -- "$1" 2>/dev/null) || return 1
  else return 1; fi
  [[ "${hash}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${hash}"
}

_cr_path_root_unwritable() {
  local p="$1" uid="" mode=""
  if [[ "${OSTYPE:-}" == darwin* ]]; then read -r uid mode <<< "$(command -p stat -f '%u %Lp' -- "${p}" 2>/dev/null)" || return 1
  else read -r uid mode <<< "$(command -p stat -c '%u %a' -- "${p}" 2>/dev/null)" || return 1; fi
  [[ "${uid}" =~ ^[0-9]+$ && "${mode}" =~ ^[0-7]+$ ]] && (( uid == 0 && (8#${mode} & 0002) == 0 )) || return 1
  if (( EUID != 0 )) && [[ -w "${p}" ]]; then return 1; fi
}

_cr_vouched() {
  [[ "${TRUSTED_TOOLS_TEST_HARNESS:-}" == "agents-test-lib" ]] || return 1
  local target="$1" target_p="" home="" home_p="" dir="" dir_p="" entry="" entry_p=""
  local -a dirs=() path_dirs=()
  target_p="$(cd -P -- "${target}" 2>/dev/null && pwd -P)" || target_p="${target}"
  if [[ "${_CLEAN_ROOM_HOME:-${HOME:-}}" == /?* ]]; then
    home="${_CLEAN_ROOM_HOME:-${HOME}}"; home="${home%/}"
    home_p="$(cd -P -- "${home}" 2>/dev/null && pwd -P)" || home_p="${home}"
  fi
  IFS=: read -r -a dirs <<< "${TRUSTED_TOOLS_TEST_DIRS:-}"
  IFS=: read -r -a path_dirs <<< "${TRUSTED_TOOLS_START_PATH:-${PATH}}"
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    [[ "${dir}" == /?* ]] || continue
    dir="${dir%/}"; dir_p="$(cd -P -- "${dir}" 2>/dev/null && pwd -P)" || dir_p="${dir}"
    if ! [[ "${target}" == "${dir}" || "${target}" == "${dir}/"* || "${target_p}" == "${dir_p}" || "${target_p}" == "${dir_p}/"* ]]; then continue; fi
    if [[ -n "${home}" ]] && [[ "${home}" == "${dir}" || "${home_p}" == "${dir_p}" ]]; then continue; fi
    for entry in ${path_dirs[@]+"${path_dirs[@]}"}; do
      entry="${entry%/}"; [[ -n "${entry}" ]] || continue
      if [[ "${entry}" == "${dir}" ]]; then continue 2; fi
      entry_p="$(cd -P -- "${entry}" 2>/dev/null && pwd -P)" || entry_p=""
      if [[ -n "${entry_p}" && "${entry_p}" == "${dir_p}" ]]; then continue 2; fi
    done
    return 0
  done
  return 1
}

_cr_dir_trusted() {
  local d="$1"
  while :; do
    [[ -d "${d}" ]] && _cr_path_root_unwritable "${d}" || return 1
    [[ "${d}" == / ]] && return 0
    d="${d%/*}"; [[ -n "${d}" ]] || d=/
  done
}

_cr_file_trusted() {
  local p="$1" parent="" target="" hops=0 rl="" c="" up=""
  rl="$(command -p -v readlink 2>/dev/null)" || return 1
  while :; do
    parent="${p%/*}"; [[ -n "${parent}" ]] || parent=/
    c="${parent}"
    while [[ -n "${c}" && "${c}" != / ]]; do
      if [[ -L "${c}" ]]; then up="${c%/*}"; _cr_path_root_unwritable "${up:-/}" || return 1; fi
      c="${c%/*}"
    done
    parent="$(cd -P -- "${parent}" 2>/dev/null && pwd -P)" || return 1
    _cr_dir_trusted "${parent}" || return 1
    [[ -L "${p}" ]] || break
    hops=$((hops + 1)); (( hops <= 40 )) || return 1
    target="$("${rl}" -- "${p}")" || return 1
    case "${target}" in /*) p="${target}" ;; *) p="${parent%/}/${target}" ;; esac
  done
  [[ -f "${p}" && -x "${p}" ]] && _cr_path_root_unwritable "${p}"
}

_cr_build_trusted_path() {
  local start_path="$1" orig_home="$2" entry="" resolved="" out="" home="" home_p="" p="" up="" bad=0
  local -a config_entries=()
  TRUSTED_TOOLS_START_PATH="${start_path}"
  if [[ "${orig_home}" == /?* ]]; then
    home="${orig_home%/}"; home_p="$(cd -P -- "${home}" 2>/dev/null && pwd -P)" || home_p="${home}"
  fi
  IFS=: read -r -a config_entries <<< "${start_path}"
  for entry in ${config_entries[@]+"${config_entries[@]}"}; do
    [[ "${entry}" == /* ]] || continue
    [[ "${entry}" == / ]] || entry="${entry%/}"
    [[ -d "${entry}" ]] || continue
    if [[ -n "${home}" ]] && [[ "${entry}" == "${home}/.local/bin" || "${entry}" == "${home}/.local/bin/"* ]]; then continue; fi
    if _cr_vouched "${entry}"; then
      if [[ ":${out}:" != *":${entry}:"* ]]; then out="${out:+${out}:}${entry}"; fi
      continue
    fi
    if [[ -n "${home}" ]] && [[ "${entry}" == "${home}" || "${entry}" == "${home}/"* ]]; then continue; fi
    p="${entry}" bad=0
    while [[ -n "${p}" && "${p}" != / ]]; do
      if [[ -L "${p}" ]]; then up="${p%/*}"; _cr_path_root_unwritable "${up:-/}" || { bad=1; break; }; fi
      p="${p%/*}"
    done
    (( bad )) && continue
    resolved="$(cd -P -- "${entry}" 2>/dev/null && pwd -P)" || continue
    if [[ -n "${home_p}" ]] && [[ "${resolved}" == "${home_p}" || "${resolved}" == "${home_p}/"* ]]; then continue; fi
    _cr_dir_trusted "${resolved}" || continue
    if [[ ":${out}:" != *":${resolved}:"* ]]; then out="${out:+${out}:}${resolved}"; fi
  done
  TRUSTED_TOOLS_PATH="${out}"
}

trusted_tool_path() {
  local dir=""
  local -a dirs=()
  IFS=: read -r -a dirs <<< "${TRUSTED_TOOLS_PATH}"
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    [[ -n "${dir}" && -f "${dir}/$1" && -x "${dir}/$1" ]] || continue
    if _cr_vouched "${dir}" || _cr_file_trusted "${dir}/$1"; then printf '%s\n' "${dir}/$1"; return 0; fi
    return 1
  done
  return 1
}

_cr_path_untrusted_reason() {
  local p="$1" uid="" mode=""
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    read -r uid mode <<< "$(command -p stat -f '%u %Lp' -- "${p}" 2>/dev/null)" || { printf '%s cannot be inspected\n' "${p}"; return 0; }
  else
    read -r uid mode <<< "$(command -p stat -c '%u %a' -- "${p}" 2>/dev/null)" || { printf '%s cannot be inspected\n' "${p}"; return 0; }
  fi
  if ! [[ "${uid}" =~ ^[0-9]+$ && "${mode}" =~ ^[0-7]+$ ]]; then
    printf '%s cannot be inspected\n' "${p}"; return 0
  fi
  if (( uid != 0 )); then
    printf '%s is owned by uid %s, expected root\n' "${p}" "${uid}"; return 0
  fi
  if (( (8#${mode} & 0002) != 0 )); then
    printf '%s is writable by others (mode %s)\n' "${p}" "${mode}"; return 0
  fi
  if (( EUID != 0 )) && [[ -w "${p}" ]]; then
    printf '%s is writable by the job user\n' "${p}"; return 0
  fi
  return 1
}

_cr_dir_untrusted_reason() {
  local entry="$1" orig_home="${_CLEAN_ROOM_HOME:-${HOME:-}}" home="" home_p="" p="" up="" resolved="" d="" reason=""
  [[ "${entry}" == / ]] || entry="${entry%/}"
  if [[ "${orig_home}" == /?* ]]; then
    home="${orig_home%/}"; home_p="$(cd -P -- "${home}" 2>/dev/null && pwd -P)" || home_p="${home}"
  fi
  if [[ -n "${home}" ]] && [[ "${entry}" == "${home}" || "${entry}" == "${home}/"* ]]; then
    printf "%s is inside the job user's home directory\n" "${entry}"; return 0
  fi
  p="${entry}"
  while [[ -n "${p}" && "${p}" != / ]]; do
    if [[ -L "${p}" ]]; then
      up="${p%/*}"; [[ -n "${up}" ]] || up=/
      if ! _cr_path_root_unwritable "${up}"; then
        printf '%s is reached through a symlink in a directory the job user can write\n' "${entry}"; return 0
      fi
    fi
    p="${p%/*}"
  done
  resolved="$(cd -P -- "${entry}" 2>/dev/null && pwd -P)" || { printf '%s cannot be resolved\n' "${entry}"; return 0; }
  if [[ -n "${home_p}" ]] && [[ "${resolved}" == "${home_p}" || "${resolved}" == "${home_p}/"* ]]; then
    printf "%s is inside the job user's home directory\n" "${entry}"; return 0
  fi
  d="${resolved}"
  while :; do
    if reason="$(_cr_path_untrusted_reason "${d}")"; then
      printf '%s\n' "${reason}"; return 0
    fi
    [[ "${d}" == / ]] && break
    d="${d%/*}"; [[ -n "${d}" ]] || d=/
  done
  return 1
}

trusted_tools_require() {
  local name="" where="" reason="" missing=0 excluded=0
  for name in "$@"; do
    trusted_tool_path "${name}" >/dev/null && continue
    where=""
    if [[ -n "${TRUSTED_TOOLS_PATH}" ]]; then where="$(PATH="${TRUSTED_TOOLS_PATH}" command -v "${name}" 2>/dev/null || true)"; fi
    if [[ "${where}" == /* ]]; then
      printf 'ERROR: required tool %s resolves to %s, which fails trusted-tool checks\n' "${name}" "${where}" >&2
    else
      where=""
      if [[ -n "${TRUSTED_TOOLS_START_PATH:-${PATH}}" ]]; then where="$(PATH="${TRUSTED_TOOLS_START_PATH:-${PATH}}" command -v "${name}" 2>/dev/null || true)"; fi
      if [[ "${where}" == /* ]]; then
        reason="$(_cr_dir_untrusted_reason "${where%/*}" || true)"
        if [[ -n "${reason}" ]]; then
          printf 'ERROR: required tool %s is only in %s, which is excluded from the trusted PATH: %s\n' "${name}" "${where%/*}" "${reason}" >&2
        else
          printf 'ERROR: required tool %s is only in %s, which is excluded from the trusted PATH\n' "${name}" "${where%/*}" >&2
        fi
        excluded=1
      else printf 'ERROR: required tool %s is not on PATH\n' "${name}" >&2; fi
    fi
    missing=1
  done
  if (( excluded )); then
    printf 'Tool directories and their parent directories must be owned by root and not writable by the job user. Fix the owner or mode (for example: sudo chown root:root /usr), or install the tools in such a directory.\n' >&2
  fi
  return "${missing}"
}

_cr_env_class() {
  case "$1" in
    HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|http_proxy|https_proxy|all_proxy|no_proxy|PUSH_TOKEN_SOURCE|GIT_AUTHOR_*|GIT_COMMITTER_*|GIT_BOT_EMAIL|GIT_SSL_CAINFO|GIT_SSL_CAPATH)
      printf 'pass'; return 0 ;;
  esac
  if [[ "${_CR_STASH_FIXED}" == *" $1 "* ]]; then printf 'stash'; return 0; fi
  case "$1" in
    *TOKEN*|*SECRET*|*PASSWORD*|*_API_KEY|*_PAT|*CREDENTIAL*|CI_JOB_JWT*|OTEL_EXPORTER_OTLP_*HEADERS) printf 'stash'; return 0 ;;
    GIT_*|BASH_ENV|ENV|SHELLOPTS|BASHOPTS|XDG_*|GH_CONFIG_DIR|GLAB_CONFIG_DIR|CURL_HOME|NETRC|PYTHONPATH|PYTHONSTARTUP|PYTHONHOME|PYTHONUSERBASE|GITLEAKS_CONFIG|GITLEAKS_CONFIG_TOML|LD_*|DYLD_*|GCONV_PATH|OPENSSL_CONF|OPENSSL_MODULES|OPENSSL_ENGINES)
      printf 'drop'; return 0 ;;
  esac
  if [[ "$2" =~ [A-Za-z][A-Za-z0-9+.-]*://[^/@[:space:]]+@ ]]; then printf 'stash'; return 0; fi
  printf 'pass'
}

clean_room_git_pins_export() {
  if (( _CLEAN_ROOM_GIT_PINS_READY )); then return 0; fi
  _CLEAN_ROOM_GIT_PINS_READY=1
  export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null \
    GIT_NO_LAZY_FETCH=1 GIT_LFS_SKIP_SMUDGE=1 GIT_ALLOW_PROTOCOL=https:file \
    GIT_PAGER=cat GIT_EDITOR=: GIT_SEQUENCE_EDITOR=: GIT_SSH_COMMAND=false
  local count="${GIT_CONFIG_COUNT:-0}" kv=""
  [[ "${count}" =~ ^[0-9]+$ ]] || count=0
  local lfs_bin="git-lfs"
  if [[ -n "${TRUSTED_TOOLS_PATH:-}" ]]; then
    lfs_bin="$(trusted_tool_path git-lfs 2>/dev/null || echo false)"
  fi
  local -a pairs=(
    core.hooksPath=/dev/null core.fsmonitor=false core.useBuiltinFSMonitor=false
    core.attributesFile=/dev/null core.commitGraph=false advice.graftFileDeprecated=false
    commit.gpgSign=false tag.gpgSign=false log.showSignature=false
    gc.auto=0 maintenance.auto=false protocol.ext.allow=never
    credential.helper= core.askPass= safe.bareRepository=explicit
    submodule.recurse=false fetch.recurseSubmodules=false push.recurseSubmodules=no
    diff.ignoreSubmodules=dirty
    "filter.lfs.clean=${lfs_bin} clean -- %f" "filter.lfs.smudge=${lfs_bin} smudge -- %f"
    "filter.lfs.process=${lfs_bin} filter-process" filter.lfs.required=true
  )
  for kv in "${pairs[@]}"; do
    export "GIT_CONFIG_KEY_${count}=${kv%%=*}" "GIT_CONFIG_VALUE_${count}=${kv#*=}"
    count=$((count + 1))
  done
  export GIT_CONFIG_COUNT="${count}"
}

_cr_read_identity_file() {
  local f="$1" k="" v="" var=""
  [[ -f "${f}" && ! -L "${f}" ]] || return 0
  for k in name email; do
    var="_CR_ID_USER_${k^^}"
    [[ -z "${!var}" ]] || continue
    v="$(git config --file "${f}" --no-includes --get "user.${k}" 2>/dev/null || true)"
    if [[ -n "${v}" ]]; then _cr_has_ctrl "${v}" && clean_room_fatal "git user.${k} contains control characters"; printf -v "${var}" '%s' "${v}"; fi
  done
}

_cr_init_identity() {
  local var=""
  for var in GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL; do
    if [[ -n "${!var:-}" ]]; then _cr_has_ctrl "${!var}" && clean_room_fatal "${var} contains control characters"; fi
  done
  _CR_ID_AUTHOR_NAME="${GIT_AUTHOR_NAME:-}" _CR_ID_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-}"
  _CR_ID_COMMITTER_NAME="${GIT_COMMITTER_NAME:-}" _CR_ID_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-}"
  if [[ ( -z "${_CR_ID_AUTHOR_NAME}" && -z "${_CR_ID_COMMITTER_NAME}" ) \
     || ( -z "${_CR_ID_AUTHOR_EMAIL}" && -z "${_CR_ID_COMMITTER_EMAIL}" ) ]]; then
    if [[ -n "${_CLEAN_ROOM_HOME:-}" ]]; then _cr_read_identity_file "${_CLEAN_ROOM_HOME}/.gitconfig"; fi
  fi
}

_cr_write_global_gitconfig() {
  local cfg="${HOME}/.gitconfig" d=""
  local uname="${_CR_ID_COMMITTER_NAME:-${_CR_ID_AUTHOR_NAME:-${_CR_ID_USER_NAME}}}"
  local uemail="${_CR_ID_COMMITTER_EMAIL:-${_CR_ID_AUTHOR_EMAIL:-${_CR_ID_USER_EMAIL}}}"
  : > "${cfg}" || return 1
  for d in ${_CR_SAFE_DIRS[@]+"${_CR_SAFE_DIRS[@]}"}; do if [[ -n "${d}" ]]; then git config --file "${cfg}" --add safe.directory "${d}" || return 1; fi; done
  if [[ -n "${uname}" ]]; then git config --file "${cfg}" -- user.name "${uname}" || return 1; fi
  if [[ -n "${uemail}" ]]; then git config --file "${cfg}" -- user.email "${uemail}" || return 1; fi
}

_cr_refresh_home() {
  local base="${_CLEAN_ROOM_TMPBASE:-/tmp}" new_home="" old_home="${_CR_PRIVATE_HOME}"
  new_home="$(mktemp -d "${base%/}/cr.XXXXXX")" || return 1
  { chmod 700 "${new_home}" && mkdir -p "${new_home}/tmp"; } || { rm -rf "${new_home}"; return 1; }
  _CR_PRIVATE_HOME="${new_home}"
  export HOME="${new_home}" TMPDIR="${new_home}/tmp" GIT_CONFIG_GLOBAL="${new_home}/.gitconfig"
  _cr_write_global_gitconfig || return 1
  if [[ -n "${old_home}" && "${old_home}" != "${new_home}" ]]; then
    chmod -R u+rwx "${old_home}" 2>/dev/null || true
    rm -rf "${old_home}" 2>/dev/null || true
  fi
}

_cr_gitconfig_allowed() {
  local k="$1" v="$2" rest="" auth=""
  if _cr_has_ctrl "${k}" || _cr_has_ctrl "${v}"; then return 1; fi
  case "${k}" in
    core.repositoryformatversion|core.filemode|core.bare|core.logallrefupdates|core.ignorecase|core.precomposeunicode|core.symlinks|core.autocrlf|core.eol|extensions.objectformat|extensions.refstorage|extensions.partialclone|remote.origin.fetch|remote.*.promisor|remote.*.partialclonefilter|http.sslcainfo|http.sslcapath|http.*.sslcainfo|http.*.sslcapath) return 0 ;;
    remote.origin.url) [[ "${v}" == https://* ]] || return 1; rest="${v#https://}"; auth="${rest%%[/?#]*}"; [[ -n "${auth}" && "${auth}" != *@* ]] ;;
    branch.*.remote) [[ "${v}" == "origin" ]] ;;
    branch.*.merge)  [[ "${v}" == refs/heads/* ]] ;;
    *) return 1 ;;
  esac
}

_git_sanitize_dir() {
  local gd="$1" nested_wt="${2:-}" is_top="${3:-0}" p="" tmp_cfg="" rec="" key="" val="" rc=0 i=0
  [[ -d "${gd}" && ! -L "${gd}" && -f "${gd}/config" && ! -L "${gd}/config" && -f "${gd}/HEAD" && ! -L "${gd}/HEAD" ]] || return 1
  for p in "${gd}/refs" "${gd}/info" "${gd}/reftable"; do if [[ -e "${p}" || -L "${p}" ]]; then [[ -d "${p}" && ! -L "${p}" ]] || return 1; fi; done
  for p in "${gd}/commondir" "${gd}/objects/info/alternates"; do [[ ! -e "${p}" && ! -L "${p}" ]] || return 1; done
  for p in "${gd}/config.worktree" "${gd}/info/attributes"; do if [[ -d "${p}" && ! -L "${p}" ]]; then return 1; fi; done
  if (( is_top )); then
    _CR_LAST_PRE_CONFIG_SHA="$(trusted_sha256 "${gd}/config")" || return 1
    if [[ -e "${gd}/config.worktree" || -L "${gd}/config.worktree" ]]; then _CR_LAST_HAD_WORKTREE_CFG=1; else _CR_LAST_HAD_WORKTREE_CFG=0; fi
  fi
  local -a kept_k=() kept_v=()
  tmp_cfg="$(mktemp "${gd}/config.cr.XXXXXX")" || return 1
  while IFS= read -r -d '' rec; do
    if [[ "${rec}" == *$'\n'* ]]; then key="${rec%%$'\n'*}"; val="${rec#*$'\n'}"; else key="${rec}"; val="true"; fi
    if _cr_gitconfig_allowed "${key}" "${val}"; then kept_k+=("${key}"); kept_v+=("${val}"); fi
  done < <(git config --file "${gd}/config" --no-includes --null --list 2>/dev/null)
  git config --file "${gd}/config" --no-includes --null --list >/dev/null 2>&1 || rc=$?
  if (( rc != 0 )); then rm -f "${tmp_cfg}"; return 1; fi
  : > "${tmp_cfg}"
  for (( i = 0; i < ${#kept_k[@]}; i++ )); do
    git config --file "${tmp_cfg}" --add -- "${kept_k[i]}" "${kept_v[i]}" || { rm -f "${tmp_cfg}"; return 1; }
  done
  if [[ -n "${nested_wt}" ]]; then git config --file "${tmp_cfg}" core.worktree "${nested_wt}" || { rm -f "${tmp_cfg}"; return 1; }; fi
  mv -f -- "${tmp_cfg}" "${gd}/config" || { rm -f "${tmp_cfg}"; return 1; }
  rm -f -- "${gd}/config.worktree" "${gd}/info/attributes" || return 1
}

_git_sanitize_nested_entry() {
  local entry="$1" wt="${1%/.git}" line="" gpath="" resolved_gd="" modules_root=""
  if [[ -d "${entry}" && ! -L "${entry}" ]]; then
    [[ -e "${entry}/HEAD" || -L "${entry}/HEAD" ]] || return 0
    _CR_SAFE_DIRS+=("${wt}"); _git_sanitize_dir "${entry}" "" 0 && return 0
  elif [[ -f "${entry}" && ! -L "${entry}" ]]; then
    _CR_SAFE_DIRS+=("${wt}")
    local LC_ALL=C fsize="" saw_nl=0
    if IFS= read -r line < "${entry}"; then saw_nl=1; fi
    fsize="$(command -p wc -c < "${entry}")"; fsize="${fsize//[[:space:]]/}"
    if [[ "${fsize}" =~ ^[0-9]+$ ]] && (( fsize == ${#line} + saw_nl )) && [[ "${line}" == "gitdir: "* ]]; then
      gpath="${line#gitdir: }"
      if [[ -n "${gpath}" ]] && ! _cr_has_ctrl "${gpath}" \
         && [[ -d "${_CR_REPO_DIR}/.git/modules" && ! -L "${_CR_REPO_DIR}/.git/modules" ]] \
         && modules_root="$(cd -P -- "${_CR_REPO_DIR}/.git/modules" 2>/dev/null && pwd -P)" \
         && resolved_gd="$(cd -P -- "${wt}" 2>/dev/null && cd -P -- "${gpath}" 2>/dev/null && pwd -P)" \
         && [[ "${resolved_gd}" == "${modules_root}/"* ]] && _git_sanitize_dir "${resolved_gd}" "${wt}" 0; then return 0; fi
    fi
  fi
  if _cr_has_ctrl "${entry}"; then
    printf 'git_sanitize: refused nested git entry (path has control characters)\n' >&2
  else
    printf 'git_sanitize: refused nested git entry: %s\n' "${entry}" >&2
  fi
  return 1
}

git_sanitize() {
  [[ -n "${_CR_REPO_DIR:-}" ]] || return 0
  _CR_SAFE_DIRS=("${_CR_REPO_DIR}")
  _git_sanitize_dir "${_CR_REPO_DIR}/.git" "" 1 || return 1
  local find_tmp="" entry=""
  find_tmp="$(mktemp "${TMPDIR:-/tmp}/cr-find.XXXXXX")" || return 1
  if ! find "${_CR_REPO_DIR}" -name .git -prune -print0 > "${find_tmp}" 2>/dev/null; then
    rm -f "${find_tmp}"; return 1
  fi
  # shellcheck disable=SC2094 # file is removed only on the way out of the loop
  while IFS= read -r -d '' entry; do
    [[ "${entry}" == "${_CR_REPO_DIR}/.git" ]] && continue
    _git_sanitize_nested_entry "${entry}" || { rm -f "${find_tmp}"; return 1; }
  done < "${find_tmp}"
  rm -f "${find_tmp}"
}

_CR_SCHEMA_LINK=""

_cr_sibling_link_target() {
  local p="$1" rl="" raw="" target="" dir="" resolved=""
  [[ -L "${p}" ]] || return 1
  rl="$(command -p -v readlink 2>/dev/null)" || return 1
  [[ "${rl}" == /* ]] || return 1
  raw="$("${rl}" -n -- "${p}" 2>/dev/null && printf x)" || return 1
  target="${raw%x}"
  [[ "${target}" != "${raw}" ]] || return 1
  if [[ -z "${target}" || "${target}" == */* || "${target}" == "." || "${target}" == ".." || "${target}" == *[[:cntrl:]]* ]]; then
    return 1
  fi
  if [[ "${p}" == */* ]]; then
    dir="${p%/*}"
    [[ -n "${dir}" ]] || dir=/
    resolved="${dir%/}/${target}"
  else
    resolved="${target}"
  fi
  [[ -f "${resolved}" && ! -L "${resolved}" ]] || return 1
  printf '%s\n' "${resolved}"
}

_cr_pin_type() {
  if [[ "$1" == "/proc/${PPID}/exe" ]]; then [[ -f "$1" ]] && return 0 || return 1; fi
  if [[ ! -e "$1" && ! -L "$1" ]]; then return 2; fi
  if [[ -L "$1" || ! -f "$1" ]]; then return 1; fi
}

pin_file() {
  _cr_pin_maps_init
  local label="$1" path="$2" expected="${3:-}" rc=0 hash=""
  [[ "${path}" == /* ]] || path="${PWD}/${path}"
  _cr_pin_type "${path}" || rc=$?
  if (( rc == 2 )); then [[ -z "${expected}" ]] || return 1; _CR_PIN_PATH["${label}"]="${path}"; _CR_PIN_HASH["${label}"]="absent"; return 0; fi
  (( rc == 0 )) || return 1
  hash="$(trusted_sha256 "${path}")" || return 1
  [[ -z "${expected}" || "${hash}" == "${expected}" ]] || return 1
  _CR_PIN_PATH["${label}"]="${path}"; _CR_PIN_HASH["${label}"]="${hash}"
}

pinned_path() {
  _cr_pin_maps_init
  local label="$1" src="" expected="" rc=0 dst="" actual="" cur_link=""
  [[ -n "${_CR_PIN_HASH[${label}]+x}" ]] || return 1
  src="${_CR_PIN_PATH[${label}]}"; expected="${_CR_PIN_HASH[${label}]}"
  if [[ "${label}" == "schema" && -n "${_CR_SCHEMA_LINK:-}" ]]; then
    cur_link="$(_cr_sibling_link_target "${_CR_SCHEMA_LINK}" 2>/dev/null || true)"
    [[ "${cur_link}" == "${src}" ]] || return 1
  fi
  _cr_pin_type "${src}" || rc=$?
  if [[ "${expected}" == "absent" ]]; then (( rc == 2 )) && return 0 || return 1; fi
  (( rc == 0 )) || return 1
  dst="$(mktemp "${HOME}/pin-${label//[^A-Za-z0-9._-]/_}.XXXXXX")" || return 1
  { cp -- "${src}" "${dst}" && actual="$(trusted_sha256 "${dst}")" && [[ "${actual}" == "${expected}" ]]; } || { rm -f "${dst}"; return 1; }
  printf '%s\n' "${dst}"
}

pins_changed() {
  _cr_pin_maps_init
  local label="" src="" expected="" rc=0 actual="" cur_link=""
  if (( ${#_CR_PIN_HASH[@]} == 0 )); then return 0; fi
  for label in "${!_CR_PIN_HASH[@]}"; do
    src="${_CR_PIN_PATH[${label}]}"; expected="${_CR_PIN_HASH[${label}]}"; rc=0
    if [[ "${label}" == "schema" && -n "${_CR_SCHEMA_LINK:-}" ]]; then
      cur_link="$(_cr_sibling_link_target "${_CR_SCHEMA_LINK}" 2>/dev/null || true)"
      if [[ "${cur_link}" != "${src}" ]]; then printf '%s\n' "${label}"; continue; fi
    fi
    _cr_pin_type "${src}" || rc=$?
    if [[ "${expected}" == "absent" ]]; then (( rc == 2 )) || printf '%s\n' "${label}"
    elif (( rc != 0 )); then printf '%s\n' "${label}"
    else actual="$(trusted_sha256 "${src}" 2>/dev/null || true)"; [[ "${actual}" == "${expected}" ]] || printf '%s\n' "${label}"; fi
  done
}

_cr_op_state() {
  local f="" p="" out=""
  for f in CHERRY_PICK_HEAD MERGE_HEAD REVERT_HEAD; do
    p="${_CR_REPO_DIR}/.git/${f}"
    if [[ ! -e "${p}" && ! -L "${p}" ]]; then out+="absent "
    elif [[ -f "${p}" && ! -L "${p}" ]]; then out+="$(trusted_sha256 "${p}" 2>/dev/null || echo err) "
    else out+="special "; fi
  done
  printf '%s' "${out}"
}

gate_baseline() {
  if [[ -n "${_CR_REPO_DIR:-}" ]]; then
    _CR_BASE_REFS="$(git -C "${_CR_REPO_DIR}" for-each-ref --format='%(refname) %(objectname) %(symref)' 2>/dev/null || true)"
    _CR_BASE_SYMREF="$(git -C "${_CR_REPO_DIR}" symbolic-ref -q HEAD 2>/dev/null || true)"
    _CR_BASE_HEAD="$(git -C "${_CR_REPO_DIR}" rev-parse -q --verify HEAD 2>/dev/null || true)"
    _CR_BASE_CFG_SHA="$(trusted_sha256 "${_CR_REPO_DIR}/.git/config" 2>/dev/null || true)"
    _CR_BASE_OP_STATE="$(_cr_op_state)"
  fi
  _CR_BASE_SET=1
}

gate_tampered() { [[ -n "${GATE_TAMPER:-}" ]]; }

_cr_compare_refs() {
  local line="" r=""
  declare -A old_map=() new_map=()
  while IFS= read -r line; do if [[ -n "${line}" ]]; then old_map["${line%% *}"]="${line#* }"; fi; done <<< "$1"
  while IFS= read -r line; do if [[ -n "${line}" ]]; then new_map["${line%% *}"]="${line#* }"; fi; done <<< "$2"
  local -a diff_refs=()
  if (( ${#old_map[@]} > 0 )); then
    for r in "${!old_map[@]}"; do if [[ "${new_map[${r}]-__M__}" != "${old_map[${r}]}" ]]; then diff_refs+=("${r}"); fi; done
  fi
  if (( ${#new_map[@]} > 0 )); then
    for r in "${!new_map[@]}"; do if [[ -z "${old_map[${r}]+x}" ]]; then diff_refs+=("${r}"); fi; done
  fi
  if (( ${#diff_refs[@]} > 0 )); then printf '%s' "${diff_refs[*]}"; fi
}

gate_barrier() {
  gate_reap || clean_room_fatal "gate_barrier: ${GATE_REAP_DETAIL:-marked process could not be stopped}"
  _cr_refresh_home || clean_room_fatal "gate_barrier: failed to create private home"
  if [[ -n "${_CR_REPO_DIR:-}" ]]; then
    [[ . -ef "${_CR_REPO_DIR}" ]] || clean_room_fatal "gate_barrier: checkout directory was replaced during the gate"
    git_sanitize || clean_room_fatal "gate_barrier: git_sanitize failed"
    _cr_write_global_gitconfig || clean_room_fatal "gate_barrier: failed to write global git config"
  fi
  # shellcheck disable=SC2034
  GATE_OPEN=0
  if (( _CR_BASE_SET )); then
    _CR_BASE_SET=0
    local -a diffs=()
    if [[ -n "${_CR_REPO_DIR:-}" ]]; then
      local cur_refs="" cur_sym="" cur_head="" ref_diff=""
      cur_refs="$(git -C "${_CR_REPO_DIR}" for-each-ref --format='%(refname) %(objectname) %(symref)' 2>/dev/null || true)"
      ref_diff="$(_cr_compare_refs "${_CR_BASE_REFS}" "${cur_refs}")"
      if [[ -n "${ref_diff}" ]]; then diffs+=("refs:${ref_diff}"); fi
      cur_sym="$(git -C "${_CR_REPO_DIR}" symbolic-ref -q HEAD 2>/dev/null || true)"
      cur_head="$(git -C "${_CR_REPO_DIR}" rev-parse -q --verify HEAD 2>/dev/null || true)"
      if [[ "${cur_sym}" != "${_CR_BASE_SYMREF}" || "${cur_head}" != "${_CR_BASE_HEAD}" ]]; then diffs+=("HEAD"); fi
      if [[ -n "${_CR_BASE_CFG_SHA}" && "${_CR_LAST_PRE_CONFIG_SHA}" != "${_CR_BASE_CFG_SHA}" ]]; then diffs+=(".git/config"); fi
      if (( _CR_LAST_HAD_WORKTREE_CFG )); then diffs+=(".git/config.worktree"); fi
      if [[ "$(_cr_op_state)" != "${_CR_BASE_OP_STATE}" ]]; then diffs+=("git-operation-state"); fi
    fi
    local changed_pins=""
    changed_pins="$(pins_changed | tr '\n' ' ')"; changed_pins="${changed_pins% }"
    if [[ -n "${changed_pins}" ]]; then diffs+=("pins:${changed_pins}"); fi
    if (( ${#diffs[@]} > 0 )); then GATE_TAMPER="${GATE_TAMPER:+${GATE_TAMPER}; }${diffs[*]}"; fi
  fi
}

_CR_EXITING=0
_cr_on_exit() {
  local rc=$?
  (( _CR_EXITING )) && return "${rc}"
  _CR_EXITING=1
  gate_reap || true
  if [[ -n "${_CR_REPO_DIR:-}" ]]; then git_sanitize || true; fi
  if declare -F recovery_cleanup_unwritten >/dev/null 2>&1; then recovery_cleanup_unwritten || true; fi
  if [[ -n "${_CR_PRIVATE_HOME:-}" ]]; then chmod -R u+rwx "${_CR_PRIVATE_HOME}" 2>/dev/null || true; rm -rf "${_CR_PRIVATE_HOME}" 2>/dev/null || true; fi
  if [[ -n "${GATE_TMP:-}" ]]; then chmod -R u+rwx "${GATE_TMP}" 2>/dev/null || true; rm -rf "${GATE_TMP}" 2>/dev/null || true; fi
  return "${rc}"
}

clean_room_repo() {
  cd -- "$1" || clean_room_fatal "clean_room_repo: cannot enter $1"
  _CR_REPO_DIR="$(pwd -P)" || clean_room_fatal "clean_room_repo: pwd failed"
  unset GIT_DIR
  if [[ ( -z "${_CR_ID_AUTHOR_NAME}" && -z "${_CR_ID_COMMITTER_NAME}" ) \
     || ( -z "${_CR_ID_AUTHOR_EMAIL}" && -z "${_CR_ID_COMMITTER_EMAIL}" ) ]]; then
    _cr_read_identity_file "${_CR_REPO_DIR}/.git/config"
  fi
  git_sanitize || clean_room_fatal "clean_room_repo: invalid git repository layout or config"
  _cr_write_global_gitconfig || clean_room_fatal "clean_room_repo: failed to write global git config"
}

clean_room_validate_result_schema() {
  local fail_fn="$1" res_copy="" sch_copy="" schema_src="" schema_abs=""
  [[ -n "${FULLSEND_OUTPUT_SCHEMA:-}" ]] || return 0
  schema_abs="${FULLSEND_OUTPUT_SCHEMA}"
  [[ "${schema_abs}" == /* ]] || schema_abs="${PWD}/${schema_abs}"
  if [[ -L "${schema_abs}" ]]; then
    if ! schema_src="$(_cr_sibling_link_target "${schema_abs}")"; then
      "${fail_fn}" setup-error "Cannot pin output schema '${FULLSEND_OUTPUT_SCHEMA}': it is a symlink that does not point to a regular file in the same directory"
    fi
    _CR_SCHEMA_LINK="${schema_abs}"
  else
    _CR_SCHEMA_LINK=""
    schema_src="${schema_abs}"
  fi
  { [[ -f "${schema_src}" && ! -L "${schema_src}" ]] && pin_file schema "${schema_src}"; } \
    || "${fail_fn}" setup-error "Cannot pin output schema '${FULLSEND_OUTPUT_SCHEMA}'"
  python3 -I -c "import jsonschema; jsonschema.Draft202012Validator" 2>/dev/null \
    || "${fail_fn}" setup-error "python3 -I does not have jsonschema.Draft202012Validator"
  [[ -n "${RESULT_FILE:-}" ]] || return 0
  { res_copy="$(pinned_path result)" && sch_copy="$(pinned_path schema)"; } \
    || "${fail_fn}" setup-error "Cannot read pinned result or schema"
  python3 -I -c 'import json,sys; from jsonschema import Draft202012Validator as V; V(json.load(open(sys.argv[2]))).validate(json.load(open(sys.argv[1])))' \
    "${res_copy}" "${sch_copy}" 2>/dev/null || "${fail_fn}" setup-error "agent-result.json failed schema validation"
}

clean_room_enter() {
  set +x +a
  if ulimit -c >/dev/null 2>&1; then
    ulimit -c 0 || clean_room_fatal "clean_room_enter: failed to set core limit to 0"
  fi
  if [[ -z "${_CLEAN_ROOM_FD:-}" ]]; then
    if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 403 )); then
      local _self="${BASH_SOURCE[${#BASH_SOURCE[@]}-1]##*/}"; _self="${_self%.src.sh}"; _self="${_self%.sh}"
      printf '%s: needs bash 4.3 or later (running %s)\n' "${_self}" "${BASH_VERSION}" >&2; exit 1
    fi
    gate_mark_init
    gate_reap || clean_room_fatal "clean_room_enter: ${GATE_REAP_DETAIL:-marked process could not be stopped}"
    local orig_home="${HOME:-}" orig_path="${PATH:-}" orig_tmpbase="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
    orig_tmpbase="$(cd -P -- "${orig_tmpbase}" 2>/dev/null && pwd -P)" || clean_room_fatal "clean_room_enter: invalid temp base"
    PATH=/usr/sbin:/usr/bin:/sbin:/bin
    _cr_build_trusted_path "${orig_path}" "${orig_home}"
    _CLEAN_ROOM_HOME="${orig_home}" _CLEAN_ROOM_PATH="${orig_path}" gate_env_build
    local name="" stash_file="" fd="" wfd="" item=""
    local -a pass_env=() stash_names=()
    while IFS= read -r name; do
      case "${name}" in PATH|HOME|_CLEAN_ROOM_FD|_CLEAN_ROOM_HOME|_CLEAN_ROOM_PATH|_CLEAN_ROOM_TMPBASE) continue ;; esac
      case "$(_cr_env_class "${name}" "${!name}")" in
        pass) pass_env+=("${name}=${!name}") ;;
        stash) stash_names+=("${name}") ;;
      esac
    done < <(compgen -e)
    stash_file="$(mktemp "${orig_tmpbase%/}/cr-stash.XXXXXX")" || clean_room_fatal "clean_room_enter: mktemp failed"
    chmod 600 "${stash_file}" || { rm -f "${stash_file}"; clean_room_fatal "clean_room_enter: chmod failed"; }
    # shellcheck disable=SC2094 # both descriptors are opened on purpose before unlinking the file
    exec {wfd}>"${stash_file}" {fd}<"${stash_file}"
    rm -f "${stash_file}"
    {
      for item in ${GATE_ENV[@]+"${GATE_ENV[@]}"}; do printf 'G\0%s\0' "${item}"; done
      printf 'P\0%s\0W\0%s\0' "${GATE_ENV_PATH}" "${GATE_ENV_WITHHELD}"
      for item in ${GATE_ENV_NOTES[@]+"${GATE_ENV_NOTES[@]}"}; do printf 'N\0%s\0' "${item}"; done
      printf 'C\0'
      for name in ${stash_names[@]+"${stash_names[@]}"}; do printf 'S\0%s\0%s\0' "${name}" "${!name}"; done
      printf 'E\0'
    } >&"${wfd}"
    exec {wfd}>&-
    exec env -i ${pass_env[@]+"${pass_env[@]}"} "HOME=/nonexistent-clean-room" "PATH=${TRUSTED_TOOLS_PATH}" \
      "_CLEAN_ROOM_FD=${fd}" "_CLEAN_ROOM_HOME=${orig_home}" "_CLEAN_ROOM_PATH=${orig_path}" \
      "_CLEAN_ROOM_TMPBASE=${orig_tmpbase}" "${BASH}" "${BASH_SOURCE[${#BASH_SOURCE[@]}-1]}" "$@"
  fi

  _cr_pin_maps_init
  local fd="${_CLEAN_ROOM_FD}" tag="" sname="" sval="" saw_end=0 had_stash=0
  if ! [[ "${fd}" =~ ^[0-9]+$ ]] || (( fd < 3 )); then clean_room_fatal "clean_room_enter: invalid stash descriptor"; fi
  gate_mark_init
  GATE_ENV=() GATE_ENV_NOTES=() GATE_ENV_PATH="" GATE_ENV_WITHHELD=""
  while IFS= read -r -d '' -u "${fd}" tag; do
    case "${tag}" in
      G) IFS= read -r -d '' -u "${fd}" sval || clean_room_fatal "clean_room_enter: truncated stash"; GATE_ENV+=("${sval}") ;;
      P) IFS= read -r -d '' -u "${fd}" GATE_ENV_PATH || clean_room_fatal "clean_room_enter: truncated stash" ;;
      W) IFS= read -r -d '' -u "${fd}" GATE_ENV_WITHHELD || clean_room_fatal "clean_room_enter: truncated stash" ;;
      N) IFS= read -r -d '' -u "${fd}" sval || clean_room_fatal "clean_room_enter: truncated stash"; GATE_ENV_NOTES+=("${sval}") ;;
      C) if [[ "${CLEAN_ROOM_DISCARD:-0}" == "1" ]]; then saw_end=1; break; fi ;;
      S) { IFS= read -r -d '' -u "${fd}" sname && IFS= read -r -d '' -u "${fd}" sval; } || clean_room_fatal "clean_room_enter: truncated stash"
         [[ "${sname}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || clean_room_fatal "clean_room_enter: invalid stash name"
         printf -v "${sname}" '%s' "${sval}"; had_stash=1 ;;
      E) saw_end=1; break ;;
      *) clean_room_fatal "clean_room_enter: invalid stash record" ;;
    esac
  done
  eval "exec ${fd}<&-" 2>/dev/null || true; unset _CLEAN_ROOM_FD
  (( saw_end )) || clean_room_fatal "clean_room_enter: incomplete stash"
  # shellcheck disable=SC2034
  GATE_ENV_READY=1 _CLEAN_ROOM_ACTIVE=1
  if (( had_stash )); then _CLEAN_ROOM_NO_XTRACE=1; fi
  TRUSTED_TOOLS_PATH="${PATH}" TRUSTED_TOOLS_START_PATH="${_CLEAN_ROOM_PATH:-${PATH}}"

  local name=""
  while IFS= read -r name; do
    case "${name}" in PATH|HOME|_CLEAN_ROOM_HOME|_CLEAN_ROOM_PATH|_CLEAN_ROOM_TMPBASE) continue ;; esac
    if [[ "$(_cr_env_class "${name}" "${!name}")" != "pass" ]]; then
      clean_room_fatal "clean_room_enter: disallowed exported variable after re-exec: ${name}"
    fi
  done < <(compgen -e)
  if [[ -n "$(declare -Fx)" ]]; then clean_room_fatal "clean_room_enter: exported shell function present after re-exec"; fi

  local -a req_tools=("git")
  if [[ -n "${CLEAN_ROOM_TOOLS[*]:-}" ]]; then
    read -r -a req_tools <<< "${CLEAN_ROOM_TOOLS[*]}"
  fi
  if [[ "${CLEAN_ROOM_FORGE:-0}" == "1" && "${FULLSEND_FORGE:-}" == "github" ]]; then
    req_tools+=(gh)
  fi
  trusted_tools_require "${req_tools[@]}" || clean_room_fatal "clean_room_enter: required tools unavailable on trusted PATH"

  local gv="" gmaj=0 gmin=0
  if command -v git >/dev/null 2>&1; then
    gv="$(git --version 2>/dev/null || true)"
    if [[ "${gv}" =~ ([0-9]+)\.([0-9]+) ]]; then gmaj="${BASH_REMATCH[1]}"; gmin="${BASH_REMATCH[2]}"; fi
    if (( gmaj < 2 || (gmaj == 2 && gmin < 31) )); then clean_room_fatal "clean_room_enter: git 2.31 or later required (found: ${gv:-none})"; fi
  fi

  _cr_init_identity
  clean_room_git_pins_export
  export GIT_DIR=/nonexistent-clean-room
  gate_reap || clean_room_fatal "clean_room_enter: ${GATE_REAP_DETAIL:-marked process could not be stopped}"
  _cr_refresh_home || clean_room_fatal "clean_room_enter: failed to create private home"
  trap '_cr_on_exit' EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
}
# END bundled: lib/clean-room.lib.sh
CLEAN_ROOM_TOOLS="git jq curl python3" CLEAN_ROOM_FORGE=1 clean_room_enter "$@"

PROCESS_FIX_RESULT_SHA256='8151a25ae2d34f133ca2fa71cde4e1e324716a1a0f0ea12ca9d2b0c9456f953d'
process_fix_result_py() {
cat <<'BUNDLE_EMBED_8151a25ae2d34f13'
#!/usr/bin/env python3
"""Process fix-result.json and post a summary comment on the PR.

Reads the structured output from the fix agent and posts a summary comment
documenting what was fixed and what was disagreed with. When the agent
proposed a replacement PR/MR title or body (pr_title / pr_body), applies it
after schema validation and the post-script's secret scan have passed.
Metadata-update problems are reported as warnings and in the summary
comment; they never change the exit code.

Usage:
    process-fix-result.py <fix-result.json> <owner/repo> <pr-number> [--dry-run]

Environment:
    FIX_RESULT_SECRET_SCAN — set to "passed" by post-fix.sh only when its
                             gitleaks scan of the result file ran and passed;
                             any other value blocks the metadata update
                             and the finding-thread replies.
    FIX_PUBLISHED_HEAD_SHA — GitHub: the PR head this run left behind. When
                             set, finding dispositions are applied to their
                             review threads and outdated review-bot threads
                             are resolved (issue #2187).
    FIX_PRE_PUSH_HEAD_SHA  — GitHub: the PR head this run's push replaced.
                             While the PR still reports it, GitHub has not
                             caught up with the push yet (issue #2195).
    FIX_FINDING_THREADS_MANIFEST
                           — GitHub: the finding-thread manifest pre-fix gave
                             the agent; used to tell which human replies the
                             agent read.
    FULLSEND_APP_SET       — optional app-set prefix whose -review bot is
                             also trusted as a finding-thread author.

Exit codes:
    0 — summary posted (or dry-run completed)
    1 — invalid arguments or unreadable input file
    2 — failed to post summary comment (push may have already succeeded)
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

try:
    import jsonschema
except ImportError:
    jsonschema = None


def _finding_tag(action):
    """` [`f_…`, disposition]` for an action tied to a stable finding id."""
    finding_id = action.get("finding_id")
    if not finding_id:
        return ""
    disposition = action.get("disposition")
    return f" [`{finding_id}`, {disposition}]" if disposition else f" [`{finding_id}`]"


def build_summary_body(data):
    """Build the markdown summary comment body."""
    summary = data.get("summary", "Fix agent completed.")
    decision_points = data.get("decision_points", [])
    tests_passed = data.get("tests_passed", False)
    trigger = data.get("trigger_source", "unknown")
    iteration = data.get("iteration", 1)
    actions = data.get("actions", [])

    fixed = [a for a in actions if a.get("type") == "fix"]
    disagreed = [a for a in actions if a.get("type") == "disagree"]

    fixes_text = ""
    if fixed:
        items = []
        for i, a in enumerate(fixed, 1):
            finding = a.get("finding", "unknown")
            desc = a.get("description", "")
            path = a.get("path", "")
            path_suffix = f" (`{path}`)" if path else ""
            items.append(f"{i}. **{finding}**{path_suffix}{_finding_tag(a)}: {desc}")
        fixes_text = "\n".join(items)

    disagree_text = ""
    if disagreed:
        items = []
        for i, a in enumerate(disagreed, 1):
            finding = a.get("finding", "unknown")
            reason = a.get("reason", "No reason provided.")
            items.append(f"{i}. **{finding}**{_finding_tag(a)}: {reason}")
        disagree_text = "\n".join(items)

    dp_text = ""
    if decision_points:
        dp_items = []
        for dp in decision_points:
            desc = dp.get("description", "")
            rationale = dp.get("rationale", "")
            alts = dp.get("alternatives", [])
            alt_text = ", ".join(alts) if alts else "none considered"
            dp_items.append(f"- {desc} (alternatives: {alt_text}; rationale: {rationale})")
        dp_text = (
            "\n<details>\n<summary>Decision points</summary>\n\n"
            + "\n".join(dp_items)
            + "\n</details>\n"
        )

    tests_str = "passed" if tests_passed else "**failed**"

    sections = [f"### \U0001f527 Fix agent — iteration {iteration} ({trigger}-triggered)\n"]
    sections.append(f"{summary}\n")

    if fixes_text:
        sections.append(f"**Fixed ({len(fixed)}):**\n{fixes_text}\n")

    if disagree_text:
        sections.append(f"**Disagreed ({len(disagreed)}):**\n{disagree_text}\n")

    sections.append(f"**Tests:** {tests_str}")

    ci_inspections = data.get("ci_inspections") or []
    if ci_inspections:
        items = []
        for i, job in enumerate(ci_inspections, 1):
            name = job.get("job", "unknown")
            status = job.get("status", "")
            classification = job.get("classification", "")
            diagnosis = job.get("diagnosis", "")
            remediation = job.get("remediation", "")
            status_bit = f", `{status}`" if status else ""
            line = f"{i}. **{name}** ({classification}{status_bit})"
            details = []
            if diagnosis:
                details.append(diagnosis)
            if remediation:
                details.append(remediation)
            if details:
                line += ": " + " ".join(details)
            items.append(line)
        sections.append(
            f"\n**CI inspections ({len(ci_inspections)}):**\n" + "\n".join(items)
        )

    conflict_update = data.get("conflict_update") or {}
    if conflict_update:
        parts = []
        outcome = conflict_update.get("outcome", "")
        strategy = conflict_update.get("strategy", "")
        forge_state = conflict_update.get("forge_state", "")
        target_branch = conflict_update.get("target_branch", "")
        target_sha = conflict_update.get("target_sha", "")
        if outcome:
            parts.append(outcome)
        if strategy:
            parts.append(f"strategy `{strategy}`")
        if forge_state:
            parts.append(f"forge `{forge_state}`")
        if target_branch:
            sha_bit = f"@{target_sha}" if target_sha else ""
            parts.append(f"target `{target_branch}{sha_bit}`")
        if parts:
            sections.append("\n**Conflict update:** " + "; ".join(parts))

    strategy_change = data.get("strategy_change", "")
    if strategy_change:
        sections.append(f"\n> **Strategy change:** {strategy_change}")

    if dp_text:
        sections.append(dp_text)

    return "\n".join(sections)


# GitHub API limit is 65536 chars; buffer for byte/char encoding discrepancies
MAX_COMMENT_LENGTH = 62000

FOOTER = (
    "\n---\n"
    "**Next steps:**\n"
    "- `/fs-review` — request a re-review of the changes\n"
    "- `/fs-fix <your instruction>` — run another fix pass with specific guidance\n"
    "- Push commits directly — review re-runs automatically on push"
)

ATTRIBUTION = (
    '\n\n<sub>Updated by <a href="https://github.com/fullsend-ai/fullsend">'
    "fullsend</a> fix agent</sub>"
)


def _post_comment_github(repo, pr_number, full):
    """Post a comment via the GitHub CLI."""
    subprocess.run(
        ["gh", "pr", "comment", str(pr_number), "--repo", repo, "--body-file", "-"],
        input=full,
        check=True,
        capture_output=True,
        text=True,
    )


def _get_allowed_gitlab_hosts():
    """Build the allowed host set from CI_SERVER_HOST."""
    ci_host = os.environ.get("CI_SERVER_HOST", "")
    if not ci_host:
        return set()
    if not re.fullmatch(r"[a-zA-Z0-9._-]+", ci_host):
        raise ValueError("CI_SERVER_HOST contains invalid characters")
    return {ci_host.lower()}


def _gitlab_host_and_token():
    """Resolve and validate the GitLab API host and token from the environment."""
    from urllib.parse import urlparse

    gitlab_host = os.environ.get("GITLAB_HOST", "")
    gitlab_token = os.environ.get("GITLAB_TOKEN", "")
    if not gitlab_host:
        pr_url = os.environ.get("PR_URL", "")
        if pr_url:
            parsed = urlparse(pr_url)
            gitlab_host = parsed.hostname or ""
        if not gitlab_host:
            raise ValueError("GITLAB_HOST is not set and cannot be derived from PR_URL")
    allowed_hosts = _get_allowed_gitlab_hosts()
    if not allowed_hosts:
        raise ValueError(
            "No trusted GitLab host configured (CI_SERVER_HOST is not set)"
        )
    if gitlab_host.lower() not in allowed_hosts:
        raise ValueError(
            f"GITLAB_HOST '{gitlab_host}' is not in the allowed host list"
        )
    if not gitlab_token:
        raise ValueError("GITLAB_TOKEN is not set")
    return gitlab_host, gitlab_token


def _gitlab_mr_request(repo, pr_number, method, suffix="", fields=()):
    """Call the GitLab merge request API; return the CompletedProcess."""
    from urllib.parse import quote

    gitlab_host, gitlab_token = _gitlab_host_and_token()
    repo_encoded = quote(repo, safe="")
    api_url = (
        f"https://{gitlab_host}/api/v4"
        f"/projects/{repo_encoded}/merge_requests/{pr_number}{suffix}"
    )
    data_args = []
    for name, value in fields:
        data_args += ["--data-urlencode", f"{name}={value}"]
    # Pass token via curl config on stdin so it never appears in
    # CalledProcessError.cmd tracebacks.
    config_stdin = f'header = "PRIVATE-TOKEN: {gitlab_token}"'
    return subprocess.run(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--connect-timeout",
            "10",
            "--max-time",
            "30",
            "--config",
            "-",
            "--request",
            method,
            *data_args,
            api_url,
        ],
        input=config_stdin,
        check=True,
        capture_output=True,
        text=True,
    )


def _post_comment_gitlab(repo, pr_number, full):
    """Post a comment via the GitLab REST API."""
    _gitlab_mr_request(repo, pr_number, "POST", "/notes", [("body", full)])


def post_summary(repo, pr_number, body, suffix="", dry_run=False):
    """Post a summary comment on the PR."""
    forge = os.environ.get("FULLSEND_FORGE", "github")
    full = body + suffix
    if len(full) > MAX_COMMENT_LENGTH:
        truncation_notice = "\n\n*[truncated — output exceeded comment size limit]*"
        original_len = len(full)
        budget = MAX_COMMENT_LENGTH - len(suffix) - len(truncation_notice)
        full = body[:budget] + truncation_notice + suffix
        print(
            f"::warning::Comment body truncated from {original_len} to {MAX_COMMENT_LENGTH} chars"
        )
    if dry_run:
        print(f"  [dry-run] Would post PR summary ({len(full)} chars)")
        return True
    try:
        if forge == "gitlab":
            _post_comment_gitlab(repo, pr_number, full)
        else:
            _post_comment_github(repo, pr_number, full)
        return True
    except subprocess.CalledProcessError as e:
        sanitized = e.stderr.replace("\r", "").replace("\n", " ").replace("::", ": :")
        print(
            f"::warning::Failed to post PR summary: {sanitized}",
            file=sys.stderr,
        )
        return False
    except ValueError as e:
        print(
            f"::warning::Failed to post PR summary: {e}",
            file=sys.stderr,
        )
        return False


# ---------------------------------------------------------------------------
# PR/MR metadata update (pr_title / pr_body)
# ---------------------------------------------------------------------------

# post-code.sh ends every PR body it creates with "---", the issue reference,
# and this heading. The block is post-script-owned and survives a body update.
VERIFICATION_HEADING = "### Post-script verification"

# Forge closing keywords plus the non-closing "Related to" that post-code.sh
# writes, followed by an issue reference (#N, owner/repo#N, GH-N, or a URL).
# GitLab's -ing forms (closing, fixing, resolving, implementing) are included.
_REF_KEYWORD = (
    r"(?:close[sd]?|closing|fix(?:e[sd]|ing)?|resolv(?:e[sd]?|ing)"
    r"|implement(?:s|ed|ing)?|related\s+to)"
)
_REF_TARGET = r"(?:\S*#\d+|GH-\d+|https?://\S+)"
# The keyword may be followed by "issue"/"issues" before the target.
_REF_SEP = r"[\s:*_`]*(?:issues?\b[\s:*_`]*)?"
_REF_BODY = rf"{_REF_KEYWORD}\b{_REF_SEP}{_REF_TARGET}"

# A reference at the start of a line, optionally behind a list marker.
ISSUE_REF_RE = re.compile(rf"^\s*(?:[-*+]\s+)?{_REF_BODY}", re.IGNORECASE)

# _mask_code replaces every character of masked code with this placeholder
# (newlines are kept). It is not whitespace, so a reference match cannot span it.
_MASK_CHAR = "\x00"
_EXISTING_TARGET = r"(?:[^\s\x00]*#\d+|GH-\d+|https?://[^\s\x00]+)"
_EXISTING_TARGET_LIST = rf"{_EXISTING_TARGET}(?:\s*(?:,|\band\b)\s*{_EXISTING_TARGET})*"

# A reference anywhere in the text, as forges recognize them in prose and lists;
# a reference at the start of a line keeps its list marker. Used to carry
# existing references over from text that went through _mask_code; the match
# may span lines but never masked code.
_EXISTING_REF_RE = re.compile(
    rf"(?P<ref>(?:^[ \t]*[-*+][ \t]+|\b){_REF_KEYWORD}\b{_REF_SEP}{_EXISTING_TARGET_LIST})",
    re.IGNORECASE | re.MULTILINE,
)

# A line that holds nothing but closing references (optionally behind a list
# marker), for text that went through _mask_live_text: a target never contains
# masked text, and any prose after the references means the line is not only a
# reference.
_LIVE_ISSUE_REF_RE = re.compile(
    rf"^\s*(?:[-*+]\s+)?{_REF_KEYWORD}\b{_REF_SEP}{_EXISTING_TARGET_LIST}[\s.;]*$", re.IGNORECASE
)
_LIVE_REF_ANYWHERE_RE = re.compile(
    rf"\b(?P<ref>{_REF_KEYWORD}\b{_REF_SEP}(?P<target>{_EXISTING_TARGET_LIST}))", re.IGNORECASE
)

# An ATX "### Post-script verification" heading in any rendering-equivalent
# form: up to three leading spaces, optional closing hashes.
_VERIFICATION_HEADING_RE = re.compile(
    rf"^ {{0,3}}###[ \t]+{re.escape(VERIFICATION_HEADING[4:])}[ \t]*(?:#+[ \t]*)?$"
)

# Include incomplete comments so an ambiguous origin record blocks an update.
_WORK_ITEM_ORIGIN_RE = re.compile(
    r"<!--\s*fullsend:work-item\b.*?(?:-->|$)", re.DOTALL | re.IGNORECASE
)
# Any work-item comment, however spaced, for stripping from agent text.
_WORK_ITEM_COMMENT_RE = re.compile(r"<!--\s*fullsend:work-item\b.*?-->", re.DOTALL | re.IGNORECASE)
_WORK_ITEM_OPENER_RE = re.compile(r"<!--\s*fullsend:work-item\b", re.IGNORECASE)


# Markdown code that forges do not treat as live text. Block code (fenced and
# indented) is found by a line-aware pass that follows list containers and
# CommonMark tab stops; inline code spans are a backtick run closed by a run of
# equal length within one paragraph.
_BACKTICK_RUN_RE = re.compile(r"`+")
_BLANK_LINE_RE = re.compile(r"\n[ \t]*\n")
# As in CommonMark, the info string of a backtick fence cannot contain a backtick.
_FENCE_OPEN_RE = re.compile(r"^ {0,3}(?P<fence>`{3,}|~{3,})(?P<info>.*)$")
_LIST_MARKER_RE = re.compile(r"^ {0,3}(?P<marker>[-*+]|\d{1,9}[.)])(?P<gap>[ \t]+|$)")
_THEMATIC_BREAK_RE = re.compile(r"^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$")
_ATX_HEADING_RE = re.compile(r"^ {0,3}#{1,6}(?:[ \t]|$)")
# A setext underline; only a heading underline when it follows paragraph text.
_SETEXT_UNDERLINE_RE = re.compile(r"^ {0,3}(?:=+|-+)[ \t]*$")
_BLOCKQUOTE_PREFIX_RE = re.compile(r"^ {0,3}>[ ]?")
# An HTML comment runs to its closing "-->" or, when unclosed, to the end of
# the text. Applied after code is masked, so "<!--" in code is not a comment.
_HTML_COMMENT_RE = re.compile(r"<!--.*?(?:-->|\Z)", re.DOTALL)
# The line that opens a raw HTML block that runs to an explicit end condition
# rather than to a blank line (CommonMark HTML block types 1, 3, 4 and 5), after
# its blockquote and list prefixes are consumed. Its content is literal, not
# live text, and it can interrupt a paragraph. One that is never closed absorbs
# everything to the end of its container (or the text).
_RAW_HTML_START_RE = re.compile(
    r"^(?P<prefix>(?:[ \t]*>|[ \t]*(?:[-*+]|\d{1,9}[.)])(?=[ \t]))*[ \t]{0,3})"
    r"<(?:(?P<raw>(?:pre|script|style|textarea)(?=[\s>]|$))|(?P<pi>\?)"
    r"|(?P<cdata>!\[CDATA\[)|(?P<decl>![A-Za-z]))",
    re.IGNORECASE,
)
_RAW_HTML_CLOSE_RE = {
    "raw": re.compile(r"</(?:pre|script|style|textarea)>", re.IGNORECASE),
    "pi": re.compile(r"\?>"),
    "cdata": re.compile(r"\]\]>"),
    "decl": re.compile(r">"),
}
_RAW_HTML_CONTAINER_RE = re.compile(
    r"(?P<indent>[ \t]*)(?:(?P<quote>>[ ]?)|(?P<marker>[-*+]|\d{1,9}[.)])(?P<gap>[ \t]+))"
)


def _raw_html_containers(prefix):
    """Return the containers a raw HTML opener sits in behind prefix, outermost
    first: "q" for a blockquote, or the content offset of a list item."""
    containers = []
    for m in _RAW_HTML_CONTAINER_RE.finditer(prefix):
        if m.group("quote"):
            containers.append("q")
        else:
            gap = len(m.group("gap"))
            width = gap if 1 <= gap <= 4 else 1
            containers.append(len(m.group("indent")) + len(m.group("marker")) + width)
    return containers


def _raw_html_content(line, containers):
    """Return line without the prefixes of the containers of an open raw HTML
    block, or None when the line is outside them and so ends the block.

    A blockquote needs its ">" prefix, so a blank or unmarked line ends it; a
    list item takes blank lines and lines indented to its content.
    """
    rest = _expand_indent(line)
    for container in containers:
        if container == "q":
            m = _BLOCKQUOTE_PREFIX_RE.match(rest)
            if not m:
                return None
            rest = _expand_indent(rest[m.end() :])
        elif rest.strip():
            if len(rest) - len(rest.lstrip(" ")) < container:
                return None
            rest = rest[container:]
    return rest


def _normalize_newlines(text):
    return text.replace("\r\n", "\n").replace("\r", "\n")


def _expand_indent(line):
    """Expand the leading whitespace of line to spaces using 4-column tab stops."""
    col = 0
    i = 0
    while i < len(line) and line[i] in " \t":
        col += 1 if line[i] == " " else 4 - col % 4
        i += 1
    return " " * col + line[i:]


def _mask_block_code(text, mask_raw_html=False, comment_fill=_MASK_CHAR):
    """Mask fenced and indented code blocks, line by line.

    Newlines are kept and line endings are normalized to "\\n", so line i of the
    result is line i of the normalized text. Tracks list items so a fence or
    code block inside one is recognized at the item's content indent, expands
    tabs to 4-column stops, and lets indented code start at the beginning of
    the text or after any non-paragraph block (blank line, heading, thematic
    break, setext heading underline, fenced code); it cannot interrupt a
    paragraph. A "> " blockquote prefix is stripped and the quoted text is
    scanned on its own; list state restarts whenever the quote depth changes.
    An open fence records the quote depth it opened at and consumes only that
    many prefixes, so a ">" inside fence content stays content. A fence left
    open runs to the end of its container (or the text). HTML comments are
    masked in the same pass, outside code only: a fence marker inside a comment
    does not open a block, and a comment marker inside code stays literal. A raw
    HTML block (<pre>, <script>, ... see _RAW_HTML_START_RE) is tracked the same
    way as a fence: it records its quote depth and content column, runs to its
    end condition or the end of its container, and its content cannot open a
    fence, comment or list item. Its lines are masked only when mask_raw_html is
    set, so callers that must not trust the parse can still see their text.
    HTML comments are masked with comment_fill, which lets a caller tell a
    comment from code in the result.
    """
    lines = _normalize_newlines(text).split("\n")
    # Inline code spans can cross lines within a paragraph, so a "<!--" is
    # looked for on lines whose code spans were found over the whole text.
    shown = _mask_inline_code("\n".join(lines)).split("\n")
    out = list(lines)
    stack = []  # content columns of the open list items
    fence = None  # (closing-fence regex, content column, blockquote depth)
    raw = None  # (type of the open raw HTML block, its containers)
    para = False  # previous line was paragraph text
    qdepth = 0  # blockquote depth of the previous line
    comment = False  # inside an HTML comment that began on an earlier line
    for i, line in enumerate(lines):
        if comment:
            # Comment text is raw HTML: a fence or list marker in it does not
            # change the block state, so only the closing "-->" is looked for.
            out[i], comment = _mask_html_comments(line, shown[i], True, comment_fill)
            if not comment:
                para = bool(out[i].replace(_MASK_CHAR, "").replace(comment_fill, "").strip())
            continue
        e = _expand_indent(line)
        if fence is not None:
            # An active fence is resolved first: only the quote prefixes of its own
            # container are consumed, so a further ">" is fence content and cannot
            # change the quote, list, paragraph or fence state.
            close_re, base, fdepth = fence
            fe = e
            for _ in range(fdepth):
                m = _BLOCKQUOTE_PREFIX_RE.match(fe)
                if not m:
                    break
                fe = fe[m.end():]
            else:
                if not fe.strip(" "):
                    continue
                if len(fe) - len(fe.lstrip(" ")) >= base:
                    out[i] = _MASK_CHAR * len(line)
                    if close_re.match(fe[base:]):
                        fence = None
                        para = False
                    continue
            fence = None  # the container ended, and the unclosed fence with it
        if raw is not None:
            # Like a fence, an open raw HTML block is resolved first: its content
            # is literal, so only its own containers' prefixes are consumed and
            # a blank line, list marker or fence inside it changes nothing.
            raw_kind, containers = raw
            content = _raw_html_content(line, containers)
            if content is not None:
                if mask_raw_html:
                    out[i] = _MASK_CHAR * len(line)
                if _RAW_HTML_CLOSE_RE[raw_kind].search(content):
                    raw = None
                    para = False
                continue
            raw = None  # the container ended, and the unclosed block with it
        depth = 0
        while True:
            m = _BLOCKQUOTE_PREFIX_RE.match(e)
            if not m:
                break
            depth += 1
            e = e[m.end():]
        if depth != qdepth:
            stack, para, qdepth = [], False, depth
        if not e.strip(" "):
            para = False
            continue
        indent = len(e) - len(e.lstrip(" "))
        closed_item = False
        while stack and indent < stack[-1]:
            stack.pop()
            closed_item = True
        pos = stack[-1] if stack else 0
        kind = "text"
        # Paragraph text this line could interrupt: none when it leaves the item
        # holding the paragraph, and none right after a list marker on the line.
        in_para = para and not closed_item
        while True:
            rest = e[pos:]
            if len(rest) - len(rest.lstrip(" ")) >= 4:
                kind = "text" if para else "code"
                break
            if para and _SETEXT_UNDERLINE_RE.match(rest):
                kind = "block"  # ends the heading, so indented code may follow
                break
            if _THEMATIC_BREAK_RE.match(rest):
                kind = "block"
                break
            m = _LIST_MARKER_RE.match(rest)
            if m and in_para and not _list_item_interrupts(m):
                break  # e.g. "2. x" inside a paragraph is paragraph text
            if m:
                in_para = False
                col = pos + m.end("marker")
                gap = 0
                for c in m.group("gap"):
                    gap += 1 if c == " " else 4 - (col + gap) % 4
                after = rest[m.end():]
                e = e[:col] + " " * gap + after
                pos = col + (gap if 1 <= gap <= 4 and after.strip() else 1)
                stack.append(pos)
                if not after.strip():
                    kind = "block"
                    break
                continue
            m = _FENCE_OPEN_RE.match(rest)
            if m and not (m.group("fence")[0] == "`" and "`" in m.group("info")):
                char = re.escape(m.group("fence")[0])
                close_re = re.compile(rf"^ {{0,3}}{char}{{{len(m.group('fence'))},}}[ \t]*$")
                fence = (close_re, pos, depth)
                kind = "code"
                break
            m = _RAW_HTML_START_RE.match(rest)
            if m:
                raw_kind = next(name for name in _RAW_HTML_CLOSE_RE if m.group(name) is not None)
                # The end condition is looked for past the "<" that opens the block.
                if not _RAW_HTML_CLOSE_RE[raw_kind].search(rest, m.end("prefix") + 1):
                    # The block sits in the enclosing quotes and list item, and
                    # in any containers opened on its own line.
                    containers = ["q"] * depth + ([pos] if pos else [])
                    raw = (raw_kind, containers + _raw_html_containers(m.group("prefix")))
                kind = "raw"
                break
            if _ATX_HEADING_RE.match(rest):
                kind = "block"
            break
        if kind == "code" or (kind == "raw" and mask_raw_html):
            out[i] = _MASK_CHAR * len(line)
        elif kind != "raw":
            out[i], comment = _mask_html_comments(line, shown[i], False, comment_fill)
        para = kind == "text"
    return "\n".join(out)


_CONTAINER_PREFIX_RE = re.compile(
    r"^(?:[ \t]*>|[ \t]*(?:[-*+]|\d{1,9}[.)])(?=[ \t]))*[ \t]*"
)
# A line that starts an HTML block (a comment, tag, processing instruction or
# declaration). Such a block can interrupt a paragraph.
_HTML_BLOCK_START_RE = re.compile(r"^<(?:!--|[A-Za-z/?!])")
# The HTML block types (CommonMark 4.6, types 1-6) that can interrupt a
# paragraph. Type 7, any other tag alone on a line, cannot: inside a paragraph
# it is inline HTML.
_HTML_BLOCK_NAMES = (
    "address|article|aside|base|basefont|blockquote|body|caption|center|col|colgroup|dd|"
    "details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|frame|frameset|"
    "h[1-6]|head|header|hr|html|iframe|legend|li|link|main|menu|menuitem|nav|noframes|ol|"
    "optgroup|option|p|param|search|section|summary|table|tbody|td|tfoot|th|thead|title|"
    "tr|track|ul"
)
_HTML_INTERRUPT_RE = re.compile(
    r"^<(?:"
    r"(?:pre|script|style|textarea)(?=[\s>]|$)"
    r"|!--|\?|![A-Za-z]|!\[CDATA\["
    rf"|/?(?:{_HTML_BLOCK_NAMES})(?=[\s>]|/>|$)"
    r")",
    re.IGNORECASE,
)


def _paragraph_starts(lines):
    """Return the indexes of lines that begin a new inline-code segment.

    A code span never crosses a block boundary, so spans are matched within a
    segment only. The check is deliberately conservative: anything that could
    interrupt a paragraph (an ATX heading, thematic break, setext underline,
    fence, list item, new blockquote or HTML block) splits the text, and a
    single-line block also splits what follows it. Splitting too little would
    let a span hide a real comment opener, and splitting too much can end a
    real span early and expose text that is code, so a list item splits only
    where it can start a block (see _list_item_interrupts). Leading blockquote
    and list markers are skipped so a block inside a container is still seen.
    """
    starts = {0}
    prev_quote = False
    prev_para = False
    # Content offsets of the open list items, outermost first: a line indented
    # less than the innermost one is outside that item.
    items = []
    prev_blank = False
    qdepth = 0
    for i, line in enumerate(lines):
        if not line.strip():
            prev_blank = True
            prev_para = False
            prev_quote = False
            continue
        # The line inside its blockquote container(s): list markers and the
        # indent that continues a list item are looked for here, not on the
        # raw line, where a "> " prefix would hide them.
        inner = _expand_indent(line)
        depth = 0
        while True:
            m = _BLOCKQUOTE_PREFIX_RE.match(inner)
            if not m:
                break
            depth += 1
            inner = inner[m.end() :]
        if depth != qdepth:
            items = []  # list state restarts whenever the quote depth changes
            if depth > qdepth:
                # A nested blockquote is a new container: a span cannot open in
                # the outer one and close inside it, so it starts a segment.
                starts.add(i)
                prev_para = False
            qdepth = depth
        if not inner.strip():
            # A line holding only blockquote prefixes is blank inside its
            # container, so it ends the quoted paragraph like a blank line, and
            # a code span cannot cross it, whether or not the next paragraph is
            # still inside the quote.
            starts.add(i)
            prev_blank = True
            prev_para = False
            prev_quote = False
            continue
        unindented = not inner[:1].isspace()
        marker = _LIST_MARKER_RE.match(inner)
        if items and unindented and (prev_blank and not marker or _ATX_HEADING_RE.match(inner)):
            # An unindented paragraph after a blank line, or an unindented
            # heading, ends the list.
            items = []
        prev_blank = False
        item_text = False
        content = _CONTAINER_PREFIX_RE.sub("", line)
        if marker:
            indent = len(inner) - len(inner.lstrip(" "))
            # A marker outside the innermost open item (indented less than its
            # content) is never inside a paragraph, so it always starts an item;
            # inside an item's content the paragraph-interruption rule applies.
            outside = bool(items) and indent < items[-1]
            if outside or not prev_para or _list_item_interrupts(marker):
                while items and items[-1] > indent:
                    items.pop()
                gap = marker.group("gap")
                width = len(gap) if 1 <= len(gap) <= 4 and gap.strip() == "" else 1
                items.append(indent + len(marker.group("marker")) + width)
                item_text = bool(inner[marker.end() :].strip())
            else:
                # Plain paragraph text, e.g. "2. x" after a paragraph line: what
                # follows the marker is text too, never the start of a block.
                marker = None
                content = inner
        quote = bool(_BLOCKQUOTE_PREFIX_RE.match(line))
        fence = _FENCE_OPEN_RE.match(content)
        if fence and fence.group("fence")[0] == "`" and "`" in fence.group("info"):
            fence = None  # an inline code span, not a fence
        single = bool(
            fence
            or _ATX_HEADING_RE.match(content)
            or _THEMATIC_BREAK_RE.match(content)
            or _SETEXT_UNDERLINE_RE.match(content)
        )
        html = bool(_HTML_BLOCK_START_RE.match(content)) and (
            not prev_para or bool(_HTML_INTERRUPT_RE.match(content))
        )
        if single or html or marker or (quote and not prev_quote):
            starts.add(i)
        if single:
            starts.add(i + 1)
        prev_quote = quote
        prev_para = not (single or html) and (item_text or not marker)
    return starts


def _list_item_interrupts(marker):
    """Say whether a list item may interrupt a paragraph (CommonMark 5.2).

    Only a non-empty bullet item or an ordered item that starts at 1 and is
    non-empty can; any other marker line in a paragraph is paragraph text.
    """
    if not marker.string[marker.end() :].strip():
        return False  # an empty item
    number = marker.group("marker")[:-1]
    return not number.isdigit() or int(number) == 1


def _mask_inline_code(text, source=None):
    """Mask inline code spans, which may cross lines within one paragraph.

    Spans are matched inside the segments found by _paragraph_starts. source is
    the text to find the segments in when text already has its block code
    masked (it must have the same lines); it defaults to text.
    """
    lines = text.split("\n")
    src = text if source is None else source
    starts = _paragraph_starts(src.split("\n"))
    out = []
    segment = []
    for i, line in enumerate(lines):
        if i in starts and segment:
            out.append(_mask_span_segment("\n".join(segment)))
            segment = []
        segment.append(line)
    out.append(_mask_span_segment("\n".join(segment)))
    return "\n".join(out)


# Inline raw HTML and autolinks (CommonMark 6.5 and 6.6). They bind tighter than
# a code span when they start earlier, so a backtick inside one is literal text
# and opens no span.
_HTML_ATTR = (
    r"\s+[A-Za-z_:][A-Za-z0-9_.:-]*"
    r"(?:\s*=\s*(?:[^\s\"'=<>`]+|'[^']*'|\"[^\"]*\"))?"
)
_INLINE_HTML_RE = re.compile(
    r"<!--.*?-->"
    r"|<\?.*?\?>"
    r"|<!\[CDATA\[.*?\]\]>"
    r"|<![A-Za-z]+\s[^>]*>"
    rf"|</[A-Za-z][A-Za-z0-9-]*\s*>"
    rf"|<[A-Za-z][A-Za-z0-9-]*(?:{_HTML_ATTR})*\s*/?>"
    r"|<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*>"
    r"|<[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9]"
    r"(?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*>",
    re.DOTALL,
)


def _mask_span_segment(text):
    """Mask the inline code spans of one segment.

    A span is a backtick run closed by a run of equal length within one
    paragraph. Outside a span a backslash escapes the next character, so an
    escaped backtick is literal text and cannot open a span, and an HTML
    comment, tag or autolink is skipped whole (see _INLINE_HTML_RE), so a
    backtick inside one cannot open a span; this is why the scan is not a
    single regex. A comment that is never closed is not skipped.
    """
    out = []
    pos = 0
    n = len(text)
    while pos < n:
        ch = text[pos]
        if ch == "\\":
            out.append(text[pos : pos + 2])
            pos += 2
            continue
        if ch == "<":
            html = _INLINE_HTML_RE.match(text, pos)
            if html:
                out.append(html.group(0))
                pos = html.end()
                continue
        if ch != "`":
            out.append(ch)
            pos += 1
            continue
        run = _BACKTICK_RUN_RE.match(text, pos)
        ticks = run.group(0)
        limit = _BLANK_LINE_RE.search(text, run.end())
        limit = limit.start() if limit else n
        closer = re.compile(rf"(?<!`){ticks}(?!`)")
        end = None
        for m in closer.finditer(text, run.end() + 1, limit):
            end = m.end()
            break
        if end is None:
            out.append(ticks)
            pos = run.end()
        else:
            out.append(re.sub(r"[^\n]", _MASK_CHAR, text[pos:end]))
            pos = end
    return "".join(out)


def _mask_html_comments(line, shown, in_comment, fill=_MASK_CHAR):
    """Mask the HTML comment text of one non-code line.

    shown is the same line with its inline code spans masked, including spans
    that began on an earlier line. Returns (masked line, still inside an
    unclosed comment). in_comment says the line starts inside a comment from an
    earlier line. A "<!--" inside a code span is not a comment start. A comment
    runs to its "-->" or, when unclosed, to the end of the text.
    """
    masked = list(line)

    def mask(start, stop):
        masked[start:stop] = fill * (stop - start)

    pos = 0
    while True:
        if in_comment:
            end = line.find("-->", pos)
            if end < 0:
                mask(pos, len(line))
                break
            mask(pos, end + 3)
            pos = end + 3
            in_comment = False
        else:
            start = shown.find("<!--", pos)
            if start < 0:
                break
            mask(start, start + 4)
            pos = start + 4
            in_comment = True
    return "".join(masked), in_comment


def _mask_code(text, mask_raw_html=False, comment_fill=_MASK_CHAR):
    """Replace fenced, indented and inline code with a placeholder character.

    Newlines are kept. The placeholder is not whitespace, so a keyword followed
    by masked code is not mistaken for a keyword followed by a target. Raw HTML
    blocks are masked as well when mask_raw_html is set (see _mask_block_code).
    HTML comments are masked too, with comment_fill.
    """
    return _mask_inline_code(
        _mask_block_code(text, mask_raw_html, comment_fill), _normalize_newlines(text)
    )


def _strip_closing_keywords(text):
    """Remove closing keywords from live Markdown text, keeping their targets.

    Matching runs on a copy with code and HTML comments masked (see
    _mask_live_text) and each removal is applied to the same span of the
    original text, so code is preserved exactly. Substitution repeats until the
    text is stable: removing one keyword can expose another ("fixes fixes #1"
    becomes "fixes #1"). Matching runs over the whole text, so a keyword and
    target split across lines are caught.
    """
    text = _normalize_newlines(text)
    while True:
        live = _mask_live_text(text)
        matches = list(_LIVE_REF_ANYWHERE_RE.finditer(live))
        if not matches:
            return text
        for m in reversed(matches):
            text = text[: m.start("ref")] + text[m.start("target"):]


_CONTROL_CHARS_RE = re.compile(r"\x1b\[[0-9;]*[a-zA-Z]|[\x00-\x1f\x7f]")


def _sanitize(text):
    """Neutralize text for a ::warning:: annotation (mirrors _gha_sanitize)."""
    text = _CONTROL_CHARS_RE.sub("", str(text))
    return text.replace("%", "%25").replace("::", "%3A%3A")


def _managed_tail_start(text, last=True):
    """Return (lines, start): the normalized lines of text and the index where
    the post-script verification block starts (len(lines) when there is none).

    The block starts at the "---" rule before the heading when only blank or
    issue-reference lines sit between them, otherwise at the heading itself.
    The heading and rule are located in a copy with code and HTML comments
    masked (see _mask_live_text), so an example of the heading is not the
    block; the returned lines are the original text.
    """
    lines = _normalize_newlines(text).split("\n")
    masked = _mask_live_text(text, mask_raw_html=True).split("\n")
    indexes = [i for i, line in enumerate(masked) if _VERIFICATION_HEADING_RE.match(line)]
    if not indexes:
        return lines, len(lines)
    idx = indexes[-1] if last else indexes[0]
    j = idx - 1
    while j >= 0 and (not masked[j].strip() or ISSUE_REF_RE.match(masked[j])):
        j -= 1
    start = j if j >= 0 and masked[j].strip() == "---" else j + 1
    return lines, start


def _managed_parts(current):
    """Return (refs, tail_text): the issue references and the verification
    block that a body update must preserve from the current body."""
    lines, start = _managed_tail_start(current, last=True)
    tail = lines[start:]
    # Mask the whole body, not the head alone, so a fence or comment that opens in
    # the head is closed (or not) exactly as the forge sees it; masking keeps
    # line indexes.
    masked_head = _mask_inline_markup(_mask_live_text(current, mask_raw_html=True)).split("\n")[:start]
    refs = []
    # Match over the whole head so references wrapped across lines keep every
    # target; whitespace inside a reference is collapsed to single spaces.
    # Code and HTML comments are masked first: a literal example or a commented
    # reference there is not a live reference and must not become one in the
    # replacement body, and a reference cannot match across masked text.
    for m in _EXISTING_REF_RE.finditer("\n".join(masked_head)):
        ref = re.sub(r"\s*\n\s*", " ", m.group("ref")).strip()
        if ref not in refs:
            refs.append(ref)
    return refs, "\n".join(tail).strip()


_COMMENT_FILL = "\x01"


def _live_work_item_spans(text, pattern):
    """Return the (start, end) spans of work-item comments in text that sit
    outside Markdown code, found at each opener and matched with pattern; an
    opener pattern cannot complete is a span of its own.

    Code is found on a copy that keeps every offset (see _mask_code); an opener
    is code when its "<" is masked as code rather than as a comment, so an
    example in code is neither found nor removed. Raw HTML blocks stay visible:
    a misparsed block must not shelter a comment. text must have normalized
    newlines.
    """
    masked = _mask_code(text, comment_fill=_COMMENT_FILL)
    spans = []
    end = 0
    for opener in _WORK_ITEM_OPENER_RE.finditer(text):
        if opener.start() < end or masked[opener.start()] == _MASK_CHAR:
            continue
        m = pattern.match(text, opener.start())
        span = m.span() if m else opener.span()
        spans.append(span)
        end = span[1]
    return spans


def _work_item_origins(text):
    """Return the work-item comments in text outside Markdown code, as written.
    An unclosed one counts, since it would hide what follows."""
    text = _normalize_newlines(text)
    return [text[a:b] for a, b in _live_work_item_spans(text, _WORK_ITEM_ORIGIN_RE)]


def _strip_work_item_origin(text):
    """Remove every fullsend:work-item comment from text, repeating until
    stable. The record is post-script-owned, so an agent-written copy is
    dropped; an unclosed opener, which would hide what follows, goes too.
    A comment inside Markdown code is a literal example, not a record, and
    stays."""
    text = _normalize_newlines(text)
    while True:
        stripped = text
        for a, b in reversed(_live_work_item_spans(text, _WORK_ITEM_COMMENT_RE)):
            stripped = stripped[:a] + stripped[b:]
        if stripped == text:
            return text
        text = stripped


def _mask_live_text(text, mask_raw_html=False):
    """Mask everything a forge does not render as live text: fenced, indented
    and inline code, and HTML comments (an unclosed one runs to the end). Raw
    HTML blocks too when mask_raw_html is set; callers that edit the text leave
    them visible so a misparsed block cannot shield a closing keyword."""
    return _HTML_COMMENT_RE.sub(
        lambda m: re.sub(r"[^\n]", _MASK_CHAR, m.group(0)), _mask_code(text, mask_raw_html)
    )


# Inline markup whose text is not live prose: an HTML tag with its attributes,
# and the destination and title of an inline link or image or of a link
# reference definition. A closing reference there (<span title="Fixes #1">,
# [x](/y "Fixes #1")) is not rendered as one.
_HTML_ATTR = (
    r"[A-Za-z_:][\w:.-]*(?:\s*=\s*(?:[^\s\"'=<>`]+|'[^']*'|\"[^\"]*\"))?"
)
_HTML_TAG_RE = re.compile(
    rf"<[A-Za-z][A-Za-z0-9-]*(?:\s+{_HTML_ATTR})*\s*/?>|</[A-Za-z][A-Za-z0-9-]*\s*>"
)
_LINK_DEST = r"<(?:[^<>\n\\]|\\.)*>|(?:[^\s()<\\]|\\.|\((?:[^\s()\\]|\\.)*\))*"
_LINK_TITLE = r"\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*'|\((?:[^()\\]|\\.)*\)"
_INLINE_LINK_META_RE = re.compile(rf"(?<=\])\(\s*(?:{_LINK_DEST})(?:\s+(?:{_LINK_TITLE}))?\s*\)")
_LINK_DEFINITION_RE = re.compile(
    rf"^ {{0,3}}\[[^\]\n]+\]:[ \t]*(?:{_LINK_DEST})(?:\s+(?:{_LINK_TITLE}))?[ \t]*$",
    re.MULTILINE,
)


def _mask_inline_markup(live):
    """Mask HTML tags and link destinations/titles in text that went through
    _mask_live_text, so a reference inside them is not read as live text."""
    for pattern in (_HTML_TAG_RE, _INLINE_LINK_META_RE, _LINK_DEFINITION_RE):
        live = pattern.sub(lambda m: re.sub(r"[^\n]", _MASK_CHAR, m.group(0)), live)
    return live


# Raw HTML blocks that run to an explicit end condition rather than to a blank
# line (CommonMark HTML block types 1, 3, 4 and 5). One that is never closed
# absorbs everything after it as literal HTML.
_RAW_HTML_OPEN_RE = re.compile(
    r"<(?:(?P<raw>(?:pre|script|style|textarea)(?=[\s>]|$))|(?P<pi>\?)|(?P<cdata>!\[CDATA\[)|(?P<decl>![A-Za-z]))",
    re.IGNORECASE | re.MULTILINE,
)
def _has_unclosed_raw_html(live):
    """Return True when live text opens a raw HTML block it never closes.

    Conservative: an opener anywhere in a line counts, so prose that merely
    mentions such a tag outside code also fails the check.
    """
    for m in _RAW_HTML_OPEN_RE.finditer(live):
        kind = next(name for name in _RAW_HTML_CLOSE_RE if m.group(name) is not None)
        if not _RAW_HTML_CLOSE_RE[kind].search(live, m.end()):
            return True
    return False


def managed_sections_exposed(merged, current):
    """Return True when merged still shows the preserved parts of current.

    The closing references and the "### Post-script verification" heading that
    build_pr_body preserves from current must each be found outside code and
    HTML comments in merged, as a forge would render it. A proposal that opens a
    fence, comment or raw HTML block (<pre>, <script>, ...) it never closes
    would absorb the appended sections, so this returns False when exposure
    cannot be proven.
    """
    refs, tail_text = _managed_parts(current)
    # Never relocate a record from the description or an earlier heading.
    # If the selected footer cannot preserve every record, leave the body alone.
    # Only records outside Markdown code count: an example in a code span is
    # literal text, not a record.
    origins = _work_item_origins(current)
    if _work_item_origins(tail_text) != origins or _work_item_origins(merged) != origins:
        return False
    if (refs or tail_text) and _has_unclosed_raw_html(_mask_live_text(merged)):
        return False
    # Raw HTML blocks, tags and link titles are literal, so a heading or
    # reference found only there is not exposed.
    live = _mask_inline_markup(_mask_live_text(merged, mask_raw_html=True))
    if tail_text and not any(_VERIFICATION_HEADING_RE.match(line) for line in live.split("\n")):
        return False
    found ={re.sub(r"\s*\n\s*", " ", m.group("ref")).strip() for m in _EXISTING_REF_RE.finditer(live)}
    return all(ref in found for ref in refs)


def build_pr_body(proposed, current):
    """Merge the agent's proposed body with the post-script-owned parts of current.

    Keeps the current issue references and verification block, and drops any
    copies of them from the proposed text; closing keywords the proposal adds
    anywhere in its text are removed. Returns "" when nothing of the
    proposal remains. The result is not checked for Markdown that hides the
    appended sections; callers use managed_sections_exposed for that.
    """
    refs, tail_text = _managed_parts(current)
    lines, start = _managed_tail_start(proposed, last=False)
    live_head = _mask_live_text(proposed).split("\n")[:start]
    # Whole live reference lines are dropped; inline references lose their
    # keyword so the proposal cannot add an issue-closing instruction. Code and
    # HTML comments are never edited: a line holding any is kept, and only its
    # live keyword is removed.
    kept = [
        line
        for line, live in zip(lines, live_head)
        if _MASK_CHAR in live or not _LIVE_ISSUE_REF_RE.match(live)
    ]
    # Trim before sanitizing, and repeat until the text is stable: trimming
    # can turn an indented line (code at the start of the text) into live text,
    # so the keyword removal must run on the final, trimmed form.
    # The origin record comes out first: a removed comment can join the text
    # around it into a keyword or a reference, so the whole pipeline repeats
    # until none of its steps changes the text.
    description = "\n".join(kept)
    while True:
        normalized = _strip_closing_keywords(_strip_work_item_origin(description.strip())).strip()
        if normalized == description:
            break
        description = normalized
    if not description:
        return ""
    parts = [description]
    if refs:
        parts.append("\n".join(refs))
    if tail_text:
        parts.append(tail_text)
    return "\n\n".join(parts)


# A GitLab quick action: a line that starts with "/" and a command name, such as
# "/close" or "/label ~x". GitLab may run these from an issuable description.
# The prefix is any non-newline whitespace, Unicode blanks included, so a
# leading NBSP or em space cannot hide a command from the filter.
_QUICK_ACTION_RE = re.compile(r"^[^\S\n]*/\w", re.MULTILINE)


def has_quick_action(text):
    """Say whether any line of text looks like a GitLab quick action.

    Deliberately not Markdown-aware: a line in code or a comment is flagged too,
    so a parsing mistake cannot let a command through.
    """
    return bool(_QUICK_ACTION_RE.search(_normalize_newlines(text)))


def scan_public_text(text):
    """Scan text bound for a public PR/MR description with gitleaks.

    Returns "clean", "found" or "error" ("error" covers a missing scanner).
    Built-in rules only, as in post-code's scan_public_text: a file source skips
    .gitleaks.toml discovery, and the private working directory and explicit
    ignore path prevent .gitleaksignore discovery. No scanner output is kept,
    since even a failure may echo sensitive input.
    """
    binary = os.environ.get("GITLEAKS_BIN") or shutil.which("gitleaks")
    if not binary:
        return "error"
    env = {k: v for k, v in os.environ.items() if k not in ("GITLEAKS_CONFIG", "GITLEAKS_CONFIG_TOML")}
    try:
        with tempfile.TemporaryDirectory() as scan_dir:
            path = os.path.join(scan_dir, "text")
            with open(path, "w") as f:
                f.write(text + "\n")
            result = subprocess.run(
                [
                    binary, "detect", "--source", path, "--no-git", "--redact",
                    "--exit-code", "2", "--ignore-gitleaks-allow",
                    "--gitleaks-ignore-path", scan_dir,
                ],
                cwd=scan_dir, env=env, capture_output=True, check=False,
            )
    except OSError:
        return "error"
    return {0: "clean", 2: "found"}.get(result.returncode, "error")


def _sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _get_pr_metadata(repo, pr_number, forge):
    """Return the live (title, body) of the PR/MR."""
    if forge == "gitlab":
        result = _gitlab_mr_request(repo, pr_number, "GET")
        data = json.loads(result.stdout)
        return data.get("title") or "", data.get("description") or ""
    result = subprocess.run(
        ["gh", "pr", "view", str(pr_number), "--repo", repo, "--json", "title,body"],
        check=True,
        capture_output=True,
        text=True,
    )
    data = json.loads(result.stdout)
    return data.get("title") or "", data.get("body") or ""


def _edit_pr_metadata(repo, pr_number, forge, title=None, body=None):
    """Update only the given fields of the PR/MR."""
    if forge == "gitlab":
        fields = []
        if title is not None:
            fields.append(("title", title))
        if body is not None:
            fields.append(("description", body))
        _gitlab_mr_request(repo, pr_number, "PUT", "", fields)
        return
    cmd = ["gh", "pr", "edit", str(pr_number), "--repo", repo]
    if title is not None:
        cmd.append(f"--title={title}")
    if body is not None:
        cmd += ["--body-file", "-"]
    subprocess.run(cmd, input=body, check=True, capture_output=True, text=True)


def apply_pr_metadata(data, repo, pr_number, schema_validated, secret_scan_passed, dry_run=False):
    """Apply proposed pr_title / pr_body. Return outcome notes for the summary.

    Returns [] when no metadata was proposed. Never raises for forge errors.
    """
    proposed_title = data.get("pr_title") or ""
    proposed_body = data.get("pr_body") or ""
    if not proposed_title and not proposed_body:
        return []

    def skipped(reason, detail=""):
        # Forge error detail goes to the job log only, not the public comment.
        suffix = f": {_sanitize(detail)}" if detail else ""
        print(f"::warning::PR metadata not updated: {reason}{suffix}", file=sys.stderr)
        return [f"proposed update not applied ({reason})"]

    if not schema_validated:
        return skipped("structured output was not schema-validated")
    if not secret_scan_passed:
        return skipped("structured output secret scan did not run or did not pass")

    forge = os.environ.get("FULLSEND_FORGE", "github")
    try:
        live_title, live_body = _get_pr_metadata(repo, pr_number, forge)
    except subprocess.CalledProcessError as e:
        return skipped("could not read current metadata", e.stderr or e)
    except (ValueError, OSError) as e:
        return skipped("could not read current metadata", e)

    notes = []
    new_title = None
    new_body = None
    if proposed_title:
        if _sha256(live_title) != data.get("pr_title_base_sha256"):
            print(
                "::warning::PR title changed since the fix agent read it — not overwriting",
                file=sys.stderr,
            )
            notes.append("title not updated (changed since the agent read it)")
        elif proposed_title == live_title:
            notes.append("title already up to date")
        else:
            new_title = proposed_title
    if proposed_body:
        merged = build_pr_body(proposed_body, live_body)
        if _sha256(live_body) != data.get("pr_body_base_sha256"):
            print(
                "::warning::PR body changed since the fix agent read it — not overwriting",
                file=sys.stderr,
            )
            notes.append("body not updated (changed since the agent read it)")
        elif forge == "gitlab" and has_quick_action(merged):
            # Check the description actually submitted, not just the proposal:
            # the preserved live verification tail is re-sent unchanged.
            print(
                "::warning::PR body not updated: the resulting description has a line that"
                " starts with a GitLab quick action",
                file=sys.stderr,
            )
            notes.append("body not updated (description contains a GitLab quick-action line)")
        elif not merged:
            print(
                "::warning::Proposed PR body is empty after removing post-script-managed sections",
                file=sys.stderr,
            )
            notes.append("body not updated (proposal empty after removing managed sections)")
        elif merged == live_body:
            notes.append("body already up to date")
        elif not managed_sections_exposed(merged, live_body):
            print(
                "::warning::PR body not updated: the proposed Markdown (for example an"
                " unclosed code fence or HTML comment) could hide the preserved closing"
                " references or verification block, or the origin metadata is ambiguous",
                file=sys.stderr,
            )
            notes.append(
                "body not updated (proposed Markdown could hide the preserved"
                " references or verification block, or origin metadata is ambiguous)"
            )
        else:
            # The normalized description is what gets published, and removing
            # an origin comment can join text the proposal's scan saw apart.
            scan = scan_public_text(merged)
            if scan == "clean":
                new_body = merged
            else:
                reason = "a secret was detected" if scan == "found" else "the scan did not run"
                print(
                    f"::warning::PR body not updated: the final description secret scan"
                    f" did not pass ({reason})",
                    file=sys.stderr,
                )
                notes.append("body not updated (final description secret scan did not pass)")

    if new_title is None and new_body is None:
        return notes

    changed = [name for name, value in (("title", new_title), ("body", new_body)) if value is not None]
    if dry_run:
        print(f"  [dry-run] Would update PR {' and '.join(changed)}")
        return notes + [f"{name} updated" for name in changed]
    try:
        _edit_pr_metadata(repo, pr_number, forge, title=new_title, body=new_body)
    except subprocess.CalledProcessError as e:
        print(
            f"::warning::Failed to update PR {' and '.join(changed)}: {_sanitize(e.stderr or e)}",
            file=sys.stderr,
        )
        return notes + [f"{name} update failed" for name in changed]
    except (ValueError, OSError) as e:
        print(
            f"::warning::Failed to update PR {' and '.join(changed)}: {_sanitize(e)}",
            file=sys.stderr,
        )
        return notes + [f"{name} update failed" for name in changed]
    print(f"Updated PR {' and '.join(changed)}")
    return notes + [f"{name} updated" for name in changed]


# ---------------------------------------------------------------------------
# Finding threads (GitHub, issue #2187)
#
# Each review-bot inline finding comment carries a <!-- finding:f_... -->
# stamp. A fix action with a finding_id and a disposition is applied to the
# finding's current thread, the newest one whose first comment is a trusted
# review-bot comment with that stamp: an explanatory reply first, then resolve
# for fixed / declined; needs_human gets the reply and stays open. Each review
# run posts an open finding again, so older open copies of the thread get a
# reply pointing at the current one and are resolved (issue #2210). Anything
# uncertain is left open and listed in the PR summary. A disposition's reply
# and resolve are always attempted: viewerCanResolve is an unreliable proxy
# for bot tokens, so the mutation response decides the outcome. Outdated
# threads made only of outdated review-bot comments are resolved with the same
# conditions post-review uses; that sweep attempts the resolve the same way,
# without the viewerCanResolve lookup.
# Forge failures never change the exit code.
# ---------------------------------------------------------------------------

FINDING_ID_RE = re.compile(r"^f_[A-Za-z0-9]+$")
FINDING_STAMP_RE = re.compile(r"<!--\s+finding:(f_[A-Za-z0-9]+)\s+-->")
THREAD_PAGE_CAP = 20
# GitHub moves a PR's head some seconds after a push. While the PR still
# reports the head the push replaced, the threads are re-read after each delay.
HEAD_SETTLE_DELAYS = (2, 4, 8, 16)

_THREADS_QUERY = """query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      headRefOid
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          isOutdated
          comments(first: 100) {
            pageInfo { hasNextPage }
            nodes { databaseId url body outdated viewerDidAuthor createdAt author { __typename login } }
          }
        }
      }
    }
  }
}"""

_THREAD_STATE_QUERY = """query($threadId: ID!) {
  node(id: $threadId) { ... on PullRequestReviewThread { isResolved } }
}"""

_ISO_UTC_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?Z$")

_REPLY_MUTATION = """mutation($threadId: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) {
    comment { id }
  }
}"""

_RESOLVE_MUTATION = """mutation($threadId: ID!) {
  resolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } }
}"""

_RERUN = "rerun `/fs-fix <instructions>`"

# status -> (what happened, suggested next step or None when nothing is needed)
THREAD_STATUS = {
    "resolved": ("replied and resolved", None),
    "already-resolved": ("thread was already resolved", None),
    "replied": (
        "replied; left open for a human decision",
        f"read the reply, then resolve the thread or {_RERUN}",
    ),
    "missing": (
        "no open review-bot thread carries this ID",
        "check whether the finding still applies; nothing was changed",
    ),
    "ambiguous": (
        "more than one open review-bot thread carries this ID and their history does not show which is newest;"
        " none was changed",
        f"resolve the duplicate threads manually or {_RERUN}",
    ),
    "human-owned": (
        "the ID only appears in a thread the review bot did not start; it was not changed",
        "resolve the thread manually if it is addressed",
    ),
    "incomplete": (
        "the review threads could not be read completely; nothing was changed",
        f"read the thread, then resolve it manually or {_RERUN}",
    ),
    "changed-head": (
        "the PR head changed after this run; the thread was left open",
        f"check the thread against the latest commit, then resolve it manually or {_RERUN}",
    ),
    "new-reply": (
        "the thread has a human reply the fix agent did not read; it was left open",
        f"read the reply, then resolve the thread manually or {_RERUN}",
    ),
    "duplicate-action": (
        "the fix result gave this ID more than one action; the thread was left open",
        f"resolve the thread manually or {_RERUN}",
    ),
    "not-posted": (
        "the fix result was not schema-validated and secret-scanned; the thread was left open",
        f"resolve the thread manually or {_RERUN}",
    ),
    "fetch-failed": (
        "the review threads could not be read; the thread was left open",
        f"resolve the thread manually or {_RERUN}",
    ),
    "reply-failed": (
        "the explanation could not be posted; the thread was left open",
        f"resolve the thread manually or {_RERUN}",
    ),
    "resolve-failed": (
        "the explanation was posted but the thread could not be resolved",
        "resolve the thread manually",
    ),
    "superseded": ("older copy of the thread; pointed to the newest thread and resolved", None),
    "stale-kept": (
        "older copy of the thread; left open because the newest thread was not settled",
        f"settle the newest thread, then resolve this copy manually or {_RERUN}",
    ),
    "stale-current-resolved": (
        "older copy of the thread; left open because the newest thread is resolved or gone"
        " and the finding needs a human",
        f"read the thread, then resolve it manually or {_RERUN}",
    ),
    "stale-current-unreadable": (
        "older copy of the thread; left open because the newest thread could not be re-read",
        f"resolve the thread manually or {_RERUN}",
    ),
    "stale-incomplete": (
        "older copy of the thread could not be read completely; it was left open",
        f"read the thread, then resolve it manually or {_RERUN}",
    ),
    "stale-new-reply": (
        "older copy of the thread has a human reply the fix agent did not read; it was left open",
        f"read the reply, then resolve the thread manually or {_RERUN}",
    ),
    "stale-reply-failed": (
        "the pointer to the newest thread could not be posted in this older copy; it was left open",
        f"resolve the thread manually or {_RERUN}",
    ),
    "stale-resolve-failed": (
        "the pointer to the newest thread was posted but this older copy could not be resolved",
        "resolve the thread manually",
    ),
    "outdated-resolve-failed": (
        "outdated review-bot thread could not be resolved",
        "resolve the thread manually",
    ),
}


def trusted_review_logins(repo):
    """Logins of the review bots whose stamps are trusted (as post-review)."""
    names = [f"{repo.split('/', 1)[0]}-review", "fullsend-ai-review"]
    app_set = os.environ.get("FULLSEND_APP_SET", "")
    if app_set:
        names.append(f"{app_set}-review")
    return {n.lower() for name in names for n in (name, f"{name}[bot]")}


def _gh_graphql(query, **variables):
    cmd = ["gh", "api", "graphql", "-f", f"query={query}"]
    for key, value in variables.items():
        if value is None:
            continue
        flag = "-F" if isinstance(value, int) else "-f"
        cmd += [flag, f"{key}={value}"]
    result = subprocess.run(cmd, check=True, capture_output=True, text=True)
    data = json.loads(result.stdout)
    if not isinstance(data, dict) or data.get("errors"):
        raise ValueError(_graphql_errors_text(data) or "GraphQL request returned errors")
    return data.get("data") or {}


def _graphql_errors_text(data):
    """'TYPE: message' for each GraphQL error in a response, joined by '; '."""
    if not isinstance(data, dict) or not isinstance(data.get("errors"), list):
        return ""
    parts = []
    for err in data["errors"]:
        if not isinstance(err, dict) or not err.get("message"):
            continue
        kind = err.get("type")
        message = str(err["message"])
        parts.append(f"{kind}: {message}" if isinstance(kind, str) and kind else message)
    return "; ".join(parts)


FAILURE_REASON_MAX = 300
_SECRET_PATTERNS = (
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----.*", re.I), "[REDACTED PRIVATE KEY]"),
    (re.compile(r"gh[pousr]_[A-Za-z0-9_]{20,}"), "[REDACTED]"),
    (re.compile(r"github_pat_[A-Za-z0-9_]+"), "[REDACTED]"),
    (re.compile(r"glpat-[A-Za-z0-9_-]{20,}"), "[REDACTED]"),
    (re.compile(r"(x-access-token|oauth2):[^@\s]+"), r"\1:[REDACTED]"),
    (re.compile(r"(://[^/:@\s]+):[^@\s/]+@"), r"\1:[REDACTED]@"),
    (re.compile(r"\b(Bearer|Basic)\s+\S+", re.I), r"\1 [REDACTED]"),
    (re.compile(r"\b(token)\s+[A-Za-z0-9._-]{20,}", re.I), r"\1 [REDACTED]"),
)


def _failure_reason(exc):
    """A one-line, credential-free reason for a failed gh GraphQL call.

    gh exits non-zero on GraphQL errors and still prints the response, so its
    errors (with their type, such as FORBIDDEN) come first; otherwise what gh
    printed on stderr (an HTTP status or transport error), then the exception.
    """
    text = ""
    if isinstance(exc, subprocess.CalledProcessError):
        try:
            text = _graphql_errors_text(json.loads(exc.stdout or ""))
        except ValueError:
            text = ""
        text = text or exc.stderr or f"gh exited with status {exc.returncode}"
    text = str(text or exc)
    # Control characters become spaces rather than being deleted: deleting one
    # could join the halves of a token the redaction below would then miss.
    text = " ".join(_CONTROL_CHARS_RE.sub(" ", text).split())
    text = text.removeprefix("gh: ")
    for pattern, replacement in _SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    for name in ("GH_TOKEN", "GITHUB_TOKEN", "PUSH_TOKEN"):
        token = os.environ.get(name, "")
        if token:
            text = text.replace(token, "[REDACTED]")
    if len(text) > FAILURE_REASON_MAX:
        text = text[:FAILURE_REASON_MAX] + "..."
    return text


def fetch_review_threads(repo, pr_number):
    """Return (threads, head_sha, complete). Raises when a page cannot be read."""
    owner, name = repo.split("/", 1)
    threads, head_sha, cursor = [], "", None
    for _ in range(THREAD_PAGE_CAP):
        data = _gh_graphql(
            _THREADS_QUERY, owner=owner, name=name, number=int(pr_number), cursor=cursor
        )
        pr = (data.get("repository") or {}).get("pullRequest") or {}
        review_threads = pr.get("reviewThreads") or {}
        nodes = review_threads.get("nodes")
        if not isinstance(nodes, list):
            raise ValueError("review threads missing from the response")
        threads.extend(n for n in nodes if isinstance(n, dict))
        head_sha = pr.get("headRefOid") or head_sha
        page = review_threads.get("pageInfo") or {}
        if not page.get("hasNextPage"):
            return threads, head_sha, True
        cursor = page.get("endCursor")
        if not cursor:
            return threads, head_sha, False
    return threads, head_sha, False


def _thread_comments(thread):
    nodes = (thread.get("comments") or {}).get("nodes") or []
    return [c for c in nodes if isinstance(c, dict)]


def _thread_comments_complete(thread):
    return not ((thread.get("comments") or {}).get("pageInfo") or {}).get("hasNextPage", False)


def _thread_url(thread):
    comments = _thread_comments(thread)
    return (comments[0].get("url") or "") if comments else ""


def _is_review_bot(comment, trusted):
    author = comment.get("author") or {}
    return author.get("__typename") == "Bot" and (author.get("login") or "").lower() in trusted


def _is_own_bot_comment(comment):
    """A comment written by the token's own account, and only when that account is a Bot.

    viewerDidAuthor alone means "the API token's owner wrote it". With a
    human-owned PAT that is a person whose replies the agent still has to read.
    """
    author = comment.get("author") or {}
    return bool(comment.get("viewerDidAuthor")) and author.get("__typename") == "Bot"


def _owned_finding_id(thread, trusted):
    """The id stamped on the thread's first comment when the review bot wrote it."""
    comments = _thread_comments(thread)
    if not comments or not _is_review_bot(comments[0], trusted):
        return None
    ids = set(FINDING_STAMP_RE.findall(comments[0].get("body") or ""))
    return ids.pop() if len(ids) == 1 else None


def _stamped_ids(thread):
    ids = set()
    for comment in _thread_comments(thread):
        ids.update(FINDING_STAMP_RE.findall(comment.get("body") or ""))
    return ids


def load_seen_comment_ids(path):
    """Map finding id -> {comment id: body} the fix agent was given, or None if unknown.

    The body is kept so a comment edited after the manifest was built (same
    id, new text) is not mistaken for one the agent read. A manifest comment
    without a string body maps to None, which never matches a live comment.
    """
    if not path:
        return None
    try:
        with open(path) as f:
            manifest = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(manifest, dict) or not isinstance(manifest.get("threads"), list):
        return None
    seen = {}
    for thread in manifest["threads"]:
        if not isinstance(thread, dict) or not isinstance(thread.get("finding_id"), str):
            continue
        ids = seen.setdefault(thread["finding_id"], {})
        for comment in thread.get("comments") or []:
            if isinstance(comment, dict) and isinstance(comment.get("id"), int):
                body = comment.get("body")
                ids[comment["id"]] = body if isinstance(body, str) else None
    return seen


def _reply_marker(finding_id, disposition, head_sha):
    return f"<!-- fullsend:fix-reply finding={finding_id} disposition={disposition} head={head_sha} -->"


def _reply_body(action, disposition, marker, commit_url):
    """The explanation posted in the thread, led by the idempotency marker."""
    first, second = ("reason", "description") if disposition == "declined" else ("description", "reason")
    # Convert carriage returns to newlines rather than deleting them: removing a
    # character after the secret scan could rejoin a token the scan saw split.
    detail = _normalize_newlines(action.get(first) or action.get(second) or "").strip()
    if disposition == "declined":
        text = f"**Declined by the fix agent:** {detail}\n\n_Resolving this thread. Reply or {_RERUN} if you disagree._"
    elif disposition == "needs_human":
        text = (
            f"**Needs a human decision:** {detail}\n\n"
            f"_The fix agent is leaving this thread open. Resolve it when settled, or {_RERUN}._"
        )
    else:
        text = f"**Fixed by the fix agent** in {commit_url}: {detail}\n\n_Resolving this thread._"
    return f"{marker}\n{text}"


def _stale_marker(finding_id, disposition, head_sha, current_id):
    # current_id binds the marker to the thread the pointer links, so a newer
    # current thread at the same head gets a fresh pointer instead of reusing one.
    return (
        f"<!-- fullsend:fix-stale finding={finding_id} disposition={disposition}"
        f" head={head_sha} current={current_id} -->"
    )


def _stale_body(disposition, marker, current_url, commit_url):
    """The pointer posted in an older copy of a finding's thread."""
    where = f": {current_url}" if current_url else "."
    if disposition == "needs_human":
        outcome = "The finding still needs a human decision. Follow up in the newer thread."
    elif disposition == "declined":
        outcome = "The fix agent declined this finding."
    else:
        outcome = f"The fix agent marked this finding fixed in {commit_url}."
    return (
        f"{marker}\n**Superseded:** this is an older copy of a finding that a newer review thread"
        f" also carries{where}\n\n{outcome}\n\n_Resolving this duplicate. Reply or {_RERUN} if you disagree._"
    )


def _started_at(thread):
    """Sortable time of the thread's first comment, or None when it is unreadable."""
    comments = _thread_comments(thread)
    created = comments[0].get("createdAt") if comments else None
    match = _ISO_UTC_RE.match(created) if isinstance(created, str) else None
    return (match.group(1), float("0" + (match.group(2) or ""))) if match else None


def _current_thread(owned):
    """The owned thread the latest review run started, or None when unclear.

    Same rule as the review post-script (_FINDING_THREAD_CLASSIFY in
    scripts/lib/review-ops.lib.sh): the current thread is the one, resolved or
    not, whose first comment is strictly newer than every other owned thread's.
    A missing or unreadable time, or a tie, singles out none.
    """
    times = [_started_at(t) for t in owned]
    if not times or None in times:
        return None
    newest = max(times)
    if times.count(newest) != 1:
        return None
    return owned[times.index(newest)]


def _unread_replies(comments, trusted, known):
    """Comments by anyone but the review bot or this bot that the agent did not read.

    known maps comment id -> body from the manifest, or is None when unknown.
    """
    return [
        c
        for c in comments
        if not _is_review_bot(c, trusted)
        and not _is_own_bot_comment(c)
        and (
            known is None
            or c.get("databaseId") not in known
            or known[c.get("databaseId")] != (c.get("body") or "")
        )
    ]


def _reply_and_resolve(thread, marker, body, resolve, what, dry_run, pr_url=""):
    """Post body unless a reply with marker exists, then resolve when asked.

    Returns (None, "") when done, or ("reply-failed" / "resolve-failed", reason);
    the reason is non-empty only for a failed resolve.
    """
    comments = _thread_comments(thread)
    replied = any(c.get("viewerDidAuthor") and marker in (c.get("body") or "") for c in comments)
    if not replied:
        if dry_run:
            print(f"  [dry-run] Would reply to {what}")
        else:
            try:
                _gh_graphql(_REPLY_MUTATION, threadId=thread.get("id"), body=body)
            except (subprocess.CalledProcessError, ValueError, OSError) as e:
                detail = _sanitize(getattr(e, "stderr", None) or e)
                print(f"::warning::Could not reply to {what}: {detail}", file=sys.stderr)
                return "reply-failed", ""
    if not resolve:
        return None, ""
    if dry_run:
        print(f"  [dry-run] Would resolve {what}")
        return None, ""
    try:
        _gh_graphql(_RESOLVE_MUTATION, threadId=thread.get("id"))
    except (subprocess.CalledProcessError, ValueError, OSError) as e:
        reason = _failure_reason(e)
        print(
            f"::warning::Could not resolve {what} ({_sanitize(_thread_url(thread) or pr_url)}): {_sanitize(reason)}",
            file=sys.stderr,
        )
        return "resolve-failed", reason
    return None, ""


def _current_left_open(thread):
    """None while the thread is still open; otherwise why its older copies stay open."""
    try:
        node = _gh_graphql(_THREAD_STATE_QUERY, threadId=thread.get("id")).get("node")
    except (subprocess.CalledProcessError, ValueError, OSError) as e:
        detail = _sanitize(getattr(e, "stderr", None) or e)
        print(f"::warning::Could not re-read a finding thread: {detail}", file=sys.stderr)
        return "stale-current-unreadable"
    if not isinstance(node, dict) or node.get("isResolved") is not False:
        return "stale-current-resolved"
    return None


def reconcile_finding_threads(
    data, repo, pr_number, head_sha, can_post, manifest_path=None, dry_run=False, pre_push_head=""
):
    """Apply finding dispositions and sweep outdated threads.

    pre_push_head is the PR head this run's push replaced; while GitHub still
    reports it, the threads are re-read for a bounded time.

    Returns (entries, outdated_resolved). Each entry is a dict with
    finding_id, disposition, status and url.
    """
    trusted = trusted_review_logins(repo)
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    pr_url = f"{server}/{repo}/pull/{pr_number}"
    commit_url = f"{server}/{repo}/commit/{head_sha}"

    requested = [
        a
        for a in data.get("actions") or []
        if isinstance(a, dict)
        and isinstance(a.get("finding_id"), str)
        and FINDING_ID_RE.match(a["finding_id"])
        and a.get("disposition") in ("fixed", "declined", "needs_human")
    ]
    counts = {}
    for a in requested:
        counts[a["finding_id"]] = counts.get(a["finding_id"], 0) + 1

    try:
        threads, live_head, complete = fetch_review_threads(repo, pr_number)
        for delay in HEAD_SETTLE_DELAYS:
            if not pre_push_head or live_head != pre_push_head or live_head == head_sha:
                break
            time.sleep(delay)
            threads, live_head, complete = fetch_review_threads(repo, pr_number)
        fetch_error = None
    except (subprocess.CalledProcessError, ValueError, OSError) as e:
        threads, live_head, complete = [], "", False
        fetch_error = e
        detail = _sanitize(getattr(e, "stderr", None) or e)
        print(f"::warning::Could not read review threads: {detail}", file=sys.stderr)

    seen = load_seen_comment_ids(manifest_path)
    # Every thread a disposition names, whatever its outcome. The outdated
    # sweep must not resolve these: the run may have deliberately left one open.
    targeted = {
        t.get("id")
        for t in threads
        if any(fid in _stamped_ids(t) for fid in counts)
    }
    entries = []
    done = set()

    for action in requested:
        fid = action["finding_id"]
        if fid in done:
            continue
        done.add(fid)
        disposition = action["disposition"]

        def entry(status, thread=None, reason="", *, fid=fid, disposition=disposition):
            url = _thread_url(thread) if thread else ""
            entries.append(
                {
                    "finding_id": fid,
                    "disposition": disposition,
                    "status": status,
                    "url": url or pr_url,
                    "reason": reason,
                }
            )

        if counts[fid] > 1:
            entry("duplicate-action")
            continue
        if not can_post:
            entry("not-posted")
            continue
        if fetch_error is not None:
            entry("fetch-failed")
            continue
        candidates = [t for t in threads if fid in _stamped_ids(t)]
        owned = [t for t in candidates if _owned_finding_id(t, trusted) == fid]
        if not complete:
            # Other copies of the thread may be unread: list each one seen.
            listed = [t for t in owned if not t.get("isResolved")]
            for t in listed or [owned[0] if len(owned) == 1 else None]:
                entry("incomplete", t)
            continue
        if not candidates:
            entry("missing")
            continue
        if not owned:
            entry("human-owned", candidates[0])
            continue
        unresolved = [t for t in owned if not t.get("isResolved")]
        if not unresolved:
            entry("already-resolved", owned[0])
            continue
        # Each review run posts an open finding again, so one id can own one
        # thread per run. The newest is the current thread; the other open
        # ones are stale copies. Resolved historical threads count towards
        # the history but are never acted on.
        thread = _current_thread(owned)
        if thread is None and len(unresolved) > 1:
            for t in unresolved:
                entry("ambiguous", t)
            continue
        thread = thread or unresolved[0]
        stale = [t for t in unresolved if t is not thread]
        head_ok = bool(head_sha) and live_head == head_sha
        known = None if seen is None else seen.get(fid, {})
        reason = ""

        if thread.get("isResolved"):
            current = "already-resolved"
        elif not _thread_comments_complete(thread):
            current = "incomplete"
        elif not head_ok:
            current = "changed-head"
        elif disposition in ("fixed", "declined") and _unread_replies(_thread_comments(thread), trusted, known):
            current = "new-reply"
        else:
            marker = _reply_marker(fid, disposition, head_sha)
            failed, reason = _reply_and_resolve(
                thread,
                marker,
                _reply_body(action, disposition, marker, commit_url),
                disposition != "needs_human",
                f"the thread for {fid}",
                dry_run,
                pr_url,
            )
            current = failed or ("replied" if disposition == "needs_human" else "resolved")
        entry(current, thread, reason)

        # A stale copy is resolved only once the current thread is settled as
        # the disposition asks. For needs_human the current thread must also
        # still be open just before each copy is resolved, so the finding
        # always keeps an open thread.
        settled = ("replied",) if disposition == "needs_human" else ("resolved", "already-resolved")
        keep = None
        for t in stale:
            if not head_ok:
                entry("changed-head", t)
                continue
            if current not in settled:
                entry("stale-current-resolved" if current == "already-resolved" else "stale-kept", t)
                continue
            if disposition == "needs_human" and keep is None:
                keep = _current_left_open(thread)
            if keep:
                entry(keep, t)
                continue
            if not _thread_comments_complete(t):
                entry("stale-incomplete", t)
                continue
            if _unread_replies(_thread_comments(t), trusted, known):
                entry("stale-new-reply", t)
                continue
            marker = _stale_marker(fid, disposition, head_sha, thread.get("id"))
            failed, reason = _reply_and_resolve(
                t,
                marker,
                _stale_body(disposition, marker, _thread_url(thread), commit_url),
                True,
                f"an older thread for {fid}",
                dry_run,
                pr_url,
            )
            entry(f"stale-{failed}" if failed else "superseded", t, reason)

    # The sweep is bound by the same global gates as the dispositions: it acts
    # only on a validated result, a complete read, and an unchanged head.
    sweep_ok = can_post and fetch_error is None and complete and bool(head_sha) and live_head == head_sha
    outdated_resolved = 0
    for thread in threads if sweep_ok else []:
        comments = _thread_comments(thread)
        if (
            thread.get("id") is None
            or thread.get("id") in targeted
            or thread.get("isResolved") is not False
            or thread.get("isOutdated") is not True
            or not _thread_comments_complete(thread)
            or not comments
            or not all(c.get("outdated") is True for c in comments)
            or not all(_is_review_bot(c, trusted) for c in comments)
        ):
            continue
        if dry_run:
            print("  [dry-run] Would resolve an outdated review-bot thread")
            outdated_resolved += 1
            continue
        try:
            _gh_graphql(_RESOLVE_MUTATION, threadId=thread["id"])
            outdated_resolved += 1
        except (subprocess.CalledProcessError, ValueError, OSError) as e:
            reason = _failure_reason(e)
            url = _thread_url(thread) or pr_url
            print(
                f"::warning::Could not resolve an outdated review thread ({_sanitize(url)}): {_sanitize(reason)}",
                file=sys.stderr,
            )
            stamped = _owned_finding_id(thread, trusted) or ""
            entries.append(
                {
                    "finding_id": stamped,
                    "disposition": "",
                    "status": "outdated-resolve-failed",
                    "url": url,
                    "reason": reason,
                }
            )
    if outdated_resolved:
        print(f"Resolved {outdated_resolved} outdated review-bot thread(s)")
    return entries, outdated_resolved


def render_finding_threads(entries, outdated_resolved):
    """Markdown for the PR summary; empty when there is nothing to report."""
    if not entries and not outdated_resolved:
        return ""
    done, attention = [], []
    for e in entries:
        what, next_step = THREAD_STATUS[e["status"]]
        label = f"`{e['finding_id']}`" if e["finding_id"] else "Outdated thread"
        disposition = f" ({e['disposition']})" if e["disposition"] else ""
        link = f"[thread]({e['url']})"
        # A code span keeps the forge's error text from rendering as Markdown or HTML.
        reason = (e.get("reason") or "").replace("`", "'")
        reason = f" **Reason:** `{reason}`." if reason else ""
        if next_step is None:
            done.append(f"- {label}{disposition}: {what} — {link}")
        else:
            attention.append(
                f"{len(attention) + 1}. {label}{disposition}: {what} — {link}.{reason} **Next step:** {next_step}."
            )
    sections = []
    if done or outdated_resolved:
        lines = list(done)
        if outdated_resolved:
            lines.append(f"- Resolved {outdated_resolved} outdated review-bot thread(s)")
        sections.append("**Finding threads:**\n" + "\n".join(lines))
    if attention:
        sections.append(f"**Finding threads that need attention ({len(attention)}):**\n" + "\n".join(attention))
    return "\n\n".join(sections)


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]

    if len(argv) < 3:
        print(
            "Usage: process-fix-result.py <fix-result.json> <owner/repo> <pr-number> [--dry-run]",
            file=sys.stderr,
        )
        return 1

    result_file = argv[0]
    repo = argv[1]
    pr_number = argv[2]
    dry_run = "--dry-run" in argv

    try:
        with open(result_file) as f:
            data = json.load(f)
    except (json.JSONDecodeError, OSError) as e:
        print(f"::error::Cannot read {result_file}: {e}", file=sys.stderr)
        return 1

    schema_validated = False
    if jsonschema is not None:
        schema_path = os.environ.get("FULLSEND_OUTPUT_SCHEMA")
        if not schema_path:
            print(
                "::error::Cannot resolve schema path: FULLSEND_OUTPUT_SCHEMA environment variable is not set",
                file=sys.stderr,
            )
            return 1
        try:
            with open(schema_path) as f:
                schema = json.load(f)
        except (json.JSONDecodeError, OSError) as e:
            print(f"::error::Cannot read schema {schema_path}: {e}", file=sys.stderr)
            return 1

        validator_cls = getattr(jsonschema, "Draft202012Validator", None)
        if validator_cls is None:
            print(
                "::error::the installed jsonschema has no Draft202012Validator; "
                "fix-result.json cannot be validated",
                file=sys.stderr,
            )
            return 1
        try:
            validator_cls(schema).validate(data)
        except jsonschema.ValidationError as e:
            msg = e.message.replace("\r", "").replace("\n", " ").replace("::", ": :")
            print(f"::error::fix-result.json failed schema validation: {msg}", file=sys.stderr)
            return 1
        schema_validated = True
    else:
        print("::warning::jsonschema not installed — skipping schema validation")

    actions = data.get("actions", [])
    valid_types = {"fix", "disagree"}
    for a in actions:
        atype = a.get("type", "")
        if atype not in valid_types:
            safe_atype = atype.replace("\r", "").replace("\n", " ").replace("::", ": :")
            print(f"::warning::Unknown action type '{safe_atype}' — ignored", file=sys.stderr)
    fixed = sum(1 for a in actions if a.get("type") == "fix")
    disagreed = sum(1 for a in actions if a.get("type") == "disagree")
    print(f"Processed: {fixed} fixed, {disagreed} disagreed")

    summary_body = build_summary_body(data)
    try:
        metadata_notes = apply_pr_metadata(
            data,
            repo,
            pr_number,
            schema_validated=schema_validated,
            secret_scan_passed=os.environ.get("FIX_RESULT_SECRET_SCAN") == "passed",
            dry_run=dry_run,
        )
    except Exception as e:  # never let a metadata problem block the summary
        print(f"::warning::PR metadata update failed: {_sanitize(e)}", file=sys.stderr)
        metadata_notes = ["proposed update failed"]
    if metadata_notes:
        summary_body += "\n\n**PR metadata:** " + "; ".join(metadata_notes)
    # Finding threads: only on GitHub, and only when post-fix says which head
    # this run left the PR at (it is what the replies describe).
    head_sha = os.environ.get("FIX_PUBLISHED_HEAD_SHA", "")
    if os.environ.get("FULLSEND_FORGE", "github") == "github" and head_sha:
        try:
            entries, outdated_resolved = reconcile_finding_threads(
                data,
                repo,
                pr_number,
                head_sha,
                can_post=schema_validated and os.environ.get("FIX_RESULT_SECRET_SCAN") == "passed",
                manifest_path=os.environ.get("FIX_FINDING_THREADS_MANIFEST", ""),
                dry_run=dry_run,
                pre_push_head=os.environ.get("FIX_PRE_PUSH_HEAD_SHA", ""),
            )
            threads_text = render_finding_threads(entries, outdated_resolved)
        except Exception as e:  # never let a thread problem block the summary
            print(f"::warning::Finding-thread reconciliation failed: {_sanitize(e)}", file=sys.stderr)
            threads_text = ""
        if threads_text:
            summary_body += "\n\n" + threads_text
    # Record the post-script's trailer strip so the rewrite is visible.
    signoff_note = ""
    try:
        stripped = int(os.environ.get("SIGNOFF_STRIPPED_COUNT", "0") or "0")
    except ValueError:
        stripped = 0
    if stripped > 0:
        plural = "s" if stripped != 1 else ""
        signoff_note = (
            f"\n\n_Removed a Signed-off-by trailer from {stripped} agent commit{plural}._"
        )
    suffix = signoff_note + FOOTER + ATTRIBUTION
    success = post_summary(repo, pr_number, summary_body, suffix=suffix, dry_run=dry_run)

    return 0 if success else 2


if __name__ == "__main__":
    sys.exit(main())
BUNDLE_EMBED_8151a25ae2d34f13
}

SCRIPT_DIR_POST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034
SCRIPT_DIR="${SCRIPT_DIR_POST}"
: "${FULLSEND_FORGE:?FULLSEND_FORGE is required — set to 'github' or 'gitlab'}"
# shellcheck source=lib/git-graph-policy.lib.sh
# BEGIN bundled: lib/git-graph-policy.lib.sh
# shellcheck shell=bash
# git-graph-policy.lib.sh — make Git read the object graph as stored, not as
# rewritten.
#
# The repository is downloaded from the agent's sandbox, so .git can carry
# refs/replace/*, info/grafts and objects/info/commit-graph*. Each one rewrites
# ancestry for every Git command, including the merge-base, rebase and push
# fast-forward checks that decide whether a human commit is kept. No single
# switch disables all three (GIT_NO_REPLACE_OBJECTS does not cover grafts), so
# git_graph_policy_init sets one per vector. They do not stack: Git ignores
# the commit-graph while replace refs, grafts or a shallow file are present,
# so disabling the first two is what makes core.commitGraph=false necessary.
# Values are exported: Git child processes (gitleaks, rebase, filter-branch)
# must be covered too.
#
# Call git_graph_policy_init once, before the first repository Git read.

[[ -n "${GIT_GRAPH_POLICY_SH_LOADED:-}" ]] && return 0
GIT_GRAPH_POLICY_SH_LOADED=1

git_graph_policy_init() {
  if declare -F clean_room_git_pins_export >/dev/null 2>&1; then
    clean_room_git_pins_export
    return 0
  fi
  local count="${GIT_CONFIG_COUNT:-0}"
  [[ -n "${_GIT_GRAPH_POLICY_READY:-}" ]] && return 0
  [[ "${count}" =~ ^[0-9]+$ ]] || count=0
  _GIT_GRAPH_POLICY_READY=1
  export GIT_NO_REPLACE_OBJECTS=1
  export GIT_GRAFT_FILE=/dev/null
  # Appended, not replaced: the caller may already pass config this way.
  export "GIT_CONFIG_KEY_${count}=core.commitGraph"
  export "GIT_CONFIG_VALUE_${count}=false"
  count=$((count + 1))
  # GIT_GRAFT_FILE=/dev/null is readable, so Git prints its graft deprecation
  # advice on every history walk; gitleaks 8.30.1 treats that stderr as a scan
  # failure and can leave the scan incomplete.
  export "GIT_CONFIG_KEY_${count}=advice.graftFileDeprecated"
  export "GIT_CONFIG_VALUE_${count}=false"
  count=$((count + 1))
  export GIT_CONFIG_COUNT="${count}"
}
# END bundled: lib/git-graph-policy.lib.sh
# shellcheck source=lib/fix-ops.lib.sh
# BEGIN bundled: lib/fix-ops.lib.sh
# shellcheck shell=bash
# fix-ops.lib.sh — Forge-dispatch wrapper for fix agent operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${FIX_OPS_SH_LOADED:-}" ]] && return 0
FIX_OPS_SH_LOADED=1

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
# BEGIN bundled: lib/github-fix-ops.lib.sh
# shellcheck shell=bash
# github-fix-ops.lib.sh — GitHub forge operations for fix agent scripts.
#
# Bundled into pre-fix.sh and post-fix.sh via fix-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST API.
#
# Expected globals (set by caller):
#   REPO_FULL_NAME — owner/repo (e.g., "org/repo")
#   PR_NUMBER      — pull request number
#
# Expected env vars:
#   GH_TOKEN       — GitHub token with appropriate scopes

[[ -n "${GITHUB_FIX_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_FIX_OPS_SH_LOADED=1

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
# shellcheck source=forge-push-url.lib.sh
# (already bundled: lib/forge-push-url.lib.sh)

if ! declare -F gha_echo >/dev/null 2>&1; then
  gha_echo() {
    local lvl="$1"; shift
    local msg="${*//::/ }"
    msg="${msg//%0A/}"; msg="${msg//%0a/}"
    msg="${msg//%0D/}"; msg="${msg//%0d/}"
    printf '::%s::%s\n' "${lvl}" "${msg}"
  }
fi

# --- PR/MR operations ---

forge_validate_pr_url() {
  local url="${1:-${PR_URL:-}}" path
  if ! path=$(_github_url_path "${url}") \
    || [[ ! "${path}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/pull/[1-9][0-9]*$ ]]; then
    echo "ERROR: PR_URL does not match expected GitHub pattern: ${url}" >&2
    return 1
  fi
}

forge_parse_pr_url() {
  local url="${1:-${PR_URL:-}}"
  REPO_FULL_NAME=$(_github_url_path "${url}" | sed 's|/pull/.*||')
  # shellcheck disable=SC2034
  PR_NUMBER=$(basename "${url}")
}

forge_get_pr_head_ref() {
  local pr_number="$1"
  GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh pr view "${pr_number}" \
    --repo "${REPO_FULL_NAME}" --json headRefName --jq '.headRefName' 2>/dev/null
}

# forge_get_pr_base_branch PR_NUMBER — PR base branch (not the repo default).
# Empty on API failure; callers fall back to TARGET_BRANCH / main.
forge_get_pr_base_branch() {
  local pr_number="$1"
  GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh pr view "${pr_number}" \
    --repo "${REPO_FULL_NAME}" --json baseRefName --jq '.baseRefName // empty' 2>/dev/null
}

# forge_get_pr_merge_state PR_NUMBER — GitHub GraphQL MergeableState
# (MERGEABLE | CONFLICTING | UNKNOWN). Prints "unknown" on API failure or
# empty response so callers never treat a missing signal as a conflict.
forge_get_pr_merge_state() {
  local pr_number="$1"
  local mergeable
  mergeable="$(GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh pr view "${pr_number}" \
    --repo "${REPO_FULL_NAME}" --json mergeable --jq '.mergeable // empty' 2>/dev/null)" || {
    echo "unknown"
    return 0
  }
  if [ -z "${mergeable}" ]; then
    echo "unknown"
    return 0
  fi
  echo "${mergeable}"
}

# forge_pr_has_merge_conflict PR_NUMBER — return 0 only when GitHub reports
# mergeable=CONFLICTING. BLOCKED / BEHIND / UNSTABLE / UNKNOWN / MERGEABLE
# and API failures are not conflicts (issue #1518).
forge_pr_has_merge_conflict() {
  local pr_number="$1"
  local mergeable
  mergeable="$(forge_get_pr_merge_state "${pr_number}")" || return 1
  [ "${mergeable}" = "CONFLICTING" ]
}

# forge_get_pr_labels PR_NUMBER — the PR's live label names, one per line.
# Returns non-zero on API failure so callers can tell it apart from a PR
# with no labels.
forge_get_pr_labels() {
  local pr_number="$1"
  GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh pr view "${pr_number}" \
    --repo "${REPO_FULL_NAME}" --json labels --jq '.labels[].name' 2>/dev/null
}

# --- Push operations ---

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

forge_setup_push_token() {
  cred_set GH_TOKEN "$1"
}

forge_mask_token() {
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    local token="${1:-${GH_TOKEN:-}}"
    echo "::add-mask::${token}"
  fi
}

# --- Label operations ---

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  gh label create "${name}" --repo "${REPO_FULL_NAME}" \
    --description "${description}" --color "${color}" \
    --force 2>/dev/null || true
}

forge_add_pr_label() {
  local pr_number="$1"
  local label="$2"
  gh pr edit "${pr_number}" --repo "${REPO_FULL_NAME}" \
    --add-label "${label}" 2>/dev/null || true
}

# --- Comment operations ---

forge_post_pr_comment() {
  local pr_number="$1"
  local body="$2"
  gh pr comment "${pr_number}" \
    --repo "${REPO_FULL_NAME}" \
    --body "${body}"
}

# --- Workspace operations ---

forge_get_workflow_run_url() {
  local run_repo="${GITHUB_REPOSITORY:-${REPO_FULL_NAME}}"
  printf '%s/%s/actions/runs/%s' \
    "${GITHUB_SERVER_URL:-https://github.com}" \
    "${run_repo}" \
    "${GITHUB_RUN_ID:-unknown}"
}

forge_get_workspace_dir() {
  echo "${GITHUB_WORKSPACE:-}"
}

forge_append_path() {
  local dir="$1"
  echo "${dir}" >> "${GITHUB_PATH:-/dev/null}"
}

# --- Finding threads ---

# finding_threads_manifest_path — where pre-fix writes the finding-thread
# manifest and post-fix reads it back (issue #2187). harness/fix.yaml mounts
# the same path into the sandbox as /sandbox/workspace/finding-threads.json.
# Fails when RUNNER_TEMP is unset (outside GitHub Actions).
finding_threads_manifest_path() {
  [[ -n "${RUNNER_TEMP:-}" ]] || return 1
  printf '%s/fullsend-fix-finding-threads.json\n' "${RUNNER_TEMP}"
}

# _finding_threads_manifest_from_nodes COMPLETE HEAD_SHA — reads a JSON array
# of reviewThreads.nodes on stdin and prints the manifest. A thread is listed
# when it is unresolved and its first comment is a trusted review-bot comment
# carrying exactly one <!-- finding:f_... --> stamp. Every comment in the
# thread is kept, human replies included. Trusted review bots are
# <org>-review, fullsend-ai-review and, when FULLSEND_APP_SET is set,
# <app-set>-review (the same identities post-review trusts).
_finding_threads_manifest_from_nodes() {
  local complete="$1" head_sha="$2"
  jq -c --argjson complete "${complete}" --arg head "${head_sha}" \
    --arg org "${REPO_FULL_NAME%%/*}" --arg app_set "${FULLSEND_APP_SET:-}" '
    ([ ($org + "-review"), ($org + "-review[bot]"),
       "fullsend-ai-review", "fullsend-ai-review[bot]",
       (if $app_set == "" then empty else ($app_set + "-review"), ($app_set + "-review[bot]") end)
     ] | map(ascii_downcase)) as $trusted
    | def review_bot:
        (.author.__typename // "") == "Bot"
        and (((.author.login // "") | ascii_downcase) as $l | ($trusted | index($l)) != null);
    [ .[]
      | select(type == "object" and .isResolved == false)
      | (.comments.nodes // [] | map(select(type == "object"))) as $cs
      | select(($cs | length) > 0)
      | select($cs[0] | review_bot)
      | ([ $cs[0].body // "" | scan("<!--[[:space:]]+finding:(f_[A-Za-z0-9]+)[[:space:]]+-->") | .[0] ] | unique) as $ids
      | select(($ids | length) == 1)
      | {
          finding_id: $ids[0],
          url: ($cs[0].url // ""),
          path: .path,
          line: .line,
          is_outdated: (.isOutdated == true),
          comments_complete: ((.comments.pageInfo.hasNextPage // false) | not),
          comments: [ $cs[] | {
            id: .databaseId,
            author: (.author.login // "ghost"),
            review_bot: review_bot,
            created_at: .createdAt,
            url: .url,
            body: (.body // "")
          } ]
        }
    ] as $threads
    | ([ $threads | group_by(.finding_id)[] | select(length > 1) | .[0].finding_id ]) as $dups
    | {
        complete: $complete,
        head_sha: $head,
        threads: [ $threads[] | . + {ambiguous: (.finding_id as $f | ($dups | index($f)) != null)} ]
      }
  '
}

# forge_write_finding_threads_manifest PATH — write the open review-bot
# finding threads of the PR to PATH for the fix agent (issue #2187).
# Best-effort: a failed or truncated fetch writes a manifest with
# complete=false (and whatever threads were read) and still succeeds, so the
# run is never blocked on it.
forge_write_finding_threads_manifest() {
  local out="$1"
  local owner name query cursor has_next page response page_nodes nodes_json
  local head_sha complete tmp
  local -a gh_args

  owner="${REPO_FULL_NAME%%/*}"
  name="${REPO_FULL_NAME##*/}"
  cursor=""
  has_next="true"
  page=0
  nodes_json="[]"
  head_sha=""
  complete="true"

  query='query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        headRefOid
        reviewThreads(first: 100, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            isResolved
            isOutdated
            path
            line
            comments(first: 100) {
              pageInfo { hasNextPage }
              nodes {
                databaseId
                url
                body
                createdAt
                author { __typename login }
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
      gha_echo warning "Review thread pagination hit page cap — finding-thread manifest is incomplete"
      complete="false"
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
    if ! response="$(GH_TOKEN="${PUSH_TOKEN:-${GH_TOKEN:-}}" gh "${gh_args[@]}" 2>/dev/null)" \
      || ! jq -e '(.errors // []) == [] and (.data.repository.pullRequest.reviewThreads.nodes | type) == "array"' \
        <<< "${response}" >/dev/null 2>&1; then
      gha_echo warning "Could not read review threads — finding-thread manifest is incomplete"
      complete="false"
      break
    fi
    page_nodes="$(jq -c '.data.repository.pullRequest.reviewThreads.nodes' <<< "${response}")"
    # Merge through stdin, not argv: one page can exceed the 128 KiB
    # single-argument limit (MAX_ARG_STRLEN) and fail with E2BIG.
    nodes_json="$(printf '%s\n%s\n' "${nodes_json}" "${page_nodes}" | jq -cs 'add')"
    head_sha="$(jq -r '.data.repository.pullRequest.headRefOid // empty' <<< "${response}")"
    has_next="$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false' <<< "${response}")"
    cursor="$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty' <<< "${response}")"
    if [[ "${has_next}" == "true" && -z "${cursor}" ]]; then
      gha_echo warning "Review thread page missing cursor — finding-thread manifest is incomplete"
      complete="false"
      break
    fi
  done

  tmp="$(mktemp "${out}.XXXXXX")" || return 0
  if _finding_threads_manifest_from_nodes "${complete}" "${head_sha}" <<< "${nodes_json}" > "${tmp}" \
    && mv -f "${tmp}" "${out}"; then
    echo "Wrote finding-thread manifest: $(jq '.threads | length' "${out}") open thread(s), complete=${complete}"
  else
    rm -f "${tmp}"
    gha_echo warning "Could not write the finding-thread manifest"
  fi
  return 0
}
# END bundled: lib/github-fix-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-fix-ops.lib.sh
# shellcheck shell=bash
# gitlab-fix-ops.lib.sh — GitLab forge operations for fix agent scripts.
#
# Bundled into pre-fix.sh and post-fix.sh via fix-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected globals (set by caller or forge_parse_pr_url):
#   REPO_FULL_NAME — plain project path (e.g., "group/project")
#   REPO_ENCODED   — URL-encoded project path (e.g., "group%2Fproject")
#   PR_NUMBER      — merge request IID
#   GITLAB_HOST    — API host (e.g., "gitlab.com")
#
# Expected env vars:
#   PR_URL         — HTML URL of the merge request
#   GITLAB_TOKEN   — GitLab personal/project access token
#
# Token scopes: GITLAB_TOKEN requires minimum scopes:
#   - api (read/write merge requests, labels, notes)

[[ -n "${GITLAB_FIX_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_FIX_OPS_SH_LOADED=1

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

if ! declare -F gha_echo >/dev/null 2>&1; then
  gha_echo() {
    local lvl="$1"; shift
    local msg="${*//::/ }"
    msg="${msg//%0A/}"; msg="${msg//%0a/}"
    msg="${msg//%0D/}"; msg="${msg//%0d/}"
    printf '::%s::%s\n' "${lvl}" "${msg}"
  }
fi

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

# --- PR/MR operations ---

forge_validate_pr_url() {
  local url="${1:-${PR_URL:-}}"
  if [[ ! "${url}" =~ ^https://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+){2,}/-/merge_requests/[1-9][0-9]*$ ]]; then
    echo "ERROR: PR_URL does not match expected GitLab MR pattern: $(_gha_sanitize "${url}")" >&2
    return 1
  fi
  local host
  host=$(echo "${url}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  _validate_gitlab_host "${host}" || return 1
}

forge_parse_pr_url() {
  local url="${1:-${PR_URL:-}}"
  GITLAB_HOST=$(echo "${url}" | sed -E 's|^https://([^/:]+)/.*|\1|')
  REPO_FULL_NAME=$(echo "${url}" | sed -E 's|^https://[^/]+/(.+)/-/merge_requests/[0-9]+$|\1|')
  REPO_ENCODED=$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)
  # shellcheck disable=SC2034
  PR_NUMBER=$(basename "${url}")
}

forge_get_pr_head_ref() {
  local pr_number="$1"
  (
    # shellcheck disable=SC2030
    GITLAB_TOKEN="${PUSH_TOKEN:-${GITLAB_TOKEN:-}}"
    _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" 2>/dev/null
  ) | jq -r '.source_branch // empty'
}

# forge_get_pr_base_branch PR_NUMBER — MR target_branch (not the repo default).
# Empty on API failure; callers fall back to TARGET_BRANCH / main.
forge_get_pr_base_branch() {
  local pr_number="$1"
  (
    # shellcheck disable=SC2030,SC2031
    GITLAB_TOKEN="${PUSH_TOKEN:-${GITLAB_TOKEN:-}}"
    _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" 2>/dev/null
  ) | jq -r '.target_branch // empty'
}

# forge_get_pr_merge_state PR_NUMBER — GitLab detailed_merge_status, or
# "unknown" when the field is absent / the API fails. Callers must not treat
# not_approved, ci_must_pass, need_rebase, checking, or unknown as a conflict.
forge_get_pr_merge_state() {
  local pr_number="$1"
  local json status
  json="$(
    # shellcheck disable=SC2030,SC2031
    GITLAB_TOKEN="${PUSH_TOKEN:-${GITLAB_TOKEN:-}}"
    _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" 2>/dev/null
  )" || {
    echo "unknown"
    return 0
  }
  status="$(echo "${json}" | jq -r '.detailed_merge_status // empty')"
  if [ -z "${status}" ]; then
    echo "unknown"
    return 0
  fi
  echo "${status}"
}

# forge_pr_has_merge_conflict PR_NUMBER — return 0 only when GitLab reports
# a real merge conflict. Prefer detailed_merge_status=conflict. Fall back to
# has_conflicts=true only when detailed_merge_status is absent and the older
# merge_status is cannot_be_merged (not checking / unchecked).
forge_pr_has_merge_conflict() {
  local pr_number="$1"
  local json status has_conflicts merge_status
  json="$(
    # shellcheck disable=SC2030,SC2031
    GITLAB_TOKEN="${PUSH_TOKEN:-${GITLAB_TOKEN:-}}"
    _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" 2>/dev/null
  )" || return 1
  status="$(echo "${json}" | jq -r '.detailed_merge_status // empty')"
  if [ "${status}" = "conflict" ]; then
    return 0
  fi
  if [ -n "${status}" ]; then
    return 1
  fi
  has_conflicts="$(echo "${json}" | jq -r '.has_conflicts // false')"
  merge_status="$(echo "${json}" | jq -r '.merge_status // empty')"
  [ "${has_conflicts}" = "true" ] && [ "${merge_status}" = "cannot_be_merged" ]
}

# forge_get_pr_labels PR_NUMBER — the MR's live label names, one per line.
# Returns non-zero on API failure so callers can tell it apart from an MR
# with no labels.
forge_get_pr_labels() {
  local pr_number="$1"
  local json
  json="$(
    # shellcheck disable=SC2030,SC2031
    GITLAB_TOKEN="${PUSH_TOKEN:-${GITLAB_TOKEN:-}}"
    _gitlab_api GET "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" 2>/dev/null
  )" || return 1
  printf '%s' "${json}" | jq -r '.labels[]? | strings'
}

# --- Push operations ---

# forge_push_remote_url — print the push URL without userinfo.
forge_push_remote_url() {
  local origin
  [[ -n "${GITLAB_HOST:-}" ]] || { echo "ERROR: GITLAB_HOST is not set — call forge_parse_pr_url first" >&2; return 1; }
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  origin="$(_gitlab_trusted_origin)" || return 1
  printf '%s\n' "${origin}/${REPO_FULL_NAME}.git"
}

forge_set_push_auth() {
  local origin
  [[ -n "${GITLAB_HOST:-}" ]] || { echo "ERROR: GITLAB_HOST is not set — call forge_parse_pr_url first" >&2; return 1; }
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  origin="$(_gitlab_trusted_origin)" || return 1
  _forge_set_push_auth oauth2 "${origin}" "$1"
}

forge_set_push_remote() {
  local origin url
  [[ -n "${GITLAB_HOST:-}" ]] || { echo "ERROR: GITLAB_HOST is not set — call forge_parse_pr_url first" >&2; return 1; }
  _validate_gitlab_host "${GITLAB_HOST}" || return 1
  origin="$(_gitlab_trusted_origin)" || return 1
  url="$(_forge_push_url_build oauth2 "${origin#https://}" "$1")" || return 1
  git remote set-url origin "${url}"
}

forge_push_branch() {
  _forge_plain_push_branch "$@"
}

forge_setup_push_token() {
  cred_set GITLAB_TOKEN "$1"
}

forge_mask_token() {
  # ::add-mask:: is GHA-specific; skip on GitLab CI to avoid printing tokens
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    # shellcheck disable=SC2031 # GITLAB_TOKEN is set in earlier subshells for one command on purpose
    local token="${1:-${GITLAB_TOKEN:-}}"
    echo "::add-mask::${token}"
  fi
}

# --- Label operations ---

forge_create_label() {
  local name="$1"
  local description="$2"
  local color="$3"
  local clean_color="${color#\#}"
  _gitlab_api POST "/projects/${REPO_ENCODED}/labels" \
    --data-urlencode "name=${name}" \
    --data-urlencode "description=${description}" \
    --data-urlencode "color=#${clean_color}" > /dev/null 2>/dev/null || true
}

forge_add_pr_label() {
  local pr_number="$1"
  local label="$2"
  _gitlab_api PUT "/projects/${REPO_ENCODED}/merge_requests/${pr_number}" \
    --data-urlencode "add_labels=${label}" > /dev/null 2>/dev/null || true
}

# --- Comment operations ---

forge_post_pr_comment() {
  local mr_iid="$1"
  local body="$2"
  _gitlab_api POST "/projects/${REPO_ENCODED}/merge_requests/${mr_iid}/notes" \
    --data-urlencode "body=${body}" > /dev/null
}

# --- Workspace operations ---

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

forge_get_workspace_dir() {
  echo "${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}}"
}

forge_append_path() {
  local dir="$1"
  if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "${dir}" >> "${GITHUB_PATH}"
  fi
  # On GitLab CI, PATH is modified directly (already done by caller)
}
# END bundled: lib/gitlab-fix-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '${FULLSEND_FORGE:-}' — pass --forge <github|gitlab> or set FULLSEND_FORGE" >&2
    exit 1
    ;;
esac

# is_bot_user USERNAME — true if USERNAME is an automated forge identity.
# GitLab: access-token bot users (project_<id>_bot) and service accounts
# (service_account_..., e.g. the installer-created fullsend-analyst /
# fullsend-coder accounts named service_account_project_<id>_<hash>).
is_bot_user() {
  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    [[ "${1:-}" =~ _bot$ || "${1:-}" =~ ^service_account_ ]]
  else
    [[ "${1:-}" =~ \[bot\]$ ]]
  fi
}

# is_human_rebase_request INSTRUCTION — true if a harness-captured human
# /fs-fix instruction asked for a rebase or merge-conflict resolution (see
# agents/fix.md's "Rebase onto the target branch" and docs/fix.md's
# "Rebasing a stale PR"). The instruction text is HUMAN_INSTRUCTION, which
# the triggering workflow sets from the literal PR/MR comment before the
# sandbox is created — the fix agent cannot alter it during its own run,
# unlike agent-result.json (PR #1296 auth-bypass finding: a non-bot
# TRIGGER_SOURCE alone does not prove the run's instruction was a rebase
# request, so callers must check this in addition to TRIGGER_SOURCE).
#
# Accepted phrasings (issue #2054): "rebase", any "conflict" wording
# ("resolve conflicts", "fix merge conflicts"), the observed "confilct"
# misspelling, and an explicit "sync with <branch>". A bare "sync" is not
# enough (too generic for an authorization gate).
is_human_rebase_request() {
  local instruction
  instruction="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  [[ "${instruction}" == *"rebase"* \
    || "${instruction}" == *"conflict"* \
    || "${instruction}" == *"confilct"* \
    || "${instruction}" == *"sync with"* ]]
}

# is_human_squash_request INSTRUCTION — true if a harness-captured human
# /fs-fix instruction asked to squash fix-agent commits (see
# agents/fix.md's "Rewrite fix-agent history" and docs/fix.md's
# "Squashing or redoing fix-agent commits"). Same trust boundary as
# is_human_rebase_request: HUMAN_INSTRUCTION is set from the literal
# PR/MR comment before the sandbox exists.
is_human_squash_request() {
  local instruction
  instruction="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  [[ "${instruction}" == *"squash"* ]]
}

# is_human_reset_request INSTRUCTION — true if a harness-captured human
# /fs-fix instruction asked to redo the fix-agent work from scratch or
# start over. Matches the phrases in agents/fix.md; bare "reset" is not
# enough (too generic).
is_human_reset_request() {
  local instruction
  instruction="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  [[ "${instruction}" == *"from scratch"* \
    || "${instruction}" == *"start over"* \
    || "${instruction}" == *"redo"* ]]
}

# is_human_history_rewrite_request INSTRUCTION — squash or redo/reset.
# Used by the post-script to authorize skipping replay onto origin/BRANCH
# after the agent rewrote the authorized fix-agent range.
is_human_history_rewrite_request() {
  is_human_squash_request "${1:-}" || is_human_reset_request "${1:-}"
}

# fix_budget_from_labels LABELS BOT_CAP — prints the per-PR automatic fix
# budget N from a maintainer-set `fullsend-fix-budget/N` or `fs:fix:budget/N` label when it
# lowers BOT_CAP, or nothing when no label applies (issue #1680). LABELS is
# newline-separated (forge_get_pr_labels output). A label is ignored when N
# is not a positive integer without leading zeros, is oversized (more than
# 9 digits, which would overflow bash arithmetic), or is not lower than
# BOT_CAP. With several valid labels the smallest N wins. The budget only
# ever tightens the bot cap; callers must not apply it to human runs.
fix_budget_from_labels() {
  local labels="${1:-}" bot_cap="${2:-}" label n best=""
  [[ "${bot_cap}" =~ ^[0-9]{1,9}$ ]] || return 0
  while IFS= read -r label; do
    [[ "${label}" =~ ^(fullsend-fix-budget|fs:fix:budget)/([1-9][0-9]{0,8})$ ]] || continue
    n="${BASH_REMATCH[2]}"
    [ "${n}" -lt "${bot_cap}" ] || continue
    if [ -z "${best}" ] || [ "${n}" -lt "${best}" ]; then
      best="${n}"
    fi
  done <<< "${labels}"
  if [ -n "${best}" ]; then
    printf '%s\n' "${best}"
  fi
}

# fix_conflict_update_strategy — prints merge or rebase.
# FIX_CONFLICT_UPDATE_STRATEGY is the harness-configured reconciliation
# strategy used when the forge reports a real merge conflict (issue #1518).
# Empty/unset and unrecognized values fall back to merge, which preserves
# existing PR/MR commit history. rebase rewrites the branch onto the target.
fix_conflict_update_strategy() {
  local raw
  raw="$(printf '%s' "${FIX_CONFLICT_UPDATE_STRATEGY:-merge}" | tr '[:upper:]' '[:lower:]')"
  case "${raw}" in
    rebase) printf '%s\n' "rebase" ;;
    *) printf '%s\n' "merge" ;;
  esac
}

# fix_conflict_update_strategy_raw_is_known — true when the configured
# value is empty (default) or a supported enum member. Used to warn on typos
# without failing the run.
fix_conflict_update_strategy_raw_is_known() {
  local raw
  raw="$(printf '%s' "${FIX_CONFLICT_UPDATE_STRATEGY:-}" | tr '[:upper:]' '[:lower:]')"
  [ -z "${raw}" ] || [ "${raw}" = "merge" ] || [ "${raw}" = "rebase" ]
}

# patch_added_lines lives in gitleaks-scan.lib.sh.
# END bundled: lib/fix-ops.lib.sh
# shellcheck source=lib/post-failure-report.lib.sh
# BEGIN bundled: lib/post-failure-report.lib.sh
# post-failure-report.lib.sh — Categorized, sanitized failure comments for post-scripts.
#
# Source from post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
#
# Set POST_FAILURE_CATEGORY / POST_FAILURE_DETAIL before exit, or call post_fail.

# shellcheck shell=bash

[[ -n "${POST_FAILURE_REPORT_SH_LOADED:-}" ]] && return 0
POST_FAILURE_REPORT_SH_LOADED=1

# Resolve trusted system filters before repo-installed tools can change PATH.
# Raw diagnostics may contain credentials, including ones redacted by callers.
_post_failure_system_filter() {
  local tool="$1" resolved=""
  if ! resolved="$(command -p -v "${tool}")" || [[ "${resolved}" != /* ]] || [ ! -x "${resolved}" ]; then
    printf 'ERROR: required system filter %s is unavailable in the system default PATH\n' "${tool}" >&2
    return 1
  fi
  printf '%s' "${resolved}"
}
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_SED="$(_post_failure_system_filter sed)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_AWK="$(_post_failure_system_filter awk)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_TAIL="$(_post_failure_system_filter tail)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_CAT="$(_post_failure_system_filter cat)" || { return 1 2>/dev/null || exit 1; }
# In executed bundles, return is invalid and exit is reached.
# shellcheck disable=SC2317
_POST_FAILURE_GREP="$(_post_failure_system_filter grep)" || { return 1 2>/dev/null || exit 1; }
# shellcheck disable=SC2317
_POST_FAILURE_TR="$(_post_failure_system_filter tr)" || { return 1 2>/dev/null || exit 1; }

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

POST_FAILURE_CATEGORY="${POST_FAILURE_CATEGORY:-}"
POST_FAILURE_DETAIL="${POST_FAILURE_DETAIL:-}"
# Guard against duplicate posts within one script invocation (e.g. trap + explicit
# call). Intentionally not deduped across workflow re-runs: the user should see
# a fresh comment when they actively retry.
POST_FAILURE_REPORTED=false
POST_FAILURE_SECRET_SCAN_MESSAGE="Secret scan blocked the push. See workflow logs for details."
# Set by an optional post_failure_capture_recovery hook (post-code and
# post-fix each define one) before the failure comment is built. NOTE is
# appended to the comment;
# PATCH is the saved patch path, set only when the patch was written.
POST_FAILURE_RECOVERY_NOTE=""
POST_FAILURE_RECOVERY_PATCH=""

# Maximum lines of sanitized detail to include in issue/PR comments.
POST_FAILURE_DETAIL_MAX_LINES="${POST_FAILURE_DETAIL_MAX_LINES:-30}"

_sanitize_workflow_value() {
  local value="$1"
  # Order matters: strip control characters (keeping newlines), neutralize
  # percent signs, then remove workflow-command markers — no encoding
  # round-trip can reassemble a command from the output.
  value="$(printf '%s' "${value}" | LC_ALL=C "${_POST_FAILURE_TR}" -d '\000-\010\013-\037\177')"
  value="${value//%/%25}"
  value="${value//::/}"
  printf '%s' "${value}"
}

# Neutralize line-start GHA workflow commands in comment bodies without
# stripping mid-string :: (e.g. std::string in compiler output).
sanitize_comment_workflow_commands() {
  local value="$1"
  value="$(printf '%s\n' "${value}" | "${_POST_FAILURE_SED}" -E \
    -e 's/^::(warning|error|notice|debug|group|endgroup):://')"
  value="${value//%0A/}"
  value="${value//%0a/}"
  value="${value//%0D/}"
  value="${value//%0d/}"
  # printf '%s' drops trailing newline added by the pipeline above.
  printf '%s' "${value}"
}

# Strip GitHub Actions workflow-command sequences from runner log output.
sanitize_gha_log_output() {
  _sanitize_workflow_value "$1"
}

# Print sanitized command output to stdout or stderr without SC2005 echo-$(cmd) noise.
print_sanitized_gha_log() {
  local sanitized
  sanitized="$(sanitize_gha_log_output "$1")"
  if [ "${2:-}" = "stderr" ]; then
    printf '%s\n' "${sanitized}" >&2
  else
    printf '%s\n' "${sanitized}"
  fi
}

# Emit a GitHub Actions workflow command with a sanitised message body.
gha_echo() {
  local level="$1"
  shift
  printf '::%s::%s\n' "${level}" "$(sanitize_gha_log_output "$*")"
}

_redact_multiline_pem() {
  "${_POST_FAILURE_AWK}" '
    # OpenSSH/RSA/EC/DSA/PKCS8 PEM headers end in "...private key-----".
    # OpenPGP'"'"'s ASCII-armor format instead ends in "...private key
    # block-----" (issue #239) -- the optional "( block)?" covers both
    # without requiring a separate pattern per key format.
    function is_pem_begin(line) {
      return tolower(line) ~ /-----begin .*private key( block)?-----/
    }
    function is_pem_end(line) {
      return tolower(line) ~ /-----end .*private key( block)?-----/
    }
    is_pem_begin($0) {
      print "[REDACTED PRIVATE KEY]"
      in_pem = 1
      next
    }
    is_pem_end($0) {
      in_pem = 0
      next
    }
    in_pem { next }
    { print }
  '
}

_redact_literal_token() {
  local detail="$1"
  local token="$2"

  if [ -z "${token}" ]; then
    printf '%s' "${detail}"
    return 0
  fi

  # Keep credentials inside Bash: PATH may include repo-installed tools by
  # the time a failure is reported. Quoting the pattern makes glob characters
  # in tokens literal, and replacement text is not scanned again.
  printf '%s' "${detail//"${token}"/[REDACTED]}"
}

# Strip tokens and truncate noisy command output before posting publicly.
sanitize_failure_detail() {
  local detail="$1"
  local max_lines="${2:-${POST_FAILURE_DETAIL_MAX_LINES}}"

  detail="$(printf '%s\n' "${detail}" \
    | "${_POST_FAILURE_SED}" -E \
      -e 's/gh[pousr]_[A-Za-z0-9_]{20,}/[REDACTED]/g' \
      -e 's/github_pat_[A-Za-z0-9_]+/[REDACTED]/g' \
      -e 's/glpat-[A-Za-z0-9_-]{20,}/[REDACTED]/g' \
      -e 's/x-access-token:[^@[:space:]]+/x-access-token:[REDACTED]/g' \
      -e 's/oauth2:[^@[:space:]]+/oauth2:[REDACTED]/g' \
      -e 's/(Bearer|token|PRIVATE-TOKEN:)[[:space:]]*[A-Za-z0-9._-]+/\1 [REDACTED]/gi' \
    | _redact_multiline_pem)"

  if [ -n "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${PUSH_TOKEN}")"
  fi
  if [ -n "${GH_TOKEN:-}" ] && [ "${GH_TOKEN}" != "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${GH_TOKEN}")"
  fi
  # shellcheck disable=SC2031 # GITLAB_TOKEN is set in a subshell for one command on purpose
  if [ -n "${GITLAB_TOKEN:-}" ] && [ "${GITLAB_TOKEN}" != "${PUSH_TOKEN:-}" ]; then
    detail="$(_redact_literal_token "${detail}" "${GITLAB_TOKEN}")"
  fi

  detail="$(sanitize_comment_workflow_commands "${detail}")"

  if [ "${max_lines}" -gt 0 ]; then
    detail="$(printf '%s\n' "${detail}" | "${_POST_FAILURE_TAIL}" -n "${max_lines}")"
  fi

  printf '%s' "${detail}"
}

set_post_failure() {
  POST_FAILURE_CATEGORY="$1"
  POST_FAILURE_DETAIL="$2"
}

categorize_push_failure() {
  local push_output="$1"

  if echo "${push_output}" | "${_POST_FAILURE_GREP}" -qiE \
    'workflow.*without.*workflows?[[:space:]]+permission|refusing to allow.*GitHub App.*workflow'; then
    echo "push-workflow-permission"
    return 0
  fi

  if echo "${push_output}" | "${_POST_FAILURE_GREP}" -qiE \
    'non-fast-forward|rejected|fetch first|protected branch|GH006|permission denied|not a fast forward|rule violations'; then
    echo "push-rejected"
    return 0
  fi

  echo "push-failed"
}

post_failure_category_label() {
  case "$1" in
    secret-scan) echo "Secret scan blocked" ;;
    pre-commit-blocked) echo "Pre-commit blocked" ;;
    signed-off-by) echo "Signed-off-by rejected" ;;
    signoff-rewrite-failed) echo "Signed-off-by strip failed" ;;
    push-workflow-permission) echo "Push rejected — workflows permission" ;;
    push-rejected) echo "Push rejected" ;;
    push-failed) echo "Push failed" ;;
    pr-creation-failed) echo "PR creation failed" ;;
    branch-validation) echo "Branch validation failed" ;;
    setup-error) echo "Setup error" ;;
    gate-tamper) echo "Gate tamper detected" ;;
    process-output-failed) echo "Structured output processing failed" ;;
    uncommitted-work) echo "Killed before committing" ;;
    *) echo "Post-script failed" ;;
  esac
}

post_failure_security_note() {
  case "$1" in
    push-workflow-permission)
      "${_POST_FAILURE_CAT}" <<'EOF'
> **Security boundary:** the coder app intentionally lacks `workflows` write permission. Changes to `.github/workflows/` must be made outside the agent (e.g., via a manual PR). Re-run the agent without workflow file changes, or apply those changes separately.
EOF
      ;;
    *)
      printf ''
      ;;
  esac
}

post_failure_workflow_run_url() {
  local repo_full_name="$1"
  if declare -F forge_get_workflow_run_url >/dev/null 2>&1; then
    forge_get_workflow_run_url
    return 0
  fi
  local run_repo="${GITHUB_REPOSITORY:-${repo_full_name}}"
  printf '%s/%s/actions/runs/%s' \
    "${GITHUB_SERVER_URL:-https://github.com}" \
    "${run_repo}" \
    "${GITHUB_RUN_ID:-unknown}"
}

build_post_failure_comment() {
  local agent_kind="$1"       # code | fix
  local exit_code="$2"
  local category="$3"
  local detail="$4"
  local repo_full_name="$5"
  local retry_command="$6"
  # Optional: name this label instead of retry_command, where a label is how
  # to ask for the agent (Jira, fullsend ADR 0096).
  local retry_label="${7:-}"

  local label env_note sanitized_detail run_url detail_block indented_detail
  local retry_hint="Retry with \`${retry_command}\` if appropriate."
  local logs_hint="Please check the workflow logs for full details and retry with \`${retry_command}\` if appropriate."
  if [ -n "${retry_label}" ]; then
    retry_hint="If appropriate, retry by adding the \`${retry_label}\` label again, removing it first if it is still on the issue."
    logs_hint="Please check the workflow logs for full details. ${retry_hint}"
  fi

  label="$(post_failure_category_label "${category}")"
  env_note="$(post_failure_security_note "${category}")"
  run_url="$(post_failure_workflow_run_url "${repo_full_name}")"

  if [ "${category}" = "secret-scan" ]; then
    sanitized_detail="${POST_FAILURE_SECRET_SCAN_MESSAGE}"
  else
    sanitized_detail="$(sanitize_failure_detail "${detail}")"
  fi

  if [ -n "${sanitized_detail}" ]; then
    indented_detail="$(printf '%s\n' "${sanitized_detail}" | "${_POST_FAILURE_SED}" 's/^/    /')"
    detail_block="$("${_POST_FAILURE_CAT}" <<EOF

**Details:**
${indented_detail}
EOF
)"
  else
    detail_block=""
  fi

  if [ -n "${env_note}" ]; then
    env_note="${env_note}

"
  fi

  local recovery_block=""
  if [ -n "${POST_FAILURE_RECOVERY_NOTE:-}" ]; then
    recovery_block="
${POST_FAILURE_RECOVERY_NOTE}
"
  fi

  if [ "${category}" = "uncommitted-work" ]; then
    local outcome="uncommitted work discarded"
    local outcome_sentence="so this work was discarded and no PR was opened"
    if [ -n "${POST_FAILURE_RECOVERY_PATCH:-}" ]; then
      outcome="uncommitted work saved as a recovery patch"
      outcome_sentence="so no PR was opened. The work was saved as a recovery patch (see below)"
    fi
    "${_POST_FAILURE_CAT}" <<EOF
⚠️ **${agent_kind} agent killed before committing** — ${outcome} (exit code ${exit_code})

The ${agent_kind} agent left uncommitted changes in the extracted repo and produced no commit to push. The run was likely killed (timeout) before \`git commit\` executed, ${outcome_sentence}.

This is not a successful no-op: staged or untracked files were present when the sandbox was extracted.

${env_note}**Workflow run:** ${run_url}
${detail_block}${recovery_block}
${retry_hint}
EOF
    return 0
  fi

  "${_POST_FAILURE_CAT}" <<EOF
⚠️ **Post-${agent_kind} script failed** — ${label} (exit code ${exit_code})

The ${agent_kind} agent completed, but the post-${agent_kind} script failed before finishing.

${env_note}**Workflow run:** ${run_url}
${detail_block}${recovery_block}
${logs_hint}
EOF
}

_post_failure_ensure_token() {
  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    # shellcheck disable=SC2031 # GITLAB_TOKEN is set in a subshell for one command on purpose
    if [ -z "${GITLAB_TOKEN:-}" ]; then
      if declare -F cred_set >/dev/null 2>&1; then cred_set GITLAB_TOKEN "${PUSH_TOKEN:-}"
      else export GITLAB_TOKEN="${PUSH_TOKEN:-}"; fi
    fi
  else
    if [ -z "${GH_TOKEN:-}" ]; then
      if declare -F cred_set >/dev/null 2>&1; then cred_set GH_TOKEN "${PUSH_TOKEN:-}"
      else export GH_TOKEN="${PUSH_TOKEN:-}"; fi
    fi
  fi
}

# Create the last-resort label directly against the forge API. Deliberately
# does not call forge_create_label: that helper swallows errors
# (`2>/dev/null || true` on every forge), so we would never know whether the
# label actually got created. A create failure here is non-fatal (the label
# may already exist), but it must be visible, not silently eaten.
_post_failure_create_label() {
  local label="$1"
  local description="$2"

  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    if [ -z "${REPO_ENCODED:-}" ]; then
      return 1
    fi
    if declare -F _gitlab_code_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_code_api POST "/projects/${REPO_ENCODED}/labels" \
        --data-urlencode "name=${label}" \
        --data-urlencode "description=${description}" \
        --data-urlencode "color=#B60205" >/dev/null
      return $?
    fi
    if declare -F _gitlab_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_api POST "/projects/${REPO_ENCODED}/labels" \
        --data-urlencode "name=${label}" \
        --data-urlencode "description=${description}" \
        --data-urlencode "color=#B60205" >/dev/null
      return $?
    fi
    return 1
  fi

  forge_retry_transient gh label create "${label}" --repo "${REPO_FULL_NAME}" \
    --description "${description}" --color "B60205" --force >/dev/null
}

# Apply the last-resort label directly against the forge API and report the
# real exit status. Deliberately does not call forge_add_label or
# forge_add_pr_label: those helpers are the best-effort production paths
# (github-code-ops.lib.sh / gitlab-code-ops.lib.sh / github-fix-ops.lib.sh /
# gitlab-fix-ops.lib.sh) and unconditionally swallow forge errors
# (`2>/dev/null || true`), so a failure during the same outage that already
# failed the retried comment would go unnoticed no matter how it's wrapped.
# Always go straight to the direct API calls below, wrapped in
# forge_retry_transient, so a persistent failure is actually surfaced.
_post_failure_add_label() {
  local label="$1"
  local target="$2"
  local number="$3"

  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
    if [ -z "${REPO_ENCODED:-}" ]; then
      return 1
    fi
    local endpoint
    if [ "${target}" = "pr" ]; then
      endpoint="/projects/${REPO_ENCODED}/merge_requests/${number}"
    else
      endpoint="/projects/${REPO_ENCODED}/issues/${number}"
    fi
    if declare -F _gitlab_code_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_code_api PUT "${endpoint}" \
        --data-urlencode "add_labels=${label}" >/dev/null
      return $?
    fi
    if declare -F _gitlab_api >/dev/null 2>&1; then
      forge_retry_transient _gitlab_api PUT "${endpoint}" \
        --data-urlencode "add_labels=${label}" >/dev/null
      return $?
    fi
    return 1
  fi

  if [ "${target}" = "pr" ]; then
    forge_retry_transient gh pr edit "${number}" --repo "${REPO_FULL_NAME}" \
      --add-label "${label}" >/dev/null
    return $?
  fi
  forge_retry_transient gh api "repos/${REPO_FULL_NAME}/issues/${number}/labels" \
    -f "labels[]=${label}" --silent
}

# Last-resort discoverability when even the retried failure comment fails.
# A label survives when every comment attempt is swallowed by a forge outage.
_post_failure_apply_failed_label() {
  local label="$1"
  local target="${2:-issue}"
  local number description

  if [ "${target}" = "pr" ]; then
    number="${PR_NUMBER:-}"
    description="Fix agent post-script failed"
  else
    number="${ISSUE_NUMBER:-}"
    description="Code agent post-script failed"
  fi

  if [ -z "${number}" ] || [ -z "${REPO_FULL_NAME:-}" ]; then
    gha_echo warning "Cannot apply last-resort ${label} label (missing issue/PR number or repo)"
    return 1
  fi

  gha_echo warning "Applying last-resort ${label} label so the failure is discoverable"

  if ! _post_failure_create_label "${label}" "${description}"; then
    gha_echo warning "Failed to create last-resort ${label} label (may already exist)"
  fi

  if _post_failure_add_label "${label}" "${target}" "${number}"; then
    return 0
  fi

  # `number` may be the unvalidated raw env value on this path; escape it
  # order-safely (not delete-based) before it reaches a workflow-command line.
  local log_number
  log_number="$(_forge_retry_sanitize "${number}")"
  gha_echo warning "Failed to apply last-resort ${label} label to ${target} #${log_number}"
  return 1
}

report_post_failure_to_issue() {
  local exit_code="${1:-$?}"
  local safe_issue_number

  if [ "${CLEAN_ROOM_FATAL:-0}" = "1" ] || [ "${POST_FAILURE_REPORTED}" = "true" ]; then
    return 0
  fi
  if [ "${GATE_OPEN:-0}" = "1" ] && declare -F gate_barrier >/dev/null 2>&1; then
    gate_barrier
  fi
  POST_FAILURE_REPORTED=true

  local category="${POST_FAILURE_CATEGORY:-post-script-error}"

  # Preserve the agent's work before reporting. Called under `||` so a
  # failing step inside the hook cannot abort the report under set -e.
  if declare -F post_failure_capture_recovery >/dev/null 2>&1; then
    post_failure_capture_recovery "${category}" || true
  fi

  local detail="${POST_FAILURE_DETAIL:-Post-code script failed before push or PR creation completed.}"
  local body retry_label=""
  # An external work item's comment can only reach Jira (see below), where
  # a label is how to ask for the code agent (fullsend ADR 0096).
  if [ "${EXTERNAL_WORK_ITEM:-false}" = "true" ]; then
    retry_label="fs:code:ready"
  fi
  # REPO_FULL_NAME is required by post-code.src.sh setup.
  # Reporting must not replace the original failure, even if rendering fails.
  # shellcheck disable=SC2153
  if ! body="$(build_post_failure_comment \
    "code" "${exit_code}" "${category}" "${detail}" \
    "${REPO_FULL_NAME}" "/fs-code" "${retry_label}")"; then
    gha_echo warning "Could not build the post-code failure comment; see workflow logs"
    return 0
  fi

  # An external tracker may have no corresponding target-forge issue. The
  # workflow status notification remains the source-of-truth; do not guess a
  # target issue number and risk commenting on unrelated work. A caller that
  # can write to the tracker defines post_external_failure_comment
  # (post-code does, for Jira); its result never changes this exit path.
  if [ "${EXTERNAL_WORK_ITEM:-false}" = "true" ]; then
    if declare -F post_external_failure_comment >/dev/null 2>&1 \
       && post_external_failure_comment "${body}"; then
      return 0
    fi
    gha_echo warning "Post-code failure for ${WORK_ITEM_KEY:-external work item}; see workflow logs"
    return 0
  fi

  _post_failure_ensure_token

  # ISSUE_NUMBER is required by post-code.src.sh for forge work items.
  # shellcheck disable=SC2153
  safe_issue_number="$(_sanitize_workflow_value "${ISSUE_NUMBER}")"

  gha_echo warning "Posting failure comment to issue #${safe_issue_number}..."
  if declare -F forge_post_issue_comment >/dev/null 2>&1; then
    if ! forge_retry_transient forge_post_issue_comment "${body}"; then
      gha_echo warning "Failed to post error comment to issue #${safe_issue_number}"
      _post_failure_apply_failed_label "fs:code:failed" "issue" || true
    fi
  else
    if ! forge_retry_transient gh issue comment "${ISSUE_NUMBER}" \
      --repo "${REPO_FULL_NAME}" \
      --body "${body}"; then
      gha_echo warning "Failed to post error comment to issue #${safe_issue_number}"
      _post_failure_apply_failed_label "fs:code:failed" "issue" || true
    fi
  fi
}

report_post_failure_to_pr() {
  local exit_code="${1:-$?}"
  local safe_pr_number

  if [ "${CLEAN_ROOM_FATAL:-0}" = "1" ] || [ "${POST_FAILURE_REPORTED}" = "true" ]; then
    return 0
  fi
  if [ "${GATE_OPEN:-0}" = "1" ] && declare -F gate_barrier >/dev/null 2>&1; then
    gate_barrier
  fi
  POST_FAILURE_REPORTED=true

  _post_failure_ensure_token

  local category="${POST_FAILURE_CATEGORY:-post-script-error}"

  # Preserve the agent's work before reporting. Called under `||` so a
  # failing step inside the hook cannot abort the report under set -e.
  if declare -F post_failure_capture_recovery >/dev/null 2>&1; then
    post_failure_capture_recovery "${category}" || true
  fi

  local detail="${POST_FAILURE_DETAIL:-Post-fix script failed before push or PR update completed.}"
  local body
  safe_pr_number="$(_sanitize_workflow_value "${PR_NUMBER}")"
  # PR_NUMBER and REPO_FULL_NAME are required by post-fix.src.sh before sourcing.
  # shellcheck disable=SC2153
  body="$(build_post_failure_comment \
    "fix" "${exit_code}" "${category}" "${detail}" \
    "${REPO_FULL_NAME}" "/fs-fix")"

  gha_echo warning "Posting failure comment to PR #${safe_pr_number}..."
  if declare -F forge_post_pr_comment >/dev/null 2>&1; then
    if ! forge_retry_transient forge_post_pr_comment "${PR_NUMBER}" "${body}"; then
      gha_echo warning "Failed to post error comment to PR #${safe_pr_number}"
      _post_failure_apply_failed_label "fs:fix:failed" "pr" || true
    fi
  else
    if ! forge_retry_transient gh pr comment "${PR_NUMBER}" \
      --repo "${REPO_FULL_NAME}" \
      --body "${body}"; then
      gha_echo warning "Failed to post error comment to PR #${safe_pr_number}"
      _post_failure_apply_failed_label "fs:fix:failed" "pr" || true
    fi
  fi
}

post_fail_to_issue() {
  local category="$1"
  local detail="${2:-}"
  set_post_failure "${category}" "${detail}"
  report_post_failure_to_issue 1
  exit 1
}

post_fail_to_pr() {
  local category="$1"
  local detail="${2:-}"
  set_post_failure "${category}" "${detail}"
  report_post_failure_to_pr 1
  exit 1
}
# END bundled: lib/post-failure-report.lib.sh
# shellcheck source=lib/gitleaks-install.lib.sh
# BEGIN bundled: lib/gitleaks-install.lib.sh
# gitleaks-install.lib.sh — Verified gitleaks install and scan helpers.
# shellcheck shell=bash

[[ -n "${GITLEAKS_INSTALL_SH_LOADED:-}" ]] && return 0
GITLEAKS_INSTALL_SH_LOADED=1

GITLEAKS_VERSION="8.30.1"
_GITLEAKS_TRUSTED_BIN=""
_GITLEAKS_WORKDIR=""

gitleaks_sha256() {
  case "$1" in
    linux_x64)    echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb" ;;
    linux_arm64)  echo "e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080" ;;
    darwin_x64)   echo "dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709" ;;
    darwin_arm64) echo "b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5" ;;
    *) return 1 ;;
  esac
}

resolve_platform() {
  local os="" arch=""
  os="$(uname -s)"; arch="$(uname -m)"
  case "${os}" in Linux) os="linux" ;; Darwin) os="darwin" ;; *) echo "::error::Unsupported OS for gitleaks: ${os}" >&2; return 1 ;; esac
  case "${arch}" in x86_64|amd64) arch="x64" ;; aarch64|arm64) arch="arm64" ;; *) echo "::error::Unsupported architecture for gitleaks: ${arch}" >&2; return 1 ;; esac
  echo "${os}_${arch}"
}

verify_checksum() {
  local file="$1" expected="$2" hash="" tool=""
  [[ -f "${file}" && ! -L "${file}" ]] || return 1
  if tool="$(command -p -v sha256sum 2>/dev/null)" && [[ "${tool}" == /* ]]; then
    read -r hash _ < <("${tool}" -- "${file}" 2>/dev/null) || return 1
  elif tool="$(command -p -v shasum 2>/dev/null)" && [[ "${tool}" == /* ]]; then
    read -r hash _ < <("${tool}" -a 256 -- "${file}" 2>/dev/null) || return 1
  else
    echo "::error::Neither sha256sum nor shasum found — cannot verify gitleaks checksum" >&2
    return 1
  fi
  [[ "${hash}" == "${expected}" ]]
}

_gitleaks_trusted_path_bin() {
  local bin=""
  if declare -F trusted_tool_path >/dev/null 2>&1; then
    bin="$(trusted_tool_path gitleaks 2>/dev/null || true)"
  else
    bin="$(type -P gitleaks 2>/dev/null || true)"
    case "${bin}" in /*) ;; *) return 1 ;; esac
    if (( EUID != 0 )) && [[ -O "${bin}" || -w "${bin}" || -w "${bin%/*}" ]]; then return 1; fi
  fi
  [[ -n "${bin}" && -x "${bin}" ]] || return 1
  printf '%s\n' "${bin}"
}

_gitleaks_download_tarball() {
  local platform="$1" checksum="$2" dest="$3" tmp=""
  tmp="$(mktemp "${TMPDIR:-/tmp}/gitleaks-dl.XXXXXX")" || return 1
  if ! curl -fsSL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz" -o "${tmp}" \
     || ! verify_checksum "${tmp}" "${checksum}"; then
    rm -f "${tmp}"
    echo "::error::Failed to download and verify gitleaks v${GITLEAKS_VERSION} (${platform})" >&2
    return 1
  fi
  mv -f -- "${tmp}" "${dest}" || { rm -f "${tmp}"; return 1; }
}

gitleaks_bin() {
  if [[ -n "${_GITLEAKS_TRUSTED_BIN}" && -x "${_GITLEAKS_TRUSTED_BIN}" ]]; then
    printf '%s\n' "${_GITLEAKS_TRUSTED_BIN}"; return 0
  fi
  local path_bin="" ver=""
  path_bin="$(_gitleaks_trusted_path_bin || true)"
  if [[ -n "${path_bin}" ]] && ver="$("${path_bin}" version 2>/dev/null)" && [[ "${ver}" == "${GITLEAKS_VERSION}" ]]; then
    _GITLEAKS_TRUSTED_BIN="${path_bin}"; printf '%s\n' "${path_bin}"; return 0
  fi
  local out_dir="${HOME}/.gitleaks-bin" out="${HOME}/.gitleaks-bin/gitleaks"
  if [[ -f "${out}" && ! -L "${out}" && -x "${out}" ]]; then
    printf '%s\n' "${out}"; return 0
  fi
  local platform="" checksum="" cache_dir="" cached="" dl_tmp="" tar_src="" ver=""
  platform="$(resolve_platform)" || return 1
  checksum="$(gitleaks_sha256 "${platform}" || true)"
  [[ -n "${checksum}" ]] || { echo "::error::No gitleaks checksum for platform: ${platform}" >&2; return 1; }

  local cache_root="${_CLEAN_ROOM_HOME:-${HOME}}/.cache"
  cache_dir="${cache_root}/fullsend"
  cached="${cache_dir}/gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz"
  dl_tmp="$(mktemp "${TMPDIR:-/tmp}/gitleaks-tb.XXXXXX")" || return 1
  if [[ -f "${cached}" && ! -L "${cached}" ]] && cp -- "${cached}" "${dl_tmp}" 2>/dev/null && verify_checksum "${dl_tmp}" "${checksum}"; then
    tar_src="${dl_tmp}"
  else
    _gitleaks_download_tarball "${platform}" "${checksum}" "${dl_tmp}" || { rm -f "${dl_tmp}"; return 1; }
    tar_src="${dl_tmp}"
    if [[ ! -L "${cache_root}" && ! -L "${cache_dir}" ]] && mkdir -p "${cache_dir}" 2>/dev/null && [[ -d "${cache_dir}" && ! -L "${cache_dir}" ]]; then
      local _ctmp=""
      if _ctmp="$(mktemp "${cache_dir}/gitleaks.XXXXXX" 2>/dev/null)"; then
        { cp -- "${dl_tmp}" "${_ctmp}" 2>/dev/null && mv -f -- "${_ctmp}" "${cached}" 2>/dev/null; } || rm -f "${_ctmp}"
      fi
    fi
  fi

  { mkdir -p "${out_dir}" && chmod 700 "${out_dir}" 2>/dev/null; } || true
  if ! tar xzf "${tar_src}" -C "${out_dir}" gitleaks || [[ ! -f "${out}" || -L "${out}" || ! -x "${out}" ]]; then
    if [[ -n "${dl_tmp}" ]]; then rm -f "${dl_tmp}"; fi
    rm -f "${out}"
    echo "::error::Failed to extract gitleaks v${GITLEAKS_VERSION}" >&2
    return 1
  fi
  if [[ -n "${dl_tmp}" ]]; then rm -f "${dl_tmp}"; fi
  ver="$("${out}" version 2>/dev/null || true)"
  if [[ "${ver}" != "${GITLEAKS_VERSION}" ]]; then
    rm -f "${out}"
    echo "::error::Extracted gitleaks reports '${ver}', expected ${GITLEAKS_VERSION}" >&2
    return 1
  fi
  printf '%s\n' "${out}"
}

install_gitleaks() {
  local path_bin="" ver="" bin=""
  _GITLEAKS_TRUSTED_BIN=""
  path_bin="$(_gitleaks_trusted_path_bin || true)"
  if [[ -n "${path_bin}" ]] && ver="$("${path_bin}" version 2>/dev/null)" && [[ "${ver}" == "${GITLEAKS_VERSION}" ]]; then
    _GITLEAKS_TRUSTED_BIN="${path_bin}"
    GITLEAKS_BIN="${path_bin}"
    return 0
  fi
  echo "Installing gitleaks v${GITLEAKS_VERSION}..."
  bin="$(gitleaks_bin)" || return 1
  # shellcheck disable=SC2034
  GITLEAKS_BIN="${bin}"
}

_gitleaks_abs_source() {
  local s="$1" d=""
  if [[ "${s}" == /* ]]; then printf '%s' "${s}"; return 0; fi
  if [[ -d "${s}" ]]; then cd -- "${s}" 2>/dev/null && pwd -P; return; fi
  case "${s}" in */*) d="${s%/*}" ;; *) d="." ;; esac
  d="$(cd -- "${d}" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s' "${d%/}" "${s##*/}"
}

_gitleaks_has_ctrl() {
  if declare -F _cr_has_ctrl >/dev/null 2>&1; then _cr_has_ctrl "$1"; return; fi
  [[ "$1" == *[[:cntrl:]]* ]]
}

# Look up a path in a git commit tree from the repository root. Prints the blob
# OID and returns 0 when the entry exists and is a regular blob (100644 or
# 100755); returns 2 when the entry is absent; returns 1 when the entry exists
# with any non-regular mode (symlink, tree, gitlink); returns 3 when git ls-tree
# itself fails.
_gitleaks_target_blob() {
  local repo="$1" sha="$2" path="$3" rec="" extra="" mode="" type="" oid="" found=""
  local _ls_tmp=""
  _ls_tmp="$(mktemp "${TMPDIR:-/tmp}/gl-ls.XXXXXX")" || return 3
  if ! git -C "${repo}" --literal-pathspecs ls-tree --full-tree -z "${sha}" -- "${path}" > "${_ls_tmp}" 2>/dev/null; then
    rm -f "${_ls_tmp}"; return 3
  fi
  if ! IFS= read -r -d '' rec < "${_ls_tmp}"; then
    rm -f "${_ls_tmp}"; return 2
  fi
  if IFS= read -r -d '' _ && IFS= read -r -d '' extra; then
    :
  fi < "${_ls_tmp}"
  rm -f "${_ls_tmp}"
  [[ -z "${extra}" ]] || return 1
  found="${rec#*$'\t'}"
  [[ "${found}" == "${path}" ]] || return 1
  read -r mode type oid <<< "${rec%%$'\t'*}"
  [[ "${type}" == "blob" && ( "${mode}" == "100644" || "${mode}" == "100755" ) ]] || return 1
  printf '%s\n' "${oid}"
}

_gitleaks_extract_extend_paths() {
  local cfg="$1" line="" val=""
  local dq_re='^[[:space:]]*path[[:space:]]*=[[:space:]]*"([^"]*)"'
  local sq_re="^[[:space:]]*path[[:space:]]*=[[:space:]]*'([^']*)'"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    if [[ "${line}" =~ ${dq_re} ]]; then
      val="${BASH_REMATCH[1]}"
      [[ -n "${val}" ]] && printf '%s\n' "${val}"
    elif [[ "${line}" =~ ${sq_re} ]]; then
      val="${BASH_REMATCH[1]}"
      [[ -n "${val}" ]] && printf '%s\n' "${val}"
    fi
  done < "${cfg}"
}

_gitleaks_valid_extend_path() {
  local p="$1"
  [[ -n "${p}" && "${p}" != /* ]] || return 1
  _gitleaks_has_ctrl "${p}" && return 1
  case "/${p}/" in */../*) return 1 ;; esac
  return 0
}

_gitleaks_stage_extend_blob() {
  local repo="$1" sha="$2" rel="$3" ext_dir="$4" oid=""
  while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
  _gitleaks_valid_extend_path "${rel}" || return 1
  oid="$(_gitleaks_target_blob "${repo}" "${sha}" "${rel}")" || return 1
  if [[ "${rel}" == */* ]]; then
    mkdir -p -- "${ext_dir}/${rel%/*}" || return 1
  fi
  git -C "${repo}" cat-file blob "${oid}" > "${ext_dir}/${rel}" || return 1
}

gitleaks() {
  local bin="" wd="" run_wd="" has_cfg=0 has_ign=0 i=0 rc=0 src=""
  bin="$(gitleaks_bin)" || return 1
  if [[ "${1:-}" == "version" ]]; then "${bin}" "$@"; return; fi
  local -a args=("$@")
  for (( i = 0; i < ${#args[@]}; i++ )); do
    case "${args[i]}" in
      --config|-c|--config=*) has_cfg=1 ;;
      --gitleaks-ignore-path|--gitleaks-ignore-path=*) has_ign=1 ;;
      --source)
        if (( i + 1 < ${#args[@]} )) && src="$(_gitleaks_abs_source "${args[i+1]}")"; then args[i+1]="${src}"; fi ;;
      --source=*)
        if src="$(_gitleaks_abs_source "${args[i]#--source=}")"; then args[i]="--source=${src}"; fi ;;
    esac
  done
  wd="$(mktemp -d "${TMPDIR:-/tmp}/gl-wd.XXXXXX")" || return 1
  if (( ! has_cfg )); then printf '[extend]\nuseDefault = true\n' > "${wd}/default.toml"; args+=(--config "${wd}/default.toml"); fi
  if (( ! has_ign )); then : > "${wd}/empty.ignore"; args+=(--gitleaks-ignore-path "${wd}/empty.ignore"); fi
  run_wd="${_GITLEAKS_WORKDIR:-${wd}}"
  ( cd "${run_wd}" && "${bin}" "${args[@]}" ) || rc=$?
  rm -rf "${wd}"
  return "${rc}"
}

gitleaks_code_scan() {
  local cd_tmp="" ext_dir="" repo="${_GITLEAKS_POLICY_REPO:-.}" i=0 rc=0
  local cfg_oid="" cfg_rc=0 ign_oid="" ign_rc=0 rel="" l1=""
  local -a args=("$@") extra=() l1_files=()
  if [[ -z "${_GITLEAKS_POLICY_REPO:-}" ]]; then
    for (( i = 0; i < ${#args[@]}; i++ )); do
      case "${args[i]}" in
        --source) if (( i + 1 < ${#args[@]} )); then repo="${args[i+1]}"; fi ;;
        --source=*) repo="${args[i]#--source=}" ;;
      esac
    done
  fi
  if [[ "${TRUSTED_TARGET_SHA:-}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    cd_tmp="$(mktemp -d "${TMPDIR:-/tmp}/gl-cfg.XXXXXX")" || return 1
    ext_dir="${cd_tmp}/wd"
    mkdir -p "${ext_dir}" || { rm -rf "${cd_tmp}"; return 1; }
    cfg_oid="$(_gitleaks_target_blob "${repo}" "${TRUSTED_TARGET_SHA}" ".gitleaks.toml")" || cfg_rc=$?
    if (( cfg_rc == 0 )); then
      if ! git -C "${repo}" cat-file blob "${cfg_oid}" > "${cd_tmp}/repo.toml"; then
        rm -rf "${cd_tmp}"; return 1
      fi
      extra+=(--config "${cd_tmp}/repo.toml")
      while IFS= read -r rel; do
        while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
        if _gitleaks_stage_extend_blob "${repo}" "${TRUSTED_TARGET_SHA}" "${rel}" "${ext_dir}"; then
          l1_files+=("${rel}")
        fi
      done < <(_gitleaks_extract_extend_paths "${cd_tmp}/repo.toml")
      for l1 in ${l1_files[@]+"${l1_files[@]}"}; do
        while IFS= read -r rel; do
          while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
          if [[ ! -e "${ext_dir}/${rel}" ]]; then
            _gitleaks_stage_extend_blob "${repo}" "${TRUSTED_TARGET_SHA}" "${rel}" "${ext_dir}" || true
          fi
        done < <(_gitleaks_extract_extend_paths "${ext_dir}/${l1}")
      done
    elif (( cfg_rc == 3 )); then
      printf 'could not read .gitleaks.toml from the target branch commit\n' >&2
      rm -rf "${cd_tmp}"; return 1
    elif (( cfg_rc != 2 )); then
      printf '.gitleaks.toml must be a regular file on the target branch; replace a symlink with the file itself\n' >&2
      rm -rf "${cd_tmp}"; return 1
    fi
    ign_oid="$(_gitleaks_target_blob "${repo}" "${TRUSTED_TARGET_SHA}" ".gitleaksignore")" || ign_rc=$?
    if (( ign_rc == 0 )); then
      if ! git -C "${repo}" cat-file blob "${ign_oid}" > "${cd_tmp}/repo.ignore"; then
        rm -rf "${cd_tmp}"; return 1
      fi
      extra+=(--gitleaks-ignore-path "${cd_tmp}/repo.ignore")
    elif (( ign_rc == 3 )); then
      printf 'could not read .gitleaksignore from the target branch commit\n' >&2
      rm -rf "${cd_tmp}"; return 1
    elif (( ign_rc != 2 )); then
      printf '.gitleaksignore must be a regular file on the target branch; replace a symlink with the file itself\n' >&2
      rm -rf "${cd_tmp}"; return 1
    fi
  fi
  _GITLEAKS_WORKDIR="${ext_dir}" gitleaks "$@" ${extra[@]+"${extra[@]}"} || rc=$?
  if [[ -n "${cd_tmp}" ]]; then rm -rf "${cd_tmp}"; fi
  return "${rc}"
}

gitleaks_range_scan() {
  local log_opts="$1" repo="${2:-.}" repo_abs="" scan_src="" out="" rc=0
  local -a opt_arr=()
  repo_abs="$(cd -- "${repo}" 2>/dev/null && pwd -P)" || return 1
  read -r -a opt_arr <<< "${log_opts}"
  if ! git -C "${repo_abs}" log -p --text ${opt_arr[@]+"${opt_arr[@]}"} >/dev/null 2>&1; then
    echo "::error::gitleaks_range_scan: git log failed for ${log_opts}" >&2
    return 1
  fi
  scan_src="$(mktemp -d "${TMPDIR:-/tmp}/gl-src.XXXXXX")" || return 1
  printf 'gitdir: %s/.git\n' "${repo_abs}" > "${scan_src}/.git"
  out="$(
    c="${GIT_CONFIG_COUNT:-0}"; [[ "${c}" =~ ^[0-9]+$ ]] || c=0
    export "GIT_CONFIG_KEY_${c}=safe.directory" "GIT_CONFIG_VALUE_${c}=${scan_src}"
    export "GIT_CONFIG_KEY_$((c + 1))=safe.directory" "GIT_CONFIG_VALUE_$((c + 1))=${repo_abs}/.git"
    export "GIT_CONFIG_COUNT=$((c + 2))"
    _GITLEAKS_POLICY_REPO="${repo_abs}" \
      gitleaks_code_scan detect --source "${scan_src}" --log-opts="--text ${log_opts}" --redact 2>&1
  )" || rc=$?
  rm -rf "${scan_src}"
  if [[ -n "${out}" ]]; then printf '%s\n' "${out}"; fi
  if (( rc != 0 )) || [[ "${out}" == *"stderr is not empty"* ]]; then return 1; fi
  return 0
}

# Scan optional public text with built-in rules, not repository policy.
# Uses gitleaks() (private working directory, explicit default config and
# empty ignore path) and discards both streams so errors never echo input.
# Return 0 for clean text, 2 for findings, other nonzero for scan/setup errors.
scan_public_text() {
  local scan_dir="" rc=0
  scan_dir="$(mktemp -d "${TMPDIR:-/tmp}/pub-scan.XXXXXX")" || return 1
  printf '%s\n' "$1" > "${scan_dir}/text" || { rm -rf "${scan_dir}"; return 1; }
  gitleaks detect --source "${scan_dir}/text" --no-git --redact --exit-code 2 \
    --ignore-gitleaks-allow >/dev/null 2>&1 || rc=$?
  rm -rf "${scan_dir}"
  return "${rc}"
}
# END bundled: lib/gitleaks-install.lib.sh
# shellcheck source=lib/recovery-patch.lib.sh
# BEGIN bundled: lib/recovery-patch.lib.sh
# recovery-patch.lib.sh — Preserve agent work as a recovery patch when a
# post-script fails before the branch reaches the remote.
#
# Source from post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR_POST}/lib/recovery-patch.lib.sh"
#
# Provides the snapshot, secret scan, safe write and README logic shared by
# both post-scripts, plus the helpers it needs (trusted_git,
# is_agent_artifact_path, scan_public_text). Each caller keeps its own
# post_failure_capture_recovery hook: it decides when recovery applies and
# which commit is the trusted baseline, then calls recovery_capture.
#
# Requires RUN_DIR (the run output directory) and a cwd inside the
# extracted repo, with git_graph_policy_init already applied.

# shellcheck shell=bash

[[ -n "${RECOVERY_PATCH_SH_LOADED:-}" ]] && return 0
RECOVERY_PATCH_SH_LOADED=1

# shellcheck source=post-failure-report.lib.sh
# (already bundled: lib/post-failure-report.lib.sh)
# shellcheck source=gitleaks-install.lib.sh
# (already bundled: lib/gitleaks-install.lib.sh)

# Agent working directories are never agent work.
# .fullsend-cache/ is fullsend's own fetch cache (e.g.
# .fullsend/.fullsend-cache/), written by `fullsend run`, not agent work.
AGENT_ARTIFACT_PATTERNS=".agentready/ .fullsend-workspace/ .fullsend-cache/"

is_agent_artifact_path() {
  local file="$1"
  local pattern dir
  for pattern in ${AGENT_ARTIFACT_PATTERNS}; do
    dir="${pattern%/}"
    case "${file}" in
      "${dir}"/*|"${dir}") return 0 ;;
      */"${dir}"/*|*/"${dir}") return 0 ;;
    esac
  done
  return 1
}

# Run pinned git for recovery snapshots: git_sanitize already stripped repo
# filter drivers and the exported pins disable hooks and fsmonitor. Empty the
# LFS filter only when no trusted git-lfs is available; with a trusted git-lfs
# the exported pins already route LFS through it.
trusted_git() {
  local -a cfg=(-c status.showUntrackedFiles=all)
  if ! { declare -F trusted_tool_path >/dev/null 2>&1 && trusted_tool_path git-lfs >/dev/null 2>&1; }; then
    cfg+=(-c filter.lfs.clean= -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false)
  fi
  git "${cfg[@]}" "$@"
}

_REC_INIT_RUN_DIR="" _REC_PRE_DIR=0 _REC_PRE_DIR_LINK=0 _REC_PRE_PATCH=0 _REC_PRE_README=0 _REC_WRITTEN=0

recovery_init_run_dir() {
  _REC_INIT_RUN_DIR="${RUN_DIR:-}"
  _REC_PRE_DIR=0 _REC_PRE_DIR_LINK=0 _REC_PRE_PATCH=0 _REC_PRE_README=0 _REC_WRITTEN=0
  [[ -n "${_REC_INIT_RUN_DIR}" ]] || return 0
  local rec_dir="${_REC_INIT_RUN_DIR%/}/recovery"
  if [[ -L "${rec_dir}" ]]; then
    _REC_PRE_DIR=1 _REC_PRE_DIR_LINK=1
    return 0
  fi
  if [[ -e "${rec_dir}" ]]; then _REC_PRE_DIR=1; fi
  if [[ -e "${rec_dir}/agent-work.patch" || -L "${rec_dir}/agent-work.patch" ]]; then
    _REC_PRE_PATCH=1
  fi
  if [[ -e "${rec_dir}/README.md" || -L "${rec_dir}/README.md" ]]; then
    _REC_PRE_README=1
  fi
}

recovery_cleanup_unwritten() {
  [[ -n "${_REC_INIT_RUN_DIR}" && "${_REC_WRITTEN}" -eq 0 ]] || return 0
  [[ ! -L "${_REC_INIT_RUN_DIR}" ]] || return 0
  local real_run="" rec_dir="${_REC_INIT_RUN_DIR%/}/recovery" real_rec=""
  real_run="$(cd -P -- "${_REC_INIT_RUN_DIR}" 2>/dev/null && pwd -P)" || return 0
  [[ "${real_run}" == "${_REC_INIT_RUN_DIR}" ]] || return 0
  if [[ -L "${rec_dir}" ]]; then
    if (( ! _REC_PRE_DIR_LINK )); then rm -f -- "${rec_dir}" 2>/dev/null || true; fi
    return 0
  fi
  [[ -d "${rec_dir}" ]] || return 0
  real_rec="$(cd -P -- "${rec_dir}" 2>/dev/null && pwd -P)" || return 0
  [[ "${real_rec}" == "${real_run%/}/recovery" ]] || return 0
  local rm_patch=0 rm_readme=0
  if (( ! _REC_PRE_PATCH )) && [[ -e "${rec_dir}/agent-work.patch" || -L "${rec_dir}/agent-work.patch" ]]; then
    rm_patch=1
  fi
  if (( ! _REC_PRE_README )) && [[ -e "${rec_dir}/README.md" || -L "${rec_dir}/README.md" ]]; then
    rm_readme=1
  fi
  (( rm_patch || rm_readme )) || return 0
  chmod u+rwx -- "${rec_dir}" 2>/dev/null || true
  if (( rm_patch )); then
    if [[ -d "${rec_dir}/agent-work.patch" && ! -L "${rec_dir}/agent-work.patch" ]]; then
      find "${rec_dir}/agent-work.patch" -type d -exec chmod u+rwx -- {} + 2>/dev/null || true
    fi
    rm -rf -- "${rec_dir}/agent-work.patch" 2>/dev/null || true
  fi
  if (( rm_readme )); then
    if [[ -d "${rec_dir}/README.md" && ! -L "${rec_dir}/README.md" ]]; then
      find "${rec_dir}/README.md" -type d -exec chmod u+rwx -- {} + 2>/dev/null || true
    fi
    rm -rf -- "${rec_dir}/README.md" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# Recovery patch (failure path)
#
# Until the branch reaches the remote, the agent's work exists only in the
# extracted repo, which is discarded with the runner. On failure, snapshot
# it — commits, staged, modified and untracked files (minus agent working
# directories) before any pre-commit hook runs, or committed HEAD only once
# a hook has run — as a binary-safe patch against the caller's baseline,
# written to ${RUN_DIR}/recovery/. RUN_DIR is inside the run output
# directory, which the workflow uploads as an artifact only when
# artifacts.content is all (metadata and none exclude it). The patch is
# secret-scanned first; when the scan does not pass, or the failure itself
# was a secret-scan block, the patch is withheld and only the changed paths
# are reported.
#
# Callers' post_failure_capture_recovery hooks run under `|| true`, so set -e
# is not in effect here and every step checks its own status. These helpers
# set POST_FAILURE_RECOVERY_NOTE and, when the patch was written,
# POST_FAILURE_RECOVERY_PATCH.
# ---------------------------------------------------------------------------
recovery_unavailable() {
  gha_echo warning "Recovery patch not saved: $1"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** not saved — $1. The extracted repo is discarded with the runner."
}

# Indent a path list as a Markdown code block, capped at
# POST_FAILURE_DETAIL_MAX_LINES entries.
recovery_path_block() {
  local paths max total
  paths="$(sanitize_failure_detail "$1" 0)"
  total="$(printf '%s\n' "${paths}" | wc -l | tr -d ' ')"
  max="${POST_FAILURE_DETAIL_MAX_LINES}"
  if [ "${max}" -le 0 ]; then
    max="${total}"
  fi
  printf '%s\n' "${paths}" | head -n "${max}" | sed 's/^/    /'
  if [ "${total}" -gt "${max}" ]; then
    printf '    ... %s more not shown\n' "$((total - max))"
  fi
}

# Copy the patch and README into <out_dir> (${RUN_DIR}/recovery) without
# following repository-controlled symlinks. RUN_DIR can sit inside the
# extracted repo (REPO_DIR=. or ..), so the agent's tree may carry a
# `recovery` symlink, or symlinked agent-work.patch / README.md entries
# inside a real recovery directory, that would redirect these writes outside
# the run output. Refuse a symlinked or escaping directory, and unlink any
# existing destination (rm removes a symlink itself, never its target)
# before copying to a path that is confirmed to be free.
recovery_install_files() {
  local out_dir="$1" patch="$2" readme="$3"
  local real_run real_out name
  [ ! -L "${RUN_DIR}" ] || return 1
  real_run="$(cd -P -- "${RUN_DIR}" 2>/dev/null && pwd -P)" || return 1
  [ "${real_run}" = "${RUN_DIR}" ] || return 1
  [ ! -L "${out_dir}" ] || return 1
  mkdir -p -- "${out_dir}" || return 1
  [ ! -L "${out_dir}" ] || return 1
  real_out="$(cd -P -- "${out_dir}" 2>/dev/null && pwd -P)" || return 1
  [ "${real_out}" = "${real_run%/}/recovery" ] || return 1
  for name in agent-work.patch README.md; do
    rm -f -- "${out_dir}/${name}" 2>/dev/null || true
    if [ -e "${out_dir}/${name}" ] || [ -L "${out_dir}/${name}" ]; then
      return 1
    fi
  done
  cp -- "${patch}" "${out_dir}/agent-work.patch" || return 1
  cp -- "${readme}" "${out_dir}/README.md" || return 1
  _REC_WRITTEN=1
}

# Usage: recovery_snapshot <category> <base> <work_dir> <kind> <ref>
#   kind — code | fix (which post-script failed)
#   ref  — the work item key (code) or pull request number (fix)
recovery_snapshot() {
  local category="$1" base="$2" work_dir="$3" kind="$4" ref="$5"
  local index="${work_dir}/index" patch="${work_dir}/agent-work.patch"
  local path tree rc artifacts=()

  local subject recover_branch finish manual_publish
  if [ "${kind}" = "fix" ]; then
    subject="pull request #${ref}"
    recover_branch="recover-fix-${ref}"
    finish="Then push the commit to the pull request's branch."
    manual_publish="Apply the patch and push it to the pull request manually"
  else
    subject="work item ${ref}"
    recover_branch="recover-${ref}"
    finish="Then push the branch and open a pull request."
    manual_publish="Apply the patch and open the pull request manually"
  fi

  # After a gate has run (GATE_RAN=1), snapshot HEAD only so the patch holds
  # solely what the push would have sent (never hook worktree or index edits).
  # Before any gate ran (GATE_RAN=0), keep uncommitted and untracked work.
  if [ "${GATE_RAN:-0}" = "1" ]; then
    if ! GIT_INDEX_FILE="${index}" trusted_git read-tree HEAD >/dev/null 2>&1; then
      recovery_unavailable "git could not snapshot the working tree"
      return 0
    fi
  else
    local real_index
    real_index="$(trusted_git rev-parse --git-path index 2>/dev/null)" || real_index=""
    if [ -z "${real_index}" ] || [ ! -f "${real_index}" ] || [ -L "${real_index}" ] || ! cp "${real_index}" "${index}" 2>/dev/null; then
      rm -f "${index}"
      if ! GIT_INDEX_FILE="${index}" trusted_git read-tree HEAD >/dev/null 2>&1; then
        recovery_unavailable "git could not snapshot the working tree"
        return 0
      fi
    fi
    if ! GIT_INDEX_FILE="${index}" trusted_git add -A -- . >/dev/null 2>&1; then
      recovery_unavailable "git could not snapshot the working tree"
      return 0
    fi
  fi
  while IFS= read -r -d '' path; do
    if is_agent_artifact_path "${path}"; then
      artifacts+=("${path}")
    fi
  done < <(GIT_INDEX_FILE="${index}" trusted_git diff-index --cached --name-only -z "${base}" 2>/dev/null)
  if [ "${#artifacts[@]}" -gt 0 ] \
     && ! GIT_INDEX_FILE="${index}" GIT_LITERAL_PATHSPECS=1 trusted_git rm --cached -r -q \
       --ignore-unmatch -- "${artifacts[@]}" >/dev/null 2>&1; then
    recovery_unavailable "git could not exclude agent working directories"
    return 0
  fi
  if ! tree="$(GIT_INDEX_FILE="${index}" trusted_git write-tree 2>/dev/null)"; then
    recovery_unavailable "git could not snapshot the working tree"
    return 0
  fi

  rc=0
  git diff-tree --quiet "${base}" "${tree}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    echo "No agent changes relative to ${base} — no recovery patch needed"
    return 0
  fi
  if [ "${rc}" -ne 1 ] \
     || ! git diff-tree -r -p --binary --full-index --src-prefix=a/ --dst-prefix=b/ \
       "${base}" "${tree}" > "${patch}" 2>/dev/null; then
    recovery_unavailable "git could not write the patch"
    return 0
  fi

  local changed untracked="" line
  changed="$(git diff-tree -r --name-status "${base}" "${tree}")"
  if [ "${GATE_RAN:-0}" != "1" ]; then
    while IFS= read -r line; do
      [ -z "${line}" ] && continue
      path="${line#\"}"
      path="${path%\"}"
      is_agent_artifact_path "${path}" && continue
      untracked="${untracked}${untracked:+$'\n'}${line}"
    done < <(trusted_git ls-files --others --exclude-standard 2>/dev/null)
  fi

  # Paths reach the public comment, log and README even when the patch is
  # withheld, and sanitize_failure_detail only redacts forge tokens. Scan the
  # joined path text with the same built-in rules and fall back to counts
  # only when it has a finding or the scan cannot run.
  local paths_listed=true paths_scan_rc=0
  if ! install_gitleaks; then
    paths_listed=false
  else
    scan_public_text "${changed}${untracked:+$'\n'}${untracked}" || paths_scan_rc=$?
    [ "${paths_scan_rc}" -eq 0 ] || paths_listed=false
  fi

  local paths_block untracked_block="" changed_list untracked_list=""
  if [ "${paths_listed}" = "true" ]; then
    changed_list="$(recovery_path_block "${changed}")"
    [ -z "${untracked}" ] || untracked_list="$(recovery_path_block "${untracked}")"
  else
    changed_list="    (path list omitted: it could not be confirmed free of secrets)"
    untracked_list="${changed_list}"
  fi
  paths_block="**Starting commit:** \`${base}\`

**Changed paths ($(printf '%s\n' "${changed}" | wc -l | tr -d ' ')):**

${changed_list}"
  if [ -n "${untracked}" ]; then
    untracked_block="

**Untracked files included ($(printf '%s\n' "${untracked}" | wc -l | tr -d ' ')):**

${untracked_list}"
  fi

  # The patch encodes binary payloads (NUL-containing files, or files the
  # tree's attributes mark -diff) as compressed base85, which the text scan
  # cannot see through. Withhold the patch rather than risk shipping an
  # unscanned credential in the uploaded artifact. numstat reports "-" for
  # both counts on binary files. A binary deletion also encodes the old blob.
  local withheld="" scan_rc=0 patch_text="" numstat_out numstat_added numstat_deleted has_binary=false
  if ! numstat_out="$(git diff-tree -r --numstat "${base}" "${tree}" 2>/dev/null)"; then
    withheld="the patch could not be checked for binary content"
  else
    while IFS=$'\t' read -r numstat_added numstat_deleted _; do
      if [ "${numstat_added}" = "-" ] && [ "${numstat_deleted}" = "-" ]; then
        has_binary=true
      fi
    done <<< "${numstat_out}"
  fi
  if [ -n "${withheld}" ]; then
    :
  elif [ "${category}" = "secret-scan" ]; then
    withheld="the secret scan blocked the push"
  elif [ "${has_binary}" = "true" ]; then
    withheld="they include binary files that the secret scan cannot inspect"
  elif ! install_gitleaks; then
    withheld="the secret scan could not run"
  else
    # Read the patch explicitly: a failed read must not hand the scanner
    # empty or partial text while the original patch is still saved.
    if ! patch_text="$(cat -- "${patch}")"; then
      withheld="the patch could not be read for the secret scan"
    else
      scan_public_text "${patch_text}" || scan_rc=$?
      if [ "${scan_rc}" -eq 2 ]; then
        withheld="the secret scan found a possible secret in them"
      elif [ "${scan_rc}" -ne 0 ]; then
        withheld="the secret scan could not complete"
      fi
    fi
    patch_text=""
  fi
  local committed_only_note=""
  if [ "${GATE_RAN:-0}" = "1" ]; then
    committed_only_note="

Only committed work is included: the pre-commit hooks had already run."
  fi

  if [ -n "${withheld}" ]; then
    gha_echo warning "Recovery patch withheld: ${withheld}"
    POST_FAILURE_RECOVERY_NOTE="**Recovered work withheld:** the branch was not pushed, and the agent's changes were not saved as a patch because ${withheld}.${committed_only_note}

${paths_block}${untracked_block}"
    return 0
  fi

  local out_dir="${RUN_DIR}/recovery"
  local apply_steps="    git checkout -b ${recover_branch} ${base}
    git apply --index agent-work.patch
    git commit"
  if ! cat > "${work_dir}/README.md" <<EOF
# Recovered agent work

The post-${kind} step failed before the branch was pushed
($(post_failure_category_label "${category}"), category \`${category}\`).
This patch holds the agent's changes for ${subject}.${committed_only_note}

${paths_block}${untracked_block}

To apply the patch from a clone of the repository:

${apply_steps}

${finish}
EOF
  then
    recovery_unavailable "the recovery files could not be written"
    return 0
  fi
  if ! recovery_install_files "${out_dir}" "${patch}" "${work_dir}/README.md"; then
    recovery_unavailable "the recovery files could not be written safely"
    return 0
  fi

  local workflow_note=""
  if [ "${category}" = "push-workflow-permission" ]; then
    workflow_note="

**Workflow files:** the agent's app cannot push changes to \`.github/workflows/\`. ${manual_publish}, or remove the workflow changes before retrying."
  fi

  POST_FAILURE_RECOVERY_PATCH="${out_dir}/agent-work.patch"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** the branch was not pushed, so the agent's changes were saved as \`${RUN_DIR##*/}/recovery/agent-work.patch\` in the run output directory.${committed_only_note}

**Availability:** the patch can be downloaded from the workflow run's artifacts only when the artifact policy uploads the full run output (\`artifacts.content: all\`). With \`artifacts.content: metadata\` or \`none\` the patch is saved on the runner but not uploaded, and it is discarded with the runner.

${paths_block}${untracked_block}

To apply the patch from a clone of this repository:

${apply_steps}

${finish}${workflow_note}"
  gha_echo notice "Recovery patch saved to ${POST_FAILURE_RECOVERY_PATCH}"
}

# Snapshot the agent's work against a baseline the caller has verified.
# Usage: recovery_capture <category> <base> <kind> <ref>
recovery_capture() {
  local category="$1" base="$2" kind="$3" ref="$4" work_dir
  if ! work_dir="$(mktemp -d)"; then
    recovery_unavailable "a temporary directory could not be created"
    return 0
  fi
  # The snapshot handles unscanned patch contents and paths. Keep
  # them out of the shell trace even when the scanner rejects the patch.
  local restore_trace=false
  [[ $- == *x* ]] && restore_trace=true
  set +x
  recovery_snapshot "${category}" "${base}" "${work_dir}" "${kind}" "${ref}"
  if [ "${restore_trace}" = true ] && (( ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
  rm -rf "${work_dir}"
  if [ -n "${POST_FAILURE_RECOVERY_NOTE}" ]; then
    print_sanitized_gha_log "${POST_FAILURE_RECOVERY_NOTE}"
  fi
}
# END bundled: lib/recovery-patch.lib.sh
# shellcheck source=lib/gitleaks-scan.lib.sh
# BEGIN bundled: lib/gitleaks-scan.lib.sh
# shellcheck shell=bash
# gitleaks-scan.lib.sh — secret scans of commits, patches and text with a
# fixed git and gitleaks configuration.
#
# What a scan does:
#   - Resolves every revision to an object id in the downloaded repository,
#     with the object-graph policy of git-graph-policy.lib.sh, before the
#     scan starts.
#   - Runs git in a runner-owned scratch repository that reads the
#     downloaded repository's objects. The scratch repository has its own
#     minimal config and no hooks, refs, attributes or replace refs.
#   - Reads the scan configuration (.gitleaks.toml, .gitleaksignore and the
#     files they load with `[extend] path`) only from the trusted target
#     commit. The commit, each tree on the path and each blob are re-hashed
#     after reading. Without a trusted commit the default rules apply.
#   - Runs the verified gitleaks binary (gitleaks_bin) from a runner-owned
#     directory, with explicit --config and --gitleaks-ignore-path, an empty
#     runner-owned --source, and --ignore-gitleaks-allow, so inline
#     `gitleaks:allow` comments are ignored.
#   - Fails closed. The scan fails when gitleaks' scanned-commit count
#     differs from the number of commits it should have read, when git
#     writes anything to stderr other than the allowed notices, or when a
#     changed path ends in a backslash.
#   - Scans the content merge commits introduce separately
#     (gitleaks_scan_merges), since `git log -p` prints no patch for a merge.
#
# Rules for maintainers:
#   - Every git command a scan runs goes through the scratch repository
#     (_gls_git inside this file, gitleaks_scan_git for callers). Do not run
#     git in the checkout for a scan.
#   - Resolve revisions to object ids before the scan, and pass them by id.
#   - Read scan configuration only from the trusted target commit, and
#     re-hash each object on its path.
#   - Always pass explicit --config and --gitleaks-ignore-path, and run
#     gitleaks from the runner-owned directory with the empty --source.
#   - Keep the fixed git options in GITLEAKS_SCAN_GIT_LOG_OPTS (history
#     scans) and GITLEAKS_SCAN_GIT_DIFF_OPTS (patches for
#     gitleaks_scan_stdin). Command-line options take precedence over every
#     git config level.
#   - Keep the fail-closed checks. gitleaks can exit 0 after an incomplete
#     read, so its exit code alone does not show that every commit was read.
#
# Requires: gitleaks-install.lib.sh sourced first (gitleaks_bin and the
# `[extend] path` helpers). Every caller already sources it.
#
# Provides:
#   gitleaks_scan_history <trusted_ref> <log_opts>
#       History scan of the repository in the current directory. log_opts is
#       the revision range as given to `gitleaks --log-opts` (words separated
#       by single spaces, e.g. "BASE..HEAD ^SHA"). Fails when a path in the
#       range ends in a backslash, or when gitleaks' scanned-commit count
#       differs from the number of commits it should have read.
#   gitleaks_scan_merges <trusted_ref> <diff_base> <log_opts>
#       Scans what the merge commits in the range introduce (their combined
#       diffs) and, when the range has a merge, everything HEAD adds over
#       diff_base. Only added lines are scanned.
#   gitleaks_scan_stdin <trusted_ref>
#       `gitleaks detect --pipe` of stdin with the same rules.
#   gitleaks_scan_git <git args...>
#       A read-only git command (show, diff) through a scratch repository,
#       for patches a caller filters before gitleaks_scan_stdin.
#   gitleaks_scan_files <dir>
#       `gitleaks detect --no-git` of a runner-owned directory with the
#       default rules and no ignore list.
#   patch_added_lines
#       Filter: a git patch on stdin to the content of its added lines.
# Each scan prints gitleaks' output (stdout and stderr) and returns non-zero
# on findings, an incomplete scan or a setup error. trusted_ref may be empty
# to use the default rules.

[[ -n "${GITLEAKS_SCAN_SH_LOADED:-}" ]] && return 0
GITLEAKS_SCAN_SH_LOADED=1

# Prepended to every history scan's --log-opts (gitleaks itself adds
# `log -p -U0`). Values must not contain spaces: gitleaks splits on them.
# Signature verification is not needed for scanning.
# shellcheck disable=SC2034
GITLEAKS_SCAN_GIT_LOG_OPTS="--no-color --no-ext-diff --no-textconv --text --root --pretty=medium --date=default --no-show-signature --encoding=UTF-8"

# Fixed options for the `git show` / `git diff` patches fed to
# gitleaks_scan_stdin.
# shellcheck disable=SC2034
GITLEAKS_SCAN_GIT_DIFF_OPTS=(--no-color --no-ext-diff --no-textconv --text)

# patch_added_lines — reads a git patch on stdin and prints only the content
# of its added lines, with the diff prefix stripped (issue #1801).
# `gitleaks detect --pipe` scans its input as plain text, so feeding it a
# raw patch also flags unchanged context and deleted lines. Handles plain
# diffs (`@@`, one prefix column) and combined `--cc` diffs (`@@@...`, one
# prefix column per parent): a line is added when any column is '+'.
# Everything outside a hunk (commit header, `diff`/`index`/`---`/`+++`
# lines) is dropped. `\ No newline at end of file` markers and empty lines
# (an empty context line under `diff.suppressBlankEmpty`) stay in the hunk,
# so a later added line in the same hunk is still printed. Callers must
# generate the patch with GITLEAKS_SCAN_GIT_DIFF_OPTS so its format does not
# depend on repository git config.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
patch_added_lines() {
  awk '
    /^@@+ / {
      match($0, /^@+/)
      cols = RLENGTH - 1
      in_hunk = 1
      next
    }
    in_hunk && ($0 == "" || /^\\/) { next }
    in_hunk {
      prefix = substr($0, 1, cols)
      if (length($0) >= cols && prefix ~ /^[ +-]+$/) {
        if (index(prefix, "+") > 0) print substr($0, cols + 1)
        next
      }
      in_hunk = 0
    }
  '
}

# Every git command below runs against a runner-owned scratch repository:
# a bare GIT_DIR under the scan's temporary directory whose only link to the
# downloaded repository is objects/info/alternates (its object directory).
# The scratch repository has its own minimal config, no hooks, refs,
# info/attributes or replace refs, so `git log -p`, gitleaks' git child and
# the policy reads use only that config. Revisions
# are first resolved to object ids in the downloaded repository, with the
# object-graph policy of git-graph-policy.lib.sh applied, and passed by id.
# The downloaded repository's own objects/info/alternates is followed as
# well (git reads alternates transitively); those are object sources only.
# A shallow checkout keeps the boundary it already had: the scratch
# repository gets a shallow file rebuilt from the original's commit ids,
# keeping only commits whose parents are all absent, so the scan covers all
# history the downloaded repository holds.
# Revisions are resolved with the caller's environment and working
# directory: callers run in the downloaded repository's top level and pass
# no GIT_DIR of their own, so resolution reads that repository.
#
# Any git command here that writes to stderr, other than the allowed notices
# below, fails the scan: gitleaks 8.30.1 logs its git child's stderr and
# continues, so its result alone does not show that the read was complete.

# _gitleaks_scan_cleanup — EXIT trap of each scan subshell.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
_gitleaks_scan_cleanup() {
  [ -n "${_GLS_WORK:-}" ] && rm -rf "${_GLS_WORK}"
  return 0
}

# _gitleaks_scan_begin — create the scan's temporary directory in _GLS_WORK
# and install the cleanup traps. Call first in each scan subshell.
_gitleaks_scan_begin() {
  _GLS_WORK="$(mktemp -d)" || return 1
  trap _gitleaks_scan_cleanup EXIT
  trap 'exit 1' INT TERM HUP
}

# Whole stderr lines git may print during a successful log or diff (C
# locale): the rename-detection limit warnings of diff.c and the automatic
# housekeeping notices of builtin/gc.c.
_GLS_GIT_NOTICES='warning: exhaustive rename detection was skipped due to too many files\.'
_GLS_GIT_NOTICES+='|warning: inexact rename detection was skipped due to too many files\.'
_GLS_GIT_NOTICES+='|warning: only found copies from modified paths due to too many files\.'
_GLS_GIT_NOTICES+='|warning: you may want to set your diff\.renameLimit variable to at least [0-9]+ and retry the command\.'
_GLS_GIT_NOTICES+='|Auto packing the repository in background for optimum performance\.'
_GLS_GIT_NOTICES+='|Auto packing the repository for optimum performance\.'
_GLS_GIT_NOTICES+='|See "git help gc" for manual housekeeping\.'

# _gls_git <args...> — git in the scratch repository; fails when git exits
# non-zero or writes anything to stderr. Stderr is kept in
# ${_GLS_WORK}/git.err for the caller's message.
_gls_git() {
  local rc=0 xtrace=0
  # Only git's own stderr counts: keep shell tracing (ours, or a traced
  # wrapper's through SHELLOPTS) out of the captured file.
  [[ $- == *x* ]] && xtrace=1
  set +x
  env -u SHELLOPTS -u LANGUAGE LC_ALL=C git "$@" 2> "${_GLS_WORK}/git.raw" || rc=$?
  (( xtrace )) && set -x
  # Allow only git's own complete notice lines (rename-detection limits and
  # automatic housekeeping), matched as whole lines: error lines can contain
  # path names.
  grep -vxE "${_GLS_GIT_NOTICES}" "${_GLS_WORK}/git.raw" > "${_GLS_WORK}/git.err" || true
  [ "${rc}" -eq 0 ] && [ ! -s "${_GLS_WORK}/git.err" ]
}

# _gitleaks_scan_git_error <message> — print a setup failure with git's
# stderr (first lines).
_gitleaks_scan_git_error() {
  printf 'Secret scan setup failed: %s\n' "$1"
  if [ -s "${_GLS_WORK}/git.err" ]; then
    head -n 5 "${_GLS_WORK}/git.err" | sed 's/^/  git: /'
  fi
}

# _gitleaks_scan_check_shallow <shallow file> <object format> <output file>
# Rebuilds the shallow file for the scratch repository. Each line is read
# the way git reads it: its leading object id (40 hex digits, 64 in a
# sha256 repository), the rest ignored. A line without one fails, as git
# itself refuses it. An id is kept only when its commit is readable and none
# of its parents is present in the object store; others are dropped, so the
# scan walks at least as much history as a push sends.
_gitleaks_scan_check_shallow() {
  local file="$1" format="$2" out="$3" line sha parent body keep len=40
  [ "${format}" = sha1 ] || len=64
  : > "${out}" || return 1
  while IFS= read -r line || [ -n "${line}" ]; do
    if ! [[ "${line}" =~ ^([0-9a-fA-F]{${len}}) ]]; then
      printf 'Secret scan setup failed: the shallow file has a line without a commit id
'
      return 1
    fi
    sha="$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f')"
    body="$(_gitleaks_scan_agent_git cat-file commit "${sha}" 2>/dev/null)" || continue
    keep=true
    while IFS= read -r parent; do
      if _gitleaks_scan_agent_git cat-file -e "${parent}" 2>/dev/null; then
        keep=false
        break
      fi
    done < <(printf '%s
' "${body}" | sed -n '/^$/q; s/^parent //p')
    if [ "${keep}" = true ]; then
      printf '%s
' "${sha}" >> "${out}" || return 1
    fi
  done < "${file}"
}

# _gitleaks_scan_agent_git <args...> — git in the downloaded repository with
# replace refs, grafts and the commit-graph ignored.
_gitleaks_scan_agent_git() {
  GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null \
    git -c core.commitGraph=false -c advice.graftFileDeprecated=false "$@"
}

# _gitleaks_scan_abs <path> — absolute form of a path relative to $PWD.
_gitleaks_scan_abs() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "${PWD}" "$1" ;;
  esac
}

# _gitleaks_scan_setup <workdir>
# Run inside the scan's subshell with the downloaded repository as the
# current directory. Creates <workdir>/git (scratch repository) and
# <workdir>/source (empty --source, working directory and work tree).
_gitleaks_scan_setup() {
  local work="$1" objects shallow format midx version=0
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML GIT_EXTERNAL_DIFF
  if ! objects="$(_gitleaks_scan_agent_git rev-parse --git-path objects 2>/dev/null)" \
    || ! shallow="$(_gitleaks_scan_agent_git rev-parse --git-path shallow 2>/dev/null)"; then
    printf 'Secret scan setup failed: %s is not a git repository\n' "${PWD}"
    return 1
  fi
  objects="$(_gitleaks_scan_abs "${objects}")"
  shallow="$(_gitleaks_scan_abs "${shallow}")"
  if [ ! -d "${objects}" ]; then
    printf 'Secret scan setup failed: no object directory at %s\n' "${objects}"
    return 1
  fi
  format="$(_gitleaks_scan_agent_git rev-parse --show-object-format 2>/dev/null)" || format=sha1
  # Read objects the way a push from the downloaded repository does: a pack
  # entry can be resolved differently with and without the multi-pack-index,
  # so use the repository's own effective setting. core.commitGraph=false
  # matches the export from git_graph_policy_init.
  midx="$(_gitleaks_scan_agent_git config --type=bool --get core.multiPackIndex 2>/dev/null)" \
    || midx=true
  [ "${midx}" = false ] || midx=true
  [ "${format}" = sha1 ] || version=1
  mkdir -p "${work}/source" "${work}/ext" "${work}/git/objects/info" "${work}/git/refs" || return 1
  printf '%s\n' "${objects}" > "${work}/git/objects/info/alternates" || return 1
  printf 'ref: refs/heads/scan\n' > "${work}/git/HEAD" || return 1
  {
    printf '[core]\n\trepositoryformatversion = %s\n\tbare = true\n' "${version}"
    printf '\tcommitGraph = false\n\tmultiPackIndex = %s\n' "${midx}"
    [ "${format}" = sha1 ] || printf '[extensions]\n\tobjectFormat = %s\n' "${format}"
  } > "${work}/git/config" || return 1
  if [ -f "${shallow}" ]; then
    # Only kept ids are written; the original file is never copied.
    _gitleaks_scan_check_shallow "${shallow}" "${format}" "${work}/git/shallow" || return 1
  fi
}

# _gitleaks_scan_resolve <revision> — full object id of a commit in the
# downloaded repository.
_gitleaks_scan_resolve() {
  _gitleaks_scan_agent_git rev-parse --verify -q --end-of-options "$1^{commit}"
}

# _gitleaks_scan_resolve_range <log opts> — the same words with every
# revision replaced by its object id ("A..B", "A...B", "^A", "A"; an empty
# side of a range is HEAD). Options are kept as they are.
_gitleaks_scan_resolve_range() {
  local word left right sep out="" id
  local -a words
  read -r -a words <<< "$1"
  for word in "${words[@]}"; do
    case "${word}" in
      -*) out="${out} ${word}"; continue ;;
    esac
    sep=""
    case "${word}" in
      *...*) sep="..." ;;
      *..*) sep=".." ;;
    esac
    if [ -n "${sep}" ]; then
      left="${word%%"${sep}"*}"; right="${word#*"${sep}"}"
      left="$(_gitleaks_scan_resolve "${left:-HEAD}")" || { printf '%s\n' "${word}"; return 1; }
      right="$(_gitleaks_scan_resolve "${right:-HEAD}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ${left}${sep}${right}"
    elif [ "${word#^}" != "${word}" ]; then
      id="$(_gitleaks_scan_resolve "${word#^}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ^${id}"
    else
      id="$(_gitleaks_scan_resolve "${word}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ${id}"
    fi
  done
  printf '%s\n' "${out# }"
}

# _gitleaks_scan_enter <workdir> — point every later git command at the
# scratch repository and move into the empty source directory.
_gitleaks_scan_enter() {
  local work="$1"
  local name
  unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
    GIT_INDEX_FILE GIT_NAMESPACE GIT_GRAFT_FILE GIT_SHALLOW_FILE \
    GIT_ATTR_SOURCE GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
  # The scratch repository's own config is the whole config: drop config
  # entries a caller passed through the environment.
  for name in $(compgen -e); do
    case "${name}" in GIT_CONFIG_KEY_*|GIT_CONFIG_VALUE_*) unset "${name}" ;; esac
  done
  export GIT_DIR="${work}/git"
  export GIT_WORK_TREE="${work}/source"
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_ATTR_NOSYSTEM=1
  export GIT_NO_REPLACE_OBJECTS=1
  cd "${work}/source" || return 1
}

# _gitleaks_scan_policy <trusted_commit_id> <workdir>
# Run after _gitleaks_scan_enter. Writes <workdir>/config.toml and
# <workdir>/gitleaksignore from the trusted commit, else the default rules
# and an empty list. An entry that is not a regular file stops the scan.
_gitleaks_scan_policy() {
  local commit="$1" work="$2" name out rc
  printf '[extend]\nuseDefault = true\n' > "${work}/config.toml" || return 1
  : > "${work}/gitleaksignore" || return 1
  [ -n "${commit}" ] || return 0
  # Git does not re-hash packed objects on read, so re-hash the commit
  # before reading the tree it names.
  if ! _gitleaks_scan_verify_object commit "${commit}"; then
    printf 'Secret scan setup failed: trusted commit %s does not match its object id\n' "${commit}"
    return 1
  fi
  for name in .gitleaks.toml .gitleaksignore; do
    case "${name}" in
      .gitleaks.toml) out="${work}/config.toml" ;;
      *) out="${work}/gitleaksignore" ;;
    esac
    rc=0
    _gitleaks_scan_stage_blob "${commit}" "${name}" "${out}" || rc=$?
    case "${rc}" in
      0) ;;
      2) ;;
      3)
        printf '%s must be a regular file on the target branch; replace a symlink with the file itself\n' "${name}"
        return 1
        ;;
      *) return 1 ;;
    esac
  done
  _gitleaks_scan_stage_extends "${commit}" "${work}"
}

# _gitleaks_scan_verify_object <type> <id> — re-hash an object read from the
# store. Git checks the object it is asked for by id, but not the subtrees it
# walks into for a path.
_gitleaks_scan_verify_object() {
  local type="$1" oid="$2" actual
  _gls_git cat-file "${type}" "${oid}" > "${_GLS_WORK}/verify" \
    && actual="$(_gls_git hash-object -t "${type}" --literally --no-filters --stdin < "${_GLS_WORK}/verify")" \
    && [ "${actual}" = "${oid}" ]
}

# _gitleaks_scan_stage_blob <commit> <path> <dest>
# Copy a regular-file blob from the trusted commit. The path is walked one
# tree at a time and every tree and the blob are checked against their ids.
# Returns 2 when the path is absent, 3 when it is not a regular file.
_gitleaks_scan_stage_blob() {
  local commit="$1" rel="$2" dest="$3" tree rest comp entry meta oid
  tree="$(_gls_git rev-parse --verify "${commit}^{tree}")" || return 1
  rest="${rel}"
  while :; do
    if ! _gitleaks_scan_verify_object tree "${tree}"; then
      printf 'Secret scan setup failed: a tree on the path to %s at %s does not match its object id\n' \
        "${rel}" "${commit}"
      return 1
    fi
    comp="${rest%%/*}"
    [ -n "${comp}" ] || return 2
    entry="$(_gls_git -c core.quotePath=false --literal-pathspecs ls-tree "${tree}" -- "${comp}")" \
      || return 1
    [ -n "${entry}" ] && [ "${entry#*$'\t'}" = "${comp}" ] || return 2
    meta="${entry%%$'\t'*}"
    oid="${meta##* }"
    [[ "${rest}" == */* ]] || break
    case "${meta}" in
      "040000 tree "*) ;;
      *) return 3 ;;
    esac
    tree="${oid}"
    rest="${rest#*/}"
  done
  case "${meta}" in
    "100644 blob "*|"100755 blob "*) ;;
    *) return 3 ;;
  esac
  if [[ "${rel}" == */* ]]; then mkdir -p -- "${dest%/*}" || return 1; fi
  # Hash the staged file itself, not a second read of the object.
  if ! _gls_git cat-file blob "${oid}" > "${dest}" \
    || [ "$(_gls_git hash-object -t blob --literally --no-filters --stdin < "${dest}")" != "${oid}" ]; then
    printf 'Secret scan setup failed: %s at %s does not match its object id\n' \
      "${rel}" "${commit}"
    return 1
  fi
}

# _gitleaks_scan_stage_extends <commit> <workdir>
# gitleaks resolves `[extend] path` entries against its working directory,
# so stage the files they name (two levels, like gitleaks_code_scan) from the
# trusted commit into <workdir>/ext, the directory every scan runs from.
# Absolute paths, `..` components, control characters and a top-level
# .gitleaksignore (gitleaks loads it from the working directory) are skipped.
_gitleaks_scan_stage_extends() {
  local commit="$1" work="$2" rel l1 rc
  local -a level1=()
  [ -n "${commit}" ] || return 0
  while IFS= read -r rel; do
    while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
    _gitleaks_scan_valid_extend "${rel}" || continue
    rc=0
    _gitleaks_scan_stage_blob "${commit}" "${rel}" "${work}/ext/${rel}" || rc=$?
    case "${rc}" in
      0) level1+=("${rel}") ;;
      2|3) ;;
      *) return 1 ;;
    esac
  done < <(_gitleaks_extract_extend_paths "${work}/config.toml")
  for l1 in ${level1[@]+"${level1[@]}"}; do
    while IFS= read -r rel; do
      while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
      _gitleaks_scan_valid_extend "${rel}" || continue
      [ -e "${work}/ext/${rel}" ] && continue
      rc=0
      _gitleaks_scan_stage_blob "${commit}" "${rel}" "${work}/ext/${rel}" || rc=$?
      [ "${rc}" -eq 0 ] || [ "${rc}" -eq 2 ] || [ "${rc}" -eq 3 ] || return 1
    done < <(_gitleaks_extract_extend_paths "${work}/ext/${l1}")
  done
}

_gitleaks_scan_valid_extend() {
  [ "$1" != ".gitleaksignore" ] && _gitleaks_valid_extend_path "$1"
}

# _gitleaks_scan_run <workdir> <gitleaks args...>
# Run the verified gitleaks binary (gitleaks_bin) from <workdir>/ext.
_gitleaks_scan_run() {
  local work="$1" bin
  shift
  # Always the verified binary: GITLEAKS_BIN can come from the job
  # environment, and a bare PATH lookup is not verified.
  bin="$(gitleaks_bin)" || return 1
  ( cd "${work}/ext" && "${bin}" "$@" )
}

# _gitleaks_scan_prepare <workdir> <trusted_ref>
# Setup, trusted ref resolution, enter, policy. Sets _GLS_TRUSTED.
_gitleaks_scan_prepare() {
  local work="$1" ref="$2"
  _GLS_TRUSTED=""
  _gitleaks_scan_setup "${work}" || return 1
  [ -n "${ref}" ] || return 0
  # A trusted ref is a pinned object id: a ref name would resolve through
  # the downloaded repository's own refs.
  if ! [[ "${ref}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    printf 'Secret scan setup failed: trusted commit %s is not a full object id\n' "${ref}"
    return 1
  fi
  if ! _GLS_TRUSTED="$(_gitleaks_scan_resolve "${ref}" 2>/dev/null)"; then
    printf 'Secret scan setup failed: cannot resolve trusted commit %s\n' "${ref}"
    return 1
  fi
  # In a SHA-256 repository 40 hex digits are a ref name or a prefix.
  if [ "${_GLS_TRUSTED}" != "${ref}" ]; then
    printf 'Secret scan setup failed: trusted commit %s is not a full object id\n' "${ref}"
    return 1
  fi
}

# _gitleaks_scan_pipe <workdir> — `gitleaks detect --pipe` of stdin with the
# policy in <workdir>. Run after _gitleaks_scan_policy.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
_gitleaks_scan_pipe() {
  local work="$1"
  _gitleaks_scan_run "${work}" detect --pipe --source "${work}/source" \
    --config "${work}/config.toml" --gitleaks-ignore-path "${work}/gitleaksignore" \
    --ignore-gitleaks-allow --no-color --redact 2>&1
}

# _gitleaks_scan_unsafe_path <log opts words...>
# Prints the first path changed in the range that gitleaks' patch parser
# cannot read (a quoted name ending in a backslash). NUL-separated output,
# so each name is read without quoting.
_gitleaks_scan_unsafe_path() {
  local path listing="${_GLS_WORK}/names"
  _gls_git log "$@" --no-renames --format= --name-only -z > "${listing}" || return 1
  while IFS= read -r -d '' path; do
    path="${path#$'\n'}"
    case "${path}" in
      *\\)
        printf '%s\n' "${path}"
        break
        ;;
    esac
  done < "${listing}"
}

# _gitleaks_scan_expected_commits <log opts words...>
# Prints how many commits gitleaks should count: it counts a commit once a
# non-deleted, non-binary file yields a text hunk (deletion-only hunks
# included). Counted with the same git options gitleaks uses; --numstat
# prints "-" for a binary file even under --text, whose patch gitleaks then
# reads as text, so it counts too.
_gitleaks_scan_expected_commits() {
  local listing
  listing="$(_gls_git log "$@" --format='tformat:commit %H' --numstat --diff-filter=d)" || return 1
  printf '%s\n' "${listing}" | LC_ALL=C awk '
    /^commit [0-9a-f]+$/ { sha = $2; next }
    sha != "" && NF >= 3 && !(sha in seen) \
      && ($1 == "-" || ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 + $2 > 0)) {
      seen[sha] = 1
      n++
    }
    END { print n + 0 }
  '
}

# gitleaks_scan_git <git args...>
# Run a read-only git command (show, diff) against the repository in the
# current directory through a fresh scratch repository, so the output does
# not depend on its config and attributes. Revisions must be object ids. Fails,
# with git's stderr on stderr, when git fails or writes to stderr.
# shellcheck disable=SC2317  # not every bundle calls it
gitleaks_scan_git() (
  _gitleaks_scan_begin || exit 1
  _gitleaks_scan_setup "${_GLS_WORK}" >&2 || exit 1
  _gitleaks_scan_enter "${_GLS_WORK}" || exit 1
  if ! _gls_git "$@"; then
    cat "${_GLS_WORK}/git.err" >&2
    exit 1
  fi
)

gitleaks_scan_history() (
  local trusted_ref="$1" range_opts="$2" work range log_opts expected scanned output unsafe rc=0
  local -a log_words
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  if ! range="$(_gitleaks_scan_resolve_range "${range_opts}")"; then
    printf 'Secret scan setup failed: cannot resolve %s in %s\n' "${range}" "${range_opts}"
    exit 1
  fi
  _gitleaks_scan_enter "${work}" || exit 1
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1

  log_opts="${GITLEAKS_SCAN_GIT_LOG_OPTS} ${range}"
  read -r -a log_words <<< "${log_opts}"
  # The same `git log -p -U0` gitleaks runs, first on its own: it must
  # succeed without writing to stderr.
  if ! _gls_git log -p -U0 "${log_words[@]}" > /dev/null; then
    _gitleaks_scan_git_error "git log reported errors for ${range_opts}"
    exit 1
  fi
  if ! unsafe="$(_gitleaks_scan_unsafe_path "${log_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list changed paths in ${range_opts}"
    exit 1
  fi
  if [ -n "${unsafe}" ]; then
    printf 'Secret scan incomplete: a changed path ends in a backslash, which gitleaks cannot read (%s)\n' \
      "${range_opts}"
    exit 1
  fi
  if ! expected="$(_gitleaks_scan_expected_commits "${log_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list commits in ${range_opts}"
    exit 1
  fi

  output="$(_gitleaks_scan_run "${work}" detect --source "${work}/source" \
    --config "${work}/config.toml" --gitleaks-ignore-path "${work}/gitleaksignore" \
    --ignore-gitleaks-allow --no-color --log-level info \
    --log-opts="${log_opts}" --redact 2>&1)" || rc=$?
  printf '%s\n' "${output}"
  [ "${rc}" -eq 0 ] || exit "${rc}"

  # gitleaks logs errors from its git child (" ERR [git] ...",
  # ERR error="stderr is not empty") and still exits 0.
  if printf '%s\n' "${output}" | grep -qE ' ERR |\[git\]|stderr is not empty|partial scan'; then
    printf 'Secret scan incomplete: gitleaks reported an error in %s\n' "${range_opts}"
    exit 1
  fi

  # gitleaks exits 0 when its git child prints nothing it can parse, so
  # check its own count against the range.
  scanned="$(printf '%s\n' "${output}" \
    | sed -n 's/^.*[^0-9]\([0-9][0-9]*\) commits scanned\..*$/\1/p' | tail -n 1)"
  if [ "${scanned:-}" != "${expected}" ]; then
    printf 'Secret scan incomplete: gitleaks scanned %s commit(s), expected %s in %s\n' \
      "${scanned:-no}" "${expected}" "${range_opts}"
    exit 1
  fi
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_merges() (
  local trusted_ref="$1" diff_base="$2" range_opts="$3" work range base head merges sha
  local -a range_words
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  if ! range="$(_gitleaks_scan_resolve_range "${range_opts}")"; then
    printf 'Secret scan setup failed: cannot resolve %s in %s\n' "${range}" "${range_opts}"
    exit 1
  fi
  if ! base="$(_gitleaks_scan_resolve "${diff_base}")" \
    || ! head="$(_gitleaks_scan_resolve HEAD)"; then
    printf 'Secret scan setup failed: cannot resolve %s or HEAD\n' "${diff_base}"
    exit 1
  fi
  _gitleaks_scan_enter "${work}" || exit 1
  read -r -a range_words <<< "${range}"
  if ! merges="$(_gls_git rev-list --merges "${range_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list merge commits in ${range_opts}"
    exit 1
  fi
  [ -n "${merges}" ] || exit 0
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1
  echo "Scanning content introduced by merge commits in ${range_opts}"
  # The combined diff shows what a merge adds that no parent has; the diff
  # against diff_base covers content a merge takes from any parent.
  while IFS= read -r sha; do
    [ -n "${sha}" ] || continue
    if ! _gls_git show "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" --no-show-signature --format= --cc \
      "${sha}" > "${work}/diff"; then
      _gitleaks_scan_git_error "cannot read merge commit ${sha}"
      exit 1
    fi
    patch_added_lines < "${work}/diff" > "${work}/added" || exit 1
    _gitleaks_scan_pipe "${work}" < "${work}/added" || exit 1
  done <<< "${merges}"
  if ! _gls_git diff "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" "${base}" "${head}" > "${work}/diff"; then
    _gitleaks_scan_git_error "cannot diff ${diff_base} against HEAD"
    exit 1
  fi
  patch_added_lines < "${work}/diff" > "${work}/added" || exit 1
  _gitleaks_scan_pipe "${work}" < "${work}/added" || exit 1
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_stdin() (
  local trusted_ref="$1" work
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  _gitleaks_scan_enter "${work}" || exit 1
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1
  _gitleaks_scan_pipe "${work}"
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_files() (
  local dir="$1" work
  case "${dir}" in /*) ;; *) dir="${PWD}/${dir}" ;; esac
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  printf '[extend]\nuseDefault = true\n' > "${work}/config.toml" || exit 1
  : > "${work}/gitleaksignore" || exit 1
  mkdir -p "${work}/ext" || exit 1
  cd "${work}" || exit 1
  _gitleaks_scan_run "${work}" detect --source "${dir}" --no-git --config "${work}/config.toml" \
    --gitleaks-ignore-path "${work}/gitleaksignore" --ignore-gitleaks-allow --no-color \
    --redact 2>&1
)
# END bundled: lib/gitleaks-scan.lib.sh
# shellcheck source=lib/precommit-gate.lib.sh
# BEGIN bundled: lib/precommit-gate.lib.sh
# precommit-gate.lib.sh — Shared pre-commit gate for validation loop and post-scripts.
#
# Source from validate-code-output.src.sh / post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
#
# Provides:
#   precommit_install_deps     — Auto-install pre-commit tool dependencies
#   precommit_run_gate         — Run pre-commit with optional auto-fix retry
#
# Output contract (set by precommit_run_gate, read by callers):
#   PRECOMMIT_GATE_RESULT       — "pass" | "fail" | "skip"
#   PRECOMMIT_GATE_CATEGORY     — failure category
#   PRECOMMIT_GATE_DETAIL       — failure detail text
#   PRECOMMIT_GATE_SECRET_FAIL  — "true" if secret-scan failed after auto-fix
#   PRECOMMIT_GATE_SIGNOFF_FAIL — "true" if signed-off-by failed after auto-fix
#
# Optional controls (set by callers before calling precommit_run_gate):
#   PRECOMMIT_GATE_AUTOFIX      — "true" (default) to auto-fix + amend;
#                                  "false" to check-only (no git writes)

# shellcheck shell=bash

[[ -n "${PRECOMMIT_GATE_SH_LOADED:-}" ]] && return 0
PRECOMMIT_GATE_SH_LOADED=1

# shellcheck source=gate-run.lib.sh
# (already bundled: lib/gate-run.lib.sh)
# shellcheck source=gitleaks-install.lib.sh
# (already bundled: lib/gitleaks-install.lib.sh)
# shellcheck source=gitleaks-scan.lib.sh
# (already bundled: lib/gitleaks-scan.lib.sh)

# ---------------------------------------------------------------------------
# Signed-off-by trailer helpers
#
# Signature verification is not needed to read commit metadata, so every
# `git log` here passes --no-show-signature.
#
# The post-scripts strip an agent's trailer instead of discarding the run.
# SCAN_RANGE can cover human commits (post-fix widens it to merge-base after a
# rebase), and a human's sign-off is a DCO attestation that must survive, so
# every helper is scoped to agent-authored commits.
# ---------------------------------------------------------------------------

# signoff_bot_email — agent's git identity, exported by the dispatch workflow.
# Empty means unknown: detection stays broad so a trailer is still noticed, but
# signoff_strip_range refuses to rewrite rather than risk a human's sign-off.
signoff_bot_email() {
  printf '%s' "${GIT_BOT_EMAIL:-${GIT_COMMITTER_EMAIL:-}}"
}

# commit_author_identity SHA — prints "name<TAB>email". A commit published
# through the GitHub API (docs/code.md "Signed commits") is authored by the
# App's bot user and carries the sandbox identity in an `Authored-by: name
# <email>` trailer. The trailer is the author only when the git author is
# that bot (name ending in `[bot]`, email GIT_BOT_EMAIL) and the commit
# carries exactly one; anything else is read from the git author fields.
commit_author_identity() {
  local sha="$1" name email trailers
  IFS=$'\t' read -r name email <<< "$(git log -1 --no-show-signature --format='%an%x09%ae' "${sha}" 2>/dev/null)"
  if [[ "${name}" == *"[bot]" && "${email}" == "$(signoff_bot_email)" ]]; then
    trailers="$(git log -1 --no-show-signature --format='%(trailers:key=Authored-by,valueonly)' "${sha}" 2>/dev/null | sed '/^$/d')"
    if [ "$(printf '%s\n' "${trailers}" | grep -c .)" = "1" ]; then
      case "${trailers}" in
        *" <"*">")
          name="${trailers% <*}"
          email="${trailers##* <}"
          email="${email%>}"
          ;;
      esac
    fi
  fi
  printf '%s\t%s\n' "${name}" "${email}"
}

# signoff_is_bot_commit <sha> — 0 when the commit is in scope for rewriting.
# Author, not committer: a rebase re-stamps the committer onto commits the
# human wrote. Author is also what the DCO app checks when it waives bots.
signoff_is_bot_commit() {
  local _sb_bot _sb_email
  _sb_bot="$(signoff_bot_email)"
  [ -z "${_sb_bot}" ] && return 0
  IFS=$'\t' read -r _ _sb_email <<< "$(commit_author_identity "$1")"
  [ "${_sb_email}" = "${_sb_bot}" ]
}

# signoff_count_range <range> — number of in-scope commits carrying a trailer.
# --first-parent is hardcoded here (not folded into the range string) so a
# forge-conflict merge's second parent (historical target-branch commits)
# is never walked; it's a no-op when the range has no merge commits.
signoff_count_range() {
  local _sc_n=0 _sc_sha
  for _sc_sha in $(git rev-list --first-parent "$1" 2>/dev/null); do
    if signoff_is_bot_commit "${_sc_sha}" \
       && git log -1 --no-show-signature --format='%B' "${_sc_sha}" | grep -q '^Signed-off-by:'; then
      _sc_n=$((_sc_n + 1))
    fi
  done
  printf '%s' "${_sc_n}"
}

# signoff_present_in_range <range> — 0 when an in-scope commit carries one.
signoff_present_in_range() {
  [ "$(signoff_count_range "$1")" -gt 0 ]
}

# signoff_strip_range <range> — drop the trailer from in-scope messages.
# Diagnoses to stderr and returns non-zero on rewrite failure so callers fail
# closed. Never touches commits below the range's base.
signoff_strip_range() {
  local _ss_range="$1" _ss_bot _ss_tmp _ss_sed _ss_sha
  local _ss_base="" _ss_tip_n=0 _ss_in_tip=1 _ss_below=0 _ss_shas=""
  _ss_bot="$(signoff_bot_email)"
  # Skip line 1 so a message whose subject IS the trailer keeps a subject.
  _ss_sed='1!{/^Signed-off-by:/d;}'

  # Without an identity every commit looks like the agent's, and the range can
  # hold a human's DCO sign-off. Refuse rather than guess.
  if [ -z "${_ss_bot}" ]; then
    echo "signoff-strip: agent git identity unavailable (GIT_BOT_EMAIL unset)" >&2
    return 1
  fi

  # Narrow the rewrite to the contiguous run of agent commits at the tip.
  # filter-branch re-creates every commit it is handed even when the filter is
  # cat, and commit-tree cannot reproduce gpgsig, so a human commit inside the
  # range would lose its signature and change SHA. Agent commits sit at the
  # tip in practice; an in-scope trailer below a human commit fails closed.
  # --first-parent (hardcoded, not folded into the range string) keeps a
  # forge-conflict merge's second parent out of scope; no-op otherwise.
  for _ss_sha in $(git rev-list --first-parent "${_ss_range}" 2>/dev/null); do
    if [ "${_ss_in_tip}" -eq 1 ] && signoff_is_bot_commit "${_ss_sha}"; then
      _ss_tip_n=$((_ss_tip_n + 1))
      _ss_base="${_ss_sha}"
      _ss_shas="${_ss_shas} ${_ss_sha}"
    else
      _ss_in_tip=0
      if signoff_is_bot_commit "${_ss_sha}" \
         && git log -1 --no-show-signature --format='%B' "${_ss_sha}" | grep -q '^Signed-off-by:'; then
        _ss_below=1
      fi
    fi
  done
  if [ "${_ss_below}" -eq 1 ]; then
    echo "signoff-strip: an agent commit with a trailer sits below a non-agent commit; refusing to rewrite past it" >&2
    return 1
  fi
  [ "${_ss_tip_n}" -eq 0 ] && return 0

  # filter-branch refuses on unstaged changes; refresh first because
  # diff-files is stat-based and a fresh checkout can look dirty.
  git update-index -q --refresh >/dev/null 2>&1 || true
  if ! git diff-files --quiet; then
    echo "signoff-strip: worktree has unstaged changes to tracked files" >&2
    return 1
  fi

  if [ "${_ss_tip_n}" -eq 1 ]; then
    _ss_tmp="$(mktemp)"
    if ! git log -1 --no-show-signature --format='%B' HEAD | sed "${_ss_sed}" > "${_ss_tmp}"; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: could not read the commit message" >&2
      return 1
    fi
    # --amend re-stamps the committer, so carry the original across.
    # --only keeps it to the message; a bare --amend would sweep staged
    # files in past the secret scan.
    if ! GIT_COMMITTER_NAME="$(git log -1 --no-show-signature --format='%cn' HEAD)" \
         GIT_COMMITTER_EMAIL="$(git log -1 --no-show-signature --format='%ce' HEAD)" \
         GIT_COMMITTER_DATE="$(git log -1 --no-show-signature --format='%cD' HEAD)" \
         git commit --amend --only --no-verify -F "${_ss_tmp}" >/dev/null; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: git commit --amend failed" >&2
      return 1
    fi
    rm -f "${_ss_tmp}"
    return 0
  fi

  # filter-branch also refuses on a dirty index. The single-commit path above
  # tolerates one, because --only keeps staged files out of the commit.
  if ! git diff-index --quiet --cached HEAD; then
    echo "signoff-strip: index has staged changes" >&2
    return 1
  fi

  # The narrowed range is agent-only by construction; as a second line of
  # defence the filter rewrites only the commits the walk selected, which
  # filter-branch names through GIT_COMMIT.
  # --first-parent (passed to the underlying rev-list, same as the walk above)
  # keeps a forge-conflict merge's second parent — historical target-branch
  # commits — out of the rewrite. Without it, filter-branch regenerates every
  # commit it is handed, including that second-parent history, which changes
  # its SHAs and breaks the merge's TRUSTED_TARGET_SHA ancestry.
  if ! FILTER_BRANCH_SQUELCH_WARNING=1 SIGNOFF_SHAS="${_ss_shas} " \
       git filter-branch -f \
       --msg-filter 'case "${SIGNOFF_SHAS}" in *" ${GIT_COMMIT} "*) sed '"'${_ss_sed}'"' ;; *) cat ;; esac' \
       -- --first-parent "${_ss_base}^..HEAD" >/dev/null; then
    echo "signoff-strip: git filter-branch failed" >&2
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# precommit_install_deps <target_branch> [<target_rev>]
#
# Auto-install pre-commit tool dependencies from .pre-commit-tools.yaml.
# The target branch's copy of .pre-commit-tools.yaml is read from
# <target_rev> (default: origin/<target_branch>); publishing callers pass
# the SHA they pinned from a fresh fetch of the target.
# Looks for resolve-precommit-tools.py and install-precommit-tools.sh
# relative to the calling script, then in workspace fallback paths.
# ---------------------------------------------------------------------------
precommit_install_deps() {
  local _pid_target_branch="${1:-main}"
  local _pid_target_rev="${2:-origin/${_pid_target_branch}}"

  if [ ! -f .pre-commit-config.yaml ]; then
    return 0
  fi

  # Locate companion scripts.  The BASH_SOURCE-relative lookup covers the
  # case where the caller (post-code.sh, post-fix.sh) sits next to them;
  # the workspace fallback covers the common CI layout.
  local _pid_resolve="" _pid_install=""
  local _pid_script_dir
  # BASH_SOURCE[1] is the direct caller of this function (the sourcing
  # script).  Fall back to BASH_SOURCE[0] (this lib itself, which the
  # bundler inlines into the caller).
  _pid_script_dir="$(cd "$(dirname "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}")" && pwd)"

  if [ -f "${_pid_script_dir}/resolve-precommit-tools.py" ] \
     && [ -f "${_pid_script_dir}/install-precommit-tools.sh" ]; then
    _pid_resolve="${_pid_script_dir}/resolve-precommit-tools.py"
    _pid_install="${_pid_script_dir}/install-precommit-tools.sh"
  fi

  # Workspace fallback — these companion scripts were never migrated into
  # this repo, so the BASH_SOURCE lookup above usually misses.
  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    local _pid_ws="${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}}"
    if [ -n "${_pid_ws}" ]; then
      local _pid_cand
      for _pid_cand in "${_pid_ws}/scripts" "${_pid_ws}/.fullsend/scripts"; do
        if [ -f "${_pid_cand}/resolve-precommit-tools.py" ] \
           && [ -f "${_pid_cand}/install-precommit-tools.sh" ]; then
          _pid_resolve="${_pid_cand}/resolve-precommit-tools.py"
          _pid_install="${_pid_cand}/install-precommit-tools.sh"
          break
        fi
      done
    fi
  fi

  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    gha_echo warning "Pre-commit tool auto-install skipped: companion scripts not found"
    gha_echo warning "Pre-commit hooks requiring system tools (e.g. lychee) may fail"
    return 0
  fi

  if gate_setpriv_missing; then
    gha_echo warning "Pre-commit tool auto-install skipped: setpriv is not available"
    return 0
  fi

  if [[ -z "${GATE_TMP:-}" || ! -d "${GATE_TMP}" || -L "${GATE_TMP}" ]]; then
    local _pid_base="${_CLEAN_ROOM_TMPBASE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
    GATE_TMP="$(mktemp -d "${_pid_base%/}/gate.XXXXXX")" || return 1
    chmod 700 "${GATE_TMP}" 2>/dev/null || true
  fi
  local _pid_manifest="${GATE_TMP}/precommit-manifest.json"
  local _pid_local_reg="${GATE_TMP}/precommit-tools.yaml"
  rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
  local _pid_args=(".")
  if git show --text "${_pid_target_rev}:.pre-commit-tools.yaml" \
       > "${_pid_local_reg}" 2>/dev/null; then
    _pid_args+=("--local-registry" "${_pid_local_reg}")
  fi
  local _pid_rc=0 _pid_jq_rc=0 _pid_inst_rc=0
  gate_run sh -c 'out="$1"; shift; exec python3 "$@" > "$out"' _ \
    "${_pid_manifest}" "${_pid_resolve}" "${_pid_args[@]}" || _pid_rc=$?
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
    return 1
  fi
  if [ "${_pid_rc}" -eq 0 ]; then
    gate_run sh -c 'test -s "$1" && jq -e ".tools | length > 0" "$1" >/dev/null 2>&1' _ "${_pid_manifest}" || _pid_jq_rc=$?
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
      rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
      return 1
    fi
    if [ "${_pid_jq_rc}" -eq 0 ]; then
      gate_run bash "${_pid_install}" "${_pid_manifest}" || _pid_inst_rc=$?
      if [ -n "${GATE_OUTPUT:-}" ]; then print_sanitized_gha_log "${GATE_OUTPUT}"; fi
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
        rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
        return 1
      fi
      if [ "${_pid_inst_rc}" -ne 0 ]; then
        rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
        return "${_pid_inst_rc}"
      fi
    fi
  else
    if [ -n "${GATE_OUTPUT:-}" ]; then print_sanitized_gha_log "${GATE_OUTPUT}" stderr; fi
    gha_echo warning "Pre-commit tool resolution failed — continuing without auto-install"
  fi
  rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
}

# ---------------------------------------------------------------------------
# _precommit_cached_python
#
# pre-commit resolves a hook's language_version through PATH: when
# default_language_version is set, it asks virtualenv for that interpreter
# before it can build any language:python hook environment. The GitHub runner
# images put only the OS python on PATH (3.12 on ubuntu-24.04) and keep newer
# interpreters in the tool cache, which reaches PATH only after
# actions/setup-python or astral-sh/setup-uv has run. Neither runs in a
# harness post-script, so a repo that pins a newer interpreter fails to build
# its hook environments and the gate fails — even for a docs-only change,
# because the text-file hooks (trailing-whitespace, end-of-file-fixer) live in
# a language:python repository.
#
# Prints the cached executable for the explicit pre-commit default Python
# declaration. Exact patch pins must match the executable's version. Project
# metadata does not select pre-commit's hook interpreter.
#
# Uses an interpreter already in the runner's tool cache, on hosted or
# self-hosted runners. Warns rather than downloading one in a post-script.
#
# Never fails the run: no declaration, or an interpreter already on PATH, is a
# silent no-op. An unsatisfiable one warns and leaves the gate to report the
# failure as it does today.
#
# PRECOMMIT_PYTHON_TOOLCACHE_DIR overrides the tool-cache root (tests).
# ---------------------------------------------------------------------------
_precommit_cached_python() {
  PRECOMMIT_CACHED_PYTHON=""
  local raw="" spec minor arch candidate version version_dir probe_rc=0
  local -a version_dirs
  local cache_dir="${PRECOMMIT_PYTHON_TOOLCACHE_DIR:-${RUNNER_TOOL_CACHE:-/opt/hostedtoolcache}/Python}"

  if [ -f .pre-commit-config.yaml ]; then
    local yq_bin=""
    if declare -F trusted_tool_path >/dev/null 2>&1 && [[ -n "${TRUSTED_TOOLS_PATH:-}" ]]; then
      yq_bin="$(trusted_tool_path yq 2>/dev/null || true)"
    else
      yq_bin="$(command -v yq 2>/dev/null || true)"
    fi
    if ! raw="$(
      if [[ -n "${yq_bin}" && "$("${yq_bin}" --version 2>/dev/null)" == *mikefarah/yq*" version v4."* ]]; then
        "${yq_bin}" -r '.default_language_version.python | select(tag == "!!str")' .pre-commit-config.yaml 2>/dev/null
      elif python3 -I -c 'import yaml' >/dev/null 2>&1; then
        python3 -I - 2>/dev/null <<'PY'
import yaml

with open(".pre-commit-config.yaml", encoding="utf-8") as config_file:
    config = yaml.safe_load(config_file)
if isinstance(config, dict):
    versions = config.get("default_language_version")
    if isinstance(versions, dict) and isinstance(versions.get("python"), str):
        print(versions["python"])
PY
      else
        # Without a YAML parser, recognize only literal block and single-entry
        # flow mappings. Aliases and other YAML forms need a proper parser.
        awk '
          function print_pin(value, quote) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            quote = substr(value, 1, 1)
            if ((quote == "\"" || quote == "\047") && substr(value, length(value), 1) == quote)
              value = substr(value, 2, length(value) - 2)
            if (value ~ /^(python|cpython-)?[0-9]+\.[0-9]+(\.[0-9]+)?$/)
              print value
          }
          { sub(/[[:space:]]+#.*/, ""); sub(/[[:space:]]+$/, "") }
          /^default_language_version:([[:space:]]|$)/ {
            sub(/^default_language_version:[[:space:]]*/, "")
            if ($0 == "") { in_block = 1; next }
            if (sub(/^\{[[:space:]]*python:[[:space:]]+/, "") && sub(/\}$/, ""))
              print_pin($0)
            exit
          }
          in_block && /^(#|$)/ { next }
          in_block && /^[^[:space:]]/ { exit }
          in_block {
            match($0, /^ +/)
            if (!child_indent) child_indent = RLENGTH
            if (RLENGTH == child_indent && sub(/^ +python:[[:space:]]+/, "")) {
              print_pin($0)
              exit
            }
          }
        ' .pre-commit-config.yaml
      fi
)"; then
      gha_echo warning "Could not read the Python declaration in .pre-commit-config.yaml" >&2
      return 0
    fi
  fi
  spec="$(printf '%s' "${raw}" | tr -d '[:space:]')"
  spec="${spec//\"/}"
  spec="${spec//\'/}"
  spec="${spec#cpython-}"
  spec="${spec#python}"
  [[ "${spec}" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] || return 0
  minor="${BASH_REMATCH[1]}"

  [[ "${cache_dir}" == /* ]] || cache_dir="${PWD}/${cache_dir}"
  if [ "${spec}" = "${minor}" ]; then
    if gate_has "python${minor}"; then
      return 0
    fi
    version_dirs=("${cache_dir}/${minor}".*)
  else
    for candidate in "python${spec}" "python${minor}"; do
      gate_has "${candidate}" || continue
      probe_rc=0
      gate_run "${candidate}" -I --version || probe_rc=$?
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then return 1; fi
      if [ "${probe_rc}" -eq 0 ] && [ "${GATE_OUTPUT}" = "Python ${spec}" ]; then
        return 0
      fi
    done
    version_dirs=("${cache_dir}/${spec}")
  fi

  case "${RUNNER_ARCH:-$(uname -m)}" in
    X64|x64|x86_64|amd64) arch=x64 ;;
    ARM64|arm64|aarch64) arch=arm64 ;;
    *)
      gha_echo warning "Pre-commit pins Python ${spec}, but the runner architecture has no supported Python tool-cache layout" >&2
      return 0
      ;;
  esac

  for version_dir in "${version_dirs[@]}"; do
    candidate="${version_dir}/${arch}/bin/python${minor}"
    [ -x "${candidate}" ] || continue
    probe_rc=0
    gate_run "${candidate}" -I --version || probe_rc=$?
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then return 1; fi
    [ "${probe_rc}" -eq 0 ] || continue
    version="${GATE_OUTPUT}"
    if [[ "${version}" == "Python ${spec}" ||
          ( "${spec}" == "${minor}" && "${version}" == "Python ${minor}."* ) ]]; then
      PRECOMMIT_CACHED_PYTHON="${candidate}"
      return 0
    fi
  done

  gha_echo warning "Pre-commit pins Python ${spec}, but no matching interpreter was found on PATH or in the ${arch} tool cache" >&2
  return 0
}

# Give virtualenv the versioned executable without shadowing the runner's
# python or pip. Runs in the current shell and leaves output in GATE_OUTPUT.
_precommit_run_with_python() {
  local interpreter="$1" link_dir="" rc=0
  shift
  if [ -n "${interpreter}" ]; then
    if [[ -z "${GATE_TMP:-}" || ! -d "${GATE_TMP}" || -L "${GATE_TMP}" ]]; then
      local _base="${_CLEAN_ROOM_TMPBASE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
      GATE_TMP="$(mktemp -d "${_base%/}/gate.XXXXXX")" || return 1
      chmod 700 "${GATE_TMP}" 2>/dev/null || true
    fi
    link_dir="$(mktemp -d "${GATE_TMP}/pylink.XXXXXX" 2>/dev/null || true)"
    if [ -n "${link_dir}" ] && ln -s "${interpreter}" "${link_dir}/${interpreter##*/}"; then
      echo "Pre-commit interpreter: using ${interpreter}"
      GATE_PATH_PREFIX="${link_dir}" gate_run pre-commit run --files "$@" || rc=$?
      rm -rf -- "${link_dir}"
      return "${rc}"
    else
      if [ -n "${link_dir}" ]; then rm -rf -- "${link_dir}"; fi
      gha_echo warning "Could not expose ${interpreter} to pre-commit"
    fi
  fi
  gate_run pre-commit run --files "$@" || rc=$?
  return "${rc}"
}

# ---------------------------------------------------------------------------
# precommit_run_gate <changed_files_var> <scan_range> <target_branch> <merge_base> [<target_rev>]
#
# Run pre-commit on changed files with optional auto-fix retry.
#
# Parameters:
#   $1 — name of a bash array variable holding changed file paths (nameref)
#   $2 — gitleaks --log-opts for the re-scan after auto-fix: a plain range
#        (e.g. "abc123..HEAD") or "--first-parent abc123..HEAD" when the
#        caller detected a merge commit in range. The signoff helpers below
#        need a plain git-rev-list range, so any "--first-parent " prefix is
#        stripped before use — they add --first-parent internally instead.
#   $3 — target branch name (for fallback diff derivation)
#   $4 — merge-base commit (for diff derivation after auto-fix)
#   $5 — optional target revision. Publishing callers pass the SHA they
#        pinned from a fresh fetch of the target. It is the fallback diff
#        base when $4 is empty (default: origin/<target_branch>), and the
#        re-scan reads .gitleaks.toml and .gitleaksignore from it. Without
#        it, or when it is not a full object id, the re-scan uses gitleaks'
#        default rules.
#
# The function always returns 0.  Callers inspect the output variables to
# decide what to do (post_fail_to_issue, exit 1, etc.).
#
# When PRECOMMIT_GATE_AUTOFIX is "false", no git writes occur — the
# function runs pre-commit once and reports the result.  This is the
# mode used by the validation-loop script, where the repo is an
# extracted copy and git amends would be invisible to the sandbox agent.
# ---------------------------------------------------------------------------
precommit_run_gate() {
  local -n _pg_files=$1
  local _pg_scan_range="$2"
  local _pg_target_branch="$3"
  local _pg_merge_base="$4"
  local _pg_target_rev="${5:-origin/${_pg_target_branch}}"
  local _pg_target_pinned="${5:+true}"
  # signoff_* helpers take a plain git-rev-list range and add --first-parent
  # themselves; strip any "--first-parent " prefix a caller folded into $2
  # for the gitleaks --log-opts use below, so the two don't fight over quoting.
  local _pg_plain_range="${_pg_scan_range#--first-parent }"
  # Scan policy only from a pinned object id; a ref name passed as the diff
  # base would resolve through the downloaded repository.
  local _pg_trusted_ref=""
  if [[ "${5:-}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then _pg_trusted_ref="$5"; fi

  # Output contract — callers read these after the function returns.
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="skip"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SECRET_FAIL="false"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SIGNOFF_FAIL="false"

  if [ ! -f .pre-commit-config.yaml ]; then
    echo "No .pre-commit-config.yaml — skipping pre-commit check"
    return 0
  fi

  if gate_setpriv_missing; then
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_RESULT="fail"
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_CATEGORY="setup-error"
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_DETAIL="setpriv is not available. On non-root Linux jobs the pre-commit hooks need it (package util-linux)."
    return 0
  fi

  _pg_set_tamper() {
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="fail" PRECOMMIT_GATE_CATEGORY="gate-tamper"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_DETAIL="${1:-${GATE_TAMPER:-repository state changed during pre-commit gate}}"
  }

  if ! gate_has pre-commit; then
    echo "Installing pre-commit..."
    local _pg_installer="" _pg_irc=0
    for _pg_installer in pip pip3 pipx; do
      gate_has "${_pg_installer}" || continue
      _pg_irc=0
      gate_run "${_pg_installer}" install "pre-commit==4.5.1" || _pg_irc=$?
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
        _pg_set_tamper; return 0
      fi
      if [ "${_pg_irc}" -eq 0 ] && gate_has pre-commit; then break; fi
    done
  fi

  if ! gate_has pre-commit; then
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="fail" PRECOMMIT_GATE_CATEGORY="setup-error"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_DETAIL="pre-commit is not available and could not be installed."
    return 0
  fi

  echo "Running pre-commit on changed files..."
  local _pg_output="" _pg_python="" _pg_run_rc=0
  _precommit_cached_python || true
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    _pg_set_tamper; return 0
  fi
  _pg_python="${PRECOMMIT_CACHED_PYTHON:-}"
  _precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" || _pg_run_rc=$?
  _pg_output="${GATE_OUTPUT}"
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    print_sanitized_gha_log "${_pg_output}"
    _pg_set_tamper; return 0
  fi
  if [ "${_pg_run_rc}" -eq 0 ]; then
    print_sanitized_gha_log "${_pg_output}"
    echo "Pre-commit passed — all hooks clean"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="pass"
    return 0
  fi

  print_sanitized_gha_log "${_pg_output}"

  # --- Auto-fix retry (only when PRECOMMIT_GATE_AUTOFIX is not "false") ---
  local -a _pg_dirty=()
  local _pg_p=""
  if [ "${PRECOMMIT_GATE_AUTOFIX:-true}" != "false" ]; then
    while IFS= read -r -d '' _pg_p; do
      if [ -n "${_pg_p}" ]; then _pg_dirty+=("${_pg_p}"); fi
    done < <(git --literal-pathspecs diff --ignore-submodules=all HEAD --name-only -z -- "${_pg_files[@]}")
  fi
  if [ "${PRECOMMIT_GATE_AUTOFIX:-true}" != "false" ] && [ "${#_pg_dirty[@]}" -gt 0 ]; then
    gha_echo warning "Pre-commit hooks auto-fixed files — re-staging and retrying"
    echo "Auto-fixed files:"
    printf '  %s\n' "${_pg_dirty[@]}"
    local _pg_old_head="" _pg_old_parents="" _pg_is_merge=0 _pg_expected_parents="" _pg_new_parents=""
    _pg_old_head="$(git rev-parse HEAD)"
    _pg_old_parents="$(git rev-parse 'HEAD^@' 2>/dev/null || true)"
    if git rev-parse -q --verify HEAD^2 >/dev/null 2>&1; then _pg_is_merge=1; fi

    if ! git read-tree HEAD; then
      _pg_set_tamper "auto-fix could not reset index to HEAD"; return 0
    fi
    if ! git --literal-pathspecs add -- "${_pg_dirty[@]}"; then
      git read-tree HEAD >/dev/null 2>&1 || true
      _pg_set_tamper "auto-fix could not stage hook-modified files"; return 0
    fi

    local _pg_di_tmp=""
    _pg_di_tmp="$(mktemp "${TMPDIR:-/tmp}/pg-di.XXXXXX")" || { _pg_set_tamper "auto-fix could not create diff-index temp file"; return 0; }
    if ! git diff-index --cached --raw -z HEAD > "${_pg_di_tmp}"; then
      rm -f "${_pg_di_tmp}"
      git read-tree HEAD >/dev/null 2>&1 || true
      _pg_set_tamper "auto-fix git diff-index failed"; return 0
    fi
    declare -A _pg_allowed=()
    for _pg_p in "${_pg_dirty[@]}"; do _pg_allowed["k:${_pg_p}"]=1; done
    local _pg_meta="" _pg_path="" _pg_sm="" _pg_dm=""
    # shellcheck disable=SC2094 # file is removed only on the way out of the loop
    while IFS= read -r -d '' _pg_meta && IFS= read -r -d '' _pg_path; do
      read -r _pg_sm _pg_dm _ <<< "${_pg_meta#:}"
      if [[ -z "${_pg_allowed["k:${_pg_path}"]+x}" ]] \
         || ! { [[ "${_pg_dm}" == "100644" || "${_pg_dm}" == "100755" ]] \
                || [[ "${_pg_dm}" == "000000" && ( "${_pg_sm}" == "100644" || "${_pg_sm}" == "100755" ) ]]; }; then
        rm -f "${_pg_di_tmp}"
        git read-tree HEAD >/dev/null 2>&1 || true
        _pg_set_tamper "auto-fix staged unexpected path or mode (${_pg_dm} ${_pg_path})"; return 0
      fi
    done < "${_pg_di_tmp}"
    rm -f "${_pg_di_tmp}"

    if (( _pg_is_merge )); then
      git commit -m "pre-commit: autofix forge-conflict resolution" || { _pg_set_tamper "auto-fix commit failed"; return 0; }
      _pg_expected_parents="${_pg_old_head}"
    else
      git commit --amend --no-edit --allow-empty || { _pg_set_tamper "auto-fix amend failed"; return 0; }
      _pg_expected_parents="${_pg_old_parents}"
    fi
    _pg_new_parents="$(git rev-parse 'HEAD^@' 2>/dev/null || true)"
    if [[ "${_pg_new_parents}" != "${_pg_expected_parents}" ]]; then
      _pg_set_tamper "auto-fix commit parent mismatch"; return 0
    fi

    # Re-run secret scan on the amended commit.
    echo "Re-running secret scan on amended commit..."
    local _pg_gl_output=""
    if ! _pg_gl_output="$(gitleaks_scan_history "${_pg_trusted_ref}" \
           "${_pg_scan_range}" 2>&1)"; then
      print_sanitized_gha_log "${_pg_gl_output}" stderr
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_SECRET_FAIL="true"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="secret-scan"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${POST_FAILURE_SECRET_SCAN_MESSAGE}"
      return 0
    fi

    # Re-check signed-off-by trailers — strip if present (defense-in-depth).
    if signoff_present_in_range "${_pg_plain_range}"; then
      gha_echo warning "Signed-off-by trailer found after auto-fix amend — stripping"
      if ! signoff_strip_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signoff-rewrite-failed"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Could not strip the Signed-off-by trailer added after pre-commit auto-fix."
        return 0
      fi
      if signoff_present_in_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signed-off-by"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Signed-off-by trailer persists after rewrite attempt."
        return 0
      fi
      echo "Signed-off-by trailer removed after auto-fix amend"
    fi

    # Re-derive changed files after the amend.
    local _pg_new_changed=""
    if [ -n "${_pg_merge_base}" ]; then
      _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_merge_base}..HEAD")"
    else
      if [ "${_pg_target_pinned}" = "true" ]; then
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_target_rev}..HEAD" 2>/dev/null || true)"
      else
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only \
          "${_pg_target_rev}..HEAD" 2>/dev/null \
          || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
      fi
    fi

    if [ -z "${_pg_new_changed}" ]; then
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="Pre-commit hooks removed all changes; commit is now empty."
      return 0
    fi

    _pg_files=()
    while IFS= read -r _pg_line; do
      _pg_files+=("${_pg_line}")
    done <<< "${_pg_new_changed}"

    # Single retry.
    local _pg_retry_output="" _pg_retry_rc=0
    _precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" || _pg_retry_rc=$?
    _pg_retry_output="${GATE_OUTPUT}"
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
      print_sanitized_gha_log "${_pg_retry_output}"
      _pg_set_tamper; return 0
    fi
    if [ "${_pg_retry_rc}" -eq 0 ]; then
      print_sanitized_gha_log "${_pg_retry_output}"
      if git --literal-pathspecs diff --ignore-submodules=all HEAD --name-only -- "${_pg_files[@]}" | grep -q .; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Retry pre-commit left additional unstaged changes; committed content would diverge from what pre-commit validated."
        return 0
      fi
      echo "Pre-commit passed after auto-fix re-stage"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="pass"
      return 0
    else
      print_sanitized_gha_log "${_pg_retry_output}"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${_pg_retry_output}"
      return 0
    fi
  fi

  # No auto-fix attempted (either disabled or no files were modified by hooks).
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="fail"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL="${_pg_output}"
}
# END bundled: lib/precommit-gate.lib.sh
# shellcheck source=lib/branch-guard.lib.sh
# BEGIN bundled: lib/branch-guard.lib.sh
# shellcheck shell=bash

# enforce_branch_namespace <branch> <issue_number>
# Prints the deterministic safe branch name on stdout.
enforce_branch_namespace() {
  local branch="$1"
  local issue_number="$2"

  local slug="${branch##*/}"
  slug="${slug#"${issue_number}-"}"
  slug="$(printf '%s' "${slug}" | LC_ALL=C tr '[:upper:]' '[:lower:]' \
    | LC_ALL=C tr -cs 'a-z0-9-' '-')"
  if [ "${#slug}" -gt 60 ]; then
    local hash
    hash="$(printf '%s' "${slug}" | sha1sum | head -c 8)"
    slug="$(printf '%s' "${slug}" | head -c 51)-${hash}"
  fi
  slug="$(printf '%s' "${slug}" | sed 's/^-*//;s/-*$//')"
  if [ -z "${slug}" ]; then
    slug="impl"
  fi
  echo "agent/${issue_number}-${slug}"
}

# pr_body_refs_issue <pr_body> <issue_number>
# Returns 0 if the PR body references the issue, non-zero otherwise.
pr_body_refs_issue() {
  local pr_body="$1"
  local issue_number="$2"

  printf '%s' "${pr_body}" | tr -d '\r' \
    | grep -qiE "(Close[sd]?|Fix(e[sd])?|Resolve[sd]?|Related to)[[:space:]]+#${issue_number}([^0-9]|$)"
}

# classify_branch_vs_pr_head <branch> <expected_branch>
# Prints one of: "skip", "match", or "mismatch".
classify_branch_vs_pr_head() {
  local branch="$1"
  local expected_branch="$2"

  if [ -z "${expected_branch}" ]; then
    echo "skip"
  elif [ "${branch}" = "${expected_branch}" ]; then
    echo "match"
  else
    echo "mismatch"
  fi
}
# END bundled: lib/branch-guard.lib.sh
# shellcheck source=lib/trusted-target.lib.sh
# BEGIN bundled: lib/trusted-target.lib.sh
# shellcheck shell=bash
# trusted-target.lib.sh — fetch the target branch fresh and pin its SHA once.
#
# refs/remotes/origin/<target> in the downloaded repository is a local ref
# that the sandbox could have moved or deleted. The post-scripts size the
# authoritative secret scan and the pre-commit file list from the target
# branch, so they read it from a fresh fetch over the push remote, never from
# that ref, and reuse the pinned SHA instead of re-reading the mutable ref.
#
# The caller provides forge_push_remote_url (the forge ops lib),
# forge_retry_transient (forge-transient-retry.lib.sh), and
# _redact_literal_token, print_sanitized_gha_log, sanitize_gha_log_output
# and _POST_FAILURE_CAT (post-failure-report.lib.sh, loaded first in both
# post-scripts), and sets TARGET_BRANCH and PUSH_TOKEN.

[[ -n "${TRUSTED_TARGET_SH_LOADED:-}" ]] && return 0
TRUSTED_TARGET_SH_LOADED=1


# Set once by a completed pin and reused for the rest of the process; the
# library is one-shot by contract — callers must not reset it. The single
# exception is the controlled re-entry inside the library itself for the
# moved-target race (see the cat-file check at the end).
TRUSTED_TARGET_SHA=""

# trusted_target_fetch_pin <fail_fn>
#
# Read the tip of refs/heads/${TARGET_BRANCH} from the remote, fetch that
# branch, and set TRUSTED_TARGET_SHA to the tip ls-remote observed. Later
# calls reuse the pinned SHA without fetching again.
#
# The SHA comes from the ls-remote output parsed in this shell, never from a
# file or ref read back from the repository afterwards: files under .git can
# be rewritten by processes this script does not control. ls-remote runs
# outside the repository against a URL built here, so the repository's own
# config (url.*.insteadOf and the like) cannot point it elsewhere.
#
# The credentialed fetch never runs inside the repository: the branch is
# fetched into a bare repository created under a fresh empty directory. A
# second, token-free fetch from that path then moves the objects into this
# repository, locked to the file transport via GIT_ALLOW_PROTOCOL=file so no
# protocol.*.allow config, including one planted by the checkout, can allow
# anything else. The objects land via the FETCH_HEAD file — the refspec has
# no destination, so no ref is written — and
# refs/remotes/origin/${TARGET_BRANCH} is then refreshed
# with update-ref --no-deref for compatibility, but callers must use
# TRUSTED_TARGET_SHA for decisions.
# The pin names the commit the remote reported; the integrity of the
# downloaded object store is the download boundary's concern, not this
# helper's.
#
# <fail_fn> is the caller's failure reporter (post_fail_to_pr or
# post_fail_to_issue); it is called as `<fail_fn> setup-error <detail>` and
# must not return.
#
# The CA keys Git resolves for the checkout are carried into the probe
# subshells only, appended after any inherited GIT_CONFIG_* entries, so
# the caller's environment is never modified by the pin.

# _pin_apply_ca_keys — append the CA keys collected by trusted_target_fetch_pin
# (in _PIN_CA_*) after any inherited GIT_CONFIG_* entries. Call only inside an
# isolated probe subshell; the caller's environment is never modified.
_pin_apply_ca_keys() {
  [ "${_PIN_CA_COUNT:-0}" -gt 0 ] || return 0
  local _count="${GIT_CONFIG_COUNT:-0}" _i=0 _name
  [[ "${_count}" =~ ^[0-9]+$ ]] || _count=0
  while [ "${_i}" -lt "${_PIN_CA_COUNT}" ]; do
    _name="_PIN_CA_KEY_${_i}"
    printf -v "GIT_CONFIG_KEY_${_count}" '%s' "${!_name}"
    _name="_PIN_CA_VALUE_${_i}"
    printf -v "GIT_CONFIG_VALUE_${_count}" '%s' "${!_name}"
    export "GIT_CONFIG_KEY_${_count}" "GIT_CONFIG_VALUE_${_count}"
    _count=$((_count + 1))
    _i=$((_i + 1))
  done
  export GIT_CONFIG_COUNT="${_count}"
}

# _pin_release_ca — drop the stashed CA keys from this shell's environment.
_pin_release_ca() {
  local _i=0
  while [ "${_i}" -lt "${_PIN_CA_COUNT:-0}" ]; do
    unset "_PIN_CA_KEY_${_i}" "_PIN_CA_VALUE_${_i}"
    _i=$((_i + 1))
  done
  unset _PIN_CA_COUNT
}

# _pin_declares_partial_clone <git -c args...> — succeed when the checkout's
# config names a promisor remote (extensions.partialClone, any
# remote.<name>.partialclonefilter with any value, or any
# remote.<name>.promisor set to true), the config Git reads to decide on an
# on-demand object fetch. A config read that fails for any other reason
# counts as a partial clone. Reading config runs nothing.
_pin_declares_partial_clone() {
  local rc=0 values line
  git "$@" config --get extensions.partialClone >/dev/null 2>&1 || rc=$?
  [ "${rc}" -ne 1 ] && return 0
  rc=0
  git "$@" config --get-regexp '^remote\..+\.partialclonefilter$' >/dev/null 2>&1 || rc=$?
  [ "${rc}" -ne 1 ] && return 0
  rc=0
  values="$(git "$@" config --bool --get-regexp '^remote\..+\.promisor$' 2>/dev/null)" || rc=$?
  [ "${rc}" -eq 1 ] && return 1
  [ "${rc}" -ne 0 ] && return 0
  while IFS= read -r line; do
    [ "${line##* }" = "true" ] && return 0
  done <<< "${values}"
  return 1
}

_PIN_PARTIAL_CLONE_DETAIL="The checkout declares a partial clone; the target pin needs a full object store."

# trusted_target_require_full_object_store <fail_fn>
#
# Stop the run through <fail_fn> (`<fail_fn> setup-error <detail>`, must not
# return) when the checkout declares a partial clone, then export
# GIT_NO_LAZY_FETCH=1 for the rest of the run. Call it once, before the first
# repository Git read, on every path: every later Git command, gitleaks
# included, needs a full object store. Git releases that ignore
# GIT_NO_LAZY_FETCH rely on the refusal alone.
trusted_target_require_full_object_store() {
  local fail_fn="${1:-}"
  if [ -z "${fail_fn}" ]; then
    echo "trusted_target_require_full_object_store: missing <fail_fn> argument" >&2
    exit 2
  fi
  if _pin_declares_partial_clone; then
    "${fail_fn}" setup-error "${_PIN_PARTIAL_CLONE_DETAIL}"
    exit 1
  fi
  export GIT_NO_LAZY_FETCH=1
}

trusted_target_fetch_pin() {
  local fail_fn="${1:-}"
  if [ -z "${fail_fn}" ]; then
    echo "trusted_target_fetch_pin: missing <fail_fn> argument" >&2
    exit 2
  fi
  local _safe_branch
  _safe_branch="$(sanitize_gha_log_output "${TARGET_BRANCH}")"
  local remote_url ls_dir ls_output ls_err_file ls_err ls_rc fetch_output fetch_rc
  local fetch_dir bare
  local line sha ref pinned="" matches=0
  # The repository's own hooks, fsmonitor, alternate-refs command, and ext::
  # transport commands must not run during these operations (command-line -c
  # overrides repo config). Uses the same hook/fsmonitor keys as
  # uncommitted_work_status in post-code. The in-repo cat-file and update-ref
  # calls also set GIT_NO_LAZY_FETCH=1, plus GIT_ALLOW_PROTOCOL=file for Git
  # that ignores it (before 2.44.1/2.45.0 and the April 2024 maintenance
  # releases), so a missing object never triggers a partial-clone fetch.
  # A checkout that declares a partial clone is refused before either call
  # runs, since older Git can still fetch from a file:// promisor remote.
  local pin_cfg=(-c core.hooksPath=/dev/null -c core.fsmonitor=false
    -c core.useBuiltinFSMonitor=false -c core.alternateRefsCommand=
    -c protocol.ext.allow=never)
  if [ -n "${TRUSTED_TARGET_SHA}" ]; then
    return 0
  fi
  if ! git check-ref-format --branch "${TARGET_BRANCH}" >/dev/null 2>&1; then
    "${fail_fn}" setup-error \
      "Target branch name is not valid for refs/heads/."
    exit 1
  fi
  if _pin_declares_partial_clone "${pin_cfg[@]}"; then
    "${fail_fn}" setup-error "${_PIN_PARTIAL_CLONE_DETAIL}"
    exit 1
  fi
  echo "Fetching target branch ${_safe_branch}..."
  if ! remote_url="$(forge_push_remote_url)" || [ -z "${remote_url}" ]; then
    "${fail_fn}" setup-error \
      "Could not build the push remote URL to fetch target branch '${_safe_branch}'."
    exit 1
  fi
  local _pin_origin="${remote_url%"/${REPO_FULL_NAME}.git"}" _pin_user="x-access-token"
  if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then _pin_user="oauth2"; fi
  git_net_auth "${_pin_user}" "${PUSH_TOKEN}" "${_pin_origin}"
  # Collect the CA keys Git resolves for the checkout — local config plus
  # system config (the job user's ~/.gitconfig is not read inside the clean
  # room) — for the isolated probes; nothing else is passed on. Local-scope
  # keys are allowed by git_sanitize and preserved from the checkout snapshot.
  # The keys are stashed in _PIN_CA_* and appended inside the probe subshells
  # only, so this shell's GIT_CONFIG_* is never modified.
  local _ci_count=0 _ci_line
  while IFS= read -r -d '' _ci_line; do
    printf -v "_PIN_CA_KEY_${_ci_count}" '%s' "${_ci_line%%$'\n'*}"
    printf -v "_PIN_CA_VALUE_${_ci_count}" '%s' "${_ci_line#*$'\n'}"
    export "_PIN_CA_KEY_${_ci_count}" "_PIN_CA_VALUE_${_ci_count}"
    _ci_count=$((_ci_count + 1))
  done < <(git config --null --get-regexp '^http.*(sslcainfo|sslcapath)$' 2>/dev/null)
  export _PIN_CA_COUNT="${_ci_count}"
  # Run ls-remote from an empty directory outside the repository, with the
  # repository-locating variables cleared, so no repo-local config is read.
  # The token is in this command's argv, as it is for git push URLs here.
  ls_dir="$(mktemp -d)"
  ls_err_file="$(mktemp)"
  if ls_output="$(unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
      # shellcheck disable=SC2030
      export GIT_CEILING_DIRECTORIES="${ls_dir%/*}"
      _pin_apply_ca_keys
      forge_retry_transient git_net -C "${ls_dir}" "${pin_cfg[@]}" ls-remote -- \
        "${remote_url}" "refs/heads/${TARGET_BRANCH}" 2>"${ls_err_file}")"; then
    ls_rc=0
  else
    ls_rc=$?
  fi
  ls_err="$("${_POST_FAILURE_CAT}" "${ls_err_file}")"
  rm -f "${ls_err_file}"
  rmdir "${ls_dir}" 2>/dev/null || true
  ls_err="$(_redact_literal_token "${ls_err}" "${PUSH_TOKEN}")"
  if [ "${ls_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${ls_err}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_failure_detail "${ls_err}")"
    exit 1
  fi
  # ls-remote patterns match ref-name tails; keep only the exact ref.
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    sha="${line%%$'\t'*}"
    ref="${line#*$'\t'}"
    if [ "${ref}" = "refs/heads/${TARGET_BRANCH}" ]; then
      matches=$((matches + 1))
      pinned="${sha}"
    fi
  done <<< "${ls_output}"
  if [ "${matches}" -ne 1 ] || [[ ! "${pinned}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    "${fail_fn}" setup-error \
      "Could not resolve target branch '${_safe_branch}' on the remote to a single commit SHA."
    exit 1
  fi
  fetch_rc=0
  fetch_output=""
  if GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
    # The pinned commit already arrived with the checkout (the agent forked
    # from this tip), so the isolated download is skipped; only the tracking
    # ref is refreshed, without the token.
    if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" update-ref --no-deref "refs/remotes/origin/${TARGET_BRANCH}" "${pinned}"; then
      "${fail_fn}" setup-error \
        "Could not update refs/remotes/origin/${_safe_branch} to the pinned target."
      exit 1
    fi
    _pin_release_ca
    TRUSTED_TARGET_SHA="${pinned}"
    echo "Target branch ${_safe_branch} pinned at ${TRUSTED_TARGET_SHA}"
    return 0
  else
    # The credentialed fetch never runs inside the repository either. The
    # branch is fetched into a bare repository created under a fresh empty
    # directory (its only config is what git init wrote, from an empty
    # template). A second, token-free fetch from that path then moves the
    # objects into this repository through FETCH_HEAD, locked to the file
    # transport via GIT_ALLOW_PROTOCOL=file — no protocol.*.allow config,
    # including one planted by the checkout, can turn it into ssh/http —
    # and the fetch shares the redirected group so its output is redacted
    # and sanitized. refs/remotes/origin/${TARGET_BRANCH} is written only
    # after the pinned commit is verified present, with update-ref
    # --no-deref, so a planted symref there is replaced, never followed.
    fetch_dir="$(mktemp -d)"
    bare="${fetch_dir}/target.git"
    if fetch_output="$(
          unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
            GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
          # Neither fetch needs PUSH_TOKEN in its environment: the
          # credentialed one carries it in remote_url's argv.
          # shellcheck disable=SC2030
          unset PUSH_TOKEN
          # shellcheck disable=SC2031
          export GIT_CEILING_DIRECTORIES="${fetch_dir%/*}"
          _pin_apply_ca_keys
          {
            git -C "${fetch_dir}" "${pin_cfg[@]}" init -q --bare \
              --template= -b "${TARGET_BRANCH}" "${bare}" &&
            forge_retry_transient git_net -C "${fetch_dir}" "${pin_cfg[@]}" \
              --git-dir "${bare}" fetch --no-tags --no-recurse-submodules -- \
              "${remote_url}" \
              "+refs/heads/${TARGET_BRANCH}:refs/heads/${TARGET_BRANCH}" &&
            export GIT_ALLOW_PROTOCOL=file &&
            ( _GIT_NET_AUTH_KEY="" _GIT_NET_AUTH_VAL="" \
              git_net "${pin_cfg[@]}" fetch --no-tags --no-recurse-submodules -- \
                "${bare}" "refs/heads/${TARGET_BRANCH}" )
          } 2>&1
        )"; then
      fetch_rc=0
    else
      fetch_rc=$?
    fi
    rm -rf "${fetch_dir}" 2>/dev/null || true
  fi
  # Redact PUSH_TOKEN before any output can reach a log line or a posted
  # failure message: print_sanitized_gha_log only strips GHA workflow-command
  # syntax, not credential values, and forge_mask_token's ::add-mask:: is a
  # documented no-op on GitLab CI.
  fetch_output="$(_redact_literal_token "${fetch_output}" "${PUSH_TOKEN}")"
  if [ "${fetch_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${fetch_output}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_failure_detail "${fetch_output}")"
    exit 1
  fi
  if [ -n "${fetch_output}" ]; then
    print_sanitized_gha_log "${fetch_output}"
  fi
  # Non-zero means the pinned commit is considered absent: the run stops.
  # The remote may have moved between the ls-remote and the fetch
  # (force-push): the old pinned commit is then not in this fetch.
  # Re-observe and fetch once more; the nested call sets TRUSTED_TARGET_SHA
  # itself and exits on a hard failure, so returning from it means success.
  if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
    if [ "${_PIN_RESOLVED_RETRY:-0}" != "1" ]; then
      _PIN_RESOLVED_RETRY=1
      TRUSTED_TARGET_SHA=""
      trusted_target_fetch_pin "$1"
      return 0
    fi
    "${fail_fn}" setup-error \
      "Target branch '${_safe_branch}' commit ${pinned} is not present after the fetch."
    exit 1
  fi
  # The pinned commit is verified present, so the tracking ref can be
  # written to it now — never through a planted symref, and never before
  # the objects it names are actually in this repository.
  if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" update-ref --no-deref \
      "refs/remotes/origin/${TARGET_BRANCH}" "${pinned}"; then
    "${fail_fn}" setup-error \
      "Could not update refs/remotes/origin/${_safe_branch} to the pinned target."
    exit 1
  fi
  _pin_release_ca
  TRUSTED_TARGET_SHA="${pinned}"
  echo "Target branch ${_safe_branch} pinned at ${TRUSTED_TARGET_SHA}"
}
# END bundled: lib/trusted-target.lib.sh


# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
REPO_DIR="${REPO_DIR:-repo}"
RUN_DIR="$(pwd -P)"
recovery_init_run_dir

: "${PUSH_TOKEN:?PUSH_TOKEN is required}"
: "${REPO_FULL_NAME:?REPO_FULL_NAME is required}"
: "${PR_NUMBER:?PR_NUMBER is required}"
: "${TRIGGER_SOURCE:?TRIGGER_SOURCE is required}"
trap 'report_post_failure_to_pr' ERR

[[ "${PR_NUMBER}" =~ ^[1-9][0-9]*$ ]] || \
  post_fail_to_pr setup-error "PR_NUMBER must be numeric, got '${PR_NUMBER}'"

if [ "${FULLSEND_FORGE:-}" = "github" ]; then
  [[ "${REPO_FULL_NAME}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || \
    post_fail_to_pr setup-error "REPO_FULL_NAME must be owner/repo format, got '${REPO_FULL_NAME}'"
else
  [[ "${REPO_FULL_NAME}" =~ ^[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)+$ ]] || \
    post_fail_to_pr setup-error "REPO_FULL_NAME must be owner/repo (or group/subgroup/project) format, got '${REPO_FULL_NAME}'"
fi
[[ ! "${REPO_FULL_NAME}" =~ (^|/)\.\.?(/|$) ]] || \
  post_fail_to_pr setup-error "REPO_FULL_NAME must not contain '.' or '..' path segments, got '${REPO_FULL_NAME}'"

TARGET_BRANCH="${TARGET_BRANCH:-main}"

forge_mask_token "${PUSH_TOKEN}"
if [ -n "${GITLAB_TOKEN:-}" ]; then
  forge_mask_token "${GITLAB_TOKEN}"
fi

# GitLab host validation before any forge call or repository work.
if [ "${FULLSEND_FORGE:-}" = "gitlab" ]; then
  if [[ -z "${PR_URL:-}" ]]; then
    gha_echo error "PR_URL is required for GitLab forge"
    exit 1
  fi
  if ! forge_validate_pr_url "${PR_URL}"; then
    gha_echo error "PR_URL format invalid for GitLab: '${PR_URL}'"
    exit 1
  fi
  local_url_host="$(echo "${PR_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')"
  if [[ -n "${GITLAB_HOST:-}" && "${GITLAB_HOST}" != "${local_url_host}" ]]; then
    gha_echo error "GITLAB_HOST '${GITLAB_HOST}' does not match PR URL host '${local_url_host}'"
    exit 1
  fi
  GITLAB_HOST="${local_url_host}"
  _url_repo="$(echo "${PR_URL}" | sed -E 's|^https://[^/]+/(.+)/-/merge_requests/[0-9]+$|\1|')"
  _url_pr="$(basename "${PR_URL}")"
  if [[ -n "${_url_repo}" && "${_url_repo}" != "${REPO_FULL_NAME}" ]]; then
    gha_echo error "REPO_FULL_NAME does not match PR URL repo ('${REPO_FULL_NAME}' vs '${_url_repo}')"
    exit 1
  fi
  if [[ -n "${_url_pr}" && "${_url_pr}" != "${PR_NUMBER}" ]]; then
    gha_echo error "PR_NUMBER does not match PR URL number ('${PR_NUMBER}' vs '${_url_pr}')"
    exit 1
  fi
  REPO_ENCODED=$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)
  export GITLAB_HOST REPO_ENCODED
fi

if [ "${REPO_DIR}" != "." ] && [ ! -d "${REPO_DIR}" ]; then
  gha_echo error "Extracted repo not found at ${REPO_DIR}" >&2
  post_fail_to_pr setup-error "Extracted repo not found at ${REPO_DIR}"
fi
clean_room_repo "${REPO_DIR}"

# In bundled runs, process_fix_result_py is embedded in post-fix.sh and no
# companion file beside the script is read; in source mode, pin it at entry.
if ! declare -F process_fix_result_py >/dev/null 2>&1; then
  PROCESS_SCRIPT="${SCRIPT_DIR_POST}/process-fix-result.py"
  if [[ ! -f "${PROCESS_SCRIPT}" || -L "${PROCESS_SCRIPT}" ]] \
     || ! pin_file companion "${PROCESS_SCRIPT}" "${PROCESS_FIX_RESULT_SHA256:-}"; then
    post_fail_to_pr setup-error "process-fix-result.py is missing, non-regular, or failed SHA-256 verification"
  fi
fi

_manifest_src=""
if [ "${FULLSEND_FORGE}" = "github" ] && _manifest_src="$(finding_threads_manifest_path 2>/dev/null)" && [ -n "${_manifest_src}" ]; then
  pin_file manifest "${_manifest_src}" || post_fail_to_pr setup-error "Cannot pin finding-thread manifest"
fi

if [ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]; then
  if [ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  else
    gha_echo error "FULLSEND_VALIDATED_ITERATION_DIR is set but does not contain agent-result.json"
    exit 1
  fi
else
  RESULT_FILE=""
  for dir in "${RUN_DIR}"/iteration-*/output; do
    if [ -f "${dir}/agent-result.json" ]; then
      RESULT_FILE="${dir}/agent-result.json"
    fi
  done
fi
if [ -n "${RESULT_FILE}" ]; then
  pin_file result "${RESULT_FILE}" || post_fail_to_pr setup-error "Cannot pin result file '${RESULT_FILE}'"
fi
clean_room_validate_result_schema post_fail_to_pr

trusted_target_require_full_object_store post_fail_to_pr

# Prefer the change request's actual base branch over a hardcoded default,
# but only while reconciling a real forge-reported conflict (issue #1518).
# TARGET_BRANCH otherwise feeds unrelated pre-existing logic (merge-base
# computation, precommit scan range, squash-request validation) that
# predates this feature and must keep using the harness-configured value —
# substituting the forge base branch on every run would change that
# logic's behavior far beyond issue #1518's stated scope. Empty API
# responses keep TARGET_BRANCH as-is.
if forge_pr_has_merge_conflict "${PR_NUMBER}" 2>/dev/null; then
  _forge_base="$(forge_get_pr_base_branch "${PR_NUMBER}" 2>/dev/null || true)"
  if [ -n "${_forge_base}" ]; then
    if [ "${TARGET_BRANCH}" != "${_forge_base}" ]; then
      echo "PR/MR base branch is ${_forge_base} (TARGET_BRANCH was ${TARGET_BRANCH})"
    fi
    TARGET_BRANCH="${_forge_base}"
  fi
fi

# ---------------------------------------------------------------------------
# 0. Check for agent commits
# ---------------------------------------------------------------------------
BRANCH="$(git branch --show-current)"
# The agent's HEAD before this script rebases or rewrites anything; read by
# post_failure_capture_recovery to tell whether the agent rewrote history.
FIX_AGENT_HEAD="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"

# Set by 1b, surfaced on the PR by process-fix-result.py. Declared here
# because 1b only runs when NO_PUSH=false.
SIGNOFF_STRIPPED=false
SIGNOFF_STRIPPED_COUNT=0

if [ -z "${BRANCH}" ] || [ "${BRANCH}" = "main" ] || [ "${BRANCH}" = "master" ]; then
  gha_echo warning "Agent did not produce a commit on a feature branch (current: '${BRANCH:-detached HEAD}')"
  gha_echo warning "Processing structured output only (no push)."
  # Still process agent-result.json to post a summary comment.
  NO_PUSH=true
else
  NO_PUSH=false
fi

# ---------------------------------------------------------------------------
# 0b. Verify branch matches the PR's head ref
#
# The fix agent is dispatched to modify a specific PR. Verify the agent's
# local branch matches that PR's head ref to prevent a compromised agent
# from pushing commits to a different PR's branch.
# ---------------------------------------------------------------------------
if [ "${NO_PUSH}" = "false" ]; then
  EXPECTED_BRANCH=""
  HEAD_REF_RC=1
  for _attempt in 1 2 3; do
    # shellcheck disable=SC2153
    if EXPECTED_BRANCH="$(forge_get_pr_head_ref "${PR_NUMBER}")"; then
      HEAD_REF_RC=0
      break
    fi
    sleep 2
  done
  if [ "${HEAD_REF_RC}" -ne 0 ] || [ -z "${EXPECTED_BRANCH}" ]; then
    post_fail_to_pr branch-mismatch \
      "Could not resolve PR #${PR_NUMBER} head ref after 3 attempts — refusing to push."
  fi
  if [ "$(classify_branch_vs_pr_head "${BRANCH}" "${EXPECTED_BRANCH}")" = "mismatch" ]; then
    post_fail_to_pr branch-mismatch \
      "Agent branch '${BRANCH}' does not match PR #${PR_NUMBER} head ref '${EXPECTED_BRANCH}'. Refusing to push."
  fi
fi

# ---------------------------------------------------------------------------
# 0c. Force-fetch the target branch and pin a trusted SHA.
#
# origin/${TARGET_BRANCH} is a local remote-tracking ref inside the runner's
# checkout of the sandbox's extracted repo. Unlike origin/${BRANCH} (force-
# fetched below, right before the push), nothing previously refreshed it
# before it got used for security-relevant computations: the DIFF_BASE
# rebase-detection fallback just below (which sizes the gitleaks/pre-commit
# SCAN_RANGE), the squash fork point, and the squash single-commit publish
# bound. A locally-moved ref (e.g. via a stray `git update-ref`) could
# silently shrink the scan range or satisfy the squash bound without the
# per-commit preservation check ever running (PR #1335). Fetch it fresh
# outside the repository (see lib/trusted-target.lib.sh) and pin the
# resulting SHA once, then reuse that pinned value everywhere below instead
# of re-reading the mutable ref.
# Every publishing run fetches and pins the target before the authoritative
# secret scan. Subsequent calls reuse the pinned SHA without fetching again.
# ---------------------------------------------------------------------------
# trusted_target_fetch_pin (lib/trusted-target.lib.sh) fetches by an
# explicit URL that is never written to .git/config, and redacts PUSH_TOKEN
# from its output.
fetch_trusted_target_sha() {
  trusted_target_fetch_pin post_fail_to_pr
}

# Scope to the agent's commit(s) only — not the entire branch. PRE_AGENT_HEAD
# is set by fix.yml to the HEAD SHA before the harness runs, so this diff
# captures every commit the agent made (including validation_loop retries).
# A publishing run needs PRE_AGENT_HEAD (both forges' workflows set it);
# a run that will not push falls back to HEAD~1. Direct invocations of this
# script are unsupported — the harness is the entry point and always sets it.
if [ -z "${PRE_AGENT_HEAD:-}" ] && [ "${NO_PUSH}" = "false" ]; then
  post_fail_to_pr setup-error \
    "PRE_AGENT_HEAD is not set — cannot determine which commits the agent made."
fi
DIFF_BASE="${PRE_AGENT_HEAD:-$(git rev-parse HEAD~1 2>/dev/null || echo HEAD)}"

# After a rebase, PRE_AGENT_HEAD is no longer an ancestor of HEAD — the rebase
# rewrote history so the old SHA is not in the current branch. Using it as
# DIFF_BASE causes SCAN_RANGE to include upstream commits (false positives for
# Signed-off-by and gitleaks). Detect this and fall back to merge-base, which
# isolates only the branch's own commits — the same approach used for
# BRANCH_CHANGED_FILES below and for SCAN_RANGE in post-code.src.sh.
if ! git merge-base --is-ancestor "${DIFF_BASE}" HEAD 2>/dev/null; then
  if [ "${NO_PUSH}" = "false" ]; then
    fetch_trusted_target_sha
    _rebase_target="${TRUSTED_TARGET_SHA}"
  else
    # Nothing is published on this path; the local ref is informational.
    _rebase_target="origin/${TARGET_BRANCH}"
  fi
  _rebase_mb="$(git merge-base HEAD "${_rebase_target}" 2>/dev/null)" || _rebase_mb=""
  if [ -n "${_rebase_mb}" ]; then
    echo "PRE_AGENT_HEAD is not an ancestor of HEAD (history rewrite detected) — using merge-base for DIFF_BASE"
    DIFF_BASE="${_rebase_mb}"
  else
    post_fail_to_pr setup-error \
      "PRE_AGENT_HEAD is not an ancestor of HEAD and merge-base failed — cannot determine safe DIFF_BASE"
  fi
fi

CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${DIFF_BASE}..HEAD" 2>/dev/null || true)"

# A forge-conflict merge commit is a real, publishable change even when this
# two-dot name-only diff is empty: for a merge commit, DIFF_BASE (still an
# ancestor of HEAD) makes this a final-tree comparison, and an "ours"-style
# conflict resolution that keeps the PR's own content over every incoming
# target change produces a merge tree identical to the first parent — an
# empty diff despite a genuine, publishable merge. Only treat "no diff" as
# "nothing to push" when no merge commit is present in the range (see the
# medium-severity logic-error finding on PR #1520).
if [ -z "${CHANGED_FILES}" ] && [ "${NO_PUSH}" = "false" ] \
  && [ -z "$(git rev-list --merges "${DIFF_BASE}..HEAD" 2>/dev/null)" ]; then
  gha_echo warning "No changed files in agent's commit(s) — nothing to push"
  NO_PUSH=true
fi

# Compute the branch's net changes relative to the target branch using
# merge-base. After a rebase, PRE_AGENT_HEAD..HEAD includes upstream
# changes (the rebase rewrites history so the old SHA is no longer an
# ancestor). The merge-base diff isolates only what the branch itself
# contributes — the same diff that will appear in the PR.
#
# BRANCH_CHANGED_FILES is the authoritative pre-commit file list, so a
# publishing run computes it against the pinned target SHA, not the mutable
# origin/${TARGET_BRANCH} ref. Without a merge-base it falls back to a tree
# diff against that SHA. That fallback is best-effort: it can omit a file
# whose final content already matches the target tip, even if the fix
# touched it. It fails closed only if the diff itself fails. A run that
# will not push only prints the list, so it keeps the old fallback chain.
if [ "${NO_PUSH}" = "false" ]; then
  fetch_trusted_target_sha
  MERGE_BASE="$(git merge-base "${TRUSTED_TARGET_SHA}" HEAD 2>/dev/null)" || MERGE_BASE=""
  if [ -n "${MERGE_BASE}" ]; then
    BRANCH_CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"
  else
    # Publishing widens to a tree diff for this state on purpose: there is
    # no trustworthy merge range here, so a too-small pre-commit list would
    # just skip checks. post-code fails closed for the same state — its
    # secret scan is the hard gate.
    gha_echo warning "Could not determine merge-base with ${TARGET_BRANCH} (${TRUSTED_TARGET_SHA}) — using the tree diff against it"
    if ! BRANCH_CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${TRUSTED_TARGET_SHA}" HEAD 2>/dev/null)"; then
      post_fail_to_pr setup-error \
        "Could not compute the branch's changed files against ${TARGET_BRANCH} (${TRUSTED_TARGET_SHA})."
    fi
  fi
else
  MERGE_BASE="$(git merge-base "origin/${TARGET_BRANCH}" HEAD 2>/dev/null)" || MERGE_BASE=""
  if [ -n "${MERGE_BASE}" ]; then
    BRANCH_CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"
  else
    gha_echo warning "Could not determine merge-base — trying origin/${TARGET_BRANCH}..HEAD"
    BRANCH_CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "origin/${TARGET_BRANCH}..HEAD" 2>/dev/null \
      || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
  fi
fi

if [ "${NO_PUSH}" = "false" ]; then
  echo "Changed files (agent commits):"
  echo "${CHANGED_FILES}" | sed 's/^/  /'

  if [ "${BRANCH_CHANGED_FILES}" != "${CHANGED_FILES}" ]; then
    echo "Branch-only changed files (merge-base-aware, used for pre-commit):"
    echo "${BRANCH_CHANGED_FILES}" | sed 's/^/  /'
  fi
fi

# ---------------------------------------------------------------------------
# 1. Authoritative secret scan (only if pushing)
# ---------------------------------------------------------------------------
if [ "${NO_PUSH}" = "false" ]; then
  echo "Running authoritative secret scan on agent's commit..."

  if ! install_gitleaks; then
    post_fail_to_pr setup-error "Failed to install gitleaks v${GITLEAKS_VERSION}"
  fi

  SCAN_RANGE="${DIFF_BASE}..HEAD"

  # Fetch and pin the trusted target tip before scanning: every scan and the
  # merge enumeration below exclude its ancestry.
  fetch_trusted_target_sha

  # --first-parent skips every side-parent path, not just target history; it
  # would also hide agent-created side branches and their nested merges.
  # Walk all parents here, excluding only trusted target ancestry with ^SHA,
  # and reuse this list for scan selection and merge-resolution checks.
  # Capture stderr separately so a git warning on a successful run cannot be
  # mistaken for a merge SHA, while failures still report (sanitized) it.
  MERGE_LIST_STDERR_TMP="$(mktemp)"
  if ! MERGE_COMMITS_IN_RANGE="$(git rev-list --merges "${SCAN_RANGE}" "^${TRUSTED_TARGET_SHA}" 2>"${MERGE_LIST_STDERR_TMP}")"; then
    MERGE_LIST_ERROR="$(cat "${MERGE_LIST_STDERR_TMP}")"
    rm -f "${MERGE_LIST_STDERR_TMP}"
    print_sanitized_gha_log "${MERGE_LIST_ERROR}" stderr
    post_fail_to_pr setup-error "Could not enumerate merge commits in ${SCAN_RANGE} (excluding ${TRUSTED_TARGET_SHA}) for the authoritative secret scan"
  fi
  rm -f "${MERGE_LIST_STDERR_TMP}"

  # Always walk all parent paths — the only way to see commits on merged side
  # branches, including a secret added then deleted before the merge. Exclude
  # trusted target ancestry: target-branch secrets are not this PR's content.
  # Rules and ignore list come from the trusted target tip, never from the
  # working tree or from commits inside the range.
  if ! GITLEAKS_OUTPUT="$(gitleaks_scan_history "${TRUSTED_TARGET_SHA}" "${SCAN_RANGE} ^${TRUSTED_TARGET_SHA}" 2>&1)"; then
    print_sanitized_gha_log "${GITLEAKS_OUTPUT}" stderr
    post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
  fi

  # The all-parent scan normally omits merge patches. Explicitly inspect every
  # merge in this run's range, including nested side-branch merges, to check
  # their resolution content.
  # Scan each merge's *combined* diff — `git show`'s default format for a
  # merge commit (equivalent to `--cc`), which includes only blobs that
  # differ from every parent — so only the actual conflict-resolution
  # content is checked. A pairwise `-m --first-parent` diff dumps the entire
  # incoming-target tree delta (every file the merge brought in, whether or
  # not it was touched by conflict resolution), including target-branch
  # content this PR never modified — a secret already on the target branch
  # would then false-fail this authoritative gate and block publishing a
  # legitimate conflict merge.
  #
  # `--cc` is only safe when EVERY non-first parent of the merge is actually
  # part of trusted target-branch history: combined-diff format omits any
  # path whose merge-result blob matches *any* parent, not just the one
  # checked. Checking only `^2` is incomplete for a merge with more than two
  # parents — a third (or later) parent that cleanly adds a file (no
  # conflict) would never appear in `--cc` output even though it was never
  # verified as trusted. MERGE_COMMITS_IN_RANGE covers this run's range
  # outside the trusted target, but nothing else guarantees every parent of a
  # given merge actually IS trusted target-branch history — a compromised
  # sandboxed agent could create a different (possibly octopus) merge during
  # the same session (e.g. of a throwaway branch carrying a planted secret)
  # and `--cc` would silently miss a cleanly-added file. Walk every non-first
  # parent (`^2`, `^3`, ... until `git rev-parse` fails) and require each one
  # to be an ancestor of TRUSTED_TARGET_SHA (fetched fresh, not the mutable
  # local ref) before trusting `--cc`; fall back to the full pairwise
  # first-parent diff whenever any extra parent is missing, unresolvable, or
  # not trusted-target history, since that diff captures everything the
  # merge brought in regardless of conflict status.
  # Materialize the diff to a file rather than piping `git show` straight
  # into `gitleaks --pipe`: with `set -o pipefail` (enabled at the top of
  # this script), a downstream reader that exits before draining stdin can
  # SIGPIPE the upstream `git show`, which would then fail the pipeline
  # regardless of what gitleaks itself reported.
  # `gitleaks detect --pipe` scans its input as plain text, so each patch is
  # first reduced to its added lines (patch_added_lines): unchanged context
  # and deleted lines — e.g. a resolution that removes a credential — must
  # not fail the scan (issue #1801). GITLEAKS_SCAN_GIT_DIFF_OPTS fix the
  # patch format, and gitleaks_scan_git reads each patch through a scratch
  # repository, so the patch does not depend on repository git config or
  # attributes and the filter sees every added line. Signature verification
  # is not needed for scanning.
  if [ -n "${MERGE_COMMITS_IN_RANGE}" ]; then
    if ! _PF_SCAN_HEAD="$(git rev-parse --verify -q "HEAD^{commit}")"; then
      post_fail_to_pr setup-error "Could not resolve HEAD for the authoritative secret scan"
    fi
    MERGE_DIFF_TMP="$(mktemp)"
    MERGE_ADDED_TMP="$(mktemp)"
    _any_merge_used_cc=false
    while IFS= read -r _merge_sha; do
      [ -z "${_merge_sha}" ] && continue
      MERGE_SHOW_ARGS=(-m --first-parent)
      _merge_extra_parents_trusted=false
      _merge_parent_n=2
      while _merge_parent="$(git rev-parse "${_merge_sha}^${_merge_parent_n}" 2>/dev/null)" \
        && [ -n "${_merge_parent}" ]; do
        if ! git merge-base --is-ancestor "${_merge_parent}" "${TRUSTED_TARGET_SHA}" 2>/dev/null; then
          _merge_extra_parents_trusted=false
          break
        fi
        _merge_extra_parents_trusted=true
        _merge_parent_n=$((_merge_parent_n + 1))
      done
      if [ "${_merge_extra_parents_trusted}" = true ]; then
        MERGE_SHOW_ARGS=(--cc)
        _any_merge_used_cc=true
      fi
      if ! gitleaks_scan_git show "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" --no-show-signature "${MERGE_SHOW_ARGS[@]}" "${_merge_sha}" > "${MERGE_DIFF_TMP}" 2>&1; then
        MERGE_SHOW_OUTPUT="$(cat "${MERGE_DIFF_TMP}")"
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        print_sanitized_gha_log "${MERGE_SHOW_OUTPUT}" stderr
        post_fail_to_pr setup-error "Could not read merge commit ${_merge_sha} for the authoritative secret scan"
      fi
      if ! patch_added_lines < "${MERGE_DIFF_TMP}" > "${MERGE_ADDED_TMP}"; then
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        post_fail_to_pr setup-error "Could not extract added lines of merge commit ${_merge_sha} for the authoritative secret scan"
      fi
      if ! MERGE_GITLEAKS_OUTPUT="$(gitleaks_scan_stdin "${TRUSTED_TARGET_SHA}" < "${MERGE_ADDED_TMP}" 2>&1)"; then
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        print_sanitized_gha_log "${MERGE_GITLEAKS_OUTPUT}" stderr
        post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
      fi
    done <<< "${MERGE_COMMITS_IN_RANGE}"
    if [ "${_any_merge_used_cc}" = true ]; then
      echo "Combined-diff (--cc) used for at least one merge — additionally scanning content in HEAD not on the current target tip"
      if ! gitleaks_scan_git diff "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" "${TRUSTED_TARGET_SHA}" "${_PF_SCAN_HEAD}" > "${MERGE_DIFF_TMP}" 2>&1; then
        MERGE_SHOW_OUTPUT="$(cat "${MERGE_DIFF_TMP}")"
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        print_sanitized_gha_log "${MERGE_SHOW_OUTPUT}" stderr
        post_fail_to_pr setup-error "Could not diff HEAD against the trusted target for the authoritative secret scan"
      fi
      if ! patch_added_lines < "${MERGE_DIFF_TMP}" > "${MERGE_ADDED_TMP}"; then
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        post_fail_to_pr setup-error "Could not extract added lines of HEAD against the trusted target for the authoritative secret scan"
      fi
      if ! MERGE_GITLEAKS_OUTPUT="$(gitleaks_scan_stdin "${TRUSTED_TARGET_SHA}" < "${MERGE_ADDED_TMP}" 2>&1)"; then
        rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
        print_sanitized_gha_log "${MERGE_GITLEAKS_OUTPUT}" stderr
        post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
      fi
    fi
    rm -f "${MERGE_DIFF_TMP}" "${MERGE_ADDED_TMP}"
  fi

  # Commit messages. `gitleaks detect --pipe` of the added lines above (and
  # the patch-based history scan) never sees commit messages, so scan them
  # separately — including merge commit messages, which were scanned as a
  # side effect of piping the raw `git show` output before issue #1801.
  # Author and committer identity are scanned alongside each message: no
  # other check sees them, and %B alone omits them (issue #1845).
  # Materialize to a file for the same SIGPIPE reason as above.
  COMMIT_MSG_TMP="$(mktemp)"
  if ! git log --no-color --no-show-signature --encoding=UTF-8 --format='%an <%ae>%n%cn <%ce>%n%B' \
    "${SCAN_RANGE}" "^${TRUSTED_TARGET_SHA}" > "${COMMIT_MSG_TMP}" 2>&1; then
    COMMIT_MSG_OUTPUT="$(cat "${COMMIT_MSG_TMP}")"
    rm -f "${COMMIT_MSG_TMP}"
    print_sanitized_gha_log "${COMMIT_MSG_OUTPUT}" stderr
    post_fail_to_pr setup-error "Could not read commit messages in ${SCAN_RANGE} for the authoritative secret scan"
  fi
  # Text, not patch content: the built-in rules apply, as for other text scans.
  if ! COMMIT_MSG_GITLEAKS_OUTPUT="$(gitleaks_scan_stdin "" < "${COMMIT_MSG_TMP}" 2>&1)"; then
    rm -f "${COMMIT_MSG_TMP}"
    print_sanitized_gha_log "${COMMIT_MSG_GITLEAKS_OUTPUT}" stderr
    post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
  fi
  rm -f "${COMMIT_MSG_TMP}"
  echo "Secret scan passed — no leaks in agent's commit(s)"

  # -------------------------------------------------------------------------
  # 1b. Strip Signed-off-by trailers
  #
  # Agents must not sign off: DCO waives bot authors, and the bot noreply
  # address makes the trailer ~90 chars, failing gitlint body-max-line-length.
  # Strip it and continue; fail only if one survives the rewrite.
  # -------------------------------------------------------------------------
  echo "Checking for Signed-off-by trailers in agent's commit(s)..."
  # SCAN_RANGE widens to merge-base on the rebase path, so it can cover human
  # commits; the helpers scope count and rewrite to agent-authored ones.
  _signoff_count="$(signoff_count_range "${SCAN_RANGE}")"
  if [ "${_signoff_count}" -gt 0 ]; then
    gha_echo warning "Found Signed-off-by trailer(s) in ${_signoff_count} agent commit(s) — stripping"

    if ! SIGNOFF_STRIP_ERROR="$(signoff_strip_range "${SCAN_RANGE}" 2>&1 >/dev/null)"; then
      post_fail_to_pr signoff-rewrite-failed \
        "Failed to strip Signed-off-by trailer(s) from agent commit(s): ${SIGNOFF_STRIP_ERROR}"
    fi

    # Re-scan: fail only if a trailer survives a rewrite that reported success
    if signoff_present_in_range "${SCAN_RANGE}"; then
      post_fail_to_pr signed-off-by \
        "Signed-off-by trailer persists after rewrite attempt. Manual intervention required."
    fi
    SIGNOFF_STRIPPED=true
    SIGNOFF_STRIPPED_COUNT="${_signoff_count}"
    echo "Signed-off-by trailer(s) removed from ${_signoff_count} agent commit(s)"
  else
    echo "Signed-off-by scan passed — no trailers in agent's commit(s)"
  fi
fi

# ---------------------------------------------------------------------------
# 2. Auto-install pre-commit tool dependencies (push and no-push paths)
# ---------------------------------------------------------------------------
_inst_rc=0
precommit_install_deps "${TARGET_BRANCH}" "${TRUSTED_TARGET_SHA:-origin/${TARGET_BRANCH}}" || _inst_rc=$?
if gate_tampered; then
  post_fail_to_pr gate-tamper "${GATE_TAMPER}"
fi
if [ "${_inst_rc}" -ne 0 ]; then
  post_fail_to_pr setup-error "Pre-commit tool installer failed (exit ${_inst_rc})"
fi

# ---------------------------------------------------------------------------
# 3. Authoritative pre-commit check (only if pushing)
# ---------------------------------------------------------------------------
if [ "${NO_PUSH}" = "false" ]; then
  echo "Running authoritative pre-commit on agent's changed files..."

  changed_array=()
  while IFS= read -r _changed_line; do
    changed_array+=("${_changed_line}")
  done <<< "${BRANCH_CHANGED_FILES}"

  SCAN_RANGE="${DIFF_BASE}..HEAD"

  PRECOMMIT_SCAN_RANGE="${SCAN_RANGE}"
  if [ -n "${MERGE_COMMITS_IN_RANGE}" ]; then
    PRECOMMIT_SCAN_RANGE="--first-parent ${SCAN_RANGE}"
  fi
  precommit_run_gate changed_array "${PRECOMMIT_SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}" "${TRUSTED_TARGET_SHA}"

  if gate_tampered; then
    post_fail_to_pr gate-tamper "${GATE_TAMPER}"
  fi
  if [ "${PRECOMMIT_GATE_SECRET_FAIL}" = "true" ]; then
    post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
  fi
  if [ "${PRECOMMIT_GATE_SIGNOFF_FAIL}" = "true" ]; then
    post_fail_to_pr "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
  fi
  if [ "${PRECOMMIT_GATE_RESULT}" = "fail" ]; then
    post_fail_to_pr "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
  fi
fi

# Read rebase/rewrite flags from the pinned copy of agent-result.json.
AGENT_REBASED_ONTO_TARGET=false
AGENT_HISTORY_REWRITTEN=false
AGENT_MERGED_TARGET=false
if [ -n "${RESULT_FILE}" ]; then
  _pinned_res="$(pinned_path result)" || post_fail_to_pr gate-tamper "result file pin verification failed"
  AGENT_REBASED_ONTO_TARGET="$(jq -r 'if .rebased_onto_target == true then "true" else "false" end' "${_pinned_res}" 2>/dev/null || echo false)"
  [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ] || AGENT_REBASED_ONTO_TARGET=false
  AGENT_HISTORY_REWRITTEN="$(jq -r 'if .history_rewritten == true then "true" else "false" end' "${_pinned_res}" 2>/dev/null || echo false)"
  [ "${AGENT_HISTORY_REWRITTEN}" = "true" ] || AGENT_HISTORY_REWRITTEN=false
  AGENT_MERGED_TARGET="$(jq -r 'if .merged_target == true then "true" else "false" end' "${_pinned_res}" 2>/dev/null || echo false)"
  [ "${AGENT_MERGED_TARGET}" = "true" ] || AGENT_MERGED_TARGET=false
fi

# A non-bot TRIGGER_SOURCE only proves a human triggered *this run* — it
# says nothing about whether that run's /fs-fix instruction actually asked
# for a rebase. Any other human instruction (or a bot/no-instruction run)
# must not be able to authorize the origin/BRANCH rebase skip below, even
# if rebased_onto_target:true was set (by a confused agent or prompt
# injection) — see the medium-severity auth-bypass finding on PR #1296.
# HUMAN_INSTRUCTION is set by the triggering workflow from the literal PR/MR
# comment before the sandbox exists, so — unlike agent-result.json — the
# sandboxed fix agent cannot influence it during its own run.
HUMAN_REBASE_REQUESTED=false
if ! is_bot_user "${TRIGGER_SOURCE}" && is_human_rebase_request "${HUMAN_INSTRUCTION:-}"; then
  HUMAN_REBASE_REQUESTED=true
fi

# Runner-side forge conflict query (issue #1518). agent-result.json is
# sandbox-written; the skip below must not trust merged_target /
# rebased_onto_target from a bot-triggered run unless this independently
# verified signal is true. Approval/check gating, a stale branch, and
# unknown API responses are not conflicts.
FIX_CONFLICT_STRATEGY="$(fix_conflict_update_strategy)"
FORGE_PR_HAS_CONFLICT=false
FORGE_PR_MERGE_STATE="$(forge_get_pr_merge_state "${PR_NUMBER}" 2>/dev/null || echo unknown)"
if forge_pr_has_merge_conflict "${PR_NUMBER}"; then
  FORGE_PR_HAS_CONFLICT=true
fi
echo "Forge mergeability: state=${FORGE_PR_MERGE_STATE} conflict=${FORGE_PR_HAS_CONFLICT} strategy=${FIX_CONFLICT_STRATEGY}"

# Same trust boundary for squash/redo: history_rewritten in agent-result.json
# is sandbox-written. Only a harness-captured human squash or redo instruction
# may authorize skipping replay onto origin/BRANCH (issue #1332).
HUMAN_HISTORY_REWRITE_REQUESTED=false
if ! is_bot_user "${TRIGGER_SOURCE}" && is_human_history_rewrite_request "${HUMAN_INSTRUCTION:-}"; then
  HUMAN_HISTORY_REWRITE_REQUESTED=true
fi

# Squash and redo/reset verify differently below (agents/fix.md "Rewrite
# fix-agent history"): a squash now targets the whole PR and must land as a
# single commit, so per-commit preservation no longer applies to it, while
# redo/reset still only discards the contiguous fix-agent suffix and must
# still preserve every commit below it. Compute both independently — never
# both true at once from a real single-phrase instruction, but an agent that
# misreads an ambiguous combined request as history_rewritten:true must still
# fall through to the stricter (preservation) path below, not the looser one.
HUMAN_SQUASH_REQUESTED=false
HUMAN_RESET_REQUESTED=false
if ! is_bot_user "${TRIGGER_SOURCE}"; then
  if is_human_squash_request "${HUMAN_INSTRUCTION:-}"; then
    HUMAN_SQUASH_REQUESTED=true
  fi
  if is_human_reset_request "${HUMAN_INSTRUCTION:-}"; then
    HUMAN_RESET_REQUESTED=true
  fi
fi

# The fix agent's own git identity (harness/fix.yaml sets GIT_AUTHOR_NAME to
# this literal for the sandbox). GIT_BOT_EMAIL alone is not sufficient to
# identify fix-agent commits: harness/code.yaml gives the code agent the
# same ${GIT_BOT_EMAIL}, differing only by name (fullsend-code). This
# script runs on the runner, which does not inherit the sandbox's
# GIT_AUTHOR_NAME, so the fix-agent identity is hardcoded here rather than
# read from the environment.
FIX_AGENT_GIT_NAME="fullsend-fix"

# history_rewrite_preserves_remote_human_commits — 0 when every commit on
# origin/BRANCH since it diverged from origin/TARGET_BRANCH that is NOT
# authored by this fix agent (email + name, not email alone — see
# FIX_AGENT_GIT_NAME above; author per commit_author_identity) is still
# present in local HEAD, either as an
# exact-SHA ancestor, or as an equivalent commit recognized by one of two
# fallbacks:
#   - same tree + same author identity — tolerates GitLab MR reconstruction,
#     where local history is rebuilt from API content and gets different
#     commit SHAs even when the tree/author content is identical.
#   - same author identity + same patch-id — tolerates a genuine rebase,
#     which reapplies the commit's patch onto a new base tree. The
#     resulting commit's full tree then differs from the original whenever
#     the new base touched other files, even though the author's own change
#     was preserved intact; patch-id (the diff the commit introduces) is
#     the quantity a rebase actually preserves, unlike the full tree.
# Fail closed when the agent identity is unknown (cannot tell humans/code-
# agent from this fix agent) or when a non-fix-agent commit would be lost
# by publishing the rewrite.
#
# Sets the global HISTORY_REWRITE_PATCH_ID_ONLY_MATCH to "true" when at
# least one remote commit was only recognized via the patch-id fallback
# (never as an exact-SHA ancestor nor via the same-tree fallback). The
# patch-id fallback alone is consistent with a genuine rebase having
# happened, not merely a reconstruction or merge — callers that trust this
# function to authorize a *merge*-only skip must additionally require
# explicit rebase authorization (FIX_CONFLICT_STRATEGY=rebase or
# HUMAN_REBASE_REQUESTED) whenever this flag is "true", or a rebase could
# be disguised as a merge (see the auth-bypass class of finding on PR
# #1296, and the merged_target GitLab-reconstruction fallback below).
history_rewrite_preserves_remote_human_commits() {
  local bot remote_ref target_ref mb sha author_email author_name tree patch_id candidate candidate_name candidate_email candidate_patch_id candidate_tree
  HISTORY_REWRITE_PATCH_ID_ONLY_MATCH=false
  bot="$(signoff_bot_email)"
  if [ -z "${bot}" ]; then
    echo "history-rewrite: agent git identity unavailable; refusing to publish rewrite" >&2
    return 1
  fi
  remote_ref="origin/${BRANCH}"
  target_ref="${TRUSTED_TARGET_SHA:-origin/${TARGET_BRANCH}}"
  mb="$(git merge-base "${target_ref}" "${remote_ref}" 2>/dev/null)" || {
    echo "history-rewrite: could not compute merge-base of ${target_ref} and ${remote_ref}" >&2
    return 1
  }
  for sha in $(git rev-list "${mb}..${remote_ref}" 2>/dev/null || true); do
    IFS=$'\t' read -r author_name author_email <<< "$(commit_author_identity "${sha}")"
    if [ "${author_email}" != "${bot}" ] || [ "${author_name}" != "${FIX_AGENT_GIT_NAME}" ]; then
      if git merge-base --is-ancestor "${sha}" HEAD 2>/dev/null; then
        continue
      fi
      tree="$(git log -1 --format='%T' "${sha}" 2>/dev/null)"
      if [ -n "${tree}" ]; then
        # Candidates are restricted to the range being published
        # (target_ref..HEAD), not all of HEAD's ancestry — same rationale
        # as the patch-id loop below: HEAD also contains target-branch
        # history up to the fork point (the caller requires that fork
        # point to be an ancestor of HEAD), and a same-tree-and-author
        # commit already inherited from the target branch proves nothing
        # about whether this PR's own commit survived the rewrite.
        # Matching is done with exact field equality rather than
        # `grep -qF` against a bare "tree name email" string, which is an
        # unanchored substring match.
        while IFS=$'\t' read -r candidate candidate_tree; do
          [ -n "${candidate_tree}" ] || continue
          [ "${candidate_tree}" = "${tree}" ] || continue
          IFS=$'\t' read -r candidate_name candidate_email <<< "$(commit_author_identity "${candidate}")"
          [ "${candidate_name}" = "${author_name}" ] || continue
          [ "${candidate_email}" = "${author_email}" ] || continue
          continue 2
        done < <(git log --format='%H%x09%T' "${target_ref}..HEAD" 2>/dev/null)
      fi
      patch_id="$(git show --text "${sha}" 2>/dev/null | git patch-id --stable 2>/dev/null | awk '{print $1}')"
      if [ -n "${patch_id}" ]; then
        # Candidates are restricted to the range being published
        # (target_ref..HEAD), not all of HEAD's ancestry: HEAD also
        # contains target-branch history up to the fork point (the
        # caller requires that fork point to be an ancestor of HEAD),
        # and a same-author commit already inherited from the target
        # branch proves nothing about whether this PR's own commit
        # survived the rewrite. Matching is done with exact string
        # equality on %an/%ae rather than `git log --author=`, which
        # treats the name as an unanchored regex.
        while IFS= read -r candidate; do
          [ -n "${candidate}" ] || continue
          IFS=$'\t' read -r candidate_name candidate_email <<< "$(commit_author_identity "${candidate}")"
          [ "${candidate_name}" = "${author_name}" ] || continue
          [ "${candidate_email}" = "${author_email}" ] || continue
          candidate_patch_id="$(git show --text "${candidate}" 2>/dev/null | git patch-id --stable 2>/dev/null | awk '{print $1}')"
          if [ -n "${candidate_patch_id}" ] && [ "${candidate_patch_id}" = "${patch_id}" ]; then
            HISTORY_REWRITE_PATCH_ID_ONLY_MATCH=true
            continue 2
          fi
        done < <(git log --format='%H' "${target_ref}..HEAD" 2>/dev/null)
      fi
      echo "history-rewrite: commit ${sha} (author ${author_name} <${author_email}>) on ${remote_ref} is not an ancestor of HEAD and has no equivalent (tree+author or patch-id+author) commit in HEAD" >&2
      return 1
    fi
  done
  return 0
}

# ---------------------------------------------------------------------------
# Recovery patch (failure path)
#
# When the final push attempt fails (after the --force-with-lease retry,
# where one runs), the fix agent's work exists only in the extracted repo,
# which is discarded with the runner. report_post_failure_to_pr calls this
# hook under `|| true`; it saves the work as a patch via recovery_capture
# (lib/recovery-patch.lib.sh). No other failure saves a patch: a retry that
# succeeds, a run with nothing to push, and any failure after the push leave
# FIX_RECOVERY_PUSH_FAILED false.
#
# The baseline is PRE_AGENT_HEAD (the PR head before this run, set by the
# workflow), only while it is an ancestor of both the agent's HEAD and the
# HEAD the push tried to publish, the run added no merge commit, and HEAD
# holds no remote PR commits it lacks. The patch then holds only this run's
# changes and applies to that PR head. DIFF_BASE is not used: after a
# rebase it falls back to the merge base with the target, which would
# replay the PR's earlier commits. Otherwise no patch is written.
# ---------------------------------------------------------------------------
FIX_RECOVERY_PUSH_FAILED=false

post_failure_capture_recovery() {
  local category="$1" base="" remote_tip="" merges=""
  # shellcheck disable=SC2034  # read by build_post_failure_comment
  POST_FAILURE_RECOVERY_NOTE=""
  # shellcheck disable=SC2034  # read by build_post_failure_comment
  POST_FAILURE_RECOVERY_PATCH=""
  if [ "${CLEAN_ROOM_FATAL:-0}" = "1" ] || [ "${GATE_OPEN:-0}" = "1" ]; then
    return 0
  fi
  if [ "${FIX_RECOVERY_PUSH_FAILED}" != "true" ]; then
    return 0
  fi
  if [ "${category}" = "gate-tamper" ] || gate_tampered; then
    recovery_unavailable "the repository state changed during the pre-commit checks"
    return 0
  fi

  if [ -n "${PRE_AGENT_HEAD:-}" ]; then
    base="$(git rev-parse -q --verify "${PRE_AGENT_HEAD}^{commit}" 2>/dev/null)" || base=""
  fi
  if [ -z "${base}" ]; then
    recovery_unavailable "the pull request head before this run could not be resolved, so the patch could not be limited to this run's changes"
    return 0
  fi
  if [ -z "${FIX_AGENT_HEAD}" ] \
     || ! git merge-base --is-ancestor "${base}" "${FIX_AGENT_HEAD}" 2>/dev/null \
     || ! git merge-base --is-ancestor "${base}" HEAD 2>/dev/null; then
    recovery_unavailable "the pull request head before this run (\`${base}\`) is not an ancestor of the branch, as after a rebase or history rewrite, so the patch could not be limited to this run's changes"
    return 0
  fi
  # A patch flattens a merge, replaying the merged-in changes as if this
  # run had written them.
  if ! merges="$(git rev-list --merges "${base}..HEAD" 2>/dev/null)" || [ -n "${merges}" ]; then
    recovery_unavailable "this run's commits include a merge, which a patch cannot reproduce without replaying the merged changes"
    return 0
  fi
  # The pre-push rebase onto origin/${BRANCH} brings in commits pushed to
  # the PR during this run. They are already on the PR, so refuse rather
  # than replay them. This check can only refuse a patch, never widen one.
  remote_tip="$(git rev-parse -q --verify "refs/remotes/origin/${BRANCH}^{commit}" 2>/dev/null)" || remote_tip=""
  if [ -n "${remote_tip}" ] \
     && git merge-base --is-ancestor "${remote_tip}" HEAD 2>/dev/null \
     && ! git merge-base --is-ancestor "${remote_tip}" "${base}" 2>/dev/null; then
    recovery_unavailable "the branch includes commits pushed to the pull request during this run, so the patch could not be limited to this run's changes"
    return 0
  fi

  recovery_capture "${category}" "${base}" fix "${PR_NUMBER}"
}

# ---------------------------------------------------------------------------
# 4. Push branch (only if we have commits)
# ---------------------------------------------------------------------------
if [ "${NO_PUSH}" = "false" ]; then
  forge_set_push_auth "${PUSH_TOKEN}"

  echo "Fetching remote branch ${BRANCH} before push..."
  FETCH_OUTPUT="$(git_net fetch origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" 2>&1)" && FETCH_RC=0 || FETCH_RC=$?
  if [ "${FETCH_RC}" -eq 0 ]; then
    print_sanitized_gha_log "${FETCH_OUTPUT}"
    # If the agent already rebased onto the PR target (issue #565), replaying
    # local commits onto the stale remote PR tip would undo that rebase.
    # Require the agent's own record of having run the rebase
    # (AGENT_REBASED_ONTO_TARGET, computed above from agent-result.json) —
    # ancestry alone cannot be trusted here; a GitLab MR reconstruction built
    # against a target that has since moved on produces this same topology
    # (HEAD based on origin/TARGET_BRANCH, diverged from origin/BRANCH, target
    # ahead of the remote PR tip) with no rebase ever requested. The ancestry
    # checks stay as a secondary guard: GitLab reconstruction of an
    # up-to-date PR does not match (target is still an ancestor of
    # origin/BRANCH), so issue #1228 is unchanged.
    #
    # AGENT_REBASED_ONTO_TARGET alone is not sufficient: agent-result.json is
    # written inside the sandbox, which is influenceable by prompt injection
    # in PR/issue text or a confused agent. agents/fix.md only prompt-instructs
    # the agent never to set this field on a bot-triggered run — that is not
    # an enforced control. HUMAN_REBASE_REQUESTED (computed above), by
    # contrast, is derived from TRIGGER_SOURCE and HUMAN_INSTRUCTION — both
    # harness-set env vars the sandbox does not control — and is true only
    # when a human's own /fs-fix text actually asked for a rebase. A merely
    # non-bot trigger is not enough: an unrelated human /fs-fix instruction
    # must not authorize this skip (see "Rebase onto the target branch" in
    # agents/fix.md).
    SKIP_REMOTE_REBASE=false
    _skip_target="${TRUSTED_TARGET_SHA:-origin/${TARGET_BRANCH}}"
    if [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ] \
      && [ "${HUMAN_REBASE_REQUESTED}" = "true" ] \
      && git rev-parse --verify "${_skip_target}" >/dev/null 2>&1 \
      && git merge-base --is-ancestor "${_skip_target}" HEAD 2>/dev/null \
      && ! git merge-base --is-ancestor "origin/${BRANCH}" HEAD 2>/dev/null \
      && ! git merge-base --is-ancestor "${_skip_target}" "origin/${BRANCH}" 2>/dev/null; then
      SKIP_REMOTE_REBASE=true
      echo "Local HEAD is already based on the pinned target and has diverged from origin/${BRANCH} (target is ahead of the remote PR tip) — skipping rebase onto origin/${BRANCH} to preserve the agent rebase onto the target"
    fi
    # Forge-reported conflict (issue #1518). Bot-triggered runs are not
    # human rebase requests, so HUMAN_REBASE_REQUESTED cannot authorize the
    # rebase branch below on its own — it only widens that branch's
    # strategy gate to a human-requested override. The runner re-queries
    # the forge independently of the sandbox-written merged_target /
    # rebased_onto_target flags; ancestry still has to show that HEAD
    # already contains the target. Replaying onto origin/BRANCH would
    # re-hit the conflict the agent just resolved (a merge commit is
    # dropped by a default git rebase; a rebase onto the target is undone
    # by replaying onto the stale PR tip).
    if [ "${SKIP_REMOTE_REBASE}" = "false" ] && [ "${FORGE_PR_HAS_CONFLICT}" = "true" ]; then
      if [ "${AGENT_MERGED_TARGET}" = "true" ] || [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ]; then
        fetch_trusted_target_sha
        if [ -n "${TRUSTED_TARGET_SHA}" ]; then
          # Do not require TRUSTED_TARGET_SHA (the *current* target tip,
          # force-fetched fresh above) to be an ancestor of HEAD. The agent
          # merged/rebased onto whatever the target tip was when it ran
          # (fetched by pre-fix.src.sh); if the target fast-forwarded again
          # during the sandbox's run (up to timeout_minutes), this fetch
          # observes a newer tip HEAD never saw. Requiring that newer tip in
          # HEAD would bounce a legitimate merge/rebase into the default
          # rebase below, which drops the merge commit / undoes the rebase.
          # Each arm below instead verifies HEAD's own merge/rebase is still
          # on the current target's line, which tolerates the target moving
          # further ahead in the meantime.
          #
          # merged_target: some first-parent merge introduced since the real
          # remote PR tip (origin/${BRANCH}, freshly fetched above — not
          # MERGE_COMMITS_IN_RANGE from section 1, which starts from
          # DIFF_BASE rather than the remote PR tip) has a second
          # parent that is an ancestor of the current
          # TRUSTED_TARGET_SHA — the merged content is still on the target's
          # line, even if the target has since advanced further.
          MERGE_TARGET_ANCESTOR_OK=false
          if [ "${AGENT_MERGED_TARGET}" = "true" ]; then
            _merged_target_merges="$(git rev-list --first-parent --merges "origin/${BRANCH}..HEAD" 2>/dev/null || true)"
            while IFS= read -r _pfm_sha; do
              [ -z "${_pfm_sha}" ] && continue
              _pfm_parent2="$(git rev-parse "${_pfm_sha}^2" 2>/dev/null)" || continue
              [ -n "${_pfm_parent2}" ] || continue
              if git merge-base --is-ancestor "${_pfm_parent2}" "${TRUSTED_TARGET_SHA}" 2>/dev/null; then
                MERGE_TARGET_ANCESTOR_OK=true
                break
              fi
            done <<< "${_merged_target_merges}"
          fi
          # rebased_onto_target: HEAD and the current target tip must share
          # real history at all (fails closed only when the two histories
          # are actually unrelated — a resolvable merge-base is always an
          # ancestor of HEAD).
          REBASE_TARGET_ANCESTOR_OK=false
          if [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ]; then
            _rebase_target_mb="$(git merge-base HEAD "${TRUSTED_TARGET_SHA}" 2>/dev/null)" || _rebase_target_mb=""
            if [ -n "${_rebase_target_mb}" ] \
              && git merge-base --is-ancestor "${_rebase_target_mb}" HEAD 2>/dev/null; then
              REBASE_TARGET_ANCESTOR_OK=true
            fi
          fi
          # merged_target: also require the real remote PR tip
          # (origin/${BRANCH}, freshly fetched above) to be an ancestor of
          # HEAD. Containing the target SHA alone is not enough — a GitLab
          # reconstruction can start from the target branch and trivially
          # satisfy that check without ever containing the real remote
          # commits, which the force-push fallback would then drop.
          if [ "${AGENT_MERGED_TARGET}" = "true" ] \
            && [ "${MERGE_TARGET_ANCESTOR_OK}" = "true" ] \
            && git merge-base --is-ancestor "origin/${BRANCH}" HEAD 2>/dev/null; then
            SKIP_REMOTE_REBASE=true
            echo "Local HEAD already contains the pinned target via a forge-conflict merge — skipping rebase onto origin/${BRANCH} to preserve the merge commit"
          # rebased_onto_target: only trust the sandbox-written flag when
          # the runner-computed strategy actually authorizes a rebase, or a
          # human's own /fs-fix text explicitly asked for one. Without this,
          # a bot-triggered run (or an unrelated human /fs-fix instruction)
          # could force-push over the remote PR tip via this flag even
          # though the configured strategy is the conservative "merge"
          # default (see the auth-bypass class of finding on PR #1296).
          #
          # REBASE_TARGET_ANCESTOR_OK alone is not sufficient: for related
          # histories merge-base(HEAD, TRUSTED_TARGET_SHA) is always an
          # ancestor of HEAD (it only fails for genuinely unrelated
          # histories, per its own comment above), so it proves HEAD shares
          # history with the target, not that HEAD still contains the PR's
          # own commits from origin/${BRANCH}. A sandbox that reset HEAD onto
          # the bare target tip plus a tree-changing follow-up commit would
          # satisfy every check above (and the empty-CHANGED_FILES guard
          # only blocks a bare reset with no follow-up commit) while
          # dropping every PR commit. Require
          # history_rewrite_preserves_remote_human_commits, fail closed, the
          # same content-preservation guarantee the GitLab merged_target
          # fallback and the squash/redo publish gate already require (see
          # the high-severity auth-bypass finding on PR #1520).
          elif [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ] \
            && [ "${REBASE_TARGET_ANCESTOR_OK}" = "true" ] \
            && { [ "${FIX_CONFLICT_STRATEGY}" = "rebase" ] || [ "${HUMAN_REBASE_REQUESTED}" = "true" ]; } \
            && ! git merge-base --is-ancestor "origin/${BRANCH}" HEAD 2>/dev/null \
            && ! git merge-base --is-ancestor "${TRUSTED_TARGET_SHA}" "origin/${BRANCH}" 2>/dev/null \
            && history_rewrite_preserves_remote_human_commits; then
            SKIP_REMOTE_REBASE=true
            echo "Local HEAD is already based on the pinned target after a forge-conflict rebase — skipping rebase onto origin/${BRANCH} to preserve the agent rebase onto the target"
          # merged_target / GitLab reconstruction fallback: on GitLab the
          # sandbox cannot git-fetch the real source branch, so it
          # reconstructs BRANCH from API content and the resulting merge
          # commit's ancestry never lines up with origin/${BRANCH}'s real
          # SHAs, even though the content is equivalent — the ancestor
          # check above (line 690) can never pass for a genuine GitLab
          # conflict-merge. A default `git rebase origin/${BRANCH}` below
          # would then silently drop the merge commit and the conflict
          # resolution it carries. Detect the reconstruction case without
          # relying on SHA ancestry into HEAD: PRE_AGENT_HEAD is set by the
          # runner before the sandbox ever ran (harness/fix.yaml), so it is
          # not sandbox-influenceable. If origin/${BRANCH} (the real,
          # freshly-fetched remote tip) is unchanged since PRE_AGENT_HEAD,
          # nobody pushed anything new to the remote branch during this
          # run. That alone only proves the remote tip did not move — it
          # does NOT prove HEAD's reconstruction actually contains what
          # origin/${BRANCH} has (the same target-SHA-in-HEAD gap the
          # merged_target ancestry check above exists to close): a
          # reconstruction that starts from the target, or an API replay
          # that omits PR-unique commits, would satisfy every check above
          # without ever containing the real remote commits. Require the
          # same content-preservation guarantee the squash/redo publish
          # gate relies on before trusting this fallback; fall through to
          # the default rebase when it fails.
          #
          # This fallback exists only for GitLab's reconstructed-history
          # model (its justification above is entirely GitLab-specific); a
          # genuine GitHub merge already satisfies the ancestor-based arm
          # earlier in this if-chain. Gate on FULLSEND_FORGE=gitlab so a
          # GitHub run cannot reach it.
          #
          # history_rewrite_preserves_remote_human_commits alone is not
          # sufficient here: it also tolerates a genuine rebase via its
          # same-author-identity + same-patch-id fallback (documented at
          # its definition above), which is the exact operation the
          # sibling rebased_onto_target arm two cases above gates behind
          # an explicit FIX_CONFLICT_STRATEGY=rebase ||
          # HUMAN_REBASE_REQUESTED check. Without an equivalent gate here,
          # a confused or compromised sandboxed agent could actually
          # rebase onto the target instead of merging, falsely report
          # merged_target: true, and still satisfy this fallback via the
          # patch-id path — reaching SKIP_REMOTE_REBASE=true (and the
          # force-with-lease push path) under the default merge strategy
          # with no rebase authorization. Require explicit rebase
          # authorization whenever HISTORY_REWRITE_PATCH_ID_ONLY_MATCH
          # (set by the helper) shows the patch-id fallback — not the
          # tree fallback, which is what a genuine reconstruction/merge
          # actually produces — was needed to preserve a remote commit.
          #
          # history_rewrite_preserves_remote_human_commits only proves
          # origin/${BRANCH}'s own pre-existing human commits survive in
          # HEAD — it says nothing about whether TRUSTED_TARGET_SHA's
          # content was ever actually merged in. A reconstruction that
          # faithfully recreates the original PR branch without
          # incorporating the target at all can satisfy every conjunct
          # above (nobody pushed to the remote, the reconstruction's own
          # commits are preserved) while leaving the conflict unresolved on
          # the remote. Require MERGE_TARGET_ANCESTOR_OK (computed above,
          # same as the merged_target ancestor-based arm two cases up) so a
          # real merge commit whose second parent lands on the trusted
          # target's line must be present — see the medium-severity
          # logic-error finding on PR #1520.
          elif [ "${AGENT_MERGED_TARGET}" = "true" ] \
            && [ "${MERGE_TARGET_ANCESTOR_OK}" = "true" ] \
            && [ "${FULLSEND_FORGE}" = "gitlab" ] \
            && [ "${FIX_CONFLICT_STRATEGY}" = "merge" ] \
            && [ -n "${PRE_AGENT_HEAD:-}" ] \
            && [ "$(git rev-parse "origin/${BRANCH}" 2>/dev/null)" = "${PRE_AGENT_HEAD}" ] \
            && ! git merge-base --is-ancestor "${TRUSTED_TARGET_SHA}" "origin/${BRANCH}" 2>/dev/null \
            && history_rewrite_preserves_remote_human_commits \
            && { [ "${HISTORY_REWRITE_PATCH_ID_ONLY_MATCH}" = "false" ] || [ "${HUMAN_REBASE_REQUESTED}" = "true" ]; }; then
            SKIP_REMOTE_REBASE=true
            echo "origin/${BRANCH} has not advanced past PRE_AGENT_HEAD (GitLab reconstruction detected) and HEAD preserves origin/${BRANCH}'s content — skipping rebase onto origin/${BRANCH} to preserve the forge-conflict merge"
          fi
        fi
      fi
    fi
    # Squash/redo (issue #1332): the agent rewrote the contiguous fix-agent
    # suffix, so origin/BRANCH is no longer an ancestor of HEAD. Replaying
    # onto the pre-rewrite remote tip would restore the discarded commits.
    # Unlike the rebase skip above, this is valid even when the target has
    # not moved — a squash of an up-to-date PR still diverges. Fail closed
    # if a human-authored commit on the remote PR would be lost.
    #
    # Unlike the rebase skip's origin/TARGET_BRANCH-is-ancestor-of-HEAD
    # requirement, a squash/redo does not rebase onto the target — it only
    # rewrites the fix-agent suffix in place on top of the PR's original
    # fork point. Requiring the (possibly since-advanced) TARGET_BRANCH to
    # be an ancestor of HEAD would wrongly fail here whenever the target
    # has moved on, falling through to a rebase onto the stale remote tip
    # and silently undoing the requested rewrite. Use the PR's recorded
    # fork point instead — the merge-base of the two remote refs, which is
    # unaffected both by the local rewrite and by TARGET_BRANCH's later
    # advancement.
    #
    # This block is NOT gated on SKIP_REMOTE_REBASE = false: when a human
    # asks for a rebase and a squash together, the rebase-skip block above
    # can already have set SKIP_REMOTE_REBASE = true (its ancestry
    # requirement — target has advanced past the remote PR tip — is the
    # ordinary reason a human asks for a rebase in the first place). Gating
    # this block on SKIP_REMOTE_REBASE = false would skip
    # history_rewrite_preserves_remote_human_commits entirely on that
    # combined path, force-pushing a squash/redo with no preservation check
    # at all (high-severity finding on PR #1335). The preservation check
    # must run — and be able to refuse publication — whenever the agent
    # recorded a history rewrite and a human asked for one, regardless of
    # what the rebase-skip block already decided.
    fetch_trusted_target_sha
    REWRITE_FORK_POINT="$(git merge-base "${TRUSTED_TARGET_SHA}" "origin/${BRANCH}" 2>/dev/null)" || REWRITE_FORK_POINT=""
    if [ "${AGENT_HISTORY_REWRITTEN}" = "true" ] \
      && [ "${HUMAN_HISTORY_REWRITE_REQUESTED}" = "true" ] \
      && [ -n "${REWRITE_FORK_POINT}" ] \
      && git merge-base --is-ancestor "${REWRITE_FORK_POINT}" HEAD 2>/dev/null \
      && ! git merge-base --is-ancestor "origin/${BRANCH}" HEAD 2>/dev/null; then
      # This topology alone (diverged from origin/BRANCH, still contains
      # the fork point) is also what a GitLab MR reconstruction produces
      # with no rewrite at all — reconstructed commits get new SHAs even
      # when nothing actually changed. Copying the rebase skip's "target
      # moved past the remote tip" check would reject legitimate
      # up-to-date squashes, so require a rewrite-specific structural
      # signal instead: either the rewritten range has fewer commits than
      # the remote range (a squash) or HEAD's final tree differs from
      # origin/BRANCH's (a redo). If neither holds, local HEAD is
      # structurally indistinguishable from a reconstruction of
      # origin/BRANCH — nothing was actually rewritten, so there is
      # nothing to verify or skip on this path.
      REWRITE_LOCAL_COUNT="$(git rev-list --count "${REWRITE_FORK_POINT}..HEAD" 2>/dev/null)" || REWRITE_LOCAL_COUNT="0"
      REWRITE_REMOTE_COUNT="$(git rev-list --count "${REWRITE_FORK_POINT}..origin/${BRANCH}" 2>/dev/null)" || REWRITE_REMOTE_COUNT="0"
      REWRITE_LOCAL_TREE="$(git rev-parse "HEAD^{tree}" 2>/dev/null)" || REWRITE_LOCAL_TREE=""
      REWRITE_REMOTE_TREE="$(git rev-parse "origin/${BRANCH}^{tree}" 2>/dev/null)" || REWRITE_REMOTE_TREE=""
      if [ "${REWRITE_LOCAL_COUNT}" -lt "${REWRITE_REMOTE_COUNT}" ] \
        || [ "${REWRITE_LOCAL_TREE}" != "${REWRITE_REMOTE_TREE}" ]; then
        # A genuine rewrite is on HEAD. What "safe" means depends on which
        # rewrite was requested:
        #
        #   - Squash (and not also reset — an ambiguous combined phrase
        #     falls through to the stricter redo/reset check below) now
        #     targets the whole PR: fix-agent, code-agent, and human commits
        #     alike are intentionally combined into one commit (agents/fix.md
        #     "Rewrite fix-agent history" — "the end result should be a
        #     single-commit PR"). Per-commit preservation is structurally
        #     impossible to satisfy for a real squash of more than one
        #     commit, so it is not the right safety property here. The
        #     property that matters is that the promised outcome actually
        #     happened: exactly one commit sits between the target branch
        #     and HEAD. This also bounds what a "manual squash" (reset to
        #     the merge base and hand-reimplement, used when squash+rebase
        #     conflicts make a mechanical `git reset --soft` impractical)
        #     could smuggle in: whatever it is, it is confined to the one
        #     commit that already passed the secret scan and pre-commit
        #     gate above.
        #   - Redo/reset only discards the contiguous fix-agent suffix, so
        #     every non-fix-agent commit below it must still be preserved
        #     intact — same check as before.
        # Refuse to publish on failure regardless — even if the rebase-skip
        # above already authorized skipping replay for an unrelated reason
        # (target-advance rebase).
        if [ "${HUMAN_SQUASH_REQUESTED}" = "true" ] && [ "${HUMAN_RESET_REQUESTED}" = "false" ]; then
          REWRITE_TARGET_COUNT="$(git rev-list --count "${TRUSTED_TARGET_SHA}..HEAD" 2>/dev/null)" || REWRITE_TARGET_COUNT="-1"
          if [ "${REWRITE_TARGET_COUNT}" = "1" ]; then
            if [ "${SKIP_REMOTE_REBASE}" = "false" ]; then
              SKIP_REMOTE_REBASE=true
              echo "Local HEAD has rewritten authorized agent history and has diverged from origin/${BRANCH} — skipping rebase onto origin/${BRANCH} to preserve the agent history rewrite"
            fi
          else
            post_fail_to_pr push-rejected \
              "Refusing to publish squash: a human /fs-fix squash request must produce exactly one commit ahead of the pinned target (the whole PR as a single commit), but found ${REWRITE_TARGET_COUNT}."
          fi
        elif history_rewrite_preserves_remote_human_commits; then
          if [ "${SKIP_REMOTE_REBASE}" = "false" ]; then
            SKIP_REMOTE_REBASE=true
            echo "Local HEAD has rewritten authorized agent history and has diverged from origin/${BRANCH} — skipping rebase onto origin/${BRANCH} to preserve the agent history rewrite"
          fi
        else
          post_fail_to_pr push-rejected \
            "Refusing to publish history rewrite: a human-authored commit on origin/${BRANCH} is not an ancestor of local HEAD, or the agent git identity is unavailable. The authorized range is the contiguous fix-agent suffix at HEAD; human-authored commits must be preserved."
        fi
      elif [ "${SKIP_REMOTE_REBASE}" = "false" ]; then
        echo "history_rewritten is set but local HEAD is structurally indistinguishable from origin/${BRANCH} (same commit count and tree) — treating as a GitLab reconstruction rather than a genuine rewrite, and falling through to rebase onto origin/${BRANCH}"
      fi
    fi
    # General fast-forward skip (issue #1323): when the freshly fetched
    # origin/${BRANCH} is already an ancestor of HEAD, the plain push below
    # is a fast-forward and the replay has nothing to reconcile. Running it
    # anyway is harmful whenever HEAD carries a merge commit (e.g. the agent
    # merged the target to reconcile a stale base): a default `git rebase`
    # drops the merge and replays target-side history onto the old PR tip,
    # either re-hitting the conflict the agent already resolved or silently
    # inflating the PR. This uses runner-computed ancestry only — no
    # sandbox-written flag — and is a no-op for linear histories. GitLab
    # reconstructions have diverged SHAs, never satisfy it, and keep
    # falling through to the replay.
    if [ "${SKIP_REMOTE_REBASE}" = "false" ] \
      && git merge-base --is-ancestor "origin/${BRANCH}" HEAD 2>/dev/null; then
      SKIP_REMOTE_REBASE=true
      echo "origin/${BRANCH} is already an ancestor of local HEAD — skipping rebase onto origin/${BRANCH} (push is a fast-forward)"
    fi
    # Unauthorized agent rebase (issue #2054): the agent recorded
    # rebased_onto_target and HEAD contains the target tip that the remote PR
    # tip lacks, but no skip above authorized publishing that rebase.
    # Replaying origin/${BRANCH}..HEAD onto the stale remote tip would then
    # re-apply the target branch's own commits onto the PR: it either
    # conflicts (and the failure would wrongly blame the remote branch) or
    # silently inflates the PR with target-side commits. Fail fast instead.
    # The target may have advanced since the agent rebased, so origin/TARGET
    # need not be an ancestor of HEAD; use the fork point of HEAD from the
    # target (the target commit the agent actually rebased onto) instead.
    if [ "${SKIP_REMOTE_REBASE}" = "false" ] \
      && [ "${AGENT_REBASED_ONTO_TARGET}" = "true" ]; then
      REBASED_TARGET_POINT="$(git merge-base HEAD "origin/${TARGET_BRANCH}" 2>/dev/null || true)"
    else
      REBASED_TARGET_POINT=""
    fi
    if [ -n "${REBASED_TARGET_POINT}" ] \
      && ! git merge-base --is-ancestor "${REBASED_TARGET_POINT}" "origin/${BRANCH}" 2>/dev/null; then
      UNAUTHORIZED_REBASE_MSG="Agent rebased onto target branch (${TARGET_BRANCH}), but runner authorization checks failed (HUMAN_REBASE_REQUESTED=${HUMAN_REBASE_REQUESTED}, FORGE_PR_HAS_CONFLICT=${FORGE_PR_HAS_CONFLICT}, FIX_CONFLICT_STRATEGY=${FIX_CONFLICT_STRATEGY}). Pre-push replay onto origin/${BRANCH} aborted to prevent merge collision."
      gha_echo error "${UNAUTHORIZED_REBASE_MSG}" >&2
      post_fail_to_pr push-rejected "${UNAUTHORIZED_REBASE_MSG}"
    fi
    if [ "${SKIP_REMOTE_REBASE}" = "false" ]; then
      echo "Rebasing local ${BRANCH} onto origin/${BRANCH}..."
      REBASE_OUTPUT="$(git rebase "origin/${BRANCH}" 2>&1)" && REBASE_RC=0 || REBASE_RC=$?
      if [ "${REBASE_RC}" -ne 0 ]; then
        print_sanitized_gha_log "${REBASE_OUTPUT}"
        git rebase --abort 2>/dev/null || true
        post_fail_to_pr push-rejected \
          "Could not rebase local '${BRANCH}' onto origin/${BRANCH}: the remote branch has commits that conflict with the agent's changes. Resolve the conflict on the PR/MR and re-run /fs-fix.
${REBASE_OUTPUT}"
      fi
      print_sanitized_gha_log "${REBASE_OUTPUT}"
    fi
  elif echo "${FETCH_OUTPUT}" | grep -qi "couldn't find remote ref"; then
    echo "Remote branch ${BRANCH} not found — skipping rebase"
    print_sanitized_gha_log "${FETCH_OUTPUT}"
  else
    print_sanitized_gha_log "${FETCH_OUTPUT}"
    post_fail_to_pr push-rejected \
      "Could not fetch remote branch '${BRANCH}' before rebase: ${FETCH_OUTPUT}"
  fi

  # Plain push first. Falls back to --force-with-lease when the push
  # is rejected (non-fast-forward), which happens after a rebase, squash,
  # or reset — the agent rewrote history so the remote branch diverged.
  # force-with-lease is safe: it still rejects if someone else pushed in
  # the meantime.
  #
  # Finding threads (issue #2195) need the commit the push published and the
  # PR head it replaced: GitHub moves the PR head some seconds after a push.
  FIX_PRE_PUSH_HEAD_SHA="$(git rev-parse -q --verify "refs/remotes/origin/${BRANCH}" 2>/dev/null || true)"
  FORGE_PUSHED_SHA_FILE="$(mktemp)"
  echo "Pushing branch ${BRANCH}..."
  PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" 2>&1)" && PUSH_RC=0 || PUSH_RC=$?
  print_sanitized_gha_log "${PUSH_OUTPUT}"

  if [ "${PUSH_RC}" -ne 0 ]; then
    if echo "${PUSH_OUTPUT}" | "${_POST_FAILURE_GREP}" -qi "non-fast-forward\|rejected\|fetch first\|not a fast forward"; then
      gha_echo warning "Plain push failed (non-fast-forward) — retrying with --force-with-lease"
      FORCE_PUSH_OUTPUT=""
      if ! FORCE_PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" --force-with-lease 2>&1)"; then
        print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
        PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}")"
        FIX_RECOVERY_PUSH_FAILED=true
        post_fail_to_pr "${PUSH_CATEGORY}" "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}"
      fi
      print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
    else
      PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}")"
      FIX_RECOVERY_PUSH_FAILED=true
      post_fail_to_pr "${PUSH_CATEGORY}" "${PUSH_OUTPUT}"
    fi
  fi
  echo "Branch ${BRANCH} pushed successfully"
fi

# ---------------------------------------------------------------------------
# 5. Process structured output (agent-result.json)
# ---------------------------------------------------------------------------
forge_setup_push_token "${PUSH_TOKEN}"

signoff_note_fallback() {
  if [ "${SIGNOFF_STRIPPED}" = "true" ] && declare -F forge_post_pr_comment >/dev/null; then
    forge_retry_transient forge_post_pr_comment "${PR_NUMBER}" \
      "Removed a Signed-off-by trailer from ${SIGNOFF_STRIPPED_COUNT} agent commit(s)." \
      || gha_echo warning "Could not post the Signed-off-by strip note to PR #${PR_NUMBER}"
  fi
}

if [ -z "${RESULT_FILE}" ]; then
  gha_echo warning "No agent-result.json found — skipping summary comment"
  signoff_note_fallback
else
  if declare -F process_fix_result_py >/dev/null 2>&1; then
    _pfr_companion="$(mktemp "${HOME}/pin-companion.XXXXXX")" \
      || post_fail_to_pr setup-error "embedded process-fix-result.py: mktemp failed"
    process_fix_result_py > "${_pfr_companion}" \
      || post_fail_to_pr setup-error "embedded process-fix-result.py: write failed"
    _pfr_actual_sha="$(trusted_sha256 "${_pfr_companion}" 2>/dev/null || true)"
    if [[ -z "${PROCESS_FIX_RESULT_SHA256:-}" || "${_pfr_actual_sha}" != "${PROCESS_FIX_RESULT_SHA256}" ]]; then
      rm -f "${_pfr_companion}"
      post_fail_to_pr setup-error "embedded process-fix-result.py: SHA-256 verification failed"
    fi
  else
    _pfr_companion="$(pinned_path companion)" || post_fail_to_pr gate-tamper "companion pin verification failed"
  fi
  _pfr_result="$(pinned_path result)" || post_fail_to_pr gate-tamper "result pin verification failed"
  _pfr_schema=""
  if [ -n "${FULLSEND_OUTPUT_SCHEMA:-}" ]; then
    _pfr_schema="$(pinned_path schema)" || post_fail_to_pr gate-tamper "schema pin verification failed"
  fi
  _pfr_manifest=""
  if [ -n "${_manifest_src}" ]; then
    _pfr_manifest="$(pinned_path manifest)" || post_fail_to_pr gate-tamper "manifest pin verification failed"
  fi

  if [ "${NO_PUSH}" = "false" ]; then
    gitleaks_bin >/dev/null 2>&1 || install_gitleaks || post_fail_to_pr setup-error "gitleaks unavailable for result-file secret scan"
  elif jq -e '(.pr_title // "") != "" or (.pr_body // "") != "" or any(.actions[]?; (.disposition // "") != "")' "${_pfr_result}" >/dev/null 2>&1 \
    && ! gitleaks_bin >/dev/null 2>&1; then
    install_gitleaks || gha_echo warning "Could not install gitleaks — proposed PR metadata and finding-thread replies will not be applied"
  fi

  FIX_RESULT_SECRET_SCAN=skipped
  _pfr_gl_bin=""
  if _pfr_gl_bin="$(gitleaks_bin 2>/dev/null)" && [ -n "${_pfr_gl_bin}" ]; then
    echo "Scanning agent-result.json for secrets before posting..."
    SCAN_DIR="$(mktemp -d)"
    cp "${_pfr_result}" "${SCAN_DIR}/agent-result.json"
    jq -r '(.pr_title // "") | strings' "${_pfr_result}" > "${SCAN_DIR}/pr_title.txt" 2>/dev/null || true
    jq -r '(.pr_body // "") | strings' "${_pfr_result}" > "${SCAN_DIR}/pr_body.txt" 2>/dev/null || true
    jq -r '.actions[]? | (.description // ""), (.reason // "") | strings' "${_pfr_result}" \
      > "${SCAN_DIR}/actions.txt" 2>/dev/null || true
    if ! gitleaks_scan_files "${SCAN_DIR}" >/dev/null 2>&1; then
      rm -rf "${SCAN_DIR}"
      post_fail_to_pr secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
    fi
    rm -rf "${SCAN_DIR}"
    FIX_RESULT_SECRET_SCAN=passed
  elif [ "${NO_PUSH}" = "false" ]; then
    post_fail_to_pr setup-error "gitleaks unavailable for result-file secret scan"
  fi

  FIX_PUBLISHED_HEAD_SHA=""
  if [ "${FULLSEND_FORGE}" = "github" ]; then
    if [ "${NO_PUSH}" = "true" ]; then
      FIX_PUBLISHED_HEAD_SHA="$(git rev-parse HEAD 2>/dev/null || true)"
    else
      FIX_PUBLISHED_HEAD_SHA="$(cat "${FORGE_PUSHED_SHA_FILE}" 2>/dev/null || true)"
      rm -f "${FORGE_PUSHED_SHA_FILE}"
      [ -n "${FIX_PUBLISHED_HEAD_SHA}" ] \
        || gha_echo warning "Could not tell which commit the push published — finding threads are not reconciled"
    fi
  fi

  echo "Processing agent-result.json: ${RESULT_FILE}"
  PROCESS_EXIT=0
  (
    set +x
    if [ "${FULLSEND_FORGE}" = "github" ]; then
      if [ -n "${GH_TOKEN:-}" ]; then
        export GH_TOKEN
        if [ -n "${GH_HOST:-}" ]; then
          # shellcheck disable=SC2030,SC2031 # enterprise token vars are scoped to process-fix-result.py on purpose
          export GH_ENTERPRISE_TOKEN="${GH_TOKEN}"
          # shellcheck disable=SC2030,SC2031 # enterprise token vars are scoped to process-fix-result.py on purpose
          export GITHUB_ENTERPRISE_TOKEN="${GH_TOKEN}"
        else
          unset GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
        fi
      else
        unset GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
      fi
    else
      export GITLAB_TOKEN
    fi
    export SIGNOFF_STRIPPED_COUNT FIX_RESULT_SECRET_SCAN FIX_PUBLISHED_HEAD_SHA
    export FIX_PRE_PUSH_HEAD_SHA="${FIX_PRE_PUSH_HEAD_SHA:-}"
    export FIX_FINDING_THREADS_MANIFEST="${_pfr_manifest}"
    export GITLEAKS_BIN="${_pfr_gl_bin}"
    if [ -n "${_pfr_schema}" ]; then export FULLSEND_OUTPUT_SCHEMA="${_pfr_schema}"; fi
    exec python3 -I "${_pfr_companion}" "${_pfr_result}" "${REPO_FULL_NAME}" "${PR_NUMBER}"
  ) || PROCESS_EXIT=$?
  if [ "${PROCESS_EXIT}" -eq 1 ]; then
    post_fail_to_pr process-output-failed \
      "process-fix-result.py failed with exit code 1 (bad input) for PR #${PR_NUMBER} in ${REPO_FULL_NAME}"
  elif [ "${PROCESS_EXIT}" -ne 0 ]; then
    gha_echo warning "process-fix-result.py exited ${PROCESS_EXIT} — continuing with labels/summary"
  fi
fi

# ---------------------------------------------------------------------------
# 6. Iteration-cap warning label
# ---------------------------------------------------------------------------
ITERATION="${FIX_ITERATION:-1}"
BOT_CAP="${ITERATION_CAP:-5}"

# Per-PR automatic fix budget (issue #1680): mirror pre-fix so the
# needs-human warning and summary use the same tightened bot cap that
# pre-fix enforces. Read live; a failed read keeps the configured cap.
FIX_BUDGET=""
if is_bot_user "${TRIGGER_SOURCE}"; then
  if PR_LABELS_LIVE="$(forge_get_pr_labels "${PR_NUMBER}")"; then
    FIX_BUDGET="$(fix_budget_from_labels "${PR_LABELS_LIVE}" "${BOT_CAP}")"
  else
    gha_echo warning "Could not read PR labels — any per-PR fix budget label is ignored for this run"
  fi
fi
BOT_CAP="${FIX_BUDGET:-${BOT_CAP}}"
WARN_THRESHOLD=$(( BOT_CAP - 1 ))

# The needs-human label is based on the bot cap — it signals that the
# autonomous review→fix loop needs human direction. Human-triggered /fs-fix
# runs have a separate, higher cap (ITERATION_CAP_HUMAN).
if [ "${ITERATION}" -ge "${WARN_THRESHOLD}" ] && is_bot_user "${TRIGGER_SOURCE}"; then
  if [ -n "${FIX_BUDGET}" ]; then
    gha_echo warning "Fix iteration ${ITERATION} is approaching the per-PR automatic fix budget of ${BOT_CAP} set by budget labels: ${FIX_BUDGET}"
  else
    gha_echo warning "Fix iteration ${ITERATION} is approaching bot cap of ${BOT_CAP}"
  fi
  forge_create_label "fs:fix:needs-human" "Agent loop needs human intervention" "D93F0B"
  # shellcheck disable=SC2153
  forge_add_pr_label "${PR_NUMBER}" "fs:fix:needs-human"
fi

# ---------------------------------------------------------------------------
# 7. Summary
# ---------------------------------------------------------------------------
echo ""
echo "Fix post-script complete:"
echo "  Branch: ${BRANCH:-none}"
echo "  PR: #${PR_NUMBER}"
if [ "${NO_PUSH}" = "true" ]; then echo "  Pushed: no"; else echo "  Pushed: yes"; fi
echo "  Trigger: ${TRIGGER_SOURCE}"
if is_bot_user "${TRIGGER_SOURCE}" && [ -n "${FIX_BUDGET}" ]; then
  echo "  Iteration: ${ITERATION} of ${BOT_CAP} (bot cap, lowered by budget labels: ${FIX_BUDGET})"
elif is_bot_user "${TRIGGER_SOURCE}"; then
  echo "  Iteration: ${ITERATION} of ${BOT_CAP} (bot cap)"
else
  echo "  Iteration: ${ITERATION} of ${ITERATION_CAP_HUMAN:-10} (human cap, total across bot+human)"
fi
exit
}
