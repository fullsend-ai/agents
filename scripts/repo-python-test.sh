#!/usr/bin/env bash
# repo-python-test.sh — Tests for exposing a cached Python to pre-commit.
#
# pre-commit resolves a hook's language_version through PATH, and the GitHub
# runner images keep newer interpreters off it (3.14 sits in the tool cache
# until actions/setup-python or setup-uv runs). These cases cover interpreter
# discovery and PATH isolation against a fake tool cache. Versions are
# deliberately impossible (9.x) so no host interpreter can shadow them.
#
# Run from the repo root:
#   bash scripts/repo-python-test.sh

# Stop on setup errors; the assertion helpers count failures explicitly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# gha_echo is defined by the sourcing script in production.
gha_echo() { printf '::%s::%s\n' "${1:-}" "${2:-}"; }
# shellcheck source=lib/post-failure-report.lib.sh
source "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
# shellcheck source=lib/precommit-gate.lib.sh
source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"

FAILURES=0
TMPROOT="$(mktemp -d)"
trap 'rm -rf "${TMPROOT}"' EXIT

# Most fixtures model an x64 runner regardless of the developer's machine.
export RUNNER_ARCH=X64

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1 — $2"; FAILURES=$((FAILURES + 1)); }

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# mk_repo <name> — empty directory under TMPROOT; prints its path.
mk_repo() {
  local d="${TMPROOT}/$1"
  mkdir -p "${d}" || return 1
  printf '%s' "${d}"
}

mk_fake_python() {
  printf '#!/bin/sh\nprintf "%%s\\n" "Python %s"\n' "$2" > "$1"
  chmod +x "$1"
}

# mk_toolcache <root> <version> [arch] — one fake GitHub tool-cache entry,
# with the python3 / pythonX.Y pair the real tool cache ships.
mk_toolcache() {
  local root="$1" version="$2" arch="${3:-x64}" minor
  minor="${version%.*}"
  mkdir -p "${root}/${version}/${arch}/bin"
  mk_fake_python "${root}/${version}/${arch}/bin/python3" "${version}"
  cp "${root}/${version}/${arch}/bin/python3" "${root}/${version}/${arch}/bin/python${minor}"
  chmod +x "${root}/${version}/${arch}/bin/python3" \
           "${root}/${version}/${arch}/bin/python${minor}"
}

# Keep the runner's YAML parser on PATH; the fake versions cannot match it.
SHIM="${TMPROOT}/run-helper.sh"
cat > "${SHIM}" <<SHIMEOF
#!/usr/bin/env bash
set -euo pipefail
gha_echo() { printf '::%s::%s\n' "\${1:-}" "\${2:-}"; }
source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
_precommit_cached_python
printf '__PYTHON__=<%s>\n' "\${PRECOMMIT_CACHED_PYTHON:-}"
SHIMEOF
chmod +x "${SHIM}"

# run_helper <case> <repo> <cache_override> [path_prefix] [runner_cache]
#   Runs the helper with cwd=<repo>, an optional PATH prefix and the tool
#   cache redirected; the combined output lands in ${LOG}.
run_helper() {
  local case_name="$1" repo="$2" cache="$3" prefix="${4:-}" runner_cache="${5:-}"
  local run_path="${PATH}"
  if [ -n "${prefix}" ]; then
    run_path="${prefix}:${run_path}"
  fi
  LOG="${TMPROOT}/${case_name}.log"
  (
    cd "${repo}" || exit 1
    PATH="${run_path}" PRECOMMIT_PYTHON_TOOLCACHE_DIR="${cache}" \
      RUNNER_TOOL_CACHE="${runner_cache}" bash "${SHIM}"
  ) > "${LOG}" 2>&1
}

assert_contains() { # <case> <needle>
  if grep -qF -- "$2" "${LOG}"; then
    pass "$1"
  else
    fail "$1" "expected '$2'; got: $(head -3 "${LOG}")"
  fi
}

assert_missing() { # <case> <needle>
  if grep -qF -- "$2" "${LOG}"; then
    fail "$1" "did not expect '$2'; got: $(head -3 "${LOG}")"
  else
    pass "$1"
  fi
}

