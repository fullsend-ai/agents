#!/usr/bin/env bash
# post-cve.sh — Post the cve agent's assessment on the work item.
#
# Runs on the runner after the sandbox exits. The working directory is the
# run directory. The agent writes no result file of its own: its only tool,
# `cve`, records the assessment in a case history under the run's output,
# iteration-<N>/output/cve-case/revision-<NNNN>.json. This script reads the
# newest record.
#
# Treat the record as untrusted: its judgment is model output. Only the
# fields named below are read, each is type-checked, the outcome must be one
# of four fixed words, text is flattened and capped before it is shown, and
# the comment travels on stdin, never on a command line.
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the work item
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Jira-sourced runs: when FULLSEND_WORK_ITEM_SOURCE is "jira", the result is
# written to the Jira issue at FULLSEND_WORK_ITEM_URL (exported by
# `fullsend run`).
#
# Optional env vars:
#   RUNNER_TEMP or RUNNER_TEMP_PROJECT_DIR — where the pre-script left
#     checks.md, the lockfile facts shown above the assessment
#   POST_CVE_DRY_RUN — 1 prints the comment instead of posting it. When it is
#     set and not empty, it wins over FULLSEND_DRY_RUN.
#   FULLSEND_DRY_RUN — 1 is a dry run when POST_CVE_DRY_RUN is unset or empty.

# The tracker library is shared with the triage scripts. This script calls
# its address and comment functions only, so the label and issue functions it
# also defines are never reached here.
# shellcheck disable=SC2317

set -euo pipefail

# ${#var} counts characters in a UTF-8 locale and bytes under C/POSIX.
export LC_ALL="${LC_ALL:-C.UTF-8}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/cve-ops.lib.sh
source "${SCRIPT_DIR}/lib/cve-ops.lib.sh"

cve_route_jira_source

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"

# shellcheck source=lib/triage-ops.lib.sh
source "${SCRIPT_DIR}/lib/triage-ops.lib.sh"

tracker_validate_issue_url
tracker_parse_issue_url

# The work item names the CVE. Read it again here instead of trusting the
# sandbox's output: a record for another CVE is refused below.
admitted="$(cve_admitted_id)" || { echo "post-cve: could not read the work item" >&2; exit 1; }
if [[ -z "${admitted}" ]]; then
  echo "post-cve: the work item names no CVE" >&2
  exit 1
fi

# The lockfile facts the pre-script found, when this job still has them.
checks_md=""
stage_dir="$(cve_stage_dir)"
if [[ -n "${stage_dir}" && -f "${stage_dir}/checks.md" && ! -L "${stage_dir}/checks.md" ]]; then
  checks_md="$(head -c 16000 "${stage_dir}/checks.md")"
fi

