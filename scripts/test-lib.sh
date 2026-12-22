#!/usr/bin/env bash
# test-lib.sh — Shared helpers for agent script tests.
#
# Source from *-test.sh files that execute bundled or source agent scripts.

# shellcheck shell=bash

[[ -n "${AGENTS_TEST_LIB_SH_LOADED:-}" ]] && return 0
AGENTS_TEST_LIB_SH_LOADED=1

# Jira credentials from the developer's environment would change which
# credential mode the scripts select; tests set exactly what they need.
unset FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL FULLSEND_JIRA_CLIENT_ID \
  FULLSEND_JIRA_CLIENT_SECRET JIRA_TOKEN JIRA_USER_EMAIL JIRA_API_URL

export TRUSTED_TOOLS_TEST_HARNESS=agents-test-lib
_tl_test_dirs="${TMPDIR:-/tmp}:"
for _tl_dir in "${HOMEBREW_PREFIX:-}" "${VIRTUAL_ENV:-}"; do
  [ -n "${_tl_dir}" ] && _tl_test_dirs="${_tl_test_dirs}${_tl_dir}:"
done
export TRUSTED_TOOLS_TEST_DIRS="${_tl_test_dirs}"
unset _tl_test_dirs _tl_dir

plant_home_tools() {
  local dir="$1" log="$2" name real
  shift 2
  mkdir -p "${dir}"
  for name in "$@"; do
    real="$(command -v "${name}" 2>/dev/null || true)"
    [ -n "${real}" ] || continue
    printf '#!/bin/sh\necho "planted %s" >> "%s"\nexec "%s" "$@"\n' \
      "${name}" "${log}" "${real}" > "${dir}/${name}"
    chmod +x "${dir}/${name}"
  done
}

filter_on_e2e_check() {
  local name="$1" script="$2" dir out rc=0 t
  shift 2
  dir="$(mktemp -d)"
  mkdir -p "${dir}/bin" "${dir}/home"
  for t in git gh glab jq curl python3 base64 mktemp sed dirname; do
    printf '#!/bin/sh\necho "mock %s" >> "%s"\n' "${t}" "${dir}/mock.log" > "${dir}/bin/${t}"
    chmod +x "${dir}/bin/${t}"
  done
  out="$(cd "${dir}" && env -i HOME="${dir}/home" PATH="${dir}/bin" "$@" "${BASH}" "${script}" 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${name} — expected a refusal, got success"
  elif [[ "${out}" != *"required tool git is only in ${dir}/bin"* ]]; then
    echo "FAIL: ${name} — refusal did not name git and excluded directory: ${out}"
  elif [ -s "${dir}/mock.log" ]; then
    echo "FAIL: ${name} — tools from excluded directory ran: $(sort -u "${dir}/mock.log" | tr '\n' ' ')"
  else
    echo "PASS: ${name}"
    rm -rf "${dir}"
    return 0
  fi
  rm -rf "${dir}"
  return 1
}

# SCRIPT_TEST_TARGET=source|bundled (default: source)
resolve_agent_script() {
  local base="$1"
  local dir="${2:-$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)}"

  if [[ "${SCRIPT_TEST_TARGET:-source}" == "bundled" ]]; then
    echo "${dir}/${base}.sh"
  else
    echo "${dir}/${base}.src.sh"
  fi
}

# Publish runs require PRE_AGENT_HEAD; workflows always set it. Default it
# to the commit before the agent's last one, as the script did when unset.
ensure_pre_agent_head_default() {
  if [ -n "${TEST_UNSET_PRE_AGENT_HEAD:-}" ]; then
    unset PRE_AGENT_HEAD
  else
    : "${PRE_AGENT_HEAD:=$(git -C "${REPO_DIR}" rev-parse HEAD~1 2>/dev/null || true)}"
    export PRE_AGENT_HEAD
  fi
}

# pin_shim_dispatch <real_git_text> — print the mock-git dispatch line that
# maps the credentialed forge URL onto the fixture remote. The output is the
# literal text the generated mock should contain (unquoted heredocs insert
# command-substitution output verbatim), so the pattern keeps its plain "$*".
pin_shim_dispatch() {
  printf 'if [ "$1 $2 $4 $5 $6" = "config --file --no-includes --null --list" ] && [ -f "$3" ]; then _orig="$("%s" config --file "$3" --no-includes --get remote.origin.url 2>/dev/null || true)"; case "${_orig}" in /*|file://*) printf "%%s\\n" "${_orig}" > "${3%%/config}/.test-fixture-origin" 2>/dev/null || true ;; esac; fi\nif [ "$1 $2 $3" = "config --replace-all remote.origin.url" ] && [ -f "${PWD}/.git/.test-fixture-origin" ]; then exec "%s" config --replace-all remote.origin.url "$(cat "${PWD}/.git/.test-fixture-origin")"; fi\ncase " $* " in *" https://x-access-token:"*|*" https://oauth2:"*|*" ls-remote -- https://"*"/"*.git" "*|*" fetch "*" https://"*"/"*.git" "*) exec bash "%s" %s "$@" ;; esac' \
    "$1" "$1" "${PIN_LS_REMOTE_SHIM}" "$1"
}

parse_script_test_args() {
  for arg in "$@"; do
    case "${arg}" in
      --bundled)
        export SCRIPT_TEST_TARGET=bundled
        ;;
    esac
  done
}
