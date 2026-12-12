#!/usr/bin/env bash
# merge-findings.sh — Deterministic pr-review step 6a–6c findings merge.
#
# Invocation contract (authoritative):
#   merge-findings.sh --output <file|-> --report <file|-> \
#     [--sub-agents-dir <dir>] <dimension>=<file|-> [<dimension>=<file|-> ...]
#
#   <dimension>=<file>  One per dimension sub-agent: the persona name and the
#                       JSON array of findings it returned (or its step 5
#                       sub-agent-failure finding). "-" reads stdin (once).
#   --output            Merged findings JSON array (challenger input and
#                       schemas/review-result.schema.json finding shape).
#   --report            {"remaps": [...], "merges": [...]} JSON object.
#   --sub-agents-dir    Persona definitions (default: ../sub-agents beside
#                       this script); host-side tests override it.
#   At most one of --output / --report may be "-".
#
#   Runtime invocation (interim #1672 shape, mirrors risk-tier1.sh):
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/merge-findings.sh" ...
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME. The script resolves its siblings from its own location.
#
# Exit codes: 0 success; 2 usage or environment error (missing jq, unreadable
# category table); 3 invalid findings input — the diagnostic names the
# dimension. On failure nothing is written to --output or --report.
#
# Rules (identical input multisets produce identical output, in any order):
#   Dimension  Every finding's `dimension` is set to its input's label.
#   Remap      (6b) Categories come from ../references/category-dimensions.tsv.
#              The persona's allowed list is its `categories` frontmatter
#              filtered to the table's dimension categories, or every
#              dimension category when none remain. A category outside that
#              list is remapped to the list's first entry. Non-dimensional
#              categories (dimension "-") are never remapped.
#   Group      (6a) Findings with file "N/A" each form their own group. Other
#              findings group by file; line-less findings in a file share one
#              group; lined findings chain into one group while each is within
#              5 lines of the previous one (sorted by line).
#   Merge      (6b) Within a group, findings with the same category merge,
#              except that a correctness-dimension finding never merges with a
#              security-dimension finding (a finding from another dimension
#              joins the side its category belongs to), and findings carrying
#              different prior `id`s never merge (id-less findings join the
#              highest-ranked id). Rank: higher severity, then the longer
#              remediation, then a fixed field order. The top-ranked finding
#              supplies severity, category, file, line, description, dimension
#              and id. Description rule: the top-ranked finding's description
#              wins; descriptions are never combined. Remediation: the longest
#              non-empty remediation among the merged findings (ties go to the
#              higher rank). `actionable`: true if any is true, else false if
#              any is false, else omitted.
#   Cross-ref  (6c) Each merged finding whose group holds other categories
#              gets one line per other category appended to its description:
#              "See also: [<category>] finding at this location."
#   Output     Sorted by file, line (line-less first), severity (highest
#              first), category, dimension, description.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CATEGORY_TABLE="${SKILL_DIR}/references/category-dimensions.tsv"
SUB_AGENTS_DIR="${SKILL_DIR}/sub-agents"

die() {
  printf 'merge-findings: %s\n' "$1" >&2
  exit "${2:-2}"
}

