#!/usr/bin/env bash
# check-findings-size-test.sh — Tests for
# skills/pr-review/scripts/check-findings-size.sh (pr-review step 6d challenger
# input split and prompt size guard).
#
# Run from the repo root:
#   bash scripts/check-findings-size-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
GUARD="${REPO_ROOT}/skills/pr-review/scripts/check-findings-size.sh"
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

# Run the guard on ${TMP}/in.json; outputs land in ${TMP}/challenge.json and
# ${TMP}/withheld.json, the summary line in ${TMP}/summary, the exit code in RC.
run_guard() {
  rm -f "${TMP}/challenge.json" "${TMP}/withheld.json" "${TMP}/summary"
  RC=0
  bash "${GUARD}" --findings "${TMP}/in.json" --challenge "${TMP}/challenge.json" \
    --withheld "${TMP}/withheld.json" "$@" > "${TMP}/summary" 2>/dev/null || RC=$?
}

challenge() { jq -c "$1" "${TMP}/challenge.json"; }
withheld() { jq -c "$1" "${TMP}/withheld.json"; }

# Byte size the guard measures: the compact array of non-failure findings.
measured() {
  jq '[.[] | select(.category != "sub-agent-failure")] | tojson | utf8bytelength' "${TMP}/in.json"
}

# Every input finding lands in exactly one output: input == challenge + withheld
# as multisets.
check_partition() {
  check "$1: partition is exact" \
    "$(jq -c 'sort_by(tojson)' "${TMP}/in.json")" \
    "$(jq -c -s 'add | sort_by(tojson)' "${TMP}/challenge.json" "${TMP}/withheld.json")"
}

MIXED='[
  {"severity":"high","category":"logic-error","file":"a.go","line":3,"description":"H"},
  {"severity":"low","category":"naming","file":"a.go","line":9,"description":"L"},
  {"severity":"medium","category":"sub-agent-failure","file":"N/A","description":"F","actionable":false},
  {"severity":"info","category":"naming","file":"b.go","line":1,"description":"I"},
  {"severity":"medium","category":"logic-error","file":"b.go","line":7,"description":"M"}
]'
printf '%s\n' "${MIXED}" > "${TMP}/in.json"
SIZE="$(measured)"

# ---------------------------------------------------------------------------
# Below / at / above the threshold
# ---------------------------------------------------------------------------

run_guard --max-bytes "$((SIZE + 1))"
check "below: exit 0" "0" "${RC}"
check "below: only sub-agent-failure withheld" '["F"]' "$(withheld '[.[].description]')"
check "below: challenge keeps input order" '["H","L","I","M"]' "$(challenge '[.[].description]')"
check "below: summary" \
  "bytes=${SIZE} max_bytes=$((SIZE + 1)) size_guard=not-triggered challenge=4 withheld=1" \
  "$(cat "${TMP}/summary")"
check_partition "below"

run_guard --max-bytes "${SIZE}"
check "at: nothing size-withheld" '["F"]' "$(withheld '[.[].description]')"
check "at: summary" \
  "bytes=${SIZE} max_bytes=${SIZE} size_guard=not-triggered challenge=4 withheld=1" \
  "$(cat "${TMP}/summary")"
check_partition "at"

run_guard --max-bytes "$((SIZE - 1))"
check "above: low/info and sub-agent-failure withheld in input order" '["L","F","I"]' \
  "$(withheld '[.[].description]')"
check "above: challenge keeps critical/high/medium" '["H","M"]' "$(challenge '[.[].description]')"
check "above: summary" \
  "bytes=${SIZE} max_bytes=$((SIZE - 1)) size_guard=triggered challenge=2 withheld=3" \
  "$(cat "${TMP}/summary")"
check "above: withheld findings unchanged" \
  "$(jq -c '[.[] | select(.description == "L" or .description == "F" or .description == "I")]' "${TMP}/in.json")" \
  "$(withheld '.')"
check_partition "above"

# Re-append after a challenger that keeps every challenged finding reproduces
# the original set exactly.
check "above: re-append reproduces the input set" \
  "$(jq -c 'sort_by(tojson)' "${TMP}/in.json")" \
  "$(jq -c -s '.[0] + .[1] | sort_by(tojson)' "${TMP}/challenge.json" "${TMP}/withheld.json")"

# ---------------------------------------------------------------------------
# Default threshold: 320000 bytes (80 000 tokens at 4 bytes per token)
# ---------------------------------------------------------------------------

jq -n '[{"severity":"high","category":"logic-error","file":"a.go","line":1,
         "description":("x" * 320000)},
        {"severity":"low","category":"naming","file":"a.go","line":2,"description":"L"}]' \
  > "${TMP}/in.json"
