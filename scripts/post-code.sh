Warning: truncated output (original token count: 86835)
Total output lines: 8361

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

# Apply the last-resort label directly against the forg…46835 tokens truncated…could not be resolved for source '${head}' into target '${base}'" >&2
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
  python3 -c 'import base64,hashlib,hmac,sys; key,payload=sys.stdin.buffer.read().split(bytes([0]),1); print(base64.urlsafe_b64encode(hmac.new(key,payload,hashlib.sha256).digest()).rstrip(bytes([61])).decode())'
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
