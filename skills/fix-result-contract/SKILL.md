---
name: fix-result-contract
description: >-
  Use when writing or validating the fix agent's agent-result.json
  output. Canonical owner of the JSON handoff contract: schema
  requirements, the fullsend-check-output validation loop, partial-work
  behavior, failure handling, optional pr_title/pr_body proposals, and
  validation-retry semantics including field carry-forward. Invoked from
  the fix-review skill's step 9 (Produce structured output) and
  referenced by agents/fix.md and fix-history-rewrite.
---

# Fix Result Contract

The fix agent's only channel back to the post-script is
`$FULLSEND_OUTPUT_DIR/agent-result.json`. This skill is the single
canonical owner of that contract: what the file must contain, how it is
validated, what to do when validation fails, and how fields survive a
validation retry. Every other fix-agent skill that touches structured
output points here instead of restating the rules.

## Produce structured output

**MANDATORY.** Write `$FULLSEND_OUTPUT_DIR/agent-result.json`:

```json
{
  "pr_number": 42,
  "trigger_source": "bot",
  "iteration": 1,
  "actions": [
    {"type": "fix", "finding": "Missing input validation", "finding_id": "f_3fa94c2e17b05d68", "disposition": "fixed", "path": "src/input.sh", "description": "Reject empty input before processing"},
    {"type": "disagree", "finding": "Rename the public command", "path": "src/cli.sh", "reason": "The existing name is part of the documented public interface"}
  ],
  "decision_points": [{"description": "Preserve the public command name", "alternatives": ["Rename the command", "Keep the documented name"], "rationale": "Renaming would break existing callers"}],
  "summary": "Addressed both review findings",
  "strategy_change": null,
  "tests_passed": true,
  "files_changed": ["src/input.sh"],
  "ci_inspections": [
    {"job": "lint", "status": "success", "classification": "passing", "diagnosis": "Lint passed."},
    {"job": "unit-tests", "status": "failure", "classification": "pr-related", "diagnosis": "Failing test matches this diff.", "remediation": "Fixed the test."}
  ]
}
```

**Schema** (`schemas/fix-result.schema.json`): `additionalProperties: false`.
Use only schema-defined fields — e.g. optional `rebased_onto_target`,
`merged_target`, `conflict_update`, and `history_rewritten` (see
"Validation retry behavior" below and the `fix-history-rewrite` skill)
and `ci_inspections` (`fix-ci-inspection` skill; each entry requires
`job` and `classification`, with `status`/`diagnosis`/`remediation`
optional — see the forge-specific `fix-review` skill for the recipes
that gather these). `trigger_source` is `"bot"`/`"human"`. Action types:
`fix` (needs `type`, `finding`, `description`) or `disagree` (needs
`type`, `finding`, `reason`). Required top-level fields: `pr_number`,
`trigger_source`, `actions` (≥1), `summary`, `tests_passed`,
`files_changed`.

An action on a review finding that has an id also carries `finding_id`
(the exact `f_...` id) and `disposition`: `fixed` (type `fix`),
`declined` (type `disagree`), or `needs_human` (either type). A finding
has an id when its review thread carries a stamp or when it is listed in
`/sandbox/workspace/review-findings.json`, thread or not. The two fields
always appear together, and each id gets one action. Omit both for
standalone human instructions and CI fixes. The post-script posts the
action's `description` (fixed) or `reason` (declined) as a reply in the
finding's thread, so write it for that reader. A finding without an
inline thread has no reply thread: its outcome appears in the PR summary
only. See the `finding-ids` skill.

## Write prose fields as Markdown

Prose fields are GitHub/GitLab-flavored Markdown, posted unescaped.
Backtick tag names, identifiers, paths and shell snippets (`` `<h2>` ``);
escape a literal `<` meant as text (`\<`). Close every code fence, HTML
comment and HTML element you open — an unclosed one hides the rest of the
comment, including the Next steps footer. `summary` may use block-level Markdown. The comment's other prose fields are
spliced into a line the post-script builds:

```
{i}. **{finding}** (`{path}`) [`{finding_id}`, {disposition}]: {description|reason}
{i}. **{job}** ({classification}, `{status}`): {diagnosis} {remediation}
> **Strategy change:** {strategy_change}
- {description} (alternatives: {alternatives, ", "-joined}; rationale: {rationale})
```

The last line is a bullet in a collapsed `<details>` list of decision
points. So write **inline Markdown only**: one paragraph on one line,
with nothing that starts a new block (heading, fence, list marker,
blockquote, table, thematic break, four-space indent or HTML block). Do
not indent to fit the slot; the post-script owns the prefix and its
width varies.

