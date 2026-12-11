#!/usr/bin/env bash
# risk-score.sh — Deterministic composite PR risk score (1-5) from tier signals.
#
# Run by the risk-assessment sub-agent inside the review sandbox:
#   bash "${CLAUDE_CONFIG_DIR}/skills/pr-risk-assessment/scripts/risk-score.sh"
# The invocation shape mirrors risk-tier1.sh's interim CLAUDE_CONFIG_DIR form
# (on Pi use PI_CODING_AGENT_DIR, on Codex use CODEX_HOME) until the #1672
# runtime-neutral skills-dir mechanism lands; the script is skill-delivered,
# so it exists at runtime in consumer repos.
#
# Interface:
#   Score mode (at least one tier file required):
#     risk-score.sh [--tier1 <file>] [--tier2 <file>] [--tier3 <file>]
#                   [--docs-only]
#   Sample mode (exclusive with score-mode flags):
#     risk-score.sh --sample <file>
#
# Input files hold KEY=VALUE / DIMENSION=value lines split on the first =
# (sample lines split on the last =); blank lines and full-line # comments
# are allowed. The tier1 file carries risk-tier1.sh's ten signal keys with
# domain-valid values or UNKNOWN. The tier2 file carries the seven
# canonical git-history dimensions as the agent's unrounded per-file
# averages (the script rounds each half-up before banding), or the single line ALL_FILES_NEW=true. The tier3 file carries
# the six linked-issue dimensions as agent-assigned integer sub-scores
# (1-5). The sample file carries path=lines_changed lines.
#
# Output: score mode emits one raw JSON object on stdout (no markdown
# fences) with keys in order score, level, tier1_signals, tier2_signals,
# tier3_signals; signal arrays echo consumed input lines verbatim and are
# omitted for tiers whose input file was absent. Sample mode emits the
# selected paths one per line, sorted by lines_changed descending with
# ties broken by path ascending, truncated at 20.
#
# Exit codes: 0 success, 1 input-validation error, 2 usage error. On any
# failure the script writes a diagnostic to stderr and emits nothing on
# stdout; it never emits a guessed score.
#
# Determinism: no network access, no git invocation, no clock reads —
# output is a pure function of the input files.
#
# Scoring model (normative tables; tests pin every band edge). Bands are
# inclusive intervals; a value exactly at a boundary belongs to the band
# whose lower edge it equals; the top band is unbounded.
#
#   Tier 1 - metadata signals from risk-tier1.sh output. UNKNOWN signals
#   are skipped from every average, never defaulted. The change-size
#   dimension is the max of the FILES_CHANGED, LINES_CHANGED, and
#   BLAST_RADIUS sub-scores and is skipped when all three are UNKNOWN.
#   The Tier 1 composite is the average over the (up to 8) dimensions:
#     FILES_CHANGED             [0,3]=1 [4,10]=2 [11,25]=3 [26,50]=4 [51,inf)=5
#     LINES_CHANGED             [0,99]=1 [100,299]=2 [300,799]=3 [800,1999]=4 [2000,inf)=5
#     BLAST_RADIUS              small=1 medium=3 large=5
#     PROTECTED_PATH_COUNT      0=1 1=3 [2,inf)=5
#     SECURITY_SENSITIVE_COUNT  0=1 1=3 [2,3]=4 [4,inf)=5
#     CI_WORKFLOW_CHANGED       false=1 true=4
#     DEPENDENCY_FILES_CHANGED  none=1 one=3 [2,inf)=5
#     TEST_FILE_RATIO           [0.50,1.00]=1 [0.30,0.49]=2 [0.10,0.29]=3
#                               [0.01,0.09]=4 [0.00,0.00]=5; with
#                               --docs-only, 0.00 scores 1 (neutral) instead
#     AUTHOR_IS_BOT             true=1 false=2
#     AUTHOR_IS_FIRST_TIME      false=1 true=4
#
#   Tier 2 - git-history measurements; each transmitted per-file average
#   is rounded half-up to the nearest integer, then banded, as the skill
#   did before extraction (#2372). The Tier 2 composite is the average
#   of the banded sub-scores. ALL_FILES_NEW=true alone is the all-new-files
#   baseline: Tier 2 composite 2:
#     recent_commit_frequency_30d  [0,2)=1 [2,6)=2 [6,11)=3 [11,21)=4 [21,inf)=5
#     distinct_authors_90d         [0,1]=1 [2,2]=2 [3,4]=3 [5,7]=4 [8,inf)=5
#     fix_revert_commits_90d       [0,0]=1 [1,1]=2 [2,3]=3 [4,6]=4 [7,inf)=5
#     code_age_days                [0,6]=1 [7,30]=2 [31,90]=3 [91,180]=4 [181,inf)=5
#     change_coupling_count        [0,0]=1 [1,1]=2 [2,3]=3 [4,6]=4 [7,inf)=5
#     revert_frequency             [0,0]=1 [1,1]=2 [2,3]=3 [4,6]=4 [7,inf)=5
#     sentiment_commits_90d        [0,0]=1 [1,1]=2 [2,3]=3 [4,6]=4 [7,inf)=5
#
#   Tier 3 - linked-issue judgment sub-scores, agent-assigned integers 1-5
#   per the SKILL.md criteria (the script applies no bands); the Tier 3
#   composite is the average of the provided sub-scores:
#     issue_scope_vs_pr_size, issue_labels, acceptance_criteria_coverage,
#     unresolved_discussions, issue_age_staleness, rollback_safety
#
#   Tier weights - a tier whose input file is absent is unavailable and
#   its weight redistributes:
#     all three tiers   0.50 / 0.30 / 0.20
#     Tier 1 + Tier 2   0.62 / 0.38
#     Tier 1 + Tier 3   0.71 / 0.29
#     Tier 2 + Tier 3   0.60 / 0.40
#     single tier       1.0
#   When every tier is unavailable (tier1 file present and validly all
#   UNKNOWN, no tier2 or tier3 file), the composite is the unknown
#   baseline: score 3.
#
#   The weighted composite rounds to the nearest integer with exact halves
#   rounding up, clamps to 1-5, and maps to level: 1=low 2=moderate
#   3=elevated 4=high 5=critical.
#
# This script is designed to be sourceable for testing. All logic lives in
# named functions; the main flow is guarded by a BASH_SOURCE check so
# `source risk-score.sh` only defines functions.

# -e set (unlike risk-tier1.sh): this script is fail-closed by contract; an
# unexpected failure must abort with a diagnostic, never fall through to a
# guessed score.
set -euo pipefail

# ---------------------------------------------------------------------------
# Usage and argument parsing
# ---------------------------------------------------------------------------

