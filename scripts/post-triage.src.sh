#!/usr/bin/env bash
# post-triage.sh — Parse triage agent JSON output and perform mutations.
#
# Runs on the host after sandbox cleanup. Working directory is the fullsend
# run output directory (e.g., /tmp/fullsend/agent-triage-<id>/iteration-1/).
#
# Required env vars:
#   ISSUE_URL        — HTML URL of the issue
#   FULLSEND_TRACKER — "github", "gitlab", or "jira" (falls back to FULLSEND_FORGE)
#
# Jira-sourced runs: when FULLSEND_WORK_ITEM_SOURCE is "jira", results are
# written to the Jira issue at FULLSEND_WORK_ITEM_URL (exported by
# `fullsend run`), and FULLSEND_WORK_ITEM_KEY must match that URL.
#
# The agent writes its decision to output/agent-result.json (relative to
# the iteration directory). This script finds the most recent iteration's output.
#
# IMPORTANT: Label mutations use the labels API directly instead of issue edit
# commands. On GitHub, gh issue edit uses PATCH /issues/{number} which fires
# issues.edited, re-triggering the triage dispatch in the shim workflow.
# The labels API (POST/DELETE /issues/{number}/labels) only fires
# issues.labeled/issues.unlabeled, avoiding the re-triage loop.

set -euo pipefail

# Route Jira-sourced runs to the originating Jira issue. Refuse to run when an
# explicit tracker or ISSUE_URL points elsewhere, so results never land on a
# different work item.
if [[ "${FULLSEND_WORK_ITEM_SOURCE:-}" == "jira" ]]; then
  if [[ -n "${FULLSEND_TRACKER:-}" && "${FULLSEND_TRACKER}" != "jira" ]]; then
    echo "ERROR: FULLSEND_WORK_ITEM_SOURCE is jira but FULLSEND_TRACKER selects a different tracker" >&2
    exit 1
  fi
  FULLSEND_TRACKER="jira"
  if [[ -z "${FULLSEND_WORK_ITEM_URL:-}" || -z "${FULLSEND_WORK_ITEM_KEY:-}" ]]; then
    echo "ERROR: FULLSEND_WORK_ITEM_URL and FULLSEND_WORK_ITEM_KEY are required for a Jira-sourced run" >&2
    exit 1
  fi
  if [[ -n "${ISSUE_URL:-}" && "${ISSUE_URL}" != "${FULLSEND_WORK_ITEM_URL}" ]]; then
    echo "ERROR: ISSUE_URL does not match FULLSEND_WORK_ITEM_URL for a Jira-sourced run" >&2
    exit 1
  fi
  ISSUE_URL="${FULLSEND_WORK_ITEM_URL}"
fi

: "${ISSUE_URL:?ISSUE_URL must be set}"
FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE:-}}"
: "${FULLSEND_TRACKER:?FULLSEND_TRACKER must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/triage-ops.lib.sh
source "${SCRIPT_DIR}/lib/triage-ops.lib.sh"
# shellcheck source=lib/labels.lib.sh
source "${SCRIPT_DIR}/lib/labels.lib.sh"
# shellcheck source=lib/triage-state.lib.sh
source "${SCRIPT_DIR}/lib/triage-state.lib.sh"

# Find the triage result JSON — prefer the validated iteration when set.
# Trust boundary: FULLSEND_VALIDATED_ITERATION_DIR is set by the fullsend CLI
# on the runner — not by the sandbox or the agent. No containment check
# (realpath / prefix guard) is applied here; the value is trusted from the
# external harness. If the trust model changes, add a realpath prefix check.
if [[ -n "${FULLSEND_VALIDATED_ITERATION_DIR:-}" ]]; then
  if [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/agent-result.json"
  elif [[ -f "${FULLSEND_VALIDATED_ITERATION_DIR}/result.json" ]]; then
    RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR}/result.json"
  else
    echo "ERROR: FULLSEND_VALIDATED_ITERATION_DIR is set but contains neither agent-result.json nor result.json" >&2
    exit 1
  fi
else
  # Backward compatibility: scan iteration-N/ subdirectories for the last one's output.
  RESULT_FILE=""
  for dir in iteration-*/output; do
    if [[ -f "${dir}/agent-result.json" ]]; then
      RESULT_FILE="${dir}/agent-result.json"
    fi
  done
fi

if [[ -z "${RESULT_FILE}" ]]; then
  echo "ERROR: agent-result.json not found in any iteration output directory" >&2
  exit 1
fi

echo "Reading triage result from: ${RESULT_FILE}"

# Validate JSON is parseable.
if ! jq empty "${RESULT_FILE}" 2>/dev/null; then
  echo "ERROR: ${RESULT_FILE} is not valid JSON" >&2
  exit 1
fi

ACTION=$(jq -r '.action' "${RESULT_FILE}")
COMMENT=$(jq -r '.comment // empty' "${RESULT_FILE}")

tracker_validate_issue_url
tracker_parse_issue_url

if [[ "${FULLSEND_TRACKER}" == "jira" && -n "${FULLSEND_WORK_ITEM_KEY:-}" \
      && "${FULLSEND_WORK_ITEM_KEY}" != "${ISSUE_NUMBER}" ]]; then
  echo "ERROR: FULLSEND_WORK_ITEM_KEY does not match the Jira issue key in ISSUE_URL" >&2
  exit 1
fi

echo "Action: ${ACTION}"
echo "Repo: ${REPO}"
echo "Issue: #${ISSUE_NUMBER}"