Write each field for its slot: `diagnosis` and `remediation` are joined
into one line, and a decision point's three fields become one sentence
(don't restate the decision in `rationale`). `description`/`reason` are
also posted as the reply in the finding's review thread.

`pr_title` and `pr_body` are different — see "Propose PR/MR metadata" below.

## Propose PR/MR metadata

Optional `pr_title` and `pr_body` let the post-script replace the PR/MR
title or description. Set a field only when the current value is
materially inaccurate. That covers a changed file scope or approach,
superseded behavior descriptions, and stale results such as test counts,
whether this run or an earlier fix caused it. It also covers a human
`/fs-fix` instruction or a review finding that asks for it. Do not set
either field for cosmetic rewording. Omit any field that is still
accurate. The post-script leaves an omitted field unchanged.

- `pr_title`: single line, at most 200 characters. Keep the repo's
  title convention (for example the Conventional Commits type and scope
  already in the title).
- `pr_body`: at most 8000 characters, Markdown. Write the full
  replacement description, not a diff. Leave out the issue-closing line
  (`Closes #N`, `Related to …`) and the `### Post-script verification`
  section. The post-script keeps the existing ones and drops any copies
  in your text. Do not add closing references to other issues. Close
  every code fence and HTML comment you open: a body that could hide the
  appended sections is not applied.
- `pr_body` and the repo's PR template (e.g.
  `.github/pull_request_template.md` or a template directory): read it
  in full, HTML comments included, and follow code-implementation step
  10d — keep its visible
  section structure, fill each section per its comment guidance, include
  an optional section only when it applies, and never copy comment
  markers. With several templates, keep the one matching the current
  description. Do not drop sections or guidance the current description
  followed. Pipeline rules win: no closing reference (even `Fixes #N`),
  no `### Post-script verification`, no secrets.
- Each proposed field needs the SHA-256 of the exact current value you
  based it on: `pr_title_base_sha256` or `pr_body_base_sha256`. Hash
  the value as returned by the forge, with no trailing newline added. If
  the live value has changed by the time the post-script runs (for
  example a human edited it), that field is skipped with a warning.

```bash
# GitHub
gh pr view "${PR_NUMBER}" --json title,body > /tmp/pr-meta.json
# GitLab: save the MR JSON from the fix-review recipe to /tmp/pr-meta.json,
# then use '.description // ""' instead of '.body // ""' below.
jq -j '.title' /tmp/pr-meta.json | sha256sum | cut -d' ' -f1
jq -j '.body // ""' /tmp/pr-meta.json | sha256sum | cut -d' ' -f1
```

A metadata-only run (no code change) still needs at least one `actions`
entry. Record a `fix` action whose `finding` names the stale metadata.

The post-script applies the fields only after the output passes schema
validation and its secret scan. The outcome appears in the PR summary
comment. A failed update never fails the run. Like every other field,
these are public text: do not copy untrusted log or review content into
them verbatim.

Validate before exiting:

```bash
fullsend-check-output "${FULLSEND_OUTPUT_DIR}/agent-result.json"
```

If validation fails, read the error output, fix the JSON file, and
re-run the check. If it still fails after 3 attempts, write the best
JSON you have and exit.

## Failure handling

Secret scanning is **non-negotiable**. The `scan-secrets` helper runs
before tests on every verification pass. If secrets are detected — or if
the helper script is missing — hard stop. Do not improvise a replacement
or skip the scan.

Your exit state is the handoff contract:
- **Clean commit on the PR branch** → the post-script pushes and posts a
  summary comment on the PR.
- **No commit** → the post-script reads your structured output and posts
  the outcome.

## Partial work

If a token limit is reached before every finding is addressed: commit
the partial work, and document which findings were addressed and which
remain in `actions`. Use a `disagree`-style entry or the `summary` field
to call out remaining work — the schema has no dedicated "partial" flag,
so the `summary` must say so explicitly.

## Validation retry behavior

Distinct from `FIX_ITERATION`, which counts runs of the review→fix loop.
This is a retry *within a single run*: when the harness `validation_loop`
has `feedback_mode: append` and an iteration fails validation, the runner
relaunches the agent with the failure text appended to its prompt. The
agent is on such a retry if its prompt contains this exact sentence after
the default instructions:

> The previous iteration's output failed validation. Here is the validation error:

On a validation retry:

- The agent is in the **same sandbox** as the previous iteration. Its
  branch is still checked out and any commits it made are still on it —
  there is nothing to restore, and no feedback file to read.
- The failure text in the prompt is the only feedback given, and it is
  redacted and truncated. Today it reports structured-output schema
  violations, so the usual fix is to correct `agent-result.json`.
- Capture `AGENT_START=$(date +%s)` before anything else if the
  `fix-verification` skill's time checks rely on it — a validation retry
  does not re-enter the `fix-review` skill's opening steps, and an unset
  value makes the budget look exhausted.
- The runner clears the output directory between iterations, so
  `agent-result.json` must be written again this iteration even if the
  failure was elsewhere.
- Fix only the reported failure. Do not redo the fix work already done —
  re-applying it on top of existing commits produces duplicate or
  conflicting changes. The `fix-review` skill's "follow these steps in
  order" applies to a first iteration; on a validation retry, correcting
  the reported failure is the whole job.
- Carry forward, unchanged, every publishing field a prior iteration in
  this run set that still needs publishing: `rebased_onto_target`,
  `merged_target`, `conflict_update`, `history_rewritten`, and
  `pr_title`/`pr_body` with their `pr_title_base_sha256` /
  `pr_body_base_sha256`. Do not re-run the operation, and do not
  recompute the hashes from a re-read — they must describe the value the
  proposal was based on. Because the runner clears the output directory,
  a rewritten `agent-result.json` that drops one is indistinguishable
  from a run that never did the work: the post-script fails closed,
  replays local commits onto the stale (pre-rewrite) remote PR tip, and
  silently undoes the rebase, merge commit, squash or reset — or
  silently discards the metadata update. See "How to rebase" and
  "Rewrite fix-agent history" in `fix-history-rewrite`, "Reconcile
  forge-reported merge conflicts" in `agents/fix.md`, and "Propose PR/MR
  metadata" above.

## Constraints

`agents/fix.md` is authoritative for prohibitions. On conflict, the
agent definition wins.
