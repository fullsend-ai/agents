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
# forge_retry_transient (forge-transient-retry.lib.sh), and
# _redact_literal_token, print_sanitized_gha_log, sanitize_gha_log_output
# and _POST_FAILURE_CAT (post-failure-report.lib.sh, loaded first in both
# post-scripts), and sets TARGET_BRANCH and PUSH_TOKEN.

[[ -n "${TRUSTED_TARGET_SH_LOADED:-}" ]] && return 0
TRUSTED_TARGET_SH_LOADED=1


# Set once by a completed pin and reused for the rest of the process; the
# library is one-shot by contract — callers must not reset it. The single
# exception is the controlled re-entry inside the library itself for the
# moved-target race (see the cat-file check at the end).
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
# The credentialed fetch never runs inside the repository: the branch is
# fetched into a bare repository created under a fresh empty directory. A
# second, token-free fetch from that path then moves the objects into this
# repository, locked to the file transport via GIT_ALLOW_PROTOCOL=file so no
# protocol.*.allow config, including one planted by the checkout, can allow
# anything else. The objects land via the FETCH_HEAD file — the refspec has
# no destination, so no ref is written — and
# refs/remotes/origin/${TARGET_BRANCH} is then refreshed
# with update-ref --no-deref for compatibility, but callers must use
# TRUSTED_TARGET_SHA for decisions.
# The pin names the commit the remote reported; the integrity of the
# downloaded object store is the download boundary's concern, not this
# helper's.
#
# <fail_fn> is the caller's failure reporter (post_fail_to_pr or
# post_fail_to_issue); it is called as `<fail_fn> setup-error <detail>` and
# must not return.
#
# The CA keys Git resolves for the checkout are carried into the probe
# subshells only, appended after any inherited GIT_CONFIG_* entries, so
# the caller's environment is never modified by the pin.

# _pin_apply_ca_keys — append the CA keys collected by trusted_target_fetch_pin
# (in _PIN_CA_*) after any inherited GIT_CONFIG_* entries. Call only inside an
# isolated probe subshell; the caller's environment is never modified.
_pin_apply_ca_keys() {
  [ "${_PIN_CA_COUNT:-0}" -gt 0 ] || return 0
  local _count="${GIT_CONFIG_COUNT:-0}" _i=0 _name
  [[ "${_count}" =~ ^[0-9]+$ ]] || _count=0
  while [ "${_i}" -lt "${_PIN_CA_COUNT}" ]; do
    _name="_PIN_CA_KEY_${_i}"
    printf -v "GIT_CONFIG_KEY_${_count}" '%s' "${!_name}"
    _name="_PIN_CA_VALUE_${_i}"
    printf -v "GIT_CONFIG_VALUE_${_count}" '%s' "${!_name}"
    export "GIT_CONFIG_KEY_${_count}" "GIT_CONFIG_VALUE_${_count}"
    _count=$((_count + 1))
    _i=$((_i + 1))
  done
  export GIT_CONFIG_COUNT="${_count}"
}

# _pin_release_ca — drop the stashed CA keys from this shell's environment.
_pin_release_ca() {
  local _i=0
  while [ "${_i}" -lt "${_PIN_CA_COUNT:-0}" ]; do
    unset "_PIN_CA_KEY_${_i}" "_PIN_CA_VALUE_${_i}"
    _i=$((_i + 1))
  done
  unset _PIN_CA_COUNT
}

# _pin_cleanup_temps — remove the probe's temporary directories and files.
_pin_cleanup_temps() {
  local d
  for d in "$@"; do
    [ -n "${d}" ] && rm -rf "${d}"
  done
  return 0
}

