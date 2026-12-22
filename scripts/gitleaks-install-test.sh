#!/usr/bin/env bash
# gitleaks-install-test.sh — Tests for scripts/lib/gitleaks-install.lib.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAILURES=0

# shellcheck source=lib/gate-run.lib.sh
source "${SCRIPT_DIR}/lib/gate-run.lib.sh"
# shellcheck source=lib/clean-room.lib.sh
source "${SCRIPT_DIR}/lib/clean-room.lib.sh"
# shellcheck source=lib/gitleaks-install.lib.sh
source "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh"

# ---------------------------------------------------------------------------
# resolve_platform tests
# ---------------------------------------------------------------------------
run_platform_test() {
  local test_name="$1" mock_os="$2" mock_arch="$3" expected="$4" tmpdir actual
  tmpdir="$(mktemp -d)"
  cat > "${tmpdir}/uname" <<MOCKEOF
#!/bin/bash
case "\$1" in
  (-s) echo "${mock_os}" ;;
  (-m) echo "${mock_arch}" ;;
  (*) exit 1 ;;
esac
MOCKEOF
  chmod +x "${tmpdir}/uname"
  # shellcheck disable=SC2123
  actual="$(PATH="${tmpdir}:${PATH}" resolve_platform 2>/dev/null || echo "ERROR")"
  rm -rf "${tmpdir}"
  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name} — expected '${expected}', got '${actual}'"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
}

run_platform_test "linux-x86_64"  "Linux"  "x86_64"  "linux_x64"
run_platform_test "linux-amd64"   "Linux"  "amd64"   "linux_x64"
run_platform_test "linux-aarch64" "Linux"  "aarch64" "linux_arm64"
run_platform_test "linux-arm64"   "Linux"  "arm64"   "linux_arm64"
run_platform_test "darwin-x86_64" "Darwin" "x86_64"  "darwin_x64"
run_platform_test "darwin-arm64"  "Darwin" "arm64"   "darwin_arm64"
run_platform_test "unsupported-os" "FreeBSD" "x86_64" "ERROR"
run_platform_test "unsupported-arch" "Linux" "riscv64" "ERROR"

# ---------------------------------------------------------------------------
# gitleaks_sha256 & verify_checksum tests
# ---------------------------------------------------------------------------
run_checksum_test() {
  local test_name="$1" platform="$2" expect_success="$3" actual="" rc=0
  actual="$(gitleaks_sha256 "${platform}" 2>/dev/null)" || rc=$?
  if [ "${expect_success}" = "yes" ]; then
    if [ "${rc}" -ne 0 ] || [ "${#actual}" -ne 64 ]; then
      echo "FAIL: ${test_name}"; FAILURES=$((FAILURES + 1)); return
    fi
  elif [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name}"; FAILURES=$((FAILURES + 1)); return
  fi
  echo "PASS: ${test_name}"
}

run_checksum_test "checksum-linux-x64"    "linux_x64"    "yes"
run_checksum_test "checksum-linux-arm64"  "linux_arm64"  "yes"
run_checksum_test "checksum-darwin-x64"   "darwin_x64"   "yes"
run_checksum_test "checksum-darwin-arm64" "darwin_arm64" "yes"
run_checksum_test "checksum-unknown"      "freebsd_x64"  "no"

KNOWN_CONTENT="gitleaks-test-content"
KNOWN_HASH="$(printf '%s' "${KNOWN_CONTENT}" | { command -p sha256sum 2>/dev/null || command -p shasum -a 256; } | awk '{print $1}')"
tmpf="$(mktemp)"; printf '%s' "${KNOWN_CONTENT}" > "${tmpf}"
if verify_checksum "${tmpf}" "${KNOWN_HASH}" >/dev/null 2>&1; then echo "PASS: verify-valid-checksum"; else echo "FAIL: verify-valid-checksum"; FAILURES=$((FAILURES + 1)); fi
if ! verify_checksum "${tmpf}" "0000000000000000000000000000000000000000000000000000000000000000" >/dev/null 2>&1; then echo "PASS: verify-invalid-checksum"; else echo "FAIL: verify-invalid-checksum"; FAILURES=$((FAILURES + 1)); fi
rm -f "${tmpf}"

# ---------------------------------------------------------------------------
# install_gitleaks trust and cached tarball tests
# ---------------------------------------------------------------------------
run_install_version_test() {
  local test_name="$1" local_ver="$2" path_ver="$3" expect_success="$4" vouch="${5:-}"
  local tmpdir rc=0 prior_home="${HOME}" prior_path="${PATH}"
  tmpdir="$(mktemp -d)"
  mkdir -p "${tmpdir}/bin" "${tmpdir}/home/.local/bin"
  cat > "${tmpdir}/bin/gitleaks" <<EOF
#!/usr/bin/env bash
if [ "\$1" = version ]; then echo "${path_ver}"; else exit 0; fi
EOF
  cat > "${tmpdir}/home/.local/bin/gitleaks" <<EOF
#!/usr/bin/env bash
if [ "\$1" = version ]; then echo "${local_ver}"; else exit 0; fi
EOF
  printf '#!/bin/sh\nexit 1\n' > "${tmpdir}/bin/curl"
  chmod +x "${tmpdir}/bin/gitleaks" "${tmpdir}/home/.local/bin/gitleaks" "${tmpdir}/bin/curl"

  HOME="${tmpdir}/home" PATH="${tmpdir}/bin:${PATH}"
  export HOME PATH
  export TRUSTED_TOOLS_TEST_DIRS="" TRUSTED_TOOLS_TEST_HARNESS=agents-test-lib
  if [ "${vouch}" = vouch ]; then TRUSTED_TOOLS_TEST_DIRS="${tmpdir}"; fi
  _cr_build_trusted_path "${PATH}" "${HOME}"
  _GITLEAKS_TRUSTED_BIN=""
  GITLEAKS_BIN=""
  install_gitleaks >/dev/null 2>&1 || rc=$?
  HOME="${prior_home}" PATH="${prior_path}" TRUSTED_TOOLS_TEST_DIRS=""
  export HOME PATH TRUSTED_TOOLS_TEST_DIRS
  _cr_build_trusted_path "${PATH}" "${HOME}"
  if [ "${expect_success}" = yes ]; then
    if [ "${rc}" -eq 0 ] && [ "${GITLEAKS_BIN:-}" = "${tmpdir}/bin/gitleaks" ]; then
      echo "PASS: ${test_name}"
    else
      echo "FAIL: ${test_name} — rc=${rc} bin='${GITLEAKS_BIN:-}'"
      FAILURES=$((FAILURES + 1))
    fi
  elif [ "${rc}" -eq 0 ]; then
    echo "FAIL: ${test_name} — accepted binary it should have rejected"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: ${test_name}"
  fi
  rm -rf "${tmpdir}"
}

