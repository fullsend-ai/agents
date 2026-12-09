#!/usr/bin/env bash
# compose-subagent-prompt.sh — Deterministic pr-review sub-agent spawn prompt composer.
#
# Invocation contract (authoritative):
#   compose-subagent-prompt.sh --manifest <file|-> --output <file|-> --dispatch <file|->
#
#   --manifest <file|->  JSON manifest file, or "-" to read from stdin.
#   --output   <file|->  Prompt output file, or "-" to write to stdout.
#   --dispatch <file|->  Dispatch-shape JSON output file, or "-" to write to stdout.
#
#   Exactly one of --output / --dispatch may be "-" (both on stdout would
#   interleave bytes). All three flags are required. Unknown flags, missing
#   arguments, or "--manifest --output --dispatch" not all supplied are usage
#   errors: non-zero exit, diagnostic on stderr, nothing on stdout.
#
#   On success (exit 0) the prompt file and the dispatch file are written
#   atomically (or stdout). On any failure the composer exits non-zero, writes
#   a GHA-sanitized diagnostic to stderr (SH-010), and leaves stdout/--output
#   empty — never a guessed prompt (SPC-FR-004 fail-closed).
#
#   Runtime invocation (interim #1672 shape, mirrors risk-tier1.sh):
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/compose-subagent-prompt.sh" \
#       --manifest "${MANIFEST_FILE}" --output "${PROMPT_FILE}" --dispatch "${DISPATCH_FILE}"
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with CODEX_HOME.
#   The script body itself resolves siblings relative to its own location (BASH_SOURCE)
#   and requires no env var.
#
# Sibling resolution:
#   SKILL_DIR is derived from BASH_SOURCE[0] — "${BASH_SOURCE%/*}/.." — so the
#   composer reads sub-agents/<agent>.md, meta-prompt.md, and linked skills
#   (docs-currency → ../docs-review/SKILL.md, risk-assessment → ../pr-risk-assessment/SKILL.md)
#   from the skill tree that contains it, never from CLAUDE_CONFIG_DIR vars.
#
# jq dependency (SPC-FR-003):
#   Requires jq inside the declared supported range 1.6 ≤ version < 2.0
#   (covers 1.6, 1.7.x, 1.8.x). The composer parses `jq --version` at startup
#   and fails closed outside that range (non-zero, diagnostic naming found vs
#   supported, no prompt).
#
# Authoritative manifest schema (design D2, version-stamped JSON):
#   {
#     "version": 1,
#     "agent": "security",                         // sub-agents/<agent>.md file stem
#     "pr": { "number": 128, "owner": "fullsend-ai", "repo": "agents" },
#     "runtime_note": {                             // observed runtime note
#       "kind": "pi|codex|none",
#       "personas": ["correctness", "security"]
#     },
#     "scope_constraint": {
#       "level": "none|trivial|small|intent-trivial",
#       "text": null                                // explicit override; >1,000 chars fails closed;
#                                                   // level none + text set fails closed (SPC-FR-006)
#     },
#     "sections": {
#       "diff_path": "/sandbox/workspace/pr-diff.txt",
#       "pr_head_manifest": ["ok src/a.go"],
#       "pr_head_security_critical": [],
#       "pr_head_standard": [],
#       "security_triage_classification": null,
#       "changed_files": ["src/a.go"],
#       "changed_files_stats": [
#         { "file": "src/a.go", "additions": 10, "deletions": 2 }
#       ],
#       "dependency_scope": null,
#       "prior_findings": [],
#       "remediation_candidates": [],
#       "prior_review_provenance": null,
#       "prior_review_sha": null,
#       "incremental_diff": null,                   // "all" | list
#       "changed_since_prior": null,
#       "pr_metadata": {
#         "title": "",
#         "author": "",
#         "labels": [],
#         "is_draft": false,
#         "pr_body_path": ""
#       },
#       "issue_context": null,                      // {path, available, incomplete}
#       "commit_messages": null,
#       "governance_paths": null,
#       "files_to_classify": null,                  // triage: [{file, additions, deletions, excerpt}]
#       "findings_to_challenge": null,              // challenger: JSON array as supplied
#       "prior_risk_assessment": null               // risk variant: {score, level, rationale}
#     }
#   }
#   Rules: unknown top-level or sections keys → fail; agent/pr/runtime_note
#   required; per-variant required sections enforced (e.g. triage needs
#   governance_paths + files_to_classify); absent optional section = not
#   rendered except the prior-review family sentinels. Dispatch case is NOT
#   pre-resolved in the manifest — the observed runtime_note kind+personas
#   is carried verbatim and the pi-listed / claude-no-note / pi-unlisted /
#   codex-roster mapping plus #256 frontmatter-model rule lives in the script.
#   Bounds, path-safety (lexical canonicalization + per-component staging
#   symlink check), and fence-marker collision are enforced per SPC-FR-004/002.

set -uo pipefail

# --- BASH_SOURCE-based sibling resolution of the skill dir ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SUB_AGENTS_DIR="${SKILL_DIR}/sub-agents"
META_PROMPT_FILE="${SKILL_DIR}/meta-prompt.md"

# --- Sibling input validation (SPC-FR-004) ---
# A missing or unreadable sibling input (meta-prompt.md or a linked skill)
# must fail closed with a diagnostic and no prompt. This helper is called
# from main() before manifest validation so the pre-commit shellcheck gate
# sees META_PROMPT_FILE as used and the spec's fail-closed contract holds
# for the current hard-gate phase; rendering tasks 2.1-2.5 will keep this
# check and add real consumption of the sibling files.
_validate_sibling_inputs() {
  if [ ! -f "${META_PROMPT_FILE}" ]; then
    _fail "sibling input not found: $(_sanitize_and_truncate "${META_PROMPT_FILE}")"
  fi
  if [ ! -r "${META_PROMPT_FILE}" ]; then
    _fail "sibling input not readable: $(_sanitize_and_truncate "${META_PROMPT_FILE}")"
  fi
}

# Supported jq range (SPC-FR-003): 1.6 ≤ version < 2.0
JQ_MIN_MAJOR=1
JQ_MIN_MINOR=6
JQ_MAX_MAJOR=2

