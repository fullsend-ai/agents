#!/usr/bin/env bash
# pr-review-repo-skills-test.sh — Tests for skills/pr-review/scripts/repo-skills.sh
# (pr-review step 3g): repository review skills are listed and staged only from
# the base checkout's HEAD commit, never from the working tree or the PR head.
#
# Run from the repo root:
#   bash scripts/pr-review-repo-skills-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TOOL="${REPO_ROOT}/skills/pr-review/scripts/repo-skills.sh"
FAILURES=0

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1"
  [[ $# -lt 3 ]] || { echo "  expected: $2"; echo "  actual:   $3"; }
  FAILURES=$((FAILURES + 1))
}
check() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "$2" "$3"; fi
}

# The active protected-path list pre-review stages at
# <workspace>/protected-paths.json. A regular skills directory is read only when
# that list covers it, so every workspace that lists skills stages one.
protected_ws() {
  mkdir -p "$1"
  printf '%s' "$2" > "$1/protected-paths.json"
}
DEFAULT_PROTECTED='{"status":"active","paths":[".agents/",".claude/","skills/"]}'

WS="${TMP}/ws"
REPO="${WS}/target-repo"
mkdir -p "${REPO}"
protected_ws "${WS}" "${DEFAULT_PROTECTED}"
git -C "${REPO}" init -q -b main
git -C "${REPO}" config user.email test@example.com
git -C "${REPO}" config user.name test

skill() {
  mkdir -p "${REPO}/$(dirname "$1")"
  printf '%s' "$2" > "${REPO}/$1"
}

skill .agents/skills/sql-review/SKILL.md $'---\nname: sql-review\ndescription: >-\n  Reviews SQL migrations\n  for reversibility.\n---\n\nBase rule.\n'
skill .agents/skills/sql-review/references/rules.md $'Base reference.\n'
skill .agents/skills/release-notes/SKILL.md $'---\nname: release-notes\ndescription: "Drafts release notes."\n---\nBody.\n'
# Description shapes beyond single-line and block scalars: the value starting on
# the next indented line, a plain scalar folded over several lines, and a
# double-quoted scalar wrapped over several lines.
skill .agents/skills/next-line/SKILL.md $'---\nname: next-line\ndescription:\n  Reviews API changes\n  for compatibility.\nlicense: MIT\n---\nBody.\n'
skill .agents/skills/folded-plain/SKILL.md $'---\nname: folded-plain\ndescription: Reviews cache\n  invalidation logic\n  in this repository.\n---\nBody.\n'
skill .agents/skills/quoted-wrapped/SKILL.md $'---\nname: quoted-wrapped\ndescription: "Reviews queue handlers\n  for retry safety."\n---\nBody.\n'
# A harness skill name (staged beside pr-review) is already loaded: skipped.
skill .agents/skills/code-review/SKILL.md $'---\nname: code-review\ndescription: Override.\n---\n'
# Invalid name, nested skill, and missing description: skipped.
skill .agents/skills/Bad_Name/SKILL.md $'---\ndescription: Bad name.\n---\n'
skill .agents/skills/group/nested/SKILL.md $'---\ndescription: Nested.\n---\n'
skill .agents/skills/nodesc/SKILL.md $'---\nname: nodesc\n---\nBody.\n'
# Same name in .claude/skills: .agents/skills wins.
skill .claude/skills/sql-review/SKILL.md $'---\ndescription: Claude copy.\n---\n'
ln -s ../.agents/skills/release-notes "${REPO}/.claude/skills/linked"
git -C "${REPO}" add -A
git -C "${REPO}" commit -qm base
REV="$(git -C "${REPO}" rev-parse HEAD)"

# PR-head stand-ins: an uncommitted edit to the relevant skill, a skill only in
# the working tree, and a PR-head copy under pr-head/. None may be read.
printf 'PR HEAD MARKER\n' >> "${REPO}/.agents/skills/sql-review/SKILL.md"
skill .agents/skills/head-only/SKILL.md $'---\ndescription: Added on the PR head.\n---\n'
mkdir -p "${WS}/pr-head/.agents/skills/pr-only"
printf -- $'---\ndescription: PR head.\n---\n' > "${WS}/pr-head/.agents/skills/pr-only/SKILL.md"

