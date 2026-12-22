#!/usr/bin/env bash
# bundle-sh-test.sh — Tests for scripts/bundle-sh.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLER="${SCRIPT_DIR}/bundle-sh.sh"
FIXTURES="${SCRIPT_DIR}/test-fixtures/bundle"
TMPDIR="$(mktemp -d)"
FAILURES=0

trap 'rm -rf "${TMPDIR}"' EXIT

assert_eq() {
  local test_name="$1"
  local expected="$2"
  local actual="$3"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL: ${test_name}"
    echo "  expected: ${expected}"
    echo "  actual:   ${actual}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
}

assert_contains() {
  local test_name="$1"
  local needle="$2"
  local haystack="$3"
  if ! printf '%s' "${haystack}" | grep -qF "${needle}"; then
    echo "FAIL: ${test_name}"
    echo "  expected to find: ${needle}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
}

assert_not_contains() {
  local test_name="$1"
  local needle="$2"
  local haystack="$3"
  if printf '%s' "${haystack}" | grep -qF "${needle}"; then
    echo "FAIL: ${test_name}"
    echo "  expected NOT to find: ${needle}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
}

run_bundle_test() {
  local test_name="$1"
  local src="$2"
  local out="${TMPDIR}/${test_name}.sh"

  "${BUNDLER}" -o "${out}" "${src}"
  bash "${out}"
  echo "PASS: ${test_name}-executes"
}

# --- shebang and header ordering ---
OUT="${TMPDIR}/header.sh"
"${BUNDLER}" -o "${OUT}" "${FIXTURES}/simple.src.sh"
HEADER_LINE1="$(sed -n '1p' "${OUT}")"
HEADER_LINE2="$(sed -n '2p' "${OUT}")"
assert_eq "shebang-line-1" "#!/usr/bin/env bash" "${HEADER_LINE1}"
assert_contains "generated-banner-line-2" "GENERATED from simple.src.sh" "${HEADER_LINE2}"

# --- simple bundle executes ---
run_bundle_test "simple" "${FIXTURES}/simple.src.sh"

# --- nested bundle executes ---
run_bundle_test "nested" "${FIXTURES}/nested.src.sh"

# --- cross-dedup: parent sources nested; src also sources nested once ---
OUT="${TMPDIR}/cross-dedup.sh"
"${BUNDLER}" -o "${OUT}" "${FIXTURES}/cross-dedup.src.sh"
CONTENT="$(cat "${OUT}")"
assert_contains "cross-dedup-includes-nested-once" "nested_fn()" "${CONTENT}"
assert_eq "cross-dedup-nested-fn-count" "1" "$(printf '%s' "${CONTENT}" | grep -c '^nested_fn()')"
bash "${OUT}"
echo "PASS: cross-dedup-executes"

# --- dedup: second source becomes comment ---
OUT="${TMPDIR}/dedup.sh"
"${BUNDLER}" -o "${OUT}" "${FIXTURES}/dedup.src.sh"
CONTENT="$(cat "${OUT}")"
assert_contains "dedup-includes-leaf-once" "leaf_fn()" "${CONTENT}"
assert_contains "dedup-already-bundled-comment" "# (already bundled:" "${CONTENT}"
assert_eq "dedup-leaf-fn-count" "1" "$(printf '%s' "${CONTENT}" | grep -c '^leaf_fn()')"
bash "${OUT}"
echo "PASS: dedup-executes"

# --- outside-lib bundle must fail ---
if "${BUNDLER}" -o "${TMPDIR}/outside.sh" "${FIXTURES}/outside-lib.src.sh" 2>/dev/null; then
  echo "FAIL: outside-lib-should-fail"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: outside-lib-should-fail"
fi

# --- quoted source path with inline comment still bundles ---
run_bundle_test "comment-inline" "${FIXTURES}/comment.src.sh"

# --- symlinked lib outside scripts/lib must fail ---
SYMLINK_ROOT="${TMPDIR}/symlink-bundle"
mkdir -p "${SYMLINK_ROOT}/scripts/lib" "${SYMLINK_ROOT}/outside"
printf '%s\n' 'evil_fn() { echo evil; }' > "${SYMLINK_ROOT}/outside/evil.lib.sh"
ln -sf "../../outside/evil.lib.sh" "${SYMLINK_ROOT}/scripts/lib/evil.lib.sh"
cat > "${SYMLINK_ROOT}/scripts/symlink.src.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/evil.lib.sh"
evil_fn
EOF
if "${BUNDLER}" -o "${TMPDIR}/symlink.sh" "${SYMLINK_ROOT}/scripts/symlink.src.sh" 2>/dev/null; then
  echo "FAIL: symlink-lib-should-fail"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: symlink-lib-should-fail"
fi

