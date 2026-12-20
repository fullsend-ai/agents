#!/usr/bin/env bash
# code-jira-parent-depth-test.sh — Simulated checks for the code agent's
# bounded Jira parent walk (#2226).
#
# SIMULATED, not live Jira validation. The test runs the shipped snippets
# against a stubbed curl that serves fixture issues:
#   - the MAX_HOPS line from skills/code-implementation/SKILL.md, for the
#     configured-depth fallback;
#   - both Parent Issue recipe blocks from skills/jira-forge/SKILL.md, for
#     parent lookup, ancestor fetch and failure exit codes.
# The walk loop below mirrors the four steps the skill gives the agent; it
# does not prove the agent follows them. A live check needs a real
# Jira-sourced code run.
#
# Run from the repo root: bash scripts/code-jira-parent-depth-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CODE_SKILL="${REPO_ROOT}/skills/code-implementation/SKILL.md"
JIRA_SKILL="${REPO_ROOT}/skills/jira-forge/SKILL.md"
FAILURES=0

assert_pass() { echo "PASS: $1"; }
assert_fail() {
  echo "FAIL: $1 — $2"
  FAILURES=$((FAILURES + 1))
}
assert_eq() {
  if [[ "$2" == "$3" ]]; then assert_pass "$1"; else assert_fail "$1" "got '$2', want '$3'"; fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
mkdir -p "${tmp}/bin" "${tmp}/issues"

# --- Shipped snippets -------------------------------------------------------
MAX_HOPS_LINE="$(grep -m1 '^MAX_HOPS=' "${CODE_SKILL}" || true)"
if [[ -z "${MAX_HOPS_LINE}" ]]; then
  assert_fail "code-skill-max-hops-line" "no MAX_HOPS= line in ${CODE_SKILL}"
  echo "1 test(s) failed"
  exit 1
fi

# Print fenced block number $1 (1-based) of the jira-forge "## Parent Issue"
# section.
recipe_block() {
  awk -v want="$1" '
    /^## / { in_section = ($0 == "## Parent Issue"); next }
    !in_section { next }
    /^```/ { if (inside) { inside = 0 } else { inside = 1; n++ }; next }
    inside && n == want { print }
  ' "${JIRA_SKILL}"
}
KEY_CMD="$(recipe_block 1)"
FETCH_CMD="$(recipe_block 2)"
if [[ "${KEY_CMD}" != *'?fields=parent'* || "${FETCH_CMD}" != *'<parent-key>'* ]]; then
  assert_fail "jira-forge-parent-recipe" "could not extract both Parent Issue recipe blocks"
  echo "1 test(s) failed"
  exit 1
fi

# --- Stubbed curl -----------------------------------------------------------
# Serves ${STUB_ISSUES}/<KEY>.json for .../rest/api/3/issue/<KEY>?...; a
# missing fixture is an HTTP 404 (curl --fail-with-body exits 22). Every
# requested key is appended to ${STUB_LOG}.
cat > "${tmp}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
key="${url##*/rest/api/3/issue/}"
key="${key%%\?*}"
printf '%s\n' "${key}" >> "${STUB_LOG}"
if [[ -f "${STUB_ISSUES}/${key}.json" ]]; then
  cat "${STUB_ISSUES}/${key}.json"
  exit 0
fi
printf '{"errorMessages":["Issue does not exist or you do not have permission to see it."]}'
exit 22
STUB
chmod +x "${tmp}/bin/curl"

# issue KEY TYPE [PARENT]
issue() {
  local parent='null'
  [[ -n "${3:-}" ]] && parent="{\"key\":\"$3\"}"
  printf '{"key":"%s","fields":{"summary":"%s summary","status":{"name":"To Do"},"issuetype":{"name":"%s"},"description":null,"parent":%s}}\n' \
    "$1" "$1" "$2" "${parent}" > "${tmp}/issues/$1.json"
}
# Story > Epic > cross-project Initiative > Portfolio item (end of chain)
issue STORY-1 Story EPIC-1
issue TASK-1 Task EPIC-1
issue BUG-1 Bug EPIC-1
issue EPIC-1 Epic PORT-1
issue PORT-1 Initiative PORT-2
issue PORT-2 Theme
# An Epic whose parent lives in another project
issue EPIC-9 Epic OTHER-5
issue OTHER-5 Initiative
# No parent
issue SOLO-1 Story
# Loop: LOOP-1 > LOOP-2 > LOOP-1
issue LOOP-1 Story LOOP-2
issue LOOP-2 Epic LOOP-1
# Parent that cannot be fetched (no fixture for GONE-1)
issue BROKEN-1 Story GONE-1
# Grandparent that cannot be fetched
issue DEEP-1 Story DEEP-2
issue DEEP-2 Epic GONE-2

export STUB_ISSUES="${tmp}/issues" STUB_LOG="${tmp}/curl.log"
export PATH="${tmp}/bin:${PATH}"
export JIRA_BASE_URL="https://example.atlassian.net" JIRA_API_URL="" JIRA_USER_EMAIL=""
export JIRA_TOKEN="placeholder"

max_hops() {
  if [[ "$1" == "<unset>" ]]; then
    env -u CODE_JIRA_PARENT_CONTEXT_MAX_HOPS bash -c "${MAX_HOPS_LINE}"
  else
    CODE_JIRA_PARENT_CONTEXT_MAX_HOPS="$1" bash -c "${MAX_HOPS_LINE}"
  fi
}

# walk START DEPTH — print "<fetched keys>|<stop reason>".
walk() {
  local start="$1" max fetched="" seen key out level=0
  max="$(max_hops "$2")"
  seen=" ${start} "
  key="$(ISSUE_URL="${JIRA_BASE_URL}/browse/${start}" bash -c "${KEY_CMD}")" \
    || { echo "${fetched}|unavailable"; return; }
  while true; do
    if [[ -z "${key}" || "${key}" == "null" ]]; then echo "${fetched}|end"; return; fi
    if [[ "${seen}" == *" ${key} "* ]]; then echo "${fetched}|repeat"; return; fi
    out="$(bash -c "${FETCH_CMD//<parent-key>/${key}}")" \
      || { echo "${fetched}|unavailable"; return; }
    level=$((level + 1))
    fetched="${fetched:+${fetched} }${key}"
    seen="${seen}${key} "
    if (( level >= max )); then echo "${fetched}|limit"; return; fi
    key="$(jq -r '.next_parent // empty' <<< "${out}")"
  done
}

# check NAME START DEPTH WANT_RESULT WANT_REQUESTED_KEYS
check() {
  : > "${STUB_LOG}"
  local got
  got="$(walk "$2" "$3")"
  assert_eq "$1" "${got}" "$4"
  assert_eq "$1-requests" "$(paste -sd' ' "${STUB_LOG}")" "$5"
}

# --- Configured depth -------------------------------------------------------
for value in "<unset>" "" "0" "-1" "-2" "abc" "1.5" "01" " 2" "2x" "1"; do
  assert_eq "max-hops-fallback[${value}]" "$(max_hops "${value}")" "1"
done
assert_eq "max-hops-2" "$(max_hops 2)" "2"
assert_eq "max-hops-10" "$(max_hops 10)" "10"

# --- Traversal --------------------------------------------------------------
check "default-reads-parent-only" STORY-1 "<unset>" "EPIC-1|limit" "STORY-1 EPIC-1"
check "invalid-depth-reads-parent-only" STORY-1 "abc" "EPIC-1|limit" "STORY-1 EPIC-1"
check "zero-depth-reads-parent-only" STORY-1 "0" "EPIC-1|limit" "STORY-1 EPIC-1"
check "depth-2-reads-grandparent-not-further" STORY-1 2 "EPIC-1 PORT-1|limit" "STORY-1 EPIC-1 PORT-1"
check "depth-3" STORY-1 3 "EPIC-1 PORT-1 PORT-2|limit" "STORY-1 EPIC-1 PORT-1 PORT-2"
check "chain-end-before-limit" STORY-1 10 "EPIC-1 PORT-1 PORT-2|end" "STORY-1 EPIC-1 PORT-1 PORT-2"
check "no-parent" SOLO-1 5 "|end" "SOLO-1"
check "repeat-stops" LOOP-1 10 "LOOP-2|repeat" "LOOP-1 LOOP-2"
check "failed-parent-fetch-unavailable" BROKEN-1 3 "|unavailable" "BROKEN-1 GONE-1"
check "failed-grandparent-fetch-unavailable" DEEP-1 3 "DEEP-2|unavailable" "DEEP-1 DEEP-2 GONE-2"
check "failed-lookup-unavailable" MISSING-1 3 "|unavailable" "MISSING-1"
check "task-depth-2" TASK-1 2 "EPIC-1 PORT-1|limit" "TASK-1 EPIC-1 PORT-1"
check "bug-depth-2" BUG-1 2 "EPIC-1 PORT-1|limit" "BUG-1 EPIC-1 PORT-1"
check "epic-depth-2" EPIC-1 2 "PORT-1 PORT-2|limit" "EPIC-1 PORT-1 PORT-2"
check "epic-cross-project-parent" EPIC-9 2 "OTHER-5|end" "EPIC-9 OTHER-5"

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All code Jira parent depth tests passed"