run_install_version_test "install-rejects-unpinned-local-binary" "${GITLEAKS_VERSION}" "0.0.0" no
run_install_version_test "install-rejects-version-matched-writable-path-binary" "" "${GITLEAKS_VERSION}" no
run_install_version_test "install-uses-version-matched-trusted-path-binary" "" "${GITLEAKS_VERSION}" yes vouch
run_install_version_test "install-rejects-wrong-version-path-binary" "" "0.0.0" no

# Cached tarball matching pinned checksum is extracted without downloading;
# deleting or corrupting the cached tarball triggers a re-download and verify.
run_cached_tarball_tests() {
  local tmpdir platform tb tb_sha rc=0 bin=""
  tmpdir="$(mktemp -d)"
  platform="$(resolve_platform)"
  mkdir -p "${tmpdir}/stage" "${tmpdir}/orig-home/.cache/fullsend" "${tmpdir}/priv1" "${tmpdir}/priv2" "${tmpdir}/bin"
  printf '#!/bin/sh\n[ "$1" = version ] && echo %s\n' "${GITLEAKS_VERSION}" > "${tmpdir}/stage/gitleaks"
  chmod +x "${tmpdir}/stage/gitleaks"
  tb="${tmpdir}/orig-home/.cache/fullsend/gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz"
  tar czf "${tb}" -C "${tmpdir}/stage" gitleaks
  tb_sha="$(trusted_sha256 "${tb}")"
  cp "${tb}" "${tmpdir}/upstream.tar.gz"

  # Mock curl fails on first test (proving no download), succeeds on second (proving re-download).
  cat > "${tmpdir}/bin/curl" <<EOF
#!/bin/sh
echo "curl-called" >> "${tmpdir}/curl.log"
if [ -f "${tmpdir}/allow-curl" ]; then
  out=""
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "-o" ]; then out="\$2"; shift 2; else shift; fi
  done
  cp "${tmpdir}/upstream.tar.gz" "\${out}"
  exit 0
fi
exit 1
EOF
  chmod +x "${tmpdir}/bin/curl"

  bin="$(
    _CLEAN_ROOM_HOME="${tmpdir}/orig-home" HOME="${tmpdir}/priv1" PATH="${tmpdir}/bin:${PATH}" \
    TRUSTED_TOOLS_PATH="" _GITLEAKS_TRUSTED_BIN="" \
    bash -c '
      source "$1"; source "$2"; source "$3"
      TEST_SHA="$4"
      gitleaks_sha256() { echo "${TEST_SHA}"; }
      TRUSTED_TOOLS_PATH=""
      install_gitleaks >/dev/null
      gitleaks_bin
    ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" \
        "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh" "${tb_sha}" 2>/dev/null
  )" || rc=$?
  if [ "${rc}" -eq 0 ] && [ "${bin}" = "${tmpdir}/priv1/.gitleaks-bin/gitleaks" ] && [ ! -s "${tmpdir}/curl.log" ]; then
    echo "PASS: install-uses-cached-tarball-matching-pinned-hash"
  else
    echo "FAIL: install-uses-cached-tarball-matching-pinned-hash — rc=${rc} bin=${bin}"
    FAILURES=$((FAILURES + 1))
  fi

  # Corrupt/delete the cached tarball, enter new private HOME (after barrier), allow curl:
  # gitleaks_bin must re-download, verify checksum, and extract.
  rm -f "${tb}"
  touch "${tmpdir}/allow-curl"
  rc=0
  bin="$(
    _CLEAN_ROOM_HOME="${tmpdir}/orig-home" HOME="${tmpdir}/priv2" PATH="${tmpdir}/bin:${PATH}" \
    bash -c '
      source "$1"; source "$2"; source "$3"
      TEST_SHA="$4"
      gitleaks_sha256() { echo "${TEST_SHA}"; }
      TRUSTED_TOOLS_PATH="" _GITLEAKS_TRUSTED_BIN=""
      gitleaks_bin
    ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" \
        "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh" "${tb_sha}" 2>/dev/null
  )" || rc=$?
  if [ "${rc}" -eq 0 ] && [ "${bin}" = "${tmpdir}/priv2/.gitleaks-bin/gitleaks" ] && [ -s "${tmpdir}/curl.log" ]; then
    echo "PASS: gitleaks-bin-redownloads-when-cache-deleted"
  else
    echo "FAIL: gitleaks-bin-redownloads-when-cache-deleted — rc=${rc} bin=${bin}"
    FAILURES=$((FAILURES + 1))
  fi

  # Pre-planted symlink at predictable cache .tmp.<pid> is never followed
  printf 'target-original\n' > "${tmpdir}/target"
  rm -f "${tb}"
  rc=0
  _CLEAN_ROOM_HOME="${tmpdir}/orig-home" HOME="${tmpdir}/priv3" PATH="${tmpdir}/bin:${PATH}" \
  bash -c '
    source "$1"; source "$2"; source "$3"
    TEST_SHA="$4"
    gitleaks_sha256() { echo "${TEST_SHA}"; }
    TRUSTED_TOOLS_PATH="" _GITLEAKS_TRUSTED_BIN=""
    ln -sf "$5" "$6.tmp.$$"
    gitleaks_bin >/dev/null
  ' _ "${SCRIPT_DIR}/lib/gate-run.lib.sh" "${SCRIPT_DIR}/lib/clean-room.lib.sh" \
      "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh" "${tb_sha}" "${tmpdir}/target" "${tb}" 2>/dev/null || rc=$?
  if [ "${rc}" -eq 0 ] && [ "$(cat "${tmpdir}/target")" = "target-original" ]; then
    echo "PASS: gitleaks-bin-ignores-predictable-tmp-symlink"
  else
    echo "FAIL: gitleaks-bin-ignores-predictable-tmp-symlink (rc=${rc})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${tmpdir}"
}
run_cached_tarball_tests