list_out="$(bash "${TOOL}" list --workspace "${WS}")"
check "list-rev" "${REV}" "$(jq -r '.rev' <<< "${list_out}")"
check "list-names" '["folded-plain","next-line","quoted-wrapped","release-notes","sql-review"]' \
  "$(jq -c '[.skills[].name]' <<< "${list_out}")"
check "list-next-line-description" "Reviews API changes for compatibility." \
  "$(jq -r '.skills[] | select(.name == "next-line") | .description' <<< "${list_out}")"
check "list-folded-plain-description" "Reviews cache invalidation logic in this repository." \
  "$(jq -r '.skills[] | select(.name == "folded-plain") | .description' <<< "${list_out}")"
check "list-wrapped-quoted-description" "Reviews queue handlers for retry safety." \
  "$(jq -r '.skills[] | select(.name == "quoted-wrapped") | .description' <<< "${list_out}")"
check "list-folded-description" "Reviews SQL migrations for reversibility." \
  "$(jq -r '.skills[] | select(.name == "sql-review") | .description' <<< "${list_out}")"
check "list-agents-dir-wins" ".agents/skills/sql-review/SKILL.md" \
  "$(jq -r '.skills[] | select(.name == "sql-review") | .path' <<< "${list_out}")"
check "list-quoted-description" "Drafts release notes." \
  "$(jq -r '.skills[] | select(.name == "release-notes") | .description' <<< "${list_out}")"

# Write a selection file: selection <file> <rev> <personas JSON object>.
selection() {
  jq -n --arg rev "$2" --argjson personas "$3" '{rev: $rev, personas: $personas}' > "$1"
}

selection "${TMP}/sel.json" "${REV}" '{"correctness": ["sql-review"]}'
staged="$(bash "${TOOL}" stage --workspace "${WS}" --selection "${TMP}/sel.json")"
check "stage-prints-path" "${WS}/repo-skills/correctness/sql-review/SKILL.md" "${staged}"
check "stage-base-content" "$(git -C "${REPO}" show "${REV}:.agents/skills/sql-review/SKILL.md")" \
  "$(cat "${WS}/repo-skills/correctness/sql-review/SKILL.md")"
if grep -q 'PR HEAD MARKER' "${WS}/repo-skills/correctness/sql-review/SKILL.md"; then
  fail "stage-ignores-working-tree-edit"
else
  pass "stage-ignores-working-tree-edit"
fi
check "stage-copies-references" "Base reference." \
  "$(cat "${WS}/repo-skills/correctness/sql-review/references/rules.md")"
check "stage-no-leftover-temp" "" "$(find "${WS}" -maxdepth 1 -name '.repo-skills-stage.*')"

expect_exit() {
  local name="$1" want="$2"
  shift 2
  local got=0
  bash "${TOOL}" "$@" >/dev/null 2>&1 || got=$?
  check "${name}" "${want}" "${got}"
}

stage_case() {
  local name="$1" want="$2" rev="$3" personas="$4"
  selection "${TMP}/${name}.json" "${rev}" "${personas}"
  expect_exit "${name}" "${want}" stage --workspace "${WS}" --selection "${TMP}/${name}.json"
}

other_rev="$(printf '%040d' 0)"
stage_case "stage-rejects-other-rev" 3 "${other_rev}" '{"security": ["sql-review"]}'
stage_case "stage-rejects-unknown-persona" 3 "${REV}" '{"nope": ["sql-review"]}'
stage_case "stage-rejects-harness-skill" 3 "${REV}" '{"security": ["code-review"]}'
stage_case "stage-rejects-head-only-skill" 3 "${REV}" '{"security": ["head-only"]}'
stage_case "stage-rejects-pr-head-skill" 3 "${REV}" '{"security": ["pr-only"]}'
# One bad entry fails the whole selection before anything is written.
stage_case "stage-rejects-partly-bad-selection" 3 "${REV}" '{"security": ["release-notes", "pr-only"]}'
stage_case "stage-rejects-empty-skill-list" 2 "${REV}" '{"security": []}'
expect_exit "stage-requires-selection" 2 stage --workspace "${WS}"
expect_exit "unknown-command" 2 nope
check "stage-failure-writes-nothing" "" "$(ls -A "${WS}/repo-skills/security" 2>/dev/null || true)"

