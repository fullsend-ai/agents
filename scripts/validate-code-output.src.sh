#!/bin/bash
# bundle-sh: parse-whole-file
# validate-code-output.src.sh — Validate code/fix agent output: schema + pre-commit.
#
# Wraps validate-output-schema.sh's schema check with an additional pre-commit
# gate run against TARGET_REPO_DIR.  Used as the validation_loop.script for the
# code and fix harnesses so that a lint or type-check failure consumes a retry
# iteration (with feedback) instead of ending the run terminally in the
# post-script.
#
# The pre-commit check runs on the runner (not in the sandbox), so it has
# full network access and the repo's pre-commit tool dependencies are already
# installed by the pre-script.
#
# Required env vars:
#   FULLSEND_OUTPUT_SCHEMA — path to the JSON Schema file
#
# Optional env vars:
#   FULLSEND_OUTPUT_FILE   — filename to validate (default: agent-result.json)
#   TARGET_REPO_DIR        — path to the target repo (empty on sweep path)
#   TARGET_BRANCH          — branch the PR targets (for merge-base derivation)
#
# Category gating:
#   pre-commit-blocked — agent-fixable; consumes a retry iteration
#   signed-off-by      — NOT agent-fixable; soft-pass (post-script strips it)
#   secret-scan        — NOT agent-fixable; soft-pass (post-script handles terminally)
#   infra/transient    — NOT agent-fixable; soft-pass

set -euo pipefail

# shellcheck source=lib/gate-run.lib.sh
source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}lib/gate-run.lib.sh"
# shellcheck source=lib/clean-room.lib.sh
source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}lib/clean-room.lib.sh"
CLEAN_ROOM_DISCARD=1 CLEAN_ROOM_TOOLS="git jq python3" clean_room_enter "$@"

# shellcheck source=lib/post-failure-report.lib.sh
source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}lib/post-failure-report.lib.sh"
# shellcheck source=lib/gitleaks-install.lib.sh
source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}lib/gitleaks-install.lib.sh"
# shellcheck source=lib/precommit-gate.lib.sh
source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}lib/precommit-gate.lib.sh"

# ============================================================================
# Part 1: Schema validation (inline from validate-output-schema.sh)
# ============================================================================

: "${FULLSEND_OUTPUT_SCHEMA:?FULLSEND_OUTPUT_SCHEMA must be set}"

OUTPUT_DIR="output"
if [[ ! -d "${OUTPUT_DIR}" ]]; then
  echo "FAIL: output directory not found"
  exit 1
fi

_output_file="${FULLSEND_OUTPUT_FILE:-agent-result.json}"
_output_file="$(basename "${_output_file}")"
RESULT_FILE="${OUTPUT_DIR}/${_output_file}"
if [[ ! -f "${RESULT_FILE}" || -L "${RESULT_FILE}" ]]; then
  echo "FAIL: ${RESULT_FILE} not found"
  exit 1