# Print a usage error to stderr and exit 2. Any arguments carry the
# specific diagnostic (unknown argument, missing <file> argument, or a bad
# mode combination).
usage() {
  if [ $# -gt 0 ]; then
    echo "risk-score.sh: $*" >&2
    echo >&2
  fi
  cat >&2 <<'EOF'
Usage: risk-score.sh [--tier1 <file>] [--tier2 <file>] [--tier3 <file>]
                     [--docs-only]
       risk-score.sh --sample <file>

Score mode — composite 1-5 risk score from tier input files (at least one
tier file required):
  --tier1 <file>   risk-tier1.sh KEY=VALUE signal output
  --tier2 <file>   DIMENSION=value git-history measurements, or
                   ALL_FILES_NEW=true alone
  --tier3 <file>   DIMENSION=value linked-issue sub-scores (integers 1-5)
  --docs-only      docs/config-only PR: TEST_FILE_RATIO 0.00 scores 1

Sample mode — top-20 changed-file sample for Tier 2 analysis:
  --sample <file>  path=lines_changed lines; emits up to 20 paths sorted
                   by lines changed descending, ties by path ascending

Exit codes: 0 success, 1 input-validation error, 2 usage error. No stdout
on failure.
EOF
  exit 2
}

# Parse command-line arguments into the OPT_* globals. Anything about the
# argument shape that cannot select exactly one well-formed mode is a
# usage error (exit 2): an unknown argument, a flag missing its <file>
# argument, --sample combined with score-mode flags, or score mode with no
# tier file. File existence and contents are validated by the mode flows,
# not here.
#
# Sets: OPT_TIER1_FILE, OPT_TIER2_FILE, OPT_TIER3_FILE — tier input
# paths, empty when absent; OPT_DOCS_ONLY — "true" or "false";
# OPT_SAMPLE_FILE — sample input path, empty unless sample mode was
# selected.
parse_args() {
  OPT_TIER1_FILE=""
  OPT_TIER2_FILE=""
  OPT_TIER3_FILE=""
  OPT_DOCS_ONLY="false"
  OPT_SAMPLE_FILE=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --tier1|--tier2|--tier3)
        [ $# -ge 2 ] || usage "missing <file> argument for $1"
        case "$1" in
          --tier1) OPT_TIER1_FILE="$2" ;;
          --tier2) OPT_TIER2_FILE="$2" ;;
          --tier3) OPT_TIER3_FILE="$2" ;;
        esac
        shift 2
        ;;
      --docs-only)
        OPT_DOCS_ONLY="true"
        shift
        ;;
      --sample)
        [ $# -ge 2 ] || usage "missing <file> argument for $1"
        OPT_SAMPLE_FILE="$2"
        shift 2
        ;;
      *)
        usage "unknown argument: $1"
        ;;
    esac
  done

  if [ -n "${OPT_SAMPLE_FILE}" ]; then
    # Sample mode is exclusive; it cannot carry score-mode flags.
    if [ -n "${OPT_TIER1_FILE}" ] || [ -n "${OPT_TIER2_FILE}" ] \
      || [ -n "${OPT_TIER3_FILE}" ] || [ "${OPT_DOCS_ONLY}" = "true" ]; then
      usage "--sample cannot be combined with score-mode flags"
    fi
  elif [ -z "${OPT_TIER1_FILE}" ] && [ -z "${OPT_TIER2_FILE}" ] \
    && [ -z "${OPT_TIER3_FILE}" ]; then
    usage "score mode requires at least one of --tier1, --tier2, --tier3"
  fi
}

# ---------------------------------------------------------------------------
# Input parsing and validation — RSS-FR-004 through RSS-FR-007
# ---------------------------------------------------------------------------

# Canonical tier key/dimension lists (RSS-FR-005/006/007)
TIER1_KEYS=(
  "FILES_CHANGED"
  "LINES_CHANGED"
  "BLAST_RADIUS"
  "PROTECTED_PATH_COUNT"
  "SECURITY_SENSITIVE_COUNT"
  "CI_WORKFLOW_CHANGED"
  "DEPENDENCY_FILES_CHANGED"
  "TEST_FILE_RATIO"
  "AUTHOR_IS_BOT"
  "AUTHOR_IS_FIRST_TIME"
)

# shellcheck disable=SC2034
TIER2_DIMENSIONS=(
  "recent_commit_frequency_30d"
  "distinct_authors_90d"
  "fix_revert_commits_90d"
  "code_age_days"
  "change_coupling_count"
  "revert_frequency"
  "sentiment_commits_90d"
)

# shellcheck disable=SC2034
TIER3_DIMENSIONS=(
  "issue_scope_vs_pr_size"
  "issue_labels"
  "acceptance_criteria_coverage"
  "unresolved_discussions"
  "issue_age_staleness"
  "rollback_safety"
)

# Check if string has leading or trailing whitespace (space, tab, etc.).
# Rejected per RSS-FR-004: leading/trailing whitespace in keys or values
# is fail-closed without trimming.
has_leading_trailing_whitespace() {
  local s="$1"
  if [[ "$s" =~ ^[[:space:]] ]]; then
    return 0
  fi
  if [[ "$s" =~ [[:space:]]$ ]]; then
    return 0
  fi
  return 1
}

# Check if string contains any control character (Cc category: 0x00-0x1F, 0x7F).
# Per RSS-FR-004 any control character in key or value is rejected.
contains_control_char() {
  local s="$1"
  if [[ "$s" =~ [[:cntrl:]] ]]; then
    return 0
  fi
  return 1
}

# `read` silently drops NUL bytes before contains_control_char can see them,
# so `rollback_safety=1<NUL>` reads as `1` and `1<NUL>0` as `10`. Reject a NUL
# anywhere in an input file before line parsing starts (RSS-FR-004).
reject_nul_bytes() {
  local file="$1" label="$2" nul_count
  nul_count=$(LC_ALL=C tr -cd '\000' < "$file" | wc -c) || return 1
  if [ "${nul_count//[[:space:]]/}" -ne 0 ]; then
    echo "risk-score.sh: NUL byte in ${label} file '${file}'" >&2
    return 1
  fi
}

# Canonical numeric formats per RSS-FR-004: plain integers and decimals,
# no exponents, no leading +, no thousands separators. Allows optional
# leading minus for negative values (domain validation rejects negatives
# where required).
is_canonical_integer() {
  [[ "$1" =~ ^-?[0-9]+$ ]]
}

is_canonical_number() {
  [[ "$1" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]
}

# Tier-1 key membership check.
is_allowed_tier1_key() {
  case "$1" in
    FILES_CHANGED|LINES_CHANGED|BLAST_RADIUS|PROTECTED_PATH_COUNT|SECURITY_SENSITIVE_COUNT|CI_WORKFLOW_CHANGED|DEPENDENCY_FILES_CHANGED|TEST_FILE_RATIO|AUTHOR_IS_BOT|AUTHOR_IS_FIRST_TIME)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

is_allowed_tier2_dimension() {
  case "$1" in
    recent_commit_frequency_30d|distinct_authors_90d|fix_revert_commits_90d|code_age_days|change_coupling_count|revert_frequency|sentiment_commits_90d)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

is_allowed_tier3_dimension() {
  case "$1" in
    issue_scope_vs_pr_size|issue_labels|acceptance_criteria_coverage|unresolved_discussions|issue_age_staleness|rollback_safety)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Validate a single tier1 value against its domain. UNKNOWN is always
# allowed. On failure writes a diagnostic to stderr and returns 1.
validate_tier1_value() {
  local key="$1"
  local value="$2"

  if [[ "$value" == "UNKNOWN" ]]; then
    return 0
  fi

  case "$key" in
    FILES_CHANGED|LINES_CHANGED|PROTECTED_PATH_COUNT|SECURITY_SENSITIVE_COUNT)
      if ! is_canonical_integer "$value"; then
        echo "risk-score.sh: invalid integer value for ${key}: '${value}' (non-canonical numeric format)" >&2
        return 1
      fi
      # Must be non-negative integer
      if [[ "$value" == -* ]]; then
        echo "risk-score.sh: out-of-domain value for ${key}: '${value}' (must be non-negative integer)" >&2
        return 1
      fi
      # The banding helpers use Bash arithmetic, which reads a leading zero
      # as octal ("08" is an error, "010" is 8) and wraps past 2^63. Reject
      # both rather than band a misread value. 15 digits is far above any
      # band edge and well inside 64-bit range.
      if [[ "$value" =~ ^0[0-9] ]]; then
        echo "risk-score.sh: invalid integer value for ${key}: '${value}' (leading zeros are not canonical)" >&2
        return 1
      fi
      if (( ${#value} > 15 )); then
        echo "risk-score.sh: out-of-domain value for ${key}: '${value}' (more than 15 digits)" >&2
        return 1
      fi
      return 0
      ;;
    BLAST_RADIUS)
      if [[ "$value" != "small" && "$value" != "medium" && "$value" != "large" ]]; then
        echo "risk-score.sh: out-of-domain value for BLAST_RADIUS: '${value}' (expected small|medium|large)" >&2
        return 1
      fi
      return 0
      ;;
    CI_WORKFLOW_CHANGED|AUTHOR_IS_BOT|AUTHOR_IS_FIRST_TIME)
      if [[ "$value" != "true" && "$value" != "false" ]]; then
        echo "risk-score.sh: out-of-domain value for ${key}: '${value}' (expected true|false)" >&2
        return 1
      fi
      return 0
      ;;
    DEPENDENCY_FILES_CHANGED)
      if [[ "$value" == "none" ]]; then
        return 0
      fi
      # Must be comma-separated non-empty list; no empty elements, no
      # leading/trailing commas, no empty tokens.
      if [[ "$value" == ","* || "$value" == *"," ]]; then
        echo "risk-score.sh: out-of-domain value for DEPENDENCY_FILES_CHANGED: '${value}' (must be 'none' or comma-separated non-empty list)" >&2
        return 1
      fi
      if [[ "$value" == *",,"* ]]; then
        echo "risk-score.sh: out-of-domain value for DEPENDENCY_FILES_CHANGED: '${value}' (empty list element)" >&2
        return 1
      fi
      # Each token must be non-empty and must not contain whitespace or control chars
      local IFS=','
      local -a parts
      read -ra parts <<< "$value"
      local part
      for part in "${parts[@]}"; do
        if [[ -z "$part" ]]; then
          echo "risk-score.sh: out-of-domain value for DEPENDENCY_FILES_CHANGED: '${value}' (empty list element)" >&2
          return 1
        fi
        if [[ "$part" =~ [[:space:]] ]]; then
          echo "risk-score.sh: out-of-domain value for DEPENDENCY_FILES_CHANGED: '${value}' (token contains whitespace)" >&2
          return 1
        fi
        if [[ "$part" =~ [[:cntrl:]] ]]; then
          echo "risk-score.sh: out-of-domain value for DEPENDENCY_FILES_CHANGED: '${value}' (token contains control character)" >&2
          return 1
        fi
      done
      return 0
      ;;
    TEST_FILE_RATIO)
      if ! is_canonical_number "$value"; then
        echo "risk-score.sh: invalid numeric value for TEST_FILE_RATIO: '${value}' (non-canonical numeric format)" >&2
        return 1
      fi
      # Must be in [0,1]
      if ! awk -v v="$value" 'BEGIN { exit !(v >= 0 && v <= 1) }' 2>/dev/null; then
        echo "risk-score.sh: out-of-domain value for TEST_FILE_RATIO: '${value}' (must be in [0,1])" >&2
        return 1
      fi
      return 0
      ;;
    *)
      echo "risk-score.sh: unknown tier1 key in validation: ${key}" >&2
      return 1
      ;;
  esac
}

