# Review Agent

![Review agent icon](icons/review.png)

Code review specialist that evaluates pull requests and merge requests for correctness, security, intent alignment, style, documentation currency, and user experience.

## Setup

No additional setup is required beyond the standard fullsend configuration.

### Label naming compatibility

Default writers now emit canonical outcome and risk labels. The harness
also accepts `fs:review:ready` for `ready-for-review`. Review startup clears
both `ready-for-merge` and `fs:review:ready-for-merge`; outcome and risk cleanup
also recognizes both naming generations. Contextual `label_actions` cannot
modify `fs:*` or legacy agent control labels. Trigger classes, authorization,
review decisions and merge eligibility are unchanged.

Before enabling these writers, update verdict dashboards and collectors,
including the `autonomy-analysis` collector in
`skills/gather-review-observations/scripts/fetch-pr-activity.sh`.
A legacy-only filter misses new verdicts when Review replaces old labels.
For each pair below, verify that the old name alone, the new name alone,
and both together produce the same nonempty `outcome_label` exactly once.

| Legacy | Canonical |
|---|---|
| `ready-for-merge` | `fs:review:ready-for-merge` |
| `requires-manual-review` | `fs:review:manual-review` |
| `rejected` | `fs:review:rejected` |

The request label `fs:review:ready` carries no verdict. For risk charts,
group `risk/<level>` and `fs:review:risk/<level>` under the same tier.
Keep matching the legacy names for historical reviews.

Deploy compatible readers in fullsend and custom consumers before switching
writers; installing this agents version alone does not update the platform's
built-in dispatch workflows.

## How it helps

