#!/usr/bin/env bash
# pre-scribe-test.sh — Test the backlog fetch and metadata logic in
# pre-scribe.sh. Tests the paginated issue fetch pipeline in isolation
# (the full script requires Drive credentials that are unavailable in
# the test environment).
#
# Run from the repo root: bash scripts/pre-scribe-test.sh

set -euo pipefail

# GitHub Actions sets GITHUB_ACTIONS=true in every step, and the Jira
# client-credentials cases assert that a minted token is masked with the
# GHA-only ::add-mask:: command. Set it explicitly so those assertions do not
# depend on the caller's environment.
export GITHUB_ACTIONS="${GITHUB_ACTIONS:-true}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"
parse_script_test_args "$@"

PRE_SCRIPT="$(resolve_agent_script pre-scribe)"
FAILURES=0

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

MOCK_BIN="${TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"

# --- Mock gh ---
# Simulates `gh api --paginate` for the issues endpoint. Returns fixture
# data from a file, applying the --jq filter via real jq to exercise
# the filter expression end-to-end.
build_mock_gh() {
  local fixture_file="$1"

  # Store fixture path in a side file the mock reads at runtime.
  # Avoids sed/awk placeholder substitution — safe regardless of
  # characters in the mktemp path.
  printf '%s' "${fixture_file}" > "${MOCK_BIN}/.gh-fixture"

  cat > "${MOCK_BIN}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
FIXTURE="$(cat "$(dirname "$0")/.gh-fixture")"

if [[ "$1" == "api" ]]; then
  shift
  JQ_EXPR=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --paginate) shift ;;
      --jq) JQ_EXPR="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  if [[ -n "${JQ_EXPR}" ]]; then
    jq -r "${JQ_EXPR}" "${FIXTURE}"
  else
    cat "${FIXTURE}"
  fi
  exit 0
fi

exit 0
MOCKEOF

  chmod +x "${MOCK_BIN}/gh"
}

# --- Mock curl (for GitLab tests) ---
build_mock_curl() {
  local fixture_file="$1"

  printf '%s' "${fixture_file}" > "${MOCK_BIN}/.curl-fixture"

  cat > "${MOCK_BIN}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
FIXTURE="$(cat "$(dirname "$0")/.curl-fixture")"
cat "${FIXTURE}"
exit 0
MOCKEOF

  chmod +x "${MOCK_BIN}/curl"
}

# --- Source the forge ops libraries for forge_filter_issues_to_backlog ---
# We test the forge functions directly rather than running the full
# pre-scribe.sh (which requires Drive credentials).
# shellcheck disable=SC2034 # SCRIPT_DIR used by source
export SCRIPT_DIR

# --- Backlog fetch pipeline (GitHub) ---
# Reproduces the exact command chain from pre-scribe.src.sh so we test the
# real pipeline without requiring Drive credentials. Mirrors the two-step
# approach: save raw paginated output, then filter PRs and truncate bodies.
run_backlog_fetch_github() {
  local scribe_repo="$1"
  local backlog_file="$2"
  local raw_file="${TMPDIR}/raw-paginated.json"

  PATH="${MOCK_BIN}:${PATH}" \
  gh api --paginate "repos/${scribe_repo}/issues?state=open&per_page=100" \
    > "${raw_file}"

  jq -s '[.[][] | select(.pull_request == null) | {number, title, body, labels, milestone, url: .html_url}]' "${raw_file}" \
    | jq '[.[] | .body = ((.body // "")[:500] + if ((.body // "") | length) > 500 then "…" else "" end)]' \
    > "${backlog_file}"
  rm -f "${raw_file}"
}

