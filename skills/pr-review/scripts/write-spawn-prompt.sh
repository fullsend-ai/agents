#!/usr/bin/env bash
# write-spawn-prompt.sh — Write one pr-review sub-agent's spawn prompt to a file.
#
# The orchestrator runs this instead of retyping the sub-agent definition,
# meta-prompt and linked skill into every spawn call, then starts the
# sub-agent with a short request that names the file (SKILL.md step 4).
#
# Usage (Claude Code; on pi or Codex replace CLAUDE_CONFIG_DIR with
# PI_CODING_AGENT_DIR or CODEX_HOME):
#   bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/write-spawn-prompt.sh" \
#     --out FILE --agent PATH [--scope TEXT] [--meta-prompt] [--skill PATH] \
#     --context FILE [--context FILE ...] [--guard]
#
# The parts are written in this order, whatever the order of the options:
#   --scope TEXT    "## Scope constraint (HARD LIMIT — set by orchestrator)",
#                   then TEXT
#   --agent PATH    the sub-agent definition, frontmatter removed
#   --meta-prompt   meta-prompt.md, "PR #{number} in {owner}/{repo}" filled
#                   in from PR_NUMBER and REPO_FULL_NAME
#   --skill PATH    the linked skill, frontmatter removed
#   --context FILE  each file the orchestrator wrote, verbatim, in the order
#                   given
#   --guard         the REVIEW_SUB_AGENT_TRUE dispatch guard flag
#
# Relative --agent and --skill paths resolve against the pr-review skill
# directory (the roster `path`, the skill-loading table); --out and
# --context resolve against the working directory.
#
# Prints one line, the path and size written; never prints the prompt.
# Exits 1 without writing --out on bad usage or a missing or empty input.

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD_FLAG="REVIEW_SUB_AGENT_TRUE"

die() {
  echo "write-spawn-prompt: $*" >&2
  exit 1
}

# skill_path PATH: PATH, resolved against the skill directory when relative.
skill_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "${SKILL_DIR}/$1" ;;
  esac
}

# readable NAME FILE: fail unless FILE is a non-empty regular file.
readable() {
  test -f "$2" || die "$1 not found: $2"
  test -s "$2" || die "$1 is empty: $2"
}

# body FILE: FILE without a leading YAML frontmatter block.
body() {
  awk 'NR == 1 && $0 == "---" { fm = 1; next } fm && $0 == "---" { fm = 0; next } !fm' "$1"
}

out="" agent="" scope="" meta=0 skill="" guard=0
contexts=()
while test "$#" -gt 0; do
  case "$1" in
    --out | --agent | --scope | --skill | --context)
      test "$#" -ge 2 || die "$1 needs a value"
      case "$1" in
        --out) out="$2" ;;
        --agent) agent="$2" ;;
        --scope) scope="$2" ;;
        --skill) skill="$2" ;;
        --context) contexts+=("$2") ;;
      esac
      shift 2
      ;;
    --meta-prompt) meta=1; shift ;;
    --guard) guard=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done

test -n "${out}" || die "--out is required"
test -n "${agent}" || die "--agent is required"
test "${#contexts[@]}" -gt 0 || die "--context is required"

agent="$(skill_path "${agent}")"
readable "sub-agent definition" "${agent}"
agent_body="$(body "${agent}")"
test -n "${agent_body//[[:space:]]/}" || die "sub-agent definition has no body: ${agent}"

meta_body=""
if test "${meta}" -eq 1; then
  test -n "${PR_NUMBER:-}" || die "--meta-prompt needs PR_NUMBER"
  test -n "${REPO_FULL_NAME:-}" || die "--meta-prompt needs REPO_FULL_NAME"
  readable "meta-prompt" "${SKILL_DIR}/meta-prompt.md"
  meta_body="$(cat "${SKILL_DIR}/meta-prompt.md")"
  case "${meta_body}" in
    *"PR #{number} in {owner}/{repo}"*) ;;
    *) die "meta-prompt.md has no 'PR #{number} in {owner}/{repo}' template" ;;
  esac
  meta_body="${meta_body//"{number}"/"${PR_NUMBER}"}"
  meta_body="${meta_body//"{owner}/{repo}"/"${REPO_FULL_NAME}"}"
fi

skill_body=""
if test -n "${skill}"; then
  skill="$(skill_path "${skill}")"
  readable "linked skill" "${skill}"
  skill_body="$(body "${skill}")"
  test -n "${skill_body//[[:space:]]/}" || die "linked skill has no body: ${skill}"
fi

for context in "${contexts[@]}"; do
  readable "context" "${context}"
done

out_dir="$(dirname "${out}")"
mkdir -p "${out_dir}"
tmp="$(mktemp "${out_dir}/.spawn-prompt.XXXXXX")"
trap 'rm -f "${tmp}"' EXIT

# part TEXT: TEXT, then one blank line before the next part.
part() {
  printf '%s\n\n' "$1" >> "${tmp}"
}

if test -n "${scope}"; then
  part "## Scope constraint (HARD LIMIT — set by orchestrator)"
  part "${scope}"
fi
part "${agent_body}"
if test "${meta}" -eq 1; then
  part "${meta_body}"
fi
if test -n "${skill}"; then
  part "${skill_body}"
fi
for context in "${contexts[@]}"; do
  part "$(cat "${context}")"
done
if test "${guard}" -eq 1; then
  part "${GUARD_FLAG}"
fi

mv "${tmp}" "${out}"
trap - EXIT
echo "WROTE ${out} ($(wc -c < "${out}" | tr -d ' ') bytes)"
