#!/usr/bin/env bash
# recovery-patch.lib.sh — Preserve agent work as a recovery patch when a
# post-script fails before the branch reaches the remote.
#
# Source from post-code.src.sh / post-fix.src.sh:
#   source "${SCRIPT_DIR_POST}/lib/recovery-patch.lib.sh"
#
# Provides the snapshot, secret scan, safe write and README logic shared by
# both post-scripts, plus the helpers it needs (trusted_git,
# is_agent_artifact_path, scan_public_text). Each caller keeps its own
# post_failure_capture_recovery hook: it decides when recovery applies and
# which commit is the trusted baseline, then calls recovery_capture.
#
# Requires RUN_DIR (the run output directory) and a cwd inside the
# extracted repo, with git_graph_policy_init already applied.

# shellcheck shell=bash

[[ -n "${RECOVERY_PATCH_SH_LOADED:-}" ]] && return 0
RECOVERY_PATCH_SH_LOADED=1

# shellcheck source=post-failure-report.lib.sh
source "${BASH_SOURCE[0]%/*}/post-failure-report.lib.sh"
# shellcheck source=gitleaks-install.lib.sh
source "${BASH_SOURCE[0]%/*}/gitleaks-install.lib.sh"

# Agent working directories are never agent work.
# .fullsend-cache/ is fullsend's own fetch cache (e.g.
# .fullsend/.fullsend-cache/), written by `fullsend run`, not agent work.
AGENT_ARTIFACT_PATTERNS=".agentready/ .fullsend-workspace/ .fullsend-cache/"

is_agent_artifact_path() {
  local file="$1"
  local pattern dir
  for pattern in ${AGENT_ARTIFACT_PATTERNS}; do
    dir="${pattern%/}"
    case "${file}" in
      "${dir}"/*|"${dir}") return 0 ;;
      */"${dir}"/*|*/"${dir}") return 0 ;;
    esac
  done
  return 1
}

# Run git in the extracted repo with trusted config pinned: the extracted
# tree is untrusted, and index/status/add commands would otherwise honor
# repo-local config from that tree (fsmonitor hooks, hidden untracked
# files) while PUSH_TOKEN is present in the environment. Ancestry rewrites
# (replace refs, grafts, commit-graph) are handled separately and globally
# by git_graph_policy_init; do not fold one into the other.
trusted_git() {
  local trust_cfg=(-c core.fsmonitor=false -c core.useBuiltinFSMonitor=false -c core.hooksPath=/dev/null -c status.showUntrackedFiles=all)
  # filter.<name>.clean/smudge/process drivers are a separate config
  # namespace from hooks — core.hooksPath does not neutralize them. If
  # .gitattributes in the untrusted tree maps a tracked file to a filter
  # defined in the tree's own .git/config, update-index/status/add can invoke
  # that filter's arbitrary command when the file's cached stat looks stale
  # (routine after extraction, and certain for dirty files on the
  # timeout-kill path). Discover any repo-local filter drivers, from both
  # the local config and the per-worktree config (config.worktree, read when
  # extensions.worktreeConfig is enabled; --local does not cover it),
  # including ones pulled in through include.path / includeIf in either file
  # (--includes), and neutralize each one; reading config values doesn't
  # execute them, only invoking the filter does. Without
  # extensions.worktreeConfig, --worktree behaves like --local. Overrides go
  # through GIT_CONFIG_KEY_n/VALUE_n rather than -c so a driver name
  # containing "=" cannot split the key. Emptying clean/smudge/process is
  # not enough: filter.<name>.required=true (git lfs install --local sets
  # this) then makes Git treat the empty command as a hard failure, so
  # `git add -A` on the recovery path would abort and drop the patch.
  # Set required=false for each neutralized driver. Fail closed when
  # discovery itself fails in either scope (exit 1 only means no filter
  # is configured).
  local filter_names="" scope_names scope scope_rc filter_key
  for scope in --local --worktree; do
    scope_rc=0
    scope_names="$(git config "${scope}" --includes --name-only \
      --get-regexp '^filter\..*\.(clean|smudge|process)$' 2>/dev/null)" || scope_rc=$?
    if [ "${scope_rc}" -gt 1 ]; then
      echo "trusted_git: could not enumerate filter drivers in the repo config" >&2
      return 1
    fi
    filter_names="${filter_names}${filter_names:+$'\n'}${scope_names}"
  done
  local cfg_count="${GIT_CONFIG_COUNT:-0}"
  [[ "${cfg_count}" =~ ^[0-9]+$ ]] || cfg_count=0
  local cfg_env=() required_seen="" req_key
  while IFS= read -r filter_key; do
    [ -z "${filter_key}" ] && continue
    cfg_env+=("GIT_CONFIG_KEY_${cfg_count}=${filter_key}" "GIT_CONFIG_VALUE_${cfg_count}=")
    cfg_count=$((cfg_count + 1))
    if [[ "${filter_key}" =~ ^filter\.(.+)\.(clean|smudge|process)$ ]]; then
      req_key="filter.${BASH_REMATCH[1]}.required"
      case $'\n'"${required_seen}"$'\n' in
        *$'\n'"${req_key}"$'\n'*) ;;
        *)
          required_seen="${required_seen}${required_seen:+$'\n'}${req_key}"
          cfg_env+=("GIT_CONFIG_KEY_${cfg_count}=${req_key}" "GIT_CONFIG_VALUE_${cfg_count}=false")
          cfg_count=$((cfg_count + 1))
          ;;
      esac
    fi
  done <<< "${filter_names}"
  env "GIT_CONFIG_COUNT=${cfg_count}" ${cfg_env[@]+"${cfg_env[@]}"} git "${trust_cfg[@]}" "$@"
}

