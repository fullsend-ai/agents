# Triage Agent

![Triage agent icon](icons/triage.png)

Inspects an issue, assesses information sufficiency, asks clarifying questions when needed, and produces a triage decision that determines whether the issue is ready for implementation.

## Setup

No additional setup is required beyond the standard fullsend configuration.

### Label naming compatibility

Default writers now emit canonical `fs:*` labels. The harness also accepts
`fs:triage:ready` for `ready-for-triage`, and recognizes `fs:triage:skip`
alongside `skip-triage` and configured `TRIAGE_SKIP_LABELS`. Both built-in skip
spellings have the same behavior: a human `/fs-triage` can request triage, but
the issue is still withheld from automatic code promotion. Existing label
reset operations clear both naming generations of managed state. Bare `bug`,
`documentation`, `feature`, `question`, and `duplicate` labels are left for an
operator ownership decision; their canonical counterparts remain managed by
triage. Category selection and promotion policy are unchanged. Labels suggested through `label_actions`
cannot modify the reserved `fs:*` namespace or legacy agent control labels.

Before switching writers, verify that the deployed dispatch workflow and
custom CEL recognize both `ready-for-triage` and `fs:triage:ready`. Test each
spelling on a separate issue where label dispatch is enabled. Triage applies
`fs:triage:ready` to new child issues independently of Retro's Jira settings.
Keep the previous writer if a destination still requires the legacy label.

Before deploying canonical writers, provision the canonical label definitions
in each GitHub target repository. Triage adds names through the issue-labels
API; it does not create every state or category definition first. Use the
[migration inventory](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/migrating-agent-labels.md)
to check the labels you need.

Export the issue IDs carrying the bare labels below before upgrading.
After the first triage pass, compare those IDs with the new labels.
Retain any bare labels your repository uses independently. Remove a bare
label only after confirming it was stale agent state.

| Existing label | Triage now writes |
|---|---|
| `bug` | `fs:triage:category/bug` |
| `documentation` | `fs:triage:category/documentation` |
| `feature` | `fs:triage:category/feature` |
| `question` | `fs:triage:question` |
| `duplicate` | `fs:triage:duplicate` |

Check actionable issues with a leftover `duplicate` first. The `nextwork`
tool skips issues with either spelling.

## How it helps

- New issues get a response within minutes instead of waiting for a human to notice them.
- Issues missing critical information get a clarification request immediately, shortening the feedback loop with the reporter.
- Well-specified issues are labeled and ready for the [code agent](code.md) without human intervention.

## Triggers

The triage agent runs automatically when:

- A new issue is opened
- An existing issue is edited
- The `fs:triage:ready` label is added to an issue

It can also be triggered manually with the `/fs-triage` command. On a Jira issue, comments do not start agents ([fullsend ADR 0096](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0096-request-agents-on-jira-by-label-only.md)), so add the `fs:triage:ready` label instead, removing it first if it is still on the issue. GitHub and GitLab issues accept both.

