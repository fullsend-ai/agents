#!/usr/bin/env bash
# write-review-result.sh — Assemble, validate and write the review agent's
# pipeline result, $FULLSEND_OUTPUT_DIR/agent-result.json.
#
# Invocation contract (authoritative):
#   write-review-result.sh --action <action> --pr-number <n> --repo <owner/repo>
#     [--head-sha <sha>] [--body <file>] [--findings <file>]
#     [--dispositions <file>] [--label-actions <file>]
#     [--risk-assessment <file>] [--reason <reason>]
#
#   --action           approve | request-changes | comment | reject | failure
#   --pr-number        PR number (positive integer).
#   --repo             owner/repo (or nested GitLab path).
#   --head-sha         PR head commit SHA.
#   --body             Markdown review body file; trailing newlines are dropped.
#   --findings         JSON file: array of finding objects.
#   --dispositions     JSON file: array of disposition objects.
#   --label-actions    JSON file: the label_actions object.
#   --risk-assessment  JSON file: the risk_assessment object.
#   --reason           failure reason (schema enum).
#   Each value given is written to the result; nothing else is.
#
#   Required inputs per action (the schema's per-action required fields):
#     approve, comment          --head-sha, --body
#     request-changes, reject   --head-sha, --body, --findings
#     failure                   --reason
#
#   Runtime invocation (interim #1672 shape, mirrors risk-tier1.sh):
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/write-review-result.sh" ...
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME.
#
# Validation: after each write the script runs `fullsend-check-output` on the
# result, at most 3 attempts in all. When a check fails, the result is
# re-assembled from the same inputs with the mechanical fixes that the `at:`
# path in the check output names; when that path names none that apply (the
# check reports one error, sometimes a root-level one with no path), with
# every fix that applies. Each fix only rewrites a shape the schema always
# rejects. Fixes change JSON structure only; they never edit, invent, or
# reorder a finding, disposition, label, body, or other value:
#   wrap-findings / wrap-dispositions   (at: findings / dispositions) a file
#       holding {"findings": [...]} uses the inner array; a single object
#       becomes a one-item array.
#   drop-empty-findings                 (at: findings) an empty findings array
#       is omitted, except for request-changes and reject.
#   unwrap-label-actions / unwrap-risk-assessment   (at: label_actions /
#       risk_assessment) a file holding {"label_actions": {...}} uses the
#       inner object.
#   drop-empty-label-actions            (at: label_actions.actions)
#       label_actions with no actions is omitted.
#   trim-head-sha / trim-repo           (at: head_sha / repo) surrounding
#       whitespace is removed.
# A fix is applied only when it changes the result. When no fix applies, or
# after the third attempt, the last result stays in place as the best-effort
# JSON and the script exits 3. Exit 64 leaves any earlier result (such as the
# provisional failure result) untouched.
#
# Exit codes (agents/review.md exit code contract):
#   0 approve, 1 request-changes, 2 comment, 3 failure, 4 reject — the result
#     passed validation;
#   3 also when validation still fails (best-effort JSON written);
#   64 usage error (bad arguments, missing or unparseable input file, jq or
#     FULLSEND_OUTPUT_DIR missing) — nothing is written.

set -euo pipefail

MAX_ATTEMPTS=3

usage() {
  printf 'write-review-result: %s\n' "$1" >&2
  exit 64
}

ACTION="" PR_NUMBER="" REPO="" HEAD_SHA="" REASON=""
BODY_FILE="" FINDINGS_FILE="" DISPOSITIONS_FILE="" LABELS_FILE="" RISK_FILE=""
HAVE_HEAD_SHA=0 HAVE_REASON=0
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || usage "$1 needs a value"
  case "$1" in
    --action) ACTION="$2" ;;
    --pr-number) PR_NUMBER="$2" ;;
    --repo) REPO="$2" ;;
    --head-sha) HEAD_SHA="$2"; HAVE_HEAD_SHA=1 ;;
    --reason) REASON="$2"; HAVE_REASON=1 ;;
    --body) BODY_FILE="$2" ;;
    --findings) FINDINGS_FILE="$2" ;;
    --dispositions) DISPOSITIONS_FILE="$2" ;;
    --label-actions) LABELS_FILE="$2" ;;
    --risk-assessment) RISK_FILE="$2" ;;
    *) usage "unknown argument: $1" ;;
  esac
  shift 2
done

case "${ACTION}" in
  approve) EXIT_CODE=0 ;;
  request-changes) EXIT_CODE=1 ;;
  comment) EXIT_CODE=2 ;;
  failure) EXIT_CODE=3 ;;
  reject) EXIT_CODE=4 ;;
  *) usage "--action must be approve, request-changes, comment, reject, or failure" ;;