# ---------------------------------------------------------------------------
# verify_checksum ignores planted hash tools on PATH
# ---------------------------------------------------------------------------
run_intact_hash_tool_test() {
  local tmpdir prior_path="${PATH}" rc=0 good_sha=""
  tmpdir="$(mktemp -d)"
  mkdir -p "${tmpdir}/bin"
  printf 'original\n' > "${tmpdir}/tb"
  good_sha="$(trusted_sha256 "${tmpdir}/tb")"
  printf 'replaced\n' > "${tmpdir}/tb"
  printf '#!/bin/sh\necho "%s  $1"\n' "${good_sha}" > "${tmpdir}/bin/sha256sum"
  printf '#!/bin/sh\necho "%s  $3"\n' "${good_sha}" > "${tmpdir}/bin/shasum"
  chmod +x "${tmpdir}/bin/sha256sum" "${tmpdir}/bin/shasum"
  PATH="${tmpdir}/bin:${PATH}"
  verify_checksum "${tmpdir}/tb" "${good_sha}" >/dev/null 2>&1 || rc=$?
  PATH="${prior_path}"
  rm -rf "${tmpdir}"
  if [ "${rc}" -ne 0 ]; then echo "PASS: intact-check-ignores-path-hash-tools"
  else echo "FAIL: intact-check-ignores-path-hash-tools"; FAILURES=$((FAILURES + 1)); fi
}
run_intact_hash_tool_test

# ---------------------------------------------------------------------------
# Version & function drift guards
# ---------------------------------------------------------------------------
for script in post-code post-fix; do
  src_file="${SCRIPT_DIR}/${script}.src.sh"
  [ -f "${src_file}" ] || continue
  if grep -q 'GITLEAKS_VERSION="[^"]*"' "${src_file}"; then
    echo "FAIL: version-not-in-src-${script}"; FAILURES=$((FAILURES + 1))
  else
    echo "PASS: version-not-in-src-${script}"
  fi
done

if grep -q 'GITLEAKS_VERSION="[^"]*"' "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh"; then
  echo "PASS: version-in-lib"
else
  echo "FAIL: version-in-lib"; FAILURES=$((FAILURES + 1))
fi

for script in post-code post-fix; do
  bundled="${SCRIPT_DIR}/${script}.sh"
  [ -f "${bundled}" ] || continue
  for func in resolve_platform gitleaks_sha256 verify_checksum install_gitleaks gitleaks_bin gitleaks_code_scan gitleaks_range_scan; do
    if grep -q "${func}" "${bundled}"; then echo "PASS: bundled-has-${func}-${script}"
    else echo "FAIL: bundled-has-${func}-${script}"; FAILURES=$((FAILURES + 1)); fi
  done
done

# ---------------------------------------------------------------------------
# gitleaks_range_scan: base config/ignore, ignores agent config & -diff,
# relative extend not from worktree, git failure fails scan.
# ---------------------------------------------------------------------------
gl_real=""
gl_dl_home=""
if gl_cand="$(type -P gitleaks 2>/dev/null || true)" \
   && [ -n "${gl_cand}" ] && [ -x "${gl_cand}" ] \
   && "${gl_cand}" version 2>/dev/null | grep -q '^v\{0,1\}8\.'; then
  gl_real="${gl_cand}"
else
  gl_dl_home="$(mktemp -d)"
  gl_orig_home="${HOME}"
  if gl_cand="$(_CLEAN_ROOM_HOME="${gl_orig_home}" HOME="${gl_dl_home}" _GITLEAKS_TRUSTED_BIN="" gitleaks_bin 2>/dev/null)" \
     && [ -n "${gl_cand}" ] && [ -x "${gl_cand}" ]; then
    gl_real="${gl_cand}"
  fi
