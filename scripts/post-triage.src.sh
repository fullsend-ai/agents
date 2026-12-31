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
# Issue creation, moves and label changes go through `fullsend issues
# create`, `move`, `add-label` and `remove-label`, which enforce the effective
# allowed_targets policy (see lib/issues-cli.lib.sh). A refused destination is
# reported and the run continues; other failures stay visible.
#
# IMPORTANT: Label changes must not use issue edit commands. On GitHub,
# gh issue edit uses PATCH /issues/{number} which fires issues.edited,
# re-triggering the triage dispatch in the shim workflow. The CLI label
# commands use the labels API (POST/DELETE /issues/{number}/labels), which
# only fires issues.labeled/issues.unlabeled, avoiding the re-triage loop.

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
# shellcheck source=lib/label-guard.lib.sh
source "${SCRIPT_DIR}/lib/label-guard.lib.sh"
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

# The triaged issue's repository is the source repository the CLI always
# allows (lib/issues-cli.lib.sh).
# shellcheck disable=SC2034 # read by issues_cli
ISSUES_CLI_SOURCE_REPO="${REPO}"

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
is_control_label() {
  label_is_reserved_or_legacy_control "$1"
}

# Compatibility readers must clear both spellings before canonical writers
# roll out. Keep the existing branch-specific reset sets; bare taxonomy is operator-owned.
triage_remove_control_label() {
  local label="$1" canonical
  case "${label}" in
    ready-to-code) canonical="fs:code:ready" ;;
    pr-open) canonical="fs:code:pr-open" ;;
    ready-for-triage) canonical="fs:triage:ready" ;;
    bug|documentation|feature) canonical="fs:triage:category/${label}" ;;
    *) canonical="fs:triage:${label}" ;;
  esac
  # Bare taxonomy may belong to humans; only the operator can migrate it.
  case "${label}" in
    bug|documentation|feature|question|duplicate) ;;
    *) tracker_remove_label "${label}" || return 1 ;;
  esac
  tracker_remove_label "${canonical}"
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
triage_remove_control_label "triaged"

# Classification updates the Jira tracker could not apply. Jira users do not
# see workflow annotations, so these are also listed in the Jira comment
# instead of being dropped with only a log warning.
JIRA_UNAPPLIED=""
note_jira_unapplied() {
  [[ "${FULLSEND_TRACKER}" == "jira" ]] || return 0
  JIRA_UNAPPLIED="${JIRA_UNAPPLIED}
- $1"
}

# --- Issues that could not be created (prerequisites and split) ---

# Hints shown above the collapsed entries for issues that were not created.
DENIED_CREATES_HINT="**Not created: destination not allowed** (file manually, or add the destination to the \`allowed_targets\` of the tracker connection in config.yaml):"
FAILED_CREATES_HINT="**Could not create automatically** (file manually; see the post-triage logs for the error):"

# not_created_entry KIND TARGET TITLE BODY — print a collapsed comment entry
# for an issue that was not created, so a human can file it.
not_created_entry() {
  printf '\n<details>\n<summary>%s: %s — %s</summary>\n\n%s\n\n</details>' "$1" "$2" "$3" "$4"
}

