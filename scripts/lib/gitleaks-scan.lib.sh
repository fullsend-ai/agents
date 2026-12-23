#!/usr/bin/env bash
# shellcheck shell=bash
# gitleaks-scan.lib.sh — secret scans of commits, patches and text with a
# fixed git and gitleaks configuration.
#
# What a scan does:
#   - Resolves every revision to an object id in the downloaded repository,
#     with the object-graph policy of git-graph-policy.lib.sh, before the
#     scan starts.
#   - Runs git in a runner-owned scratch repository that reads the
#     downloaded repository's objects. The scratch repository has its own
#     minimal config and no hooks, refs, attributes or replace refs.
#   - Reads the scan configuration (.gitleaks.toml, .gitleaksignore and the
#     files they load with `[extend] path`) only from the trusted target
#     commit. The commit, each tree on the path and each blob are re-hashed
#     after reading. Without a trusted commit the default rules apply.
#   - Runs the verified gitleaks binary (gitleaks_bin) from a runner-owned
#     directory, with explicit --config and --gitleaks-ignore-path, an empty
#     runner-owned --source, and --ignore-gitleaks-allow, so inline
#     `gitleaks:allow` comments are ignored.
#   - Fails closed. The scan fails when gitleaks' scanned-commit count
#     differs from the number of commits it should have read, when git
#     writes anything to stderr other than the allowed notices, or when a
#     changed path ends in a backslash.
#   - Scans the content merge commits introduce separately
#     (gitleaks_scan_merges), since `git log -p` prints no patch for a merge.
#
# Rules for maintainers:
#   - Every git command a scan runs goes through the scratch repository
#     (_gls_git inside this file, gitleaks_scan_git for callers). Do not run
#     git in the checkout for a scan.
#   - Resolve revisions to object ids before the scan, and pass them by id.
#   - Read scan configuration only from the trusted target commit, and
#     re-hash each object on its path.
#   - Always pass explicit --config and --gitleaks-ignore-path, and run
#     gitleaks from the runner-owned directory with the empty --source.
#   - Keep the fixed git options in GITLEAKS_SCAN_GIT_LOG_OPTS (history
#     scans) and GITLEAKS_SCAN_GIT_DIFF_OPTS (patches for
#     gitleaks_scan_stdin). Command-line options take precedence over every
#     git config level.
#   - Keep the fail-closed checks. gitleaks can exit 0 after an incomplete
#     read, so its exit code alone does not show that every commit was read.
#
# Requires: gitleaks-install.lib.sh sourced first (gitleaks_bin and the
# `[extend] path` helpers). Every caller already sources it.
#
# Provides:
#   gitleaks_scan_history <trusted_ref> <log_opts>
#       History scan of the repository in the current directory. log_opts is
#       the revision range as given to `gitleaks --log-opts` (words separated
#       by single spaces, e.g. "BASE..HEAD ^SHA"). Fails when a path in the
#       range ends in a backslash, or when gitleaks' scanned-commit count
#       differs from the number of commits it should have read.
#   gitleaks_scan_merges <trusted_ref> <diff_base> <log_opts>
#       Scans what the merge commits in the range introduce (their combined
#       diffs) and, when the range has a merge, everything HEAD adds over
#       diff_base. Only added lines are scanned.
#   gitleaks_scan_stdin <trusted_ref>
#       `gitleaks detect --pipe` of stdin with the same rules.
#   gitleaks_scan_git <git args...>
#       A read-only git command (show, diff) through a scratch repository,
#       for patches a caller filters before gitleaks_scan_stdin.
#   gitleaks_scan_files <dir>
#       `gitleaks detect --no-git` of a runner-owned directory with the
#       default rules and no ignore list.
#   patch_added_lines
#       Filter: a git patch on stdin to the content of its added lines.
# Each scan prints gitleaks' output (stdout and stderr) and returns non-zero
# on findings, an incomplete scan or a setup error. trusted_ref may be empty
# to use the default rules.

[[ -n "${GITLEAKS_SCAN_SH_LOADED:-}" ]] && return 0
GITLEAKS_SCAN_SH_LOADED=1

