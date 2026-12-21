#!/usr/bin/env bash
# extract-identifiers-test.sh — Unit tests for the docs-review skill's
# extract-identifiers.sh candidate extraction.
#
# Golden fixtures live in scripts/test-fixtures/extract-identifiers/: each
# <name>.diff is run through the script and byte-compared with
# <name>.expected. Re-bless a golden only after reviewing the output by hand.
# Inputs whose bytes pre-commit hooks would rewrite (CRLF, quoted paths) and
# the error cases are generated here.
#
# Run from the repo root:
#   bash scripts/extract-identifiers-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
EXTRACT="${REPO_ROOT}/skills/docs-review/scripts/extract-identifiers.sh"
FIXTURES="${SCRIPT_DIR}/test-fixtures/extract-identifiers"

FAILURES=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

run_test() {
  local test_name="$1" actual="$2" expected="$3"
  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

# ---------------------------------------------------------------------------
# Golden fixtures: byte-identical output, twice, and under another locale
# ---------------------------------------------------------------------------

for diff in "${FIXTURES}"/*.diff; do
  name="$(basename "${diff}" .diff)"
  expected="${FIXTURES}/${name}.expected"
  first="${WORK}/${name}.1"
  second="${WORK}/${name}.2"
  localized="${WORK}/${name}.3"
  rc=0
  bash "${EXTRACT}" "${diff}" > "${first}" || rc=$?
  run_test "${name}: exit 0" "${rc}" "0"
  if cmp -s "${expected}" "${first}"; then
    echo "PASS: ${name}: matches golden"
  else
    echo "FAIL: ${name}: output differs from golden"
    diff -u "${expected}" "${first}" | head -20 || true
    FAILURES=$((FAILURES + 1))
  fi
  bash "${EXTRACT}" "${diff}" > "${second}"
  run_test "${name}: repeated run byte-identical" "$(cmp -s "${first}" "${second}" && echo same)" "same"
  LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash "${EXTRACT}" "${diff}" > "${localized}" 2>/dev/null
  run_test "${name}: caller locale does not change output" "$(cmp -s "${first}" "${localized}" && echo same)" "same"
done

# ---------------------------------------------------------------------------
# Fixture-specific contracts
# ---------------------------------------------------------------------------

out="$(bash "${EXTRACT}" "${FIXTURES}/rename.diff")"
run_test "rename: removed key reported as removed-only" \
  "$(printf '%s\n' "${out}" | grep -c "^ID	-	1	REVIEW_MAX_FILES$")" "1"
run_test "rename: added key reported as added-only" \
  "$(printf '%s\n' "${out}" | grep -c "^ID	+	1	REVIEW_FILE_LIMIT$")" "1"
run_test "rename: removed CLI flag value reported" \
  "$(printf '%s\n' "${out}" | grep -c "^ID	-	1	dry-run$")" "1"
run_test "rename: renamed file carries old path" \
  "$(printf '%s\n' "${out}" | grep -c "^FILE	docs/new-guide.md	0	docs/old-guide.md$")" "1"

out="$(bash "${EXTRACT}" "${FIXTURES}/generic-words.diff")"
for word in a if is it on or the to; do
  run_test "generic-words: '${word}' kept (no stoplist)" \
    "$(printf '%s\n' "${out}" | cut -f4 | tr ' ' '\n' | grep -cx -e "${word}")" "1"
done

out="$(bash "${EXTRACT}" "${FIXTURES}/multi-file.diff")"
run_test "multi-file: one FILE row per changed file" \
  "$(printf '%s\n' "${out}" | grep '^FILE' | cut -f2,3 | tr '\t\n' ':,')" \
  "src/server.py:8,assets/logo.png:0,scripts/run.sh:0,src/legacy.py:4,notes.txt:0,"

(cd "${WORK}" && bash "${EXTRACT}" "${FIXTURES}/hostile.diff" > /dev/null)
run_test "hostile: diff text is never executed" \
  "$(find "${WORK}" "${FIXTURES}" -name 'EXTRACT_PWNED*' | wc -l | tr -d ' ')" "0"
out="$(bash "${EXTRACT}" "${FIXTURES}/hostile.diff")"
run_test "hostile: leading-dash path kept as data" \
  "$(printf '%s\n' "${out}" | grep -c "^FILE	-e	2$")" "1"
run_test "hostile: leading-dash tokens kept as data" \
  "$(printf '%s\n' "${out}" | cut -f4 | tr ' ' '\n' | grep -cx -e "-rf" -e "--force" -e "-n" -e "-E")" "4"

# ---------------------------------------------------------------------------
# Generated inputs: CRLF line endings, quoted paths, no-newline marker
# ---------------------------------------------------------------------------

printf 'diff --git a/a.txt b/a.txt\r\n--- a/a.txt\r\n+++ b/a.txt\r\n@@ -1 +1 @@\r\n-old_name\r\n+new_name\r\n' \
  > "${WORK}/crlf.diff"
run_test "crlf: carriage returns stripped" \
  "$(bash "${EXTRACT}" "${WORK}/crlf.diff" | tr '\t\n' ':|')" \
  "FILE:a.txt:2|HUNK:1:-1 +1|ID:+:1:new_name|ID:-:1:old_name|"

printf '%s\n' 'diff --git "a/caf\303\251.md" "b/caf\303\251.md"' '--- "a/caf\303\251.md"' \
  '+++ "b/caf\303\251.md"' '@@ -1 +1 @@' '-x' '+y' '\ No newline at end of file' > "${WORK}/quoted.diff"
run_test "quoted path: kept in git's escaped form, no-newline marker skipped" \
  "$(bash "${EXTRACT}" "${WORK}/quoted.diff" | tr '\t\n' ':|')" \
  'FILE:caf\303\251.md:2|HUNK:1:-1 +1|ID:+:1:y|ID:-:1:x|'

# The same origin alone is not enough to group tokens. The hunk lists
# must match as well, and the same tokens in a new file stay separate.
printf '%s\n' '### File: a' '@@ -0,0 +1 @@' '+red blue green' \
  '@@ -3,0 +5 @@' '+blue red' '### File: b' '@@ -0,0 +1 @@' '+green' \
  > "${WORK}/groups.diff"
run_test "group by file, origins and hunk numbers" \
  "$(bash "${EXTRACT}" "${WORK}/groups.diff" | tr '\t\n' ':|')" \
  'FILE:a:3|HUNK:1:-0,0 +1|HUNK:2:-3,0 +5|ID:+:1:green|ID:+:1,2:blue red|FILE:b:1|HUNK:1:-0,0 +1|ID:+:1:green|'

# ---------------------------------------------------------------------------
# Error cases: diagnostic on stderr, nothing on stdout, documented exit code
# ---------------------------------------------------------------------------

# check_error NAME EXPECTED_RC EXPECTED_STDERR ARGS...
check_error() {
  local name="$1" want_rc="$2" want_err="$3" rc=0
  shift 3
  bash "${EXTRACT}" "$@" > "${WORK}/err.out" 2> "${WORK}/err.err" || rc=$?
  run_test "${name}: exit ${want_rc}" "${rc}" "${want_rc}"
  run_test "${name}: stdout empty" "$(wc -c < "${WORK}/err.out" | tr -d ' ')" "0"
  run_test "${name}: stderr diagnostic" "$(cat "${WORK}/err.err")" "${want_err}"
}

: > "${WORK}/empty.diff"
printf 'hello world\n' > "${WORK}/not-a-diff.diff"
printf 'diff --git a/x b/x\n@@ bogus @@\n' > "${WORK}/malformed.diff"
printf '@@ -1 +1 @@\n-a\n+b\n' > "${WORK}/headless.diff"

check_error "empty diff" 1 "extract-identifiers.sh: diff file is empty" "${WORK}/empty.diff"
check_error "missing diff" 1 "extract-identifiers.sh: diff file not found" "${WORK}/missing.diff"
check_error "directory" 1 "extract-identifiers.sh: diff file is a directory" "${WORK}"
check_error "not a diff" 1 \
  "extract-identifiers.sh: no file sections found (expected diff --git or ### File: headers)" \
  "${WORK}/not-a-diff.diff"
check_error "malformed hunk header" 1 \
  "extract-identifiers.sh: malformed hunk header at input line 2" "${WORK}/malformed.diff"
check_error "hunk without file header" 1 \
  "extract-identifiers.sh: hunk before any file header at input line 1" "${WORK}/headless.diff"
# Reject a partial checklist even if an earlier file was complete.
printf '%s\n' 'diff --git a/x b/x' '@@ -1 +1 @@' '-old' '+new' \
  'diff --git a/y b/y' '@@ -1 +1 @@' '-before' > "${WORK}/short.diff"
check_error "truncated rename" 1 \
  "extract-identifiers.sh: incomplete hunk at end of input" "${WORK}/short.diff"
for header in '### File: z' 'diff --git a/z b/z' '@@ -4 +4 @@'; do
  printf '%s\n' '### File: y' '@@ -1 +1 @@' '-before' "${header}" > "${WORK}/interrupted.diff"
  check_error "unfinished hunk before ${header}" 1 \
    "extract-identifiers.sh: incomplete hunk before input line 4" "${WORK}/interrupted.diff"
done
printf '%s\n' '### File: x' '@@ -1 +1 @@' '-old' '-extra' > "${WORK}/overrun.diff"
check_error "too many removals" 1 \
  "extract-identifiers.sh: hunk exceeds declared length at input line 4" "${WORK}/overrun.diff"
printf '%s\n' '### File: x' '@@ -1 +1 @@' '-old' '+new' '+extra' > "${WORK}/extra.diff"
check_error "extra line after hunk" 1 \
  "extract-identifiers.sh: hunk exceeds declared length at input line 5" "${WORK}/extra.diff"
check_error "no arguments" 2 "usage: extract-identifiers.sh <diff-file>"
check_error "two arguments" 2 "usage: extract-identifiers.sh <diff-file>" a b

echo ""
if [ "${FAILURES}" -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