# --- check-bundle detects drift when mtimes are equal (temp copy only) ---
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DRIFT_ROOT="${TMPDIR}/drift-check"
mkdir -p "${DRIFT_ROOT}"
cp "${REPO_ROOT}/Makefile" "${DRIFT_ROOT}/"
cp -r "${REPO_ROOT}/scripts" "${DRIFT_ROOT}/"
printf '\n# corrupt\n' >> "${DRIFT_ROOT}/scripts/post-code.sh"
touch -r "${DRIFT_ROOT}/scripts/post-code.sh" "${DRIFT_ROOT}/scripts/post-code.src.sh"
if ( cd "${DRIFT_ROOT}" && make check-bundle >/dev/null 2>&1 ); then
  echo "FAIL: check-bundle-should-detect-equal-mtime-drift"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: check-bundle-detects-equal-mtime-drift"
fi

# --- parse-whole-file: a rewrite of the running bundle does not take effect ---
cat > "${TMPDIR}/wrapped.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: parse-whole-file
f="${BASH_SOURCE[0]}"
old="echo orig"; old+="inal"
new="echo repl"; new+="aced"
c="$(cat "${f}"; printf x)"; c="${c%x}"
printf '%s' "${c/"${old}"/"${new}"}" > "${f}"
SRC
printf '# %s\n' "$(printf 'x%.0s' {1..9000})" >> "${TMPDIR}/wrapped.src.sh"
printf 'echo original\n' >> "${TMPDIR}/wrapped.src.sh"
"${BUNDLER}" -o "${TMPDIR}/wrapped.sh" "${TMPDIR}/wrapped.src.sh"
assert_eq "parse-whole-file-opens-group" \
  "{ # bundle-sh: parse-whole-file — the closing brace is the last line" \
  "$(sed -n 3p "${TMPDIR}/wrapped.sh")"
assert_eq "parse-whole-file-closes-group" "$(printf 'exit\n}')" "$(tail -n 2 "${TMPDIR}/wrapped.sh")"
assert_eq "parse-whole-file-runs-original" "original" "$(bash "${TMPDIR}/wrapped.sh")"
assert_contains "parse-whole-file-rewrite-happened" "echo replaced" "$(cat "${TMPDIR}/wrapped.sh")"

# --- sha256 directive ---
SHA_ROOT="${TMPDIR}/sha-test"
mkdir -p "${SHA_ROOT}/scripts" "${SHA_ROOT}/outside"
printf 'companion payload\n' > "${SHA_ROOT}/scripts/helper.py"
printf 'outside payload\n' > "${SHA_ROOT}/outside/escape.py"
EXPECTED_SHA="$({ sha256sum "${SHA_ROOT}/scripts/helper.py" 2>/dev/null || shasum -a 256 "${SHA_ROOT}/scripts/helper.py"; } | awk '{print $1}')"
cat > "${SHA_ROOT}/scripts/embed.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: sha256 HELPER_SHA helper.py
printf '%s\n' "${HELPER_SHA}"
SRC
"${BUNDLER}" -o "${SHA_ROOT}/scripts/embed.sh" "${SHA_ROOT}/scripts/embed.src.sh"
assert_eq "sha256-directive-embeds-hash" "${EXPECTED_SHA}" "$(bash "${SHA_ROOT}/scripts/embed.sh")"

cat > "${SHA_ROOT}/scripts/missing.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: sha256 BAD_SHA nope.py
SRC
if "${BUNDLER}" -o "${SHA_ROOT}/scripts/missing.sh" "${SHA_ROOT}/scripts/missing.src.sh" 2>/dev/null; then
  echo "FAIL: sha256-directive-missing-file-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: sha256-directive-missing-file-fails"
fi

cat > "${SHA_ROOT}/scripts/escape.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: sha256 BAD_SHA ../outside/escape.py
SRC
if "${BUNDLER}" -o "${SHA_ROOT}/scripts/escape.sh" "${SHA_ROOT}/scripts/escape.src.sh" 2>/dev/null; then
  echo "FAIL: sha256-directive-outside-dir-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: sha256-directive-outside-dir-fails"
fi

# --- embed directive ---
printf 'line 1 $VAR `cmd` \\ "quotes" '\''single'\''\n\nline 3 }\n' > "${SHA_ROOT}/scripts/embed-src.py"
EMBED_EXPECTED_SHA="$({ sha256sum "${SHA_ROOT}/scripts/embed-src.py" 2>/dev/null || shasum -a 256 "${SHA_ROOT}/scripts/embed-src.py"; } | awk '{print $1}')"
cat > "${SHA_ROOT}/scripts/embed-fn.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: embed emit_helper embed-src.py
emit_helper
SRC
"${BUNDLER}" -o "${SHA_ROOT}/scripts/embed-fn.sh" "${SHA_ROOT}/scripts/embed-fn.src.sh"
EMBED_ACTUAL_SHA="$(bash "${SHA_ROOT}/scripts/embed-fn.sh" | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}')"
assert_eq "embed-directive-reproduces-file" "${EMBED_EXPECTED_SHA}" "${EMBED_ACTUAL_SHA}"

