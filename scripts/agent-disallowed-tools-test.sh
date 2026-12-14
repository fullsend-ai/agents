#!/usr/bin/env bash
# agent-disallowed-tools-test.sh — Verify every agent definition denies the
# wake-up and scheduling tools that can keep a headless run idle after its
# final answer.
#
# Run from the repo root:
#   bash scripts/agent-disallowed-tools-test.sh
#
# Integrated into Makefile's script-test target.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
AGENTS_DIR="${AGENTS_DIR:-${REPO_ROOT}/agents}"
FAILURES=0

REQUIRED_TOOLS=(
  ScheduleWakeup
  CronCreate
  CronDelete
  CronList
  Monitor
  RemoteTrigger
  PushNotification
)

shopt -s nullglob
AGENT_FILES=("${AGENTS_DIR}"/*.md)
shopt -u nullglob

if [[ ${#AGENT_FILES[@]} -eq 0 ]]; then
  echo "FAIL: no agent definitions found in ${AGENTS_DIR}"
  exit 1
fi

for file in "${AGENT_FILES[@]}"; do
  name="$(basename "${file}")"

  # Extract the disallowedTools value from the leading frontmatter block.
  value="$(awk '
    NR == 1 && $0 == "---" { in_fm = 1; next }
    NR == 1 { exit }
    in_fm && $0 == "---" { exit }
    in_fm && /^disallowedTools:/ { sub(/^disallowedTools:[[:space:]]*/, ""); print; exit }
  ' "${file}")"

  if [[ -z "${value}" ]]; then
    echo "FAIL: ${name} — frontmatter has no disallowedTools entry"
    FAILURES=$((FAILURES + 1))
    continue
  fi

  IFS=',' read -r -a entries <<<"${value}"
  for tool in "${REQUIRED_TOOLS[@]}"; do
    found=0
    for entry in "${entries[@]}"; do
      entry="${entry#"${entry%%[![:space:]]*}"}"
      entry="${entry%"${entry##*[![:space:]]}"}"
      if [[ "${entry}" == "${tool}" ]]; then
        found=1
        break
      fi
    done
    if [[ ${found} -eq 1 ]]; then
      echo "PASS: ${name} disallows ${tool}"
    else
      echo "FAIL: ${name} — disallowedTools is missing ${tool}"
      FAILURES=$((FAILURES + 1))
    fi
  done
done

if [[ ${FAILURES} -gt 0 ]]; then
  echo ""
  echo "${FAILURES} check(s) failed"
  exit 1
fi

echo ""
echo "All checks passed"
