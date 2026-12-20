#!/usr/bin/env bash
# pre-triage.sh — Strip triage-related labels before the agent runs.
#
# Runs on the host via the harness pre_script mechanism. Ensures every
# triage invocation starts from a clean label baseline, preventing
# mutual-exclusion violations (Story 2, #125).
#
# An issue that carries a skip label (skip-triage, or one listed in
# TRIAGE_SKIP_LABELS) is skipped through the pre-script output protocol
# (fullsend docs/normative/prescript-output/v1) before any label changes,
# unless TRIAGE_SKIP_LABEL_OVERRIDE is "true" (#2076).
#
# On GitHub it then stages the issue's authorized images for the sandbox
# (scripts/lib/github-triage-images.lib.sh, #2172). Last, it stages the
# project's and the issue's components for the jira-components skill
# (scripts/lib/triage-components.lib.sh, #2350).
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the issue
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Optional env vars:
#   TRIAGE_SKIP_LABELS          — comma-separated extra skip labels
#   TRIAGE_SKIP_LABEL_OVERRIDE  — "true" for a human /fs-triage request
#   RUNNER_TEMP                 — directory the issue images (GitHub) and the
#                                 component data are staged in
#   FULLSEND_DIR                — .fullsend directory for the `fullsend issues`
#                                 label and component reads and label removals
#                                 (see lib/issues-cli.lib.sh)
#
# Labels are read with `fullsend issues get` and removed with `fullsend issues
# remove-label` on every tracker. On GitHub the CLI removes a label with the
# labels API (DELETE /issues/{number}/labels/{name}), not PATCH
# /issues/{number}, which fires issues.edited and would re-trigger the triage
# dispatch in the shim workflow.

set -euo pipefail

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/prescript-output.lib.sh
source "${SCRIPT_DIR}/lib/prescript-output.lib.sh"
# shellcheck source=lib/triage-ops.lib.sh
source "${SCRIPT_DIR}/lib/triage-ops.lib.sh"
# shellcheck source=lib/github-triage-images.lib.sh
source "${SCRIPT_DIR}/lib/github-triage-images.lib.sh"
# shellcheck source=lib/triage-components.lib.sh
source "${SCRIPT_DIR}/lib/triage-components.lib.sh"

tracker_validate_issue_url
echo "::notice::🔗 Triage target: $(_gha_sanitize "${ISSUE_URL}")"
tracker_parse_issue_url
# The triaged issue's repository is the source repository the CLI always
# allows (lib/issues-cli.lib.sh).
# shellcheck disable=SC2034 # read by issues_cli
ISSUES_CLI_SOURCE_REPO="${REPO}"

# Skip labels (#2076): skip-triage, or a label listed in TRIAGE_SKIP_LABELS,
# keeps the issue with a planning process. Skip before the label reset so a
# skipped run changes no labels and posts no comment. A human /fs-triage
# overrides the skip: harness/triage.yaml sets TRIAGE_SKIP_LABEL_OVERRIDE for
# that event.
if [[ "${TRIAGE_SKIP_LABEL_OVERRIDE:-}" == "true" ]]; then
  echo "Human /fs-triage request — skip labels do not apply"
else
  skip_rc=0
  SKIP_LABELS="$(triage_find_skip_labels)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    SAFE_SKIP_LABEL="$(_gha_sanitize "${SKIP_LABELS%%$'\n'*}")"
    echo "::notice::Issue carries skip label '${SAFE_SKIP_LABEL}' — skipping triage"
    prescript_output "skipped" "true"
    SKIP_WHAT="skip label '${SAFE_SKIP_LABEL}'"
    SKIP_HINT="comment /fs-triage to triage it anyway"
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      # The person removes the labels by name, so they skip the log escaping.
      # fullsend turns this reason from Markdown into Jira's ADF, so \ ` * _ &
      # get a backslash; [ and < none, since its sanitizeDetail escapes them.
      SKIP_LABELS="$(sed 's/[\\`*_&]/\\&/g' <<< "${SKIP_LABELS}")"
      # Name every skip label: while one stays on the issue, adding
      # fs:triage:ready again does not triage it. The names go last,
      # because fullsend's status comment shortens a long reason.
      SKIP_NAMES=""
      while IFS= read -r label; do
        SKIP_NAMES+="${SKIP_NAMES:+, }'${label}'"
      done <<< "${SKIP_LABELS}"
      SKIP_WHAT="a skip label"
      SKIP_HINT="to triage it, remove it (and fs:triage:ready if present), then add fs:triage:ready. Skip label: ${SKIP_NAMES}"
      if [[ "${SKIP_LABELS}" == *$'\n'* ]]; then
        SKIP_WHAT="skip labels"
        SKIP_HINT="to triage it, remove all of them (and fs:triage:ready if present), then add fs:triage:ready. Skip labels: ${SKIP_NAMES}"
      fi
    fi
    prescript_output "reason" "issue carries ${SKIP_WHAT}; ${SKIP_HINT}"
    exit 0
  elif [[ "${skip_rc}" -ne 1 ]]; then
    echo "::error::Cannot read the issue labels to check for skip labels" >&2
    exit 1
  fi
fi

echo "Resetting triage labels on ${REPO}#${ISSUE_NUMBER}"

TRIAGE_LABELS=(
  needs-info ready-to-code not-planned completed pr-open
  fs:triage:needs-info fs:code:ready fs:triage:duplicate fs:triage:category/feature
  fs:triage:question fs:triage:not-planned fs:triage:completed fs:code:pr-open
)

tracker_strip_labels "${TRIAGE_LABELS[@]}"
tracker_verify_labels_stripped "${TRIAGE_LABELS[@]}"

echo "Label reset complete."

# Issue images (#2172): on GitHub, stage the images posted by the issue author
# or by a user with the admin, maintain or write role, for harness/triage.yaml
# to copy into the sandbox. Images from anyone else never reach the model.
if [[ "${FULLSEND_TRACKER}" == "github" ]]; then
  triage_stage_issue_images
fi

# Components (#2350): read the project's components and the issue's current
# components with the fullsend CLI on the runner, for harness/triage.yaml to
# copy into the sandbox. The jira-components skill reads that file; the
# sandbox has no tracker access for it. Never fails the run.
triage_stage_components