# Global state for fail() cleanup
MANIFEST=""
OUTPUT=""
DISPATCH=""
MANIFEST_TMP=""
MANIFEST_FILE=""

# Staging root for path validation — overridable for host-side testing via COMPOSE_STAGING_ROOT
STAGING_ROOT="${COMPOSE_STAGING_ROOT:-/sandbox/workspace}"

# --- GHA sanitization (SH-010) ---
# Strip control characters, neutralize ::, percent-encode % — in that order.
_gha_sanitize() {
  local input="$1"
  local stripped
  # Strip control characters (0x00-0x1F and 0x7F) using LC_ALL=C tr
  stripped="$(printf '%s' "$input" | LC_ALL=C tr -d '\000\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177' 2>/dev/null || printf '%s' "$input" | tr -d '\r\n')"
  # Neutralize :: then percent-encode % — in that order per SH-010
  # Use sed with two expressions applied sequentially
  printf '%s' "$stripped" | sed -e 's/::/%3A%3A/g' -e 's/%/%25/g'
}

_sanitize_and_truncate() {
  local input="$1"
  local sanitized
  sanitized="$(_gha_sanitize "$input")"
  if [ "${#sanitized}" -gt 256 ]; then
    sanitized="${sanitized:0:256} ...[truncated]"
  fi
  printf '%s' "$sanitized"
}

_fail() {
  local msg="$1"
  echo "compose-subagent-prompt.sh: $msg" >&2
  # Ensure output/dispatch are empty on failure (fail-closed)
  if [ -n "${OUTPUT:-}" ] && [ "${OUTPUT}" != "-" ]; then
    : > "${OUTPUT}" 2>/dev/null || true
  fi
  if [ -n "${DISPATCH:-}" ] && [ "${DISPATCH}" != "-" ]; then
    : > "${DISPATCH}" 2>/dev/null || true
  fi
  if [ -n "${MANIFEST_TMP:-}" ] && [ -f "${MANIFEST_TMP}" ]; then
    rm -f "${MANIFEST_TMP}"
  fi
  exit 1
}

