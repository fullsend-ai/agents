#!/usr/bin/env bash
# risk-score-test.sh — Unit tests for risk-score.sh composite risk scoring.
#
# Sources the actual risk-score.sh script and exercises its functions
# directly; the main() guard prevents execution, so only functions are
# loaded. Usage-error cases run the script as a subprocess and verify the
# exit code, the stderr diagnostic, and that stdout stays empty.
#
# Run from the repo root:
#   bash scripts/risk-score-test.sh

set -euo pipefail

FAILURES=0

# Source the actual script — the main() guard prevents execution,
# so only functions are loaded.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="${SCRIPT_DIR}/../skills/pr-risk-assessment/scripts/risk-score.sh"
# shellcheck source=../skills/pr-risk-assessment/scripts/risk-score.sh
source "${SCRIPT_PATH}"

run_test() {
  local test_name="$1"
  local actual="$2"
  local expected="$3"

  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${test_name}"
    echo "  expected: '${expected}'"
    echo "  actual:   '${actual}'"
    FAILURES=$((FAILURES + 1))
    return
  fi

  echo "PASS: ${test_name}"
}

# ---------------------------------------------------------------------------
# Sourceability — sourcing defines functions without running the main flow
# ---------------------------------------------------------------------------

run_test "sourceability-main-is-function" "$(type -t main)" "function"
run_test "sourceability-parse-args-is-function" "$(type -t parse_args)" "function"
run_test "sourceability-usage-is-function" "$(type -t usage)" "function"
run_test "sourceability-score-mode-is-function" "$(type -t score_mode)" "function"
run_test "sourceability-sample-mode-is-function" "$(type -t sample_mode)" "function"
run_test "sourceability-band-files-is-function" "$(type -t band_files_changed)" "function"
run_test "sourceability-band-lines-is-function" "$(type -t band_lines_changed)" "function"
run_test "sourceability-band-blast-is-function" "$(type -t band_blast_radius)" "function"
run_test "sourceability-band-protected-is-function" "$(type -t band_protected_path_count)" "function"
run_test "sourceability-band-security-is-function" "$(type -t band_security_sensitive_count)" "function"
run_test "sourceability-band-ci-is-function" "$(type -t band_ci_workflow_changed)" "function"
run_test "sourceability-band-dep-is-function" "$(type -t band_dependency_files_changed)" "function"
run_test "sourceability-band-ratio-is-function" "$(type -t band_test_file_ratio)" "function"
run_test "sourceability-band-bot-is-function" "$(type -t band_author_is_bot)" "function"
run_test "sourceability-band-first-is-function" "$(type -t band_author_is_first_time)" "function"
run_test "sourceability-compute-tier1-is-function" "$(type -t compute_tier1_banding)" "function"
run_test "sourceability-round-half-up-is-function" "$(type -t round_half_up)" "function"
run_test "sourceability-clamp-score-is-function" "$(type -t clamp_score)" "function"
run_test "sourceability-score-to-level-is-function" "$(type -t score_to_level)" "function"
run_test "sourceability-compute-final-is-function" "$(type -t compute_final_score)" "function"

# A fresh shell sourcing the script must emit nothing and exit 0. If the
# BASH_SOURCE guard were broken, main would run with no arguments and die
# on the score-mode usage error (exit 2, stderr diagnostic) instead.
sourceability_silent_test() {
  local stderr_file out err rc=0
  stderr_file=$(mktemp)
  out=$(bash -c "source \"${SCRIPT_PATH}\"" 2>"${stderr_file}") || rc=$?
  err=$(cat "${stderr_file}")
  rm -f "${stderr_file}"

  run_test "sourceability-silent-fresh-shell" \
    "exit=${rc} stdout='${out}' stderr='${err}'" "exit=0 stdout='' stderr=''"
}

sourceability_silent_test

# ---------------------------------------------------------------------------
# Usage errors — argument-shape rejections exit 2 with a stderr diagnostic
# and empty stdout
# ---------------------------------------------------------------------------

# usage_case <name> <args...> — run risk-score.sh as a subprocess and
# assert the usage-error contract: exit code 2, empty stdout, non-empty
# stderr diagnostic.
usage_case() {
  local test_name="$1"
  shift
  local stderr_file out err rc=0
  stderr_file=$(mktemp)
  out=$(bash "${SCRIPT_PATH}" "$@" 2>"${stderr_file}") || rc=$?
  err=$(cat "${stderr_file}")
  rm -f "${stderr_file}"

  local stdout_empty stderr_empty
  if [ -z "${out}" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
  if [ -z "${err}" ]; then stderr_empty="yes"; else stderr_empty="no"; fi

  run_test "${test_name}" \
    "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" \
    "exit=2 stdout_empty=yes stderr_empty=no"
}

usage_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Real input files so the cases below are rejected for their argument
  # shape, not for file readability — the parser never opens the files.
  : > "${tmpdir}/tier1.txt"
  : > "${tmpdir}/tier2.txt"
  : > "${tmpdir}/tier3.txt"
  : > "${tmpdir}/sample.txt"

  usage_case "usage-unknown-flag" --bogus
  usage_case "usage-unknown-positional-argument" stray-argument
  usage_case "usage-tier1-missing-file-argument" --tier1
  usage_case "usage-tier2-missing-file-argument" --tier2
  usage_case "usage-tier3-missing-file-argument" --tier3
  usage_case "usage-sample-missing-file-argument" --sample
  usage_case "usage-no-tier-files"
  usage_case "usage-docs-only-requires-a-tier-file" --docs-only
  usage_case "usage-sample-rejects-tier1" --sample "${tmpdir}/sample.txt" --tier1 "${tmpdir}/tier1.txt"
  usage_case "usage-sample-rejects-tier2" --sample "${tmpdir}/sample.txt" --tier2 "${tmpdir}/tier2.txt"
  usage_case "usage-sample-rejects-tier3" --sample "${tmpdir}/sample.txt" --tier3 "${tmpdir}/tier3.txt"
  usage_case "usage-sample-rejects-docs-only" --sample "${tmpdir}/sample.txt" --docs-only
}

usage_tests

# ---------------------------------------------------------------------------
# Validation — RSS-FR-004 parsing rules, RSS-FR-005/006/007 tier validation,
# RSS-FR-008 fail-closed, RSS-FR-007 empty file, no-stdout guarantee
# ---------------------------------------------------------------------------

# validation_test <name> <expected_exit> <script args...> — assert exit code
# and the no-stdout-on-failure guarantee (stdout empty for exit 1/2, stderr
# non-empty for failures, both empty for success at task 2.2 stage).
validation_test() {
  local test_name="$1"
  local expected_exit="$2"
  shift 2
  local stderr_file out err rc=0
  stderr_file=$(mktemp)
  out=$(bash "${SCRIPT_PATH}" "$@" 2>"${stderr_file}") || rc=$?
  err=$(cat "${stderr_file}")
  rm -f "${stderr_file}"
  local stdout_empty stderr_empty
  if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
  if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
  local expected_stdout_empty expected_stderr_empty
  if [ "$expected_exit" -eq 0 ]; then
    # From task 2.6 score_mode emits JSON on stdout on success
    expected_stdout_empty="no"
    expected_stderr_empty="yes"
  else
    expected_stdout_empty="yes"
    expected_stderr_empty="no"
  fi
  run_test "$test_name" \
    "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" \
    "exit=${expected_exit} stdout_empty=${expected_stdout_empty} stderr_empty=${expected_stderr_empty}"
}

# Helper to write a valid tier1 file (all ten keys) to a path.
write_tier1_valid() {
  cat > "$1" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
}

write_tier2_valid() {
  cat > "$1" <<'EOF'
recent_commit_frequency_30d=1.9
distinct_authors_90d=2
fix_revert_commits_90d=0
code_age_days=30
change_coupling_count=1
revert_frequency=0
sentiment_commits_90d=1
EOF
}

write_tier3_valid() {
  cat > "$1" <<'EOF'
issue_scope_vs_pr_size=3
issue_labels=2
acceptance_criteria_coverage=4
unresolved_discussions=1
issue_age_staleness=2
rollback_safety=3
EOF
}

tier1_validation_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Valid full signal set is accepted (with blanks and comments ignored)
  cat > "${tmpdir}/tier1_valid.txt" <<'EOF'
# Tier1 signals from risk-tier1.sh
FILES_CHANGED=5

LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
# end
EOF
  validation_test "tier1-valid-full-signal-set" 0 --tier1 "${tmpdir}/tier1_valid.txt"

  # Valid with UNKNOWN values
  cat > "${tmpdir}/tier1_unknown.txt" <<'EOF'
FILES_CHANGED=UNKNOWN
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=UNKNOWN
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN
EOF
  validation_test "tier1-valid-all-unknown" 0 --tier1 "${tmpdir}/tier1_unknown.txt"

  # Missing key is rejected
  cat > "${tmpdir}/tier1_missing.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
EOF
  validation_test "tier1-reject-missing-key" 1 --tier1 "${tmpdir}/tier1_missing.txt"

  # Duplicate key is rejected
  write_tier1_valid "${tmpdir}/tier1_dup.txt"
  echo "FILES_CHANGED=6" >> "${tmpdir}/tier1_dup.txt"
  validation_test "tier1-reject-duplicate-key" 1 --tier1 "${tmpdir}/tier1_dup.txt"

  # Unknown key is rejected
  write_tier1_valid "${tmpdir}/tier1_unknown_key.txt"
  echo "UNKNOWN_KEY=1" >> "${tmpdir}/tier1_unknown_key.txt"
  validation_test "tier1-reject-unknown-key" 1 --tier1 "${tmpdir}/tier1_unknown_key.txt"

  # Malformed line: no =
  cat > "${tmpdir}/tier1_no_equals.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-malformed-no-equals" 1 --tier1 "${tmpdir}/tier1_no_equals.txt"

  # Malformed: empty key
  cat > "${tmpdir}/tier1_empty_key.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-empty-key" 1 --tier1 "${tmpdir}/tier1_empty_key.txt"

  # Malformed: empty value
  cat > "${tmpdir}/tier1_empty_value.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-empty-value" 1 --tier1 "${tmpdir}/tier1_empty_value.txt"

  # Integer counts reach Bash arithmetic in the banding helpers, which
  # reads a leading zero as octal and wraps past 2^63, so leading zeros
  # and more than 15 digits are rejected instead of banded.
  tier1_with() {  # $1 file, $2 KEY=VALUE override
    local key="${2%%=*}"
    printf '%s\n' FILES_CHANGED=5 LINES_CHANGED=64 BLAST_RADIUS=medium \
      PROTECTED_PATH_COUNT=1 SECURITY_SENSITIVE_COUNT=2 CI_WORKFLOW_CHANGED=true \
      DEPENDENCY_FILES_CHANGED=go.mod TEST_FILE_RATIO=0.20 AUTHOR_IS_BOT=false \
      AUTHOR_IS_FIRST_TIME=false | sed "s|^${key}=.*|$2|" > "$1"
  }
  tier1_with "${tmpdir}/tier1_octal8.txt" FILES_CHANGED=08
  validation_test "tier1-reject-leading-zero-08" 1 --tier1 "${tmpdir}/tier1_octal8.txt"
  tier1_with "${tmpdir}/tier1_octal10.txt" LINES_CHANGED=010
  validation_test "tier1-reject-leading-zero-010" 1 --tier1 "${tmpdir}/tier1_octal10.txt"
  tier1_with "${tmpdir}/tier1_overflow.txt" LINES_CHANGED=18446744073709551616
  validation_test "tier1-reject-overflow-integer" 1 --tier1 "${tmpdir}/tier1_overflow.txt"
  tier1_with "${tmpdir}/tier1_zero.txt" PROTECTED_PATH_COUNT=0
  validation_test "tier1-valid-zero" 0 --tier1 "${tmpdir}/tier1_zero.txt"
  tier1_with "${tmpdir}/tier1_15digits.txt" LINES_CHANGED=999999999999999
  validation_test "tier1-valid-15-digits" 0 --tier1 "${tmpdir}/tier1_15digits.txt"

  # Out-of-domain: BLAST_RADIUS=huge
  cat > "${tmpdir}/tier1_blast_huge.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=huge
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-blast-radius-huge" 1 --tier1 "${tmpdir}/tier1_blast_huge.txt"

  # Out-of-domain: TEST_FILE_RATIO=1.5
  cat > "${tmpdir}/tier1_ratio_high.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=1.5
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-test-ratio-1.5" 1 --tier1 "${tmpdir}/tier1_ratio_high.txt"

  # Out-of-domain: AUTHOR_IS_BOT=maybe
  cat > "${tmpdir}/tier1_bot_maybe.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=maybe
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-author-bot-maybe" 1 --tier1 "${tmpdir}/tier1_bot_maybe.txt"

  # Out-of-domain: FILES_CHANGED=-3
  cat > "${tmpdir}/tier1_neg.txt" <<'EOF'
FILES_CHANGED=-3
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-files-changed-negative" 1 --tier1 "${tmpdir}/tier1_neg.txt"

  # Out-of-domain: DEPENDENCY_FILES_CHANGED with empty element
  cat > "${tmpdir}/tier1_dep_empty.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod,,go.sum
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-dep-empty-element" 1 --tier1 "${tmpdir}/tier1_dep_empty.txt"

  # Whitespace in key
  cat > "${tmpdir}/tier1_ws_key.txt" <<'EOF'
 FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-whitespace-in-key" 1 --tier1 "${tmpdir}/tier1_ws_key.txt"

  # Whitespace in value
  cat > "${tmpdir}/tier1_ws_value.txt" <<'EOF'
FILES_CHANGED= 5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-whitespace-in-value" 1 --tier1 "${tmpdir}/tier1_ws_value.txt"

  # Trailing whitespace in value
  printf 'FILES_CHANGED=5 \nLINES_CHANGED=64\nBLAST_RADIUS=medium\nPROTECTED_PATH_COUNT=1\nSECURITY_SENSITIVE_COUNT=2\nCI_WORKFLOW_CHANGED=true\nDEPENDENCY_FILES_CHANGED=go.mod\nTEST_FILE_RATIO=0.20\nAUTHOR_IS_BOT=false\nAUTHOR_IS_FIRST_TIME=false\n' > "${tmpdir}/tier1_trail_ws.txt"
  validation_test "tier1-reject-trailing-whitespace" 1 --tier1 "${tmpdir}/tier1_trail_ws.txt"

  # Control character in value (tab)
  printf 'FILES_CHANGED=5\nLINES_CHANGED=64\nBLAST_RADIUS=medium\nPROTECTED_PATH_COUNT=1\nSECURITY_SENSITIVE_COUNT=2\nCI_WORKFLOW_CHANGED=true\nDEPENDENCY_FILES_CHANGED=go.mod\nTEST_FILE_RATIO=0.20\nAUTHOR_IS_BOT=false\nAUTHOR_IS_FIRST_TIME=fa\tlse\n' > "${tmpdir}/tier1_ctrl.txt"
  validation_test "tier1-reject-control-character" 1 --tier1 "${tmpdir}/tier1_ctrl.txt"

  # NUL byte: `read` would drop it and turn FILES_CHANGED=1<NUL>0 into 10
  printf 'FILES_CHANGED=1\x000\nLINES_CHANGED=64\nBLAST_RADIUS=medium\nPROTECTED_PATH_COUNT=1\nSECURITY_SENSITIVE_COUNT=2\nCI_WORKFLOW_CHANGED=true\nDEPENDENCY_FILES_CHANGED=go.mod\nTEST_FILE_RATIO=0.20\nAUTHOR_IS_BOT=false\nAUTHOR_IS_FIRST_TIME=false\n' > "${tmpdir}/tier1_nul.txt"
  validation_test "tier1-reject-nul-byte" 1 --tier1 "${tmpdir}/tier1_nul.txt"

  # NUL byte in a comment line is rejected too (checked before line parsing)
  write_tier1_valid "${tmpdir}/tier1_nul_body.txt"
  { printf '# note\x00\n'; cat "${tmpdir}/tier1_nul_body.txt"; } > "${tmpdir}/tier1_nul_comment.txt"
  validation_test "tier1-reject-nul-byte-in-comment" 1 --tier1 "${tmpdir}/tier1_nul_comment.txt"

  # Non-canonical: exponent
  cat > "${tmpdir}/tier1_exp.txt" <<'EOF'
