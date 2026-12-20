#!/usr/bin/env bash
# pr-review-shell-recipe-lint-test.sh — The pr-review skill text must not ask
# the model to type PR-author text (file names, title, body, labels, commit
# messages, issue text, code) into a shell command. Names reach commands only
# through files the forge recipes wrote, or loop variables read from them;
# files that hold such text are written with the runtime's file-writing tool.
#
# Checked: skills/pr-review/SKILL.md, its github/ and gitlab/ skills, its
# references/, agents/review.md, and the linked skills the composer embeds in
# sub-agent prompts (pr-risk-assessment, docs-review).
#
# In ```bash / ```sh / ```shell blocks (full-line comments skipped):
#   placeholder  a <...> placeholder not on the trusted-value allowlist below
#   heredoc      any `<<` heredoc; a fixed-text one is allowed with a
#                `# fixed-text heredoc` comment on its first line
#   name-filter  a jq/shell comparison of a file name field with a literal
#                string, e.g. select(.filename=="...")
#   value-loop   a `for x in "..."` loop over values typed into the command
#   manifest     the composer run with --manifest (pr-review passes flags)
# Outside fenced blocks, an inline `code span` that starts with a command
# word and holds a non-allowlisted placeholder is a `placeholder` finding too.
#
# Run from repo root: bash scripts/pr-review-shell-recipe-lint-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FAILURES=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1"
  FAILURES=$((FAILURES + 1))
}

# Placeholders for values that never come from the PR author: the PR number
# and repository (from the runner), commit SHAs, enum choices, and the GitLab
# request values the forge skill derives and validates from PR_URL.
ALLOWED_PLACEHOLDERS='<number>|<owner/repo>|<sha>|<action>|<request-changes|reject>|<tool-failure|missing-context|ambiguous-findings|token-limit|time-budget>|<step 1 head SHA>|<GITLAB_HOST>|<REPO_ENCODED>|<MR_IID>'

