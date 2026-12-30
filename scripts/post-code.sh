#!/bin/bash
# GENERATED from post-code.src.sh — DO NOT EDIT. Run: make script-build
{ # bundle-sh: parse-whole-file — the closing brace is the last line
# bundle-sh: parse-whole-file
# Post-script: push the agent's commit and create a PR/MR.
#
# Runs on the CI runner AFTER the sandbox is destroyed.
# This script has write access to the target repo — it is the most
# security-sensitive component in the pipeline.
#
# Security layers (defense-in-depth):
#   1. Authoritative secret scan — final gate before any push
#   2. Authoritative pre-commit — run repo hooks on changed files
#   3. Branch validation — refuse to push main/master
#   4. Token isolation — PUSH_TOKEN never enters the sandbox
#
# Pre-commit tool deps are auto-installed from .pre-commit-tools.yaml
# before step 2 to ensure hooks have the binaries they need.
#
# Protected-path enforcement lives in post-review.sh: the review agent
# cannot approve PRs that touch sensitive paths (e.g. .github/, CODEOWNERS,
# agents/). The code agent is free to propose changes to any path.
#
# Required environment variables:
#   PUSH_TOKEN        — token with write scopes on target repo
#                       GitHub: contents:write + issues:write + pull-requests:write
#                       GitLab: api scope (project or personal access token)
#   REPO_FULL_NAME    — owner/repo or group/project path
#   ISSUE_NUMBER      — issue number (GitHub) or IID (GitLab); not required
#                       when the source tracker differs from FULLSEND_FORGE
#   FULLSEND_FORGE    — "github" or "gitlab"
#   REPO_DIR          — path to extracted repo (default: current directory)
#
# Jira-sourced runs (FULLSEND_TRACKER or FULLSEND_WORK_ITEM_SOURCE is "jira")
# also need FULLSEND_WORK_ITEM_URL, JIRA_TOKEN, and FULLSEND_DIR (whose
# config.yaml holds tracker.jira for the fullsend CLI) to write the
# code-stage update and PR/MR URL, or the no-PR or failure outcome, to the
# Jira issue. JIRA_USER_EMAIL is optional: when set, the write uses bot-user
# Basic auth; when unset or empty, service-account Bearer auth.
# FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET can replace
# JIRA_TOKEN (service-account OAuth 2.0 client credentials); setting both
# modes fails the Jira write. JIRA_BASE_URL is optional and
# cross-checked against the work-item URL. GitLab targets take the GitLab
# host from CI_SERVER_HOST.
#
# Optional environment variables:
#   CODE_JIRA_PR_READY_TRANSITION — named Jira transition after an open, non-draft
#                       PR/MR is confirmed; "off" (default) disables it
#   PUSH_TOKEN_SOURCE — "github-app" (for logging; default: unknown)
#   CODE_ALLOWED_TARGET_BRANCHES
#                     — comma-separated list of branches the agent may target,
#                       or "*" for any. When unset, only the repo's default
#                       branch is allowed. (default: auto-detected)
#   POST_FAILURE_DETAIL_MAX_LINES
#                     — max lines of failure detail in issue/PR comments (default: 30)
#   CODE_AUTO_MERGE    — "true" to enable auto-merge on the PR/MR after
#                        creation. (default: "" — disabled)
#   CODE_AUTO_MERGE_METHOD
#                      — merge method for auto-merge: "squash", "rebase", or
#                        "merge". When unset, auto-detected from the repo's
#                        allowed merge methods (prefers squash). Ignored
#                        unless CODE_AUTO_MERGE is "true". Omitted
#                        automatically when target branch uses a merge queue.
#                        (default: auto-detected)
#
# Exit codes:
#   0  — branch pushed and PR/MR created, OR agent determined nothing to do
#   1  — validation failure or error (nothing pushed), including a
#        timeout-killed run that left uncommitted work and no commit;
#        also when a Jira-sourced run cannot write its stage update to Jira
#        (the PR/MR already exists on the code host)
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

_CR_STASH_FIXED=" PUSH_TOKEN GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_WORKFLOW_TOKEN REVIEW_TOKEN GITLAB_TOKEN CI_JOB_TOKEN FULLSEND_JOB_TOKEN FULLSEND_FORGE_TOKEN FULLSEND_GITLAB_POLLER_TOKEN FULLSEND_GITLAB_ANALYST_TOKEN FULLSEND_GITLAB_CODER_TOKEN FULLSEND_BOT_ROLE_TOKEN FULLSEND_DISPATCH_SECRET FULLSEND_ID_TOKEN CI_REPOSITORY_URL CI_REGISTRY_PASSWORD CI_DEPENDENCY_PROXY_PASSWORD ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_RUNTIME_TOKEN GOOGLE_APPLICATION_CREDENTIALS GCP_OIDC_TOKEN_FILE FULLSEND_GCP_OIDC_URL FULLSEND_GCP_OIDC_AUTH_FILE CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE OTEL_EXPORTER_OTLP_HEADERS JIRA_TOKEN JIRA_USER_EMAIL FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET FULLSEND_JIRA_ORIGIN_HMAC_KEY "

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

# Keep the signing key in the trusted shell only. Remove it from the process
# environment before any later helper, forge client, hook, or CLI is launched.
_jira_origin_key_xtrace=0; [[ $- == *x* ]] && _jira_origin_key_xtrace=1; set +x
_jira_origin_hmac_key_saved="${FULLSEND_JIRA_ORIGIN_HMAC_KEY:-}"
unset FULLSEND_JIRA_ORIGIN_HMAC_KEY
export -n _jira_origin_hmac_key_saved
if (( _jira_origin_key_xtrace && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
unset _jira_origin_key_xtrace

_jira_token_saved="${JIRA_TOKEN:-}"
_jira_email_saved="${JIRA_USER_EMAIL:-}"
_jira_client_id_saved="${FULLSEND_JIRA_CLIENT_ID:-}"
_jira_client_secret_saved="${FULLSEND_JIRA_CLIENT_SECRET:-}"

# Register the push tokens with the runner's log masker before anything can
# expand them. ::add-mask:: is GHA-only.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  _tok_mask_xtrace=0; [[ $- == *x* ]] && _tok_mask_xtrace=1; set +x
  if [ -n "${PUSH_TOKEN:-}" ]; then echo "::add-mask::${PUSH_TOKEN}"; fi
  if [ -n "${GITLAB_TOKEN:-}" ]; then echo "::add-mask::${GITLAB_TOKEN}"; fi
  if (( _tok_mask_xtrace && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
  unset _tok_mask_xtrace
fi

SCRIPT_DIR_POST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
# shellcheck source=lib/pr-assignee.lib.sh
# BEGIN bundled: lib/pr-assignee.lib.sh
# pr-assignee.lib.sh — Resolve and assign a human owner for code-agent PRs.
#
# Source from post-code.src.sh (after post-failure-report.lib.sh for gha_echo):
#   source "${SCRIPT_DIR}/lib/pr-assignee.lib.sh"
#
# Precedence (first human match wins):
#   1. Most recent human /fs-code commenter on the issue (API lookup)
#   2. First human issue assignee
#   3. Human issue author
#
# Never assigns bots or GitHub Apps. Assignment is best-effort.
# No workflow TRIGGER_SOURCE plumbing required.

# shellcheck shell=bash

[[ -n "${PR_ASSIGNEE_SH_LOADED:-}" ]] && return 0
PR_ASSIGNEE_SH_LOADED=1

# Return 0 when login looks like a human GitHub user (not a bot/App).
is_human_github_user() {
  local login="${1:-}"
  if [[ -z "${login}" ]]; then
    return 1
  fi
  case "${login}" in
    app/*|dependabot) return 1 ;;
  esac
  if [[ "${login}" =~ \[bot\]$ ]]; then
    return 1
  fi
  return 0
}

# From a REST comments JSON array, return the most recent human /fs-code invoker.
# Accepts REST shape ({user.login, body}) or GraphQL-ish ({author.login, body}).
# Matches dispatch.yml: first word of the first line is /fs-code (leading
# whitespace ignored, same as awk '{print $1}').
find_fs_code_invoker() {
  local comments_json="${1:-}"
  if [[ -z "${comments_json}" || "${comments_json}" == "null" ]]; then
    return 1
  fi

  local login
  login="$(echo "${comments_json}" | jq -r '
    def is_bot:
      (. == "dependabot") or startswith("app/") or test("\\[bot\\]$");
    # Guard [0] // "" so null/missing bodies do not abort the whole filter.
    def first_word:
      ((. // "") | split("\n")[0] // "" | gsub("\r$"; "")
        | sub("^[[:space:]]+"; "") | split(" ")[0] // "");
    [
      .[]
      | (.user.login // .author.login // "") as $login
      | select(($login | length > 0) and ($login | is_bot | not))
      | select((.body | first_word) == "/fs-code")
      | $login
    ] | last // empty
  ' 2>/dev/null || true)"

  if [[ -n "${login}" ]]; then
    echo "${login}"
    return 0
  fi
  return 1
}

# Resolve a human assignee from comments JSON + issue JSON.
# Prints the login on stdout, or nothing when no human matches.
# Args: comments_json issue_json
resolve_pr_assignee_from_context() {
  local comments_json="${1:-}"
  local issue_json="${2:-}"

  local invoker
  invoker="$(find_fs_code_invoker "${comments_json}" || true)"
  if is_human_github_user "${invoker}"; then
    echo "${invoker}"
    return 0
  fi

  if [[ -z "${issue_json}" ]]; then
    return 1
  fi

  local human_assignee
  human_assignee="$(echo "${issue_json}" | jq -r '
    [(.assignees // [])[]? | .login? // empty | select(
      (. | length > 0) and
      (startswith("app/") | not) and
      (test("\\[bot\\]$") | not) and
      (. != "dependabot")
    )] | .[0] // empty
  ' 2>/dev/null || true)"
  if [[ -n "${human_assignee}" ]]; then
    echo "${human_assignee}"
    return 0
  fi

  local author_login
  author_login="$(echo "${issue_json}" | jq -r '.author.login? // empty' 2>/dev/null || true)"
  if is_human_github_user "${author_login}"; then
    echo "${author_login}"
    return 0
  fi

  return 1
}

# Emit a runner warning through gha_echo when available (sanitizes :: / %0A / %0D).
# Never fall back to raw "::warning::" interpolation — that invites workflow-command injection.
_pr_assignee_warn() {
  if declare -F gha_echo >/dev/null 2>&1; then
    gha_echo warning "$*"
  else
    echo "warning: $*" >&2
  fi
}

# Fetch issue comments (paginated REST) as a single JSON array. Best-effort.
fetch_issue_comments_json() {
  if declare -F forge_get_issue_comments >/dev/null 2>&1; then
    forge_get_issue_comments
    return 0
  fi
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

# Resolve using issue comments + assignees/author via forge API.
resolve_pr_assignee() {
  local comments_json issue_json
  comments_json="$(fetch_issue_comments_json)"
  if declare -F forge_get_issue_details >/dev/null 2>&1; then
    issue_json="$(forge_get_issue_details || true)"
  else
    issue_json="$(gh issue view "${ISSUE_NUMBER}" --repo "${REPO_FULL_NAME}" \
      --json assignees,author 2>/dev/null || true)"
  fi
  resolve_pr_assignee_from_context "${comments_json}" "${issue_json}"
}

# Best-effort PR assignee: skip when the PR already has assignees.
# Requires REPO_FULL_NAME; uses gha_echo when available.
# Note: parameter is target_pr (not pr_number) to avoid SC2153 against PR_NUMBER
# from post-failure-report.lib.sh once both libs are bundled into post-code.sh.
maybe_assign_pr() {
  local target_pr="$1"
  local existing_count
  if declare -F forge_get_pr_details >/dev/null 2>&1; then
    local pr_json
    pr_json="$(forge_get_pr_details "${target_pr}" "assignees" 2>/dev/null)" || {
      _pr_assignee_warn "Could not read assignees for PR #${target_pr} — skipping assignment"
      return 0
    }
    existing_count="$(echo "${pr_json}" | jq '[.assignees // .assignee // [] | if type == "array" then .[] else . end] | length' 2>/dev/null || echo "0")"
  else
    if ! existing_count="$(gh pr view "${target_pr}" --repo "${REPO_FULL_NAME}" \
      --json assignees --jq '.assignees | length' 2>/dev/null)"; then
      _pr_assignee_warn "Could not read assignees for PR #${target_pr} — skipping assignment"
      return 0
    fi
  fi
  if [[ "${existing_count}" != "0" ]]; then
    echo "PR #${target_pr} already has assignees — skipping assignment"
    return 0
  fi

  local assignee
  assignee="$(resolve_pr_assignee || true)"
  if [[ -z "${assignee}" ]]; then
    echo "No human assignee candidate — leaving PR #${target_pr} unassigned"
    return 0
  fi
  # Defense-in-depth: only pass login-shaped values to the forge assign API.
  if [[ ! "${assignee}" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    _pr_assignee_warn "Unexpected assignee format '${assignee}' — skipping assignment"
    return 0
  fi

  echo "Assigning PR #${target_pr} to ${assignee}..."
  if declare -F forge_assign_pr >/dev/null 2>&1; then
    forge_assign_pr "${target_pr}" "${assignee}"
  else
    local assign_err
    assign_err="$(gh pr edit "${target_pr}" --repo "${REPO_FULL_NAME}" \
      --add-assignee "${assignee}" 2>&1)" || {
      _pr_assignee_warn "Failed to assign PR #${target_pr} to ${assignee} — continuing"
      if [[ -n "${assign_err}" ]]; then
        _pr_assignee_warn "${assign_err}"
      fi
    }
  fi
}
# END bundled: lib/pr-assignee.lib.sh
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
# shellcheck source=lib/jira-auth.lib.sh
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

# SCRIPT_DIR is used by code-ops.lib.sh dispatcher to locate forge-specific
# ops libraries. Not directly referenced in this file.
# shellcheck disable=SC2034
SCRIPT_DIR="${SCRIPT_DIR_POST}"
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
# (already bundled: lib/forge-transient-retry.lib.sh)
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
# shellcheck source=lib/labels.lib.sh
# BEGIN bundled: lib/labels.lib.sh
# labels.lib.sh — Mandatory label management for fullsend agent scripts.
#
# Provides forge_ensure_label() which creates mandatory dispatch labels
# by delegating to forge_create_label(). Non-mandatory labels are silently
# skipped (no-op).

# shellcheck shell=bash

[[ -n "${LABELS_SH_LOADED:-}" ]] && return 0
LABELS_SH_LOADED=1

MANDATORY_LABELS=(
  "ready-for-review" "ready-to-code" "ready-for-triage"
  "fs:review:ready" "fs:code:ready" "fs:triage:ready"
)

_labels_mandatory_defaults() {
  printf '%s\t%s\t%s\n' \
    "ready-for-review" "Triggers review agent dispatch" "0E8A16" \
    "ready-to-code" "Triggers code agent dispatch" "0E8A16" \
    "ready-for-triage" "Triggers triage agent dispatch" "0E8A16" \
    "fs:review:ready" "Triggers review agent dispatch" "0E8A16" \
    "fs:code:ready" "Triggers code agent dispatch" "0E8A16" \
    "fs:triage:ready" "Triggers triage agent dispatch" "0E8A16"
}

forge_ensure_label() {
  local name="$1"
  local description="${2:-}"
  local color="${3:-}"

  local is_mandatory=false
  local m
  for m in "${MANDATORY_LABELS[@]}"; do
    [[ "${m}" == "${name}" ]] && is_mandatory=true && break
  done
  if [[ "${is_mandatory}" != "true" ]]; then
    return 0
  fi

  if [[ -z "${description}" || -z "${color}" ]]; then
    local line
    line=$(_labels_mandatory_defaults | grep "^${name}	" || true)
    if [[ -n "${line}" ]]; then
      [[ -z "${description}" ]] && description=$(printf '%s' "${line}" | cut -f2)
      [[ -z "${color}" ]] && color=$(printf '%s' "${line}" | cut -f3)
    fi
  fi

  # forge_create_label uses upsert semantics (--force on GitHub, 409-ignore
  # on GitLab).  This intentionally overwrites any admin-customized
  # description/color — mandatory labels are agent-managed.
  forge_create_label "${name}" "${description}" "${color}"
}
# END bundled: lib/labels.lib.sh

# Pin the trusted fullsend CLI and Jira config layers at entry.
_jira_fullsend_pinned=0
_jira_fullsend_reason=""
if [[ -r "/proc/${PPID}/exe" && -r "/proc/${PPID}/comm" ]] \
   && [[ "$(cat "/proc/${PPID}/comm" 2>/dev/null || true)" == "fullsend" ]]; then
  if pin_file fullsend-cli "/proc/${PPID}/exe"; then _jira_fullsend_pinned=1; fi
fi
if (( ! _jira_fullsend_pinned )); then
  _fs_cand="$(trusted_tool_path fullsend 2>/dev/null || true)"
  if [[ -n "${_fs_cand}" ]]; then
    _fs_real="$(command -p readlink -f -- "${_fs_cand}" 2>/dev/null || printf '%s' "${_fs_cand}")"
    if pin_file fullsend-cli "${_fs_real}"; then _jira_fullsend_pinned=1; fi
  else
    _fs_orig=""
    if [[ -n "${TRUSTED_TOOLS_START_PATH:-}" ]]; then
      _fs_orig="$(PATH="${TRUSTED_TOOLS_START_PATH}" command -v fullsend 2>/dev/null || true)"
    fi
    if [[ "${_fs_orig}" == /* ]]; then
      _jira_fullsend_reason="fullsend CLI in ${_fs_orig%/*} is excluded from the trusted PATH"
    else
      _jira_fullsend_reason="fullsend CLI not found on trusted PATH"
    fi
  fi
  unset _fs_cand _fs_real _fs_orig
fi

_jira_config_pinned=0
_jira_config_reason=""
if [[ -n "${FULLSEND_DIR:-}" ]]; then
  if [[ "${FULLSEND_DIR}" != /* ]]; then
    _jira_config_reason="Jira update skipped: FULLSEND_DIR ('${FULLSEND_DIR}') is a relative path. Set FULLSEND_DIR to the absolute path of the .fullsend directory, as the stock code harness does (env.runner: FULLSEND_DIR: \"\${FULLSEND_DIR}\")."
  elif [[ ! -e "${FULLSEND_DIR}/config.yaml" && ! -L "${FULLSEND_DIR}/config.yaml" \
       && ! -e "${FULLSEND_DIR}/config.base.yaml" && ! -L "${FULLSEND_DIR}/config.base.yaml" ]]; then
    _jira_config_reason="Jira update skipped: '${FULLSEND_DIR}' has neither config.yaml nor config.base.yaml. Set FULLSEND_DIR to the absolute path of the .fullsend directory."
  elif pin_file fullsend-config "${FULLSEND_DIR}/config.yaml" \
       && pin_file fullsend-config-base "${FULLSEND_DIR}/config.base.yaml"; then
    _jira_config_pinned=1
  fi
fi

_jira_run_fullsend() {
  if (( ! _jira_fullsend_pinned )); then
    gha_echo error "${_jira_fullsend_reason:-fullsend CLI not found}; cannot write to Jira"
    return 1
  fi
  if (( ! _jira_config_pinned )); then
    gha_echo error "${_jira_config_reason:-FULLSEND_DIR config could not be pinned (missing or non-regular file); cannot write to Jira}"
    return 1
  fi
  local cli_copy="" cfg_dir="" cfg_copy="" base_copy="" rc=0
  cli_copy="$(pinned_path fullsend-cli)" || { gha_echo error "fullsend CLI pin verification failed"; return 1; }
  chmod +x "${cli_copy}" 2>/dev/null || true
  cfg_dir="$(mktemp -d "${TMPDIR}/fs-cfg.XXXXXX")" || { rm -f "${cli_copy}"; return 1; }
  cfg_copy="$(pinned_path fullsend-config)" || { rm -rf "${cfg_dir}" "${cli_copy}"; gha_echo error "FULLSEND_DIR config.yaml pin verification failed"; return 1; }
  if [[ -n "${cfg_copy}" ]]; then mv -- "${cfg_copy}" "${cfg_dir}/config.yaml"; fi
  base_copy="$(pinned_path fullsend-config-base)" || { rm -rf "${cfg_dir}" "${cli_copy}"; gha_echo error "FULLSEND_DIR config.base.yaml pin verification failed"; return 1; }
  if [[ -n "${base_copy}" ]]; then mv -- "${base_copy}" "${cfg_dir}/config.base.yaml"; fi
  local subcmd="$1"; shift
  jira_auth_fullsend "${cli_copy}" "${_jira_token_saved}" "${_jira_email_saved:-}" \
    issues "${subcmd}" --tracker jira --fullsend-dir "${cfg_dir}" "$@" || rc=$?
  rm -rf "${cfg_dir}" "${cli_copy}"
  return "${rc}"
}

# ---------------------------------------------------------------------------
# enable_auto_merge — arm auto-merge on a PR/MR (best-effort).
#
# Guards:
#   - GitHub: PR must be in BLOCKED state (requires branch protection)
#   - GitHub: For existing PRs: skips if auto-merge is already enabled
#   - GitLab: Uses merge_when_pipeline_succeeds
#
# Merge method resolution (GitHub-specific):
#   1. If target branch has a merge queue → omit method flag (gh negotiates)
#   2. If CODE_AUTO_MERGE_METHOD is set → use it (warn on unknown values)
#   3. Otherwise → auto-detect from repo's allowed merge methods (prefer squash)
#
# Usage: enable_auto_merge <target_pr> <repo> [existing]
# Note: parameter is target_pr (not pr_number) to avoid SC2153 against PR_NUMBER.
# ---------------------------------------------------------------------------
enable_auto_merge() {
  local target_pr="$1"
  local _repo="$2"  # accepted for interface parity; forge ops use REPO_FULL_NAME
  local is_existing="${3:-}"

  if [ "${CODE_AUTO_MERGE:-}" != "true" ]; then
    return 0
  fi

  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    echo "Auto-merge: enabling merge_when_pipeline_succeeds on MR !${target_pr}..."
    forge_enable_auto_merge "${target_pr}" ""
    return 0
  fi

  # GitHub-specific merge state checks
  local pr_json merge_state
  local _am_attempt
  for _am_attempt in 1 2 3; do
    pr_json="$(forge_get_pr_details "${target_pr}" "mergeStateStatus,autoMergeRequest,baseRefName")" || true
    if [ -z "${pr_json}" ]; then
      gha_echo warning "Auto-merge: could not query PR #${target_pr} — skipping"
      return 0
    fi

    merge_state="$(echo "${pr_json}" | jq -r '.mergeStateStatus // "UNKNOWN"')"
    if [ "${merge_state}" != "UNKNOWN" ]; then
      break
    fi
    if [ "${_am_attempt}" -lt 3 ]; then
      echo "Auto-merge: merge state is UNKNOWN (attempt ${_am_attempt}/3) — retrying in 5s..."
      sleep 5
    fi
  done

  case "${merge_state}" in
    BLOCKED) ;;
    UNKNOWN)
      gha_echo warning "Auto-merge: could not determine PR merge state after 3 attempts — skipping"
      return 0
      ;;
    *)
      gha_echo warning "Auto-merge: PR #${target_pr} is immediately mergeable (state: ${merge_state}) — skipping. Requires branch protection with required reviews or status checks."
      return 0
      ;;
  esac

  # Guard: for existing PRs, don't re-arm if auto-merge is already set.
  if [ "${is_existing}" = "existing" ]; then
    local am_request
    am_request="$(echo "${pr_json}" | jq -r '.autoMergeRequest // empty')"
    if [ -n "${am_request}" ]; then
      echo "Auto-merge already enabled on PR #${target_pr} — skipping"
      return 0
    fi
  fi

  # Resolve merge method flag.
  local method_flag=""
  local base_branch
  base_branch="$(echo "${pr_json}" | jq -r '.baseRefName // "main"')"

  # Check for merge queue on the target branch — omit method flag if present.
  local mq_id
  mq_id="$(forge_check_merge_queue "${base_branch}")"

  if [ -n "${mq_id}" ]; then
    echo "Auto-merge: merge queue detected on ${base_branch} — omitting method flag"
  else
    local method="${CODE_AUTO_MERGE_METHOD:-}"
    if [ -z "${method}" ]; then
      local repo_info
      repo_info="$(forge_get_repo_merge_methods)"
      if [ -n "${repo_info}" ]; then
        if [ "$(echo "${repo_info}" | jq -r '.s')" = "true" ]; then method="squash"
        elif [ "$(echo "${repo_info}" | jq -r '.m')" = "true" ]; then method="merge"
        elif [ "$(echo "${repo_info}" | jq -r '.r')" = "true" ]; then method="rebase"
        else method="merge"
        fi
      else
        method="merge"
      fi
    fi

    case "${method}" in
      squash) method_flag="--squash" ;;
      rebase) method_flag="--rebase" ;;
      merge)  method_flag="--merge"  ;;
      *)
        gha_echo warning "Unknown CODE_AUTO_MERGE_METHOD='${method}' — defaulting to --merge"
        method_flag="--merge"
        ;;
    esac
  fi

  echo "Auto-merge: enabling on PR #${target_pr}${method_flag:+ (${method_flag})}..."
  forge_enable_auto_merge "${target_pr}" "${method_flag}"
}

# ---------------------------------------------------------------------------
# Jira code-agent comment
#
# Writes <body> to the originating Jira issue under <marker>, so a rerun
# edits the comment an earlier run left instead of adding another. The PR/MR
# link uses JIRA_CODE_MARKER; no-op notices use JIRA_OUTCOME_MARKER and
# failures use JIRA_FAILURE_MARKER, so neither replaces an existing link.
# Returns non-zero when the write cannot be made; callers decide whether
# that fails the step.
#
# Usage: post_jira_code_comment <marker> <body>
# ---------------------------------------------------------------------------
JIRA_CODE_MARKER="<!-- fullsend:code-agent -->"
JIRA_OUTCOME_MARKER="<!-- fullsend:code-agent-outcome -->"
JIRA_FAILURE_MARKER="<!-- fullsend:code-agent-failure -->"

post_jira_code_comment() {
  local _comment_xtrace=0 _comment_rc=0
  [[ $- == *x* ]] && _comment_xtrace=1
  set +x
  _post_jira_code_comment_inner "$@" || _comment_rc=$?
  (( _comment_xtrace )) && set -x
  return "${_comment_rc}"
}

# Fails unless the work-item URL is a Jira Cloud issue URL that matches
# WORK_ITEM_KEY and JIRA_BASE_URL. Shared by every Jira write and by the PR/MR
# origin metadata, so an inconsistent identity is never published.
validate_jira_work_item_identity() {
  if [[ ! "${WORK_ITEM_URL}" =~ ^https://([a-zA-Z0-9.-]+\.atlassian\.net)/browse/([A-Z][A-Z0-9_]*)-([0-9]+)$ ]]; then
    gha_echo error "FULLSEND_WORK_ITEM_URL is not a Jira Cloud issue URL"
    return 1
  fi
  local jira_url="https://${BASH_REMATCH[1]}"
  if [ "${BASH_REMATCH[2]}-${BASH_REMATCH[3]}" != "${WORK_ITEM_KEY}" ]; then
    gha_echo error "FULLSEND_WORK_ITEM_KEY does not match the Jira issue in FULLSEND_WORK_ITEM_URL"
    return 1
  fi
  local base_url="${JIRA_BASE_URL:-}"
  while [[ "${base_url}" == */ ]]; do
    base_url="${base_url%/}"
  done
  if [ -n "${base_url}" ] && [ "${base_url}" != "${jira_url}" ]; then
    gha_echo error "JIRA_BASE_URL does not match the Jira host in FULLSEND_WORK_ITEM_URL"
    return 1
  fi
}

_post_jira_code_comment_inner() {
  local marker="$1"
  local body="$2"

  validate_jira_work_item_identity || return 1
  # Validated against WORK_ITEM_URL above.
  local project="${WORK_ITEM_KEY%-*}"
  local number="${WORK_ITEM_KEY##*-}"
  # The credentials were withheld from the environment at the start of the
  # script (see "Jira credential isolation"); they are passed to the trusted
  # CLI below and nowhere else. The email is optional: without it the CLI
  # uses service-account Bearer auth. Client credentials replace the token,
  # and the CLI mints its own access token from them.
  if ! jira_auth_select "${_jira_token_saved:-}" \
    _jira_client_id_saved _jira_client_secret_saved; then
    gha_echo error "Conflicting Jira credentials; cannot write to Jira"
    return 1
  fi
  if [ "${JIRA_AUTH_MODE}" = "none" ]; then
    gha_echo error "JIRA_TOKEN is required to write to Jira (or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET)"
    return 1
  fi
  if [ -z "${FULLSEND_DIR:-}" ]; then
    gha_echo error "FULLSEND_DIR is required to write to Jira (the fullsend CLI reads tracker.jira from its config.yaml)"
    return 1
  fi
  if (( ! _jira_fullsend_pinned )); then
    gha_echo error "${_jira_fullsend_reason:-fullsend CLI not found}; cannot write to Jira"
    return 1
  fi

  local credential credentials=()
  for credential in \
    "${_jira_token_saved}" "${_jira_email_saved:-}" \
    "${_jira_client_id_saved}" "${_JIRA_AUTH_CLIENT_ID:-}" \
    "${_jira_client_secret_saved}" "${_JIRA_AUTH_CLIENT_SECRET:-}"; do
    [ -n "$(_jira_auth_trim "${credential}")" ] || continue
    credentials+=("${credential}" "$(_jira_auth_trim "${credential}")")
  done
  for credential in "${credentials[@]}"; do
    body="$(_redact_literal_token "${body}" "${credential}")"
  done

  local output="" write_rc=0
  output="$(printf '%s' "${body}" | _jira_run_fullsend post-comment \
    --project "${project}" --number "${number}" \
    --marker "${marker}" --result - 2>&1)" || write_rc=$?
  # Redact successful output and error diagnostics inside Bash before logging.
  for credential in "${credentials[@]}"; do
    output="$(_redact_literal_token "${output}" "${credential}")"
  done
  if [ -n "${output}" ]; then
    print_sanitized_gha_log "${output}"
  fi
  return "${write_rc}"
}

# Called by the shared failure reporter with a sanitized body. Return failure
# for unsupported trackers or failed writes so it can emit the log fallback.
post_external_failure_comment() {
  local body="$1"

  if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
    return 1
  fi
  post_jira_code_comment "${JIRA_FAILURE_MARKER}" "${body}"
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
REPO_DIR="${REPO_DIR:-repo}"
RUN_DIR="$(pwd -P)"
recovery_init_run_dir

: "${PUSH_TOKEN:?PUSH_TOKEN is required}"
: "${REPO_FULL_NAME:?REPO_FULL_NAME is required}"
ISSUE_NUMBER="${ISSUE_NUMBER:-}"
WORK_ITEM_URL="${FULLSEND_WORK_ITEM_URL:-${ISSUE_URL:-}}"
EXTERNAL_WORK_ITEM=false

# `fullsend run` exports FULLSEND_WORK_ITEM_SOURCE for every run; it names the
# source tracker when the harness did not set FULLSEND_TRACKER.
if [ -n "${FULLSEND_TRACKER:-}" ] && [ -n "${FULLSEND_WORK_ITEM_SOURCE:-}" ] \
   && [ "${FULLSEND_TRACKER}" != "${FULLSEND_WORK_ITEM_SOURCE}" ]; then
  gha_echo error "FULLSEND_TRACKER and FULLSEND_WORK_ITEM_SOURCE name different trackers"
  exit 1
fi
WORK_ITEM_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_WORK_ITEM_SOURCE:-}}"

_WORK_ITEM_STRIP_JQ='gsub(
  "(?<keep>"
  + "\\\\[\\\\`]"
  + "|(?<![^\\n]) {0,3}(?<bf>`{3,})[^\\n`]*\\n(?:[\\s\\S]*?\\n)? {0,3}\\k<bf>`*[ \\t]*(?![^\\n])"
  + "|(?<![^\\n]) {0,3}(?<tf>~{3,})[^\\n]*\\n(?:[\\s\\S]*?\\n)? {0,3}\\k<tf>~*[ \\t]*(?![^\\n])"
  + "|<!--(?!\\s*fullsend:work-item\\b)(?:(?!<!--\\s*fullsend:work-item\\b)[\\s\\S])*?(?:-->|(?=<!--\\s*fullsend:work-item\\b)|\\z)"
  + "|<\\?[\\s\\S]*?\\?>"
  + "|<!\\[CDATA\\[[\\s\\S]*?\\]\\]>"
  + "|<![A-Za-z]+\\s[^>]*>"
  + "|</[A-Za-z][A-Za-z0-9-]*\\s*>"
  + "|<[A-Za-z][A-Za-z0-9-]*(?:\\s+[A-Za-z_:][A-Za-z0-9_.:-]*(?:\\s*=\\s*(?:[^\\s\"\\x27=<>`]+|\\x27[^\\x27]*\\x27|\"[^\"]*\"))?)*\\s*/?>"
  + "|<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\\s<>]*>"
  + "|<[A-Za-z0-9.!#$%&\\x27*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*>"
  + "|(?<!`)(?<t>`+)(?!`)(?:[^\\n]|\\n(?![ \\t]*\\n))*?(?<!`)\\k<t>(?!`)"
  + ")|<!--\\s*fullsend:work-item\\b(?:[\\s\\S]*?-->)?"
  ; (.keep // ""); "i")'

# The description marker is only an origin hint. The signature is added by
# this runner-side post-script after the forge returns the PR/MR number, so it
# binds the Jira claim to the exact repository and PR/MR. The shared secret is
# stashed by clean_room_enter and is never exported to repo-controlled hooks.
_compute_jira_origin_hmac() {
  python3 -I -c 'import base64,hashlib,hmac,sys; key,payload=sys.stdin.buffer.read().split(bytes([0]),1); print(base64.urlsafe_b64encode(hmac.new(key,payload,hashlib.sha256).digest()).rstrip(bytes([61])).decode())'
}

sign_jira_origin_for_pr() {
  local target_pr="$1" pr_url="$2" body="$3" stripped payload signature record updated
  [[ "${WORK_ITEM_TRACKER}" == "jira" ]] || return 0
  if [[ -z "${_jira_origin_hmac_key_saved:-}" ]]; then
    gha_echo warning "Jira origin signing key is not configured; Jira access will remain disabled for fix runs"
    return 0
  fi
  if (( ${#_jira_origin_hmac_key_saved} < 32 )); then
    gha_echo error "FULLSEND_JIRA_ORIGIN_HMAC_KEY must contain at least 32 bytes"
    return 1
  fi
  [[ "${target_pr}" =~ ^[1-9][0-9]*$ && "${pr_url##*/}" == "${target_pr}" ]] || {
    gha_echo error "Could not bind Jira origin to the created PR/MR number"
    return 1
  }
  [[ "${body}" == *"### Post-script verification"* ]] || {
    gha_echo error "Cannot sign Jira origin without the managed post-script verification footer"
    return 1
  }

  # Remove live origin claims from the current description before writing the
  # runner-owned record. Markdown code examples are preserved by this parser.
  stripped="${body}"
  while :; do
    updated="$(printf '%s' "${stripped}" | jq -Rrs "${_WORK_ITEM_STRIP_JQ}")" || return 1
    [[ "${updated}" == "${stripped}" ]] && break
    stripped="${updated}"
  done

  payload="$(printf 'fullsend:jira-origin:v1\n%s\n%s\n%s\njira\n%s\n%s' \
    "${FULLSEND_FORGE}" "${REPO_FULL_NAME}" "${target_pr}" "${WORK_ITEM_KEY}" "${WORK_ITEM_URL}")"
  local _sign_xtrace=0; [[ $- == *x* ]] && _sign_xtrace=1; set +x
  if signature="$(printf '%s\0%s' "${_jira_origin_hmac_key_saved}" "${payload}" | _compute_jira_origin_hmac)"; then
    :
  else
    if (( _sign_xtrace && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
    return 1
  fi
  if (( _sign_xtrace && ! ${_CLEAN_ROOM_NO_XTRACE:-0} )); then set -x; fi
  record="$(jq -nr --arg key "${WORK_ITEM_KEY}" --arg url "${WORK_ITEM_URL}" --arg signature "${signature}" \
    '{source:"jira",key:$key,url:$url,signature:$signature} | tojson | gsub("<"; "\\u003c") | gsub(">"; "\\u003e")')" || return 1
  updated="${stripped}

<!-- fullsend:work-item ${record} -->"
  forge_retry_transient forge_set_pr_description "${target_pr}" "${updated}"
  echo "Signed Jira origin for PR/MR ${target_pr}"
}

if [ -n "${WORK_ITEM_TRACKER}" ] \
   && [ "${WORK_ITEM_TRACKER}" != "${FULLSEND_FORGE}" ]; then
  EXTERNAL_WORK_ITEM=true
  : "${WORK_ITEM_URL:?FULLSEND_WORK_ITEM_URL is required for external-tracker runs}"
  WORK_ITEM_KEY="${FULLSEND_WORK_ITEM_KEY:-${WORK_ITEM_URL%/}}"
  WORK_ITEM_KEY="${WORK_ITEM_KEY##*/}"
  if [[ ! "${WORK_ITEM_KEY}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    gha_echo error "FULLSEND_WORK_ITEM_URL does not contain a valid work-item key"
    exit 1
  fi
else
  : "${ISSUE_NUMBER:?ISSUE_NUMBER is required}"
  [[ "${ISSUE_NUMBER}" =~ ^[1-9][0-9]*$ ]] || \
    post_fail_to_issue setup-error "ISSUE_NUMBER must be numeric, got '${ISSUE_NUMBER}'"
  WORK_ITEM_KEY="${ISSUE_NUMBER}"
fi
# Read by post_failure_capture_recovery: there is nothing to preserve until
# the extracted repo is in place, and nothing at risk once the branch is
# on the remote.
RECOVERY_REPO_READY=false
BRANCH_PUSHED=false

# Reject inconsistent Jira identity before repository processing or any push.
if [ "${WORK_ITEM_TRACKER}" = "jira" ]; then
  validate_jira_work_item_identity || exit 1
fi

trap 'report_post_failure_to_issue' ERR

# GitLab needs REPO_ENCODED and GITLAB_HOST for API calls (no forge calls yet).
if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    if ! _validate_gitlab_host "${CI_SERVER_HOST:-}"; then
      gha_echo error "Cannot determine the GitLab host for an external work item"
      exit 1
    fi
    _url_host="${CI_SERVER_HOST}"
  else
    if ! forge_validate_issue_url "${ISSUE_URL:-}"; then
      gha_echo error "ISSUE_URL format invalid for GitLab: '${ISSUE_URL:-}'"
      exit 1
    fi
    _url_host="$(echo "${ISSUE_URL}" | sed -E 's|^https://([^/:]+)/.*|\1|')"
  fi
  # shellcheck disable=SC2034
  REPO_ENCODED="$(printf '%s' "${REPO_FULL_NAME}" | jq -sRr @uri)"
  if [[ -n "${GITLAB_HOST:-}" && "${GITLAB_HOST}" != "${_url_host}" ]]; then
    gha_echo error "GITLAB_HOST '${GITLAB_HOST}' does not match issue URL host '${_url_host}'"
    exit 1
  fi
  GITLAB_HOST="${_url_host}"
fi

if [ "${REPO_DIR}" != "." ] && [ ! -d "${REPO_DIR}" ]; then
  gha_echo error "Extracted repo not found at ${REPO_DIR}" >&2
  post_fail_to_issue setup-error "Extracted repo not found at ${REPO_DIR}"
fi
clean_room_repo "${REPO_DIR}"

trusted_target_require_full_object_store post_fail_to_issue
RECOVERY_REPO_READY=true
MERGE_BASE=""
TARGET_BRANCH=""
DEFAULT_BRANCH=""

# ---------------------------------------------------------------------------
# No-op comment helper
#
# Posts an informational comment on the source issue when the agent
# determines no changes are needed (no-op exit path). For a Jira work item
# the comment goes to the Jira issue; other external trackers get a log
# notice only. Best-effort — a failure to post does not change the exit code.
# ---------------------------------------------------------------------------
post_noop_comment() {
  local reason="$1"
  local issue_ref
  local retry_hint="Retry with \`/fs-code\` if appropriate."

  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    gha_echo notice "No PR created for ${WORK_ITEM_KEY}: ${reason}"
    if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
      return 0
    fi
    issue_ref="${WORK_ITEM_KEY}"
    # On Jira a label is how to ask for the code agent (fullsend ADR 0096).
    retry_hint="If appropriate, retry by adding the \`fs:code:ready\` label again, removing it first if it is still on the issue."
  else
    issue_ref="issue #$(_sanitize_workflow_value "${ISSUE_NUMBER}")"
    _post_failure_ensure_token
  fi

  local run_url
  run_url="$(forge_get_workflow_run_url)"

  # Prefer the explicit no-PR reason; retain pr_body for older agent outputs.
  # Note: RESULT_FILE is set at the top of the script and may point to a
  # prior iteration's output when the current run exits before producing one.
  # This is acceptable — context is sanitized and the comment is best-effort.
  local agent_context="" _noop_res=""
  if [ -n "${RESULT_FILE:-}" ] && _noop_res="$(pinned_path result 2>/dev/null)" && [ -n "${_noop_res}" ]; then
    agent_context="$(jq -r '.no_pr_reason // .pr_body // empty' "${_noop_res}" 2>/dev/null || true)"
  fi

  local detail_block=""
  if [ -n "${agent_context}" ]; then
    local sanitized_context
    # Agent explanations put the reason first, unlike command diagnostics.
    # Sanitize and scan the whole explanation before retaining its first lines.
    sanitized_context="$(sanitize_failure_detail "${agent_context}" 0)"
    if ! install_gitleaks || ! scan_public_text "${sanitized_context}"; then
      gha_echo warning "Agent context omitted because its secret scan did not pass"
    else
      sanitized_context="$(printf '%s\n' "${sanitized_context}" | "${_POST_FAILURE_AWK}" '
        NR <= 30 { print }
        END { if (NR > 30) print "... truncated" }
      ')"
      detail_block="

**Agent context:**
${sanitized_context}"
    fi
  fi

  local body
  body="ℹ️ **No PR created** — agent determined no changes needed

The code agent ran and evaluated ${issue_ref}, but did not produce changes to submit as a pull request.

**Reason:** ${reason}
${detail_block}

**Workflow run:** ${run_url}

${retry_hint}"

  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    if ! post_jira_code_comment "${JIRA_OUTCOME_MARKER}" "${body}"; then
      gha_echo warning "Failed to post no-op comment to Jira issue ${WORK_ITEM_KEY}"
    fi
  elif ! forge_retry_transient forge_post_issue_comment "${body}"; then
    gha_echo warning "Failed to post no-op comment to ${issue_ref}"
  fi
}

# ---------------------------------------------------------------------------
# Jira stage update
#
# For Jira-sourced runs, writes a concise code-stage update with the PR/MR
# URL to the originating Jira issue through the runner-side tracker CLI.
# Branch, PR/MR, review, and merge stay on the code host. The fixed marker
# makes a retried run edit its earlier comment instead of adding another.
# Returns non-zero when the write fails so the caller can fail the step.
#
# Usage: post_jira_stage_update <verb phrase> <pr_url>
# ---------------------------------------------------------------------------
# The saved Jira token and email are expanded into arguments inside the inner
# function, to build the trusted CLI's list. A traced run would echo them, and
# tracing reaches here two ways: an explicit `bash -x`, and the -x this script
# re-applies to its own child after the credential re-exec. Suspend xtrace for
# the whole call — the arguments are a verb phrase and a URL, never a secret —
# and restore it on every exit path, including failures, so the caller's
# tracing state is unchanged.
post_jira_stage_update() {
  local _stage_xtrace=0
  [[ $- == *x* ]] && _stage_xtrace=1
  set +x
  local _stage_rc=0
  _post_jira_stage_update_inner "$@" || _stage_rc=$?
  (( _stage_xtrace )) && set -x
  return "${_stage_rc}"
}

_post_jira_stage_update_inner() {
  local verb="$1"
  local pr_url="$2"

  if [ "${WORK_ITEM_TRACKER}" != "jira" ]; then
    return 0
  fi

  if [ -z "${pr_url}" ]; then
    gha_echo error "No PR/MR URL to report to the Jira issue"
    return 1
  fi

  local noun="pull request"
  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    noun="merge request"
  fi

  post_jira_code_comment "${JIRA_CODE_MARKER}" "**Code stage:** ${verb} ${noun} ${pr_url} for ${WORK_ITEM_KEY}.

Review and merge happen on the ${noun}." || return $?

  # The shared writer validated WORK_ITEM_KEY against the Jira URL above.
  maybe_transition_jira_pr_ready "${WORK_ITEM_KEY%-*}" "${WORK_ITEM_KEY##*-}" "${pr_url##*/}"
}

# Called only after post_jira_stage_update validates the Jira identity and
# successfully writes its comment. This optional update must not fail an
# otherwise successful code run. Jira owns the allowed source states.
maybe_transition_jira_pr_ready() {
  local project="$1" number="$2" pr_number="$3"
  local transition="${CODE_JIRA_PR_READY_TRANSITION:-off}"
  if [ "${transition}" = "off" ]; then
    return 0
  fi

  local pr_json ready_filter
  if ! pr_json="$(forge_get_pr_details "${pr_number}" "state,isDraft")"; then
    gha_echo warning "Could not verify PR/MR readiness; skipping the optional Jira transition"
    return 0
  fi
  if [ "${FULLSEND_FORGE}" = "gitlab" ]; then
    ready_filter='.state == "opened" and .draft == false'
  else
    ready_filter='.state == "OPEN" and .isDraft == false'
  fi
  # Require explicit false, not a missing/null draft flag. Closed, merged,
  # draft and malformed responses never cause a transition.
  if ! jq -e "${ready_filter}" <<< "${pr_json}" >/dev/null 2>&1; then
    echo "PR/MR is not confirmed open and non-draft; skipping the optional Jira PR-ready transition"
    return 0
  fi

  local output email transition_xtrace=0
  [[ $- == *x* ]] && transition_xtrace=1
  set +x
  # Do not retry: a Jira transition can have side effects even if it leaves
  # the issue in the same status. Credentials reach only the trusted CLI.
  if ! output="$(_jira_run_fullsend transition \
    --project "${project}" --number "${number}" \
    --transition "${transition}" 2>&1)"; then
    # Repository hooks can shadow PATH utilities. Redact in-process before
    # passing diagnostics to any external sanitizer; never export the token.
    output="${output//"${_jira_token_saved}"/[REDACTED]}"
    email="$(jira_auth_email "${_jira_email_saved:-}")"
    if [ -n "${email}" ]; then
      output="${output//"${email}"/[REDACTED]}"
    fi
    if [ -n "${_JIRA_AUTH_CLIENT_SECRET:-}" ]; then
      output="${output//"${_JIRA_AUTH_CLIENT_SECRET}"/[REDACTED]}"
    fi
    print_sanitized_gha_log "${output}"
    gha_echo warning "Optional Jira PR-ready transition failed; inspect the issue before retrying"
  fi
  (( transition_xtrace )) && set -x
  return 0
}

# ---------------------------------------------------------------------------
# Uncommitted-work detection (timeout-kill / incomplete commit)
#
# A timeout-killed sandbox can leave staged or untracked files in the
# extracted repo with no commit. The no-op paths below would otherwise
# treat that as "agent determined no changes needed" and exit 0, which
# makes the CLI status badge report Success. Fail closed instead so the
# badge is Failure and the issue comment lists the discarded files.
#
# is_agent_artifact_path and trusted_git live in lib/recovery-patch.lib.sh.
# ---------------------------------------------------------------------------

# git status --porcelain for the extracted repo, excluding agent working
# directory artifacts. Empty stdout means a clean tree (or only artifacts).
#
# This runs inside a caller-side command substitution ($(...)), which is a
# subshell — variables set here can't reach the caller. If `git status`
# itself fails (e.g. a leftover .git/index.lock, or a corrupted extracted
# repo), its exit code and stderr are written to $1/$2 instead, so the
# caller can fail closed rather than silently treating a swallowed error as
# an empty (clean) porcelain string.
uncommitted_work_status() {
  local rc_file="$1" err_file="$2"
  trusted_git update-index -q --refresh >/dev/null 2>&1 || true
  local porcelain rc=0
  porcelain="$(trusted_git status --porcelain --untracked-files=all 2>"${err_file}")" || rc=$?
  printf '%s' "${rc}" > "${rc_file}"
  if [ "${rc}" -ne 0 ]; then
    printf ''
    return 0
  fi
  if [ -z "${porcelain}" ]; then
    printf ''
    return 0
  fi

  local filtered="" line path
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -z "${line}" ] && continue
    path="${line#???}"
    case "${path}" in
      *" -> "*) path="${path##* -> }" ;;
    esac
    path="${path#\"}"
    path="${path%\"}"
    if is_agent_artifact_path "${path}"; then
      continue
    fi
    if [ -n "${filtered}" ]; then
      filtered="${filtered}"$'\n'"${line}"
    else
      filtered="${line}"
    fi
  done <<< "${porcelain}"
  printf '%s' "${filtered}"
}

fail_if_uncommitted_work() {
  local context="$1"
  local dirty rc err rc_file err_file
  rc_file="$(mktemp)"
  err_file="$(mktemp)"
  dirty="$(uncommitted_work_status "${rc_file}" "${err_file}")"
  rc="$(cat "${rc_file}")"
  err="$(cat "${err_file}")"
  rm -f "${rc_file}" "${err_file}"
  if [ "${rc}" -ne 0 ]; then
    gha_echo error "git status failed while checking for uncommitted work (${context}, exit ${rc})"
    echo "${err}" | sed 's/^/  /'
    post_fail_to_issue uncommitted-work-status-error \
      "git status failed while checking for uncommitted work (${context}, exit ${rc}):
${err}"
  fi
  if [ -z "${dirty}" ]; then
    return 0
  fi
  gha_echo error "Agent left uncommitted changes — not a no-op (${context})"
  echo "${dirty}" | sed 's/^/  /'
  post_fail_to_issue uncommitted-work \
    "Uncommitted files:
${dirty}"
}

# ---------------------------------------------------------------------------
# Recovery patch (failure path)
#
# Until the branch reaches the remote, the agent's work exists only in the
# extracted repo, which is discarded with the runner. On failure, snapshot
# it — commits, staged, modified and untracked files (minus agent working
# directories) before any pre-commit hook runs, or committed HEAD only once
# a hook has run — as a binary-safe patch against the starting commit,
# written to ${RUN_DIR}/recovery/. RUN_DIR is inside the run output directory,
# which the workflow uploads as an artifact only when artifacts.content is all
# (metadata and none exclude it). The patch is secret-scanned first;
# when the scan does not pass, or the failure itself was a secret-scan
# block, the patch is withheld and only the changed paths are reported.
#
# post_failure_capture_recovery is the hook report_post_failure_to_issue
# calls under `|| true`. It picks the starting commit, then hands off to
# recovery_capture in lib/recovery-patch.lib.sh, which sets
# POST_FAILURE_RECOVERY_NOTE and, when the patch was written,
# POST_FAILURE_RECOVERY_PATCH.
# ---------------------------------------------------------------------------
# Never take a recovery baseline from the sandbox's origin refs or HEAD.
# The pin helper requires a failure handler that exits.
recovery_target_pin() (
  TARGET_BRANCH="${TARGET_BRANCH:-${DEFAULT_BRANCH:-}}"
  [ -n "${TARGET_BRANCH}" ] || exit 1
  # shellcheck disable=SC2317  # Called by name inside trusted_target_fetch_pin.
  recovery_pin_failed() { exit 1; }
  trusted_target_fetch_pin recovery_pin_failed >/dev/null || exit 1
  printf '%s' "${TRUSTED_TARGET_SHA}"
)

post_failure_capture_recovery() {
  local category="$1" base="${MERGE_BASE:-}"
  # shellcheck disable=SC2034  # read by build_post_failure_comment
  POST_FAILURE_RECOVERY_NOTE=""
  # shellcheck disable=SC2034  # read by build_post_failure_comment
  POST_FAILURE_RECOVERY_PATCH=""
  if [ "${CLEAN_ROOM_FATAL:-0}" = "1" ] || [ "${GATE_OPEN:-0}" = "1" ]; then
    return 0
  fi
  if [ "${RECOVERY_REPO_READY}" != "true" ] || [ "${BRANCH_PUSHED}" = "true" ]; then
    return 0
  fi
  if [ "${category}" = "gate-tamper" ] || gate_tampered; then
    recovery_unavailable "the repository state changed during the pre-commit checks"
    return 0
  fi

  # Early validation or a timeout can leave work before the normal pin.
  # Use the same trusted lookup in a subshell. Its failure must neither
  # recurse into reporting nor replace the original failure.
  if [ -z "${base}" ]; then
    local pin="${TRUSTED_TARGET_SHA:-}"
    if [ -z "${pin}" ] && [[ "${category}" == uncommitted-work || "${category}" == branch-validation ]]; then
      pin="$(recovery_target_pin)" || pin=""
    fi
    if [ -n "${pin}" ]; then
      base="$(trusted_git merge-base "${pin}" HEAD 2>/dev/null)" || base="${pin}"
    fi
  fi
  if [ -z "${base}" ]; then
    recovery_unavailable "the starting commit could not be determined, so committed work cannot be captured as a patch"
    return 0
  fi

  recovery_capture "${category}" "${base}" code "${WORK_ITEM_KEY}"
}

# ---------------------------------------------------------------------------
# Resolve target branch (ADR 0053)
#
# Priority: agent output > allowed-list validation > auto-detect default
# The agent writes its chosen branch to agent-result.json. The post-script
# validates it against CODE_ALLOWED_TARGET_BRANCHES (comma-separated list
# or "*" for any). When unset, only the auto-detected default branch is
# allowed. Falls back to "main" if the API call fails.
# ---------------------------------------------------------------------------
AGENT_TARGET=""
# Prefer the validated iteration when set. Trust boundary:
# FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI on the runner —
# not by the sandbox or the agent. No containment check (realpath / prefix
# guard) is applied here; the value is trusted from the external harness.
# If the trust model changes, add a realpath prefix check.
if [ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]; then
  if [ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  else
    # No silent rescan: an env var pointing at a dir without the expected
    # filename must not fall back to scanning other iterations, which could
    # pick up a different (possibly invalid) iteration's output. Degrade to
    # no result the same as the "nothing found" case below — this script
    # already falls back to the auto-detected default branch when
    # RESULT_FILE is empty, so this isn't a hard failure.
    RESULT_FILE=""
  fi
else
  # Backward compatibility: scan iteration-N/ subdirectories for the last
  # iteration's output (glob order = naturally ascending iteration numbers).
  RESULT_FILE=""
  for dir in "${RUN_DIR}"/iteration-*/output; do
    if [ -f "${dir}/agent-result.json" ]; then
      RESULT_FILE="${dir}/agent-result.json"
    fi
  done
fi
CLOSES_ISSUE="true"
INJECT_ISSUE_SCOPE="true"
if [ -n "${RESULT_FILE}" ]; then
  pin_file result "${RESULT_FILE}" || post_fail_to_issue setup-error "Cannot pin result file '${RESULT_FILE}'"
  clean_room_validate_result_schema post_fail_to_issue
  _pinned_res="$(pinned_path result)"
  AGENT_TARGET="$(jq -r '.target_branch // empty' "${_pinned_res}" 2>/dev/null || true)"
  AGENT_CLOSES="$(jq -r '.closes_issue' "${_pinned_res}" 2>/dev/null || true)"
  AGENT_INJECT="$(jq -r '.inject_issue_scope' "${_pinned_res}" 2>/dev/null || true)"
  if [ "${AGENT_CLOSES}" = "false" ]; then
    CLOSES_ISSUE="false"
  fi
  if [ "${AGENT_INJECT}" = "false" ]; then
    INJECT_ISSUE_SCOPE="false"
  fi
fi
if [[ -n "${AGENT_TARGET}" && ! "${AGENT_TARGET}" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
  post_fail_to_issue branch-validation \
    "Invalid branch name from agent output: '${AGENT_TARGET}'"
fi

DEFAULT_BRANCH="$(forge_get_default_branch "${PUSH_TOKEN}")"

if [ -n "${AGENT_TARGET}" ]; then
  if [ -n "${CODE_ALLOWED_TARGET_BRANCHES:-}" ]; then
    # Explicit allowed list — hard-fail if agent's choice is not in it.
    if [ "${CODE_ALLOWED_TARGET_BRANCHES}" = "*" ] \
       || echo ",${CODE_ALLOWED_TARGET_BRANCHES}," | grep -qF ",${AGENT_TARGET},"; then
      TARGET_BRANCH="${AGENT_TARGET}"
      echo "Agent requested branch '${TARGET_BRANCH}' — allowed"
    else
      post_fail_to_issue branch-validation \
        "Agent requested branch '${AGENT_TARGET}' but allowed branches are: ${CODE_ALLOWED_TARGET_BRANCHES}"
    fi
  else
    # No explicit list — auto-correct to API-discovered default when mismatched.
    if [ "${AGENT_TARGET}" = "${DEFAULT_BRANCH}" ]; then
      TARGET_BRANCH="${AGENT_TARGET}"
      echo "Agent requested branch '${TARGET_BRANCH}' — matches default"
    else
      TARGET_BRANCH="${DEFAULT_BRANCH}"
      gha_echo warning "Agent requested branch '${AGENT_TARGET}' but default branch is '${DEFAULT_BRANCH}' — auto-correcting"
    fi
  fi
else
  TARGET_BRANCH="${DEFAULT_BRANCH}"
  echo "No agent branch preference — using repo default: ${TARGET_BRANCH}"
fi

# ---------------------------------------------------------------------------
# 1. Verify feature branch
# ---------------------------------------------------------------------------
BRANCH="$(git branch --show-current)"

if [ -z "${BRANCH}" ] || [ "${BRANCH}" = "main" ] || [ "${BRANCH}" = "master" ]; then
  fail_if_uncommitted_work "no feature branch (current: '${BRANCH:-detached HEAD}')"
  gha_echo notice "Agent did not create a feature branch (current: '${BRANCH:-detached HEAD}') — nothing to do"
  post_noop_comment "Agent did not create a feature branch (current: '${BRANCH:-detached HEAD}')"
  exit 0
fi

# ---------------------------------------------------------------------------
# 1b. Enforce agent/<WORK_ITEM_KEY>-* branch namespace
#
# The agent chooses its own branch name inside the sandbox. Rename it
# deterministically using the trusted work-item identifier so agent-authored pushes are
# confined to this issue's namespace.
# ---------------------------------------------------------------------------
SAFE_BRANCH="$(enforce_branch_namespace "${BRANCH}" "${WORK_ITEM_KEY}")"
if [ "${BRANCH}" != "${SAFE_BRANCH}" ]; then
  gha_echo warning "Renaming agent branch '${BRANCH}' to '${SAFE_BRANCH}'"
  git branch -M "${SAFE_BRANCH}"
fi
BRANCH="${SAFE_BRANCH}"

echo "Branch: ${BRANCH}"
echo "Token source: ${PUSH_TOKEN_SOURCE:-unknown}"

# ---------------------------------------------------------------------------
# 2. Compute changed files
#
# origin/${TARGET_BRANCH} came down with the sandbox's repository, so it is
# whatever the sandbox left there. MERGE_BASE sizes the changed-file list,
# the secret scan range and the pre-commit file list, so pin the target from
# a fresh fetch first (lib/trusted-target.lib.sh) and use only the pinned
# SHA below. Without a merge-base against it there is no trustworthy range
# to scan, so fail closed rather than guess one; post-fix deliberately
# widens here instead — the secret scan is the hard gate.
# ---------------------------------------------------------------------------
trusted_target_fetch_pin post_fail_to_issue
MERGE_BASE="$(git merge-base "${TRUSTED_TARGET_SHA}" HEAD 2>/dev/null)" || MERGE_BASE=""
if [ -z "${MERGE_BASE}" ]; then
  _mb_detail="Could not determine the merge-base of the agent branch and $(sanitize_gha_log_output "${TARGET_BRANCH}") (${TRUSTED_TARGET_SHA}) — refusing to pick a narrower secret scan range."
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = "true" ]; then
    _mb_detail="${_mb_detail} The checkout is shallow; its history may not reach the commit the branch started from."
  fi
  post_fail_to_issue setup-error "${_mb_detail}"
fi
CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"

if [ -z "${CHANGED_FILES}" ]; then
  fail_if_uncommitted_work "no changed files in agent's commit(s)"
  gha_echo notice "No changed files in agent's commit(s) — nothing to do"
  post_noop_comment "No changed files in agent's commit(s)"
  exit 0
fi

echo "Changed files:"
echo "${CHANGED_FILES}" | sed 's/^/  /'

# ---------------------------------------------------------------------------
# 2b. Strip agent working directories (defense-in-depth)
#
# Agent working dirs (.agentready/, .fullsend-workspace/) should never
# appear in commits. The harness excludes them via .git/info/exclude, but
# if an agent manages to stage them anyway, strip them here before push.
# ---------------------------------------------------------------------------
STRIPPED_FILES=""
for file in ${CHANGED_FILES}; do
  if is_agent_artifact_path "${file}"; then
    gha_echo warning "Stripping agent artifact from commit: ${file}"
    STRIPPED_FILES="${STRIPPED_FILES} ${file}"
  fi
done

if [ -n "${STRIPPED_FILES}" ]; then
  gha_echo warning "Agent committed working directory artifacts — stripping before push"
  # shellcheck disable=SC2086
  git rm --cached --quiet ${STRIPPED_FILES}
  git commit --amend --no-edit

  # Rebuild CHANGED_FILES without the stripped artifacts.
  CLEAN_FILES=""
  for file in ${CHANGED_FILES}; do
    is_stripped=false
    for sf in ${STRIPPED_FILES}; do
      if [ "${file}" = "${sf}" ]; then
        is_stripped=true
        break
      fi
    done
    if [ "${is_stripped}" = "false" ]; then
      CLEAN_FILES="${CLEAN_FILES}${CLEAN_FILES:+
}${file}"
    fi
  done
  CHANGED_FILES="${CLEAN_FILES}"

  if [ -z "${CHANGED_FILES}" ]; then
    fail_if_uncommitted_work "all committed files were agent artifacts"
    gha_echo notice "All changed files were agent artifacts — nothing to push"
    post_noop_comment "All changed files were agent artifacts — only working directory files were present"
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# 3. Authoritative secret scan
# ---------------------------------------------------------------------------
echo "Running authoritative secret scan on agent's commit..."

if ! install_gitleaks; then
  post_fail_to_issue setup-error "Failed to install gitleaks v${GITLEAKS_VERSION}"
fi

SCAN_RANGE="${MERGE_BASE}..HEAD"

# Rules and ignore list come from the trusted target revision when one was
# fetched; otherwise the default rules apply. Never from the working tree,
# the range base or commits inside the range.
if ! GITLEAKS_OUTPUT="$(gitleaks_scan_history "${TRUSTED_TARGET_SHA:-}" "${SCAN_RANGE}" 2>&1)"; then
  print_sanitized_gha_log "${GITLEAKS_OUTPUT}" stderr
  post_fail_to_issue secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
fi
# `git log -p` prints no patch for a merge commit, so scan what merges in
# the range introduce separately.
if ! GITLEAKS_OUTPUT="$(gitleaks_scan_merges "${TRUSTED_TARGET_SHA:-}" "${SCAN_RANGE%%..*}" "${SCAN_RANGE}" 2>&1)"; then
  print_sanitized_gha_log "${GITLEAKS_OUTPUT}" stderr
  post_fail_to_issue secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
fi
echo "Secret scan passed — no leaks in agent's commit(s)"

# ---------------------------------------------------------------------------
# 3b. Strip Signed-off-by trailers
#
# Agents must not sign off: DCO waives bot authors, and the bot noreply
# address makes the trailer ~90 chars, failing gitlint body-max-line-length.
# Strip it and continue; fail only if one survives the rewrite.
# ---------------------------------------------------------------------------
echo "Checking for Signed-off-by trailers in agent's commit(s)..."
SIGNOFF_STRIPPED=false
SIGNOFF_STRIPPED_COUNT=0
_signoff_count="$(signoff_count_range "${SCAN_RANGE}")"
if [ "${_signoff_count}" -gt 0 ]; then
  gha_echo warning "Found Signed-off-by trailer(s) in ${_signoff_count} agent commit(s) — stripping"

  if ! SIGNOFF_STRIP_ERROR="$(signoff_strip_range "${SCAN_RANGE}" 2>&1 >/dev/null)"; then
    post_fail_to_issue signoff-rewrite-failed \
      "Failed to strip Signed-off-by trailer(s) from agent commit(s): ${SIGNOFF_STRIP_ERROR}"
  fi

  # Re-scan: fail only if a trailer survives a rewrite that reported success
  if signoff_present_in_range "${SCAN_RANGE}"; then
    post_fail_to_issue signed-off-by \
      "Signed-off-by trailer persists after rewrite attempt. Manual intervention required."
  fi
  SIGNOFF_STRIPPED=true
  SIGNOFF_STRIPPED_COUNT="${_signoff_count}"
  echo "Signed-off-by trailer(s) removed from ${_signoff_count} agent commit(s)"
else
  echo "Signed-off-by scan passed — no trailers in agent's commit(s)"
fi

# ---------------------------------------------------------------------------
# 4. Auto-install pre-commit tool dependencies
# ---------------------------------------------------------------------------
_inst_rc=0
precommit_install_deps "${TARGET_BRANCH}" "${TRUSTED_TARGET_SHA}" || _inst_rc=$?
if gate_tampered; then
  post_fail_to_issue gate-tamper "${GATE_TAMPER}"
fi
if [ "${_inst_rc}" -ne 0 ]; then
  post_fail_to_issue setup-error "Pre-commit tool installer failed (exit ${_inst_rc})"
fi

# ---------------------------------------------------------------------------
# 5. Authoritative pre-commit check
# ---------------------------------------------------------------------------
echo "Running authoritative pre-commit on agent's changed files..."

changed_array=()
while IFS= read -r _changed_line; do
  changed_array+=("${_changed_line}")
done <<< "${CHANGED_FILES}"

precommit_run_gate changed_array "${SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}" "${TRUSTED_TARGET_SHA}"

if gate_tampered; then
  post_fail_to_issue gate-tamper "${GATE_TAMPER}"
fi
if [ "${PRECOMMIT_GATE_SECRET_FAIL}" = "true" ]; then
  post_fail_to_issue secret-scan "${POST_FAILURE_SECRET_SCAN_MESSAGE}"
fi
if [ "${PRECOMMIT_GATE_SIGNOFF_FAIL}" = "true" ]; then
  post_fail_to_issue "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
fi
if [ "${PRECOMMIT_GATE_RESULT}" = "fail" ]; then
  post_fail_to_issue "${PRECOMMIT_GATE_CATEGORY}" "${PRECOMMIT_GATE_DETAIL}"
fi

# ---------------------------------------------------------------------------
# 6. Push branch
# ---------------------------------------------------------------------------
forge_set_push_auth "${PUSH_TOKEN}"

if [ "${FULLSEND_FORGE}" = "github" ]; then
  cred_set GH_TOKEN "${PUSH_TOKEN}"
else
  cred_set GITLAB_TOKEN "${PUSH_TOKEN}"
fi

# ---------------------------------------------------------------------------
# 7a. Delete stale remote branch if it exists with no open PR/MR.
#
# When a human closes a code agent PR/MR and re-triggers /fs-code, the old
# remote branch still exists. A plain push will fail with non-fast-forward
# because the local branch was created fresh from origin/main. Delete the
# stale remote branch so the push succeeds.
# ---------------------------------------------------------------------------
REMOTE_REF_LINE="$(forge_check_remote_branch "${BRANCH}")"
if [ -n "${REMOTE_REF_LINE}" ]; then
  echo "Remote branch ${BRANCH} already exists — checking for open PRs..."
  PR_LIST_RC=0
  OPEN_PR="$(forge_list_prs_for_branch "${BRANCH}")" || PR_LIST_RC=$?
  if [ "${PR_LIST_RC}" -ne 0 ]; then
    post_fail_to_issue api-error \
      "Could not query open PRs for branch '${BRANCH}' — refusing to push."
  fi
  if [ -z "${OPEN_PR}" ]; then
    if [[ "${BRANCH}" != agent/${WORK_ITEM_KEY}-* ]]; then
      post_fail_to_issue branch-namespace-violation \
        "Branch '${BRANCH}' is outside agent/${WORK_ITEM_KEY}-* namespace — refusing to delete."
    fi
    echo "No open PR uses ${BRANCH} — deleting stale remote branch"
    forge_delete_remote_branch "${BRANCH}"
  else
    # Verify the open PR belongs to this issue. With deterministic branch
    # naming (agent/<WORK_ITEM_KEY>-*) this should always hold, but check
    # anyway as defense-in-depth against cross-issue commit injection.
    PR_BODY_TEXT="$(forge_get_pr_details "${OPEN_PR}" "body" | jq -r '.body // .description // empty' 2>/dev/null || true)"
    PR_CLOSES_THIS_ISSUE=false
    if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
      if printf '%s\n' "${PR_BODY_TEXT}" | grep -qwF -- "${WORK_ITEM_URL}"; then
        PR_CLOSES_THIS_ISSUE=true
      fi
    elif pr_body_refs_issue "${PR_BODY_TEXT}" "${ISSUE_NUMBER}"; then
      PR_CLOSES_THIS_ISSUE=true
    fi
    if [ "${PR_CLOSES_THIS_ISSUE}" = "false" ]; then
      post_fail_to_issue branch-collision \
        "Remote branch '${BRANCH}' backs open PR #${OPEN_PR}, which does not reference work item ${WORK_ITEM_KEY}. Refusing to push to avoid cross-work-item commit injection."
    fi
    echo "Open PR #${OPEN_PR} uses ${BRANCH} and references ${WORK_ITEM_KEY} — keeping remote branch"
  fi
fi

# ---------------------------------------------------------------------------
# 7b. Push, with --force-with-lease fallback for non-fast-forward errors.
# ---------------------------------------------------------------------------

# The code agent's git author name; harness/code.yaml sets it in the sandbox.
CODE_AGENT_AUTHOR_NAME="fullsend-code"

# refuse_unless_agent_commits — the forced retry drops every commit on the
# fetched origin/BRANCH that HEAD lacks; fail unless the code agent wrote
# each one, so a person's or the fix agent's work is never replaced (#342).
refuse_unless_agent_commits() {
  local bot_email dropped sha name email committer committer_email short pr_note=""
  bot_email="$(signoff_bot_email)"
  if [ -z "${bot_email}" ]; then
    post_fail_to_issue push-rejected \
      "Cannot tell whether the commits on '${BRANCH}' are the code agent's (no bot email set) — refusing to replace them."
  fi
  if ! dropped="$(git rev-list "refs/remotes/origin/${BRANCH}" --not HEAD)"; then
    post_fail_to_issue push-rejected \
      "Could not list the commits on '${BRANCH}' that a forced push would replace — refusing to push."
  fi
  for sha in ${dropped}; do
    IFS=$'\t' read -r name email <<< "$(commit_author_identity "${sha}")"
    IFS=$'\t' read -r committer committer_email <<< "$(git log -1 --format='%cn%x09%ce' "${sha}")"
    # Amending an agent commit keeps its author, so the committer must match
    # too. GitHub is the committer of API-signed commits.
    if [ "${name}" != "${CODE_AGENT_AUTHOR_NAME}" ] || [ "${email}" != "${bot_email}" ] \
       || { [ "${committer_email}" != "${bot_email}" ] && [ "${committer_email}" != "noreply@github.com" ]; }; then
      short="$(git rev-parse --short "${sha}")"
      if [ -n "${OPEN_PR:-}" ]; then
        pr_note=" (open PR #${OPEN_PR})"
      fi
      post_fail_to_issue push-rejected \
        "Branch '${BRANCH}'${pr_note} holds commit ${short} by ${name:-unknown} (committed by ${committer:-unknown}), which is not the code agent's own; refusing to replace it. Close the pull request and run the code agent again, or ask for changes on the existing pull request instead."
    fi
  done
}

echo "Pushing branch ${BRANCH}..."
PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" 2>&1)" && PUSH_RC=0 || PUSH_RC=$?
print_sanitized_gha_log "${PUSH_OUTPUT}"

if [ "${PUSH_RC}" -ne 0 ]; then
  if echo "${PUSH_OUTPUT}" | "${_POST_FAILURE_GREP}" -qi "non-fast-forward\|rejected\|fetch first\|not a fast forward"; then
    gha_echo warning "Plain push failed (non-fast-forward) — retrying with --force-with-lease"
    # The lease and the commit check need the current remote tip (#409, #342).
    # In a shallow clone a plain fetch pulls in old target-branch history,
    # which the check would count as commits to replace; in a full clone
    # --shallow-exclude would make the clone shallow.
    SHALLOW_EXCLUDE_ARG=""
    if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
      SHALLOW_EXCLUDE_ARG="--shallow-exclude=refs/heads/${TARGET_BRANCH}"
    fi
    echo "Fetching remote branch ${BRANCH} before the forced retry..."
    BRANCH_FETCH_OUTPUT="$(git_net fetch ${SHALLOW_EXCLUDE_ARG:+"${SHALLOW_EXCLUDE_ARG}"} origin \
      "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" 2>&1)" && BRANCH_FETCH_RC=0 || BRANCH_FETCH_RC=$?
    # The push remote URL carries PUSH_TOKEN.
    BRANCH_FETCH_OUTPUT="$(_redact_literal_token "${BRANCH_FETCH_OUTPUT}" "${PUSH_TOKEN}")"
    print_sanitized_gha_log "${BRANCH_FETCH_OUTPUT}"
    if [ "${BRANCH_FETCH_RC}" -ne 0 ]; then
      PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}
${BRANCH_FETCH_OUTPUT}")"
      post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}
Could not fetch '${BRANCH}' before the forced retry:
${BRANCH_FETCH_OUTPUT}"
    fi
    refuse_unless_agent_commits
    FORCE_PUSH_OUTPUT=""
    if ! FORCE_PUSH_OUTPUT="$(forge_push_branch "${BRANCH}" --force-with-lease 2>&1)"; then
      print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
      PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}")"
      post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}
${FORCE_PUSH_OUTPUT}"
    fi
    print_sanitized_gha_log "${FORCE_PUSH_OUTPUT}"
  else
    PUSH_CATEGORY="$(categorize_push_failure "${PUSH_OUTPUT}")"
    post_fail_to_issue "${PUSH_CATEGORY}" "${PUSH_OUTPUT}"
  fi
fi
BRANCH_PUSHED=true

# ---------------------------------------------------------------------------
# 8. Create PR/MR
# ---------------------------------------------------------------------------

EXISTING_PR_NUM="$(forge_list_prs_for_branch "${BRANCH}")" || true

if [ -n "${EXISTING_PR_NUM}" ]; then
  EXISTING_PR_URL="$(forge_get_pr_url "${EXISTING_PR_NUM}")"
  echo "PR #${EXISTING_PR_NUM} already exists — branch updated with new commits"
  echo "PR: ${EXISTING_PR_URL}"
  forge_write_output "pr_url" "${EXISTING_PR_URL}"

  if [ "${WORK_ITEM_TRACKER}" = "jira" ] && [ -n "${_jira_origin_hmac_key_saved:-}" ]; then
    EXISTING_PR_DETAILS="$(forge_get_pr_details "${EXISTING_PR_NUM}" "body")" \
      || post_fail_to_issue jira-origin-signing-failed "Could not read existing PR/MR description for Jira origin signing"
    EXISTING_PR_BODY="$(printf '%s' "${EXISTING_PR_DETAILS}" | jq -r '.body // .description // ""')" \
      || post_fail_to_issue jira-origin-signing-failed "Could not parse existing PR/MR description for Jira origin signing"
    sign_jira_origin_for_pr "${EXISTING_PR_NUM}" "${EXISTING_PR_URL}" "${EXISTING_PR_BODY}" \
      || post_fail_to_issue jira-origin-signing-failed "Could not attach authenticated Jira origin to PR/MR ${EXISTING_PR_NUM}"
  fi

  # This path exits before the PR body is assembled, so the note goes here.
  if [ "${SIGNOFF_STRIPPED}" = "true" ] && declare -F forge_post_pr_comment >/dev/null; then
    forge_retry_transient forge_post_pr_comment "${EXISTING_PR_NUM}" \
      "Removed a Signed-off-by trailer from ${SIGNOFF_STRIPPED_COUNT} agent commit(s) on this branch." \
      || gha_echo warning "Could not post the Signed-off-by strip note to PR #${EXISTING_PR_NUM}"
  fi

  enable_auto_merge "${EXISTING_PR_NUM}" "${REPO_FULL_NAME}" existing
  if [ "${EXTERNAL_WORK_ITEM}" != "true" ]; then
    maybe_assign_pr "${EXISTING_PR_NUM}"
  fi
  if ! post_jira_stage_update "pushed new commits to" "${EXISTING_PR_URL}"; then
    gha_echo error "Failed to write the code-stage update to Jira issue ${WORK_ITEM_KEY}"
    exit 1
  fi
  exit 0
fi

echo "Creating PR..."

# When the agent made multiple commits, the first commit is typically the
# primary work and the last may be a minor follow-up (e.g. lint fix). Use
# the first commit's subject for the PR title in that case.
COMMIT_COUNT="$(git rev-list --count "${MERGE_BASE}..HEAD")"
if [ "${COMMIT_COUNT}" -gt 1 ]; then
  COMMIT_SUBJECT="$(git log --format='%s' --reverse "${MERGE_BASE}..HEAD" | sed -n '1p')"
else
  COMMIT_SUBJECT="$(git log -1 --format='%s' HEAD)"
fi

# Read pr_body from agent output. Fall back to commit body if absent.
PR_BODY_FROM_RESULT=""
if [ -n "${RESULT_FILE}" ]; then
  _pinned_res="$(pinned_path result)" || post_fail_to_issue gate-tamper "result file pin verification failed"
  if ! PR_BODY_FROM_RESULT="$(jq -r '.pr_body // empty' "${_pinned_res}" 2>/dev/null)"; then
    gha_echo notice "Failed to parse pr_body from result file; using commit body"
    PR_BODY_FROM_RESULT=""
  fi
fi

# Secret-scan pr_body — it lives outside the git tree so gitleaks (step 3)
# never sees it, but it becomes a public PR description.
PR_BODY_SCAN_STATUS="skipped"
if [ -n "${PR_BODY_FROM_RESULT}" ]; then
  GL_RC=0
  scan_public_text "${PR_BODY_FROM_RESULT}" || GL_RC=$?
  if [ "${GL_RC}" -eq 0 ]; then
    PR_BODY_SCAN_STATUS="passed"
  elif [ "${GL_RC}" -eq 2 ]; then
    gha_echo warning "BLOCKED — secret detected in pr_body; checking commit-body fallback"
    PR_BODY_FROM_RESULT=""
    PR_BODY_SCAN_STATUS="blocked"
  else
    gha_echo warning "gitleaks scan failed (exit ${GL_RC}); checking commit-body fallback"
    PR_BODY_FROM_RESULT=""
    PR_BODY_SCAN_STATUS="error"
  fi
fi

extract_commit_body() {
  local raw
  raw="$(git log -1 --format='%b' HEAD \
    | sed '/^Signed-off-by:/d' \
    | sed '/^Authored-by:/d' \
    | sed '/^Closes #/d' \
    | sed '/^Related to #/d' \
    | sed -e ':a' -e '/^\n*$/{' -e '$d' -e 'N' -e 'ba' -e '}')"
  echo "${raw}" | awk '
    /^$/           { if (buf) print buf; print; buf=""; next }
    /^[-*#>]|^  /  { if (buf) print buf; buf=""; print; next }
    /^Closes /     { if (buf) print buf; buf=""; print; next }
    /^Related to / { if (buf) print buf; buf=""; print; next }
                   { buf = (buf ? buf " " $0 : $0) }
    END            { if (buf) print buf }
  '
}

if [ -n "${PR_BODY_FROM_RESULT}" ]; then
  # Strip Signed-off-by globally (agents must never produce DCO trailers),
  # then strip trailing closing-keyword footer lines so the script appends
  # them once. Closing keywords mid-body are preserved intentionally.
  # Only exact GitHub auto-close syntax is matched (e.g. "Closes #42",
  # "Fixes org/repo#1"). Variants like "Closes: #42" or "closes(#42)"
  # are intentionally ignored — they don't trigger GitHub auto-close.
  PR_BODY_CLEAN="$(printf '%s\n' "${PR_BODY_FROM_RESULT}" | sed '/^Signed-off-by:/d')"
  COMMIT_BODY="$(printf '%s\n' "${PR_BODY_CLEAN}" | awk '
    { lines[NR] = $0 }
    END {
      end = NR
      while (end > 0) {
        l = lines[end]
        if (l == "" || l ~ /^[Cc]lose[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Ff]ix(e[sd])? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]esolve[sd]? (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/ || l ~ /^[Rr]elated to (#|[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+#)[0-9]+$/)
          end--
        else
          break
      }
      for (i = 1; i <= end; i++)
        print lines[i]
    }
  ')"
else
  COMMIT_BODY="$(extract_commit_body)"
fi

# ---------------------------------------------------------------------------
# Ensure PR title includes an issue reference — unless the agent opted out.
#
# Many repos enforce PR title conventions like "type(TICKET): description".
# The code agent may produce a plain "type: description" commit subject that
# omits the issue reference. When the title follows conventional commit format
# (word + colon), inject the issue number as a scope if no scope is present.
# Skip injection when inject_issue_scope is false: the target repo treats
# scope as a codebase-area noun, not a ticket id.
# ---------------------------------------------------------------------------
if echo "${COMMIT_SUBJECT}" | grep -qE '^[a-z]+\('; then
  # Already has a scope — e.g. "fix(#42): ..." or "feat(ui): ..."
  PR_TITLE="${COMMIT_SUBJECT}"
elif echo "${COMMIT_SUBJECT}" | grep -qE '^[a-z]+: '; then
  if [ "${INJECT_ISSUE_SCOPE}" = "false" ]; then
    PR_TITLE="${COMMIT_SUBJECT}"
  elif [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    PR_TITLE="$(echo "${COMMIT_SUBJECT}" | sed "s/^\([a-z]*\): /\1(${WORK_ITEM_KEY}): /")"
  else
    PR_TITLE="$(echo "${COMMIT_SUBJECT}" | sed "s/^\([a-z]*\): /\1(#${ISSUE_NUMBER}): /")"
  fi
else
  # Non-conventional title — leave as-is
  PR_TITLE="${COMMIT_SUBJECT}"
fi

# Injecting the scope runs after the agent validated its subject with gitlint,
# so it can push a compliant subject past T1 (fullsend-ai/fullsend#1626). Keep the subject then.
if [ "${PR_TITLE}" != "${COMMIT_SUBJECT}" ] && [ -f .gitlint ]; then
  TITLE_MAX="$(awk -F= '/^\[/ { s = ($0 == "[title-max-length]") }
    s && $1 ~ /^[[:space:]]*line-length[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' .gitlint)"
  [[ "${TITLE_MAX}" =~ ^[0-9]+$ ]] || TITLE_MAX=72 # gitlint's T1 default
  if [ "$(LC_ALL=C.UTF-8 bash -c 'echo "${#1}"' _ "${PR_TITLE}")" -gt "${TITLE_MAX}" ]; then
    gha_echo warning "PR title would exceed .gitlint title-max-length (${TITLE_MAX}) with the injected scope; using the commit subject"
    PR_TITLE="${COMMIT_SUBJECT}"
  fi
fi

if [ -z "${COMMIT_BODY}" ]; then
  COMMIT_BODY="$(extract_commit_body)"
fi

# The origin record is post-script-owned: drop any work-item comment the agent
# wrote, repeating until stable so removal cannot assemble a new one. An
# unclosed opener would hide the managed footer, so it is removed too. The
# comment may span lines, so the pattern matches newlines explicitly.
# Markdown code renders as literal text, so an example of the comment inside a
# fenced block or an inline code span is kept: the jq pattern consumes code
# first (scanning left to right, so the earliest construct wins as in
# CommonMark) and removes only comments outside it. A backslash-escaped
# backtick opens no span, and an unclosed fence is not treated as code, so
# neither can shelter a comment. An ordinary HTML comment, tag or autolink is
# consumed whole the same way, so a backtick inside one cannot open a span that
# shelters a live comment. An ordinary comment that is unclosed runs to the end
# of the text, or stops before a work-item opener, which is still removed.
# Indented code is not recognized, so a comment there
# is removed.
while :; do
  _commit_body_clean="$(printf '%s' "${COMMIT_BODY}" | jq -Rrs "${_WORK_ITEM_STRIP_JQ}")"
  [ "${_commit_body_clean}" = "${COMMIT_BODY}" ] && break
  COMMIT_BODY="${_commit_body_clean}"
done

# Scan the final normalized description after removing trailers and origin
# comments. Removing either can join text that was separate during the earlier
# scan.
COMMIT_BODY_SCAN_STATUS="skipped"
if [ -n "${COMMIT_BODY}" ]; then
  GL_RC=0
  scan_public_text "${COMMIT_BODY}" || GL_RC=$?
  if [ "${GL_RC}" -eq 0 ]; then
    COMMIT_BODY_SCAN_STATUS="passed"
  else
    COMMIT_BODY=""
    if [ "${GL_RC}" -eq 2 ]; then
      COMMIT_BODY_SCAN_STATUS="blocked"
    else
      COMMIT_BODY_SCAN_STATUS="error"
    fi
    gha_echo warning "Commit body secret scan did not pass; using generic description"
  fi
fi

if [ -z "${COMMIT_BODY}" ]; then
  if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
    DESCRIPTION="Automated implementation for ${WORK_ITEM_KEY}."
  else
    DESCRIPTION="Automated implementation for issue #${ISSUE_NUMBER}."
  fi
else
  DESCRIPTION="${COMMIT_BODY}"
fi

case "${PR_BODY_SCAN_STATUS}" in
  passed)  PR_BODY_SCAN_LINE="- [x] PR body secret scan passed (gitleaks — no-git)" ;;
  blocked) PR_BODY_SCAN_LINE="- [x] PR body secret scan: blocked; commit-body fallback attempted" ;;
  error)   PR_BODY_SCAN_LINE="- [x] PR body secret scan: error; commit-body fallback attempted" ;;
  *)       PR_BODY_SCAN_LINE="- [x] PR body secret scan: N/A (no PR body to scan)" ;;
esac

COMMIT_BODY_SCAN_LINE=""
case "${COMMIT_BODY_SCAN_STATUS}" in
  passed)  COMMIT_BODY_SCAN_LINE="
- [x] Final PR description secret scan passed (gitleaks — no-git)" ;;
  blocked|error) COMMIT_BODY_SCAN_LINE="
- [x] Final PR description secret scan: ${COMMIT_BODY_SCAN_STATUS}; generic description used" ;;
esac

SIGNOFF_STRIPPED_LINE=""
if [ "${SIGNOFF_STRIPPED:-false}" = "true" ]; then
  SIGNOFF_STRIPPED_LINE="
- [x] Removed Signed-off-by trailer from ${SIGNOFF_STRIPPED_COUNT} agent commit(s)"
fi

if [ "${EXTERNAL_WORK_ITEM}" = "true" ]; then
  ISSUE_REFERENCE="Related to ${WORK_ITEM_URL}"
elif [ "${CLOSES_ISSUE}" = "false" ]; then
  ISSUE_REFERENCE="Related to #${ISSUE_NUMBER}"
else
  ISSUE_REFERENCE="Closes #${ISSUE_NUMBER}"
fi

# Publish only an unsigned locator during PR creation; it is not trusted until
# the runner obtains the PR/MR number and replaces it with the HMAC record.
WORK_ITEM_ORIGIN=""
if [ "${WORK_ITEM_TRACKER}" = "jira" ]; then
  WORK_ITEM_ORIGIN="$(jq -nr --arg key "${WORK_ITEM_KEY}" --arg url "${WORK_ITEM_URL}" \
    '{source: "jira", key: $key, url: $url} | tojson | gsub("<"; "\\u003c") | gsub(">"; "\\u003e")')"
  WORK_ITEM_ORIGIN=$'\n'"<!-- fullsend:work-item ${WORK_ITEM_ORIGIN} -->"
fi

PR_BODY="${DESCRIPTION}

---

${ISSUE_REFERENCE}

### Post-script verification

- [x] Branch is not main/master (\`${BRANCH}\`)
- [x] Secret scan passed (gitleaks — \`${SCAN_RANGE}\`)
${PR_BODY_SCAN_LINE}${COMMIT_BODY_SCAN_LINE}${SIGNOFF_STRIPPED_LINE}"
PR_BODY+="${WORK_ITEM_ORIGIN}"

PR_CREATE_STDERR=$(mktemp)
if ! PR_URL=$(forge_create_pr \
  "${TARGET_BRANCH}" \
  "${BRANCH}" \
  "${PR_TITLE}" \
  "${PR_BODY}" 2>"${PR_CREATE_STDERR}"); then
  PR_CREATE_OUTPUT="$(cat "${PR_CREATE_STDERR}")"
  rm -f "${PR_CREATE_STDERR}"
  print_sanitized_gha_log "${PR_CREATE_OUTPUT}"
  post_fail_to_issue pr-creation-failed "${PR_CREATE_OUTPUT}"
fi
PR_CREATE_OUTPUT="$(cat "${PR_CREATE_STDERR}")"
rm -f "${PR_CREATE_STDERR}"
if [ -n "${PR_CREATE_OUTPUT}" ]; then
  print_sanitized_gha_log "${PR_CREATE_OUTPUT}"
fi

echo "PR created: ${PR_URL}"
forge_write_output "pr_url" "${PR_URL}"

# Apply ready-for-review label so the review agent is dispatched via the
# issues.labeled path. pull_request_target.opened requires the PR author to
# pass authorization checks that often exclude bot accounts; the label path
# is used instead (label application requires repo write access). See
# .github/scripts/check-e2e-authorization-test.sh for trusted-actor rules.
# Note: variable name is PR_NUMBER_FROM_URL (not PR_NUMBER) to avoid SC2153.
PR_NUMBER_FROM_URL="${PR_URL##*/}"
if [ "${WORK_ITEM_TRACKER}" = "jira" ]; then
  sign_jira_origin_for_pr "${PR_NUMBER_FROM_URL}" "${PR_URL}" "${PR_BODY}" \
    || post_fail_to_issue jira-origin-signing-failed "Could not attach authenticated Jira origin to PR/MR ${PR_NUMBER_FROM_URL}"
fi
forge_ensure_label "fs:review:ready"
forge_add_label "fs:review:ready" "pr" "${PR_NUMBER_FROM_URL}"

# ---------------------------------------------------------------------------
# 9. Auto-merge
# ---------------------------------------------------------------------------
enable_auto_merge "${PR_NUMBER_FROM_URL}" "${REPO_FULL_NAME}"

if [ "${EXTERNAL_WORK_ITEM}" != "true" ]; then
  maybe_assign_pr "${PR_NUMBER_FROM_URL}"
fi

# ---------------------------------------------------------------------------
# 10. Jira stage update (Jira-sourced runs only)
# ---------------------------------------------------------------------------
if ! post_jira_stage_update "opened" "${PR_URL}"; then
  gha_echo error "Failed to write the code-stage update to Jira issue ${WORK_ITEM_KEY}"
  exit 1
fi
exit
}