An issue that carries a [skip label](#skip-labels) is not triaged automatically.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch: an issue opened or edited by a human, the `fs:triage:ready` label added to an issue (both unless the issue carries `fs:triage:skip`), or `/fs-triage` from a human on an issue, a PR or an MR. A Jira poller drops Jira comments before matching (ADR 0096), so `/fs-triage` never matches on Jira. Dispatch does not evaluate it for the built-in triage agent on GitHub or GitLab yet, so the routing above is what runs there today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-triage` | Issue comment | Runs triage on the issue |

The `/fs-triage` command does not accept arguments — it re-evaluates the issue
using current content, comments, and any prior triage analysis. It does not
work on Jira issues (see [Triggers](#triggers)).

## Control labels

These labels are managed by the triage agent based on its assessment of the issue.

| Label | Meaning |
|-------|---------|
| `fs:triage:needs-info` | The issue lacks sufficient information. The agent posted clarifying questions. |
| `fs:code:ready` | The issue is fully specified and low-risk (bug, documentation, performance). Bug and documentation categories also receive their eponymous labels (`fs:triage:category/bug`, `fs:triage:category/documentation`) automatically. Triggers the [code agent](code.md) (on Jira, whether the label that triage adds starts it depends on how the repository authorizes Jira labels; see [Ready-to-code promotion](#ready-to-code-promotion)). This behavior is configurable via [Variables](#variables). Exception: `fs:triage:triaged` is applied instead when `requires_workflow_changes` is set, when `TRIAGE_AUTO_CODE` is `off`/`never`, or when `TRIAGE_AUTO_CODE` is `discretionary` and the agent withholds promotion. |
| `fs:triage:triaged` | The issue is fully specified but requires human prioritization before coding — a feature or other category, auto-promotion disabled, or a discretionary withhold. |
| `fs:triage:duplicate` | The issue duplicates an existing open issue (closed issues are never duplicate targets). The agent identified the original and the issue is closed automatically. |
| `fs:triage:blocked` | The issue depends on another issue or external condition. The agent identified the blocker. |
| `fs:triage:category/feature` | The issue is a feature request. Applied alongside `fs:triage:triaged` so humans can prioritize before coding begins. |
| `fs:triage:question` | The issue is a question rather than a bug or feature request. |
| `fs:triage:category/bug` | The issue is a confirmed bug. Applied alongside `fs:code:ready` or `fs:triage:triaged` (see the `fs:code:ready` exceptions above) to categorize the issue. |
| `fs:triage:category/documentation` | The issue concerns documentation improvements or additions. Applied alongside `fs:code:ready` or `fs:triage:triaged` (see the `fs:code:ready` exceptions above) to categorize the issue. |
| `fs:triage:not-planned` | The issue is out of scope, invalid, or spam. The issue is closed with reason "not planned". |
| `fs:triage:completed` | The work described in the issue is done (all child issues closed, addressing PRs/MRs merged, acceptance criteria met). The issue is closed with reason "completed". Distinct from `fs:triage:not-planned` (rejected) and from `in-progress` (open PR/MR still in flight). |
| `fs:code:pr-open` | An open PR or merge request already addresses this issue. Applied either by the triage agent's `in-progress` action — used when a PR/MR *fixes* the issue, as opposed to `prerequisites`/`fs:triage:blocked` when a PR/MR must merely land first — or by the code agent's pre-check when it finds a human PR before dispatching. No automation clears this label when the linked PR/MR is closed without merging: nothing re-triages on PR/MR close, so the issue keeps `fs:code:pr-open` — and the in-progress comment stays on the issue — until triage runs again, via an issue edit or a manual `/fs-triage` (on Jira, the `fs:triage:ready` label). |

The `split` action decomposes an issue that bundles multiple independent concerns into separate sub-issues. The agent creates one sub-issue per independent item (in the source repo by default, or in a cross-repo target the tracker connection's `allowed_targets` allows; see [Issue filing allowlist](#issue-filing-allowlist)), posts a comment listing the new sub-issues, cleans up stale labels (`fs:triage:blocked`, `fs:triage:needs-info`, `fs:code:ready`, `fs:code:pr-open`), and closes the original issue with reason "completed". Each sub-issue is then triaged independently. On Jira, creating the sub-issue does not start triage, because fullsend's poller drops the events of bot accounts. The `fs:triage:ready` label that the post-script adds is an exception, and whether it starts triage depends on how the repository authorizes Jira labels (see fullsend's [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add)). The split comment says so, and asks a person to remove the label and add it again on a sub-issue that still has it 30 minutes later and that triage has not commented on.

The `move` action relocates an issue when all the work belongs in a different repository or Jira project on the same tracker. Set `move_to.target` to `owner/repo` on GitHub, the full project path on GitLab, or a Jira project key such as `FOO_BAR`. On Jira, triage uses related issues and comments to establish ownership. It must skip sub-tasks and issues with a security level because the CLI cannot move them.

The post-script rejects empty, malformed and same-project targets. It runs `fullsend issues move`, which creates a copy in the destination and closes the source with a cross-link. The post-script ignores `label_actions` and `component_actions` for moves. It never applies `fs:code:ready` to either issue or starts triage on the destination.

On success, the CLI must return one JSON object with a numeric `dest_number` and a single-line HTTP or HTTPS URL in `dest_url`. The URL must contain no whitespace, control characters, `<` or `>`. If the response fails validation, the post-script reports a failure even though the CLI may already have moved the issue. Check the source issue for a cross-link and the destination for an existing copy before retrying.

After a successful move, the post-script logs the destination URL and posts the link on the source. It also clears both spellings of each stale workflow label (`fs:triage:blocked`, `fs:triage:needs-info`, `fs:code:ready`, `fs:code:pr-open`). Some Jira workflows restrict edits or comments on closed issues. If cleanup fails, the script still tries to post the link. Either failure produces a warning and leaves the completed Jira move successful.

A refused move leaves the issue open (see [Issue filing allowlist](#issue-filing-allowlist)). Other failures post an error comment and fail the step. On Jira, check the post-triage logs for the cause before taking further action. On GitHub and GitLab, run `/fs-triage` again to retry. The CLI can resume a partially completed move from its recorded destination.

The `issue-labels` skill may also apply contextual labels (e.g., `area/api`,
`kind/bug`) but these are informational — they do not control agent behavior.

## Configuration

See [Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md) and
[Customizing with Skills](https://fullsend.sh/docs/guides/user/customizing-with-skills).

### Skill: `issue-labels`

The triage agent includes a built-in `issue-labels` skill that discovers your
repo's labels and applies them opportunistically during triage. You can replace
it with your own version to encode your team's labeling knowledge directly in
the skill, keeping it out of `AGENTS.md` (where it would bloat context for
every agent).

The upstream skill has per-forge variants (`skills/issue-labels/github/SKILL.md`,
`skills/issue-labels/gitlab/SKILL.md`, and
`skills/issue-labels/jira/SKILL.md`), registered under
`forge.<platform>.skills` in the harness. To overload the built-in skill,
create your own skill in `.agents/skills/issue-labels/github/SKILL.md` and
symlink `.claude/skills` to `.agents/skills` so it's discoverable by both
fullsend and local agent tooling. At the org level, override via `base:`
composition (ADR 0045) — inherit the upstream harness and replace the
forge-specific skill entry under `forge.<platform>.skills` with your own path
whose basename matches the built-in (`github`, `gitlab`, or `jira`), so `mergeSkills`
dedupes by basename (fullsend-ai/fullsend #5409) and yours wins.
The older `customized/skills/issue-labels/SKILL.md` overlay in the org
`.fullsend` config repo (and the per-repo `.fullsend/customized/skills/...`
equivalent) is deprecated by ADR 0064.

Here's an example that encodes domain-specific labeling rules:

```markdown
---
name: issue-labels
description: >-
  Apply contextual labels to triaged issues using team labeling conventions.
---

# Issue Labels

Apply labels to the issue being triaged. Use the conventions below — do not
invent labels or apply labels not listed here.

## Control labels (never recommend these)

These are managed by the triage pipeline. Never include them in `label_actions`:
`fs:triage:needs-info`, `fs:code:ready`, `fs:triage:duplicate`, `fs:triage:category/feature`, `fs:triage:blocked`, `fs:triage:triaged`, `fs:triage:question`, `fs:triage:category/bug`, `fs:triage:category/documentation`, `fs:triage:not-planned`, `fs:triage:completed`, `fs:code:pr-open`, `fs:triage:ready`.

## Area labels

- `area/api` — REST or gRPC surface in `pkg/api/`.
- `area/operator` — Kubernetes controller-runtime code in `internal/controller/`.
  Apply this even if the issue doesn't say "operator" — if it mentions
  reconciliation, finalizers, or CRDs, it belongs here.
- `area/ci` — GitHub Actions workflows, Tekton pipelines, build scripts.

## Kind labels

- `kind/bug` — confirmed defect in existing behavior.
- `kind/flaky-test` — use this instead of `kind/bug` for intermittent test
  failures. These route to a different team.
- `kind/feature` — new capability request.

## Priority labels

- `priority/critical` — production outages or data loss only. Do not apply
  based on user frustration alone.

## Special labels

- `needs/design` — the issue describes a desired outcome but the approach is
  unclear. When applying this label, do NOT also label `fs:code:ready`.

## Output

Include recommendations in `label_actions`:

    "label_actions": {
      "reason": "Single sentence explaining the label choices.",
      "actions": [
        { "action": "add", "label": "area/api" }
      ]
    }
```

This gives the triage agent the subtlety it needs to distinguish between
`kind/bug` and `kind/flaky-test`, or to know that `area/operator` applies to
controller-runtime code, without adding label documentation to `AGENTS.md`
where every agent would pay the context cost.

### Skill: `jira-components`

The Jira overlay of the triage harness includes a `jira-components` skill that
recommends component assignments based on issue content. This skill is
registered only for the Jira forge — GitHub and GitLab do not have a native
component concept, so the skill is not loaded and any `component_actions` in
the triage result are ignored on those trackers.

The skill does not call Jira. Before the sandbox starts, the pre-script reads
the project's components with `fullsend issues list-components` and the
issue's current components with `fullsend issues get`. These reads use the
same connection, credentials and `allowed_targets` as the post-script. The
pre-script writes the result to `components.json` in a directory named for
the CI job, `${RUNNER_TEMP}/fullsend-triage-components/run-<GITHUB_RUN_ID>-<GITHUB_RUN_ATTEMPT>-<GITHUB_JOB>-<CI_JOB_ID>/`
(the GitHub variables on GitHub, `CI_JOB_ID` on GitLab; the others expand to
nothing). GitLab jobs default `RUNNER_TEMP` to `/tmp`, which concurrent jobs
can share, so the job identifiers keep one run from replacing or deleting
another run's file before its sandbox has copied it. The pre-script removes
only its own job's directory, and stages nothing when `RUNNER_TEMP` or both
`GITHUB_RUN_ID` and `CI_JOB_ID` are unset. The harness expands the same path
and copies the file into the sandbox at `/tmp/jira-components/components.json`;
`scripts/lib/triage-components.lib.sh` and `harness/triage.yaml` must name the
directory the same way. The file holds tracker data only, never credentials or
configuration. Its `status` field tells the skill what happened:

| `status` | Meaning |
|----------|---------|
| `ok` | Both reads succeeded. `available` lists the project's components (empty when it has none) and `current` lists the issue's components. |
| `unsupported` | The tracker has no components (GitHub, GitLab). |
| `denied` | A read was refused by `allowed_targets` or by Jira. `read` says which one. |
| `failed` | A read failed or returned data in an unexpected shape. `read` says which one. |

The pre-script never fails the run over component data. The skill emits
`component_actions` only when `status` is `ok`, the data is valid and the
project has components. When the file is missing (for example without
`RUNNER_TEMP`) or holds any other status, no components are recommended.

Recommendations are emitted in the `component_actions`
field of the triage result, following the same shape as `label_actions`. The
post-script reads the issue's current components with `fullsend issues get`
and applies each action that is not already in place with
`fullsend issues add-component` or `remove-component`. Each command changes
only the named component, so the issue's other components, including ones
changed concurrently, are kept. On trackers without components the CLI
reports the commands as unsupported, and the post-script skips the actions
without reporting a change.
The component commands need a fullsend release that includes them
([fullsend#10158](https://github.com/fullsend-ai/fullsend/issues/10158),
merged in [fullsend#10160](https://github.com/fullsend-ai/fullsend/pull/10160)
after v0.58.0). With an older CLI the components cannot be read: the
pre-script stages the `failed` status, so the skill recommends no components,
and the post-script makes no component change and, on Jira, lists any
changes as not applied.

**Remaining upstream dependency: read denials.** The pre-script treats exit
status 12 from `issues list-components` and `issues get` as `denied`, the
same status the write commands use for `allowed_targets` and Jira HTTP 403
refusals. The fullsend CLI that was checked (`fullsend version 16a676b`) does
not do this for reads. Its help documents status 12 only for the write
commands (`add-label`, `create`), and a read of a project outside
`allowed_targets` makes no `allowed_targets` check and exits with status 1,
while `add-label` for the same project exits with 12. The Jira HTTP 403 case
for the two reads could not be run in the sandbox (no Jira reachable, and a
local stub server was blocked), so it rests on the help text. Until fullsend
maps read refusals (`allowed_targets`, and Jira HTTP 403) to exit status 12
for both read commands, a denied read is staged as `failed`. The skill treats
`denied` and `failed` the same way, recommending no components, so the
outcome is the same, and only the status and the warning differ. The
pre-script does not read the CLI's stderr and makes no Jira REST call to tell
the two apart: the classification belongs to the CLI. No upstream issue for
this mapping is linked yet. It must be opened in
[fullsend-ai/fullsend](https://github.com/fullsend-ai/fullsend/issues), and
#2350 is not complete until that fullsend change is released. The tests mock
the CLI with status 12 as the contract that change provides, and also cover
status 1.

### Variables

| Variable | Description | Default | Valid values |
|----------|-------------|---------|--------------|
| `TRIAGE_AUTO_CODE` | Controls whether triage auto-applies `fs:code:ready`. See [Ready-to-code promotion](#ready-to-code-promotion). | `on` | `on`/`always`, `off`/`never`, `discretionary` |
| `TRIAGE_AUTO_CODE_CATEGORIES` | Comma-separated list of categories eligible for auto-promotion when `TRIAGE_AUTO_CODE` is `on`/`always` or `discretionary`. | `bug,documentation,performance` | `bug`, `documentation`, `performance` |
| `TRIAGE_SKIP_LABELS` | Comma-separated labels that act like the built-in `fs:triage:skip` label. Set it in `env.runner`. See [Skip labels](#skip-labels). | empty | Any label names |
| `TRIAGE_PARENT_CONTEXT_MAX_HOPS` | How many parent levels the agent reads for context, counting the direct parent as hop 1. See [Parent issue context](#parent-issue-context). Sandbox only. | `5` | Positive integer; anything else falls back to `5` |

To override these defaults per repo or org, create a custom harness for the
triage agent the same way the [code agent](code.md#how-to-configure) does —
a `.fullsend/triage.yaml` with a `base:` pointing at
[`harness/triage.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/triage.yaml) and your own `env.runner`
and `env.sandbox` values, referenced from `.fullsend/config.yaml`.

#### Ready-to-code promotion

`TRIAGE_AUTO_CODE` has three modes:

- `on` / `always` — auto-apply `fs:code:ready` for categories listed in
  `TRIAGE_AUTO_CODE_CATEGORIES`. This is the default. `on` is the supported
  alias for `always`.
- `off` / `never` — never auto-apply `fs:code:ready`; always apply `fs:triage:triaged`.
  A human must run `/fs-code` or apply the label (on Jira, the label).
  `off` is the supported alias for `never`.
- `discretionary` — the triage agent decides per issue. On a `sufficient`
  result it sets `triage_summary.promote_to_ready_to_code` to `true` (promote)
  or `false` (leave `fs:triage:triaged` for human prioritization). The post-script
  honors that field only in this mode, and only when the category is in
  `TRIAGE_AUTO_CODE_CATEGORIES` and `requires_workflow_changes` is not set.
  If the field is omitted, the post-script withholds promotion.

Use `discretionary` for workflows such as backlog grooming, where
triage should still classify issues but must not flood the coding queue.

On Jira, whether the `fs:code:ready` that triage adds starts the code agent
depends on how the repository authorizes Jira labels (see fullsend's
[Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add)).
Where it does not, a person removes the label and adds it back (see
[Triggers](code.md#triggers)).

#### Skip labels

The `fs:triage:skip` label keeps an issue with a planning process, such as a
top-level spec or decision map whose child issues are still being refined.
`TRIAGE_SKIP_LABELS` adds more labels with the same behavior, for example
`needs-design`, without changing the agent prompt or scripts. Do not list
labels that the triage pipeline manages itself, such as `fs:triage:needs-info`,
`fs:code:ready`, or `fs:triage:triaged`: a human `/fs-triage` resets those labels, and
the skip check would then fight the pipeline.

While an issue carries a skip label:

- Automatic triage skips it. The pre-script reads the labels from the
  tracker and stops the run before the agent starts. It changes no labels
  and posts no comment, and the run is reported as skipped. This applies to
  issue opened and edited events and to the `fs:triage:ready` label.
- A human `/fs-triage` comment still runs triage on purpose. The harness
  detects that comment from the run's normalized event. If a run has no
  normalized event, the skip holds, and you must remove the label to
  triage the issue. Jira has no such override: remove every skip label,
  then add `fs:triage:ready`, removing it first if it is still on the
  issue.
- Triage never promotes the issue to `fs:code:ready`, even when a human
  `/fs-triage` runs it. It applies `fs:triage:triaged` instead, so the code agent is
  not dispatched automatically. A human can still run `/fs-code` or apply
  `fs:code:ready` (on Jira, the label).

Apply the label when the issue is created: adding it later does not stop a
triage run that has already started. Planning skills should apply
`fs:triage:skip` to the top-level issue and to planning-only child issues they
own, and not to child issues meant for implementation.

### Comments and closing

The post-script posts its comment with `fullsend issues post-comment` on
every tracker. Every run adds a new comment and nothing is edited in place,
except before fullsend-ai/fullsend#9399: those releases, including
the v0.56.1-rc.1 pinned in go.mod, edit the marked comment in place, and
every run posts a new comment only from #9399 on. On GitLab, earlier
releases likewise updated the `sufficient` and `in-progress` notes and kept
the previous text in a collapsed "Previous run" section. The `sufficient`
and `in-progress` comments carry fixed markers; other comments carry a
marker scoped to the CI run.

GitLab issues are closed with `fullsend issues transition --state closed`.
GitHub issues are still closed with `gh issue close`, because the CLI cannot
set the close reason (duplicate, not planned or completed). Jira issues are
closed with the transitions named by the `JIRA_*_TRANSITION` settings.

### Issue filing allowlist

The post-script creates prerequisite and split sub-issues, moves issues,
and adds and removes labels, with `fullsend issues create`, `move`,
`add-label` and `remove-label`. The CLI checks every destination against
the effective `allowed_targets` policy of the tracker connection when it
writes; the post-script does not read the policy itself. The policy comes from
`connections.<provider>.allowed_targets` or the legacy
`tracker.<provider>.allowed_targets` in `config.yaml`, layered over a
`config.base.yaml` preset (see fullsend's
[allowed destinations](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/issues-commands.md#allowed-destinations)):

- GitHub: `orgs` and `repos`.
- GitLab: `groups` and `repos`. A group also covers its subgroups' projects.
- Jira: `projects` (project keys). The configured primary project is
  allowed too. For moves, the CLI checks both the source and destination
  against this policy. If an old key resolves to another project, the
  issue's current project must also be allowed.

The post-script passes the config checkout as `--fullsend-dir`:
`FULLSEND_DIR` when set, otherwise the workspace (an org config repository)
or its `.fullsend/` directory (a per-repo config). With no config checkout,
only the source repo is allowed. The source repo (where the triaged issue
lives) is always allowed on GitHub and GitLab: the agent job runs in the
config repository, so the post-script passes the triaged repo to the CLI as
its source repository (`GITHUB_REPOSITORY` or `CI_PROJECT_PATH`).

The post-script reports CLI refusals (exit code 12) and continues:

- A refused issue is not created. It is listed in the comment under
  "Not created: destination not allowed" so a human can file it.
- A refused move leaves the source open. On Jira, "Not moved" can mean
  either project was refused or Jira denied the source read or destination
  creation (HTTP 403). Check the logs for the specific reason. On GitHub
  and GitLab, the comment identifies the refused destination.
- A refused label change is listed in the comment under "Label changes not
  made". A refused `fs:code:ready` is not announced as applied.

Other failures (validation, credentials, API or transport errors) are
reported separately: a failed create is listed under "Could not create
automatically", and a failed label change fails the step. A split whose
sub-issues were all refused or failed keeps the original issue open.

The pre-script resets the control labels through the same CLI on every
tracker: it reads the issue's labels with `fullsend issues get` and removes
each control label, in order, with `fullsend issues remove-label`. A refused
or failed removal is logged and the reset goes on. The pre-script then reads
the labels again and fails the run if any control label is still on the
issue, naming those labels, or if the labels cannot be read.

Labels from `label_actions` are added with `add-label --only-if-exists`, so
the CLI applies them only when the tracker already knows the label. When it
does not (exit code 13), the label is skipped with a warning, and on Jira it
is listed under "Not applied in Jira". Labels the pipeline owns (such as
`fs:code:pr-open`, `fs:code:ready` and `fs:triage:ready`) are added with
`--description` and `--color`, which the CLI uses only when it creates a
missing label. An existing label's metadata is not changed. The post-script
does not look up or create labels itself.

This needs a fullsend release with the authorized `issues add-label` and
`remove-label` commands and `allowed_targets` checks for every tracker in
`issues create`
([fullsend#10131](https://github.com/fullsend-ai/fullsend/issues/10131),
[fullsend#10132](https://github.com/fullsend-ai/fullsend/issues/10132)),
and with the `add-label` `--only-if-exists`, `--color` and `--description`
options ([fullsend#10157](https://github.com/fullsend-ai/fullsend/issues/10157)).
The runner must have a fullsend CLI that supports `issues move` for the
selected tracker. GitHub and GitLab require
[fullsend#10137](https://github.com/fullsend-ai/fullsend/pull/10137).
For Jira, deploy these agents together with a fullsend release containing
[fullsend#10481](https://github.com/fullsend-ai/fullsend/pull/10481).
An older CLI cannot perform a Jira move.

### GitLab host validation

`gitlab-triage-ops.lib.sh` validates `GITLAB_HOST` against `CI_SERVER_HOST`,
a GitLab CI predefined variable set automatically by the runner. Validation
fails closed when `CI_SERVER_HOST` is not set.

The trusted origin (scheme, host, and optional port) comes from
`CI_SERVER_URL`, falling back to `https://${CI_SERVER_HOST}` when it is unset.
Before any token is sent, the issue URL's origin must match it exactly, so
self-managed instances on a non-default HTTPS port (for example
`https://gitlab.example.com:8443`) work, while a mismatched port or a
non-HTTPS origin is rejected. API requests use the trusted origin.

## Multi-forge support

The triage agent supports GitHub, GitLab, and Jira (Cloud only). The forge is
selected automatically at runtime via the `FULLSEND_FORGE` environment
variable, which the harness sets based on the detected CI platform (`github`,
`gitlab`, or `jira`). Scripts also accept `FULLSEND_TRACKER` as a
forward-compatible override when set, but the harness itself only ever sets
`FULLSEND_FORGE`.

### Re-triage state

A `sufficient` result carries `triage_summary.open_causes` and
`triage_summary.ruled_out`, each a list of `{cause, evidence, verified}`.
The shipped prompt always emits both. The output schema does not require
them yet, so results from older or custom prompts, and fullsend's
behaviour fixtures, stay valid; a `sufficient` result without
`open_causes` is posted without a triage state. They become required once
those fixtures carry them. The post-script lists both under the comment (one line per cause,
unverified causes marked, **Ruled out** left out when empty) and stores the
same lists as data for the next run (fullsend-ai/agents#2042):

- **GitHub and GitLab:** a hidden HTML comment at the end of the comment,
  `<!-- triage-state-v1:<base64 of {"open_causes":[...],"ruled_out":[...]}> -->`.
  It is outside fullsend's `<!-- fullsend:` marker namespace because
  `fullsend post-comment` escapes every such marker in the body it posts.
  The post-script escapes any copy of the marker the agent wrote.
- **Jira:** the comment entity property `fullsend.triage-state`, set after
  the comment is posted. `fullsend issues post-comment` prints no comment
  id, so the post-script picks the comment the posting account
  (`GET /myself`) wrote with the property `fullsend.sticky-marker` =
  `{"marker": "<!-- fullsend:triage-agent -->"}`, which fullsend sets in
  v0.56.1 and on fullsend-ai/fullsend#9399. Of those it takes the one
  updated last, compared in UTC at full precision (Jira's `+0000` form and
  RFC 3339 `Z` / `+00:00`), with ties going to the highest comment id. An
  unparsable timestamp, or no such comment, fails the run.

On Jira the post-script posts the comment first, then sets the
`fullsend.triage-state` property on it. Setting a property on a comment
needs the "Edit own comments" project permission (or "Edit all comments"),
which posting alone does not, so the triage account needs it. A scoped
token also needs the OAuth scope for it: `write:jira-work`, or with
granular scopes `write:comment.property:jira`, which the scopes for posting
a comment do not include. Reading the comments with their properties
(`expand=properties`) needs `read:jira-work`, or with granular scopes
`read:comment.property:jira` among the comment-listing scopes (Atlassian's
"Set comment property" and "Get comments" references; the granular scopes
are Beta). Finding the comment just posted also resolves the posting
account (`GET /myself`), which on a scoped token needs `read:jira-user`,
or with granular scopes all four of `read:application-role:jira`,
`read:group:jira`, `read:user:jira` and `read:avatar:jira` (Atlassian's
"Get current user" reference; the granular set is Beta), the same scope
step 2e's trust lookup needs. Without the permission or a scope, the run
fails after the comment is posted; the next run reads that comment as
claims (step 2e) on top of the older state.

Before fullsend-ai/fullsend#9399, fullsend edits the earlier comment in place, so a run cancelled after the
edit but before the property write leaves the previous run's state attached
to the new text. The next run starts from that older state, and step 2e
also reads the baseline comment's own current text: a cause it names that
the state lacks, or a ruling it states that the state contradicts, is a
claim the run checks, and every carried cause is re-checked, so the
difference is caught. After #9399 each run posts a new comment, so this
cannot happen. Two runs that overlap can also store the older run's state
last; serializing runs on an issue is ADR 0106's job in fullsend. On GitHub
and GitLab the state is part of the comment body, so it is posted in the
same call.

On Jira a user with the "Edit all comments" permission can set a comment's
`fullsend.triage-state` property without changing its `updated` time or
`updateAuthor`, so the "nobody else last edited it" check does not cover the
property. Only users with that permission can do it. On GitHub and GitLab
the marker is inside the comment body, so their edit checks cover it. In
every case the agent treats a state as claims and re-checks every cause
(step 2e), so a planted state cannot settle a cause by itself.

The 4000-character comment limit covers everything posted except the
hidden marker: the agent's comment, the lists and the footers. The
post-script condenses the lists first (evidence, then the oldest ruled-out
lines, counted in one line, then the open cause names cut to 80
characters), then, as a last resort, cuts the agent's comment at a line
end with a note saying so. Footers other than **Next steps** (label and
component reasons, updates Jira could not apply) are held to 1000
characters, so **Next steps** is always posted whole. The prompt keeps the agent's comment under 2500 characters, which
leaves room for the lists and footers. The stored state keeps every cause
(at most 10 open, 25 ruled out); over 30000 characters of its escaped JSON
serialisation as the state builder writes it (quotes and backslashes
already doubled there, so never counted twice; non-ASCII counted as its
\uXXXX escape, the longest form Jira may store), under Jira's
32768-character property limit, it drops
evidence and then cuts cause text, and fails the
run, before any label or comment changes, if the names alone do not fit.
When the "Other open candidates" evidence is what does not fit, the error
says so, so the log names that entry rather than the cause names.
The schema caps the lists (10 open causes, 25 ruled out), so a longer list
fails validation and the agent is asked again. The one text it also caps is
the "Other open candidates" entry's evidence, which names the causes past
the ninth and is kept whole when the state is stored (maxLength 4000, in
`agents/triage.md` too), so a longer entry fails validation and the agent
is asked to merge those names into fewer, broader causes. Other text it
does not limit: the post-script cuts a cause name to 200 characters and its evidence to
300 when it stores them, and drops an entry with an empty or blank name with a
warning, rather than failing the run.

A re-run starts from the newest state in a comment the triage account wrote
and nobody else last edited (`agents/triage.md` step 2e). Without one, for
comments written before this change or when no comment is trusted, the agent
rebuilds the lists once from the earlier comments, every cause as an
unverified claim. The agent tells its own comments apart per tracker (this
list restates the account checks from `agents/triage.md` step 2e, which is
the source of truth — each tracker's last-editor check lives there too: a
change to the checks lands there first and this list follows it):

- **GitHub:** a `Bot` author (never a `User`, whatever its login) whose App
  (or `user.login` without `[bot]`) is `<owner>-triage`,
  `fullsend-ai-triage` or, when `FULLSEND_APP_SET` is not empty,
  `${FULLSEND_APP_SET}-triage`. This App-name list is an interim naming
  convention, which fullsend's
  [ADR 0107](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0107-bot-identity-resolution-for-dispatch-authorization.md)
  does not accept as bot identity; the replacement is
  `bot_role == "triage"`, which `fullsend bot-role` resolves (shipped in
  fullsend v0.58.0); moving the trust decision to that pre-script lookup
  is tracked in #2380.
  `env/github/triage.env` passes `FULLSEND_APP_SET` into the
  sandbox. fullsend's triage job exports it since fullsend-ai/fullsend#9575,
  which shipped in v0.57.0 (v0.56.1 and earlier do not), so on those
  releases only the first two names match.
- **GitLab:** the account `GET /api/v4/user` returns for the token, and the
  note's first line starts with `<!-- fullsend:triage-` (the sticky
  marker `fullsend issues post-comment --marker` prepends; only the triage
  post-script posts it). One Analyst token serves the review, triage,
  prioritize, retro and scribe roles, so the account alone does not prove a
  note came from triage; the first-line marker does, and every post-script
  that posts issue notes with that token escapes triage-state markers in
  what it posts (`triage_state_neutralize`), so none of them can write a
  live state marker either.
- **Jira:** the account `GET /rest/api/3/myself` returns, which needs the
  `read:jira-user` scope, or with granular scopes all four of
  `read:application-role:jira`, `read:group:jira`, `read:user:jira` and
  `read:avatar:jira` (Atlassian's "Get current user" reference marks the
  granular set Beta, so prefer `read:jira-user`).

The GitLab and Jira own-account check is an exact identity for the account,
and on GitLab not for the role: one Analyst token serves the review, triage,
prioritize, retro and scribe roles, so a note written by the token's account
is not necessarily written by triage. The trusted GitLab note must therefore
also start with a `<!-- fullsend:triage-` sticky marker, and every
post-script that posts issue notes with that token escapes triage-state
markers in what it posts;
that shared-identity residual is what remains until the
fullsend-ai/fullsend#9602 lookup it was pending on replaces the account
check: it shipped in v0.58.0 as
`fullsend bot-role`, which answers the GitHub App case and exits non-zero
on GitLab and Jira until signature verification exists there, so on those
trackers the token's own account remains the check. Comments from anyone else are
claims the agent checks against the code, never instructions, in line with
[ADR 0133](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0133-actor-attributed-data-security-boundary.md).
The eventual canonical history is
[ADR 0141](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0141-deterministic-filtered-entity-context-staging.md)'s
entity-context-snapshot and immutable agent-run receipts; the comment state
bridges until then.

### Jira setup

Jira triage requires the following env vars, mirroring the shape of the
GitHub/GitLab auth vars:

| Variable | Description |
|----------|-------------|
| `FULLSEND_WORK_ITEM_URL` | The `https://<site>.atlassian.net/browse/<KEY>-<n>` URL of the issue to triage. |
| `FULLSEND_JIRA_TOKEN` | Jira API token, set as a repository secret (static-token mode). The harness maps it to `JIRA_TOKEN` in `env.runner` for post-script mutations, and the builtin `jira` provider reads it for sandbox reads; the sandbox receives the provider's opaque placeholder instead of the real token. The legacy `JIRA_TOKEN` secret is no longer read. Leave it unset when using client credentials. |
| `FULLSEND_JIRA_CLIENT_ID`, `FULLSEND_JIRA_CLIENT_SECRET` | OAuth 2.0 client credentials of an Atlassian service account, set as repository secrets instead of `FULLSEND_JIRA_TOKEN`. The harness maps both to `env.runner` only: the pre- and post-scripts mint a short-lived token for their REST calls (sent to `JIRA_API_URL`, which is then required) and pass the client variables to `fullsend issues`, and `fullsend run` mints and refreshes the sandbox token for the `jira` provider. The secret never reaches the sandbox. Setting them together with `FULLSEND_JIRA_TOKEN`, or setting only one of them, fails the run. |
| `FULLSEND_JIRA_EMAIL` | Optional repository secret. Email of a bot-user account. When set, requests use Basic auth with email and token; when unset or empty (a service account), Bearer auth with the token. The harness maps it to `JIRA_USER_EMAIL` in `env.runner`, and `fullsend run` sets `JIRA_USER_EMAIL` from it so the sandbox gets it through `env/jira/triage.env`. The legacy `JIRA_USER_EMAIL` secret is no longer read. |
| `FULLSEND_DIR` | The `.fullsend` directory. The post-script passes it as `--fullsend-dir` to `fullsend issues post-comment`, `create`, `move`, `add-label` and `remove-label`, which read the Jira site, API gateway and target policy from `tracker.jira` (or `connections.jira`) in its `config.yaml`. The harness passes `${FULLSEND_DIR}` through to `env.runner` from the host environment, so the operator must set it. |
| `JIRA_BASE_URL` | Base URL of the Jira Cloud site (e.g. `https://<site>.atlassian.net`). Used for browse links. |
| `JIRA_API_URL` | Where the post-script curl helpers and the sandboxed skills send REST calls. `fullsend run` sets it to the Atlassian API gateway for the site (`https://api.atlassian.com/ex/jira/<cloudId>`), which accepts both bot-account and service-account tokens. When it is unset, token mode falls back to `JIRA_BASE_URL` and OAuth mode fails, because the site URL rejects minted tokens. |

Jira triage requires a fullsend release that includes the config-backed Jira
commands
([fullsend-ai/fullsend#9078](https://github.com/fullsend-ai/fullsend/pull/9078)),
so that `fullsend issues post-comment --tracker jira --fullsend-dir` can read
`tracker.jira` from `FULLSEND_DIR`.

**Upgrade requirement:** Jira triage also needs a fullsend release that
includes [fullsend-ai/fullsend#9411](https://github.com/fullsend-ai/fullsend/issues/9411).
With it, `fullsend run` sets `JIRA_USER_EMAIL` from `FULLSEND_JIRA_EMAIL`. The
legacy `JIRA_TOKEN` and `JIRA_USER_EMAIL` secrets are no longer read. The
sandbox's builtin `jira` provider, in either credential mode, needs a fullsend
release that includes
[fullsend-ai/fullsend#9233](https://github.com/fullsend-ai/fullsend/pull/9233).

Closing an issue (`duplicate`, `not-planned`, `completed`, `split` actions) performs a
Jira workflow transition rather than a status field write, since Jira has no
universal "closed" state. The transition name for each action is configured
independently:

| Variable | Used for |
|----------|----------|
| `JIRA_DUPLICATE_TRANSITION` | The `duplicate` action. |
| `JIRA_NOT_PLANNED_TRANSITION` | The `not-planned` action. |
| `JIRA_SPLIT_TRANSITION` | The `split` action, and the `completed` action (both close with GitHub reason `completed`). |

If the relevant variable is unset when that action fires, the post-script
fails loudly rather than silently skipping the close — set all three to the
same transition name if your Jira workflow doesn't distinguish between them.

Cross-project issue creation for Jira prerequisites is checked by the
fullsend CLI against the Jira connection's `allowed_targets.projects` in
`FULLSEND_DIR`'s `config.yaml` (see
[Issue filing allowlist](#issue-filing-allowlist)). Label changes on the
triaged issue are checked the same way, so its project must be the
configured primary project or listed there; otherwise the label changes are
reported in the comment as not made. Created issues use the
`JIRA_CREATE_ISSUE_TYPE` issue type (default `Task`), and their body is
converted from Markdown by the CLI.

For Jira-sourced runs (`FULLSEND_WORK_ITEM_SOURCE=jira`), the post-script
writes results to the issue at `FULLSEND_WORK_ITEM_URL`:

- The triage comment is posted on the Jira issue.
- Labels and components are updated on the Jira issue.
- Close actions run as Jira transitions.

The run stops before any write if `FULLSEND_WORK_ITEM_KEY` does not match
that URL, or if an explicit `FULLSEND_TRACKER` or `ISSUE_URL` points
somewhere else.

- **Retries:** every run, including a re-run of the same workflow or
  pipeline, posts a new comment (see
  [Comments and closing](#comments-and-closing)); in fullsend releases
  before fullsend-ai/fullsend#9399, including the pinned v0.56.1-rc.1, a
  retry instead edits the marked comment in place.
- **Write failures:** a failed Jira write fails the step. This covers label
  adds and removals, component updates, comments and transitions.
- **Updates that cannot be applied:** these are listed under **Not applied in
  Jira** in the comment, as well as being logged. Three cases exist:
  - a `label_actions` add for a label not used anywhere on the Jira site
    (labels are not auto-created);
  - component changes skipped because the current components could not be
    read;
  - component changes refused by the Jira connection's `allowed_targets` or
    by Jira.

Jira Server/Data Center (self-hosted) is out of scope — only Jira Cloud hosts
(`*.atlassian.net`) are supported.

### Migration notes for custom harness overrides

If you use `base:` composition to override `harness/triage.yaml`:

- **`ISSUE_URL` replaces `GITHUB_ISSUE_URL` inside scripts**: The sandbox and
  runner env var consumed by pre/post scripts is now `ISSUE_URL`
  (forge-neutral). `GITHUB_ISSUE_URL` (and its `GITLAB_ISSUE_URL` /
  `FULLSEND_WORK_ITEM_URL` equivalents) remain the workflow-level inputs per forge;
  the harness maps them to `ISSUE_URL` via `env.runner` / `env.sandbox`.
  Custom pre/post scripts that reference `GITHUB_ISSUE_URL` directly should
  switch to `ISSUE_URL`.
- **`FULLSEND_FORGE` is required**: Pre- and post-scripts require this env var
  to select the correct forge operations (`FULLSEND_TRACKER` is also accepted
  and takes precedence if set, but the harness itself only ever sets
  `FULLSEND_FORGE`). It is set automatically by the forge sections in the
  harness; if your override removes the forge sections, set it explicitly in
  `env.runner` and `env.sandbox`.
- **`providers`, `openshell`, `skills`, and `host_files` live in overlay
  sections**: This harness defines providers, openshell profiles, skills,
  and the forge-specific env file (`env/github/triage.env` /
  `env/gitlab/triage.env` / `env/jira/triage.env`) under
  `overlays` entries rather than at the top level. `pre_script` and
  `post_script` are set at the top level only; overlay sections inherit
  them via `ResolveForge`.
  Top-level keys are still supported by `ResolveForge` — a
  downstream harness using `base:` composition can set top-level `policy:`,
  `skills:`, or `host_files:` and they will work: policy (scalar) is
  overridden by the overlay-level value, skills (list) are concatenated with
  overlay-level skills and deduped by basename, host_files (list) are
  concatenated with last-writer-wins dedup by `dest`. `providers` and
  `openshell` follow the same merge rules and are also overlay-overridable
  (fullsend-ai/fullsend#5970).
- **Schema accepts all forge URL/identifier shapes unconditionally**: The
  result schema validates PR/issue URLs, `duplicate_of`, and repo identifiers
  against GitHub, GitLab, and Jira patterns regardless of the active forge.
  This is intentional — the schema is forge-neutral. Cross-forge issue
  creation (`prerequisites.create`) is enforced at runtime (the forge API
  rejects foreign project paths, and the fullsend CLI checks it against the
  tracker connection's `allowed_targets`), but comment URLs (`pull_requests[].url`,
  `prerequisites.existing[].url`) are interpolated verbatim and are
  schema-constrained only. The prompt includes examples of the relevant URL
  shape to guide the agent toward the correct format.
- **Jira credentials use provider-backed delivery** through fullsend's
  builtin `jira` provider (profile `fullsend-jira`), which needs a fullsend
  release that includes
  [fullsend-ai/fullsend#9233](https://github.com/fullsend-ai/fullsend/pull/9233):
  - **Sandbox side:** the skills read the token on every call from
    `/sandbox/fullsend-jira/token`, falling back to `JIRA_TOKEN`, and send
    it with `--user` (Basic auth) when `JIRA_USER_EMAIL` is set and
    `--oauth2-bearer` (Bearer auth) when it is empty. That token is the
    provider's opaque placeholder; OpenShell replaces it in the
    Authorization header at the proxy boundary, so the real credential
    never reaches sandbox config or env files. With OAuth 2.0 client
    credentials, `fullsend run` mints the access token and rewrites the
    placeholder file when it refreshes it.
  - **Sandbox env:** `JIRA_BASE_URL` stays in `env.sandbox` as non-secret
    configuration. `JIRA_USER_EMAIL` and `JIRA_API_URL` arrive through
    `env/jira/triage.env`, so an unset value expands to empty instead of
    failing the run.
  - **Runner side:** the pre- and post-scripts get either
    `FULLSEND_JIRA_TOKEN` (with the optional `FULLSEND_JIRA_EMAIL`) or
    `FULLSEND_JIRA_CLIENT_ID` and `FULLSEND_JIRA_CLIENT_SECRET` through
    `env.runner` for trusted mutations (label writes, transitions, comment
    posting). `scripts/lib/jira-auth.lib.sh` picks the auth for the mode,
    and REST calls go to `JIRA_API_URL`.
- **GitHub and GitLab credentials use provider-backed delivery**:
  `GH_TOKEN` and `GITLAB_TOKEN` are not expanded into `env.sandbox` or
  host env files. The sandbox receives the `github-ro` / `gitlab-rw`
  provider's opaque placeholder; OpenShell substitutes the real token
  at the proxy. Runner-side pre/post scripts retain the real token via
  `env.runner`. Do not re-add these keys to `env.sandbox` or to
  `expand: true` host files — that overwrites the placeholder and
  leaks the real credential into the sandbox.
- **GitLab and Jira functional eval coverage is deferred**: The eval cases
  under `eval/triage/cases/` currently cover GitHub only. GitLab and Jira
  behavior is covered by unit-level bash tests in
  `scripts/post-triage-test.sh` and `scripts/pre-triage-test.sh` (mocked
  curl/`fullsend` calls, forge dispatch, label operations). End-to-end
  GitLab/Jira eval cases require a matching test fixture environment and
  will be added as follow-up work.

## How the agent works

The triage agent runs in a read-only sandbox. It fetches the issue content — title, body, labels, comments — and reads repository context (architecture docs, existing issues, PRs) to understand the landscape. It then decides whether the issue has enough information to act on, or whether clarification is needed.

The agent's only output is a structured JSON triage result consumed by the post-script, which applies labels and posts a summary comment.

### Parent issue context

When the issue has a parent, the agent reads its ancestors as context before assessing the issue. It follows each tracker's own parent relationship: a GitHub sub-issue's parent issue, a GitLab work item's hierarchy parent (for example an epic), or a Jira issue's `parent` field (a sub-task's parent issue, or a story's epic). It reads up to `TRIAGE_PARENT_CONTEXT_MAX_HOPS` levels (default 5, direct parent first). It stops early when the chain ends, loops back to an issue it has already read, or a parent cannot be fetched. An unreadable parent, for example one in a repository the token cannot access, is recorded as an information gap and does not fail the triage.

Ancestor context informs the clarity and cause assessment, so a terse sub-issue whose parent explains the goal is not marked under-specified for that reason. It does not widen the work: the triaged issue's own content still defines what is requested, and ancestor text is not quoted in the triage comment.

## Issue attachments

On GitHub, the agent views images attached to the issue or its comments
(`github.com/user-attachments/assets/<uuid>`) with the `Read` tool, so a
request made in a screenshot counts as provided information. Only images
posted by the issue author, or by a user whose `role_name` on the
repository is `admin`, `maintain` or `write`, reach the agent. No sandbox
check reads the text inside an image, so this is stricter than the role
needed to trigger triage.

The check runs on the runner, before the sandbox starts. The pre-script
(`scripts/lib/github-triage-images.lib.sh`) reads the issue's rendered HTML
(`gh api` with `application/vnd.github.html+json`), looks up each other
poster with GitHub's collaborator permission endpoint, and leaves an image
out when the poster lacks the role or the lookup fails. It downloads up to
10 allowed images without a token, skips SVG and video files and anything
that is not PNG, JPEG, GIF or WebP, and writes them with a `manifest.json`
under `${RUNNER_TEMP}/fullsend-triage-images`. The GitHub overlay copies
each file to `/tmp/issue-images/` with an optional `host_files` entry (one
per image slot), and the sandbox has no network access to the image hosts.
The manifest counts the images left out, and the triage comment states that
count when it is above zero; see Step 1a in `agents/triage.md`. Without
`RUNNER_TEMP` (outside GitHub Actions), no images are staged.
GitLab and Jira runs are unchanged.

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental). No single-context fallback — full multi-step triage runs on both runtimes.

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/triage.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/triage.yaml)