# Validate a tier1 file per RSS-FR-004 + RSS-FR-005 + RSS-FR-007.
# On success populates associative array (passed by nameref) and returns 0.
# On failure writes diagnostic to stderr and returns 1 with no stdout.
validate_tier1_file() {
  local file="$1"
  # shellcheck disable=SC2178
  local -n _out_map="$2"

  if [[ ! -e "$file" ]]; then
    echo "risk-score.sh: tier1 file not found: '${file}'" >&2
    return 1
  fi
  if [[ ! -r "$file" ]]; then
    echo "risk-score.sh: cannot read tier1 file: '${file}'" >&2
    return 1
  fi
  reject_nul_bytes "$file" tier1 || return 1

  declare -A seen=()
  local valid_count=0
  local line_num=0
  local raw_line

  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_num=$((line_num + 1))

    # Blank lines and full-line # comments are ignored (RSS-FR-003)
    if [[ -z "$raw_line" ]]; then
      continue
    fi
    if [[ "$raw_line" == \#* ]]; then
      continue
    fi

    # Must contain =
    if [[ "$raw_line" != *"="* ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier1 file '${file}': missing '='" >&2
      return 1
    fi

    local key="${raw_line%%=*}"
    local value="${raw_line#*=}"

    # Empty key or value is malformed (RSS-FR-008)
    if [[ -z "$key" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier1 file '${file}': empty key" >&2
      return 1
    fi
    if [[ -z "$value" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier1 file '${file}': empty value" >&2
      return 1
    fi

    # Leading/trailing whitespace rejected without trimming (RSS-FR-004)
    if has_leading_trailing_whitespace "$key" || has_leading_trailing_whitespace "$value"; then
      echo "risk-score.sh: whitespace in key or value at line ${line_num} in tier1 file '${file}': '${raw_line}'" >&2
      return 1
    fi

    # Control characters rejected (RSS-FR-004)
    if contains_control_char "$key" || contains_control_char "$value"; then
      echo "risk-score.sh: control character in key or value at line ${line_num} in tier1 file '${file}'" >&2
      return 1
    fi

    # Unknown key rejected
    if ! is_allowed_tier1_key "$key"; then
      echo "risk-score.sh: unknown tier1 key '${key}' at line ${line_num} in tier1 file '${file}'" >&2
      return 1
    fi

    # Duplicate key rejected
    if [[ -n "${seen[$key]+x}" ]]; then
      echo "risk-score.sh: duplicate tier1 key '${key}' at line ${line_num} in tier1 file '${file}'" >&2
      return 1
    fi

    # Domain validation
    if ! validate_tier1_value "$key" "$value"; then
      # validate_tier1_value already printed diagnostic; add file/line context
      echo "risk-score.sh: invalid value for ${key} at line ${line_num} in tier1 file '${file}': '${value}'" >&2
      return 1
    fi

    _out_map["$key"]="$value"
    seen["$key"]=1
    valid_count=$((valid_count + 1))
    # Preserve verbatim order for JSON output (RSS-FR-017)
    TIER1_ORDERED_KEYS+=("$key")
    TIER1_ORDERED_VALS+=("$value")
  done < "$file"

  # Empty tier file rejected (RSS-FR-007): omit file instead
  if [[ $valid_count -eq 0 ]]; then
    echo "risk-score.sh: empty tier1 file '${file}': no valid signal lines (omit the file instead)" >&2
    return 1
  fi

  # Must contain all ten signal keys
  local required_key
  for required_key in "${TIER1_KEYS[@]}"; do
    if [[ -z "${_out_map[$required_key]+x}" ]]; then
      echo "risk-score.sh: missing tier1 key '${required_key}' in file '${file}'" >&2
      return 1
    fi
  done

  return 0
}

# Validate a tier2 file per RSS-FR-004 + RSS-FR-006 + RSS-FR-007.
# Populates associative array of dimensions and sets ALL_FILES_NEW flag.
validate_tier2_file() {
  local file="$1"
  # shellcheck disable=SC2178
  local -n _out_map="$2"
  # shellcheck disable=SC2178
  local -n _out_all_new="$3"

  if [[ ! -e "$file" ]]; then
    echo "risk-score.sh: tier2 file not found: '${file}'" >&2
    return 1
  fi
  if [[ ! -r "$file" ]]; then
    echo "risk-score.sh: cannot read tier2 file: '${file}'" >&2
    return 1
  fi
  reject_nul_bytes "$file" tier2 || return 1

  declare -A seen=()
  local valid_count=0
  local line_num=0
  local has_all_new=false
  local has_dimension=false
  local raw_line

  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_num=$((line_num + 1))

    if [[ -z "$raw_line" ]]; then
      continue
    fi
    if [[ "$raw_line" == \#* ]]; then
      continue
    fi

    if [[ "$raw_line" != *"="* ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier2 file '${file}': missing '='" >&2
      return 1
    fi

    local key="${raw_line%%=*}"
    local value="${raw_line#*=}"

    if [[ -z "$key" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier2 file '${file}': empty key" >&2
      return 1
    fi
    if [[ -z "$value" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier2 file '${file}': empty value" >&2
      return 1
    fi

    if has_leading_trailing_whitespace "$key" || has_leading_trailing_whitespace "$value"; then
      echo "risk-score.sh: whitespace in key or value at line ${line_num} in tier2 file '${file}': '${raw_line}'" >&2
      return 1
    fi

    if contains_control_char "$key" || contains_control_char "$value"; then
      echo "risk-score.sh: control character in key or value at line ${line_num} in tier2 file '${file}'" >&2
      return 1
    fi

    # Handle ALL_FILES_NEW special line
    if [[ "$key" == "ALL_FILES_NEW" ]]; then
      if [[ -n "${seen[$key]+x}" ]]; then
        echo "risk-score.sh: duplicate tier2 key '${key}' at line ${line_num} in tier2 file '${file}'" >&2
        return 1
      fi
      if [[ "$value" != "true" ]]; then
        echo "risk-score.sh: invalid value for ALL_FILES_NEW at line ${line_num} in tier2 file '${file}': '${value}' (expected true)" >&2
        return 1
      fi
      seen["$key"]=1
      has_all_new=true
      valid_count=$((valid_count + 1))
      _out_map["$key"]="$value"
      TIER2_ORDERED_KEYS+=("$key")
      TIER2_ORDERED_VALS+=("$value")
      continue
    fi

    # Must be one of seven canonical dimensions
    if ! is_allowed_tier2_dimension "$key"; then
      echo "risk-score.sh: unknown tier2 dimension '${key}' at line ${line_num} in tier2 file '${file}'" >&2
      return 1
    fi

    if [[ -n "${seen[$key]+x}" ]]; then
      echo "risk-score.sh: duplicate tier2 dimension '${key}' at line ${line_num} in tier2 file '${file}'" >&2
      return 1
    fi

    # Domain: non-negative numeric values (unrounded per-file averages)
    if ! is_canonical_number "$value"; then
      echo "risk-score.sh: invalid numeric value for ${key} at line ${line_num} in tier2 file '${file}': '${value}' (non-canonical numeric format)" >&2
      return 1
    fi
    if ! awk -v v="$value" 'BEGIN { exit !(v >= 0) }' 2>/dev/null; then
      echo "risk-score.sh: out-of-domain value for ${key} at line ${line_num} in tier2 file '${file}': '${value}' (must be non-negative)" >&2
      return 1
    fi

    seen["$key"]=1
    has_dimension=true
    valid_count=$((valid_count + 1))
    _out_map["$key"]="$value"
    TIER2_ORDERED_KEYS+=("$key")
    TIER2_ORDERED_VALS+=("$value")
  done < "$file"

  if [[ $valid_count -eq 0 ]]; then
    echo "risk-score.sh: empty tier2 file '${file}': no valid dimension lines (omit the file instead)" >&2
    return 1
  fi

  if [[ "$has_all_new" == true && "$has_dimension" == true ]]; then
    echo "risk-score.sh: tier2 file '${file}' mixes ALL_FILES_NEW=true with dimension lines" >&2
    return 1
  fi

  if [[ "$has_all_new" == true ]]; then
    _out_all_new="true"
  else
    _out_all_new="false"
  fi

  return 0
}

# Validate a tier3 file per RSS-FR-004 + RSS-FR-007.
validate_tier3_file() {
  local file="$1"
  # shellcheck disable=SC2178
  local -n _out_map="$2"

  if [[ ! -e "$file" ]]; then
    echo "risk-score.sh: tier3 file not found: '${file}'" >&2
    return 1
  fi
  if [[ ! -r "$file" ]]; then
    echo "risk-score.sh: cannot read tier3 file: '${file}'" >&2
    return 1
  fi
  reject_nul_bytes "$file" tier3 || return 1

  declare -A seen=()
  local valid_count=0
  local line_num=0
  local raw_line

  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_num=$((line_num + 1))

    if [[ -z "$raw_line" ]]; then
      continue
    fi
    if [[ "$raw_line" == \#* ]]; then
      continue
    fi

    if [[ "$raw_line" != *"="* ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier3 file '${file}': missing '='" >&2
      return 1
    fi

    local key="${raw_line%%=*}"
    local value="${raw_line#*=}"

    if [[ -z "$key" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier3 file '${file}': empty key" >&2
      return 1
    fi
    if [[ -z "$value" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in tier3 file '${file}': empty value" >&2
      return 1
    fi

    if has_leading_trailing_whitespace "$key" || has_leading_trailing_whitespace "$value"; then
      echo "risk-score.sh: whitespace in key or value at line ${line_num} in tier3 file '${file}': '${raw_line}'" >&2
      return 1
    fi

    if contains_control_char "$key" || contains_control_char "$value"; then
      echo "risk-score.sh: control character in key or value at line ${line_num} in tier3 file '${file}'" >&2
      return 1
    fi

    if ! is_allowed_tier3_dimension "$key"; then
      echo "risk-score.sh: unknown tier3 dimension '${key}' at line ${line_num} in tier3 file '${file}'" >&2
      return 1
    fi

    if [[ -n "${seen[$key]+x}" ]]; then
      echo "risk-score.sh: duplicate tier3 dimension '${key}' at line ${line_num} in tier3 file '${file}'" >&2
      return 1
    fi

    # Domain: a single digit 1-5 (no sign, decimal point or leading zero).
    if ! is_canonical_integer "$value"; then
      echo "risk-score.sh: invalid integer value for ${key} at line ${line_num} in tier3 file '${file}': '${value}' (non-canonical or non-integer)" >&2
      return 1
    fi
    if ! [[ "$value" =~ ^[1-5]$ ]]; then
      echo "risk-score.sh: out-of-domain value for ${key} at line ${line_num} in tier3 file '${file}': '${value}' (must be integer 1-5)" >&2
      return 1
    fi

    seen["$key"]=1
    valid_count=$((valid_count + 1))
    _out_map["$key"]="$value"
    TIER3_ORDERED_KEYS+=("$key")
    TIER3_ORDERED_VALS+=("$value")
  done < "$file"

  if [[ $valid_count -eq 0 ]]; then
    echo "risk-score.sh: empty tier3 file '${file}': no valid dimension lines (omit the file instead)" >&2
    return 1
  fi

  return 0
}

# ---------------------------------------------------------------------------
# Tier 1 banding — RSS-FR-009, RSS-FR-010
# ---------------------------------------------------------------------------

band_files_changed() {
  local val="$1"
  if (( val <= 3 )); then echo 1
  elif (( val <= 10 )); then echo 2
  elif (( val <= 25 )); then echo 3
  elif (( val <= 50 )); then echo 4
  else echo 5
  fi
}

band_lines_changed() {
  local val="$1"
  if (( val <= 99 )); then echo 1
  elif (( val <= 299 )); then echo 2
  elif (( val <= 799 )); then echo 3
  elif (( val <= 1999 )); then echo 4
  else echo 5
  fi
}

band_blast_radius() {
  case "$1" in
    small) echo 1 ;;
    medium) echo 3 ;;
    large) echo 5 ;;
    *) echo "risk-score.sh: invalid BLAST_RADIUS value: $1" >&2; return 1 ;;
  esac
}

band_protected_path_count() {
  local val="$1"
  if (( val == 0 )); then echo 1
  elif (( val == 1 )); then echo 3
  else echo 5
  fi
}

band_security_sensitive_count() {
  local val="$1"
  if (( val == 0 )); then echo 1
  elif (( val == 1 )); then echo 3
  elif (( val <= 3 )); then echo 4
  else echo 5
  fi
}

band_ci_workflow_changed() {
  case "$1" in
    false) echo 1 ;;
    true) echo 4 ;;
    *) echo "risk-score.sh: invalid CI_WORKFLOW_CHANGED value: $1" >&2; return 1 ;;
  esac
}

band_dependency_files_changed() {
  local val="$1"
  if [[ "$val" == "none" ]]; then echo 1; return; fi
  local IFS=','
  local -a parts
  read -ra parts <<< "$val"
  local count=${#parts[@]}
  if (( count == 1 )); then echo 3
  else echo 5
  fi
}

band_test_file_ratio() {
  local val="$1"
  # Docs-only override per RSS-FR-010: numeric zero scores 1 instead of 5
  if [[ "${OPT_DOCS_ONLY:-false}" == "true" ]]; then
    if awk -v v="$val" 'BEGIN { exit !(v == 0) }' 2>/dev/null; then
      echo 1
      return
    fi
  fi
  if awk -v v="$val" 'BEGIN { exit !(v >= 0.50) }' 2>/dev/null; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v >= 0.30) }' 2>/dev/null; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v >= 0.10) }' 2>/dev/null; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v >= 0.01) }' 2>/dev/null; then echo 4
  else echo 5
  fi
}

band_author_is_bot() {
  case "$1" in
    true) echo 1 ;;
    false) echo 2 ;;
    *) echo "risk-score.sh: invalid AUTHOR_IS_BOT value: $1" >&2; return 1 ;;
  esac
}

band_author_is_first_time() {
  case "$1" in
    false) echo 1 ;;
    true) echo 4 ;;
    *) echo "risk-score.sh: invalid AUTHOR_IS_FIRST_TIME value: $1" >&2; return 1 ;;
  esac
}

# Global storage for Tier 1 banded sub-scores and composite (RSS-FR-009).
# TIER1_BANDED holds per-signal band scores (key = signal name, value = 1-5).
# TIER1_DIM_SCORES holds the 8 dimension scores (including CHANGE_SIZE).
# TIER1_COMPOSITE is the Tier 1 average over available dimensions (or empty if unavailable).
# TIER1_AVAILABLE is "true" if at least one dimension is available.
# shellcheck disable=SC2034
declare -A TIER1_BANDED=()
# shellcheck disable=SC2034
declare -A TIER1_DIM_SCORES=()
# shellcheck disable=SC2034
TIER1_COMPOSITE=""
# shellcheck disable=SC2034
TIER1_AVAILABLE="false"
# shellcheck disable=SC2034
TIER1_DIM_COUNT=0

# Global storage for Tier 2 banded sub-scores and composite (RSS-FR-011, RSS-FR-012).
# TIER2_BANDED holds per-dimension banded sub-scores (key = dimension name, value = 1-5).
# TIER2_COMPOSITE is the Tier 2 average over provided banded dimensions, or 2 for ALL_FILES_NEW.
# TIER2_AVAILABLE is "true" if at least one Tier 2 dimension contributed (or ALL_FILES_NEW).
# shellcheck disable=SC2034
declare -A TIER2_BANDED=()
# shellcheck disable=SC2034
TIER2_COMPOSITE=""
# shellcheck disable=SC2034
TIER2_AVAILABLE="false"
# shellcheck disable=SC2034
TIER2_DIM_COUNT=0

# Global storage for Tier 3 composite (RSS-FR-012).
# TIER3_BANDED mirrors the shape for JSON output task consumption; values are the
# provided 1-5 sub-scores (no bands applied per RSS-FR-012 — TIER3 averages them directly).
# shellcheck disable=SC2034
declare -A TIER3_BANDED=()
# shellcheck disable=SC2034
TIER3_COMPOSITE=""
# shellcheck disable=SC2034
TIER3_AVAILABLE="false"
# shellcheck disable=SC2034
TIER3_DIM_COUNT=0

# Global input value maps (populated by score_mode validation; also usable
# by unit tests that set TIER1_VALUES directly and call compute_tier1_banding).
# shellcheck disable=SC2034
declare -A TIER1_VALUES=()
# shellcheck disable=SC2034
declare -A TIER2_VALUES=()
# shellcheck disable=SC2034
declare -A TIER3_VALUES=()
# shellcheck disable=SC2034
TIER2_ALL_NEW="false"

# Ordered signal lists for JSON verbatim echo (RSS-FR-017). These preserve
# file order and verbatim values including UNKNOWN, for the output arrays.
# Populated by the validate_*_file functions when called via score_mode;
# cleared at the start of score_mode alongside the associative maps.
# shellcheck disable=SC2034
declare -a TIER1_ORDERED_KEYS=()
# shellcheck disable=SC2034
declare -a TIER1_ORDERED_VALS=()
# shellcheck disable=SC2034
declare -a TIER2_ORDERED_KEYS=()
# shellcheck disable=SC2034
declare -a TIER2_ORDERED_VALS=()
# shellcheck disable=SC2034
declare -a TIER3_ORDERED_KEYS=()
# shellcheck disable=SC2034
declare -a TIER3_ORDERED_VALS=()

# Compute band for a single Tier 1 signal key/value and store in TIER1_BANDED.
band_tier1_signal() {
  local key="$1"
  local val="$2"
  local score=""
  case "$key" in
    FILES_CHANGED) score=$(band_files_changed "$val") ;;
    LINES_CHANGED) score=$(band_lines_changed "$val") ;;
    BLAST_RADIUS) score=$(band_blast_radius "$val") ;;
    PROTECTED_PATH_COUNT) score=$(band_protected_path_count "$val") ;;
    SECURITY_SENSITIVE_COUNT) score=$(band_security_sensitive_count "$val") ;;
    CI_WORKFLOW_CHANGED) score=$(band_ci_workflow_changed "$val") ;;
    DEPENDENCY_FILES_CHANGED) score=$(band_dependency_files_changed "$val") ;;
    TEST_FILE_RATIO) score=$(band_test_file_ratio "$val") ;;
    AUTHOR_IS_BOT) score=$(band_author_is_bot "$val") ;;
    AUTHOR_IS_FIRST_TIME) score=$(band_author_is_first_time "$val") ;;
    *) echo "risk-score.sh: unknown tier1 signal key: $key" >&2; return 1 ;;
  esac
  TIER1_BANDED["$key"]="$score"
}