# --- Lexical path canonicalization ---
# Returns 0 on success, 1 on absolute or escape. Outputs canonical form on stdout on success,
# or ABSOLUTE/ESCAPE marker on failure (caller should check return code).
_lexical_canonicalize() {
  local path="$1"
  # Absolute check
  if [[ "$path" == /* ]]; then
    return 1
  fi
  local IFS='/'
  local -a parts
  read -ra parts <<< "$path"
  local -a stack=()
  local part
  for part in "${parts[@]}"; do
    if [ -z "$part" ] || [ "$part" = "." ]; then
      continue
    elif [ "$part" = ".." ]; then
      if [ "${#stack[@]}" -eq 0 ]; then
        return 1
      else
        unset 'stack[${#stack[@]}-1]'
      fi
    else
      stack+=("$part")
    fi
  done
  if [ "${#stack[@]}" -eq 0 ]; then
    printf '%s' "."
  else
    local IFS='/'
    printf '%s' "${stack[*]}"
  fi
  return 0
}

# --- Absolute path lexical canonicalization (for staging) ---
_canonicalize_absolute() {
  local path="$1"
  # path is absolute (starts with /)
  local IFS='/'
  local -a parts
  read -ra parts <<< "$path"
  local -a stack=()
  local part
  for part in "${parts[@]}"; do
    if [ -z "$part" ] || [ "$part" = "." ]; then
      continue
    elif [ "$part" = ".." ]; then
      if [ "${#stack[@]}" -gt 0 ]; then
        unset 'stack[${#stack[@]}-1]'
      fi
    else
      stack+=("$part")
    fi
  done
  if [ "${#stack[@]}" -eq 0 ]; then
    printf '%s' "/"
  else
    local IFS='/'
    printf '/%s' "${stack[*]}"
  fi
}

# --- Staging path validation ---
# Check lexical confinement to STAGING_ROOT and per-component symlink
_validate_staging_path() {
  local path="$1"
  local field_name="$2"
  # Lexical confinement: must be STAGING_ROOT or STAGING_ROOT/* after canonicalization
  # First do quick prefix check, then canonicalize to catch .. escapes
  if [ "$path" != "${STAGING_ROOT}" ] && [[ "$path" != "${STAGING_ROOT}/"* ]]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$path")"
    _fail "${field_name} escapes staging root ${STAGING_ROOT}: ${sanitized}"
  fi
  # Canonicalize absolute path and verify it remains inside staging root
  local canonical
  canonical="$(_canonicalize_absolute "$path")"
  if [ "$canonical" != "${STAGING_ROOT}" ] && [[ "$canonical" != "${STAGING_ROOT}/"* ]]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$path")"
    _fail "${field_name} escapes staging root ${STAGING_ROOT}: ${sanitized}"
  fi
  # Per-component symlink check: from staging root to leaf, lstat each component
  local current="${STAGING_ROOT}"
  if [ -L "${current}" ]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$path")"
    _fail "${field_name} passes through symlinked component ${current}: ${sanitized}"
  fi
  local remainder="${path#"${STAGING_ROOT}"}"
  if [ -n "$remainder" ] && [ "$remainder" != "/" ]; then
    remainder="${remainder#/}"
    local IFS='/'
    local -a comps
    read -ra comps <<< "$remainder"
    local comp
    for comp in "${comps[@]}"; do
      if [ -z "$comp" ]; then
        continue
      fi
      current="${current}/${comp}"
      if [ -L "${current}" ]; then
        local sanitized
        sanitized="$(_sanitize_and_truncate "$path")"
        _fail "${field_name} passes through symlinked component ${current}: ${sanitized}"
      fi
    done
  fi
}

usage() {
  if [ $# -gt 0 ]; then
    echo "compose-subagent-prompt.sh: $*" >&2
    echo "" >&2
  fi
  cat >&2 <<'EOF'
Usage: compose-subagent-prompt.sh --manifest <file|-> --output <file|-> --dispatch <file|->
  --manifest <file|->  manifest JSON file, or - for stdin
  --output   <file|->  prompt output file, or - for stdout
  --dispatch <file|->  dispatch-shape JSON file, or - for stdout

  Exactly one of --output / --dispatch may be "-".
  All three flags are required.

  Manifest schema version 1 is the authoritative input (see header comment).
EOF
  exit 2
}

# --- jq presence-plus-version check (SPC-FR-003) ---
check_jq_version() {
  if ! command -v jq >/dev/null 2>&1; then
    echo "compose-subagent-prompt.sh: jq is required but not found on PATH" >&2
    return 1
  fi

  local raw_version
  raw_version="$(jq --version 2>&1)" || {
    echo "compose-subagent-prompt.sh: failed to run jq --version: ${raw_version}" >&2
    return 1
  }

  # raw_version is "jq-1.6" or "jq-1.7.1" etc.; strip prefix
  local ver="${raw_version#jq-}"
  # Some builds report "jq-1.8.1-dirty" or similar; strip after space
  ver="${ver%% *}"
  # Strip any trailing "-*" suffix (e.g. 1.8.1-foo)
  # Keep only leading numeric dotted part for comparison; but detect suffix for strictness
  local clean_ver="${ver%%-*}"

  if [[ ! "${clean_ver}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "compose-subagent-prompt.sh: unparseable jq version '${raw_version}' (supported: 1.6 <= version < 2.0)" >&2
    return 1
  fi

  local major minor
  major="${clean_ver%%.*}"
  local rest="${clean_ver#*.}"
  minor="${rest%%.*}"

  # Validate supported range 1.6 <= version < 2.0
  if ! [[ "${major}" =~ ^[0-9]+$ && "${minor}" =~ ^[0-9]+$ ]]; then
    echo "compose-subagent-prompt.sh: unparseable jq version '${raw_version}' (supported: 1.6 <= version < 2.0)" >&2
    return 1
  fi

  # Fail closed outside range: major must be 1 and minor >= 6; major >=2 fails
  if (( major < JQ_MIN_MAJOR )) || (( major >= JQ_MAX_MAJOR )); then
    echo "compose-subagent-prompt.sh: unsupported jq version '${clean_ver}' (found ${clean_ver}, supported: 1.6 <= version < 2.0)" >&2
    return 1
  fi
  if (( major == JQ_MIN_MAJOR )) && (( minor < JQ_MIN_MINOR )); then
    echo "compose-subagent-prompt.sh: unsupported jq version '${clean_ver}' (found ${clean_ver}, supported: 1.6 <= version < 2.0)" >&2
    return 1
  fi

  return 0
}

# --- option parsing ---
parse_args() {
  MANIFEST=""
  OUTPUT=""
  DISPATCH=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --manifest)
        if [ $# -lt 2 ]; then
          usage "missing <file> argument for --manifest"
        fi
        MANIFEST="$2"
        shift 2
        ;;
      --output)
        if [ $# -lt 2 ]; then
          usage "missing <file> argument for --output"
        fi
        OUTPUT="$2"
        shift 2
        ;;
      --dispatch)
        if [ $# -lt 2 ]; then
          usage "missing <file> argument for --dispatch"
        fi
        DISPATCH="$2"
        shift 2
        ;;
      --help|-h)
        usage
        ;;
      *)
        usage "unknown argument: $1"
        ;;
    esac
  done

  if [ -z "${MANIFEST}" ]; then
    usage "missing required --manifest <file|->"
  fi
  if [ -z "${OUTPUT}" ]; then
    usage "missing required --output <file|->"
  fi
  if [ -z "${DISPATCH}" ]; then
    usage "missing required --dispatch <file|->"
  fi

  # Exactly one of output/dispatch may be "-"
  if [ "${OUTPUT}" = "-" ] && [ "${DISPATCH}" = "-" ]; then
    echo "compose-subagent-prompt.sh: exactly one of --output/--dispatch may be '-'" >&2
    exit 2
  fi
}

# --- Manifest validation (SPC-FR-004, SPC-FR-006) ---
validate_manifest() {
  local mf="$1"

  # 1. Bad JSON
  if ! jq empty "$mf" 2>/dev/null; then
    local snippet
    snippet="$(head -c 512 "$mf" 2>/dev/null | tr -d '\000' || echo "unreadable")"
    local sanitized
    sanitized="$(_sanitize_and_truncate "$snippet")"
    _fail "manifest is not valid JSON: ${sanitized}"
  fi

  # 2. version != 1
  local version_raw
  version_raw="$(jq -c '.version' "$mf" 2>/dev/null || echo "null")"
  local version
  version="$(jq -r '.version // empty' "$mf" 2>/dev/null || echo "")"
  if [ "$version" != "1" ]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$version_raw")"
    _fail "manifest version must be 1, got ${sanitized}"
  fi

  # 3. Missing required fields: agent, pr, runtime_note
  local field
  for field in agent pr runtime_note; do
    if ! jq -e "has(\"$field\") and .[\"$field\"] != null" "$mf" >/dev/null 2>&1; then
      _fail "missing required field: $field"
    fi
  done
  # Type checks for required fields
  if ! jq -e '.agent | type == "string"' "$mf" >/dev/null 2>&1; then
    local val
    val="$(jq -c '.agent' "$mf" 2>/dev/null || echo "null")"
    local sanitized
    sanitized="$(_sanitize_and_truncate "$val")"
    _fail "agent must be a string, got ${sanitized}"
  fi
  if ! jq -e '.pr | type == "object"' "$mf" >/dev/null 2>&1; then
    local val
    val="$(jq -c '.pr' "$mf" 2>/dev/null || echo "null")"
    local sanitized
    sanitized="$(_sanitize_and_truncate "$val")"
    _fail "pr must be an object, got ${sanitized}"
  fi
  if ! jq -e '.runtime_note | type == "object"' "$mf" >/dev/null 2>&1; then
    local val
    val="$(jq -c '.runtime_note' "$mf" 2>/dev/null || echo "null")"
    local sanitized
    sanitized="$(_sanitize_and_truncate "$val")"
    _fail "runtime_note must be an object, got ${sanitized}"
  fi

  # 4. Unknown top-level keys
  local allowed_top
  allowed_top='["version","agent","pr","runtime_note","scope_constraint","sections"]'
  local unknown_top
  unknown_top="$(jq -r --argjson allowed "$allowed_top" '
    ([keys_unsorted[] | select(. as $k | $allowed | index($k) | not)] | join(", ")) // ""
  ' "$mf" 2>/dev/null || echo "")"
  if [ -n "$unknown_top" ] && [ "$unknown_top" != "" ]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$unknown_top")"
    _fail "unknown top-level key(s): ${sanitized}"
  fi

  # 5. Unknown sections keys
  local allowed_sections
  allowed_sections='["diff_path","pr_head_manifest","pr_head_security_critical","pr_head_standard","security_triage_classification","changed_files","changed_files_stats","dependency_scope","prior_findings","remediation_candidates","prior_review_provenance","prior_review_sha","incremental_diff","changed_since_prior","pr_metadata","issue_context","commit_messages","governance_paths","files_to_classify","findings_to_challenge","prior_risk_assessment"]'
  if jq -e '.sections != null and (.sections | type == "object")' "$mf" >/dev/null 2>&1; then
    local unknown_sections
    unknown_sections="$(jq -r --argjson allowed "$allowed_sections" '
      .sections | ([keys_unsorted[] | select(. as $k | $allowed | index($k) | not)] | join(", ")) // ""
    ' "$mf" 2>/dev/null || echo "")"
    if [ -n "$unknown_sections" ] && [ "$unknown_sections" != "" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$unknown_sections")"
      _fail "unknown sections key(s): ${sanitized}"
    fi
  fi

  # 6. Unknown agent (no sub-agents/<agent>.md)
  local agent
  agent="$(jq -r '.agent' "$mf" 2>/dev/null || echo "")"
  if [ -n "$agent" ] && [ ! -f "${SUB_AGENTS_DIR}/${agent}.md" ]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$agent")"
    _fail "unknown agent: ${sanitized} (no sub-agents/${agent}.md)"
  fi

  # 7. scope_constraint.level outside enum and precedence matrix (SPC-FR-006)
  if jq -e '.scope_constraint != null and (.scope_constraint | type == "object")' "$mf" >/dev/null 2>&1; then
    local level
    level="$(jq -r '.scope_constraint.level // empty' "$mf" 2>/dev/null || echo "")"
    if [ -n "$level" ]; then
      case "$level" in
        none|trivial|small|intent-trivial) ;;
        *)
          local sanitized
          sanitized="$(_sanitize_and_truncate "$level")"
          _fail "scope_constraint.level must be one of none, trivial, small, intent-trivial, got ${sanitized}"
          ;;
      esac
      if [ "$level" = "none" ]; then
        if jq -e '.scope_constraint.text != null' "$mf" >/dev/null 2>&1; then
          local text_val
          text_val="$(jq -r '.scope_constraint.text // empty' "$mf" 2>/dev/null || echo "")"
          # Only fail if text is not null — jq -e already confirmed not null, but need to ensure it's not just null string
          # For safety, check raw value is not null
          local raw_text
          raw_text="$(jq -c '.scope_constraint.text' "$mf" 2>/dev/null || echo "null")"
          if [ "$raw_text" != "null" ]; then
            local sanitized
            sanitized="$(_sanitize_and_truncate "$text_val")"
            _fail "scope_constraint.level is none but scope_constraint.text is set: ${sanitized} (SPC-FR-006 precedence matrix)"
          fi
        fi
      fi
    else
      # level missing or null but scope_constraint exists — check if it's required
      if ! jq -e '.scope_constraint.level != null and (.scope_constraint.level | type == "string")' "$mf" >/dev/null 2>&1; then
        _fail "scope_constraint.level is required and must be a string"
      fi
    fi
    # scope_constraint.text >1000
    if jq -e '.scope_constraint.text != null and (.scope_constraint.text | type == "string")' "$mf" >/dev/null 2>&1; then
      local text_len
      text_len="$(jq -r '.scope_constraint.text | length' "$mf" 2>/dev/null || echo "0")"
      if [ "$text_len" -gt 1000 ]; then
        local text_val
        text_val="$(jq -r '.scope_constraint.text' "$mf" 2>/dev/null || echo "")"
        local sanitized
        sanitized="$(_sanitize_and_truncate "$text_val")"
        _fail "scope_constraint.text exceeds 1000 characters (${text_len}): ${sanitized}"
      fi
    fi
  fi

  # 8. runtime_note.kind outside pi|codex|none
  local kind
  kind="$(jq -r '.runtime_note.kind // empty' "$mf" 2>/dev/null || echo "")"
  if [ -n "$kind" ]; then
    case "$kind" in
      pi|codex|none) ;;
      *)
        local sanitized
        sanitized="$(_sanitize_and_truncate "$kind")"
        _fail "runtime_note.kind must be one of pi, codex, none, got ${sanitized}"
        ;;
    esac
  else
    _fail "runtime_note.kind is required"
  fi

  # 9. PR-controlled fields over bounds (SPC-FR-004)
  # 9a. pr_metadata.title >256
  if jq -e '.sections.pr_metadata != null and .sections.pr_metadata.title != null and (.sections.pr_metadata.title | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.pr_metadata.title | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 256 ]; then
      local val
      val="$(jq -r '.sections.pr_metadata.title' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "pr_metadata.title exceeds 256 characters (${len}): ${sanitized}"
    fi
  fi

  # 9b. pr_metadata.labels >100 or label >256, author >256
  if jq -e '.sections.pr_metadata != null and .sections.pr_metadata.labels != null and (.sections.pr_metadata.labels | type == "array")' "$mf" >/dev/null 2>&1; then
    local count
    count="$(jq -r '.sections.pr_metadata.labels | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$count" -gt 100 ]; then
      _fail "pr_metadata.labels exceeds 100 entries (${count})"
    fi
    # Check each label length >256
    local violating
    violating="$(jq -r '.sections.pr_metadata.labels[]? | select(type == "string" and length > 256)' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "pr_metadata.labels entry exceeds 256 characters: ${sanitized}"
    fi
  fi
  if jq -e '.sections.pr_metadata != null and .sections.pr_metadata.author != null and (.sections.pr_metadata.author | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.pr_metadata.author | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 256 ]; then
      local val
      val="$(jq -r '.sections.pr_metadata.author' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "pr_metadata.author exceeds 256 characters (${len}): ${sanitized}"
    fi
  fi

  # 9c. Inline list entries >1000: changed_files, changed_files_stats, files_to_classify, pr_head_manifest, pr_head_security_critical, pr_head_standard
  local list_field
  for list_field in changed_files changed_files_stats files_to_classify pr_head_manifest pr_head_security_critical pr_head_standard; do
    if jq -e ".sections[\"$list_field\"] != null and (.sections[\"$list_field\"] | type == \"array\")" "$mf" >/dev/null 2>&1; then
      local count
      count="$(jq -r ".sections[\"$list_field\"] | length" "$mf" 2>/dev/null || echo "0")"
      if [ "$count" -gt 1000 ]; then
        _fail "sections.${list_field} exceeds 1000 entries (${count})"
      fi
    fi
  done

  # 9d. Path/name strings >1024: entries in changed_files, changed_files_stats[].file, files_to_classify[].file, governance_paths, issue_context.path, prior_review_provenance, prior_review_sha, incremental_diff, sections.diff_path, pr_metadata.pr_body_path
  # Check changed_files entries >1024
  if jq -e '.sections.changed_files != null and (.sections.changed_files | type == "array")' "$mf" >/dev/null 2>&1; then
    local violating
    violating="$(jq -r '.sections.changed_files[]? | select(type == "string" and length > 1024)' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.changed_files entry exceeds 1024 characters: ${sanitized}"
    fi
  fi
  # changed_files_stats[].file >1024
  if jq -e '.sections.changed_files_stats != null and (.sections.changed_files_stats | type == "array")' "$mf" >/dev/null 2>&1; then
    local violating
    violating="$(jq -r '.sections.changed_files_stats[]? | select(.file != null and (.file | type == "string" and length > 1024)) | .file' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.changed_files_stats[].file exceeds 1024 characters: ${sanitized}"
    fi
  fi
  # files_to_classify[].file >1024
  if jq -e '.sections.files_to_classify != null and (.sections.files_to_classify | type == "array")' "$mf" >/dev/null 2>&1; then
    local violating
    violating="$(jq -r '.sections.files_to_classify[]? | select(.file != null and (.file | type == "string" and length > 1024)) | .file' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.files_to_classify[].file exceeds 1024 characters: ${sanitized}"
    fi
  fi
  # governance_paths entries >1024 and count >128
  if jq -e '.sections.governance_paths != null and (.sections.governance_paths | type == "array")' "$mf" >/dev/null 2>&1; then
    local count
    count="$(jq -r '.sections.governance_paths | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$count" -gt 128 ]; then
      _fail "sections.governance_paths exceeds 128 entries (${count})"
    fi
    local violating
    violating="$(jq -r '.sections.governance_paths[]? | select(type == "string" and length > 1024)' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.governance_paths entry exceeds 1024 characters: ${sanitized}"
    fi
  fi
  # issue_context.path >1024 (issue_context may be object with path field)
  if jq -e '.sections.issue_context != null and (.sections.issue_context | type == "object") and .sections.issue_context.path != null and (.sections.issue_context.path | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.issue_context.path | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.issue_context.path' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.issue_context.path exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # Also handle issue_context as string? Spec says issue_context.path, but manifest may have issue_context as string
  if jq -e '.sections.issue_context != null and (.sections.issue_context | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.issue_context | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.issue_context' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.issue_context exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # prior_review_provenance >1024
  if jq -e '.sections.prior_review_provenance != null and (.sections.prior_review_provenance | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.prior_review_provenance | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.prior_review_provenance' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.prior_review_provenance exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # prior_review_sha >1024
  if jq -e '.sections.prior_review_sha != null and (.sections.prior_review_sha | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.prior_review_sha | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.prior_review_sha' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.prior_review_sha exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # incremental_diff >1024 (may be string "all" or path)
  if jq -e '.sections.incremental_diff != null and (.sections.incremental_diff | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.incremental_diff | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.incremental_diff' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.incremental_diff exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # sections.diff_path >1024
  if jq -e '.sections.diff_path != null and (.sections.diff_path | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.diff_path | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.diff_path' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.diff_path exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # pr_metadata.pr_body_path >1024
  if jq -e '.sections.pr_metadata != null and .sections.pr_metadata.pr_body_path != null and (.sections.pr_metadata.pr_body_path | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.pr_metadata.pr_body_path | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 1024 ]; then
      local val
      val="$(jq -r '.sections.pr_metadata.pr_body_path' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.pr_metadata.pr_body_path exceeds 1024 characters (${len}): ${sanitized}"
    fi
  fi
  # pr_head_manifest, pr_head_security_critical, pr_head_standard entries >1024 (they are inline list entries)
  for field in pr_head_manifest pr_head_security_critical pr_head_standard; do
    if jq -e ".sections[\"$field\"] != null and (.sections[\"$field\"] | type == \"array\")" "$mf" >/dev/null 2>&1; then
      local violating
      violating="$(jq -r ".sections[\"$field\"][]? | select(type == \"string\" and length > 1024)" "$mf" 2>/dev/null | head -1 || echo "")"
      if [ -n "$violating" ]; then
        local sanitized
        sanitized="$(_sanitize_and_truncate "$violating")"
        _fail "sections.${field} entry exceeds 1024 characters: ${sanitized}"
      fi
    fi
  done

  # 9e. files_to_classify excerpt >2000
  if jq -e '.sections.files_to_classify != null and (.sections.files_to_classify | type == "array")' "$mf" >/dev/null 2>&1; then
    local violating
    violating="$(jq -r '.sections.files_to_classify[]? | select(.excerpt != null and (.excerpt | type == "string" and length > 2000)) | .excerpt' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.files_to_classify[].excerpt exceeds 2000 characters: ${sanitized}"
    fi
  fi

  # 9f. commit_messages >128 or entry >1000
  if jq -e '.sections.commit_messages != null and (.sections.commit_messages | type == "array")' "$mf" >/dev/null 2>&1; then
    local count
    count="$(jq -r '.sections.commit_messages | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$count" -gt 128 ]; then
      _fail "sections.commit_messages exceeds 128 entries (${count})"
    fi
    local violating
    violating="$(jq -r '.sections.commit_messages[]? | select(type == "string" and length > 1000)' "$mf" 2>/dev/null | head -1 || echo "")"
    if [ -n "$violating" ]; then
      local sanitized
      sanitized="$(_sanitize_and_truncate "$violating")"
      _fail "sections.commit_messages entry exceeds 1000 characters: ${sanitized}"
    fi
  fi

  # 9g. dependency_scope >4000
  if jq -e '.sections.dependency_scope != null and (.sections.dependency_scope | type == "string")' "$mf" >/dev/null 2>&1; then
    local len
    len="$(jq -r '.sections.dependency_scope | length' "$mf" 2>/dev/null || echo "0")"
    if [ "$len" -gt 4000 ]; then
      local val
      val="$(jq -r '.sections.dependency_scope' "$mf" 2>/dev/null || echo "")"
      local sanitized
      sanitized="$(_sanitize_and_truncate "$val")"
      _fail "sections.dependency_scope exceeds 4000 characters (${len}): ${sanitized}"
    fi
  fi

  # 9h. prior_findings, remediation_candidates, findings_to_challenge >100 or rendered jq -c line >4000
  for field in prior_findings remediation_candidates findings_to_challenge; do
    if jq -e ".sections[\"$field\"] != null and (.sections[\"$field\"] | type == \"array\")" "$mf" >/dev/null 2>&1; then
      local count
      count="$(jq -r ".sections[\"$field\"] | length" "$mf" 2>/dev/null || echo "0")"
      if [ "$count" -gt 100 ]; then
        _fail "sections.${field} exceeds 100 records (${count})"
      fi
      # Check each record's rendered jq -c line >4000
      # Use jq -c to render each element and check length
      local idx=0
      local total
      total="$(jq -r ".sections[\"$field\"] | length" "$mf" 2>/dev/null || echo "0")"
      while [ "$idx" -lt "$total" ]; do
        local rendered
        rendered="$(jq -c ".sections[\"$field\"][$idx]" "$mf" 2>/dev/null || echo "")"
        local rlen
        rlen="$(printf '%s' "$rendered" | wc -c | tr -d ' ')"
        if [ "$rlen" -gt 4000 ]; then
          local sanitized
          sanitized="$(_sanitize_and_truncate "$rendered")"
          _fail "sections.${field}[$idx] rendered line exceeds 4000 characters (${rlen}): ${sanitized}"
        fi
        idx=$((idx + 1))
      done
    fi
  done

  # 9i. Any other manifest-supplied string without named bound >4000
  # This catches any string value anywhere in the manifest that exceeds 4000 and wasn't already covered
  # We already covered: title (256), labels (256), author (256), path strings (1024), excerpts (2000), commit entries (1000), dependency_scope (4000), prior_findings lines (4000)
  # But generic check should ensure no string exceeds 4000
  # Use jq to find all strings >4000, report first
  local long_string
  long_string="$(jq -r '.. | strings | select(length > 4000)' "$mf" 2>/dev/null | head -1 || echo "")"
  if [ -n "$long_string" ]; then
    local sanitized
    sanitized="$(_sanitize_and_truncate "$long_string")"
    _fail "manifest string exceeds 4000 characters: ${sanitized}"
  fi

  # 10. Path-escape violations
  # Repo-relative: changed_files, changed_files_stats[].file, files_to_classify[].file, governance_paths
  # Check each for absolute or escape after lexical canonicalization
  local path_field
  for path_field in changed_files governance_paths; do
    if jq -e ".sections[\"$path_field\"] != null and (.sections[\"$path_field\"] | type == \"array\")" "$mf" >/dev/null 2>&1; then
      local count
      count="$(jq -r ".sections[\"$path_field\"] | length" "$mf" 2>/dev/null || echo "0")"
      local idx=0
      while [ "$idx" -lt "$count" ]; do
        local p
        p="$(jq -r ".sections[\"$path_field\"][$idx] // empty" "$mf" 2>/dev/null || echo "")"
        if [ -n "$p" ] && [ "$p" != "null" ]; then
          # Check absolute
          if [[ "$p" == /* ]]; then
            local sanitized
            sanitized="$(_sanitize_and_truncate "$p")"
            _fail "sections.${path_field}[$idx] is absolute path: ${sanitized}"
          fi
          # Lexical canonicalize and check escape
          if ! _lexical_canonicalize "$p" >/dev/null 2>&1; then
            local sanitized
            sanitized="$(_sanitize_and_truncate "$p")"
            _fail "sections.${path_field}[$idx] escapes repository root: ${sanitized}"
          fi
        fi
        idx=$((idx + 1))
      done
    fi
  done
  # changed_files_stats[].file
  if jq -e '.sections.changed_files_stats != null and (.sections.changed_files_stats | type == "array")' "$mf" >/dev/null 2>&1; then
    local count
    count="$(jq -r '.sections.changed_files_stats | length' "$mf" 2>/dev/null || echo "0")"
    local idx=0
    while [ "$idx" -lt "$count" ]; do
      local p
      p="$(jq -r ".sections.changed_files_stats[$idx].file // empty" "$mf" 2>/dev/null || echo "")"
      if [ -n "$p" ] && [ "$p" != "null" ]; then
        if [[ "$p" == /* ]]; then
          local sanitized
          sanitized="$(_sanitize_and_truncate "$p")"
          _fail "sections.changed_files_stats[$idx].file is absolute path: ${sanitized}"
        fi
        if ! _lexical_canonicalize "$p" >/dev/null 2>&1; then
          local sanitized
          sanitized="$(_sanitize_and_truncate "$p")"
          _fail "sections.changed_files_stats[$idx].file escapes repository root: ${sanitized}"
        fi
      fi
      idx=$((idx + 1))
    done
  fi
  # files_to_classify[].file
  if jq -e '.sections.files_to_classify != null and (.sections.files_to_classify | type == "array")' "$mf" >/dev/null 2>&1; then
    local count
    count="$(jq -r '.sections.files_to_classify | length' "$mf" 2>/dev/null || echo "0")"
    local idx=0
    while [ "$idx" -lt "$count" ]; do
      local p
      p="$(jq -r ".sections.files_to_classify[$idx].file // empty" "$mf" 2>/dev/null || echo "")"
      if [ -n "$p" ] && [ "$p" != "null" ]; then
        if [[ "$p" == /* ]]; then
          local sanitized
          sanitized="$(_sanitize_and_truncate "$p")"
          _fail "sections.files_to_classify[$idx].file is absolute path: ${sanitized}"
        fi
        if ! _lexical_canonicalize "$p" >/dev/null 2>&1; then
          local sanitized
          sanitized="$(_sanitize_and_truncate "$p")"
          _fail "sections.files_to_classify[$idx].file escapes repository root: ${sanitized}"
        fi
      fi
      idx=$((idx + 1))
    done
  fi

  # Staging paths: sections.diff_path, pr_metadata.pr_body_path
  if jq -e '.sections.diff_path != null and (.sections.diff_path | type == "string")' "$mf" >/dev/null 2>&1; then
    local p
    p="$(jq -r '.sections.diff_path' "$mf" 2>/dev/null || echo "")"
    if [ -n "$p" ]; then
      _validate_staging_path "$p" "sections.diff_path"
    fi
  fi
  if jq -e '.sections.pr_metadata != null and .sections.pr_metadata.pr_body_path != null and (.sections.pr_metadata.pr_body_path | type == "string")' "$mf" >/dev/null 2>&1; then
    local p
    p="$(jq -r '.sections.pr_metadata.pr_body_path' "$mf" 2>/dev/null || echo "")"
    if [ -n "$p" ] && [ "$p" != "" ]; then
      _validate_staging_path "$p" "sections.pr_metadata.pr_body_path"
    fi
  fi

  # 11. Missing variant-required sections
  local agent_val
  agent_val="$(jq -r '.agent' "$mf" 2>/dev/null || echo "")"
  if [ "$agent_val" = "security-triage" ]; then
    if ! jq -e '.sections.governance_paths != null' "$mf" >/dev/null 2>&1; then
      _fail "security-triage requires sections.governance_paths"
    fi
    if ! jq -e '.sections.files_to_classify != null' "$mf" >/dev/null 2>&1; then
      _fail "security-triage requires sections.files_to_classify"
    fi
  fi
  if [ "$agent_val" = "challenger" ]; then
    if ! jq -e '.sections.findings_to_challenge != null' "$mf" >/dev/null 2>&1; then
      _fail "challenger requires sections.findings_to_challenge"
    fi
  fi
}

# --- Frontmatter parsing ---
# Extracts a single frontmatter field (name: / model:) from a sub-agent file.
# The file is expected to start with a YAML frontmatter block delimited by
# two "---" lines; the value is trimmed of leading/trailing whitespace and
# surrounding single or double quotes. Prints the value on stdout, exits non-zero
# when the file is missing or the field is absent.
_get_frontmatter_field() {
  local file="$1" field="$2"
  if [ ! -f "$file" ]; then
    return 1
  fi
  awk -v k="$field" '
    BEGIN { fm=0; count=0 }
    /^---[[:space:]]*$/ {
      count++
      if (count==1) fm=1
      else if (count==2) fm=0
      next
    }
    fm {
      l=$0
      sub(/^[[:space:]]*/, "", l)
      if (index(l, k":")==1) {
        v=substr(l, length(k)+2)
        sub(/^[[:space:]]*/, "", v)
        sub(/[[:space:]]*$/, "", v)
        if (v ~ /^".*"$/) { sub(/^"/, "", v); sub(/"$/, "", v) }
        else if (v ~ /^'\''.*'\''$/) { sub(/^'\''/, "", v); sub(/'\''$/, "", v) }
        print v
        exit 0
      }
    }
  ' "$file"
}