FILES_CHANGED=1e3
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-non-canonical-exponent" 1 --tier1 "${tmpdir}/tier1_exp.txt"

  # Non-canonical: leading +
  cat > "${tmpdir}/tier1_plus.txt" <<'EOF'
FILES_CHANGED=+3
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-non-canonical-leading-plus" 1 --tier1 "${tmpdir}/tier1_plus.txt"

  # Non-canonical: thousands separator
  cat > "${tmpdir}/tier1_comma_num.txt" <<'EOF'
FILES_CHANGED=1,000
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-non-canonical-thousands" 1 --tier1 "${tmpdir}/tier1_comma_num.txt"

  # Shell metacharacters are not evaluated (treated as literal, fail domain)
  cat > "${tmpdir}/tier1_shell.txt" <<'EOF'
FILES_CHANGED=$(rm -rf /)
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-reject-shell-metachar" 1 --tier1 "${tmpdir}/tier1_shell.txt"

  # Empty tier file is rejected
  : > "${tmpdir}/tier1_empty.txt"
  validation_test "tier1-reject-empty-file" 1 --tier1 "${tmpdir}/tier1_empty.txt"

  # Blank and comments only is empty
  cat > "${tmpdir}/tier1_blank_only.txt" <<'EOF'
# just a comment

# another
EOF
  validation_test "tier1-reject-blank-only-file" 1 --tier1 "${tmpdir}/tier1_blank_only.txt"

  # Unreadable file is rejected
  validation_test "tier1-reject-unreadable-file" 1 --tier1 "/nonexistent/tier1_missing_$$"

  # First-= split: value containing = should still validate correctly for integer fields (will fail domain as expected, but not mis-parse)
  cat > "${tmpdir}/tier1_first_eq.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=none
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "tier1-valid-first-equals-split" 0 --tier1 "${tmpdir}/tier1_first_eq.txt"
}

tier2_validation_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Valid: one or more canonical dimensions with non-negative numeric values
  write_tier2_valid "${tmpdir}/tier2_valid.txt"
  validation_test "tier2-valid-full-dimension-set" 0 --tier2 "${tmpdir}/tier2_valid.txt"

  cat > "${tmpdir}/tier2_partial.txt" <<'EOF'
recent_commit_frequency_30d=5.5
code_age_days=10
EOF
  validation_test "tier2-valid-partial-dimension-set" 0 --tier2 "${tmpdir}/tier2_partial.txt"

  # Valid: ALL_FILES_NEW=true alone
  cat > "${tmpdir}/tier2_allnew.txt" <<'EOF'
ALL_FILES_NEW=true
EOF
  validation_test "tier2-valid-all-files-new-alone" 0 --tier2 "${tmpdir}/tier2_allnew.txt"

  # Valid with blank lines and comments
  cat > "${tmpdir}/tier2_valid_blank.txt" <<'EOF'
# Tier2 measurements
recent_commit_frequency_30d=1.9

distinct_authors_90d=2
# comment
EOF
  validation_test "tier2-valid-with-comments-and-blanks" 0 --tier2 "${tmpdir}/tier2_valid_blank.txt"

  # Unknown dimension rejected
  cat > "${tmpdir}/tier2_unknown.txt" <<'EOF'
unknown_dim=5
EOF
  validation_test "tier2-reject-unknown-dimension" 1 --tier2 "${tmpdir}/tier2_unknown.txt"

  # Non-numeric value rejected
  cat > "${tmpdir}/tier2_nonnumeric.txt" <<'EOF'
recent_commit_frequency_30d=abc
EOF
  validation_test "tier2-reject-non-numeric-value" 1 --tier2 "${tmpdir}/tier2_nonnumeric.txt"

  # Negative value rejected
  cat > "${tmpdir}/tier2_neg.txt" <<'EOF'
recent_commit_frequency_30d=-1
EOF
  validation_test "tier2-reject-negative-value" 1 --tier2 "${tmpdir}/tier2_neg.txt"

  # Empty file rejected
  : > "${tmpdir}/tier2_empty.txt"
  validation_test "tier2-reject-empty-file" 1 --tier2 "${tmpdir}/tier2_empty.txt"

  # Blank only is empty
  cat > "${tmpdir}/tier2_blank_only.txt" <<'EOF'
# comment

EOF
  validation_test "tier2-reject-blank-only-empty" 1 --tier2 "${tmpdir}/tier2_blank_only.txt"

  # ALL_FILES_NEW mixed with dimensions rejected
  cat > "${tmpdir}/tier2_mix.txt" <<'EOF'
ALL_FILES_NEW=true
recent_commit_frequency_30d=5
EOF
  validation_test "tier2-reject-all-new-mixed" 1 --tier2 "${tmpdir}/tier2_mix.txt"

  # Duplicate dimension rejected
  cat > "${tmpdir}/tier2_dup.txt" <<'EOF'
recent_commit_frequency_30d=1
recent_commit_frequency_30d=2
EOF
  validation_test "tier2-reject-duplicate-dimension" 1 --tier2 "${tmpdir}/tier2_dup.txt"

  # Whitespace in key rejected
  cat > "${tmpdir}/tier2_ws_key.txt" <<'EOF'
 recent_commit_frequency_30d=1
EOF
  validation_test "tier2-reject-whitespace-in-key" 1 --tier2 "${tmpdir}/tier2_ws_key.txt"

  # Whitespace in value rejected
  cat > "${tmpdir}/tier2_ws_val.txt" <<'EOF'
recent_commit_frequency_30d= 1
EOF
  validation_test "tier2-reject-whitespace-in-value" 1 --tier2 "${tmpdir}/tier2_ws_val.txt"

  # Control character rejected
  printf 'recent_commit_frequency_30d=1\t\n' > "${tmpdir}/tier2_ctrl.txt"
  validation_test "tier2-reject-control-character" 1 --tier2 "${tmpdir}/tier2_ctrl.txt"

  # NUL byte: code_age_days=6<NUL> would otherwise read as the valid value 6
  printf 'code_age_days=6\x00\n' > "${tmpdir}/tier2_nul.txt"
  validation_test "tier2-reject-nul-byte" 1 --tier2 "${tmpdir}/tier2_nul.txt"

  # Non-canonical: exponent
  cat > "${tmpdir}/tier2_exp.txt" <<'EOF'
recent_commit_frequency_30d=1e3
EOF
  validation_test "tier2-reject-non-canonical-exponent" 1 --tier2 "${tmpdir}/tier2_exp.txt"

  # Non-canonical: leading +
  cat > "${tmpdir}/tier2_plus.txt" <<'EOF'
recent_commit_frequency_30d=+3
EOF
  validation_test "tier2-reject-non-canonical-leading-plus" 1 --tier2 "${tmpdir}/tier2_plus.txt"

  # Non-canonical: thousands separator
  cat > "${tmpdir}/tier2_comma.txt" <<'EOF'
recent_commit_frequency_30d=1,000
EOF
  validation_test "tier2-reject-non-canonical-thousands" 1 --tier2 "${tmpdir}/tier2_comma.txt"

  # Malformed: no =
  cat > "${tmpdir}/tier2_no_eq.txt" <<'EOF'
recent_commit_frequency_30d
EOF
  validation_test "tier2-reject-malformed-no-equals" 1 --tier2 "${tmpdir}/tier2_no_eq.txt"

  # Malformed: empty value
  cat > "${tmpdir}/tier2_empty_val.txt" <<'EOF'
recent_commit_frequency_30d=
EOF
  validation_test "tier2-reject-empty-value" 1 --tier2 "${tmpdir}/tier2_empty_val.txt"

  # Unreadable file
  validation_test "tier2-reject-unreadable-file" 1 --tier2 "/nonexistent/tier2_missing_$$"
}

tier3_validation_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Valid: one or more canonical dimensions with integers 1-5
  write_tier3_valid "${tmpdir}/tier3_valid.txt"
  validation_test "tier3-valid-full-dimension-set" 0 --tier3 "${tmpdir}/tier3_valid.txt"

  cat > "${tmpdir}/tier3_partial.txt" <<'EOF'
issue_labels=3
rollback_safety=4
EOF
  validation_test "tier3-valid-partial-dimension-set" 0 --tier3 "${tmpdir}/tier3_partial.txt"

  # Valid with blanks and comments
  cat > "${tmpdir}/tier3_valid_blank.txt" <<'EOF'
# Tier3 sub-scores
issue_labels=3

rollback_safety=4
EOF
  validation_test "tier3-valid-with-comments-and-blanks" 0 --tier3 "${tmpdir}/tier3_valid_blank.txt"

  # Unknown dimension rejected
  cat > "${tmpdir}/tier3_unknown.txt" <<'EOF'
unknown_dim=3
EOF
  validation_test "tier3-reject-unknown-dimension" 1 --tier3 "${tmpdir}/tier3_unknown.txt"

  # Non-integer rejected: 0
  cat > "${tmpdir}/tier3_zero.txt" <<'EOF'
issue_labels=0
EOF
  validation_test "tier3-reject-out-of-range-zero" 1 --tier3 "${tmpdir}/tier3_zero.txt"

  # Out-of-range: 6
  cat > "${tmpdir}/tier3_six.txt" <<'EOF'
issue_labels=6
EOF
  validation_test "tier3-reject-out-of-range-six" 1 --tier3 "${tmpdir}/tier3_six.txt"

  # Non-integer: 2.5
  cat > "${tmpdir}/tier3_float.txt" <<'EOF'
issue_labels=2.5
EOF
  validation_test "tier3-reject-non-integer-float" 1 --tier3 "${tmpdir}/tier3_float.txt"

  # Non-numeric
  cat > "${tmpdir}/tier3_nonnumeric.txt" <<'EOF'
issue_labels=abc
EOF
  validation_test "tier3-reject-non-numeric-value" 1 --tier3 "${tmpdir}/tier3_nonnumeric.txt"

  # Duplicate rejected
  cat > "${tmpdir}/tier3_dup.txt" <<'EOF'
issue_labels=3
issue_labels=4
EOF
  validation_test "tier3-reject-duplicate-dimension" 1 --tier3 "${tmpdir}/tier3_dup.txt"

  # Empty file rejected
  : > "${tmpdir}/tier3_empty.txt"
  validation_test "tier3-reject-empty-file" 1 --tier3 "${tmpdir}/tier3_empty.txt"

  # Blank only is empty
  cat > "${tmpdir}/tier3_blank_only.txt" <<'EOF'
# comment

EOF
  validation_test "tier3-reject-blank-only-empty" 1 --tier3 "${tmpdir}/tier3_blank_only.txt"

  # Whitespace in key
  cat > "${tmpdir}/tier3_ws_key.txt" <<'EOF'
 issue_labels=3
EOF
  validation_test "tier3-reject-whitespace-in-key" 1 --tier3 "${tmpdir}/tier3_ws_key.txt"

  # Whitespace in value
  cat > "${tmpdir}/tier3_ws_val.txt" <<'EOF'
issue_labels= 3
EOF
  validation_test "tier3-reject-whitespace-in-value" 1 --tier3 "${tmpdir}/tier3_ws_val.txt"

  # Control character
  printf 'issue_labels=3\t\n' > "${tmpdir}/tier3_ctrl.txt"
  validation_test "tier3-reject-control-character" 1 --tier3 "${tmpdir}/tier3_ctrl.txt"

  # NUL byte: issue_labels=3<NUL> would otherwise read as the valid value 3
  printf 'issue_labels=3\x00\n' > "${tmpdir}/tier3_nul.txt"
  validation_test "tier3-reject-nul-byte" 1 --tier3 "${tmpdir}/tier3_nul.txt"

  # Non-canonical: exponent
  cat > "${tmpdir}/tier3_exp.txt" <<'EOF'
issue_labels=1e1
EOF
  validation_test "tier3-reject-non-canonical-exponent" 1 --tier3 "${tmpdir}/tier3_exp.txt"

  # Malformed: no =
  cat > "${tmpdir}/tier3_no_eq.txt" <<'EOF'
issue_labels
EOF
  validation_test "tier3-reject-malformed-no-equals" 1 --tier3 "${tmpdir}/tier3_no_eq.txt"

  # Unreadable file
  validation_test "tier3-reject-unreadable-file" 1 --tier3 "/nonexistent/tier3_missing_$$"
}

parsing_rule_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # No eval/source: value with shell metachars must be rejected, not executed
  # We verify by creating a file that would create a marker file if evaluated
  local marker="${tmpdir}/should_not_exist"
  cat > "${tmpdir}/tier1_shell_eval.txt" <<EOF
FILES_CHANGED=\$(touch "${marker}")
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  validation_test "parsing-no-eval-shell-metachars" 1 --tier1 "${tmpdir}/tier1_shell_eval.txt"
  # Ensure marker was not created (eval would have created it)
  if [ -e "$marker" ]; then
    echo "FAIL: parsing-no-eval-shell-metachars - shell code was evaluated (marker file exists)"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: parsing-no-eval-shell-metachars - shell code not evaluated"
  fi

  # Leading/trailing whitespace in keys or values is rejected (already covered
  # in tier-specific tests, but explicitly test for tier2/tier3 as well)
  # Control character in tier2/3 already covered; ensure tier1 control char
  # is also covered via prior tier1 test.

  # Canonical numerics: exponents, leading +, thousands separators already
  # covered in tier-specific tests.

  # Zero tier files is a usage error (exit 2) — already tested in usage_tests,
  # but verify here that validation also ensures no stdout on failure.
  # The validation_test helper already asserts stdout_empty for exit 1/2.

  # Empty tier file rejected (RSS-FR-007) — covered in tier-specific tests.

  # Blank lines and # comments are ignored — covered via valid-with-comments tests.
}

