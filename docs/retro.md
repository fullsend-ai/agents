# Retro Agent

![Retro agent icon](icons/retro.png)

Performs retrospectives on agent workflows — analyzes what happened, identifies improvement opportunities, and proposes changes as issues.

## Setup

No additional setup is required beyond the standard fullsend configuration.

## How it helps

- Every workflow gets a post-mortem, not just the ones that failed badly enough for someone to notice.
- Improvement proposals are filed as issues with context, so they enter the normal triage/prioritize pipeline.
- Patterns across multiple retros surface systemic issues (e.g., a skill that consistently underperforms).

## Triggers

The retro agent runs automatically when a PR is closed (merged or not), including after a merge. On GitLab, the equivalent merge-request close event triggers it as well. The Jira integration below changes where the retro's proposals are filed, not where the retrospective starts: for a PR/MR-close or `/fs-retro` run the agent still traces the forge workflow. For example, with `FULLSEND_TRACKER=jira`, closing a PR or MR starts the retrospective, its validated proposals are filed in the configured Jira project, and the summary comment is posted back to that PR or MR ([Jira integration](#jira-integration) covers the credential forwarding and what is still unverified).

A retro can also start from a Jira issue for a manually dispatched run: pass the issue key (for example `PROJ-123`) as `ORIGINATING_JIRA_ISSUE_KEY` with `FULLSEND_TRACKER=jira`, and leave `ORIGINATING_URL` empty. `ORIGINATING_URL` no longer accepts a Jira issue URL. The host pre-script fetches the issue and its comments (the sandbox has no Atlassian route or Jira credential), the agent reads them from `RETRO_JIRA_CONTEXT` and traces the forge side of the workflow, and the retrospective summary is posted back to the Jira issue with `fullsend issues post-comment --tracker jira`. Jira events are still not dispatched or polled: [Jira-originated runs](#jira-originated-runs) covers the requirements and the current limits.

It can also be triggered manually with the `/fs-retro` command.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch that selects the same events on GitHub: a PR closed (merged or not), or a `/fs-retro` comment from a human on an issue or PR. Dispatch does not evaluate it for the built-in retro agent yet, so the routing above is what runs today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-retro` | PR or issue comment | Triggers a retrospective analysis |

Requires write-level repository permission (admin, maintain, or write).

The `/fs-retro` command accepts optional free-text instructions after the
command. The text is passed to the agent as high-signal direction about what
to focus on:

- `/fs-retro` — general retrospective on the workflow
- `/fs-retro figure out why the review agent approved this and make sure it never happens again`
- `/fs-retro the code agent spent 30 minutes on a 2-line fix, what went wrong`

## Control labels

| Label | Meaning |
|-------|---------|
| `ready-for-triage` | Applied to proposal issues so they enter the [triage](triage.md) pipeline automatically. |

## Configuration

See [Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md) and
[Customizing with Skills](https://fullsend.sh/docs/guides/user/customizing-with-skills).

### Variables

| Variable | Description | Default | Valid values |
|----------|-------------|---------|--------------|
| `FULLSEND_FORGE` | Forge platform. Set automatically by the harness `forge.<platform>.env` section. | (set by harness) | `"github"`, `"gitlab"` |
| `FULLSEND_TRACKER` | Target tracker for proposals. Defaults to `FULLSEND_FORGE`. | (matches `FULLSEND_FORGE`) | `"jira"`, or the same value as `FULLSEND_FORGE` (cross-forge filing is not supported) |
| `ORIGINATING_JIRA_ISSUE_KEY` | Jira issue key of a Jira-originated run, used instead of `ORIGINATING_URL` (which must then be empty). Needs `FULLSEND_TRACKER=jira`. A Jira issue URL in `ORIGINATING_URL` is rejected. Host-only: the runner scripts read it and the sandbox does not receive it; the agent gets the key from `issue.key` in `RETRO_JIRA_CONTEXT`. | none | Jira issue key, e.g. `"PROJ-123"` |
| `RETRO_MODE` | Output mode. `all` creates issues and posts summary; `summary_only` disables issue creation and lists proposals in the summary; `issues_only` files issues without posting a summary. | `"all"` | `"all"`, `"summary_only"`, `"issues_only"` |
| `RETRO_INFLIGHT_PR_FRESHNESS_DAYS` | Maximum age of activity on open implementation PRs/MRs or issues used as suppression evidence. Set the same value in runner and sandbox. | `"30"` | Integer from `1` to `3650` |
| `RETRO_ARCH_DOC_WINDOW_DAYS` | Discovery window for architectural document changes and recent merges. Recency alone does not establish coverage. Set the same value in runner and sandbox. | `"90"` | Integer from `1` to `3650` |
| `RETRO_ARCH_DOC_PATHS` | Comma-separated repository-relative directories searched for architectural changes. Set the same value in runner and sandbox. | `"docs/ADRs,docs/problems"` | Relative directory paths without `..`; empty disables document discovery |
| `RETRO_INFLIGHT_MAX_CANDIDATES` | Maximum distinct candidates inspected deeply across the whole retrospective, including linked work. Set the same value in runner and sandbox. | `"6"` | Integer from `1` to `12` |
| `RETRO_JIRA_PROJECT` | Jira project key where proposal issues are filed when `FULLSEND_TRACKER=jira`. | none (required for Jira issue creation) | Jira project key (e.g. `"PROJ"`) |
| `RETRO_JIRA_ISSUE_TYPE` | Issue type name for created Jira issues. | `"Task"` | e.g. `"Task"`, `"Improvement"` |
| `RETRO_JIRA_LABELS` | Comma-separated Jira labels retro applies to created issues. Set empty to create issues without labels. | `"ready-for-triage"` | Label names of 1–64 characters from letters, digits, `.`, `_`, and `-` |
| `JIRA_TOKEN` | Jira API token. Required when `FULLSEND_TRACKER=jira` (except forge summary-only runs), unless using OAuth client credentials. | none | Secret string |
| `FULLSEND_JIRA_CLIENT_ID` / `FULLSEND_JIRA_CLIENT_SECRET` | OAuth client credentials alternative to `JIRA_TOKEN`. They are passed to the `fullsend` CLI, which mints the access token and sends it through the configured Atlassian API gateway. | none | Secret credentials |
| `FULLSEND_DIR` | The `.fullsend` directory itself (the directory that holds `config.yaml`). Every Jira operation runs as a `fullsend issues` command with this directory, which supplies the Jira connection and its `allowed_targets` policy. Required when `FULLSEND_TRACKER=jira` (except forge summary-only runs). | none | Directory path |
| `JIRA_USER_EMAIL` | Bot-user email. When set, uses Basic auth with email and token; when unset or empty, uses Bearer auth. | none | Email address |
| `RETRO_JIRA_MAX_PAGES` | Bounds the Jira duplicate search at this many pages of 100 candidates (at most 10,000). A search that stops at the bound without a match is incomplete, and the proposal is not filed. | `50` | Positive integer |
| `RETRO_JIRA_CONTEXT_FILE` | Host path the pre-script writes the originating Jira issue context to; `harness/retro.yaml` mounts exactly this path into the sandbox. Set it in the environment `fullsend run` starts in (see [Jira-originated runs](#jira-originated-runs)). | none (required for a Jira-originated run) | Absolute host path |
| `RETRO_JIRA_CONTEXT_MAX_BYTES` | Byte cap for the context file; oldest comments are dropped first and `comments_truncated` is set. | `262144` | Positive integer |
| `RETRO_JIRA_CONTEXT_MAX_PAGES` | Bounds the comments kept in the context file at this many pages of 100 (at most 10,000). Beyond it the oldest comments are dropped and `comments_truncated` is set. | `10` | Positive integer |
| `RETRO_JIRA_CONTEXT_COMMENT_CHARS` | Per-comment character cap in the context file; a clipped body ends in `…(truncated)`. | `4000` | Positive integer |
| `RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS` | Description character cap in the context file; sets `issue.description_truncated` when it applies. | `20000` | Positive integer |

Retro makes no Jira REST call of its own. The issue read, the duplicate search, the create, the labels and the comment all go through the `fullsend` CLI, as described in [Jira connection and CLI version](#jira-connection-and-cli-version).

### In-flight and architectural work

Before proposing issues, retro checks existing issues, active PRs/MRs and
relevant architectural work in the reachable platform, agents and source
repositories. It reuses searches across findings and retains the existing
fix-keyed and root-cause-keyed issue search receipt. Reads use forge APIs, so
they do not depend on the depth of the local checkout. A denied, missing or
unsupported cross-forge read is recorded as a gap, not evidence of coverage.

The agent distinguishes findings already covered by implementation work,
supporting evidence for that work, independent changes, and concrete failures
that conflict with an architectural direction. Covered findings and supporting
evidence stay visible with their governing links; independent or conflicting
findings can still become proposals with an explanation of the remaining gap.
A proposed ADR, problem document or matching title cannot suppress a finding
by itself. An accepted decision needs a linked, active implementation PR/MR or
issue. A merged fix cannot cover a symptom observed after it merged.

The host verifies that every governing link belongs to the finding's target
repository on the configured forge. Open PRs/MRs and issues must still be open
and recently active. A merged PR/MR must have merged within the document
window, and the finding's `observed_at` timestamp must precede the merge.
Document links must identify an existing file under a configured path at a
full 40-character commit SHA, and include a linked active implementation
PR/MR or issue. The host verifies these mechanical facts; it does not prove
semantic overlap or that the document records an accepted decision.

The shared discovery budget is 24 API attempts, three repositories, one page
of at most 30 items per search/list request, 8 KiB per text response and 120
seconds. The candidate limit applies to the whole run, including delegates and
linked stack members. The agent reports exhausted budgets and truncated reads.
These prompt-level limits bound the investigation; the host separately bounds
its evidence verification. Neither proves that the agent's relevance judgment
is correct.

Override the four settings in both `env.runner` and `env.sandbox` of a
base-derived retro harness. On fullsend versions supporting agent harness
overrides (ADR 0162), the same block can be set in `.fullsend/config.yaml`:

```yaml
agents:
  - name: retro
    harness:
      env:
        runner:
          RETRO_INFLIGHT_PR_FRESHNESS_DAYS: "14"
          RETRO_ARCH_DOC_WINDOW_DAYS: "60"
          RETRO_ARCH_DOC_PATHS: "docs/ADRs,docs/problems"
          RETRO_INFLIGHT_MAX_CANDIDATES: "4"
        sandbox:
          RETRO_INFLIGHT_PR_FRESHNESS_DAYS: "14"
          RETRO_ARCH_DOC_WINDOW_DAYS: "60"
          RETRO_ARCH_DOC_PATHS: "docs/ADRs,docs/problems"
          RETRO_INFLIGHT_MAX_CANDIDATES: "4"
```

Runner and sandbox are separate configuration sections: changing one does not
change the other. Keep their values identical. Absent settings use the
defaults. A present but empty or malformed numeric setting, including a value
outside the documented range, fails closed: the host reports it as a read gap
and leaves every suppression unverified.
An empty `RETRO_ARCH_DOC_PATHS` disables document discovery; malformed nonempty
paths fail closed the same way. Explicitly linked documents
can still provide context when directory discovery is disabled.

The agent records its resolved settings in `in_flight_check.policy`:
`pr_freshness_days`, `arch_doc_window_days`, `max_candidates` and
`arch_doc_paths` (an array). The host compares this receipt with its own
resolved runner settings. A missing or mismatched policy makes new
suppression entries unverified. The original output containing only
`summary` and `proposals` remains valid.

Each suppression may cite at most four governing links. Host verification
caches reads and allows at most 24 API requests and 120 seconds across the
run. Unverified suppressions are reported separately and cause a nonzero exit
after valid sibling proposals have been processed. The post-script preserves
the findings and evidence in `retro-inflight-report.json` and the assembled
summary in `retro-summary.md`; the posted comment begins with
bounded suppression and read-gap sections so truncation cannot silently
remove all of them. In `issues_only` mode, no summary comment is posted:
the report file and `RETRO_INFLIGHT_REPORT=` logs retain the evidence, and unverified
entries still cause a nonzero exit. If a summary is expected but permissions
prevent publishing a report containing suppressions, the run fails visibly.

### Outcome metrics

The post-script writes `retro-outcome-metrics.json` in the host run directory
and emits a compact `RETRO_OUTCOME_METRICS=` log record. It joins proposal and
suppression outcomes with the runtime's `metrics.json` when available; absent
runtime metrics do not prevent normal output handling. Runtime token and cost
figures describe the complete run. Estimating the extra cost or reduction in
duplicate issues requires a baseline comparison, not only suppression counts.

The outcome and summary files are available locally and in artifacts configured with
`artifacts.content: all`. Fullsend's `metadata` artifact mode does not retain
these additional files; job logs have their own retention policy. The outcome file is
not an online eval measurement or an OTLP export. Existing measurement
manifests and runtime metrics remain unchanged.

### Jira integration

Retro can deliver findings and improvement proposals to Jira Cloud instead of GitHub/GitLab; the summary comment still goes to the originating PR/MR:

- **Jira issue creation:** When `FULLSEND_TRACKER=jira`, retro files validated proposals into an operator-configured Jira Cloud project (`RETRO_JIRA_PROJECT`). Model proposals do not select arbitrary Jira projects.
- **Dedup search against forge:** The agent's duplicate search (`related_issues`) searches existing issues on the originating forge. Numeric references in the proposal receipt are rendered as full forge issue URLs, and proposals record their intended `Target repository`.
- **Configurable output modes:** `RETRO_MODE` supports `all` (default: creates Jira issues and posts summary comment), `summary_only` (posts summary comment with proposals listed without creating issues), or `issues_only` (creates issues without posting summary; exits non-zero if proposals fail or are skipped).
- **Idempotency & retry protection:** Before filing an issue in Jira, retro runs `fullsend issues find-duplicates` for an issue in `RETRO_JIRA_PROJECT` with an identical summary (white space collapsed), in any state. It also skips any summary it already filed earlier in the same run, because the search index lags behind writes. A failed search, or one that stops before it finds a match (exit status 15), is not treated as "no duplicate": the proposal is not filed and is listed as not filed. Reruns that produce different titles can still create duplicates. Issues that already exist are reported under `### Already filed (existing issue)` in the summary comment, not under `### Proposals filed`.
- **Traceability:** Created Jira issues preserve the originating GitHub/GitLab PR URL in the body footer, and the retro summary comment links back to all created Jira issues.
- **Body size:** The `fullsend` CLI rejects a Jira body over 32 KiB before converting the Markdown, so an oversized proposal body is truncated at a character boundary, marked as truncated, and keeps the originating-URL footer. The issue is still filed; the full text remains on the originating PR/MR.
- **Title size:** Jira Cloud rejects a summary over 255 characters or containing a line break, and the retro result schema permits both, so a Jira-bound proposal title is normalized once — whitespace (including CR/LF) collapsed to single spaces, trimmed, and cut to 255 characters on a code-point boundary — before the duplicate check, the in-run dedupe set and the create. Dedupe therefore compares the summary Jira stores rather than the raw model output.
- **Comment size:** The same 32 KiB limit applies to the summary comment posted back to a Jira-originated issue, and it is measured in bytes. An oversized summary is truncated on a character boundary under that cap (leaving room for the CLI's marker neutralization) and marked as truncated.
- **Preflight and create errors:** Before the first create, retro checks that the installed `fullsend` supports `issues create --tracker jira --fullsend-dir` and `issues find-duplicates`. An older CLI files nothing and lists every proposal as not filed. Jira's create metadata is not read in advance. When Jira refuses a create, for example for an issue type the project does not offer or a required field retro does not set (retro sets only the summary and description), that proposal is listed as not filed. The log then shows the CLI's error with Jira's reason, and the fix: change `RETRO_JIRA_ISSUE_TYPE` or give the field a default.
- **Labels:** Applied with `fullsend issues add-label` after creation. Jira checks the update against the issue's edit screen, and retro reads no edit metadata first. If an issue type's edit screen has no Labels field, the update fails and retro logs a warning naming the fix; the issue is still filed.

To have retrospectives triggered by PR/MR close file their proposals in Jira, set `FULLSEND_TRACKER=jira` and the Jira variables in the runner env by extending the harness with `base:` composition. This configures the destination, not the event trigger; the repo must have the standard retro harness dispatch enabled (the dispatch mechanism that routes PR close events and `/fs-retro` comments to this harness). PR close triggers retro whether merged or not, and `/fs-retro` remains available for manual runs. A Jira issue key as `ORIGINATING_JIRA_ISSUE_KEY` is supported only for a manually dispatched run; automatic Jira issue polling/dispatch is not implemented.

```yaml
# .fullsend/retro.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/retro.yaml#sha256=<sha256sum>
env:
  runner:
    FULLSEND_TRACKER: jira
    RETRO_JIRA_PROJECT: PROJ
    RETRO_JIRA_ISSUE_TYPE: Task
    RETRO_MODE: all
    # Fullsend exposes the Jira credentials to the runner as FULLSEND_JIRA_*.
    JIRA_TOKEN: ${FULLSEND_JIRA_TOKEN}
    # Instead of JIRA_TOKEN, configure both client credentials:
    # FULLSEND_JIRA_CLIENT_ID: ${FULLSEND_JIRA_CLIENT_ID}
    # FULLSEND_JIRA_CLIENT_SECRET: ${FULLSEND_JIRA_CLIENT_SECRET}
    # Bot user only. Omit for a service account token (Bearer auth).
    JIRA_USER_EMAIL: ${FULLSEND_JIRA_EMAIL}
    FULLSEND_DIR: ${FULLSEND_DIR}
    # Jira-originated runs only (see below). Do not add it to an overlay that
    # serves PR/MR-close runs: fullsend requires every ${VAR} here to be set.
    # ORIGINATING_JIRA_ISSUE_KEY: ${ORIGINATING_JIRA_ISSUE_KEY}
```

### Jira-originated runs

A retro can analyze a Jira work item instead of a PR/MR or forge issue. This
is reached by a manually dispatched `fullsend run` that passes the issue key
as `ORIGINATING_JIRA_ISSUE_KEY` (for example `PROJ-123`) and leaves
`ORIGINATING_URL` empty; automatic Jira dispatch is not implemented. Set one
of the two, never both. `ORIGINATING_URL` keeps accepting only GitHub and
GitLab PR, MR and issue URLs, including for runs whose proposals are filed in
Jira.

**Upgrading from the Jira URL input:** a run that sets `ORIGINATING_URL` to a
`https://<site>.atlassian.net/browse/<issue-key>` URL now fails before any work
with a message naming the key to use. Move the key at the end of the URL into
`ORIGINATING_JIRA_ISSUE_KEY`, export `ORIGINATING_URL` as an empty string (the
harness expands `${ORIGINATING_URL}`, so the variable must still be set), and
add `ORIGINATING_JIRA_ISSUE_KEY: ${ORIGINATING_JIRA_ISSUE_KEY}` to the
overlay's `env.runner` so the pre and post scripts receive it. The Jira site is
not part of the input: it comes from the connection under `FULLSEND_DIR`.

The sandbox has no route to Atlassian and no Jira credential, so the split is:

- **Host (`pre-retro.sh`)** validates the key, reads the issue and its
  comments (oldest first, as Markdown) with `fullsend issues get` and the
  runner's credentials, and writes `RETRO_JIRA_CONTEXT_FILE`. The issue URL in
  the context is the one the CLI returned, and the run stops when that
  response does not name the requested issue. `post-retro.sh` reads that URL
  back from the file for proposal footers, so the context, the links and the
  footers cite one URL. `RETRO_JIRA_CONTEXT_FILE` is
  required for this run: the harness declares it as the `host_files` src it
  mounts, so the path written here and the path mounted are one setting. The
  harness mounts it into the sandbox as `/sandbox/workspace/jira-origin.json`,
  read by the agent as `RETRO_JIRA_CONTEXT`. A stale file at that path is
  removed at the start of every run, forge-originated ones included. The fetch
  fails the run when it cannot read the issue: a retrospective must not analyze
  a work item it cannot see.
- **Sandbox** reads `RETRO_JIRA_CONTEXT` (key, browse URL, summary,
  description, status, labels, parent and links, plus comments oldest first)
  and traces the agent side on the forge, using the same GitHub/GitLab
  recipes as a forge-originated run.
- **Host (`post-retro.sh`)** files validated proposals in
  `RETRO_JIRA_PROJECT` and posts the summary back to the originating issue
  with `fullsend issues post-comment --tracker jira`.

Requirements: `FULLSEND_TRACKER=jira`, `ORIGINATING_JIRA_ISSUE_KEY`, the Jira variables from the
[overlay](#jira-integration), `FULLSEND_DIR`, `RETRO_JIRA_CONTEXT_FILE` (an
absolute host path, exported for the run), and a forge whose token lets the
agent read the run logs — the harness still declares `GH_TOKEN`
(`GITLAB_TOKEN` on GitLab) in `env.runner`, so export it for the run to start.

Set `RETRO_JIRA_CONTEXT_FILE` in the environment `fullsend run` starts in — its
job, shell or CI environment — not only in the overlay's `env.runner`.
fullsend expands the `${VAR}` in a `host_files` src from its own environment,
so a value that only reaches the pre-script would leave the mount unset. A
literal absolute path in the harness is not an option: fullsend refuses one
(`base host_files[N].src must be a relative path`) when the harness is loaded
from a URL or composed with `base:`, which is how this agent is consumed.

Use a path that is unique per run, because a reused runner shares it across
concurrent retros. `pre-retro` removes any file at the path when it starts and
`post-retro` removes it when the run ends, so a fixed path lets one run delete
another's context file between its pre-script and the harness upload. For
example, in the job or shell environment:

```bash
export RETRO_JIRA_CONTEXT_FILE="${RUNNER_TEMP}/jira-origin-${GITHUB_RUN_ID}.json"
```

The context file is capped so a long issue cannot exhaust the agent's context:
`RETRO_JIRA_CONTEXT_MAX_BYTES` (default `262144`) drops the oldest comments
first and sets `comments_truncated`. `RETRO_JIRA_CONTEXT_COMMENT_CHARS`
(default `4000`) and `RETRO_JIRA_CONTEXT_DESCRIPTION_CHARS` (default `20000`)
truncate individual bodies and set `description_truncated`.
`RETRO_JIRA_CONTEXT_MAX_PAGES` (default `10`) keeps the newest 100 comments per
page, so 1,000 by default, and also sets `comments_truncated` when it drops
any. `comments_truncated` is set as well when Jira's listing cap stopped the
CLI before it read every comment. The agent is told to report those
truncations in its summary rather than treat the text as complete.

### Jira connection and CLI version

Retro makes no Jira REST call and reads no Jira configuration itself. Every Jira read and write is a `fullsend issues` command (`get`, `find-duplicates`, `create`, `add-label`, `post-comment`) run with `--tracker jira --fullsend-dir "$FULLSEND_DIR"`. The CLI does the following:

- It takes the site (`base_url`), the optional Atlassian API gateway (`api_url`) and the `allowed_targets` policy from `connections.jira`, or the legacy `tracker.jira`, in `FULLSEND_DIR`'s config, layered over `config.base.yaml`.
- It discovers the site's cloud ID.
- It mints the access token for client credentials.

No `JIRA_API_URL` or `JIRA_BASE_URL` environment variable is read. Fullsend's resolved configuration is the only authority for which Jira site retro talks to: retro has no separate destination setting and makes no comparison between the environment and the configuration. Every issue URL it reports or records is the one the CLI returned.

Retro keeps the checks that do not depend on a second site setting:

- The CLI enforces the `allowed_targets` policy and handles the credentials.
- `ORIGINATING_JIRA_ISSUE_KEY` must be a Jira issue key and needs `FULLSEND_TRACKER=jira`; a Jira URL in `ORIGINATING_URL` is rejected. A GitHub or GitLab URL in `ORIGINATING_URL` stays a valid origin whichever tracker receives the proposals.
- A Jira issue read must return the browse URL of the issue that was requested.
- A created or matched issue must carry a key in `RETRO_JIRA_PROJECT` and a URL from the CLI.

To change the Jira site, change the connection in `FULLSEND_DIR`'s config.

**Migration note:** `JIRA_BASE_URL` is no longer read by retro; remove it from the overlay's `env.runner`. Set the Jira site in the connection under `FULLSEND_DIR`. `RETRO_JIRA_CONTEXT_MAX_PAGES` and `RETRO_JIRA_MAX_PAGES` keep their names but changed meaning. The first now keeps the newest comments instead of reading the oldest pages. The second now bounds only the duplicate search, not every paginated read. Review any override you set before upgrading.

Jira retro needs a fullsend release that includes `issues find-duplicates` and the bounded `issues get` ([fullsend#10187](https://github.com/fullsend-ai/fullsend/issues/10187), merged in [fullsend#10248](https://github.com/fullsend-ai/fullsend/pull/10248) after v0.59.0). The scripts check the installed CLI before they use it. With an older CLI, post-retro files no Jira proposals and lists them as not filed, and a Jira-originated pre-retro fails with an upgrade message.

For a PR/MR-close run, the overlay maps the Jira credentials from
`FULLSEND_JIRA_TOKEN` and `FULLSEND_JIRA_EMAIL` (or the client credentials).
Fullsend dispatch now forwards that credential set to forge-originated retro
runs
([fullsend-ai/fullsend#10070](https://github.com/fullsend-ai/fullsend/pull/10070)),
so the mapping resolves for a github or gitlab event. Other forge-originated
stages still receive no Jira credential.
[fullsend-ai/fullsend#2267](https://github.com/fullsend-ai/fullsend/issues/2267)
is the request to add Jira support to this agent, which this implementation
satisfies.

Jira-originated runs are still not reached by dispatch: no route hands retro a
Jira event, and the harness still declares `GH_TOKEN` (`GITLAB_TOKEN` on
GitLab) in `env.runner`, so fullsend requires a forge token before the
pre-script runs.

Not validated end to end: no live run against Jira has exercised this path.
Treat Jira filing, forge-originated and Jira-originated alike, as unverified
until it has run once against a test Jira project with a fullsend release that
includes the CLI changes above. Aligning fullsend's credential validation with
the `ORIGINATING_JIRA_ISSUE_KEY` input is a follow-up tracked in
[fullsend-ai/fullsend#10258](https://github.com/fullsend-ai/fullsend/issues/10258);
this repository does not fix it.

Cross-project issue creation in Jira is checked by the `fullsend` CLI against the Jira connection's `allowed_targets.projects` in `config.yaml` under `FULLSEND_DIR`, which the CLI also needs for its `tracker.jira` (or `connections.jira`) settings. The configured primary project is allowed too, so `RETRO_JIRA_PROJECT` must be the primary project or a listed target (case-insensitively). Labels from `RETRO_JIRA_LABELS` are added with `fullsend issues add-label`, which checks the same policy.

### Issue filing allowlist

The post-script files proposals with `fullsend issues create` and applies
`ready-for-triage` afterwards with `fullsend issues add-label`, so the label
event dispatches triage for the new issue. On GitHub and GitLab the label is
passed with its dispatch `--description` and `--color`, which the CLI uses
only when it creates a missing label. The CLI checks every destination
against the effective `allowed_targets` policy of the tracker connection
when it writes; the post-script does not read the policy itself. This is the
same policy the [triage agent](triage.md#issue-filing-allowlist) uses: the
policy comes from `connections.<provider>.allowed_targets` or the legacy
`tracker.<provider>.allowed_targets` in `config.yaml`, layered over a
`config.base.yaml` preset (see fullsend's
[allowed destinations](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/issues-commands.md#allowed-destinations)).
GitHub allows listed `orgs` and `repos`, GitLab listed `groups` (with their
subgroups) and `repos`, and Jira listed `projects` plus the primary project.

On GitHub and GitLab the post-script passes the config checkout as
`--fullsend-dir` (`FULLSEND_DIR` when set, otherwise the workspace or its
`.fullsend/` directory). The originating repo (where the PR that triggered
the retro lives) is always allowed there: the agent job runs in the config
repository, so the post-script passes the originating repo to the CLI as its
source repository (`GITHUB_REPOSITORY` or `CI_PROJECT_PATH`).

A proposal whose destination the CLI refuses (exit code 12) is not filed. It
is listed in the summary comment under "Proposals skipped (target repo not
allowed)" so it can be filed manually, and the remaining proposals are still
filed. Other failures (validation, credentials, API or transport errors) are
listed separately under "Proposals not filed (issue creation failed)". In
`issues_only` mode, which posts no summary, either outcome fails the step.

This needs a fullsend release with the authorized `issues add-label` command
and `allowed_targets` checks for every tracker in `issues create`
([fullsend#10131](https://github.com/fullsend-ai/fullsend/issues/10131),
[fullsend#10132](https://github.com/fullsend-ai/fullsend/issues/10132)),
and with the `add-label` `--color` and `--description` options
([fullsend#10157](https://github.com/fullsend-ai/fullsend/issues/10157)).

## Multi-forge support

The retro agent supports both GitHub and GitLab. The harness
`forge.<platform>` sections configure platform-specific policies,
skills, env vars, and providers. Key differences from single-forge
setup:

- **`FULLSEND_FORGE`** is required. Set automatically by the harness
  `forge.<platform>.env` section (`"github"` or `"gitlab"`).
- **Policy** is `policies/base.yaml` for all forges. Network access is
  provided by profiles (`fullsend-gitlab-ro` for GitLab).
- **GitLab uses `curl`** instead of `gh` for API access. The GitLab
  profile (`fullsend-gitlab-ro`) allows `curl` for GitLab API
  endpoints only.
- **GitLab host validation** — `forge_validate_originating_url`
  validates the host against `CI_SERVER_HOST`, a GitLab CI predefined
  variable set automatically by the runner. Validation fails closed
  when `CI_SERVER_HOST` is not set. The GitLab profile in
  `profiles/fullsend-gitlab-ro.yaml` must also be updated.

## How the agent works

The retro agent reconstructs the full workflow graph — [triage](triage.md), [code](code.md), [review](review.md), [fix](fix.md), and human interactions — by fetching issue and PR timelines, agent run logs, and review threads.

1. **Pre-script** gathers metadata about the originating PR or issue.
2. **Sandbox** — the agent reads the full workflow history, identifies patterns (wasted cycles, missed context, repeated failures), checks in-flight and architectural work, and writes structured proposals. It uses the retro-analysis, retro-in-flight and finding-agent-runs skills. The agent cannot write files or edit code in the target repo.
3. **Validation loop** — output is checked against a schema, with up to 2 retries.
4. **Post-script** validates suppression evidence, reports unverified entries, and creates issues from valid proposals. Proposals whose titles match evidence-for patterns (e.g. "Evidence for #1234: ...") are filtered out and folded into the summary comment as evidence notes instead of being filed as issues. Optional in-flight output is checked per entry so malformed evidence does not discard the summary or valid sibling proposals.

When triggered via `/fs-retro`, the human's comment is passed to the agent as high-signal direction about what to focus on.

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental), **codex** (experimental). On pi, sub-agents run with the agent model, see [Fullsend pi docs](https://fullsend.sh/docs/runtimes/pi) on how to define a different model for sub-agents.

On codex, retro's sub-agents run as [native Codex children](https://fullsend.sh/docs/runtimes/codex#sub-agents), at most four at once, when both of these hold:

- harness security is on (`security.enabled`, the default);
- Codex resolves the parent model to [collaboration V1 or V2](https://fullsend.sh/docs/runtimes/codex#sub-agents) at its pinned version.

Even then, they do not in these cases:

- the parent model is a `gateway/` model;
- the parent is on V2 and a child model selects V2.

In every other case, the parent does the sub-agents' work itself, in one context.

Retro passes no `model`: every child runs on the run-level child model ([child models](https://fullsend.sh/docs/runtimes/codex#child-models)). The GitHub fleet workflows do not pass `FULLSEND_CODEX_SUBAGENT_MODEL`, so on that path set the run-level child model with `subagents.default` on the agent's `agents:` entry.

Retro has run this way only locally, not through the fleet workflows:

- On a V1 parent, once on macOS ([fullsend #6970](https://github.com/fullsend-ai/fullsend/issues/6970#issuecomment-6606379606)) and once on Fedora ([fullsend #6970](https://github.com/fullsend-ai/fullsend/issues/6970#issuecomment-6609114516)). In the Fedora run the parent passed `agent_type: "explore"` to all five children, where `agents/retro.md` says to pass none, so they ran the `explore` role's instructions instead of the `default` role's. The same parent sent overlapping waits to one child, fetched the PR's comments, reviews and files itself instead of in a child, and had the duplicate-search child judge overlap, which the retro-analysis skill leaves to the parent ([fullsend #9657](https://github.com/fullsend-ai/fullsend/issues/9657)).
- On a V2 parent, once on macOS ([fullsend #9085](https://github.com/fullsend-ai/fullsend/issues/9085#issuecomment-6920231259)).

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/retro.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/retro.yaml)
