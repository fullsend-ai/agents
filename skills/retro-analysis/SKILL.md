---
name: retro-analysis
description: >
  Use when performing a retrospective on an agent workflow. Teaches how to
  trace workflow runs, explore context with subagents, and write structured
  improvement proposals.
---

# Retro Analysis

## Tracing the workflow graph

Given the originating PR or issue, reconstruct what agents ran and in what order. Use the forge-specific retro-analysis skill for CLI recipes (GitHub or GitLab).

### Setup

```bash
ORG="${REPO_FULL_NAME%%/*}"
DISPATCH_REPO="${ORG}/.fullsend"
```

### From an issue

1. Find triage dispatches triggered by commands or label responses.
2. Find the corresponding agent runs in the dispatch repo.
3. Find Code dispatches after `fs:code:ready` or legacy `ready-to-code`.

### From a PR

1. The PR branch follows `agent/{issue}-{slug}`. Extract the issue number to trace the full history.
2. Find review dispatches.
3. Find fix dispatches (if review requested changes).

### Correlating dispatch-repo runs to source-repo PRs

Dispatch-repo run logs contain an `event_payload` JSON line with fields
that map each run directly to its source-repo PR and commit — no
timestamp heuristics or branch-name matching required.

Key fields in `event_payload`:

- `pull_request.head.sha` — the source-repo commit the run executed against
- `pull_request.number` — the source-repo PR number
- `pull_request.base.ref` — the target branch of the PR

```bash
# Extract event_payload from a dispatch-repo run log
gh run view <RUN_ID> --repo "$DISPATCH_REPO" --log 2>&1 \
  | grep -o 'event_payload.*'
```

Use this as the primary method for run-to-PR/commit correlation.

## Exploration strategy

You have a large amount of context to cover. Use subagents to avoid overflowing your main context window.

### Discovering the agents repo

Agent definitions, skills, harness configs, and scripts are resolved at
runtime from a separate repo — not from `fullsend-ai/fullsend`. The
workflow run log identifies this repo. Extract it during exploration
using your forge-specific skill's CLI recipes.

Look for log lines matching these patterns:
- `Fetching agent <name> from <owner>/<repo>@<ref>`
- `Agent <name> resolved from <owner>/<repo>@<ref>`

Store the discovered repo (e.g., `fullsend-ai/agents`) for use in
proposal localization. If the log does not contain these lines, note
the discovery failure in your summary and target agent-layer proposals
to `fullsend-ai/fullsend` only if you have independent evidence the
change belongs there. Otherwise, target the source repo
(`$REPO_FULL_NAME`) and note in the proposal that the agents repo
could not be discovered.

### Dispatch subagents for each investigation thread

- **Workflow tracer:** "Find all agent workflow runs related to issue/PR #N. List each run with its stage, status, conclusion, and timestamp."
- **Trace reader:** "Download and read the reasoning trace for run <RUN_ID>. Summarize what decisions the agent made and why."
- **Comment analyzer:** "Read all comments on PR #N. Categorize them: agent review comments, human review comments, CI results, human interventions."
- **Pattern searcher:** "Search the last 10 retro agent issues in <REPO>. List any recurring themes or prior proposals related to <TOPIC>."
- **Harness inspector:** "Read the harness config at harness/<AGENT>.yaml and the agent definition at agents/<AGENT>.md in the agents repo. Summarize the agent's configuration and constraints."

### Keep your main context for synthesis

After subagents return their findings, use your main context to:
1. Reconstruct the timeline
2. Identify where things could have gone better
3. Form hypotheses about root causes
4. Decide what changes to propose and where

## Test flakiness

A test likely flakes when it fails then passes on the same commit without
a relevant code change, with a timeout, connection error, race or ordering
failure. Propose resilience fixes in this order:

1. For a real dependency (network, service, subprocess or database), add
   retry with exponential backoff in the production path.
2. For a fixture-only problem (service startup, background-process race or
   port collision), fix the fixture/setup with a backoff/retry helper.

Do not increase retry budgets, add CI reruns/redispatch, or wrap assertions
in retries: these hide the cause. If flakiness versus a real bug is uncertain,
state that and propose investigation before either fix.

## Before proposing: check for existing issues

Use `retro-in-flight` for the shared, bounded preflight covering issues,
PRs/MRs and architectural work. The issue searches below remain mandatory;
reuse cached results across findings only when the executed queries cover
them. Reserve request budget for both passes. If a required search cannot
finish, record the gap and keep that finding in the summary rather than
inventing a receipt. Search only reachable, explicitly identified layer
repos; do not guess a cross-forge mirror when a layer is unavailable.

**This step is mandatory and leaves a receipt.** Record each proposal's search
in `related_issues`. With a missing receipt or fewer than two distinct search
phrases, post-retro skips filing and folds the finding into the summary.

Dispatch a subagent to run your forge-specific skill's search commands, **two passes with different keys**:

1. **Fix-keyed** — keywords from the proposed change, in the proposal's `target_repo`.
2. **Root-cause-keyed** — independent subsystem/failure-mechanism terms.
   Search platform (`fullsend-ai/fullsend`), discovered agents and source
   repositories: a symptom workaround and its root fix may live in different
   layers. Name these repos explicitly, never an org/group-wide search that
   reaches private or unrelated repos. Use the forge skill's query.

The subagent returns each candidate's **repo, number, title, state and body**
(or its substantive problem/change excerpt). Titles alone miss differently
worded duplicates; the repo disambiguates cross-repo issue numbers.