esac
[[ "${PR_NUMBER}" =~ ^[1-9][0-9]*$ ]] || usage "--pr-number must be a positive integer"
[[ -n "${REPO}" ]] || usage "--repo is required"
case "${ACTION}" in
  approve | comment | request-changes | reject)
    [[ "${HAVE_HEAD_SHA}" -eq 1 ]] || usage "--head-sha is required for ${ACTION}"
    [[ -n "${BODY_FILE}" ]] || usage "--body is required for ${ACTION}"
    ;;
  failure)
    [[ "${HAVE_REASON}" -eq 1 ]] || usage "--reason is required for failure"
    ;;
esac
if [[ "${ACTION}" == request-changes || "${ACTION}" == reject ]]; then
  [[ -n "${FINDINGS_FILE}" ]] || usage "--findings is required for ${ACTION}"
fi

command -v jq >/dev/null 2>&1 || usage "jq is not on PATH"
[[ -n "${FULLSEND_OUTPUT_DIR:-}" ]] || usage "FULLSEND_OUTPUT_DIR is not set"
[[ -d "${FULLSEND_OUTPUT_DIR}" ]] || usage "FULLSEND_OUTPUT_DIR is not a directory: ${FULLSEND_OUTPUT_DIR}"
OUT="${FULLSEND_OUTPUT_DIR}/agent-result.json"

# jq arguments: each input is a named variable, null when not given.
JQ_ARGS=(--arg action "${ACTION}" --argjson pr_number "${PR_NUMBER}" --arg repo "${REPO}")
if [[ "${HAVE_HEAD_SHA}" -eq 1 ]]; then
  JQ_ARGS+=(--arg head_sha "${HEAD_SHA}")
else
  JQ_ARGS+=(--argjson head_sha null)
fi
if [[ "${HAVE_REASON}" -eq 1 ]]; then
  JQ_ARGS+=(--arg reason "${REASON}")
else
  JQ_ARGS+=(--argjson reason null)
fi
if [[ -n "${BODY_FILE}" ]]; then
  [[ -f "${BODY_FILE}" && -r "${BODY_FILE}" ]] || usage "--body file is not readable: ${BODY_FILE}"
  JQ_ARGS+=(--rawfile body "${BODY_FILE}")
else
  JQ_ARGS+=(--argjson body null)
fi
# json_input VAR FLAG FILE — add a slurped JSON file (or null) as $VAR.
json_input() {
  local var="$1" flag="$2" file="$3"
  if [[ -z "${file}" ]]; then
    JQ_ARGS+=(--argjson "${var}" null)
    return
  fi
  [[ -f "${file}" && -r "${file}" ]] || usage "${flag} file is not readable: ${file}"
  local count
  # jq stderr is suppressed because a parse failure is reported by the usage
  # message on the same line, which names the flag and file.
  count="$(jq -s 'length' "${file}" 2>/dev/null)" || usage "${flag} file is not valid JSON: ${file}"
  [[ "${count}" -ge 1 ]] || usage "${flag} file holds no JSON value: ${file}"
  JQ_ARGS+=(--slurpfile "${var}" "${file}")
}
json_input findings --findings "${FINDINGS_FILE}"
json_input dispositions --dispositions "${DISPOSITIONS_FILE}"
json_input label_actions --label-actions "${LABELS_FILE}"
json_input risk_assessment --risk-assessment "${RISK_FILE}"

# shellcheck disable=SC2016 # jq program, not shell expansions
ASSEMBLE='
  def fixed($n): $fixes | index($n) != null;
  def one: if . == null then null elif length == 1 then .[0] else . end;
  def as_array($k):
    if type == "object" and keys == [$k] and (.[$k] | type) == "array" then .[$k]
    elif type == "object" then [.]
    else . end;
  def unwrap($k):
    if type == "object" and keys == [$k] and (.[$k] | type) == "object" then .[$k] else . end;
  def trimmed: if type == "string" then sub("^\\s+"; "") | sub("\\s+$"; "") else . end;
  def opt($k; $v): if $v == null then {} else {($k): $v} end;

  ($findings | one
    | if . != null and fixed("wrap-findings") then as_array("findings") else . end
    | if fixed("drop-empty-findings") and . == []
         and ($action != "request-changes" and $action != "reject")
      then null else . end) as $f
  | ($dispositions | one
    | if . != null and fixed("wrap-dispositions") then as_array("dispositions") else . end) as $d
  | ($label_actions | one
    | if . != null and fixed("unwrap-label-actions") then unwrap("label_actions") else . end
    | if fixed("drop-empty-label-actions") and type == "object" and .actions == []
      then null else . end) as $l
  | ($risk_assessment | one
    | if . != null and fixed("unwrap-risk-assessment") then unwrap("risk_assessment") else . end) as $r
  | {action: $action, pr_number: $pr_number,
     repo: (if fixed("trim-repo") then $repo | trimmed else $repo end)}
    + opt("head_sha"; if fixed("trim-head-sha") then $head_sha | trimmed else $head_sha end)
    + opt("body"; if $body == null then null else $body | sub("\n+$"; "") end)
    + opt("findings"; $f)
    + opt("dispositions"; $d)
    + opt("reason"; $reason)
    + opt("label_actions"; $l)
    + opt("risk_assessment"; $r)