fi
pin_file result "${RESULT_FILE}" || { echo "FAIL: cannot pin ${RESULT_FILE}"; exit 1; }
_schema_abs="${FULLSEND_OUTPUT_SCHEMA}"
[[ "${_schema_abs}" == /* ]] || _schema_abs="${PWD}/${_schema_abs}"
if [[ -L "${_schema_abs}" ]]; then
  if ! _schema_src="$(_cr_sibling_link_target "${_schema_abs}")"; then
    echo "FAIL: Cannot pin output schema '${FULLSEND_OUTPUT_SCHEMA}': it is a symlink that does not point to a regular file in the same directory"
    exit 1
  fi
  # shellcheck disable=SC2034 # read by pinned_path and pins_changed in clean-room.lib.sh
  _CR_SCHEMA_LINK="${_schema_abs}"
else
  # shellcheck disable=SC2034 # read by pinned_path and pins_changed in clean-room.lib.sh
  _CR_SCHEMA_LINK=""
  _schema_src="${_schema_abs}"
fi
{ [[ -f "${_schema_src}" && ! -L "${_schema_src}" ]] && pin_file schema "${_schema_src}"; } \
  || { echo "FAIL: cannot pin ${FULLSEND_OUTPUT_SCHEMA}"; exit 1; }
if [[ -n "${FULLSEND_DIR:-}" ]]; then
  pin_file fullsend-config "${FULLSEND_DIR}/config.yaml" || { echo "FAIL: cannot pin ${FULLSEND_DIR}/config.yaml"; exit 1; }
  pin_file fullsend-config-base "${FULLSEND_DIR}/config.base.yaml" || { echo "FAIL: cannot pin ${FULLSEND_DIR}/config.base.yaml"; exit 1; }
fi
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  pin_file manifest "${RUNNER_TEMP}/fullsend-fix-finding-threads.json" || { echo "FAIL: cannot pin finding-thread manifest"; exit 1; }
fi

PINNED_RESULT="$(pinned_path result)"
PINNED_SCHEMA="$(pinned_path schema)"
echo "Validating: ${RESULT_FILE} against ${FULLSEND_OUTPUT_SCHEMA}"

if ! python3 -I -m json.tool "${PINNED_RESULT}" > /dev/null 2>&1; then
  echo "FAIL: ${RESULT_FILE} is not valid JSON"
  exit 1
fi

if ! python3 -I -c "import jsonschema; jsonschema.Draft202012Validator" 2>/dev/null; then
  echo "FAIL: python3 jsonschema package with Draft202012Validator is not installed (required by ADR 0022)"
  exit 1
fi

if ! python3 -I -c "
import json, sys
from jsonschema import Draft202012Validator, ValidationError

with open(sys.argv[1]) as f:
    instance = json.load(f)
with open(sys.argv[2]) as f:
    schema = json.load(f)
try:
    Draft202012Validator(schema).validate(instance)
    print('PASS: output validated against schema')
except ValidationError as e:
    print(f'FAIL: schema validation error: {e.message}')
    if e.path:
        print(f'  at: {\".\".join(str(p) for p in e.path)}')
    if 'properties' in e.schema:
        allowed = ', '.join(sorted(e.schema['properties'].keys()))
        print(f'  allowed properties: {allowed}')
    sys.exit(1)
" "${PINNED_RESULT}" "${PINNED_SCHEMA}"; then
  exit 1
fi

# ============================================================================
# Part 2: Pre-commit gate against TARGET_REPO_DIR
# ============================================================================

if [ -z "${TARGET_REPO_DIR:-}" ] || [ ! -d "${TARGET_REPO_DIR}" ]; then
  echo "TARGET_REPO_DIR empty or absent — skipping pre-commit gate (sweep path)"
  exit 0
fi

AGENT_TARGET="$(jq -r '.target_branch // empty' "${PINNED_RESULT}" 2>/dev/null || true)"
TARGET_BRANCH="${AGENT_TARGET:-${TARGET_BRANCH:-main}}"

clean_room_repo "${TARGET_REPO_DIR}"

# --- Derive changed files (merge-base fallback chain per post-code.src.sh) ---

MERGE_BASE="$(git merge-base "origin/${TARGET_BRANCH}" HEAD 2>/dev/null)" \
  || MERGE_BASE=""
if [ -n "${MERGE_BASE}" ]; then
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "${MERGE_BASE}..HEAD")"
  SCAN_RANGE="${MERGE_BASE}..HEAD"
else
  gha_echo warning "Could not determine merge-base — trying origin/${TARGET_BRANCH}..HEAD"
  CHANGED_FILES="$(git -c core.quotePath=false diff --name-only "origin/${TARGET_BRANCH}..HEAD" 2>/dev/null \
    || git -c core.quotePath=false diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
  SCAN_RANGE="HEAD~1..HEAD"
fi

if [ -z "${CHANGED_FILES}" ]; then
  echo "No changed files — skipping pre-commit gate"
  exit 0
fi

echo "Changed files for pre-commit gate:"
echo "${CHANGED_FILES}" | sed 's/^/  /'

# --- Check for Signed-off-by trailers ---
#
# Soft-pass, same bucket as secret-scan: the post-scripts strip the trailer,
# so failing here would burn an iteration for something already repaired.
# A rewrite here is impossible anyway — TARGET_REPO_DIR is an extracted copy
# and PRECOMMIT_GATE_AUTOFIX="false" forbids git writes.
echo "Checking for Signed-off-by trailers..."
if git log --format='%B' "${SCAN_RANGE}" | grep -q '^Signed-off-by:'; then
  gha_echo warning "Signed-off-by trailer present — deferring to post-script (strips it); not consuming an iteration"
fi

# --- Install pre-commit tool dependencies ---
_inst_rc=0
precommit_install_deps "${TARGET_BRANCH}" || _inst_rc=$?
if gate_tampered; then
  echo "FAIL: gate-tamper — ${GATE_TAMPER}"
  exit 1
fi
if [ "${_inst_rc}" -ne 0 ]; then
  gha_echo warning "Pre-commit tool installer failed (setup-error) — soft-pass; deferring to post-script"
  exit 0
fi

# --- Run pre-commit gate (check-only, no auto-fix) ---
# The validation loop feeds failures back to the agent via feedback_mode:
# append.  Auto-fix + amend is not appropriate here because TARGET_REPO_DIR
# is an extracted copy — changes would be invisible to the sandbox agent.
# shellcheck disable=SC2034
PRECOMMIT_GATE_AUTOFIX="false"

changed_array=()
while IFS= read -r _line; do
  changed_array+=("${_line}")
done <<< "${CHANGED_FILES}"

precommit_run_gate changed_array "${SCAN_RANGE}" "${TARGET_BRANCH}" "${MERGE_BASE}"

# --- Category gating ---
#
# In check-only mode the lib never reaches its auto-fix branch, which is the
# only place it sets a category other than pre-commit-blocked. So the
# classification the header promises (secret-scan and infra soft-pass) has
# to be derived here, from the hook output itself:
#
#   secret-scan — every failed hook is a secret scanner. The agent cannot
#                 usefully act on a gitleaks/detect-secrets verdict inside a
#                 retry, and the post-script owns terminal handling of it.
#   infra       — pre-commit itself failed before running any hook (no
#                 "- hook id:" lines): bad manifest/config, or a hook-repo
#                 fetch failure on the runner. Nothing the agent can fix.
#
# A hook that fails with "Executable ... not found" still carries a hook id
# and is deliberately NOT soft-passed here: it usually sits alongside
# fixable failures, and dropping the whole iteration would lose those.
# That case is #3746's to classify.
classify_checkonly_failure() {
  local detail="$1"
  local hook_ids
  hook_ids="$(printf '%s\n' "${detail}" | sed -n 's/^- hook id: //p')"
  if [ -z "${hook_ids}" ]; then
    if printf '%s' "${detail}" | grep -qE \
         'An unexpected error has occurred|Invalid(Manifest|Config)Error|Could not resolve host|unable to access|Failed to fetch|failed to clone'; then
      echo "infra"; return 0
    fi
    echo "pre-commit-blocked"; return 0
  fi
  if ! printf '%s\n' "${hook_ids}" | grep -qvE 'gitleaks|detect-secrets|detect-private-key|secret'; then
    echo "secret-scan"; return 0
  fi
  echo "pre-commit-blocked"
}

case "${PRECOMMIT_GATE_RESULT}" in
  pass|skip)
    if gate_tampered; then
      echo "FAIL: gate-tamper — ${GATE_TAMPER}"
      exit 1
    fi
    ;;
  fail)
    CATEGORY="${PRECOMMIT_GATE_CATEGORY}"
    if [ "${CATEGORY}" = "pre-commit-blocked" ]; then
      CATEGORY="$(classify_checkonly_failure "${PRECOMMIT_GATE_DETAIL}")"
    fi
    case "${CATEGORY}" in
      pre-commit-blocked)
        echo "FAIL: ${CATEGORY} — fix the hook failures reported above"
        exit 1
        ;;
      gate-tamper)
        echo "FAIL: ${CATEGORY} — ${PRECOMMIT_GATE_DETAIL}"
        exit 1
        ;;
      setup-error)
        gha_echo warning "pre-commit setup-error (${PRECOMMIT_GATE_DETAIL}) — soft-pass; deferring to post-script"
        ;;
      secret-scan)
        gha_echo warning "secret-scan hook failure — deferring to post-script (terminal); not consuming an iteration"
        ;;
      infra)
        gha_echo warning "pre-commit itself failed before running hooks (infra/transient) — soft-pass; not consuming an iteration"
        ;;
    esac
    ;;
esac
