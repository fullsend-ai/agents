#!/usr/bin/env bash
# shellcheck shell=bash
# issues-cli.lib.sh — Issue reads, duplicate search, creation, label and
# component changes through the fullsend CLI.
#
# Bundled into the triage and retro scripts. The `fullsend issues create`,
# `add-label` and `remove-label` commands check the destination against the
# effective allowed_targets policy at the point of the write: a
# connections.<name> entry or the legacy tracker.<provider> block, layered
# over config.base.yaml. The scripts do not read that policy themselves.
#
# A destination the policy or the tracker refuses exits with
# ISSUES_CLI_DENIED_RC (12). `add-label --only-if-exists` exits with
# ISSUES_CLI_SKIPPED_RC (13) when the tracker does not know the label and
# leaves the issue unchanged. Otherwise `add-label` creates a missing label,
# with --color and --description when given; an existing label's metadata
# is never changed. The component commands (`list-components`,
# `add-component`, `remove-component`) exit with ISSUES_CLI_UNSUPPORTED_RC
# (14) on a tracker without components (GitHub, GitLab) and send no
# request. `find-duplicates` exits with ISSUES_CLI_INCOMPLETE_RC (15) when it
# found no match but could not finish the search, so the absence of a match
# proves nothing. Every other failure (validation, credentials, API,
# transport) exits with status 1.
#
# Expected globals:
#   FULLSEND_TRACKER       — github, gitlab, or jira
#   ISSUES_CLI_SOURCE_REPO — GitHub/GitLab repository the run is for. The CLI
#                            always allows its source repository, which it
#                            reads from GITHUB_REPOSITORY or CI_PROJECT_PATH.
#                            Agent jobs run in the .fullsend config
#                            repository, so those name that repository; each
#                            call sets them to this value instead.
#
# Optional env vars:
#   FULLSEND_DIR           — .fullsend directory holding config.yaml
#   JIRA_TOKEN, JIRA_USER_EMAIL — Jira credentials (see jira-auth.lib.sh)

[[ -n "${ISSUES_CLI_SH_LOADED:-}" ]] && return 0
ISSUES_CLI_SH_LOADED=1

# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_DENIED_RC=12
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_SKIPPED_RC=13
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_UNSUPPORTED_RC=14
# shellcheck disable=SC2034 # read by the scripts that source this file
ISSUES_CLI_INCOMPLETE_RC=15

# Print the directory to pass as --fullsend-dir: FULLSEND_DIR when set,
# otherwise the config checkout in the CI workspace (the workspace itself for
# an org config repository, its .fullsend/ directory for a per-repo config).
# Prints nothing when no config is found; the CLI then allows only the source
# repository.
issues_cli_fullsend_dir() {
  if [[ -n "${FULLSEND_DIR:-}" ]]; then
    printf '%s\n' "${FULLSEND_DIR}"
    return 0
  fi
  local workspace="${GITHUB_WORKSPACE:-${CI_PROJECT_DIR:-/tmp}}" dir
  for dir in "${workspace}" "${workspace}/.fullsend"; do
    if [[ -f "${dir}/config.yaml" || -f "${dir}/config.base.yaml" ]]; then
      printf '%s\n' "${dir}"
      return 0
    fi
  done
}

# issues_cli SUBCOMMAND [ARGS...] — run `fullsend issues SUBCOMMAND` against
# FULLSEND_TRACKER and return its exit status. Tokens come from the
# environment (GH_TOKEN, GITLAB_TOKEN, or the Jira credentials), never argv.
issues_cli() {
  local subcommand="$1"
  shift
  local args=(issues "${subcommand}" --tracker "${FULLSEND_TRACKER}" "$@")
  local dir
  dir=$(issues_cli_fullsend_dir)
  if [[ -n "${dir}" ]]; then
    args+=(--fullsend-dir "${dir}")
  fi
  case "${FULLSEND_TRACKER}" in
    jira)
      jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" "${args[@]}"
      ;;
    github)
      GITHUB_REPOSITORY="${ISSUES_CLI_SOURCE_REPO:-${GITHUB_REPOSITORY:-}}" fullsend "${args[@]}"
      ;;
    gitlab)
      CI_PROJECT_PATH="${ISSUES_CLI_SOURCE_REPO:-${CI_PROJECT_PATH:-}}" fullsend "${args[@]}"
      ;;
    *)
      echo "ERROR: issues_cli: unsupported tracker '${FULLSEND_TRACKER}'" >&2
      return 1
      ;;
  esac
}