'

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# assemble FIXES_JSON DEST — write the result with the given fixes applied.
assemble() {
  jq -n "${JQ_ARGS[@]}" --argjson fixes "$1" "${ASSEMBLE}" > "$2"
}

ALL_FIXES="wrap-findings drop-empty-findings wrap-dispositions unwrap-label-actions
  drop-empty-label-actions unwrap-risk-assessment trim-head-sha trim-repo"

# fix_candidates PATH — the fixes that address a failure at a result path.
fix_candidates() {
  case "$1" in
    findings) echo wrap-findings drop-empty-findings ;;
    dispositions) echo wrap-dispositions ;;
    label_actions) echo unwrap-label-actions ;;
    label_actions.actions) echo drop-empty-label-actions ;;
    risk_assessment) echo unwrap-risk-assessment ;;
    head_sha) echo trim-head-sha ;;
    repo) echo trim-repo ;;
  esac
}

# apply_fixes FIX... — add each fix not yet applied that changes the result;
# print the names added.
apply_fixes() {
  local fix candidate
  for fix in "$@"; do
    jq -e --arg f "${fix}" 'index($f) != null' <<<"${FIXES}" >/dev/null && continue
    candidate="$(jq -c --arg f "${fix}" '. + [$f]' <<<"${FIXES}")"
    assemble "${candidate}" "${TMP_DIR}/candidate.json"
    if ! cmp -s "${TMP_DIR}/candidate.json" "${TMP_DIR}/result.json"; then
      FIXES="${candidate}"
      mv "${TMP_DIR}/candidate.json" "${TMP_DIR}/result.json"
      printf '%s ' "${fix}"
    fi
  done
}

FIXES='[]'
assemble "${FIXES}" "${TMP_DIR}/result.json" || usage "could not assemble the result from the inputs"
attempt=1
while :; do
  # Replace the result atomically so a failed write never leaves a
  # truncated file over the provisional result.
  cp "${TMP_DIR}/result.json" "${OUT}.tmp"
  mv "${OUT}.tmp" "${OUT}"

  check_rc=0
  check_out="$(fullsend-check-output "${OUT}" 2>&1)" || check_rc=$?
  printf '%s\n' "${check_out}" >&2
  if [[ "${check_rc}" -eq 0 ]]; then
    printf 'write-review-result: %s result written and validated (attempt %d)\n' \
      "${ACTION}" "${attempt}" >&2
    exit "${EXIT_CODE}"
  fi
  if [[ "${attempt}" -ge "${MAX_ATTEMPTS}" ]]; then
    printf 'write-review-result: validation still failing after %d attempts; best-effort result left in place\n' \
      "${attempt}" >&2
    exit 3
  fi

  path="$(sed -n 's/^[[:space:]]*at: //p' <<<"${check_out}" | head -n 1)"
  # FIXES is updated inside apply_fixes, so it must not run in a subshell.
  # shellcheck disable=SC2046 # word-split the fix list
  apply_fixes $(fix_candidates "${path}") > "${TMP_DIR}/applied"
  if [[ ! -s "${TMP_DIR}/applied" ]]; then
    # shellcheck disable=SC2086 # word-split the fix list
    apply_fixes ${ALL_FIXES} > "${TMP_DIR}/applied"
  fi
  applied="$(cat "${TMP_DIR}/applied")"
  applied="${applied% }"
  if [[ -z "${applied}" ]]; then
    printf 'write-review-result: no mechanical fix applies (at: %s); best-effort result left in place\n' \
      "${path:-<none>}" >&2
    exit 3
  fi
  attempt=$((attempt + 1))
  printf 'write-review-result: retrying with %s (attempt %d)\n' "${applied}" "${attempt}" >&2
done