selection "${TMP}/multi.json" "${REV}" '{"security": ["sql-review"], "docs-currency": ["release-notes"]}'
check "stage-multiple-personas" \
  "${WS}/repo-skills/security/sql-review/SKILL.md ${WS}/repo-skills/docs-currency/release-notes/SKILL.md" \
  "$(bash "${TOOL}" stage --workspace "${WS}" --selection "${TMP}/multi.json" | tr '\n' ' ' | sed 's/ $//')"

# A persona that is not a dimension never applies skills.
stage_case "stage-rejects-non-dimension-persona" 3 "${REV}" '{"challenger": ["sql-review"]}'

# The role is read as a YAML scalar: quotes and an inline comment are accepted
# (the persona loader and composer accept them); other values are not. Run a
# copy of the skill so custom personas can be added beside the real ones.
COPY_ROOT="${TMP}/copy/skills"
mkdir -p "${COPY_ROOT}"
cp -R "${REPO_ROOT}/skills/pr-review" "${COPY_ROOT}/pr-review"
COPY_TOOL="${COPY_ROOT}/pr-review/scripts/repo-skills.sh"
persona() {
  printf -- '---\nname: %s\n%s\n---\nBody.\n' "$1" "$2" > "${COPY_ROOT}/pr-review/sub-agents/$1.md"
}
persona role-quoted 'role: "dimension"'
persona role-single-quoted "role: 'dimension'"
persona role-comment 'role: dimension # review pass'
persona role-quoted-comment 'role: "dimension"   # review pass'
persona role-trailing-space 'role: dimension   '
persona role-other 'role: "synthesis"'
persona role-quote-mismatch 'role: "dimension'
persona role-in-comment 'role: # dimension'
persona role-suffix 'role: dimension-extra'
protected_ws "${TMP}/copyws" "${DEFAULT_PROTECTED}"
for p in role-quoted role-single-quoted role-comment role-quoted-comment role-trailing-space; do
  selection "${TMP}/${p}.json" "${REV}" "$(jq -nc --arg p "${p}" '{($p): ["sql-review"]}')"
  got=0
  bash "${COPY_TOOL}" stage --workspace "${TMP}/copyws" --repo "${REPO}" --selection "${TMP}/${p}.json" >/dev/null 2>&1 || got=$?
  check "stage-accepts-${p}" 0 "${got}"
done
for p in role-other role-quote-mismatch role-in-comment role-suffix; do
  selection "${TMP}/${p}.json" "${REV}" "$(jq -nc --arg p "${p}" '{($p): ["sql-review"]}')"
  got=0
  bash "${COPY_TOOL}" stage --workspace "${TMP}/copyws" --repo "${REPO}" --selection "${TMP}/${p}.json" >/dev/null 2>&1 || got=$?
  check "stage-rejects-${p}" 3 "${got}"
done

# A duplicate selection is staged once; a failure leaves nothing behind.
rm -rf "${WS}/repo-skills"
stage_case "stage-dedupes-selection" 0 "${REV}" '{"correctness": ["sql-review", "sql-review"]}'
check "stage-dedupes-selection-output" "sql-review" "$(ls "${WS}/repo-skills/correctness")"
rm -rf "${WS}/repo-skills"
stage_case "stage-failure-is-atomic" 3 "${REV}" '{"correctness": ["sql-review"], "challenger": ["sql-review"]}'
check "stage-failure-is-atomic-output" "" "$(ls -A "${WS}/repo-skills" 2>/dev/null || true)"

