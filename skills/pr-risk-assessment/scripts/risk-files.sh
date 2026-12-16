#!/usr/bin/env bash
# risk-files.sh — Write the PR's changed-file lists for the Tier 2 commands
# from the forge files list, so no file name is typed into a command.
#
# Usage: risk-files.sh <sample-out> <names-out>
#   <sample-out>  one `path=lines_changed` line per file (risk-score.sh --sample input)
#   <names-out>   one path per line (the loop input and the change-coupling exclusions)
#
# Reads <workspace>/pr-files.json (GitHub) or, when absent, <workspace>/mr-changes.json
# (GitLab, lines changed counted from each diff's +/- lines). The workspace is
# /sandbox/workspace unless RISK_WORKSPACE is set. Empty names and names with a
# control, line-separator or format character, a leading `#`, or leading or
# trailing whitespace are left
# out: they cannot be one clean line of either file.
# Exits non-zero with a stderr diagnostic when neither file can be read.

set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: risk-files.sh <sample-out> <names-out>" >&2
  exit 2
fi
ws="${RISK_WORKSPACE:-/sandbox/workspace}"
src="${ws}/pr-files.json"
if ! test -f "${src}"; then
  src="${ws}/mr-changes.json"
fi
if ! jq -r '
  (if type == "array" then .[] | [.filename, .changes]
   else .changes[] | [.new_path, ([(.diff // "") | scan("(?m)^[+-]")] | length)] end)
  | select(.[0] | type == "string" and length > 0 and (test("^#|^\\s|\\s$|[\\p{Cc}\\p{Zl}\\p{Zp}\\p{Cf}]") | not))
  | "\(.[0])=\(.[1] // 0)"' "${src}" > "$1"; then
  echo "risk-files.sh: cannot read the changed-files list: ${src}" >&2
  exit 1
fi
sed 's/=[0-9]*$//' "$1" > "$2"