# --- Backlog fetch pipeline (GitLab) ---
# Simulates the GitLab forge_filter_issues_to_backlog normalization.
run_backlog_fetch_gitlab() {
  local _scribe_repo="$1"
  local backlog_file="$2"
  local raw_file="${TMPDIR}/raw-paginated.json"

  PATH="${MOCK_BIN}:${PATH}" \
  curl --fail --silent --show-error "https://gitlab.com/api/v4/dummy" \
    > "${raw_file}"

  jq '[.[] | {
    number: .iid,
    title,
    body: (.description // ""),
    labels: [.labels[]? | {name: .}],
    milestone,
    url: .web_url
  } | .body = ((.body // "")[:500] + if ((.body // "") | length) > 500 then "…" else "" end)]' \
    "${raw_file}" > "${backlog_file}"
  rm -f "${raw_file}"
}

# --- Test helpers ---
assert_eq() {
  local test_name="$1" expected="$2" actual="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "FAIL: ${test_name} — expected '${expected}', got '${actual}'"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
  return 0
}

# ===================================================================
# GitHub tests (FULLSEND_FORGE=github)
# ===================================================================

# ===================================================================
# Test 1: All issues included, PRs filtered out
# ===================================================================
test_pagination_filters_prs() {
  local test_name="github/pagination-filters-prs"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  # Fixture: 3 issues + 1 pull request (has pull_request field)
  cat > "${fixture}" <<'EOF'
[
  {"number": 1, "title": "Old bug", "body": "stale issue", "labels": [{"name": "bug"}], "milestone": null, "html_url": "https://github.com/o/r/issues/1"},
  {"number": 2, "title": "Feature request", "body": "add dark mode", "labels": [], "milestone": {"title": "v2"}, "html_url": "https://github.com/o/r/issues/2"},
  {"number": 3, "title": "A pull request", "body": "PR body", "labels": [], "milestone": null, "html_url": "https://github.com/o/r/pull/3", "pull_request": {"url": "https://api.github.com/repos/o/r/pulls/3"}},
  {"number": 4, "title": "Config issue", "body": "assignee config", "labels": [{"name": "enhancement"}], "milestone": null, "html_url": "https://github.com/o/r/issues/4"}
]
EOF

  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local count
  count=$(jq 'length' "${backlog}")
  if ! assert_eq "${test_name}: count" "3" "${count}"; then
    echo "  backlog: $(cat "${backlog}")"
    return
  fi

  # Verify PR (number 3) is excluded
  local has_pr
  has_pr=$(jq '[.[] | select(.number == 3)] | length' "${backlog}")
  if ! assert_eq "${test_name}: no PR" "0" "${has_pr}"; then return; fi

  # Verify issues 1, 2, 4 are present
  local has_1 has_2 has_4
  has_1=$(jq '[.[] | select(.number == 1)] | length' "${backlog}")
  has_2=$(jq '[.[] | select(.number == 2)] | length' "${backlog}")
  has_4=$(jq '[.[] | select(.number == 4)] | length' "${backlog}")
  if ! assert_eq "${test_name}: issue 1" "1" "${has_1}"; then return; fi
  if ! assert_eq "${test_name}: issue 2" "1" "${has_2}"; then return; fi
  if ! assert_eq "${test_name}: issue 4" "1" "${has_4}"; then return; fi

  # Verify url field is mapped from html_url
  local url_1
  url_1=$(jq -r '.[] | select(.number == 1) | .url' "${backlog}")
  if ! assert_eq "${test_name}: url mapped" "https://github.com/o/r/issues/1" "${url_1}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 2: Body truncation at 500 chars
# ===================================================================
test_body_truncation() {
  local test_name="github/body-truncation"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  # Generate a body > 500 chars (600 'a' characters)
  local long_body
  long_body=$(printf 'a%.0s' $(seq 1 600))

  jq -n --arg body "${long_body}" \
    '[{"number": 10, "title": "Long body issue", "body": $body, "labels": [], "milestone": null, "html_url": "https://github.com/o/r/issues/10"}]' \
    > "${fixture}"

  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local body_len
  body_len=$(jq -r '.[0].body | length' "${backlog}")
  # 500 chars + 1 "…" character = 501
  if ! assert_eq "${test_name}: truncated length" "501" "${body_len}"; then
    echo "  actual body length: ${body_len}"
    return
  fi

  # Verify the truncation marker
  local ends_with
  ends_with=$(jq -r '.[0].body | .[-1:]' "${backlog}")
  if ! assert_eq "${test_name}: ends with ellipsis" "…" "${ends_with}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 3: Short body is NOT truncated
# ===================================================================
test_short_body_preserved() {
  local test_name="github/short-body-preserved"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {"number": 20, "title": "Short issue", "body": "This is a short body.", "labels": [], "milestone": null, "html_url": "https://github.com/o/r/issues/20"}
]
EOF

  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local body
  body=$(jq -r '.[0].body' "${backlog}")
  if ! assert_eq "${test_name}: body preserved" "This is a short body." "${body}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 4: Empty result (no open issues)
# ===================================================================
test_empty_issues() {
  local test_name="github/empty-issues"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  echo '[]' > "${fixture}"
  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local count
  count=$(jq 'length' "${backlog}")
  if ! assert_eq "${test_name}: empty array" "0" "${count}"; then
    echo "  backlog: $(cat "${backlog}")"
    return
  fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 5: Null body handled gracefully
# ===================================================================
test_null_body() {
  local test_name="github/null-body"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {"number": 30, "title": "No body issue", "body": null, "labels": [], "milestone": null, "html_url": "https://github.com/o/r/issues/30"}
]
EOF

  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local body
  body=$(jq -r '.[0].body' "${backlog}")
  if ! assert_eq "${test_name}: null body becomes empty" "" "${body}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 6: Metadata includes open_issue_total and backlog_truncated
# ===================================================================
test_metadata_fields() {
  local test_name="metadata-fields"
  local meta_file="${TMPDIR}/meta-${test_name}.json"
  local issue_count=1879

  # Run the same jq command from pre-scribe.sh to generate metadata.
  # open_total and truncated are now separate args (dynamic values in
  # the real script, derived from the repo API).
  jq -n \
    --arg cutoff "2026-08-06T09:00:00Z" \
    --arg notes_url "https://docs.google.com/document/d/abc" \
    --arg repo "mock-org/mock-repo" \
    --argjson doc_count 1 \
    --argjson issue_count "${issue_count}" \
    --argjson open_total "${issue_count}" \
    --argjson truncated false \
    --argjson closed_count 50 \
    --argjson pr_count 10 \
    --argjson doc_path_count 25 \
    '{
      cutoff_date: $cutoff,
      notes_url: $notes_url,
      repo: $repo,
      docs_downloaded: $doc_count,
      backlog_issues: $issue_count,
      open_issue_total: $open_total,
      backlog_truncated: $truncated,
      closed_issues: $closed_count,
      open_prs: $pr_count,
      repo_docs: $doc_path_count
    }' > "${meta_file}"

  # Verify new fields exist and have correct values
  local total truncated_val
  total=$(jq '.open_issue_total' "${meta_file}")
  truncated_val=$(jq '.backlog_truncated' "${meta_file}")
  if ! assert_eq "${test_name}: open_issue_total" "1879" "${total}"; then return; fi
  if ! assert_eq "${test_name}: backlog_truncated" "false" "${truncated_val}"; then return; fi

  # Verify existing fields still present
  local backlog_issues
  backlog_issues=$(jq '.backlog_issues' "${meta_file}")
  if ! assert_eq "${test_name}: backlog_issues" "1879" "${backlog_issues}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 6b: backlog_truncated is true when counts diverge
# ===================================================================
test_metadata_truncated() {
  local test_name="metadata-truncated"
  local meta_file="${TMPDIR}/meta-${test_name}.json"

  # Simulate: fetched 950 issues but API reports 1879 total
  jq -n \
    --arg cutoff "2026-08-06T09:00:00Z" \
    --arg notes_url "https://docs.google.com/document/d/abc" \
    --arg repo "mock-org/mock-repo" \
    --argjson doc_count 1 \
    --argjson issue_count 950 \
    --argjson open_total 1879 \
    --argjson truncated true \
    --argjson closed_count 50 \
    --argjson pr_count 10 \
    --argjson doc_path_count 25 \
    '{
      cutoff_date: $cutoff,
      notes_url: $notes_url,
      repo: $repo,
      docs_downloaded: $doc_count,
      backlog_issues: $issue_count,
      open_issue_total: $open_total,
      backlog_truncated: $truncated,
      closed_issues: $closed_count,
      open_prs: $pr_count,
      repo_docs: $doc_path_count
    }' > "${meta_file}"

  local total truncated_val backlog_issues
  total=$(jq '.open_issue_total' "${meta_file}")
  truncated_val=$(jq '.backlog_truncated' "${meta_file}")
  backlog_issues=$(jq '.backlog_issues' "${meta_file}")
  if ! assert_eq "${test_name}: open_issue_total" "1879" "${total}"; then return; fi
  if ! assert_eq "${test_name}: backlog_truncated" "true" "${truncated_val}"; then return; fi
  if ! assert_eq "${test_name}: backlog_issues" "950" "${backlog_issues}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 7: Labels and milestone are preserved from REST API format
# ===================================================================
test_labels_milestone_preserved() {
  local test_name="github/labels-milestone-preserved"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {
    "number": 40,
    "title": "Labeled issue",
    "body": "has labels and milestone",
    "labels": [{"id": 1, "name": "bug", "color": "d73a4a"}, {"id": 2, "name": "high-priority", "color": "ff0000"}],
    "milestone": {"id": 1, "title": "v2.0", "number": 3},
    "html_url": "https://github.com/o/r/issues/40"
  }
]
EOF

  build_mock_gh "${fixture}"
  run_backlog_fetch_github "o/r" "${backlog}"

  local label_count label_name milestone_title
  label_count=$(jq '.[0].labels | length' "${backlog}")
  label_name=$(jq -r '.[0].labels[0].name' "${backlog}")
  milestone_title=$(jq -r '.[0].milestone.title' "${backlog}")

  if ! assert_eq "${test_name}: label count" "2" "${label_count}"; then return; fi
  if ! assert_eq "${test_name}: label name" "bug" "${label_name}"; then return; fi
  if ! assert_eq "${test_name}: milestone title" "v2.0" "${milestone_title}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test 8: Truncation detection logic (bash arithmetic + comparison)
# ===================================================================
test_truncation_detection_logic() {
  local test_name="truncation-detection-logic"

  # Reproduces the bash arithmetic from pre-scribe.sh truncation detection.
  # Mirrors the tolerance-based comparison: only flag truncation when the
  # shortfall exceeds TRUNCATION_TOLERANCE (default 5), absorbing small
  # discrepancies from API timing between the paginated fetch and the
  # repo metadata call.
  # Takes: paginated_total, issue_count, repo_open_count (empty = API failed)
  # Outputs: "BACKLOG_TRUNCATED OPEN_ISSUE_TOTAL"
  run_truncation_logic() {
    local paginated_total="$1" issue_count="$2" repo_open_count="$3" pagination_rc="${4:-0}"
    local backlog_truncated open_issue_total
    local truncation_tolerance=5

    if [[ "${pagination_rc}" -eq 2 ]]; then
      backlog_truncated=true
      if [[ -n "${repo_open_count}" ]]; then
        local observed_pr_count=$((paginated_total - issue_count))
        open_issue_total=$((repo_open_count - observed_pr_count))
        [[ "${open_issue_total}" -lt 0 ]] && open_issue_total="${issue_count}"
      else
        open_issue_total="${issue_count}"
      fi
    elif [[ -n "${repo_open_count}" ]]; then
      local shortfall=$((repo_open_count - paginated_total))
      [[ "${shortfall}" -gt "${truncation_tolerance}" ]] && backlog_truncated=true || backlog_truncated=false
      local observed_pr_count=$((paginated_total - issue_count))
      open_issue_total=$((repo_open_count - observed_pr_count))
      [[ "${open_issue_total}" -lt 0 ]] && open_issue_total="${issue_count}"
    else
      open_issue_total="${issue_count}"
      backlog_truncated=false
    fi
    echo "${backlog_truncated} ${open_issue_total}"
  }

  local result truncated total

  # Case 1: No truncation — all items fetched, 21 PRs in response
  # paginated_total=1900 (1879 issues + 21 PRs), repo reports 1900
  result=$(run_truncation_logic 1900 1879 1900)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case1 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case1 total" "1879" "${total}"; then return; fi

  # Case 2: Truncation detected — pagination stopped early (large shortfall)
  # paginated_total=950 (900 issues + 50 PRs), repo reports 2000
  result=$(run_truncation_logic 950 900 2000)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case2 truncated" "true" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case2 total" "1950" "${total}"; then return; fi

  # Case 3: >100 PRs — old code would undercount PRs and false-positive truncate
  # paginated_total=2100 (1900 issues + 200 PRs), repo reports 2100
  # Old logic: OPEN_ISSUE_TOTAL = 2100 - 100 (capped PR_COUNT) = 2000 → false truncation
  # New logic: compares paginated_total vs repo_open_count → equal → no truncation
  result=$(run_truncation_logic 2100 1900 2100)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case3 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case3 total" "1900" "${total}"; then return; fi

  # Case 4: API call failed (empty repo_open_count) — fallback
  result=$(run_truncation_logic 500 480 "")
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case4 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case4 total" "480" "${total}"; then return; fi

  # Case 5: Zero PRs in response
  result=$(run_truncation_logic 500 500 500)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case5 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case5 total" "500" "${total}"; then return; fi

  # Case 6: Small discrepancy within tolerance (API timing race)
  # paginated_total=1897, repo reports 1900 — difference of 3 is within
  # tolerance of 5, so should NOT flag as truncated.
  result=$(run_truncation_logic 1897 1876 1900)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case6 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case6 total" "1879" "${total}"; then return; fi

  # Case 7: Shortfall exactly at tolerance boundary (5) — not truncated
  result=$(run_truncation_logic 1895 1875 1900)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case7 truncated" "false" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case7 total" "1880" "${total}"; then return; fi

  # Case 8: Shortfall just above tolerance (6) — IS truncated
  result=$(run_truncation_logic 1894 1874 1900)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case8 truncated" "true" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case8 total" "1880" "${total}"; then return; fi

  # Case 9: Page cap hit (pagination_rc=2) with failed count call (empty string) — forced truncation
  result=$(run_truncation_logic 5000 5000 "" 2)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case9 truncated" "true" "${truncated}"; then return; fi
  if ! assert_eq "${test_name}: case9 total" "5000" "${total}"; then return; fi

  # Case 10: Page cap hit (pagination_rc=2) with count present but close to paginated_total — forced truncation
  result=$(run_truncation_logic 5000 5000 5002 2)
  truncated="${result%% *}"; total="${result##* }"
  if ! assert_eq "${test_name}: case10 truncated" "true" "${truncated}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# GitLab tests
# ===================================================================

# ===================================================================
# Test GL-1: GitLab issues normalized (iid→number, description→body,
# web_url→url, labels as objects)
# ===================================================================
test_gitlab_normalization() {
  local test_name="gitlab/normalization"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {"iid": 1, "title": "GitLab bug", "description": "stale issue", "labels": ["bug"], "milestone": null, "web_url": "https://gitlab.com/g/p/-/issues/1"},
  {"iid": 2, "title": "Feature request", "description": "add dark mode", "labels": ["enhancement", "ui"], "milestone": {"title": "v2"}, "web_url": "https://gitlab.com/g/p/-/issues/2"}
]
EOF

  build_mock_curl "${fixture}"
  run_backlog_fetch_gitlab "g/p" "${backlog}"

  local count
  count=$(jq 'length' "${backlog}")
  if ! assert_eq "${test_name}: count" "2" "${count}"; then
    echo "  backlog: $(cat "${backlog}")"
    return
  fi

  # Verify field normalization
  local number url body label_name label_count
  number=$(jq '.[0].number' "${backlog}")
  url=$(jq -r '.[0].url' "${backlog}")
  body=$(jq -r '.[0].body' "${backlog}")
  label_name=$(jq -r '.[0].labels[0].name' "${backlog}")
  label_count=$(jq '.[1].labels | length' "${backlog}")

  if ! assert_eq "${test_name}: iid→number" "1" "${number}"; then return; fi
  if ! assert_eq "${test_name}: web_url→url" "https://gitlab.com/g/p/-/issues/1" "${url}"; then return; fi
  if ! assert_eq "${test_name}: description→body" "stale issue" "${body}"; then return; fi
  if ! assert_eq "${test_name}: labels as objects" "bug" "${label_name}"; then return; fi
  if ! assert_eq "${test_name}: multiple labels" "2" "${label_count}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test GL-2: GitLab body truncation
# ===================================================================
test_gitlab_body_truncation() {
  local test_name="gitlab/body-truncation"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  local long_body
  long_body=$(printf 'b%.0s' $(seq 1 600))

  jq -n --arg desc "${long_body}" \
    '[{"iid": 10, "title": "Long body", "description": $desc, "labels": [], "milestone": null, "web_url": "https://gitlab.com/g/p/-/issues/10"}]' \
    > "${fixture}"

  build_mock_curl "${fixture}"
  run_backlog_fetch_gitlab "g/p" "${backlog}"

  local body_len
  body_len=$(jq -r '.[0].body | length' "${backlog}")
  if ! assert_eq "${test_name}: truncated length" "501" "${body_len}"; then
    echo "  actual body length: ${body_len}"
    return
  fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test GL-3: GitLab null description handled gracefully
# ===================================================================
test_gitlab_null_body() {
  local test_name="gitlab/null-body"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {"iid": 30, "title": "No body issue", "description": null, "labels": [], "milestone": null, "web_url": "https://gitlab.com/g/p/-/issues/30"}
]
EOF

  build_mock_curl "${fixture}"
  run_backlog_fetch_gitlab "g/p" "${backlog}"

  local body
  body=$(jq -r '.[0].body' "${backlog}")
  if ! assert_eq "${test_name}: null body becomes empty" "" "${body}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Test GL-4: GitLab labels and milestone preserved
# ===================================================================
test_gitlab_labels_milestone_preserved() {
  local test_name="gitlab/labels-milestone-preserved"
  local fixture="${TMPDIR}/fixture-${test_name//\//-}.json"
  local backlog="${TMPDIR}/backlog-${test_name//\//-}.json"

  cat > "${fixture}" <<'EOF'
[
  {
    "iid": 40,
    "title": "Labeled issue",
    "description": "has labels and milestone",
    "labels": ["bug", "high-priority"],
    "milestone": {"id": 1, "title": "v2.0"},
    "web_url": "https://gitlab.com/g/p/-/issues/40"
  }
]
EOF

  build_mock_curl "${fixture}"
  run_backlog_fetch_gitlab "g/p" "${backlog}"

  local label_count label_name milestone_title
  label_count=$(jq '.[0].labels | length' "${backlog}")
  label_name=$(jq -r '.[0].labels[0].name' "${backlog}")
  milestone_title=$(jq -r '.[0].milestone.title' "${backlog}")

  if ! assert_eq "${test_name}: label count" "2" "${label_count}"; then return; fi
  if ! assert_eq "${test_name}: label name" "bug" "${label_name}"; then return; fi
  if ! assert_eq "${test_name}: milestone title" "v2.0" "${milestone_title}"; then return; fi

  echo "PASS: ${test_name}"
}

# ===================================================================
# Jira tests (FULLSEND_TRACKER=jira) — source the real tracker lib
# ===================================================================
test_jira_backlog_pagination() {
  local test_name="jira/backlog-pagination"
  local raw="${TMPDIR}/jira-raw.json" backlog="${TMPDIR}/jira-backlog.json"
  local jira_bin="${TMPDIR}/jira-bin"
  mkdir -p "${jira_bin}"

  # Page 1 returns nextPageToken "p2"; page 2 is last.
  cat > "${jira_bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL="" DATA="" PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "--data" ]] && DATA="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == */search/approximate-count ]]; then
  echo '{"count": 3}'
elif [[ "${DATA}" == *'"nextPageToken":"p2"'* ]]; then
  echo '{"issues":[{"key":"PROJ-1","fields":{"summary":"Third","description":null,"labels":[]}}],"isLast":true}'
else
  echo '{"issues":[{"key":"PROJ-3","fields":{"summary":"First","description":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"flaky"},{"type":"text","text":"tests"}]}]},"labels":["ci"]}},{"key":"PROJ-2","fields":{"summary":"Second","description":null,"labels":[]}}],"nextPageToken":"p2","isLast":false}'
fi
MOCKEOF
  chmod +x "${jira_bin}/curl"

  local out
  if ! out=$(
    PATH="${jira_bin}:${PATH}" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake" SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      forge_fetch_open_issues_raw "unused" "$2"
      forge_filter_issues_to_backlog "$2" "$3"
      echo "total=$(forge_count_paginated_total "$2") count=$(forge_get_issue_count unused)"
    ' _ "${SCRIPT_DIR}" "${raw}" "${backlog}" 2>&1
  ); then
    echo "FAIL: ${test_name} — fetch failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! assert_eq "${test_name}: counts" "total=3 count=3" "${out}"; then return; fi
  if ! assert_eq "${test_name}: keys" "PROJ-3,PROJ-2,PROJ-1" "$(jq -r 'map(.key) | join(",")' "${backlog}")"; then return; fi
  if ! assert_eq "${test_name}: adf body" "flaky tests" "$(jq -r '.[0].body' "${backlog}")"; then return; fi
  if ! assert_eq "${test_name}: null body" "" "$(jq -r '.[1].body' "${backlog}")"; then return; fi
  if ! assert_eq "${test_name}: url" "https://mock.atlassian.net/browse/PROJ-3" "$(jq -r '.[0].url' "${backlog}")"; then return; fi

  echo "PASS: ${test_name}"
}

test_jira_backlog_page_cap_truncation() {
  local test_name="jira/backlog-page-cap-truncation"
  local runner_temp="${TMPDIR}/runner-jira-cap"
  local jira_bin="${TMPDIR}/jira-bin-cap"
  mkdir -p "${runner_temp}" "${jira_bin}"

  # Generate a dummy RSA key for the Google SA key file
  local sa_key="${TMPDIR}/sa-key-jira-cap.json"
  local priv_key="${TMPDIR}/priv-jira-cap.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  # Mock curl: handles Jira, Google OAuth, and Drive API search.
  cat > "${jira_bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done

if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'
  exit 0
elif [[ "${URL}" == */issue/createmeta/PROJ/issuetypes/10001\?* ]]; then
  printf '%s\n' fields >> "${ACTIVITY_CALLS}"
  jq -cn --argjson opts "${ACTIVITY_FIXTURE}" '{fields:[{fieldId:"customfield_12345",schema:{type:"option"},allowedValues:$opts}]}'
  exit 0
elif [[ "${URL}" == */issue/createmeta/PROJ/issuetypes\?* ]]; then
  printf '%s\n' types >> "${ACTIVITY_CALLS}"
  echo '{"issueTypes":[{"name":"Task","id":"10001"}]}'
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files/*/export* ]]; then
  printf 'Summary\nSynthetic notes.\n' > "${OUT_FILE}"
  echo '200'
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  body='{"files":[]}'
  if [[ "${ACTIVITY_WITH_NOTES}" == 1 ]]; then
    body='{"files":[{"id":"doc1","name":"Synthetic meeting","createdTime":"2026-08-06T10:00:00Z","webViewLink":"https://docs.google.com/document/d/doc1"}]}'
  fi
  if [[ -n "${OUT_FILE}" ]]; then
    printf '%s\n' "${body}" > "${OUT_FILE}"
    echo "200"
  else
    printf '%s\n' "${body}"
  fi
  exit 0
elif [[ "${URL}" == */search/approximate-count* ]]; then
  # Simulate failed approximate-count request
  exit 1
elif [[ "${URL}" == */search/jql* ]]; then
  # Return page with more results remaining (isLast: false)
  echo '{"issues":[{"key":"PROJ-1","fields":{"summary":"Task 1","description":null,"labels":[]}}],"nextPageToken":"p2","isLast":false}'
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${jira_bin}/curl"

  # Mock gh: returns empty arrays for forge context (closed issues, PRs, repo tree)
  cat > "${jira_bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then
  echo '{"tree":[]}'
else
  echo '[]'
fi
exit 0
MOCKEOF
  chmod +x "${jira_bin}/gh"

  local out scenario expected notes field fixture expected_calls
  local calls="${runner_temp}/activity-calls.log"
  local activity_options
  activity_options=$(jq -cn '[
    {id:"1",value:"Feature"},{id:"2",value:"Tech debt"},
    {id:"3",value:"Disabled",disabled:true},
    {id:"4",value:"Duplicate"},{id:"5",value:"Duplicate"},
    {id:"6",value:"Invisible\u200b"},{id:"7",value:"N\u0000UL"},
    {id:"8",value:"line\nfeed"},{id:"9",value:("x"*129)},
    {id:"invalid",value:"Invalid ID"}]')
  for scenario in disabled empty-notes with-notes oversized; do
    : > "${calls}"
    notes=0 field=customfield_12345 fixture="${activity_options}" expected='["Feature","Tech debt"]' expected_calls=$'types\nfields'
    case "${scenario}" in
      disabled) field='' expected='[]' expected_calls='' ;;
      with-notes) notes=1 ;;
      oversized) fixture=$(jq -cn '[range(101) | {id:(. | tostring),value:"Option \(.)"}]'); expected='[]' ;;
    esac
    if ! out=$(
      ACTIVITY_FIXTURE="${fixture}" ACTIVITY_CALLS="${calls}" ACTIVITY_WITH_NOTES="${notes}" \
      SCRIBE_JIRA_ACTIVITY_TYPE_FIELD="${field}" \
      PATH="${jira_bin}:${PATH}" \
      RUNNER_TEMP="${runner_temp}" \
      FULLSEND_FORGE="github" \
      FULLSEND_TRACKER="jira" \
      SCRIBE_REPO="mock-org/mock-repo" \
      SCRIBE_SEARCH_QUERY="test query" \
      GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
      GH_TOKEN="fake-gh-token" \
      JIRA_BASE_URL="https://mock.atlassian.net" \
      JIRA_USER_EMAIL="bot@mock.example" \
      JIRA_TOKEN="fake-jira-token" \
      FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
      SCRIBE_JIRA_PROJECT="PROJ" \
      SCRIBE_JIRA_MAX_PAGES="1" \
      bash "${PRE_SCRIPT}" 2>&1
    ); then
      echo "FAIL: ${test_name}/${scenario} — script failed: ${out}"
      FAILURES=$((FAILURES + 1))
      return
    fi
    local meta="${runner_temp}/scribe-workspace/scribe-meta.json"
    assert_eq "jira/activity-types-${scenario}" "${expected}" "$(jq -c '.activity_types' "${meta}")" || return
    assert_eq "jira/activity-types-${scenario}-requests" "${expected_calls}" "$(cat "${calls}")" || return
    assert_eq "jira/activity-types-${scenario}-document-count" "${notes}" "$(jq -r '.docs_downloaded' "${meta}")" || return
    echo "PASS: jira/activity-types-${scenario}"
  done

  local meta_file="${runner_temp}/scribe-workspace/scribe-meta.json"
  if [[ ! -f "${meta_file}" ]]; then
    echo "FAIL: ${test_name} — scribe-meta.json was not generated"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local is_truncated
  is_truncated=$(jq -r '.backlog_truncated' "${meta_file}")
  if ! assert_eq "${test_name}: backlog_truncated in scribe-meta.json" "true" "${is_truncated}"; then
    return
  fi

  # Pin the zero-document contract on the writing side: the real pre-scribe path
  # must record docs_downloaded: 0, which post-scribe's no-notes gate reads.
  local docs_downloaded
  docs_downloaded=$(jq -r '.docs_downloaded' "${meta_file}")
  if ! assert_eq "${test_name}: docs_downloaded in scribe-meta.json" "0" "${docs_downloaded}"; then
    return
  fi

  echo "PASS: ${test_name}"
}