# A second stage call replaces the first call's tree; a failed call keeps it.
stage_case "stage-replace-first" 0 "${REV}" '{"correctness": ["sql-review"]}'
stage_case "stage-replace-second" 0 "${REV}" '{"security": ["release-notes"]}'
check "stage-replaces-earlier-staging" "security" "$(ls "${WS}/repo-skills")"
stage_case "stage-replace-failure" 3 "${REV}" '{"security": ["nope-skill"]}'
check "stage-failure-keeps-earlier-staging" "security" "$(ls "${WS}/repo-skills")"
check "stage-no-leftover-stage-dir" "" "$(find "${WS}" -maxdepth 1 -name '.repo-skills-stage.*')"

# A skills directory that is a tracked symlink to an in-repository directory is
# followed (git ls-tree -r does not recurse through it); other targets are not.
mkrepo() {
  local dir="$1"
  mkdir -p "${dir}"
  git -C "${dir}" init -q -b main
  git -C "${dir}" config user.email test@example.com
  git -C "${dir}" config user.name test
}
commit_all() {
  git -C "$1" add -A
  git -C "$1" commit -qm base
}
skill_in() {
  mkdir -p "$1/$(dirname "$2")"
  printf '%s' "$3" > "$1/$2"
}
#
# A followed target must be covered by the active protected paths (the list
# pre-review stages at <workspace>/protected-paths.json), so a change under it
# needs human approval. Otherwise a PR could change only the target's files
# and have them load as trusted review instructions after the merge.
SYM="${TMP}/sym/target-repo"
mkrepo "${SYM}"
skill_in "${SYM}" .agents/skills/linked-review/SKILL.md $'---\ndescription: Reviews linked things.\n---\n'
mkdir -p "${SYM}/.claude"
ln -s ../.agents/skills "${SYM}/.claude/skills"
commit_all "${SYM}"
protected_ws "${TMP}/symws" "${DEFAULT_PROTECTED}"
check "list-follows-claude-symlink" '["linked-review"]' \
  "$(bash "${TOOL}" list --repo "${SYM}" --workspace "${TMP}/symws" | jq -c '[.skills[].name]')"

SYM2="${TMP}/sym2/target-repo"
mkrepo "${SYM2}"
skill_in "${SYM2}" tools/skills/swapped/SKILL.md $'---\ndescription: Reviews swapped things.\n---\n'
skill_in "${SYM2}" tools/skills/swapped/references/rules.md $'Linked reference.\n'
mkdir -p "${SYM2}/.agents"
ln -s ../tools/skills "${SYM2}/.agents/skills"
commit_all "${SYM2}"
SYM2_REV="$(git -C "${SYM2}" rev-parse HEAD)"
selection "${TMP}/sym2.json" "${SYM2_REV}" '{"correctness": ["swapped"]}'

# The target tools/skills is not protected by default: a change only under it
# would not need human approval, so the link is not followed (list or stage).
protected_ws "${TMP}/sym2ws" "${DEFAULT_PROTECTED}"
check "list-ignores-unprotected-symlink-target" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2ws" | jq -c '.skills')"
expect_exit "stage-rejects-unprotected-symlink-target" 3 \
  stage --repo "${SYM2}" --workspace "${TMP}/sym2ws" --selection "${TMP}/sym2.json"
# No protected-paths list, a disabled or invalid one, or a prefix that covers
# only part of the target: nothing is covered, so the link is not followed.
check "list-ignores-symlink-without-protected-list" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2none" | jq -c '.skills')"
protected_ws "${TMP}/sym2off" '{"status":"disabled","paths":[]}'
check "list-ignores-symlink-when-protection-disabled" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2off" | jq -c '.skills')"
protected_ws "${TMP}/sym2bad" 'not json'
check "list-ignores-symlink-with-unparseable-list" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2bad" | jq -c '.skills')"
protected_ws "${TMP}/sym2part" '{"status":"active","paths":["tools/skills/swapped/SKILL.md"]}'
check "list-ignores-symlink-with-partial-prefix" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2part" | jq -c '.skills')"

