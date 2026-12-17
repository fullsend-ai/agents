#!/usr/bin/env bash
# lint-harnesses-test.sh — Tests for scripts/lint-harnesses.sh.
#
# Stubs `fullsend` through FULLSEND_BIN so the tests need no fullsend
# install. The stub records each --fullsend-dir and the config.yaml it
# saw, and fails on demand.
#
# Run from the repo root:
#   bash scripts/lint-harnesses-test.sh
#
# Integrated into Makefile's script-test target.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SUT="${SCRIPT_DIR}/lint-harnesses.sh"
FAILURES=0

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

stub="${tmp}/fullsend"
cat > "${stub}" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
dir=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[$i]}" = "--fullsend-dir" ]; then dir="${args[$((i + 1))]}"; fi
done
n=$(( $(ls "${STUB_LOG}" | wc -l) + 1 ))
mkdir -p "${STUB_LOG}/${n}"
printf '%s\n' "$@" > "${STUB_LOG}/${n}/args"
cp "${dir}/config.yaml" "${STUB_LOG}/${n}/config.yaml"
if [ "${STUB_FAIL_CALL:-0}" = "${n}" ]; then exit 1; fi
STUB
chmod +x "${stub}"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

run_sut() {
  local log="$1"; shift
  mkdir -p "${log}"
  STUB_LOG="${log}" FULLSEND_BIN="${stub}" bash "${SUT}" "$@" > "${log}.out" 2>&1
}

# --- both lints run, the second registers every published harness ---
log="${tmp}/ok"
if run_sut "${log}" --offline; then
  pass "lint-harnesses-exit-zero"
else
  fail "lint-harnesses-exit-zero (output: $(cat "${log}.out"))"
fi

if [ -d "${log}/1" ] && [ -d "${log}/2" ] && [ ! -d "${log}/3" ]; then
  pass "lint-harnesses-runs-two-lints"
else
  fail "lint-harnesses-runs-two-lints"
fi

if cmp -s "${log}/1/config.yaml" "${REPO_ROOT}/config.yaml"; then
  pass "lint-harnesses-first-lint-uses-root-config"
else
  fail "lint-harnesses-first-lint-uses-root-config"
fi

missing=""
for f in "${REPO_ROOT}"/harness/*.yaml "${REPO_ROOT}"/harness/*.yml; do
  [ -e "${f}" ] || continue
  grep -qxF "  - source: harness/${f##*/}" "${log}/2/config.yaml" || missing="${missing} ${f##*/}"
done
if [ -z "${missing}" ]; then
  pass "lint-harnesses-registers-every-harness"
else
  fail "lint-harnesses-registers-every-harness (missing:${missing})"
fi

if grep -qxF "  - source: harness/scribe.yaml" "${log}/2/config.yaml"; then
  pass "lint-harnesses-registers-scribe"
else
  fail "lint-harnesses-registers-scribe"
fi

if grep -q '^  - source: eval/' "${log}/2/config.yaml"; then
  fail "lint-harnesses-no-eval-overlays"
else
  pass "lint-harnesses-no-eval-overlays"
fi

header_root="$(awk '/^agents:/ { exit } { print }' "${REPO_ROOT}/config.yaml")"
header_copy="$(awk '/^agents:/ { exit } { print }' "${log}/2/config.yaml")"
if [ "${header_root}" = "${header_copy}" ]; then
  pass "lint-harnesses-keeps-root-header"
else
  fail "lint-harnesses-keeps-root-header"
fi

if grep -qxF -- "--offline" "${log}/1/args" && grep -qxF -- "--offline" "${log}/2/args"; then
  pass "lint-harnesses-forwards-flags"
else
  fail "lint-harnesses-forwards-flags"
fi

# --- a failing lint fails the script ---
for call in 1 2; do
  log="${tmp}/fail${call}"
  if STUB_FAIL_CALL="${call}" run_sut "${log}"; then
    fail "lint-harnesses-fails-when-lint-${call}-fails"
  else
    pass "lint-harnesses-fails-when-lint-${call}-fails"
  fi
done

if [ "${FAILURES}" -ne 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All lint-harnesses tests passed"
