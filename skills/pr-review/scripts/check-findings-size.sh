#!/usr/bin/env bash
# check-findings-size.sh — Deterministic pr-review step 6d challenger input split
# and prompt size guard.
#
# Invocation contract (authoritative):
#   check-findings-size.sh --findings <file> --challenge <file> --withheld <file> \
#     [--max-bytes <n>]
#
#   --findings   Merged finding set from steps 6a–6c (merge-findings.sh
#                --output): a JSON array of finding objects.
#   --challenge  Written: the findings the challenger receives (the composer's
#                --findings input), a JSON array.
#   --withheld   Written: the findings withheld from the challenger, a JSON
#                array, re-appended unchanged after the challenger's output is
#                consumed (step 6d item 3).
#   --max-bytes  Size guard threshold in bytes (default 320000).
#
#   Runtime invocation (interim #1672 shape, mirrors risk-tier1.sh):
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/check-findings-size.sh" ...
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME.
#
# Rules:
#   Always withheld  Findings with category `sub-agent-failure`.
#   Size guard       The remaining findings are measured as the UTF-8 byte
#                    length of their compact JSON array. When that exceeds
#                    --max-bytes, findings with severity `low` or `info` are
#                    withheld as well. The default 320000 bytes stands for
#                    80 000 tokens at an estimated 4 bytes per token; models
#                    cannot count tokens, so the guard measures bytes.
#   Order            Both outputs keep the input order; every input finding
#                    lands in exactly one output, duplicates included.
#   Summary          One line on stdout:
#                    bytes=<n> max_bytes=<n> size_guard=<triggered|not-triggered> challenge=<n> withheld=<n>
#
# Exit codes: 0 success; 2 usage or environment error; 3 invalid findings
# input. On exit 3 both output files are removed, so a prior run's files are
# never left consumable; on exit 2 no output file is written or touched.

set -euo pipefail

DEFAULT_MAX_BYTES=320000

die() {
  printf 'check-findings-size: %s\n' "$1" >&2
  exit "${2:-2}"
}

usage() {
  die "usage: check-findings-size.sh --findings <file> --challenge <file> --withheld <file> [--max-bytes <n>]"
}

command -v jq >/dev/null 2>&1 || die "jq not found"

findings="" challenge="" withheld="" max_bytes="${DEFAULT_MAX_BYTES}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --findings|--challenge|--withheld|--max-bytes)
      [[ $# -ge 2 && -n "$2" ]] || usage
      case "$1" in
        --findings) findings="$2" ;;
        --challenge) challenge="$2" ;;
        --withheld) withheld="$2" ;;
        --max-bytes) max_bytes="$2" ;;
      esac
      shift 2
      ;;
    *) usage ;;
  esac
done
[[ -n "${findings}" && -n "${challenge}" && -n "${withheld}" ]] || usage
[[ "${max_bytes}" =~ ^[0-9]+$ ]] || die "--max-bytes must be a non-negative integer"

# Exit-3 failure: remove any outputs left by a prior run so a failed run cannot
# leave stale challenge/withheld files consumable.
die_invalid() {
  rm -f -- "${challenge}" "${withheld}"
  die "$1" 3
}

[[ -r "${findings}" ]] || die_invalid "findings not readable: ${findings}"

if ! split="$(jq -c -s --argjson max "${max_bytes}" '
    if length != 1 then error("expected exactly one JSON document") else .[0] end
    | if type != "array" then error("not a JSON array") else . end
    | if all(.[]; type == "object") | not then error("finding is not an object") else . end
    | map(select(.category != "sub-agent-failure")) as $candidates
    | ($candidates | tojson | utf8bytelength) as $bytes
    | ($bytes > $max) as $triggered
    | def challenged: .category != "sub-agent-failure"
        and (($triggered and (.severity == "low" or .severity == "info")) | not);
      {bytes: $bytes, triggered: $triggered,
       challenge: map(select(challenged)),
       withheld: map(select(challenged | not))}
  ' "${findings}" 2>/dev/null)"; then  # SH-009: jq's stderr is noise; the exit code drives the die_invalid path
  die_invalid "invalid findings input: ${findings}"
fi

challenge_tmp="$(mktemp)"
withheld_tmp="$(mktemp)"
trap 'rm -f "${challenge_tmp}" "${withheld_tmp}"' EXIT
jq '.challenge' <<<"${split}" > "${challenge_tmp}"
jq '.withheld' <<<"${split}" > "${withheld_tmp}"
mv "${challenge_tmp}" "${challenge}"
mv "${withheld_tmp}" "${withheld}"

jq -r --argjson max "${max_bytes}" '
  "bytes=\(.bytes) max_bytes=\($max) size_guard=\(if .triggered then "triggered" else "not-triggered" end) challenge=\(.challenge | length) withheld=\(.withheld | length)"
' <<<"${split}"
