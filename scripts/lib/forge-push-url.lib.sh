#!/usr/bin/env bash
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
