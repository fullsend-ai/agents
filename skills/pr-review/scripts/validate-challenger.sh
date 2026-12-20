#!/usr/bin/env bash
# validate-challenger.sh — Deterministic pr-review step 6d item 3: validate the
# challenger sub-agent's accounting and build the adjudicated finding set.
#
# Invocation contract (authoritative):
#   validate-challenger.sh [--withhold-low-info] <merged-findings> <challenger-output>
#
#   <merged-findings>    The step 6a–6c merged finding set (merge-findings.sh
#                        --output): a JSON array of findings.
#   <challenger-output>  The JSON object the challenger returned (output
#                        contract in ../sub-agents/challenger.md).
#   --withhold-low-info  The step 6d prompt size guard triggered: `low` and
#                        `info` findings were withheld from the challenger.
#
#   Runtime invocation (interim #1672 shape, mirrors risk-tier1.sh):
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/validate-challenger.sh" ...
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME. The script resolves its siblings from its own location.
#
# Output (stdout, one JSON object):
#   {"valid": true|false, "violations": ["..."], "adjudicated": [...], "reappend": [...]}
#   When valid, `adjudicated` replaces the challenged subset and `reappend`
#   follows it. When invalid, both arrays are empty and the caller applies
#   the step 6d item 4 fallback.
#
# Exit codes: 0 evaluated (valid or not); 2 usage or environment error
# (missing jq, unreadable category table); 3 an input is unreadable, is not
# exactly one JSON document, or the merged set is not a finding array.
#
# Rules (identical inputs produce identical output):
#   Withheld   `sub-agent-failure` findings are always withheld; with
#              --withhold-low-info, so are other `low`/`info` findings. Every
#              other merged finding is challenged.
#   Shape      The challenger output is an object with `adjudicated_findings`
#              and `removed_findings` arrays. Each adjudicated entry has
#              `challenger_action` kept|downgraded|merged, a schema-valid
#              severity, category, file, description, optional line (integer
#              or digit string), remediation (string) and actionable
#              (boolean), and no other keys besides `id`, `dimension`,
#              `challenger_reason`, `original_identity` and `merged_from`.
#   Identity   kept/downgraded entries name one input in `original_identity`
#              (no `merged_from`); merged entries name every input in a
#              non-empty `merged_from` (no `original_identity`); removed
#              entries use the `original_*` fields. A reference matches a
#              challenged input on category + file + line, or, when it has
#              no line, on category + file + the verbatim original
#              description (never the amended one; lined inputs never match
#              a line-less reference). When several inputs match, a given
#              description narrows them. A reference must match exactly one
#              challenged input; withheld findings never match.
#   Partition  Every challenged input is matched exactly once across both
#              arrays.
#   Kept       severity and category equal the input's.
#   Downgraded severity strictly lower than the input's, category equal, and
#              a non-blank `challenger_reason`.
#   Merged     severity and category equal those of the top-ranked input
#              (higher severity, then the longer remediation, then a fixed
#              field order). The inputs never combine a correctness-dimension
#              input with a security-dimension input: an input's dimension is
#              its `dimension` field, else its category's owner in
#              ../references/category-dimensions.tsv.
#   Removed    Every `removal_reason` is non-blank.
#   Output     Adjudicated entries keep the challenger's order and fields,
#              minus `challenger_action`, `challenger_reason`,
#              `original_identity` and `merged_from`; `id` and `dimension`
#              come from the matched input (merged: the top-ranked input).
#              `reappend` is the size-withheld findings, then the
#              `sub-agent-failure` findings, each in merged-set order.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CATEGORY_TABLE="${SKILL_DIR}/references/category-dimensions.tsv"

die() {
  printf 'validate-challenger: %s\n' "$1" >&2
  exit "${2:-2}"
}

# {category: dimension} for every dimension category in the table.
load_category_owners() {
  [[ -r "${CATEGORY_TABLE}" ]] || die "category table not readable: ${CATEGORY_TABLE}"
  jq -Rn '
    [inputs | select(length > 0 and (startswith("#") | not)) | split("\t")]
    | if length == 0 or any(.[]; length != 2 or (.[0] | length) == 0 or (.[1] | length) == 0)
      then error("malformed row") else . end
    | map(select(.[0] != "-") | {(.[1]): .[0]}) | add
  ' < "${CATEGORY_TABLE}" 2>/dev/null || die "malformed category table: ${CATEGORY_TABLE}"
}

# The merged set must be a finding array (errors name the bad finding).
MERGED_CHECK='
if type != "array" then error("not a JSON array") else . end
| to_entries[]
| .key as $i | .value
| if type != "object" then error("finding \($i) is not an object") else . end
| if (.severity | IN("critical", "high", "medium", "low", "info")) | not
  then error("finding \($i) has an invalid severity") else . end
| if ([.category, .file, .description] | all(type == "string" and length > 0)) | not
  then error("finding \($i) needs a category, file and description") else . end
| if .line != null and ((.line | type == "number" and . >= 1 and floor == .) | not)
  then error("finding \($i) has an invalid line") else empty end
'