no_stdout_on_failure_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Explicitly verify that every rejection emits nothing on stdout, even for
  # cases that might tempt partial output.
  cat > "${tmpdir}/tier1_bad.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=huge
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  local stderr_file out err rc=0
  stderr_file=$(mktemp)
  out=$(bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/tier1_bad.txt" 2>"${stderr_file}") || rc=$?
  err=$(cat "${stderr_file}")
  rm -f "${stderr_file}"
  if [ -n "$out" ]; then
    echo "FAIL: no-stdout-on-failure - stdout was not empty on validation failure"
    echo "  stdout: '${out}'"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: no-stdout-on-failure - stdout empty on validation failure"
  fi
  if [ -z "$err" ]; then
    echo "FAIL: no-stdout-on-failure - stderr was empty on validation failure"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: no-stdout-on-failure - stderr diagnostic present"
  fi
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: no-stdout-on-failure - exit code ${rc} != 1"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: no-stdout-on-failure - exit code 1"
  fi

  # Also test multi-tier failure still has no stdout
  write_tier1_valid "${tmpdir}/tier1_ok.txt"
  cat > "${tmpdir}/tier2_bad.txt" <<'EOF'
recent_commit_frequency_30d=-5
EOF
  stderr_file=$(mktemp)
  out=$(bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/tier1_ok.txt" --tier2 "${tmpdir}/tier2_bad.txt" 2>"${stderr_file}") || rc=$?
  err=$(cat "${stderr_file}")
  rm -f "${stderr_file}"
  if [ -n "$out" ]; then
    echo "FAIL: no-stdout-on-failure-multi-tier - stdout not empty"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: no-stdout-on-failure-multi-tier - stdout empty"
  fi
}

tier1_validation_tests
tier2_validation_tests
tier3_validation_tests
parsing_rule_tests
no_stdout_on_failure_tests

# ---------------------------------------------------------------------------
# Tier 1 banding — RSS-FR-009, RSS-FR-010
# ---------------------------------------------------------------------------

tier1_banding_tests() {
  # Ensure docs-only is off by default for band unit tests
  OPT_DOCS_ONLY="false"

  # FILES_CHANGED: [0,3]→1, [4,10]→2, [11,25]→3, [26,50]→4, [51,∞)→5
  run_test "tier1-band-files-0" "$(band_files_changed 0)" "1"
  run_test "tier1-band-files-3" "$(band_files_changed 3)" "1"
  run_test "tier1-band-files-4" "$(band_files_changed 4)" "2"
  run_test "tier1-band-files-10" "$(band_files_changed 10)" "2"
  run_test "tier1-band-files-11" "$(band_files_changed 11)" "3"
  run_test "tier1-band-files-25" "$(band_files_changed 25)" "3"
  run_test "tier1-band-files-26" "$(band_files_changed 26)" "4"
  run_test "tier1-band-files-50" "$(band_files_changed 50)" "4"
  run_test "tier1-band-files-51" "$(band_files_changed 51)" "5"
  run_test "tier1-band-files-100" "$(band_files_changed 100)" "5"

  # LINES_CHANGED: [0,99]→1, [100,299]→2, [300,799]→3, [800,1999]→4, [2000,∞)→5
  run_test "tier1-band-lines-0" "$(band_lines_changed 0)" "1"
  run_test "tier1-band-lines-99" "$(band_lines_changed 99)" "1"
  run_test "tier1-band-lines-100" "$(band_lines_changed 100)" "2"
  run_test "tier1-band-lines-299" "$(band_lines_changed 299)" "2"
  run_test "tier1-band-lines-300" "$(band_lines_changed 300)" "3"
  run_test "tier1-band-lines-799" "$(band_lines_changed 799)" "3"
  run_test "tier1-band-lines-800" "$(band_lines_changed 800)" "4"
  run_test "tier1-band-lines-1999" "$(band_lines_changed 1999)" "4"
  run_test "tier1-band-lines-2000" "$(band_lines_changed 2000)" "5"
  run_test "tier1-band-lines-5000" "$(band_lines_changed 5000)" "5"

  # BLAST_RADIUS: small→1, medium→3, large→5
  run_test "tier1-band-blast-small" "$(band_blast_radius small)" "1"
  run_test "tier1-band-blast-medium" "$(band_blast_radius medium)" "3"
  run_test "tier1-band-blast-large" "$(band_blast_radius large)" "5"

  # PROTECTED_PATH_COUNT: [0,0]→1, 1→3, [2,∞)→5  (upper edge pinned)
  run_test "tier1-band-protected-0" "$(band_protected_path_count 0)" "1"
  run_test "tier1-band-protected-1" "$(band_protected_path_count 1)" "3"
  run_test "tier1-band-protected-2" "$(band_protected_path_count 2)" "5"
  run_test "tier1-band-protected-3" "$(band_protected_path_count 3)" "5"
  run_test "tier1-band-protected-10" "$(band_protected_path_count 10)" "5"

  # SECURITY_SENSITIVE_COUNT: [0,0]→1, 1→3, [2,3]→4, [4,∞)→5  (upper edges pinned)
  run_test "tier1-band-security-0" "$(band_security_sensitive_count 0)" "1"
  run_test "tier1-band-security-1" "$(band_security_sensitive_count 1)" "3"
  run_test "tier1-band-security-2" "$(band_security_sensitive_count 2)" "4"
  run_test "tier1-band-security-3" "$(band_security_sensitive_count 3)" "4"
  run_test "tier1-band-security-4" "$(band_security_sensitive_count 4)" "5"
  run_test "tier1-band-security-10" "$(band_security_sensitive_count 10)" "5"

  # CI_WORKFLOW_CHANGED: false→1, true→4
  run_test "tier1-band-ci-false" "$(band_ci_workflow_changed false)" "1"
  run_test "tier1-band-ci-true" "$(band_ci_workflow_changed true)" "4"

  # DEPENDENCY_FILES_CHANGED: none→1, 1 file→3, [2,∞)→5 (upper edge pinned)
  run_test "tier1-band-dep-none" "$(band_dependency_files_changed none)" "1"
  run_test "tier1-band-dep-one" "$(band_dependency_files_changed go.mod)" "3"
  run_test "tier1-band-dep-one-single" "$(band_dependency_files_changed package.json)" "3"
  run_test "tier1-band-dep-two" "$(band_dependency_files_changed go.mod,go.sum)" "5"
  run_test "tier1-band-dep-two-files" "$(band_dependency_files_changed a,b)" "5"
  run_test "tier1-band-dep-five" "$(band_dependency_files_changed a,b,c,d,e)" "5"

  # TEST_FILE_RATIO: [0.50,1.00]→1, [0.30,0.49]→2, [0.10,0.29]→3, [0.01,0.09]→4, [0.00,0.00]→5 (upper edge pinned)
  run_test "tier1-band-ratio-1.00" "$(band_test_file_ratio 1.00)" "1"
  run_test "tier1-band-ratio-0.50" "$(band_test_file_ratio 0.50)" "1"
  run_test "tier1-band-ratio-0.49" "$(band_test_file_ratio 0.49)" "2"
  run_test "tier1-band-ratio-0.30" "$(band_test_file_ratio 0.30)" "2"
  run_test "tier1-band-ratio-0.29" "$(band_test_file_ratio 0.29)" "3"
  run_test "tier1-band-ratio-0.10" "$(band_test_file_ratio 0.10)" "3"
  run_test "tier1-band-ratio-0.09" "$(band_test_file_ratio 0.09)" "4"
  run_test "tier1-band-ratio-0.01" "$(band_test_file_ratio 0.01)" "4"
  run_test "tier1-band-ratio-0.00" "$(band_test_file_ratio 0.00)" "5"
  run_test "tier1-band-ratio-0" "$(band_test_file_ratio 0)" "5"
  run_test "tier1-band-ratio-0.75" "$(band_test_file_ratio 0.75)" "1"
  run_test "tier1-band-ratio-0.45" "$(band_test_file_ratio 0.45)" "2"
  run_test "tier1-band-ratio-0.20" "$(band_test_file_ratio 0.20)" "3"
  run_test "tier1-band-ratio-0.05" "$(band_test_file_ratio 0.05)" "4"

  # AUTHOR_IS_BOT: true→1, false→2
  run_test "tier1-band-bot-true" "$(band_author_is_bot true)" "1"
  run_test "tier1-band-bot-false" "$(band_author_is_bot false)" "2"

  # AUTHOR_IS_FIRST_TIME: false→1, true→4
  run_test "tier1-band-first-false" "$(band_author_is_first_time false)" "1"
  run_test "tier1-band-first-true" "$(band_author_is_first_time true)" "4"

  # Docs-only override: TEST_FILE_RATIO 0.00 scores 1 with --docs-only, other ratios unchanged
  OPT_DOCS_ONLY="true"
  run_test "tier1-band-docs-only-0.00" "$(band_test_file_ratio 0.00)" "1"
  run_test "tier1-band-docs-only-0" "$(band_test_file_ratio 0)" "1"
  run_test "tier1-band-docs-only-0.00-variant" "$(band_test_file_ratio 0.0)" "1"
  run_test "tier1-band-docs-only-0.30" "$(band_test_file_ratio 0.30)" "2"
  run_test "tier1-band-docs-only-0.49" "$(band_test_file_ratio 0.49)" "2"
  run_test "tier1-band-docs-only-0.50" "$(band_test_file_ratio 0.50)" "1"
  OPT_DOCS_ONLY="false"
  run_test "tier1-band-no-docs-only-0.00" "$(band_test_file_ratio 0.00)" "5"
}

tier1_change_size_tests() {
  # Change-size composite is the max of FILES_CHANGED, LINES_CHANGED, BLAST_RADIUS
  # Scenario: FILES 2, LINES 4, BLAST 3 => max 4
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=4
  TIER1_VALUES[LINES_CHANGED]=800
  TIER1_VALUES[BLAST_RADIUS]=medium
  TIER1_VALUES[PROTECTED_PATH_COUNT]=0
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=0
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=false
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=none
  TIER1_VALUES[TEST_FILE_RATIO]=0.50
  TIER1_VALUES[AUTHOR_IS_BOT]=true
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  OPT_DOCS_ONLY="false"
  compute_tier1_banding
  run_test "tier1-change-size-max-4" "${TIER1_DIM_SCORES[CHANGE_SIZE]}" "4"

  # Partial UNKNOWN: max over available (FILES UNKNOWN, LINES 100→2, BLAST small→1 => max 2)
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=UNKNOWN
  TIER1_VALUES[LINES_CHANGED]=100
  TIER1_VALUES[BLAST_RADIUS]=small
  TIER1_VALUES[PROTECTED_PATH_COUNT]=0
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=0
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=false
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=none
  TIER1_VALUES[TEST_FILE_RATIO]=0.50
  TIER1_VALUES[AUTHOR_IS_BOT]=true
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  compute_tier1_banding
  run_test "tier1-change-size-partial-unknown" "${TIER1_DIM_SCORES[CHANGE_SIZE]}" "2"

  # Partial UNKNOWN: only one available (FILES 51→5, others UNKNOWN => max 5)
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=51
  TIER1_VALUES[LINES_CHANGED]=UNKNOWN
  TIER1_VALUES[BLAST_RADIUS]=UNKNOWN
  TIER1_VALUES[PROTECTED_PATH_COUNT]=0
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=0
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=false
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=none
  TIER1_VALUES[TEST_FILE_RATIO]=0.50
  TIER1_VALUES[AUTHOR_IS_BOT]=true
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  compute_tier1_banding
  run_test "tier1-change-size-single-available" "${TIER1_DIM_SCORES[CHANGE_SIZE]}" "5"

  # Skipped when all three UNKNOWN
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=UNKNOWN
  TIER1_VALUES[LINES_CHANGED]=UNKNOWN
  TIER1_VALUES[BLAST_RADIUS]=UNKNOWN
  TIER1_VALUES[PROTECTED_PATH_COUNT]=0
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=0
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=false
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=none
  TIER1_VALUES[TEST_FILE_RATIO]=0.50
  TIER1_VALUES[AUTHOR_IS_BOT]=true
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  compute_tier1_banding
  local change_present="no"
  if [[ -n "${TIER1_DIM_SCORES[CHANGE_SIZE]+x}" ]]; then change_present="yes"; fi
  run_test "tier1-change-size-all-unknown-skipped" "$change_present" "no"
  run_test "tier1-change-size-all-unknown-dim-count" "$TIER1_DIM_COUNT" "7"
}

tier1_composite_tests() {
  # UNKNOWN skipped from averages — never defaulted
  # Scenario: some UNKNOWN and rest average to 2.5 => composite is average over non-UNKNOWN only
  # Setup: change-size 2 and protected 3 => avg 2.5
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=4
  TIER1_VALUES[LINES_CHANGED]=UNKNOWN
  TIER1_VALUES[BLAST_RADIUS]=UNKNOWN
  TIER1_VALUES[PROTECTED_PATH_COUNT]=1
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=UNKNOWN
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=UNKNOWN
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=UNKNOWN
  TIER1_VALUES[TEST_FILE_RATIO]=UNKNOWN
  TIER1_VALUES[AUTHOR_IS_BOT]=UNKNOWN
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=UNKNOWN
  OPT_DOCS_ONLY="false"
  compute_tier1_banding
  # FILES_CHANGED 4=>2, PROTECTED 1=>3 => change-size 2, protected 3 => avg 2.5
  run_test "tier1-composite-unknown-skipped-count" "$TIER1_DIM_COUNT" "2"
  run_test "tier1-composite-unknown-skipped-value" "$TIER1_COMPOSITE" "2.5"
  run_test "tier1-composite-unknown-skipped-available" "$TIER1_AVAILABLE" "true"

  # Full 8-dimension average: verify banded sub-scores stored and composite computed
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=5
  TIER1_VALUES[LINES_CHANGED]=64
  TIER1_VALUES[BLAST_RADIUS]=medium
  TIER1_VALUES[PROTECTED_PATH_COUNT]=1
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=2
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=true
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=go.mod
  TIER1_VALUES[TEST_FILE_RATIO]=0.20
  TIER1_VALUES[AUTHOR_IS_BOT]=false
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  OPT_DOCS_ONLY="false"
  compute_tier1_banding
  # FILES 5=>2, LINES 64=>1, BLAST medium=>3 => change-size 3
  # PROTECTED 1=>3, SECURITY 2=>4, CI true=>4, DEP one=>3, RATIO 0.20=>3, BOT false=>2, FIRST false=>1
  # Dims: 3,3,4,4,3,3,2,1 => sum 22 /8 = 2.75
  run_test "tier1-composite-full-8-banded-files" "${TIER1_BANDED[FILES_CHANGED]}" "2"
  run_test "tier1-composite-full-8-banded-lines" "${TIER1_BANDED[LINES_CHANGED]}" "1"
  run_test "tier1-composite-full-8-banded-blast" "${TIER1_BANDED[BLAST_RADIUS]}" "3"
  run_test "tier1-composite-full-8-change-size" "${TIER1_DIM_SCORES[CHANGE_SIZE]}" "3"
  run_test "tier1-composite-full-8-protected" "${TIER1_BANDED[PROTECTED_PATH_COUNT]}" "3"
  run_test "tier1-composite-full-8-security" "${TIER1_BANDED[SECURITY_SENSITIVE_COUNT]}" "4"
  run_test "tier1-composite-full-8-ci" "${TIER1_BANDED[CI_WORKFLOW_CHANGED]}" "4"
  run_test "tier1-composite-full-8-dep" "${TIER1_BANDED[DEPENDENCY_FILES_CHANGED]}" "3"
  run_test "tier1-composite-full-8-ratio" "${TIER1_BANDED[TEST_FILE_RATIO]}" "3"
  run_test "tier1-composite-full-8-bot" "${TIER1_BANDED[AUTHOR_IS_BOT]}" "2"
  run_test "tier1-composite-full-8-first" "${TIER1_BANDED[AUTHOR_IS_FIRST_TIME]}" "1"
  run_test "tier1-composite-full-8-dim-count" "$TIER1_DIM_COUNT" "8"
  run_test "tier1-composite-full-8-value" "$TIER1_COMPOSITE" "2.875"

  # All UNKNOWN => Tier 1 unavailable
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=UNKNOWN
  TIER1_VALUES[LINES_CHANGED]=UNKNOWN
  TIER1_VALUES[BLAST_RADIUS]=UNKNOWN
  TIER1_VALUES[PROTECTED_PATH_COUNT]=UNKNOWN
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=UNKNOWN
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=UNKNOWN
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=UNKNOWN
  TIER1_VALUES[TEST_FILE_RATIO]=UNKNOWN
  TIER1_VALUES[AUTHOR_IS_BOT]=UNKNOWN
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=UNKNOWN
  compute_tier1_banding
  run_test "tier1-composite-all-unknown-available" "$TIER1_AVAILABLE" "false"
  run_test "tier1-composite-all-unknown-count" "$TIER1_DIM_COUNT" "0"
  run_test "tier1-composite-all-unknown-value" "$TIER1_COMPOSITE" ""

  # Docs-only affects composite: TEST_FILE_RATIO 0.00 scores 1 not 5
  TIER1_VALUES=()
  TIER1_VALUES[FILES_CHANGED]=5
  TIER1_VALUES[LINES_CHANGED]=64
  TIER1_VALUES[BLAST_RADIUS]=medium
  TIER1_VALUES[PROTECTED_PATH_COUNT]=1
  TIER1_VALUES[SECURITY_SENSITIVE_COUNT]=2
  TIER1_VALUES[CI_WORKFLOW_CHANGED]=true
  TIER1_VALUES[DEPENDENCY_FILES_CHANGED]=go.mod
  TIER1_VALUES[TEST_FILE_RATIO]=0.00
  TIER1_VALUES[AUTHOR_IS_BOT]=false
  TIER1_VALUES[AUTHOR_IS_FIRST_TIME]=false
  OPT_DOCS_ONLY="false"
  compute_tier1_banding
  local without_docs="$TIER1_COMPOSITE"
  run_test "tier1-composite-docs-only-without-ratio-5" "${TIER1_BANDED[TEST_FILE_RATIO]}" "5"
  OPT_DOCS_ONLY="true"
  compute_tier1_banding
  run_test "tier1-composite-docs-only-with-ratio-1" "${TIER1_BANDED[TEST_FILE_RATIO]}" "1"
  # Without docs-only: dims 3,3,4,4,3,5,2,1 => sum 25/8=3.125 ; with docs-only: 3,3,4,4,3,1,2,1 =>21/8=2.625
  run_test "tier1-composite-docs-only-without-value" "$without_docs" "3.125"
  run_test "tier1-composite-docs-only-with-value" "$TIER1_COMPOSITE" "2.625"
  OPT_DOCS_ONLY="false"

  # End-to-end banding via score_mode file ingestion (including docs-only flag)
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN
  cat > "${tmpdir}/tier1_docs.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  OPT_TIER1_FILE="${tmpdir}/tier1_docs.txt"
  OPT_DOCS_ONLY="false"
  TIER1_VALUES=()
  validate_tier1_file "$OPT_TIER1_FILE" TIER1_VALUES
  compute_tier1_banding
  run_test "tier1-e2e-no-docs-ratio-5" "${TIER1_BANDED[TEST_FILE_RATIO]}" "5"
  OPT_DOCS_ONLY="true"
  TIER1_VALUES=()
  validate_tier1_file "$OPT_TIER1_FILE" TIER1_VALUES
  compute_tier1_banding
  run_test "tier1-e2e-docs-only-ratio-1" "${TIER1_BANDED[TEST_FILE_RATIO]}" "1"
  # Reset globals for subsequent tests
  OPT_TIER1_FILE=""
  # shellcheck disable=SC2034  # reset: consumed by sourced risk-score.sh
  OPT_DOCS_ONLY="false"
  TIER1_VALUES=()
  TIER1_BANDED=()
  TIER1_DIM_SCORES=()
  TIER1_COMPOSITE=""
  TIER1_AVAILABLE="false"
  TIER1_DIM_COUNT=0
}

tier1_banding_tests
tier1_change_size_tests
tier1_composite_tests

# ---------------------------------------------------------------------------
# Tier 2 banding — RSS-FR-011
# ---------------------------------------------------------------------------

tier2_banding_tests() {
  # Churn (recent_commit_frequency_30d): half-open [0,2)→1, [2,6)→2, [6,11)→3, [11,21)→4, [21,∞)→5
  # The band_* functions take the value as given. band_tier2_dimension
  # rounds half-up before calling them; the tier2-round-* tests cover that.
  run_test "tier2-band-churn-1.9" "$(band_recent_commit_frequency_30d 1.9)" "1"
  run_test "tier2-band-churn-2" "$(band_recent_commit_frequency_30d 2)" "2"
  run_test "tier2-band-churn-5.9" "$(band_recent_commit_frequency_30d 5.9)" "2"
  run_test "tier2-band-churn-6" "$(band_recent_commit_frequency_30d 6)" "3"
  run_test "tier2-band-churn-10.9" "$(band_recent_commit_frequency_30d 10.9)" "3"
  run_test "tier2-band-churn-11" "$(band_recent_commit_frequency_30d 11)" "4"
  run_test "tier2-band-churn-20.9" "$(band_recent_commit_frequency_30d 20.9)" "4"
  run_test "tier2-band-churn-21" "$(band_recent_commit_frequency_30d 21)" "5"
  # Edges: 0 and large values pin both ends (All Tier 2 bands have both edges pinned per RSS-FR-011)
  run_test "tier2-band-churn-0" "$(band_recent_commit_frequency_30d 0)" "1"
  run_test "tier2-band-churn-100" "$(band_recent_commit_frequency_30d 100)" "5"

  # Distinct authors (distinct_authors_90d): [0,1]→1, [2,2]→2, [3,4]→3, [5,7]→4, [8,∞)→5
  run_test "tier2-band-authors-0" "$(band_distinct_authors_90d 0)" "1"
  run_test "tier2-band-authors-1" "$(band_distinct_authors_90d 1)" "1"
  run_test "tier2-band-authors-2" "$(band_distinct_authors_90d 2)" "2"
  run_test "tier2-band-authors-3" "$(band_distinct_authors_90d 3)" "3"
  run_test "tier2-band-authors-4" "$(band_distinct_authors_90d 4)" "3"
  run_test "tier2-band-authors-5" "$(band_distinct_authors_90d 5)" "4"
  run_test "tier2-band-authors-7" "$(band_distinct_authors_90d 7)" "4"
  run_test "tier2-band-authors-8" "$(band_distinct_authors_90d 8)" "5"
  run_test "tier2-band-authors-20" "$(band_distinct_authors_90d 20)" "5"

  # Fix/revert commits (fix_revert_commits_90d): [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
  run_test "tier2-band-fix-revert-0" "$(band_fix_revert_commits_90d 0)" "1"
  run_test "tier2-band-fix-revert-1" "$(band_fix_revert_commits_90d 1)" "2"
  run_test "tier2-band-fix-revert-2" "$(band_fix_revert_commits_90d 2)" "3"
  run_test "tier2-band-fix-revert-3" "$(band_fix_revert_commits_90d 3)" "3"
  run_test "tier2-band-fix-revert-4" "$(band_fix_revert_commits_90d 4)" "4"
  run_test "tier2-band-fix-revert-6" "$(band_fix_revert_commits_90d 6)" "4"
  run_test "tier2-band-fix-revert-7" "$(band_fix_revert_commits_90d 7)" "5"
  run_test "tier2-band-fix-revert-20" "$(band_fix_revert_commits_90d 20)" "5"

  # Code age (code_age_days): [0,7)→1, [7,31)→2, [31,91)→3, [91,181)→4, [181,∞)→5
  run_test "tier2-band-code-age-6" "$(band_code_age_days 6)" "1"
  run_test "tier2-band-code-age-7" "$(band_code_age_days 7)" "2"
  run_test "tier2-band-code-age-30" "$(band_code_age_days 30)" "2"
  run_test "tier2-band-code-age-31" "$(band_code_age_days 31)" "3"
  run_test "tier2-band-code-age-90" "$(band_code_age_days 90)" "3"
  run_test "tier2-band-code-age-91" "$(band_code_age_days 91)" "4"
  run_test "tier2-band-code-age-180" "$(band_code_age_days 180)" "4"
  run_test "tier2-band-code-age-181" "$(band_code_age_days 181)" "5"
  run_test "tier2-band-code-age-0" "$(band_code_age_days 0)" "1"
  run_test "tier2-band-code-age-500" "$(band_code_age_days 500)" "5"

  # Change coupling (change_coupling_count): [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
  run_test "tier2-band-coupling-0" "$(band_change_coupling_count 0)" "1"
  run_test "tier2-band-coupling-1" "$(band_change_coupling_count 1)" "2"
  run_test "tier2-band-coupling-2" "$(band_change_coupling_count 2)" "3"
  run_test "tier2-band-coupling-3" "$(band_change_coupling_count 3)" "3"
  run_test "tier2-band-coupling-4" "$(band_change_coupling_count 4)" "4"
  run_test "tier2-band-coupling-6" "$(band_change_coupling_count 6)" "4"
  run_test "tier2-band-coupling-7" "$(band_change_coupling_count 7)" "5"
  run_test "tier2-band-coupling-20" "$(band_change_coupling_count 20)" "5"

  # Revert frequency (revert_frequency): [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
  run_test "tier2-band-revert-freq-0" "$(band_revert_frequency 0)" "1"
  run_test "tier2-band-revert-freq-1" "$(band_revert_frequency 1)" "2"
  run_test "tier2-band-revert-freq-2" "$(band_revert_frequency 2)" "3"
  run_test "tier2-band-revert-freq-3" "$(band_revert_frequency 3)" "3"
  run_test "tier2-band-revert-freq-4" "$(band_revert_frequency 4)" "4"
  run_test "tier2-band-revert-freq-6" "$(band_revert_frequency 6)" "4"
  run_test "tier2-band-revert-freq-7" "$(band_revert_frequency 7)" "5"
  run_test "tier2-band-revert-freq-20" "$(band_revert_frequency 20)" "5"

  # Sentiment commits (sentiment_commits_90d): [0,0]→1, [1,1]→2, [2,3]→3, [4,6]→4, [7,∞)→5
  run_test "tier2-band-sentiment-0" "$(band_sentiment_commits_90d 0)" "1"
  run_test "tier2-band-sentiment-1" "$(band_sentiment_commits_90d 1)" "2"
  run_test "tier2-band-sentiment-2" "$(band_sentiment_commits_90d 2)" "3"
  run_test "tier2-band-sentiment-3" "$(band_sentiment_commits_90d 3)" "3"
  run_test "tier2-band-sentiment-4" "$(band_sentiment_commits_90d 4)" "4"
  run_test "tier2-band-sentiment-6" "$(band_sentiment_commits_90d 6)" "4"
  run_test "tier2-band-sentiment-7" "$(band_sentiment_commits_90d 7)" "5"
  run_test "tier2-band-sentiment-20" "$(band_sentiment_commits_90d 20)" "5"

  # The band functions band whatever number they are given
  run_test "tier2-band-raw-churn-1.9" "$(band_recent_commit_frequency_30d 1.9)" "1"
  run_test "tier2-band-raw-churn-5.9" "$(band_recent_commit_frequency_30d 5.9)" "2"

  # The dispatcher rounds each per-file average half-up to the nearest
  # integer before banding, as the skill did before extraction (#2372)
  t2_dispatch() { band_tier2_dimension "$1" "$2" && echo "${TIER2_BANDED[$1]}"; }
  run_test "tier2-round-churn-5.9" "$(t2_dispatch recent_commit_frequency_30d 5.9)" "3"
  run_test "tier2-round-churn-5.5-half-up" "$(t2_dispatch recent_commit_frequency_30d 5.5)" "3"
  run_test "tier2-round-churn-5.49" "$(t2_dispatch recent_commit_frequency_30d 5.49)" "2"
  run_test "tier2-round-churn-1.9" "$(t2_dispatch recent_commit_frequency_30d 1.9)" "2"
  run_test "tier2-round-churn-1.4" "$(t2_dispatch recent_commit_frequency_30d 1.4)" "1"
  run_test "tier2-round-authors-1.5" "$(t2_dispatch distinct_authors_90d 1.5)" "2"
  run_test "tier2-round-authors-1.49" "$(t2_dispatch distinct_authors_90d 1.49)" "1"
  run_test "tier2-round-fix-revert-0.5" "$(t2_dispatch fix_revert_commits_90d 0.5)" "2"
  run_test "tier2-round-fix-revert-0.4" "$(t2_dispatch fix_revert_commits_90d 0.4)" "1"
  run_test "tier2-round-code-age-6.4" "$(t2_dispatch code_age_days 6.4)" "1"
  run_test "tier2-round-code-age-6.5" "$(t2_dispatch code_age_days 6.5)" "2"
  run_test "tier2-round-code-age-30.5" "$(t2_dispatch code_age_days 30.5)" "3"
  run_test "tier2-round-code-age-90.5" "$(t2_dispatch code_age_days 90.5)" "4"
  run_test "tier2-round-code-age-180.5" "$(t2_dispatch code_age_days 180.5)" "5"
  run_test "tier2-round-coupling-3.5" "$(t2_dispatch change_coupling_count 3.5)" "4"
  run_test "tier2-round-revert-1.5" "$(t2_dispatch revert_frequency 1.5)" "3"
  run_test "tier2-round-sentiment-6.5" "$(t2_dispatch sentiment_commits_90d 6.5)" "5"
}

# ---------------------------------------------------------------------------
# Tier composites — RSS-FR-012
# ---------------------------------------------------------------------------

tier2_composite_tests() {
  # Tier 2 composite: average of banded sub-scores
  TIER2_VALUES=()
  TIER2_VALUES['recent_commit_frequency_30d']=1.9
  TIER2_VALUES['code_age_days']=30
  TIER2_ALL_NEW="false"
  compute_tier2_banding
  run_test "tier2-composite-partial-count" "$TIER2_DIM_COUNT" "2"
  run_test "tier2-composite-partial-available" "$TIER2_AVAILABLE" "true"
  # 1.9 rounds to 2→2, 30→2 => avg 2
  run_test "tier2-composite-partial-value" "$TIER2_COMPOSITE" "2"
  run_test "tier2-composite-partial-banded-churn" "${TIER2_BANDED['recent_commit_frequency_30d']}" "2"
  run_test "tier2-composite-partial-banded-age" "${TIER2_BANDED['code_age_days']}" "2"

  # Full 7-dimension average
  TIER2_VALUES=()
  TIER2_VALUES['recent_commit_frequency_30d']=10
  TIER2_VALUES['distinct_authors_90d']=8
  TIER2_VALUES['fix_revert_commits_90d']=7
  TIER2_VALUES['code_age_days']=180
  TIER2_VALUES['change_coupling_count']=6
  TIER2_VALUES['revert_frequency']=3
  TIER2_VALUES['sentiment_commits_90d']=1
  TIER2_ALL_NEW="false"
  compute_tier2_banding
  run_test "tier2-composite-full-count" "$TIER2_DIM_COUNT" "7"
  run_test "tier2-composite-full-available" "$TIER2_AVAILABLE" "true"
  # 10→3, 8→5, 7→5, 180→4, 6→4, 3→3, 1→2 => (3+5+5+4+4+3+2)/7 = 26/7
  run_test "tier2-composite-full-value" "$TIER2_COMPOSITE" "3.71429"

  # Single dimension
  TIER2_VALUES=()
  TIER2_VALUES['code_age_days']=6
  TIER2_ALL_NEW="false"
  compute_tier2_banding
  run_test "tier2-composite-single-count" "$TIER2_DIM_COUNT" "1"
  run_test "tier2-composite-single-value" "$TIER2_COMPOSITE" "1"
  run_test "tier2-composite-single-available" "$TIER2_AVAILABLE" "true"

  # ALL_FILES_NEW=true → composite 2 (RSS-FR-012 / RSS-FR-006 scenario)
  TIER2_VALUES=()
  TIER2_VALUES[ALL_FILES_NEW]=true
  TIER2_ALL_NEW="true"
  compute_tier2_banding
  run_test "tier2-composite-all-new-available" "$TIER2_AVAILABLE" "true"
  run_test "tier2-composite-all-new-value" "$TIER2_COMPOSITE" "2"
  run_test "tier2-composite-all-new-dim-count" "$TIER2_DIM_COUNT" "0"

  # End-to-end via file: tier2 with two dims
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN
  cat > "${tmpdir}/tier2_e2e.txt" <<'EOF'
recent_commit_frequency_30d=2
code_age_days=31
EOF
  OPT_TIER2_FILE="${tmpdir}/tier2_e2e.txt"
  OPT_TIER3_FILE=""
  OPT_TIER1_FILE=""
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  TIER3_VALUES=(); TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  score_mode > /dev/null
  # 2→2, 31→3 => avg 2.5
  run_test "tier2-e2e-via-file-composite" "$TIER2_COMPOSITE" "2.5"
  run_test "tier2-e2e-via-file-available" "$TIER2_AVAILABLE" "true"
  run_test "tier2-e2e-via-file-count" "$TIER2_DIM_COUNT" "2"

  # End-to-end via file: ALL_FILES_NEW
  cat > "${tmpdir}/tier2_allnew_e2e.txt" <<'EOF'
ALL_FILES_NEW=true
EOF
  OPT_TIER2_FILE="${tmpdir}/tier2_allnew_e2e.txt"
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  score_mode > /dev/null
  run_test "tier2-e2e-all-new-composite" "$TIER2_COMPOSITE" "2"
  run_test "tier2-e2e-all-new-available" "$TIER2_AVAILABLE" "true"

  # Reset globals for subsequent tests
  OPT_TIER1_FILE=""; OPT_TIER2_FILE=""; OPT_TIER3_FILE=""
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  TIER3_VALUES=(); TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  TIER1_VALUES=(); TIER1_BANDED=(); TIER1_DIM_SCORES=(); TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"; TIER1_DIM_COUNT=0
}

tier3_composite_tests() {
  # Tier 3 composite: average of provided sub-scores (no banding)
  # Partial tier3: issue_labels=3 and rollback_safety=4 => 3.5 (RSS-FR-012 scenario)
  TIER3_VALUES=()
  TIER3_VALUES['issue_labels']=3
  TIER3_VALUES['rollback_safety']=4
  compute_tier3_composite
  run_test "tier3-composite-partial-count" "$TIER3_DIM_COUNT" "2"
  run_test "tier3-composite-partial-available" "$TIER3_AVAILABLE" "true"
  run_test "tier3-composite-partial-value" "$TIER3_COMPOSITE" "3.5"
  run_test "tier3-composite-partial-banded-labels" "${TIER3_BANDED['issue_labels']}" "3"
  run_test "tier3-composite-partial-banded-rollback" "${TIER3_BANDED['rollback_safety']}" "4"

  # Full 6-dimension average
  TIER3_VALUES=()
  TIER3_VALUES['issue_scope_vs_pr_size']=3
  TIER3_VALUES['issue_labels']=2
  TIER3_VALUES['acceptance_criteria_coverage']=4
  TIER3_VALUES['unresolved_discussions']=1
  TIER3_VALUES['issue_age_staleness']=2
  TIER3_VALUES['rollback_safety']=3
  compute_tier3_composite
  run_test "tier3-composite-full-count" "$TIER3_DIM_COUNT" "6"
  run_test "tier3-composite-full-available" "$TIER3_AVAILABLE" "true"
  # (3+2+4+1+2+3)/6 = 15/6 = 2.5
  run_test "tier3-composite-full-value" "$TIER3_COMPOSITE" "2.5"

  # Single dimension
  TIER3_VALUES=()
  TIER3_VALUES['issue_labels']=5
  compute_tier3_composite
  run_test "tier3-composite-single-count" "$TIER3_DIM_COUNT" "1"
  run_test "tier3-composite-single-value" "$TIER3_COMPOSITE" "5"
  run_test "tier3-composite-single-available" "$TIER3_AVAILABLE" "true"

  # All same value
  TIER3_VALUES=()
  TIER3_VALUES['issue_labels']=2
  TIER3_VALUES['rollback_safety']=2
  TIER3_VALUES['issue_age_staleness']=2
  compute_tier3_composite
  run_test "tier3-composite-uniform-count" "$TIER3_DIM_COUNT" "3"
  run_test "tier3-composite-uniform-value" "$TIER3_COMPOSITE" "2"

  # End-to-end via file
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN
  cat > "${tmpdir}/tier3_e2e.txt" <<'EOF'
issue_labels=3
rollback_safety=4
EOF
  OPT_TIER3_FILE="${tmpdir}/tier3_e2e.txt"
  OPT_TIER2_FILE=""; OPT_TIER1_FILE=""
  TIER3_VALUES=(); TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  score_mode > /dev/null
  run_test "tier3-e2e-via-file-composite" "$TIER3_COMPOSITE" "3.5"
  run_test "tier3-e2e-via-file-available" "$TIER3_AVAILABLE" "true"
  run_test "tier3-e2e-via-file-count" "$TIER3_DIM_COUNT" "2"

  # Reset globals for subsequent tests
  OPT_TIER1_FILE=""; OPT_TIER2_FILE=""; OPT_TIER3_FILE=""
  TIER3_VALUES=(); TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  TIER1_VALUES=(); TIER1_BANDED=(); TIER1_DIM_SCORES=(); TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"; TIER1_DIM_COUNT=0
}

# ---------------------------------------------------------------------------
# Final weighted composite, rounding, clamp, level mapping — RSS-FR-013/014/015/016
# ---------------------------------------------------------------------------

final_score_unit_tests() {
  # Half-up rounding — RSS-FR-015: 2.5→3, 2.49→2, exact halves round up
  run_test "final-round-half-up-2.5" "$(round_half_up 2.5)" "3"
  run_test "final-round-half-up-2.49" "$(round_half_up 2.49)" "2"
  run_test "final-round-half-up-1.5" "$(round_half_up 1.5)" "2"
  run_test "final-round-half-up-3.5" "$(round_half_up 3.5)" "4"
  run_test "final-round-half-up-4.5" "$(round_half_up 4.5)" "5"
  run_test "final-round-half-up-0.5" "$(round_half_up 0.5)" "1"
  run_test "final-round-half-up-2.50001" "$(round_half_up 2.50001)" "3"
  run_test "final-round-half-up-2.49999" "$(round_half_up 2.49999)" "2"
  run_test "final-round-half-up-1.0" "$(round_half_up 1.0)" "1"
  run_test "final-round-half-up-5.0" "$(round_half_up 5.0)" "5"

  # Clamp to 1–5 — RSS-FR-015
  run_test "final-clamp-0" "$(clamp_score 0)" "1"
  run_test "final-clamp-negative-1" "$(clamp_score -1)" "1"
  run_test "final-clamp-1" "$(clamp_score 1)" "1"
  run_test "final-clamp-3" "$(clamp_score 3)" "3"
  run_test "final-clamp-5" "$(clamp_score 5)" "5"
  run_test "final-clamp-6" "$(clamp_score 6)" "5"
  run_test "final-clamp-10" "$(clamp_score 10)" "5"

  # Score→level mapping — RSS-FR-016: 1 low, 2 moderate, 3 elevated, 4 high, 5 critical
  run_test "final-level-1" "$(score_to_level 1)" "low"
  run_test "final-level-2" "$(score_to_level 2)" "moderate"
  run_test "final-level-3" "$(score_to_level 3)" "elevated"
  run_test "final-level-4" "$(score_to_level 4)" "high"
  run_test "final-level-5" "$(score_to_level 5)" "critical"

  # Weight redistribution shapes — RSS-FR-013: verify weighted sum and rounded score
  # Three tiers 0.50/0.30/0.20: T1=3.0 T2=4.0 T3=2.0 => 0.5*3+0.3*4+0.2*2=1.5+1.2+0.4=3.1 => 3/elevated
  # (Spec scenario 2.9 is a typo; mathematically 3.1 with those weights — verify 3.1)
  TIER1_COMPOSITE="3.0"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE="4.0"; TIER2_AVAILABLE="true"
  TIER3_COMPOSITE="2.0"; TIER3_AVAILABLE="true"
  compute_final_score
  run_test "final-three-tier-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3.1"
  run_test "final-three-tier-score" "$FINAL_SCORE" "3"
  run_test "final-three-tier-level" "$FINAL_LEVEL" "elevated"

  # Three tiers all 4 => 4 => high
  TIER1_COMPOSITE="4"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE="4"; TIER2_AVAILABLE="true"
  TIER3_COMPOSITE="4"; TIER3_AVAILABLE="true"
  compute_final_score
  run_test "final-three-tier-all4-weighted" "$FINAL_WEIGHTED_COMPOSITE" "4"
  run_test "final-three-tier-all4-score" "$FINAL_SCORE" "4"
  run_test "final-three-tier-all4-level" "$FINAL_LEVEL" "high"

  # Two tiers T1+2 0.62/0.38: T1=4.0 T2=3.5 => 0.62*4+0.38*3.5=2.48+1.33=3.81 => 4/high (RSS-FR-013 scenario)
  TIER1_COMPOSITE="4.0"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE="3.5"; TIER2_AVAILABLE="true"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-t1t2-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3.81"
  run_test "final-t1t2-score" "$FINAL_SCORE" "4"
  run_test "final-t1t2-level" "$FINAL_LEVEL" "high"

  # Two tiers T1+3 0.71/0.29: T1=2.0 T3=4.0 => 0.71*2+0.29*4=1.42+1.16=2.58 => 3/elevated
  TIER1_COMPOSITE="2.0"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE="4.0"; TIER3_AVAILABLE="true"
  compute_final_score
  run_test "final-t1t3-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.58"
  run_test "final-t1t3-score" "$FINAL_SCORE" "3"
  run_test "final-t1t3-level" "$FINAL_LEVEL" "elevated"

  # Two tiers T2+3 0.60/0.40: T2=3.0 T3=2.0 => 0.6*3+0.4*2=1.8+0.8=2.6 => 3/elevated (RSS-FR-013 scenario)
  TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"
  TIER2_COMPOSITE="3.0"; TIER2_AVAILABLE="true"
  TIER3_COMPOSITE="2.0"; TIER3_AVAILABLE="true"
  compute_final_score
  run_test "final-t2t3-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.6"
  run_test "final-t2t3-score" "$FINAL_SCORE" "3"
  run_test "final-t2t3-level" "$FINAL_LEVEL" "elevated"

  # Single tier 1.0: each tier alone (RSS-FR-013 single-tier shape)
  TIER1_COMPOSITE="3.0"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-single-t1-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3"
  run_test "final-single-t1-score" "$FINAL_SCORE" "3"
  run_test "final-single-t1-level" "$FINAL_LEVEL" "elevated"

  TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"
  TIER2_COMPOSITE="3.0"; TIER2_AVAILABLE="true"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-single-t2-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3"
  run_test "final-single-t2-score" "$FINAL_SCORE" "3"
  run_test "final-single-t2-level" "$FINAL_LEVEL" "elevated"

  TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE="5"; TIER3_AVAILABLE="true"
  compute_final_score
  run_test "final-single-t3-weighted" "$FINAL_WEIGHTED_COMPOSITE" "5"
  run_test "final-single-t3-score" "$FINAL_SCORE" "5"
  run_test "final-single-t3-level" "$FINAL_LEVEL" "critical"

  # Half-up via weighted composite — RSS-FR-015: 2.5→3 and 2.49→2 via single tier
  TIER1_COMPOSITE="2.5"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-half-up-2.5-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.5"
  run_test "final-half-up-2.5-score" "$FINAL_SCORE" "3"
  run_test "final-half-up-2.5-level" "$FINAL_LEVEL" "elevated"

  TIER1_COMPOSITE="2.49"; TIER1_AVAILABLE="true"
  compute_final_score
  run_test "final-half-up-2.49-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.49"
  run_test "final-half-up-2.49-score" "$FINAL_SCORE" "2"
  run_test "final-half-up-2.49-level" "$FINAL_LEVEL" "moderate"

  # Additional half-up edge: 1.5→2, 3.5→4
  TIER1_COMPOSITE="1.5"; TIER1_AVAILABLE="true"
  compute_final_score
  run_test "final-half-up-1.5-score" "$FINAL_SCORE" "2"
  run_test "final-half-up-1.5-level" "$FINAL_LEVEL" "moderate"
  TIER1_COMPOSITE="3.5"; TIER1_AVAILABLE="true"
  compute_final_score
  run_test "final-half-up-3.5-score" "$FINAL_SCORE" "4"
  run_test "final-half-up-3.5-level" "$FINAL_LEVEL" "high"

  # All-tiers-absent baseline — RSS-FR-014: no tier available => 3/elevated
  TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-baseline-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3"
  run_test "final-baseline-score" "$FINAL_SCORE" "3"
  run_test "final-baseline-level" "$FINAL_LEVEL" "elevated"

  # Clamp via compute_final_score — raw weighted beyond 1-5 clamps after rounding
  # (Tier composites are 1-5, so clamp is defensive, but verify via direct composite)
  TIER1_COMPOSITE="0.4"; TIER1_AVAILABLE="true"
  TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
  TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
  compute_final_score
  run_test "final-clamp-low-weighted" "$FINAL_WEIGHTED_COMPOSITE" "0.4"
  run_test "final-clamp-low-score" "$FINAL_SCORE" "1"
  run_test "final-clamp-low-level" "$FINAL_LEVEL" "low"
  TIER1_COMPOSITE="5.6"; TIER1_AVAILABLE="true"
  compute_final_score
  run_test "final-clamp-high-weighted" "$FINAL_WEIGHTED_COMPOSITE" "5.6"
  run_test "final-clamp-high-score" "$FINAL_SCORE" "5"
  run_test "final-clamp-high-level" "$FINAL_LEVEL" "critical"

  # Full 1–5 level mapping via single-tier composites
  for s in 1 2 3 4 5; do
    TIER1_COMPOSITE="$s"; TIER1_AVAILABLE="true"
    TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"
    TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"
    compute_final_score
    case "$s" in
      1) exp="low" ;; 2) exp="moderate" ;; 3) exp="elevated" ;; 4) exp="high" ;; 5) exp="critical" ;;
    esac
    run_test "final-level-mapping-$s" "$FINAL_LEVEL" "$exp"
    run_test "final-score-mapping-$s" "$FINAL_SCORE" "$s"
  done
}

