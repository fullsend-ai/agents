# Fix Agent

![Fix agent icon](icons/coder.png)

Review-feedback specialist that reads review comments on open PRs, implements targeted fixes, runs tests and linters, and commits the result.

## Setup

No additional setup is required beyond the standard fullsend configuration
for review fixes. Reading [current Jira context](#current-jira-context)
requires the Jira connection configuration and credentials described below.

### Label naming compatibility

This release continues to write legacy labels. The harness accepts
`fs:fix:no-fix` alongside `fullsend-no-fix`, and `fs:fix:opt-in` alongside
`fullsend-fix`, with the existing trigger and authorization rules. The stop
label still affects only automatic fix runs; the opt-in label only enables
the existing review-driven path for a human-authored PR.

The pre- and post-scripts read both `fullsend-fix-budget/N` and
`fs:fix:budget/N`. The smallest valid value below the configured bot cap wins
across both spellings. These labels never increase the cap or change the
human command budget. Updating agents alone does not update fullsend's
built-in dispatch workflows; deploy compatible platform readers before
switching writers.

## How it helps

- Review feedback is addressed quickly — often before the reviewer checks back.
- Fixes are scoped to exactly what the review requested, reducing churn.
- Project CI failures caused by the PR are diagnosed and, when in scope, fixed in the same run.
- The iteration cap prevents the fix and [review](review.md) agents from looping indefinitely.

## Triggers

The fix agent runs automatically when the [review agent](review.md) submits a
"changes requested" review on a same-repo PR (fork PRs are blocked).

It can also be triggered manually with the `/fs-fix` command.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch, on GitHub and GitLab only: `/fs-fix` from a human on a same-repo PR/MR, or a "changes requested" review from a `*-review[bot]` reviewer on a same-repo PR that is bot-authored or labeled `fullsend-fix` and is not labeled `fullsend-no-fix`. Jira issues do not trigger the fix agent directly. Dispatch does not evaluate it for the built-in fix agent yet, so the routing above is what runs today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-fix` | PR comment | Triggers the fix agent on the PR |
| `/fs-fix-stop` | PR comment | Disables the fix agent for this PR |

Requires write-level repository permission (admin, maintain, or write).

The `/fs-fix` command accepts optional free-text instructions after the
command. The text gives you direct control over what to fix:

- `/fs-fix` — fix whatever the [review agent](review.md) flagged
- `/fs-fix you forgot to update the docs here`
- `/fs-fix the error handling in processItem needs to distinguish between retryable and fatal errors`
- `/fs-fix address the concern raised in #42` — same-repo references work
  ([details](#links-and-urls-in-instructions))
- `/fs-fix rebase` / `/fs-fix rebase onto main` — rebase the PR onto its
  target branch ([details](#rebasing-a-stale-pr))
- `/fs-fix fix merge conflicts` — rebase onto the target and resolve conflicts
- `/fs-fix squash` / `/fs-fix squash these commits` — squash the whole PR
  into a single commit
  ([details](#squashing-or-redoing-fix-agent-commits))
- `/fs-fix redo from scratch` / `/fs-fix start over` — discard the
  contiguous fix-agent commits at HEAD and redo that work
  ([details](#squashing-or-redoing-fix-agent-commits))

`/fs-fix-stop` adds the `fullsend-no-fix` label to the PR, preventing any
further automatic fix runs. Manual `/fs-fix` commands still work.
Remove the label or use `/fs-fix` to re-engage.

## Current Jira context

For a Jira-originated PR/MR, the fix agent reads the current issue through
Fullsend's built-in read-only `jira` provider and shared `jira-forge` skill.
No special wording in `/fs-fix` is needed. Applicable requirements join
review feedback; narrow human instructions still limit scope, and conflicts
are reported for clarification. Jira issues do not trigger fixes directly.

### Platform dependency and rollout

This harness requires [fullsend-ai/fullsend#10162](https://github.com/fullsend-ai/fullsend/pull/10162)
(current integration baseline: `5061918cdb2357dd7a28d335f1f6660a418f36d6`).
Keep the companion PR draft until that platform change merges. Test both
pinned commits together, then deploy a Fullsend release or immutable commit
containing #10162 before selecting this updated agents revision. Configure
both the managed workflow revision and the CLI version; updating the agents
revision alone does not provide the runtime credential gate. Older platform
versions are not supported by this provider-enabled harness.

Use the standard Jira connection and static-token or OAuth credentials
configured for Fullsend; no custom runner-secret aliases are needed. See
[Fullsend's Jira integration guide](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md).
The platform checks the live PR/MR description, same-repository identity and
configured tenant before enabling the provider. It supports legacy
`tracker.jira` and canonical `connections.jira` configuration. The editable
origin marker is not authenticated provenance; the companion relies on the
platform's access decision and does not establish stronger provenance.

### Origin and credentials

The runner sets reserved `FULLSEND_JIRA_ORIGIN` JSON inside the sandbox.
Only `status: "available"` with Jira identity enables the agent's read; the
agent checks the fetched issue key against that identity. Missing, malformed
or unavailable results skip Jira reads and leave ordinary review/CI fixes
available. This fallback does not make an older platform safe to deploy with
the new provider declaration. Older PRs without a marker are not backfilled.
The companion does not parse PR/MR bodies or stage a Jira snapshot.

The provider gives the sandbox an opaque placeholder; the proxy holds the
real credential. The shared Jira skill handles Basic/Bearer authentication
and refreshed OAuth placeholders. Optional API/base URL and email metadata
arrive through `env/jira/fix.env`, so unavailable Jira does not require
missing environment variables. The run remains GitHub/GitLab-sourced for
status routing. The platform applies the stricter forge/Jira progress and
artifact settings when Jira access is enabled.

Jira HTTP failures and partial comment reads are reported while independent
fixes continue. With the current #10162 baseline, required Jira metadata
discovery and initial OAuth mint failures can still stop startup before the
agent runs; the companion's read-error fallback cannot handle those failures.

### Acceptance criteria and history

To read a separate Acceptance Criteria field, verify its ID and issue-type
applicability, then override the non-secret sandbox setting in a custom
harness inheriting through `base:` (see [custom harness configuration](code.md#how-to-configure)):

```yaml
env:
  sandbox:
    FIX_JIRA_ACCEPTANCE_CRITERIA_FIELD: "customfield_10718"
```

The field ID above is an example, not a portable default. The default is
empty. The agent requests a configured `customfield_N` alongside the current
description and paginated comments; it reports unset, malformed, absent or
inaccessible fields separately. A null value cannot distinguish an empty
field from an inaccessible one. Text and rich-text JSON are retained.

This supplies current content, not a historical diff. The agent reports
differences from the implementation and states that it cannot verify what
changed since PR creation. Historical comparison remains follow-up work for
AISDLC-835.

## Control labels

| Label | Meaning |
|-------|---------|
| `fullsend-no-fix` | Prevents automatic fix runs on this PR. Applied by `/fs-fix-stop`. Manual `/fs-fix` commands are unaffected. |
| `fullsend-fix-budget/N` | Lowers the automatic fix cap for this PR to `N` (a positive integer below `ITERATION_CAP`). Set by a maintainer; the review agent cannot add or remove it. A label that is not a positive integer, is oversized, or is not lower than `ITERATION_CAP` is ignored; with several valid labels the smallest `N` wins. `needs-human` and the stop message use the lowered cap. Manual `/fs-fix` commands are unchanged and keep `ITERATION_CAP_HUMAN`. |
| `needs-human` | The fix agent is approaching its iteration cap and needs human direction. Applied automatically when an automatic fix iteration reaches the warning threshold. |
| `fix-agent-failed` | Last-resort fallback applied to the PR when the post-fix script fails and cannot post a failure comment even after retrying transient forge errors. Does not trigger or block the agent — it exists purely so the failure stays discoverable when the forge outage also swallows the comment. |

## Configuration

See [Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md) and
[Customizing with Skills](https://fullsend.sh/docs/guides/user/customizing-with-skills).

### Variables

| Variable | Default | Effect |
|----------|---------|--------|
| `FIX_JIRA_ACCEPTANCE_CRITERIA_FIELD` | empty | Sandbox Jira custom field ID (`customfield_N`); configure through a base-derived harness after verifying the field for the project. See [Current Jira context](#current-jira-context). |
| `FULLSEND_FORGE` | `github` | Selects the forge platform (`github` or `gitlab`). Set automatically by the harness forge overlays (`overlays:` entries guarded by `runtime.forge`). |
| `GITHUB_SIGNED_COMMITS` | `false` | `true` publishes the branch through the GitHub Git Data API so GitHub signs the commits (see [Signed commits](code.md#signed-commits)); anything else keeps `git push`. Set in the GitHub overlay (`runtime.forge == "github"`) of `harness/fix.yaml`; override via `base:` composition. |
| `FIX_CONFLICT_UPDATE_STRATEGY` | `merge` | How the fix agent updates a PR/MR when the forge reports a **real** merge conflict: `merge` (default; creates a merge commit and preserves history) or `rebase` (replays the PR onto the target; the post-script force-pushes with `--force-with-lease`). Blocked/behind/unknown mergeability is never treated as a conflict. Override via `base:` composition. |

### Skill: `jira-forge`

Shared read-only Jira API recipes, authentication and pagination. The fix
procedure selects the originating issue from the platform's origin result.

### Skill: `fix-review`

The fix agent uses the `fix-review` skill for its procedure. Forge-specific recipes live in `skills/fix-review/github` and `skills/fix-review/gitlab`.

### Skill: `fix-ci-inspection`

The fix agent uses the `fix-ci-inspection` skill to inspect project CI, classify failures, and record `ci_inspections`. Forge-specific command recipes remain in `skills/fix-review/github` and `skills/fix-review/gitlab`.

To cover a CI system other than GitHub Actions or GitLab CI, add a skill in `.agents/skills/` whose description names that system (or log inspection) and include it in your harness `skills:` array via `base:` composition. During CI inspection the agent only uses skills already injected for the run through that harness `skills:`/`base:` composition — it does not scan or load `SKILL.md` files from the PR's own working-tree checkout.

### Skill: `fix-history-rewrite`

The fix agent uses the `fix-history-rewrite` skill for human-requested rebase, squash, and redo/reset, and for a forge-conflict rebase when `FIX_CONFLICT_UPDATE_STRATEGY=rebase`.

### Skill: `fix-verification`

The fix agent uses the `fix-verification` skill after fixes are implemented: mandatory secret scanning, pre-commit hooks with an infrastructure fallback, tests and linters, self-review, and committing with disclosures.

### Skill: `fix-result-contract`

The fix agent uses the `fix-result-contract` skill as the canonical owner of the `agent-result.json` handoff contract: schema requirements, the `fullsend-check-output` validation loop, partial-work behavior, failure handling, optional PR title/description proposals, and validation-retry semantics (including carrying `rebased_onto_target`, `merged_target`, `conflict_update`, `history_rewritten`, and the PR metadata fields forward when the runner clears the output directory between retries).

### Skill: `finding-ids`

The review and fix agents share the `finding-ids` skill. It explains the stable `f_…` finding id stamped in review-bot thread comments (`<!-- finding:f_… -->`), how it differs from the per-run number a review summary gives a finding, which stamps to trust, and the fix agent's `fixed` / `declined` / `needs_human` dispositions.

## How the agent works

The fix agent follows a similar pipeline to the [code agent](code.md), with an additional validation step:

1. **Pre-script** validates inputs, checks the iteration cap (preventing infinite fix loops), and — when the forge reports a real merge conflict — fetches the latest target branch into the sandbox checkout.
2. **Sandbox** — the agent inspects forge mergeability, reconciles a reported conflict, reads each review finding, inspects project CI, implements targeted fixes, and verifies them against tests and linters.
3. **Validation loop** — the output is checked against a schema, with up to 2 retry iterations if the output is malformed.
4. **Post-script** publishes the commit (on GitHub through the API when `GITHUB_SIGNED_COMMITS` is `true`, so it is signed — see [Signed commits](code.md#signed-commits)) and posts a summary comment on the PR.

### Updating the PR title and description

A fix can leave the PR title or description inaccurate, for example after content moves to a different file or a test count changes. When that happens the agent proposes a replacement in the optional `pr_title` / `pr_body` fields of `agent-result.json`, and the post-script applies it. GitHub uses `gh pr edit` with the body passed through `--body-file -`. GitLab uses the merge request update API (`title` / `description`). The update happens only when all of these hold:

- the output passed schema validation and the post-script's secret scan of `agent-result.json`;
- the final description, after the normalization below, passes a second secret scan. Removing a `fullsend:work-item` comment can join text that was separate when `agent-result.json` was scanned, so a credential split by such a comment is caught here. If the scan finds a secret or cannot run, only the body update is skipped with a warning;
- the live value still matches the SHA-256 the agent recorded for the value it read (`pr_title_base_sha256` / `pr_body_base_sha256`). A human edit made after the agent read the value and before the post-script's check is not overwritten; the field is skipped with a warning instead. The check and the write are separate API calls, because neither `gh pr edit` nor the GitLab MR update offers a conditional write, so an edit landing in the short window between them can still be overwritten.

A field the agent did not propose is left unchanged. When the body is replaced, the existing issue-closing reference and the `### Post-script verification` section are kept. Before the body is written, the post-script checks that the merged body still shows them outside fenced code and HTML comments. If a proposal's Markdown could hide them (for example an unclosed code fence or HTML comment), only the body update is skipped with a warning; the post-script does not close or change the agent's Markdown, and a valid title update still applies. The outcome is noted in the summary comment.

The body update also preserves origin metadata. A Jira-originated PR/MR created by the [code agent](code.md#multi-forge-support) carries a `<!-- fullsend:work-item {...} -->` comment under the `### Post-script verification` heading. This record belongs to the post-script, so a body update keeps the existing record in that footer, and the agent cannot add, change or promote one:

- every `fullsend:work-item` comment in the proposed text is removed, including multiline, differently spaced or cased, and nested forms, and an unclosed opener that would hide the footer. The comment is removed before closing keywords (`Fixes`, `Closes`, ...) are stripped, and the whole normalization repeats until the text stops changing. A keyword split by a comment, or separated from its issue reference by one, is therefore still removed;
- an example of the comment inside Markdown code (an inline code span or a fenced block) is literal text, not a record, so it is kept and does not block the update. Only comments outside code are removed or counted. A fence the proposal never closes would hide the footer, so that update is skipped. The code agent's creation path shelters inline spans and closed fences only, so it also removes a comment in indented code;
- if the current body holds an origin record that the update cannot keep in the selected footer (for example a record in the description, under an earlier heading, or duplicated), the body update is skipped with a warning and the record is not moved. The summary comment reports the body as not updated because the origin metadata is ambiguous, and a valid title update still applies;
- a PR/MR without an origin record gets none from a body update. A Jira link in the description does not create one.

This applies on GitHub and GitLab. A failed update is logged as a warning and does not fail the run or block the summary.

### Finding threads

On GitHub, the fix run settles the review bot's inline finding threads, so you
do not have to find and close them yourself.

1. **Pre-script.** `pre-fix.sh` reads the PR's review threads and writes every
   open thread whose first comment is from the review bot (`<org>-review[bot]`,
   `fullsend-ai-review[bot]`, or `<FULLSEND_APP_SET>-review[bot]`) and carries
   one `<!-- finding:f_… -->` stamp. Each entry has the id, a link, and every
   comment, human replies included. The file is
   `${RUNNER_TEMP}/fullsend-fix-finding-threads.json`, mounted in the sandbox as
   `/sandbox/workspace/finding-threads.json`.
2. **Agent.** The agent addresses each thread and records the thread's
   `finding_id` with one `disposition` on the action: `fixed`, `declined`
   (invalid, duplicate, or no longer needed), or `needs_human` (a valid or
   uncertain concern the agent did not settle). Actions for a standalone
   `/fs-fix` instruction have no id.
3. **Post-script.** After the push, `process-fix-result.py` reads the live
   threads again. It acts only on threads that the review bot started with that
   exact stamp. On the finding's current thread, it first posts a reply
   explaining the outcome. A `fixed` reply links the pushed commit. It then
   resolves the thread for `fixed` and `declined`. A `needs_human` thread gets
   the reply and stays open. A hidden marker in the reply keeps a rerun from
   posting it twice.
4. **Duplicate threads.** Each review run posts an open finding again, so one
   id can have a thread from each run. The current thread is the one whose
   first comment is strictly newer than every other thread with that id,
   resolved or not. This is the same rule the review post-script uses. Each
   older open copy gets a reply that links the current thread (also with a
   hidden marker), and then it is resolved. Copies are handled only after the
   current thread is settled: replied and resolved (or already resolved) for
   `fixed` and `declined`, or replied for `needs_human`. For `needs_human` the
   post-script re-reads the current thread before each copy and stops when it
   is no longer open, so the finding always keeps an open thread. When the
   first-comment times do not show a single newest thread (a tie or a missing
   time), no thread is changed and each open one is listed.

The post-script leaves a thread open and changes nothing in it when:

- no open review-bot thread carries the id, or several do and the newest
  cannot be told apart;
- the stamp is only in a thread a human started;
- the threads or the thread's comments could not be read completely;
- the PR head is no longer the commit this run pushed. GitHub moves the PR
  head a few seconds after a push, so while the PR still shows the head the
  push replaced, the post-script reads the threads again for up to 30 seconds
  before it gives up;
- a human replied after the pre-script built the manifest, or edited a reply
  after it (the live text no longer matches the manifest), so the agent never
  saw that text;
- the result gave the id more than one action, or the result was not
  schema-validated and secret-scanned;
- it is an older copy and the current thread was not settled, or (for
  `needs_human`) the current thread is resolved, gone, or cannot be re-read.

The post-script also resolves outdated review-bot threads under the same
conditions as the review post-script: the thread is unresolved and
outdated, and every one of its comments is fully read, outdated, and from
the review bot. The sweep never touches a thread a finding action names,
whatever its outcome, and runs only when the result was schema-validated and
secret-scanned, the threads were read completely, and the PR head is still the
commit this run pushed.

The summary comment lists threads it resolved. Under **Finding threads that
need attention** it lists each thread left open or that failed to update, with
a link and a next step: resolve it manually, or rerun `/fs-fix` with
instructions. A failed reply or resolve is reported there and never fails the
run. If the reply fails, the thread is not resolved. GitLab merge requests are
not changed yet.

### Signed-off-by trailers

Same behaviour as the [code agent](code.md#signed-off-by-trailers): a trailer
the agent added is removed and the run continues, instead of being discarded.

This matters more on a fix run, because the commits being scanned are not
always the agent's. When the agent rebases, the scan widens to everything on
the PR branch since it diverged from the target — which on a human's PR
includes the human's own commits. Only commits the **agent authored** are
rewritten, so a contributor's DCO sign-off survives with its SHA intact; the
rebase is what makes this necessary, since it leaves the bot as committer on a
commit the human wrote.

The strip is recorded on the PR summary comment:

```text
_Removed a Signed-off-by trailer from 1 agent commit._
```

### Rebasing a stale PR

When a PR falls behind its target branch, comment `/fs-fix rebase` (or
`/fs-fix rebase onto main`, `/fs-fix fix merge conflicts`). The agent
rebases the PR branch onto the target; the post-script force-pushes with
`--force-with-lease`.

The agent rebases on an explicit human `/fs-fix` rebase request, or when
the forge reports a real merge conflict and `FIX_CONFLICT_UPDATE_STRATEGY`
is `rebase`. Automatic review-triggered fixes do not rebase merely because
the branch is behind. An already-up-to-date branch is a no-op.

The agent does not push. History rewrite is local; the post-script is what
updates the remote PR branch.

### Forge-reported merge conflicts

When the GitHub or GitLab API reports a **real** merge conflict (GitHub
`mergeable: CONFLICTING`, GitLab `detailed_merge_status: conflict`), the
fix agent reconciles the PR/MR with its actual base branch before applying
review fixes. A blocked PR (missing approvals or failing checks), a branch
that is merely behind, or an unknown API response does **not** trigger this
path.

`FIX_CONFLICT_UPDATE_STRATEGY` selects how to reconcile:

| Value | Effect | History |
|-------|--------|---------|
| `merge` (default) | Merge the target into the PR/MR branch, keeping a merge commit. The post-script fast-forwards the remote branch. | Preserves existing commits. |
| `rebase` | Rebase the PR/MR commits onto the target. The post-script force-pushes with `--force-with-lease`. | Rewrites commit SHAs. |

Override the default in a derived harness:

```yaml
base: <upstream fix harness>
env:
  runner:
    FIX_CONFLICT_UPDATE_STRATEGY: "rebase"
  sandbox:
    FIX_CONFLICT_UPDATE_STRATEGY: "rebase"
```

A human `/fs-fix rebase` request still rebases even when the strategy is
`merge`. The pre-script fetches the latest target branch into the sandbox
checkout so the agent can merge or rebase without `git fetch`.

### Squashing or redoing fix-agent commits

When a PR is ready to land as one commit, comment `/fs-fix squash` (or
`/fs-fix squash these commits`) to collapse the **whole PR** — not just
the fix agent's own commits — into a single commit. Comment
`/fs-fix redo from scratch` (or `/fs-fix start over`) to discard the
contiguous fix-agent commits at HEAD and redo that narrower slice of
work. The post-script force-pushes with `--force-with-lease`.

These two requests have different scopes:

- **Squash** targets the entire PR, from where it forked off the target
  branch through HEAD, regardless of who authored each commit along the
  way. The end result is one commit. When a plain `git reset --soft` and
  recommit isn't practical — most often because a squash was combined
  with a rebase and replaying several original commits onto the new base
  produces too many conflicts to resolve cleanly commit-by-commit — the
  agent may fall back to a "manual squash": reset to the merge base and
  re-implement the PR's net effect directly as a single commit, then
  re-verify it with tests and linters like any other fix. The commit
  message is written to describe everything that ended up in the PR, not
  just its original goal — including changes made along the way in
  response to review feedback.
- **Redo/reset** only discards and re-implements the contiguous suffix of
  commits the fix agent itself authored. Human-authored commits and the
  original code-agent commits below that suffix are preserved untouched.
  On GitHub, when commits are published through the API and so authored
  by the App's bot user, the author is the `Authored-by` trailer the
  publish adds (see
  [Signed commits](code.md#signed-commits)).

If the redo/reset range cannot be determined — HEAD is not a fix-agent
commit, or ownership is mixed in a way that is ambiguous — the agent
fails closed and explains the blocker rather than rewriting. If squash
and redo are requested together, the agent also fails closed rather than
guessing which was meant.

Automatic review-triggered fixes do not squash or reset. Without an
explicit human request, the agent continues to append commits.

The agent does not push. History rewrite is local; the post-script is what
updates the remote PR branch.

### Input details

**Bot-triggered** (review agent requests changes):

| Input | Source | How it gets there |
|-------|--------|-------------------|
| Review body | Latest `CHANGES_REQUESTED` review from the review bot | Pre-fetched on the runner before the sandbox starts, injected as `review-body.txt` |
| PR diff | Forge-specific skill (GitHub: `gh pr diff`, GitLab: MR changes API) | Agent calls this to understand what code changed |
| Project CI | Forge-specific skill (GitHub: `gh pr checks` / `gh run view`, GitLab: MR pipelines API) | Agent inspects project jobs, excluding Fullsend dispatch |
| Repository checkout | Full repo at PR HEAD | Checked out on the runner, mounted into the sandbox |
| Repo conventions | `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md` | Read from the checkout inside the sandbox |

**Human-triggered** (`/fs-fix [instruction]`):

| Input | Source | How it gets there |
|-------|--------|-------------------|
| Human instruction | Free text after `/fs-fix` in the comment | Extracted by the workflow, passed as `HUMAN_INSTRUCTION` env var (up to 10,000 bytes). On GitHub, `pre-fix.sh` also writes it whole to `${RUNNER_TEMP}/fullsend-fix-human-instruction.txt`, injected as `human-instruction.txt`, so a multi-line instruction is read in full |
| PR diff | Forge-specific skill | Same as bot-triggered |
| Project CI | Forge-specific skill | Same as bot-triggered |
| Repository checkout | Full repo at PR HEAD | Same as bot-triggered |
| Repo conventions | `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md` | Same as bot-triggered |
| Review body (if any) | Prior review bot `CHANGES_REQUESTED` review | Still injected as `review-body.txt`, but human instruction takes precedence |

## Custom sandbox image

The fix agent shares the [code agent's sandbox image](code.md#custom-sandbox-image).
If your project uses a custom image, update the `image:` field in both
`harness/code.yaml` and `harness/fix.yaml`.

## What the agent acts on

**When triggered by a review:** the agent reads the review body, the PR diff,
project CI, and the full repository checkout.

**When triggered by `/fs-fix`:** the agent reads your instruction text, the PR
diff, project CI, the full repository checkout, and any prior review. When a
human instruction is present, it takes precedence over the review body.

### Project CI

The agent inspects the PR's project CI jobs during context gathering. It reads
available job logs and artifacts, classifies each failure, and reports the
diagnosis in the PR summary.

- **PR-caused failures** that fall within authorized scope are fixed in the
  same run. A narrow `/fs-fix` instruction (for example `rebase` or a single
  file edit) does not authorize extra CI-driven edits; the diagnosis is still
  reported.
- **Flaky or transient infrastructure failures** produce a recommendation that
  you rerun the affected jobs. The agent does not rerun jobs itself.
- **Unrelated failures** produce guidance to file an issue with the responsible
  owner. The agent does not change unrelated code to make those jobs pass.
- **Fullsend agent/dispatch workflows** (the `fullsend` shim, `notify-agent-sync`,
  and their `dispatch-*` jobs) are excluded. They are orchestration
  infrastructure, not project CI.

### What the agent does not read

This is worth being explicit about, because the fix agent's scope is narrower
than you might expect:

- **Inline PR review comments, apart from finding threads.** The agent reads
  the consolidated review body and, on GitHub, the open review-bot finding
  threads with their replies (see [Finding threads](#finding-threads)). It
  does not read other line-level comments. If you need the agent to act on
  one, copy the relevant text into a `/fs-fix` instruction.
- **Other PR comments.** General discussion comments on the PR are not part of
  the agent's input. Only the review body and the `/fs-fix` instruction are
  read.
- **Issue body.** The fix agent does not read the linked issue. It operates
  purely on the PR, review, and project-CI context.

### Links and URLs in instructions

The `/fs-fix` instruction text can contain URLs. Whether the agent can use them
depends on where the URL points:

| URL type | Works? | Why |
|----------|--------|-----|
| Same-repo issue or PR/MR (`#123` or full URL) | Yes | Resolved via the forge API (GitHub or GitLab) |
| Same-repo file or commit | Yes | Same mechanism |
| Cross-repo URL | No | Access is scoped to the target repo only |
| GitHub Gist | No | Not accessible from the agent environment |
| External URL (docs, pastebins, etc.) | No | External HTTP access is blocked |

GitHub may auto-shorten same-repo URLs in rendered comments (e.g.,
`https://github.com/org/repo/issues/2` becomes `#2`). GitLab does not
auto-shorten URLs but the full URL is preserved either way.

**If you need the agent to act on external context**, paste the relevant
content directly into the `/fs-fix` comment rather than linking to it. The
instruction supports multi-line text (up to 10,000 bytes).

### Iteration limits

The fix agent enforces iteration caps to prevent infinite review-fix loops:

- **Automatic:** up to 5 iterations per PR (configurable). A maintainer can
  lower this for a single PR with a `fullsend-fix-budget/N` label
  ([control labels](#control-labels)).
- **Manual (`/fs-fix`):** up to 10 total iterations per PR (configurable), shared
  across automatic and manual triggers.
- When an automatic run is approaching its cap, the agent applies the
  `needs-human` label.
- Each `/fs-fix` comment cancels any in-flight fix run for the same PR and
  starts a new one.

## Multi-forge support

The fix agent supports both GitHub and GitLab. The harness `overlays:`
entries, guarded by `runtime.forge` CEL conditions, select the
forge-specific providers, skills, and env (including `FULLSEND_FORGE`) at
runtime. On GitHub, the agent
uses `gh` for API access; on GitLab, it uses `curl` against the REST API.
Scripts dispatch forge-specific operations through `fix-ops.lib.sh`, and
forge-specific skills provide the appropriate CLI recipes.

### GitLab-specific variables

| Variable | Description |
|----------|-------------|
| `PR_URL` | Full HTTPS URL of the merge request. Used to derive `GITLAB_HOST` and validate `REPO_FULL_NAME`. |
| `GITLAB_TOKEN` | Personal or project access token with `api` scope. |

### GitLab host validation

`gitlab-fix-ops.lib.sh` validates `GITLAB_HOST` against `CI_SERVER_HOST`,
a GitLab CI predefined variable set automatically by the runner. Validation
fails closed when `CI_SERVER_HOST` is not set. The GitLab profile in
`profiles/fullsend-gitlab-code.yaml` must also be updated to allow
connections to the host.

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental). No single-context fallback — full multi-step fix runs on both runtimes.

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/fix.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/fix.yaml)
