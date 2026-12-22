#!/usr/bin/env bash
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