# Compute the change-size dimension as max of FILES_CHANGED, LINES_CHANGED, BLAST_RADIUS.
# Skipped when all three are UNKNOWN (no entry in TIER1_BANDED).
compute_tier1_change_size() {
  local max=""
  local key score
  for key in FILES_CHANGED LINES_CHANGED BLAST_RADIUS; do
    if [[ -n "${TIER1_BANDED[$key]+x}" ]]; then
      score="${TIER1_BANDED[$key]}"
      if [[ -z "$max" ]] || (( score > max )); then
        max="$score"
      fi
    fi
  done
  if [[ -n "$max" ]]; then
    TIER1_DIM_SCORES["CHANGE_SIZE"]="$max"
  fi
}

# Compute Tier 1 banding and composite. Requires TIER1_VALUES populated and
# OPT_DOCS_ONLY set. Populates TIER1_BANDED, TIER1_DIM_SCORES, TIER1_COMPOSITE,
# TIER1_AVAILABLE, TIER1_DIM_COUNT. UNKNOWN signals are skipped per RSS-FR-009.
compute_tier1_banding() {
  TIER1_BANDED=()
  TIER1_DIM_SCORES=()
  TIER1_COMPOSITE=""
  TIER1_AVAILABLE="false"
  TIER1_DIM_COUNT=0

  local key val
  for key in "${TIER1_KEYS[@]}"; do
    val="${TIER1_VALUES[$key]:-}"
    if [[ "$val" == "UNKNOWN" || -z "$val" ]]; then
      continue
    fi
    band_tier1_signal "$key" "$val"
  done

  compute_tier1_change_size

  local dims=()
  if [[ -n "${TIER1_DIM_SCORES[CHANGE_SIZE]+x}" ]]; then
    dims+=("${TIER1_DIM_SCORES[CHANGE_SIZE]}")
  fi
  for key in PROTECTED_PATH_COUNT SECURITY_SENSITIVE_COUNT CI_WORKFLOW_CHANGED DEPENDENCY_FILES_CHANGED TEST_FILE_RATIO AUTHOR_IS_BOT AUTHOR_IS_FIRST_TIME; do
    if [[ -n "${TIER1_BANDED[$key]+x}" ]]; then
      TIER1_DIM_SCORES["$key"]="${TIER1_BANDED[$key]}"
      dims+=("${TIER1_BANDED[$key]}")
    fi
  done

  if (( ${#dims[@]} == 0 )); then
    TIER1_AVAILABLE="false"
    TIER1_DIM_COUNT=0
    TIER1_COMPOSITE=""
    return 0
  fi

  TIER1_AVAILABLE="true"
  TIER1_DIM_COUNT=${#dims[@]}
  local sum=0
  for val in "${dims[@]}"; do
    sum=$((sum + val))
  done
  TIER1_COMPOSITE=$(awk -v s="$sum" -v c="${#dims[@]}" 'BEGIN { printf "%.10f", s/c }')
  TIER1_COMPOSITE=$(awk -v v="$TIER1_COMPOSITE" 'BEGIN { printf "%g", v }')
}

# ---------------------------------------------------------------------------
# Tier 2 banding — RSS-FR-011
# ---------------------------------------------------------------------------

# Churn: half-open intervals [0,2)→1, [2,6)→2, [6,11)→3, [11,21)→4, [21,∞)→5.
# The band functions take any non-negative number; band_tier2_dimension
# rounds the transmitted average half-up before calling them (#2372).
band_recent_commit_frequency_30d() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v < 2) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v < 6) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v < 11) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v < 21) }'; then echo 4
  else echo 5
  fi
}

