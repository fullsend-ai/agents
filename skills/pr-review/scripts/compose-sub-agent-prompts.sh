#!/usr/bin/env bash
# Builds one prompt file per step 4 sub-agent so the pr-review orchestrator
# passes a short pointer in each dispatch instead of retyping the persona,
# meta-prompt and linked-skill text for every specialist.
#
# Usage:
#   PR_NUMBER=<n> REPO_FULL_NAME=<owner/repo> \
#     bash compose-sub-agent-prompts.sh <name>=<roster path> ...
# <roster path> is the persona file's path relative to the pr-review skill.
#
# Inputs the orchestrator writes first, in /sandbox/workspace/sub-agent-prompts/:
#   <name>.context.md  the step 4 Part 4 context package (risk-assessment:
#                      its step 3c-2 Part 3 context)
#   <name>.scope.md    optional: the step 3e scope_constraint, when not "none"
# Output: <name>.md in the same directory, one "WROTE: <path>" line each.
# Dimension files hold step 4 Parts 0-5 in order; risk-assessment holds
# step 3c-2 Parts 1-3. Any error prints "FAILURE: ..." and exits non-zero.
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D=/sandbox/workspace/sub-agent-prompts

fail() {
  echo "FAILURE: $*" >&2
  exit 1
}

# body FILE: everything after a leading YAML frontmatter block.
body() {
  awk 'NR == 1 && $0 == "---" { fm = 1; next } fm && $0 == "---" { fm = 0; next } !fm' "$1"
}

# linked_skill NAME: the step 4 skill-loading table, relative to the skill.
linked_skill() {
  case "$1" in
    docs-currency) echo ../docs-review/SKILL.md ;;
    risk-assessment) echo ../pr-risk-assessment/SKILL.md ;;
  esac
}

[[ "${PR_NUMBER:-}" =~ ^[0-9]+$ ]] || fail "PR_NUMBER must be the PR number"
[[ "${REPO_FULL_NAME:-}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]] \
  || fail "REPO_FULL_NAME must be owner/repo"
test "$#" -gt 0 || fail "no sub-agents given"
test -d "$D" || fail "$D does not exist; write the context files first"

META="$(cat "${SKILL_DIR}/meta-prompt.md")" || fail "cannot read meta-prompt.md"
META="${META//\{number\}/${PR_NUMBER}}"
META="${META//\{owner\}\/\{repo\}/${REPO_FULL_NAME}}"

for spec in "$@"; do
  name="${spec%%=*}"
  path="${spec#*=}"
  [[ "$spec" == *=* && "$name" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] \
    || fail "bad argument '$spec' (want <name>=<roster path>)"
  case "$name" in
    security-triage | challenger) fail "$name is not dispatched in step 4" ;;
  esac
  case "$path" in
    "" | /* | *..*) fail "$name: roster path must be relative to the skill" ;;
  esac
  persona="${SKILL_DIR}/${path}"
  ctx="${D}/${name}.context.md"
  scope="${D}/${name}.scope.md"
  out="${D}/${name}.md"
  test -s "$persona" || fail "$name: persona file $path not found"
  test -s "$ctx" || fail "$name: context file $ctx is missing or empty"
  definition="$(body "$persona")"
  test -n "$definition" || fail "$name: persona file $path has no body"
  skill=""
  linked="$(linked_skill "$name")"
  if test -n "$linked"; then
    test -s "${SKILL_DIR}/${linked}" || fail "$name: linked skill $linked not found"
    skill="$(body "${SKILL_DIR}/${linked}")"
  fi
  constraint=""
  if test -f "$scope"; then
    constraint="$(cat "$scope")"
    test "$(printf '%s' "$constraint" | tr -d '[:space:]"')" = none && constraint=""
  fi

  {
    if test "$name" != risk-assessment && test -n "$(printf '%s' "$constraint" | tr -d '[:space:]')"; then
      printf '## Scope constraint (HARD LIMIT — set by orchestrator)\n\n%s\n\n' "$constraint"
    fi
    printf '%s\n\n' "$definition"
    test "$name" = risk-assessment || printf '%s\n\n' "$META"
    test -z "$skill" || printf '%s\n\n' "$skill"
    cat "$ctx"
    test "$name" = risk-assessment || printf '\nREVIEW_SUB_AGENT_TRUE\n'
  } > "${out}.tmp" || fail "$name: cannot write $out"
  mv "${out}.tmp" "$out" || fail "$name: cannot write $out"
  echo "WROTE: $out"
done
