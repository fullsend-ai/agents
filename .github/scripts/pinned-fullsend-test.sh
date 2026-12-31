#!/usr/bin/env bash
# pinned-fullsend-test.sh — Tests for pinned-fullsend.sh
#
# Run from the repo root: bash .github/scripts/pinned-fullsend-test.sh
#
# gh is replaced by a stub on PATH. The pseudo-version install builds a
# throwaway module that stands in for fullsend, so no network is needed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_SCRIPT="${SCRIPT_DIR}/pinned-fullsend.sh"
FAILURES=0
TESTS=0

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
export GOWORK=off GOFLAGS='' GOTOOLCHAIN=local

# --- gh stub ---
# `gh api repos/.../commits/<prefix> --jq .sha` prints $STUB_SHA.
# `gh release download <tag> ... -D <dir>` writes a release tarball and
# checksums.txt into <dir>, with a checksum that matches unless
# $STUB_BAD_CHECKSUM is set.
mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "api "*) printf '%s\n' "${STUB_SHA:-}" ;;
  "release download")
    tag="$3"; shift 3; dir=""
    while [[ $# -gt 0 ]]; do
      [[ "$1" == "-D" ]] && dir="$2"
      shift
    done
    asset="fullsend_${tag#v}_linux_amd64.tar.gz"
    stage="$(mktemp -d)"
    printf '#!/usr/bin/env bash\necho "fullsend %s"\n' "${tag}" > "${stage}/fullsend"
    chmod +x "${stage}/fullsend"
    tar czf "${dir}/${asset}" -C "${stage}" fullsend
    rm -rf "${stage}"
    sum="$(cd "${dir}" && sha256sum "${asset}" | awk '{print $1}')"
    [[ -n "${STUB_BAD_CHECKSUM:-}" ]] && sum="$(printf '0%.0s' {1..64})"
    printf '%s  %s\n' "${sum}" "${asset}" > "${dir}/checksums.txt"
    ;;
  *) echo "gh stub: unexpected args: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "${WORK}/bin/gh"
export PATH="${WORK}/bin:${PATH}"

# sha256sum is GNU coreutils; fall back to shasum where it is missing (macOS).
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' > "${WORK}/bin/sha256sum"
  chmod +x "${WORK}/bin/sha256sum"
fi

# write_gomod NAME CONTENT — write a go.mod fixture and print its path.
write_gomod() {
  local path="${WORK}/$1.mod"
  printf '%s\n' "$2" > "${path}"
  printf '%s\n' "${path}"
}

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1 — $2"; FAILURES=$((FAILURES + 1)); }

# assert_resolve NAME GO_MOD EXPECTED — resolve prints EXPECTED.
assert_resolve() {
  local name="$1" gomod="$2" expected="$3" out
  TESTS=$((TESTS + 1))
  if out="$(bash "${PIN_SCRIPT}" resolve "${gomod}" 2>&1)" && [[ "${out}" == "${expected}" ]]; then
    pass "${name}"
  else
    fail "${name}" "expected '${expected}', got '${out}'"
  fi
}

# assert_resolve_fails NAME GO_MOD PATTERN — resolve exits non-zero and its
# output contains PATTERN.
assert_resolve_fails() {
  local name="$1" gomod="$2" pattern="$3" out
  TESTS=$((TESTS + 1))
  if out="$(bash "${PIN_SCRIPT}" resolve "${gomod}" 2>&1)"; then
    fail "${name}" "expected failure, got '${out}'"
  elif grep -qF -- "${pattern}" <<<"${out}"; then
    pass "${name}"
  else
    fail "${name}" "expected output containing '${pattern}', got '${out}'"
  fi
}

SHA="0123456789abcdef0123456789abcdef01234567"
export STUB_SHA="${SHA}"

# --- resolve ---

assert_resolve "standalone require, release tag" \
  "$(write_gomod standalone 'module example.com/m

go 1.22

require github.com/fullsend-ai/fullsend v0.56.1-rc.1')" \
  $'version=v0.56.1-rc.1\nsha='

assert_resolve "grouped require block, release tag" \
  "$(write_gomod grouped 'module example.com/m

go 1.22

require (
	github.com/fullsend-ai/fullsend v0.59.0
	github.com/stretchr/testify v1.9.0
)')" \
  $'version=v0.59.0\nsha='

assert_resolve "pseudo-version after a release" \
  "$(write_gomod pseudo-patch 'module example.com/m

go 1.22

require github.com/fullsend-ai/fullsend v0.59.1-0.20261214171203-0123456789ab')" \
  $'version=v0.59.1-0.20261214171203-0123456789ab\nsha='"${SHA}"

assert_resolve "pseudo-version after a prerelease, grouped" \
  "$(write_gomod pseudo-pre 'module example.com/m

go 1.22

require (
	github.com/fullsend-ai/fullsend v0.56.1-rc.1.0.20261214171203-0123456789ab
)')" \
  $'version=v0.56.1-rc.1.0.20261214171203-0123456789ab\nsha='"${SHA}"

assert_resolve "pseudo-version with no base release" \
  "$(write_gomod pseudo-zero 'module example.com/m

go 1.22

require github.com/fullsend-ai/fullsend v0.0.0-20261214171203-0123456789ab')" \
  $'version=v0.0.0-20261214171203-0123456789ab\nsha='"${SHA}"

STUB_SHA="fedcba9876543210fedcba9876543210fedcba98" assert_resolve_fails \
  "pseudo-version resolving to another commit" \
  "${WORK}/pseudo-patch.mod" "could not resolve"

STUB_SHA="" assert_resolve_fails "pseudo-version the API cannot resolve" \
  "${WORK}/pseudo-patch.mod" "could not resolve"

assert_resolve_fails "fullsend not required" \
  "$(write_gomod missing 'module example.com/m

go 1.22

require github.com/stretchr/testify v1.9.0')" \
  "does not require github.com/fullsend-ai/fullsend"

assert_resolve_fails "fullsend replaced" \
  "$(write_gomod replaced 'module example.com/m

go 1.22

require github.com/fullsend-ai/fullsend v0.59.0

replace github.com/fullsend-ai/fullsend => ../fullsend')" \
  "replaces github.com/fullsend-ai/fullsend"

# --- install ---

# run_install NAME ARGS... — install into a fresh RUNNER_TEMP; prints the
# command output, and the GITHUB_PATH entries after a "--" line.
run_install() {
  local name="$1" runner
  shift
  runner="${WORK}/runner-${name// /-}"
  mkdir -p "${runner}"
  : > "${runner}/path"
  RUNNER_TEMP="${runner}" GITHUB_PATH="${runner}/path" \
    bash "${PIN_SCRIPT}" install "$@" 2>&1 || return 1
  echo "--"
  cat "${runner}/path"
}

# assert_install NAME PATTERN ARGS... — install succeeds and its output
# contains PATTERN.
assert_install() {
  local name="$1" pattern="$2" out
  shift 2
  TESTS=$((TESTS + 1))
  if ! out="$(run_install "${name}" "$@")"; then
    fail "${name}" "expected success, got '${out}'"
  elif ! grep -qF -- "${pattern}" <<<"${out}"; then
    fail "${name}" "expected output containing '${pattern}', got '${out}'"
  elif ! grep -qx -- "${WORK}/runner-${name// /-}/fullsend" <<<"${out#*--}"; then
    fail "${name}" "install dir not added to GITHUB_PATH: '${out}'"
  else
    pass "${name}"
  fi
}

# assert_install_fails NAME PATTERN ARGS... — install exits non-zero and its
# output contains PATTERN.
assert_install_fails() {
  local name="$1" pattern="$2" out
  shift 2
  TESTS=$((TESTS + 1))
  if out="$(run_install "${name}" "$@")"; then
    fail "${name}" "expected failure, got '${out}'"
  elif grep -qF -- "${pattern}" <<<"${out}"; then
    pass "${name}"
  else
    fail "${name}" "expected output containing '${pattern}', got '${out}'"
  fi
}

assert_install "release tag downloads the release" "fullsend v0.59.0" v0.59.0

STUB_BAD_CHECKSUM=1 assert_install_fails "release with a bad checksum" \
  "FAILED" v0.59.0

# A throwaway module standing in for fullsend: cmd/fullsend prints the
# version stamped into internal/buildinfo.
SRC="${WORK}/fullsend-src"
mkdir -p "${SRC}/cmd/fullsend" "${SRC}/internal/buildinfo"
printf 'module github.com/fullsend-ai/fullsend\n\ngo 1.22\n' > "${SRC}/go.mod"
printf 'package buildinfo\n\nvar version = "dev"\n\nfunc Version() string { return version }\n' \
  > "${SRC}/internal/buildinfo/buildinfo.go"
printf 'package main\n\nimport (\n\t"fmt"\n\n\t"github.com/fullsend-ai/fullsend/internal/buildinfo"\n)\n\nfunc main() { fmt.Println("fullsend", buildinfo.Version()) }\n' \
  > "${SRC}/cmd/fullsend/main.go"
git -C "${SRC}" init -q
git -C "${SRC}" -c user.name=test -c user.email=test@example.com add -A
git -C "${SRC}" -c user.name=test -c user.email=test@example.com commit -qm source
HEAD12="$(git -C "${SRC}" rev-parse HEAD | cut -c1-12)"
PSEUDO="v0.59.1-0.20261214171203-${HEAD12}"

assert_install "pseudo-version builds the pinned commit" \
  "fullsend ${PSEUDO}" "${PSEUDO}" "${SRC}"

assert_install_fails "pseudo-version without a source checkout" \
  "pass a checkout" "${PSEUDO}"

assert_install_fails "pseudo-version with the checkout at another commit" \
  "is not checked out at" "v0.59.1-0.20261214171203-000000000000" "${SRC}"

NOT_FULLSEND="${WORK}/not-fullsend"
mkdir -p "${NOT_FULLSEND}"
printf 'module example.com/other\n\ngo 1.22\n' > "${NOT_FULLSEND}/go.mod"
assert_install_fails "pseudo-version with a checkout of another module" \
  "is not a github.com/fullsend-ai/fullsend checkout" "${PSEUDO}" "${NOT_FULLSEND}"

echo ""
echo "${TESTS} tests, ${FAILURES} failures"
[[ "${FAILURES}" -eq 0 ]]
