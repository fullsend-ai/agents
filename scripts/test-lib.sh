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
  printf 'case " $* " in *" https://x-access-token:"*|*" https://oauth2:"*) exec bash "%s" %s "$@" ;; esac' \
    "${PIN_LS_REMOTE_SHIM}" "$1"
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