# Prepended to every history scan's --log-opts (gitleaks itself adds
# `log -p -U0`). Values must not contain spaces: gitleaks splits on them.
# Signature verification is not needed for scanning.
# shellcheck disable=SC2034
GITLEAKS_SCAN_GIT_LOG_OPTS="--no-color --no-ext-diff --no-textconv --text --root --pretty=medium --date=default --no-show-signature --encoding=UTF-8"

# Fixed options for the `git show` / `git diff` patches fed to
# gitleaks_scan_stdin.
# shellcheck disable=SC2034
GITLEAKS_SCAN_GIT_DIFF_OPTS=(--no-color --no-ext-diff --no-textconv --text)

# patch_added_lines — reads a git patch on stdin and prints only the content
# of its added lines, with the diff prefix stripped (issue #1801).
# `gitleaks detect --pipe` scans its input as plain text, so feeding it a
# raw patch also flags unchanged context and deleted lines. Handles plain
# diffs (`@@`, one prefix column) and combined `--cc` diffs (`@@@...`, one
# prefix column per parent): a line is added when any column is '+'.
# Everything outside a hunk (commit header, `diff`/`index`/`---`/`+++`
# lines) is dropped. `\ No newline at end of file` markers and empty lines
# (an empty context line under `diff.suppressBlankEmpty`) stay in the hunk,
# so a later added line in the same hunk is still printed. Callers must
# generate the patch with GITLEAKS_SCAN_GIT_DIFF_OPTS so its format does not
# depend on repository git config.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
patch_added_lines() {
  awk '
    /^@@+ / {
      match($0, /^@+/)
      cols = RLENGTH - 1
      in_hunk = 1
      next
    }
    in_hunk && ($0 == "" || /^\\/) { next }
    in_hunk {
      prefix = substr($0, 1, cols)
      if (length($0) >= cols && prefix ~ /^[ +-]+$/) {
        if (index(prefix, "+") > 0) print substr($0, cols + 1)
        next
      }
      in_hunk = 0
    }
  '
}

# Every git command below runs against a runner-owned scratch repository:
# a bare GIT_DIR under the scan's temporary directory whose only link to the
# downloaded repository is objects/info/alternates (its object directory).
# The scratch repository has its own minimal config, no hooks, refs,
# info/attributes or replace refs, so `git log -p`, gitleaks' git child and
# the policy reads use only that config. Revisions
# are first resolved to object ids in the downloaded repository, with the
# object-graph policy of git-graph-policy.lib.sh applied, and passed by id.
# The downloaded repository's own objects/info/alternates is followed as
# well (git reads alternates transitively); those are object sources only.
# A shallow checkout keeps the boundary it already had: the scratch
# repository gets a shallow file rebuilt from the original's commit ids,
# keeping only commits whose parents are all absent, so the scan covers all
# history the downloaded repository holds.
# Revisions are resolved with the caller's environment and working
# directory: callers run in the downloaded repository's top level and pass
# no GIT_DIR of their own, so resolution reads that repository.
#
# Any git command here that writes to stderr, other than the allowed notices
# below, fails the scan: gitleaks 8.30.1 logs its git child's stderr and
# continues, so its result alone does not show that the read was complete.

# _gitleaks_scan_cleanup — EXIT trap of each scan subshell.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
_gitleaks_scan_cleanup() {
  [ -n "${_GLS_WORK:-}" ] && rm -rf "${_GLS_WORK}"
  return 0
}

# _gitleaks_scan_begin — create the scan's temporary directory in _GLS_WORK
# and install the cleanup traps. Call first in each scan subshell.
_gitleaks_scan_begin() {
  _GLS_WORK="$(mktemp -d)" || return 1
  trap _gitleaks_scan_cleanup EXIT
  trap 'exit 1' INT TERM HUP
}