# Control labels managed by the triage pipeline. The post script refuses to
# add or remove these via label_actions. pre-triage.sh resets needs-info,
# ready-to-code, duplicate, feature, question, not-planned, completed,
# and pr-open before each run; the action handlers below apply the rest.
# pr-open is also created and applied independently by the code agent's
# pre-check (scripts/pre-code.sh) when it finds a human PR before dispatching.
# ready-for-triage dispatches triage, from a human or a bot, so an agent that
# adds it to the issue it is triaging starts its own next run; the
# post-script applies it only to the sub-issues it creates (#2082).
CONTROL_LABELS=("needs-info" "ready-to-code" "duplicate" "feature" "blocked" "triaged" "question" "bug" "documentation" "not-planned" "completed" "pr-open" "ready-for-triage")

is_control_label() {
  local label="$1"
  for cl in "${CONTROL_LABELS[@]}"; do
    if [[ "${cl}" == "${label}" ]]; then
      return 0
    fi
  done
  return 1
}

# --- Action-specific validation and control labels ---

# The triage state (open and ruled-out causes) of a sufficient result, which
# the next triage run starts from, and the agent's own comment, which the
# cause lists follow. Empty for every other action.
TRIAGE_STATE=""
AGENT_COMMENT=""
TRIAGE_MARKER="<!-- fullsend:triage-agent -->"
# Built before any label, comment or property on the issue is changed, so a
# state that cannot be stored fails the run with the issue untouched.
if [[ "${ACTION}" == "sufficient" ]]; then
  if ! TRIAGE_STATE=$(triage_state_json "${RESULT_FILE}"); then
    echo "::error::the triage state cannot be stored (see above); nothing was posted"
    exit 1
  fi
  TRIAGE_DROPPED=$(triage_state_dropped "${RESULT_FILE}" "${TRIAGE_STATE}") || exit 1
  if [[ -z "${TRIAGE_STATE}" ]]; then
    echo "::warning::the result has no open cause with a name — posting without a triage state"
  elif [[ "${TRIAGE_DROPPED}" -gt 0 ]]; then
    echo "::warning::${TRIAGE_DROPPED} cause(s) in the result were not stored: an empty name, or past the 10 open / 25 ruled-out limits"
  fi
fi

# Deferred label: when set, applied after label_actions so it fires last.
# This prevents the ready-to-code webhook event from being superseded by
# subsequent label events in the dispatch concurrency group (see #1752).
DEFERRED_LABEL=""

# Clear a stale "triaged" label from a prior re-triage before dispatching on
# the new action. Every terminal action below resets its own set of control
# labels, but "triaged" is only ever re-applied (never removed) by the
# handlers themselves, so it must be cleared up front rather than per-branch.
tracker_remove_label "triaged"

# Classification updates the Jira tracker could not apply. Jira users do not
# see workflow annotations, so these are also listed in the Jira comment
# instead of being dropped with only a log warning.
JIRA_UNAPPLIED=""
note_jira_unapplied() {
  [[ "${FULLSEND_TRACKER}" == "jira" ]] || return 0
  JIRA_UNAPPLIED="${JIRA_UNAPPLIED}
- $1"
}

# --- Cross-repo issue creation allowlist ---
# Used by prerequisites and split actions. Read once before the case
# statement so both handlers share the same config and helper.

WORKSPACE="${GITHUB_WORKSPACE:-${CI_PROJECT_DIR:-/tmp}}"
CONFIG_FILE="${WORKSPACE}/config.yaml"
if [[ ! -f "${CONFIG_FILE}" && ! -f "${WORKSPACE}/config.base.yaml" ]]; then
  CONFIG_FILE="${WORKSPACE}/.fullsend/config.yaml"
fi
# A configuration preset (config.base.yaml) sits beside the overlay. As in
# fullsend's layered config, an overlay that sets tracker replaces the base
# tracker as a whole object (an explicit empty target policy included);
# otherwise tracker is inherited from the base. A null or bare `tracker:` in
# the overlay counts as unset (it inherits the base), matching that merge.
BASE_CONFIG_FILE="$(dirname "${CONFIG_FILE}")/config.base.yaml"
ALLOW_TARGETS_KEY="tracker.${FULLSEND_TRACKER}.allowed_targets"

# ALLOWED_SCOPES holds GitHub orgs or GitLab groups (a scope admits every
# repository under it, including GitLab subgroups); ALLOWED_TARGETS holds
# repositories or Jira project keys allowed by exact match.
ALLOWED_SCOPES=""
ALLOWED_TARGETS=""
if [[ -f "${CONFIG_FILE}" || -f "${BASE_CONFIG_FILE}" ]] && ! command -v yq &>/dev/null; then
  echo "::warning::yq not found — cannot read ${ALLOW_TARGETS_KEY} from config; cross-repo issue creation disabled"