run_guard
check "default over: low withheld" '["L"]' "$(withheld '[.[].description]')"
check "default over: summary threshold" "max_bytes=320000 size_guard=triggered" \
  "$(grep -o 'max_bytes=[0-9]* size_guard=[a-z-]*' "${TMP}/summary")"

jq -n '[{"severity":"high","category":"logic-error","file":"a.go","line":1,"description":"H"},
        {"severity":"low","category":"naming","file":"a.go","line":2,"description":"L"}]' \
  > "${TMP}/in.json"
run_guard
check "default under: nothing withheld" '[]' "$(withheld '.')"

# ---------------------------------------------------------------------------
# Edge cases
# ---------------------------------------------------------------------------

printf '%s\n' '[]' > "${TMP}/in.json"
run_guard
check "empty: exit 0" "0" "${RC}"
check "empty: challenge empty" '[]' "$(challenge '.')"
check "empty: withheld empty" '[]' "$(withheld '.')"

printf '%s\n' '[
  {"severity":"low","category":"naming","file":"a.go","line":1,"description":"L"},
  {"severity":"info","category":"naming","file":"a.go","line":2,"description":"I"}]' \
  > "${TMP}/in.json"
run_guard --max-bytes 1
check "only low/info over: challenge empty" '[]' "$(challenge '.')"
check "only low/info over: all withheld" '["L","I"]' "$(withheld '[.[].description]')"

printf '%s\n' '[
  {"severity":"low","category":"naming","file":"a.go","line":1,"description":"same"},
  {"severity":"low","category":"naming","file":"a.go","line":1,"description":"same"},
  {"severity":"high","category":"logic-error","file":"a.go","line":1,"description":"same"}]' \
  > "${TMP}/in.json"
run_guard --max-bytes 1
check "identical text: both duplicates withheld" '2' "$(withheld 'length')"
check_partition "identical text"

printf '%s\n' '[{"severity":"medium","category":"sub-agent-failure","file":"N/A","description":"F"}]' \
  > "${TMP}/in.json"
run_guard
check "only sub-agent-failure: measured 2 bytes" "bytes=2" "$(grep -o 'bytes=[0-9]*' "${TMP}/summary" | head -1)"
check "only sub-agent-failure: challenge empty" '[]' "$(challenge '.')"

# ---------------------------------------------------------------------------
# Failures: nothing written
# ---------------------------------------------------------------------------

for bad in '{"severity":"low"}' '[1]' 'not json' '[] []'; do
  printf '%s\n' "${bad}" > "${TMP}/in.json"
  run_guard
  check "invalid input '${bad}': exit 3" "3" "${RC}"
  check "invalid input '${bad}': no outputs" "absent" \
    "$([[ -e "${TMP}/challenge.json" || -e "${TMP}/withheld.json" ]] && echo present || echo absent)"
done

# Stale outputs from a prior run are removed on the exit-3 path.
printf '%s\n' 'not json' > "${TMP}/in.json"
printf '%s\n' '[{"stale":true}]' > "${TMP}/challenge.json"
printf '%s\n' '[{"stale":true}]' > "${TMP}/withheld.json"
RC=0
bash "${GUARD}" --findings "${TMP}/in.json" --challenge "${TMP}/challenge.json" \
  --withheld "${TMP}/withheld.json" >/dev/null 2>&1 || RC=$?
check "stale outputs, invalid input: exit 3" "3" "${RC}"
check "stale outputs, invalid input: outputs removed" "absent" \
  "$([[ -e "${TMP}/challenge.json" || -e "${TMP}/withheld.json" ]] && echo present || echo absent)"
printf '%s\n' '[{"stale":true}]' > "${TMP}/challenge.json"
printf '%s\n' '[{"stale":true}]' > "${TMP}/withheld.json"
RC=0
bash "${GUARD}" --findings "${TMP}/missing.json" --challenge "${TMP}/challenge.json" \
  --withheld "${TMP}/withheld.json" >/dev/null 2>&1 || RC=$?
check "stale outputs, unreadable findings: exit 3" "3" "${RC}"
check "stale outputs, unreadable findings: outputs removed" "absent" \
  "$([[ -e "${TMP}/challenge.json" || -e "${TMP}/withheld.json" ]] && echo present || echo absent)"

printf '%s\n' '[]' > "${TMP}/in.json"
run_guard --max-bytes abc
check "bad --max-bytes: exit 2" "2" "${RC}"
RC=0
bash "${GUARD}" --findings "${TMP}/in.json" >/dev/null 2>&1 || RC=$?
check "missing outputs: exit 2" "2" "${RC}"
RC=0
bash "${GUARD}" --findings "${TMP}/missing.json" --challenge "${TMP}/c.json" \
  --withheld "${TMP}/w.json" >/dev/null 2>&1 || RC=$?
check "unreadable findings: exit 3" "3" "${RC}"

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
