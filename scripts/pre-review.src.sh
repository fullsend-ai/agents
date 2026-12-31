#!/usr/bin/env bash
# pre-review.sh — Validate review inputs before the agent runs.
#
# Runs on the host via the harness pre_script mechanism.
#
# Required environment variables (set by the harness forge section):
#   PR_URL         — HTML URL of the PR/MR
#   FULLSEND_FORGE — "github" or "gitlab"
#
# Optional environment variables:
#   REVIEW_TOKEN        — token for PR state checks and comments
#   REVIEW_SKIP_AUTHORS — comma-separated author list to skip
#   PRIOR_REVIEW_FILE   — prior sticky review body; rewritten to validated JSON
#   PRIOR_REVIEW_PROVENANCE — authenticated provenance for the prior review
#   PRIOR_REVIEW_SHA    — head SHA the prior review evaluated
#   REVIEW_PROTECTED_PATHS — protected path prefixes; resolved and staged
#                         for the agent (see below)
#   RUNNER_TEMP         — directory the resolved protected paths are staged in
#   PRIOR_RISK_FILE     — prior risk-assessment comment; rewritten to the
#                         bot-role-verified comment JSON, or emptied
#
# A closed/merged PR, a REVIEW_SKIP_AUTHORS author, or a push re-review of a
# cleanly approved PR with an unchanged file set writes skipped=true via the
# pre-script output protocol, so fullsend run stops before the sandbox.
set -euo pipefail

: "${PR_URL:?PR_URL must be set}"
: "${FULLSEND_FORGE:?FULLSEND_FORGE must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/prescript-output.lib.sh
source "${SCRIPT_DIR}/lib/prescript-output.lib.sh"
# shellcheck source=lib/review-ops.lib.sh
source "${SCRIPT_DIR}/lib/review-ops.lib.sh"
# shellcheck source=lib/review-categories.lib.sh
source "${SCRIPT_DIR}/lib/review-categories.lib.sh"
# shellcheck source=lib/review-protected-paths.lib.sh
source "${SCRIPT_DIR}/lib/review-protected-paths.lib.sh"

forge_validate_pr_url
echo "::notice::🔗 Review target: $(_gha_sanitize "${PR_URL}")"
forge_parse_pr_url

echo "Input validation passed:"
echo "  PR_NUMBER=${PR_NUMBER}"
echo "  REPO=${REPO}"
echo "  PR_URL=${PR_URL}"

# ---------------------------------------------------------------------------
# Resolve REVIEW_PROTECTED_PATHS with the resolver post-review enforces with
# and stage the result for the agent: harness/review.yaml copies
# ${RUNNER_TEMP}/fullsend-review-protected-paths.json into the sandbox as
# /sandbox/workspace/protected-paths.json. The file is
# {"status": "active"|"disabled"|"unset"|"invalid", "paths": [...]}. Done
# before any exit that still runs the agent. A stale file from an earlier run
# on the same runner is removed first; when nothing is staged the agent finds
# no file and treats the list as unknown.
# ---------------------------------------------------------------------------
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  PROTECTED_PATHS_FILE="${RUNNER_TEMP}/fullsend-review-protected-paths.json"
  rm -f "${PROTECTED_PATHS_FILE}"
  resolve_review_protected_paths
  # Write to a temp file in the same directory and rename it into place, so a
  # concurrent host_files copy sees either no file or complete JSON.
  PROTECTED_PATHS_TMP="$(mktemp "${PROTECTED_PATHS_FILE}.XXXXXX" 2>/dev/null || true)"
  if [[ -n "${PROTECTED_PATHS_TMP}" ]] \
    && review_protected_paths_json > "${PROTECTED_PATHS_TMP}" \
    && chmod 644 "${PROTECTED_PATHS_TMP}" \
    && mv -f "${PROTECTED_PATHS_TMP}" "${PROTECTED_PATHS_FILE}"; then
    echo "Protected paths staged: status=${REVIEW_PROTECTED_PATHS_STATUS}, ${#REVIEW_ACTIVE_PROTECTED_PATHS[@]} path(s)"
  else
    rm -f "${PROTECTED_PATHS_TMP:-}" "${PROTECTED_PATHS_FILE}"
    echo "::warning::Could not stage the protected-paths list for the agent"
  fi
  unset PROTECTED_PATHS_TMP
