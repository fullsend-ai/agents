#!/usr/bin/env bash
# GENERATED from pre-scribe.src.sh — DO NOT EDIT. Run: make script-build
# pre-scribe.sh — Fetch meeting notes from Google Drive, scrub PII, prepare
# workspace for the scribe agent.
#
# Runs on the host before the sandbox starts. Downloads recent meeting notes,
# strips sensitive content, and prepares input files the agent will read.
#
# Required env vars:
#   SCRIBE_REPO           — target repository (owner/name or group/project)
#   SCRIBE_SEARCH_QUERY   — Drive doc name search (e.g. "team sync")
#   FULLSEND_FORGE        — "github" or "gitlab"
#   GOOGLE_APPLICATION_CREDENTIALS — path to GCP SA credentials
#
# Forge-specific token env vars:
#   GH_TOKEN       — GitHub token (when FULLSEND_FORGE=github)
#   GITLAB_TOKEN   — GitLab token (when FULLSEND_FORGE=gitlab)
#
# Jira backlog (FULLSEND_TRACKER=jira): see lib/jira-scribe-ops.lib.sh for
# JIRA_BASE_URL, JIRA_TOKEN, SCRIBE_JIRA_PROJECT, FULLSEND_DIR, and the
# optional JIRA_USER_EMAIL (unset or empty selects Bearer auth), or the
# FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET client credentials
# instead of JIRA_TOKEN (these need JIRA_API_URL).
#
# Optional env vars:
#   SCRIBE_NAME_FILTER    — substring filter on doc names
#   SCRIBE_LOOKBACK_HOURS — how far back to search (default: 3)

set -euo pipefail

: "${FULLSEND_FORGE:?FULLSEND_FORGE must be set}"

# shellcheck disable=SC2034 # SCRIPT_DIR used by source in .src.sh; unused in bundled .sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/scribe-ops.lib.sh
# BEGIN bundled: lib/scribe-ops.lib.sh
# shellcheck shell=bash
# scribe-ops.lib.sh — Forge-dispatch wrapper for scribe operations.
#
# Sources the correct forge-specific ops based on FULLSEND_FORGE. When
# FULLSEND_TRACKER=jira, additionally sources the Jira tracker ops, which
# redefine the backlog, closed-issue, and issue-creation functions so they
# target Jira while repo context (open PRs, docs) stays on the forge.
# FULLSEND_TRACKER defaults to FULLSEND_FORGE.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${SCRIBE_OPS_SH_LOADED:-}" ]] && return 0
SCRIBE_OPS_SH_LOADED=1

# Source before the forge branches so bundle deduplication cannot leave the
# shared validation functions inside only the GitHub branch.
# shellcheck source=scribe-labels.lib.sh
# BEGIN bundled: lib/scribe-labels.lib.sh
# shellcheck shell=bash
# Scribe's host-selected provenance is separate from model-proposed labels.

[[ -n "${SCRIBE_LABELS_SH_LOADED:-}" ]] && return 0
SCRIBE_LABELS_SH_LOADED=1

# shellcheck source=label-guard.lib.sh
# BEGIN bundled: lib/label-guard.lib.sh
# shellcheck shell=bash
# Shared boundary for model-proposed contextual labels. Deterministic agent
# writers apply their own labels outside this boundary.

[[ -n "${LABEL_GUARD_SH_LOADED:-}" ]] && return 0
LABEL_GUARD_SH_LOADED=1

# Keep one inventory for shell callers and JSON label arrays. Prefixes reserve
# the whole namespace, including unknown fs: owners and malformed budgets.
LABEL_RESERVED_OR_LEGACY_RE='^(fs:|risk/|fullsend-fix-budget/)|^(ready-for-triage|ready-to-code|ready-for-review|skip-triage|needs-info|duplicate|blocked|triaged|question|not-planned|completed|pr-open|ready-for-merge|requires-manual-review|rejected|fullsend-no-fix|fullsend-fix|needs-human|code-agent-failed|fix-agent-failed|meeting-notes|bug|documentation|feature)$'

label_has_edge_whitespace() {
  [[ "$1" =~ (^[[:space:]]|[[:space:]]$) ]]
}

label_has_double_colon() {
  [[ "$1" == *::* ]]
}

label_is_reserved_or_legacy_control() {
  local label="${1,,}"
  [[ "${label}" =~ ${LABEL_RESERVED_OR_LEGACY_RE} ]]
}

# Accept a JSON array; preserve names verbatim until after validation. In
# particular, neither commas nor newlines in one label may become two labels,
# and double quotes are rejected so a quoted "fs:..." cannot slip the ^fs:
# reserved check.
label_filter_untrusted_json() {
  jq -c --arg reserved "${LABEL_RESERVED_OR_LEGACY_RE}" '
    [ .[]? | select(type == "string")
      | select(test("^\\s|\\s$") | not)
      | select(contains("::") | not)
      | select(ascii_downcase | test($reserved) | not)
      | select(length > 0 and (test("[,\"\\x00-\\x1f\\x7f]") | not))
    ]
  ' <<<"$1"
}
# END bundled: lib/label-guard.lib.sh

# Return a JSON array. The second argument is supplied only by the post-script,
# never read from a proposed label list. Both spellings support staged rollout.
scribe_filter_labels() {
  local raw="$1" provenance="${2:-}" labels
  labels=$(jq -cn --arg raw "${raw}" '
    ($raw | try fromjson catch $raw) |
    if type == "array" then . elif type == "string" then split(",") else [] end
  ')
  labels=$(label_filter_untrusted_json "${labels}")
  case "${provenance}" in
    meeting-notes|fs:scribe:meeting-notes) ;;
    *) provenance="" ;;
  esac
  jq -c --arg provenance "${provenance}" '
    (if $provenance == "" then . else [$provenance] + . end) |
    reduce .[] as $item ([]; if index($item) then . else . + [$item] end)
  ' <<<"${labels}"
}
# END bundled: lib/scribe-labels.lib.sh

_gha_sanitize() { printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'; }

# Strip the characters that let untrusted text (e.g. Drive document titles,
# issue #706) break out of a single display line, hide/reorder content, or be
# removed later and reassemble a secret past a sensitive-content check:
# - CSI ANSI escape sequences;
# - every C0 control char and DEL (\000-\037\177), which covers CR, LF, VT, FF,
#   TAB and a bare ESC — so a title cannot inject extra log/report lines;
# - backticks (\140), which the step-summary code span removes anyway — stripping
#   them here means the redactor sees the same text that is published, so a title
#   like `123-45-<bt>6789<bt>` cannot evade the SSN check and then reassemble;
# - Unicode line/paragraph separators (U+2028/U+2029);
# - every Unicode "Default_Ignorable_Code_Point" (DI) character: this is the
#   Unicode property specifically defined for characters "recommended to be
#   ignored during rendering" — it covers soft hyphen, word joiner, LRM/RLM/
#   ALM, bidi embeds/overrides/isolates, zero-width chars, BOM, Mongolian
#   vowel separator, tag characters, AND variation selectors (U+FE00-FE0F,
#   U+E0100-E01EF, category Mn — not Cf/Cc, so earlier revisions that matched
#   by general-category class alone missed them). A single invisible
#   character of ANY of these kinds could split a secret/PII pattern so
#   neither half matched, passing the gate below while rendering
#   invisibly — exposing the full, unredacted value. Matching the DI property
#   instead of a general-category class or an enumerated list closes that
#   gap for the whole class of invisible-by-design code points at once,
#   rather than one newly-discovered exception at a time;
# - every Unicode "Control" (Cc) character, which additionally covers the C1
#   range (U+0080-009F) that the C0/DEL `tr` above does not reach — not
#   itself part of DI.
# Shared by the Slack, step-summary and pre-scribe log paths so all are equally
# strong, and run before redaction so the redactor matches what is published.
# perl is already a runner dependency (see pre-scribe.sh).
strip_unsafe_chars() {
  printf '%s' "$1" \
    | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' \
    | tr -d '\000-\037\177\140' \
    | perl -CS -pe 's/[\p{Default_Ignorable_Code_Point}\p{Cc}\x{2028}\x{2029}]//g'
}

# Redact sensitive spans in a meeting title / Drive document name (issue #706).
# Titles are raw, never-scrubbed Drive names shown verbatim in Slack, the step
# summary and the pre-scribe job log, so they can carry secrets AND the PII that
# pre-scribe scrubs from note bodies (phone / IPv4 / card). Unlike the boolean
# `contains_sensitive` gate used for topics/new-issues (deliberately left
# unchanged), this replaces only the MATCHING substring with [redacted] so the
# rest of the meeting name stays identifiable, and Luhn-validates card-like digit
# runs so version numbers and meeting IDs (e.g. "OKR 1234567890123") are not
# blanked. The secret patterns mirror `contains_sensitive` in post-scribe.sh and
# must be kept in sync with it. Input must already be strip_unsafe_chars'd (no
# control chars) so it is safe to hand to perl as data.
redact_sensitive_title() {
  printf '%s' "$1" | perl -CS -pe '
    sub luhn {
      my $d = shift; $d =~ s/\D//g;
      return 0 if length($d) < 13 || length($d) > 19;
      my ($sum, $alt) = (0, 0);
      for my $i (reverse 0 .. length($d) - 1) {
        my $n = substr($d, $i, 1);
        if ($alt) { $n *= 2; $n -= 9 if $n > 9; }
        $sum += $n; $alt = !$alt;
      }
      return $sum % 10 == 0;
    }
    # Find and redact card-shaped spans in $s, returning the modified string.
    # A single `s///g` cannot do this: once a greedy candidate (e.g. an
    # unrelated 4-digit number immediately before a real PAN) is tried and
    # fails Luhn, `/g` resumes scanning AFTER it and never retries starting
    # one token later, so the real PAN underneath is never checked. Instead,
    # tokenize into digit-runs ("tokens") and the single-space/dash gaps that
    # chain them into a "run", then within each run try candidate WINDOWS of
    # consecutive tokens (longest-first at each start) against known PAN
    # shapes — contiguous 13-19 digits, 4-digit groups with a 1-7 digit final
    # group (the common grouping), or Amex'"'"'s 4-6-5 grouping — Luhn-checking
    # only shape-valid windows. On the first Luhn-valid window, commit it and
    # resume scanning right after; otherwise advance the start by one token so
    # an overlapping later window still gets tried. Restricting candidates to
    # whole-token windows of a recognized shape (rather than arbitrary digit
    # sub-strings) keeps the false-positive rate low: a short numeric ID
    # (Sprint/OKR) never has the right token shape to be tried at all, so it
    # never reaches Luhn.
    sub redact_cards {
      my ($s) = @_;
      my @tokens;
      while ($s =~ /([0-9]+)/g) {
        push @tokens, { text => $1, start => $-[1], end => $+[1] };
      }
      return $s unless @tokens;
      my @runs;
      my @cur = (0);
      for my $i (1 .. $#tokens) {
        my $gap = substr($s, $tokens[$i - 1]{end}, $tokens[$i]{start} - $tokens[$i - 1]{end});
        if ($gap eq " " || $gap eq "-") { push @cur, $i; }
        else { push @runs, [@cur]; @cur = ($i); }
      }
      push @runs, [@cur];
      my @replacements;
      for my $run (@runs) {
        my @idx = @$run;
        my $n = scalar @idx;
        my $start = 0;
        while ($start < $n) {
          my $committed = 0;
          # A valid PAN has at most 19 digits and every token has at least one,
          # so a window can never need more than 19 tokens. Capping $end here
          # bounds the inner loop (and the O(count) window/width rebuild inside
          # it) to a constant, making the scan linear in the number of tokens
          # instead of cubic — important because titles are untrusted (issue
          # #706) and a long digit-heavy title is otherwise an algorithmic DoS.
          my $max_end = $start + 18;
          $max_end = $n - 1 if $max_end > $n - 1;
          for (my $end = $max_end; $end >= $start; $end--) {
            my @window = @idx[$start .. $end];
            my $count = scalar @window;
            my @widths = map { length($tokens[$_]{text}) } @window;
            my $total = 0; $total += $_ for @widths;
            my $shape_ok = 0;
            if ($count == 1 && $widths[0] >= 13 && $widths[0] <= 19) {
              $shape_ok = 1; # standalone contiguous 13-19 digit run
            } elsif ($count >= 1) {
              my $last = $widths[-1];
              my $all4 = 1;
              for my $w (@widths[0 .. $count - 2]) { $all4 = 0 if $w != 4; }
              if ($all4 && $last >= 1 && $last <= 7 && $total >= 13 && $total <= 19) {
                $shape_ok = 1; # 4-4-...-(1-7) grouping
              }
            }
            if (!$shape_ok && $count == 3 && $widths[0] == 4 && $widths[1] == 6 && $widths[2] == 5) {
              $shape_ok = 1; # Amex 4-6-5 grouping
            }
            next unless $shape_ok;
            my $digits = join("", map { $tokens[$_]{text} } @window);
            if (luhn($digits)) {
              push @replacements, [$tokens[$idx[$start]]{start}, $tokens[$idx[$end]]{end}, "[redacted]"];
              $start = $end + 1;
              $committed = 1;
              last;
            }
          }
          $start++ unless $committed;
        }
      }
      return $s unless @replacements;
      my $out = ""; my $pos = 0;
      for my $r (@replacements) {
        my ($rs, $re, $txt) = @$r;
        $out .= substr($s, $pos, $rs - $pos);
        $out .= $txt;
        $pos = $re;
      }
      $out .= substr($s, $pos);
      return $out;
    }
    my $R = "[redacted]";
    # Secrets / credentials (mirror contains_sensitive in post-scribe.sh — its
    # ghp/AKIA/BEGIN alternation is grepped with -i, so match case-insensitively
    # here too). Also add the AWS-secret-access-key and private_key_id patterns
    # pre-scribe scrubs from note bodies (pre-scribe.src.sh): contains_sensitive
    # itself does not have them, but titles are raw/never-scrubbed like bodies,
    # so the same credential patterns apply. Keep all three lists in sync.
    s/(?:ghp|gho|ghs|ghr)_[A-Za-z0-9_]{36,}/$R/gi;
    s/\b(?:AKIA|ABIA|ACCA|ASIA)[0-9A-Z]{16}\b/$R/gi;
    s/-----BEGIN[^\n]*PRIVATE KEY[^\n]*/$R/gi;
    s/aws.?secret.?(?:access)?.?key\s*[:=]\s*[A-Za-z0-9\/+=]{40}/$R/gi;
    s/(?i:private_key_id)\s*[:=]\s*[\x27\x22]?[a-f0-9]{40}[\x27\x22]?/$R/g;
    s/https:\/\/hooks\.slack\.com\/services\/T[A-Z0-9]+\/B[A-Z0-9]+\/[A-Za-z0-9]+/$R/g;
    s/\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/$R/g;
    s/(?i:(?:api[_-]?key|token|secret|password|bearer)\s*[:=]\s*[\x27\x22]?[A-Za-z0-9_.~+\/-]{20,})/$R/g;
    # PII pre-scribe scrubs from note bodies, applied per-span to titles.
    s/\b[A-Za-z0-9._%+-]+\@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/$R/g;
    s/\b[0-9]{3}-[0-9]{2}-[0-9]{4}\b/$R/g;
    s/\b(?:\+?1[-. ]?)?\(?[0-9]{3}\)?[-. ]?[0-9]{3}[-. ]?[0-9]{4}\b/$R/g;
    s/\+[0-9]{1,3}[-. ]?[0-9]{4,14}\b/$R/g;
    s/\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b/$R/g;
    $_ = redact_cards($_);
  '
}

# Redact PII patterns from Google Meet note bodies before the sandboxed agent
# sees them. Predates issue #706; moved here (from inline in pre-scribe.src.sh)
# so it is directly testable alongside redact_sensitive_title above — the two
# functions mirror each other's secret/PII patterns and must be kept in sync.
# Ordered: specific patterns first, generic last (matches Go sanitizer.go).
scrub_note_pii() {
  printf '%s\n' "$1" \
    | sed -E 's/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/[REDACTED]/g' \
    | sed -E 's/\b(\+?1[-. ]?)?\(?[0-9]{3}\)?[-. ]?[0-9]{3}[-. ]?[0-9]{4}\b/[REDACTED]/g' \
    | sed -E 's/\+[0-9]{1,3}[-. ]?[0-9]{4,14}\b/[REDACTED]/g' \
    | sed -E 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/[REDACTED]/g' \
    | sed -E 's/\b[0-9]{3}-[0-9]{2}-[0-9]{4}\b/[REDACTED]/g' \
    | sed -E 's/\b([0-9][ -]?){13,19}\b/[REDACTED]/g' \
    | sed -E 's/\b(AKIA|ABIA|ACCA|ASIA)[0-9A-Z]{16}\b/[REDACTED]/g' \
    | sed -E 's/[Aa][Ww][Ss].?[Ss][Ee][Cc][Rr][Ee][Tt].?([Aa][Cc][Cc][Ee][Ss][Ss])?.?[Kk][Ee][Yy][[:space:]]*[:=][[:space:]]*[A-Za-z0-9\/+=]{40}/[REDACTED]/g' \
    | sed -E 's/\b(ghp|gho|ghs|ghr)_[A-Za-z0-9_]{36,255}\b/[REDACTED]/g' \
    | sed -E 's|https://hooks\.slack\.com/services/T[A-Z0-9]+/B[A-Z0-9]+/[A-Za-z0-9]+|[REDACTED]|g' \
    | sed -E 's/-----BEGIN[[:space:]]+(RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----.*/[REDACTED]/g' \
    | sed -E 's/[Pp][Rr][Ii][Vv][Aa][Tt][Ee]_[Kk][Ee][Yy]_[Ii][Dd][[:space:]]*[:=][[:space:]]*['"'"'"]?[a-f0-9]{40}['"'"'"]?/[REDACTED]/g' \
    | sed -E 's/\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/[REDACTED]/g' \
    | sed -E 's/([Aa][Pp][Ii][_-]?[Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Bb][Ee][Aa][Rr][Ee][Rr])[[:space:]]*[:=][[:space:]]*['"'"'"]?[A-Za-z0-9_.~+\/-]{20,}['"'"'"]?/[REDACTED]/g'
}

case "${FULLSEND_FORGE:-}" in
  github)