- Every PR gets a thorough review within minutes, regardless of team availability.
- Reviews cover security, correctness, intent & coherence, style, docs currency, and user experience by default, with cross-repo contract checks when applicable. Any persona, UXD included, can be disabled or added with a skill file override (see [Add, replace or disable a review persona](#add-replace-or-disable-a-review-persona)).

## Triggers

The review agent runs automatically when:

- A PR/MR is opened
- New commits are pushed to a PR/MR (synchronized)
- A PR/MR is moved out of draft

In per-repo installs, it also triggers when the `fs:review:ready` label is applied to a PR/MR.

On GitHub, automatic review on open, push, and un-draft requires the PR author, not the user who pushed or un-drafted, to have triage-level repository permission or higher (triage, write, maintain, or admin); an OWNERS approver or reviewer also qualifies where OWNERS-file authorization is enabled. For a same-repository PR whose author is a bot account (a login ending in `[bot]`), this check is skipped. Opening or pushing to a draft PR does not start a review, except for the fix agent's own pushes; moving it out of draft, applying the `fs:review:ready` label, or commenting `/fs-review` does. Dispatch does not check who applied the `fs:review:ready` label; GitHub itself requires triage access or higher to apply a label. On GitLab, the actor needs the Developer role or higher.

It can also be triggered manually with the `/fs-review` command.

**Skipped push re-reviews (GitHub):** When commits are pushed to a PR that the review bot already approved with no findings, the review agent skips re-review if the list of changed file paths is unchanged. New code edits in those same files are not reviewed automatically. To keep that from leaving an approval on unreviewed content, the skip dismisses the bot's earlier approval, so the PR has no active bot approval until a review runs. Adding, removing, or renaming files, a push that is not the latest head, an approval that was already dismissed, and any lookup or dismissal error trigger a normal review. A `/fs-review` comment is never skipped. The run logs the skip reason. Because the push also removes `fs:review:ready-for-merge`, run `/fs-review` to review the new head and restore the label.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch that selects the same events on GitHub (on GitLab, MR opened and `/fs-review` only). Dispatch does not evaluate it for the built-in review agent yet, so the routing above is what runs today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-review` | PR comment | Triggers a review on the PR (per-repo installs only; standalone issues are ignored) |

Requires triage-level repository permission or higher (triage, write, maintain, or admin); an OWNERS approver or reviewer also qualifies where OWNERS-file authorization is enabled. On GitLab, the commenter needs the Developer role or higher.

The `/fs-review` command does not accept arguments.

## Control labels

These labels reflect the review outcome and are updated after each review.

| Label | Meaning |
|-------|---------|
| `fs:review:ready` | Workflow state marker on the PR. Applied by the [code agent](code.md) after pushing. In per-repo installs, triggers review when applied to a PR. |
| `fs:review:ready-for-merge` | The review agent approved the PR. No blocking findings. |
| `fs:review:manual-review` | The review agent found issues that require human judgment — it could not confidently approve or reject. Also applied when the risk verdict gate downgrades an approval. |
| `fs:review:rejected` | The review agent rejected the PR, and (by default) closed it. Set `REVIEW_CLOSE_ON_REJECT` to `false` to leave the PR open — see [Reject behavior](#reject-behavior). |

Each review run on an open PR removes `fs:review:ready-for-merge` before the review
starts, including runs skipped by `REVIEW_SKIP_AUTHORS`. The label comes back
only when that run approves the current head.

A push re-review that the pre-script skips (see [Triggers](#triggers)) still
removes `fs:review:ready-for-merge`, so run `/fs-review` to have the new head approved.

When the review agent requests changes (without rejecting), no outcome label is
applied — the `pull_request_review` event triggers the [fix agent](fix.md) directly.

Stale outcome labels from prior review runs are removed before the new one is
applied.

When risk assessment is enabled (`REVIEW_RISK_ASSESSMENT_ENABLED`), the
post-script applies a `fs:review:risk/*` label reflecting the composite risk score:

| Label | Score | Meaning |
|-------|-------|---------|
| `fs:review:risk/low` | 1 | Minimal risk — small, well-scoped change |
| `fs:review:risk/moderate` | 2 | Some complexity or breadth |
| `fs:review:risk/elevated` | 3 | Touches sensitive areas or has notable blast radius |
| `fs:review:risk/high` | 4 | Security-sensitive, large, or cross-cutting change |
| `fs:review:risk/critical` | 5 | Highest risk — auth, RBAC, or critical infrastructure |

Risk score gates the review outcome when risk assessment is enabled:
- **Score ≥ threshold** (default threshold `4` = high/critical) — the review verdict is downgraded from `approve`
  to `comment`, withholding bot approval for this review cycle (a prior bot
  approval remains unless the repository dismisses stale reviews on new pushes).
- **Score missing or degraded** — same downgrade; the review completes as `comment`
  without a complete risk assessment (fail-closed).
- **Threshold is configurable** via `REVIEW_RISK_VERDICT_THRESHOLD` (default `"4"`).
  Invalid thresholds (anything other than an integer 1–6) fail the post-script with an error,
  and no review is posted. Set `6` to disable the gate entirely (informational scoring only).
  Unrecognized `REVIEW_RISK_ASSESSMENT_ENABLED` values also fail closed the same way.
- **Downgraded reviews** receive the `fs:review:manual-review` outcome label
  (not `fs:review:ready-for-merge`), blocking auto-merge.

The `issue-labels` skill may also apply contextual labels (e.g., `area/api`,
`priority/high`) but these are informational — they do not control agent
behavior.

### Reject behavior

By default a `reject` verdict closes the PR (`REVIEW_CLOSE_ON_REJECT`,
default `"true"`). Setting `REVIEW_CLOSE_ON_REJECT` to `"false"` leaves the
PR open instead, and a human decides its fate.

**Label lifecycle.** The `fs:review:rejected` label applies to the run that emits the
verdict. A later review replaces it: `fs:review:manual-review` when the
prior-reject hold downgrades the verdict to `comment`, no outcome label
when the re-review itself requests changes, and `fs:review:rejected` again only if
the new verdict is also `reject`. The hold itself persists in the findings
ledger — automatic re-review promotion stays withheld — until a human
acts.

**Fix-agent interaction.** A reject is published as a request-changes
review, and that post can trigger the [fix agent](fix.md) as a
request-changes verdict does. Eligibility differs by forge:

- On GitHub, the automatic trigger requires a bot-authored PR or the
  `fs:fix:opt-in` label, and respects `fs:fix:no-fix`.
- On GitLab, a bot-posted changes-requested note on a same-repo MR
  triggers fix with only `fs:fix:no-fix` as the gate — the
  `fs:fix:opt-in` opt-in half is not yet implemented there (see the
  [GitLab scope note](https://github.com/fullsend-ai/fullsend/blob/main/docs/agents/fix.md)
  in the fullsend repo) — so a rejected human-authored MR can also
  start a fix run.

With the close enabled the loop does not continue: the review
pre-script skips closed PRs, so a fix push cannot start another review
round. With the PR left open, the fix agent can iterate on the
rejected approach until the iteration cap. Add the `fs:fix:no-fix`
label to prevent fix runs on a rejected-but-open PR; on GitHub,
`/fs-fix-stop` applies it for you. On GitLab — where every rejected
same-repo MR is fix-eligible by default — applying the label
proactively is recommended when running with `false`. On GitHub the
routing event is `pull_request_review`; on GitLab, the review posts as
a note on the MR and the MR-note event routes instead. The close
toggle itself applies to both forges.

Fail-closed: a value other than `true` or `false` (including an explicitly
empty value) aborts the post-script before a review is posted. The variable
is read by the post-script only, so it is set in `env.runner` in the harness;
it applies to GitHub and GitLab alike.

## Configuration

### Skill: `issue-labels`

The review agent includes the `issue-labels` skill to discover your repo's
labels and apply them to PRs during review. This is the same skill used by the
[triage agent](triage.md) — overloading it affects both agents.

The upstream skill has per-forge variants (`skills/issue-labels/github/SKILL.md`,
`skills/issue-labels/gitlab/SKILL.md`, and `skills/issue-labels/jira/SKILL.md`),
registered under `forge.<platform>.skills` in the harness. To overload the
built-in skill, create your own skill in
`.agents/skills/issue-labels/github/SKILL.md` and symlink `.claude/skills` to
`.agents/skills` so it's discoverable by both fullsend and local agent tooling.
At the org level, override via `base:` composition (ADR 0045) — inherit the
upstream harness and replace the forge-specific skill entry under
`forge.<platform>.skills` with your own path whose basename matches the built-in
(`github`, `gitlab`, or `jira`), so `mergeSkills` dedupes by basename
(fullsend-ai/fullsend #5409) and yours wins.
The older `customized/skills/issue-labels/SKILL.md` overlay in the org
`.fullsend` config repo is deprecated by ADR 0064.

See [Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md) and
[Customizing with Skills](https://fullsend.sh/docs/guides/user/customizing-with-skills).

### Repository review skills

The review agent can use review skills your repository ships under
`.agents/skills/<name>/SKILL.md` or `.claude/skills/<name>/SKILL.md`, even
when the review harness does not list them. For each PR it reads the
`description` of every such skill and picks the ones that review what the
PR changes, up to three. Each picked skill goes to the review persona that
owns its area: `security` for a security checklist, `correctness` when
no persona fits. If the review would otherwise skip that persona, for
example on a re-review that changed only documentation, it runs the
persona so the skill still takes effect. Other skills, such as release-note or deploy skills, are
left unused. The review body ends with a
`Repository review skills (base <sha>): ...` line naming the skills it
used.

Skills load only from the base branch commit the review runs against
(`skills/pr-review/scripts/repo-skills.sh`). The review checks out the
repository's default branch, so a PR that targets any other branch uses no
repository skills. A PR that adds or edits a
skill cannot change the review's instructions: its version is reviewed as
code. Write a description that says what the skill reviews and which
files it covers, so the agent can tell when it applies.

Either skills directory can be a tracked symlink to a directory inside the
repository, such as `.claude/skills -> ../.agents/skills`; it is followed
only when both the link itself and the target are covered by the active
`REVIEW_PROTECTED_PATHS`, so a change to the link or under the target needs
human approval. A link to an unprotected directory (for example
`.agents/skills -> ../tools/skills` with `tools/` not protected), or a link
that is itself unprotected, is ignored, as is any link when no active protected-path list is
staged. Other symlinks, and links that point outside the repository, are
ignored.
`.agents/skills` and `.claude/skills` themselves must also be covered by the
active `REVIEW_PROTECTED_PATHS` (the default list covers `.agents/` and
`.claude/`); a skills directory outside a custom list is ignored. When the
staged protected-path list is missing, unreadable, malformed, disabled or of
unknown status, no repository skills are loaded (fail closed).
A skill with the same name as a skill the review harness stages beside
`pr-review` (for example `code-review`, `docs-review`, `pr-risk-assessment`
or `finding-ids`) is never listed, because those names are reserved: pick a
different name for your own checklist.

### Add, replace or disable a review persona

The review agent runs one sub-agent per review area, called a persona. You can turn a persona off, swap in your own version, or add a new one, without copying the review skill.

#### Before you start

You need a fullsend release that applies skill file overrides from a `base:` overlay.

You work in two files:

- `.fullsend/config.yaml` registers your overlay. You change it once.
- `.fullsend/review.yaml` is the overlay. You make every persona change here.

First, register the overlay in `.fullsend/config.yaml`. The overlay has no effect until you do.

```yaml
# .fullsend/config.yaml (add to your existing file)
agents:
  - name: review
    source: review.yaml
allowed_remote_resources:
  - https://raw.githubusercontent.com/fullsend-ai/agents/
```

- `source` is relative to `.fullsend/`.
- The `allowed_remote_resources` entry must cover the `base:` URL in your overlay.

Then write the overlay. It starts from the stock review harness with `base:` and then lists your changes under `skills:`. Each example below is a complete overlay you can copy.

To get the `<SHA>` and `<sha256sum>` values, follow [Custom sandbox image — How to configure](code.md#how-to-configure) and use `harness/review.yaml` in place of `harness/code.yaml`. See also [AGENTS.md §7](../AGENTS.md#7-skill-resolution).

Each line under `skills/pr-review:` maps a persona path in the skill to a file in your repository. The path on the left is relative to the skill. The path on the right is relative to `.fullsend/`.

#### Disable a persona

Map the persona's path to `null`. This example turns off the user-experience persona:

```yaml
# .fullsend/review.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/review.yaml#sha256=<sha256sum>
skills:
  - skills/pr-review:
      sub-agents/user-experience.md: null
```

If you set `REVIEW_UX_ENABLED: "false"` before, delete it and use this override instead. The variable is no longer read. To turn off the UX reviewer, remove `sub-agents/user-experience.md` with a skills override, as shown above.

#### Add a persona

Map a new path under `sub-agents/` to your persona file:

```yaml
# .fullsend/review.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/review.yaml#sha256=<sha256sum>
skills:
  - skills/pr-review:
      sub-agents/rbac-review.md: personas/rbac-review.md
```

Then create the persona file at `.fullsend/personas/rbac-review.md`:

```markdown
---
name: rbac-review
description: Reviews Kubernetes RBAC manifests for over-broad grants.
role: dimension
when: >-
  The diff adds or changes a Kubernetes RBAC manifest (Role, ClusterRole,
  RoleBinding or ClusterRoleBinding), or YAML with `rules:` holding `verbs:`.
categories:
  - rbac-violation
  - privilege-escalation
failure_severity: medium
---

# RBAC review

You review only Kubernetes RBAC manifests in the diff. Each changed Role or ClusterRole rule must grant only the resources and verbs the change needs.

Raise a finding when a rule:

- uses `*` in `verbs`, `resources` or `apiGroups`;
- grants `escalate`, `bind` or `impersonate`;
- grants write verbs on `secrets`, `roles`, `clusterroles`, `rolebindings` or `clusterrolebindings`;
- binds a ClusterRole cluster-wide where a namespaced RoleBinding would do.

Use category `privilege-escalation` for escalate/bind/impersonate or for writes to RBAC objects, and `rbac-violation` for the other cases. Point at the file and line of the rule. Say which narrower grant fixes it.
```

#### Replace a persona

Map an existing persona path to your own file. This example swaps in your own security persona:

```yaml
# .fullsend/review.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/review.yaml#sha256=<sha256sum>
skills:
  - skills/pr-review:
      sub-agents/security.md: personas/security.md
```

Keep `name: security` in your file, so the name still matches `sub-agents/security.md`.

#### Rules

- `name` must equal the persona's file name under `sub-agents/`, without `.md`. The agent skips a file whose name does not match.
- `role: dimension` makes the persona selectable. A persona without it never runs as a review area.
- `when` is what the agent matches against the diff. Write the kinds of change that should trigger the persona.
- `always: true` runs the persona on every review, whatever the diff. Use it instead of `when` for checks you always want.
- `categories` must come from the closed `category` list in [`schemas/review-result.schema.json`](../schemas/review-result.schema.json). Values outside the list are ignored for that persona. A finding whose category is outside the list fails schema validation, so the review fails.
- `failure_severity` sets the severity of the `sub-agent-failure` finding the agent records when the persona fails to return findings. It decides how much a failed persona run counts in the verdict.
- A dimension persona's `failure_severity` is used only when it is `medium`, `high` or `critical`. Any other value records the failure at `info`, so a failed run of that persona does not hold back the verdict.
- If your runtime cannot register a persona (for example, its model is not served), the agent still runs it as a generic sub-agent with the persona's prompt, on the agent's default model. Your persona still reviews the diff, but not on the model it asked for.
- If another persona reports the same issue on the same line, the findings are merged and keep the higher-severity persona's `dimension`. This way one problem shows up as one finding.
- Keep `correctness` staged. Without it, the review fails with reason `missing-context`, because correctness is the one area every review needs.
- Do not disable `risk-assessment` this way. Without it, every verdict becomes a comment, so bot approvals stop. To turn the risk assessment off, set `REVIEW_RISK_ASSESSMENT_ENABLED` (see [Variables](#variables)).
- Findings from a persona that was not staged are removed after the run, except high and critical findings, which are always kept. This stops a stray persona from adding noise, but never hides a serious problem.
- Disabling a persona mid-PR does not clear its open high findings; re-enable it for one review round to let it verify the fix, or push the fix before disabling.

The runner fixes the persona list for each run from your trusted base configuration. The PR under review cannot change it.

#### What you will see

The output below comes from a real run on a test pull request that added a ClusterRole. The run used the `rbac-review` persona above.

When the runner applies your overlay, the job log shows this line. It means your override lines were applied to the stock skill. The long cache path is shortened to `…` here.

```text
harness: skill ".fullsend/skills/pr-review" has no SKILL.md; applying its file overrides to base skill "…/pr-review"
```

The runner then writes a persona manifest and puts its path in `FULLSEND_PERSONAS_FILE`. The real file lists every staged persona. This excerpt shows only yours:

```json
{
  "version": 1,
  "personas": [
    {
      "name": "rbac-review",
      "skill": "pr-review",
      "path": "sub-agents/rbac-review.md",
      "origin": "added",
      "sha256": "28cfe8274887cf6af8260579578d2c6e68b458f3cc782ed8552985c49abe7e49",
      "description": "Reviews Kubernetes RBAC manifests for over-broad grants.",
      "role": "dimension",
      "when": "The diff adds or changes a Kubernetes RBAC manifest (Role, ClusterRole, RoleBinding or ClusterRoleBinding), or YAML with `rules:` holding `verbs:`.",
      "categories": ["rbac-violation", "privilege-escalation"],
      "failure_severity": "medium"
    }
  ],
  "removed": []
}
```

`origin` tells you where a persona came from. It is `upstream` for a stock persona, `override` for one you replaced, and `added` for one you added.

After a run with the [Disable a persona](#disable-a-persona) example, `removed` lists the persona you turned off:

```json
"removed": [{"skill": "pr-review", "path": "sub-agents/user-experience.md"}]
```

Each finding in the review result names the persona that produced it in `dimension`. This finding is from the final review result of the run:

```json
{
  "severity": "critical",
  "category": "rbac-violation",
  "file": "deploy/rbac.yaml",
  "line": 8,
  "dimension": "rbac-review",
  "actionable": true,
  "description": "The rule on `configmaps` and `secrets` uses the wildcard verb `*` and is granted cluster-wide. ...",
  "remediation": "Replace the ClusterRole/ClusterRoleBinding with a Role/RoleBinding in the `reports` namespace. ..."
}
```

See [Rules](#rules) for how `dimension` is set when two personas report the same issue.

After the disable example run, the job log showed this warning. It appears only when a finding came from a persona you removed. The log uses the word dimension for a persona. High and critical findings are never dropped.

```text
::warning::Dropped 1 finding(s) from dimensions the runner did not stage: user-experience (1)
```

#### If it goes wrong

| You see | Cause | Fix |
|---|---|---|
| `::warning::Persona manifest is not a valid version 1 manifest; no findings dropped by dimension` | The manifest the runner wrote lists no personas, is not valid JSON, is not version 1, or has a `personas[]` entry with no `name`. | If it lists no personas, nothing is wrong: the agent reads the skill's own persona files instead. Otherwise, check your fullsend version. Until it is fixed, no findings are removed. |
| `::warning::Dropped <n> finding(s) from dimensions the runner did not stage: <persona> (<n>)` | The review produced findings for a persona you did not stage. | Nothing, if you disabled that persona on purpose. Otherwise, check that the persona's override line is in `.fullsend/review.yaml`. |
| `::warning::REVIEW_UX_ENABLED is no longer read; to turn off the UX reviewer, remove sub-agents/user-experience.md with a skills override (see docs/review.md)` | Your harness still sets `REVIEW_UX_ENABLED`. | Delete the variable. To turn off the UX reviewer, use the override in [Disable a persona](#disable-a-persona). |
| A line starting with `::error::Review result reported action=failure (reason: missing-context)` | The `correctness` persona is not staged. | Remove the override that disables or removes `sub-agents/correctness.md`. |
| Your custom persona never runs, and no finding carries its `dimension`. | `name` does not match the file name, `role: dimension` is missing, or `when` does not match the diff. | Fix `name` and `role`. Make `when` describe the change in the PR, or set `always: true`. |
| Your overrides have no effect, and the log has no `applying its file overrides` line. | `.fullsend/config.yaml` does not register `review.yaml`, or the skill key under `skills:` is not `skills/pr-review`. | Add the `agents:` entry from [Before you start](#before-you-start). Use the skill key exactly as shown. |
| `FAIL: schema validation error:` naming your category, with `at:` ending in `category` | Your persona used a category outside the closed list. | Use only categories from [`schemas/review-result.schema.json`](../schemas/review-result.schema.json) in `categories` and in the persona body. |

### Variables

| Variable | Description | Default | Valid values |
|----------|-------------|---------|--------------|
| `FULLSEND_FORGE` | Forge platform. Set automatically by the harness `forge.<platform>.env` section. | (set by harness) | `"github"`, `"gitlab"` |
| `FULLSEND_APP_SET` | GitHub App identity prefix used by the host pre-script to recognize the configured `<prefix>-review[bot]` author when verifying finding-id stamps in resolved threads. The workflow maps the repository variable explicitly; when unset, the organization-specific and shared review-bot identities remain recognized. This identifies the trusted bot record but does not replace resolver-role verification. | _(unset)_ | A configured GitHub App set prefix |
| `REVIEW_FINDING_SEVERITY_THRESHOLD` | Minimum severity for findings to include in the review. Findings below this level are filtered out at two independent stages (agent output and post-review processing) as defense-in-depth. Default is set in `harness/review.yaml` (`env.runner` and `env.sandbox`). | `low` | `info`, `low`, `medium`, `high`, `critical` |
| `FULLSEND_PERSONAS_FILE` | Path to the persona manifest the fullsend runner writes after staging skills, in the sandbox and on the host. Set by the runner, not configured by users. The skill uses the entries whose `skill` is its own directory name. When the manifest is unset, missing (an older runner), or has no such entries, the skill reads the roster from persona frontmatter. When it is unset, missing, or lists no personas, post-review drops nothing. See [Add, replace or disable a review persona](#add-replace-or-disable-a-review-persona). | _(set by runner)_ | A file path |
| `REVIEW_SKIP_AUTHORS` | Comma-separated list of forge usernames to skip review for. When a PR/MR is opened by a user in this list, the review dispatch exits early without running the agent. Set in `env.runner` in your harness YAML (consumed by the pre-script on the runner). | _(empty — all PRs/MRs are reviewed)_ | Comma-separated logins, e.g. `app/renovate,app/dependabot` |
| `REVIEW_PROTECTED_PATHS` | Comma-separated list of path prefixes the review agent treats as protected. PRs that modify files under these paths cannot be approved by the agent — only a human can grant approval. Default is set in `harness/review.yaml` (`env.runner` and `env.sandbox`); an unset value is a misconfiguration (fail-closed). Set to an empty string to deliberately disable protected-path enforcement entirely. When set to a value that parses to no valid paths (e.g. stray or consecutive commas), the script aborts (fail-closed) as a likely misconfiguration. The pre-script resolves the `env.runner` value with the same code the post-script enforces with and stages the result in `RUNNER_TEMP` for the agent's protected-path check (`/sandbox/workspace/protected-paths.json`); when nothing is staged, the agent treats every changed file as protected. | See [`harness/review.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/review.yaml) | Comma-separated path prefixes (e.g. `.github/,deploy/,manifests/`) |
| `REVIEW_RISK_ASSESSMENT_ENABLED` | Enables the risk assessment (GitHub only). When `true`, the orchestrator dispatches a risk-assessment sub-agent alongside the review dimensions. The sub-agent computes a composite 1–5 risk score from metadata signals, git history, and linked issue context. The post-script applies a `fs:review:risk/*` label, posts a sticky risk comment, and gates the review verdict when the score is at or above `REVIEW_RISK_VERDICT_THRESHOLD`. Set in `forge.github.env` in the harness — not in the top-level `env:` block, since the risk assessment scripts depend on the GitHub API and produce fabricated scores on other forges. | `true` (GitHub) | `"true"`, `"false"` |
| `REVIEW_CLOSE_ON_REJECT` | Whether the `reject` verdict closes the PR — see [Reject behavior](#reject-behavior). | `true` | `"true"`, `"false"` |
| `REVIEW_RISK_VERDICT_THRESHOLD` | Risk score threshold at or above which the review verdict is downgraded from `approve` to `comment`. Only active when `REVIEW_RISK_ASSESSMENT_ENABLED` is `true`. Scores ≥ threshold, missing scores, and degraded assessments all trigger the downgrade (fail-closed). Set in `forge.github.env` in the harness. Set to `6` to disable verdict gating (retains `fs:review:risk/*` label and comment while keeping informational-only scoring). | `4` | Integer `1`–`6` |
| `REVIEW_GIT_FETCH_DEPTH` | Controls clone deepening for git history analysis (risk assessment Tier 2). When set to `"0"`, the pre-script unshallows the target repo clone so the risk-assessment sub-agent can access full commit history. When unset and `REVIEW_RISK_ASSESSMENT_ENABLED` is `true`, defaults to `"0"` automatically — the Tier 2 sub-agent requires full git history. Set explicitly to any other value (e.g., `"1"`) to disable deepening even with risk assessment enabled (opts out of deepening). Not forwarded to the sandbox, so the post-script re-checks the checkout: a clone still shallow after a failed deepen is a degraded risk assessment and withholds auto-approval. Set in `env.runner` in harness YAML (consumed by the pre-script on the runner). | _(auto: `"0"` when risk assessment enabled, no deepening otherwise)_ | `"0"` to fully unshallow |
| `TIMEOUT_SECONDS` | Mirror of the harness `timeout_minutes`, in seconds, read by the `pr-review` skill to skip the challenger pass and write a result before the deadline (see [Time budget](#time-budget)). Set in `env.sandbox`; change it together with `timeout_minutes`. | `2700` | Seconds, equal to `timeout_minutes × 60` |
| `ANTHROPIC_DEFAULT_SONNET_MODEL` | Fleet-wide base pin for the `sonnet` alias on the Claude Code runtime, exported by [`env/gcp-vertex.env`](../env/gcp-vertex.env) (mounted by every harness). Claude Code resolves the alias itself — for the main model, the Agent tool's `model:` argument and sub-agent frontmatter — and a pinned alias is used as written with no startup fallback. Override it when your Vertex project does not serve the pinned id. With `opus` unpinned, a run that reaches the CLI with no `--model` defaults to this id; every harness here sets `model:`. | `claude-sonnet-5-5` | A Claude model id your Vertex project serves, set via `env.sandbox` in a `base:` overlay |

Override any variable by extending the harness file via a `base` reference and setting `env.runner` / `env.sandbox` in your custom harness YAML. `base` composition merges `env.runner`/`env.sandbox` per-key — child values override, everything else inherits from the base (ADR 0045, ADR 0055). Per ADR 0080 and ADR 0081, this harness-level override is the correct path; the CI workflow `env:` block is reserved for infrastructure plumbing, not agent behavior knobs like these.

When severity filtering removes all findings from a negative review verdict, the
verdict is downgraded to a comment (applying the `fs:review:manual-review` label).
The severity threshold is absolute — it applies to all findings regardless of
the `actionable` flag, respecting the user's configured threshold throughout.

Whenever severity filtering drops findings, post-review appends a notice to the
review body naming the configured threshold and the number of findings that were
not posted, so a filtered review is not mistaken for a clean pass. The count
comes from the same filter that drops the findings, so it always matches what
was posted. A review with nothing filtered is left unchanged.

On a verified re-review with a prior findings ledger, newly reported
`info`/`low` findings do not block the review or start a fix run. They may
remain visible in the posted review. Prior high/critical findings always
remain blocking, regardless of the configured posting threshold. A prior
medium finding blocks when it was explicitly marked actionable, or when its
actionable state is absent and the prior review was `request-changes`; an
explicitly non-actionable medium remains advisory. A legacy projection with
unknown prior action is held for a human and is not promoted into an
automatic fix loop. Carried actionable findings at or above the configured
threshold remain blocking. A prior `reject` verdict is also held for human
review and is never automatically promoted. This does not change the global
severity threshold or treat a missing finding as resolved.

### GitLab host validation

`gitlab-review-ops.lib.sh` validates `GITLAB_HOST` against `CI_SERVER_HOST`,
a GitLab CI predefined variable set automatically by the runner. Validation
fails closed when `CI_SERVER_HOST` is not set.

## How the agent works

The review agent follows the same pre-script / sandbox / post-script pipeline as the other agents.

1. **Pre-script** validates inputs, fetches PR metadata, and stages the resolved `REVIEW_PROTECTED_PATHS` list for the agent. It skips a push re-review of a cleanly approved PR whose changed file set is unchanged (see [Triggers](#triggers)). On a re-review, it also fetches current review-thread state, applies verified human dismissals to the prior-finding ledger, and discards the raw thread content before sandbox creation.
2. **Sandbox** — the agent runs the `pr-review` orchestrator skill. The orchestrator runs a security-triage pre-pass for large PRs, then dispatches the specialized dimension sub-agents in parallel (plus the risk-assessment sub-agent when enabled), each covering a distinct review dimension (correctness, security, intent & coherence, style & conventions, docs currency, user experience, and optionally cross-repo contracts — whichever personas are staged; see [Add, replace or disable a review persona](#add-replace-or-disable-a-review-persona)). Sub-agents run concurrently and return structured findings; on codex, at most four run at once, and the orchestrator starts the next as each one ends. The orchestrator collects, deduplicates, and synthesizes findings across dimensions, runs PR-level checks (scope authorization, protected paths), and produces a structured JSON review result. The agent cannot push files, edit code, or push — it is strictly read-only.
3. **Validation loop** — the output is checked against a schema. The review harness runs a single iteration (see [Time budget](#time-budget)), so a failed validation is not retried and the review is lost. Contract change: `finding.category` in `schemas/review-result.schema.json` is a closed enum (the dimension categories in `pr-review` `references/re-review.md` plus `protected-path`, `provenance-warning`, `scope-authorization-implicit`, `sub-agent-failure`), no longer any non-empty string. Anything that produces review results must emit only these categories. The `pr-review` orchestrator remaps stray dimensional categories in step 6b to limit this risk.
4. **Post-script** posts the review on the PR. On GitHub, it also resolves still-open review threads whose only comments are outdated inline comments authored by the review agent, so stale comments do not remain in the PR's unresolved-review state.
   On a re-review, on GitHub and GitLab, it also closes the thread of each prior finding this review settled. That means an effective `resolved_by_change` disposition with rationale and evidence, for an id this review does not report again, recorded in the written projection. `open` and `reclassified` findings keep their current thread open; only the older duplicate threads of `open` findings are resolved (see below).
   - **Matching:** a finding's threads are the ones whose first comment is a review-bot comment carrying exactly that id's `<!-- finding:f_... -->` stamp.
   - **Duplicate threads:** each review run posts an open finding again, so one id can own one thread per run. The current thread is the one whose first comment is strictly newer than every other thread of that id. Each older unresolved copy gets a reply linking the current thread, then is resolved. This applies to settled findings and to prior findings this review keeps `open`. A finding `reclassified` in this run keeps all its threads open: the post-script cannot confirm the new text describes the same concern, so a human can compare them; the next review that records the id `open` reconciles them. An open finding's current thread stays open, and its older copies are resolved only while that thread is still open when re-read just before: when an open finding's newest thread is already resolved (or is resolved or gone by then), the older open copies are left alone so the finding keeps an open thread. When the threads' first-comment times do not single out a newest one (a tie or a missing time), no thread is resolved.
   - **Acting:** the post-script re-reads each thread just before acting. It posts a reply (the rationale and evidence for a settled finding's current thread), then resolves the thread. The reply carries a hidden marker, so a rerun at the same head does not post it again. If the reply cannot be posted, the thread stays open.
   - **Left open:** human-owned matches, duplicates whose current thread is unclear, older open copies of an open finding whose newest thread is already resolved or cannot be re-read, open findings whose threads could not be listed completely (their older copies cannot be ruled out), threads anyone other than the review bot commented in, and threads read after the PR head moved. A separate comment posted after the review lists each of these, and any thread that could not be read, replied to or resolved, under **Finding threads left open** with a link and a next step. Resolved duplicates are listed under **Duplicate finding threads**.
   - **Concurrent runs:** a thread another run already resolved counts as done.
   - **Failures:** forge errors never fail the review.
   - **Ordering:** threads are replied to and resolved only after the review carrying the matching ledger is published. If posting the review fails, or exits as stale-head, no thread is touched and no notice is posted, so the published ledger and the threads never disagree; a later review settles them against that ledger.

On re-review, the sandbox receives a validated `fullsend:review-findings-v2` projection containing `action`, severity, category, file, optional line, id, optional `actionable`, optional `summary`, and an `{id, status}` disposition per prior id—not prior descriptions, remediation text, rationales, evidence, or review-thread bodies. `summary` is a short description of the concern, derived from the finding text when the id is first recorded and kept while the id is open or human-dismissed (resolved entries drop it): at most 160 printable ASCII characters, with no angle brackets or finding ids; the pre-script rejects the projection otherwise. The review agent receives it only as untrusted data, to tell a prior concern apart from a different defect at the same place before copying its id. A different defect at the same file and line gets a new id; the post-script copies a prior id onto a row without one only when the review gave that id no disposition. A human dismissal covers only the concern the reviewer dismissed. The review copies a dismissed id back only onto that same concern, reworded or recategorised included, and the post-script then leaves that finding out of the review while the dismissal thread's line is unchanged, unless the finding is high, critical, more severe than the dismissed one, `protected-path`, or `sub-agent-failure`. A finding at a dismissed place that does not carry the dismissed id, or whose dismissed entry has no `summary` (including entries recorded before dismissed entries kept one), or that shares its place with several dismissed ids, gets a new id and is posted, and the verdict counts it. Immediately before sandbox creation, the host fetches current thread state and marks eligible findings dismissed only when a verified write-or-higher human other than the PR author resolved a thread containing a trusted review-bot comment with the exact finding-id stamp. Unstamped thread comments stay open; path and line are not used as a fallback. A legacy marker without ids is assigned one before sandbox ingress. Resolved and human-dismissed findings stay in the projection with their anchor so they are recognised and not raised again. A null file retains PR-level category context without serving as a path or severity anchor. The pre-script continues to accept v1 markers for existing comments. Only GitHub `app-verified` re-reviews use file-backed records for remediation-candidate matching.

If you roll back to a pre-script that predates `summary`, it rejects a v2
marker containing that field. The next run performs a full review without
the prior ledger. The current pre-script also accepts older markers that
omit `summary`.

### Stacked and cherry-picked PRs

On GitHub, the author can declare an open PR in the same repository as a
dependency ("depends on #N", "stacked on #N"). Scoping requires a non-draft
dependency targeting the same base, with a verified current-head approval
from another reviewer with write access and an approved repository review
decision. The excluded prefix must cover that dependency's complete ordered
history: exact SHAs for stacks, or matching patches plus an identical net
diff for cherry-picks. Prefixes omitting later changes or reverts, reordered
picks, and unverifiable matches receive a full review.

Only after verification do non-security dimensions review the PR's own
commits. Security reviewers include custom personas declaring security
categories from the review taxonomy. Security inspection, protected-path checks, and PR-body defenses
cover the whole PR. Retries preserve the pinned full diff and restore full
review when verification fails; an unrecoverable artifact error stops the
review. Scoping does not impose merge ordering or prevent an approval under
the normal review criteria. The review body identifies the excluded commits,
dependency PR, and approved head. GitLab continues to review the full diff.
An existing finding on dependency code remains open at its original severity
until the finding is actually resolved; declaring the dependency does not clear it.

## Time budget

The runner gives the sandbox `timeout_minutes` (45 in
[`harness/review.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/review.yaml)) and kills it at the
deadline — no wrap-up, no partial result. The harness mirrors the same
value into the sandbox as `TIMEOUT_SECONDS` so the orchestrator can
budget its own tail.

### Where the time goes

A review is six phases, and only one of them scales with the PR:

| Phase | What happens | Typical |
|---|---|---|
| context | PR metadata, diff and PR-head files written to `/sandbox/workspace/` (a manifest marks each file `ok`, `too-large`, `binary`, `failed` or `unsafe`) | 1–2 min |
| dispatch | prompts composed; risk assessment + dimension sub-agents in one message, or in waves of up to four on codex | 3 min |
| dimensions | sub-agents review in parallel; `correctness` is the long pole | 4–13 min (grows with the diff) |
| synthesis | merge, de-duplicate | ~1 min |
| challenger | one sub-agent re-checks every finding | 2.5–6 min |
| assembly | `agent-result.json`, schema check | ~1 min |

A 51-line PR and a 5 700-line PR both spend 13–18 minutes on the fixed
part (every row above except the size-dependent share of `dimensions`), which is why the former 20-minute budget killed small PRs as
readily as large ones. A local run of this harness on a 29-file,
2 475-line PR (`fullsend run review --fullsend-dir <agents checkout>
--target-repo <clone at main> --env-file <env> --forge github
--no-post-script`) looks like this — on the old budget it would have
been killed at 20m0s with the challenger running:

```
  0m30s  AGENT_START recorded — TIMEOUT_SECONDS=2700, REMAINING=2580s
  1m26s  pr-head: 29 of 29 files in 3s
  2m–5m  prompts composed; 5 dimension sub-agents + risk assessment dispatched in one message
  7m00s  time check: Elapsed: 394s, Remaining: 2186s
  7m48s  risk-assessment done (1.0 min)
  8m24s  docs-currency done · 8m30s intent-coherence · 8m54s security · 9m12s style-conventions
 18m18s  correctness done (13.1 min — the long pole on this PR)
 19m00s  time check: Elapsed: 1130s, Remaining: 1450s → challenger dispatched
 23m54s  challenger done (3.7 min)
 25m00s  agent-result.json written, fullsend-check-output passed
 25m30s  ✓ Agent exited with code 0 (1532.8s) · ✓ Validation passed
```

### What happens at the deadline

Two checkpoints in the `pr-review` skill keep the run from ending with
nothing:

- With under 600 s left before the challenger pass, the challenger is
  skipped and a `low` finding says so (`time budget: <n>s
  remaining`). The review is still posted.
- With under 240 s left while dimension sub-agents are still running,
  the orchestrator writes a `failure` result with `reason: time-budget`.
  The post-script posts that as the review notice:

  ```
  ## Review

  **Reason:** time-budget

  This PR was NOT reviewed. Do not count this as an approval.
  ```

On codex, the orchestrator also checks the time before each wait on a
child. With under 240 s left, it stops the running children (it closes
them on a V1 parent and interrupts them on a V2 one) and writes the same
`time-budget` failure if any selected sub-agent has not finished. A
child still running 900 s after its spawn is stopped too. Unless
stopping it returns a result, it is final for its sub-agent, as is a
child that ends without one (errored, shut down, not found, or withheld
by the runtime): the skill's failure fallback for that sub-agent
applies, and the spawn is not retried. The challenger starts only once
every dimension sub-agent, and the risk assessment when enabled, has a
result or a failure, and the same 240 s check runs before each wait on
it; without its result, the review falls back to the findings merged
before the challenger, and a `low` finding says so. In the local V1
review runs the parent skipped the time-budget checks; see
[Runtime support](#runtime-support).

As soon as the PR is identified, the orchestrator writes a provisional
`failure` result with `reason: tool-failure`, and replaces it with the
real result at the end. If the session ends early after that point
(crash, kill, or stopping before the final write), the provisional
result is what validation finds. The post-script then posts a
`Reason: tool-failure` notice instead of posting nothing.

If no result file exists at all (the session ended before the PR was
identified), the workflow log ends with

```
  ⏳ Agent running (45m0s elapsed, 0s remaining)
  ! Agent exited with code -1
  ✗ Validation failed: FAIL: output/agent-result.json not found
  ! Skipping post-script: validation did not pass
Error: validation failed after 1 iteration(s)
```

and nothing is posted on the PR. The `dispatch / Review` check goes red;
it is not a required check. Re-triggering (`/fs-review`) re-runs from
scratch — do that only after the cause is understood (see below).

### Changing the budget

Override both keys together in a `base:` overlay — the skill's
checkpoints read `TIMEOUT_SECONDS`, the runner reads `timeout_minutes`:

```yaml
base: harness/review.yaml
timeout_minutes: 60
env:
  sandbox:
    TIMEOUT_SECONDS: "3600"
```

`validation_loop.max_iterations` is 1 on purpose: the runner cannot yet
tell a timeout from a schema failure
([fullsend-ai/fullsend#7042](https://github.com/fullsend-ai/fullsend/issues/7042)),
so a second iteration replays a killed review from scratch with no
memory of the first. Restore 2 with `feedback_mode: append` once that
lands.

### Troubleshooting

| Symptom | Cause | What to do |
|---|---|---|
| `validation failed after 1 iteration(s)` right after `Agent running (45m0s elapsed, 0s remaining)` | the deadline; usually a huge diff or a stalled sub-agent | check the transcript for which phase was running; raise the budget via the overlay above |
| review posted with a `low` finding `time budget: …` | challenger skipped to make the deadline | none — findings were still produced by the dimension sub-agents |
| failure notice `Reason: time-budget` | dimensions were still running at the deadline | the PR is larger than the budget; raise it or split the PR |
| failure notice `Reason: tool-failure` with no findings | the session ended before writing the final result, leaving the step 1 provisional result | check the transcript for the last phase reached; re-trigger with `/fs-review` |
| `The model claude-sonnet-… is not available` in the transcript, sub-agents re-dispatched | `ANTHROPIC_DEFAULT_SONNET_MODEL` not served by your Vertex project | see the variable table above |

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental), **codex** (experimental). On pi, each sub-agent runs with its own model, see [Fullsend pi docs](https://fullsend.sh/docs/runtimes/pi) on how to define a different model for a sub-agent.

On codex, review's sub-agents run as [native Codex children](https://fullsend.sh/docs/runtimes/codex#sub-agents), at most four at once, when both of these hold:

- harness security is on (`security.enabled`, the default);
- Codex resolves the parent model to [collaboration V1 or V2](https://fullsend.sh/docs/runtimes/codex#sub-agents) at its pinned version.

Even then, they do not in these cases:

- the parent model is a `gateway/` model;
- the parent is on V2 and a child model selects V2.

In every other case, the parent does the sub-agents' work itself, in one context.

The skill passes no `model`: a persona with its own entry in `agents[].subagents` runs on that model, and every other child on the run-level child model ([child models](https://fullsend.sh/docs/runtimes/codex#child-models)). The GitHub fleet workflows do not pass `FULLSEND_CODEX_SUBAGENT_MODEL`, so on that path set the run-level child model with `subagents.default` on the agent's `agents:` entry.

Review has run this way only locally, not through the fleet workflows:

- On a V1 parent, twice on macOS ([fullsend #6970](https://github.com/fullsend-ai/fullsend/issues/6970#issuecomment-6606379606)) and once on Fedora ([fullsend #6970](https://github.com/fullsend-ai/fullsend/issues/6970#issuecomment-6609114516)). In all three runs the parent skipped the time-budget checks before each wait and before the challenger ([fullsend #9657](https://github.com/fullsend-ai/fullsend/issues/9657)). In two of them a persona the skill selects did not run, and neither result said so ([fullsend #9073](https://github.com/fullsend-ai/fullsend/issues/9073), [fullsend #9657](https://github.com/fullsend-ai/fullsend/issues/9657)).
- On a V2 parent, once on macOS ([fullsend #9085](https://github.com/fullsend-ai/fullsend/issues/9085#issuecomment-6920231259)). The parent dropped findings the challenger kept ([fullsend #9657](https://github.com/fullsend-ai/fullsend/issues/9657)).

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/review.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/review.yaml)