# Newest case record: the highest-numbered iteration that has a case
# history, then its highest-numbered revision. Compared numerically, because
# a glob puts iteration-10 before iteration-9.
RECORD=""
_best_iteration=-1
for _dir in iteration-*/output/cve-case; do
  [[ -d "${_dir}" && ! -L "${_dir}" ]] || continue
  _n="${_dir%/output/cve-case}"
  _n="${_n#iteration-}"
  [[ "${_n}" =~ ^[0-9]+$ ]] || continue
  _best_revision=-1
  _candidate=""
  for _file in "${_dir}"/revision-*.json; do
    [[ -f "${_file}" && ! -L "${_file}" ]] || continue
    _r="${_file##*/revision-}"
    _r="${_r%.json}"
    [[ "${_r}" =~ ^[0-9]{4}$ ]] || continue
    if (( 10#${_r} > _best_revision )); then
      _best_revision=$(( 10#${_r} ))
      _candidate="${_file}"
    fi
  done
  if [[ -n "${_candidate}" ]] && (( _n > _best_iteration )); then
    _best_iteration="${_n}"
    RECORD="${_candidate}"
  fi
done

# finish VERDICT SUMMARY BODY — post and stop.
finish() {
  local body
  body="$(cve_render_comment "${admitted}" "$1" "$2" "$3" agent)"
  cve_post_comment "${body}"
  echo "post-cve: ${admitted} $1"
  exit 0
}

if [[ -z "${RECORD}" ]]; then
  finish error "The agent ended without opening the case, so there is no assessment." "${checks_md}"
fi
if (( $(wc -c < "${RECORD}") > 1048576 )) || ! jq empty "${RECORD}" 2>/dev/null; then
  echo "post-cve: the case record is not readable JSON of a normal size" >&2
  exit 1
fi

# Field allowlist: anything else in the record is ignored by construction.
record_cve=$(jq -r 'if (.state.selection.alert.cve | type) == "string" then .state.selection.alert.cve else empty end' "${RECORD}")
count=$(jq -r 'if (.state.assessments | type) == "array" then (.state.assessments | length) else 0 end' "${RECORD}")
outcome=$(jq -r 'if (.state.assessments | type) == "array" and (.state.assessments | length) > 0 and (.state.assessments[-1].outcome | type) == "string" then .state.assessments[-1].outcome else empty end' "${RECORD}")
text=$(jq -r 'if (.state.assessments | type) == "array" and (.state.assessments | length) > 0 and (.state.assessments[-1].summary | type) == "string" then .state.assessments[-1].summary else empty end' "${RECORD}")

if [[ "${record_cve}" != "${admitted}" ]]; then
  echo "post-cve: the case record is for a different CVE than the work item" >&2
  exit 1
fi
if [[ "${count}" -eq 0 ]]; then
  finish error "The agent opened the case but recorded no assessment." "${checks_md}"
fi

# The one-line summary is fixed words only. No value from the record goes
# into it, so it renders the same on all three trackers.
case "${outcome}" in
  affected)
    verdict=affected
    summary="A version inside the vulnerable range is locked, and the recorded evidence meets every prerequisite of the advisory."
    ;;
  not_affected)
    verdict=not_affected
    summary="A version inside the vulnerable range is locked, but a prerequisite of the advisory is not met here."
    ;;
  uncertain)
    verdict=uncertain
    summary="A version inside the vulnerable range is locked. Whether the vulnerable code can be reached is not settled."
    ;;
  failed)
    verdict=error
    summary="The assessment did not complete."
    ;;
  *)
    # outcome is model output: never echo it raw. A value carrying CR/LF
    # would split the runner's log line, so flatten it and cap it first.
    shown="${outcome//[$'\r\n']/ }"
    printf '%s\n' "post-cve: outcome must be affected, not_affected, uncertain or failed (got '${shown:0:40}')" >&2
    exit 1
    ;;
esac

# The body: lockfile facts, then the model's reading, its prerequisite
# findings and the evidence it could not get.
body="${checks_md}"
[[ -z "${body}" ]] || body+=$'\n\n'
body+=$'#### Assessment\n\n'
if [[ -n "${text}" ]]; then
  body+="> $(cve_plain_line "${text}" 2000)"$'\n\n'
fi

rows=""
while IFS=$'\t' read -r status condition; do
  [[ -n "${condition}" ]] || continue
  case "${status}" in
    met) shown_status="met" ;;
    not_met) shown_status="**not met**" ;;
    unknown) shown_status="not known" ;;
    *) continue ;;
  esac
  rows+="| $(cve_plain_line "${condition}" 300) | ${shown_status} |"$'\n'
done < <(jq -r '(.state.assessments[-1].prerequisites // []) | if type == "array" then .[:16][] else empty end
  | select((.condition | type) == "string" and (.status | type) == "string")
  | [.status, (.condition | gsub("[\\t\\r\\n]"; " "))] | @tsv' "${RECORD}")
if [[ -n "${rows}" ]]; then
  body+=$'| What must be true for the vulnerability to apply | Finding |\n|---|---|\n'
  body+="${rows}"$'\n'
fi

gaps=""
while IFS= read -r gap; do
  [[ -n "${gap}" ]] || continue
  gaps+="- $(cve_plain_line "${gap}" 300)"$'\n'
done < <(jq -r '(.state.assessments[-1].gaps // []) | if type == "array" then .[:16][] else empty end
  | select(type == "string") | gsub("[\\t\\r\\n]"; " ")' "${RECORD}")
if [[ -n "${gaps}" ]]; then
  body+=$'Evidence the assessment did not have:\n\n'
  body+="${gaps}"
fi

# Keep the whole comment inside the cap, marker included.
TRUNCATION_MARKER=$'\n\n_(truncated)_'
if (( ${#body} > CVE_MAX_COMMENT_CHARS )); then
  keep=$(( CVE_MAX_COMMENT_CHARS - ${#TRUNCATION_MARKER} ))
  if (( keep < 0 )); then keep=0; fi
  body="${body:0:${keep}}${TRUNCATION_MARKER}"
fi

finish "${verdict}" "${summary}" "${body}"
