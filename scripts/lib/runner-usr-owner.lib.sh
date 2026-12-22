#!/usr/bin/env bash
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
