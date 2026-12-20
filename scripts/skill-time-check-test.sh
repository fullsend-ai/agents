#!/usr/bin/env bash
# skill-time-check-test.sh — Run the time-budget snippets documented in the
# code-implementation and fix-verification timing references the way the
# agent does: each in a fresh shell (env -i bash, like a separate Bash tool
# call). Verify that a malformed FULLSEND_ITERATION_DEADLINE falls back to
# the start marker instead of feeding a huge/negative arithmetic result into
# the thresholds, that a malformed start marker or TIMEOUT_SECONDS is never
# evaluated in arithmetic (no command execution, no abort), and that every
# snippet works on its own in a fresh shell.
#
# Run from the repo root: bash scripts/skill-time-check-test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CODE_REF="${REPO_ROOT}/skills/code-implementation/references/timing.md"
TIMING_REF="${REPO_ROOT}/skills/fix-verification/references/timing.md"
MARKER_PATH="/sandbox/workspace/agent-start"
FAILURES=0
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; shift; printf '  %s\n' "$@"; FAILURES=$((FAILURES + 1)); }

# extract_block FILE NEEDLE — print the first fenced bash block in FILE that
# contains the literal NEEDLE.
extract_block() {
  NEEDLE="$2" awk '
    /^[[:space:]]*```bash/ { inb = 1; buf = ""; next }
    /^[[:space:]]*```/ {
      if (inb && !done && index(buf, ENVIRON["NEEDLE"])) { printf "%s", buf; done = 1 }
      inb = 0; next
    }
    inb { buf = buf $0 "\n" }
  ' "$1"
}

CHECK_CODE="$(extract_block "${CODE_REF}" 'Time check: ${REMAINING}s remaining')"
CHECK_REF="$(extract_block "${TIMING_REF}" 'Time check: ${REMAINING}s remaining')"
FALLBACK_REF="$(extract_block "${TIMING_REF}" 'RUN_FALLBACK=1')"
FALLBACK_CODE="$(extract_block "${CODE_REF}" 'RUN_FALLBACK=1')"

for name in CHECK_CODE CHECK_REF FALLBACK_REF FALLBACK_CODE; do
  if [ -z "${!name}" ]; then
    fail "extract-${name}" "snippet not found; update the needle if the doc changed"
    echo "${FAILURES} test(s) failed"; exit 1
  fi
done

# run_snippet MARKER_FILE SNIPPET [VAR=value ...] — run SNIPPET in a fresh
# environment with errexit on. Prints "exit=N REMAINING=… RUN_FALLBACK=…".
run_snippet() {
  local marker="$1" snippet="$2"; shift 2
  snippet="${snippet//${MARKER_PATH}/${marker}}"
  local rc=0 out
  out="$(env -i PATH="${PATH}" "$@" bash -ec "${snippet}"$'\n''echo "REMAINING=${REMAINING:-} RUN_FALLBACK=${RUN_FALLBACK:-}"' 2>&1)" || rc=$?
  echo "exit=${rc} $(printf '%s\n' "${out}" | tail -n 1)"
}

# field OUTPUT NAME — value of NAME= in the run_snippet summary line.
field() { printf '%s\n' "$1" | sed -n "s/.*[ ]$2=\([^ ]*\).*/\1/p"; }

NOW="$(date +%s)"
MARKER="${TEST_TMPDIR}/agent-start"
echo "$((NOW - 100))" > "${MARKER}"

# assert_remaining LABEL OUTPUT LOW HIGH — exit 0 and REMAINING in [LOW, HIGH].
assert_remaining() {
  local label="$1" out="$2" low="$3" high="$4" rem
  rem="$(field "${out}" REMAINING)"
  if [[ "${out}" != exit=0\ * ]]; then
    fail "${label}" "shell aborted: ${out}"
  elif [[ ! "${rem}" =~ ^-?[0-9]+$ ]] || [ "${rem}" -lt "${low}" ] || [ "${rem}" -gt "${high}" ]; then
    fail "${label}" "expected REMAINING in [${low}, ${high}], got: ${out}"
  else
    pass "${label}"
  fi
}

