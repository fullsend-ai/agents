#!/usr/bin/env bash
# Tests for eval/lint-cases.sh's repo-link check, then the lint itself over
# every agent's real cases, so a case whose repo link dangles fails CI.
# Requires yq.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
FAILURES=0

# The lint reads the cases beside itself, so it runs from a scratch copy.
demo="${WORK}/eval/demo"
mkdir -p "${demo}/cases" "${demo}/repos/real"
cp "${SCRIPT_DIR}/lint-cases.sh" "${WORK}/eval/"
printf 'judges:\n  - name: max_cost\n' > "${demo}/eval.yaml"
touch "${demo}/repos/file"
for c in dangling linked no-repo plain to-file; do
  mkdir -p "${demo}/cases/${c}"
  printf 'max_cost_usd: 1\n' > "${demo}/cases/${c}/annotations.yaml"
done
ln -s ../../repos/missing "${demo}/cases/dangling/repo"
ln -s ../../repos/real "${demo}/cases/linked/repo"
mkdir "${demo}/cases/plain/repo"
ln -s ../../repos/file "${demo}/cases/to-file/repo"

rc=0
out="$(bash "${WORK}/eval/lint-cases.sh" demo 2>&1)" || rc=$?
want=$'FAIL: dangling: repo is a symlink that does not resolve to a directory
FAIL: to-file: repo is a symlink that does not resolve to a directory'
if [[ $rc -ne 0 && "$(grep '^FAIL' <<< "$out")" == "$want" ]]; then
  echo "PASS: a repo link that does not resolve to a directory fails the lint, and only that"
else
  echo "FAIL: repo-link lint (exit ${rc}): ${out}"
  FAILURES=$((FAILURES + 1))
fi

for eval_yaml in "${SCRIPT_DIR}"/*/eval.yaml; do
  agent="$(basename "$(dirname "$eval_yaml")")"
  if out="$(bash "${SCRIPT_DIR}/lint-cases.sh" "$agent" 2>&1)"; then
    echo "PASS: ${agent} cases pass the lint"
  else
    echo "FAIL: ${agent} cases: ${out}"
    FAILURES=$((FAILURES + 1))
  fi
done

[[ $FAILURES -eq 0 ]]