# _pin_declares_partial_clone <git -c args...> — succeed when the checkout's
# config names a promisor remote (extensions.partialClone, any
# remote.<name>.partialclonefilter with any value, or any
# remote.<name>.promisor set to true), the config Git reads to decide on an
# on-demand object fetch. A config read that fails for any other reason
# counts as a partial clone. Reading config runs nothing.
_pin_declares_partial_clone() {
  local rc=0 values line
  git "$@" config --get extensions.partialClone >/dev/null 2>&1 || rc=$?
  [ "${rc}" -ne 1 ] && return 0
  rc=0
  git "$@" config --get-regexp '^remote\..+\.partialclonefilter$' >/dev/null 2>&1 || rc=$?
  [ "${rc}" -ne 1 ] && return 0
  rc=0
  values="$(git "$@" config --bool --get-regexp '^remote\..+\.promisor$' 2>/dev/null)" || rc=$?
  [ "${rc}" -eq 1 ] && return 1
  [ "${rc}" -ne 0 ] && return 0
  while IFS= read -r line; do
    [ "${line##* }" = "true" ] && return 0
  done <<< "${values}"
  return 1
}

_PIN_PARTIAL_CLONE_DETAIL="The checkout declares a partial clone; the target pin needs a full object store."

# trusted_target_require_full_object_store <fail_fn>
#
# Stop the run through <fail_fn> (`<fail_fn> setup-error <detail>`, must not
# return) when the checkout declares a partial clone, then export
# GIT_NO_LAZY_FETCH=1 for the rest of the run. Call it once, before the first
# repository Git read, on every path: every later Git command, gitleaks
# included, needs a full object store. Git releases that ignore
# GIT_NO_LAZY_FETCH rely on the refusal alone.
trusted_target_require_full_object_store() {
  local fail_fn="${1:-}"
  if [ -z "${fail_fn}" ]; then
    echo "trusted_target_require_full_object_store: missing <fail_fn> argument" >&2
    exit 2
  fi
  if _pin_declares_partial_clone; then
    "${fail_fn}" setup-error "${_PIN_PARTIAL_CLONE_DETAIL}"
    exit 1
  fi
  export GIT_NO_LAZY_FETCH=1
}

