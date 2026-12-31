#!/bin/bash
# GENERATED from validate-code-output.src.sh — DO NOT EDIT. Run: make script-build
{ # bundle-sh: parse-whole-file — the closing brace is the last line
# bundle-sh: parse-whole-file
# validate-code-output.src.sh — Validate code/fix agent output: schema + pre-commit.
#
# Wraps validate-output-schema.sh's schema check with an additional pre-commit
# gate run against TARGET_REPO_DIR.  Used as the validation_loop.script for the
# code and fix harnesses so that a lint or type-check failure consumes a retry
# iteration (with feedback) instead of ending the run terminally in the
# post-script.
#
# The pre-commit check runs on the runner (not in the sandbox), so it has
# full network access and the repo's pre-commit tool dependencies are already
# installed by the pre-script.
#
# Required env vars:
#   FULLSEND_OUTPUT_SCHEMA — path to the JSON Schema file
#
# Optional env vars:
#   FULLSEND_OUTPUT_FILE   — filename to validate (default: agent-result.json)
#   TARGET_REPO_DIR        — path to the target repo (empty on sweep path)
#   TARGET_BRANCH          — branch the PR targets (for merge-base derivation)
#
# Category gating:
#   pre-commit-blocked — agent-fixable; consumes a retry iteration
#   signed-off-by      — NOT agent-fixable; soft-pass (post-script strips it)
#   secret-scan        — NOT agent-fixable; soft-pass (post-script handles terminally)
#   infra/transient    — NOT agent-fixable; soft-pass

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
CLEAN_ROOM_DISCARD=1 CLEAN_ROOM_TOOLS="git jq python3" clean_room_enter "$@"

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

# ============================================================================
# Part 1: Schema validation (inline from validate-output-schema.sh)
# ============================================================================

: "${FULLSEND_OUTPUT_SCHEMA:?FULLSEND_OUTPUT_SCHEMA must be set}"

OUTPUT_DIR="output"
if [[ ! -d "${OUTPUT_DIR}" ]]; then
  echo "FAIL: output directory not found"
  exit 1
fi

_output_file="${FULLSEND_OUTPUT_FILE:-agent-result.json}"
_output_file="$(basename "${_output_file}")"
RESULT_FILE="${OUTPUT_DIR}/${_output_file}"
if [[ ! -f "${RESULT_FILE}" || -L "${RESULT_FILE}" ]]; then
  echo "FAIL: ${RESULT_FILE} not found"
  exit 1
fi
pin_file result "${RESULT_FILE}" || { echo "FAIL: cannot pin ${RESULT_FILE}"; exit 1; }
_schema_abs="${FULLSEND_OUTPUT_SCHEMA}"
[[ "${_schema_abs}" == /* ]] || _schema_abs="${PWD}/${_schema_abs}"
if [[ -L "${_schema_abs}" ]]; then
  if ! _schema_src="$(_cr_sibling_link_target "${_schema_abs}")"; then
    echo "FAIL: Cannot pin output schema '${FULLSEND_OUTPUT_SCHEMA}': it is a symlink that does not point to a regular file in the same directory"
    exit 1
  fi
  # shellcheck disable=SC2034 # read by pinned_path and pins_changed in clean-room.lib.sh
  _CR_SCHEMA_LINK="${_schema_abs}"
else
  # shellcheck disable=SC2034 # read by pinned_path and pins_changed in clean-room.lib.sh
  _CR_SCHEMA_LINK=""
  _schema_src="${_schema_abs}"
fi
{ [[ -f "${_schema_src}" && ! -L "${_schema_src}" ]] && pin_file schema "${_schema_src}"; } \
  || { echo "FAIL: cannot pin ${FULLSEND_OUTPUT_SCHEMA}"; exit 1; }
if [[ -n "${FULLSEND_DIR:-}" ]]; then
  pin_file fullsend-config "${FULLSEND_DIR}/config.yaml" || { echo "FAIL: cannot pin ${FULLSEND_DIR}/config.yaml"; exit 1; }
  pin_file fullsend-config-base "${FULLSEND_DIR}/config.base.yaml" || { echo "FAIL: cannot pin ${FULLSEND_DIR}/config.base.yaml"; exit 1; }
fi
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  pin_file manifest "${RUNNER_TEMP}/fullsend-fix-finding-threads.json" || { echo "FAIL: cannot pin finding-thread manifest"; exit 1; }
fi

PINNED_RESULT="$(pinned_path result)"
PINNED_SCHEMA="$(pinned_path schema)"
echo "Validating: ${RESULT_FILE} against ${FULLSEND_OUTPUT_SCHEMA}"

if ! python3 -I -m json.tool "${PINNED_RESULT}" > /dev/null 2>&1; then
  echo "FAIL: ${RESULT_FILE} is not valid JSON"
  exit 1
fi

if ! python3 -I -c "import jsonschema; jsonschema.Draft202012Validator" 2>/dev/null; then
  echo "FAIL: python3 jsonschema package with Draft202012Validator is not installed (required by ADR 0022)"
  exit 1
fi

if ! python3 -I -c "
import json, sys
from jsonschema import Draft202012Validator, ValidationError

with open(sys.argv[1]) as f:
    instance = json.load(f)
with open(sys.argv[2]) as f:
    schema = json.load(f)
try:
    Draft202012Validator(schema).validate(instance)
    print('PASS: output validated against schema')
except ValidationError as e:
    print(f'FAIL: schema validation error: {e.message}')
    if e.path:
        print(f'  at: {\".\".join(str(p) for p in e.path)}')
    if 'properties' in e.schema:
        allowed = ', '.join(sorted(e.schema['properties'].keys()))
        print(f'  allowed properties: {allowed}')
    sys.exit(1)
" "${PINNED_RESULT}" "${PINNED_SCHEMA}"; then
  exit 1
fi

# ============================================================================
# Part 2: Pre-commit gate against TARGET_REPO_DIR
# ============================================================================

if [ -z "${TARGET_REPO_DIR:-}" ] || [ ! -d "${TARGET_REPO_DIR}" ]; then
  echo "TARGET_REPO_DIR empty or absent — skipping pre-commit gate (sweep path)"
  exit 0
fi

AGENT_TARGET="$(jq -r '.target_branch // empty' "${PINNED_RESULT}" 2>/dev/null || true)"
TARGET_BRANCH="${AGENT_TARGET:-${TARGET_BRANCH:-main}}"

clean_room_repo "${TARGET_REPO_DIR}"

# --- Derive changed files (merge-base fallback chain per post-code.src.sh) ---

MERGE_BASE="$(git merge-base "origin/${TARGET_BRANCH}" HEAD 2>/dev/null)" \
  || MERGE_BASE=""
if [ -n "${MERGE_BASE}" ]; then
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"
  SCAN_RANGE="${MERGE_BASE}..HEAD"
else
  gha_echo warning "Could not determine merge-base — trying origin/${TARGET_BRANCH}..HEAD"
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "origin/${TARGET_BRANCH}..HEAD" 2>/dev/null \
    || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
  SCAN_RANGE="HEAD~1..HEAD"
fi

if [ -z "${CHANGED_FILES}" ]; then
  echo "No changed files — skipping pre-commit gate"
  exit 0
fi

echo "Changed files for pre-commit gate:"
echo "${CHANGED_FILES}" | sed 's/^/  /'

# --- Check for Signed-off-by trailers ---
#
# Soft-pass, same bucket as secret-scan: the post-scripts strip the trailer,
# so failing here would burn an iteration for something already repaired.
# A rewrite here is impossible anyway — TARGET_REPO_DIR is an extracted copy
# and PRECOMMIT_GATE_AUTOFIX="false" forbids git writes.
echo "Checking for Signed-off-by trailers..."
if git log --format='%B' "${SCAN_RANGE}" | grep -q '^Signed-off-by:'; then
  gha_echo warning "Signed-off-by trailer present — deferring to post-script (strips it); not consuming an iteration"
fi

# --- Install pre-commit tool dependencies ---
_inst_rc=0
precommit_install_deps "${TARGET_BRANCH}" || _inst_rc=$?
if gate_tampered; then
  echo "FAIL: gate-tamper — ${GATE_TAMPER}"
  exit 1
fi
if [ "${_inst_rc}" -ne 0 ]; then
  gha_echo warning "Pre-commit tool installer failed (setup-error) — soft-pass; deferring to post-script"
  exit 0
fi

# --- Run pre-commit gate (check-only, no auto-fix) ---
# The validation loop feeds failures back to the agent via feedback_mode:
# append.  Auto-fix + amend is not appropriate here because TARGET_REPO_DIR
# is an extracted copy — changes would be invisible to the sandbox agent.
# shellcheck disable=SC2034
PRECOMMIT_GATE_AUTOFIX="false"

changed_array=()
while IFS= read -r _line; do
  changed_array+=("${_line}")
done <<< "${CHANGED_FILES}"

precommit_run_gate changed_array "${SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}"

# --- Category gating ---
#
# In check-only mode the lib never reaches its auto-fix branch, which is the
# only place it sets a category other than pre-commit-blocked. So the
# classification the header promises (secret-scan and infra soft-pass) has
# to be derived here, from the hook output itself:
#
#   secret-scan — every failed hook is a secret scanner. The agent cannot
#                 usefully act on a gitleaks/detect-secrets verdict inside a
#                 retry, and the post-script owns terminal handling of it.
#   infra       — pre-commit itself failed before running any hook (no
#                 "- hook id:" lines): bad manifest/config, or a hook-repo
#                 fetch failure on the runner. Nothing the agent can fix.
#
# A hook that fails with "Executable ... not found" still carries a hook id
# and is deliberately NOT soft-passed here: it usually sits alongside
# fixable failures, and dropping the whole iteration would lose those.
# That case is #3746's to classify.
classify_checkonly_failure() {
  local detail="$1"
  local hook_ids
  hook_ids="$(printf '%s\n' "${detail}" | sed -n 's/^- hook id: //p')"
  if [ -z "${hook_ids}" ]; then
    if printf '%s' "${detail}" | grep -qE \
         'An unexpected error has occurred|Invalid(Manifest|Config)Error|Could not resolve host|unable to access|Failed to fetch|failed to clone'; then
      echo "infra"; return 0
    fi
    echo "pre-commit-blocked"; return 0
  fi
  if ! printf '%s\n' "${hook_ids}" | grep -qvE 'gitleaks|detect-secrets|detect-private-key|secret'; then
    echo "secret-scan"; return 0
  fi
  echo "pre-commit-blocked"
}

case "${PRECOMMIT_GATE_RESULT}" in
  pass|skip)
    if gate_tampered; then
      echo "FAIL: gate-tamper — ${GATE_TAMPER}"
      exit 1
    fi
    ;;
  fail)
    CATEGORY="${PRECOMMIT_GATE_CATEGORY}"
    if [ "${CATEGORY}" = "pre-commit-blocked" ]; then
      CATEGORY="$(classify_checkonly_failure "${PRECOMMIT_GATE_DETAIL}")"
    fi
    case "${CATEGORY}" in
      pre-commit-blocked)
        echo "FAIL: ${CATEGORY} — fix the hook failures reported above"
        exit 1
        ;;
      gate-tamper)
        echo "FAIL: ${CATEGORY} — ${PRECOMMIT_GATE_DETAIL}"
        exit 1
        ;;
      setup-error)
        gha_echo warning "pre-commit setup-error (${PRECOMMIT_GATE_DETAIL}) — soft-pass; deferring to post-script"
        ;;
      secret-scan)
        gha_echo warning "secret-scan hook failure — deferring to post-script (terminal); not consuming an iteration"
        ;;
      infra)
        gha_echo warning "pre-commit itself failed before running hooks (infra/transient) — soft-pass; not consuming an iteration"
        ;;
    esac
    ;;
esac
exit
}