fi
if [ -n "${gl_real}" ]; then
  _GITLEAKS_TRUSTED_BIN="${gl_real}"
  glr="$(mktemp -d)"
  gl_digits=012345678
  gl_token="token = \"ghp_${gl_digits}${gl_digits}${gl_digits}${gl_digits}\""
  (
    set -e
    cd "${glr}"
    git init -q -b main
    git config user.name t && git config user.email t@e && git config core.hooksPath /dev/null
    printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ["fixtures/"]\n' > .gitleaks.toml
    git add .gitleaks.toml && git commit -q -m base
    git rev-parse HEAD > ../gl-base-$$
    mkdir fixtures && printf '%s\n' "${gl_token}" > fixtures/sample.py
    git add fixtures && git commit -q -m fixture
  ) >/dev/null 2>&1
  gl_base="$(cat "${glr}/../gl-base-$$")"

  gl_fixture_rc=0
  (cd "${glr}" && TRUSTED_TARGET_SHA="${gl_base}" gitleaks_range_scan "${gl_base}..HEAD") >/dev/null 2>&1 || gl_fixture_rc=$?
  if [ "${gl_fixture_rc}" -eq 0 ]; then echo "PASS: history-scan-keeps-base-allowlist"
  else echo "FAIL: history-scan-keeps-base-allowlist (rc ${gl_fixture_rc})"; FAILURES=$((FAILURES + 1)); fi

  (
    set -e
    cd "${glr}"
    gl_head="$(git rev-parse HEAD)"
    printf '%s\n' "${gl_token}" > app.py
    git add app.py && git commit -q -m app
    fp="$({ "${gl_real}" detect --source . --log-opts="${gl_head}..HEAD" --report-format json --report-path /dev/stdout 2>/dev/null || true; } | jq -r '.[0].Fingerprint')"
    git reset -q --soft "${gl_head}"
    printf '%s\n' "${fp}" > .gitleaksignore
    printf '[extend]\nuseDefault = true\n[allowlist]\npaths = [".*"]\n' > .gitleaks.toml
    printf '* -diff\n' > .gitattributes
    git add app.py .gitleaksignore .gitleaks.toml .gitattributes && git commit -q -m app
  ) >/dev/null 2>&1

  gl_agent_rc=0
  (cd "${glr}" && TRUSTED_TARGET_SHA="${gl_base}" gitleaks_range_scan "${gl_base}..HEAD") >/dev/null 2>&1 || gl_agent_rc=$?
  gl_plain_rc=0
  (cd "${glr}" && "${gl_real}" detect --source . --log-opts="${gl_base}..HEAD" --redact) >/dev/null 2>&1 || gl_plain_rc=$?
  if [ "${gl_plain_rc}" -eq 0 ] && [ "${gl_agent_rc}" -ne 0 ]; then
    echo "PASS: history-scan-ignores-agent-config"
  else
    echo "FAIL: history-scan-ignores-agent-config (plain=${gl_plain_rc} agent=${gl_agent_rc})"
    FAILURES=$((FAILURES + 1))
  fi

  glx="$(mktemp -d)"
  (
    set -e
    cd "${glx}"
    git init -q -b main
    git config user.name t && git config user.email t@e && git config core.hooksPath /dev/null
    printf '[extend]\npath = "extra.toml"\n[[rules]]\nid = "sample"\nregex = "ghp_[0-9]{36}"\n' > .gitleaks.toml
    git add .gitleaks.toml && git commit -q -m base
    git rev-parse HEAD > ../glx-base-$$
    printf '%s\n' "${gl_token}" > app.py
    git add app.py && git commit -q -m app
    printf '[allowlist]\npaths = [".*"]\n' > extra.toml
  ) >/dev/null 2>&1
  glx_base="$(cat "${glx}/../glx-base-$$")"
  glx_rc=0
  (cd "${glx}" && TRUSTED_TARGET_SHA="${glx_base}" gitleaks_range_scan "${glx_base}..HEAD") >/dev/null 2>&1 || glx_rc=$?
  if [ "${glx_rc}" -ne 0 ]; then echo "PASS: history-scan-extend-not-from-worktree"
  else echo "FAIL: history-scan-extend-not-from-worktree"; FAILURES=$((FAILURES + 1)); fi

  glf_rc=0
  (cd "${glr}" && TRUSTED_TARGET_SHA="${gl_base}" gitleaks_range_scan "no-such-revision..HEAD") >/dev/null 2>&1 || glf_rc=$?
  if [ "${glf_rc}" -ne 0 ]; then echo "PASS: history-scan-git-failure-fails-scan"
  else echo "FAIL: history-scan-git-failure-fails-scan"; FAILURES=$((FAILURES + 1)); fi

  # Untracked worktree .gitleaksignore with global fingerprint (file:rule:line) must not hide findings
  glu="$(mktemp -d)"
  (
    set -e
    cd "${glu}"
    git init -q -b main
    git config user.name t && git config user.email t@e && git config core.hooksPath /dev/null
    echo base > README.md && git add README.md && git commit -q -m base
    git rev-parse HEAD > ../glu-base-$$
    printf '%s\n' "${gl_token}" > app.py && git add app.py && git commit -q -m app
    printf 'app.py:github-pat:1\n' > .gitleaksignore
  ) >/dev/null 2>&1
  glu_base="$(cat "${glu}/../glu-base-$$")"
  glu_rc=0
  (cd "${glu}" && TRUSTED_TARGET_SHA="${glu_base}" gitleaks_range_scan "${glu_base}..HEAD") >/dev/null 2>&1 || glu_rc=$?
  if [ "${glu_rc}" -ne 0 ]; then echo "PASS: history-scan-ignores-untracked-global-gitleaksignore"
  else echo "FAIL: history-scan-ignores-untracked-global-gitleaksignore"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${glu}" "${glu}/../glu-base-$$"

  # --- [extend] path and symlink target-branch config tests (real gitleaks) ---
  _mk_ext_repo() {
    local d="$1"
    mkdir -p "${d}"
    (
      set -e
      cd "${d}"
      git init -q -b main
      git config user.name t && git config user.email t@e && git config core.hooksPath /dev/null
    ) >/dev/null 2>&1
  }

  _has_finding_out() {
    printf '%s\n' "$1" | grep -qF "leaks found" && ! printf '%s\n' "$1" | grep -qF "Failed to load config"
  }
  # _has_cfg_err <rc> <output> <text>: configuration-error exit code, the
  # output names the file, and gitleaks never ran.
  _has_cfg_err() {
    [ "$1" -eq "${GITLEAKS_CONFIG_ERROR_RC}" ] && printf '%s\n' "$2" | grep -qF -- "$3" \
      && ! printf '%s\n' "$2" | grep -qF "leaks found"
  }

  _run_extend_path_tests() {
  local custom_secret="MYCUSTOM_SECRET_VALUE_9876543210"
  local custom_rule='[[rules]]
id = "custom-only"
regex = "MYCUSTOM_SECRET_VALUE_[0-9]{10}"'

  # 1 & 2: history-scan-extend-path-rule-finds-secret & history-scan-extend-path-clean-change-passes
  local ge1="" ge1_base="" ge1_rc=0 ge1_clean_rc=0 ge1_out=""
  ge1="$(mktemp -d)"
  _mk_ext_repo "${ge1}"
  printf '[extend]\npath = "extra.toml"\n' > "${ge1}/.gitleaks.toml"
  printf '%s\n' "${custom_rule}" > "${ge1}/extra.toml"
  git -C "${ge1}" add .gitleaks.toml extra.toml && git -C "${ge1}" commit -q -m base
  ge1_base="$(git -C "${ge1}" rev-parse HEAD)"
  printf 'harmless = 1\n' > "${ge1}/clean.py"
  git -C "${ge1}" add clean.py && git -C "${ge1}" commit -q -m clean
  (cd "${ge1}" && TRUSTED_TARGET_SHA="${ge1_base}" gitleaks_range_scan "${ge1_base}..HEAD") >/dev/null 2>&1 || ge1_clean_rc=$?
  if [ "${ge1_clean_rc}" -eq 0 ]; then echo "PASS: history-scan-extend-path-clean-change-passes"
  else echo "FAIL: history-scan-extend-path-clean-change-passes (rc=${ge1_clean_rc})"; FAILURES=$((FAILURES + 1)); fi

  printf 'val = "%s"\n' "${custom_secret}" > "${ge1}/secret.py"
  git -C "${ge1}" add secret.py && git -C "${ge1}" commit -q -m secret
  ge1_out="$(cd "${ge1}" && TRUSTED_TARGET_SHA="${ge1_base}" gitleaks_range_scan "${ge1_base}..HEAD" 2>&1)" || ge1_rc=$?
  if [ "${ge1_rc}" -eq 1 ] && _has_finding_out "${ge1_out}"; then echo "PASS: history-scan-extend-path-rule-finds-secret"
  else echo "FAIL: history-scan-extend-path-rule-finds-secret (rc=${ge1_rc} out=${ge1_out})"; FAILURES=$((FAILURES + 1)); fi

  # 3: history-scan-extend-path-ignores-checkout-copy
  printf '[allowlist]\npaths = [".*"]\n' > "${ge1}/extra.toml"
  git -C "${ge1}" add extra.toml && git -C "${ge1}" commit -q -m "agent overrides extra"
  printf '[allowlist]\npaths = [".*"]\n' > "${ge1}/extra.toml"
  local ge1_ovr_rc=0 ge1_ovr_out=""
  ge1_ovr_out="$(cd "${ge1}" && TRUSTED_TARGET_SHA="${ge1_base}" gitleaks_range_scan "${ge1_base}..HEAD" 2>&1)" || ge1_ovr_rc=$?
  if [ "${ge1_ovr_rc}" -ne 0 ] && _has_finding_out "${ge1_ovr_out}"; then echo "PASS: history-scan-extend-path-ignores-checkout-copy"
  else echo "FAIL: history-scan-extend-path-ignores-checkout-copy (rc=${ge1_ovr_rc} out=${ge1_ovr_out})"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${ge1}"

  # 4: history-scan-extend-path-subdir-single-quotes
  local ge2="" ge2_base="" ge2_clean_rc=0 ge2_bad_rc=0 ge2_bad_out=""
  ge2="$(mktemp -d)"
  _mk_ext_repo "${ge2}"
  mkdir -p "${ge2}/ci/rules"
  printf "[extend]\npath = 'ci/rules/extra.toml' # comment\n" > "${ge2}/.gitleaks.toml"
  printf '%s\n' "${custom_rule}" > "${ge2}/ci/rules/extra.toml"
  git -C "${ge2}" add .gitleaks.toml ci/rules/extra.toml && git -C "${ge2}" commit -q -m base
  ge2_base="$(git -C "${ge2}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge2}/ok.py"
  git -C "${ge2}" add ok.py && git -C "${ge2}" commit -q -m clean
  (cd "${ge2}" && TRUSTED_TARGET_SHA="${ge2_base}" gitleaks_range_scan "${ge2_base}..HEAD") >/dev/null 2>&1 || ge2_clean_rc=$?
  printf 'val = "%s"\n' "${custom_secret}" > "${ge2}/bad.py"
  git -C "${ge2}" add bad.py && git -C "${ge2}" commit -q -m bad
  ge2_bad_out="$(cd "${ge2}" && TRUSTED_TARGET_SHA="${ge2_base}" gitleaks_range_scan "${ge2_base}..HEAD" 2>&1)" || ge2_bad_rc=$?
  if [ "${ge2_clean_rc}" -eq 0 ] && [ "${ge2_bad_rc}" -ne 0 ] && _has_finding_out "${ge2_bad_out}"; then echo "PASS: history-scan-extend-path-subdir-single-quotes"
  else echo "FAIL: history-scan-extend-path-subdir-single-quotes (clean=${ge2_clean_rc} bad=${ge2_bad_rc} out=${ge2_bad_out})"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${ge2}"

  # 5: history-scan-extend-path-two-levels
  local ge3="" ge3_base="" ge3_clean_rc=0 ge3_bad_rc=0 ge3_bad_out=""
  ge3="$(mktemp -d)"
  _mk_ext_repo "${ge3}"
  printf '[extend]\npath = "a.toml"\n' > "${ge3}/.gitleaks.toml"
  printf '[extend]\npath = "b.toml"\n' > "${ge3}/a.toml"
  printf '%s\n' "${custom_rule}" > "${ge3}/b.toml"
  git -C "${ge3}" add .gitleaks.toml a.toml b.toml && git -C "${ge3}" commit -q -m base
  ge3_base="$(git -C "${ge3}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge3}/ok.py"
  git -C "${ge3}" add ok.py && git -C "${ge3}" commit -q -m clean
  (cd "${ge3}" && TRUSTED_TARGET_SHA="${ge3_base}" gitleaks_range_scan "${ge3_base}..HEAD") >/dev/null 2>&1 || ge3_clean_rc=$?
  printf 'val = "%s"\n' "${custom_secret}" > "${ge3}/bad.py"
  git -C "${ge3}" add bad.py && git -C "${ge3}" commit -q -m bad
  ge3_bad_out="$(cd "${ge3}" && TRUSTED_TARGET_SHA="${ge3_base}" gitleaks_range_scan "${ge3_base}..HEAD" 2>&1)" || ge3_bad_rc=$?
  if [ "${ge3_clean_rc}" -eq 0 ] && [ "${ge3_bad_rc}" -ne 0 ] && _has_finding_out "${ge3_bad_out}"; then echo "PASS: history-scan-extend-path-two-levels"
  else echo "FAIL: history-scan-extend-path-two-levels (clean=${ge3_clean_rc} bad=${ge3_bad_rc} out=${ge3_bad_out})"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${ge3}"

  # 6: history-scan-extend-path-dotdot-not-copied
  local ge4_root="" ge4="" ge4_base="" ge4_rc=0 ge4_tmp="" ge4_out=""
  ge4_root="$(mktemp -d)"
  ge4="${ge4_root}/repo"
  ge4_tmp="${ge4_root}/tmp"
  mkdir -p "${ge4_tmp}"
  _mk_ext_repo "${ge4}"
  printf 'title = "outside"\n' > "${ge4_root}/outside.toml"
  printf '[extend]\npath = "../outside.toml"\n' > "${ge4}/.gitleaks.toml"
  git -C "${ge4}" add .gitleaks.toml && git -C "${ge4}" commit -q -m base
  ge4_base="$(git -C "${ge4}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge4}/ok.py"
  git -C "${ge4}" add ok.py && git -C "${ge4}" commit -q -m ok
  ge4_out="$(cd "${ge4}" && TMPDIR="${ge4_tmp}" TRUSTED_TARGET_SHA="${ge4_base}" gitleaks_range_scan "${ge4_base}..HEAD" 2>&1)" || ge4_rc=$?
  if [ ! -e "${ge4_tmp}/outside.toml" ] \
     && _has_cfg_err "${ge4_rc}" "${ge4_out}" "[extend] path ../outside.toml in .gitleaks.toml must be a relative path inside the repository"; then
    echo "PASS: history-scan-extend-path-dotdot-not-copied"
  else
    echo "FAIL: history-scan-extend-path-dotdot-not-copied (rc=${ge4_rc} out=${ge4_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge4_root}"

  # 7: history-scan-extend-path-absolute-not-copied
  local ge5="" ge5_base="" ge5_rc=0 ge5_tmp="" ge5_out=""
  ge5="$(mktemp -d)"
  ge5_tmp="$(mktemp -d)"
  _mk_ext_repo "${ge5}"
  printf '[extend]\npath = "/abs/dir/missing.toml"\n' > "${ge5}/.gitleaks.toml"
  git -C "${ge5}" add .gitleaks.toml && git -C "${ge5}" commit -q -m base
  ge5_base="$(git -C "${ge5}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge5}/ok.py"
  git -C "${ge5}" add ok.py && git -C "${ge5}" commit -q -m ok
  ge5_out="$(cd "${ge5}" && TMPDIR="${ge5_tmp}" TRUSTED_TARGET_SHA="${ge5_base}" gitleaks_range_scan "${ge5_base}..HEAD" 2>&1)" || ge5_rc=$?
  if [ -z "$(find "${ge5_tmp}" -name 'missing.toml' -o -name 'abs' 2>/dev/null)" ] \
     && _has_cfg_err "${ge5_rc}" "${ge5_out}" "[extend] path /abs/dir/missing.toml in .gitleaks.toml must be a relative path inside the repository"; then
    echo "PASS: history-scan-extend-path-absolute-not-copied"
  else
    echo "FAIL: history-scan-extend-path-absolute-not-copied (rc=${ge5_rc} out=${ge5_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge5}" "${ge5_tmp}"

  # 8: history-scan-extend-path-symlink-not-copied
  local ge6="" ge6_base="" ge6_rc=0 ge6_out=""
  ge6="$(mktemp -d)"
  _mk_ext_repo "${ge6}"
  printf 'title = "real"\n' > "${ge6}/real.toml"
  ln -s real.toml "${ge6}/extra.toml"
  printf '[extend]\npath = "extra.toml"\n' > "${ge6}/.gitleaks.toml"
  git -C "${ge6}" add .gitleaks.toml real.toml extra.toml && git -C "${ge6}" commit -q -m base
  ge6_base="$(git -C "${ge6}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge6}/ok.py"
  git -C "${ge6}" add ok.py && git -C "${ge6}" commit -q -m ok
  ge6_out="$(cd "${ge6}" && TRUSTED_TARGET_SHA="${ge6_base}" gitleaks_range_scan "${ge6_base}..HEAD" 2>&1)" || ge6_rc=$?
  if _has_cfg_err "${ge6_rc}" "${ge6_out}" "extra.toml, named by [extend] in .gitleaks.toml, must be a regular file on the target branch"; then echo "PASS: history-scan-extend-path-symlink-not-copied"
  else echo "FAIL: history-scan-extend-path-symlink-not-copied (rc=${ge6_rc} out=${ge6_out})"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${ge6}"

  # 9: history-scan-config-symlink-on-target-fails
  local ge7="" ge7_base="" ge7_rc=0 ge7_out=""
  ge7="$(mktemp -d)"
  _mk_ext_repo "${ge7}"
  ln -s 'title="x"' "${ge7}/.gitleaks.toml"
  git -C "${ge7}" add .gitleaks.toml && git -C "${ge7}" commit -q -m base
  ge7_base="$(git -C "${ge7}" rev-parse HEAD)"
  printf '%s\n' "${gl_token}" > "${ge7}/app.py"
  git -C "${ge7}" add app.py && git -C "${ge7}" commit -q -m secret
  ge7_out="$(cd "${ge7}" && TRUSTED_TARGET_SHA="${ge7_base}" gitleaks_range_scan "${ge7_base}..HEAD" 2>&1)" || ge7_rc=$?
  if _has_cfg_err "${ge7_rc}" "${ge7_out}" ".gitleaks.toml must be a regular file on the target branch; replace a symlink with the file itself"; then
    echo "PASS: history-scan-config-symlink-on-target-fails"
  else
    echo "FAIL: history-scan-config-symlink-on-target-fails (rc=${ge7_rc} out=${ge7_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge7}"

  # 10: history-scan-ignore-symlink-on-target-fails
  local ge8="" ge8_base="" ge8_rc=0 ge8_out=""
  ge8="$(mktemp -d)"
  _mk_ext_repo "${ge8}"
  ln -s 'ignored' "${ge8}/.gitleaksignore"
  git -C "${ge8}" add .gitleaksignore && git -C "${ge8}" commit -q -m base
  ge8_base="$(git -C "${ge8}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge8}/ok.py"
  git -C "${ge8}" add ok.py && git -C "${ge8}" commit -q -m ok
  ge8_out="$(cd "${ge8}" && TRUSTED_TARGET_SHA="${ge8_base}" gitleaks_range_scan "${ge8_base}..HEAD" 2>&1)" || ge8_rc=$?
  if _has_cfg_err "${ge8_rc}" "${ge8_out}" ".gitleaksignore must be a regular file on the target branch; replace a symlink with the file itself"; then
    echo "PASS: history-scan-ignore-symlink-on-target-fails"
  else
    echo "FAIL: history-scan-ignore-symlink-on-target-fails (rc=${ge8_rc} out=${ge8_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge8}"

  # 11: history-scan-pipe-config-found-from-subdirectory
  local ge9="" ge9_base="" ge9_rc=0 ge9_out=""
  ge9="$(mktemp -d)"
  _mk_ext_repo "${ge9}"
  mkdir -p "${ge9}/sub"
  printf '%s\n' "${custom_rule}" > "${ge9}/.gitleaks.toml"
  printf 'x\n' > "${ge9}/sub/f.txt"
  git -C "${ge9}" add .gitleaks.toml sub/f.txt && git -C "${ge9}" commit -q -m base
  ge9_base="$(git -C "${ge9}" rev-parse HEAD)"
  ge9_out="$(cd "${ge9}/sub" && printf 'val = "%s"\n' "${custom_secret}" | TRUSTED_TARGET_SHA="${ge9_base}" gitleaks_code_scan detect --pipe --redact 2>&1)" || ge9_rc=$?
  if [ "${ge9_rc}" -ne 0 ] && _has_finding_out "${ge9_out}"; then
    echo "PASS: history-scan-pipe-config-found-from-subdirectory"
  else
    echo "FAIL: history-scan-pipe-config-found-from-subdirectory (rc=${ge9_rc} out=${ge9_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge9}"

  # 12: history-scan-extend-path-dot-slash
  local ge10="" ge10_base="" ge10_clean_rc=0 ge10_bad_rc=0 ge10_bad_out=""
  ge10="$(mktemp -d)"
  _mk_ext_repo "${ge10}"
  printf '[extend]\npath = "./extra.toml"\n' > "${ge10}/.gitleaks.toml"
  printf '%s\n' "${custom_rule}" > "${ge10}/extra.toml"
  git -C "${ge10}" add .gitleaks.toml extra.toml && git -C "${ge10}" commit -q -m base
  ge10_base="$(git -C "${ge10}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge10}/ok.py"
  git -C "${ge10}" add ok.py && git -C "${ge10}" commit -q -m clean
  (cd "${ge10}" && TRUSTED_TARGET_SHA="${ge10_base}" gitleaks_range_scan "${ge10_base}..HEAD") >/dev/null 2>&1 || ge10_clean_rc=$?
  printf 'val = "%s"\n' "${custom_secret}" > "${ge10}/bad.py"
  git -C "${ge10}" add bad.py && git -C "${ge10}" commit -q -m bad
  ge10_bad_out="$(cd "${ge10}" && TRUSTED_TARGET_SHA="${ge10_base}" gitleaks_range_scan "${ge10_base}..HEAD" 2>&1)" || ge10_bad_rc=$?
  if [ "${ge10_clean_rc}" -eq 0 ] && [ "${ge10_bad_rc}" -ne 0 ] && _has_finding_out "${ge10_bad_out}"; then
    echo "PASS: history-scan-extend-path-dot-slash"
  else
    echo "FAIL: history-scan-extend-path-dot-slash (clean=${ge10_clean_rc} bad=${ge10_bad_rc} out=${ge10_bad_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge10}"

  # 13: history-scan-extend-path-missing-names-file
  local ge11="" ge11_base="" ge11_rc=0 ge11_out=""
  ge11="$(mktemp -d)"
  _mk_ext_repo "${ge11}"
  printf '[extend]\npath = "extra.toml"\n' > "${ge11}/.gitleaks.toml"
  git -C "${ge11}" add .gitleaks.toml && git -C "${ge11}" commit -q -m base
  ge11_base="$(git -C "${ge11}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge11}/ok.py"
  git -C "${ge11}" add ok.py && git -C "${ge11}" commit -q -m ok
  ge11_out="$(cd "${ge11}" && TRUSTED_TARGET_SHA="${ge11_base}" gitleaks_range_scan "${ge11_base}..HEAD" 2>&1)" || ge11_rc=$?
  if _has_cfg_err "${ge11_rc}" "${ge11_out}" "extra.toml, named by [extend] in .gitleaks.toml, is not on the target branch"; then
    echo "PASS: history-scan-extend-path-missing-names-file"
  else
    echo "FAIL: history-scan-extend-path-missing-names-file (rc=${ge11_rc} out=${ge11_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge11}"

  # 14: history-scan-extend-path-second-level-missing-names-file
  local ge12="" ge12_base="" ge12_rc=0 ge12_out=""
  ge12="$(mktemp -d)"
  _mk_ext_repo "${ge12}"
  printf '[extend]\npath = "a.toml"\n' > "${ge12}/.gitleaks.toml"
  printf '[extend]\npath = "b.toml"\n' > "${ge12}/a.toml"
  git -C "${ge12}" add .gitleaks.toml a.toml && git -C "${ge12}" commit -q -m base
  ge12_base="$(git -C "${ge12}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge12}/ok.py"
  git -C "${ge12}" add ok.py && git -C "${ge12}" commit -q -m ok
  ge12_out="$(cd "${ge12}" && TRUSTED_TARGET_SHA="${ge12_base}" gitleaks_range_scan "${ge12_base}..HEAD" 2>&1)" || ge12_rc=$?
  if _has_cfg_err "${ge12_rc}" "${ge12_out}" "b.toml, named by [extend] in a.toml, is not on the target branch"; then
    echo "PASS: history-scan-extend-path-second-level-missing-names-file"
  else
    echo "FAIL: history-scan-extend-path-second-level-missing-names-file (rc=${ge12_rc} out=${ge12_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge12}"

  # 15: history-scan-rule-path-is-not-an-extend-file
  local ge13="" ge13_base="" ge13_rc=0 ge13_out=""
  ge13="$(mktemp -d)"
  _mk_ext_repo "${ge13}"
  printf '[extend]\nuseDefault = true\n[[rules]]\nid = "env-file"\npath = "no-such-file.env"\n' > "${ge13}/.gitleaks.toml"
  git -C "${ge13}" add .gitleaks.toml && git -C "${ge13}" commit -q -m base
  ge13_base="$(git -C "${ge13}" rev-parse HEAD)"
  printf 'ok = 1\n' > "${ge13}/ok.py"
  git -C "${ge13}" add ok.py && git -C "${ge13}" commit -q -m ok
  ge13_out="$(cd "${ge13}" && TRUSTED_TARGET_SHA="${ge13_base}" gitleaks_range_scan "${ge13_base}..HEAD" 2>&1)" || ge13_rc=$?
  if [ "${ge13_rc}" -eq 0 ]; then
    echo "PASS: history-scan-rule-path-is-not-an-extend-file"
  else
    echo "FAIL: history-scan-rule-path-is-not-an-extend-file (rc=${ge13_rc} out=${ge13_out})"
    FAILURES=$((FAILURES + 1))
  fi
  rm -rf "${ge13}"
  }
  _run_extend_path_tests

  rm -rf "${glx}" "${glx}/../glx-base-$$" "${glr}" "${glr}/../gl-base-$$"
  if [ -n "${gl_dl_home}" ]; then rm -rf "${gl_dl_home}"; fi