# ---------------------------------------------------------------------------
# Scan optional public text with built-in rules, not repository policy.
# A file source skips .gitleaks.toml discovery; the private working directory
# and explicit ignore path prevent .gitleaksignore discovery. The subshell
# keeps these overrides local to public text, leaving commit scans unchanged.
# Return 0 for clean text, 2 for findings, other nonzero for scan/setup errors.
scan_public_text() (
  local scan_dir rc=0
  scan_dir="$(mktemp -d)" || return 1
  trap 'rm -f "${scan_dir}/text"; rmdir "${scan_dir}"' EXIT
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  printf '%s\n' "$1" > "${scan_dir}/text" || return 1
  cd "${scan_dir}" || return 1
  # Suppress both streams: even scanner failures may echo sensitive input.
  "${GITLEAKS_BIN}" detect --source "${scan_dir}/text" --no-git --redact --exit-code 2 \
    --ignore-gitleaks-allow --gitleaks-ignore-path "${scan_dir}" \
    >/dev/null 2>&1 || rc=$?
  return "${rc}"
)

# ---------------------------------------------------------------------------
# Recovery patch (failure path)
#
# Until the branch reaches the remote, the agent's work exists only in the
# extracted repo, which is discarded with the runner. On failure, snapshot
# it (commits, staged, modified and untracked files, minus agent working
# directories) as a binary-safe patch against the caller's baseline, written
# to ${RUN_DIR}/recovery/. RUN_DIR is inside the run output directory, which
# the workflow uploads as an artifact only when artifacts.content is all
# (metadata and none exclude it). The patch is secret-scanned first;
# when the scan does not pass, or the failure itself was a secret-scan
# block, the patch is withheld and only the changed paths are reported.
#
# Callers' post_failure_capture_recovery hooks run under `|| true`, so set -e
# is not in effect here and every step checks its own status. These helpers
# set POST_FAILURE_RECOVERY_NOTE and, when the patch was written,
# POST_FAILURE_RECOVERY_PATCH.
# ---------------------------------------------------------------------------
recovery_unavailable() {
  gha_echo warning "Recovery patch not saved: $1"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** not saved — $1. The extracted repo is discarded with the runner."
}