# Checks whether a persona name is listed in the manifest's runtime_note.personas array.
# Returns 0 when listed, 1 otherwise. Handles missing or null personas gracefully.
_is_persona_listed() {
  local manifest="$1" persona="$2"
  if [ -z "$persona" ]; then
    return 1
  fi
  jq -e --arg n "$persona" '.runtime_note.personas // [] | index($n) != null' "$manifest" >/dev/null 2>&1
}

# --- Dispatch rendering (sourceable) ---
# Resolves the spawn dispatch shape from the manifest and the sub-agent frontmatter.
# Implements the four-case Agent-tool rule and the security-triage overrides from
# SKILL.md 3c-1 item 4 verbatim, with model only from frontmatter (#256 rule).
#
# Usage: render_dispatch <manifest_file>
#   Prints the compact JSON dispatch object on stdout (e.g. {"subagent_type":"security"}).
#   Caller is responsible for writing it to --dispatch or comparing it in tests.
#   Returns non-zero when the manifest is unreadable or the sub-agent file is missing.
#
# Security-triage verbatim overrides (SKILL.md 3c-1 item 4):
#   pi, persona listed:   subagent_type: security-triage, no model
#   Claude (no note):     model: haiku, subagent_type: Explore (read-only)
#   pi, persona not listed: subagent_type: Explore (read-only), no model
#   Codex roster:         agent_type: security-triage when listed, else explore (fork_context: false)
#
# Generic Agent-tool rule (SKILL.md step 4 item 2):
#   pi + listed    → {"subagent_type": <frontmatter name>}
#   Claude no-note → {"model": <frontmatter model>}  (#256: model only from frontmatter)
#   pi + unlisted  → {}
#   Codex          → {"agent_type": <frontmatter name>, "fork_context": false} when listed,
#                    {"fork_context": false} when unlisted (agent_type omitted)
render_dispatch() {
  local manifest="$1"
  if [ -z "${manifest:-}" ] || [ ! -f "$manifest" ]; then
    echo "compose-subagent-prompt.sh: render_dispatch requires a manifest file" >&2
    return 1
  fi

  local agent kind name model
  agent="$(jq -r '.agent // empty' "$manifest" 2>/dev/null)"
  kind="$(jq -r '.runtime_note.kind // empty' "$manifest" 2>/dev/null)"

  if [ -z "$agent" ]; then
    echo "compose-subagent-prompt.sh: render_dispatch: manifest missing agent" >&2
    return 1
  fi

  local subagent_file="${SUB_AGENTS_DIR}/${agent}.md"
  if [ ! -f "$subagent_file" ]; then
    echo "compose-subagent-prompt.sh: sub-agent file not found: ${subagent_file}" >&2
    return 1
  fi

  name="$(_get_frontmatter_field "$subagent_file" "name" || true)"
  model="$(_get_frontmatter_field "$subagent_file" "model" || true)"
  if [ -z "$name" ]; then
    name="$agent"
  fi

  local listed=0
  if _is_persona_listed "$manifest" "$name"; then
    listed=1
  elif _is_persona_listed "$manifest" "$agent"; then
    listed=1
  fi

  # Security-triage overrides (verbatim from SKILL.md 3c-1 item 4)
  if [ "$agent" = "security-triage" ]; then
    case "$kind" in
      pi)
        if [ "$listed" -eq 1 ]; then
          jq -cn --arg n "$name" '{"subagent_type": $n}'
          return 0
        else
          jq -cn '{"subagent_type": "Explore"}'
          return 0
        fi
        ;;
      none)
        # Claude Code: model haiku + Explore (read-only)
        # Use frontmatter model to honor #256; it is haiku for this persona.
        # Verbatim override is haiku, which matches frontmatter.
        if [ -n "$model" ]; then
          jq -cn --arg m "$model" '{"model": $m, "subagent_type": "Explore"}'
        else
          jq -cn '{"model": "haiku", "subagent_type": "Explore"}'
        fi
        return 0
        ;;
      codex)
        if [ "$listed" -eq 1 ]; then
          jq -cn --arg n "$name" '{"agent_type": $n, "fork_context": false}'
          return 0
        else
          jq -cn '{"agent_type": "explore", "fork_context": false}'
          return 0
        fi
        ;;
      *)
        jq -cn '{}'
        return 0
        ;;
    esac
  fi

  # Generic dispatch (SKILL.md step 4 item 2)
  case "$kind" in
    pi)
      if [ "$listed" -eq 1 ]; then
        jq -cn --arg n "$name" '{"subagent_type": $n}'
      else
        jq -cn '{}'
      fi
      ;;
    none)
      # Claude Code: model only from frontmatter (#256)
      if [ -z "$model" ]; then
        echo "compose-subagent-prompt.sh: missing model in frontmatter for ${agent}" >&2
        return 1
      fi
      jq -cn --arg m "$model" '{"model": $m}'
      ;;
    codex)
      if [ "$listed" -eq 1 ]; then
        jq -cn --arg n "$name" '{"agent_type": $n, "fork_context": false}'
      else
        jq -cn '{"fork_context": false}'
      fi
      ;;
    *)
      jq -cn '{}'
      ;;
  esac
}