# Fail unless the file holds exactly one JSON document.
require_json_document() {
  local label="$1" path="$2" count
  [[ -r "${path}" ]] || die "${label} not readable: ${path}" 3
  count="$(jq -n '[inputs] | length' < "${path}" 2>/dev/null)" || die "${label} is not valid JSON: ${path}" 3
  [[ "${count}" == "1" ]] || die "${label} must hold exactly one JSON document, got ${count}: ${path}" 3
}

VALIDATE_PROGRAM='
def sev_rank: if type == "string" then {"info": 0, "low": 1, "medium": 2, "high": 3, "critical": 4}[.] else null end;
def canon: [.file, (.line // 0), -(.severity | sev_rank), .category, (.dimension // ""),
            .description, (.remediation // ""), (.id // ""), (.actionable | tostring)];
def rank: [-(.severity | sev_rank), -((.remediation // "") | length)] + canon;
def is_line: type == "number" and . >= 1 and floor == .;
def norm_line: if type == "string" and test("^[1-9][0-9]*$") then tonumber else . end;
def present: type == "string" and test("\\S");
def describe: "[\(.category)] \(.file)"
           + (if .line != null then ":\(.line)" else " \"\(.description | tostring | .[0:60])\"" end);

$merged[0] as $M
| ($M | map(select(.category == "sub-agent-failure"))) as $failures
| ($M | map(select(.category != "sub-agent-failure"
                   and $withhold_low_info and (.severity | IN("low", "info"))))) as $size_withheld
| [$M[] | select(.category != "sub-agent-failure"
                 and (($withhold_low_info and (.severity | IN("low", "info"))) | not))]
  | to_entries | map(.value + {_c: .key}) as $C

| def dim: .dimension // $owners[.category];

  # Resolve a {category, file, line, description} reference to one challenged
  # input index: {ok: n} or {err: "..."}.
  def resolve:
    . as $r
    | if ([$r.category, $r.file] | all(type == "string")) | not
      then {err: "identity needs a category and a file"}
      elif $r.line != null and ($r.line | is_line | not)
      then {err: "identity has an invalid line"}
      elif $r.line == null and ($r.description | type) != "string"
      then {err: "line-less identity needs the verbatim original description"}
      else
        [$C[] | select(.category == $r.category and .file == $r.file
                       and (if $r.line != null then .line == $r.line
                            else .line == null and .description == $r.description end))] as $cands
        | (if ($cands | length) > 1 and ($r.description | type) == "string"
           then [$cands[] | select(.description == $r.description)]
                | if length == 0 then $cands else . end
           else $cands end) as $hits
        | if ($hits | length) == 1 then {ok: $hits[0]._c}
          elif ($hits | length) == 0 then {err: "matches no challenged finding"}
          else {err: "matches \($hits | length) challenged findings (ambiguous)"} end
      end;

  def ref: {category, file, line: (.line | norm_line), description};

  def shape($w):
    [ (if (.severity | IN("critical", "high", "medium", "low", "info")) | not
       then "\($w): invalid severity" else empty end),
      (if ([.category, .file, .description] | all(type == "string" and length > 0)) | not
       then "\($w): needs a category, file and description" else empty end),
      (if .line != null and (.line | norm_line | is_line | not)
       then "\($w): invalid line" else empty end),
      (if .remediation != null and (.remediation | type) != "string"
       then "\($w): invalid remediation" else empty end),
      (if .actionable != null and (.actionable | type) != "boolean"
       then "\($w): invalid actionable" else empty end),
      ((keys - ["severity", "category", "file", "line", "description", "remediation",
                "actionable", "id", "dimension", "challenger_action", "challenger_reason",
                "original_identity", "merged_from"])
       | if length > 0 then "\($w): unknown keys \(join(", "))" else empty end)
    ];

  def emit($input):
    del(.challenger_action, .challenger_reason, .original_identity, .merged_from, .id, .dimension)
    | .line |= norm_line
    | with_entries(select(.value != null))
    + ($input | {id, dimension} | with_entries(select(.value != null)));

  def adjudicate($w):
    if type != "object" then {claims: [], violations: ["\($w): not an object"]}
    else
      . as $e
      | shape($w) as $shape
      | if .challenger_action == "kept" or .challenger_action == "downgraded" then
          if (.original_identity | type) != "object"
          then {claims: [], violations: ($shape + ["\($w): \(.challenger_action) needs original_identity"])}
          elif .merged_from != null
          then {claims: [], violations: ($shape + ["\($w): \(.challenger_action) must not carry merged_from"])}
          else
            (.original_identity | ref | resolve) as $res
            | if $res.err then {claims: [], violations: ($shape + ["\($w): original_identity \($res.err)"])}
              else
                $C[$res.ok] as $in
                | ($in | describe) as $l
                | {claims: [$res.ok],
                   violations: ($shape + [
                     (if $e.challenger_action == "kept" then
                        (if $e.severity != $in.severity then "\($w): kept severity \($e.severity) differs from \($l) (\($in.severity))" else empty end),
                        (if $e.category != $in.category then "\($w): kept category \($e.category) differs from \($l)" else empty end)
                      else
                        (if ($e.severity | sev_rank // 99) >= ($in.severity | sev_rank)
                         then "\($w): downgraded severity \($e.severity) is not lower than \($l) (\($in.severity))" else empty end),
                        (if $e.category != $in.category then "\($w): downgraded category \($e.category) differs from \($l)" else empty end),
                        (if ($e.challenger_reason | present) | not then "\($w): downgrade needs an evidence-citing challenger_reason" else empty end)
                      end)]),
                   finding: ($e | emit($in))}
              end
          end
        elif .challenger_action == "merged" then
          if (.merged_from | type) != "array" or (.merged_from | length) == 0
          then {claims: [], violations: ($shape + ["\($w): merged needs a non-empty merged_from"])}
          elif .original_identity != null
          then {claims: [], violations: ($shape + ["\($w): merged must not carry original_identity"])}
          else
            [.merged_from | to_entries[]
             | .key as $j | .value
             | if type != "object" then {err: "merged_from[\($j)] is not an object"}
               else ref | resolve | if .err then .err = "merged_from[\($j)] \(.err)" else . end end] as $res
            | [$res[] | .err // empty | "\($w): \(.)"] as $errs
            | if ($errs | length) > 0 then {claims: [$res[] | .ok // empty], violations: ($shape + $errs)}
              else
                [$res[].ok | $C[.]] as $ins
                | ($ins | sort_by(rank) | first) as $top
                | ($top | describe) as $l
                | ([$ins[] | dim] | any(.[]; . == "correctness") and any(.[]; . == "security")) as $cross
                | {claims: [$res[].ok],
                   violations: ($shape + [
                     (if $e.severity != $top.severity then "\($w): merged severity \($e.severity) differs from the top-ranked input \($l) (\($top.severity))" else empty end),
                     (if $e.category != $top.category then "\($w): merged category \($e.category) differs from the top-ranked input \($l)" else empty end),
                     (if $cross then "\($w): merged_from combines a correctness-dimension input with a security-dimension input" else empty end)]),
                   finding: ($e | emit($top))}
              end
          end
        else {claims: [], violations: ($shape + ["\($w): invalid challenger_action \(.challenger_action | tojson)"])}
        end
    end;

  def remove($w):
    if type != "object" then {claims: [], violations: ["\($w): not an object"]}
    else
      . as $e
      | ({category: .original_category, file: .original_file,
          line: (.original_line | norm_line), description: .original_description} | resolve) as $res
      | {claims: (if $res.ok != null then [$res.ok] else [] end),
         violations: [
           (if $res.err then "\($w): \($res.err)" else empty end),
           (if ($e.removal_reason | present) | not then "\($w): removal_reason must cite evidence" else empty end)]}
    end;

  $challenger[0] as $out
  | if ($out | type) != "object" or ($out.adjudicated_findings | type) != "array"
       or ($out.removed_findings | type) != "array"
    then {violations: ["challenger output must be an object with adjudicated_findings and removed_findings arrays"]}
    else
      [$out.adjudicated_findings | to_entries[] | .key as $k | .value
       | adjudicate("adjudicated_findings[\($k)]")] as $adj
      | [$out.removed_findings | to_entries[] | .key as $k | .value
         | remove("removed_findings[\($k)]")] as $rem
      | [$adj[], $rem[] | .claims[]] as $claims
      | [$C[] | ._c as $c | ([$claims[] | select(. == $c)] | length) as $n
         | if $n == 0 then "challenged finding \(describe) is not accounted for"
           elif $n > 1 then "challenged finding \(describe) is accounted for \($n) times"
           else empty end] as $partition
      | {violations: ([$adj[], $rem[] | .violations[]] + $partition), adjudicated: [$adj[].finding]}
    end
  | if (.violations | length) == 0
    then {valid: true, violations: [], adjudicated, reappend: ($size_withheld + $failures)}
    else {valid: false, violations, adjudicated: [], reappend: []} end
'

main() {
  local withhold=false
  local -a files=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --withhold-low-info) withhold=true; shift ;;
      -*) die "unknown flag: $1" ;;
      *) files+=("$1"); shift ;;
    esac
  done
  [[ ${#files[@]} -eq 2 ]] || die "usage: validate-challenger.sh [--withhold-low-info] <merged-findings> <challenger-output>"
  command -v jq >/dev/null 2>&1 || die "jq is required"

  local owners err out
  owners="$(load_category_owners)"
  require_json_document "merged findings" "${files[0]}"
  require_json_document "challenger output" "${files[1]}"
  if ! err="$(jq "${MERGED_CHECK}" < "${files[0]}" 2>&1)"; then
    err="$(printf '%s' "${err}" | head -n 1)"
    die "invalid merged findings: ${err#jq: error (at <stdin>:*): }" 3
  fi
  out="$(jq -n -c --argjson owners "${owners}" --argjson withhold_low_info "${withhold}" \
    --slurpfile merged "${files[0]}" --slurpfile challenger "${files[1]}" \
    "${VALIDATE_PROGRAM}")" || die "validation failed"
  printf '%s\n' "${out}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