# Once the target is covered by an active protected path, the link is followed.
protected_ws "${TMP}/sym2ok" '{"status":"active","paths":[".agents/","tools/"]}'
check "list-follows-agents-symlink" '[{"name":"swapped","path":"tools/skills/swapped/SKILL.md"}]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2ok" | jq -c '[.skills[] | {name, path}]')"
bash "${TOOL}" stage --repo "${SYM2}" --workspace "${TMP}/sym2ok" --selection "${TMP}/sym2.json" >/dev/null
check "stage-follows-symlink-references" "Linked reference." \
  "$(cat "${TMP}/sym2ok/repo-skills/correctness/swapped/references/rules.md")"

# The symlink file itself must be covered too, not just its target: a custom
# list that covers the target but not the link would let a PR add or redirect
# the link without human approval. An entry ending in `skills/` protects what
# is under `.agents/skills/` but not the link file `.agents/skills`.
protected_ws "${TMP}/sym2src" '{"status":"active","paths":["tools/"]}'
check "list-ignores-unprotected-symlink-source" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2src" | jq -c '.skills')"
expect_exit "stage-rejects-unprotected-symlink-source" 3 \
  stage --repo "${SYM2}" --workspace "${TMP}/sym2src" --selection "${TMP}/sym2.json"
protected_ws "${TMP}/sym2slash" '{"status":"active","paths":["tools/",".agents/skills/"]}'
check "list-ignores-symlink-source-covered-only-by-trailing-slash-entry" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2slash" | jq -c '.skills')"
expect_exit "stage-rejects-symlink-source-covered-only-by-trailing-slash-entry" 3 \
  stage --repo "${SYM2}" --workspace "${TMP}/sym2slash" --selection "${TMP}/sym2.json"
protected_ws "${TMP}/sym2link" '{"status":"active","paths":["tools/",".agents/skills"]}'
check "list-follows-symlink-covered-by-exact-entry" '["swapped"]' \
  "$(bash "${TOOL}" list --repo "${SYM2}" --workspace "${TMP}/sym2link" | jq -c '[.skills[].name]')"

# A regular skills directory must also be covered by an active list: a custom
# list that omits it means a change there needs no human approval, so it is not
# read (list or stage). Without an active list (missing, malformed or of unknown
# status, below) nothing is covered, so it is not read either.
protected_ws "${TMP}/symwsno" '{"status":"active","paths":["skills/"]}'
check "list-ignores-unprotected-regular-roots" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM}" --workspace "${TMP}/symwsno" | jq -c '.skills')"
check "list-ignores-unprotected-regular-roots-claude" '[]' \
  "$(bash "${TOOL}" list --repo "${REPO}" --workspace "${TMP}/symwsno" | jq -c '.skills')"
selection "${TMP}/regno.json" "${REV}" '{"correctness": ["release-notes"]}'
expect_exit "stage-rejects-unprotected-regular-roots" 3 \
  stage --repo "${REPO}" --workspace "${TMP}/symwsno" --selection "${TMP}/regno.json"
protected_ws "${TMP}/regpart" '{"status":"active","paths":[".agents/"]}'
check "list-reads-covered-regular-root-only" '["folded-plain","next-line","quoted-wrapped","release-notes","sql-review"]' \
  "$(bash "${TOOL}" list --repo "${REPO}" --workspace "${TMP}/regpart" | jq -c '[.skills[].name]')"