# BEGIN bundled: lib/github-scribe-ops.lib.sh
# shellcheck shell=bash
# github-scribe-ops.lib.sh — GitHub forge operations for scribe scripts.
#
# Bundled into pre-scribe.sh and post-scribe.sh via scribe-ops.lib.sh.
# All functions use the gh CLI and the GitHub REST API.
#
# Expected env vars:
#   SCRIBE_REPO  — GitHub repository (owner/name)
#   GH_TOKEN     — GitHub token with issues read/write scope

[[ -n "${GITHUB_SCRIBE_OPS_SH_LOADED:-}" ]] && return 0
GITHUB_SCRIBE_OPS_SH_LOADED=1

# shellcheck source=github-host.lib.sh
# BEGIN bundled: lib/github-host.lib.sh
# shellcheck shell=bash
# github-host.lib.sh — Shared GitHub host handling for GitHub ops.
#
# Derives the GitHub origin the run executes against from GITHUB_SERVER_URL,
# a GitHub Actions default variable (https://github.com on github.com, the
# instance URL on GitHub Enterprise Server). Defaults to https://github.com
# when unset. Issue/PR URL validation, URL parsing and generated links use
# this origin instead of a hard-coded github.com.
#
# Sourced by the github-*-ops.lib.sh files and inlined by the bundler.

[[ -n "${GITHUB_HOST_SH_LOADED:-}" ]] && return 0
GITHUB_HOST_SH_LOADED=1

# Prints the GitHub origin (https://host[:port]) without a trailing slash.
# Fails closed when GITHUB_SERVER_URL is not an HTTPS origin.
_github_server_url() {
  local origin="${GITHUB_SERVER_URL:-https://github.com}"
  origin="${origin%/}"
  if [[ ! "${origin}" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ]]; then
    echo "ERROR: GITHUB_SERVER_URL is not an HTTPS origin (https://host[:port]): $(printf '%s' "${origin}" | tr -d '\n\r')" >&2
    return 1
  fi
  printf '%s\n' "${origin}"
}

# Prints the remainder of a URL after "<origin>/" when the URL is on the
# GitHub origin; fails (printing nothing) when it is on another host.
_github_url_path() {
  local url="$1" base
  base="$(_github_server_url)/" || return 1
  [[ "${url}" == "${base}"* ]] || return 1
  printf '%s\n' "${url#"${base}"}"
}
# END bundled: lib/github-host.lib.sh

# shellcheck source=scribe-labels.lib.sh
# (already bundled: lib/scribe-labels.lib.sh)

# --- Pre-script: repo context ---

# Fetch all open items from the issues endpoint (paginated). GitHub's REST
# /issues endpoint includes pull requests — callers filter them out.
forge_fetch_open_issues_raw() {
  local repo="$1" output_file="$2"
  gh api --paginate "repos/${repo}/issues?state=open&per_page=100" \
    > "${output_file}"
}

# Filter raw issues response into the backlog format: remove PRs, extract
# fields, truncate bodies to 500 chars.
forge_filter_issues_to_backlog() {
  local raw_file="$1" backlog_file="$2"
  jq -s '[.[][] | select(.pull_request == null) | {number, title, body, labels, milestone, url: .html_url}]' "${raw_file}" \
    | jq '[.[] | .body = ((.body // "")[:500] + if ((.body // "") | length) > 500 then "…" else "" end)]' \
    > "${backlog_file}"
}

# Count total paginated items (issues + PRs on GitHub).
forge_count_paginated_total() {
  local raw_file="$1"
  jq -s '[.[][]] | length' "${raw_file}"
}

# Fetch recently closed issues.
forge_list_closed_issues() {
  local repo="$1" output_file="$2" limit="$3"
  gh issue list --repo "${repo}" --state closed \
    --json number,title,labels,url --limit "${limit}" \
    > "${output_file}"
}

# Fetch open pull requests. Normalizes output to include headRefName.
forge_list_open_prs() {
  local repo="$1" output_file="$2" limit="$3" token="$4"
  GH_TOKEN="${token}" gh pr list --repo "${repo}" --state open \
    --json number,title,labels,url,headRefName --limit "${limit}" \
    > "${output_file}"
}

# Get repo-level open_issues_count (includes PRs on GitHub) for truncation
# detection. Returns empty string on failure so callers can fall back.
forge_get_issue_count() {
  local repo="$1"
  gh api "repos/${repo}" --jq '.open_issues_count' 2>/dev/null || echo ""
}

# Fetch the repo's doc tree (markdown files under docs/).
forge_get_repo_tree() {
  local repo="$1" token="$2" output_file="$3"
  GH_TOKEN="${token}" gh api "repos/${repo}/git/trees/main?recursive=1" \
    --jq '[.tree[] | select(.path | startswith("docs/") and (.path | endswith(".md"))) | .path]' \
    > "${output_file}" 2>/dev/null || echo '[]' > "${output_file}"
}

# --- Post-script: issue/comment operations ---

# Fetch all comments on an issue (paginated). Returns a flat JSON array.
forge_list_issue_comments() {
  local repo="$1" issue_num="$2"
  gh api --paginate "repos/${repo}/issues/${issue_num}/comments" 2>/dev/null \
    | jq -s '[.[][] | {body}]'
}

# Post a comment on an issue. Body is read from stdin.
forge_post_issue_comment() {
  local repo="$1" issue_num="$2"
  gh issue comment "${issue_num}" --repo "${repo}" --body-file -
}

# Create a new issue with labels. Body is read from stdin. Returns the
# issue URL. Falls back to label-less creation if labels don't exist.
forge_create_issue() {
  local repo="$1" title="$2" labels="$3"
  labels=$(forge_normalize_labels "${labels}" "${4:-}")
  local url body_file
  body_file=$(mktemp)
  cat > "${body_file}"
  url=$(gh issue create --repo "${repo}" --title "${title}" \
    --label "${labels}" --body-file "${body_file}" 2>/dev/null) || \
  url=$(gh issue create --repo "${repo}" --title "${title}" --body-file "${body_file}")
  rm -f "${body_file}"
  if [[ -z "${url}" ]]; then
    echo "ERROR: forge_create_issue: failed to create issue or missing URL in response" >&2
    return 1
  fi
  echo "${url}"
}

# Return the base URL for linking to issues.
forge_issue_url_base() {
  local repo="$1" server
  server=$(_github_server_url) || return 1
  echo "${server}/${repo}/issues"
}

# Normalize labels for display and creation. Returns comma-separated string.
forge_normalize_labels() {
  scribe_filter_labels "$1" "${2:-}" | jq -r 'join(",")'
}

# Return the CI run URL for notifications.
forge_run_url() {
  echo "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-${1}}/actions/runs/${GITHUB_RUN_ID:-0}"
}
# END bundled: lib/github-scribe-ops.lib.sh
    ;;
  gitlab)
# BEGIN bundled: lib/gitlab-scribe-ops.lib.sh
# shellcheck shell=bash
# gitlab-scribe-ops.lib.sh — GitLab forge operations for scribe scripts.
#
# Bundled into pre-scribe.sh and post-scribe.sh via scribe-ops.lib.sh.
# All functions use curl against the GitLab REST API.
#
# Expected env vars:
#   SCRIBE_REPO    — GitLab project path (group/project)
#   GITLAB_TOKEN   — GitLab personal/project access token
#   CI_SERVER_HOST — GitLab CI predefined variable (set by runner)
#   CI_SERVER_URL  — GitLab CI predefined variable; origin for API requests
#                    and links, including any non-default port (falls back
#                    to https://${CI_SERVER_HOST} when unset)

[[ -n "${GITLAB_SCRIBE_OPS_SH_LOADED:-}" ]] && return 0
GITLAB_SCRIBE_OPS_SH_LOADED=1

# shellcheck source=gitlab-host-validation.lib.sh
# BEGIN bundled: lib/gitlab-host-validation.lib.sh
# shellcheck shell=bash
# gitlab-host-validation.lib.sh — Shared host validation for GitLab ops.
#
# Validates a hostname against CI_SERVER_HOST, a GitLab CI predefined
# variable set automatically by the runner.
#
# Fails closed: rejects when CI_SERVER_HOST is not set.
#
# Also derives the trusted origin (scheme, host, and optional port) from
# CI_SERVER_URL so self-managed instances on non-default HTTPS ports work.
#
# Sourced by all gitlab-*-ops.lib.sh files and inlined by the bundler.

[[ -n "${GITLAB_HOST_VALIDATION_SH_LOADED:-}" ]] && return 0
GITLAB_HOST_VALIDATION_SH_LOADED=1

if ! declare -F _gha_sanitize >/dev/null 2>&1; then
  _gha_sanitize() {
    printf '%s' "$1" | tr -d '\n\r' | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/%/%25/g; s/::/%3A%3A/g'
  }
fi

