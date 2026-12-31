#!/usr/bin/env bash
# GENERATED from post-repo-finder.src.sh — DO NOT EDIT. Run: make script-build
# post-repo-finder.sh — Hand the repo-finder result to fullsend.
#
# Runs on the host after the sandbox is gone, and only once `fullsend run`
# has confirmed that this run still holds the lead lease (fullsend ADR 0186
# item 2). `fullsend repo-finder apply` re-checks the workspace's
# candidates.json against the step's candidates and their visibility as
# they are now, writes the target: labels and posts the issue comment,
# which names only public repositories (item 7).
#
# This script only checks its environment, finds the validated result and
# runs that one command. It writes nothing to Jira or a forge itself.
#
# Required env vars:
#   FULLSEND_WORK_ITEM_SOURCE        — "jira" (exported by `fullsend run`)
#   FULLSEND_WORK_ITEM_KEY           — the Jira issue key (exported by
#                                      `fullsend run`)
#   FULLSEND_REPO_FINDER_WORKSPACE   — this run's workspace, made and named
#                                      by `fullsend run`, which also wrote
#                                      candidates.json there
#   FULLSEND_VALIDATED_ITERATION_DIR — the output directory of the iteration
#                                      that passed the validation loop (set
#                                      by `fullsend run`)
#
# Read by the fullsend CLI (declared in harness/repo-finder.yaml):
#   FULLSEND_DIR, JIRA_BASE_URL, FULLSEND_JIRA_TOKEN and the optional
#   FULLSEND_JIRA_EMAIL, or FULLSEND_JIRA_CLIENT_ID and
#   FULLSEND_JIRA_CLIENT_SECRET instead of the token; GH_TOKEN or
#   GITLAB_TOKEN for the lead's own repository.

set -euo pipefail

if [[ "${FULLSEND_WORK_ITEM_SOURCE:-}" != "jira" ]]; then
  echo "ERROR: repo-finder runs only on Jira issues (FULLSEND_WORK_ITEM_SOURCE is '${FULLSEND_WORK_ITEM_SOURCE:-}', want 'jira')" >&2
  exit 1
fi
: "${FULLSEND_WORK_ITEM_KEY:?FULLSEND_WORK_ITEM_KEY must be set}"
: "${FULLSEND_REPO_FINDER_WORKSPACE:?FULLSEND_REPO_FINDER_WORKSPACE must be set}"

# Use only the result that passed validation. Trust boundary:
# FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI on the runner,
# not by the sandbox or the agent. The harness always has a validation
# loop, so unlike older post-scripts there is no fallback that scans
# iteration-*/output: an unvalidated result must never become target labels.
if [[ -z "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]]; then
  echo "ERROR: FULLSEND_VALIDATED_ITERATION_DIR is not set; no validated repo-finder result to apply" >&2
  exit 1
fi
RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
if [[ ! -f "${RESULT_FILE}" ]]; then
  echo "ERROR: ${RESULT_FILE} not found" >&2
  exit 1
fi

if ! command -v fullsend >/dev/null 2>&1; then
  echo "ERROR: the fullsend CLI is not on PATH" >&2
  exit 1
fi

echo "Applying repo-finder result from: ${RESULT_FILE}"
fullsend repo-finder apply \
  --issue "${FULLSEND_WORK_ITEM_KEY}" \
  --workspace "${FULLSEND_REPO_FINDER_WORKSPACE}" \
  --result "${RESULT_FILE}"