# Whole stderr lines git may print during a successful log or diff (C
# locale): the rename-detection limit warnings of diff.c and the automatic
# housekeeping notices of builtin/gc.c.
_GLS_GIT_NOTICES='warning: exhaustive rename detection was skipped due to too many files\.'
_GLS_GIT_NOTICES+='|warning: inexact rename detection was skipped due to too many files\.'
_GLS_GIT_NOTICES+='|warning: only found copies from modified paths due to too many files\.'
_GLS_GIT_NOTICES+='|warning: you may want to set your diff\.renameLimit variable to at least [0-9]+ and retry the command\.'
_GLS_GIT_NOTICES+='|Auto packing the repository in background for optimum performance\.'
_GLS_GIT_NOTICES+='|Auto packing the repository for optimum performance\.'
_GLS_GIT_NOTICES+='|See "git help gc" for manual housekeeping\.'

# _gls_git <args...> — git in the scratch repository; fails when git exits
# non-zero or writes anything to stderr. Stderr is kept in
# ${_GLS_WORK}/git.err for the caller's message.
_gls_git() {
  local rc=0 xtrace=0
  # Only git's own stderr counts: keep shell tracing (ours, or a traced
  # wrapper's through SHELLOPTS) out of the captured file.
  [[ $- == *x* ]] && xtrace=1
  set +x
  env -u SHELLOPTS -u LANGUAGE LC_ALL=C git "$@" 2> "${_GLS_WORK}/git.raw" || rc=$?
  (( xtrace )) && set -x
  # Allow only git's own complete notice lines (rename-detection limits and
  # automatic housekeeping), matched as whole lines: error lines can contain
  # path names.
  grep -vxE "${_GLS_GIT_NOTICES}" "${_GLS_WORK}/git.raw" > "${_GLS_WORK}/git.err" || true
  [ "${rc}" -eq 0 ] && [ ! -s "${_GLS_WORK}/git.err" ]
}

# _gitleaks_scan_git_error <message> — print a setup failure with git's
# stderr (first lines).
_gitleaks_scan_git_error() {
  printf 'Secret scan setup failed: %s\n' "$1"
  if [ -s "${_GLS_WORK}/git.err" ]; then
    head -n 5 "${_GLS_WORK}/git.err" | sed 's/^/  git: /'
  fi
}

# _gitleaks_scan_check_shallow <shallow file> <object format> <output file>
# Rebuilds the shallow file for the scratch repository. Each line is read
# the way git reads it: its leading object id (40 hex digits, 64 in a
# sha256 repository), the rest ignored. A line without one fails, as git
# itself refuses it. An id is kept only when its commit is readable and none
# of its parents is present in the object store; others are dropped, so the
# scan walks at least as much history as a push sends.
_gitleaks_scan_check_shallow() {
  local file="$1" format="$2" out="$3" line sha parent body keep len=40
  [ "${format}" = sha1 ] || len=64
  : > "${out}" || return 1
  while IFS= read -r line || [ -n "${line}" ]; do
    if ! [[ "${line}" =~ ^([0-9a-fA-F]{${len}}) ]]; then
      printf 'Secret scan setup failed: the shallow file has a line without a commit id
'
      return 1
    fi
    sha="$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f')"
    body="$(_gitleaks_scan_agent_git cat-file commit "${sha}" 2>/dev/null)" || continue
    keep=true
    while IFS= read -r parent; do
      if _gitleaks_scan_agent_git cat-file -e "${parent}" 2>/dev/null; then
        keep=false
        break
      fi
    done < <(printf '%s
' "${body}" | sed -n '/^$/q; s/^parent //p')
    if [ "${keep}" = true ]; then
      printf '%s
' "${sha}" >> "${out}" || return 1
    fi
  done < "${file}"
}

# _gitleaks_scan_agent_git <args...> — git in the downloaded repository with
# replace refs, grafts and the commit-graph ignored.
_gitleaks_scan_agent_git() {
  GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null \
    git -c core.commitGraph=false -c advice.graftFileDeprecated=false "$@"
}

# _gitleaks_scan_abs <path> — absolute form of a path relative to $PWD.
_gitleaks_scan_abs() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "${PWD}" "$1" ;;
  esac
}

