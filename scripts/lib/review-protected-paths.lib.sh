#!/usr/bin/env bash
# shellcheck shell=bash
# review-protected-paths.lib.sh — The one REVIEW_PROTECTED_PATHS resolver.
#
# Shared by the pre-review and post-review bundles so the list the agent sees
# (pre-review stages it for the sandbox) and the list post-review enforces
# come from the same code.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${REVIEW_PROTECTED_PATHS_SH_LOADED:-}" ]] && return 0
REVIEW_PROTECTED_PATHS_SH_LOADED=1

# resolve_review_protected_paths — read REVIEW_PROTECTED_PATHS and set:
#   REVIEW_PROTECTED_PATHS_STATUS
#     unset    — the variable is not set (a misconfiguration: harness/review.yaml
#                always sets it)
#     disabled — explicitly empty: the operator opted out of enforcement
#     invalid  — non-empty, but no entry is left after comma-splitting and
#                trimming (stray/consecutive commas; a misconfiguration, not an
#                opt-out)
#     active   — at least one path prefix
#   REVIEW_ACTIVE_PROTECTED_PATHS — the trimmed, non-empty entries (empty
#     unless the status is active)
resolve_review_protected_paths() {
  local entry
  local -a entries trimmed
  REVIEW_ACTIVE_PROTECTED_PATHS=()
  if [[ "${REVIEW_PROTECTED_PATHS+set}" != "set" ]]; then
    REVIEW_PROTECTED_PATHS_STATUS="unset"
    return 0
  fi
  if [[ -z "${REVIEW_PROTECTED_PATHS}" ]]; then
    REVIEW_PROTECTED_PATHS_STATUS="disabled"
    return 0
  fi
  IFS=',' read -ra entries <<< "${REVIEW_PROTECTED_PATHS}"
  # Trim leading/trailing whitespace and drop empty entries.
  trimmed=()
  for entry in "${entries[@]}"; do
    entry="$(printf '%s' "${entry}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -n "${entry}" ]] && trimmed+=("${entry}")
  done
  if [[ ${#trimmed[@]} -eq 0 ]]; then
    REVIEW_PROTECTED_PATHS_STATUS="invalid"
    return 0
  fi
  REVIEW_ACTIVE_PROTECTED_PATHS=("${trimmed[@]}")
  REVIEW_PROTECTED_PATHS_STATUS="active"
}

# review_protected_paths_json — print the resolved state as one JSON object,
# {"status": <status>, "paths": [<prefix>...]}. Call after
# resolve_review_protected_paths.
review_protected_paths_json() {
  local -a paths=()
  [[ ${#REVIEW_ACTIVE_PROTECTED_PATHS[@]} -gt 0 ]] && paths=("${REVIEW_ACTIVE_PROTECTED_PATHS[@]}")
  jq -cn --arg status "${REVIEW_PROTECTED_PATHS_STATUS}" \
    '{status: $status, paths: $ARGS.positional}' --args -- ${paths[@]+"${paths[@]}"}
}
