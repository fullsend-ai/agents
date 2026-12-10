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
#   bash scripts/repo-python-test.sh

set -uo pipefail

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

# The helper runs in its own process so its PATH changes stay inside the test.
# Keep the runner's YAML parser on PATH; the fake versions cannot match it.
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

# The selected interpreter is visible to pre-commit without replacing the
# caller's Python for the rest of the post-script.
repo="$(mk_repo gate-path)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
runner_bin="${TMPROOT}/runner-bin"
mkdir -p "${runner_bin}"
cat > "${runner_bin}/pre-commit" <<'EOF'
#!/bin/sh
test "$(command -v python3)" = "${EXPECTED_GATE_PYTHON}"
EOF
cat > "${runner_bin}/python3" <<'EOF'
#!/bin/sh
exec "${RUNNER_PYTHON}" "$@"
EOF
chmod +x "${runner_bin}/pre-commit" "${runner_bin}/python3"
LOG="${TMPROOT}/gate-path.log"
if (
  cd "${repo}" || exit 1
  RUNNER_PYTHON="$(command -v python3)"
  export RUNNER_PYTHON
  export PATH="${runner_bin}:${PATH}"
  export PRECOMMIT_PYTHON_TOOLCACHE_DIR="${CACHE}"
  export EXPECTED_GATE_PYTHON="${CACHE}/9.14.7/x64/bin/python3"
  original_path="${PATH}"
  files=(README.md)
  PRECOMMIT_GATE_AUTOFIX=false precommit_run_gate files base..HEAD main base
  [[ "${PRECOMMIT_GATE_RESULT}" == pass && "${PATH}" == "${original_path}" &&
     "$(command -v python3)" == "${runner_bin}/python3" && "${files[*]}" == README.md ]]
) > "${LOG}" 2>&1; then
  pass "gate-keeps-selected-python-local"
else
  fail "gate-keeps-selected-python-local" "expected a pass and unchanged PATH, Python, and file list; got: $(cat "${LOG}")"
fi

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
  printf '9.13.9\n' > "${repo}/.python-version"
  run_helper "${yaml_case}" "${repo}" "${CACHE}"
  assert_contains "${yaml_case}-resolves-precommit-pin" "__PATH__=${CACHE}/9.14.7/x64/bin:"
  run_helper "${yaml_case}-no-parser" "${repo}" "${CACHE}" "${no_parser_bin}"
  assert_contains "${yaml_case}-resolves-without-yq-or-pyyaml" "__PATH__=${CACHE}/9.14.7/x64/bin:"
done

# Fullsend's container runner ships PyYAML; it need not have yq.
no_yq_bin="${TMPROOT}/no-yq"
mkdir -p "${no_yq_bin}"
printf '#!/bin/sh\nexit 127\n' > "${no_yq_bin}/yq"
chmod +x "${no_yq_bin}/yq"
repo="$(mk_repo pyyaml)"
printf 'default_language_version: {python: &version python9.14} # CI pin\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
run_helper pyyaml "${repo}" "${CACHE}" "${no_yq_bin}"
assert_contains "pyyaml-resolves-precommit-pin-without-yq" "__PATH__=${CACHE}/9.14.7/x64/bin:"

# Actions exposes its actual cache root on both hosted and self-hosted runners.
repo="$(mk_repo runner-cache)"
printf 'default_language_version:\n  python: python9.14\nrepos: []\n' \
  > "${repo}/.pre-commit-config.yaml"
runner_cache="${TMPROOT}/self-hosted/_work/_tool"
mk_toolcache "${runner_cache}/Python" 9.14.5 x64
run_helper runner-cache "${repo}" "" "" "${runner_cache}"
assert_contains "runner-tool-cache-root-resolved" "__PATH__=${runner_cache}/Python/9.14.5/x64/bin:"
run_helper cache-override "${repo}" "${CACHE}" "" "${runner_cache}"
assert_contains "explicit-cache-override-wins" "__PATH__=${CACHE}/9.14.7/x64/bin:"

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