trusted_target_fetch_pin() {
  local fail_fn="${1:-}"
  if [ -z "${fail_fn}" ]; then
    echo "trusted_target_fetch_pin: missing <fail_fn> argument" >&2
    exit 2
  fi
  local _safe_branch
  _safe_branch="$(sanitize_gha_log_output "${TARGET_BRANCH}")"
  local remote_url ls_dir ls_output ls_err_file ls_err ls_rc fetch_output fetch_rc
  local fetch_dir bare
  local line sha ref pinned="" matches=0
  # The repository's own hooks, fsmonitor, alternate-refs command, and ext::
  # transport commands must not run during these operations (command-line -c
  # overrides repo config). Uses the same hook/fsmonitor keys as
  # uncommitted_work_status in post-code. The in-repo cat-file and update-ref
  # calls also set GIT_NO_LAZY_FETCH=1, plus GIT_ALLOW_PROTOCOL=file for Git
  # that ignores it (before 2.44.1/2.45.0 and the April 2024 maintenance
  # releases), so a missing object never triggers a partial-clone fetch.
  # A checkout that declares a partial clone is refused before either call
  # runs, since older Git can still fetch from a file:// promisor remote.
  local pin_cfg=(-c core.hooksPath=/dev/null -c core.fsmonitor=false
    -c core.useBuiltinFSMonitor=false -c core.alternateRefsCommand=
    -c protocol.ext.allow=never)
  # Remove the probe's temporary files even when the ERR trap in the caller
  # stops the run mid-function; disarmed on the success path. Note the
  # disarm drops any caller EXIT trap — callers set none at top level
  # today (post-code's only EXIT trap lives inside a subshell).
  trap '_pin_cleanup_temps "${ls_dir:-}" "${ls_err_file:-}" "${fetch_dir:-}"' EXIT
  if [ -n "${TRUSTED_TARGET_SHA}" ]; then
    trap - EXIT
    return 0
  fi
  if ! git check-ref-format --branch "${TARGET_BRANCH}" >/dev/null 2>&1; then
    "${fail_fn}" setup-error \
      "Target branch name is not valid for refs/heads/."
    exit 1
  fi
  # The post-scripts already ran trusted_target_require_full_object_store at
  # setup; this repeat keeps the pin safe for any caller that did not.
  if _pin_declares_partial_clone "${pin_cfg[@]}"; then
    "${fail_fn}" setup-error "${_PIN_PARTIAL_CLONE_DETAIL}"
    exit 1
  fi
  echo "Fetching target branch ${_safe_branch}..."
  if ! remote_url="$(forge_push_remote_url "${PUSH_TOKEN}")" || [ -z "${remote_url}" ]; then
    "${fail_fn}" setup-error \
      "Could not build the push remote URL to fetch target branch '${_safe_branch}'."
    exit 1
  fi
  # Collect the CA keys Git resolves for the checkout — local plus the
  # host's global/system config, where runner-provided private-CA settings
  # typically live — for the isolated probes; nothing else that Git would
  # read is passed on. Local-scope keys are deliberate: the fullsend
  # download boundary verifies them — it rebuilds the checkout's local
  # config from the trusted pre-upload snapshot, with http.* CA keys an
  # explicit allowlist entry and nothing copied from the downloaded tree
  # (fullsend internal/sandbox/snapshot.go), so the keys present in a
  # supported pairing are host-restored, not agent-planted. On a pairing
  # that skips that rebuild this trust does not hold; the probes forward
  # whatever CA config the checkout resolves. The keys are stashed in
  # _PIN_CA_* and appended inside the probe subshells only, so this
  # shell's GIT_CONFIG_* — whatever git_graph_policy_init exported — is
  # never modified.
  local _ci_count=0 _ci_line
  while IFS= read -r -d '' _ci_line; do
    printf -v "_PIN_CA_KEY_${_ci_count}" '%s' "${_ci_line%%$'\n'*}"
    printf -v "_PIN_CA_VALUE_${_ci_count}" '%s' "${_ci_line#*$'\n'}"
    export "_PIN_CA_KEY_${_ci_count}" "_PIN_CA_VALUE_${_ci_count}"
    _ci_count=$((_ci_count + 1))
  done < <(git config --null --get-regexp '^http.*(sslcainfo|sslcapath)$' 2>/dev/null)
  export _PIN_CA_COUNT="${_ci_count}"
  # Run ls-remote from an empty directory outside the repository, with the
  # repository-locating variables cleared, so no repo-local config is read.
  # The token is in this command's argv, as it is for git push URLs here.
  ls_dir="$(mktemp -d)"
  ls_err_file="$(mktemp)"
  if ls_output="$(unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
      # shellcheck disable=SC2030
      export GIT_CEILING_DIRECTORIES="${ls_dir%/*}"
      _pin_apply_ca_keys
      forge_retry_transient git -C "${ls_dir}" "${pin_cfg[@]}" ls-remote -- \
        "${remote_url}" "refs/heads/${TARGET_BRANCH}" 2>"${ls_err_file}")"; then
    ls_rc=0
  else
    ls_rc=$?
  fi
  ls_err="$("${_POST_FAILURE_CAT}" "${ls_err_file}")"
  rm -f "${ls_err_file}"
  rmdir "${ls_dir}" 2>/dev/null || true
  ls_err="$(_redact_literal_token "${ls_err}" "${PUSH_TOKEN}")"
  if [ "${ls_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${ls_err}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_failure_detail "${ls_err}")"
    exit 1
  fi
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
  fetch_rc=0
  fetch_output=""
  if GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
    # The pinned commit already arrived with the checkout (the agent forked
    # from this tip), so the isolated download is skipped; only the tracking
    # ref is refreshed, without the token.
    if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" update-ref --no-deref "refs/remotes/origin/${TARGET_BRANCH}" "${pinned}"; then
      "${fail_fn}" setup-error \
        "Could not update refs/remotes/origin/${_safe_branch} to the pinned target."
      exit 1
    fi
    trap - EXIT
    _pin_release_ca
    TRUSTED_TARGET_SHA="${pinned}"
    echo "Target branch ${_safe_branch} pinned at ${TRUSTED_TARGET_SHA}"
    return 0
  else
    # The credentialed fetch never runs inside the repository either. The
    # branch is fetched into a bare repository created under a fresh empty
    # directory (its only config is what git init wrote, from an empty
    # template). A second, token-free fetch from that path then moves the
    # objects into this repository through FETCH_HEAD, locked to the file
    # transport via GIT_ALLOW_PROTOCOL=file — no protocol.*.allow config,
    # including one planted by the checkout, can turn it into ssh/http —
    # and the fetch shares the redirected group so its output is redacted
    # and sanitized. refs/remotes/origin/${TARGET_BRANCH} is written only
    # after the pinned commit is verified present, with update-ref
    # --no-deref, so a planted symref there is replaced, never followed.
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
          _pin_apply_ca_keys
          {
            git -C "${fetch_dir}" "${pin_cfg[@]}" init -q --bare \
              --template= -b "${TARGET_BRANCH}" "${bare}" &&
            forge_retry_transient git -C "${fetch_dir}" "${pin_cfg[@]}" \
              --git-dir "${bare}" fetch --no-tags --no-recurse-submodules -- \
              "${remote_url}" \
              "+refs/heads/${TARGET_BRANCH}:refs/heads/${TARGET_BRANCH}" &&
            # Lock the in-repo object fetch to the file transport from here
            # on: GIT_ALLOW_PROTOCOL overrides every protocol.*.allow key,
            # including one planted by the checkout. Scoped to this subshell,
            # so the credentialed fetch above (https) stays allowed.
            export GIT_ALLOW_PROTOCOL=file &&
            # One-sided refspec: objects land and only the .git/FETCH_HEAD
            # file is written — no ref is created or updated, so no planted
            # symref is followed and no branch named FETCH_HEAD appears.
            git "${pin_cfg[@]}" fetch --no-tags --no-recurse-submodules -- \
              "${bare}" \
              "refs/heads/${TARGET_BRANCH}"
          } 2>&1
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
  fetch_output="$(_redact_literal_token "${fetch_output}" "${PUSH_TOKEN}")"
  if [ "${fetch_rc}" -ne 0 ]; then
    print_sanitized_gha_log "${fetch_output}" stderr
    "${fail_fn}" setup-error \
      "Could not fetch target branch '${_safe_branch}': $(sanitize_failure_detail "${fetch_output}")"
    exit 1
  fi
  if [ -n "${fetch_output}" ]; then
    print_sanitized_gha_log "${fetch_output}"
  fi
  # Non-zero means the pinned commit is considered absent: the run stops.
  # The remote may have moved between the ls-remote and the fetch
  # (force-push): the old pinned commit is then not in this fetch.
  # Re-observe and fetch once more; the nested call sets TRUSTED_TARGET_SHA
  # itself and exits on a hard failure, so returning from it means success.
  if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
    if [ "${_PIN_RESOLVED_RETRY:-0}" != "1" ]; then
      _PIN_RESOLVED_RETRY=1
      TRUSTED_TARGET_SHA=""
      trusted_target_fetch_pin "$1"
      return 0
    fi
    "${fail_fn}" setup-error \
      "Target branch '${_safe_branch}' commit ${pinned} is not present after the fetch."
    exit 1
  fi
  # The pinned commit is verified present, so the tracking ref can be
  # written to it now — never through a planted symref, and never before
  # the objects it names are actually in this repository.
  if ! GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=file git "${pin_cfg[@]}" update-ref --no-deref \
      "refs/remotes/origin/${TARGET_BRANCH}" "${pinned}"; then
    "${fail_fn}" setup-error \
      "Could not update refs/remotes/origin/${_safe_branch} to the pinned target."
    exit 1
  fi
  trap - EXIT
  _pin_release_ca
  TRUSTED_TARGET_SHA="${pinned}"
  echo "Target branch ${_safe_branch} pinned at ${TRUSTED_TARGET_SHA}"
}
