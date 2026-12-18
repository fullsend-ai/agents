---
name: pr-risk-assessment
description: >-
  Use when computing a composite PR risk score from metadata, git history,
  and linked issue signals. Three-tier scoring model; all banding,
  compositing, and score-to-level mapping is delegated to the bundled
  risk-score.sh script. Outputs JSON risk object with score (1-5),
  level (low/moderate/elevated/high/critical), tier signals, and rationale.
---

# PR Risk Assessment Scoring Model

This skill defines the composite risk scoring model for pull requests.
It combines metadata signals (Tier 1), git history analysis (Tier 2),
and linked issue context (Tier 3) into a single 1-5 risk score with a
categorical level.

## Scoring Model

The composite risk score combines three tiers:

- **Tier 1 (Metadata):** deterministic signals from the PR's file list and
  author, collected on the runner host by the review pre-script and copied
  into the sandbox as `/sandbox/workspace/risk-tier1-signals.env` by an
  optional `host_files` entry (absent elsewhere: see Procedure step 1)
- **Tier 2 (Git History):** churn analysis, author diversity, fix/revert
  patterns, collected in the sandbox
- **Tier 3 (Linked Issue):** issue scope, labels, acceptance criteria,
  collected in the sandbox

All scoring arithmetic — signal banding, tier composites, reweighting
when a tier is unavailable, rounding, and the score-to-level mapping —
is implemented by this skill's `scripts/risk-score.sh` and pinned by its
test suite (`scripts/risk-score-test.sh` in the agents repo). The
procedure below assembles the script's input files and composes the
final object around its verbatim output.

Observable script behavior when tiers are missing or unknown:

- A tier whose input file is omitted is unavailable; the script
  reweights the remaining tiers to compensate.
- `UNKNOWN` signal values are valid input; the script skips them when
  averaging and never defaults them to another value.
- When every tier is unavailable — a tier1 file that is entirely
  `UNKNOWN`, with no tier2 or tier3 file — the script returns its
  unknown baseline: score 3, level `elevated`.

## Tier 2: Git History Signals

Run these git log commands in a
`while IFS= read -r f; do ...; done < "${PR_FILES_FILE}"` loop
(`< "${SAMPLE_FILE}.paths"` when step 2 sampled), never typing a name, and aggregate the per-file results into
the measurements written to the tier2 input file. Each row's canonical
dimension identifier is in parentheses — use it as the `DIMENSION=`
key.