# lint FILE — print one "FILE:LINE: rule: text" line per finding.
lint() {
  awk -v F="$1" -v ALLOW="${ALLOWED_PLACEHOLDERS}" '
    # An entry is allowed when it appears in ALLOW between "|" delimiters
    # (some entries contain "|" themselves, so ALLOW is never split).
    BEGIN { allow = "|" ALLOW "|" }
    function allowed(p) { return index(allow, "|" p "|") > 0 }
    function report(rule) { print F ":" NR ": " rule ": " $0 }
    function placeholders(s,   p, bad) {
      bad = 0
      while (match(s, /<[A-Za-z][^<>]*>/)) {
        p = substr(s, RSTART, RLENGTH)
        if (!allowed(p)) bad = 1
        s = substr(s, RSTART + RLENGTH)
      }
      return bad
    }
    /^[[:space:]]*```(bash|sh|shell)[[:space:]]*$/ { inb = 1; next }
    /^[[:space:]]*```/ { inb = 0; next }
    inb {
      if ($0 ~ /^[[:space:]]*#/) next
      if (placeholders($0)) report("placeholder")
      line = $0
      gsub(/<<</, "", line)
      if (line ~ /<</ && $0 !~ /# fixed-text heredoc/) report("heredoc")
      if ($0 ~ /(filename|new_path|old_path|path|file)[[:space:]]*==[[:space:]]*"/) report("name-filter")
      if ($0 ~ /^[[:space:]]*for [A-Za-z_][A-Za-z_0-9]* in "/) report("value-loop")
      if ($0 ~ /compose-subagent-prompt\.sh/ || cont) {
        if ($0 ~ /--manifest/) report("manifest")
        cont = ($0 ~ /\\[[:space:]]*$/)
      }
      next
    }
    {
      s = $0
      while (match(s, /`[^`]+`/)) {
        span = substr(s, RSTART + 1, RLENGTH - 2)
        s = substr(s, RSTART + RLENGTH)
        if (span ~ /^(git|gh|jq|curl|grep|cat|echo|printf|bash|sed|awk) / && placeholders(span)) report("placeholder")
      }
    }
  ' "$1"
}

FILES=(
  skills/pr-review/SKILL.md
  skills/pr-review/github/SKILL.md
  skills/pr-review/gitlab/SKILL.md
  agents/review.md
  skills/pr-risk-assessment/SKILL.md
  skills/docs-review/SKILL.md
  skills/pr-review/meta-prompt.md
)
for ref in "${REPO_ROOT}"/skills/pr-review/sub-agents/*.md; do
  FILES+=("skills/pr-review/sub-agents/$(basename "${ref}")")
done
for ref in "${REPO_ROOT}"/skills/pr-review/references/*.md; do
  FILES+=("skills/pr-review/references/$(basename "${ref}")")
done

# Findings that are not PR text, matched on "file|line text" (line numbers
# vary). user-experience.md: <path> is one of the three fixed public paths
# listed under the command, never a PR file name. SKILL.md step 2c: the
# loops run over the runtime skill roots and the workspace diff files, all
# fixed in the recipe. The forge skills' `q`: (?<c>...) is a jq named
# capture, not a placeholder.
ALLOWED_FINDINGS=(
  'skills/pr-review/sub-agents/user-experience.md|  "https://raw.githubusercontent.com/rh-uxd/ai-helpers/a609774f6adbc9ca406acb97d3ea1a2c13479dca/<path>"'
  'skills/pr-review/SKILL.md|for root in "${CLAUDE_CONFIG_DIR:-}" "${PI_CODING_AGENT_DIR:-}" "${CODEX_HOME:-}"; do'
  'skills/pr-review/SKILL.md|for f in "$W/pr-full-diff.txt" "$W/pr-diff.txt" "$W/pr-incremental-diff.txt"; do'
  'skills/pr-review/SKILL.md|  for f in "$W/pr-full-diff.txt" "$W/pr-diff.txt" "$W/pr-incremental-diff.txt"; do'
  'skills/pr-review/github/SKILL.md|    then @json | gsub("(?<c>[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}])"; .c | explode[0] | ucode) else . end;'
  'skills/pr-review/gitlab/SKILL.md|    then @json | gsub("(?<c>[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}])"; .c | explode[0] | ucode) else . end;'
)
# drop_allowed — read lint findings on stdin, print those not allowlisted.
drop_allowed() {
  local line file text entry keep
  while IFS= read -r line; do
    file="${line%%:*}"
    text="${line#*: *: }"
    keep=1
    for entry in "${ALLOWED_FINDINGS[@]}"; do
      if [ "${file}|${text}" = "${entry}" ]; then keep=0; fi
    done
    if [ "${keep}" -eq 1 ]; then printf '%s\n' "${line}"; fi
  done
}

# --- The checked files are clean --------------------------------------------
for f in "${FILES[@]}"; do
  found="$(cd "${REPO_ROOT}" && lint "${f}" | drop_allowed)"
  if [ -z "${found}" ]; then
    pass "${f}: no PR text typed into shell recipes"
  else
    fail "${f}: recipes put PR text into a shell command"
    printf '  %s\n' "${found}" | head -20
  fi
done

# --- Forge head-tree recipes quote every control character -------------------
# The composer shows names with any control character JSON-quoted; the
# materialise recipes must quote the same names, or security-critical tagging
# cannot find a file whose name holds a tab or carriage return.
for forge in github gitlab; do
  skill="${REPO_ROOT}/skills/pr-review/${forge}/SKILL.md"
  if grep -qF 'test("\n")' "${skill}"; then
    fail "${forge}: head-tree recipe quotes only newlines"
  elif [ "$(grep -cF 'test("[\\p{Cc}\\p{Zl}\\p{Zp}\\p{Cf}]")' "${skill}")" -ge 3 ]; then
    pass "${forge}: head-tree recipe quotes control, separator and format characters"
  else
    fail "${forge}: head-tree recipe quoting gate not found"
  fi
  if grep -qxF 'touch /sandbox/workspace/issue-numbers.txt' "${skill}"; then
    pass "${forge}: issue loop works when no issue numbers were written"
  else
    fail "${forge}: issue loop reads issue-numbers.txt without creating it"
  fi
done

# --- A failed issue fetch is not read as "no linked issue" -------------------
# Each pin is "file|sentence"; the file text is joined onto one line first.
FETCH_PINS=(
  'skills/pr-review/SKILL.md|the linked issue could not be read (issue context shows `Available: false` or `Incomplete: true`)'
  'skills/pr-review/SKILL.md|If the linked issue could not be read, state that as well.'
  'skills/pr-review/sub-agents/intent-coherence.md|means the fetch failed: flag a `missing-authorization` finding stating that the linked issue could not be read'
)
for pin in "${FETCH_PINS[@]}"; do
  f="${pin%%|*}"
  sentence="${pin#*|}"
  joined="$(tr '\n' ' ' < "${REPO_ROOT}/${f}" | tr -s ' ')"
  if printf '%s' "${joined}" | grep -qF -- "${sentence}"; then
    pass "${f}: treats an unread issue as a finding (${sentence:0:40}...)"
  else
    fail "${f}: missing the failed-fetch rule: ${sentence}"
  fi
done

# --- The lint catches the shapes it is meant to catch --------------------------
# Lines copied from recipes this repository used to carry, plus the shapes a
# model invents when nothing tells it otherwise.
FIXTURE="${WORK}/fixture.md"
# Fixture lines end in a literal backslash (a recipe's line continuation).
# shellcheck disable=SC1003
{
  printf '%s\n' '# fixture' '' '```bash'
  printf '%s\n' 'gh api "repos/${REPO_FULL_NAME}/issues/<issue-number>" --jq '"'"'{title, body}'"'"''
  printf '%s\n' 'gh pr review <number> --approve --body "<review comment>"'
  printf '%s\n' '  --arg body "<markdown review comment>" \'
  printf '%s\n' "  --argjson findings '<findings array>' \\"
  printf '%s\n' 'git log --since="30 days ago" --oneline -- <file>'
  printf '%s\n' 'DEP_PRS="<candidate PR numbers>" PINNED_SHA="<step 1 head SHA>" bash dep.sh'
  printf '%s\n' 'git show HEAD:<path>'
  printf '%s\n' 'cat > /sandbox/workspace/review-context.md <<EOF'
  printf '%s\n' "cat > /tmp/manifest.json <<'EOF'"
  printf '%s\n' 'jq -r '"'"'.[] | select(.filename=="src/a.go")'"'"' pr-files.json'
  printf '%s\n' 'for id in "identifier1" "identifier2"; do'
  printf '%s\n' 'bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/compose-subagent-prompt.sh" \'
  printf '%s\n' '  --manifest "${MANIFEST_FILE}" \'
  printf '%s\n' '  --output "${PROMPT_FILE}"'
  printf '%s\n' '```' ''
  printf '%s\n' '| Churn | `git log --oneline -- <file>` | count |'
} > "${FIXTURE}"
FOUND="$(lint "${FIXTURE}")"
expect_flag() {
  local name="$1" rule="$2" text="$3"
  if printf '%s\n' "${FOUND}" | grep -F ": ${rule}: " | grep -qF -e "${text}"; then
    pass "lint flags ${name}"
  else
    fail "lint flags ${name}"
  fi
}
expect_flag "an issue-number placeholder" placeholder '<issue-number>'
expect_flag "a review comment on the command line" placeholder '"<review comment>"'
expect_flag "a review body as --arg" placeholder '<markdown review comment>'
expect_flag "findings as --argjson" placeholder '<findings array>'
expect_flag "a file name in git log" placeholder 'git log --since="30 days ago" --oneline -- <file>'
expect_flag "candidate numbers typed in" placeholder '<candidate PR numbers>'
expect_flag "a path in git show" placeholder 'git show HEAD:<path>'
expect_flag "an unquoted heredoc" heredoc 'review-context.md <<EOF'
expect_flag "a quoted heredoc" heredoc "manifest.json <<'EOF'"
expect_flag "a file-name comparison with a literal" name-filter 'select(.filename=="src/a.go")'
expect_flag "a loop over typed-in values" value-loop 'for id in "identifier1"'
expect_flag "the composer's --manifest mode" manifest '--manifest "${MANIFEST_FILE}"'
expect_flag "a placeholder in an inline command" placeholder '`git log --oneline -- <file>`'

# --- and leaves legitimate shapes alone -------------------------------------------
CLEAN="${WORK}/clean.md"
# shellcheck disable=SC1003
{
  printf '%s\n' '```bash'
  printf '%s\n' '# Every changed file → /sandbox/workspace/pr-head/<path>'
  printf '%s\n' 'cat > /tmp/notes.txt <<'"'"'EOF'"'"'   # fixed-text heredoc'
  printf '%s\n' 'grep -c x <<< "$value"'
  printf '%s\n' 'done < "$WORK/files"'
  printf '%s\n' 'gh api "repos/x/issues/${n}" < /dev/null >> "$ISSUE_CONTEXT"'
  printf '%s\n' '"https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests/<MR_IID>"'
  printf '%s\n' '  --argjson pr_number <number> --arg repo "<owner/repo>" --arg head_sha "<sha>" \'
  printf '%s\n' 'jq -e --arg prior "$PRIOR_REVIEW_SHA" '"'"'.id == $prior'"'"' f.json'
  printf '%s\n' 'jq --slurpfile pr pr-data.json '"'"'map(select(.user.login == $pr[0].user.login))'"'"''
  printf '%s\n' 'while IFS= read -r f; do git log -- "$f"; done < "${FILES_LIST}"'
  printf '%s\n' 'bash compose-subagent-prompt.sh --agent correctness --runtime-kind none \'
  printf '%s\n' '  --output "${PROMPT_FILE}"'
  printf '%s\n' '```'
  printf '%s\n' 'Prose may name `<path>` and `<file>` placeholders outside commands.'
} > "${CLEAN}"
CLEAN_FOUND="$(lint "${CLEAN}")"
if [ -z "${CLEAN_FOUND}" ]; then
  pass "lint leaves comments, fixed-text heredocs, redirects, trusted placeholders and loops alone"
else
  fail "lint leaves legitimate shapes alone"
  printf '  %s\n' "${CLEAN_FOUND}"
fi

if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} failure(s)"
  exit 1
fi
echo "All pr-review shell recipe checks passed"
