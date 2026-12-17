#!/usr/bin/env bash
# lint-harnesses.sh — Run `fullsend lint` over every published harness.
#
# `fullsend lint --fullsend-dir .` lints only the agents the repo-root
# config.yaml registers. That file is the eval workspace: it registers eval
# overlays for some agents and leaves others (such as harness/scribe.yaml)
# out entirely, so a SeverityError in an unregistered published harness
# would pass the gate.
#
# This script runs two lints:
#   1. The repo-root config as it is (the eval workspace and its overlays).
#   2. A copy of the tracked tree whose config.yaml keeps the root header
#      (remote resources, model aliases) and registers every
#      harness/*.yaml and harness/*.yml directly, so each published harness
#      is linted as consumers compose it.
#
# fullsend lint refuses absolute and `..` agent sources, which is why the
# second lint runs in a copy instead of from a side config directory.
#
# Usage (from anywhere inside the repo):
#   bash scripts/lint-harnesses.sh [extra fullsend lint flags, e.g. --offline]
#
# Exits non-zero if either lint reports an error-level diagnostic.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FULLSEND_BIN="${FULLSEND_BIN:-fullsend}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

echo "==> fullsend lint: repo-root config.yaml"
"${FULLSEND_BIN}" lint --fullsend-dir "${REPO_ROOT}" "$@"

copy="${work}/published"
mkdir -p "${copy}"
(cd "${REPO_ROOT}" && git ls-files -z | xargs -0 tar cf -) | tar xf - -C "${copy}"

shopt -s nullglob
harnesses=()
for f in "${copy}"/harness/*.yaml "${copy}"/harness/*.yml; do
  harnesses+=("harness/${f##*/}")
done
shopt -u nullglob
if [ "${#harnesses[@]}" -eq 0 ]; then
  echo "lint-harnesses.sh: no harness/*.yaml files found" >&2
  exit 1
fi

{
  awk '/^agents:/ { exit } { print }' "${REPO_ROOT}/config.yaml"
  echo "agents:"
  for h in "${harnesses[@]}"; do
    printf '  - source: %s\n' "${h}"
  done
} > "${copy}/config.yaml"

echo "==> fullsend lint: every published harness (${harnesses[*]})"
"${FULLSEND_BIN}" lint --fullsend-dir "${copy}" "$@"