# _gitleaks_scan_setup <workdir>
# Run inside the scan's subshell with the downloaded repository as the
# current directory. Creates <workdir>/git (scratch repository) and
# <workdir>/source (empty --source, working directory and work tree).
_gitleaks_scan_setup() {
  local work="$1" objects shallow format midx version=0
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML GIT_EXTERNAL_DIFF
  if ! objects="$(_gitleaks_scan_agent_git rev-parse --git-path objects 2>/dev/null)" \
    || ! shallow="$(_gitleaks_scan_agent_git rev-parse --git-path shallow 2>/dev/null)"; then
    printf 'Secret scan setup failed: %s is not a git repository\n' "${PWD}"
    return 1
  fi
  objects="$(_gitleaks_scan_abs "${objects}")"
  shallow="$(_gitleaks_scan_abs "${shallow}")"
  if [ ! -d "${objects}" ]; then
    printf 'Secret scan setup failed: no object directory at %s\n' "${objects}"
    return 1
  fi
  format="$(_gitleaks_scan_agent_git rev-parse --show-object-format 2>/dev/null)" || format=sha1
  # Read objects the way a push from the downloaded repository does: a pack
  # entry can be resolved differently with and without the multi-pack-index,
  # so use the repository's own effective setting. core.commitGraph=false
  # matches the export from git_graph_policy_init.
  midx="$(_gitleaks_scan_agent_git config --type=bool --get core.multiPackIndex 2>/dev/null)" \
    || midx=true
  [ "${midx}" = false ] || midx=true
  [ "${format}" = sha1 ] || version=1
  mkdir -p "${work}/source" "${work}/ext" "${work}/git/objects/info" "${work}/git/refs" || return 1
  printf '%s\n' "${objects}" > "${work}/git/objects/info/alternates" || return 1
  printf 'ref: refs/heads/scan\n' > "${work}/git/HEAD" || return 1
  {
    printf '[core]\n\trepositoryformatversion = %s\n\tbare = true\n' "${version}"
    printf '\tcommitGraph = false\n\tmultiPackIndex = %s\n' "${midx}"
    [ "${format}" = sha1 ] || printf '[extensions]\n\tobjectFormat = %s\n' "${format}"
  } > "${work}/git/config" || return 1
  if [ -f "${shallow}" ]; then
    # Only kept ids are written; the original file is never copied.
    _gitleaks_scan_check_shallow "${shallow}" "${format}" "${work}/git/shallow" || return 1
  fi
}

# _gitleaks_scan_resolve <revision> — full object id of a commit in the
# downloaded repository.
_gitleaks_scan_resolve() {
  _gitleaks_scan_agent_git rev-parse --verify -q --end-of-options "$1^{commit}"
}

# _gitleaks_scan_resolve_range <log opts> — the same words with every
# revision replaced by its object id ("A..B", "A...B", "^A", "A"; an empty
# side of a range is HEAD). Options are kept as they are.
_gitleaks_scan_resolve_range() {
  local word left right sep out="" id
  local -a words
  read -r -a words <<< "$1"
  for word in "${words[@]}"; do
    case "${word}" in
      -*) out="${out} ${word}"; continue ;;
    esac
    sep=""
    case "${word}" in
      *...*) sep="..." ;;
      *..*) sep=".." ;;
    esac
    if [ -n "${sep}" ]; then
      left="${word%%"${sep}"*}"; right="${word#*"${sep}"}"
      left="$(_gitleaks_scan_resolve "${left:-HEAD}")" || { printf '%s\n' "${word}"; return 1; }
      right="$(_gitleaks_scan_resolve "${right:-HEAD}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ${left}${sep}${right}"
    elif [ "${word#^}" != "${word}" ]; then
      id="$(_gitleaks_scan_resolve "${word#^}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ^${id}"
    else
      id="$(_gitleaks_scan_resolve "${word}")" || { printf '%s\n' "${word}"; return 1; }
      out="${out} ${id}"
    fi
  done
  printf '%s\n' "${out# }"
}

# _gitleaks_scan_enter <workdir> — point every later git command at the
# scratch repository and move into the empty source directory.
_gitleaks_scan_enter() {
  local work="$1"
  local name
  unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
    GIT_INDEX_FILE GIT_NAMESPACE GIT_GRAFT_FILE GIT_SHALLOW_FILE \
    GIT_ATTR_SOURCE GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
  # The scratch repository's own config is the whole config: drop config
  # entries a caller passed through the environment.
  for name in $(compgen -e); do
    case "${name}" in GIT_CONFIG_KEY_*|GIT_CONFIG_VALUE_*) unset "${name}" ;; esac
  done
  export GIT_DIR="${work}/git"
  export GIT_WORK_TREE="${work}/source"
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_ATTR_NOSYSTEM=1
  export GIT_NO_REPLACE_OBJECTS=1
  cd "${work}/source" || return 1
}