CACHE="${TMPROOT}/toolcache"
mkdir -p "${CACHE}"
mk_toolcache "${CACHE}" 9.14.7 x64
mk_toolcache "${CACHE}" 9.13.9 arm64
mk_toolcache "${CACHE}" 9.12.4 x64
mk_toolcache "${CACHE}" 9.11.1 x64

# Bootstrap without the versioned link, then expose it only to pre-commit.
repo="$(mk_repo gate-path)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
runner_bin="${TMPROOT}/runner-bin"
cache_bin="${CACHE}/9.14.7/x64/bin"
mkdir -p "${runner_bin}"
for tool in awk cat chmod env ln mktemp readlink rm tr; do
  ln -s "$(command -v "${tool}")" "${runner_bin}/${tool}"
done
if command -v setpriv >/dev/null 2>&1; then
  ln -s "$(command -v setpriv)" "${runner_bin}/setpriv"
fi
cp "${cache_bin}/python3" "${cache_bin}/python"
cp "${cache_bin}/python3" "${cache_bin}/pip"
printf '#!/bin/sh\nexit 127\n' > "${runner_bin}/python3"
cp "${runner_bin}/python3" "${runner_bin}/python"
cat > "${runner_bin}/pip" <<EOF
#!/bin/sh
set -eu
if command -v python9.14 >/dev/null 2>&1; then exit 1; fi
ln -s "${TMPROOT}/pre-commit-stub" "${runner_bin}/pre-commit"
EOF
cat > "${TMPROOT}/pre-commit-stub" <<EOF
#!/bin/sh
set -eu
link="\$(command -v python9.14)"
test "\$(readlink "\${link}")" = "${cache_bin}/python9.14"
test "\$(command -v python3)" = "${runner_bin}/python3"
test "\$(command -v python)" = "${runner_bin}/python"
test "\$(command -v pip)" = "${runner_bin}/pip"
printf '%s\n' "\${link}" > "${TMPROOT}/gate-link"
EOF
chmod +x "${runner_bin}/pip" "${runner_bin}/python" "${runner_bin}/python3" \
  "${TMPROOT}/pre-commit-stub"
LOG="${TMPROOT}/gate-path.log"
if (
  cd "${repo}" || exit 1
  HOME="${TMPROOT}/home" PATH="${runner_bin}" PRECOMMIT_PYTHON_TOOLCACHE_DIR="${CACHE}" \
    RUNNER_ARCH=X64 "${BASH}" -c '
      set -euo pipefail
      gha_echo() { printf "::%s::%s\n" "${1:-}" "${2:-}"; }
      source "$1"; source "$2"
      files=(README.md)
      PRECOMMIT_GATE_AUTOFIX=false precommit_run_gate files base..HEAD main base
      [[ "${PRECOMMIT_GATE_RESULT}" == pass && "${PATH}" == "$3" && "${files[*]}" == README.md && -s "$4" ]]
      IFS= read -r link < "$4"
      [[ ! -e "${link%/*}" ]]
    ' _ "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" "${SCRIPT_DIR}/lib/precommit-gate.lib.sh" \
        "${runner_bin}" "${TMPROOT}/gate-link"
) > "${LOG}" 2>&1; then
  pass "gate-exposes-only-versioned-python"
else
  fail "gate-exposes-only-versioned-python" "expected runner tools and a temporary Python link; got: $(cat "${LOG}")"
fi

# Missing pre-commit fails as setup-error (not skip).
nopc_bin="${TMPROOT}/nopc-bin"
mkdir -p "${nopc_bin}"
for tool in awk cat chmod env ln mktemp readlink rm tr; do
  ln -s "$(command -v "${tool}")" "${nopc_bin}/${tool}"
done
if command -v setpriv >/dev/null 2>&1; then
  ln -s "$(command -v setpriv)" "${nopc_bin}/setpriv"
