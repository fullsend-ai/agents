#!/usr/bin/env bash
# shellcheck shell=bash
# trusted-target.lib.sh — fetch the target branch fresh and pin its SHA once.
#
# refs/remotes/origin/<target> in the downloaded repository is a local ref
# that the sandbox could have moved or deleted. The post-scripts size the
# authoritative secret scan and the pre-commit file list from the target
# branch, so they read it from a fresh fetch over the push remote, never from
# that ref, and reuse the pinned SHA instead of re-reading the mutable ref.
#
# The caller provides forge_push_remote_url (the forge ops lib),
# _redact_literal_token, print_sanitized_gha_log, gha_echo and
# forge_retry_transient (post-failure-report.lib.sh), and sets TARGET_BRANCH
# and PUSH_TOKEN.

[[ -n "${TRUSTED_TARGET_SH_LOADED:-}" ]] && return 0
TRUSTED_TARGET_SH_LOADED=1


# Set once by a completed pin and reused for the rest of the process; the
# library is one-shot by contract — callers must not reset it.
TRUSTED_TARGET_SHA=""

# trusted_target_fetch_pin <fail_fn>
#
# Read the tip of refs/heads/${TARGET_BRANCH} from the remote, fetch that
# branch, and set TRUSTED_TARGET_SHA to the tip ls-remote observed. Later
# calls reuse the pinned SHA without fetching again.
#
# The SHA comes from the ls-remote output parsed in this shell, never from a
# file or ref read back from the repository afterwards: files under .git can
# be rewritten by processes this script does not control. ls-remote runs
# outside the repository against a URL built here, so the repository's own
# config (url.*.insteadOf and the like) cannot point it elsewhere.
#
# The fetch never runs inside the repository either: the branch is fetched
# into a bare repository created under a fresh empty directory, and a second,
# token-free fetch from that path moves the objects into this repository.
# That second fetch writes refs/remotes/origin/${TARGET_BRANCH} for
# compatibility, but callers must use TRUSTED_TARGET_SHA for decisions.
# The pin names the commit the remote reported; the integrity of the
# downloaded object store is the download boundary's concern, not this
# helper's.
#
# <fail_fn> is the caller's failure reporter (post_fail_to_pr or
# post_fail_to_issue); it is called as `<fail_fn> setup-error <detail>` and
# must not return.
trusted_target_fetch_pin() {
  local fail_fn="$1"
  local _safe_branch
  _safe_branch="$(sanitize_gha_log_output "${TARGET_BRANCH}")"
  local remote_url ls_dir ls_output ls_err_file ls_err ls_rc fetch_output fetch_rc
  local fetch_dir bare
  local line sha ref pinned="" matches=0
  # The repository's own hooks, fsmonitor, alternate-refs command and ext::
  # transport commands must not run during these commands (command-line -c
  # wins over repo config). Same hook/fsmonitor keys as uncommitted_work_status
  # in post-code.
  local pin_cfg=(-c core.hooksPath=/dev/null -c core.fsmonitor=false
    -c core.useBuiltinFSMonitor=false -c core.alternateRefsCommand=
    -c protocol.ext.allow=never)
  if [ -n "${TRUSTED_TARGET_SHA}" ]; then
    return 0
  fi
  echo "Fetching target branch ${_safe_branch}..."
  if ! remote_url="$(forge_push_remote_url "${PUSH_TOKEN}")" || [ -z "${remote_url}" ]; then
    "${fail_fn}" setup-error \
      "Could not build the push remote URL to fetch target branch '${_safe_branch}'."
    exit 1
  fi
  # Carry over only the checkout's CA keys (restored from the pre-upload
  # snapshot) so the isolated probe can still trust the forge. Nothing else
  # from the checkout's config is passed on.
  local _ci_count=0 _ci_line
  while IFS= read -r -d '' _ci_line; do
    printf -v "GIT_CONFIG_KEY_${_ci_count}" '%s' "${_ci_line%%$'\n'*}"
    printf -v "GIT_CONFIG_VALUE_${_ci_count}" '%s' "${_ci_line#*$'\n'}"
    export "GIT_CONFIG_KEY_${_ci_count}" "GIT_CONFIG_VALUE_${_ci_count}"
    _ci_count=$((_ci_count + 1))
  done < <(git config --null --get-regexp '^http.*(sslcainfo|sslcapath)$' 2>/dev/null)
  if [ "${_ci_count}" -gt 0 ]; then
    export GIT_CONFIG_COUNT="${_ci_count}"
  fi
  # Run ls-remote from an empty directory outside the repository, with the
  # repository-locating variables cleared, so no repo-local config is read.
  # The token is in this command's argv, as it is for git push URLs here.
  ls_dir="$(mktemp -d)"
  ls_err_file="$(mktemp)"
  if ls_output="$(unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
      # shellcheck disable=SC2030
      export GIT_CEILING_DIRECTORIES="${ls_dir%/*}"
      forge_retry_transient git -C "${ls_dir}" "${pin_cfg[@]}" ls-remote -- \
        "${remote_url}" "refs/heads/${TARGET_BRANCH}" 2>"${ls_err_file}")"; then
    ls_rc=0
  else
    ls_rc=$?
  fi
  ls_err="$(cat "${ls_err_file}")"
  rm -f "${ls_err_file}"
  rmdir "${ls_dir}" 2>/dev/null || true
  fetch_rc=0
  fetch_output=""
  if [ "${ls_rc}" -eq 0 ]; then
    # The fetch never runs inside the repository either. The branch is
    # fetched into a bare repository created under a fresh empty directory
    # (its only config is what git init wrote, from an empty template), and
    # a second, token-free fetch from that path moves the objects into this
    # repository.
    fetch_dir="$(mktemp -d)"
    bare="${fetch_dir}/target.git"
    if fetch_output="$(
          unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
            GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
          # Neither fetch needs PUSH_TOKEN in its environment: the
          # credentialed one carries it in remote_url's argv.
          # shellcheck disable=SC2030
          unset PUSH_TOKEN
          # shellcheck disable=SC2031
          export GIT_CEILING_DIRECTORIES="${fetch_dir%/*}"
          {
            git -C "${fetch_dir}" "${pin_cfg[@]}" init -q --bare \
              --template= -b "${TARGET_BRANCH}" "${bare}" &&
            forge_retry_transient git -C "${fetch_dir}" "${pin_cfg[@]}" \
              --git-dir "${bare}" fetch --no-tags --no-recurse-submodules -- \
              "${remote_url}" \
              "+refs/heads/${TARGET_BRANCH}:refs/heads/${TARGET_BRANCH}"
          } 2>&1 &&
          git "${pin_cfg[@]}" fetch --no-tags --no-recurse-submodules -- \
            "${bare}" \
            "+refs/heads/${TARGET_BRANCH}:refs/remotes/origin/${TARGET_BRANCH}"
        )"; then
      fetch_rc=0
    else
      fetch_rc=$?
    fi
    rm -rf "${fetch_dir}" 2>/dev/null || true
  fi
  # Redact PUSH_TOKEN before any output can reach a log line or a posted
  # failure message: print_sanitized_gha_log only strips GHA workflow-command
  # syntax, not credential values, and forge_mask_token's ::add-mask:: is a
  # documented no-op on GitLab CI.
  ls_err="$(_redact_literal_token "${ls_err}" "${PUSH_TOKEN}")"
  fetch_output="$(_redact_literal_token "${fetch_output}" "${PUSH_TOKEN}")"
  if [ "${ls_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${ls_err}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_gha_log_output "${ls_err}")"
    exit 1
  fi
  if [ "${fetch_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${fetch_output}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_gha_log_output "${fetch_output}")"
    exit 1
  fi
  print_sanitized_gha_log "${fetch_output}"
  # ls-remote patterns match ref-name tails; keep only the exact ref.
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    sha="${line%%$'\t'*}"
    ref="${line#*$'\t'}"
    if [ "${ref}" = "refs/heads/${TARGET_BRANCH}" ]; then
      matches=$((matches + 1))
      pinned="${sha}"
    fi
  done <<< "${ls_output}"
  if [ "${matches}" -ne 1 ] || [[ ! "${pinned}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    "${fail_fn}" setup-error \
      "Could not resolve target branch '${_safe_branch}' on the remote to a single commit SHA."
    exit 1
  fi
  # Non-zero means the pinned commit is considered absent: the run stops.
  if ! git "${pin_cfg[@]}" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
    "${fail_fn}" setup-error \
      "Target branch '${_safe_branch}' commit ${pinned} is not present after the fetch."
    exit 1
  fi
  TRUSTED_TARGET_SHA="${pinned}"
  echo "Target branch ${_safe_branch} pinned at ${TRUSTED_TARGET_SHA}"
}