# _gitleaks_scan_policy <trusted_commit_id> <workdir>
# Run after _gitleaks_scan_enter. Writes <workdir>/config.toml and
# <workdir>/gitleaksignore from the trusted commit, else the default rules
# and an empty list. An entry that is not a regular file stops the scan.
_gitleaks_scan_policy() {
  local commit="$1" work="$2" name out rc
  printf '[extend]\nuseDefault = true\n' > "${work}/config.toml" || return 1
  : > "${work}/gitleaksignore" || return 1
  [ -n "${commit}" ] || return 0
  # Git does not re-hash packed objects on read, so re-hash the commit
  # before reading the tree it names.
  if ! _gitleaks_scan_verify_object commit "${commit}"; then
    printf 'Secret scan setup failed: trusted commit %s does not match its object id\n' "${commit}"
    return 1
  fi
  for name in .gitleaks.toml .gitleaksignore; do
    case "${name}" in
      .gitleaks.toml) out="${work}/config.toml" ;;
      *) out="${work}/gitleaksignore" ;;
    esac
    rc=0
    _gitleaks_scan_stage_blob "${commit}" "${name}" "${out}" || rc=$?
    case "${rc}" in
      0) ;;
      2) ;;
      3)
        printf '%s must be a regular file on the target branch; replace a symlink with the file itself\n' "${name}"
        return 1
        ;;
      *) return 1 ;;
    esac
  done
  _gitleaks_scan_stage_extends "${commit}" "${work}"
}

# _gitleaks_scan_verify_object <type> <id> — re-hash an object read from the
# store. Git checks the object it is asked for by id, but not the subtrees it
# walks into for a path.
_gitleaks_scan_verify_object() {
  local type="$1" oid="$2" actual
  _gls_git cat-file "${type}" "${oid}" > "${_GLS_WORK}/verify" \
    && actual="$(_gls_git hash-object -t "${type}" --literally --no-filters --stdin < "${_GLS_WORK}/verify")" \
    && [ "${actual}" = "${oid}" ]
}