# A missing, unreadable, malformed or unknown-status list is not an affirmative
# protection state, so regular roots fail closed there (list and stage).
mkdir -p "${TMP}/regnone"
protected_ws "${TMP}/regempty" ''
protected_ws "${TMP}/regbad" 'not json'
protected_ws "${TMP}/regarray" '[]'
protected_ws "${TMP}/regunknown" '{"status":"unknown","paths":[".agents/",".claude/"]}'
protected_ws "${TMP}/regnostatus" '{"paths":[".agents/",".claude/"]}'
protected_ws "${TMP}/regnopaths" '{"status":"active","paths":[]}'
protected_ws "${TMP}/regbadpaths" '{"status":"active","paths":[".agents/",7]}'
mkdir -p "${TMP}/regdir/protected-paths.json"
for ws in regnone regempty regbad regarray regunknown regnostatus regnopaths regbadpaths regdir; do
  check "list-ignores-regular-roots-with-${ws}-list" '[]' \
    "$(bash "${TOOL}" list --repo "${REPO}" --workspace "${TMP}/${ws}" | jq -c '.skills')"
  check "list-ignores-regular-roots-with-${ws}-list-claude" '[]' \
    "$(bash "${TOOL}" list --repo "${SYM}" --workspace "${TMP}/${ws}" | jq -c '.skills')"
  expect_exit "stage-rejects-regular-roots-with-${ws}-list" 3 \
    stage --repo "${REPO}" --workspace "${TMP}/${ws}" --selection "${TMP}/regno.json"
done

# Disabled protection means no changed file needs human approval, so ordinary
# skills directories are not trusted either (list or stage).
protected_ws "${TMP}/regoff" '{"status":"disabled","paths":[]}'
check "list-ignores-regular-roots-when-protection-disabled" '[]' \
  "$(bash "${TOOL}" list --repo "${REPO}" --workspace "${TMP}/regoff" | jq -c '.skills')"
check "list-ignores-regular-roots-when-protection-disabled-claude" '[]' \
  "$(bash "${TOOL}" list --repo "${SYM}" --workspace "${TMP}/regoff" | jq -c '.skills')"
expect_exit "stage-rejects-regular-roots-when-protection-disabled" 3 \
  stage --repo "${REPO}" --workspace "${TMP}/regoff" --selection "${TMP}/regno.json"

# A symlink that escapes the repository, is absolute, or points at a file is ignored.
SYM3="${TMP}/sym3/target-repo"
mkrepo "${SYM3}"
skill_in "${SYM3}" outside/x/SKILL.md $'---\ndescription: Escapes.\n---\n'
skill_in "${SYM3}" notadir $'file\n'
mkdir -p "${SYM3}/.agents" "${SYM3}/.claude"
ln -s ../../outside "${SYM3}/.agents/skills"
ln -s /etc "${SYM3}/.claude/skills"
commit_all "${SYM3}"
check "list-ignores-escaping-symlinks" '[]' "$(bash "${TOOL}" list --repo "${SYM3}" --workspace "${TMP}/symws" | jq -c '.skills')"
git -C "${SYM3}" rm -q --cached .agents/skills .claude/skills
rm "${SYM3}/.agents/skills" "${SYM3}/.claude/skills"
ln -s ../notadir "${SYM3}/.agents/skills"
git -C "${SYM3}" add -A
git -C "${SYM3}" commit -qm file-target
check "list-ignores-file-symlink" '[]' "$(bash "${TOOL}" list --repo "${SYM3}" --workspace "${TMP}/symws" | jq -c '.skills')"

# More valid YAML description shapes: a block-scalar indentation indicator, a
# trailing comment after quoted and plain values, quote escapes, and a BOM.
YML="${TMP}/yml/target-repo"
mkrepo "${YML}"
skill_in "${YML}" .agents/skills/indent-indicator/SKILL.md $'---\ndescription: >2\n  Reviews indented things.\n---\n'
skill_in "${YML}" .agents/skills/keep-indicator/SKILL.md $'---\ndescription: |2-  # note\n  Reviews kept things.\n---\n'
skill_in "${YML}" .agents/skills/quoted-comment/SKILL.md $'---\ndescription: "Reviews SQL"  # internal\n---\n'
skill_in "${YML}" .agents/skills/plain-comment/SKILL.md $'---\ndescription: Reviews C# code # internal\n---\n'
skill_in "${YML}" .agents/skills/single-escape/SKILL.md $'---\ndescription: \'Reviews the user\'\'s code\'\n---\n'
skill_in "${YML}" .agents/skills/double-escape/SKILL.md $'---\ndescription: "Reviews \\"quoted\\" code"\n---\n'
skill_in "${YML}" .agents/skills/bom/SKILL.md $'\xef\xbb\xbf---\ndescription: Reviews BOM files.\n---\n'
commit_all "${YML}"
yml_list="$(bash "${TOOL}" list --repo "${YML}" --workspace "${WS}")"
yml_desc() { jq -r --arg n "$1" '.skills[] | select(.name == $n) | .description' <<<"${yml_list}"; }
check "list-yaml-indent-indicator" "Reviews indented things." "$(yml_desc indent-indicator)"
check "list-yaml-block-header-comment" "Reviews kept things." "$(yml_desc keep-indicator)"
check "list-yaml-quoted-comment" "Reviews SQL" "$(yml_desc quoted-comment)"
check "list-yaml-plain-comment" "Reviews C# code" "$(yml_desc plain-comment)"
check "list-yaml-single-quote-escape" "Reviews the user's code" "$(yml_desc single-escape)"
check "list-yaml-double-quote-escape" 'Reviews "quoted" code' "$(yml_desc double-escape)"
check "list-yaml-bom" "Reviews BOM files." "$(yml_desc bom)"

