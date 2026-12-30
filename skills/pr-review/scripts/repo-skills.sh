#!/usr/bin/env bash
# repo-skills.sh — Discover and stage repository review skills for pr-review
# step 3g from the trusted base checkout, never from the PR head.
#
# Invocation contract (authoritative):
#   repo-skills.sh list  [--repo <dir>] [--base-branch <name>] [--workspace <dir>]
#   repo-skills.sh stage [--repo <dir>] [--base-branch <name>] [--workspace <dir>] --selection <file>
#
#   --repo       Base checkout (default: <workspace>/target-repo). Pass the
#                real checkout root: GitLab names it after the host directory.
#   --base-branch  The PR's target branch. The command fails (exit 4) unless
#                the checkout is on that branch (or detached at
#                origin/<name>), so a PR to another branch never gets this
#                checkout's skills.
#   --workspace  Default COMPOSE_STAGING_ROOT, else /sandbox/workspace.
#
#   list   Prints one JSON object on stdout:
#            {"rev": "<sha>", "skills": [{"name", "path", "description"}]}
#          `rev` is the commit the base checkout has at HEAD. A skill is a
#          regular file `.agents/skills/<name>/SKILL.md` or
#          `.claude/skills/<name>/SKILL.md` in that commit's tree (the working
#          tree and the PR head are never read). <name> must match
#          ^[a-z0-9][a-z0-9-]{0,63}$; a name in both directories is listed
#          once, from .agents/skills. When an active protected-path list is
#          staged at <workspace>/protected-paths.json, a regular skills
#          directory is read only if an entry of that list covers it (a
#          directory outside the list needs no human approval, so it is not
#          trusted); with a missing or unknown list every changed file is
#          treated as protected and the directory is read; with a disabled
#          list (enforcement turned off, no human approval) it is not read.
#          Either skills directory may itself be a
#          tracked symlink to a directory inside the repository (for example
#          `.claude/skills -> ../.agents/skills`); it is followed, once, to
#          its target in the same commit, but only when every file under the
#          target starts with an active protected-path prefix from
#          <workspace>/protected-paths.json (a file that is missing or not
#          active covers nothing), so a change under the target needs human
#          approval. Skipped: names of skills staged
#          beside this skill (the harness skills, already loaded; these names
#          are reserved), every other symlink, nested skills, and SKILL.md
#          files with no frontmatter `description`.
#          `description` is the frontmatter value, folded to one line and cut
#          to 1024 characters. Only the frontmatter is read.
#   stage  Reads the selection file the caller wrote:
#            {"rev": "<sha>", "personas": {"<persona>": ["<skill>", ...]}}
#          and copies every regular file under each skill's directory, as
#          committed at `rev`, into <workspace>/repo-skills/<persona>/<skill>/.
#          `rev` must be the commit `list` reported (the base checkout's HEAD);
#          any other revision fails. Each <persona> must have a staged
#          sub-agents/<persona>.md, and each skill must be one `list` reports.
#          The whole selection is validated before anything is written, and
#          the staged tree replaces <workspace>/repo-skills/ in one swap: a
#          call never keeps skills an earlier call staged.
#          Duplicate persona/skill pairs are staged once. Only personas whose
#          sub-agents/<persona>.md has `role: dimension` may be selected.
#          Prints the staged SKILL.md paths, one per line.
#
#   Runtime invocation:
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/repo-skills.sh" list
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME. The script resolves its siblings from its own location.
#
# Exit codes: 0 success; 2 usage or environment error (missing git or jq,
# no base checkout, unreadable selection); 3 invalid selection (wrong
# revision, unknown skill or persona); 4 the checkout is not the PR's base
# branch (only with --base-branch). On failure stage writes nothing under
# repo-skills/.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILLS_ROOT="$(cd "${SKILL_DIR}/.." && pwd)"
NAME_RE='^[a-z0-9][a-z0-9-]{0,63}$'

_die() {
  local code="$1"
  shift
  printf 'repo-skills: %s\n' "$*" | tr -d '\r' >&2
  exit "${code}"
}