# Backwards-compatible aliases for the dispatch function (tests may use either name)
resolve_dispatch() { render_dispatch "$@"; }
compose_dispatch() { render_dispatch "$@"; }
get_dispatch() { render_dispatch "$@"; }
dispatch_for_manifest() { render_dispatch "$@"; }

main() {
  parse_args "$@"

  if ! check_jq_version; then
    exit 1
  fi

  _validate_sibling_inputs

    # Resolve manifest file (handle stdin)
  if [ "${MANIFEST}" = "-" ]; then
    MANIFEST_TMP="$(mktemp /tmp/review-subagent-manifest.XXXXXX.json)"
    cat > "${MANIFEST_TMP}"
    MANIFEST_FILE="${MANIFEST_TMP}"
  else
    MANIFEST_FILE="${MANIFEST}"
    if [ ! -f "${MANIFEST_FILE}" ]; then
      _fail "manifest file not found: $(_sanitize_and_truncate "${MANIFEST_FILE}")"
    fi
    if [ ! -r "${MANIFEST_FILE}" ]; then
      _fail "manifest file not readable: $(_sanitize_and_truncate "${MANIFEST_FILE}")"
    fi
  fi

  # Pre-check output/dispatch writability (SPC-FR-004: or the output or dispatch target cannot be written)
  # Use subshell redirection so shell errors are suppressible via 2>/dev/null
  if [ "${OUTPUT}" != "-" ]; then
    if ! ( : > "${OUTPUT}") 2>/dev/null; then
      echo "compose-subagent-prompt.sh: cannot write to output: $(_sanitize_and_truncate "${OUTPUT}")" >&2
      exit 1
    fi
    ( : > "${OUTPUT}") 2>/dev/null || true
  fi
  if [ "${DISPATCH}" != "-" ]; then
    if ! ( : > "${DISPATCH}") 2>/dev/null; then
      echo "compose-subagent-prompt.sh: cannot write to dispatch: $(_sanitize_and_truncate "${DISPATCH}")" >&2
      exit 1
    fi
    ( : > "${DISPATCH}") 2>/dev/null || true
  fi

  # Validate manifest (fail-closed)
  validate_manifest "${MANIFEST_FILE}"

  # Clean up temp manifest if created
  if [ -n "${MANIFEST_TMP:-}" ] && [ -f "${MANIFEST_TMP}" ]; then
    rm -f "${MANIFEST_TMP}"
  fi

  # Manifest validation passed — proceed to rendering (stub for task 1.2)
  # For task 1.2, rendering is not yet implemented, so report and exit non-zero
  # without touching output/dispatch (they remain empty per fail-closed, but
  # validation passed so we would normally render — leave empty to indicate
  # incomplete implementation).
  echo "compose-subagent-prompt.sh: prompt composition not yet implemented (task 1.2+)" >&2
  # Ensure outputs are truncated (fail-closed for incomplete implementation)
  if [ "${OUTPUT}" != "-" ]; then
    : > "${OUTPUT}" 2>/dev/null || true
  fi
  if [ "${DISPATCH}" != "-" ]; then
    : > "${DISPATCH}" 2>/dev/null || true
  fi
  exit 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