_validate_gitlab_host() {
  local host="$1"
  if [[ -z "${CI_SERVER_HOST:-}" ]]; then
    echo "ERROR: CI_SERVER_HOST is not set (set by GitLab CI runner)" >&2
    return 1
  fi
  if [[ ! "${CI_SERVER_HOST}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "ERROR: CI_SERVER_HOST contains invalid characters" >&2
    return 1
  fi
  if [[ "${host,,}" != "${CI_SERVER_HOST,,}" ]]; then
    echo "ERROR: GitLab host '$(_gha_sanitize "${host}")' does not match CI_SERVER_HOST" >&2
    return 1
  fi
}

# Prints the trusted GitLab origin (https://host[:port]) for API requests
# and generated links. Derived from CI_SERVER_URL, a GitLab CI predefined
# variable that carries any non-default port; falls back to
# https://${CI_SERVER_HOST} when CI_SERVER_URL is unset. Fails closed when
# the origin is not HTTPS or its host does not match CI_SERVER_HOST.
_gitlab_trusted_origin() {
  _validate_gitlab_host "${CI_SERVER_HOST:-}" || return 1
  local origin="${CI_SERVER_URL:-https://${CI_SERVER_HOST}}"
  if [[ ! "${origin}" =~ ^https://([a-zA-Z0-9._-]+)(:[0-9]+)?$ ]]; then
    echo "ERROR: CI_SERVER_URL is not an HTTPS origin (https://host[:port]): $(_gha_sanitize "${origin}")" >&2
    return 1
  fi
  local host="${BASH_REMATCH[1]}"
  _validate_gitlab_host "${host}" || return 1
  printf '%s\n' "${origin}"
}

# Validates an origin (https://host[:port]) parsed from an untrusted URL
# against the trusted CI server origin. Scheme, host, and port must all
# match: a URL without a port only matches a trusted origin without one.
_validate_gitlab_origin() {
  local origin="$1" trusted
  trusted=$(_gitlab_trusted_origin) || return 1
  if [[ "${origin,,}" != "${trusted,,}" ]]; then
    echo "ERROR: GitLab origin '$(_gha_sanitize "${origin}")' does not match CI server origin '$(_gha_sanitize "${trusted}")'" >&2
    return 1
  fi
}
# END bundled: lib/gitlab-host-validation.lib.sh

# shellcheck source=scribe-labels.lib.sh
# (already bundled: lib/scribe-labels.lib.sh)

_gitlab_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  # Scribe has no input URL to cross-reference — uses the trusted CI origin.
  local origin
  origin=$(_gitlab_trusted_origin) || return 1
  curl --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --request "${method}" \
    "${origin}/api/v4${endpoint}" \
    "$@"
}

# Paginate a GitLab GET endpoint, collecting all pages into a single JSON
# array written to the given output file. Uses page-counter increment.
_gitlab_paginate() {
  local endpoint="$1" output_file="$2"
  local page=1 max_pages=100
  local tmp_file
  tmp_file=$(mktemp)
  echo '[]' > "${output_file}"
  while [[ "${page}" -le "${max_pages}" ]]; do
    local sep="?"
    [[ "${endpoint}" == *"?"* ]] && sep="&"
    local batch
    batch=$(_gitlab_api GET "${endpoint}${sep}per_page=100&page=${page}") || { echo "WARNING: _gitlab_paginate: API call failed on page ${page}" >&2; break; }
    local count
    count=$(echo "${batch}" | jq 'length') || break
    [[ "${count}" -eq 0 ]] && break
    jq -s 'add' "${output_file}" <(echo "${batch}") > "${tmp_file}"
    mv "${tmp_file}" "${output_file}"
    page=$((page + 1))
  done
  rm -f "${tmp_file}"
}

# --- Pre-script: repo context ---

# Fetch all open issues (paginated). GitLab's /issues endpoint does NOT
# include merge requests — no PR filtering needed. Output is saved as a
# flat JSON array matching the GitHub raw format for downstream processing.
forge_fetch_open_issues_raw() {
  local repo="$1" output_file="$2"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  _gitlab_paginate "/projects/${repo_encoded}/issues?state=opened&order_by=created_at&sort=desc" "${output_file}"
}

# Filter/normalize raw issues into the backlog format. GitLab fields are
# normalized to match the GitHub output schema: iid→number,
# description→body, web_url→url, labels (strings)→label objects.
forge_filter_issues_to_backlog() {
  local raw_file="$1" backlog_file="$2"
  jq '[.[] | {
    number: .iid,
    title,
    body: (.description // ""),
    labels: [.labels[]? | {name: .}],
    milestone,
    url: .web_url
  } | .body = ((.body // "")[:500] + if ((.body // "") | length) > 500 then "…" else "" end)]' \
    "${raw_file}" > "${backlog_file}"
}

# Count total paginated items. On GitLab, the issues endpoint only returns
# issues (no MRs), so this equals the issue count.
forge_count_paginated_total() {
  local raw_file="$1"
  jq 'length' "${raw_file}"
}

# Fetch recently closed issues, normalized to common schema.
forge_list_closed_issues() {
  local repo="$1" output_file="$2" limit="$3"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  _gitlab_api GET "/projects/${repo_encoded}/issues?state=closed&order_by=updated_at&sort=desc&per_page=${limit}" 2>/dev/null \
    | jq '[.[] | {
        number: .iid,
        title,
        labels: [.labels[]? | {name: .}],
        url: .web_url
      }]' > "${output_file}" || echo '[]' > "${output_file}"
}

# Fetch open merge requests, normalized to match the PR schema. The
# source_branch field is mapped to headRefName for forge-neutral agent use.
forge_list_open_prs() {
  local repo="$1" output_file="$2" limit="$3" _token="$4"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  _gitlab_api GET "/projects/${repo_encoded}/merge_requests?state=opened&per_page=${limit}" 2>/dev/null \
    | jq '[.[] | {
        number: .iid,
        title,
        labels: [.labels[]? | {name: .}],
        url: .web_url,
        headRefName: .source_branch
      }]' > "${output_file}" || echo '[]' > "${output_file}"
}

# Get the project's open_issues_count (issues only on GitLab, no MRs).
forge_get_issue_count() {
  local repo="$1"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  _gitlab_api GET "/projects/${repo_encoded}" 2>/dev/null \
    | jq '.open_issues_count // empty' 2>/dev/null || echo ""
}

# Fetch the repo's doc tree (markdown files under docs/).
forge_get_repo_tree() {
  local repo="$1" _token="$2" output_file="$3"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  local tmp_file
  tmp_file=$(mktemp)
  _gitlab_paginate "/projects/${repo_encoded}/repository/tree?recursive=true&ref=main" "${tmp_file}"
  jq '[.[] | select(.path | startswith("docs/") and (.path | endswith(".md"))) | .path]' \
    "${tmp_file}" > "${output_file}" 2>/dev/null || echo '[]' > "${output_file}"
  rm -f "${tmp_file}"
}

# --- Post-script: issue/comment operations ---

# Fetch all notes (comments) on an issue. Returns a flat JSON array
# with field projection to match the GitHub comments shape.
forge_list_issue_comments() {
  local repo="$1" issue_num="$2"
  local repo_encoded
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  local tmp_file
  tmp_file=$(mktemp)
  trap 'rm -f "${tmp_file}"' RETURN
  _gitlab_paginate "/projects/${repo_encoded}/issues/${issue_num}/notes?sort=asc" "${tmp_file}"
  jq '[.[] | select(.system != true) | {body}]' "${tmp_file}"
}

# Post a note (comment) on an issue. Body is read from stdin.
forge_post_issue_comment() {
  local repo="$1" issue_num="$2"
  local repo_encoded body_file rc=0
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  body_file=$(mktemp)
  cat > "${body_file}"
  _gitlab_api POST "/projects/${repo_encoded}/issues/${issue_num}/notes" \
    --data-urlencode "body@${body_file}" > /dev/null || rc=$?
  rm -f "${body_file}"
  return "${rc}"
}

# Create a new issue with labels. Body is read from stdin. Returns the
# issue web URL.
forge_create_issue() {
  local repo="$1" title="$2" labels="$3"
  labels=$(forge_normalize_labels "${labels}" "${4:-}")
  local repo_encoded body_file
  repo_encoded=$(printf '%s' "${repo}" | jq -sRr @uri)
  body_file=$(mktemp)
  cat > "${body_file}"
  local response
  response=$(_gitlab_api POST "/projects/${repo_encoded}/issues" \
    --data-urlencode "title=${title}" \
    --data-urlencode "labels=${labels}" \
    --data-urlencode "description@${body_file}" 2>/dev/null) || \
  response=$(_gitlab_api POST "/projects/${repo_encoded}/issues" \
    --data-urlencode "title=${title}" \
    --data-urlencode "description@${body_file}")
  rm -f "${body_file}"
  local url
  url=$(echo "${response}" | jq -r '.web_url // empty')
  if [[ -z "${url}" ]]; then
    echo "ERROR: forge_create_issue: failed to create issue or missing web_url in response" >&2
    return 1
  fi
  echo "${url}"
}

# Return the base URL for linking to issues.
forge_issue_url_base() {
  local repo="$1" origin
  origin=$(_gitlab_trusted_origin) || return 1
  echo "${origin}/${repo}/-/issues"
}

# Normalize labels for display and creation. Returns comma-separated string.
forge_normalize_labels() {
  scribe_filter_labels "$1" "${2:-}" | jq -r 'join(",")'
}

# Return the CI run/job URL for notifications.
forge_run_url() {
  if [[ -n "${CI_JOB_URL:-}" ]]; then
    echo "${CI_JOB_URL}"
  else
    local origin
    origin=$(_gitlab_trusted_origin) || return 1
    echo "${origin}/${1}"
  fi
}
# END bundled: lib/gitlab-scribe-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_FORGE: '$(_gha_sanitize "${FULLSEND_FORGE:-}")' — pass --forge <github|gitlab> or set FULLSEND_FORGE" >&2
    exit 1
    ;;
esac

FULLSEND_TRACKER="${FULLSEND_TRACKER:-${FULLSEND_FORGE}}"

case "${FULLSEND_TRACKER}" in
  "${FULLSEND_FORGE}") ;;
  jira)
# BEGIN bundled: lib/jira-scribe-ops.lib.sh
# shellcheck shell=bash
# jira-scribe-ops.lib.sh — Jira Cloud tracker operations for scribe scripts.
#
# Bundled into pre-scribe.sh and post-scribe.sh via scribe-ops.lib.sh, which
# sources this file AFTER the GitHub/GitLab forge library when
# FULLSEND_TRACKER=jira. The functions below redefine the backlog, closed-issue,
# and write operations (open-issue fetch, backlog filter, closed-issue fetch,
# open count, issue creation, issue URL base) so that backlog matching,
# closed-issue context, and writes target one Jira project, while repo context
# (open PRs, doc index, run URL) keeps coming from the forge.
#
# Scope (MVP): new issues only, in one operator-configured project and
# issue type. Comment writes are not supported — existing_issue is a
# numeric forge issue number and Jira keys need a separate string-key path.
#
# All writes happen host-side in post-scribe.sh with operator-provided
# credentials; the sandbox never receives the Jira token.
#
# Jira Cloud only: JIRA_BASE_URL must be https://<site>.atlassian.net.
#
# Requires fullsend >= the release that ships `fullsend issues create
# --tracker jira --fullsend-dir` (fullsend#7083 / fullsend#9078). The post-script
# validates this at preflight time via tracker_validate_create.
#
# Expected env vars:
#   JIRA_BASE_URL          — Jira Cloud base URL (https://<site>.atlassian.net)
#   JIRA_TOKEN             — Jira API token. Or, instead of it:
#   FULLSEND_JIRA_CLIENT_ID, FULLSEND_JIRA_CLIENT_SECRET
#                          — service-account OAuth 2.0 client credentials.
#                            REST calls then use an access token minted on
#                            the runner and need JIRA_API_URL. Setting both
#                            modes fails.
#   FULLSEND_DIR           — .fullsend directory whose config.yaml holds
#                            tracker.jira, for `fullsend issues create`
#   SCRIBE_JIRA_PROJECT    — Jira project key that backlog reads and new
#                            issues are scoped to (e.g. "PROJ")
#
# Optional env vars:
#   JIRA_USER_EMAIL        — bot-user email. When set, requests use Basic
#                            auth with email and token; when unset or empty,
#                            Bearer auth with a service-account token. See
#                            lib/jira-auth.lib.sh.
#   JIRA_API_URL           — where REST calls go, e.g. the Atlassian API
#                            gateway https://api.atlassian.com/ex/jira/<cloudId>
#                            that `fullsend run` resolves and exports. Falls
#                            back to JIRA_BASE_URL when unset (older fullsend
#                            releases). Required with client credentials:
#                            scribe runs are not Jira-sourced, so `fullsend
#                            run` does not set it and the operator must.
#                            Browse links always use JIRA_BASE_URL.
#   SCRIBE_JIRA_ISSUE_TYPE — issue type name for created issues (default: "Task")
#   SCRIBE_JIRA_LABELS     — comma-separated allowlist of labels that scribe may
#                            apply to Jira issues (default: "fs:scribe:meeting-notes")
#   SCRIBE_JIRA_ACCEPTANCE_FIELD / SCRIBE_JIRA_ACTIVITY_TYPE_FIELD
#                          — opt-in Jira customfield_NNNNN IDs for issue creation
#   SCRIBE_JIRA_MAX_PAGES  — maximum pages fetched per paginated Jira read
#                            (default: 50)

[[ -n "${JIRA_SCRIBE_OPS_SH_LOADED:-}" ]] && return 0
JIRA_SCRIBE_OPS_SH_LOADED=1

# JIRA_USER_EMAIL is optional: without it, requests use Bearer auth.
# shellcheck source=jira-auth.lib.sh
# BEGIN bundled: lib/jira-auth.lib.sh
# shellcheck shell=bash
# jira-auth.lib.sh — Jira credential-mode selection for host-side scripts.
#
# Shared by the Jira triage and scribe ops libraries and post-code.sh, and
# bundled into each script that sources it. Three credential modes
# (fullsend#9007, agents#1926):
#
#   token + email      — bot user: Basic auth with email:token
#   token only         — service account: Bearer auth with the token
#   client credentials — service account OAuth 2.0 client credentials
#                        (FULLSEND_JIRA_CLIENT_ID and
#                        FULLSEND_JIRA_CLIENT_SECRET): REST calls use a
#                        Bearer access token minted on the runner, and the
#                        fullsend CLI gets the client credentials and mints
#                        for itself
#
# An email that is empty or only whitespace counts as absent. A harness
# that maps an unset FULLSEND_JIRA_EMAIL to JIRA_USER_EMAIL yields an empty
# string, and that must select Bearer, never an empty-user Basic header.
#
# Every helper takes the token and email as arguments, so callers that
# withhold the credentials from their environment can pass saved copies.
# jira_auth_select chooses the mode once; until it is called, the helpers
# use the token and email they are given (the token modes).
#
# The client secret is kept in shell variables only. It never reaches a
# command line, a file, the output, or an xtrace line: jira_auth_select
# takes the names of the client ID and secret variables and reads them
# with xtrace off, jq builds the token request body from its environment
# and sends it to curl on stdin, and a failed request reports its HTTP
# status, never the response body.