# Indent a path list as a Markdown code block, capped at
# POST_FAILURE_DETAIL_MAX_LINES entries.
recovery_path_block() {
  local paths max total
  paths="$(sanitize_failure_detail "$1" 0)"
  total="$(printf '%s\n' "${paths}" | wc -l | tr -d ' ')"
  max="${POST_FAILURE_DETAIL_MAX_LINES}"
  if [ "${max}" -le 0 ]; then
    max="${total}"
  fi
  printf '%s\n' "${paths}" | head -n "${max}" | sed 's/^/    /'
  if [ "${total}" -gt "${max}" ]; then
    printf '    ... %s more not shown\n' "$((total - max))"
  fi
}

# Copy the patch and README into <out_dir> (${RUN_DIR}/recovery) without
# following repository-controlled symlinks. RUN_DIR can sit inside the
# extracted repo (REPO_DIR=. or ..), so the agent's tree may carry a
# `recovery` symlink, or symlinked agent-work.patch / README.md entries
# inside a real recovery directory, that would redirect these writes outside
# the run output. Refuse a symlinked or escaping directory, and unlink any
# existing destination (rm removes a symlink itself, never its target)
# before copying to a path that is confirmed to be free.
recovery_install_files() {
  local out_dir="$1" patch="$2" readme="$3"
  local real_run real_out name
  real_run="$(cd -P -- "${RUN_DIR}" 2>/dev/null && pwd -P)" || return 1
  [ ! -L "${out_dir}" ] || return 1
  mkdir -p -- "${out_dir}" || return 1
  [ ! -L "${out_dir}" ] || return 1
  real_out="$(cd -P -- "${out_dir}" 2>/dev/null && pwd -P)" || return 1
  [ "${real_out}" = "${real_run%/}/recovery" ] || return 1
  for name in agent-work.patch README.md; do
    rm -f -- "${out_dir}/${name}" 2>/dev/null || true
    if [ -e "${out_dir}/${name}" ] || [ -L "${out_dir}/${name}" ]; then
      return 1
    fi
  done
  cp -- "${patch}" "${out_dir}/agent-work.patch" || return 1
  cp -- "${readme}" "${out_dir}/README.md" || return 1
}