else
  if [ -n "${gl_dl_home}" ]; then rm -rf "${gl_dl_home}"; fi
  echo "SKIP: history-scan (no gitleaks 8 on PATH and verified download failed)"
fi

# gitleaks_range_scan exports safe.directory matching its private --source dir
run_range_safe_dir_test() {
  local td repo
  td="$(mktemp -d)"; repo="${td}/repo"
  mkdir -p "${td}/bin" "${repo}"
  git -C "${repo}" init -q -b main
  git -C "${repo}" config user.name t && git -C "${repo}" config user.email t@e && git -C "${repo}" config core.hooksPath /dev/null
  echo a > "${repo}/a" && git -C "${repo}" add a && git -C "${repo}" commit -q -m init
  cat > "${td}/bin/gitleaks" <<EOF
#!/usr/bin/env bash
if [ "\$1" = version ]; then echo ${GITLEAKS_VERSION}; exit 0; fi
src=""
while [ \$# -gt 0 ]; do
  case "\$1" in --source) src="\$2"; shift ;; --source=*) src="\${1#--source=}" ;; esac
  shift
done
if git config --get-all safe.directory 2>/dev/null | grep -qxF "\${src}"; then
  echo "SAFE_DIR_MATCHED" > "${td}/matched"
fi
exit 0
EOF
  chmod +x "${td}/bin/gitleaks"
  (
    cd "${repo}"
    _GITLEAKS_TRUSTED_BIN="${td}/bin/gitleaks" gitleaks_range_scan "-1 HEAD" >/dev/null 2>&1
  )
  if [ -s "${td}/matched" ]; then echo "PASS: range-scan-exports-safe-directory-for-source"
  else echo "FAIL: range-scan-exports-safe-directory-for-source"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${td}"
}
run_range_safe_dir_test