# Print a persona's `categories` frontmatter values, one per line (block or
# flow list). Prints nothing when the file or the key is absent.
persona_categories() {
  local file="$1/$2.md"
  [[ -f "${file}" ]] || return 0
  awk -v q="'" '
    function clean(v) {
      sub(/[[:space:]]+#.*$/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      gsub("^[\"" q "]|[\"" q "]$", "", v)
      return v
    }
    NR == 1 { if ($0 !~ /^---[[:space:]]*$/) exit; next }
    /^---[[:space:]]*$/ { exit }
    in_list {
      if ($0 ~ /^[[:space:]]*-[[:space:]]+/) {
        v = $0; sub(/^[[:space:]]*-[[:space:]]+/, "", v); v = clean(v)
        if (v != "") print v
        next
      }
      if ($0 ~ /^[[:space:]]*$/) next
      exit
    }
    /^categories:[[:space:]]*$/ { in_list = 1; next }
    /^categories:[[:space:]]*\[/ {
      v = $0; sub(/^categories:[[:space:]]*\[/, "", v); sub(/\].*$/, "", v)
      n = split(v, parts, ",")
      for (i = 1; i <= n; i++) { p = clean(parts[i]); if (p != "") print p }
      exit
    }
  ' "${file}"
}

# The category table as [{dimension, category}], validated.
load_category_table() {
  [[ -r "${CATEGORY_TABLE}" ]] || die "category table not readable: ${CATEGORY_TABLE}"
  jq -Rn '
    [inputs | select(length > 0 and (startswith("#") | not)) | split("\t")]
    | if length == 0 or any(.[]; length != 2 or (.[0] | length) == 0 or (.[1] | length) == 0)
      then error("malformed row") else . end
    | map({dimension: .[0], category: .[1]})
    | if (map(.category) | length) != (map(.category) | unique | length)
      then error("duplicate category") else . end
  ' < "${CATEGORY_TABLE}" 2>/dev/null || die "malformed category table: ${CATEGORY_TABLE}"
}

# Validate one dimension's findings array; print {dimension, findings}.
load_dimension_input() {
  local dimension="$1" path="$2" content out
  if [[ "${path}" == "-" ]]; then
    content="$(cat)"
  else
    [[ -r "${path}" ]] || die "findings for dimension '${dimension}' not readable: ${path}" 3
    content="$(cat -- "${path}")"
  fi
  if ! out="$(printf '%s' "${content}" | jq -c -s --arg d "${dimension}" '
    def optional(f): f == null;
    if length != 1 then error("expected exactly one JSON document, got \(length)") else .[0] end
    | if type != "array" then error("not a JSON array") else . end
    | to_entries
    | map(
        .key as $i | .value
        | if type != "object" then error("finding \($i) is not an object") else . end
        | if ((keys - ["severity", "category", "file", "line", "description",
                       "remediation", "actionable", "id", "dimension"]) | length) > 0
          then error("finding \($i) has unknown keys") else . end
        | if (.severity | IN("critical", "high", "medium", "low", "info")) | not
          then error("finding \($i) has an invalid severity") else . end
        | if (.category | type == "string" and length > 0) | not
          then error("finding \($i) has no category") else . end
        | if (.file | type == "string" and length > 0) | not
          then error("finding \($i) has no file") else . end
        | if (.description | type == "string" and length > 0) | not
          then error("finding \($i) has no description") else . end
        | if (optional(.line) or (.line | type == "number" and . >= 1 and floor == .)) | not
          then error("finding \($i) has an invalid line") else . end
        | if (optional(.remediation) or (.remediation | type == "string")) | not
          then error("finding \($i) has an invalid remediation") else . end
        | if (optional(.actionable) or (.actionable | type == "boolean")) | not
          then error("finding \($i) has an invalid actionable") else . end
        | if (optional(.id) or (.id | type == "string" and test("^f_[a-zA-Z0-9]+$"))) | not
          then error("finding \($i) has an invalid id") else . end
        | with_entries(select(.value != null))
        | del(.dimension) + {dimension: $d}
      )
    | {dimension: $d, findings: .}
  ' 2>&1)"; then
    die "invalid findings for dimension '${dimension}': $(printf '%s' "${out}" | head -n 1)" 3
  fi
  printf '%s\n' "${out}"
}

MERGE_PROGRAM='
def sev_rank: {"info": 0, "low": 1, "medium": 2, "high": 3, "critical": 4}[.];
def canon: [.file, (.line // 0), -(.severity | sev_rank), .category, .dimension,
            .description, (.remediation // ""), (.id // ""), (.actionable | tostring)];
def rank: [-(.severity | sev_rank), -((.remediation // "") | length)] + canon;
def identity: {dimension, severity, category, file} + (if .line then {line} else {} end);

($table | map(select(.dimension != "-") | .category)) as $enum
| ($table | map(select(.dimension == "-") | .category)) as $non_dimensional
| ($table | map(select(.dimension != "-") | {(.category): .dimension}) | add) as $owner
| def side:
    if .dimension == "correctness" or .dimension == "security" then .dimension
    else ($owner[.category] // "other"
          | if . == "correctness" or . == "security" then . else "other" end)
    end;

# 6b remap
[ .[] as $in
  | ([$personas[$in.dimension] // [] | .[] | select(IN($enum[]))]) as $declared
  | (if ($declared | length) > 0 then $declared else $enum end) as $allowed
  | $in.findings[]
  | if (.category | IN($non_dimensional[])) or (.category | IN($allowed[])) then {f: ., remap: null}
    else {f: (.category = $allowed[0]),
          remap: ((identity | del(.category)) + {from: .category, to: $allowed[0],
                  reason: (if ($declared | length) > 0
                           then "category not in the persona categories"
                           else "category not in the closed schema enum" end)})}
    end
] | sort_by(.f | canon) as $remapped
| ($remapped | map(.remap | select(. != null))) as $remaps
| ($remapped | map(.f)) as $findings

# 6a grouping
| [ $findings | group_by(.file)[]
    | if .[0].file == "N/A" then map([.])[]
      else
        (map(select(.line == null)) | select(length > 0)),
        (map(select(.line != null)) | sort_by(.line, canon)
         | reduce .[] as $f ([];
             if length > 0 and ($f.line - .[length - 1][-1].line) <= 5
             then .[length - 1] += [$f] else . + [[$f]] end)
         | .[])
      end
  ] as $groups

# 6b merge, 6c cross-reference
| [ $groups[]
    | [ group_by([.category, side])[]
        | sort_by(rank)
        | ([.[] | .id | select(. != null)] | first) as $anchor
        | group_by(.id // $anchor)[]
        | sort_by(rank)
        | . as $members
        | .[0] as $top
        | {
            finding: (
              ($top | del(.remediation, .actionable, .id))
              + ([$members[] | select((.remediation // "") != "")]
                 | sort_by(-(.remediation | length)) | first
                 | if . then {remediation} else {} end)
              + (if any($members[]; .actionable == true) then {actionable: true}
                 elif any($members[]; .actionable == false) then {actionable: false}
                 else {} end)
              + ([$members[] | .id | select(. != null)] | first
                 | if . then {id: .} else {} end)
            ),
            merge: (if length > 1
                    then {kept: ($top | identity), merged: [$members[1:][] | identity]}
                    else null end)
          }
      ] as $merged
    | [$merged[].finding.category] as $categories
    | $merged[]
    | .finding.category as $c
    | ([$categories[] | select(. != $c)] | unique) as $others
    | if ($others | length) > 0
      then .finding.description += "\n\n"
           + ($others | map("See also: [\(.)] finding at this location.") | join("\n"))
      else . end
  ] as $results

| {
    findings: ([$results[].finding]
               | sort_by([.file, (.line // 0), -(.severity | sev_rank), .category,
                          .dimension, .description])),
    report: {remaps: $remaps, merges: [$results[].merge | select(. != null)]}
  }
'

write_out() {
  local dest="$1" data="$2" tmp
  if [[ "${dest}" == "-" ]]; then
    printf '%s\n' "${data}"
    return
  fi
  tmp="$(mktemp "${dest}.XXXXXX")" || die "cannot write: ${dest}"
  printf '%s\n' "${data}" > "${tmp}"
  mv -f "${tmp}" "${dest}"
}

main() {
  local output="" report="" arg dimension path stdin_used=false
  local -a pairs=()
  declare -A seen=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --output) [[ $# -ge 2 ]] || die "--output needs a value"; output="$2"; shift 2 ;;
      --report) [[ $# -ge 2 ]] || die "--report needs a value"; report="$2"; shift 2 ;;
      --sub-agents-dir)
        [[ $# -ge 2 ]] || die "--sub-agents-dir needs a value"; SUB_AGENTS_DIR="$2"; shift 2 ;;
      -*) die "unknown flag: $1" ;;
      *=*) pairs+=("$1"); shift ;;
      *) die "expected <dimension>=<file>, got: $1" ;;
    esac
  done
  [[ -n "${output}" && -n "${report}" ]] || die "--output and --report are required"
  [[ "${output}" != "-" || "${report}" != "-" ]] || die "only one of --output / --report may be -"
  [[ ${#pairs[@]} -gt 0 ]] || die "at least one <dimension>=<file> input is required"
  command -v jq >/dev/null 2>&1 || die "jq is required"

  local table personas_json="{}" result
  table="$(load_category_table)"
  INPUTS_FILE="$(mktemp)"
  trap 'rm -f "${INPUTS_FILE}"' EXIT

  for arg in "${pairs[@]}"; do
    dimension="${arg%%=*}"
    path="${arg#*=}"
    [[ "${dimension}" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || die "invalid dimension label: ${dimension}"
    [[ -z "${seen[${dimension}]+x}" ]] || die "duplicate dimension: ${dimension}"
    seen["${dimension}"]=1
    if [[ "${path}" == "-" ]]; then
      [[ "${stdin_used}" == false ]] || die "only one input may read stdin"
      stdin_used=true
    fi
    load_dimension_input "${dimension}" "${path}" >> "${INPUTS_FILE}"
    personas_json="$(persona_categories "${SUB_AGENTS_DIR}" "${dimension}" \
      | jq -Rn --argjson acc "${personas_json}" --arg d "${dimension}" '$acc + {($d): [inputs]}')"
  done

  result="$(jq -s -c --argjson table "${table}" --argjson personas "${personas_json}" \
    "${MERGE_PROGRAM}" "${INPUTS_FILE}")" || die "merge failed"
  write_out "${output}" "$(jq '.findings' <<< "${result}")"
  write_out "${report}" "$(jq '.report' <<< "${result}")"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