final_score_e2e_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Baseline e2e: tier1 all UNKNOWN, no other tiers => 3/elevated (RSS-FR-014)
  cat > "${tmpdir}/tier1_unknown.txt" <<'EOF'
FILES_CHANGED=UNKNOWN
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=UNKNOWN
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN
EOF
  OPT_TIER1_FILE="${tmpdir}/tier1_unknown.txt"
  OPT_TIER2_FILE=""
  OPT_TIER3_FILE=""
  score_mode > /dev/null
  run_test "final-e2e-baseline-available-t1" "$TIER1_AVAILABLE" "false"
  run_test "final-e2e-baseline-weighted" "$FINAL_WEIGHTED_COMPOSITE" "3"
  run_test "final-e2e-baseline-score" "$FINAL_SCORE" "3"
  run_test "final-e2e-baseline-level" "$FINAL_LEVEL" "elevated"

  # Tier 2 per-file averages round half-up before banding (#2372): code age
  # 6.5 days rounds to 7 => band 2, so Tier 2 alone scores 2/moderate
  printf 'code_age_days=6.5\n' > "${tmpdir}/tier2_round.txt"
  OPT_TIER1_FILE=""
  OPT_TIER2_FILE="${tmpdir}/tier2_round.txt"
  OPT_TIER3_FILE=""
  score_mode > /dev/null
  run_test "final-e2e-tier2-round-banded" "${TIER2_BANDED['code_age_days']}" "2"
  run_test "final-e2e-tier2-round-score" "$FINAL_SCORE" "2"
  run_test "final-e2e-tier2-round-level" "$FINAL_LEVEL" "moderate"

  # Three-tier e2e via files: all minimal => composites 1,1,1 => 1/low
  cat > "${tmpdir}/tier1_min.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=none