# The configuration-error exit code comes only from gitleaks_code_scan's own
# checks: a scanner that exits with it is reported as a plain failure.
run_scanner_rc_not_config_error_test() {
  local td rc=0
  td="$(mktemp -d)"
  printf '#!/usr/bin/env bash\nif [ "$1" = version ]; then echo %s; exit 0; fi\nexit %s\n' \
    "${GITLEAKS_VERSION}" "${GITLEAKS_CONFIG_ERROR_RC}" > "${td}/gitleaks"
  chmod +x "${td}/gitleaks"
  (
    cd "${td}"
    unset TRUSTED_TARGET_SHA
    _GITLEAKS_TRUSTED_BIN="${td}/gitleaks" gitleaks_code_scan detect --no-git --source . >/dev/null 2>&1
  ) || rc=$?
  if [ "${rc}" -eq 1 ]; then echo "PASS: code-scan-scanner-rc-not-config-error"
  else echo "FAIL: code-scan-scanner-rc-not-config-error (rc=${rc})"; FAILURES=$((FAILURES + 1)); fi
  rm -rf "${td}"
}
run_scanner_rc_not_config_error_test

echo ""
if [ "${FAILURES}" -gt 0 ]; then echo "${FAILURES} test(s) failed"; exit 1; fi
echo "All tests passed"