# Distinct authors: [0,1]→1, [2,2]→2, [3,4]→3, [5,7]→4, [8,∞)→5
band_distinct_authors_90d() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v <= 1) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v <= 2) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v <= 4) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v <= 7) }'; then echo 4
  else echo 5
  fi
}

# Fix/revert commits: [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
band_fix_revert_commits_90d() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v <= 0) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v <= 1) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v <= 3) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v <= 6) }'; then echo 4
  else echo 5
  fi
}

# Code age: [0,7)→1, [7,31)→2, [31,91)→3, [91,181)→4, [181,∞)→5
band_code_age_days() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v < 7) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v < 31) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v < 91) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v < 181) }'; then echo 4
  else echo 5
  fi
}

# Change coupling: [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
band_change_coupling_count() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v <= 0) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v <= 1) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v <= 3) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v <= 6) }'; then echo 4
  else echo 5
  fi
}

# Revert frequency: [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
band_revert_frequency() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v <= 0) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v <= 1) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v <= 3) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v <= 6) }'; then echo 4
  else echo 5
  fi
}

# Sentiment commits: [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
band_sentiment_commits_90d() {
  local val="$1"
  if awk -v v="$val" 'BEGIN { exit !(v <= 0) }'; then echo 1
  elif awk -v v="$val" 'BEGIN { exit !(v <= 1) }'; then echo 2
  elif awk -v v="$val" 'BEGIN { exit !(v <= 3) }'; then echo 3
  elif awk -v v="$val" 'BEGIN { exit !(v <= 6) }'; then echo 4
  else echo 5
  fi
}

