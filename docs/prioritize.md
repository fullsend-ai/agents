# Prioritize Agent

![Prioritize agent icon](icons/prioritize.png)

Scores an issue using the RICE framework (Reach, Impact, Confidence, Effort) and produces scores with reasoning for project board ranking. Supports GitHub and GitLab forges. A Jira Cloud forge exists in the harness but is **dark**: it is not dispatched, does not change `/fs-prioritize` on GitHub or GitLab, and is used only when `FULLSEND_FORGE=jira`.

On GitHub, scores are written to Projects V2 custom fields and posted as a reasoning comment. On GitLab, scores are posted as an issue comment; each run adds a new comment rather than editing the earlier one. GitLab custom fields API integration is deferred — the Issues API silently ignores unknown keys, and the correct Custom Fields API requires Premium/Ultimate with runtime field ID resolution.

On Jira, when that forge is explicitly selected, five fields on the `Prioritization` tab are written with one `fullsend issues set-fields` call, named exactly: `Reach`, `Impact`, `Effort`, and `RICE Score` (number/float) and `Confidence` (a shared select list: `50% (Low)`, `75% (Medium)`, `100% (High)`). Jira admins keep Confidence as that select; it cannot become a number without breaking other projects. The agent Confidence float is used as-is in `RICE Score = (Reach × Impact × Confidence) / Effort`. The same float is mapped onto those three options only for the Confidence field (`< 0.4` → Low, `< 0.7` → Medium, otherwise High). The sticky comment still prints the unmapped floats, the formula, and reasoning. Rank, Priority, and other Jira fields are never written. GitHub and GitLab `/fs-prioritize` are unchanged. The fullsend CLI resolves the fields: a native Jira field wins over a custom field of the same name, and each field is written with an explicit type (`number` for Reach, Impact, Effort, and RICE Score, and `string/select` for Confidence) that the CLI uses to pick among same-named custom fields, so the CLI refuses a Confidence field that is not a Jira select (exit `16`), so a site-wide `Impact` select next to the project's `Impact` number field is not ambiguous. A name that still matches several custom fields of the requested type is refused as ambiguous. The post-script fails closed, writes nothing and posts no comment when the CLI reports a field that is missing or off the issue's edit screen (exit `15`), ambiguous, of the wrong type, or given a value Jira rejects (exit `16`), a project that is not an allowed target (exit `12`), or any other failure.

## Setup

No additional setup is required beyond the standard fullsend configuration.

## How it helps

- Issues are ranked consistently using the same framework, reducing bias from whoever happens to see them first.
- Scoring reasoning is transparent and auditable — anyone can read why an issue was ranked the way it was.
- Project boards stay sorted by value, so humans can focus on the highest-impact work first.

## Triggers

On GitHub, the prioritize agent runs on a schedule, polling the project board for unscored or stale issues. On GitLab, it is triggered manually.

It can also be triggered manually on GitHub or GitLab with the `/fs-prioritize` command. Jira has no `/fs-prioritize` dispatch in this release.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch that matches `/fs-prioritize` from a human on an issue, a PR or an MR. The scheduled path does not use it. Dispatch does not evaluate it for the built-in prioritize agent yet, so the routing above is what runs today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-prioritize` | Issue comment | Runs RICE scoring on the issue |

Requires write-level repository permission.

The `/fs-prioritize` command does not accept arguments. It scores the issue
using the current content, comments, and any available `customer-research`
skill data.

## Control labels

The prioritize agent does not apply or consume control labels. It reads the
issue content and produces a score. On GitHub, the project board is updated
directly via Projects V2 custom fields. On GitLab, scores are posted as
a new comment on the issue each run. On Jira (opt-in forge only), the
five RICE custom fields are updated (Confidence mapped onto the shared
select) and the sticky comment carries the unmapped floats; Rank and
Priority are not written.

## Configuration

### Skill: `customer-research`

The prioritize agent looks for a `customer-research` skill and, when available,
uses it to inform Reach and Impact scores. To provide it, create a skill directory
in your target repository at `.agents/skills/customer-research/` with a `SKILL.md` and
any helper scripts organized in a `scripts/` subdirectory. Then symlink `.claude/skills`
to `.agents/skills` so the skill is discoverable by both Fullsend and any local
agent tooling:

```
your-repo/
  .agents/skills/customer-research/
    SKILL.md
    scripts/
  .claude/skills -> ../.agents/skills
