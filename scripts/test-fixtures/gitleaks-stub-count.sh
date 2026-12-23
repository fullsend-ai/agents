#!/usr/bin/env bash
# gitleaks-stub-count.sh — for test stubs of gitleaks: given gitleaks'
# arguments, print the "N commits scanned." line the real gitleaks would
# print for a --log-opts history scan, so gitleaks_scan_history's count
# check sees the expected value. Prints nothing for other scan modes.
#
# Usage (inside a stub): bash "${GITLEAKS_STUB_COUNT}" "$@" >&2

set -uo pipefail

# shellcheck source=../lib/gitleaks-scan.lib.sh
source "${BASH_SOURCE[0]%/*}/../lib/gitleaks-scan.lib.sh"

log_opts=""
while [ $# -gt 0 ]; do
  case "$1" in
    --log-opts=*) log_opts="${1#--log-opts=}" ;;
    --log-opts) log_opts="${2:-}"; shift ;;
  esac
  shift
done
[ -n "${log_opts}" ] || exit 0

read -r -a words <<< "${log_opts}"
_GLS_WORK="$(mktemp -d)" || exit 0
trap 'rm -rf "${_GLS_WORK}"' EXIT
if count="$(_gitleaks_scan_expected_commits "${words[@]}" 2>/dev/null)"; then
  echo "INF ${count} commits scanned."
fi
exit 0