else
  echo "::warning::RUNNER_TEMP is not set — protected-paths list not staged for the agent"
fi

# Assign opaque ids to prior findings that predate the ledger, before the
# sandbox reads this file. Same mint as post-review: f_ plus 16 hex chars
# from /dev/urandom. Existing valid ids are left alone.
mint_missing_prior_ids() {
  local prior_file="$1"
  local missing mint_ids tmp
  missing="$(jq '[.findings[] | select(.id == null)] | length' "${prior_file}")"
  if [[ ! "${missing}" =~ ^[1-9][0-9]*$ ]]; then
    return 0
  fi
  mint_ids="$(
    od -An -N"$((missing * 8))" -tx1 /dev/urandom | tr -d ' \n' | fold -w16 | head -n "${missing}" | sed 's/^/f_/' \
      | jq -R . | jq -sc .
  )"
  tmp="$(mktemp "${prior_file}.mint.XXXXXX")"
  if jq -ce --argjson mints "${mint_ids}" '
    def valid_id: type == "string" and test("^f_[A-Za-z0-9]+$");
    .findings = (
      reduce .findings[] as $f ({out:[], i:0};
        if ($f.id | valid_id) then .out += [$f]
        elif ($mints[.i] | valid_id | not) then error("ran out of finding ids")
        else .out += [$f + {id: $mints[.i]}] | .i += 1
        end
      ) | .out
    )
  ' "${prior_file}" > "${tmp}"; then
    mv "${tmp}" "${prior_file}"
    return 0
  fi
  rm -f "${tmp}"
  return 1
}