case "${ACTION}" in
  insufficient)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'insufficient' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:needs-info"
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
    triage_remove_control_label "blocked"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:duplicate"
    ;;

  prerequisites)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'prerequisites' but no comment provided" >&2
      exit 1
    fi

    # Process create entries: create issues, collect URLs.
    CREATE_COUNT=$(jq '.prerequisites.create // [] | length' "${RESULT_FILE}")
    CREATED_URLS=""
    DENIED_CREATES=""
    FAILED_CREATES=""

    for i in $(seq 0 $((CREATE_COUNT - 1))); do
      TARGET_REPO=$(jq -r ".prerequisites.create[${i}].repo" "${RESULT_FILE}")
      ISSUE_TITLE=$(jq -r ".prerequisites.create[${i}].title" "${RESULT_FILE}")
      ISSUE_BODY=$(jq -r ".prerequisites.create[${i}].body" "${RESULT_FILE}")

      echo "Creating prerequisite issue in $(_gha_sanitize "${TARGET_REPO}")..."
      CREATE_RC=0
      CREATED_JSON=$(tracker_create_issue "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}") || CREATE_RC=$?
      if [[ ${CREATE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
        echo "::warning::Did not create issue in '$(_gha_sanitize "${TARGET_REPO}")' — destination not allowed (see stderr for details)"
        DENIED_CREATES="${DENIED_CREATES}$(not_created_entry "Prerequisite" "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}")"
        continue
      elif [[ ${CREATE_RC} -ne 0 ]]; then
        echo "::warning::Failed to create issue in '$(_gha_sanitize "${TARGET_REPO}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}$(not_created_entry "Prerequisite" "${TARGET_REPO}" "${ISSUE_TITLE}" "${ISSUE_BODY}")"
        continue
      fi
      CREATED_URL=$(jq -r '.url' <<<"${CREATED_JSON}")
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

    if [[ -n "${DENIED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${DENIED_CREATES_HINT}
${DENIED_CREATES}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${FAILED_CREATES_HINT}
${FAILED_CREATES}"
    fi

    triage_remove_control_label "ready-to-code"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:blocked"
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

    triage_remove_control_label "blocked"
    triage_remove_control_label "ready-to-code"
    triage_remove_control_label "needs-info"
    tracker_add_label "fs:code:pr-open" "An open PR already addresses this issue" "D4C5F9"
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

    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"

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
        echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' — not promoting to fs:code:ready"
        AUTO_CODE_ALLOWED=false
      elif [[ "${skip_rc}" -ne 1 ]]; then
        echo "::warning::Cannot read the issue labels to check for skip labels — not promoting to fs:code:ready"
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
        echo "Applying fs:triage:triaged label (workflow changes required)..."
        tracker_add_label "fs:triage:triaged"
        WORKFLOW_BLOCKED=true
      fi
    fi
    # Clear stale category labels from a prior triage run so a re-categorized
    # issue never carries two conflicting category labels (#1725). These are
    # control labels, so label_actions cannot remove them. Skip the current
    # category's own label to avoid remove/re-add churn.
    for category_label in bug documentation feature; do
      if [[ "${category_label}" != "${CATEGORY}" ]]; then
        triage_remove_control_label "${category_label}"
      fi
    done
    case "${CATEGORY}" in
      bug)
        echo "Applying fs:triage:category/bug label..."
        tracker_add_label "fs:triage:category/bug"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      documentation)
        echo "Applying fs:triage:category/documentation label..."
        tracker_add_label "fs:triage:category/documentation"
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      performance)
        if [[ "${WORKFLOW_BLOCKED}" != "true" ]] && [[ "${AUTO_CODE_ALLOWED}" == "true" ]]; then
          echo "Deferring fs:code:ready label (${CATEGORY}) until after label_actions..."
          DEFERRED_LABEL="fs:code:ready"
        elif [[ "${WORKFLOW_BLOCKED}" != "true" ]]; then
          echo "Applying fs:triage:triaged label (auto-code disabled for ${CATEGORY})..."
          tracker_add_label "fs:triage:triaged"
        fi
        ;;
      feature)
        echo "Applying fs:triage:category/feature + fs:triage:triaged labels..."
        tracker_add_label "fs:triage:category/feature"
        tracker_add_label "fs:triage:triaged"
        ;;
      *)
        echo "Applying fs:triage:triaged label (${CATEGORY})..."
        tracker_add_label "fs:triage:triaged"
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
    DENIED_CREATES=""
    FAILED_CREATES=""
    FAILED_DISPATCHES=""
    for i in $(seq 0 $((SUB_ISSUE_COUNT - 1))); do
      SUB_TITLE=$(jq -r ".sub_issues[${i}].title" "${RESULT_FILE}")
      SUB_BODY=$(jq -r ".sub_issues[${i}].body" "${RESULT_FILE}")
      TARGET_REPO=$(jq -r ".sub_issues[${i}].repo // empty" "${RESULT_FILE}")
      TARGET_REPO="${TARGET_REPO:-${REPO}}"

      SAFE_TITLE="${SUB_TITLE//$'\n'/ }"
      SAFE_TITLE="${SAFE_TITLE//::/-}"

      echo "Creating sub-issue ${i}: $(_gha_sanitize "${SAFE_TITLE}") (repo: $(_gha_sanitize "${TARGET_REPO}"))..."
      CREATE_RC=0
      CREATED_JSON=$(tracker_create_issue "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}") || CREATE_RC=$?
      if [[ ${CREATE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
        echo "::warning::Did not create sub-issue '$(_gha_sanitize "${SAFE_TITLE}")' in '$(_gha_sanitize "${TARGET_REPO}")' — destination not allowed (see stderr for details)"
        DENIED_CREATES="${DENIED_CREATES}$(not_created_entry "Sub-issue" "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}")"
        continue
      elif [[ ${CREATE_RC} -ne 0 ]]; then
        echo "::warning::Failed to create sub-issue '$(_gha_sanitize "${SAFE_TITLE}")' (see stderr for details)"
        FAILED_CREATES="${FAILED_CREATES}$(not_created_entry "Sub-issue" "${TARGET_REPO}" "${SUB_TITLE}" "${SUB_BODY}")"
        continue
      fi
      CREATED_URL=$(jq -r '.url' <<<"${CREATED_JSON}")
      CREATED_NUMBER=$(jq -r '.number' <<<"${CREATED_JSON}")
      echo "Created: ${CREATED_URL}"
      CREATED_URLS="${CREATED_URLS}
- ${CREATED_URL}"

      # Queue the sub-issue for triage, after the create so the label event
      # starts the run. A dispatch failure must not prevent other sub-issues
      # from being created or dispatched (#1123).
      echo "Dispatching triage for sub-issue: $(_gha_sanitize "${CREATED_URL}")"
      if ! tracker_dispatch_triage "${TARGET_REPO}" "${CREATED_NUMBER}" "${CREATED_URL}"; then
        FAILED_DISPATCHES="${FAILED_DISPATCHES}
- ${CREATED_URL}"
      fi
    done

    # When no sub-issue was created the issue was not actually split: report
    # the refused/failed entries and finish the remaining post-processing, but
    # keep the original issue open (see the close step below).
    if [[ -z "${CREATED_URLS}" ]]; then
      echo "::warning::No sub-issue was created — not closing the original issue"
      COMMENT="${COMMENT}

**Not split: no sub-issue could be created.** The original issue stays open."
    else
      COMMENT="${COMMENT}

**Split into:**${CREATED_URLS}"
      # On Jira the poller drops the create, as it drops every event of
      # fullsend's own account except a label it adds, and whether that
      # label starts triage depends on the repository's Jira setup (fullsend
      # ADR 0172). A label that starts a run comes off as the run starts
      # (fullsend ADR 0096). Until then it stays on, and it also stays on
      # when fullsend cannot remove it, so the note asks for the label again
      # only after 30 minutes, and only where triage has not commented.
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        COMMENT="${COMMENT}

Where labels that triage adds can start triage (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the \`fs:triage:ready\` label that triage adds to a new issue starts triage there within a few minutes and comes off the issue as the run starts. If a new issue still has the label 30 minutes later and triage has not commented on it, remove the label and add it again."
      fi
    fi

    if [[ -n "${DENIED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${DENIED_CREATES_HINT}
${DENIED_CREATES}"
    fi

    if [[ -n "${FAILED_CREATES}" ]]; then
      COMMENT="${COMMENT}

${FAILED_CREATES_HINT}
${FAILED_CREATES}"
    fi

    if [[ -n "${FAILED_DISPATCHES}" ]]; then
      DISPATCH_RETRY_HINT="run \`/fs-triage\` manually on these issues"
      # On Jira a label is how to ask for triage (fullsend ADR 0096). A failed
      # dispatch may still have added the label, which can then start triage
      # (see the note above). Adding a label that an issue already has
      # changes nothing, so the hint asks for a plain add on each issue that
      # triage has not commented on.
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        DISPATCH_RETRY_HINT="add the \`fs:triage:ready\` label to each of these issues that triage has not commented on"
      fi
      COMMENT="${COMMENT}

**Triage dispatch failed** (${DISPATCH_RETRY_HINT}):
${FAILED_DISPATCHES}"
    fi

    # Only clear workflow labels when the split really happened; otherwise the
    # issue keeps its current state. Clear both legacy and canonical spellings.
    if [[ -n "${CREATED_URLS}" ]]; then
      triage_remove_control_label "blocked"
      triage_remove_control_label "needs-info"
      triage_remove_control_label "ready-to-code"
      triage_remove_control_label "pr-open"
    fi
    ;;

  move)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'move' but no comment provided" >&2
      exit 1
    fi

    # move_to.target is untrusted agent output. The CLI checks allowed_targets
    # for the move. Here we only reject values that cannot be a move
    # on this tracker (a GitHub/GitLab path, or a Jira project key).
    MOVE_TARGET=$(jq -r '.move_to.target // empty' "${RESULT_FILE}")
    if [[ -z "${MOVE_TARGET}" ]]; then
      echo "ERROR: action is 'move' but no move_to.target provided" >&2
      exit 1
    fi
    if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
      if [[ ! "${MOVE_TARGET}" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
        echo "ERROR: move_to.target '$(_gha_sanitize "${MOVE_TARGET}")' is not a Jira project key" >&2
        exit 1
      fi
    elif [[ ! "${MOVE_TARGET}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]] \
        || [[ "${MOVE_TARGET}" =~ (^|/)\.{1,2}(/|$) ]]; then
      echo "ERROR: move_to.target '$(_gha_sanitize "${MOVE_TARGET}")' is not a GitHub owner/repo or GitLab project path" >&2
      exit 1
    fi
    if [[ "$(printf '%s' "${MOVE_TARGET}" | tr '[:upper:]' '[:lower:]')" \
        == "$(printf '%s' "${REPO}" | tr '[:upper:]' '[:lower:]')" ]]; then
      echo "ERROR: move_to.target is the issue's own repository or project (${REPO})" >&2
      exit 1
    fi

    echo "Moving issue to $(_gha_sanitize "${MOVE_TARGET}")..."
    MOVE_RC=0
    MOVED_JSON=$(tracker_move_issue "${MOVE_TARGET}") || MOVE_RC=$?
    if [[ ${MOVE_RC} -eq ${ISSUES_CLI_DENIED_RC} ]]; then
      if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
        echo "::warning::Did not move issue to '$(_gha_sanitize "${MOVE_TARGET}")' — source or destination refused (see stderr for details)"
        COMMENT="${COMMENT}

**Not moved: source or destination refused.** See the post-triage logs for the reason. Check Jira permissions and whether \`allowed_targets.projects\` allows both the source and \`${MOVE_TARGET}\`. The issue stays open."
      else
        echo "::warning::Did not move issue to '$(_gha_sanitize "${MOVE_TARGET}")' — destination not allowed (see stderr for details)"
        COMMENT="${COMMENT}

**Not moved: destination \`${MOVE_TARGET}\` not allowed** (move the issue manually, or add the destination to the \`allowed_targets\` of the tracker connection in config.yaml). The issue stays open."
      fi
    elif [[ ${MOVE_RC} -ne 0 ]]; then
      # Jira also returns 1 for permanent failures (sub-tasks and issues
      # with security levels). Don't promise that a retry can finish them.
      MOVE_FAILURE_HINT="See the post-triage logs for the reason."
      if [[ "${FULLSEND_TRACKER}" != "jira" ]]; then
        MOVE_FAILURE_HINT+=" Run \`/fs-triage\` to retry; the move resumes where it stopped instead of opening a second issue."
      fi
      echo "ERROR: failed to move issue to '$(_gha_sanitize "${MOVE_TARGET}")' (fullsend issues move exited ${MOVE_RC})" >&2
      # This early exit skips the neutralize the tail applies, so escape the
      # agent text here: the comment is posted under the run-scoped sticky
      # marker and passes every step 2e trust check.
      COMMENT=$(triage_state_neutralize "${COMMENT}") || exit 1
      if ! tracker_post_comment "${COMMENT}

**Move failed:** the move to \`${MOVE_TARGET}\` did not complete. ${MOVE_FAILURE_HINT}"; then
        echo "::warning::Failed to post the move failure comment"
      fi
      exit 1
    else
      MOVED_URL=$(jq -r '.dest_url' <<<"${MOVED_JSON}")
      echo "Moved: $(_gha_sanitize "${MOVED_URL}")"
      COMMENT="${COMMENT}

**Moved to:** ${MOVED_URL}"
      # The CLI has already linked and closed the source. Jira workflows
      # can make it read-only, so cleanup must not turn success into failure.
      for control in blocked needs-info ready-to-code pr-open; do
        if [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
          triage_remove_control_label "${control}" || echo "::warning::Moved issue but could not clear ${control} on the closed Jira source"
        else
          triage_remove_control_label "${control}"
        fi
      done
    fi
    ;;

  question)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'question' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:question"
    ;;

  not-planned)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'not-planned' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:not-planned"
    ;;

  completed)
    if [[ -z "${COMMENT}" ]]; then
      echo "ERROR: action is 'completed' but no comment provided" >&2
      exit 1
    fi
    triage_remove_control_label "blocked"
    triage_remove_control_label "needs-info"
    triage_remove_control_label "pr-open"
    tracker_add_label "fs:triage:completed"
    ;;

  *)
    echo "ERROR: unknown action '${ACTION}' — this may be a newer action that post-triage.sh does not handle yet" >&2
    exit 1
    ;;
esac

# A move is terminal. Never apply classification edits to the source or
# reinterpret them in a different project, even if the agent supplied them.

HAS_LABEL_ACTIONS=$(jq 'has("label_actions")' "${RESULT_FILE}")
if [[ "${ACTION}" != "move" && "${HAS_LABEL_ACTIONS}" == "true" ]]; then
  LABEL_REASON=$(jq -r '.label_actions.reason' "${RESULT_FILE}")
  LABEL_COUNT=$(jq '.label_actions.actions | length' "${RESULT_FILE}")

  echo "Processing ${LABEL_COUNT} label action(s)..."

  LABELS_APPLIED=0
  for i in $(seq 0 $((LABEL_COUNT - 1))); do
    LA_ACTION=$(jq -r ".label_actions.actions[${i}].action" "${RESULT_FILE}")
    LA_LABEL=$(jq -r ".label_actions.actions[${i}].label" "${RESULT_FILE}")

    # Validate label name to prevent path injection from untrusted agent output.
    if label_has_edge_whitespace "${LA_LABEL}" || label_has_double_colon "${LA_LABEL}" \
        || [[ ! "${LA_LABEL}" =~ ^[a-zA-Z0-9._/:\ +\-]+$ ]]; then
      echo "::warning::Refused label '$(_gha_sanitize "${LA_LABEL}")' -- contains invalid characters"
      continue
    fi

    if is_control_label "${LA_LABEL}"; then
      echo "::warning::Refused to $(_gha_sanitize "${LA_ACTION}") control label '$(_gha_sanitize "${LA_LABEL}")' -- control labels are managed by the triage pipeline"
      continue
    fi

    case "${LA_ACTION}" in
      add)
        echo "Adding label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_add_existing_label "${LA_LABEL}"
        if [[ "${TRIAGE_LABEL_SKIPPED}" == "true" ]]; then
          echo "::warning::Skipping label '$(_gha_sanitize "${LA_LABEL}")' -- does not exist in repo (will not auto-create)"
          note_jira_unapplied "Label \`${LA_LABEL}\` was not added: it is not in use on this Jira site, and labels are not auto-created."
          continue
        fi
        [[ "${TRIAGE_LABEL_DENIED}" == "true" ]] || LABELS_APPLIED=$((LABELS_APPLIED + 1))
        ;;
      remove)
        echo "Removing label '$(_gha_sanitize "${LA_LABEL}")'..."
        tracker_remove_label "${LA_LABEL}"
        [[ "${TRIAGE_LABEL_DENIED}" == "true" ]] || LABELS_APPLIED=$((LABELS_APPLIED + 1))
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

# --- Process component_actions ---

# Only Jira has project components. The fullsend CLI reports any other
# tracker as unsupported (ISSUES_CLI_UNSUPPORTED_RC), so the actions are
# skipped there. Each change adds or removes one component, keeping the
# issue's other components, including ones changed concurrently.
HAS_COMPONENT_ACTIONS=$(jq 'has("component_actions")' "${RESULT_FILE}")
if [[ "${ACTION}" != "move" && "${HAS_COMPONENT_ACTIONS}" == "true" ]]; then
  COMPONENT_REASON=$(jq -r '.component_actions.reason' "${RESULT_FILE}")
  COMPONENT_COUNT=$(jq '.component_actions.actions | length' "${RESULT_FILE}")

  echo "Processing ${COMPONENT_COUNT} component action(s)..."

  COMPONENTS_RC=0
  tracker_check_components || COMPONENTS_RC=$?
  if [[ "${COMPONENTS_RC}" -eq "${ISSUES_CLI_UNSUPPORTED_RC}" ]]; then
    echo "Ignoring component_actions — not supported on ${FULLSEND_TRACKER} tracker"
  elif [[ "${COMPONENTS_RC}" -ne 0 ]] || ! CURRENT_COMPONENTS=$(tracker_get_components); then
    # Without the current components, a change that is already in place
    # would be reported as made, so none is attempted.
    echo "::warning::Failed to read components — skipping component changes"
    note_jira_unapplied "Component changes were not applied: the issue's current components could not be read."
  else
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
        add|remove) ;;
        *)
          echo "::warning::Unknown component action '$(_gha_sanitize "${CA_ACTION}")' for component '$(_gha_sanitize "${CA_COMPONENT}")'"
          continue
          ;;
      esac

      # A change already in place is not made again or reported as applied.
      CA_PRESENT=$(jq --arg c "${CA_COMPONENT}" 'any(.[]; . == $c)' <<<"${CURRENT_COMPONENTS}")
      if [[ "${CA_ACTION}" == "add" && "${CA_PRESENT}" == "true" ]]; then
        echo "Component '$(_gha_sanitize "${CA_COMPONENT}")' is already on the issue"
        continue
      fi
      if [[ "${CA_ACTION}" == "remove" && "${CA_PRESENT}" != "true" ]]; then
        echo "Component '$(_gha_sanitize "${CA_COMPONENT}")' is not on the issue"
        continue
      fi

      if [[ "${CA_ACTION}" == "add" ]]; then
        echo "Adding component '$(_gha_sanitize "${CA_COMPONENT}")'..."
      else
        echo "Removing component '$(_gha_sanitize "${CA_COMPONENT}")'..."
      fi
      tracker_change_component "${CA_ACTION}" "${CA_COMPONENT}"
      case "${TRIAGE_COMPONENT_RESULT}" in
        changed)
          if [[ "${CA_ACTION}" == "add" ]]; then
            CURRENT_COMPONENTS=$(jq -c --arg c "${CA_COMPONENT}" '. + [$c]' <<<"${CURRENT_COMPONENTS}")
          else
            CURRENT_COMPONENTS=$(jq -c --arg c "${CA_COMPONENT}" '[.[] | select(. != $c)]' <<<"${CURRENT_COMPONENTS}")
          fi
          COMPONENTS_APPLIED=$((COMPONENTS_APPLIED + 1))
          ;;
        denied)
          if [[ "${CA_ACTION}" == "add" ]]; then
            note_jira_unapplied "Component \`${CA_COMPONENT}\` was not added: refused by the Jira connection's \`allowed_targets\` or by Jira."
          else
            note_jira_unapplied "Component \`${CA_COMPONENT}\` was not removed: refused by the Jira connection's \`allowed_targets\` or by Jira."
          fi
          ;;
        unsupported)
          echo "Ignoring component_actions — not supported on ${FULLSEND_TRACKER} tracker"
          break
          ;;
      esac
    done

    # Append the component reason only if at least one change was made.
    if [[ "${COMPONENTS_APPLIED}" -gt 0 ]]; then
      COMMENT="${COMMENT}

---
**Components:** ${COMPONENT_REASON}"
    fi
  fi
fi

# --- Apply deferred label (must be last label mutation) ---

if [[ "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
  # Re-check skip labels (#2076): label_actions may have added one since the
  # earlier guard ran. A skip label, or labels that cannot be read, withhold
  # promotion; the issue still gets triaged.
  skip_rc=0
  SKIP_LABEL="$(triage_find_skip_label)" || skip_rc=$?
  if [[ "${skip_rc}" -eq 0 ]]; then
    echo "::notice::Issue carries skip label '$(_gha_sanitize "${SKIP_LABEL}")' after label_actions — not promoting to fs:code:ready"
    DEFERRED_LABEL="fs:triage:triaged"
  elif [[ "${skip_rc}" -ne 1 ]]; then
    echo "::warning::Cannot read the issue labels to re-check skip labels — not promoting to fs:code:ready"
    DEFERRED_LABEL="fs:triage:triaged"
  fi
fi

if [[ -n "${DEFERRED_LABEL}" ]]; then
  echo "Applying deferred label '${DEFERRED_LABEL}'..."
  # A missing dispatch label is created with its description and color; any
  # other deferred label gets the tracker's defaults.
  DEFERRED_DESCRIPTION="" DEFERRED_COLOR=""
  DEFERRED_META=$(_labels_mandatory_defaults | awk -F'\t' -v name="${DEFERRED_LABEL}" '$1 == name')
  if [[ -n "${DEFERRED_META}" ]]; then
    IFS=$'\t' read -r _ DEFERRED_DESCRIPTION DEFERRED_COLOR <<< "${DEFERRED_META}"
  fi
  tracker_add_label "${DEFERRED_LABEL}" "${DEFERRED_DESCRIPTION}" "${DEFERRED_COLOR}"
  # A refused label was not applied, so the footer must not claim it was.
  if [[ "${TRIAGE_LABEL_DENIED}" == "true" ]]; then
    DEFERRED_LABEL=""
  fi
fi

if [[ -n "${TRIAGE_DENIED_LABELS}" ]]; then
  COMMENT="${COMMENT}

---
**Label changes not made** (refused by the tracker connection's \`allowed_targets\` or by the tracker):${TRIAGE_DENIED_LABELS}"
fi

if [[ -n "${JIRA_UNAPPLIED}" ]]; then
  COMMENT="${COMMENT}

---
**Not applied in Jira:**${JIRA_UNAPPLIED}"
fi

# --- Append action-hints footer (sufficient only) ---

if [[ "${ACTION}" == "sufficient" ]]; then
  if [[ "${FULLSEND_TRACKER}" == "jira" && "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
    # On Jira a label is how to ask for the code agent (fullsend ADR 0096).
    # Whether the fs:code:ready that triage added starts it depends on the
    # repository's Jira setup (fullsend ADR 0172). A label that starts a run
    # comes off as the run starts. Until then it stays on, and it also stays
    # on when fullsend cannot remove it. On a GitLab target the run also
    # waits for an earlier code run on the issue. So the footer asks for the
    # label again only if it is still on 30 minutes later, with no earlier
    # code run going in the last 30 minutes and no comment from the code
    # agent since the triage comment.
    NEXT_STEPS='- Triage added the `fs:code:ready` label. Where labels that triage adds can start the code agent (see [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add) in the fullsend guide), the code agent starts within a few minutes, and the label comes off the issue as the run starts.
- If the issue still has the label 30 minutes later, the code agent has not commented since this comment, and no earlier code run is still going or ended less than 30 minutes ago ([check whether it has ended](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#check-whether-a-code-run-has-ended); run-status comments from triage do not count), remove the label and add it again to have the code agent open a pull request for this issue. If there is such a run, wait until 30 minutes after it ends: on a GitLab target, a code run that this label asked for waits for it, with the label still on.'
  elif [[ "${FULLSEND_TRACKER}" == "jira" ]]; then
    NEXT_STEPS='- Add the `fs:code:ready` label to have the code agent open a pull request for this issue. If the issue already has the label, remove it and add it again.'
  elif [[ "${DEFERRED_LABEL}" == "fs:code:ready" ]]; then
    NEXT_STEPS='- The `fs:code:ready` label was applied and a code agent was dispatched. No command is needed.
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
  tracker_post_marked_comment "${COMMENT}" "${TRIAGE_MARKER}"
  # On Jira the state is a property of the comment, set after it is posted.
  if [[ -n "${TRIAGE_STATE}" && "${FULLSEND_TRACKER}" == "jira" ]]; then
    tracker_store_triage_state "${TRIAGE_STATE}" "${TRIAGE_MARKER}"
  fi
elif [[ "${ACTION}" == "in-progress" ]]; then
  tracker_post_marked_comment "${COMMENT}" "<!-- fullsend:triage-in-progress -->"
elif [[ "${ACTION}" == "move" && "${FULLSEND_TRACKER}" == "jira" && ${MOVE_RC} -eq 0 ]]; then
  # Some workflows also disallow comments once the source is closed.
  tracker_post_comment "${COMMENT}" || echo "::warning::Moved issue but could not post the destination link on the closed Jira source"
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

if [[ "${ACTION}" == "split" && -n "${CREATED_URLS}" ]]; then
  tracker_close_issue "completed"
fi

echo "Post-triage complete."
