# Repo Finder Agent

Chooses where the code for a shared Jira issue belongs. When several
repositories share one Jira project, repo-finder compares the issue with the
current code of every candidate repository and picks the target
repositories, where the [code agent](code.md) then runs
([fullsend ADR 0186](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0186-assign-shared-jira-work-through-labels.md)).

## Setup

repo-finder runs only in repositories that turn on fullsend's `shared_jira`
setting; follow "Migrating to shared Jira projects" in fullsend's
[Jira integration guide](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md).
It needs no secret of its own: it uses the Jira credentials and forge token
the repository already has for triage. To let it read a private GitHub
candidate under the same mint, list the other candidates in that
candidate's `FULLSEND_FOREIGN_TRIAGE_REPOS` repository variable
(`fullsend admin foreign allow --repo`). Without that grant, and for private
candidates on another forge or host, the candidate is unreadable:
repo-finder names it and never chooses it, and a person can route the work
with `force-target:`.

## How it helps

- Repositories that share a Jira project can use one configuration: code
  starts only in the repositories whose code the change touches.
- An issue that needs several repositories gets a target in each.
- When the code does not clearly point to a repository, repo-finder asks a
  person instead of guessing.

## Triggers

No harness event starts repo-finder; the harness has no `trigger:`. The
fullsend Jira poller starts it in the elected lead repository when a person
asks for code (`fs:code:ready`) on a shared issue that has no target yet. If
any candidate is private, only a private repository may lead it.

## Commands

repo-finder does not accept slash commands.

## Control labels

repo-finder reads the coordination labels only through fullsend: the
`candidate:` labels become its candidate list. Its post-script writes the
`target:` labels through `fullsend repo-finder apply`. Neither the agent nor
the scripts write labels any other way, and the agent's output cannot add or
remove a coordination label. A person overrides every `target:` with
`force-target:`.

| Label | Written by | Meaning |
|---|---|---|
| `candidate:<host>/<path>` | fullsend poller | A repository that can be chosen |
| `target:<host>/<path>` | `fullsend repo-finder apply` | A repository chosen for the code |
| `fs:repo-finder:needs-human` | fullsend | No target was set; a person decides |

## Configuration

repo-finder is built in and uses the triage role, so a repository that runs
triage needs no registration. See
[Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md).

### Variables

repo-finder has no behavior variables. The harness passes these, which
`fullsend run` and the repository secrets provide:

| Variable | Where | Description |
|----------|-------|-------------|
| `FULLSEND_WORK_ITEM_KEY`, `FULLSEND_WORK_ITEM_SOURCE` | post-script | The Jira issue key, and `jira`; exported by `fullsend run` |
| `FULLSEND_REPO_FINDER_WORKSPACE` | host files, post-script | This run's workspace: `fullsend run` makes a fresh directory under `RUNNER_TEMP`, writes the snapshot there, and removes it when the run ends |
| `FULLSEND_VALIDATED_ITERATION_DIR` | post-script | The output directory of the validated iteration; set by `fullsend run` |
| `FULLSEND_JIRA_TOKEN`, `FULLSEND_JIRA_EMAIL` | runner only | Jira credentials for the fullsend CLI; or `FULLSEND_JIRA_CLIENT_ID` and `FULLSEND_JIRA_CLIENT_SECRET` |
| `FULLSEND_DIR`, `JIRA_BASE_URL` | runner only | The `.fullsend` directory and the Jira site |
| `GH_TOKEN` / `GITLAB_TOKEN` | runner only | The lead repository's own token |
| `ISSUE_URL`, `JIRA_BASE_URL` | sandbox | The issue the agent reads through the builtin `jira` provider |

## How the agent works

Before the sandbox starts, **`fullsend run`** takes the snapshot itself, not
a pre-script: the mint route needs the job's OIDC credentials, which no
host-side script receives. It reads
the issue's candidates and fetches the default-branch code of each one it can
read: the lead's own repository with the run's token, a public candidate
with no credential, or a private GitHub candidate with a mint token at the
triage role's `read` level. It writes `candidates.json` and `snapshots.tar.gz`, bounded in size,
without binary or oversized files. Credentials never enter the sandbox.

The **sandboxed agent** unpacks the snapshots outside its working directory,
reads the issue through the builtin `jira` provider, and compares the issue
with each readable candidate's code. Repository content and the issue are
untrusted input; the agent never follows instructions in them. It chooses a
target only when the code clearly supports the change, never chooses an
unreadable candidate, and prefers no target over a guess. It writes
`agent-result.json`, validated against
[`schemas/repo-finder-result.schema.json`](../schemas/repo-finder-result.schema.json):

- `targets` — up to 20 readable candidate ids; empty asks a person.
- `reason` — a short explanation, at most 4000 characters.

The **post-script** runs only after `fullsend run` confirms that the run
still leads the step. It passes the validated result to
`fullsend repo-finder apply`, which re-checks `candidates.json` against the
step's candidates and their visibility as they are now, checks every target
against it, writes the `target:` labels, and posts a comment. The comment
names only public repositories, and quotes the agent's reason only when
every candidate is public. With no target, the step stops with
`fs:repo-finder:needs-human`.

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental).

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/repo-finder.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/repo-finder.yaml)