# --- time check: bad deadline falls back to the marker (900s of 1000s left) --
for bad in abc "12abc" "-5" "1.5" " "; do
  for pair in "code:${CHECK_CODE}" "ref:${CHECK_REF}"; do
    out="$(run_snippet "${MARKER}" "${pair#*:}" "FULLSEND_ITERATION_DEADLINE=${bad}" TIMEOUT_SECONDS=1000)"
    assert_remaining "check-${pair%%:*}-deadline[${bad}]-uses-marker" "${out}" 880 900
  done
done

# --- time check: bad deadline and no TIMEOUT_SECONDS -> unset, no abort ------
for pair in "code:${CHECK_CODE}" "ref:${CHECK_REF}"; do
  out="$(run_snippet "${MARKER}" "${pair#*:}" FULLSEND_ITERATION_DEADLINE=abc)"
  if [[ "${out}" == exit=0\ * ]] && [ -z "$(field "${out}" REMAINING)" ]; then
    pass "check-${pair%%:*}-bad-deadline-no-timeout-unset"
  else
    fail "check-${pair%%:*}-bad-deadline-no-timeout-unset" "${out}"
  fi
done

# --- time check: valid deadline wins over the marker (incl. leading zero) ----
for pair in "code:${CHECK_CODE}" "ref:${CHECK_REF}"; do
  out="$(run_snippet "${MARKER}" "${pair#*:}" "FULLSEND_ITERATION_DEADLINE=$((NOW + 500))" TIMEOUT_SECONDS=1000)"
  assert_remaining "check-${pair%%:*}-valid-deadline" "${out}" 480 500
  out="$(run_snippet "${MARKER}" "${pair#*:}" "FULLSEND_ITERATION_DEADLINE=0$((NOW + 500))")"
  assert_remaining "check-${pair%%:*}-leading-zero-deadline" "${out}" 480 500
done

# --- fallback floor: bad deadline uses the marker, not a negative result ----
# 900s left -> proceed; 100s left (marker 900s old of 1000s) -> skip.
echo "$((NOW - 900))" > "${TEST_TMPDIR}/old-marker"
for pair in "ref:${FALLBACK_REF}" "code:${FALLBACK_CODE}"; do
  label="${pair%%:*}"
  snippet="${pair#*:}"
  out="$(run_snippet "${MARKER}" "${snippet}" FULLSEND_ITERATION_DEADLINE=abc TIMEOUT_SECONDS=1000)"
  if [[ "${out}" == exit=0\ * ]] && [ "$(field "${out}" RUN_FALLBACK)" = 1 ]; then
    pass "fallback-${label}-bad-deadline-proceeds"
  else
    fail "fallback-${label}-bad-deadline-proceeds" "${out}"
  fi
  out="$(run_snippet "${TEST_TMPDIR}/old-marker" "${snippet}" FULLSEND_ITERATION_DEADLINE=abc TIMEOUT_SECONDS=1000)"
  if [[ "${out}" == exit=0\ * ]] && [ "$(field "${out}" RUN_FALLBACK)" = 0 ]; then
    pass "fallback-${label}-bad-deadline-skips-below-floor"
  else
    fail "fallback-${label}-bad-deadline-skips-below-floor" "${out}"
  fi
done

# --- malformed marker / TIMEOUT_SECONDS: never evaluated, never executed ----
# Without the digit check, bash arithmetic evaluates the array subscript in
# "a[$(touch SENTINEL)]" and runs the command. Each case must exit 0, leave
# REMAINING unset (check) / skip the floor (fallback), and not create SENTINEL.
SENTINEL="${TEST_TMPDIR}/pwned"
bad_markers=(
  'a[$(touch '"${SENTINEL}"')]'
  '$(touch '"${SENTINEL}"')'
  'abc'
  '12abc'
  '-5'
  '1.5'
  ' '
  ''
  $'123\n456'
)
for i in "${!bad_markers[@]}"; do
  printf '%s\n' "${bad_markers[$i]}" > "${TEST_TMPDIR}/bad-marker"
  for pair in "check-code:${CHECK_CODE}" "check-ref:${CHECK_REF}" "fallback-code:${FALLBACK_CODE}" "fallback-ref:${FALLBACK_REF}"; do
    label="${pair%%:*}-bad-marker[${i}]"
    out="$(run_snippet "${TEST_TMPDIR}/bad-marker" "${pair#*:}" TIMEOUT_SECONDS=1000)"
    if [[ "${out}" == exit=0\ * ]] && [ -z "$(field "${out}" REMAINING)" ] && [ ! -e "${SENTINEL}" ]; then
      pass "${label}"
    else
      fail "${label}" "${out}"
      rm -f "${SENTINEL}"
    fi
  done
done

bad_timeouts=(
  'a[$(touch '"${SENTINEL}"')]'
  '$(touch '"${SENTINEL}"')'
  'abc'
  '12abc'
  '-5'
  '1.5'
  ' '
)
for i in "${!bad_timeouts[@]}"; do
  for pair in "check-code:${CHECK_CODE}" "check-ref:${CHECK_REF}" "fallback-code:${FALLBACK_CODE}" "fallback-ref:${FALLBACK_REF}"; do
    label="${pair%%:*}-bad-timeout[${i}]"
    out="$(run_snippet "${MARKER}" "${pair#*:}" "TIMEOUT_SECONDS=${bad_timeouts[$i]}")"
    if [[ "${out}" == exit=0\ * ]] && [ -z "$(field "${out}" REMAINING)" ] && [ ! -e "${SENTINEL}" ]; then
      pass "${label}"
    else
      fail "${label}" "${out}"
      rm -f "${SENTINEL}"
    fi
  done
done

# --- missing marker: no abort under errexit, REMAINING unset -----------------
for pair in "check-code:${CHECK_CODE}" "check-ref:${CHECK_REF}" "fallback-code:${FALLBACK_CODE}" "fallback-ref:${FALLBACK_REF}"; do
  out="$(run_snippet "${TEST_TMPDIR}/no-such-marker" "${pair#*:}" TIMEOUT_SECONDS=1000)"
  if [[ "${out}" == exit=0\ * ]] && [ -z "$(field "${out}" REMAINING)" ]; then
    pass "${pair%%:*}-missing-marker-unset"
  else
    fail "${pair%%:*}-missing-marker-unset" "${out}"
  fi
done

echo
if [ "${FAILURES}" -gt 0 ]; then echo "${FAILURES} test(s) failed"; exit 1; fi
echo "All tests passed"