| Dimension | Command | Per-file value |
|-----------|---------|----------------|
| **Churn hotspot** (`recent_commit_frequency_30d`) | `git log --since="30 days ago" --oneline -- "$f"` | Number of commits (output lines) |
| **Multi-author contention** (`distinct_authors_90d`) | `git log --since="90 days ago" --format="%ae" -- "$f" \| sort -u \| wc -l` | Number of distinct author emails (the output) |
| **Recent regression history** (`fix_revert_commits_90d`) | `git log --since="90 days ago" --oneline --grep="fix\|revert" --regexp-ignore-case -- "$f"` | Number of fix/revert commits (output lines) |
| **Code age/stability** (`code_age_days`) | `git log -1 --format="%ci" -- "$f"` | Whole days from that commit date to now |
| **Change coupling** (`change_coupling_count`) | See the command below | Number of coupled files this PR leaves out (the command's output) |
| **Revert frequency** (`revert_frequency`) | `git log --all --oneline --grep="revert.*$f" --regexp-ignore-case` | Number of matching revert commits (output lines) |
| **Commit message sentiment** (`sentiment_commits_90d`) | `git log --since="90 days ago" --oneline -- "$f" \| grep -iE "workaround\|hack\|temporary\|todo\|fixme"` | Number of matching commits (output lines) |

**Change coupling:** the number of files in at least 3 of `"$f"`'s
commits from the last 90 days, excluding `"$f"` and `PR_FILES_FILE`:

```bash
git log --since="90 days ago" --format="%H" -- "$f" \
  | xargs -I{} git show --name-only --format="" {} \
  | sort | uniq -c \
  | awk -v self="$f" '{ n = $1; sub(/^ *[0-9]+ /, ""); if (n >= 3 && $0 != self) print }' \
  | grep -vxF -f "${PR_FILES_FILE}" \
  | wc -l
```

**Unrounded averages:** for each dimension, average the per-file values
and write the **unrounded** average into the tier2 input file. The
script rounds it half-up to the nearest integer and then applies the
band, so do not round it yourself. A fractional average such as 5.5 is
written as `recent_commit_frequency_30d=5.5` and bands as 6.

**Shallow repository detection:** before running git log commands,
check `git rev-parse --is-shallow-repository`. If the repo is shallow,
Tier 2 signals are unreliable — omit the tier2 input file entirely (the
script reweights the remaining tiers) and apply the skip-vs-degraded
rules below.

- **Skipped** (`REVIEW_GIT_FETCH_DEPTH != 0`): the clone was never
  deepened. Tier 2 is skipped without setting `degraded`.
- **Degraded** (`REVIEW_GIT_FETCH_DEPTH=0` but repo is still shallow):
  deepening was attempted and failed. Set `degraded` to describe the
  failure (e.g. `"tier2-deepen-failed"`).

The pre-review script deepens the clone when `REVIEW_GIT_FETCH_DEPTH=0`
is set but unset in the sandbox — the post-script enforces `degraded`.

**New files:** if a file does not exist in git history (e.g., newly
added), skip it for Tier 2 analysis. If no changed file exists in git
history, write a tier2 file containing only `ALL_FILES_NEW=true` — the
script applies its all-new-files baseline for the tier.

## Tier 3: Linked Issue Signals

If the PR description or metadata links to an issue, evaluate these
dimensions and assign each a 1-5 sub-score. Tier 3 sub-scores are agent
judgment — `risk-score.sh` applies no bands and only averages the
sub-scores provided. If no issue is linked, omit the tier3 input file;
the script reweights the remaining tiers. Each row's canonical
dimension identifier is in parentheses — use it as the `DIMENSION=`
key.

| Dimension | Evaluation Criteria | Scoring Guidance (1-5) |
|-----------|---------------------|------------------------|
| **Complexity vs scope mismatch** (`issue_scope_vs_pr_size`) | Compare issue description scope to PR file/line count | Scope matches size = 1, slightly larger = 2, moderate mismatch = 3, significant mismatch = 4, PR much larger than issue scope = 5 |
| **Issue label context** (`issue_labels`) | Check for risk-relevant labels (e.g., `breaking-change`, `security`, `needs-discussion`) | No risk labels = 1, 1 advisory label = 2, 1 warning label = 3, 2+ warning labels or 1 critical label = 5 |
| **Acceptance criteria coverage** (`acceptance_criteria_coverage`) | Does the PR address all acceptance criteria in the issue? | All criteria met = 1, most met = 2, some met = 3, few met = 4, none met or no criteria = 5 |
| **Discussion history** (`unresolved_discussions`) | Count of unresolved threads in the linked issue | 0 = 1, 1-2 = 2, 3-5 = 3, 6-10 = 4, >10 = 5 |
| **Issue age and staleness** (`issue_age_staleness`) | Time since issue opened vs last activity. Compute: days_open = (now - created_at), days_stale = (now - last_activity). | Recent active (open <7d, stale <2d) = 1, moderate (open 7-30d, stale 2-7d) = 2, aging (open 31-90d, stale 8-30d) = 3, old (open 91-180d, stale 31-90d) = 4, stale (open >180d or stale >90d) = 5 |
| **Rollback safety** (`rollback_safety`) | Check the PR diff for feature flags, env-var gates, or config toggles that allow the change to be disabled without a code change. Environment variables that guard new behavior (e.g., `FEATURE_X_ENABLED`) count as feature flags — check the diff and any referenced config files for these. Also consider whether the change is additive-only (new files/endpoints) vs modifying existing behavior. | Feature flag, default disabled (opt-in) = 1, feature flag, default enabled (opt-out) = 2, additive-only change, no flag but easily revertible = 3, modifies existing behavior, no flag = 4, irreversible change (schema migration, data format, breaking API) = 5 |

**Graceful degradation:** if issue context is unavailable or partial,
score only the available dimensions and write only those lines. If no
dimensions can be scored, omit the tier3 file entirely.

## Output Format

The sub-agent must return a JSON object with this schema:

```json
{
  "score": 3,
  "level": "elevated",
  "tier1_signals": [
    {"dimension": "FILES_CHANGED", "value": "12"},
    {"dimension": "LINES_CHANGED", "value": "450"},
    {"dimension": "BLAST_RADIUS", "value": "medium"}
  ],
  "tier2_signals": [
    {"dimension": "recent_commit_frequency_30d", "value": "8.5"},
    {"dimension": "distinct_authors_90d", "value": "3.2"}
  ],
  "tier3_signals": [
    {"dimension": "issue_scope_vs_pr_size", "value": "2"},
    {"dimension": "issue_labels", "value": "1"}
  ],
  "rationale": "Moderate file count and churn, auth module with high recent activity, issue scope aligns with PR size."
}
```

**Required fields:**
- `score` (integer 1-5)
- `level` (string: "low", "moderate", "elevated", "high", "critical")
- `rationale` (string: one-sentence summary of why this score was assigned)

**Optional fields:**
- `tier1_signals` (array of {dimension, value} objects)
- `tier2_signals` (array of {dimension, value} objects)
- `tier3_signals` (array of {dimension, value} objects)
- `degraded` (string: reason for degraded assessment, e.g. "tier1-only", when a tier that was attempted could not produce valid results; does not apply when a tier is intentionally skipped, such as Tier 3 when no issue is linked)

The signal arrays enable graceful degradation: if a tier cannot be
fully evaluated, return partial signals or omit the array entirely.

**Output constraint:** Return raw JSON only — do not wrap in markdown
code fences (`` ```json ... ``` ``). The orchestrator parses the
response directly.

## Procedure

The `risk-score.sh` invocations use Claude's config directory. On Pi,
replace `CLAUDE_CONFIG_DIR` with `PI_CODING_AGENT_DIR`; on Codex, with
`CODEX_HOME` — in every invocation below.

1. **Find the Tier 1 signals file:** use
   `/sandbox/workspace/risk-tier1-signals.env` as `TIER1_FILE` if it is
   non-empty and holds at least one signal that is not `UNKNOWN`. If
   the file is missing, empty, or its signals are all `UNKNOWN`
   (`risk-score.sh` rejects a missing or empty file), Tier 1
   collection failed: write an all-`UNKNOWN` one and set `degraded` to
   `"tier1-input-missing"`:
   ```bash
   TIER1_FILE="$(mktemp /tmp/risk-tier1.XXXXXX.input)"
   printf '%s=UNKNOWN\n' FILES_CHANGED LINES_CHANGED BLAST_RADIUS PROTECTED_PATH_COUNT SECURITY_SENSITIVE_COUNT CI_WORKFLOW_CHANGED DEPENDENCY_FILES_CHANGED TEST_FILE_RATIO AUTHOR_IS_BOT AUTHOR_IS_FIRST_TIME > "${TIER1_FILE}"
   ```
   Create the other tier input files with per-run-unique `mktemp`
   paths, never fixed predictable paths:
   ```bash
   TIER2_FILE="$(mktemp /tmp/risk-tier2.XXXXXX.input)"
   TIER3_FILE="$(mktemp /tmp/risk-tier3.XXXXXX.input)"
   SAMPLE_FILE="$(mktemp /tmp/risk-score-sample.XXXXXX.input)"
   PR_FILES_FILE="$(mktemp /tmp/risk-pr-files.XXXXXX.input)"
   bash "${CLAUDE_CONFIG_DIR}/skills/pr-risk-assessment/scripts/risk-files.sh" "${SAMPLE_FILE}" "${PR_FILES_FILE}"
   ```
   Create the tier2, tier3, and sample files only when their tier's
   input will be produced. Pass the
   tier1 file to `risk-score.sh` unmodified, including any `UNKNOWN`
   values — they are valid input and the script skips them when
   averaging.

2. **Select the Tier 2 file set when the PR exceeds the per-file cap:**
   for PRs with more than 20 changed files, run the sampler on step 1's
   `path=lines_changed` file:
   ```bash
   bash "${CLAUDE_CONFIG_DIR}/skills/pr-risk-assessment/scripts/risk-score.sh" --sample "${SAMPLE_FILE}" > "${SAMPLE_FILE}.paths"
   ```
   It prints at most 20 paths, sorted by lines changed descending with
   ties broken by path ascending; run the Tier 2 commands on those
   files. At or below the cap, analyze every changed file.

3. **Measure Tier 2 dimensions and write the tier2 file:** run the
   Tier 2 table's git log commands on the selected files; for each
   dimension, average the per-file results and write the **unrounded**
   average (e.g. `recent_commit_frequency_30d=8.5`) — the script rounds
   it half-up before banding. Skip files absent from git
   history; if no changed file exists in git history, write a tier2
   file containing only `ALL_FILES_NEW=true`. If the repository is
   shallow, omit the tier2 file entirely (see the skip-vs-degraded
   rules in the Tier 2 section).

4. **Assign Tier 3 sub-scores and write the tier3 file (if issue
   linked):** evaluate each Tier 3 dimension per the criteria table and
   write the assigned 1-5 sub-scores, one `DIMENSION=value` line each
   (e.g. `issue_labels=3`). If issue context is partial, write only the
   dimensions you can score. If no issue is linked, omit the tier3
   file.

5. **Invoke score mode:**
   ```bash
   bash "${CLAUDE_CONFIG_DIR}/skills/pr-risk-assessment/scripts/risk-score.sh" \
     --tier1 "${TIER1_FILE}" --tier2 "${TIER2_FILE}" --tier3 "${TIER3_FILE}"
   ```
   Omit the flag for any tier whose file you did not produce. Pass
   `--docs-only` when the changed-file list contains no source files
   (docs/config-only PR) so `TEST_FILE_RATIO=0.00` scores neutrally.
   The script prints one compact JSON object — `score`, `level`, and
   signal arrays echoing the input lines verbatim — and exits 0. On
   invalid input it exits non-zero with a stderr diagnostic and no
   stdout: fix the named input problem and re-run.

6. **Compose the final object around the verbatim output:** use the
   script's `score`, `level`, and signal arrays exactly as emitted —
   never recompute, adjust, or round them differently — and add your
   one-sentence `rationale` plus, when applicable, `degraded`. Set
   `degraded` only when a tier was attempted but could not produce
   valid results (e.g. the Tier 1 signals file was missing or all
   `UNKNOWN`, or Tier 2 deepening failed); never when a tier
   is intentionally skipped (e.g. Tier 3 with no linked issue). If the
   invocation itself fails for environmental reasons — the script file
   is missing or unreadable, the runtime config variable
   (`CLAUDE_CONFIG_DIR`, `PI_CODING_AGENT_DIR`, or `CODEX_HOME`) is
   unset, or `jq` is unavailable — set `degraded` (or omit
   `risk_assessment` entirely); never fabricate or hand-compute a
   score. #1672 tracks the runtime-neutral fix.

7. **Write the rationale:** one sentence summarizing the key factors
   (file count, churn, labels, protected paths, rollback safety) that
   drove the score.

8. **Verify score-rationale coherence:** re-read the rationale and
   cross-check it against the script's output:
   - Identify the risk characteristics described in the rationale
     (e.g., "docs-only," "no protected paths," "bot author") and check
     them against the emitted signal arrays — characteristics the
     script scores low should not coexist with an elevated score
     unless the rationale cites the signal responsible.
   - If the rationale describes characteristics the emitted signals do
     not support, either re-check the inputs passed to `risk-score.sh`
     (a mis-passed value changes the score) or revise the rationale to
     explain the specific signal that elevates or lowers the score.
     Never adjust the script's score to match the rationale.
   - Example violation: the rationale says "Documentation-only PR by a
     bot with no protected paths, no security-sensitive files, no
     dependency changes" but the score is 2 while every emitted tier
     signal is low-risk. Re-check the inputs, or revise the rationale
     to cite a specific Tier 2/3 signal (e.g. "high churn in the last
     30 days") that justifies the elevation.

   Anchoring examples (tier composites and documented outcomes;
   `scripts/risk-score-test.sh` pins these as golden cases):

   | Scenario | Tier 1 | Tier 2 | Tier 3 | Score | Level |
   |----------|--------|--------|--------|-------|-------|
   | Typo fix in README, 1 file, 2 lines, no issue | 1.1 | 1.0 | — | 1 | low |
   | Security fix in crypto module, 2 files, 60 lines, protected paths, urgent issue with unresolved threads | 2.6 | 4.5 | 4.5 | 4 | high |

9. **Return JSON:** construct the JSON object per the schema above and
   return it as raw JSON (no markdown fences).