# Dispatch: band a single Tier 2 dimension value and store in TIER2_BANDED.
# The value is a per-file average; it is rounded half-up to the nearest
# integer before banding, as the skill's prose did before the arithmetic
# moved into this script (#2372). The emitted signal keeps the raw value.
band_tier2_dimension() {
  local key="$1"
  local val
  val=$(round_half_up "$2")
  local score=""
  case "$key" in
    recent_commit_frequency_30d) score=$(band_recent_commit_frequency_30d "$val") ;;
    distinct_authors_90d) score=$(band_distinct_authors_90d "$val") ;;
    fix_revert_commits_90d) score=$(band_fix_revert_commits_90d "$val") ;;
    code_age_days) score=$(band_code_age_days "$val") ;;
    change_coupling_count) score=$(band_change_coupling_count "$val") ;;
    revert_frequency) score=$(band_revert_frequency "$val") ;;
    sentiment_commits_90d) score=$(band_sentiment_commits_90d "$val") ;;
    *) echo "risk-score.sh: unknown tier2 dimension: $key" >&2; return 1 ;;
  esac
  TIER2_BANDED["$key"]="$score"
}

# ---------------------------------------------------------------------------
# Tier composites — RSS-FR-012
# ---------------------------------------------------------------------------

# Tier 2 composite: average of banded sub-scores over provided dimensions.
# ALL_FILES_NEW=true short-circuits to composite 2 (the all-new-files baseline).
# Populates TIER2_BANDED, TIER2_COMPOSITE, TIER2_AVAILABLE, TIER2_DIM_COUNT.
compute_tier2_banding() {
  TIER2_BANDED=()
  TIER2_COMPOSITE=""
  TIER2_AVAILABLE="false"
  TIER2_DIM_COUNT=0

  if [[ "${TIER2_ALL_NEW:-false}" == "true" ]]; then
    TIER2_AVAILABLE="true"
    TIER2_DIM_COUNT=0
    TIER2_COMPOSITE="2"
    return 0
  fi

  local key val
  local scores=()
  for key in "${TIER2_DIMENSIONS[@]}"; do
    val="${TIER2_VALUES[$key]:-}"
    if [[ -z "$val" ]]; then
      continue
    fi
    band_tier2_dimension "$key" "$val"
    scores+=("${TIER2_BANDED[$key]}")
  done

  if (( ${#scores[@]} == 0 )); then
    TIER2_AVAILABLE="false"
    TIER2_DIM_COUNT=0
    TIER2_COMPOSITE=""
    return 0
  fi

  TIER2_AVAILABLE="true"
  TIER2_DIM_COUNT=${#scores[@]}
  local sum=0
  for val in "${scores[@]}"; do
    sum=$((sum + val))
  done
  TIER2_COMPOSITE=$(awk -v s="$sum" -v c="${#scores[@]}" 'BEGIN { printf "%.10f", s/c }')
  TIER2_COMPOSITE=$(awk -v v="$TIER2_COMPOSITE" 'BEGIN { printf "%g", v }')
}

# Tier 3 composite: average of provided 1–5 sub-scores (no banding per RSS-FR-012).
# Populates TIER3_BANDED (verbatim sub-scores for JSON output symmetry),
# TIER3_COMPOSITE, TIER3_AVAILABLE, TIER3_DIM_COUNT.
compute_tier3_composite() {
  TIER3_BANDED=()
  TIER3_COMPOSITE=""
  TIER3_AVAILABLE="false"
  TIER3_DIM_COUNT=0

  local key val
  local scores=()
  for key in "${TIER3_DIMENSIONS[@]}"; do
    val="${TIER3_VALUES[$key]:-}"
    if [[ -z "$val" ]]; then
      continue
    fi
    TIER3_BANDED["$key"]="$val"
    scores+=("$val")
  done

  if (( ${#scores[@]} == 0 )); then
    TIER3_AVAILABLE="false"
    TIER3_DIM_COUNT=0
    TIER3_COMPOSITE=""
    return 0
  fi

  TIER3_AVAILABLE="true"
  TIER3_DIM_COUNT=${#scores[@]}
  local sum=0
  for val in "${scores[@]}"; do
    sum=$((sum + val))
  done
  TIER3_COMPOSITE=$(awk -v s="$sum" -v c="${#scores[@]}" 'BEGIN { printf "%.10f", s/c }')
  TIER3_COMPOSITE=$(awk -v v="$TIER3_COMPOSITE" 'BEGIN { printf "%g", v }')
}

# ---------------------------------------------------------------------------
# Final weighted composite, rounding, clamp, level mapping — RSS-FR-013/014/015/016
# ---------------------------------------------------------------------------

# Globals for final score (RSS-FR-013/014/015/016). Populated by compute_final_score
# and by score_mode; available to the JSON output task (2.6).
# FINAL_WEIGHTED_COMPOSITE — raw weighted sum before rounding (e.g. "3.1").
# FINAL_SCORE — integer 1–5 after half-up rounding and clamp.
# FINAL_LEVEL — low/moderate/elevated/high/critical.
# shellcheck disable=SC2034
declare FINAL_WEIGHTED_COMPOSITE=""
# shellcheck disable=SC2034
declare FINAL_SCORE=""
# shellcheck disable=SC2034
declare FINAL_LEVEL=""

# round_half_up <value> — half-up rounding to nearest integer (RSS-FR-015).
# 2.5→3, 2.49→2, 1.5→2, 0.5→1. Uses awk int(x+0.5) per design §10.
round_half_up() {
  local val="$1"
  awk -v v="$val" 'BEGIN { printf "%d", int(v + 0.5) }'
}

# clamp_score <int> — clamp integer to 1–5 inclusive (RSS-FR-015).
clamp_score() {
  local s="$1"
  if (( s < 1 )); then echo 1
  elif (( s > 5 )); then echo 5
  else echo "$s"
  fi
}

# score_to_level <int 1-5> — map score to level string (RSS-FR-016).
# 1→low, 2→moderate, 3→elevated, 4→high, 5→critical, matching
# schemas/review-result.schema.json risk_assessment.level enum.
score_to_level() {
  case "$1" in
    1) echo "low" ;;
    2) echo "moderate" ;;
    3) echo "elevated" ;;
    4) echo "high" ;;
    5) echo "critical" ;;
    *) echo "risk-score.sh: invalid score for level mapping: $1" >&2; return 1 ;;
  esac
}

# compute_final_score — compute weighted composite, rounding, clamp, level.
# Reads TIER1_COMPOSITE/TIER2_COMPOSITE/TIER3_COMPOSITE and
# TIER1_AVAILABLE/TIER2_AVAILABLE/TIER3_AVAILABLE.
# Writes FINAL_WEIGHTED_COMPOSITE, FINAL_SCORE, FINAL_LEVEL.
# Handles all weight-redistribution shapes (RSS-FR-013) and the all-tiers-absent
# unknown baseline (RSS-FR-014): when no tier is available the composite is 3.
compute_final_score() {
  FINAL_WEIGHTED_COMPOSITE=""
  FINAL_SCORE=""
  FINAL_LEVEL=""

  local has_t1="false" has_t2="false" has_t3="false"
  if [[ "${TIER1_AVAILABLE:-false}" == "true" ]]; then has_t1="true"; fi
  if [[ "${TIER2_AVAILABLE:-false}" == "true" ]]; then has_t2="true"; fi
  if [[ "${TIER3_AVAILABLE:-false}" == "true" ]]; then has_t3="true"; fi

  # All-tiers-absent baseline (RSS-FR-014): tier1 file present but entirely
  # UNKNOWN and no tier2/tier3 file — detected as no tier available.
  # Spec requires score 3 / level elevated.
  if [[ "$has_t1" == "false" && "$has_t2" == "false" && "$has_t3" == "false" ]]; then
    FINAL_WEIGHTED_COMPOSITE="3"
    FINAL_SCORE="3"
    FINAL_LEVEL="elevated"
    return 0
  fi

  local weighted=""
  if [[ "$has_t1" == "true" && "$has_t2" == "true" && "$has_t3" == "true" ]]; then
    weighted=$(awk -v t1="$TIER1_COMPOSITE" -v t2="$TIER2_COMPOSITE" -v t3="$TIER3_COMPOSITE" 'BEGIN { printf "%.10f", 0.50*t1 + 0.30*t2 + 0.20*t3 }')
  elif [[ "$has_t1" == "true" && "$has_t2" == "true" ]]; then
    weighted=$(awk -v t1="$TIER1_COMPOSITE" -v t2="$TIER2_COMPOSITE" 'BEGIN { printf "%.10f", 0.62*t1 + 0.38*t2 }')
  elif [[ "$has_t1" == "true" && "$has_t3" == "true" ]]; then
    weighted=$(awk -v t1="$TIER1_COMPOSITE" -v t3="$TIER3_COMPOSITE" 'BEGIN { printf "%.10f", 0.71*t1 + 0.29*t3 }')
  elif [[ "$has_t2" == "true" && "$has_t3" == "true" ]]; then
    weighted=$(awk -v t2="$TIER2_COMPOSITE" -v t3="$TIER3_COMPOSITE" 'BEGIN { printf "%.10f", 0.60*t2 + 0.40*t3 }')
  elif [[ "$has_t1" == "true" ]]; then
    weighted="$TIER1_COMPOSITE"
  elif [[ "$has_t2" == "true" ]]; then
    weighted="$TIER2_COMPOSITE"
  elif [[ "$has_t3" == "true" ]]; then
    weighted="$TIER3_COMPOSITE"
  fi

  # Normalize via %g like tier composites (strip trailing zeros).
  weighted=$(awk -v v="$weighted" 'BEGIN { printf "%g", v }')
  FINAL_WEIGHTED_COMPOSITE="$weighted"

  local rounded
  rounded=$(round_half_up "$weighted")
  rounded=$(clamp_score "$rounded")
  FINAL_SCORE="$rounded"
  FINAL_LEVEL=$(score_to_level "$rounded")
}

# ---------------------------------------------------------------------------
# JSON output — RSS-FR-017
# ---------------------------------------------------------------------------

# json_escape <string> — escape backslash and double-quote for JSON string
# values. Control characters are already rejected by validation, but we also
# handle newline/tab defensively.
json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  # Form-feed and backspace are control chars rejected by validation, but
  # handle them for completeness.
  s=${s//$'\f'/\\f}
  s=${s//$'\b'/\\b}
  printf '%s' "$s"
}

# Build a JSON array string from parallel ordered key/value bash arrays,
# or fall back to canonical order from the associative map when ordered
# arrays are empty (supports unit-test manual population via TIERx_VALUES
# without file). Returns "[]" if no entries.
build_tier1_signals_json() {
  local json="[" first=1 i k v ek ev
  if (( ${#TIER1_ORDERED_KEYS[@]} > 0 )); then
    for i in "${!TIER1_ORDERED_KEYS[@]}"; do
      k="${TIER1_ORDERED_KEYS[$i]}"
      v="${TIER1_ORDERED_VALS[$i]}"
      ek=$(json_escape "$k"); ev=$(json_escape "$v")
      if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
      json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
    done
  else
    # Fallback: canonical order from TIER1_VALUES map
    for k in "${TIER1_KEYS[@]}"; do
      if [[ -n "${TIER1_VALUES[$k]+x}" ]]; then
        v="${TIER1_VALUES[$k]}"
        ek=$(json_escape "$k"); ev=$(json_escape "$v")
        if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
        json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
      fi
    done
  fi
  json+="]"
  printf '%s' "$json"
}

build_tier2_signals_json() {
  local json="[" first=1 i k v ek ev
  if (( ${#TIER2_ORDERED_KEYS[@]} > 0 )); then
    for i in "${!TIER2_ORDERED_KEYS[@]}"; do
      k="${TIER2_ORDERED_KEYS[$i]}"
      v="${TIER2_ORDERED_VALS[$i]}"
      ek=$(json_escape "$k"); ev=$(json_escape "$v")
      if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
      json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
    done
  else
    # Fallback: ALL_FILES_NEW or canonical dimensions from map
    if [[ -n "${TIER2_VALUES[ALL_FILES_NEW]+x}" ]]; then
      k="ALL_FILES_NEW"; v="${TIER2_VALUES[$k]}"
      ek=$(json_escape "$k"); ev=$(json_escape "$v")
      json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
    else
      for k in "${TIER2_DIMENSIONS[@]}"; do
        if [[ -n "${TIER2_VALUES[$k]+x}" ]]; then
          v="${TIER2_VALUES[$k]}"
          ek=$(json_escape "$k"); ev=$(json_escape "$v")
          if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
          json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
        fi
      done
    fi
  fi
  json+="]"
  printf '%s' "$json"
}

build_tier3_signals_json() {
  local json="[" first=1 i k v ek ev
  if (( ${#TIER3_ORDERED_KEYS[@]} > 0 )); then
    for i in "${!TIER3_ORDERED_KEYS[@]}"; do
      k="${TIER3_ORDERED_KEYS[$i]}"
      v="${TIER3_ORDERED_VALS[$i]}"
      ek=$(json_escape "$k"); ev=$(json_escape "$v")
      if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
      json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
    done
  else
    for k in "${TIER3_DIMENSIONS[@]}"; do
      if [[ -n "${TIER3_VALUES[$k]+x}" ]]; then
        v="${TIER3_VALUES[$k]}"
        ek=$(json_escape "$k"); ev=$(json_escape "$v")
        if [[ $first -eq 1 ]]; then first=0; else json+=","; fi
        json+="{\"dimension\":\"$ek\",\"value\":\"$ev\"}"
      fi
    done
  fi
  json+="]"
  printf '%s' "$json"
}

# emit_score_json — produce the single compact JSON object on stdout.
# Requires FINAL_SCORE and FINAL_LEVEL to be set. Uses one jq -c
# invocation to construct the outer object with keys in the required order:
# score, level, tier1_signals, tier2_signals, tier3_signals — omitting
# tiers whose input file was absent. Signal arrays echo consumed lines
# verbatim (including UNKNOWN) per RSS-FR-017.
emit_score_json() {
  local tier1_json tier2_json tier3_json
  local has_t1 has_t2 has_t3

  if [[ -n "${OPT_TIER1_FILE:-}" ]]; then
    has_t1="true"
    tier1_json=$(build_tier1_signals_json)
  else
    has_t1="false"
    tier1_json="[]"
  fi

  if [[ -n "${OPT_TIER2_FILE:-}" ]]; then
    has_t2="true"
    tier2_json=$(build_tier2_signals_json)
  else
    has_t2="false"
    tier2_json="[]"
  fi

  if [[ -n "${OPT_TIER3_FILE:-}" ]]; then
    has_t3="true"
    tier3_json=$(build_tier3_signals_json)
  else
    has_t3="false"
    tier3_json="[]"
  fi

  # Single jq -c invocation — keys in required order, compact, no fences.
  jq -c -n \
    --argjson score "$FINAL_SCORE" \
    --arg level "$FINAL_LEVEL" \
    --argjson has_t1 "$has_t1" \
    --argjson has_t2 "$has_t2" \
    --argjson has_t3 "$has_t3" \
    --argjson t1 "$tier1_json" \
    --argjson t2 "$tier2_json" \
    --argjson t3 "$tier3_json" \
    '{score: $score, level: $level} + (if $has_t1 then {tier1_signals: $t1} else {} end) + (if $has_t2 then {tier2_signals: $t2} else {} end) + (if $has_t3 then {tier3_signals: $t3} else {} end)'
}

# ---------------------------------------------------------------------------
# Mode entry points
# ---------------------------------------------------------------------------

# Score mode — validate the tier input files, band each signal per the
# header tables, compute the tier composites and the weighted
# redistribution, and emit the score JSON on stdout. Fails closed (stderr
# diagnostic, no stdout, non-zero exit).
score_mode() {
  # Clear global value maps (populated by validation) and banding state
  # shellcheck disable=SC2034
  TIER1_VALUES=()
  # shellcheck disable=SC2034
  TIER2_VALUES=()
  # shellcheck disable=SC2034
  TIER3_VALUES=()
  # shellcheck disable=SC2034
  TIER2_ALL_NEW="false"
  TIER1_ORDERED_KEYS=()
  TIER1_ORDERED_VALS=()
  TIER2_ORDERED_KEYS=()
  TIER2_ORDERED_VALS=()
  TIER3_ORDERED_KEYS=()
  TIER3_ORDERED_VALS=()
  # shellcheck disable=SC2034
  TIER1_BANDED=()
  # shellcheck disable=SC2034
  TIER1_DIM_SCORES=()
  # shellcheck disable=SC2034
  TIER1_COMPOSITE=""
  # shellcheck disable=SC2034
  TIER1_AVAILABLE="false"
  # shellcheck disable=SC2034
  TIER1_DIM_COUNT=0
  # shellcheck disable=SC2034
  TIER2_BANDED=()
  # shellcheck disable=SC2034
  TIER2_COMPOSITE=""
  # shellcheck disable=SC2034
  TIER2_AVAILABLE="false"
  # shellcheck disable=SC2034
  TIER2_DIM_COUNT=0
  # shellcheck disable=SC2034
  TIER3_BANDED=()
  # shellcheck disable=SC2034
  TIER3_COMPOSITE=""
  # shellcheck disable=SC2034
  TIER3_AVAILABLE="false"
  # shellcheck disable=SC2034
  TIER3_DIM_COUNT=0
  # shellcheck disable=SC2034
  FINAL_WEIGHTED_COMPOSITE=""
  # shellcheck disable=SC2034
  FINAL_SCORE=""
  # shellcheck disable=SC2034
  FINAL_LEVEL=""
  local has_error=0

  if [[ -n "${OPT_TIER1_FILE}" ]]; then
    if ! validate_tier1_file "${OPT_TIER1_FILE}" TIER1_VALUES; then
      has_error=1
    fi
  fi

  if [[ -n "${OPT_TIER2_FILE}" ]]; then
    if ! validate_tier2_file "${OPT_TIER2_FILE}" TIER2_VALUES TIER2_ALL_NEW; then
      has_error=1
    fi
  fi

  if [[ -n "${OPT_TIER3_FILE}" ]]; then
    if ! validate_tier3_file "${OPT_TIER3_FILE}" TIER3_VALUES; then
      has_error=1
    fi
  fi

  if [[ $has_error -ne 0 ]]; then
    return 1
  fi

  # Tier 1 banding (— compute banded sub-scores and
  # the 8-dimension average, storing results in TIER1_BANDED/TIER1_DIM_SCORES/
  # TIER1_COMPOSITE for later JSON output task.
  if [[ -n "${OPT_TIER1_FILE}" ]]; then
    compute_tier1_banding
  fi

  # Tier 2 banding and composite (RSS-FR-011, RSS-FR-012) — band each Tier 2
  # measurement against its intervals and average the sub-scores; ALL_FILES_NEW
  # short-circuits to composite 2. Tier 3 average is over provided 1–5 sub-scores.
  if [[ -n "${OPT_TIER2_FILE}" ]]; then
    compute_tier2_banding
  fi
  if [[ -n "${OPT_TIER3_FILE}" ]]; then
    compute_tier3_composite
  fi

  # Final weighted composite, rounding, clamp, level (RSS-FR-013/014/015/016).
  # Computes FINAL_WEIGHTED_COMPOSITE, FINAL_SCORE, FINAL_LEVEL for JSON task.
  compute_final_score

  emit_score_json
}

# Sample mode — RSS-FR-018 / RSS-FR-019 / RSS-FR-020
# Validate path=lines_changed lines (split on last `=`) and emit the top
# 20 paths sorted by lines descending with ties by path ascending. Fails
# closed (stderr diagnostic, no stdout, non-zero exit) on any invalid input.
sample_mode() {
  local file="${OPT_SAMPLE_FILE}"

  if [[ ! -e "$file" ]]; then
    echo "risk-score.sh: sample file not found: '${file}'" >&2
    return 1
  fi
  if [[ ! -r "$file" ]]; then
    echo "risk-score.sh: cannot read sample file: '${file}'" >&2
    return 1
  fi
  reject_nul_bytes "$file" sample || return 1

  declare -A seen=()
  local -a entries=()
  local line_num=0
  local raw_line

  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_num=$((line_num + 1))

    # Blank lines and full-line # comments are permitted in all input files (RSS-FR-003)
    if [[ -z "$raw_line" ]]; then
      continue
    fi
    if [[ "$raw_line" == \#* ]]; then
      continue
    fi

    if [[ "$raw_line" != *"="* ]]; then
      echo "risk-score.sh: malformed line ${line_num} in sample file '${file}': missing '='" >&2
      return 1
    fi

    # RSS-FR-004: sample lines split on last =
    local path="${raw_line%=*}"
    local lines="${raw_line##*=}"

    if [[ -z "$path" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in sample file '${file}': empty path" >&2
      return 1
    fi
    if [[ -z "$lines" ]]; then
      echo "risk-score.sh: malformed line ${line_num} in sample file '${file}': empty lines value" >&2
      return 1
    fi

    # Leading/trailing whitespace rejected without trimming (RSS-FR-004)
    if has_leading_trailing_whitespace "$path" || has_leading_trailing_whitespace "$lines"; then
      echo "risk-score.sh: whitespace in path or lines at line ${line_num} in sample file '${file}': '${raw_line}'" >&2
      return 1
    fi

    # Control characters rejected (RSS-FR-004 for values, RSS-FR-019 for paths)
    if contains_control_char "$path"; then
      echo "risk-score.sh: control character in path at line ${line_num} in sample file '${file}'" >&2
      return 1
    fi
    if contains_control_char "$lines"; then
      echo "risk-score.sh: control character in lines at line ${line_num} in sample file '${file}'" >&2
      return 1
    fi

    # Path length >4096 rejected (RSS-FR-019)
    if (( ${#path} > 4096 )); then
      echo "risk-score.sh: path too long at line ${line_num} in sample file '${file}': length ${#path} exceeds 4096" >&2
      return 1
    fi

    # Lines must be non-negative integer in canonical form (no exponents, no leading +, no thousands separators)
    if ! is_canonical_integer "$lines"; then
      echo "risk-score.sh: invalid integer value for lines at line ${line_num} in sample file '${file}': '${lines}' (non-canonical numeric format)" >&2
      return 1
    fi
    if [[ "$lines" == -* ]]; then
      echo "risk-score.sh: out-of-domain lines value at line ${line_num} in sample file '${file}': '${lines}' (must be non-negative integer)" >&2
      return 1
    fi

    # Duplicate path rejected (RSS-FR-018)
    if [[ -n "${seen[$path]+x}" ]]; then
      echo "risk-score.sh: duplicate path '${path}' at line ${line_num} in sample file '${file}'" >&2
      return 1
    fi
    seen["$path"]=1

    # Store as lines<TAB>path for deterministic sort (TAB cannot appear in path — it is a control character)
    entries+=("${lines}	${path}")
  done < "$file"

  # No valid entries: success with no output (spec allows ≤20 passthrough including 0)
  if (( ${#entries[@]} == 0 )); then
    return 0
  fi

  # Sort by lines descending numeric, then path ascending (LC_ALL=C for byte-wise determinism), truncate at 20, emit paths one per line (RSS-FR-018/020)
  # awk reads the whole sorted stream instead of exiting after 20 lines
  # like head, so sort never gets SIGPIPE under pipefail on large inputs.
  printf '%s\n' "${entries[@]}" | LC_ALL=C sort -t $'\t' -k1,1nr -k2,2 | cut -f2- | awk 'NR <= 20'
}

# ---------------------------------------------------------------------------
# Main flow — argument parsing and mode dispatch
# ---------------------------------------------------------------------------

main() {
  parse_args "$@"

  # Run the mode as a plain command, not as the left side of `||`, which
  # would turn errexit off for everything it calls. Any failure then stops
  # the run, and the ERR trap (inherited through set -E) keeps the
  # documented exit status of 1.
  set -E
  trap 'exit 1' ERR
  if [ -n "${OPT_SAMPLE_FILE}" ]; then
    sample_mode
  else
    score_mode
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
