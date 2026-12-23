#!/usr/bin/env bash
# precommit-gate.lib.sh — Shared pre-commit gate for validation loop and post-scripts.
#
# Source from validate-code-output.src.sh / post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
#
# Provides:
#   precommit_install_deps     — Auto-install pre-commit tool dependencies
#   precommit_run_gate         — Run pre-commit with optional auto-fix retry
#
# Output contract (set by precommit_run_gate, read by callers):
#   PRECOMMIT_GATE_RESULT       — "pass" | "fail" | "skip"
#   PRECOMMIT_GATE_CATEGORY     — failure category
#   PRECOMMIT_GATE_DETAIL       — failure detail text
#   PRECOMMIT_GATE_SECRET_FAIL  — "true" if secret-scan failed after auto-fix
#   PRECOMMIT_GATE_SIGNOFF_FAIL — "true" if signed-off-by failed after auto-fix
#
# Optional controls (set by callers before calling precommit_run_gate):
#   PRECOMMIT_GATE_AUTOFIX      — "true" (default) to auto-fix + amend;
#                                  "false" to check-only (no git writes)

# shellcheck shell=bash

[[ -n "${PRECOMMIT_GATE_SH_LOADED:-}" ]] && return 0
PRECOMMIT_GATE_SH_LOADED=1

# shellcheck source=gate-run.lib.sh
source "${BASH_SOURCE[0]%/*}/gate-run.lib.sh"
# shellcheck source=gitleaks-install.lib.sh
source "${BASH_SOURCE[0]%/*}/gitleaks-install.lib.sh"
# shellcheck source=gitleaks-scan.lib.sh
source "${BASH_SOURCE[0]%/*}/gitleaks-scan.lib.sh"

# ---------------------------------------------------------------------------
# Signed-off-by trailer helpers
#
# Signature verification is not needed to read commit metadata, so every
# `git log` here passes --no-show-signature.
#
# The post-scripts strip an agent's trailer instead of discarding the run.
# SCAN_RANGE can cover human commits (post-fix widens it to merge-base after a
# rebase), and a human's sign-off is a DCO attestation that must survive, so
# every helper is scoped to agent-authored commits.
# ---------------------------------------------------------------------------

# signoff_bot_email — agent's git identity, exported by the dispatch workflow.
# Empty means unknown: detection stays broad so a trailer is still noticed, but
# signoff_strip_range refuses to rewrite rather than risk a human's sign-off.
signoff_bot_email() {
  printf '%s' "${GIT_BOT_EMAIL:-${GIT_COMMITTER_EMAIL:-}}"
}

# commit_author_identity SHA — prints "name<TAB>email". A commit published
# through the GitHub API (docs/code.md "Signed commits") is authored by the
# App's bot user and carries the sandbox identity in an `Authored-by: name
# <email>` trailer. The trailer is the author only when the git author is
# that bot (name ending in `[bot]`, email GIT_BOT_EMAIL) and the commit
# carries exactly one; anything else is read from the git author fields.
commit_author_identity() {
  local sha="$1" name email trailers
  IFS=$'\t' read -r name email <<< "$(git log -1 --no-show-signature --format='%an%x09%ae' "${sha}" 2>/dev/null)"
  if [[ "${name}" == *"[bot]" && "${email}" == "$(signoff_bot_email)" ]]; then
    trailers="$(git log -1 --no-show-signature --format='%(trailers:key=Authored-by,valueonly)' "${sha}" 2>/dev/null | sed '/^$/d')"
    if [ "$(printf '%s\n' "${trailers}" | grep -c .)" = "1" ]; then
      case "${trailers}" in
        *" <"*">")
          name="${trailers% <*}"
          email="${trailers##* <}"
          email="${email%>}"
          ;;
      esac
    fi
  fi
  printf '%s\t%s\n' "${name}" "${email}"
}

# signoff_is_bot_commit <sha> — 0 when the commit is in scope for rewriting.
# Author, not committer: a rebase re-stamps the committer onto commits the
# human wrote. Author is also what the DCO app checks when it waives bots.
signoff_is_bot_commit() {
  local _sb_bot _sb_email
  _sb_bot="$(signoff_bot_email)"
  [ -z "${_sb_bot}" ] && return 0
  IFS=$'\t' read -r _ _sb_email <<< "$(commit_author_identity "$1")"
  [ "${_sb_email}" = "${_sb_bot}" ]
}

