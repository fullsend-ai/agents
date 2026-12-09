#!/usr/bin/env bash
# repo-python-test.sh — Tests for ensure_repo_python_on_path.
#
# pre-commit resolves a hook's language_version through PATH, and the GitHub
# runner images keep newer interpreters off it (3.14 sits in the tool cache
# until actions/setup-python or setup-uv runs). These cases pin the declaration
# precedence and the no-op guarantees against a fake tool cache. Versions are
# deliberately impossible (9.x) so no host interpreter can shadow them.
#
# Run from the repo root:
#   bash scripts/precommit-interpreter-test.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# gha_echo is defined by the sourcing script in production.
gha_echo() { printf '::%s::%s\n' "${1:-}" "${2:-}"; }
# shellcheck source=lib/precommit-gate.lib.sh
source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"

FAILURES=0
TMPROOT="$(mktemp -d)"
trap 'rm -rf "${TMPROOT}"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1 — $2"; FAILURES=$((FAILURES + 1)); }

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# mk_repo <name> — empty directory under TMPROOT; prints its path.
mk_repo() {
  local d="${TMPROOT}/$1"
  mkdir -p "${d}"
  printf '%s' "${d}"
}

# mk_toolcache <root> <version> [arch] — one fake GitHub tool-cache entry,
# with the python3 / pythonX.Y pair the real tool cache ships.
mk_toolcache() {
  local root="$1" version="$2" arch="${3:-x64}" minor
  minor="${version%.*}"
  mkdir -p "${root}/${version}/${arch}/bin"
  printf '#!/bin/sh\nexit 0\n' > "${root}/${version}/${arch}/bin/python3"
  cp "${root}/${version}/${arch}/bin/python3" "${root}/${version}/${arch}/bin/python${minor}"
  chmod +x "${root}/${version}/${arch}/bin/python3" \
           "${root}/${version}/${arch}/bin/python${minor}"
}

# The helper runs in its own process with a controlled PATH: the host PATH
# would otherwise satisfy the lookup for real interpreters and hide the code
# path under test.
SHIM="${TMPROOT}/run-helper.sh"
cat > "${SHIM}" <<SHIMEOF
#!/usr/bin/env bash
set -uo pipefail
gha_echo() { printf '::%s::%s\n' "\${1:-}" "\${2:-}"; }
source "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
ensure_repo_python_on_path
printf '\n__PATH__=%s\n' "\${PATH}"
SHIMEOF
chmod +x "${SHIM}"