# _gitleaks_scan_stage_blob <commit> <path> <dest>
# Copy a regular-file blob from the trusted commit. The path is walked one
# tree at a time and every tree and the blob are checked against their ids.
# Returns 2 when the path is absent, 3 when it is not a regular file.
_gitleaks_scan_stage_blob() {
  local commit="$1" rel="$2" dest="$3" tree rest comp entry meta oid
  tree="$(_gls_git rev-parse --verify "${commit}^{tree}")" || return 1
  rest="${rel}"
  while :; do
    if ! _gitleaks_scan_verify_object tree "${tree}"; then
      printf 'Secret scan setup failed: a tree on the path to %s at %s does not match its object id\n' \
        "${rel}" "${commit}"
      return 1
    fi
    comp="${rest%%/*}"
    [ -n "${comp}" ] || return 2
    entry="$(_gls_git -c core.quotePath=false --literal-pathspecs ls-tree "${tree}" -- "${comp}")" \
      || return 1
    [ -n "${entry}" ] && [ "${entry#*$'\t'}" = "${comp}" ] || return 2
    meta="${entry%%$'\t'*}"
    oid="${meta##* }"
    [[ "${rest}" == */* ]] || break
    case "${meta}" in
      "040000 tree "*) ;;
      *) return 3 ;;
    esac
    tree="${oid}"
    rest="${rest#*/}"
  done
  case "${meta}" in
    "100644 blob "*|"100755 blob "*) ;;
    *) return 3 ;;
  esac
  if [[ "${rel}" == */* ]]; then mkdir -p -- "${dest%/*}" || return 1; fi
  # Hash the staged file itself, not a second read of the object.
  if ! _gls_git cat-file blob "${oid}" > "${dest}" \
    || [ "$(_gls_git hash-object -t blob --literally --no-filters --stdin < "${dest}")" != "${oid}" ]; then
    printf 'Secret scan setup failed: %s at %s does not match its object id\n' \
      "${rel}" "${commit}"
    return 1
  fi
}

# _gitleaks_scan_stage_extends <commit> <workdir>
# gitleaks resolves `[extend] path` entries against its working directory,
# so stage the files they name (two levels, like gitleaks_code_scan) from the
# trusted commit into <workdir>/ext, the directory every scan runs from.
# Absolute paths, `..` components, control characters and a top-level
# .gitleaksignore (gitleaks loads it from the working directory) are skipped.
_gitleaks_scan_stage_extends() {
  local commit="$1" work="$2" rel l1 rc
  local -a level1=()
  [ -n "${commit}" ] || return 0
  while IFS= read -r rel; do
    while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
    _gitleaks_scan_valid_extend "${rel}" || continue
    rc=0
    _gitleaks_scan_stage_blob "${commit}" "${rel}" "${work}/ext/${rel}" || rc=$?
    case "${rc}" in
      0) level1+=("${rel}") ;;
      2|3) ;;
      *) return 1 ;;
    esac
  done < <(_gitleaks_extract_extend_paths "${work}/config.toml")
  for l1 in ${level1[@]+"${level1[@]}"}; do
    while IFS= read -r rel; do
      while [[ "${rel}" == ./* ]]; do rel="${rel#./}"; done
      _gitleaks_scan_valid_extend "${rel}" || continue
      [ -e "${work}/ext/${rel}" ] && continue
      rc=0
      _gitleaks_scan_stage_blob "${commit}" "${rel}" "${work}/ext/${rel}" || rc=$?
      [ "${rc}" -eq 0 ] || [ "${rc}" -eq 2 ] || [ "${rc}" -eq 3 ] || return 1
    done < <(_gitleaks_extract_extend_paths "${work}/ext/${l1}")
  done
}

_gitleaks_scan_valid_extend() {
  [ "$1" != ".gitleaksignore" ] && _gitleaks_valid_extend_path "$1"
}

# _gitleaks_scan_run <workdir> <gitleaks args...>
# Run the verified gitleaks binary (gitleaks_bin) from <workdir>/ext.
_gitleaks_scan_run() {
  local work="$1" bin
  shift
  # Always the verified binary: GITLEAKS_BIN can come from the job
  # environment, and a bare PATH lookup is not verified.
  bin="$(gitleaks_bin)" || return 1
  ( cd "${work}/ext" && "${bin}" "$@" )
}

# _gitleaks_scan_prepare <workdir> <trusted_ref>
# Setup, trusted ref resolution, enter, policy. Sets _GLS_TRUSTED.
_gitleaks_scan_prepare() {
  local work="$1" ref="$2"
  _GLS_TRUSTED=""
  _gitleaks_scan_setup "${work}" || return 1
  [ -n "${ref}" ] || return 0
  # A trusted ref is a pinned object id: a ref name would resolve through
  # the downloaded repository's own refs.
  if ! [[ "${ref}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    printf 'Secret scan setup failed: trusted commit %s is not a full object id\n' "${ref}"
    return 1
  fi
  if ! _GLS_TRUSTED="$(_gitleaks_scan_resolve "${ref}" 2>/dev/null)"; then
    printf 'Secret scan setup failed: cannot resolve trusted commit %s\n' "${ref}"
    return 1
  fi
  # In a SHA-256 repository 40 hex digits are a ref name or a prefix.
  if [ "${_GLS_TRUSTED}" != "${ref}" ]; then
    printf 'Secret scan setup failed: trusted commit %s is not a full object id\n' "${ref}"
    return 1
  fi
}

# _gitleaks_scan_pipe <workdir> — `gitleaks detect --pipe` of stdin with the
# policy in <workdir>. Run after _gitleaks_scan_policy.
# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
_gitleaks_scan_pipe() {
  local work="$1"
  _gitleaks_scan_run "${work}" detect --pipe --source "${work}/source" \
    --config "${work}/config.toml" --gitleaks-ignore-path "${work}/gitleaksignore" \
    --ignore-gitleaks-allow --no-color --redact 2>&1
}

# _gitleaks_scan_unsafe_path <log opts words...>
# Prints the first path changed in the range that gitleaks' patch parser
# cannot read (a quoted name ending in a backslash). NUL-separated output,
# so each name is read without quoting.
_gitleaks_scan_unsafe_path() {
  local path listing="${_GLS_WORK}/names"
  _gls_git log "$@" --no-renames --format= --name-only -z > "${listing}" || return 1
  while IFS= read -r -d '' path; do
    path="${path#$'\n'}"
    case "${path}" in
      *\\)
        printf '%s\n' "${path}"
        break
        ;;
    esac
  done < "${listing}"
}

# _gitleaks_scan_expected_commits <log opts words...>
# Prints how many commits gitleaks should count: it counts a commit once a
# non-deleted, non-binary file yields a text hunk (deletion-only hunks
# included). Counted with the same git options gitleaks uses; --numstat
# prints "-" for a binary file even under --text, whose patch gitleaks then
# reads as text, so it counts too.
_gitleaks_scan_expected_commits() {
  local listing
  listing="$(_gls_git log "$@" --format='tformat:commit %H' --numstat --diff-filter=d)" || return 1
  printf '%s\n' "${listing}" | LC_ALL=C awk '
    /^commit [0-9a-f]+$/ { sha = $2; next }
    sha != "" && NF >= 3 && !(sha in seen) \
      && ($1 == "-" || ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 + $2 > 0)) {
      seen[sha] = 1
      n++
    }
    END { print n + 0 }
  '
}

# gitleaks_scan_git <git args...>
# Run a read-only git command (show, diff) against the repository in the
# current directory through a fresh scratch repository, so the output does
# not depend on its config and attributes. Revisions must be object ids. Fails,
# with git's stderr on stderr, when git fails or writes to stderr.
# shellcheck disable=SC2317  # not every bundle calls it
gitleaks_scan_git() (
  _gitleaks_scan_begin || exit 1
  _gitleaks_scan_setup "${_GLS_WORK}" >&2 || exit 1
  _gitleaks_scan_enter "${_GLS_WORK}" || exit 1
  if ! _gls_git "$@"; then
    cat "${_GLS_WORK}/git.err" >&2
    exit 1
  fi
)

gitleaks_scan_history() (
  local trusted_ref="$1" range_opts="$2" work range log_opts expected scanned output unsafe rc=0
  local -a log_words
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  if ! range="$(_gitleaks_scan_resolve_range "${range_opts}")"; then
    printf 'Secret scan setup failed: cannot resolve %s in %s\n' "${range}" "${range_opts}"
    exit 1
  fi
  _gitleaks_scan_enter "${work}" || exit 1
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1

  log_opts="${GITLEAKS_SCAN_GIT_LOG_OPTS} ${range}"
  read -r -a log_words <<< "${log_opts}"
  # The same `git log -p -U0` gitleaks runs, first on its own: it must
  # succeed without writing to stderr.
  if ! _gls_git log -p -U0 "${log_words[@]}" > /dev/null; then
    _gitleaks_scan_git_error "git log reported errors for ${range_opts}"
    exit 1
  fi
  if ! unsafe="$(_gitleaks_scan_unsafe_path "${log_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list changed paths in ${range_opts}"
    exit 1
  fi
  if [ -n "${unsafe}" ]; then
    printf 'Secret scan incomplete: a changed path ends in a backslash, which gitleaks cannot read (%s)\n' \
      "${range_opts}"
    exit 1
  fi
  if ! expected="$(_gitleaks_scan_expected_commits "${log_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list commits in ${range_opts}"
    exit 1
  fi

  output="$(_gitleaks_scan_run "${work}" detect --source "${work}/source" \
    --config "${work}/config.toml" --gitleaks-ignore-path "${work}/gitleaksignore" \
    --ignore-gitleaks-allow --no-color --log-level info \
    --log-opts="${log_opts}" --redact 2>&1)" || rc=$?
  printf '%s\n' "${output}"
  [ "${rc}" -eq 0 ] || exit "${rc}"

  # gitleaks logs errors from its git child (" ERR [git] ...",
  # ERR error="stderr is not empty") and still exits 0.
  if printf '%s\n' "${output}" | grep -qE ' ERR |\[git\]|stderr is not empty|partial scan'; then
    printf 'Secret scan incomplete: gitleaks reported an error in %s\n' "${range_opts}"
    exit 1
  fi

  # gitleaks exits 0 when its git child prints nothing it can parse, so
  # check its own count against the range.
  scanned="$(printf '%s\n' "${output}" \
    | sed -n 's/^.*[^0-9]\([0-9][0-9]*\) commits scanned\..*$/\1/p' | tail -n 1)"
  if [ "${scanned:-}" != "${expected}" ]; then
    printf 'Secret scan incomplete: gitleaks scanned %s commit(s), expected %s in %s\n' \
      "${scanned:-no}" "${expected}" "${range_opts}"
    exit 1
  fi
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_merges() (
  local trusted_ref="$1" diff_base="$2" range_opts="$3" work range base head merges sha
  local -a range_words
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  if ! range="$(_gitleaks_scan_resolve_range "${range_opts}")"; then
    printf 'Secret scan setup failed: cannot resolve %s in %s\n' "${range}" "${range_opts}"
    exit 1
  fi
  if ! base="$(_gitleaks_scan_resolve "${diff_base}")" \
    || ! head="$(_gitleaks_scan_resolve HEAD)"; then
    printf 'Secret scan setup failed: cannot resolve %s or HEAD\n' "${diff_base}"
    exit 1
  fi
  _gitleaks_scan_enter "${work}" || exit 1
  read -r -a range_words <<< "${range}"
  if ! merges="$(_gls_git rev-list --merges "${range_words[@]}")"; then
    _gitleaks_scan_git_error "cannot list merge commits in ${range_opts}"
    exit 1
  fi
  [ -n "${merges}" ] || exit 0
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1
  echo "Scanning content introduced by merge commits in ${range_opts}"
  # The combined diff shows what a merge adds that no parent has; the diff
  # against diff_base covers content a merge takes from any parent.
  while IFS= read -r sha; do
    [ -n "${sha}" ] || continue
    if ! _gls_git show "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" --no-show-signature --format= --cc \
      "${sha}" > "${work}/diff"; then
      _gitleaks_scan_git_error "cannot read merge commit ${sha}"
      exit 1
    fi
    patch_added_lines < "${work}/diff" > "${work}/added" || exit 1
    _gitleaks_scan_pipe "${work}" < "${work}/added" || exit 1
  done <<< "${merges}"
  if ! _gls_git diff "${GITLEAKS_SCAN_GIT_DIFF_OPTS[@]}" "${base}" "${head}" > "${work}/diff"; then
    _gitleaks_scan_git_error "cannot diff ${diff_base} against HEAD"
    exit 1
  fi
  patch_added_lines < "${work}/diff" > "${work}/added" || exit 1
  _gitleaks_scan_pipe "${work}" < "${work}/added" || exit 1
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_stdin() (
  local trusted_ref="$1" work
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  _gitleaks_scan_prepare "${work}" "${trusted_ref}" || exit 1
  _gitleaks_scan_enter "${work}" || exit 1
  _gitleaks_scan_policy "${_GLS_TRUSTED}" "${work}" || exit 1
  _gitleaks_scan_pipe "${work}"
)

# shellcheck disable=SC2317  # not every bundle calls it (cleanup runs from a trap)
gitleaks_scan_files() (
  local dir="$1" work
  case "${dir}" in /*) ;; *) dir="${PWD}/${dir}" ;; esac
  _gitleaks_scan_begin || exit 1
  work="${_GLS_WORK}"
  unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  printf '[extend]\nuseDefault = true\n' > "${work}/config.toml" || exit 1
  : > "${work}/gitleaksignore" || exit 1
  mkdir -p "${work}/ext" || exit 1
  cd "${work}" || exit 1
  _gitleaks_scan_run "${work}" detect --source "${dir}" --no-git --config "${work}/config.toml" \
    --gitleaks-ignore-path "${work}/gitleaksignore" --ignore-gitleaks-allow --no-color \
    --redact 2>&1
)