# signoff_count_range <range> — number of in-scope commits carrying a trailer.
# --first-parent is hardcoded here (not folded into the range string) so a
# forge-conflict merge's second parent (historical target-branch commits)
# is never walked; it's a no-op when the range has no merge commits.
signoff_count_range() {
  local _sc_n=0 _sc_sha
  for _sc_sha in $(git rev-list --first-parent "$1" 2>/dev/null); do
    if signoff_is_bot_commit "${_sc_sha}" \
       && git log -1 --no-show-signature --format='%B' "${_sc_sha}" | grep -q '^Signed-off-by:'; then
      _sc_n=$((_sc_n + 1))
    fi
  done
  printf '%s' "${_sc_n}"
}

# signoff_present_in_range <range> — 0 when an in-scope commit carries one.
signoff_present_in_range() {
  [ "$(signoff_count_range "$1")" -gt 0 ]
}

# signoff_strip_range <range> — drop the trailer from in-scope messages.
# Diagnoses to stderr and returns non-zero on rewrite failure so callers fail
# closed. Never touches commits below the range's base.
signoff_strip_range() {
  local _ss_range="$1" _ss_bot _ss_tmp _ss_sed _ss_sha
  local _ss_base="" _ss_tip_n=0 _ss_in_tip=1 _ss_below=0 _ss_shas=""
  _ss_bot="$(signoff_bot_email)"
  # Skip line 1 so a message whose subject IS the trailer keeps a subject.
  _ss_sed='1!{/^Signed-off-by:/d;}'

  # Without an identity every commit looks like the agent's, and the range can
  # hold a human's DCO sign-off. Refuse rather than guess.
  if [ -z "${_ss_bot}" ]; then
    echo "signoff-strip: agent git identity unavailable (GIT_BOT_EMAIL unset)" >&2
    return 1
  fi

  # Narrow the rewrite to the contiguous run of agent commits at the tip.
  # filter-branch re-creates every commit it is handed even when the filter is
  # cat, and commit-tree cannot reproduce gpgsig, so a human commit inside the
  # range would lose its signature and change SHA. Agent commits sit at the
  # tip in practice; an in-scope trailer below a human commit fails closed.
  # --first-parent (hardcoded, not folded into the range string) keeps a
  # forge-conflict merge's second parent out of scope; no-op otherwise.
  for _ss_sha in $(git rev-list --first-parent "${_ss_range}" 2>/dev/null); do
    if [ "${_ss_in_tip}" -eq 1 ] && signoff_is_bot_commit "${_ss_sha}"; then
      _ss_tip_n=$((_ss_tip_n + 1))
      _ss_base="${_ss_sha}"
      _ss_shas="${_ss_shas} ${_ss_sha}"
    else
      _ss_in_tip=0
      if signoff_is_bot_commit "${_ss_sha}" \
         && git log -1 --no-show-signature --format='%B' "${_ss_sha}" | grep -q '^Signed-off-by:'; then
        _ss_below=1
      fi
    fi
  done
  if [ "${_ss_below}" -eq 1 ]; then
    echo "signoff-strip: an agent commit with a trailer sits below a non-agent commit; refusing to rewrite past it" >&2
    return 1
  fi
  [ "${_ss_tip_n}" -eq 0 ] && return 0

  # filter-branch refuses on unstaged changes; refresh first because
  # diff-files is stat-based and a fresh checkout can look dirty.
  git update-index -q --refresh >/dev/null 2>&1 || true
  if ! git diff-files --quiet; then
    echo "signoff-strip: worktree has unstaged changes to tracked files" >&2
    return 1
  fi

  if [ "${_ss_tip_n}" -eq 1 ]; then
    _ss_tmp="$(mktemp)"
    if ! git log -1 --no-show-signature --format='%B' HEAD | sed "${_ss_sed}" > "${_ss_tmp}"; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: could not read the commit message" >&2
      return 1
    fi
    # --amend re-stamps the committer, so carry the original across.
    # --only keeps it to the message; a bare --amend would sweep staged
    # files in past the secret scan.
    if ! GIT_COMMITTER_NAME="$(git log -1 --no-show-signature --format='%cn' HEAD)" \
         GIT_COMMITTER_EMAIL="$(git log -1 --no-show-signature --format='%ce' HEAD)" \
         GIT_COMMITTER_DATE="$(git log -1 --no-show-signature --format='%cD' HEAD)" \
         git commit --amend --only --no-verify -F "${_ss_tmp}" >/dev/null; then
      rm -f "${_ss_tmp}"
      echo "signoff-strip: git commit --amend failed" >&2
      return 1
    fi
    rm -f "${_ss_tmp}"
    return 0
  fi

  # filter-branch also refuses on a dirty index. The single-commit path above
  # tolerates one, because --only keeps staged files out of the commit.
  if ! git diff-index --quiet --cached HEAD; then
    echo "signoff-strip: index has staged changes" >&2
    return 1
  fi

  # The narrowed range is agent-only by construction; as a second line of
  # defence the filter rewrites only the commits the walk selected, which
  # filter-branch names through GIT_COMMIT.
  # --first-parent (passed to the underlying rev-list, same as the walk above)
  # keeps a forge-conflict merge's second parent — historical target-branch
  # commits — out of the rewrite. Without it, filter-branch regenerates every
  # commit it is handed, including that second-parent history, which changes
  # its SHAs and breaks the merge's TRUSTED_TARGET_SHA ancestry.
  if ! FILTER_BRANCH_SQUELCH_WARNING=1 SIGNOFF_SHAS="${_ss_shas} " \
       git filter-branch -f \
       --msg-filter 'case "${SIGNOFF_SHAS}" in *" ${GIT_COMMIT} "*) sed '"'${_ss_sed}'"' ;; *) cat ;; esac' \
       -- --first-parent "${_ss_base}^..HEAD" >/dev/null; then
    echo "signoff-strip: git filter-branch failed" >&2
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# precommit_install_deps <target_branch> [<target_rev>]
#
# Auto-install pre-commit tool dependencies from .pre-commit-tools.yaml.
# The target branch's copy of .pre-commit-tools.yaml is read from
# <target_rev> (default: origin/<target_branch>); publishing callers pass
# the SHA they pinned from a fresh fetch of the target.
# Looks for resolve-precommit-tools.py and install-precommit-tools.sh
# relative to the calling script, then in workspace fallback paths.
# ---------------------------------------------------------------------------
precommit_install_deps() {
  local _pid_target_branch="${1:-main}"
  local _pid_target_rev="${2:-origin/${_pid_target_branch}}"

  if [ ! -f .pre-commit-config.yaml ]; then
    return 0
  fi

  # Locate companion scripts.  The BASH_SOURCE-relative lookup covers the
  # case where the caller (post-code.sh, post-fix.sh) sits next to them;
  # the workspace fallback covers the common CI layout.
  local _pid_resolve="" _pid_install=""
  local _pid_script_dir
  # BASH_SOURCE[1] is the direct caller of this function (the sourcing
  # script).  Fall back to BASH_SOURCE[0] (this lib itself, which the
  # bundler inlines into the caller).
  _pid_script_dir="$(cd "$(dirname "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}")" && pwd)"

  if [ -f "${_pid_script_dir}/resolve-precommit-tools.py" ] \
     && [ -f "${_pid_script_dir}/install-precommit-tools.sh" ]; then
    _pid_resolve="${_pid_script_dir}/resolve-precommit-tools.py"
    _pid_install="${_pid_script_dir}/install-precommit-tools.sh"
  fi

  # Workspace fallback — these companion scripts were never migrated into
  # this repo, so the BASH_SOURCE lookup above usually misses.
  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    local _pid_ws="${CI_PROJECT_DIR:-${GITHUB_WORKSPACE:-}}"
    if [ -n "${_pid_ws}" ]; then
      local _pid_cand
      for _pid_cand in "${_pid_ws}/scripts" "${_pid_ws}/.fullsend/scripts"; do
        if [ -f "${_pid_cand}/resolve-precommit-tools.py" ] \
           && [ -f "${_pid_cand}/install-precommit-tools.sh" ]; then
          _pid_resolve="${_pid_cand}/resolve-precommit-tools.py"
          _pid_install="${_pid_cand}/install-precommit-tools.sh"
          break
        fi
      done
    fi
  fi

  if [ -z "${_pid_resolve}" ] || [ -z "${_pid_install}" ]; then
    gha_echo warning "Pre-commit tool auto-install skipped: companion scripts not found"
    gha_echo warning "Pre-commit hooks requiring system tools (e.g. lychee) may fail"
    return 0
  fi

  if gate_setpriv_missing; then
    gha_echo warning "Pre-commit tool auto-install skipped: setpriv is not available"
    return 0
  fi

  if [[ -z "${GATE_TMP:-}" || ! -d "${GATE_TMP}" || -L "${GATE_TMP}" ]]; then
    local _pid_base="${_CLEAN_ROOM_TMPBASE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
    GATE_TMP="$(mktemp -d "${_pid_base%/}/gate.XXXXXX")" || return 1
    chmod 700 "${GATE_TMP}" 2>/dev/null || true
  fi
  local _pid_manifest="${GATE_TMP}/precommit-manifest.json"
  local _pid_local_reg="${GATE_TMP}/precommit-tools.yaml"
  rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
  local _pid_args=(".")
  if git show --text "${_pid_target_rev}:.pre-commit-tools.yaml" \
       > "${_pid_local_reg}" 2>/dev/null; then
    _pid_args+=("--local-registry" "${_pid_local_reg}")
  fi
  local _pid_rc=0 _pid_jq_rc=0 _pid_inst_rc=0
  gate_run sh -c 'out="$1"; shift; exec python3 "$@" > "$out"' _ \
    "${_pid_manifest}" "${_pid_resolve}" "${_pid_args[@]}" || _pid_rc=$?
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
    return 1
  fi
  if [ "${_pid_rc}" -eq 0 ]; then
    gate_run sh -c 'test -s "$1" && jq -e ".tools | length > 0" "$1" >/dev/null 2>&1' _ "${_pid_manifest}" || _pid_jq_rc=$?
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
      rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
      return 1
    fi
    if [ "${_pid_jq_rc}" -eq 0 ]; then
      gate_run bash "${_pid_install}" "${_pid_manifest}" || _pid_inst_rc=$?
      if [ -n "${GATE_OUTPUT:-}" ]; then print_sanitized_gha_log "${GATE_OUTPUT}"; fi
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
        rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
        return 1
      fi
      if [ "${_pid_inst_rc}" -ne 0 ]; then
        rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
        return "${_pid_inst_rc}"
      fi
    fi
  else
    if [ -n "${GATE_OUTPUT:-}" ]; then print_sanitized_gha_log "${GATE_OUTPUT}" stderr; fi
    gha_echo warning "Pre-commit tool resolution failed — continuing without auto-install"
  fi
  rm -rf -- "${_pid_manifest}" "${_pid_local_reg}"
}

# ---------------------------------------------------------------------------
# _precommit_cached_python
#
# pre-commit resolves a hook's language_version through PATH: when
# default_language_version is set, it asks virtualenv for that interpreter
# before it can build any language:python hook environment. The GitHub runner
# images put only the OS python on PATH (3.12 on ubuntu-24.04) and keep newer
# interpreters in the tool cache, which reaches PATH only after
# actions/setup-python or astral-sh/setup-uv has run. Neither runs in a
# harness post-script, so a repo that pins a newer interpreter fails to build
# its hook environments and the gate fails — even for a docs-only change,
# because the text-file hooks (trailing-whitespace, end-of-file-fixer) live in
# a language:python repository.
#
# Prints the cached executable for the explicit pre-commit default Python
# declaration. Exact patch pins must match the executable's version. Project
# metadata does not select pre-commit's hook interpreter.
#
# Uses an interpreter already in the runner's tool cache, on hosted or
# self-hosted runners. Warns rather than downloading one in a post-script.
#
# Never fails the run: no declaration, or an interpreter already on PATH, is a
# silent no-op. An unsatisfiable one warns and leaves the gate to report the
# failure as it does today.
#
# PRECOMMIT_PYTHON_TOOLCACHE_DIR overrides the tool-cache root (tests).
# ---------------------------------------------------------------------------
_precommit_cached_python() {
  PRECOMMIT_CACHED_PYTHON=""
  local raw="" spec minor arch candidate version version_dir probe_rc=0
  local -a version_dirs
  local cache_dir="${PRECOMMIT_PYTHON_TOOLCACHE_DIR:-${RUNNER_TOOL_CACHE:-/opt/hostedtoolcache}/Python}"

  if [ -f .pre-commit-config.yaml ]; then
    local yq_bin=""
    if declare -F trusted_tool_path >/dev/null 2>&1 && [[ -n "${TRUSTED_TOOLS_PATH:-}" ]]; then
      yq_bin="$(trusted_tool_path yq 2>/dev/null || true)"
    else
      yq_bin="$(command -v yq 2>/dev/null || true)"
    fi
    if ! raw="$(
      if [[ -n "${yq_bin}" && "$("${yq_bin}" --version 2>/dev/null)" == *mikefarah/yq*" version v4."* ]]; then
        "${yq_bin}" -r '.default_language_version.python | select(tag == "!!str")' .pre-commit-config.yaml 2>/dev/null
      elif python3 -I -c 'import yaml' >/dev/null 2>&1; then
        python3 -I - 2>/dev/null <<'PY'
import yaml

with open(".pre-commit-config.yaml", encoding="utf-8") as config_file:
    config = yaml.safe_load(config_file)
if isinstance(config, dict):
    versions = config.get("default_language_version")
    if isinstance(versions, dict) and isinstance(versions.get("python"), str):
        print(versions["python"])
PY
      else
        # Without a YAML parser, recognize only literal block and single-entry
        # flow mappings. Aliases and other YAML forms need a proper parser.
        awk '
          function print_pin(value, quote) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            quote = substr(value, 1, 1)
            if ((quote == "\"" || quote == "\047") && substr(value, length(value), 1) == quote)
              value = substr(value, 2, length(value) - 2)
            if (value ~ /^(python|cpython-)?[0-9]+\.[0-9]+(\.[0-9]+)?$/)
              print value
          }
          { sub(/[[:space:]]+#.*/, ""); sub(/[[:space:]]+$/, "") }
          /^default_language_version:([[:space:]]|$)/ {
            sub(/^default_language_version:[[:space:]]*/, "")
            if ($0 == "") { in_block = 1; next }
            if (sub(/^\{[[:space:]]*python:[[:space:]]+/, "") && sub(/\}$/, ""))
              print_pin($0)
            exit
          }
          in_block && /^(#|$)/ { next }
          in_block && /^[^[:space:]]/ { exit }
          in_block {
            match($0, /^ +/)
            if (!child_indent) child_indent = RLENGTH
            if (RLENGTH == child_indent && sub(/^ +python:[[:space:]]+/, "")) {
              print_pin($0)
              exit
            }
          }
        ' .pre-commit-config.yaml
      fi
)"; then
      gha_echo warning "Could not read the Python declaration in .pre-commit-config.yaml" >&2
      return 0
    fi
  fi
  spec="$(printf '%s' "${raw}" | tr -d '[:space:]')"
  spec="${spec//\"/}"
  spec="${spec//\'/}"
  spec="${spec#cpython-}"
  spec="${spec#python}"
  [[ "${spec}" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] || return 0
  minor="${BASH_REMATCH[1]}"

  [[ "${cache_dir}" == /* ]] || cache_dir="${PWD}/${cache_dir}"
  if [ "${spec}" = "${minor}" ]; then
    if gate_has "python${minor}"; then
      return 0
    fi
    version_dirs=("${cache_dir}/${minor}".*)
  else
    for candidate in "python${spec}" "python${minor}"; do
      gate_has "${candidate}" || continue
      probe_rc=0
      gate_run "${candidate}" -I --version || probe_rc=$?
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then return 1; fi
      if [ "${probe_rc}" -eq 0 ] && [ "${GATE_OUTPUT}" = "Python ${spec}" ]; then
        return 0
      fi
    done
    version_dirs=("${cache_dir}/${spec}")
  fi

  case "${RUNNER_ARCH:-$(uname -m)}" in
    X64|x64|x86_64|amd64) arch=x64 ;;
    ARM64|arm64|aarch64) arch=arm64 ;;
    *)
      gha_echo warning "Pre-commit pins Python ${spec}, but the runner architecture has no supported Python tool-cache layout" >&2
      return 0
      ;;
  esac

  for version_dir in "${version_dirs[@]}"; do
    candidate="${version_dir}/${arch}/bin/python${minor}"
    [ -x "${candidate}" ] || continue
    probe_rc=0
    gate_run "${candidate}" -I --version || probe_rc=$?
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then return 1; fi
    [ "${probe_rc}" -eq 0 ] || continue
    version="${GATE_OUTPUT}"
    if [[ "${version}" == "Python ${spec}" ||
          ( "${spec}" == "${minor}" && "${version}" == "Python ${minor}."* ) ]]; then
      PRECOMMIT_CACHED_PYTHON="${candidate}"
      return 0
    fi
  done

  gha_echo warning "Pre-commit pins Python ${spec}, but no matching interpreter was found on PATH or in the ${arch} tool cache" >&2
  return 0
}

# Give virtualenv the versioned executable without shadowing the runner's
# python or pip. Runs in the current shell and leaves output in GATE_OUTPUT.
_precommit_run_with_python() {
  local interpreter="$1" link_dir="" rc=0
  shift
  if [ -n "${interpreter}" ]; then
    if [[ -z "${GATE_TMP:-}" || ! -d "${GATE_TMP}" || -L "${GATE_TMP}" ]]; then
      local _base="${_CLEAN_ROOM_TMPBASE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
      GATE_TMP="$(mktemp -d "${_base%/}/gate.XXXXXX")" || return 1
      chmod 700 "${GATE_TMP}" 2>/dev/null || true
    fi
    link_dir="$(mktemp -d "${GATE_TMP}/pylink.XXXXXX" 2>/dev/null || true)"
    if [ -n "${link_dir}" ] && ln -s "${interpreter}" "${link_dir}/${interpreter##*/}"; then
      echo "Pre-commit interpreter: using ${interpreter}"
      GATE_PATH_PREFIX="${link_dir}" gate_run pre-commit run --files "$@" || rc=$?
      rm -rf -- "${link_dir}"
      return "${rc}"
    else
      if [ -n "${link_dir}" ]; then rm -rf -- "${link_dir}"; fi
      gha_echo warning "Could not expose ${interpreter} to pre-commit"
    fi
  fi
  gate_run pre-commit run --files "$@" || rc=$?
  return "${rc}"
}

# ---------------------------------------------------------------------------
# precommit_run_gate <changed_files_var> <scan_range> <target_branch> <merge_base> [<target_rev>]
#
# Run pre-commit on changed files with optional auto-fix retry.
#
# Parameters:
#   $1 — name of a bash array variable holding changed file paths (nameref)
#   $2 — gitleaks --log-opts for the re-scan after auto-fix: a plain range
#        (e.g. "abc123..HEAD") or "--first-parent abc123..HEAD" when the
#        caller detected a merge commit in range. The signoff helpers below
#        need a plain git-rev-list range, so any "--first-parent " prefix is
#        stripped before use — they add --first-parent internally instead.
#   $3 — target branch name (for fallback diff derivation)
#   $4 — merge-base commit (for diff derivation after auto-fix)
#   $5 — optional target revision. Publishing callers pass the SHA they
#        pinned from a fresh fetch of the target. It is the fallback diff
#        base when $4 is empty (default: origin/<target_branch>), and the
#        re-scan reads .gitleaks.toml and .gitleaksignore from it. Without
#        it, or when it is not a full object id, the re-scan uses gitleaks'
#        default rules.
#
# The function always returns 0.  Callers inspect the output variables to
# decide what to do (post_fail_to_issue, exit 1, etc.).
#
# When PRECOMMIT_GATE_AUTOFIX is "false", no git writes occur — the
# function runs pre-commit once and reports the result.  This is the
# mode used by the validation-loop script, where the repo is an
# extracted copy and git amends would be invisible to the sandbox agent.
# ---------------------------------------------------------------------------
precommit_run_gate() {
  local -n _pg_files=$1
  local _pg_scan_range="$2"
  local _pg_target_branch="$3"
  local _pg_merge_base="$4"
  local _pg_target_rev="${5:-origin/${_pg_target_branch}}"
  local _pg_target_pinned="${5:+true}"
  # signoff_* helpers take a plain git-rev-list range and add --first-parent
  # themselves; strip any "--first-parent " prefix a caller folded into $2
  # for the gitleaks --log-opts use below, so the two don't fight over quoting.
  local _pg_plain_range="${_pg_scan_range#--first-parent }"
  # Scan policy only from a pinned object id; a ref name passed as the diff
  # base would resolve through the downloaded repository.
  local _pg_trusted_ref=""
  if [[ "${5:-}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then _pg_trusted_ref="$5"; fi

  # Output contract — callers read these after the function returns.
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="skip"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL=""
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SECRET_FAIL="false"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_SIGNOFF_FAIL="false"

  if [ ! -f .pre-commit-config.yaml ]; then
    echo "No .pre-commit-config.yaml — skipping pre-commit check"
    return 0
  fi

  if gate_setpriv_missing; then
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_RESULT="fail"
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_CATEGORY="setup-error"
    # shellcheck disable=SC2034 # output contract read by callers
    PRECOMMIT_GATE_DETAIL="setpriv is not available. On non-root Linux jobs the pre-commit hooks need it (package util-linux)."
    return 0
  fi

  _pg_set_tamper() {
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="fail" PRECOMMIT_GATE_CATEGORY="gate-tamper"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_DETAIL="${1:-${GATE_TAMPER:-repository state changed during pre-commit gate}}"
  }

  if ! gate_has pre-commit; then
    echo "Installing pre-commit..."
    local _pg_installer="" _pg_irc=0
    for _pg_installer in pip pip3 pipx; do
      gate_has "${_pg_installer}" || continue
      _pg_irc=0
      gate_run "${_pg_installer}" install "pre-commit==4.5.1" || _pg_irc=$?
      if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
        _pg_set_tamper; return 0
      fi
      if [ "${_pg_irc}" -eq 0 ] && gate_has pre-commit; then break; fi
    done
  fi

  if ! gate_has pre-commit; then
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="fail" PRECOMMIT_GATE_CATEGORY="setup-error"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_DETAIL="pre-commit is not available and could not be installed."
    return 0
  fi

  echo "Running pre-commit on changed files..."
  local _pg_output="" _pg_python="" _pg_run_rc=0
  _precommit_cached_python || true
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    _pg_set_tamper; return 0
  fi
  _pg_python="${PRECOMMIT_CACHED_PYTHON:-}"
  _precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" || _pg_run_rc=$?
  _pg_output="${GATE_OUTPUT}"
  if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
    print_sanitized_gha_log "${_pg_output}"
    _pg_set_tamper; return 0
  fi
  if [ "${_pg_run_rc}" -eq 0 ]; then
    print_sanitized_gha_log "${_pg_output}"
    echo "Pre-commit passed — all hooks clean"
    # shellcheck disable=SC2034
    PRECOMMIT_GATE_RESULT="pass"
    return 0
  fi

  print_sanitized_gha_log "${_pg_output}"

  # --- Auto-fix retry (only when PRECOMMIT_GATE_AUTOFIX is not "false") ---
  local -a _pg_dirty=()
  local _pg_p=""
  if [ "${PRECOMMIT_GATE_AUTOFIX:-true}" != "false" ]; then
    while IFS= read -r -d '' _pg_p; do
      if [ -n "${_pg_p}" ]; then _pg_dirty+=("${_pg_p}"); fi
    done < <(git --literal-pathspecs diff --ignore-submodules=all HEAD --name-only -z -- "${_pg_files[@]}")
  fi
  if [ "${PRECOMMIT_GATE_AUTOFIX:-true}" != "false" ] && [ "${#_pg_dirty[@]}" -gt 0 ]; then
    gha_echo warning "Pre-commit hooks auto-fixed files — re-staging and retrying"
    echo "Auto-fixed files:"
    printf '  %s\n' "${_pg_dirty[@]}"
    local _pg_old_head="" _pg_old_parents="" _pg_is_merge=0 _pg_expected_parents="" _pg_new_parents=""
    _pg_old_head="$(git rev-parse HEAD)"
    _pg_old_parents="$(git rev-parse 'HEAD^@' 2>/dev/null || true)"
    if git rev-parse -q --verify HEAD^2 >/dev/null 2>&1; then _pg_is_merge=1; fi

    if ! git read-tree HEAD; then
      _pg_set_tamper "auto-fix could not reset index to HEAD"; return 0
    fi
    if ! git --literal-pathspecs add -- "${_pg_dirty[@]}"; then
      git read-tree HEAD >/dev/null 2>&1 || true
      _pg_set_tamper "auto-fix could not stage hook-modified files"; return 0
    fi

    local _pg_di_tmp=""
    _pg_di_tmp="$(mktemp "${TMPDIR:-/tmp}/pg-di.XXXXXX")" || { _pg_set_tamper "auto-fix could not create diff-index temp file"; return 0; }
    if ! git diff-index --cached --raw -z HEAD > "${_pg_di_tmp}"; then
      rm -f "${_pg_di_tmp}"
      git read-tree HEAD >/dev/null 2>&1 || true
      _pg_set_tamper "auto-fix git diff-index failed"; return 0
    fi
    declare -A _pg_allowed=()
    for _pg_p in "${_pg_dirty[@]}"; do _pg_allowed["k:${_pg_p}"]=1; done
    local _pg_meta="" _pg_path="" _pg_sm="" _pg_dm=""
    # shellcheck disable=SC2094 # file is removed only on the way out of the loop
    while IFS= read -r -d '' _pg_meta && IFS= read -r -d '' _pg_path; do
      read -r _pg_sm _pg_dm _ <<< "${_pg_meta#:}"
      if [[ -z "${_pg_allowed["k:${_pg_path}"]+x}" ]] \
         || ! { [[ "${_pg_dm}" == "100644" || "${_pg_dm}" == "100755" ]] \
                || [[ "${_pg_dm}" == "000000" && ( "${_pg_sm}" == "100644" || "${_pg_sm}" == "100755" ) ]]; }; then
        rm -f "${_pg_di_tmp}"
        git read-tree HEAD >/dev/null 2>&1 || true
        _pg_set_tamper "auto-fix staged unexpected path or mode (${_pg_dm} ${_pg_path})"; return 0
      fi
    done < "${_pg_di_tmp}"
    rm -f "${_pg_di_tmp}"

    if (( _pg_is_merge )); then
      git commit -m "pre-commit: autofix forge-conflict resolution" || { _pg_set_tamper "auto-fix commit failed"; return 0; }
      _pg_expected_parents="${_pg_old_head}"
    else
      git commit --amend --no-edit --allow-empty || { _pg_set_tamper "auto-fix amend failed"; return 0; }
      _pg_expected_parents="${_pg_old_parents}"
    fi
    _pg_new_parents="$(git rev-parse 'HEAD^@' 2>/dev/null || true)"
    if [[ "${_pg_new_parents}" != "${_pg_expected_parents}" ]]; then
      _pg_set_tamper "auto-fix commit parent mismatch"; return 0
    fi

    # Re-run secret scan on the amended commit.
    echo "Re-running secret scan on amended commit..."
    local _pg_gl_output=""
    if ! _pg_gl_output="$(gitleaks_scan_history "${_pg_trusted_ref}" \
           "${_pg_scan_range}" 2>&1)"; then
      print_sanitized_gha_log "${_pg_gl_output}" stderr
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_SECRET_FAIL="true"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="secret-scan"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${POST_FAILURE_SECRET_SCAN_MESSAGE}"
      return 0
    fi

    # Re-check signed-off-by trailers — strip if present (defense-in-depth).
    if signoff_present_in_range "${_pg_plain_range}"; then
      gha_echo warning "Signed-off-by trailer found after auto-fix amend — stripping"
      if ! signoff_strip_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signoff-rewrite-failed"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Could not strip the Signed-off-by trailer added after pre-commit auto-fix."
        return 0
      fi
      if signoff_present_in_range "${_pg_plain_range}"; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_SIGNOFF_FAIL="true"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="signed-off-by"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Signed-off-by trailer persists after rewrite attempt."
        return 0
      fi
      echo "Signed-off-by trailer removed after auto-fix amend"
    fi

    # Re-derive changed files after the amend.
    local _pg_new_changed=""
    if [ -n "${_pg_merge_base}" ]; then
      _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_merge_base}..HEAD")"
    else
      if [ "${_pg_target_pinned}" = "true" ]; then
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only "${_pg_target_rev}..HEAD" 2>/dev/null || true)"
      else
        _pg_new_changed="$(git -c core.quotePath=false diff --name-only \
          "${_pg_target_rev}..HEAD" 2>/dev/null \
          || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
      fi
    fi

    if [ -z "${_pg_new_changed}" ]; then
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="Pre-commit hooks removed all changes; commit is now empty."
      return 0
    fi

    _pg_files=()
    while IFS= read -r _pg_line; do
      _pg_files+=("${_pg_line}")
    done <<< "${_pg_new_changed}"

    # Single retry.
    local _pg_retry_output="" _pg_retry_rc=0
    _precommit_run_with_python "${_pg_python}" "${_pg_files[@]}" || _pg_retry_rc=$?
    _pg_retry_output="${GATE_OUTPUT}"
    if declare -F gate_tampered >/dev/null 2>&1 && gate_tampered; then
      print_sanitized_gha_log "${_pg_retry_output}"
      _pg_set_tamper; return 0
    fi
    if [ "${_pg_retry_rc}" -eq 0 ]; then
      print_sanitized_gha_log "${_pg_retry_output}"
      if git --literal-pathspecs diff --ignore-submodules=all HEAD --name-only -- "${_pg_files[@]}" | grep -q .; then
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_RESULT="fail"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
        # shellcheck disable=SC2034
        PRECOMMIT_GATE_DETAIL="Retry pre-commit left additional unstaged changes; committed content would diverge from what pre-commit validated."
        return 0
      fi
      echo "Pre-commit passed after auto-fix re-stage"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="pass"
      return 0
    else
      print_sanitized_gha_log "${_pg_retry_output}"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_RESULT="fail"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
      # shellcheck disable=SC2034
      PRECOMMIT_GATE_DETAIL="${_pg_retry_output}"
      return 0
    fi
  fi

  # No auto-fix attempted (either disabled or no files were modified by hooks).
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_RESULT="fail"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_CATEGORY="pre-commit-blocked"
  # shellcheck disable=SC2034
  PRECOMMIT_GATE_DETAIL="${_pg_output}"
}
