#!/usr/bin/env bash
# shellcheck shell=bash
# Scribe's host-selected provenance is separate from model-proposed labels.

[[ -n "${SCRIBE_LABELS_SH_LOADED:-}" ]] && return 0
SCRIBE_LABELS_SH_LOADED=1

# shellcheck source=label-guard.lib.sh
source "${BASH_SOURCE[0]%/*}/label-guard.lib.sh"

# Return a JSON array. The second argument is supplied only by the post-script,
# never read from a proposed label list. Both spellings support staged rollout.
scribe_filter_labels() {
  local raw="$1" provenance="${2:-}" labels
  labels=$(jq -cn --arg raw "${raw}" '
    ($raw | try fromjson catch $raw) |
    if type == "array" then . elif type == "string" then split(",") else [] end
  ')
  labels=$(label_filter_untrusted_json "${labels}")
  case "${provenance}" in
    meeting-notes|fs:scribe:meeting-notes) ;;
    *) provenance="" ;;
  esac
  jq -c --arg provenance "${provenance}" '
    (if $provenance == "" then . else [$provenance] + . end) |
    reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
  ' <<<"${labels}"
}