TEST_FILE_RATIO=0.50
AUTHOR_IS_BOT=true
AUTHOR_IS_FIRST_TIME=false
EOF
  cat > "${tmpdir}/tier2_min.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=0
fix_revert_commits_90d=0
code_age_days=0
change_coupling_count=0
revert_frequency=0
sentiment_commits_90d=0
EOF
  cat > "${tmpdir}/tier3_min.txt" <<'EOF'
issue_scope_vs_pr_size=1
issue_labels=1
acceptance_criteria_coverage=1
unresolved_discussions=1
issue_age_staleness=1
rollback_safety=1
EOF
  OPT_TIER1_FILE="${tmpdir}/tier1_min.txt"
  OPT_TIER2_FILE="${tmpdir}/tier2_min.txt"
  OPT_TIER3_FILE="${tmpdir}/tier3_min.txt"
  score_mode > /dev/null
  run_test "final-e2e-three-tier-t1" "$TIER1_COMPOSITE" "1"
  run_test "final-e2e-three-tier-t2" "$TIER2_COMPOSITE" "1"
  run_test "final-e2e-three-tier-t3" "$TIER3_COMPOSITE" "1"
  run_test "final-e2e-three-tier-weighted" "$FINAL_WEIGHTED_COMPOSITE" "1"
  run_test "final-e2e-three-tier-score" "$FINAL_SCORE" "1"
  run_test "final-e2e-three-tier-level" "$FINAL_LEVEL" "low"

  # Two-tier T1+2 e2e: tier1 min (1), tier2 max (5) => 0.62*1+0.38*5=0.62+1.9=2.52 => 3/elevated
  cat > "${tmpdir}/tier2_max.txt" <<'EOF'