[[ -n "${JIRA_AUTH_SH_LOADED:-}" ]] && return 0
JIRA_AUTH_SH_LOADED=1

# Emit a GitHub Actions masking command for a secret. Defined here rather
# than in a caller's library so every bundle that sources Jira auth can mask
# a minted token, whatever the agent. Percent signs, CR and LF are escaped
# because an unescaped line break would end the workflow command.
_jira_auth_gha_mask() {
  local value="$1"
  value="${value//%/%25}"
  value="${value//$'\r'/%0D}"
  value="${value//$'\n'/%0A}"
  printf '::add-mask::%s\n' "${value}"
}

# Selected mode: "token", "client", or "none". Empty until jira_auth_select.
JIRA_AUTH_MODE=""
_JIRA_AUTH_CLIENT_ID=""
_JIRA_AUTH_CLIENT_SECRET=""
_JIRA_AUTH_ACCESS_TOKEN=""
_JIRA_AUTH_EXPIRES_AT=0

# Print the argument with surrounding whitespace removed.
_jira_auth_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

# Print the email with surrounding whitespace removed. Empty output means
# no email, which selects Bearer auth.
#
# Usage: jira_auth_email <email>
jira_auth_email() {
  local email="$1"
  email="${email#"${email%%[![:space:]]*}"}"
  email="${email%"${email##*[![:space:]]}"}"
  printf '%s' "${email}"
}

# Select the credential mode and set JIRA_AUTH_MODE:
#   token  — a token is set (the email decides Basic or Bearer per call)
#   client — the client ID and secret are both set and no token is
#   none   — nothing is set
# The client ID and secret are passed as variable names, never values, so
# a traced call line shows only the names; they are read with xtrace off.
# Fails, naming the variables but never their values, when a token and
# client credentials are both set, only one client variable is, or a name
# is not a shell identifier. Values are trimmed, so one that is only
# whitespace counts as unset.
#
# Usage: jira_auth_select <token> <client-id-var> <client-secret-var>
jira_auth_select() {
  local _jas_xtrace=0 _jas_rc=0
  if [[ $- == *x* ]]; then
    _jas_xtrace=1
    set +x
  fi
  _jira_auth_select_now "$@" || _jas_rc=$?
  if [[ "${_jas_xtrace}" -eq 1 ]]; then
    set -x
  fi
  return "${_jas_rc}"
}

# Locals use a _jas_ prefix, and such names are refused, so the indirect
# reads see the caller's variables, not these.
_jira_auth_select_now() {
  local _jas_name
  for _jas_name in "$2" "$3"; do
    if [[ ! "${_jas_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ || "${_jas_name}" == _jas_* ]]; then
      echo "ERROR: jira_auth_select needs the names of the client ID and secret variables" >&2
      return 1
    fi
  done
  local _jas_token _jas_id _jas_secret
  _jas_token="$(_jira_auth_trim "$1")"
  _jas_id="$(_jira_auth_trim "${!2:-}")"
  _jas_secret="$(_jira_auth_trim "${!3:-}")"
  if [[ -n "${_jas_token}" && ( -n "${_jas_id}" || -n "${_jas_secret}" ) ]]; then
    echo "ERROR: set either FULLSEND_JIRA_TOKEN (JIRA_TOKEN) or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET, not both" >&2
    return 1
  fi
  if [[ -n "${_jas_id}" && -z "${_jas_secret}" ]] || [[ -z "${_jas_id}" && -n "${_jas_secret}" ]]; then
    echo "ERROR: FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET must be set together" >&2
    return 1
  fi
  _JIRA_AUTH_ACCESS_TOKEN=""
  _JIRA_AUTH_EXPIRES_AT=0
  if [[ -n "${_jas_token}" ]]; then
    JIRA_AUTH_MODE="token"
  elif [[ -n "${_jas_id}" ]]; then
    JIRA_AUTH_MODE="client"
    _JIRA_AUTH_CLIENT_ID="${_jas_id}"
    _JIRA_AUTH_CLIENT_SECRET="${_jas_secret}"
  else
    JIRA_AUTH_MODE="none"
  fi
}

# In client-credentials mode, fail unless JIRA_API_URL is set. A minted
# access token works only through the Atlassian API gateway
# (https://api.atlassian.com/ex/jira/<cloudId>); the site URL in
# JIRA_BASE_URL rejects it, so there is no fallback.
#
# Usage: jira_auth_require_api_url
jira_auth_require_api_url() {
  if [[ "${JIRA_AUTH_MODE}" == "client" && -z "${JIRA_API_URL:-}" ]]; then
    echo "ERROR: JIRA_API_URL (the Atlassian API gateway URL) must be set when FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET are used; JIRA_BASE_URL does not accept their access tokens" >&2
    return 1
  fi
}

# In client-credentials mode, make sure a usable access token is held:
# mint one when there is none or it expires within 5 minutes. A no-op in
# the other modes. The token is kept in a shell variable only and masked
# before anything else is printed. Mint once in the script's own shell,
# with stdout not redirected, so the mask line reaches the log and later
# calls, including those in command substitutions, reuse the token.
#
# Usage: jira_auth_mint
jira_auth_mint() {
  [[ "${JIRA_AUTH_MODE}" == "client" ]] || return 0
  local now
  now="$(date +%s)"
  if [[ -n "${_JIRA_AUTH_ACCESS_TOKEN}" ]] && (( now < _JIRA_AUTH_EXPIRES_AT - 300 )); then
    return 0
  fi
  local xtrace=0 rc=0
  if [[ $- == *x* ]]; then
    xtrace=1
    set +x
  fi
  _jira_auth_mint_now "${now}" || rc=$?
  if [[ "${xtrace}" -eq 1 ]]; then
    set -x
  fi
  return "${rc}"
}

# Request an access token the way fullsend does
# (internal/forge/jira/oauth.go). Called by jira_auth_mint with xtrace off.
# jq builds the body from the trimmed ID and secret in its environment and
# curl reads it on stdin; curl -q ignores curl config files.
_jira_auth_mint_now() {
  local now="$1"
  local raw rc=0
  raw="$(_JIRA_AUTH_ID="${_JIRA_AUTH_CLIENT_ID}" \
    _JIRA_AUTH_SECRET="${_JIRA_AUTH_CLIENT_SECRET}" \
    jq -cn '{grant_type: "client_credentials", client_id: env._JIRA_AUTH_ID, client_secret: env._JIRA_AUTH_SECRET}' \
    | curl -q --proto =https --silent --connect-timeout 10 --max-time 30 \
      --header "Content-Type: application/json" \
      --data @- \
      --write-out '\n%{http_code}' \
      "https://auth.atlassian.com/oauth/token" 2>/dev/null)" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    echo "ERROR: Jira OAuth token request failed (curl exit ${rc})" >&2
    return 1
  fi
  local http_code="${raw##*$'\n'}"
  local body="${raw%$'\n'*}"
  [[ "${http_code}" =~ ^[0-9]{3}$ ]] || http_code="unknown"
  if [[ "${http_code}" != 2?? ]]; then
    echo "ERROR: Jira OAuth token request failed (HTTP ${http_code})" >&2
    return 1
  fi
  local token expires_in
  token="$(printf '%s' "${body}" | jq -r '.access_token // empty' 2>/dev/null)" || token=""
  expires_in="$(printf '%s' "${body}" | jq -r '.expires_in // empty' 2>/dev/null)" || expires_in=""
  # Atlassian access tokens are JWTs. Anything outside this charset could
  # break or inject into the workflow command, so it is refused unprinted.
  if [[ ! "${token}" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    echo "ERROR: Jira OAuth token response has no usable access_token" >&2
    return 1
  fi
  # ::add-mask:: is a GitHub Actions workflow command. On any other runner
  # the line is ordinary log output and would print the token, so the mask
  # is emitted only when GITHUB_ACTIONS is "true".
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    # In the script's own shell the mask goes to stdout. In a subshell, such
    # as a command substitution, stdout may be captured, so it goes to the
    # main shell's current stdout through /proc when that is a pipe or a
    # terminal (the runner log), else to stderr. A file or /dev/null there
    # means the caller redirected stdout around the call.
    local main_out="/proc/$$/fd/1"
    if (( BASH_SUBSHELL == 0 )); then
      _jira_auth_gha_mask "${token}"
    elif [[ -w "${main_out}" ]] && [[ -p "${main_out}" || -c "${main_out}" ]] \
      && ! [[ "${main_out}" -ef /dev/null ]]; then
      _jira_auth_gha_mask "${token}" >> "${main_out}"
    else
      _jira_auth_gha_mask "${token}" >&2
    fi
  fi
  [[ "${expires_in}" =~ ^[0-9]+$ ]] || expires_in=3600
  _JIRA_AUTH_ACCESS_TOKEN="${token}"
  _JIRA_AUTH_EXPIRES_AT=$((now + expires_in))
}

# Run curl with the Authorization for the selected mode, followed by the
# caller's arguments. In client-credentials mode the token and email
# arguments are ignored and the minted access token is sent as Bearer.
# Otherwise fails without calling curl when the token is empty.
#
# Usage: jira_auth_curl <token> <email> [curl args...]
jira_auth_curl() {
  local token="$1"
  local email
  email="$(jira_auth_email "$2")"
  shift 2
  if [[ "${JIRA_AUTH_MODE}" == "client" ]]; then
    jira_auth_mint || return 1
    curl --oauth2-bearer "${_JIRA_AUTH_ACCESS_TOKEN}" "$@"
    return
  fi
  if [[ -z "${token}" ]]; then
    echo "ERROR: Jira token is empty" >&2
    return 1
  fi
  if [[ -n "${email}" ]]; then
    curl --user "${email}:${token}" "$@"
  else
    curl --oauth2-bearer "${token}" "$@"
  fi
}

# Run the fullsend CLI with the Jira credentials it reads from its
# environment: FULLSEND_JIRA_TOKEN always, FULLSEND_JIRA_EMAIL only for a
# bot user. In Bearer mode an inherited FULLSEND_JIRA_EMAIL is removed, so
# the CLI cannot pick Basic auth. In client-credentials mode the CLI gets
# FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET, with
# FULLSEND_JIRA_TOKEN and FULLSEND_JIRA_EMAIL removed, and mints for
# itself, with xtrace off. The values go through the environment, never
# the command line.
#
# Usage: jira_auth_fullsend <fullsend-bin> <token> <email> [cli args...]
jira_auth_fullsend() {
  local bin="$1"
  local token="$2"
  local email
  email="$(jira_auth_email "$3")"
  shift 3
  if [[ "${JIRA_AUTH_MODE}" == "client" ]]; then
    local xtrace=0 rc=0
    if [[ $- == *x* ]]; then
      xtrace=1
      set +x
    fi
    (
      unset FULLSEND_JIRA_TOKEN FULLSEND_JIRA_EMAIL
      FULLSEND_JIRA_CLIENT_ID="${_JIRA_AUTH_CLIENT_ID}" \
        FULLSEND_JIRA_CLIENT_SECRET="${_JIRA_AUTH_CLIENT_SECRET}" "${bin}" "$@"
    ) || rc=$?
    if [[ "${xtrace}" -eq 1 ]]; then
      set -x
    fi
    return "${rc}"
  fi
  if [[ -z "${token}" ]]; then
    echo "ERROR: Jira token is empty" >&2
    return 1
  fi
  if [[ -n "${email}" ]]; then
    FULLSEND_JIRA_TOKEN="${token}" FULLSEND_JIRA_EMAIL="${email}" "${bin}" "$@"
  else
    (
      unset FULLSEND_JIRA_EMAIL
      FULLSEND_JIRA_TOKEN="${token}" "${bin}" "$@"
    )
  fi
}
# END bundled: lib/jira-auth.lib.sh

# shellcheck source=scribe-labels.lib.sh
# (already bundled: lib/scribe-labels.lib.sh)
jira_auth_select "${JIRA_TOKEN:-}" FULLSEND_JIRA_CLIENT_ID FULLSEND_JIRA_CLIENT_SECRET || exit 1
if [[ "${JIRA_AUTH_MODE}" == "none" ]]; then
  echo "ERROR: JIRA_TOKEN must be set, or FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET" >&2
  exit 1
fi
: "${JIRA_BASE_URL:?JIRA_BASE_URL must be set}"
: "${SCRIBE_JIRA_PROJECT:?SCRIBE_JIRA_PROJECT must be set}"
jira_auth_require_api_url || exit 1

while [[ "${JIRA_BASE_URL}" == */ ]]; do
  JIRA_BASE_URL="${JIRA_BASE_URL%/}"
done
if [[ ! "${JIRA_BASE_URL}" =~ ^https://[a-zA-Z0-9-]+\.atlassian\.net$ ]]; then
  echo "ERROR: JIRA_BASE_URL must be a Jira Cloud URL (https://<site>.atlassian.net)" >&2
  exit 1
fi
# Base URL for REST calls; the credentials go here, so require https.
SCRIBE_JIRA_API_BASE="${JIRA_API_URL:-${JIRA_BASE_URL}}"
while [[ "${SCRIBE_JIRA_API_BASE}" == */ ]]; do
  SCRIBE_JIRA_API_BASE="${SCRIBE_JIRA_API_BASE%/}"
done
if [[ "${SCRIBE_JIRA_API_BASE}" != https://* ]]; then
  echo "ERROR: JIRA_API_URL must start with https://" >&2
  exit 1
fi
if [[ ! "${SCRIBE_JIRA_PROJECT}" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
  echo "ERROR: SCRIBE_JIRA_PROJECT must be a Jira project key (e.g. PROJ)" >&2
  exit 1
fi
SCRIBE_JIRA_ISSUE_TYPE="${SCRIBE_JIRA_ISSUE_TYPE:-Task}"
SCRIBE_JIRA_LABELS="${SCRIBE_JIRA_LABELS:-fs:scribe:meeting-notes}"
SCRIBE_JIRA_ACCEPTANCE_FIELD="${SCRIBE_JIRA_ACCEPTANCE_FIELD:-}"
SCRIBE_JIRA_ACTIVITY_TYPE_FIELD="${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD:-}"
SCRIBE_JIRA_ACTIVITY_OPTIONS='[]'

# Maximum pages fetched per paginated Jira read (100 issues per JQL page).
SCRIBE_JIRA_MAX_PAGES="${SCRIBE_JIRA_MAX_PAGES:-50}"
# Client credentials: mint the access token here, in the script's own
# shell, so later REST calls reuse it. A failure is reported here and each
# REST call then fails on its own.
jira_auth_mint || true

_scribe_jira_api() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    --fail --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "Content-Type: application/json" \
    --header "Accept: application/json" \
    --request "${method}" \
    "${SCRIBE_JIRA_API_BASE}/rest/api/3${endpoint}" \
    "$@"
}

# Like _scribe_jira_api but captures the HTTP status code and returns the
# response body even on error, so callers can log field-level rejection
# reasons instead of a generic "failed" message.
_scribe_jira_api_with_status() {
  local method="$1"
  shift
  local endpoint="$1"
  shift
  local err_file raw http_code body
  err_file=$(mktemp)
  raw=$(jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    --silent --show-error \
    --connect-timeout 10 --max-time 30 \
    --header "Content-Type: application/json" \
    --header "Accept: application/json" \
    --request "${method}" \
    --write-out '\n%{http_code}' \
    "${SCRIBE_JIRA_API_BASE}/rest/api/3${endpoint}" \
    "$@" 2>"${err_file}") || {
    echo "Jira API error: curl failed — $(_gha_sanitize "$(grep -v '^::add-mask::' "${err_file}")")" >&2
    rm -f "${err_file}"
    return 1
  }
  rm -f "${err_file}"
  http_code=$(printf '%s' "${raw}" | tail -1)
  body=$(printf '%s' "${raw}" | sed '$d')
  if [[ "${http_code}" -lt 200 || "${http_code}" -ge 300 ]]; then
    local errors
    errors=$(printf '%s' "${body}" | jq -r '(.errorMessages // []) + [(.errors // {} | to_entries[] | "\(.key): \(.value)")] | join("; ")' 2>/dev/null || echo "")
    echo "Jira API error (HTTP ${http_code}): $(_gha_sanitize "${errors:-${body}}")" >&2
    return 1
  fi
  printf '%s' "${body}"
}

# Escape a value for use inside a double-quoted JQL string literal.
_scribe_jql_quote() {
  local val="$1"
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  printf '"%s"' "${val}"
}

_scribe_jira_backlog_jql() {
  printf 'project = %s AND statusCategory != Done ORDER BY created DESC' \
    "$(_scribe_jql_quote "${SCRIBE_JIRA_PROJECT}")"
}

_scribe_jira_closed_jql() {
  printf 'project = %s AND statusCategory = Done AND resolved >= -30d ORDER BY resolved DESC' \
    "$(_scribe_jql_quote "${SCRIBE_JIRA_PROJECT}")"
}

# Run a JQL search, following nextPageToken. Writes one JSON array of issues
# per page to output_file (same multi-document shape as `gh api --paginate`).
# Returns 2 if the page cap was hit while more results remained.
_scribe_jira_search_paginated() {
  local jql="$1" fields_json="$2" output_file="$3"
  local token="" page payload response is_last
  : > "${output_file}"
  for ((page = 1; page <= SCRIBE_JIRA_MAX_PAGES; page++)); do
    payload=$(jq -cn --arg jql "${jql}" --argjson fields "${fields_json}" --arg tok "${token}" \
      '{jql: $jql, fields: $fields, maxResults: 100} + (if $tok != "" then {nextPageToken: $tok} else {} end)')
    response=$(_scribe_jira_api POST "/search/jql" --data "${payload}") || {
      echo "ERROR: Jira JQL search failed" >&2
      return 1
    }
    # A 2xx response that is not JSON, or has no issues array, must not be
    # read as "no results" — callers use that to prove a duplicate is absent.
    if ! printf '%s' "${response}" | jq -ce 'select(type == "object" and (.issues | type) == "array") | .issues' >> "${output_file}"; then
      echo "ERROR: Jira JQL search returned a malformed or incomplete response" >&2
      return 1
    fi
    token=$(printf '%s' "${response}" | jq -r '.nextPageToken // empty') || {
      echo "ERROR: Jira JQL search response could not be parsed" >&2
      return 1
    }
    is_last=$(printf '%s' "${response}" | jq -r '.isLast // false') || {
      echo "ERROR: Jira JQL search response could not be parsed" >&2
      return 1
    }
    if [[ "${is_last}" == "true" ]]; then
      return 0
    fi
    if [[ -z "${token}" ]]; then
      echo "ERROR: Jira JQL search returned isLast=false with no nextPageToken" >&2
      return 1
    fi
  done
  echo "WARNING: Jira search stopped after ${SCRIBE_JIRA_MAX_PAGES} pages; results are truncated" >&2
  return 2
}

# --- Pre-script: backlog ---

forge_fetch_open_issues_raw() {
  local _repo="$1" output_file="$2" rc=0
  _scribe_jira_search_paginated "$(_scribe_jira_backlog_jql)" \
    '["summary","description","labels","status"]' "${output_file}" || rc=$?
  if [[ ${rc} -eq 2 ]]; then
    # shellcheck disable=SC2034 # SCRIBE_BACKLOG_PAGE_CAPPED consumed by pre-scribe
    SCRIBE_BACKLOG_PAGE_CAPPED=true
    return 2
  fi
  return ${rc}
}

# Convert raw Jira issues to the backlog format. Jira issues carry a string
# `key` instead of a numeric `number`; the description (ADF) is flattened
# to plain text and truncated to 500 chars.
forge_filter_issues_to_backlog() {
  local raw_file="$1" backlog_file="$2"
  jq -s --arg base "${JIRA_BASE_URL}" '[.[][] | {
      key,
      title: (.fields.summary // ""),
      body: ([.fields.description | .. | objects | select(.type == "text") | .text] | join(" ")),
      labels: (.fields.labels // []),
      url: ($base + "/browse/" + .key)
    }]' "${raw_file}" \
    | jq '[.[] | .body = (.body[:500] + if (.body | length) > 500 then "…" else "" end)]' \
    > "${backlog_file}"
}

forge_count_paginated_total() {
  local raw_file="$1"
  jq -s '[.[][]] | length' "${raw_file}"
}

# Approximate open-issue count for truncation detection. Returns empty on
# failure so callers fall back to the fetched count.
forge_get_issue_count() {
  local _repo="$1"
  _scribe_jira_api POST "/search/approximate-count" \
    --data "$(jq -cn --arg jql "$(_scribe_jira_backlog_jql)" '{jql: $jql}')" 2>/dev/null \
    | jq -r '.count // empty' 2>/dev/null || echo ""
}

# Fetch recently closed (Done) issues from the Jira project (resolved in the
# last 30 days, up to limit, default 50).
forge_list_closed_issues() {
  local _repo="$1" output_file="$2" limit="${3:-50}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || limit=50
  [[ "${limit}" -gt 100 ]] && limit=100
  local payload response
  payload=$(jq -cn \
    --arg jql "$(_scribe_jira_closed_jql)" \
    --argjson limit "${limit}" \
    '{jql: $jql, fields: ["summary","labels"], maxResults: $limit}')
  response=$(_scribe_jira_api POST "/search/jql" --data "${payload}" 2>/dev/null) || {
    echo "WARNING: failed to fetch recently closed Jira issues" >&2
    echo '[]' > "${output_file}"
    return 0
  }
  if ! printf '%s' "${response}" | jq --arg base "${JIRA_BASE_URL}" '[.issues[]? | {
      key,
      title: (.fields.summary // ""),
      labels: (.fields.labels // []),
      url: ($base + "/browse/" + .key)
    }]' > "${output_file}" 2>/dev/null; then
    echo "WARNING: failed to parse recently closed Jira issues" >&2
    echo '[]' > "${output_file}"
    return 0
  fi
}

# --- Post-script: issue operations ---

forge_list_issue_comments() {
  echo "ERROR: comments are not supported when FULLSEND_TRACKER=jira" >&2
  return 1
}

forge_post_issue_comment() {
  echo "ERROR: comments are not supported when FULLSEND_TRACKER=jira" >&2
  return 1
}

# Filter labels for Jira without repairing invalid input:
# 1. Accepts either a JSON array or a comma-separated list.
# 2. Intersects with the operator allowlist SCRIBE_JIRA_LABELS (default: "fs:scribe:meeting-notes").
# 3. Allows single colons and slashes, but rejects double colons and whitespace.
# 4. Caps at 10 labels and deduplicates while preserving order.
_scribe_jira_filter_labels() {
  local labels
  labels=$(scribe_filter_labels "$1" "${2:-}")
  jq -cn \
    --argjson labels "${labels}" \
    --arg allowlist "${SCRIBE_JIRA_LABELS:-fs:scribe:meeting-notes}" '
    def valid_label:
      test("^[A-Za-z0-9._:/-]{1,64}$") and (contains("::") | not);
    def parse_allowlist:
      $allowlist | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(valid_label)) |
      map(if . == "meeting-notes" or . == "fs:scribe:meeting-notes"
          then ["meeting-notes", "fs:scribe:meeting-notes"] else [.] end) | add // [];
    (parse_allowlist) as $allowed |
    [$labels[]
      | select(valid_label)
      | select(. as $item | $allowed | index($item))
    ] | reduce .[] as $item ([]; if index($item) then . else . + [$item] end) | .[0:10]
  '
}

# Add labels to an existing Jira issue via the REST API. Labels can be
# passed as a JSON array or a comma-separated list. Labels are filtered
# through _scribe_jira_filter_labels (allowlist, format, count cap).
_scribe_jira_add_labels() {
  local key="$1" labels="$2"
  local labels_json ops
  labels_json=$(_scribe_jira_filter_labels "${labels}" "${3:-}")
  if [[ "$(printf '%s' "${labels_json}" | jq 'length')" -eq 0 ]]; then
    return 0
  fi
  ops=$(printf '%s' "${labels_json}" | jq '{update:{labels:[.[] | {add:.}]}}')
  _scribe_jira_api_with_status PUT "/issue/${key}" --data "${ops}" > /dev/null
}

# Shared jq predicate for decoded labels that can be presented to the model
# and accepted on write. Reject rather than normalize controls, line separators,
# and suspicious Unicode (including zero-width, bidi, and tag characters).
_SCRIBE_ACTIVITY_LABEL_FILTER='
  def safe_activity_label:
    strings | select(length <= 128 and test("\\S")) |
    select(all(explode[];
      . >= 32 and (. < 127 or . > 159) and
      (. < 8203 or . > 8207) and (. < 8232 or . > 8238) and
      (. < 8294 or . > 8297) and . != 65279 and (. < 917504 or . > 917631)));
'

# Resolve an exact label against current project/type metadata. Never use a
# disabled or ambiguous option.
tracker_activity_option_id() {
  local result="$1" index="$2"
  jq -er --slurpfile result "${result}" --argjson index "${index}" "${_SCRIBE_ACTIVITY_LABEL_FILTER}"'
    ($result[0].new_issues[$index].activity_type | safe_activity_label) as $want |
    [.[] | select(.value == $want and .disabled != true)] |
    select(length == 1) | .[0].id | strings | select(test("\\A[0-9]+\\z"))
  ' <<< "${SCRIBE_JIRA_ACTIVITY_OPTIONS}"
}

# Pass only exact, uniquely resolvable labels into the sandbox. If the active
# list is too large, withhold it rather than advertise a misleading subset.
tracker_activity_labels() {
  jq -c "${_SCRIBE_ACTIVITY_LABEL_FILTER}"'
    map(select(.disabled != true)) |
    if length > 100 then [] else
      map(select(.value | safe_activity_label)) | group_by(.value) |
      map(select(length == 1) | .[0] |
        select(.id | strings | test("\\A[0-9]+\\z")) | .value)
    end
  ' <<< "${SCRIBE_JIRA_ACTIVITY_OPTIONS}"
}

# Retry only these idempotent field assignments, never creates or label adds.
# Keep response bodies and curl diagnostics out of logs (they may echo content).
tracker_put_fields() {
  local key="$1" payload="$2" attempt status rc
  [[ "${key}" =~ ^${SCRIBE_JIRA_PROJECT}-[0-9]+$ ]] || return 1
  for attempt in 1 2 3; do
    rc=0
    status=$(jira_auth_curl "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
      --silent --connect-timeout 10 --max-time 30 \
      --header 'Content-Type: application/json' --request PUT \
      --output /dev/null --write-out '%{http_code}' \
      --data-binary @- "${SCRIBE_JIRA_API_BASE}/rest/api/3/issue/${key}" \
      <<< "${payload}" 2>/dev/null) || rc=$?
    if [[ "${rc}" == 0 ]]; then
      case "${status}" in
        2[0-9][0-9]) return 0 ;;
        408|429|500|502|503|504) ;;
        *) return 1 ;;
      esac
    else
      case "${rc}" in
        5|6|7|18|28|52|55|56) ;;
        *) return 1 ;;
      esac
    fi
    [[ "${attempt}" != 3 ]] || return 1
    sleep "${attempt}"
  done
}

# Read back the ADF produced by Fullsend's Markdown converter. Remove only
# the appended fallback heading and its single blockquote, leaving the rest
# of the description in its original ADF rather than converting it again.
tracker_description_without_fallback() {
  # Jira and jq diagnostics may echo description content; callers warn without it.
  _scribe_jira_api GET "/issue/$1?fields=description" 2>/dev/null | jq -ec '
    .fields.description | select(.type == "doc" and (.content | length) > 2) |
    select(.content[-2] | .type == "heading" and .attrs.level == 2 and
      ([.content[].text] | join("") == "Acceptance criteria")) |
    select(.content[-1].type == "blockquote") | .content |= .[:-2]
  ' 2>/dev/null
}

# Jira Cloud v3 textarea fields require ADF rather than the v2 string.
tracker_acceptance_value() {
  jq -Rsc '
    def paragraph: {type: "paragraph", content: (if length > 0 then [{type: "text", text: .}] else [] end)};
    gsub("\\r\\n?"; "\n") | split("\n") |
    reduce .[] as $line ([];
      if $line | test("^- +\\S") then
        ($line | sub("^- +"; "") | sub("^\\[ \\] +"; "☐ ") | sub("^\\[[xX]\\] +"; "☑ ") |
          {type: "listItem", content: [paragraph]}) as $item |
        if .[-1].type == "bulletList" then .[-1].content += [$item]
        else . + [{type: "bulletList", content: [$item]}] end
      else . + [$line | paragraph] end
    ) | {type: "doc", version: 1, content: .}'
}

# Fetch every item of a paginated createmeta endpoint (startAt paging) and
# print them as one JSON array. Fails if a page cannot be read or the page
# cap is hit before the last page, so callers never validate on partial data.
_scribe_jira_createmeta_all() {
  local endpoint="$1" option_field="${2:-}" start=0 page resp count total last
  local items_file
  items_file=$(mktemp)
  printf '[]' > "${items_file}"
  for ((page = 1; page <= SCRIBE_JIRA_MAX_PAGES; page++)); do
    resp=$(_scribe_jira_api GET "${endpoint}?maxResults=200&startAt=${start}") || { rm -f "${items_file}"; return 1; }
    count=$(printf '%s' "${resp}" | jq -r '(.issueTypes // .values // .fields // []) | length') || { rm -f "${items_file}"; return 1; }
    # Merge page items via stdin/file to avoid --argjson argument-size limits
    # on projects with large allowedValues lists. Keep options only for the
    # configured Activity Type field.
    if printf '%s' "${resp}" | jq -c --arg field "${option_field}" '
      (.issueTypes // .values // .fields // []) |
      map(if $field != "" and (.fieldId // .key) == $field then . else del(.allowedValues) end)' \
      | jq -sc '.[0] + .[1]' "${items_file}" - > "${items_file}.tmp" \
      && mv "${items_file}.tmp" "${items_file}"; then
      :
    else
      rm -f "${items_file}" "${items_file}.tmp"
      return 1
    fi
    total=$(printf '%s' "${resp}" | jq -r '.total // empty')
    # Distinguish absent isLast from explicit false: jq's `// empty`
    # converts false to empty, so use has() to detect absence.
    last=$(printf '%s' "${resp}" | jq -r 'if has("isLast") then (.isLast | tostring) else "absent" end')
    start=$((start + count))
    # Without a total or isLast marker the response is a single page.
    if [[ "${count}" -eq 0 || "${last}" == "true" ]] \
      || [[ -z "${total}" && "${last}" == "absent" ]] \
      || [[ -n "${total}" && "${start}" -ge "${total}" ]]; then
      cat "${items_file}"
      rm -f "${items_file}"
      return 0
    fi
  done
  rm -f "${items_file}"
  echo "ERROR: Jira create metadata exceeds ${SCRIBE_JIRA_MAX_PAGES} pages" >&2
  return 1
}

# Discover the configured project/type's create fields for both scripts.
_scribe_jira_create_fields() {
  local types type_id
  types=$(_scribe_jira_createmeta_all "/issue/createmeta/${SCRIBE_JIRA_PROJECT}/issuetypes") || {
    echo "ERROR: cannot read create metadata for Jira project ${SCRIBE_JIRA_PROJECT} (missing project or no create permission)" >&2
    return 1
  }
  type_id=$(printf '%s' "${types}" | jq -r --arg name "${SCRIBE_JIRA_ISSUE_TYPE}" \
    '[.[] | select(.name == $name)][0].id // empty')
  if [[ ! "${type_id}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: issue type '$(_gha_sanitize "${SCRIBE_JIRA_ISSUE_TYPE}")' is not available in Jira project ${SCRIBE_JIRA_PROJECT}" >&2
    return 1
  fi
  _scribe_jira_createmeta_all "/issue/createmeta/${SCRIBE_JIRA_PROJECT}/issuetypes/${type_id}" "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" || {
    echo "ERROR: cannot read create fields for issue type '$(_gha_sanitize "${SCRIBE_JIRA_ISSUE_TYPE}")' in Jira project ${SCRIBE_JIRA_PROJECT}" >&2
    return 1
  }
}

# Read create metadata from stdin and cache the configured single-select field.
tracker_load_activity_options() {
  local field_meta
  if [[ ! "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" =~ ^customfield_[0-9]+$ ]]; then
    echo "ERROR: Scribe Jira custom fields must use customfield_NNNNN IDs" >&2
    return 1
  fi
  field_meta=$(jq -c --arg field "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" \
    '[.[] | select((.fieldId // .key) == $field)][0] // empty') || return 1
  if [[ -z "${field_meta}" ]]; then
    echo "ERROR: Jira Activity Type field ${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD} is not on the create screen; check the field ID and screen configuration" >&2
    return 1
  fi
  if ! jq -e '.schema.type == "option" and ((.schema.custom // "") | endswith(":cascadingselect") | not)' \
      <<< "${field_meta}" >/dev/null; then
    echo "ERROR: Jira Activity Type field ${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD} must be single-select" >&2
    return 1
  fi
  SCRIBE_JIRA_ACTIVITY_OPTIONS=$(jq -c '[.allowedValues | arrays | .[] | objects]' <<< "${field_meta}") || return 1
  if ! jq -e "${_SCRIBE_ACTIVITY_LABEL_FILTER}"'
    any(.[]; .disabled != true and (.value | [safe_activity_label] | length > 0)
      and (.id | strings | test("\\A[0-9]+\\z")))
  ' <<< "${SCRIBE_JIRA_ACTIVITY_OPTIONS}" >/dev/null; then
    echo "ERROR: Jira Activity Type field ${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD} has no enabled options with usable IDs in create metadata" >&2
    return 1
  fi
}

tracker_discover_activity_labels() {
  local meta
  meta=$(_scribe_jira_create_fields) || return 1
  tracker_load_activity_options <<< "${meta}" || return 1
  tracker_activity_labels
}

# Fail before creation if project/type metadata requires fields Scribe cannot
# supply. Recheck Activity Type independently of the sandbox's input metadata.
tracker_validate_create() {
  local meta missing field_meta field
  for field in "${SCRIBE_JIRA_ACCEPTANCE_FIELD}" "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}"; do
    if [[ -n "${field}" && ! "${field}" =~ ^customfield_[0-9]+$ ]]; then
      echo "ERROR: Scribe Jira custom fields must use customfield_NNNNN IDs" >&2
      return 1
    fi
  done
  if [[ -n "${SCRIBE_JIRA_ACCEPTANCE_FIELD}" && "${SCRIBE_JIRA_ACCEPTANCE_FIELD}" == "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" ]]; then
    echo "ERROR: Acceptance Criteria and Activity Type must use different Jira custom fields" >&2
    return 1
  fi
  # The config-backed Jira create command was introduced in fullsend#9078.
  if ! fullsend issues create --help >/dev/null 2>&1; then
    echo "ERROR: 'fullsend issues create' is not available — upgrade fullsend to a version that includes the config-backed Jira commands (fullsend#9078)" >&2
    return 1
  fi
  meta=$(_scribe_jira_create_fields) || return 1
  if [[ -n "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" ]]; then
    tracker_load_activity_options <<< "${meta}" || return 1
  fi
  if [[ -n "${SCRIBE_JIRA_ACCEPTANCE_FIELD}" ]]; then
    field_meta=$(jq -c --arg field "${SCRIBE_JIRA_ACCEPTANCE_FIELD}" \
      '[.[] | select((.fieldId // .key) == $field)][0] // empty' <<< "${meta}")
    if [[ -z "${field_meta}" ]]; then
      # An edit-only textarea can be valid even if absent from create metadata.
      echo "WARNING: Jira Acceptance Criteria field ${SCRIBE_JIRA_ACCEPTANCE_FIELD} is not on the create screen; verify the field ID and that it is an editable textarea" >&2
    elif ! jq -e '(.schema.custom // "") | endswith(":textarea")' <<< "${field_meta}" >/dev/null; then
      echo "ERROR: Jira Acceptance Criteria field ${SCRIBE_JIRA_ACCEPTANCE_FIELD} must be a textarea" >&2
      return 1
    fi
  fi
  missing=$(printf '%s' "${meta}" | jq -r '
    [.[]
      | select(.required == true and (.hasDefaultValue // false) == false)
      | select((.fieldId // .key) as $f | ["project","issuetype","summary","description"] | index($f) | not)
      | (.fieldId // .key)] | join(", ")')
  if [[ -n "${missing}" ]]; then
    echo "ERROR: Jira project ${SCRIBE_JIRA_PROJECT} requires fields scribe does not set: $(_gha_sanitize "${missing}")" >&2
    return 1
  fi
  # tracker_create_issue sends description and labels; Jira rejects the create
  # when a field is not on the create screen. Description carries the issue
  # content, so fail clearly; labels are optional, so omit them instead.
  if ! printf '%s' "${meta}" | jq -e 'any(.[]; (.fieldId // .key) == "description")' >/dev/null; then
    echo "ERROR: issue type '$(_gha_sanitize "${SCRIBE_JIRA_ISSUE_TYPE}")' in Jira project ${SCRIBE_JIRA_PROJECT} has no Description field on its create screen" >&2
    return 1
  fi
  SCRIBE_JIRA_LABELS_AVAILABLE=true
  if ! printf '%s' "${meta}" | jq -e 'any(.[]; (.fieldId // .key) == "labels")' >/dev/null; then
    SCRIBE_JIRA_LABELS_AVAILABLE=false
    echo "WARNING: issue type '$(_gha_sanitize "${SCRIBE_JIRA_ISSUE_TYPE}")' in Jira project ${SCRIBE_JIRA_PROJECT} has no Labels field on its create screen; labels will be omitted" >&2
  fi
}

# Rerun protection: print the browse URL of an issue in the configured
# project whose summary exactly matches the title (any status). Paginates
# all matches of the fuzzy JQL summary search before comparing exactly.
# Returns 1 when the lookup cannot prove absence (API failure, no searchable
# terms, or results truncated by the page cap with no exact match) so callers
# refuse to create blindly.
tracker_find_existing_issue() {
  local title="$1" raw_file jql terms match rc=0
  # JQL text search reserves most punctuation; search on the letter/digit
  # terms only (Unicode-aware) and compare the full title exactly below.
  terms=$(printf '%s' "${title}" | jq -Rr '[scan("[\\p{L}\\p{N}]+")] | join(" ")') || return 1
  if [[ -z "${terms}" ]]; then
    echo "ERROR: Jira duplicate check has no searchable terms in the issue title" >&2
    return 1
  fi
  raw_file=$(mktemp)
  jql="project = $(_scribe_jql_quote "${SCRIBE_JIRA_PROJECT}") AND summary ~ $(_scribe_jql_quote "$(_scribe_jql_quote "${terms}")")"
  _scribe_jira_search_paginated "${jql}" '["summary"]' "${raw_file}" || rc=$?
  if [[ ${rc} -ne 0 && ${rc} -ne 2 ]]; then
    rm -f "${raw_file}"
    return 1
  fi
  if ! match=$(jq -rs --arg t "${title}" '[.[][] | select(.fields.summary == $t) | .key][0] // empty' "${raw_file}"); then
    rm -f "${raw_file}"
    echo "ERROR: Jira duplicate check could not parse search results" >&2
    return 1
  fi
  rm -f "${raw_file}"
  if [[ -n "${match}" ]]; then
    echo "${JIRA_BASE_URL}/browse/${match}"
  elif [[ ${rc} -eq 2 ]]; then
    echo "ERROR: Jira duplicate check was truncated by the page cap; cannot rule out an existing issue" >&2
    return 1
  fi
}

# Create an issue in SCRIBE_JIRA_PROJECT. Body is read from stdin. Labels
# can be a JSON array or a comma-separated list; they are filtered against
# SCRIBE_JIRA_LABELS and validated before adding. Returns Jira create details
# (canonical browse URL, validated key, and whether REST targets that issue).
#
# Delegates the actual POST to `fullsend issues create --tracker jira`,
# which handles Markdown-to-ADF conversion and the Jira REST call.
# Labels are added separately via the REST API because the CLI does not
# support a --labels flag.
tracker_create_issue() {
  local _repo="$1" title="$2" labels="$3"
  local body response key url
  body=$(cat)
  if [[ -z "${FULLSEND_DIR:-}" ]]; then
    echo "ERROR: tracker_create_issue: FULLSEND_DIR is not set; the fullsend CLI needs it for the tracker.jira settings" >&2
    return 1
  fi
  response=$(printf '%s' "${body}" | jira_auth_fullsend fullsend "${JIRA_TOKEN:-}" "${JIRA_USER_EMAIL:-}" \
    issues create \
    --tracker jira \
    --fullsend-dir "${FULLSEND_DIR}" \
    --project "${SCRIBE_JIRA_PROJECT}" \
    --type "${SCRIBE_JIRA_ISSUE_TYPE}" \
    --title "${title}" \
    --body -) || {
    echo "ERROR: tracker_create_issue: fullsend issues create failed in project ${SCRIBE_JIRA_PROJECT}" >&2
    return 1
  }
  key=$(printf '%s' "${response}" | jq -r '.key // empty' 2>/dev/null)
  url=$(printf '%s' "${response}" | jq -r '.url // empty' 2>/dev/null)
  if [[ -z "${key}" ]] || [[ ! "${key}" =~ ^${SCRIBE_JIRA_PROJECT}-[0-9]+$ ]]; then
    echo "ERROR: tracker_create_issue: fullsend issues create returned no valid issue key" >&2
    return 1
  fi
  # tracker_validate_create sets SCRIBE_JIRA_LABELS_AVAILABLE=false when the
  # create screen has no Labels field; sending it would fail every create.
  # Note: SCRIBE_JIRA_LABELS_AVAILABLE is validated against createmeta (create
  # screen). The label PUT uses the edit screen, which usually agrees with the
  # create screen for the Labels field but is not separately validated. If the
  # edit screen differs, the PUT will fail and the issue is created without
  # labels — surfaced in the step summary and Slack output below.
  local label_failed=false rest_site="${SCRIBE_JIRA_API_BASE}" same_site=false
  # Only opt-in field edits require site verification. A synthesized browse
  # URL is useful for reporting but does not prove where the CLI created it.
  if [[ -n "${SCRIBE_JIRA_ACCEPTANCE_FIELD}${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" && "${url}" == "${JIRA_BASE_URL}/browse/${key}" ]]; then
    if [[ "${rest_site}" != "${JIRA_BASE_URL}" ]]; then
      # A gateway URL identifies a cloud ID, not the browse host. Verify its
      # tenant and suppress diagnostics that might echo raw Jira responses.
      rest_site=$(_scribe_jira_api GET /serverInfo 2>/dev/null | jq -er '.baseUrl | strings | sub("/+$"; "")' 2>/dev/null) || rest_site=""
    fi
    if [[ "${rest_site}" == "${JIRA_BASE_URL}" ]]; then
      same_site=true
    fi
  fi
  if [[ "${SCRIBE_JIRA_LABELS_AVAILABLE:-true}" == "true" ]] && [[ -n "${labels}" || -n "${4:-}" ]]; then
    if ! _scribe_jira_add_labels "${key}" "${labels}" "${4:-}"; then
      echo "WARNING: tracker_create_issue: failed to add labels to ${key} (issue created without labels)" >&2
      label_failed=true
    fi
  fi
  jq -cn --arg url "${url:-${JIRA_BASE_URL}/browse/${key}}" --arg key "${key}" \
    --argjson same_site "${same_site}" '{url: $url, key: $key, same_site: $same_site}'
  # Return 2 to signal "created successfully but labels failed" so the
  # caller (post-scribe) can surface the failure in the run summary.
  [[ "${label_failed}" == "true" ]] && return 2
  return 0
}

forge_issue_url_base() {
  echo "${JIRA_BASE_URL}/browse"
}

# Normalize and filter labels for Jira against allowlist, format, and cap.
# Returns comma-separated string for display and logging.
forge_normalize_labels() {
  _scribe_jira_filter_labels "$1" "${2:-}" | jq -r 'join(",")'
}
# END bundled: lib/jira-scribe-ops.lib.sh
    ;;
  *)
    echo "ERROR: invalid FULLSEND_TRACKER: '$(_gha_sanitize "${FULLSEND_TRACKER}")' — must be 'jira' or match FULLSEND_FORGE" >&2
    exit 1
    ;;
esac
# END bundled: lib/scribe-ops.lib.sh

# Jira writes go through the fullsend CLI, which reads tracker.jira from
# FULLSEND_DIR's config.yaml. Fail here, before the agent runs, rather than
# in post-scribe.sh after the agent has already produced its result.
if [[ "${FULLSEND_TRACKER}" == "jira" && -z "${FULLSEND_DIR:-}" ]]; then
  echo "ERROR: FULLSEND_DIR must be set when FULLSEND_TRACKER=jira (the fullsend CLI reads tracker.jira from its config.yaml)" >&2
  exit 1
fi

# ::add-mask:: is GHA-only; on other runners the echo would print the token.
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  if [[ -n "${GH_TOKEN:-}" ]]; then
    echo "::add-mask::${GH_TOKEN}"
  fi
  if [[ -n "${GITLAB_TOKEN:-}" ]]; then
    echo "::add-mask::${GITLAB_TOKEN}"
  fi
  # With FULLSEND_JIRA_CLIENT_ID and FULLSEND_JIRA_CLIENT_SECRET there is no
  # token to mask here: jira-auth.lib.sh masks the access token it mints, the
  # client secret is never printed, and a missing JIRA_API_URL has already
  # failed the load of jira-scribe-ops.lib.sh.
  if [[ -n "${JIRA_TOKEN:-}" ]]; then
    # Sanitize workflow-command delimiters before interpolating into ::add-mask::
    # so a crafted token cannot inject additional workflow commands.
    printf '::add-mask::%s\n' "$(printf '%s' "${JIRA_TOKEN}" | tr -d '\n\r')"
  fi
fi

WORK_DIR="${RUNNER_TEMP:-/tmp}/scribe-workspace"
NOTES_DIR="${WORK_DIR}/notes"
BACKLOG_FILE="${WORK_DIR}/backlog.json"
META_FILE="${WORK_DIR}/scribe-meta.json"
# Meeting-document titles (issue #706) are kept in a separate, runner-only file
# that is NOT mounted into the sandbox (unlike META_FILE, which the agent reads),
# so untrusted Drive titles never enter the agent's context. post-scribe reads
# this file for notifications.
TITLES_FILE="${WORK_DIR}/scribe-titles.json"

mkdir -p "${NOTES_DIR}"

# Clear files left by a previous run before this run can fail. This script exits
# non-zero on an auth/search/export failure *before* writing META_FILE, so on a
# reused workspace a stale docs_downloaded: 0 could otherwise be read by
# post-scribe as a confirmed empty search for this run (issue #1618); a stale
# titles file would likewise show the previous run's meeting names.
rm -f "${META_FILE}" "${TITLES_FILE}"

ACTIVITY_TYPES='[]'
if [[ "${FULLSEND_TRACKER}" == "jira" && -n "${SCRIBE_JIRA_ACTIVITY_TYPE_FIELD}" ]]; then
  ACTIVITY_TYPES=$(tracker_discover_activity_labels) || exit 1
fi

LOOKBACK="${SCRIBE_LOOKBACK_HOURS:-3}"
# RFC3339 with Z suffix — matches the Go code's time.RFC3339 format
CUTOFF_DATE=$(date -u -d "${LOOKBACK} hours ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null \
  || date -u -v-"${LOOKBACK}"H +"%Y-%m-%dT%H:%M:%SZ")

echo "Scribe pre-script: searching Drive for docs matching '${SCRIBE_SEARCH_QUERY}' since ${CUTOFF_DATE}"

# ============================================================
# Repo context — issues, PRs, and doc index
# ============================================================

CLOSED_ISSUES_FILE="${WORK_DIR}/closed-issues.json"
OPEN_PRS_FILE="${WORK_DIR}/open-prs.json"
REPO_DOCS_FILE="${WORK_DIR}/repo-docs-index.json"

# Open issues with bodies (truncated to 500 chars to keep context lean).
# forge_fetch_open_issues_raw paginates all open items. On GitHub the
# response includes PRs (filtered out below); on GitLab it does not.
echo "Fetching open issues from ${SCRIBE_REPO}..."
RAW_PAGINATED_FILE="${WORK_DIR}/raw-paginated-issues.json"
PAGINATION_RC=0
forge_fetch_open_issues_raw "${SCRIBE_REPO}" "${RAW_PAGINATED_FILE}" || PAGINATION_RC=$?
if [[ ${PAGINATION_RC} -ne 0 && ${PAGINATION_RC} -ne 2 ]]; then
  echo "ERROR: failed to fetch open issues from ${SCRIBE_REPO}" >&2
  exit 1
fi

# Count total items from paginated response before filtering.
# Used later for truncation detection.
PAGINATED_TOTAL=$(forge_count_paginated_total "${RAW_PAGINATED_FILE}")

# Filter out PRs (GitHub only; no-op on GitLab), extract fields, truncate bodies
forge_filter_issues_to_backlog "${RAW_PAGINATED_FILE}" "${BACKLOG_FILE}"
rm -f "${RAW_PAGINATED_FILE}"
ISSUE_COUNT=$(jq 'length' "${BACKLOG_FILE}")
echo "Fetched ${ISSUE_COUNT} open issues for backlog context (${PAGINATED_TOTAL} total items including PRs)."

# Recently closed issues (last 50) — helps avoid duplicates and enables
# "this was resolved in #N" references
echo "Fetching recently closed issues..."
forge_list_closed_issues "${SCRIBE_REPO}" "${CLOSED_ISSUES_FILE}" 50
CLOSED_COUNT=$(jq 'length' "${CLOSED_ISSUES_FILE}")
echo "Fetched ${CLOSED_COUNT} recently closed issues."

# Open PRs/MRs — gives awareness of in-flight work so the agent can link
# meeting topics about "the caching PR" to actual PR/MR numbers.
# Uses CONTENTS_TOKEN (coder app) on GitHub; falls back to primary token.
READ_TOKEN="${CONTENTS_TOKEN:-${GH_TOKEN:-${GITLAB_TOKEN:-}}}"
echo "Fetching open pull requests..."
forge_list_open_prs "${SCRIBE_REPO}" "${OPEN_PRS_FILE}" 100 "${READ_TOKEN}"
PR_COUNT=$(jq 'length' "${OPEN_PRS_FILE}")
echo "Fetched ${PR_COUNT} open pull requests."

# Fetch authoritative open-issues count for truncation detection.
# On GitHub, open_issues_count includes PRs — we compare against
# PAGINATED_TOTAL (issues + PRs). On GitLab, it's issues-only and
# PAGINATED_TOTAL is also issues-only, so the comparison holds.
#
# Note: REPO_OPEN_COUNT is fetched in a separate API call after pagination
# completes. Issues or PRs created/closed between the two calls can cause
# small discrepancies. A tolerance of 5 items absorbs typical churn and
# prevents false-positive backlog_truncated=true from API timing.
REPO_OPEN_COUNT=$(forge_get_issue_count "${SCRIBE_REPO}")
TRUNCATION_TOLERANCE=5
if [[ "${PAGINATION_RC}" -eq 2 || "${SCRIBE_BACKLOG_PAGE_CAPPED:-false}" == "true" ]]; then
  BACKLOG_TRUNCATED=true
  OBSERVED_PR_COUNT=$((PAGINATED_TOTAL - ISSUE_COUNT))
  if [[ -n "${REPO_OPEN_COUNT}" ]]; then
    OPEN_ISSUE_TOTAL=$((REPO_OPEN_COUNT - OBSERVED_PR_COUNT))
    [[ "${OPEN_ISSUE_TOTAL}" -lt 0 ]] && OPEN_ISSUE_TOTAL="${ISSUE_COUNT}"
  else
    OPEN_ISSUE_TOTAL="${ISSUE_COUNT}"
  fi
elif [[ -n "${REPO_OPEN_COUNT}" ]]; then
  SHORTFALL=$((REPO_OPEN_COUNT - PAGINATED_TOTAL))
  [[ "${SHORTFALL}" -gt "${TRUNCATION_TOLERANCE}" ]] && BACKLOG_TRUNCATED=true || BACKLOG_TRUNCATED=false
  # Derive issue-only total: subtract observed PR count from API total
  OBSERVED_PR_COUNT=$((PAGINATED_TOTAL - ISSUE_COUNT))
  OPEN_ISSUE_TOTAL=$((REPO_OPEN_COUNT - OBSERVED_PR_COUNT))
  [[ "${OPEN_ISSUE_TOTAL}" -lt 0 ]] && OPEN_ISSUE_TOTAL="${ISSUE_COUNT}"
else
  # API call failed; fall back to fetched count
  OPEN_ISSUE_TOTAL="${ISSUE_COUNT}"
  BACKLOG_TRUNCATED=false
fi

# Repo doc index — ADRs, problem docs, guides. One API call using the
# tree endpoint so the agent can reference docs by path.
echo "Fetching repo doc index..."
forge_get_repo_tree "${SCRIBE_REPO}" "${READ_TOKEN}" "${REPO_DOCS_FILE}"
DOC_PATH_COUNT=$(jq 'length' "${REPO_DOCS_FILE}")
echo "Indexed ${DOC_PATH_COUNT} doc paths from repo tree."

# --- Obtain Drive-scoped access token ---
# The Drive API is a Workspace API that requires its own OAuth scope
# (drive.readonly). The default cloud-platform scope from gcloud doesn't
# cover it. Mint a Drive-scoped token from the SA key using a signed JWT,
# matching what the Go code does with google.CredentialsFromJSON.
# SCRIBE_DRIVE_CREDENTIALS points to the SA key that has been invited to the
# Google Calendar meeting (separate from the Vertex AI SA).
SA_KEY_FILE="${SCRIBE_DRIVE_CREDENTIALS:-${GOOGLE_APPLICATION_CREDENTIALS:-}}"
if [[ -z "${SA_KEY_FILE}" || ! -f "${SA_KEY_FILE}" ]]; then
  echo "ERROR: neither SCRIBE_DRIVE_CREDENTIALS nor GOOGLE_APPLICATION_CREDENTIALS is set or file missing"
  exit 1
fi

SA_EMAIL=$(jq -r '.client_email' "${SA_KEY_FILE}" | tr -d '\n')
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "::add-mask::${SA_EMAIL}"
fi
NOW=$(date +%s)
EXP=$((NOW + 3600))

JWT_HEADER=$(printf '{"alg":"RS256","typ":"JWT"}' | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')
JWT_CLAIMS=$(printf '{"iss":"%s","scope":"https://www.googleapis.com/auth/drive.readonly","aud":"https://oauth2.googleapis.com/token","exp":%d,"iat":%d}' \
  "${SA_EMAIL}" "${EXP}" "${NOW}" | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')
JWT_SIGNATURE=$(printf '%s.%s' "${JWT_HEADER}" "${JWT_CLAIMS}" \
  | openssl dgst -sha256 -sign <(jq -r '.private_key' "${SA_KEY_FILE}") \
  | openssl base64 -e -A | tr '+/' '-_' | tr -d '=')

JWT_ASSERTION="${JWT_HEADER}.${JWT_CLAIMS}.${JWT_SIGNATURE}"
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "::add-mask::${JWT_ASSERTION}"
fi

set +e
TOKEN_RESPONSE=$(printf 'grant_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Agrant-type%%3Ajwt-bearer&assertion=%s' "${JWT_ASSERTION}" \
  | curl -fsSL -X POST https://oauth2.googleapis.com/token \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-binary @- 2>/dev/null)
TOKEN_CURL_RC=$?
set -e

unset JWT_ASSERTION JWT_HEADER JWT_CLAIMS JWT_SIGNATURE

ACCESS_TOKEN=$(printf '%s' "${TOKEN_RESPONSE}" | jq -r '.access_token // empty')
if [[ ${TOKEN_CURL_RC} -ne 0 ]] || [[ -z "${ACCESS_TOKEN}" ]]; then
  echo "ERROR: could not obtain Drive-scoped access token"
  TOKEN_ERROR=$(printf '%s' "${TOKEN_RESPONSE}" | jq -r '.error // .error_description // "unknown error"' 2>/dev/null || echo "non-JSON response")
  echo "Token error: ${TOKEN_ERROR}"
  unset TOKEN_RESPONSE
  exit 1
fi
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "::add-mask::${ACCESS_TOKEN}"
fi
unset TOKEN_RESPONSE
echo "Obtained Drive-scoped access token"

# --- Search Google Drive for meeting notes ---
ESCAPED_QUERY=$(printf '%s' "${SCRIBE_SEARCH_QUERY}" | sed "s/'/\\\\'/g")
QUERY="name contains '${ESCAPED_QUERY}' and mimeType = 'application/vnd.google-apps.document' and trashed = false and createdTime > '${CUTOFF_DATE}'"

if [[ -n "${SCRIBE_NAME_FILTER:-}" ]]; then
  ESCAPED_FILTER=$(printf '%s' "${SCRIBE_NAME_FILTER}" | sed "s/'/\\\\'/g")
  QUERY="${QUERY} and name contains '${ESCAPED_FILTER}'"
fi

echo "Drive query: ${QUERY}"
ENCODED_QUERY=$(printf '%s' "${QUERY}" | jq -sRr @uri)
DRIVE_URL="https://www.googleapis.com/drive/v3/files?q=${ENCODED_QUERY}&fields=files(id,name,createdTime,modifiedTime,webViewLink)&orderBy=createdTime+desc&pageSize=20&supportsAllDrives=true&includeItemsFromAllDrives=true"

# Do NOT use -f here — we want to see error responses from the API
DRIVE_HTTP_CODE=$(curl -sS -o "${WORK_DIR}/drive-response.json" -w '%{http_code}' \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  "${DRIVE_URL}")

echo "Drive API HTTP status: ${DRIVE_HTTP_CODE}"

if [[ "${DRIVE_HTTP_CODE}" != "200" ]]; then
  echo "ERROR: Drive API returned non-200 status"
  echo "Response body:"
  cat "${WORK_DIR}/drive-response.json"
  exit 1
fi

DOC_COUNT=$(jq '.files | length' "${WORK_DIR}/drive-response.json")
echo "Found ${DOC_COUNT} matching document(s)"

if [[ "${DOC_COUNT}" -gt 0 ]]; then
  # Drive names are untrusted input (issue #706). Raw `jq -r` would print them to
  # the Actions log verbatim — leaking PII that post-scribe redacts from the same
  # run's notification, letting a newline in a name forge log lines, and letting
  # a name starting with "::" inject a GHA workflow command (this line has only
  # whitespace before the name). Route each name through strip_unsafe_chars +
  # redact_sensitive_title, then _gha_sanitize (encodes `%`/`::` — readability
  # matters less in the job log than in the notification, so unlike the Slack/
  # step-summary sanitizers this one is applied here). Read NUL-delimited so a
  # newline stays one record; strip embedded NULs from each field in jq first —
  # jq would otherwise emit a literal NUL byte for a `\u0000` in a Drive name,
  # shifting the delimiter and letting an attacker-controlled name's tail land
  # unredacted in ${_ctime} (which is only stripped, not redacted).
  while IFS= read -r -d '' _name && IFS= read -r -d '' _ctime; do
    _name=$(_gha_sanitize "$(redact_sensitive_title "$(strip_unsafe_chars "${_name}")")")
    _ctime=$(_gha_sanitize "$(strip_unsafe_chars "${_ctime}")")
    echo "  ${_name} (created: ${_ctime})"
  done < <(jq -j '.files[] | ((.name // "") | gsub("\u0000"; "")) + "\u0000" + ((.createdTime // "") | gsub("\u0000"; "")) + "\u0000"' "${WORK_DIR}/drive-response.json")
fi

if [[ "${DOC_COUNT}" -eq 0 ]]; then
  echo "No documents found — agent will produce empty result."
  rm -f "${WORK_DIR}/drive-response.json"
  unset ACCESS_TOKEN SA_EMAIL
  # Pack empty notes directory — host_files only supports single files
  tar -czf "${WORK_DIR}/notes.tar.gz" -C "${WORK_DIR}" notes
  jq -n \
    --arg cutoff "${CUTOFF_DATE}" \
    --arg repo "${SCRIBE_REPO}" \
    --argjson doc_count 0 \
    --argjson issue_count "${ISSUE_COUNT}" \
    --argjson open_total "${OPEN_ISSUE_TOTAL}" \
    --argjson truncated "${BACKLOG_TRUNCATED}" \
    --argjson closed_count "${CLOSED_COUNT}" \
    --argjson pr_count "${PR_COUNT}" \
    --argjson doc_path_count "${DOC_PATH_COUNT}" \
    --arg tracker "${FULLSEND_TRACKER}" \
    --argjson activity_types "${ACTIVITY_TYPES}" \
    '{cutoff_date: $cutoff, notes_url: "", repo: $repo, tracker: $tracker, activity_types: $activity_types, docs_downloaded: $doc_count, backlog_issues: $issue_count, open_issue_total: $open_total, backlog_truncated: $truncated, closed_issues: $closed_count, open_prs: $pr_count, repo_docs: $doc_path_count}' \
    > "${META_FILE}"
  echo '{"doc_names": []}' > "${TITLES_FILE}"
  echo "Workspace: ${WORK_DIR}"
  exit 0
fi

MAX_DOC_BYTES=$((2 * 1024 * 1024))  # 2 MiB cap per document

export_doc_with_retry() {
  local doc_id="$1" attempt max_attempts=3
  for attempt in 1 2 3; do
    local http_code body_file="${WORK_DIR}/doc-export-tmp"
    http_code=$(curl -sS -o "${body_file}" -w '%{http_code}' \
      -H "Authorization: Bearer ${ACCESS_TOKEN}" \
      "https://www.googleapis.com/drive/v3/files/${doc_id}/export?mimeType=text/plain" \
      2>/dev/null || echo "000")

    if [[ "${http_code}" == "200" ]]; then
      local file_size
      file_size=$(wc -c < "${body_file}")
      if [[ "${file_size}" -gt "${MAX_DOC_BYTES}" ]]; then
        echo "  WARNING: doc ${doc_id} exceeds ${MAX_DOC_BYTES} byte limit (${file_size}), skipping"
        rm -f "${body_file}"
        return 1
      fi
      cat "${body_file}"
      rm -f "${body_file}"
      return 0
    fi

    rm -f "${body_file}"
    if [[ "${http_code}" =~ ^5 ]] && [[ "${attempt}" -lt "${max_attempts}" ]]; then
      local wait=$((1 << (attempt - 1)))
      echo "  WARNING: Drive export returned ${http_code}, retrying in ${wait}s (attempt ${attempt}/${max_attempts})"
      sleep "${wait}"
      continue
    fi

    echo "  WARNING: Drive export failed with HTTP ${http_code} after ${attempt} attempt(s)"
    return 1
  done
  return 1
}

DOC_INDEX=0
DOCS_FAILED=0
DOC_NAMES=()
while read -r doc; do
  DOC_ID=$(echo "${doc}" | jq -r '.id')
  DOC_NAME=$(echo "${doc}" | jq -r '.name')
  DOC_URL=$(echo "${doc}" | jq -r '.webViewLink')

  # DOC_NAME is untrusted; sanitize/redact/_gha_sanitize for the log only (the
  # raw value is still needed below for download and for scribe-titles.json).
  # This line has a non-whitespace prefix so a `::` is less exposed than the
  # listing above, but _gha_sanitize is applied for the same defense-in-depth.
  echo "  Downloading: $(_gha_sanitize "$(redact_sensitive_title "$(strip_unsafe_chars "${DOC_NAME}")")")"

  set +e
  RAW_TEXT=$(export_doc_with_retry "${DOC_ID}")
  EXPORT_RC=$?
  set -e
  if [[ ${EXPORT_RC} -ne 0 ]] || [[ -z "${RAW_TEXT}" ]]; then
    echo "  WARNING: could not export doc ${DOC_ID}, skipping"
    DOCS_FAILED=$((DOCS_FAILED + 1))
    continue
  fi

  # --- Suspicious Unicode removal (prompt injection defense) ---
  # Strip tag characters (U+E0000–E007F), zero-width chars, BOM, bidi overrides
  CLEAN_UNICODE=$(printf '%s' "${RAW_TEXT}" \
    | perl -CS -pe 's/[\x{E0000}-\x{E007F}\x{200B}\x{200C}\x{200D}\x{FEFF}\x{202A}-\x{202E}\x{2066}-\x{2069}]//g')

  # --- Structural scrubbing (Gemini meeting notes format) ---
  # Gemini notes have: Summary (safe, uses "the team"/"participants"),
  # Next steps (has [Person Name] attributions), and Details (near-verbatim
  # transcript with extensive per-person attributions). The Details section
  # is the primary leakage risk — it's essentially a private transcript
  # with statements attributed to named individuals.
  #
  # Strategy: keep Summary + Next steps (with names stripped), drop Details
  # and everything after it (transcript, timestamps, editor boilerplate).
  #
  # Name scrubbing is format-specific: bracketed Gemini attributions like
  # [John Smith] are replaced, and bullet lines like "- Jane Doe: action"
  # in Next steps are anonymized. Other unbracketed names in prose rely on
  # the agent prompt and public_safe gate for defense-in-depth.
  STRUCTURAL_SCRUB=$(printf '%s' "${CLEAN_UNICODE}" \
    | tr -d '\r' \
    | sed -E '/^Invited /d' \
    | sed -E '/^Attendees:?/d' \
    | sed -E '/^Participants:?$/d' \
    | sed -E 's/^(Organizer|Host|Co-host):?.*/[meeting role line removed]/g' \
    | sed -n '/^Details/,$!p' \
    | sed -E 's/\[[A-Z][a-zA-Z .,-]+\]/[attendee]/g' \
    | sed -E 's/^([[:space:]]*[-*][[:space:]]*)[A-Z][a-zA-Z]+ [A-Z][a-zA-Z .-]+:/\1[attendee]:/g')

  # --- PII pattern scrubbing ---
  # scrub_note_pii lives in scribe-ops.lib.sh (sourced above), alongside
  # redact_sensitive_title, so the two pattern lists stay next to each other
  # and are independently testable.
  SCRUBBED=$(scrub_note_pii "${STRUCTURAL_SCRUB}")

  echo "${SCRUBBED}" > "${NOTES_DIR}/doc-${DOC_INDEX}.txt"
  echo "${DOC_URL}" > "${NOTES_DIR}/doc-${DOC_INDEX}.url"

  # Record the title of each successfully-processed doc for the run's
  # notifications (issue #706). This is untrusted Drive input; it is stored as a
  # jq-escaped JSON string here and sanitized again before display in post-scribe.
  DOC_NAMES+=("${DOC_NAME}")

  DOC_INDEX=$((DOC_INDEX + 1))
done < <(jq -c '.files[]' "${WORK_DIR}/drive-response.json")

if [[ "${DOCS_FAILED}" -gt 0 ]]; then
  echo "WARNING: ${DOCS_FAILED} doc(s) failed to export (continued with remaining)"
fi

NOTES_URL=""
if [[ -f "${NOTES_DIR}/doc-0.url" ]]; then
  NOTES_URL=$(cat "${NOTES_DIR}/doc-0.url")
fi

# Serialize the processed meeting-document titles (issue #706) as a JSON string
# array, written to the runner-only TITLES_FILE (NOT the sandbox-mounted
# META_FILE, so untrusted titles never enter the agent context). Feed the titles
# through stdin (NUL-delimited), not as jq `--args` positionals: jq reads a
# positional beginning with `-` (e.g. a doc titled "-Weekly" or "-h") as an
# option and aborts. jq -Rs JSON-escapes every character; the trailing NUL yields
# an empty final element that is filtered out. The ${arr[@]+...} form keeps
# `printf` safe under `set -u` when the array is empty.
DOC_NAMES_JSON=$(printf '%s\0' ${DOC_NAMES[@]+"${DOC_NAMES[@]}"} \
  | jq -Rs 'split("\u0000") | map(select(length > 0))')
jq -n --argjson doc_names "${DOC_NAMES_JSON}" '{doc_names: $doc_names}' > "${TITLES_FILE}"

jq -n \
  --arg cutoff "${CUTOFF_DATE}" \
  --arg notes_url "${NOTES_URL}" \
  --arg repo "${SCRIBE_REPO}" \
  --argjson doc_count "${DOC_COUNT}" \
  --argjson issue_count "${ISSUE_COUNT}" \
  --argjson open_total "${OPEN_ISSUE_TOTAL}" \
  --argjson truncated "${BACKLOG_TRUNCATED}" \
  --argjson closed_count "${CLOSED_COUNT}" \
  --argjson pr_count "${PR_COUNT}" \
  --argjson doc_path_count "${DOC_PATH_COUNT}" \
  --arg tracker "${FULLSEND_TRACKER}" \
  --argjson activity_types "${ACTIVITY_TYPES}" \
  '{
    cutoff_date: $cutoff,
    notes_url: $notes_url,
    repo: $repo,
    tracker: $tracker,
    activity_types: $activity_types,
    docs_downloaded: $doc_count,
    backlog_issues: $issue_count,
    open_issue_total: $open_total,
    backlog_truncated: $truncated,
    closed_issues: $closed_count,
    open_prs: $pr_count,
    repo_docs: $doc_path_count
  }' > "${META_FILE}"

# Pack notes directory into a tarball — fullsend host_files only supports
# single files, not directories (UploadFile vs UploadDir).
tar -czf "${WORK_DIR}/notes.tar.gz" -C "${WORK_DIR}" notes

# Cleanup: remove Drive API response (contains doc IDs and metadata)
rm -f "${WORK_DIR}/drive-response.json" "${WORK_DIR}/doc-export-tmp"
unset ACCESS_TOKEN SA_EMAIL

echo "Pre-scribe complete. ${DOC_COUNT} docs scraped, ${ISSUE_COUNT} issues + ${CLOSED_COUNT} closed + ${PR_COUNT} PRs + ${DOC_PATH_COUNT} doc paths."
echo "Workspace: ${WORK_DIR}"