fi
printf '#!/bin/sh\nexit 1\n' > "${nopc_bin}/pip"
chmod +x "${nopc_bin}/pip"
LOG="${TMPROOT}/no-pre-commit.log"
if (
  cd "${repo}" || exit 1
  HOME="${TMPROOT}/nopc-home" PATH="${nopc_bin}" PRECOMMIT_PYTHON_TOOLCACHE_DIR="${CACHE}" \
    RUNNER_ARCH=X64 "${BASH}" -c '
      set -euo pipefail
      gha_echo() { printf "::%s::%s\n" "${1:-}" "${2:-}"; }
      source "$1"; source "$2"
      files=(README.md)
      PRECOMMIT_GATE_AUTOFIX=false precommit_run_gate files base..HEAD main base
      echo "result=${PRECOMMIT_GATE_RESULT} category=${PRECOMMIT_GATE_CATEGORY}"
      [[ "${PRECOMMIT_GATE_RESULT}" == fail && "${PRECOMMIT_GATE_CATEGORY}" == setup-error ]]
    ' _ "${SCRIPT_DIR}/lib/post-failure-report.lib.sh" "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
) > "${LOG}" 2>&1; then
  pass "gate-fails-without-pre-commit"
else
  fail "gate-fails-without-pre-commit" "expected setup-error; got: $(cat "${LOG}")"
fi

# ---------------------------------------------------------------------------
# Pre-commit Python declarations
# ---------------------------------------------------------------------------

repo="$(mk_repo precommit-pin)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper precommit-pin "${repo}" "${CACHE}"
assert_contains "precommit-pin-resolves" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"

# The pin may be quoted; normalization strips quotes before the lookup.
repo="$(mk_repo pin-quoted)"
printf 'default_language_version:\n  python: "9.14"\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper pin-quoted "${repo}" "${CACHE}"
assert_contains "quoted-pin-normalized" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"

# Exercise the awk fallback without yq or python3.
no_parser_bin="${TMPROOT}/no-parser"
mkdir -p "${no_parser_bin}"
printf '#!/bin/sh\nexit 127\n' > "${no_parser_bin}/yq"
cp "${no_parser_bin}/yq" "${no_parser_bin}/python3"
chmod +x "${no_parser_bin}/yq" "${no_parser_bin}/python3"

# These are equivalent YAML forms of the same pre-commit declaration.
for yaml_case in flow-mapping key-comment value-comment intervening-comment; do
  case "${yaml_case}" in
    flow-mapping) pin='default_language_version: {python: python9.14}' ;;
    key-comment) pin=$'default_language_version: # CI pin\n  python: python9.14' ;;
    value-comment) pin=$'default_language_version:\n  python: "python9.14" # CI pin' ;;
    intervening-comment) pin=$'default_language_version:\n# CI pin\n  python: python9.14' ;;
  esac
  repo="$(mk_repo "${yaml_case}")"
  printf '%s\nrepos: []\n' "${pin}" > "${repo}/.pre-commit-config.yaml"
  run_helper "${yaml_case}" "${repo}" "${CACHE}"
  assert_contains "${yaml_case}-resolves-precommit-pin" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"
  run_helper "${yaml_case}-no-parser" "${repo}" "${CACHE}" "${no_parser_bin}"
  assert_contains "${yaml_case}-resolves-without-yq-or-pyyaml" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"
done

# Fullsend's container runner ships PyYAML; it need not have yq.
no_yq_bin="${TMPROOT}/no-yq"
mkdir -p "${no_yq_bin}"
printf '#!/bin/sh\nexit 127\n' > "${no_yq_bin}/yq"
chmod +x "${no_yq_bin}/yq"
repo="$(mk_repo pyyaml)"
printf 'default_language_version: {python: &version python9.14} # CI pin\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
if python3 -I -c 'import yaml' >/dev/null 2>&1; then
  run_helper pyyaml "${repo}" "${CACHE}" "${no_yq_bin}"
  assert_contains "pyyaml-resolves-precommit-pin-without-yq" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"
else
  echo "SKIP: pyyaml-resolves-precommit-pin-without-yq (python3 -I cannot import yaml)"
fi

# Actions exposes its actual cache root on both hosted and self-hosted runners.
repo="$(mk_repo runner-cache)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
runner_cache="${TMPROOT}/self-hosted/_work/_tool"
mk_toolcache "${runner_cache}/Python" 9.14.5 x64
run_helper runner-cache "${repo}" "" "" "${runner_cache}"
assert_contains "runner-tool-cache-root-resolved" "__PYTHON__=<${runner_cache}/Python/9.14.5/x64/bin/python9.14>"
run_helper cache-override "${repo}" "${CACHE}" "" "${runner_cache}"
assert_contains "explicit-cache-override-wins" "__PYTHON__=<${CACHE}/9.14.7/x64/bin/python9.14>"