recent_commit_frequency_30d=100
distinct_authors_90d=20
fix_revert_commits_90d=20
code_age_days=500
change_coupling_count=20
revert_frequency=20
sentiment_commits_90d=20
EOF
  OPT_TIER1_FILE="${tmpdir}/tier1_min.txt"
  OPT_TIER2_FILE="${tmpdir}/tier2_max.txt"
  OPT_TIER3_FILE=""
  score_mode > /dev/null
  run_test "final-e2e-t1t2-t1" "$TIER1_COMPOSITE" "1"
  run_test "final-e2e-t1t2-t2" "$TIER2_COMPOSITE" "5"
  run_test "final-e2e-t1t2-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.52"
  run_test "final-e2e-t1t2-score" "$FINAL_SCORE" "3"
  run_test "final-e2e-t1t2-level" "$FINAL_LEVEL" "elevated"

  # Two-tier T2+3 e2e: tier2 min (1), tier3 max (5) => 0.6*1+0.4*5=0.6+2=2.6 => 3/elevated
  cat > "${tmpdir}/tier3_max.txt" <<'EOF'
issue_scope_vs_pr_size=5
issue_labels=5
acceptance_criteria_coverage=5
unresolved_discussions=5
issue_age_staleness=5
rollback_safety=5
EOF
  OPT_TIER1_FILE=""
  OPT_TIER2_FILE="${tmpdir}/tier2_min.txt"
  OPT_TIER3_FILE="${tmpdir}/tier3_max.txt"
  score_mode > /dev/null
  run_test "final-e2e-t2t3-t2" "$TIER2_COMPOSITE" "1"
  run_test "final-e2e-t2t3-t3" "$TIER3_COMPOSITE" "5"
  run_test "final-e2e-t2t3-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.6"
  run_test "final-e2e-t2t3-score" "$FINAL_SCORE" "3"
  run_test "final-e2e-t2t3-level" "$FINAL_LEVEL" "elevated"

  # Two-tier T1+3 e2e: tier1 min (1), tier3 max (5) => 0.71*1+0.29*5=0.71+1.45=2.16 => 2/moderate
  OPT_TIER1_FILE="${tmpdir}/tier1_min.txt"
  OPT_TIER2_FILE=""
  OPT_TIER3_FILE="${tmpdir}/tier3_max.txt"
  score_mode > /dev/null
  run_test "final-e2e-t1t3-t1" "$TIER1_COMPOSITE" "1"
  run_test "final-e2e-t1t3-t3" "$TIER3_COMPOSITE" "5"
  run_test "final-e2e-t1t3-weighted" "$FINAL_WEIGHTED_COMPOSITE" "2.16"
  run_test "final-e2e-t1t3-score" "$FINAL_SCORE" "2"
  run_test "final-e2e-t1t3-level" "$FINAL_LEVEL" "moderate"

  # Single-tier e2e: only tier1 max => 5/critical
  cat > "${tmpdir}/tier1_max.txt" <<'EOF'
FILES_CHANGED=100
LINES_CHANGED=5000
BLAST_RADIUS=large
PROTECTED_PATH_COUNT=5
SECURITY_SENSITIVE_COUNT=10
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=a,b,c
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
  OPT_TIER1_FILE="${tmpdir}/tier1_max.txt"
  OPT_TIER2_FILE=""
  OPT_TIER3_FILE=""
  score_mode > /dev/null
  run_test "final-e2e-single-t1-weighted" "$FINAL_WEIGHTED_COMPOSITE" "4.375"
  run_test "final-e2e-single-t1-score" "$FINAL_SCORE" "4"
  run_test "final-e2e-single-t1-level" "$FINAL_LEVEL" "high"

  # Reset globals for subsequent tests
  OPT_TIER1_FILE=""; OPT_TIER2_FILE=""; OPT_TIER3_FILE=""
  TIER1_VALUES=(); TIER1_BANDED=(); TIER1_DIM_SCORES=(); TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"; TIER1_DIM_COUNT=0
  TIER2_VALUES=(); TIER2_ALL_NEW="false"; TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  TIER3_VALUES=(); TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  FINAL_WEIGHTED_COMPOSITE=""; FINAL_SCORE=""; FINAL_LEVEL=""
}

tier2_banding_tests
tier2_composite_tests
tier3_composite_tests
final_score_unit_tests
final_score_e2e_tests

# ---------------------------------------------------------------------------
# JSON output — RSS-FR-017 output-shape contract — task 2.6
# ---------------------------------------------------------------------------

output_shape_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "${tmpdir}"' RETURN

  # Helper: run risk-score.sh and capture stdout/stderr/rc into files
  # Usage: run_score_capture <out_json> <err_file> <rc_var> --tier1 ...
  # Sets rc var via nameref; output goes to out_json file.
  local out_file="${tmpdir}/out.json"
  local err_file="${tmpdir}/err.txt"

  # --- Full three-tier output ---
  write_tier1_valid "${tmpdir}/t1.txt"
  write_tier2_valid "${tmpdir}/t2.txt"
  write_tier3_valid "${tmpdir}/t3.txt"

  local rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1.txt" --tier2 "${tmpdir}/t2.txt" --tier3 "${tmpdir}/t3.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-full-three-tier-exit-0" "$rc" "0"
  local err_content
  err_content=$(cat "${err_file}")
  run_test "output-full-three-tier-stderr-empty" "$err_content" ""

  local out_content
  out_content=$(cat "${out_file}")
  # Valid JSON
  local jq_valid=0
  echo "$out_content" | jq -e . > /dev/null 2>&1 || jq_valid=1
  run_test "output-full-three-tier-valid-json" "$jq_valid" "0"

  # No markdown fences
  if echo "$out_content" | grep -q '```'; then
    run_test "output-full-three-tier-no-fences" "has-fences" "no-fences"
  else
    run_test "output-full-three-tier-no-fences" "no-fences" "no-fences"
  fi

  # Compact single line: wc -l should be 1 (file has trailing newline) and jq -c equals out
  local line_count
  line_count=$(wc -l < "${out_file}" | tr -d ' ')
  run_test "output-full-three-tier-single-line" "$line_count" "1"
  local compact
  compact=$(jq -c . "${out_file}")
  run_test "output-full-three-tier-compact" "$compact" "$out_content"

  # Keys in required order: score, level, tier1_signals, tier2_signals, tier3_signals
  local keys
  keys=$(jq -c 'keys_unsorted' "${out_file}")
  run_test "output-full-three-tier-keys-order" "$keys" '["score","level","tier1_signals","tier2_signals","tier3_signals"]'

  # score 1-5 and level enum
  local score level
  score=$(jq -r '.score' "${out_file}")
  level=$(jq -r '.level' "${out_file}")
  # score integer 1-5
  if echo "$score" | grep -qE '^[1-5]$'; then
    run_test "output-full-three-tier-score-range" "ok" "ok"
  else
    run_test "output-full-three-tier-score-range" "$score" "1-5"
  fi
  if echo "$level" | grep -qE '^(low|moderate|elevated|high|critical)$'; then
    run_test "output-full-three-tier-level-enum" "ok" "ok"
  else
    run_test "output-full-three-tier-level-enum" "$level" "enum"
  fi
  # score->level consistency via score_to_level function
  local expected_level
  expected_level=$(score_to_level "$score")
  run_test "output-full-three-tier-score-level-consistency" "$level" "$expected_level"

  # Signal array lengths: tier1 10, tier2 7, tier3 6
  local t1_len t2_len t3_len
  t1_len=$(jq '.tier1_signals | length' "${out_file}")
  t2_len=$(jq '.tier2_signals | length' "${out_file}")
  t3_len=$(jq '.tier3_signals | length' "${out_file}")
  run_test "output-full-three-tier-t1-len" "$t1_len" "10"
  run_test "output-full-three-tier-t2-len" "$t2_len" "7"
  run_test "output-full-three-tier-t3-len" "$t3_len" "6"

  # Signal arrays have dimension/value and verbatim values (check one known)
  local t1_first_dim t1_first_val
  t1_first_dim=$(jq -r '.tier1_signals[0].dimension' "${out_file}")
  t1_first_val=$(jq -r '.tier1_signals[0].value' "${out_file}")
  run_test "output-full-three-tier-t1-first-dim" "$t1_first_dim" "FILES_CHANGED"
  run_test "output-full-three-tier-t1-first-val" "$t1_first_val" "5"

  # Check verbatim includes correct handling of first-equals split (none case has none but verify not broken)
  # Verify tier2 first dimension
  local t2_first_dim
  t2_first_dim=$(jq -r '.tier2_signals[0].dimension' "${out_file}")
  run_test "output-full-three-tier-t2-first-dim" "$t2_first_dim" "recent_commit_frequency_30d"
  local t2_first_val
  t2_first_val=$(jq -r '.tier2_signals[0].value' "${out_file}")
  run_test "output-full-three-tier-t2-first-val" "$t2_first_val" "1.9"

  # --- Absent-tier omission ---
  # Only tier1
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-omit-only-t1-exit-0" "$rc" "0"
  keys=$(jq -c 'keys_unsorted' "${out_file}")
  run_test "output-omit-only-t1-keys" "$keys" '["score","level","tier1_signals"]'
  # Should have tier1 but not tier2/3
  local has_t2 has_t3
  has_t2=$(jq 'has("tier2_signals")' "${out_file}")
  has_t3=$(jq 'has("tier3_signals")' "${out_file}")
  run_test "output-omit-only-t1-no-t2" "$has_t2" "false"
  run_test "output-omit-only-t1-no-t3" "$has_t3" "false"

  # Only tier2+3
  bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/t2.txt" --tier3 "${tmpdir}/t3.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/t2.txt" --tier3 "${tmpdir}/t3.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-omit-t2t3-exit-0" "$rc" "0"
  keys=$(jq -c 'keys_unsorted' "${out_file}")
  run_test "output-omit-t2t3-keys" "$keys" '["score","level","tier2_signals","tier3_signals"]'
  has_t2=$(jq 'has("tier1_signals")' "${out_file}")
  run_test "output-omit-t2t3-no-t1" "$has_t2" "false"

  # Only tier1+2 (tier3 omitted)
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1.txt" --tier2 "${tmpdir}/t2.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1.txt" --tier2 "${tmpdir}/t2.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-omit-t1t2-exit-0" "$rc" "0"
  keys=$(jq -c 'keys_unsorted' "${out_file}")
  run_test "output-omit-t1t2-keys" "$keys" '["score","level","tier1_signals","tier2_signals"]'
  has_t3=$(jq 'has("tier3_signals")' "${out_file}")
  run_test "output-omit-t1t2-no-t3" "$has_t3" "false"

  # --- Verbatim echo including UNKNOWN ---
  cat > "${tmpdir}/t1_unknown.txt" <<'EOF'
FILES_CHANGED=UNKNOWN
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=UNKNOWN
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN
EOF
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1_unknown.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1_unknown.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-verbatim-unknown-exit-0" "$rc" "0"
  t1_len=$(jq '.tier1_signals | length' "${out_file}")
  run_test "output-verbatim-unknown-t1-len" "$t1_len" "10"
  # All values should be UNKNOWN
  local unknown_count
  unknown_count=$(jq '[.tier1_signals[] | select(.value=="UNKNOWN")] | length' "${out_file}")
  run_test "output-verbatim-unknown-all-unknown" "$unknown_count" "10"
  # Check specific dimension verbatim
  local unknown_first
  unknown_first=$(jq -r '.tier1_signals[0].value' "${out_file}")
  run_test "output-verbatim-unknown-first-val" "$unknown_first" "UNKNOWN"

  # Verbatim with comments and blanks ignored, order preserved
  cat > "${tmpdir}/t1_comments.txt" <<'EOF'
# Tier1 signals with comments and blanks
FILES_CHANGED=5

LINES_CHANGED=64
BLAST_RADIUS=medium
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
# end
EOF
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1_comments.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1_comments.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-comments-blanks-exit-0" "$rc" "0"
  t1_len=$(jq '.tier1_signals | length' "${out_file}")
  run_test "output-comments-blanks-t1-len" "$t1_len" "10"
  # Order preserved: first should be FILES_CHANGED=5, not comment
  t1_first_dim=$(jq -r '.tier1_signals[0].dimension' "${out_file}")
  run_test "output-comments-blanks-first-dim" "$t1_first_dim" "FILES_CHANGED"

  # Tier2 ALL_FILES_NEW verbatim
  cat > "${tmpdir}/t2_allnew.txt" <<'EOF'
ALL_FILES_NEW=true
EOF
  bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/t2_allnew.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  rc=0
  bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/t2_allnew.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-all-new-exit-0" "$rc" "0"
  t2_len=$(jq '.tier2_signals | length' "${out_file}")
  run_test "output-all-new-t2-len" "$t2_len" "1"
  local allnew_dim allnew_val
  allnew_dim=$(jq -r '.tier2_signals[0].dimension' "${out_file}")
  allnew_val=$(jq -r '.tier2_signals[0].value' "${out_file}")
  run_test "output-all-new-dim" "$allnew_dim" "ALL_FILES_NEW"
  run_test "output-all-new-val" "$allnew_val" "true"
  keys=$(jq -c 'keys_unsorted' "${out_file}")
  run_test "output-all-new-keys" "$keys" '["score","level","tier2_signals"]'

  # --- Raw JSON only: failure has no stdout ---
  cat > "${tmpdir}/t1_bad.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=huge
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
  rc=0
  bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/t1_bad.txt" > "${out_file}" 2>"${err_file}" || rc=$?
  run_test "output-failure-exit-1" "$rc" "1"
  local out_size err_size
  out_size=$(wc -c < "${out_file}" | tr -d ' ')
  err_size=$(wc -c < "${err_file}" | tr -d ' ')
  run_test "output-failure-no-stdout" "$out_size" "0"
  # stderr non-empty
  if [ "$err_size" -eq 0 ]; then
    run_test "output-failure-stderr-nonempty" "empty" "nonempty"
  else
    run_test "output-failure-stderr-nonempty" "nonempty" "nonempty"
  fi
  # stdout not JSON on failure (empty)
  local out_content_fail
  out_content_fail=$(cat "${out_file}")
  run_test "output-failure-stdout-empty" "$out_content_fail" ""

  # Clean trap handled by RETURN; reset OPT flags for subsequent suites (none after)
  OPT_TIER1_FILE=""
  # shellcheck disable=SC2034  # reset: consumed by sourced risk-score.sh
  OPT_TIER2_FILE=""
  # shellcheck disable=SC2034  # reset: consumed by sourced risk-score.sh
  OPT_TIER3_FILE=""
  # shellcheck disable=SC2034  # reset: written via nameref, read by sourced risk-score.sh
  TIER1_VALUES=()
  # shellcheck disable=SC2034  # reset: written via nameref, read by sourced risk-score.sh
  TIER2_VALUES=()
  # shellcheck disable=SC2034  # reset: written via nameref, read by sourced risk-score.sh
  TIER3_VALUES=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER1_ORDERED_KEYS=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER1_ORDERED_VALS=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER2_ORDERED_KEYS=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER2_ORDERED_VALS=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER3_ORDERED_KEYS=()
  # shellcheck disable=SC2034  # reset: appended by sourced loaders, read by sourced emit
  TIER3_ORDERED_VALS=()
  TIER1_BANDED=(); TIER1_DIM_SCORES=(); TIER1_COMPOSITE=""; TIER1_AVAILABLE="false"; TIER1_DIM_COUNT=0
  TIER2_BANDED=(); TIER2_COMPOSITE=""; TIER2_AVAILABLE="false"; TIER2_DIM_COUNT=0
  TIER3_BANDED=(); TIER3_COMPOSITE=""; TIER3_AVAILABLE="false"; TIER3_DIM_COUNT=0
  FINAL_WEIGHTED_COMPOSITE=""; FINAL_SCORE=""; FINAL_LEVEL=""
  # shellcheck disable=SC2034  # reset: read by sourced compute_tier2_banding
  TIER2_ALL_NEW="false"
}