fi
if command -v yq &>/dev/null; then
  TRACKER_JSON="null"
  OVERLAY_TRACKER_NULL="false"
  for layer_file in "${CONFIG_FILE}" "${BASE_CONFIG_FILE}"; do
    [[ -f "${layer_file}" ]] || continue
    # Fail closed: an unparseable layer disables cross-repo issue creation.
    if ! layer_tracker=$(yq -o=json '.tracker' "${layer_file}" 2>/dev/null); then
      echo "::warning::cannot parse $(basename "${layer_file}") — cross-repo issue creation disabled"
      TRACKER_JSON="null"
      break
    fi
    # The old create_issues.allow_targets key is no longer read.
    if yq -e '.create_issues.allow_targets' "${layer_file}" &>/dev/null; then
      echo "::warning::$(basename "${layer_file}") sets create_issues.allow_targets, which is no longer read — move its targets to ${ALLOW_TARGETS_KEY}"
    fi
    if [[ "${TRACKER_JSON}" == "null" ]]; then
      # An overlay that sets tracker to null inherits the base targets; say so
      # when that keeps cross-repo grants the operator may have meant to clear.
      if [[ "${OVERLAY_TRACKER_NULL}" == "true" ]] && jq -e '[.. | arrays | select(length > 0)] | length > 0' <<<"${layer_tracker}" &>/dev/null; then
        echo "::warning::config.yaml sets tracker to null, so cross-repo targets from $(basename "${layer_file}") are inherited — set an empty ${ALLOW_TARGETS_KEY} in config.yaml to revoke them"
      fi
      TRACKER_JSON="${layer_tracker}"
    fi
    if [[ "${layer_file}" == "${CONFIG_FILE}" && "${layer_tracker}" == "null" && "$(yq 'has("tracker")' "${layer_file}" 2>/dev/null)" == "true" ]]; then
      OVERLAY_TRACKER_NULL="true"
    fi
  done
  # Warn when a tracker mapping selects other or several providers, since it
  # then grants no cross-repo targets.
  TRACKER_PROVIDERS=$(jq -r '
    (if type == "object" then . else {} end) as $t
    | [("github", "gitlab", "jira") | select($t[.] != null)] | join(",")
  ' <<<"${TRACKER_JSON}" 2>/dev/null || true)
  if [[ -n "${TRACKER_PROVIDERS}" && "${TRACKER_PROVIDERS}" != "${FULLSEND_TRACKER}" ]]; then
    echo "::warning::tracker mapping selects provider(s) '${TRACKER_PROVIDERS}' but FULLSEND_TRACKER requires only '${FULLSEND_TRACKER}' — no cross-repo targets granted"
  fi
  # Honor targets only when the tracker selects exactly one provider and it
  # is the tracker issues are created in; otherwise nothing is granted.
  ALLOWED_TARGETS_JSON=$(jq -c --arg provider "${FULLSEND_TRACKER}" '
    (if type == "object" then . else {} end) as $t
    | [("github", "gitlab", "jira") | select($t[.] != null)] as $providers
    | if $providers == [$provider] then ($t[$provider].allowed_targets // {}) else {} end
    | if type == "object" then . else {} end
  ' <<<"${TRACKER_JSON}" 2>/dev/null || echo '{}')
  ALLOWED_SCOPES=$(jq -r --arg provider "${FULLSEND_TRACKER}" '
    (if $provider == "github" then .orgs elif $provider == "gitlab" then .groups else null end)
    | if type == "array" then .[] | strings else empty end
  ' <<<"${ALLOWED_TARGETS_JSON}" 2>/dev/null || true)
  ALLOWED_TARGETS=$(jq -r --arg provider "${FULLSEND_TRACKER}" '
    (if $provider == "jira" then .projects else .repos end)
    | if type == "array" then .[] | strings else empty end
  ' <<<"${ALLOWED_TARGETS_JSON}" 2>/dev/null || true)
fi

is_target_allowed() {
  local target_repo="$1"
  local scope

  if [[ "${target_repo}" == "${REPO}" ]]; then
    return 0
  fi

  # Org/group allowlist (a group also covers its subgroups' projects).
  while IFS= read -r scope; do
    if [[ -n "${scope}" && "${target_repo}" == "${scope}/"* ]]; then
      return 0
    fi
  done <<<"${ALLOWED_SCOPES}"

  if [[ -n "${ALLOWED_TARGETS}" ]] && echo "${ALLOWED_TARGETS}" | grep -qFx "${target_repo}"; then
    return 0
  fi

  return 1
}

case "${ACTION}" in
  insufficient)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'insufficient' but no comment provided" >&2
      exit 1
    fi
    tracker_remove_label "blocked"
    tracker_remove_label "pr-open"
    tracker_add_label "needs-info"
    ;;

  duplicate)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'duplicate' but no comment provided" >&2
      exit 1
    fi
    DUPLICATE_OF=$(jq -r '.duplicate_of' "${RESULT_FILE}")
    if [[ "${DUPLICATE_OF}" == "${ISSUE_NUMBER}" ]]; then
      echo "ERROR: issue cannot be a duplicate of itself (#${ISSUE_NUMBER})" >&2
      exit 1
    fi
    tracker_remove_label "blocked"
    tracker_remove_label "pr-open"
    tracker_add_label "duplicate"
    ;;

  prerequisites)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'prerequisites' but no comment provided" >&2
      exit 1
    fi

    # Process create entries: create issues, collect URLs.
    CREATE_COUNT=$(jq '.prerequisites.create // [] | length' "${RESULT_FILE}")
    CREATED_URLS=""
    FAILED_CREATES=""

    for i in $(seq 0 $((CREATE_COUNT - 1))); do
      TARGET_REPO=$(jq -r ".prerequisites.create[${i}].repo" "${RESULT_FILE}")
      ISSUE_TITLE=$(jq -r ".prerequisites.create[${i}].title" "${RESULT_FILE}")
      ISSUE_BODY=$(jq -r ".prerequisites.create[${i}].body" "${RESULT_FILE}")

      if ! is_target_allowed "${TARGET_REPO}"; then
        echo "::warning::Skipping issue creation in '$(_gha_sanitize "${TARGET_REPO}")' — not in ${ALLOW_TARGETS_KEY}"
        FAILED_CREATES="${FAILED_CREATES}
<details>
<summary>Prerequisite: ${TARGET_REPO} — ${ISSUE_TITLE}</summary>

${ISSUE_BODY}

</details>"
        continue
      fi

      echo "Creating prerequisite issue in $(_gha_sanitize "${TARGET_REPO}")..."
      CREATED_URL=$(tracker_create_issue "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}") || {
        echo "::warning::Failed to create issue in '$(_gha_sanitize "${TARGET_REPO}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}
<details>
<summary>Prerequisite: ${TARGET_REPO} — ${ISSUE_TITLE}</summary>

${ISSUE_BODY}

</details>"
        continue
      }
      echo "Created: ${CREATED_URL}"
      CREATED_URLS="${CREATED_URLS} ${CREATED_URL}"
    done

    # Collect existing URLs.
    EXISTING_COUNT=$(jq '.prerequisites.existing // [] | length' "${RESULT_FILE}")
    EXISTING_URLS=""
    for i in $(seq 0 $((EXISTING_COUNT - 1))); do
      URL=$(jq -r ".prerequisites.existing[${i}].url" "${RESULT_FILE}")
      EXISTING_URLS="${EXISTING_URLS} ${URL}"
    done

    # Merge all blocker URLs for the comment.
    ALL_URLS="${EXISTING_URLS} ${CREATED_URLS}"
    ALL_URLS=$(echo "${ALL_URLS}" | xargs)  # trim whitespace

    if [[ -n "${ALL_URLS}" ]]; then
      BLOCKER_LIST=""
      for url in ${ALL_URLS}; do
        BLOCKER_LIST="${BLOCKER_LIST}
- ${url}"
      done
      COMMENT="${COMMENT}

**Blocked by:**${BLOCKER_LIST}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

**Could not create automatically** (file manually or update \`${ALLOW_TARGETS_KEY}\` in config.yaml):
${FAILED_CREATES}"
    fi

    tracker_remove_label "ready-to-code"
    tracker_remove_label "needs-info"
    tracker_remove_label "pr-open"
    tracker_add_label "blocked"
    ;;

  in-progress)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'in-progress' but no comment provided" >&2
      exit 1
    fi

    # Guard: an in-progress result with no PR to point at is useless — it would
    # apply pr-open and claim a PR addresses the issue without linking one. The
    # schema requires pull_requests here, but re-check rather than trust that
    # validation gated us (the agent is told to emit its best JSON after 3
    # failed validation attempts).
    PR_COUNT=$(jq '.pull_requests // [] | length' "${RESULT_FILE}")
    if [[ "${PR_COUNT}" -eq 0 ]]; then
      echo "ERROR: action is 'in-progress' but no pull_requests provided" >&2
      exit 1
    fi

    # The prompt tells the agent to note separate blockers in comment rather
    # than populating prerequisites alongside pull_requests. Nothing enforces
    # that, so warn when we drop it instead of discarding it silently.
    DROPPED_PREREQS=$(jq '((.prerequisites.existing // []) + (.prerequisites.create // [])) | length' "${RESULT_FILE}")
    if [[ "${DROPPED_PREREQS}" -gt 0 ]]; then
      echo "::warning::Ignoring 'prerequisites' on an 'in-progress' result -- mention separate blockers in 'comment' instead"
    fi

    # Collect PR URLs from pull_requests array. Capture via command
    # substitution rather than process substitution so a jq failure — a
    # pull_requests that passed the count check but is not an array of
    # objects, e.g. a bare string — still trips set -e instead of silently
    # rendering an empty list. -e also rejects a null url.
    PR_URLS=$(jq -er '.pull_requests[].url' "${RESULT_FILE}")
    PR_LIST=""
    while IFS= read -r url; do
      PR_LIST="${PR_LIST}
- ${url}"
    done <<< "${PR_URLS}"

    COMMENT="${COMMENT}

**Addressed by:**${PR_LIST}"

    tracker_remove_label "blocked"
    tracker_remove_label "ready-to-code"
    tracker_remove_label "needs-info"
    tracker_create_label "pr-open" "An open PR already addresses this issue" "D4C5F9"
    tracker_add_label "pr-open"
    ;;

  sufficient)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'sufficient' but no comment provided" >&2
      exit 1
    fi

    # Guard: reject sufficient results that contain information_gaps.
    # If the agent identified open questions, it should have used "insufficient".
    GAP_COUNT=$(jq '.triage_summary.information_gaps // [] | length' "${RESULT_FILE}")
    if [[ "${GAP_COUNT}" -gt 0 ]]; then
      echo "ERROR: action is 'sufficient' but triage_summary contains ${GAP_COUNT} information_gaps — open questions must block triage" >&2
      exit 1
    fi

    # Guard: warn and strip label_actions that contradict triage_summary.category.
    # Maps each category to label names that would be inconsistent (e.g., category
    # "documentation" should not apply an "enhancement" label). See #39.
    # Control labels are excluded — they are already handled by is_control_label().
    if [[ "$(jq 'has("label_actions")' "${RESULT_FILE}")" == "true" ]]; then
      CATEGORY_CHECK=$(jq -r '.triage_summary.category // "unknown"' "${RESULT_FILE}")
      CONTRADICTING_LABELS=""
      case "${CATEGORY_CHECK}" in
        bug)           CONTRADICTING_LABELS="enhancement" ;;
        documentation) CONTRADICTING_LABELS="enhancement" ;;
        performance)   CONTRADICTING_LABELS="enhancement" ;;
        security)      CONTRADICTING_LABELS="enhancement" ;;
      esac
      if [[ -n "${CONTRADICTING_LABELS}" ]]; then
        # Build a jq array of labels to strip.
        JQ_ARRAY="["
        first=true
        for cl in ${CONTRADICTING_LABELS}; do
          ${first} || JQ_ARRAY="${JQ_ARRAY},"
          JQ_ARRAY="${JQ_ARRAY}\"${cl}\""
          first=false
        done
        JQ_ARRAY="${JQ_ARRAY}]"

        # Log which labels are being stripped.
        STRIPPED=$(jq -r --argjson bad "${JQ_ARRAY}" \
          '.label_actions.actions[] | select(.label as $l | $bad | index($l)) | .label' \
          "${RESULT_FILE}")
        for lbl in ${STRIPPED}; do
          echo "::warning::Stripping label '$(_gha_sanitize "${lbl}")' from label_actions — contradicts triage_summary.category '$(_gha_sanitize "${CATEGORY_CHECK}")'"
        done

        # Remove contradicting labels from the actions array.
        if [[ -n "${STRIPPED}" ]]; then
          RESULT_FILE_TMP="${RESULT_FILE}.tmp"
          jq --argjson bad "${JQ_ARRAY}" \
            '.label_actions.actions |= [.[] | select(.label as $l | $bad | index($l) | not)]' \
            "${RESULT_FILE}" > "${RESULT_FILE_TMP}" && mv "${RESULT_FILE_TMP}" "${RESULT_FILE}"

          # If all actions were removed, drop label_actions entirely.
          REMAINING=$(jq '.label_actions.actions | length' "${RESULT_FILE}")
          if [[ "${REMAINING}" -eq 0 ]]; then
            RESULT_FILE_TMP="${RESULT_FILE}.tmp"
            jq 'del(.label_actions)' "${RESULT_FILE}" > "${RESULT_FILE_TMP}" && mv "${RESULT_FILE_TMP}" "${RESULT_FILE}"
          fi
        fi
      fi
    fi

    # The cause lists are rendered under the agent's comment when the
    # comment is posted, and the same state is attached as data
    # (lib/triage-state.lib.sh). A result without open causes, which the
    # schema rejects, is posted without a state, and the next run rebuilds
    # it from the comments.
    AGENT_COMMENT="${COMMENT}"

    tracker_remove_label "blocked"
    tracker_remove_label "needs-info"
    tracker_remove_label "pr-open"

    # Low-risk categories (bug, documentation, performance) auto-promote to
    # ready-to-code, which triggers the code agent. Feature work and anything
    # else receives the triaged label and waits for human prioritization
    # (per #561, only feature issues should require human review before coding).
    #
    # TRIAGE_AUTO_CODE (#1754, #1250) controls whether auto-promotion happens:
    #   on / always (default) — auto-promote categories listed in
    #                           TRIAGE_AUTO_CODE_CATEGORIES
    #   off / never           — never auto-promote; always apply triaged
    #   discretionary         — promote only when the agent sets
    #                           triage_summary.promote_to_ready_to_code=true
    #                           AND the category is in TRIAGE_AUTO_CODE_CATEGORIES
    #
    # on and off remain supported aliases for always and never. The agent's
    # promote_to_ready_to_code field is consulted only in discretionary mode;
    # legacy modes ignore its presence or absence.
    #
    # TRIAGE_AUTO_CODE_CATEGORIES is a comma-separated category list with no
    # default baked into this script -- harness/triage.yaml and docs/triage.md
    # own the "bug,documentation,performance" default. An absent or unset
    # TRIAGE_AUTO_CODE_CATEGORIES means no categories auto-promote.
    #
    # Workflow-change guard (#325): if triage detected that the fix requires
    # modifying workflow files (.github/workflows/, .fullsend/.github/workflows/,
    # or shim workflows), skip ready-to-code regardless of category. The code
    # agent cannot modify workflow files under current permissions.
    REQUIRES_WORKFLOW=$(jq -r '.triage_summary.requires_workflow_changes // false' "${RESULT_FILE}")
    CATEGORY=$(jq -r '.triage_summary.category // "unknown"' "${RESULT_FILE}")
    echo "Category: ${CATEGORY}"
    # jq's // treats JSON false as missing, so omitted and false both become
    # the string "false" — the intended withhold default for discretionary mode.
    PROMOTE=$(jq -r '.triage_summary.promote_to_ready_to_code // false' "${RESULT_FILE}")

    AUTO_CODE="${TRIAGE_AUTO_CODE:-on}"
    AUTO_CODE="$(printf '%s' "${AUTO_CODE}" | tr '[:upper:]' '[:lower:]')"

    # Check whether CATEGORY appears in the comma-separated TRIAGE_AUTO_CODE_CATEGORIES list.
    category_in_auto_code_list() {
      local categories="${TRIAGE_AUTO_CODE_CATEGORIES:-}"
      categories="${categories//[[:space:]]/}"
      categories="$(printf '%s' "${categories}" | tr '[:upper:]' '[:lower:]')"
      echo ",${categories}," | grep -qF ",${CATEGORY},"
    }

    # Determine whether this category should auto-promote to ready-to-code.
    auto_code_allowed() {
      case "${AUTO_CODE}" in
        off|never) return 1 ;;
        on|always) category_in_auto_code_list ;;
        discretionary)
          if ! category_in_auto_code_list; then
            return 1
          fi
          [[ "${PROMOTE}" == "true" ]]
          ;;
        *)
          echo "::warning::Unrecognized TRIAGE_AUTO_CODE value '$(_gha_sanitize "${AUTO_CODE}")' — falling back to 'on'"
          category_in_auto_code_list
          ;;
      esac
    }

    # Evaluate once — auto_code_allowed() can emit a ::warning:: for
    # unrecognized TRIAGE_AUTO_CODE values, and calling it repeatedly below
    # would duplicate that annotation in the Actions UI.
    if auto_code_allowed; then
      AUTO_CODE_ALLOWED=true
    else
      AUTO_CODE_ALLOWED=false
    fi

    # Skip-label guard (#2076): an issue that carries skip-triage, or a label
    # listed in TRIAGE_SKIP_LABELS, stays with its planning process. A human
    # /fs-triage may still triage it, but triage never promotes it to
    # ready-to-code. Labels that cannot be read also withhold promotion.
    if [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
      skip_rc=0
      SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
      if [[ "${skip_rc}" -eq 0 ]]; then
        echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' — not promoting to ready-to-code"
        AUTO_CODE_ALLOWED=false
      elif [[ "${skip_rc}" -ne 1 ]]; then
        echo "::warning::Cannot read the issue labels to check for skip labels — not promoting to ready-to-code"
        AUTO_CODE_ALLOWED=false
      fi
    fi

    # Workflow-change guard: if triage detected workflow file changes, always
    # log the (#325) warning for operational visibility. Only block auto-
    # promotion (apply triaged early) when the category would otherwise
    # auto-promote to ready-to-code.
    WORKFLOW_BLOCKED=false
    if [[ "${REQUIRES_WORKFLOW}" == "true" ]]; then
      echo "::warning::Triage detected workflow file changes required (#325)"
      if [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
        echo "Applying triaged label (workflow changes required)..."
        tracker_add_label "triaged"
        WORKFLOW_BLOCKED=true
      fi
    fi
    # Clear stale category labels from a prior triage run so a re-categorized
    # issue never carries two conflicting category labels (#1725). These are
    # control labels, so label_actions cannot remove them. Skip the current
    # category's own label to avoid remove/re-add churn.
    for category_label in bug documentation feature; do
      if [[ "${category_label}" != "${CATEGORY}" ]]; then
        tracker_remove_label "${category_label}"
      fi
    done
    case "${CATEGORY}" in
      bug)
        echo "Applying bug label..."
        tracker_add_label "bug"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring ready-to-code label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="ready-to-code"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "triaged"
        fi
        ;;
      documentation)
        echo "Applying documentation label..."
        tracker_add_label "documentation"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring ready-to-code label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="ready-to-code"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "triaged"
        fi
        ;;
      performance)
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring ready-to-code label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="ready-to-code"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "triaged"
        fi
        ;;
      feature)
        echo "Applying feature + triaged labels..."
        tracker_add_label "feature"
        tracker_add_label "triaged"
        ;;
      *)
        echo "Applying triaged label (${CATEGORY})..."
        tracker_add_label "triaged"
        ;;
    esac
    ;;

  split)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'split' but no comment provided" >&2
      exit 1
    fi

    SUB_ISSUE_COUNT=$(jq '.sub_issues // [] | length' "${RESULT_FILE}")
    if [[ "${SUB_ISSUE_COUNT}" -lt 2 ]]; then
      echo "ERROR: action is 'split' but fewer than 2 sub-issues provided" >&2
      exit 1
    fi

    CREATED_URLS=""
    FAILED_CREATES=""
    FAILED_DISPATCHES=""
    for i in $(seq 0 $((SUB_ISSUE_COUNT - 1))); do
      SUB_TITLE=$(jq -r ".sub_issues[${i}].title" "${RESULT_FILE}")
      SUB_BODY=$(jq -r ".sub_issues[${i}].body" "${RESULT_FILE}")
      TARGET_REPO=$(jq -r ".sub_issues[${i}].repo // empty" "${RESULT_FILE}")
      TARGET_REPO="${TARGET_REPO:-${REPO}}"

      SAFE_TITLE="${SUB_TITLE//$'\n'/ }"
      SAFE_TITLE="${SAFE_TITLE//::/-}"

      if ! is_target_allowed "${TARGET_REPO}"; then
        echo "::warning::Skipping sub-issue creation in '$(_gha_sanitize "${TARGET_REPO}")' — not in ${ALLOW_TARGETS_KEY}"
        FAILED_CREATES="${FAILED_CREATES}
<details>
<summary>Sub-issue: ${TARGET_REPO} — ${SUB_TITLE}</summary>

${SUB_BODY}

</details>"
        continue
      fi

      echo "Creating sub-issue ${i}: $(_gha_sanitize "${SAFE_TITLE}") (repo: $(_gha_sanitize "${TARGET_REPO}"))..."
      CREATED_URL=$(tracker_create_issue "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}") || {
        echo "::warning::Failed to create sub-issue '$(_gha_sanitize "${SAFE_TITLE}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}
<details>
<summary>Sub-issue: ${TARGET_REPO} — ${SUB_TITLE}</summary>

${SUB_BODY}

</details>"
        continue
      }
      echo "Created: ${CREATED_URL}"
      CREATED_URLS="${CREATED_URLS}
- ${CREATED_URL}"

      # Queue the sub-issue for triage. A dispatch failure must not
      # prevent other sub-issues from being created or dispatched (#1123).
      echo "Dispatching triage for sub-issue: $(_gha_sanitize "${CREATED_URL}")"
      if ! tracker_dispatch_triage "${CREATED_URL}" "${TARGET_REPO}"; then
        FAILED_DISPATCHES="${FAILED_DISPATCHES}
- ${CREATED_URL}"
      fi
    done

    if [[ -z "${CREATED_URLS}" ]] && [[ -n "${FAILED_CREATES}" ]]; then
      echo "ERROR: all sub-issue creations failed — not closing the original issue" >&2
      exit 1
    fi

    if [[ -n "${CREATED_URLS}" ]]; then
      COMMENT="${COMMENT}

**Split into:**${CREATED_URLS}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

**Could not create automatically** (file manually or update \`${ALLOW_TARGETS_KEY}\` in config.yaml):
${FAILED_CREATES}"
    fi

    if [[ -n "${FAILED_DISPATCHES}" ]]; then
      COMMENT="${COMMENT}

**Triage dispatch failed** (run \`/fs-triage\` manually on these issues):
${FAILED_DISPATCHES}"
    fi

    tracker_remove_label "blocked"
    tracker_remove_label "needs-info"
    tracker_remove_label "ready-to-code"
    tracker_remove_label "pr-open"
    ;;

  question)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'question' but no comment provided" >&2
      exit 1
    fi
    tracker_remove_label "blocked"
    tracker_remove_label "needs-info"
    tracker_remove_label "pr-open"
    tracker_add_label "question"
    ;;

  not-planned)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'not-planned' but no comment provided" >&2
      exit 1
    fi
    tracker_remove_label "blocked"
    tracker_remove_label "needs-info"
    tracker_remove_label "pr-open"
    tracker_add_label "not-planned"
    ;;

  completed)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'completed' but no comment provided" >&2
      exit 1
    fi
    tracker_remove_label "blocked"
    tracker_remove_label "needs-info"
    tracker_remove_label "pr-open"
    tracker_add_label "completed"
    ;;

  *)
    echo "ERROR: unknown action '${ACTION}' — this may be a newer action that post-triage.sh does not handle yet" >&2
    exit 1
    ;;
esac

# --- Process label_actions (applies to all actions) ---

HAS_LABEL_ACTIONS=$(jq 'has("label_actions")' "${RESULT_FILE}")
if [[ "${HAS_LABEL_ACTIONS}" == "true" ]]; then
  LABEL_REASON=$(jq -r '.label_actions.reason' "${RESULT_FILE}")
  LABEL_COUNT=$(jq '.label_actions.actions | length' "${RESULT_FILE}")

  echo "Processing ${LABEL_COUNT} label action(s)..."

  EXISTING_LABELS=$(tracker_list_repo_labels)

  label_exists() {
    local label="$1"
    echo "${EXISTING_LABELS}" | grep -qFx "${label}"
  }

  LABELS_APPLIED=0
  for i in $(seq 0 $((LABEL_COUNT - 1))); do
    LA_ACTION=$(jq -r ".label_actions.actions[${i}].action" "${RESULT_FILE}")
    LA_LABEL=$(jq -r ".label_actions.actions[${i}].label" "${RESULT_FILE}")

    # Validate label name to prevent path injection from untrusted agent output.
    if [[ ! "${LA_LABEL}" =~ ^[a-zA-Z0-9._/:\ +\-]+$ ]]; then
      echo "::warning::Refused label '$(_gha_sanitize "${LA_LABEL}")' -- contains invalid characters"
      continue
    fi

    if is_control_label "${LA_LABEL}"; then
      echo "::warning::Refused to $(_gha_sanitize "${LA_ACTION}") control label '$(_gha_sanitize "${LA_LABEL}")' -- control labels are managed by the triage pipeline"
      continue
    fi

    case "${LA_ACTION}" in
      add)
        if ! label_exists "${LA_LABEL}"; then
          echo "::warning::Skipping label '$(_gha_sanitize "${LA_LABEL}")' -- does not exist in repo (will not auto-create)"
          note_jira_unapplied "Label \`${LA_LABEL}\` was not added: it is not in use on this Jira site, and labels are not auto-created."
          continue
        fi
        echo "Adding label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_add_label "${LA_LABEL}"
        LABELS_APPLIED=$((LABELS_APPLIED + 1))
        ;;
      remove)
        echo "Removing label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_remove_label "${LA_LABEL}"
        LABELS_APPLIED=$((LABELS_APPLIED + 1))
        ;;
      *)
        echo "::warning::Unknown label action '$(_gha_sanitize "${LA_ACTION}")' for label '$(_gha_sanitize "${LA_LABEL}")'"
        ;;
    esac
  done

  # Append the label reason to the comment only if at least one label was applied.
  if [[ "${LABELS_APPLIED}" -gt 0 ]]; then
    COMMENT="${COMMENT}

---
**Labels:** ${LABEL_REASON}"
  fi
fi

# --- Process component_actions (Jira only) ---

HAS_COMPONENT_ACTIONS=$(jq 'has("component_actions")' "${RESULT_FILE}")
if [[ "${HAS_COMPONENT_ACTIONS}" == "true" ]]; then
  if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    COMPONENT_REASON=$(jq -r '.component_actions.reason' "${RESULT_FILE}")
    COMPONENT_COUNT=$(jq '.component_actions.actions | length' "${RESULT_FILE}")

    echo "Processing ${COMPONENT_COUNT} component action(s)..."

    # Get current components on the issue. Abort component processing on
    # failure — falling back to "[]" would cause tracker_set_components (a
    # full replacement via PUT) to silently delete pre-existing components.
    if ! CURRENT_COMPONENTS=$(tracker_get_components); then
      echo "::warning::Failed to fetch current components — skipping component mutations to avoid data loss"
      note_jira_unapplied "Component changes were not applied: the current components could not be read, and replacing them blindly could delete existing ones."
    else
      # Build the new component list by applying add/remove actions.
      NEW_COMPONENTS="${CURRENT_COMPONENTS}"
      COMPONENTS_APPLIED=0
      for i in $(seq 0 $((COMPONENT_COUNT - 1))); do
        CA_ACTION=$(jq -r ".component_actions.actions[${i}].action" "${RESULT_FILE}")
        CA_COMPONENT=$(jq -r ".component_actions.actions[${i}].component" "${RESULT_FILE}")

        # Validate component name to prevent injection from untrusted agent output.
        # More permissive than label regex — Jira component names may contain
        # parentheses, ampersands, commas, and apostrophes.
        if [[ ! "${CA_COMPONENT}" =~ ^[a-zA-Z0-9\ _./:+\(\)\&,\'\-]+$ ]]; then
          echo "::warning::Refused component '$(_gha_sanitize "${CA_COMPONENT}")' -- contains invalid characters"
          continue
        fi

        case "${CA_ACTION}" in
          add)
            echo "Adding component '$(_gha_sanitize "${CA_COMPONENT}")'..."
            NEW_COMPONENTS=$(echo "${NEW_COMPONENTS}" | jq --arg c "${CA_COMPONENT}" \
              'if any(. == $c) then . else . + [$c] end')
            COMPONENTS_APPLIED=$((COMPONENTS_APPLIED + 1))
            ;;
          remove)
            echo "Removing component '$(_gha_sanitize "${CA_COMPONENT}")'..."
            NEW_COMPONENTS=$(echo "${NEW_COMPONENTS}" | jq --arg c "${CA_COMPONENT}" \
              '[.[] | select(. != $c)]')
            COMPONENTS_APPLIED=$((COMPONENTS_APPLIED + 1))
            ;;
          *)
            echo "::warning::Unknown component action '$(_gha_sanitize "${CA_ACTION}")' for component '$(_gha_sanitize "${CA_COMPONENT}")'"
            ;;
        esac
      done

      # Apply the updated component list to the issue.
      if [[ "${COMPONENTS_APPLIED}" -gt 0 ]]; then
        COMPONENTS_PAYLOAD=$(echo "${NEW_COMPONENTS}" | jq '[.[] | {name: .}]')
        tracker_set_components "${COMPONENTS_PAYLOAD}"

        COMMENT="${COMMENT}

---
**Components:** ${COMPONENT_REASON}"
      fi
    fi
  else
    echo "Ignoring component_actions — not supported on ${FULLSEND_TRACKER} tracker"
  fi
fi

# --- Apply deferred label (must be last label mutation) ---

if [[ "${DEFERRED_LABEL}" == "ready-to-code" ]]; then
  # Re-check skip labels (#2076): label_actions may have added one since the
  # earlier guard ran. A skip label, or labels that cannot be read, withhold
  # promotion; the issue still gets triaged.
  skip_rc=0
  SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' after label_actions — not promoting to ready-to-code"
    DEFERRED_LABEL="triaged"
  elif [[ "${skip_rc}" -ne 1 ]]; then
    echo "::warning::Cannot read the issue labels to re-check skip labels — not promoting to ready-to-code"
    DEFERRED_LABEL="triaged"
  fi
fi

if [[ -n "${DEFERRED_LABEL}" ]]; then
  echo "Applying deferred label '${DEFERRED_LABEL}'..."
  # forge_ensure_label creates the label via `gh` against REPO. On Jira, REPO
  # is a project key, not an OWNER/REPO, and Jira has no label registry to
  # create into — any string is already a valid label.
  if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
    forge_ensure_label "${DEFERRED_LABEL}"
  fi
  tracker_add_label "${DEFERRED_LABEL}"
fi

if [[ -n "${JIRA_UNAPPLIED}" ]]; then
  COMMENT="${COMMENT}

---
**Not applied in Jira:**${JIRA_UNAPPLIED}"
fi

# --- Append action-hints footer (sufficient only) ---

if [[ "${ACTION}" == "sufficient" ]]; then
  if [[ "${DEFERRED_LABEL}" == "ready-to-code" ]]; then
    NEXT_STEPS='- The `ready-to-code` label was applied and a code agent was dispatched. No command is needed.
- Use `/fs-code <your instruction>` only if you want to start over with different instructions. This can cancel the current code run.'
  else
    NEXT_STEPS='- `/fs-code` — agent creates a PR to implement this issue
- `/fs-code <your instruction>` — agent implements with your specific guidance'
  fi
  COMMENT="${COMMENT}

---
**Next steps:**
${NEXT_STEPS}"
fi

# --- Post comment ---

# Only the post-script's own state marker may be live in a triage comment.
# With a state, everything after the agent's comment is the footers: the
# lists go between the two, and the readable text is held to the cap.
if [[ -n "${TRIAGE_STATE}" ]]; then
  # A literal split by length: the agent's text is never used as a pattern.
  if [[ "${COMMENT:0:${#AGENT_COMMENT}}" != "${AGENT_COMMENT}" ]]; then
    echo "::error::the comment no longer starts with the agent's comment; cannot place the cause lists"
    exit 1
  fi
  FOOTER="${COMMENT:${#AGENT_COMMENT}}"
  NEUTRAL_AGENT=$(triage_state_neutralize "${AGENT_COMMENT}") || exit 1
  NEUTRAL_FOOTER=$(triage_state_neutralize "${FOOTER}") || exit 1
  COMMENT=$(triage_state_compose "${TRIAGE_STATE}" "${NEUTRAL_AGENT}" "${NEUTRAL_FOOTER}") || exit 1
  if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
    COMMENT="${COMMENT}

$(triage_state_marker "${TRIAGE_STATE}")"
  fi
else
  COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1
fi

echo "Posting comment..."
if [[ "${ACTION}" == "sufficient" ]]; then
  tracker_post_sticky_comment "${COMMENT}" "${TRIAGE_MARKER}"
  # On Jira the state is a property of the comment, set after it is posted.
  if [[ -n "${TRIAGE_STATE}" && "${FULLSEND_TRACKER}" == "jira" ]]; then
    tracker_store_triage_state "${TRIAGE_STATE}" "${TRIAGE_MARKER}"
  fi
elif [[ "${ACTION}" == "in-progress" ]]; then
  tracker_post_sticky_comment "${COMMENT}" "<!-- fullsend:triage-in-progress -->"
else
  tracker_post_comment "${COMMENT}"
fi

# --- Post-action: close issues ---

if [[ "${ACTION}" == "duplicate" ]]; then
  tracker_close_issue "duplicate"
fi

if [[ "${ACTION}" == "not-planned" ]]; then
  tracker_close_issue "not planned"
fi

if [[ "${ACTION}" == "completed" ]]; then
  tracker_close_issue "completed"
fi

if [[ "${ACTION}" == "split" ]]; then
  tracker_close_issue "completed"
fi

echo "Post-triage complete."