# ---------------------------------------------------------------------------
# Replace the human-readable sticky review with a mechanically validated,
# structured projection before host_files copies it into the sandbox. The
# projection is appended by post-review.sh from schema-validated findings.
# Anything missing, malformed, unauthenticated, or projection-invalid fails closed to
# an empty file, which makes the agent perform a full first-review dispatch.
# ---------------------------------------------------------------------------
validate_prior_review_projection() {
  local prior_file="$1"
  local marker marker_version encoded decoded tmp_file
  local -a markers

  tmp_file="$(mktemp "${prior_file}.validated.XXXXXX")"
  # The poster preserves old markers in sticky history. Only the current
  # section can describe the reviewed SHA; history is never a fallback.
  # Comments edited on the forge can come back with CRLF line endings.
  mapfile -t markers < <(awk '/<!-- sticky:history-start -->/{exit} {sub(/\r$/, ""); print}' \
    "${prior_file}" \
    | grep -E '^<!-- fullsend:review-findings-v[12]:[A-Za-z0-9+/=]+ -->$' || true)
  if [[ ${#markers[@]} -ne 1 ]]; then
    : > "${prior_file}"
    rm -f "${tmp_file}"
    echo "::warning::Prior review projection rejected — using full first-review dispatch"
    return
  fi
  marker="${markers[0]}"
  marker_version="${marker#<!-- fullsend:review-findings-v}"
  marker_version="${marker_version%%:*}"
  encoded="${marker#<!-- fullsend:review-findings-v"${marker_version}":}"
  encoded="${encoded% -->}"
  decoded="$(printf '%s' "${encoded}" | base64 --decode 2>/dev/null || true)"

  if printf '%s' "${decoded}" | jq -ce --argjson marker_version "${marker_version}" \
    --argjson allowed_categories "$(review_dimension_categories_json)" '
    def allowed_category: IN($allowed_categories[]);
    def safe_path:
      type == "string" and length > 0 and . != "N/A" and
      test("^[ -~]+$") and
      (test("(^/|/$|//|(^|/)\\.\\.?(/|$)|[\\\\\\r\\n<>])") | not);
    # A persona name. Never checked against the persona manifest, so a
    # persona disabled between rounds keeps its prior ledger.
    def safe_dimension:
      type == "string" and test("^[a-z0-9][a-z0-9-]{0,63}$");
    # A short description of the prior concern, written by post-review from
    # the finding text. It reaches the sandbox only as untrusted data so the
    # model can tell the prior concern apart from another defect at the same
    # place. Bounded, printable ASCII, and no angle brackets, so it cannot
    # close the untrusted-data fence or carry a long payload.
    def safe_summary:
      type == "string" and length > 0 and length <= 160 and
      test("^[ -~]+$") and (test("[<>]") | not);
    .version as $projection_version
    | if (
      type == "object" and
      ((keys - ["version", "action", "findings", "dispositions"]) | length == 0) and
      (.version | IN(1, 2)) and
      .version == $marker_version and
      ((.action == null) or (.action | IN("approve", "request-changes", "comment", "reject"))) and
      (.findings | type == "array") and
      all(.findings[];
        type == "object" and
        ((keys - ["severity", "category", "file", "line", "id", "actionable", "dimension", "summary"]) | length == 0) and
        (.severity | IN("info", "low", "medium", "high", "critical")) and
        (.category | type == "string" and allowed_category) and
        ((.file == null and $projection_version == 2) or (.file | safe_path)) and
        (.line == null or (.line | type == "number" and . > 0 and floor == .)) and
        (.id == null or (.id | type == "string" and test("^f_[A-Za-z0-9]+$"))) and
        (.actionable == null or (.actionable | type == "boolean")) and
        (.dimension == null or ($projection_version == 2 and (.dimension | safe_dimension))) and
        (.summary == null or ($projection_version == 2 and (.summary | safe_summary)))
      ) and
      ([.findings[].id | select(. != null)] | length == (unique | length)) and
      (.dispositions == null or (
        (.dispositions | type == "array") and
        all(.dispositions[];
          type == "object" and
          ((keys - ["id", "status"]) | length == 0) and
          (.id | type == "string" and test("^f_[A-Za-z0-9]+$")) and
          (.status | IN("open", "resolved_by_change", "reclassified", "dismissed_by_human"))
        ) and
        ([.dispositions[].id] | length == (unique | length))
      ))
    ) then {
      version: $projection_version,
      findings: [.findings[] | {
        severity: .severity,
        category: .category,
        file: .file,
        line: .line
      } + (if .id == null then {} else {id: .id} end)
        + (if .actionable == null then {} else {actionable: .actionable} end)
        + (if .dimension == null then {} else {dimension: .dimension} end)
        + (if .summary == null then {} else {summary: .summary} end)]
    } + (if .action == null then {} else {action: .action} end)
    + (if .dispositions == null then {} else {
      dispositions: [.dispositions[] | {id, status}]
    } end) else error("invalid prior review projection") end
  ' > "${tmp_file}"; then
    # Legacy findings (v1 / v2 without id) get an opaque id before the
    # sandbox so this review can write a disposition for them.
    if mint_missing_prior_ids "${tmp_file}"; then
      mv "${tmp_file}" "${prior_file}"
      echo "Prior review projection validated"
    else
      : > "${prior_file}"
      rm -f "${tmp_file}"
      echo "::warning::Prior review projection rejected — using full first-review dispatch"
    fi
  else
    : > "${prior_file}"
    rm -f "${tmp_file}"
    echo "::warning::Prior review projection rejected — using full first-review dispatch"
  fi
}

# Fetch resolved review threads for the final pre-sandbox authorization step
# as rich, verified records eligible for human dismissal. Raw comment text is
# used only on the host to extract finding-id stamps and is never persisted
# or copied into the sandbox.
# Close eligible prior findings before the model sees the ledger. Only exact
# stamped ids are authoritative. High and critical findings remain open.
apply_human_dismissals() {
  local prior_file="$1"
  local dismissals tmp_file

  [[ -s "${prior_file}" ]] || return 0
  dismissals="$(forge_get_human_dismissals)" || dismissals='[]'
  if ! jq -e 'type == "array"' <<< "${dismissals}" >/dev/null 2>&1; then
    dismissals='[]'
  fi

  tmp_file="$(mktemp "${prior_file}.dismissals.XXXXXX")"
  if ! jq --argjson dismissals "${dismissals}" '
    def valid_id: type == "string" and test("^f_[A-Za-z0-9]+$");
    def closed_status: IN("resolved_by_change", "dismissed_by_human");
    ([ $dismissals[]?.finding_ids[]? ] | unique) as $dismissed_ids
    | ([.dispositions[]? | select(.status | closed_status) | .id]) as $closed
    | ([.findings[] | select((.id | valid_id) and (.id as $id | $closed | index($id) == null))]) as $open
    | ([ $open[]
         | . as $finding
         | select((.severity | IN("high", "critical")) | not)
         | select($dismissed_ids | index($finding.id) != null)
         | {id: .id, status: "dismissed_by_human"}
       ]) as $new
    | if ($new | length) == 0 then .
      else .dispositions = ([.dispositions[]? | select(.id as $id | any($new[]; .id == $id) | not)] + $new)
      end
  ' "${prior_file}" > "${tmp_file}"; then
    rm -f "${tmp_file}"
    echo "::warning::Human-dismissal matching failed — keeping prior dispositions unchanged"
    return 0
  fi

  mv "${tmp_file}" "${prior_file}"
}

if [[ -n "${PRIOR_REVIEW_FILE:-}" && -f "${PRIOR_REVIEW_FILE}" ]]; then
  case "${PRIOR_REVIEW_PROVENANCE:-none}" in
    app-verified|bot-verified) validate_prior_review_projection "${PRIOR_REVIEW_FILE}" ;;
    *) : > "${PRIOR_REVIEW_FILE}" ;;
  esac
fi

# Prior risk assessment handoff (#2050): the host file the prior-risk block
# below rewrites and harness/review.yaml's host_files entry both name. No
# runner exports PRIOR_RISK_FILE, so default it to a runner path scoped to
# this CI job (the ${RUNNER_TEMP} pattern of harness/code.yaml: GitLab
# defaults RUNNER_TEMP to /tmp, which concurrent jobs can share, so the job
# identifiers keep one job from replacing or erasing another's file);
# without RUNNER_TEMP or a job identifier (GITHUB_RUN_ID or CI_JOB_ID, the
# _triage_components_dir rule) it stays unset and everything fails closed,
# so a jobless run never shares another's file. Emptied here, before any
# early exit, so stale runner content never reaches the sandbox unverified.
if [[ -z "${PRIOR_RISK_FILE:-}" && -n "${RUNNER_TEMP:-}" ]] &&
  { [[ -n "${GITHUB_RUN_ID:-}" ]] || [[ -n "${CI_JOB_ID:-}" ]]; }; then
  PRIOR_RISK_FILE="${RUNNER_TEMP}/fullsend-review-prior-risk/run-${GITHUB_RUN_ID:-}-${GITHUB_RUN_ATTEMPT:-}-${GITHUB_JOB:-}-${CI_JOB_ID:-}/prior-risk.json"
  mkdir -p -- "$(dirname -- "${PRIOR_RISK_FILE}")" || PRIOR_RISK_FILE=""
fi
if [[ -n "${PRIOR_RISK_FILE:-}" && -f "${PRIOR_RISK_FILE}" ]]; then
  : > "${PRIOR_RISK_FILE}"
fi

# ---------------------------------------------------------------------------
# Check PR state — skip review on merged or closed PRs
# ---------------------------------------------------------------------------
if [[ -z "${REVIEW_TOKEN:-}" ]]; then
  echo "No token available — skipping PR state check"
  exit 0
fi

PR_STATE="$(forge_get_pr_state)"

if [[ -n "${PR_STATE}" && "${PR_STATE}" != "OPEN" ]]; then
  echo "::notice::PR #${PR_NUMBER} is ${PR_STATE} — skipping review"

  STATE_LOWER="$(echo "${PR_STATE}" | tr '[:upper:]' '[:lower:]')"
  COMMENT_BODY="Review skipped — this PR is already **${STATE_LOWER}**.

The \`/fs-review\` command only reviews open PRs/MRs.

<sub>Posted by <a href=\"https://github.com/fullsend-ai/fullsend\">fullsend</a> pre-review check</sub>"

  forge_post_comment "${COMMENT_BODY}" 2>/dev/null || true

  prescript_output "skipped" "true"
  prescript_output "reason" "PR #${PR_NUMBER} is already ${STATE_LOWER}"
  exit 0
fi

# ADR 0002 block 12: clear a stale ready-for-merge at review start, before the
# skip-author exit. post-review re-adds it only when this run approves.
READY_FOR_MERGE_CLEARED="true"
if ! PR_LABELS="$(forge_get_pr_labels)"; then
  echo "::warning::Could not read PR labels — removing ready-for-merge unchecked"
  PR_LABELS=$'ready-for-merge\nfs:review:ready-for-merge'
fi
for merge_label in "ready-for-merge" "fs:review:ready-for-merge"; do
  if grep -qxF "${merge_label}" <<< "${PR_LABELS}"; then
    if forge_remove_label_checked "${merge_label}"; then
      echo "::notice::Removed ${merge_label} from PR #${PR_NUMBER} at review start"
    else
      echo "::warning::Failed to remove ${merge_label} from PR #${PR_NUMBER}"
      READY_FOR_MERGE_CLEARED="false"
    fi
  fi
done

# ---------------------------------------------------------------------------
# Check author skip list — exit early if PR author is in REVIEW_SKIP_AUTHORS
# ---------------------------------------------------------------------------
if [[ -n "${REVIEW_SKIP_AUTHORS:-}" ]]; then
  PR_AUTHOR="$(forge_get_pr_author)"

  if [[ -n "${PR_AUTHOR}" ]]; then
    IFS=',' read -ra _SKIP_LIST <<< "${REVIEW_SKIP_AUTHORS}"
    for _entry in "${_SKIP_LIST[@]}"; do
      read -r _entry <<< "${_entry}"  # trim whitespace
      if [[ "${_entry,,}" == "${PR_AUTHOR,,}" ]]; then
        _SAFE_AUTHOR="$(_gha_sanitize "${PR_AUTHOR}")"
        echo "::notice::PR #${PR_NUMBER} authored by ${_SAFE_AUTHOR} — skipping review (REVIEW_SKIP_AUTHORS)"

        COMMENT_BODY="Review skipped — PR author **${PR_AUTHOR}** is in the \`REVIEW_SKIP_AUTHORS\` list.

<sub>Posted by <a href=\"https://github.com/fullsend-ai/fullsend\">fullsend</a> pre-review check</sub>"

        forge_post_comment "${COMMENT_BODY}" 2>/dev/null || true

        prescript_output "skipped" "true"
        prescript_output "reason" "PR author ${_SAFE_AUTHOR} is in REVIEW_SKIP_AUTHORS"
        exit 0
      fi
    done
  fi
fi

# ---------------------------------------------------------------------------
# Skip a push re-review of a cleanly approved PR whose file set is unchanged.
# Bot rebases (digest/dependency bumps) dispatch a full review on every push.
# Skip only when ALL hold:
#   - a push to the PR head triggered this run (never /fs-review or labels);
#   - a verified prior review on this PR exists (never the first review) and
#     its validated projection approved with no findings;
#   - ready-for-merge was cleared or never present (the normal review path's
#     post-review backstop does not run on a skip);
#   - the dispatching event's head SHA is still the live PR head (a newer
#     push is evaluated by its own run, never skipped on this one's behalf);
#   - the bot's latest formal review is still APPROVED on the prior review's
#     full head SHA (a dismissed approval or a wrong or truncated SHA is not
#     a clean baseline), and that approval is dismissed on skip so it does
#     not stay active on content nobody reviewed;
#   - the changed file paths at the prior review's head SHA equal those at
#     the current head (an added or removed path still gets a review).
# Any lookup or dismissal failure proceeds with the review.
# ---------------------------------------------------------------------------
PRIOR_APPROVAL_ID=""
prior_clean_approval_same_files() {
  local head_sha event_sha prior_paths head_paths
  forge_is_push_trigger || return 1
  [[ "${READY_FOR_MERGE_CLEARED}" == "true" ]] || return 1
  # Non-empty only after validate_prior_review_projection accepted a
  # verified prior review; it is emptied otherwise.
  [[ -n "${PRIOR_REVIEW_FILE:-}" && -s "${PRIOR_REVIEW_FILE}" ]] || return 1
  jq -e '.action == "approve" and (.findings | length) == 0' \
    "${PRIOR_REVIEW_FILE}" > /dev/null 2>&1 || return 1
  [[ "${PRIOR_REVIEW_SHA:-}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  head_sha="$(forge_get_pr_head_sha)" || return 1
  [[ "${head_sha}" =~ ^[0-9a-f]{40,64}$ ]] || return 1
  event_sha="$(forge_get_event_head_sha)" || return 1
  [[ "${event_sha}" == "${head_sha}" ]] || return 1
  PRIOR_APPROVAL_ID="$(forge_get_active_approval_id "${PRIOR_REVIEW_SHA}")" || return 1
  [[ "${PRIOR_APPROVAL_ID}" =~ ^[0-9]+$ ]] || return 1
  prior_paths="$(forge_get_changed_paths_at "${PRIOR_REVIEW_SHA}")" || return 1
  head_paths="$(forge_get_changed_paths_at "${head_sha}")" || return 1
  [[ "${prior_paths}" != "[]" && "${prior_paths}" == "${head_paths}" ]]
}

if prior_clean_approval_same_files && forge_dismiss_review "${PRIOR_APPROVAL_ID}"; then
  echo "::notice::PR #${PR_NUMBER} push re-review skipped — prior review of ${PRIOR_REVIEW_SHA} approved with no findings and the changed file set is unchanged; dismissed that approval"
  prescript_output "skipped" "true"
  prescript_output "reason" "prior review approved with no findings and the changed file set is unchanged"
  exit 0
fi

# ---------------------------------------------------------------------------
# Deepen shallow clone for git history analysis (risk assessment Tier 2).
# When REVIEW_GIT_FETCH_DEPTH is unset, default to "0" (full unshallow) if
# risk assessment is enabled — the Tier 2 sub-agent needs full git history.
# Explicit values always take precedence.
# ---------------------------------------------------------------------------
if [[ -z "${REVIEW_GIT_FETCH_DEPTH+set}" && "${REVIEW_RISK_ASSESSMENT_ENABLED:-false}" == "true" ]]; then
  REVIEW_GIT_FETCH_DEPTH="0"
fi
if [[ "${REVIEW_GIT_FETCH_DEPTH:-}" == "0" ]]; then
  _TARGET_DIR="${REPO_DIR:-${GITHUB_WORKSPACE:-.}/target-repo}"
  if [[ ! -d "${_TARGET_DIR}" ]]; then
    echo "::warning::Clone-deepening skipped — target directory '${_TARGET_DIR}' not found"
  elif git -C "${_TARGET_DIR}" rev-parse --is-shallow-repository 2>/dev/null | grep -q true; then
    echo "Deepening shallow clone for git history analysis..."
    if [[ "${FULLSEND_FORGE}" == "github" && -n "${GH_TOKEN:-}" && -n "${REPO_FULL_NAME:-}" ]]; then
      # Fetch from the run's own GitHub host and scope the token to it.
      if server=$(_github_server_url); then
        git -C "${_TARGET_DIR}" \
          -c "http.${server}/.extraheader=Authorization: basic $(printf 'x-access-token:%s' "${GH_TOKEN}" | base64 -w0)" \
          fetch --unshallow "${server}/${REPO_FULL_NAME}.git" 2>/dev/null \
          && echo "Clone deepened successfully" \
          || echo "::warning::Failed to deepen clone — Tier 2 risk signals may be degraded"
      else
        echo "::warning::Cannot deepen clone — GITHUB_SERVER_URL is not a valid HTTPS origin"
      fi
    else
      echo "::warning::Cannot deepen clone — missing credentials or unsupported forge"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Prior risk assessment (#2050): verify its author on the host and hand the
# verified comment to the sandbox through $PRIOR_RISK_FILE. ADR 0107
# identifies a bot by its registered role, not its App name, so only a
# <!-- fullsend:risk-assessment --> marker comment whose actor resolves to
# role "review" through `fullsend bot-role` is trusted — never an App name
# (FULLSEND_SLUG, fullsend-ai-review) and never an account type. The lookup
# is not gated on the re-review conditions: a first review verifies nothing,
# so the file stays empty. Anything else — a wrong role, no_match, or a
# lookup that cannot complete — leaves the file empty too: fail closed.
# The listing walks the marker comments newest-first and stops at the first
# verified one, so forged markers after it cost nothing — and at a lookup
# that cannot complete, which fails closed the same way instead of silently
# using an older assessment in place of the unanswerable newest one.
# ---------------------------------------------------------------------------
if [[ -n "${PRIOR_RISK_FILE:-}" ]]; then
  if [[ "${REVIEW_RISK_ASSESSMENT_ENABLED:-false}" == "true" && "${FULLSEND_FORGE}" == "github" ]]; then
    _prior_risk_verified=""
    _prior_risk_lookup_failed=false
    _prior_risk_pages=""
    if ! _prior_risk_pages="$(GH_TOKEN="${REVIEW_TOKEN}" gh api --paginate --slurp \
      "repos/${REPO}/issues/${PR_NUMBER}/comments" 2>/dev/null)"; then
      echo "::notice::Prior risk assessment author could not be verified — scoring without anchor"
      _prior_risk_pages=""
    fi
    while IFS= read -r _prior_risk_comment; do
      _prior_risk_node_id="$(printf '%s' "${_prior_risk_comment}" | jq -r '.node_id')"
      _prior_risk_role=""
      if ! _prior_risk_role="$(fullsend bot-role --entity "${FULLSEND_ENTITY_ID:-}" --comment "${_prior_risk_node_id}" 2>/dev/null)"; then
        # a lookup that cannot complete stops the search: an older
        # assessment must never silently stand in for the newest one
        _prior_risk_lookup_failed=true
        break
      fi
      if [[ "${_prior_risk_role}" == "review" ]]; then
        _prior_risk_verified="${_prior_risk_comment}"
        break
      fi
    done < <(printf '%s' "${_prior_risk_pages}" | jq -c --arg m '<!-- fullsend:risk-assessment -->' \
        'add // [] | [.[] | select(.body | contains($m))] | reverse | .[]')
    if [[ -n "${_prior_risk_verified}" ]]; then
      printf '%s\n' "${_prior_risk_verified}" > "${PRIOR_RISK_FILE}"
    elif [[ "${_prior_risk_lookup_failed}" == "true" ]]; then
      echo "::notice::Prior risk assessment author could not be verified — scoring without anchor"
    fi
  fi
fi

# Fetch and apply current human-dismissal evidence only after all early exits
# and immediately before the validated ledger is copied into the sandbox.
if [[ -n "${PRIOR_REVIEW_FILE:-}" && -f "${PRIOR_REVIEW_FILE}" ]]; then
  case "${PRIOR_REVIEW_PROVENANCE:-none}" in
    app-verified|bot-verified) apply_human_dismissals "${PRIOR_REVIEW_FILE}" ;;
  esac
fi

echo "PR #${PR_NUMBER} is open — proceeding with review agent"