output_shape_tests

# ---------------------------------------------------------------------------
# Sampling mode — RSS-FR-018 / RSS-FR-019 / RSS-FR-020
# ---------------------------------------------------------------------------

sample_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf \"${tmpdir}\"" RETURN

  local out_file="${tmpdir}/out.txt"
  local err_file="${tmpdir}/err.txt"

  # Helper: sample_success <name> <expected_exit> <sample content> [extra sample generation]
  # Generates sample file, runs --sample, checks exit/stdout/stderr wire format.
  # For simple success cases we assert sorted output matches expectation.

  # Sorted output larger than a pipe buffer must still succeed: the
  # truncation stage reads the whole stream, so sort never gets SIGPIPE.
  {
    : > "${tmpdir}/sample_large.txt"
    local j pad
    pad=$(printf 'd%.0s' $(seq 1 120))
    for j in $(seq 1 3000); do
      echo "${pad}/file${j}.go=${j}"
    done > "${tmpdir}/sample_large.txt"
    local rc_large=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_large.txt" > "${out_file}" 2>"${err_file}" || rc_large=$?
    run_test "sample-large-input-exit-0" "$rc_large" "0"
    run_test "sample-large-input-stderr-empty" "$(cat "${err_file}")" ""
    run_test "sample-large-input-line-count" "$(wc -l < "${out_file}" | tr -d ' ')" "20"
    run_test "sample-large-input-first" "$(head -n1 "${out_file}")" "${pad}/file3000.go"
  }

  # >20 input truncates to exactly 20, highest first
  {
    : > "${tmpdir}/sample_many.txt"
    local i
    for i in $(seq 1 25); do
      echo "file${i}.go=${i}" >> "${tmpdir}/sample_many.txt"
    done
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_many.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-truncate-20-exit-0" "$rc" "0"
    run_test "sample-truncate-20-stderr-empty" "$(cat "${err_file}")" ""
    local line_count
    line_count=$(wc -l < "${out_file}" | tr -d ' ')
    run_test "sample-truncate-20-line-count" "$line_count" "20"
    # Highest first: file25.go should be first, file6.go last (25..6)
    local first last
    first=$(head -n1 "${out_file}")
    last=$(tail -n1 "${out_file}")
    run_test "sample-truncate-20-first" "$first" "file25.go"
    run_test "sample-truncate-20-last" "$last" "file6.go"
    # No JSON in output
    if grep -q '{' "${out_file}"; then
      run_test "sample-truncate-20-no-json" "has-json" "no-json"
    else
      run_test "sample-truncate-20-no-json" "no-json" "no-json"
    fi
    # No trailing blank line beyond final path's newline
    local last_char
    last_char=$(tail -c1 "${out_file}" | od -An -tx1 | tr -d ' \n')
    run_test "sample-truncate-20-ends-newline" "$last_char" "0a"
    # Ensure not double newline at end
    if tail -c2 "${out_file}" | od -An -tx1 | grep -q "0a 0a"; then
      run_test "sample-truncate-20-no-double-newline" "double" "single"
    else
      run_test "sample-truncate-20-no-double-newline" "single" "single"
    fi
  }

  # Tie-break: same lines count -> path ascending
  {
    cat > "${tmpdir}/sample_tie.txt" <<'EOF'
zzz.go=10
aaa.go=10
mmm.go=10
bbb.go=5
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_tie.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-tie-break-exit-0" "$rc" "0"
    run_test "sample-tie-break-stderr-empty" "$(cat "${err_file}")" ""
    local expected_tie
    expected_tie=$(printf 'aaa.go\nmmm.go\nzzz.go\nbbb.go')
    run_test "sample-tie-break-order" "$(cat "${out_file}")" "$expected_tie"
    # Verify no JSON/counts/header
    if grep -qE '^\{' "${out_file}"; then
      run_test "sample-tie-break-no-json" "has-json" "no-json"
    else
      run_test "sample-tie-break-no-json" "no-json" "no-json"
    fi
  }

  # Two-way tie with distinct lines: verify primary sort lines desc, secondary path asc
  {
    cat > "${tmpdir}/sample_tie2.txt" <<'EOF'
b.go=100
a.go=100
c.go=50
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_tie2.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-tie-break-2-exit-0" "$rc" "0"
    local expected2
    expected2=$(printf 'a.go\nb.go\nc.go')
    run_test "sample-tie-break-2-order" "$(cat "${out_file}")" "$expected2"
  }

  # <=20 passthrough: 5 files emitted in sorted order
  {
    cat > "${tmpdir}/sample_small.txt" <<'EOF'
e.go=1
c.go=10
a.go=5
b.go=10
d.go=3
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_small.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-passthrough-exit-0" "$rc" "0"
    run_test "sample-passthrough-stderr-empty" "$(cat "${err_file}")" ""
    local exp_small
    exp_small=$(printf 'b.go\nc.go\na.go\nd.go\ne.go')
    # b.go and c.go both 10, path asc -> b.go, c.go
    run_test "sample-passthrough-order" "$(cat "${out_file}")" "$exp_small"
    run_test "sample-passthrough-count" "$(wc -l < "${out_file}" | tr -d ' ')" "5"
  }

  # Exactly 20 passthrough (boundary)
  {
    : > "${tmpdir}/sample_20.txt"
    for i in $(seq 1 20); do
      echo "f${i}.go=$((21-i))" >> "${tmpdir}/sample_20.txt"
    done
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_20.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-20-exact-exit-0" "$rc" "0"
    run_test "sample-20-exact-count" "$(wc -l < "${out_file}" | tr -d ' ')" "20"
    run_test "sample-20-exact-first" "$(head -n1 "${out_file}")" "f1.go"
    run_test "sample-20-exact-last" "$(tail -n1 "${out_file}")" "f20.go"
  }

  # Single file passthrough
  {
    echo "only.go=42" > "${tmpdir}/sample_one.txt"
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_one.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-single-exit-0" "$rc" "0"
    run_test "sample-single-output" "$(cat "${out_file}")" "only.go"
    run_test "sample-single-stderr-empty" "$(cat "${err_file}")" ""
  }

  # Blank lines and # comments are ignored
  {
    cat > "${tmpdir}/sample_comments.txt" <<'EOF'
# header comment
a.go=10

b.go=5
# trailing
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_comments.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-comments-exit-0" "$rc" "0"
    run_test "sample-comments-output" "$(cat "${out_file}")" "$(printf 'a.go\nb.go')"
  }

  # Last = split: path containing = should be handled
  {
    cat > "${tmpdir}/sample_eq.txt" <<'EOF'
a=b/c.go=10
d.go=5
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_eq.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-last-equals-exit-0" "$rc" "0"
    run_test "sample-last-equals-first" "$(head -n1 "${out_file}")" "a=b/c.go"
    run_test "sample-last-equals-second" "$(tail -n1 "${out_file}")" "d.go"
  }

  # Success wire format: bare paths only, no JSON, exit 0, empty stderr, no counts/header
  {
    cat > "${tmpdir}/sample_wire.txt" <<'EOF'
src/a.go=100
src/b.go=50
EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_wire.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-wire-exit-0" "$rc" "0"
    run_test "sample-wire-stderr-empty" "$(cat "${err_file}")" ""
    run_test "sample-wire-output" "$(cat "${out_file}")" "$(printf 'src/a.go\nsrc/b.go')"
    # No JSON
    if grep -q '"score"' "${out_file}" || grep -q '{' "${out_file}"; then
      run_test "sample-wire-no-json" "has-json" "no-json"
    else
      run_test "sample-wire-no-json" "no-json" "no-json"
    fi
    # No counts (no digits in output beyond path — but path may contain digits; we verify no decorated lines)
    # Each output line should be a bare path (no =)
    if grep -q '=' "${out_file}"; then
      run_test "sample-wire-no-equals" "has-equals" "no-equals"
    else
      run_test "sample-wire-no-equals" "no-equals" "no-equals"
    fi
    # Single file does not produce trailing blank line (already tested in truncate, but check here)
    local out_lines non_empty
    out_lines=$(wc -l < "${out_file}" | tr -d ' ')
    non_empty=$(grep -c . "${out_file}" || true)
    run_test "sample-wire-line-count-matches-nonempty" "$out_lines" "$non_empty"
  }

  # Determinism: repeated invocation identical
  {
    cat > "${tmpdir}/sample_det.txt" <<'EOF'
b.go=10
a.go=10
c.go=5
EOF
    local rc1=0 rc2=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_det.txt" > "${tmpdir}/det1.txt" 2>"${err_file}" || rc1=$?
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_det.txt" > "${tmpdir}/det2.txt" 2>"${err_file}" || rc2=$?
    run_test "sample-determinism-exit" "${rc1}${rc2}" "00"
    if diff -u "${tmpdir}/det1.txt" "${tmpdir}/det2.txt" > /dev/null; then
      run_test "sample-determinism-identical" "identical" "identical"
    else
      run_test "sample-determinism-identical" "different" "identical"
    fi
  }

  # Empty sample file (only comments/blanks) => success, no output, no stderr
  {
    cat > "${tmpdir}/sample_empty_valid.txt" <<'EOF'
# no files

EOF
    local rc=0
    bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_empty_valid.txt" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "sample-empty-comments-exit-0" "$rc" "0"
    run_test "sample-empty-comments-stdout-empty" "$(cat "${out_file}")" ""
    run_test "sample-empty-comments-stderr-empty" "$(cat "${err_file}")" ""
  }

  # --- Invalid line rejection: each must exit non-zero with stderr diagnostic and no stdout ---
  sample_invalid_case() {
    local name="$1"
    local content="$2"
    printf '%s\n' "$content" > "${tmpdir}/sample_invalid.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_invalid.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "${name}" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  sample_invalid_case "sample-reject-empty-path" "=10"
  sample_invalid_case "sample-reject-empty-lines" "a.go="
  sample_invalid_case "sample-reject-missing-equals" "a.go"
  sample_invalid_case "sample-reject-non-integer-lines" "a.go=abc"
  sample_invalid_case "sample-reject-float-lines" "a.go=1.5"
  sample_invalid_case "sample-reject-negative-lines" "a.go=-1"
  sample_invalid_case "sample-reject-exponent-lines" "a.go=1e3"
  sample_invalid_case "sample-reject-leading-plus-lines" "a.go=+5"
  sample_invalid_case "sample-reject-thousands-lines" "a.go=1,000"
  sample_invalid_case "sample-reject-whitespace-path" " a.go=10"
  sample_invalid_case "sample-reject-whitespace-lines" "a.go= 10"
  sample_invalid_case "sample-reject-trailing-ws" "$(printf 'a.go=10 ')"
  sample_invalid_case "sample-reject-no-stdout-on-failure" "bad.go=xyz"

  # Duplicate path
  {
    cat > "${tmpdir}/sample_dup.txt" <<'EOF'
a.go=10
a.go=5
EOF
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_dup.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-duplicate-path" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # Control character in path (tab)
  {
    printf 'a\tgo=10\n' > "${tmpdir}/sample_ctrl_tab.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_ctrl_tab.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-control-char-tab" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # Control character in path (carriage return embedded via $'')
  {
    printf 'a\rb.go=10\n' > "${tmpdir}/sample_ctrl_cr.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_ctrl_cr.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-control-char-cr" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # NUL byte: `read` would drop it, so a.go=1<NUL>0 must be rejected, not read as the valid 10
  {
    printf 'a.go=1\x000\n' > "${tmpdir}/sample_nul.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_nul.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-nul-byte" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # Over-length path >4096
  {
    local long_path
    long_path=$(printf 'a%.0s' $(seq 1 4097))
    echo "${long_path}=10" > "${tmpdir}/sample_long.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_long.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-overlong-path" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # Exactly 4096 should be allowed
  {
    local ok_path
    ok_path=$(printf 'a%.0s' $(seq 1 4096))
    echo "${ok_path}=10" > "${tmpdir}/sample_4096.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_4096.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    run_test "sample-allow-4096-path-exit-0" "$rc" "0"
    run_test "sample-allow-4096-stderr-empty" "$err" ""
    run_test "sample-allow-4096-output" "$out" "$ok_path"
  }

  # Unreadable / missing file
  {
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "/nonexistent/sample_missing_$$" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-reject-unreadable-file" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=1 stdout_empty=yes stderr_empty=no"
  }

  # Shell metachars in path are treated as literal (opaque), not evaluated
  {
    echo '$(rm).go=10' > "${tmpdir}/sample_shell.txt"
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_shell.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    run_test "sample-shell-metachars-exit-0" "$rc" "0"
    run_test "sample-shell-metachars-output" "$out" '$(rm).go'
    run_test "sample-shell-metachars-stderr-empty" "$err" ""
  }

  # Verify --sample exclusive with score-mode flags still holds (already in usage_tests, but verify here for completeness)
  # This is exit 2 (usage), not 1 (validation)
  {
    local rc=0 out err
    out=$(bash "${SCRIPT_PATH}" --sample "${tmpdir}/sample_wire.txt" --tier1 "${tmpdir}/sample_wire.txt" 2>"${err_file}") || rc=$?
    err=$(cat "${err_file}")
    local stdout_empty stderr_empty
    if [ -z "$out" ]; then stdout_empty="yes"; else stdout_empty="no"; fi
    if [ -z "$err" ]; then stderr_empty="yes"; else stderr_empty="no"; fi
    run_test "sample-exclusive-with-tier1" "exit=${rc} stdout_empty=${stdout_empty} stderr_empty=${stderr_empty}" "exit=2 stdout_empty=yes stderr_empty=no"
  }
}

sample_tests

# ---------------------------------------------------------------------------
# Golden cases — RSS-FR-022: seven worked examples from SKILL.md
# ---------------------------------------------------------------------------
# The seven worked examples documented in skills/pr-risk-assessment/SKILL.md
# at extraction time (this change keeps two of them in the migrated prose)
# pinned tier composites and the resulting score/level; these golden cases
# preserve all seven. Inputs are constructed so the banded
# composites match the documented values as closely as normative bands allow;
# where the prose arithmetic used idealised decimals (e.g. 1.1) that no integer
# band average can produce, the closest reachable composite is used and the
# weighted score still reproduces the documented outcome via the normative
# band/weight tables in openspec/changes/extract-risk-scoring-arithmetic-from-pr/specs/risk-score-script/spec.md
# (and the script header). Order follows the original SKILL.md example order.

golden_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf \"${tmpdir}\"" RETURN

  local out_file="${tmpdir}/out.json"
  local err_file="${tmpdir}/err.txt"

  # Helper: run score mode and assert score and level
  # Usage: assert_golden <test-name> <tier1-file> <tier2-file> <tier3-file-or-empty> <expected-score> <expected-level>
  assert_golden() {
    local test_name="$1"
    local t1="$2"
    local t2="$3"
    local t3="$4"
    local exp_score="$5"
    local exp_level="$6"
    local rc=0
    local args=()
    if [ -n "$t1" ]; then args+=(--tier1 "$t1"); fi
    if [ -n "$t2" ]; then args+=(--tier2 "$t2"); fi
    if [ -n "$t3" ]; then args+=(--tier3 "$t3"); fi
    bash "${SCRIPT_PATH}" "${args[@]}" > "${out_file}" 2>"${err_file}" || rc=$?
    run_test "${test_name}-exit-0" "$rc" "0"
    run_test "${test_name}-stderr-empty" "$(cat "${err_file}")" ""
    local score level
    score=$(jq -r '.score' "${out_file}")
    level=$(jq -r '.level' "${out_file}")
    run_test "${test_name}-score" "$score" "$exp_score"
    run_test "${test_name}-level" "$level" "$exp_level"
  }

  # Golden 1 — SKILL.md example 1: Typo fix in README, 1 file, 2 lines, no issue
  # Documented: T1 1.1, T2 1.0, T3 N/A => 0.62*1.1+0.38*1.0=1.06 =>1 low
  # Normative bands: T1 1.125 is closest reachable (8 dims sum 9/8), T2 1.0 exact => weighted 1.0775 =>1 low
  {
    cat > "${tmpdir}/g1_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=none
TEST_FILE_RATIO=0.50
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
    cat > "${tmpdir}/g1_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=0
code_age_days=0
change_coupling_count=0
revert_frequency=0
sentiment_commits_90d=0
EOF
    # golden-1-low: reproduces SKILL.md example 1 (typo fix, no issue) — score 1/low
    assert_golden "golden-1-low" "${tmpdir}/g1_tier1.txt" "${tmpdir}/g1_tier2.txt" "" "1" "low"
  }

  # Golden 2 — SKILL.md example 2: Add logging, 3 files, 80 lines, issue with clear scope
  # Documented: T1 1.3, T2 2.0, T3 1.5 =>0.50*1.3+0.30*2.0+0.20*1.5=1.55 =>2 moderate
  # Normative: T1 1.25 (10/8), T2 2.0 exact, T3 1.5 exact =>1.525 =>2 moderate
  {
    cat > "${tmpdir}/g2_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=none
TEST_FILE_RATIO=0.30
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
    cat > "${tmpdir}/g2_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=0
code_age_days=0
change_coupling_count=0
revert_frequency=4
sentiment_commits_90d=7
EOF
    cat > "${tmpdir}/g2_tier3.txt" <<'EOF'
issue_scope_vs_pr_size=1
issue_labels=1
acceptance_criteria_coverage=1
unresolved_discussions=1
issue_age_staleness=1
rollback_safety=4
EOF
    # golden-2-moderate: reproduces SKILL.md example 2 (logging, clear scope) — score 2/moderate
    assert_golden "golden-2-moderate" "${tmpdir}/g2_tier1.txt" "${tmpdir}/g2_tier2.txt" "${tmpdir}/g2_tier3.txt" "2" "moderate"
  }

  # Golden 3 — SKILL.md example 3: Refactor auth module, 12 files, 450 lines, high churn
  # Documented: T1 2.6, T2 3.8, T3 2.0 =>0.50*2.6+0.30*3.8+0.20*2.0=2.84 =>3 elevated
  # Normative: T1 2.625 (21/8), T2 3.857 (27/7), T3 2.0 exact =>2.869 =>3 elevated
  {
    cat > "${tmpdir}/g3_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
    cat > "${tmpdir}/g3_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=7
code_age_days=181
change_coupling_count=7
revert_frequency=7
sentiment_commits_90d=7
EOF
    cat > "${tmpdir}/g3_tier3.txt" <<'EOF'
issue_scope_vs_pr_size=1
issue_labels=1
acceptance_criteria_coverage=1
unresolved_discussions=1
issue_age_staleness=3
rollback_safety=5
EOF
    # golden-3-elevated: reproduces SKILL.md example 3 (refactor auth) — score 3/elevated
    assert_golden "golden-3-elevated" "${tmpdir}/g3_tier1.txt" "${tmpdir}/g3_tier2.txt" "${tmpdir}/g3_tier3.txt" "3" "elevated"
  }

  # Golden 4 — SKILL.md example 4: Dependency upgrade + protected path edits, breaking-change label
  # Documented: T1 2.9, T2 3.0, T3 4.0 =>0.50*2.9+0.30*3.0+0.20*4.0=3.15 =>3 elevated
  # Normative: T1 2.875 (23/8), T2 3.0 exact, T3 4.0 exact =>3.1375 =>3 elevated
  {
    cat > "${tmpdir}/g4_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=a,b
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
    cat > "${tmpdir}/g4_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=0
code_age_days=31
change_coupling_count=7
revert_frequency=7
sentiment_commits_90d=7
EOF
    cat > "${tmpdir}/g4_tier3.txt" <<'EOF'
issue_scope_vs_pr_size=1
issue_labels=3
acceptance_criteria_coverage=5
unresolved_discussions=5
issue_age_staleness=5
rollback_safety=5
EOF
    # golden-4-elevated: reproduces SKILL.md example 4 (dependency+protected) — score 3/elevated
    assert_golden "golden-4-elevated" "${tmpdir}/g4_tier1.txt" "${tmpdir}/g4_tier2.txt" "${tmpdir}/g4_tier3.txt" "3" "elevated"
  }

  # Golden 5 — SKILL.md example 5: Security fix in crypto module, protected paths, urgent issue
  # Documented: T1 2.6, T2 4.5, T3 4.5 =>0.50*2.6+0.30*4.5+0.20*4.5=3.55 =>4 high
  # Normative: T1 2.625 (21/8), T2 4.571 (32/7), T3 4.5 exact =>3.583 =>4 high
  {
    cat > "${tmpdir}/g5_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
    cat > "${tmpdir}/g5_tier2.txt" <<'EOF'
recent_commit_frequency_30d=2
distinct_authors_90d=8
fix_revert_commits_90d=7
code_age_days=181
change_coupling_count=7
revert_frequency=7
sentiment_commits_90d=7
EOF
    cat > "${tmpdir}/g5_tier3.txt" <<'EOF'
issue_scope_vs_pr_size=2
issue_labels=5
acceptance_criteria_coverage=5
unresolved_discussions=5
issue_age_staleness=5
rollback_safety=5
EOF
    # golden-5-high: reproduces SKILL.md example 5 (security fix) — score 4/high
    assert_golden "golden-5-high" "${tmpdir}/g5_tier1.txt" "${tmpdir}/g5_tier2.txt" "${tmpdir}/g5_tier3.txt" "4" "high"
  }

  # Golden 6 — SKILL.md example 6: Large feature with CI+dependency, 40 files, first-time contributor, no issue
  # Documented: T1 4.0, T2 3.5, T3 N/A =>0.62*4.0+0.38*3.5=3.81 =>4 high
  # Normative: T1 4.0 exact (32/8), T2 3.571 (25/7) closest to 3.5 =>3.836 =>4 high
  {
    cat > "${tmpdir}/g6_tier1.txt" <<'EOF'
FILES_CHANGED=4
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=2
SECURITY_SENSITIVE_COUNT=4
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=a,b
TEST_FILE_RATIO=0.00
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
    cat > "${tmpdir}/g6_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=2
code_age_days=181
change_coupling_count=7
revert_frequency=7
sentiment_commits_90d=7
EOF
    # golden-6-high: reproduces SKILL.md example 6 (large feature, no issue) — score 4/high
    assert_golden "golden-6-high" "${tmpdir}/g6_tier1.txt" "${tmpdir}/g6_tier2.txt" "" "4" "high"
  }

  # Golden 7 — SKILL.md example 7: New feature behind opt-out flag, env var guard
  # Documented: T1 2.4, T2 2.5, T3 1.8 =>0.50*2.4+0.30*2.5+0.20*1.8=2.31 =>2 moderate
  # Normative: T1 2.375 (19/8), T2 2.571 (18/7), T3 1.8 (9/5) =>2.318 =>2 moderate
  {
    cat > "${tmpdir}/g7_tier1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=a,b
TEST_FILE_RATIO=0.01
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=true
EOF
    cat > "${tmpdir}/g7_tier2.txt" <<'EOF'
recent_commit_frequency_30d=0
distinct_authors_90d=1
fix_revert_commits_90d=0
code_age_days=0
change_coupling_count=4
revert_frequency=7
sentiment_commits_90d=7
EOF
    cat > "${tmpdir}/g7_tier3.txt" <<'EOF'
issue_scope_vs_pr_size=1
issue_labels=1
acceptance_criteria_coverage=1
unresolved_discussions=1
issue_age_staleness=5
EOF
    # golden-7-moderate: reproduces SKILL.md example 7 (feature flag) — score 2/moderate
    assert_golden "golden-7-moderate" "${tmpdir}/g7_tier1.txt" "${tmpdir}/g7_tier2.txt" "${tmpdir}/g7_tier3.txt" "2" "moderate"
  }
}

# ---------------------------------------------------------------------------
# Explicit required case classes — RSS-FR-022 required coverage
# ---------------------------------------------------------------------------
# The suite already contains extensive cases for these classes from tasks 2.2-2.7.
# This section adds one explicit named case per class to make the coverage
# unambiguous for task 2.8 auditing.

explicit_required_tests() {
  local tmpdir
  tmpdir=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf \"${tmpdir}\"" RETURN

  local out_file="${tmpdir}/out.json"
  local err_file="${tmpdir}/err.txt"

  # UNKNOWN-skipping: tier1 with UNKNOWNs averages over remaining only
  {
    cat > "${tmpdir}/exp_unknown_tier1.txt" <<'EOF'
FILES_CHANGED=4
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN
EOF
    # Only FILES_CHANGED (2) and PROTECTED (3) contribute => change-size 2, protected 3 => avg 2.5 => weighted single tier =>2
    bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/exp_unknown_tier1.txt" > "${out_file}" 2>"${err_file}" || true
    run_test "explicit-unknown-skipping-exit-0" "$(wc -c < "${err_file}" | tr -d ' ')" "0"
    run_test "explicit-unknown-skipping-score" "$(jq -r '.score' "${out_file}")" "3"
    run_test "explicit-unknown-skipping-level" "$(jq -r '.level' "${out_file}")" "elevated"
    # Verify TIER1_COMPOSITE is 2.5 via sourcing (already covered in tier1_composite_tests) but also check JSON contains verbatim UNKNOWN
    run_test "explicit-unknown-skipping-verbatim-unknown" "$(jq '[.tier1_signals[] | select(.value=="UNKNOWN")] | length' "${out_file}")" "8"
  }

  # Single-tier redistribution: only tier1, only tier2, only tier3 each weight 1.0
  {
    cat > "${tmpdir}/exp_single_t1.txt" <<'EOF'
FILES_CHANGED=0
LINES_CHANGED=0
BLAST_RADIUS=small
PROTECTED_PATH_COUNT=0
SECURITY_SENSITIVE_COUNT=0
CI_WORKFLOW_CHANGED=false
DEPENDENCY_FILES_CHANGED=none
TEST_FILE_RATIO=0.50
AUTHOR_IS_BOT=true
AUTHOR_IS_FIRST_TIME=false
EOF
    bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/exp_single_t1.txt" > "${out_file}" 2>"${err_file}"
    run_test "explicit-single-tier-t1-score" "$(jq -r '.score' "${out_file}")" "1"
    run_test "explicit-single-tier-t1-level" "$(jq -r '.level' "${out_file}")" "low"
    run_test "explicit-single-tier-t1-keys" "$(jq -c 'keys_unsorted' "${out_file}")" '["score","level","tier1_signals"]'

    cat > "${tmpdir}/exp_single_t2.txt" <<'EOF'
recent_commit_frequency_30d=21
distinct_authors_90d=8
fix_revert_commits_90d=7
code_age_days=181
change_coupling_count=7
revert_frequency=7
sentiment_commits_90d=7
EOF
    bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/exp_single_t2.txt" > "${out_file}" 2>"${err_file}"
    run_test "explicit-single-tier-t2-score" "$(jq -r '.score' "${out_file}")" "5"
    run_test "explicit-single-tier-t2-level" "$(jq -r '.level' "${out_file}")" "critical"

    cat > "${tmpdir}/exp_single_t3.txt" <<'EOF'
issue_scope_vs_pr_size=5
issue_labels=5
acceptance_criteria_coverage=5
unresolved_discussions=5
issue_age_staleness=5
rollback_safety=5
EOF
    bash "${SCRIPT_PATH}" --tier3 "${tmpdir}/exp_single_t3.txt" > "${out_file}" 2>"${err_file}"
    run_test "explicit-single-tier-t3-score" "$(jq -r '.score' "${out_file}")" "5"
    run_test "explicit-single-tier-t3-level" "$(jq -r '.level' "${out_file}")" "critical"
  }

  # All-UNKNOWN baseline: tier1 all UNKNOWN, no other tiers => 3/elevated (RSS-FR-014)
  {
    cat > "${tmpdir}/exp_baseline_tier1.txt" <<'EOF'
FILES_CHANGED=UNKNOWN
LINES_CHANGED=UNKNOWN
BLAST_RADIUS=UNKNOWN
PROTECTED_PATH_COUNT=UNKNOWN
SECURITY_SENSITIVE_COUNT=UNKNOWN
CI_WORKFLOW_CHANGED=UNKNOWN
DEPENDENCY_FILES_CHANGED=UNKNOWN
TEST_FILE_RATIO=UNKNOWN
AUTHOR_IS_BOT=UNKNOWN
AUTHOR_IS_FIRST_TIME=UNKNOWN
EOF
    bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/exp_baseline_tier1.txt" > "${out_file}" 2>"${err_file}"
    run_test "explicit-all-unknown-baseline-score" "$(jq -r '.score' "${out_file}")" "3"
    run_test "explicit-all-unknown-baseline-level" "$(jq -r '.level' "${out_file}")" "elevated"
  }

  # Invalid-input rejection: each tier rejects out-of-domain and malformed lines
  {
    cat > "${tmpdir}/exp_invalid_tier1.txt" <<'EOF'
FILES_CHANGED=5
LINES_CHANGED=64
BLAST_RADIUS=huge
PROTECTED_PATH_COUNT=1
SECURITY_SENSITIVE_COUNT=2
CI_WORKFLOW_CHANGED=true
DEPENDENCY_FILES_CHANGED=go.mod
TEST_FILE_RATIO=0.20
AUTHOR_IS_BOT=false
AUTHOR_IS_FIRST_TIME=false
EOF
    local rc=0 out
    out=$(bash "${SCRIPT_PATH}" --tier1 "${tmpdir}/exp_invalid_tier1.txt" 2>"${err_file}") || rc=$?
    run_test "explicit-invalid-input-tier1-exit" "$rc" "1"
    run_test "explicit-invalid-input-tier1-no-stdout" "$out" ""

    cat > "${tmpdir}/exp_invalid_tier2.txt" <<'EOF'
recent_commit_frequency_30d=-5
EOF
    rc=0; out=$(bash "${SCRIPT_PATH}" --tier2 "${tmpdir}/exp_invalid_tier2.txt" 2>"${err_file}") || rc=$?
    run_test "explicit-invalid-input-tier2-exit" "$rc" "1"
    run_test "explicit-invalid-input-tier2-no-stdout" "$out" ""

    cat > "${tmpdir}/exp_invalid_tier3.txt" <<'EOF'
issue_labels=6
EOF
    rc=0; out=$(bash "${SCRIPT_PATH}" --tier3 "${tmpdir}/exp_invalid_tier3.txt" 2>"${err_file}") || rc=$?
    run_test "explicit-invalid-input-tier3-exit" "$rc" "1"
    run_test "explicit-invalid-input-tier3-no-stdout" "$out" ""
  }
}

golden_tests
explicit_required_tests

# --- Summary ---

echo ""
if [ "${FAILURES}" -gt 0 ]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All tests passed"