printf 'no trailing newline' > "${SHA_ROOT}/scripts/no-nl.py"
cat > "${SHA_ROOT}/scripts/embed-nonl.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: embed emit_nonl no-nl.py
SRC
if "${BUNDLER}" -o "${SHA_ROOT}/scripts/embed-nonl.sh" "${SHA_ROOT}/scripts/embed-nonl.src.sh" 2>/dev/null; then
  echo "FAIL: embed-directive-missing-newline-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: embed-directive-missing-newline-fails"
fi

printf 'has\0nul\n' > "${SHA_ROOT}/scripts/with-nul.py"
cat > "${SHA_ROOT}/scripts/embed-nul.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: embed emit_nul with-nul.py
SRC
if "${BUNDLER}" -o "${SHA_ROOT}/scripts/embed-nul.sh" "${SHA_ROOT}/scripts/embed-nul.src.sh" 2>/dev/null; then
  echo "FAIL: embed-directive-nul-byte-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: embed-directive-nul-byte-fails"
fi

mkdir -p "${SHA_ROOT}/fakehash"
printf '#!/bin/sh\necho "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  $1"\n' > "${SHA_ROOT}/fakehash/sha256sum"
printf '#!/bin/sh\necho "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  $3"\n' > "${SHA_ROOT}/fakehash/shasum"
chmod +x "${SHA_ROOT}/fakehash/sha256sum" "${SHA_ROOT}/fakehash/shasum"
printf 'ok\nBUNDLE_EMBED_0123456789abcdef\nend\n' > "${SHA_ROOT}/scripts/delim-hit.py"
cat > "${SHA_ROOT}/scripts/embed-delim.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: embed emit_delim delim-hit.py
SRC
if PATH="${SHA_ROOT}/fakehash:${PATH}" "${BUNDLER}" -o "${SHA_ROOT}/scripts/embed-delim.sh" "${SHA_ROOT}/scripts/embed-delim.src.sh" 2>/dev/null; then
  echo "FAIL: embed-directive-delimiter-collision-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: embed-directive-delimiter-collision-fails"
fi

cat > "${SHA_ROOT}/scripts/embed-escape.src.sh" <<'SRC'
#!/bin/bash
# bundle-sh: embed emit_esc ../outside/escape.py
SRC
if "${BUNDLER}" -o "${SHA_ROOT}/scripts/embed-escape.sh" "${SHA_ROOT}/scripts/embed-escape.src.sh" 2>/dev/null; then
  echo "FAIL: embed-directive-outside-dir-fails"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: embed-directive-outside-dir-fails"
fi

# --- credentialed scripts start with #!/bin/bash ---
shebangs=""
for s in post-code post-fix validate-code-output; do
  for f in "${SCRIPT_DIR}/${s}.src.sh" "${SCRIPT_DIR}/${s}.sh"; do
    first="<missing>"
    { IFS= read -r first < "${f}"; } 2>/dev/null || true
    [[ "${first}" == "#!/bin/bash" ]] || shebangs="${shebangs}${f##*/}:${first} "
  done
done
assert_eq "credentialed-scripts-start-with-bin-bash" "" "${shebangs}"

mkdir -p "${TMPDIR}/plant-bash" "${TMPDIR}/plant-home" "${TMPDIR}/plant-run"
printf '#!/bin/sh\necho planted >> "%s"\nexec "%s" "$@"\n' "${TMPDIR}/plant-bash.log" "${BASH}" \
  > "${TMPDIR}/plant-bash/bash"
chmod +x "${TMPDIR}/plant-bash/bash"
for s in post-code post-fix validate-code-output; do
  ( cd "${TMPDIR}/plant-run" && env -i HOME="${TMPDIR}/plant-home" PATH="${TMPDIR}/plant-bash" \
      REPO_FULL_NAME=o/r FULLSEND_FORGE=github "${SCRIPT_DIR}/${s}.sh" ) >/dev/null 2>&1 || true
done
assert_eq "direct-start-ignores-bash-on-path" "" "$(cat "${TMPDIR}/plant-bash.log" 2>/dev/null || true)"

# --- missing library fails ---
if "${BUNDLER}" -o "${TMPDIR}/bad.sh" "${SCRIPT_DIR}/does-not-exist.src.sh" 2>/dev/null; then
  echo "FAIL: missing-src-should-fail"
  FAILURES=$((FAILURES + 1))
else
  echo "PASS: missing-src-should-fail"
fi

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All bundle-sh tests passed"