# Folded frontmatter description from a SKILL.md on stdin; empty when absent.
_description() {
  # Never `exit` early: the writer (git show) must be read to the end, or it
  # dies on SIGPIPE and pipefail fails the caller on a large SKILL.md.
  awk '
    done { next }
    NR == 1 {
      sub(/^\357\273\277/, "")  # UTF-8 BOM before the opening ---
      if ($0 !~ /^---[[:space:]]*$/) { done = 1; desc = ""; quote = "" }
      next
    }
    /^---[[:space:]]*$/ { done = 1; next }
    in_desc {
      if ($0 ~ /^[[:space:]]+[^[:space:]]/ || $0 ~ /^[[:space:]]*$/) {
        line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
        if (line != "") desc = (desc == "" ? line : desc " " line)
        next
      }
      in_desc = 0
    }
    /^description:/ {
      value = $0; sub(/^description:[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value)
      # Any value may continue on following indented lines: a block scalar,
      # a plain or quoted scalar wrapped over several lines, or a value that
      # starts on the next line.
      in_desc = 1
      if (value ~ /^["'\'']/) {
        quote = substr(value, 1, 1)
      } else {
        # An unquoted value ends at a trailing " #comment"; a block scalar
        # header may carry an indentation indicator (>2, |2-) and a comment.
        if (value ~ /^#/) value = ""
        sub(/[[:space:]]+#.*$/, "", value)
        if (value ~ /^[>|]([0-9][-+]?|[-+][0-9]?)?$/) value = ""
      }
      desc = value
    }
    END {
      if (quote != "") {
        # A comment may follow the closing quote.
        re = quote "[[:space:]]+#.*$"
        if (desc ~ re) sub(re, quote, desc)
        if (length(desc) >= 2 && substr(desc, length(desc), 1) == quote) {
          desc = substr(desc, 2, length(desc) - 2)
          if (quote == "\"") gsub(/\\"/, "\"", desc)
          else gsub(quote quote, quote, desc)
        }
      }
      printf "%s", desc
    }
  '
}

# True when the sub-agent file's frontmatter says `role: dimension`; only
# dimension personas read staged repository skills.
_is_dimension() {
  awk '
    NR == 1 { if ($0 !~ /^---[[:space:]]*$/) exit; next }
    /^---[[:space:]]*$/ { exit }
    /^role:/ {
      # Read the scalar the way the YAML persona loader does: drop an inline
      # comment and surrounding whitespace, then one pair of matching quotes.
      value = $0
      sub(/^role:[[:space:]]*/, "", value)
      sub(/[[:space:]]+#.*$/, "", value)
      sub(/[[:space:]]+$/, "", value)
      q = sprintf("%c", 39)
      if (length(value) >= 2) {
        first = substr(value, 1, 1)
        if ((first == "\"" || first == q) && substr(value, length(value), 1) == first) {
          value = substr(value, 2, length(value) - 2)
        }
      }
      if (value == "dimension") found = 1
    }
    END { exit !found }
  ' "$1"
}

_resolve_repo() {
  command -v git >/dev/null 2>&1 || _die 2 "git not found"
  command -v jq >/dev/null 2>&1 || _die 2 "jq not found"
  test -n "${REPO}" || REPO="${WORKSPACE}/target-repo"
  git -C "${REPO}" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || _die 2 "no base checkout at ${REPO}"
  REV="$(git -C "${REPO}" rev-parse --verify --quiet 'HEAD^{commit}')" \
    || _die 2 "base checkout has no HEAD commit"
  if test -n "${BASE_BRANCH}"; then
    local have
    have="$(git -C "${REPO}" symbolic-ref --short --quiet HEAD 2>/dev/null || true)"
    test "${have}" = "${BASE_BRANCH}" \
      || test "$(git -C "${REPO}" rev-parse --verify --quiet "refs/remotes/origin/${BASE_BRANCH}^{commit}" 2>/dev/null || true)" = "${REV}" \
      || _die 4 "base checkout is not the PR base branch ${BASE_BRANCH}; repository skills are not loaded"
  fi
}

# Lexically resolve symlink target $2 against directory $1 inside the
# repository; prints the normalized path. Fails for an absolute target, one
# that escapes the repository, or one that resolves to the repository root.
_resolve_link() {
  local -a parts=() stack=()
  local part
  case "$2" in /* | "") return 1 ;; esac
  IFS=/ read -ra parts <<<"$1/$2"
  for part in "${parts[@]}"; do
    case "${part}" in
      "" | .) ;;
      ..)
        test "${#stack[@]}" -gt 0 || return 1
        stack=("${stack[@]:0:${#stack[@]}-1}")
        ;;
      *) stack+=("${part}") ;;
    esac
  done
  test "${#stack[@]}" -gt 0 || return 1
  local IFS=/
  printf '%s' "${stack[*]}"
}

# True when every file under directory $1 matches an active protected-path
# prefix, using the check post-review.sh enforces with (the file path starts
# with the entry). The list is the one pre-review staged at
# <workspace>/protected-paths.json; a missing or unparseable file, or any status
# other than "active", covers nothing (fail closed).
_protected_covers() {
  local file="${WORKSPACE}/protected-paths.json" entry
  test -r "${file}" || return 1
  jq -e '.status == "active" and (.paths | type == "array" and length > 0 and all(.[]; type == "string"))' \
    "${file}" >/dev/null 2>&1 || return 1
  while IFS= read -r entry; do
    test -n "${entry}" || continue
    [[ "$1/" == "${entry}"* ]] && return 0
  done < <(jq -r '.paths[]' "${file}")
  return 1
}

# True when an active protected-path list is staged: the only state in which
# the list selects which changed files need human approval. A missing,
# unknown or invalid list makes the review treat every changed file as
# protected, and a disabled one is the operator's opt-out of enforcement.
_protected_list_active() {
  local file="${WORKSPACE}/protected-paths.json"
  test -r "${file}" || return 1
  jq -e '.status == "active" and (.paths | type == "array" and length > 0 and all(.[]; type == "string"))' \
    "${file}" >/dev/null 2>&1
}

# True when the staged protected-path list says enforcement is disabled: no
# changed file needs human approval, so a repository skill change would load
# as trusted review instructions without one.
_protected_disabled() {
  local file="${WORKSPACE}/protected-paths.json"
  test -r "${file}" || return 1
  jq -e '.status == "disabled"' "${file}" >/dev/null 2>&1
}

# "<root><TAB><dir>" for each skills root at REV: <root> is .agents/skills or
# .claude/skills; <dir> is the directory in the tree to read. A regular root
# is skipped when protection is disabled, or when an active protected-path
# list does not cover it: a change
# under it would not need human approval. A root that is a
# tracked symlink to a directory inside the repository (for example
# `.claude/skills -> ../.agents/skills`) is followed to its target, which
# `git ls-tree -r` would not do, but only when the target is covered by the
# active protected paths: a change under it then needs human approval, as a
# change under the root itself does. Every other symlink is ignored.
_skill_roots() {
  local root meta target real
  for root in .agents/skills .claude/skills; do
    meta="$(git -C "${REPO}" ls-tree --full-tree "${REV}" -- "${root}" | cut -f1)"
    case "${meta}" in
      "040000 tree "*)
        if _protected_disabled; then continue; fi
        if _protected_list_active && ! _protected_covers "${root}"; then continue; fi
        printf '%s\t%s\n' "${root}" "${root}"
        ;;
      "120000 blob "*)
        target="$(git -C "${REPO}" cat-file blob "${meta##* }")" || continue
        real="$(_resolve_link "$(dirname "${root}")" "${target}")" || continue
        _protected_covers "${real}" || continue
        case "$(git -C "${REPO}" ls-tree --full-tree "${REV}" -- "${real}" | cut -f1)" in
          "040000 tree "*) printf '%s\t%s\n' "${root}" "${real}" ;;
        esac
        ;;
    esac
  done
}

# "<name><TAB><path>" for every candidate skill at REV, first directory wins.
_candidates() {
  local root dir meta path name
  while IFS=$'\t' read -r root dir; do
    git -C "${REPO}" ls-tree -r --full-tree "${REV}" -- "${dir}/" \
      | while IFS=$'\t' read -r meta path; do
          case "${meta}" in 100644\ blob\ * | 100755\ blob\ *) ;; *) continue ;; esac
          [[ "${path}" == "${dir}"/*/SKILL.md ]] || continue
          name="${path#"${dir}"/}"
          name="${name%/SKILL.md}"
          [[ "${name}" =~ ${NAME_RE} ]] || continue
          test ! -f "${SKILLS_ROOT}/${name}/SKILL.md" || continue
          printf '%s\t%s\n' "${name}" "${path}"
        done
  done < <(_skill_roots) \
    | awk -F '\t' '!seen[$1]++'
}

_list() {
  _resolve_repo
  local name path desc
  # One JSON line per skill, slurped by jq on stdin: a large catalog never
  # reaches a command line.
  while IFS=$'\t' read -r name path; do
    desc="$(git -C "${REPO}" show "${REV}:${path}" | _description)"
    test -n "${desc}" || continue
    jq -nc --arg n "${name}" --arg p "${path}" --arg d "${desc:0:1024}" \
      '{name: $n, path: $p, description: $d}'
  done < <(_candidates) | jq -s --arg rev "${REV}" '{rev: $rev, skills: .}'
}

_stage() {
  _resolve_repo
  test -n "${SELECTION}" || _die 2 "--selection is required"
  if test ! -f "${SELECTION}" || test ! -r "${SELECTION}"; then
    _die 2 "selection not readable: ${SELECTION}"
  fi
  jq -e '(.rev | type == "string")
    and (.personas | type == "object")
    and ([.personas[] | (type == "array" and length > 0 and all(.[]; type == "string"))] | all)' \
    "${SELECTION}" >/dev/null 2>&1 \
    || _die 2 "selection must be {\"rev\": string, \"personas\": {persona: [skill, ...]}}"
  local want_rev
  want_rev="$(jq -r '.rev' "${SELECTION}")"
  test "${want_rev}" = "${REV}" \
    || _die 3 "selection rev is not the base checkout's HEAD (${REV}); repository skills load only from it"

  local candidates pairs persona name path
  candidates="$(_candidates)"
  pairs="$(jq -r '.personas | to_entries[] | .key as $p | (.value | unique)[] | [$p, .] | @tsv' "${SELECTION}")"
  test -n "${pairs}" || _die 2 "selection names no skills"
  local entries=()
  while IFS=$'\t' read -r persona name; do
    if ! [[ "${persona}" =~ ${NAME_RE} ]] || test ! -f "${SKILL_DIR}/sub-agents/${persona}.md"; then
      _die 3 "unknown persona: ${persona}"
    fi
    _is_dimension "${SKILL_DIR}/sub-agents/${persona}.md" \
      || _die 3 "persona does not apply repository skills (role is not dimension): ${persona}"
    path="$(awk -F '\t' -v n="${name}" '$1 == n { print $2 }' <<<"${candidates}")"
    test -n "${path}" || _die 3 "not a repository skill at ${REV}: ${name}"
    entries+=("${persona}"$'\t'"${name}"$'\t'"${path%/SKILL.md}")
  done <<<"${pairs}"

  # Build the whole tree beside repo-skills/ and swap it in at the end, so a
  # failure leaves any earlier staging untouched and a call never keeps
  # skills an earlier call staged.
  mkdir -p "${WORKSPACE}"
  STAGE_TMP="$(mktemp -d "${WORKSPACE}/.repo-skills-stage.XXXXXX")"
  trap 'rm -rf "${STAGE_TMP}"' EXIT
  local entry rest dir meta file rel
  for entry in "${entries[@]}"; do
    persona="${entry%%$'\t'*}"
    rest="${entry#*$'\t'}"
    name="${rest%%$'\t'*}"
    dir="${rest#*$'\t'}"
    mkdir -p "${STAGE_TMP}/${persona}/${name}"
    while IFS=$'\t' read -r -d '' meta file; do
      case "${meta}" in 100644\ blob\ * | 100755\ blob\ *) ;; *) continue ;; esac
      rel="${file#"${dir}"/}"
      mkdir -p "${STAGE_TMP}/${persona}/${name}/$(dirname "${rel}")"
      git -C "${REPO}" show "${REV}:${file}" >"${STAGE_TMP}/${persona}/${name}/${rel}"
    done < <(git -C "${REPO}" ls-tree -r -z --full-tree "${REV}" -- "${dir}/")
  done
  chmod 755 "${STAGE_TMP}"
  rm -rf "${WORKSPACE:?}/repo-skills"
  mv "${STAGE_TMP}" "${WORKSPACE}/repo-skills"
  for entry in "${entries[@]}"; do
    persona="${entry%%$'\t'*}"
    rest="${entry#*$'\t'}"
    name="${rest%%$'\t'*}"
    printf '%s\n' "${WORKSPACE}/repo-skills/${persona}/${name}/SKILL.md"
  done
}

CMD="${1:-}"
test "$#" -eq 0 || shift
REPO=""
BASE_BRANCH=""
WORKSPACE="${COMPOSE_STAGING_ROOT:-/sandbox/workspace}"
SELECTION=""
while test "$#" -gt 0; do
  case "$1" in
    --repo | --workspace | --selection | --base-branch)
      test "$#" -ge 2 || _die 2 "$1 needs a value"
      case "$1" in
        --repo) REPO="$2" ;;
        --base-branch) BASE_BRANCH="$2" ;;
        --workspace) WORKSPACE="$2" ;;
        --selection) SELECTION="$2" ;;
      esac
      shift 2
      ;;
    *) _die 2 "unknown argument: $1" ;;
  esac
done

case "${CMD}" in
  list) _list ;;
  stage) _stage ;;
  *) _die 2 "usage: repo-skills.sh list|stage [flags]" ;;
esac