**Evaluation criteria** (apply these yourself, not the subagent):

- Compare the **same root problem, even with different symptoms or wording**.
  Unread or truncated context is not proof of coverage.
- Skip a proposal covered by an open issue's same/substantially overlapping
  change; reference the issue and new evidence in `summary` instead.
- **Closed issues — keyed on close reason, not a flat window:**
  - *duplicate* (any age): follow the canonical chain within the shared budget,
    preferring GitHub `Issue.duplicateOf` (GraphQL) or GitLab
    `_links.closed_as_duplicate_of`. If absent, inspect the candidate's own
    body/comments for "duplicate of #X", not reverse-reference search.
    Fetch canonicals directly, recording their repos; skip if one is open.
  - *not planned*: skip if closed within 30 days — a maintainer already rejected it.
  - *completed with a merged fix*: if the symptom **recurred after the merge**, keep the proposal as a regression referencing the old issue and fix PR; otherwise skip.
  - *completed without a real fix*: keep the proposal, reference the old issue.
- **Include the proposal** only if no existing issue covers it, or it meaningfully refines an existing one.

**Record the receipt.** Include executed phrases and considered candidates.
Use a bare integer for an issue in `target_repo`; otherwise use
`owner/repo#N`, because a bare number links to the wrong repository.

**Do not file "evidence for" issues.** Put corroborating evidence in `summary`,
which is posted on the origin. For every skipped finding, cite the existing
issue and the specific new evidence in one concise sentence. Prioritize the
most impactful evidence within the summary's schema limit.

## Localization guidance

Route proposals to their owning layer:

1. **Platform tooling** (fullsend CLI, reusable workflows, sandbox) →
   target `fullsend-ai/fullsend`.
2. **Agent definitions, skills, harness configs, scripts** → target the
   agents repo discovered from the run log, not the platform repo.
3. **Repo-specific** fixes (test commands, linter config) → target the
   source repo (`$REPO_FULL_NAME`).

### Recognizing intentional repo-local customizations

Local script forks, custom tooling and non-default configurations are
intentional owner decisions; divergence from the scaffold is not a bug.
Only propose upstreaming a capability when multiple independent repos need
it. A genuine bug/regression in a customized workflow remains a valid
source-repo finding. Keep repo-specific details out of platform proposals.

<!-- TODO(#833): Remove this restriction once per-repo customization is
     stable. Depends on: #195, #179, #419, PR #792, PR #799. -->

**Avoid targeting `*/.fullsend` repos.** Their customization model is still
undefined and issues are hard to discover. Use the three layers above.
Only target `.fullsend` for genuinely org-level configuration with no
alternative; justify that exception explicitly in `proposed_change`.

## Output format

Write a single JSON file to `$FULLSEND_OUTPUT_DIR/agent-result.json` with this structure:

```json
{
  "summary": "Markdown summary for the originating PR/issue comment.",
  "proposals": [
    {
      "target_repo": "owner/repo-name",
      "title": "Concise proposal title",
      "what_happened": "Timeline with links...",
      "what_could_go_better": "Assessment with uncertainty...",
      "proposed_change": "Specific change description...",
      "validation_criteria": "How to verify the improvement...",
      "related_issues": {
        "searched": ["fix keywords...", "subsystem or root-cause keywords..."],
        "found": [1234, "owner/other-repo#56"],
        "note": "One line per candidate: why it does not cover this proposal, or how this proposal refines it."
      }
    }
  ]
}
```

**Schema is strict.** Alongside the required `summary` and `proposals`, the
top-level object allows optional `suppressed_findings` and `in_flight_check`
(see `retro-in-flight`). Proposals allow the seven fields shown above plus
optional `orthogonal_rationale`; `related_issues` also allows optional
`related_in_flight`, an array of governing PR/MR or document URL strings.
The original output remains valid without these additions. The harness
validates against `$FULLSEND_OUTPUT_SCHEMA` with `"additionalProperties": false`
at the top and proposal levels. Do not add fields like `timeline`, `metadata`,
`workflow_quality`, or `originating_url`.

After writing the file, validate it before exiting:

```bash
fullsend-check-output "$FULLSEND_OUTPUT_DIR/agent-result.json"
```

If validation fails, read the error output, fix the JSON file, and
re-run the check. If it still fails after 3 attempts, write the best
JSON you have and exit.

### Writing good proposals

- **what_happened:** Tell the story chronologically. Link to specific workflow runs, log lines, PR comments, and review verdicts. Use markdown links.
- **what_could_go_better:** Be honest about your uncertainty. If you are confident, say so and why. If you are speculating, say that too. Explain your reasoning.
- **proposed_change:** Name the specific file, config, skill, or prompt that should change. Describe what the change looks like. Be specific enough for an implementer to act on it.
- **validation_criteria:** Define measurable or observable outcomes. Include a timeframe or sample size. For example: "The next 5 code agent runs on this repo should not trigger the same review comment about missing error handling."
- **related_issues:** The dedup receipt — search phrases run (fix-keyed and root-cause-keyed) and candidates considered (`found`: a bare integer for a `target_repo` issue, or `owner/repo#N` for a cross-repo one). `found` may be empty; `searched` may not. See "Before proposing" above.

### When to propose nothing

If the workflow went well and you cannot identify meaningful improvements, write a summary saying so and return an empty proposals array. A retro that finds nothing wrong is a valid outcome.

## Constraints

The agent definition (`agents/retro.md`) is the authoritative list of prohibitions. This skill does not restate them.
