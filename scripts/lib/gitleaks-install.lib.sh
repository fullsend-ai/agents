#!/usr/bin/env bash
# gitleaks-install.lib.sh — Verified gitleaks install and scan helpers.
# shellcheck shell=bash

[[ -n "${GITLEAKS_INSTALL_SH_LOADED:-}" ]] && return 0
GITLEAKS_INSTALL_SH_LOADED=1

GITLEAKS_VERSION="8.30.1"
# gitleaks_code_scan and gitleaks_range_scan return this when a scan
# configuration file on the target branch cannot be loaded; 1 stays a finding
# or scanner failure.
GITLEAKS_CONFIG_ERROR_RC=3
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

# Print the path values of the [extend] table. A rule's path is a regex, not a
# file, so path keys under other tables are not printed.
_gitleaks_extract_extend_paths() {
  local cfg="$1" line="" val="" in_extend=0
  local dq_re='^[[:space:]]*path[[:space:]]*=[[:space:]]*"([^"]*)"'
  local sq_re="^[[:space:]]*path[[:space:]]*=[[:space:]]*'([^']*)'"
  local hdr_re='^[[:space:]]*\[' ext_re='^[[:space:]]*\[[[:space:]]*extend[[:space:]]*\]'
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    if [[ "${line}" =~ ${hdr_re} ]]; then
      if [[ "${line}" =~ ${ext_re} ]]; then in_extend=1; else in_extend=0; fi
      continue
    fi
    (( in_extend )) || continue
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

# Copy the [extend] file REL, named in FROM, from the target branch commit into
# EXT_DIR. On failure, name the file on stderr and return 1.
_gitleaks_stage_extend_blob() {
  local repo="$1" sha="$2" rel="$3" ext_dir="$4" from="$5" oid="" rc=0 shown=""
  while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
  shown="${rel}"
  if _gitleaks_has_ctrl "${shown}"; then shown="(path has control characters)"; fi
  if ! _gitleaks_valid_extend_path "${rel}"; then
    printf '[extend] path %s in %s must be a relative path inside the repository\n' "${shown}" "${from}" >&2
    return 1
  fi
  oid="$(_gitleaks_target_blob "${repo}" "${sha}" "${rel}")" || rc=$?
  case "${rc}" in
    0) ;;
    2) printf '%s, named by [extend] in %s, is not on the target branch\n' "${shown}" "${from}" >&2; return 1 ;;
    3) printf 'could not read %s, named by [extend] in %s, from the target branch commit\n' "${shown}" "${from}" >&2; return 1 ;;
    *) printf '%s, named by [extend] in %s, must be a regular file on the target branch; replace a symlink with the file itself\n' "${shown}" "${from}" >&2; return 1 ;;
  esac
  if { [[ "${rel}" == */* ]] && ! mkdir -p -- "${ext_dir}/${rel%/*}"; } \
     || ! git -C "${repo}" cat-file blob "${oid}" > "${ext_dir}/${rel}"; then
    printf 'could not read %s, named by [extend] in %s, from the target branch commit\n' "${shown}" "${from}" >&2
    return 1
  fi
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
        printf 'could not read .gitleaks.toml from the target branch commit\n' >&2
        rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
      fi
      extra+=(--config "${cd_tmp}/repo.toml")
      while IFS= read -r rel; do
        while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
        if ! _gitleaks_stage_extend_blob "${repo}" "${TRUSTED_TARGET_SHA}" "${rel}" "${ext_dir}" ".gitleaks.toml"; then
          rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
        fi
        l1_files+=("${rel}")
      done < <(_gitleaks_extract_extend_paths "${cd_tmp}/repo.toml")
      for l1 in ${l1_files[@]+"${l1_files[@]}"}; do
        while IFS= read -r rel; do
          while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
          if [[ ! -e "${ext_dir}/${rel}" ]] \
             && ! _gitleaks_stage_extend_blob "${repo}" "${TRUSTED_TARGET_SHA}" "${rel}" "${ext_dir}" "${l1}"; then
            rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
          fi
        done < <(_gitleaks_extract_extend_paths "${ext_dir}/${l1}")
      done
    elif (( cfg_rc == 3 )); then
      printf 'could not read .gitleaks.toml from the target branch commit\n' >&2
      rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
    elif (( cfg_rc != 2 )); then
      printf '.gitleaks.toml must be a regular file on the target branch; replace a symlink with the file itself\n' >&2
      rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
    fi
    ign_oid="$(_gitleaks_target_blob "${repo}" "${TRUSTED_TARGET_SHA}" ".gitleaksignore")" || ign_rc=$?
    if (( ign_rc == 0 )); then
      if ! git -C "${repo}" cat-file blob "${ign_oid}" > "${cd_tmp}/repo.ignore"; then
        printf 'could not read .gitleaksignore from the target branch commit\n' >&2
        rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
      fi
      extra+=(--gitleaks-ignore-path "${cd_tmp}/repo.ignore")
    elif (( ign_rc == 3 )); then
      printf 'could not read .gitleaksignore from the target branch commit\n' >&2
      rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
    elif (( ign_rc != 2 )); then
      printf '.gitleaksignore must be a regular file on the target branch; replace a symlink with the file itself\n' >&2
      rm -rf "${cd_tmp}"; return "${GITLEAKS_CONFIG_ERROR_RC}"
    fi
  fi
  _GITLEAKS_WORKDIR="${ext_dir}" gitleaks "$@" ${extra[@]+"${extra[@]}"} || rc=$?
  if [[ -n "${cd_tmp}" ]]; then rm -rf "${cd_tmp}"; fi
  # The configuration-error code is reserved for the checks above.
  if (( rc == GITLEAKS_CONFIG_ERROR_RC )); then rc=1; fi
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
  if (( rc == GITLEAKS_CONFIG_ERROR_RC )); then return "${rc}"; fi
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
