#!/usr/bin/env bash
# pre-cve.sh — The cve agent's checks that need no model, and input staging.
#
# Runs on the runner before the sandbox exists:
#   1. Reads the work item and takes the CVE identifier from its title or,
#      when the title has none, from its description. Nothing else from the
#      work item's text is used.
#   2. Reads the public advisory for that CVE and looks the affected npm
#      packages up in the checkout's lockfiles (scripts/cve/stage_inputs.py).
#   3. When no affected version is locked, or the checks cannot read the
#      case, posts that on the work item and skips the run through the
#      pre-script output protocol: no sandbox and no model start.
#   4. Otherwise stages the inputs of the CVE evidence tool for the sandbox.
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the work item
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#   TARGET_REPO_DIR  — the checkout to assess
#   REPO_FULL_NAME   — owner/name of that checkout
#   RUNNER_TEMP or RUNNER_TEMP_PROJECT_DIR — a job-scoped temporary directory;
#     the staged inputs go to <that>/fullsend-cve, where the harness's
#     host_files entries pick them up
#
# Optional env vars:
#   CVE_ADVISORY_FILE — read the advisory from this file (the JSON the public
#     GitHub advisory database returns for the CVE) instead of the network
#   POST_CVE_DRY_RUN / FULLSEND_DRY_RUN — 1 prints a comment instead of posting it

# The tracker library is shared with the triage scripts. This script calls
# its address and comment functions only, so the label and issue functions it
# also defines are never reached here.
# shellcheck disable=SC2317

set -euo pipefail
export LC_ALL="${LC_ALL:-C.UTF-8}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/prescript-output.lib.sh
source "${SCRIPT_DIR}/lib/prescript-output.lib.sh"
# shellcheck source=lib/cve-ops.lib.sh
source "${SCRIPT_DIR}/lib/cve-ops.lib.sh"

cve_route_jira_source

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"
: "${TARGET_REPO_DIR:?TARGET_REPO_DIR must be set}"
: "${REPO_FULL_NAME:?REPO_FULL_NAME must be set}"

# shellcheck source=lib/triage-ops.lib.sh
source "${SCRIPT_DIR}/lib/triage-ops.lib.sh"

tracker_validate_issue_url
tracker_parse_issue_url

# skip_with VERDICT SUMMARY — post the checks' result and end the run before
# the sandbox. CVE_ID and CHECKS_MD are set by the time this is called.
skip_with() {
  local verdict="$1" summary="$2" body
  body="$(cve_render_comment "${CVE_ID}" "${verdict}" "${summary}" "${CHECKS_MD}" checks)"
  cve_post_comment "${body}"
  prescript_output "skipped" "true"
  prescript_output "reason" "${CVE_ID}: ${summary}"
  echo "pre-cve: ${CVE_ID} ${verdict}, no model run"
  exit 0
}

CVE_ID="$(cve_admitted_id)" || { echo "::error::pre-cve: could not read the work item" >&2; exit 1; }
if [[ -z "${CVE_ID}" ]]; then
  # No identifier, so no heading to post under: say so once and skip.
  tracker_post_sticky_comment "The cve agent found no CVE identifier in this work item's title or description, so it did not run. Put the identifier, for example \`CVE-2099-12345\`, in the title and comment \`/fs-cve\` again." "${CVE_COMMENT_MARKER}"
  prescript_output "skipped" "true"
  prescript_output "reason" "the work item names no CVE"
  echo "pre-cve: the work item names no CVE"
  exit 0
fi
echo "pre-cve: assessing ${CVE_ID}"

STAGE_ROOT="${RUNNER_TEMP:-${RUNNER_TEMP_PROJECT_DIR:-}}"
if [[ -z "${STAGE_ROOT}" || ! -d "${STAGE_ROOT}" ]]; then
  echo "::error::pre-cve: no job temporary directory (RUNNER_TEMP or RUNNER_TEMP_PROJECT_DIR)" >&2
  exit 1
fi
STAGE_DIR="${STAGE_ROOT%/}/fullsend-cve"
rm -rf -- "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}"
chmod 700 "${STAGE_DIR}"

REPO_DIR="$(cd "${TARGET_REPO_DIR}" && pwd -P)"
BRANCH="$(git -C "${REPO_DIR}" symbolic-ref --short -q HEAD || true)"
if [[ -z "${BRANCH}" ]]; then
  # A detached checkout: use the branch the remote calls its default.
  BRANCH="$(git -C "${REPO_DIR}" symbolic-ref --short -q refs/remotes/origin/HEAD || true)"
  BRANCH="${BRANCH#origin/}"
fi
if [[ -z "${BRANCH}" ]]; then
  echo "::error::pre-cve: could not tell which branch the checkout is on" >&2
  exit 1
fi

# The sandbox holds the checkout under its own directory name.
SANDBOX_REPO_ROOT="/sandbox/workspace/$(basename "${REPO_DIR}")"

stage_args=(
  --cve "${CVE_ID}"
  --repo "${REPO_DIR}"
  --repository "${REPO_FULL_NAME}"
  --branch "${BRANCH}"
  --sandbox-repo-root "${SANDBOX_REPO_ROOT}"
  --out "${STAGE_DIR}"
)
# A runner with no route to the public advisory database can supply the
# advisory as a file instead.
if [[ -n "${CVE_ADVISORY_FILE:-}" ]]; then
  stage_args+=(--advisory-file "${CVE_ADVISORY_FILE}")
fi
stage_rc=0
python3 "${SCRIPT_DIR}/cve/stage_inputs.py" "${stage_args[@]}" || stage_rc=$?
if [[ "${stage_rc}" -ne 0 ]]; then
  echo "::error::pre-cve: the dependency checks could not run for ${CVE_ID}" >&2
  exit 1
fi

OUTCOME="$(jq -r 'if (.outcome | type) == "string" then .outcome else empty end' "${STAGE_DIR}/checks.json")"
REASON="$(jq -r 'if (.reason | type) == "string" then .reason else empty end' "${STAGE_DIR}/checks.json")"
STAGED="$(jq -r 'if .staged == null then "no" else "yes" end' "${STAGE_DIR}/checks.json")"
CHECKS_MD="$(cat "${STAGE_DIR}/checks.md")"

case "${OUTCOME}" in
  not_present | outside_range)
    skip_with not_affected "${REASON}"
    ;;
  unsupported)
    skip_with error "${REASON}"
    ;;
  undetermined)
    skip_with uncertain "${REASON}"
    ;;
  in_range)
    if [[ "${STAGED}" != "yes" ]]; then
      skip_with uncertain "${REASON}"
    fi
    ;;
  *)
    echo "::error::pre-cve: the dependency checks returned no outcome" >&2
    exit 1
    ;;
esac

for staged_file in operator.json payload.json; do
  if [[ ! -s "${STAGE_DIR}/${staged_file}" ]]; then
    echo "::error::pre-cve: staging left no ${staged_file}" >&2
    exit 1
  fi
done
echo "pre-cve: ${CVE_ID} is locked inside the vulnerable range; inputs staged for the assessment"