test_stale_meta_cleared_on_failed_search() {
  local test_name="stale-meta-cleared-on-failed-search"
  local runner_temp="${TMPDIR}/runner-stale-meta"
  local bin="${TMPDIR}/bin-stale"
  mkdir -p "${runner_temp}/scribe-workspace" "${bin}"

  # A stale meta left by a previous run in a reused workspace (issue #1618).
  echo '{"docs_downloaded":0}' > "${runner_temp}/scribe-workspace/scribe-meta.json"
  # A stale titles file (issue #706): without clearing it, a failed run would
  # show the PREVIOUS run's meeting names on its "Meeting:" line.
  echo '{"doc_names":["Stale Old Meeting"]}' > "${runner_temp}/scribe-workspace/scribe-titles.json"

  local sa_key="${TMPDIR}/sa-key-stale.json"
  local priv_key="${TMPDIR}/priv-stale.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  # Mock curl: OAuth ok, Drive search fails (non-200), Jira jql returns empty.
  cat > "${bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'; exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  if [[ -n "${OUT_FILE}" ]]; then echo '{"error":{"code":403,"message":"denied"}}' > "${OUT_FILE}"; echo "403"; else echo '{"error":{}}'; fi
  exit 0
elif [[ "${URL}" == */search/approximate-count* ]]; then
  exit 1
elif [[ "${URL}" == */search/jql* ]]; then
  echo '{"issues":[],"isLast":true}'; exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  # Expect a non-zero exit (Drive search failed before any meta write).
  local out
  if out=$(
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    SCRIBE_JIRA_MAX_PAGES="1" \
    bash "${PRE_SCRIPT}" 2>&1
  ); then
    echo "FAIL: ${test_name} — expected non-zero exit on failed Drive search"
    echo "${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if [[ -f "${runner_temp}/scribe-workspace/scribe-meta.json" ]]; then
    echo "FAIL: ${test_name} — stale scribe-meta.json survived a failed run"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ -f "${runner_temp}/scribe-workspace/scribe-titles.json" ]]; then
    echo "FAIL: ${test_name} — stale scribe-titles.json survived a failed run"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# ::add-mask:: only on GitHub Actions (#2058): other CI systems print the