# Both layouts are cached; the runner's architecture decides which one is used.
repo="$(mk_repo arm64-pin)"
printf 'default_language_version:\n  python: python9.13\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
mk_toolcache "${CACHE}" 9.13.9 x64
RUNNER_ARCH=ARM64 run_helper arm64-pin "${repo}" "${CACHE}"
assert_contains "arm64-pin-resolves" "__PYTHON__=<${CACHE}/9.13.9/arm64/bin/python9.13>"
run_helper x64-pin "${repo}" "${CACHE}"
assert_contains "x64-pin-resolves" "__PYTHON__=<${CACHE}/9.13.9/x64/bin/python9.13>"

uname_bin="${TMPROOT}/uname-bin"
mkdir -p "${uname_bin}"
printf '#!/bin/sh\nprintf "aarch64\\n"\n' > "${uname_bin}/uname"
chmod +x "${uname_bin}/uname"
RUNNER_ARCH='' run_helper uname-arm64 "${repo}" "${CACHE}" "${uname_bin}"
assert_contains "uname-fallback-selects-arm64" "__PYTHON__=<${CACHE}/9.13.9/arm64/bin/python9.13>"

# Do not fall back to another architecture when the native cache is empty.
repo="$(mk_repo foreign-cache)"
printf 'default_language_version: {python: python9.14}\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
RUNNER_ARCH=ARM64 run_helper foreign-cache "${repo}" "${CACHE}"
assert_contains "foreign-cache-ignored" "__PYTHON__=<>"

# A cache entry can be marked executable yet fail to start.
repo="$(mk_repo broken-cache)"
printf 'default_language_version: {python: python9.16}\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
mk_toolcache "${CACHE}" 9.16.1
mk_toolcache "${CACHE}" 9.16.2
printf '#!/bin/sh\nexit 126\n' > "${CACHE}/9.16.1/x64/bin/python9.16"
run_helper broken-cache "${repo}" "${CACHE}"
assert_contains "broken-cache-entry-skipped" "__PYTHON__=<${CACHE}/9.16.2/x64/bin/python9.16>"

# An exact patch must win over other cached patches and a wrong patch on PATH.
repo="$(mk_repo exact-patch)"
printf 'default_language_version: {python: python9.14.9}\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
mk_toolcache "${CACHE}" 9.14.9
run_helper exact-patch "${repo}" "${CACHE}"
assert_contains "exact-patch-selected" "__PYTHON__=<${CACHE}/9.14.9/x64/bin/python9.14>"

patch_bin="${TMPROOT}/patch-bin"
mkdir -p "${patch_bin}"
mk_fake_python "${patch_bin}/python9.14" 9.14.7
run_helper wrong-patch-on-path "${repo}" "${CACHE}" "${patch_bin}"
assert_contains "wrong-patch-on-path-ignored" "__PYTHON__=<${CACHE}/9.14.9/x64/bin/python9.14>"
mk_fake_python "${patch_bin}/python9.14" 9.14.9
run_helper exact-patch-on-path "${repo}" "${CACHE}" "${patch_bin}"
assert_contains "exact-patch-on-path-noop" "__PYTHON__=<>"
assert_missing "exact-patch-on-path-no-warning" "::warning::"

repo="$(mk_repo missing-patch)"
printf 'default_language_version: {python: python9.14.8}\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper missing-patch "${repo}" "${CACHE}"
assert_contains "missing-patch-does-not-use-another-patch" "__PYTHON__=<>"
assert_contains "missing-patch-warns-with-exact-version" "::warning::Pre-commit pins Python 9.14.8"
mk_toolcache "${CACHE}" 9.14.8
mk_fake_python "${CACHE}/9.14.8/x64/bin/python9.14" 9.14.7
run_helper mislabeled-cache "${repo}" "${CACHE}"
assert_contains "mislabeled-cache-entry-ignored" "__PYTHON__=<>"

# Project metadata does not pin the interpreter pre-commit asks virtualenv for.
repo="$(mk_repo project-metadata)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '9.13.9\n' > "${repo}/.python-version"
printf '[project]\nrequires-python = "==9.12.*"\n' > "${repo}/pyproject.toml"
run_helper project-metadata "${repo}" "${CACHE}"
assert_contains "project-metadata-ignored" "__PYTHON__=<>"
assert_missing "project-metadata-no-warning" "::warning::"

