#!/usr/bin/env bash
# pr-review-diff-heading-test.sh — A file name must never break the
# `### File:` heading the pr-review forge skills write into pr-diff.txt.
#
# The recipes are fenced bash blocks in skills/pr-review/github/SKILL.md
# ("Per-file diffs") and skills/pr-review/gitlab/SKILL.md ("Unified diff").
# Each block is lifted out of its skill and run as written (only the
# workspace path is swapped for a temp dir), once per path in the table.
#
# A path holding a C0 control, DEL, a C1 control (U+0080 to U+009F), a format
# character (Unicode Cf: bidi controls, zero-width characters, tag
# characters), U+2028, U+2029, `"` or `\` must be written as a JSON string
# with each of those escaped, above U+FFFF as a surrogate pair. Any other
# path, non-ASCII included, must be written as it is. Only the heading is
# checked: the patch text under it is written as the forge returns it.
#
# Run from the repo root:
#   bash scripts/pr-review-diff-heading-test.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

run_test() {
  if [[ "$3" == "$2" ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    echo "  expected: '$2'"
    echo "  actual:   '$3'"
    FAILURES=$((FAILURES + 1))
  fi
}

# $1 = forge -> the fenced bash block that writes the `### File:` heading.
heading_block() {
  awk '/^```bash$/ { block = ""; inside = 1; next }
       /^```/ { if (inside && block ~ /### File: /) printf "%s", block; inside = 0; next }
       inside { block = block $0 "\n" }' "${REPO_ROOT}/skills/pr-review/$1/SKILL.md"
}

# Three lines of patch under the heading, so a correct pr-diff.txt has four.
PATCH='@@ -1 +1 @@
-old
+new'

# $1 = forge, $2 = path -> that forge's one-file payload in the workspace.
write_payload() {
  if [[ "$1" == github ]]; then
    jq -n --arg p "$2" --arg d "${PATCH}" '[{filename: $p, patch: $d}]' > "${WORK}/pr-files.json"
  else
    jq -n --arg p "$2" --arg d "${PATCH}" '{changes: [{new_path: $p, diff: $d}]}' > "${WORK}/mr-changes.json"
  fi
}

# Lines in $1 for a reader that breaks at every C0 control, DEL, C1 control,
# U+2028 and U+2029, not only at "\n". Counted by code point, so the count
# shares no regex with the recipe under test.
strict_line_count() {
  jq -Rs '[explode[] | select(. < 32 or (. > 126 and . < 160) or . == 8232 or . == 8233)] | length' "$1"
}

GITHUB_BLOCK="$(heading_block github)"
GITLAB_BLOCK="$(heading_block gitlab)"

# check NAME PATH HEADING — HEADING is the path as the heading must show it.
check() {
  local forge block
  for forge in github gitlab; do
    block="${GITHUB_BLOCK}"
    if [[ "${forge}" == gitlab ]]; then block="${GITLAB_BLOCK}"; fi
    write_payload "${forge}" "$2"
    : > "${WORK}/pr-diff.txt"
    bash -c "${block//\/sandbox\/workspace/${WORK}}" > /dev/null
    run_test "${forge}-$1-heading" "### File: $3" "$(head -n 1 "${WORK}/pr-diff.txt")"
    run_test "${forge}-$1-one-line" "4" "$(strict_line_count "${WORK}/pr-diff.txt")"
  done
}

run_test "github-block-extracted" "1" "$(grep -c '### File: ' <<< "${GITHUB_BLOCK}" || true)"
run_test "gitlab-block-extracted" "1" "$(grep -c '### File: ' <<< "${GITLAB_BLOCK}" || true)"

# The paths spell their non-ASCII bytes as octal escapes, so no unseen
# character sits in this file: \302\205 is U+0085 (NEL), \302\237 is U+009F,
# \342\200\250 is U+2028, \342\200\251 is U+2029, \342\200\256 is U+202E
# (right-to-left override), \342\200\213 is U+200B (zero-width space),
# \363\240\201\211 is U+E0049 (tag letter I) and \303\251 is U+00E9 (e with
# an acute accent).
#     name                 path                   heading
check plain               'a.py'                 'a.py'
check newline             $'x\ny'                '"x\ny"'
check carriage-return     $'x\ry'                '"x\ry"'
check double-quote        'q"x'                  '"q\"x"'
check backslash           'b\x'                  '"b\\x"'
check del                 $'d\177x'              '"d\u007fx"'
check nel                 $'n\302\205## Fake'    '"n\u0085## Fake"'
check last-c1             $'c\302\237x'          '"c\u009fx"'
check line-separator      $'l\342\200\250x'      '"l\u2028x"'
check paragraph-separator $'p\342\200\251x'      '"p\u2029x"'
check bidi-override       $'r\342\200\256x'      '"r\u202ex"'
check zero-width          $'z\342\200\213w'      '"z\u200bw"'
check tag-character       $'t\363\240\201\211x'  '"t\udb40\udc49x"'
check non-ascii           $'\303\251.py'         $'\303\251.py'

echo ""
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