```

This gives the prioritize agent concrete data to distinguish between "one user
wants this" (Reach 0.25) and "three strategic accounts have filed support cases
about it" (Reach 2.0), instead of guessing from the issue text alone.

### Variables

| Variable | Description | Default | Valid values |
|----------|-------------|---------|--------------|
| `FULLSEND_FORGE` | Forge platform. Set automatically by the harness overlay `env` section (matched via `when: 'runtime.forge == "<platform>"'`). | (set by harness) | `"github"`, `"gitlab"`, `"jira"` (jira is dark / not dispatched) |

The following apply **only** when `FULLSEND_FORGE=jira`. GitHub and GitLab `/fs-prioritize` ignore them. Nothing in this repo dispatches the Jira forge yet.

| Variable | Description |
|----------|-------------|
| `FULLSEND_JIRA_TOKEN` | Repository secret. The harness maps it to runner `JIRA_TOKEN` for post-script field writes and sticky comments. The sandbox never gets the real token; it receives the builtin `jira` provider's opaque placeholder. Required unless client credentials are used. |
| `FULLSEND_JIRA_CLIENT_ID`, `FULLSEND_JIRA_CLIENT_SECRET` | Optional repository secrets, the OAuth 2.0 client-credentials alternative to `FULLSEND_JIRA_TOKEN`. Runner only. `post-prioritize.sh` selects the mode with `jira_auth_select` and passes the client credentials to the `fullsend issues set-fields` and `post-comment` CLI calls, which mint the access token themselves. Set both or neither; setting a token together with client credentials, or only one of the two, fails closed before any Jira call. |
| `FULLSEND_JIRA_EMAIL` | Optional. Bot-user email. When set, the CLI uses Basic auth (email + token); when unset or empty (service account), Bearer auth with the token. The harness maps it to runner `JIRA_USER_EMAIL`; the sandbox gets `JIRA_USER_EMAIL` through `env/jira/prioritize.env`. |
| `JIRA_API_URL` | Optional, sandbox only. `fullsend run` sets it to the Atlassian API gateway URL for the site (`https://api.atlassian.com/ex/jira/<cloudId>`), and the sandbox receives it via `env/jira/prioritize.env` for the read-only skills. Host-side `post-prioritize.sh` does **not** read it. |
| `JIRA_BASE_URL` | The Jira connection's site URL (e.g. `https://<site>.atlassian.net`), which `fullsend run` exports for a Jira-sourced run. It must match the `ISSUE_URL` host. The CLI writes to the configured site, so the field write fails closed when `JIRA_BASE_URL` is unset or names another site. This keeps prioritize from writing to an issue with the same key on another tenant. |
| `FULLSEND_DIR` | The `.fullsend` directory. The post-script passes it to `fullsend issues set-fields --fullsend-dir` and `fullsend issues post-comment --fullsend-dir`. Required on Jira. |

The post-script reads no fullsend configuration and calls no Jira REST API. The fullsend CLI resolves the Jira connection, from a `connections.jira` entry or the legacy `tracker.jira` block layered over `config.base.yaml`. It also resolves the API gateway (`api_url`, default `https://api.atlassian.com`), the site's cloud ID, the credentials, the field IDs and their encoding. It checks the issue's project against the connection's allowed targets before it writes. With `connections.jira`, list the project in `allowed_targets.projects`. With legacy `tracker.jira`, the configured `project` is also allowed. See [`fullsend issues get-fields` and `set-fields`](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/issues-commands.md#fullsend-issues-get-fields-and-set-fields).

**Compatibility:** The Jira field write needs the fullsend CLI release after `v0.59.0`, the first release with `fullsend issues set-fields`. This repository is versioned in lockstep with fullsend, so use the agents release with the same version as that fullsend release, or a later one. The CLI must also include the typed field disambiguation from [fullsend-ai/fullsend#10456](https://github.com/fullsend-ai/fullsend/pull/10456); without it, a name shared by custom fields of different types is refused as ambiguous. It must also include the `string/select` field type from [fullsend-ai/fullsend#10461](https://github.com/fullsend-ai/fullsend/pull/10461); older builds reject `Confidence:string/select` with exit `16`. With an older CLI, the field write fails and no comment is posted.

## How the agent works

The prioritize agent fetches the issue and all its context, then evaluates it across the four RICE dimensions. It can invoke customer-research skills to gather additional signal about reach and impact. The output is a structured JSON result with per-dimension scores and written reasoning, which the post-script uses to update scores on the forge (GitHub Projects V2 fields, GitLab issue comment, or the five Jira RICE custom fields when that forge is selected).

### Migration notes for custom harness overrides

If you use `base:` composition to override `harness/prioritize.yaml`:

- **`ISSUE_URL` replaces `GITHUB_ISSUE_URL` inside scripts**: The sandbox and
  runner env var consumed by pre/post scripts is now `ISSUE_URL` (forge-neutral).
  `GITHUB_ISSUE_URL` remains the workflow-level input for the GitHub forge; the
  harness maps it to `ISSUE_URL` via `env.runner` / `env.sandbox`. Custom
  pre/post scripts that reference `GITHUB_ISSUE_URL` directly should switch to
  `ISSUE_URL`.
- **`FULLSEND_FORGE` is required**: Pre- and post-scripts require this env var
  to select the correct forge operations. It is set automatically by the
  overlays in the harness; if your override removes the overlays, set it
  explicitly in `env.runner` and `env.sandbox`.
- **`ORG` and `PROJECT_NUMBER` are now optional**: These were previously
  hard-required; they are now soft-optional. When unset, the project
  board update is skipped and scores are posted as a comment only.
- **`providers`, `openshell`, `skills`, and `host_files` live in overlays**: This
  harness defines providers, openshell profiles, skills, and the forge-specific
  env file (`env/github/prioritize.env` / `env/gitlab/prioritize.env` /
  `env/jira/prioritize.env`) under `overlays` entries rather than at the top
  level. Each overlay is selected by `runtime.forge` alone
  (`when: 'runtime.forge == "<platform>"'`), as the `forge.<platform>` map it
  replaced was, so the triggering event's source system never changes the
  selection. The Jira overlay is unused unless `FULLSEND_FORGE=jira`.

### GitLab host validation

The GitLab forge operations validate `GITLAB_HOST` against
`CI_SERVER_HOST`, a GitLab CI predefined variable set automatically by
the runner. Validation fails closed when `CI_SERVER_HOST` is not set.
The GitLab profile in `profiles/fullsend-gitlab-ro.yaml` must also be
updated to allow connections to the host.

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental). No single-context fallback — full RICE scoring runs on both runtimes.

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/prioritize.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/prioritize.yaml)