# --base-branch: the checkout must be on the PR's target branch.
expect_exit "list-base-branch-match" 0 list --workspace "${WS}" --base-branch main
expect_exit "list-base-branch-mismatch" 4 list --workspace "${WS}" --base-branch release-1.x
expect_exit "stage-base-branch-mismatch" 4 stage --workspace "${WS}" --base-branch release-1.x --selection "${TMP}/sel.json"

# --repo points at a checkout whatever its directory name.
RENAMED="${TMP}/renamed-checkout"
cp -R "${REPO}" "${RENAMED}"
check "list-explicit-repo" "${REV}" "$(bash "${TOOL}" list --repo "${RENAMED}" --workspace "${TMP}/none" | jq -r '.rev')"

# A very large SKILL.md (SIGPIPE under pipefail) and a non-ASCII filename in a
# staged skill both work.
BIG="${TMP}/big/target-repo"
mkdir -p "${BIG}"
git -C "${BIG}" init -q -b main
mkdir -p "${BIG}/.agents/skills/huge" "${BIG}/.agents/skills/accent/references"
{ printf -- '---\ndescription: Reviews huge things.\n---\n'; head -c 400000 /dev/zero | tr '\0' 'x'; printf '\n'; } > "${BIG}/.agents/skills/huge/SKILL.md"
printf -- $'---\ndescription: Reviews accents.\n---\n' > "${BIG}/.agents/skills/accent/SKILL.md"
printf 'x\n' > "${BIG}/.agents/skills/accent/references/caf"$'\xc3\xa9'".md"
git -C "${BIG}" add -A
git -C "${BIG}" -c user.email=test@example.com -c user.name=test commit -qm base
BIG_REV="$(git -C "${BIG}" rev-parse HEAD)"
protected_ws "${TMP}/bigws" "${DEFAULT_PROTECTED}"
check "list-large-skill-md" '["accent","huge"]' \
  "$(bash "${TOOL}" list --repo "${BIG}" --workspace "${TMP}/bigws" | jq -c '[.skills[].name] | sort')"
selection "${TMP}/big.json" "${BIG_REV}" '{"correctness": ["accent"]}'
bash "${TOOL}" stage --repo "${BIG}" --workspace "${TMP}/bigws" --selection "${TMP}/big.json" >/dev/null
check "stage-non-ascii-filename" "x" "$(cat "${TMP}/bigws/repo-skills/correctness/accent/references/caf"$'\xc3\xa9'".md")"

# No repository skills: an empty list.
EMPTY="${TMP}/empty/target-repo"
mkdir -p "${EMPTY}"
git -C "${EMPTY}" init -q -b main
printf 'readme\n' > "${EMPTY}/README.md"
git -C "${EMPTY}" add README.md
git -C "${EMPTY}" -c user.email=test@example.com -c user.name=test commit -qm base
check "list-empty" "[]" "$(bash "${TOOL}" list --repo "${EMPTY}" | jq -c '.skills')"

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All pr-review repo-skills tests passed"