# run_helper <case> <repo> <cache> [path_prefix]
#   Runs the helper with cwd=<repo>, PATH=/usr/bin:/bin (plus prefix) and the
#   tool cache redirected; the combined output lands in ${LOG}.
run_helper() {
  local case_name="$1" repo="$2" cache="$3" prefix="${4:-}"
  local run_path="/usr/bin:/bin"
  if [ -n "${prefix}" ]; then
    run_path="${prefix}:${run_path}"
  fi
  LOG="${TMPROOT}/${case_name}.log"
  (
    cd "${repo}" || exit 1
    PATH="${run_path}" PRECOMMIT_PYTHON_TOOLCACHE_DIR="${cache}" bash "${SHIM}"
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

# ---------------------------------------------------------------------------
# Declaration precedence
# ---------------------------------------------------------------------------

# default_language_version is what pre-commit enforces, so it outranks the
# dev-facing .python-version.
repo="$(mk_repo pin-wins)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
printf '9.13.9\n' > "${repo}/.python-version"
run_helper pin-wins "${repo}" "${CACHE}"
assert_contains "precommit-pin-wins-over-python-version" "using Python 9.14 from"
assert_contains "precommit-pin-prepends-to-path" "__PATH__=${CACHE}/9.14.7/x64/bin:"

# The pin may be quoted; normalization strips quotes before the lookup.
repo="$(mk_repo pin-quoted)"
printf 'default_language_version:\n  python: "9.14"\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper pin-quoted "${repo}" "${CACHE}"
assert_contains "quoted-pin-normalized" "using Python 9.14 from"

# No pin in the config: fall back to .python-version, and to the arm64
# tool-cache layout when that is the only one present.
repo="$(mk_repo python-version)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '9.13.9\n' > "${repo}/.python-version"
run_helper python-version "${repo}" "${CACHE}"
assert_contains "python-version-file-resolved" \
  "using Python 9.13 from ${CACHE}/9.13.9/arm64/bin"

# .python-version may carry the uv form (cpython-3.14.10) or a full patch.
repo="$(mk_repo python-version-uv-form)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf 'cpython-9.13.9\n' > "${repo}/.python-version"
run_helper python-version-uv-form "${repo}" "${CACHE}"
assert_contains "python-version-uv-form-normalized" "using Python 9.13 from"

# requires-python pinned to one minor is a usable declaration.
repo="$(mk_repo requires-python)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '[project]\nrequires-python = "==9.12.*"\n' > "${repo}/pyproject.toml"
run_helper requires-python "${repo}" "${CACHE}"
assert_contains "requires-python-pin-resolved" "using Python 9.12 from"

# "==9.12" without the wildcard names the same pin.
repo="$(mk_repo requires-python-exact)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '[project]\nrequires-python = "==9.12"\n' > "${repo}/pyproject.toml"
run_helper requires-python-exact "${repo}" "${CACHE}"
assert_contains "requires-python-exact-resolved" "using Python 9.12 from"

# .python-version outranks requires-python: it names the interpreter the repo
# develops against, while requires-python only bounds what the package supports.
repo="$(mk_repo python-version-beats-requires-python)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '9.13.9\n' > "${repo}/.python-version"
printf '[project]\nrequires-python = "==9.12.*"\n' > "${repo}/pyproject.toml"
run_helper python-version-beats-requires-python "${repo}" "${CACHE}"
assert_contains "python-version-outranks-requires-python" "using Python 9.13 from"

# A range says nothing about which interpreter the hooks need.
repo="$(mk_repo requires-python-range)"
printf 'repos: []\n' > "${repo}/.pre-commit-config.yaml"
printf '[project]\nrequires-python = ">=9.12"\n' > "${repo}/pyproject.toml"
run_helper requires-python-range "${repo}" "${CACHE}"
assert_missing "requires-python-range-ignored" "using Python"
assert_missing "requires-python-range-no-warning" "::warning::"

# ---------------------------------------------------------------------------
# No-ops and the unsatisfiable case
# ---------------------------------------------------------------------------

# "python3" means "whatever the runner has" — not a version to resolve.
repo="$(mk_repo unpinned)"
printf 'default_language_version:\n  python: python3\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper unpinned "${repo}" "${CACHE}"
assert_missing "unpinned-python3-noop" "using Python"
assert_missing "unpinned-python3-no-warning" "::warning::"

# An unpinned default_language_version must not shadow the other sources.
repo="$(mk_repo unpinned-falls-through)"
printf 'default_language_version:\n  python: python3\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
printf '9.13.9\n' > "${repo}/.python-version"
run_helper unpinned-falls-through "${repo}" "${CACHE}"
assert_contains "unpinned-pin-falls-through-to-python-version" "using Python 9.13 from"

# Already on PATH: nothing to do, nothing to say.
repo="$(mk_repo on-path)"
printf 'default_language_version:\n  python: python9.11\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
ONPATH="${TMPROOT}/onpath"
mkdir -p "${ONPATH}"
printf '#!/bin/sh\nexit 0\n' > "${ONPATH}/python9.11"
chmod +x "${ONPATH}/python9.11"
run_helper on-path "${repo}" "${CACHE}" "${ONPATH}"
assert_missing "already-on-path-no-message" "using Python"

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
assert_missing "no-declaration-noop" "using Python"
assert_missing "no-declaration-no-warning" "::warning::"

echo
if [ "${FAILURES}" -ne 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