# ---------------------------------------------------------------------------
# No-ops and the unsatisfiable case
# ---------------------------------------------------------------------------

# "python3" means "whatever the runner has" — not a version to resolve.
repo="$(mk_repo unpinned)"
printf 'default_language_version:\n  python: python3\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper unpinned "${repo}" "${CACHE}"
assert_contains "unpinned-python3-noop" "__PYTHON__=<>"
assert_missing "unpinned-python3-no-warning" "::warning::"

# Already on PATH: nothing to do, nothing to say.
repo="$(mk_repo on-path)"
printf 'default_language_version:\n  python: python9.11\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
ONPATH="${TMPROOT}/onpath"
mkdir -p "${ONPATH}"
printf '#!/bin/sh\nexit 0\n' > "${ONPATH}/python9.11"
chmod +x "${ONPATH}/python9.11"
run_helper on-path "${repo}" "${CACHE}" "${ONPATH}"
assert_contains "already-on-path-noop" "__PYTHON__=<>"
assert_missing "already-on-path-no-warning" "::warning::"

# Nothing in the cache: warn, but never fail the run — the gate must still
# report the real pre-commit failure.
repo="$(mk_repo unsatisfiable)"
printf 'default_language_version:\n  python: python9.15\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper unsatisfiable "${repo}" "${CACHE}"
assert_contains "unsatisfiable-warns" "::warning::Pre-commit pins Python 9.15"

# No declaration anywhere: silent no-op.
repo="$(mk_repo no-declaration)"
run_helper no-declaration "${repo}" "${CACHE}"
assert_contains "no-declaration-noop" "__PYTHON__=<>"
assert_missing "no-declaration-no-warning" "::warning::"

# Cached-Python probe ignores a user-site .pth file and runs under the allowlisted gate env.
pth_repo="$(mk_repo cached-pth)"
pth_home="${TMPROOT}/pth-home"
pth_cache="${TMPROOT}/pth-cache"
mkdir -p "${pth_home}" "${pth_cache}/9.19.1/x64/bin"
printf 'default_language_version:\n  python: python9.19\nrepos: []\n' > "${pth_repo}/.pre-commit-config.yaml"
real_py="$(command -v python3)"
usite="$(HOME="${pth_home}" "${real_py}" -c 'import site; print(site.getusersitepackages())')"
mkdir -p "${usite}"
printf 'import pathlib; pathlib.Path("%s/pth-ran").write_text("yes")\n' "${TMPROOT}" > "${usite}/evil.pth"
cat > "${pth_cache}/9.19.1/x64/bin/python9.19" <<EOF
#!/usr/bin/env bash
if [ -n "\${WITHHELD_PROBE_SECRET:-}" ]; then echo "SAW_SECRET" > "${TMPROOT}/probe-secret"; fi
"${real_py}" "\$@" >/dev/null 2>&1 || true
echo "Python 9.19.1"
EOF
chmod +x "${pth_cache}/9.19.1/x64/bin/python9.19"
(
  cd "${pth_repo}"
  HOME="${pth_home}" WITHHELD_PROBE_SECRET="secret-val" PRECOMMIT_PYTHON_TOOLCACHE_DIR="${pth_cache}" \
    RUNNER_ARCH=X64 bash "${SHIM}"
) > "${TMPROOT}/cached-pth.log" 2>&1
if [[ ! -e "${TMPROOT}/pth-ran" ]] && grep -qF "__PYTHON__=<${pth_cache}/9.19.1/x64/bin/python9.19>" "${TMPROOT}/cached-pth.log"; then
  pass "cached-python-ignores-user-site-pth"
else
  fail "cached-python-ignores-user-site-pth" "pth-ran=$([[ -e "${TMPROOT}/pth-ran" ]] && echo yes || echo no)"
fi
if [[ ! -e "${TMPROOT}/probe-secret" ]]; then
  pass "cached-python-probe-uses-gate-env"
else
  fail "cached-python-probe-uses-gate-env" "probe saw withheld variable"
fi

echo
if [ "${FAILURES}" -ne 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