# Usage: recovery_snapshot <category> <base> <work_dir> <kind> <ref>
#   kind — code | fix (which post-script failed)
#   ref  — the work item key (code) or pull request number (fix)
recovery_snapshot() {
  local category="$1" base="$2" work_dir="$3" kind="$4" ref="$5"
  local index="${work_dir}/index" patch="${work_dir}/agent-work.patch"
  local path tree rc artifacts=()

  local subject recover_branch finish manual_publish
  if [ "${kind}" = "fix" ]; then
    subject="pull request #${ref}"
    recover_branch="recover-fix-${ref}"
    finish="Then push the commit to the pull request's branch."
    manual_publish="Apply the patch and push it to the pull request manually"
  else
    subject="work item ${ref}"
    recover_branch="recover-${ref}"
    finish="Then push the branch and open a pull request."
    manual_publish="Apply the patch and open the pull request manually"
  fi

  # Seed the temporary index from the repo's real index, not HEAD, so a
  # force-added ignored file (git add -f) stays tracked and `add -A` keeps
  # it. Fall back to HEAD when there is no usable index to copy.
  local real_index
  real_index="$(trusted_git rev-parse --git-path index 2>/dev/null)" || real_index=""
  if [ -z "${real_index}" ] || [ ! -f "${real_index}" ] || ! cp "${real_index}" "${index}" 2>/dev/null; then
    rm -f "${index}"
    if ! GIT_INDEX_FILE="${index}" trusted_git read-tree HEAD >/dev/null 2>&1; then
      recovery_unavailable "git could not snapshot the working tree"
      return 0
    fi
  fi
  if ! GIT_INDEX_FILE="${index}" trusted_git add -A -- . >/dev/null 2>&1; then
    recovery_unavailable "git could not snapshot the working tree"
    return 0
  fi
  while IFS= read -r -d '' path; do
    if is_agent_artifact_path "${path}"; then
      artifacts+=("${path}")
    fi
  done < <(GIT_INDEX_FILE="${index}" trusted_git diff-index --cached --name-only -z "${base}" 2>/dev/null)
  if [ "${#artifacts[@]}" -gt 0 ] \
     && ! GIT_INDEX_FILE="${index}" GIT_LITERAL_PATHSPECS=1 trusted_git rm --cached -r -q \
       --ignore-unmatch -- "${artifacts[@]}" >/dev/null 2>&1; then
    recovery_unavailable "git could not exclude agent working directories"
    return 0
  fi
  if ! tree="$(GIT_INDEX_FILE="${index}" trusted_git write-tree 2>/dev/null)"; then
    recovery_unavailable "git could not snapshot the working tree"
    return 0
  fi

  rc=0
  git diff-tree --quiet "${base}" "${tree}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    echo "No agent changes relative to ${base} — no recovery patch needed"
    return 0
  fi
  if [ "${rc}" -ne 1 ] \
     || ! git diff-tree -r -p --binary --full-index --src-prefix=a/ --dst-prefix=b/ \
       "${base}" "${tree}" > "${patch}" 2>/dev/null; then
    recovery_unavailable "git could not write the patch"
    return 0
  fi

  local changed untracked="" line
  changed="$(git diff-tree -r --name-status "${base}" "${tree}")"
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    path="${line#\"}"
    path="${path%\"}"
    is_agent_artifact_path "${path}" && continue
    untracked="${untracked}${untracked:+$'\n'}${line}"
  done < <(trusted_git ls-files --others --exclude-standard 2>/dev/null)

  # Paths reach the public comment, log and README even when the patch is
  # withheld, and sanitize_failure_detail only redacts forge tokens. Scan the
  # joined path text with the same built-in rules and fall back to counts
  # only when it has a finding or the scan cannot run.
  local paths_listed=true paths_scan_rc=0
  if ! install_gitleaks; then
    paths_listed=false
  else
    scan_public_text "${changed}${untracked:+$'\n'}${untracked}" || paths_scan_rc=$?
    [ "${paths_scan_rc}" -eq 0 ] || paths_listed=false
  fi

  local paths_block untracked_block="" changed_list untracked_list=""
  if [ "${paths_listed}" = "true" ]; then
    changed_list="$(recovery_path_block "${changed}")"
    [ -z "${untracked}" ] || untracked_list="$(recovery_path_block "${untracked}")"
  else
    changed_list="    (path list omitted: it could not be confirmed free of secrets)"
    untracked_list="${changed_list}"
  fi
  paths_block="**Starting commit:** \`${base}\`

**Changed paths ($(printf '%s\n' "${changed}" | wc -l | tr -d ' ')):**

${changed_list}"
  if [ -n "${untracked}" ]; then
    untracked_block="

**Untracked files included ($(printf '%s\n' "${untracked}" | wc -l | tr -d ' ')):**

${untracked_list}"
  fi

  # The patch encodes binary payloads (NUL-containing files, or files the
  # tree's attributes mark -diff) as compressed base85, which the text scan
  # cannot see through. Withhold the patch rather than risk shipping an
  # unscanned credential in the uploaded artifact. numstat reports "-" for
  # both counts on binary files. A binary deletion also encodes the old blob.
  local withheld="" scan_rc=0 patch_text="" numstat_out numstat_added numstat_deleted has_binary=false
  if ! numstat_out="$(git diff-tree -r --numstat "${base}" "${tree}" 2>/dev/null)"; then
    withheld="the patch could not be checked for binary content"
  else
    while IFS=$'\t' read -r numstat_added numstat_deleted _; do
      if [ "${numstat_added}" = "-" ] && [ "${numstat_deleted}" = "-" ]; then
        has_binary=true
      fi
    done <<< "${numstat_out}"
  fi
  if [ -n "${withheld}" ]; then
    :
  elif [ "${category}" = "secret-scan" ]; then
    withheld="the secret scan blocked the push"
  elif [ "${has_binary}" = "true" ]; then
    withheld="they include binary files that the secret scan cannot inspect"
  elif ! install_gitleaks; then
    withheld="the secret scan could not run"
  else
    # Read the patch explicitly: a failed read must not hand the scanner
    # empty or partial text while the original patch is still saved.
    if ! patch_text="$(cat -- "${patch}")"; then
      withheld="the patch could not be read for the secret scan"
    else
      scan_public_text "${patch_text}" || scan_rc=$?
      if [ "${scan_rc}" -eq 2 ]; then
        withheld="the secret scan found a possible secret in them"
      elif [ "${scan_rc}" -ne 0 ]; then
        withheld="the secret scan could not complete"
      fi
    fi
    patch_text=""
  fi
  if [ -n "${withheld}" ]; then
    gha_echo warning "Recovery patch withheld: ${withheld}"
    POST_FAILURE_RECOVERY_NOTE="**Recovered work withheld:** the branch was not pushed, and the agent's changes were not saved as a patch because ${withheld}.

${paths_block}${untracked_block}"
    return 0
  fi

  local out_dir="${RUN_DIR}/recovery"
  local apply_steps="    git checkout -b ${recover_branch} ${base}
    git apply --index agent-work.patch
    git commit"
  if ! cat > "${work_dir}/README.md" <<EOF
# Recovered agent work

The post-${kind} step failed before the branch was pushed
($(post_failure_category_label "${category}"), category \`${category}\`).
This patch holds the agent's changes for ${subject}.

${paths_block}${untracked_block}

To apply the patch from a clone of the repository:

${apply_steps}

${finish}
EOF
  then
    recovery_unavailable "the recovery files could not be written"
    return 0
  fi
  if ! recovery_install_files "${out_dir}" "${patch}" "${work_dir}/README.md"; then
    recovery_unavailable "the recovery files could not be written safely"
    return 0
  fi

  local workflow_note=""
  if [ "${category}" = "push-workflow-permission" ]; then
    workflow_note="

**Workflow files:** the agent's app cannot push changes to \`.github/workflows/\`. ${manual_publish}, or remove the workflow changes before retrying."
  fi

  POST_FAILURE_RECOVERY_PATCH="${out_dir}/agent-work.patch"
  POST_FAILURE_RECOVERY_NOTE="**Recovered work:** the branch was not pushed, so the agent's changes were saved as \`${RUN_DIR##*/}/recovery/agent-work.patch\` in the run output directory.

**Availability:** the patch can be downloaded from the workflow run's artifacts only when the artifact policy uploads the full run output (\`artifacts.content: all\`). With \`artifacts.content: metadata\` or \`none\` the patch is saved on the runner but not uploaded, and it is discarded with the runner.

${paths_block}${untracked_block}

To apply the patch from a clone of this repository:

${apply_steps}

${finish}${workflow_note}"
  gha_echo notice "Recovery patch saved to ${POST_FAILURE_RECOVERY_PATCH}"
}

# Snapshot the agent's work against a baseline the caller has verified.
# Usage: recovery_capture <category> <base> <kind> <ref>
recovery_capture() {
  local category="$1" base="$2" kind="$3" ref="$4" work_dir
  if ! work_dir="$(mktemp -d)"; then
    recovery_unavailable "a temporary directory could not be created"
    return 0
  fi
  # The snapshot handles unscanned patch contents and paths. Keep
  # them out of the shell trace even when the scanner rejects the patch.
  local restore_trace=false
  [[ $- == *x* ]] && restore_trace=true
  set +x
  recovery_snapshot "${category}" "${base}" "${work_dir}" "${kind}" "${ref}"
  if [ "${restore_trace}" = true ]; then set -x; fi
  rm -rf "${work_dir}"
  if [ -n "${POST_FAILURE_RECOVERY_NOTE}" ]; then
    print_sanitized_gha_log "${POST_FAILURE_RECOVERY_NOTE}"
  fi
}