# workflow command verbatim, which would put each token in the job log.
# Runs through the Drive token mint; the Drive search fails afterwards.
run_mask_test() {
  local test_name="$1"
  local gha="$2"
  local gh_tok="gh-tok-2058-distinct"
  local gitlab_tok="gitlab-tok-2058-distinct"
  local jira_tok="jira-tok-2058-distinct"
  local sa_email="mask-2058-sa@example.iam.gserviceaccount.com"
  local access_tok="drive-tok-2058-distinct"
  local runner_temp="${TMPDIR}/runner-${test_name//\//-}"
  local bin="${TMPDIR}/bin-${test_name//\//-}"
  mkdir -p "${runner_temp}" "${bin}"

  local sa_key="${bin}/sa-key.json"
  local priv_key="${bin}/priv.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "${sa_email}",
  "private_key": "${priv_key_json}"
}
EOF

  cat > "${bin}/curl" <<MOCKEOF
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "\$@"; do
  [[ "\${arg}" == https://* ]] && URL="\${arg}"
  [[ "\${PREV}" == "-o" ]] && OUT_FILE="\${arg}"
  PREV="\${arg}"
done
if [[ "\${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"${access_tok}"}'; exit 0
elif [[ "\${URL}" == *googleapis.com/drive/v3/files* ]]; then
  if [[ -n "\${OUT_FILE}" ]]; then echo '{"error":{"code":403,"message":"denied"}}' > "\${OUT_FILE}"; echo "403"; else echo '{"error":{}}'; fi
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  local out
  out=$(
    if [[ -n "${gha}" ]]; then
      export GITHUB_ACTIONS="${gha}"
    else
      unset GITHUB_ACTIONS
    fi
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="${gh_tok}" \
    GITLAB_TOKEN="${gitlab_tok}" \
    JIRA_TOKEN="${jira_tok}" \
    bash "${PRE_SCRIPT}" 2>&1
  ) || true

  if [[ "${out}" != *"Obtained Drive-scoped access token"* ]]; then
    echo "FAIL: ${test_name} — run did not reach the Drive token mint"
    echo "${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local secret
  if [[ "${gha}" == "true" ]]; then
    for secret in "${gh_tok}" "${gitlab_tok}" "${jira_tok}" "${sa_email}" "${access_tok}"; do
      if ! grep -qxF "::add-mask::${secret}" <<< "${out}"; then
        echo "FAIL: ${test_name} — missing ::add-mask:: for '${secret}'"
        echo "${out}"
        FAILURES=$((FAILURES + 1))
        return
      fi
    done
    # The JWT assertion is minted in the run, so match its shape.
    if ! grep -qE '^::add-mask::[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' <<< "${out}"; then
      echo "FAIL: ${test_name} — missing ::add-mask:: for the JWT assertion"
      echo "${out}"
      FAILURES=$((FAILURES + 1))
      return
    fi
  elif grep -qF -e "${gh_tok}" -e "${gitlab_tok}" -e "${jira_tok}" -e "${sa_email}" \
       -e "${access_tok}" -e "::add-mask::" <<< "${out}"; then
    echo "FAIL: ${test_name} — token or ::add-mask:: printed outside GitHub Actions"
    grep -nF -e "${gh_tok}" -e "${gitlab_tok}" -e "${jira_tok}" -e "${sa_email}" \
      -e "${access_tok}" -e "::add-mask::" <<< "${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

test_meeting_doc_names_persisted() {
  local test_name="meeting-doc-names-persisted"
  local runner_temp="${TMPDIR}/runner-doc-names"
  local bin="${TMPDIR}/bin-doc-names"
  mkdir -p "${runner_temp}" "${bin}"

  local sa_key="${TMPDIR}/sa-key-doc-names.json"
  local priv_key="${TMPDIR}/priv-doc-names.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  # Mock curl: OAuth ok; Drive search returns one doc with an untrusted name
  # (quotes + angle brackets); Drive export returns plain text; Jira jql empty.
  cat > "${bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'; exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files/*/export* ]]; then
  if [[ -n "${OUT_FILE}" ]]; then printf 'Summary\nSome notes.\n' > "${OUT_FILE}"; echo "200"; else printf 'Summary\nSome notes.\n'; fi
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  body='{"files":[{"id":"doc1","name":"Team \"Sync\" <notes>","createdTime":"2026-08-06T09:00:00Z","webViewLink":"https://docs.google.com/document/d/doc1"},{"id":"doc2","name":"-Weekly sync","createdTime":"2026-08-06T10:00:00Z","webViewLink":"https://docs.google.com/document/d/doc2"}]}'
  if [[ -n "${OUT_FILE}" ]]; then echo "${body}" > "${OUT_FILE}"; echo "200"; else echo "${body}"; fi
  exit 0
elif [[ "${URL}" == */search/jql* ]]; then
  echo '{"issues":[],"isLast":true}'; exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  local out
  if ! out=$(
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    SCRIBE_JIRA_MAX_PAGES="1" \
    bash "${PRE_SCRIPT}" 2>&1
  ); then
    echo "FAIL: ${test_name} — script failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  # Titles go to the runner-only scribe-titles.json, NOT the sandbox-mounted
  # scribe-meta.json (issue #706: untrusted titles must not enter the agent).
  local meta_file="${runner_temp}/scribe-workspace/scribe-meta.json"
  local titles_file="${runner_temp}/scribe-workspace/scribe-titles.json"
  if [[ ! -f "${titles_file}" ]]; then
    echo "FAIL: ${test_name} — scribe-titles.json was not generated"
    FAILURES=$((FAILURES + 1))
    return
  fi
  # The sandbox-mounted meta must NOT carry the untrusted titles.
  if [[ -f "${meta_file}" ]] && [[ "$(jq 'has("doc_names")' "${meta_file}")" == "true" ]]; then
    echo "FAIL: ${test_name} — doc_names leaked into sandbox-mounted scribe-meta.json"
    FAILURES=$((FAILURES + 1))
    return
  fi

  local count name0 name1
  count=$(jq '.doc_names | length' "${titles_file}")
  if ! assert_eq "${test_name}: doc_names length" "2" "${count}"; then return; fi
  # The untrusted name round-trips as a safe JSON string (no injection, exact value).
  name0=$(jq -r '.doc_names[0]' "${titles_file}")
  if ! assert_eq "${test_name}: doc_names[0]" 'Team "Sync" <notes>' "${name0}"; then return; fi
  # A dash-leading title must not be read by jq as an option (would abort the run).
  name1=$(jq -r '.doc_names[1]' "${titles_file}")
  if ! assert_eq "${test_name}: doc_names[1]" '-Weekly sync' "${name1}"; then return; fi

  echo "PASS: ${test_name}"
}

# Drive names are untrusted; the pre-script logs them to the Actions log. A
# sensitive name (phone) must be redacted there (not just in post-scribe's
# notification), and a newline in a name must not forge a new log line
# (issue #706; waynesun09 finding).
test_log_doc_names_sanitized() {
  local test_name="log-doc-names-sanitized"
  local runner_temp="${TMPDIR}/runner-log-names"
  local bin="${TMPDIR}/bin-log-names"
  mkdir -p "${runner_temp}" "${bin}"

  local sa_key="${TMPDIR}/sa-key-log-names.json"
  local priv_key="${TMPDIR}/priv-log-names.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  # doc1 name carries a phone number (PII); doc2 name embeds a newline (\n) to
  # attempt a forged log line. Jira tracker (as in the persisted-names test) keeps
  # the mock minimal — the log sanitization under test is tracker-independent.
  cat > "${bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'; exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files/*/export* ]]; then
  if [[ -n "${OUT_FILE}" ]]; then printf 'Summary\nSome notes.\n' > "${OUT_FILE}"; echo "200"; else printf 'Summary\nSome notes.\n'; fi
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  body='{"files":[{"id":"doc1","name":"Call 555-123-4567 standup","createdTime":"2026-08-06T09:00:00Z","webViewLink":"https://docs.google.com/document/d/doc1"},{"id":"doc2","name":"Evil\nINJECTED","createdTime":"2026-08-06T10:00:00Z","webViewLink":"https://docs.google.com/document/d/doc2"}]}'
  if [[ -n "${OUT_FILE}" ]]; then echo "${body}" > "${OUT_FILE}"; echo "200"; else echo "${body}"; fi
  exit 0
elif [[ "${URL}" == */search/jql* ]]; then
  echo '{"issues":[],"isLast":true}'; exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  local out
  if ! out=$(
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    SCRIBE_JIRA_MAX_PAGES="1" \
    bash "${PRE_SCRIPT}" 2>&1
  ); then
    echo "FAIL: ${test_name} — script failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  # Phone is redacted in the log, with the surrounding words kept.
  if ! grep -qF -- "Downloading: Call [redacted] standup" <<< "${out}"; then
    echo "FAIL: ${test_name} — phone not redacted in Downloading log line"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi
  # The raw phone number must appear nowhere in the log.
  if grep -qF -- "555-123-4567" <<< "${out}"; then
    echo "FAIL: ${test_name} — raw phone number leaked to the log"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi
  # The newline in doc2's name is stripped, so the forged marker stays on one
  # line ("EvilINJECTED") and cannot appear as its own log line.
  if ! grep -qF -- "EvilINJECTED" <<< "${out}"; then
    echo "FAIL: ${test_name} — newline not stripped from logged name"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi
  if grep -qxF -- "INJECTED" <<< "${out}"; then
    echo "FAIL: ${test_name} — name newline forged a standalone log line"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi

  echo "PASS: ${test_name}"
}

# fullsend-ai-review finding on 129bd76: a Drive name beginning with "::" (after
# only whitespace) could be read by the runner as a GHA workflow command
# (e.g. ::error::) in the document-list log line. _gha_sanitize must encode `::`
# there (and in the Downloading: line), same as everywhere else in this codebase
# that echoes untrusted/external text to the Actions log.
test_log_doc_names_no_command_injection() {
  local test_name="log-doc-names-no-command-injection"
  local runner_temp="${TMPDIR}/runner-log-injection"
  local bin="${TMPDIR}/bin-log-injection"
  mkdir -p "${runner_temp}" "${bin}"

  local sa_key="${TMPDIR}/sa-key-log-injection.json"
  local priv_key="${TMPDIR}/priv-log-injection.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  cat > "${bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'; exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files/*/export* ]]; then
  if [[ -n "${OUT_FILE}" ]]; then printf 'Summary\nSome notes.\n' > "${OUT_FILE}"; echo "200"; else printf 'Summary\nSome notes.\n'; fi
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  body='{"files":[{"id":"doc1","name":"::error::Forged failure","createdTime":"2026-08-06T09:00:00Z","webViewLink":"https://docs.google.com/document/d/doc1"}]}'
  if [[ -n "${OUT_FILE}" ]]; then echo "${body}" > "${OUT_FILE}"; echo "200"; else echo "${body}"; fi
  exit 0
elif [[ "${URL}" == */search/jql* ]]; then
  echo '{"issues":[],"isLast":true}'; exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  local out
  if ! out=$(
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    SCRIBE_JIRA_MAX_PAGES="1" \
    bash "${PRE_SCRIPT}" 2>&1
  ); then
    echo "FAIL: ${test_name} — script failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  # A line starting with "::" (after only whitespace/sanitized text) must never
  # appear — the name is `::`-encoded so it cannot be read as a workflow command.
  if grep -qE '^[[:space:]]*::error::' <<< "${out}"; then
    echo "FAIL: ${test_name} — unencoded :: reached the log as a workflow command"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi
  if ! grep -qF -- "%3A%3Aerror%3A%3AForged failure" <<< "${out}"; then
    echo "FAIL: ${test_name} — expected :: to be %3A%3A-encoded in the log"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi

  echo "PASS: ${test_name}"
}

# fullsend-ai-review finding on 129bd76: jq emits a literal NUL byte for a
# `\u0000` inside a Drive name, shifting the NUL-delimited _name/_ctime fields
# so the name's tail (here an email) lands in ${_ctime}, which is only
# strip_unsafe_chars'd, not redacted. pre-scribe must strip embedded NULs from
# each field before framing them with the real delimiter.
test_log_doc_names_nul_embedded_in_name() {
  local test_name="log-doc-names-nul-embedded-in-name"
  local runner_temp="${TMPDIR}/runner-log-nul"
  local bin="${TMPDIR}/bin-log-nul"
  mkdir -p "${runner_temp}" "${bin}"

  local sa_key="${TMPDIR}/sa-key-log-nul.json"
  local priv_key="${TMPDIR}/priv-log-nul.key"
  openssl genrsa 2048 > "${priv_key}" 2>/dev/null
  local priv_key_json
  priv_key_json=$(awk '{printf "%s\\n", $0}' "${priv_key}")
  cat > "${sa_key}" <<EOF
{
  "client_email": "test-sa@example.iam.gserviceaccount.com",
  "private_key": "${priv_key_json}"
}
EOF

  # name contains a literal embedded NUL (\u0000 in the JSON) followed by an
  # email; createdTime is a plainly recognizable sentinel so a field-shift is
  # visible if the email ends up there instead of being redacted in the name.
  cat > "${bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
URL=""
OUT_FILE=""
PREV=""
for arg in "$@"; do
  [[ "${arg}" == https://* ]] && URL="${arg}"
  [[ "${PREV}" == "-o" ]] && OUT_FILE="${arg}"
  PREV="${arg}"
done
if [[ "${URL}" == *oauth2.googleapis.com/token* ]]; then
  echo '{"access_token":"fake-token"}'; exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files/*/export* ]]; then
  if [[ -n "${OUT_FILE}" ]]; then printf 'Summary\nSome notes.\n' > "${OUT_FILE}"; echo "200"; else printf 'Summary\nSome notes.\n'; fi
  exit 0
elif [[ "${URL}" == *googleapis.com/drive/v3/files* ]]; then
  body='{"files":[{"id":"doc1","name":"Safe\u0000jane@corp.example","createdTime":"2026-08-06T09:00:00Z","webViewLink":"https://docs.google.com/document/d/doc1"}]}'
  if [[ -n "${OUT_FILE}" ]]; then echo "${body}" > "${OUT_FILE}"; echo "200"; else echo "${body}"; fi
  exit 0
elif [[ "${URL}" == */search/jql* ]]; then
  echo '{"issues":[],"isLast":true}'; exit 0
fi
exit 0
MOCKEOF
  chmod +x "${bin}/curl"

  cat > "${bin}/gh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"/git/trees"* ]]; then echo '{"tree":[]}'; else echo '[]'; fi
exit 0
MOCKEOF
  chmod +x "${bin}/gh"

  local out
  if ! out=$(
    PATH="${bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${sa_key}" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    SCRIBE_JIRA_MAX_PAGES="1" \
    bash "${PRE_SCRIPT}" 2>&1
  ); then
    echo "FAIL: ${test_name} — script failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  # The real createdTime must not be shifted out by the embedded NUL.
  if ! grep -qF -- "created: 2026-08-06T09:00:00Z" <<< "${out}"; then
    echo "FAIL: ${test_name} — createdTime field was shifted by the embedded NUL"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi
  # The email (merged with "Safe" once the NUL is stripped) must be redacted,
  # not leaked raw anywhere in the log — including via a shifted ${_ctime}.
  if grep -qF -- "jane@corp.example" <<< "${out}"; then
    echo "FAIL: ${test_name} — email leaked to the log via a NUL-shifted field"; echo "${out}"; FAILURES=$((FAILURES + 1)); return
  fi

  echo "PASS: ${test_name}"
}

# fullsend-ai-review finding on 73322ac: GNU sed's ERE has no `\d` digit class,
# so the two phone-number scrub lines in scrub_note_pii (moved from pre-scribe
# into scribe-ops.lib.sh; originally inline here) silently never matched —
# phone numbers in note bodies reached the sandboxed agent unredacted. Fixed
# by using `[0-9]` instead of `\d`, as every other pattern in this scrub
# already does.
test_scrub_note_pii_redacts_phone() {
  local test_name="scrub-note-pii-redacts-phone"
  local out
  out=$(
    SCRIPT_DIR="${SCRIPT_DIR}" FULLSEND_FORGE=github bash -c '
      # shellcheck disable=SC1091
      source "${SCRIPT_DIR}/lib/scribe-ops.lib.sh"
      scrub_note_pii "call 555-123-4567 or +44 2079460958"
    '
  )
  if [[ "${out}" != *"[REDACTED]"* ]] || [[ "${out}" == *"555-123-4567"* ]] || [[ "${out}" == *"2079460958"* ]]; then
    echo "FAIL: ${test_name} — phone number not redacted from note body: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

test_jira_closed_issues() {
  local test_name="jira/closed-issues"
  local closed_file="${TMPDIR}/jira-closed.json"
  local captured_payload="${TMPDIR}/jira-closed-payload.json"
  local jira_bin="${TMPDIR}/jira-bin-closed"
  mkdir -p "${jira_bin}"

  cat > "${jira_bin}/curl" <<MOCKEOF
#!/usr/bin/env bash
PREV=""
for arg in "\$@"; do
  if [[ "\${PREV}" == "--data" ]]; then
    printf '%s' "\${arg}" > "${captured_payload}"
  fi
  PREV="\${arg}"
done
echo '{"issues":[{"key":"PROJ-10","fields":{"summary":"Resolved task","labels":["done-label"]}},{"key":"PROJ-9","fields":{"summary":"Another task","labels":[]}}]}'
MOCKEOF
  chmod +x "${jira_bin}/curl"

  local out
  if ! out=$(
    PATH="${jira_bin}:${PATH}" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake" SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      forge_list_closed_issues "unused" "$2" 50
    ' _ "${SCRIPT_DIR}" "${closed_file}" 2>&1
  ); then
    echo "FAIL: ${test_name} — fetch failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! assert_eq "${test_name}: count" "2" "$(jq 'length' "${closed_file}")"; then return; fi
  if ! assert_eq "${test_name}: key" "PROJ-10" "$(jq -r '.[0].key' "${closed_file}")"; then return; fi
  if ! assert_eq "${test_name}: title" "Resolved task" "$(jq -r '.[0].title' "${closed_file}")"; then return; fi
  if ! assert_eq "${test_name}: labels" '["done-label"]' "$(jq -c '.[0].labels' "${closed_file}")"; then return; fi
  if ! assert_eq "${test_name}: url" "https://mock.atlassian.net/browse/PROJ-10" "$(jq -r '.[0].url' "${closed_file}")"; then return; fi

  # Verify JQL payload
  local jql max_results
  jql=$(jq -r '.jql' "${captured_payload}")
  max_results=$(jq -r '.maxResults' "${captured_payload}")
  if ! assert_eq "${test_name}: jql" 'project = "PROJ" AND statusCategory = Done AND resolved >= -30d ORDER BY resolved DESC' "${jql}"; then return; fi
  if ! assert_eq "${test_name}: maxResults" "50" "${max_results}"; then return; fi

  echo "PASS: ${test_name}"
}

test_jira_closed_issues_failure_fallback() {
  local test_name="jira/closed-issues-failure-fallback"
  local closed_file="${TMPDIR}/jira-closed-fail.json"
  local jira_bin="${TMPDIR}/jira-bin-closed-fail"
  mkdir -p "${jira_bin}"

  cat > "${jira_bin}/curl" <<'MOCKEOF'
#!/usr/bin/env bash
exit 22
MOCKEOF
  chmod +x "${jira_bin}/curl"

  local out
  if ! out=$(
    PATH="${jira_bin}:${PATH}" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake" SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      forge_list_closed_issues "unused" "$2" 50
    ' _ "${SCRIPT_DIR}" "${closed_file}" 2>&1
  ); then
    echo "FAIL: ${test_name} — function failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  if ! assert_eq "${test_name}: fallback empty array" "[]" "$(jq -c '.' "${closed_file}")"; then return; fi

  echo "PASS: ${test_name}"
}

# JIRA_API_URL (#1876): REST calls go to the API gateway, trailing slash
# stripped, while backlog links keep the site URL. Unset falls back to
# JIRA_BASE_URL.
run_jira_api_url_fetch() {
  local api_url="$1" url_log="$2" backlog="$3"
  local jira_bin="${TMPDIR}/jira-bin-api-url"
  mkdir -p "${jira_bin}"
  cat > "${jira_bin}/curl" <<MOCKEOF
#!/usr/bin/env bash
for arg in "\$@"; do
  [[ "\${arg}" == https://* ]] && echo "\${arg}" >> "${url_log}"
done
echo '{"issues":[{"key":"PROJ-5","fields":{"summary":"Fifth","description":null,"labels":[]}}],"isLast":true}'
MOCKEOF
  chmod +x "${jira_bin}/curl"
  : > "${url_log}"
  PATH="${jira_bin}:${PATH}" JIRA_API_URL="${api_url}" \
  JIRA_BASE_URL="https://mock.atlassian.net" JIRA_USER_EMAIL="bot@mock.example" \
  JIRA_TOKEN="fake" SCRIBE_JIRA_PROJECT="PROJ" bash -c '
    set -euo pipefail
    _gha_sanitize() { printf "%s" "$1"; }
    source "$1/lib/jira-scribe-ops.lib.sh"
    forge_fetch_open_issues_raw "unused" "$2"
    forge_filter_issues_to_backlog "$2" "$3"
  ' _ "${SCRIPT_DIR}" "${TMPDIR}/jira-api-url-raw.json" "${backlog}" 2>&1
}

test_jira_api_url_routing() {
  local test_name="jira/api-url-routing"
  local url_log="${TMPDIR}/jira-api-url-urls.log" backlog="${TMPDIR}/jira-api-url-backlog.json"
  local gateway="https://api.atlassian.com/ex/jira/11111111-2222-3333-4444-555555555555"
  local out
  if ! out=$(run_jira_api_url_fetch "${gateway}/" "${url_log}" "${backlog}"); then
    echo "FAIL: ${test_name} — fetch failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! assert_eq "${test_name}: rest url" "${gateway}/rest/api/3/search/jql" "$(sort -u "${url_log}")"; then return; fi
  if ! assert_eq "${test_name}: link" "https://mock.atlassian.net/browse/PROJ-5" "$(jq -r '.[0].url' "${backlog}")"; then return; fi

  if ! out=$(run_jira_api_url_fetch "" "${url_log}" "${backlog}"); then
    echo "FAIL: ${test_name} — fallback fetch failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! assert_eq "${test_name}: fallback rest url" "https://mock.atlassian.net/rest/api/3/search/jql" "$(sort -u "${url_log}")"; then return; fi

  if out=$(run_jira_api_url_fetch "http://api.atlassian.com/ex/jira/x" "${url_log}" "${backlog}"); then
    echo "FAIL: ${test_name} — non-https JIRA_API_URL was accepted"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! assert_eq "${test_name}: non-https no request" "" "$(cat "${url_log}")"; then return; fi

  echo "PASS: ${test_name}"
}

# The Jira write path needs FULLSEND_DIR (tracker.jira lives in its
# config.yaml). pre-scribe.sh must fail before any network call, so a missing
# value is caught before the agent runs rather than in post-scribe.sh.
test_jira_missing_fullsend_dir_fails_preflight() {
  local test_name="jira/missing-fullsend-dir-fails-preflight"
  local runner_temp="${TMPDIR}/runner-jira-no-dir"
  local jira_bin="${TMPDIR}/jira-bin-no-dir"
  local call_log="${TMPDIR}/jira-no-dir-calls.log"
  mkdir -p "${runner_temp}" "${jira_bin}"
  : > "${call_log}"

  local tool
  for tool in curl gh; do
    cat > "${jira_bin}/${tool}" <<MOCKEOF
#!/usr/bin/env bash
echo "${tool} \$*" >> "${call_log}"
exit 0
MOCKEOF
    chmod +x "${jira_bin}/${tool}"
  done

  local out rc=0
  out=$(
    PATH="${jira_bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${TMPDIR}/missing-sa-key.json" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_USER_EMAIL="bot@mock.example" \
    JIRA_TOKEN="fake-jira-token" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    FULLSEND_DIR="" \
    bash "${PRE_SCRIPT}" 2>&1
  ) || rc=$?

  if [[ ${rc} -eq 0 ]]; then
    echo "FAIL: ${test_name} — pre-scribe succeeded without FULLSEND_DIR"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ "${out}" != *"FULLSEND_DIR must be set"* ]]; then
    echo "FAIL: ${test_name} — expected FULLSEND_DIR error, got: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! assert_eq "${test_name}: no network calls" "" "$(cat "${call_log}")"; then return; fi
  if [[ -e "${runner_temp}/scribe-workspace" ]]; then
    echo "FAIL: ${test_name} — workspace was prepared before the preflight failed"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# OAuth 2.0 client credentials (#1926). Scribe runs are not Jira-sourced, so
# `fullsend run` does not set JIRA_API_URL: without it pre-scribe.sh fails
# before any network call. With it, backlog reads send a minted Bearer
# token to the gateway, and the secret reaches no argv and no output.
test_jira_client_credentials() {
  local test_name="jira/client-credentials"
  local runner_temp="${TMPDIR}/runner-jira-client"
  local jira_bin="${TMPDIR}/jira-bin-client"
  local call_log="${TMPDIR}/jira-client-calls.log"
  local secret="client-secret-DO-NOT-LEAK"
  local gateway="https://api.atlassian.com/ex/jira/cloud-1"
  mkdir -p "${runner_temp}" "${jira_bin}"
  : > "${call_log}"

  cat > "${jira_bin}/curl" <<MOCKEOF
#!/usr/bin/env bash
echo "curl \$*" >> "${call_log}"
for arg in "\$@"; do
  if [[ "\${arg}" == "https://auth.atlassian.com/oauth/token" ]]; then
    cat > /dev/null
    printf '{"access_token":"minted-access-token","expires_in":3600}\n200'
    exit 0
  fi
done
echo '{"issues":[],"isLast":true}'
MOCKEOF
  cat > "${jira_bin}/gh" <<MOCKEOF
#!/usr/bin/env bash
echo "gh \$*" >> "${call_log}"
exit 0
MOCKEOF
  chmod +x "${jira_bin}/curl" "${jira_bin}/gh"

  local out rc=0
  out=$(
    PATH="${jira_bin}:${PATH}" \
    RUNNER_TEMP="${runner_temp}" \
    FULLSEND_FORGE="github" \
    FULLSEND_TRACKER="jira" \
    SCRIBE_REPO="mock-org/mock-repo" \
    SCRIBE_SEARCH_QUERY="test query" \
    GOOGLE_APPLICATION_CREDENTIALS="${TMPDIR}/missing-sa-key.json" \
    GH_TOKEN="fake-gh-token" \
    JIRA_BASE_URL="https://mock.atlassian.net" \
    JIRA_TOKEN="" \
    FULLSEND_JIRA_CLIENT_ID="client-id-1" \
    FULLSEND_JIRA_CLIENT_SECRET="${secret}" \
    JIRA_API_URL="" \
    SCRIBE_JIRA_PROJECT="PROJ" \
    FULLSEND_DIR="${TMPDIR}/dot-fullsend" \
    bash "${PRE_SCRIPT}" 2>&1
  ) || rc=$?
  if [[ ${rc} -eq 0 || "${out}" != *"JIRA_API_URL (the Atlassian API gateway URL) must be set"* ]]; then
    echo "FAIL: ${test_name} — expected a JIRA_API_URL error without it, got rc=${rc}: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if ! assert_eq "${test_name}: no network calls without JIRA_API_URL" "" "$(cat "${call_log}")"; then return; fi

  if ! out=$(
    PATH="${jira_bin}:${PATH}" GITHUB_ACTIONS="true" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_API_URL="${gateway}" JIRA_TOKEN="" \
    FULLSEND_JIRA_CLIENT_ID="client-id-1" FULLSEND_JIRA_CLIENT_SECRET="${secret}" \
    SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      forge_fetch_open_issues_raw "unused" "$2"
    ' _ "${SCRIPT_DIR}" "${TMPDIR}/jira-client-raw.json" 2>&1
  ); then
    echo "FAIL: ${test_name} — fetch with client credentials failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [[ "${out}" != *"::add-mask::minted-access-token"* ]] \
    || ! grep -F -- "--oauth2-bearer minted-access-token" "${call_log}" | grep -qF "${gateway}/rest/api/3/search/jql" \
    || grep -qF "${secret}" "${call_log}" || [[ "${out}" == *"${secret}"* ]]; then
    echo "FAIL: ${test_name} — expected a masked minted Bearer token to JIRA_API_URL and no secret in argv or output"
    cat "${call_log}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  # The documented setup maps only the client variables, so JIRA_TOKEN is
  # unset, not empty, under set -u.
  if ! out=$(
    env -u JIRA_TOKEN PATH="${jira_bin}:${PATH}" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_API_URL="${gateway}" \
    FULLSEND_JIRA_CLIENT_ID="client-id-1" FULLSEND_JIRA_CLIENT_SECRET="${secret}" \
    SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      forge_fetch_open_issues_raw "unused" "$2"
    ' _ "${SCRIPT_DIR}" "${TMPDIR}/jira-client-raw-unset.json" 2>&1
  ); then
    echo "FAIL: ${test_name} — fetch with JIRA_TOKEN unset failed: ${out}"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# A first mint inside a command substitution, with stdout redirected to a
# file, sends its mask line to stderr. When the REST call then fails, the
# error that echoes curl's stderr must not print the token.
test_jira_client_mint_then_curl_failure() {
  local test_name="jira/client-subshell-mint-curl-failure"
  local jira_bin="${TMPDIR}/jira-bin-mint-fail"
  local state="${TMPDIR}/jira-mint-fail-count"
  mkdir -p "${jira_bin}"
  rm -f "${state}"

  # The first token request (at load) is refused; later ones succeed. REST
  # calls fail like a dropped connection.
  cat > "${jira_bin}/curl" <<MOCKEOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\${arg}" == "https://auth.atlassian.com/oauth/token" ]]; then
    cat > /dev/null
    n=0; [[ -f "${state}" ]] && n="\$(cat "${state}")"
    printf '%s' "\$((n + 1))" > "${state}"
    if [[ "\${n}" -eq 0 ]]; then printf '{}\n401'; else printf '{"access_token":"subshell-tok-xyz","expires_in":3600}\n200'; fi
    exit 0
  fi
done
echo "curl: (7) Failed to connect" >&2
exit 7
MOCKEOF
  chmod +x "${jira_bin}/curl"

  local rc=0
  env -u JIRA_TOKEN PATH="${jira_bin}:${PATH}" GITHUB_ACTIONS="true" \
    JIRA_BASE_URL="https://mock.atlassian.net" JIRA_API_URL="https://api.atlassian.com/ex/jira/cloud-1" \
    FULLSEND_JIRA_CLIENT_ID="client-id-1" FULLSEND_JIRA_CLIENT_SECRET="mint-fail-secret" \
    SCRIBE_JIRA_PROJECT="PROJ" bash -c '
      set -euo pipefail
      _gha_sanitize() { printf "%s" "$1"; }
      source "$1/lib/jira-scribe-ops.lib.sh"
      r="$(_scribe_jira_api_with_status GET /myself)" || true
    ' _ "${SCRIPT_DIR}" > "${TMPDIR}/mint-fail.out" 2> "${TMPDIR}/mint-fail.err" || rc=$?
  if [[ ${rc} -ne 0 ]] || ! grep -qF "Jira API error: curl failed" "${TMPDIR}/mint-fail.err" \
    || grep -h "subshell-tok-xyz" "${TMPDIR}/mint-fail.out" "${TMPDIR}/mint-fail.err" | grep -qv '^::add-mask::'; then
    echo "FAIL: ${test_name} — the token was printed outside a mask line, or no curl error was reported (rc=${rc})"
    FAILURES=$((FAILURES + 1))
    return
  fi
  echo "PASS: ${test_name}"
}

# --- Run tests ---

# GitHub tests
test_pagination_filters_prs
test_body_truncation
test_short_body_preserved
test_empty_issues
test_null_body
test_metadata_fields
test_metadata_truncated
test_labels_milestone_preserved
test_truncation_detection_logic

# GitLab tests
test_gitlab_normalization
test_gitlab_body_truncation
test_gitlab_null_body
test_gitlab_labels_milestone_preserved

# Jira tests
test_jira_backlog_pagination
test_jira_backlog_page_cap_truncation
test_jira_closed_issues
test_jira_closed_issues_failure_fallback
test_jira_api_url_routing
test_jira_missing_fullsend_dir_fails_preflight
test_jira_client_credentials
test_jira_client_mint_then_curl_failure
test_stale_meta_cleared_on_failed_search
run_mask_test "mask-skipped-outside-gha" ""
run_mask_test "mask-skipped-gha-false" "false"
run_mask_test "mask-printed-on-gha" "true"
test_meeting_doc_names_persisted
test_log_doc_names_sanitized
test_log_doc_names_no_command_injection
test_log_doc_names_nul_embedded_in_name
test_scrub_note_pii_redacts_phone

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
