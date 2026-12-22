#!/usr/bin/env bash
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
_CR_CONFIG_PARSE_FILE="" _CR_CONFIG_PARSE_ERROR=""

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
  local gd="$1" nested_wt="${2:-}" is_top="${3:-0}" p="" tmp_cfg="" rec="" key="" val="" rc=0 i=0 cfg_err=""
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
  cfg_err="$(git config --file "${gd}/config" --no-includes --null --list 2>&1 >/dev/null)" || rc=$?
  if (( rc != 0 )); then
    rm -f "${tmp_cfg}"
    _CR_CONFIG_PARSE_FILE="${gd#"${_CR_REPO_DIR}"/}/config" _CR_CONFIG_PARSE_ERROR="${cfg_err:-git config exited ${rc}}"
    return 1
  fi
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
  _CR_CONFIG_PARSE_FILE="" _CR_CONFIG_PARSE_ERROR=""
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
  if ! git_sanitize; then
    if [[ -n "${_CR_CONFIG_PARSE_ERROR}" ]]; then
      clean_room_fatal "$(_cr_log_text "clean_room_repo: git cannot parse ${_CR_CONFIG_PARSE_FILE}: ${_CR_CONFIG_PARSE_ERROR}")"
    fi
    clean_room_fatal "clean_room_repo: invalid git repository layout or config"
  fi
  _cr_write_global_gitconfig || clean_room_fatal "clean_room_repo: failed to write global git config"
}

# One log line with workflow commands neutralized, via _sanitize_workflow_value
# (post-failure-report.lib.sh) when the caller has loaded it.
_cr_log_text() {
  local v="$1"
  if declare -F _sanitize_workflow_value >/dev/null 2>&1; then
    v="$(_sanitize_workflow_value "${v}")"
  else
    v="${v//%/%25}"; v="${v//::/}"
  fi
  local LC_ALL=C
  printf '%s' "${v//[[:cntrl:]]/ }"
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
