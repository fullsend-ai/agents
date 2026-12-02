# CVE Agent

DRAFT. Answers one question about one work item: is this repository affected
by the CVE the work item names? It posts the answer on the work item, with the
evidence, and changes nothing else.

> **The extension is not on this branch.** The harness lists two extension
> folders, `plugins/cve-assessment` and `plugins/cve-init`. They hold the CVE
> assessment extension, which is maintained outside this repository and is not
> published yet. Until its maintainers add it, the agent can be read here but
> not run from this branch.

## Setup

Register the agent with the Pi runtime. The agent's only tool is a Pi
extension, and a harness cannot choose its runtime, so the entry has to say
it:

```yaml
agents:
  - name: cve
    source: https://raw.githubusercontent.com/fullsend-ai/agents/<commit>/harness/cve.yaml#sha256=<hash>
    runtime: pi
    model: <a model your installation serves>
```

In a `repos.yaml` manifest this goes inside a `config:` block. `fullsend agent
add` writes the commit and the hash for you. Nothing else is installed. Once
the extension is in this repository, it is fetched with the harness, from the
same commit.

On another runtime the extension is skipped and the agent has no tool, so the
run ends with "could not assess". The run does not fail earlier than that
([fullsend-ai/fullsend#9964](https://github.com/fullsend-ai/fullsend/issues/9964)).

## How it helps

- A vulnerability tracker gets a first answer in minutes, on the exact branch
  and commit that was read.
- Most trackers end at the first step. When no lockfile holds a version
  inside the advisory's vulnerable range, the agent says so and stops. No
  sandbox starts and no model runs.
- When a vulnerable version is locked, the answer separates what code
  checked (which version, in which lockfile) from what a model judged
  (whether the vulnerable code can be reached), and lists the evidence the
  model did not have.
- The same comment is updated on a rerun, so a work item carries one current
  answer.

## Triggers

A person comments `/fs-cve` on a work item: a GitHub issue, a GitLab issue or a
Jira issue. Nothing else starts the agent. A label does not, a bot's comment
does not, and a comment on a pull request or merge request does not.

Who may start it is decided by the installation's authorization settings, as
for every agent.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-cve` | Work item comment | Assesses the CVE the work item names, against the repository's checked-out branch |

The command takes no arguments. The CVE is the first identifier of the form
`CVE-2099-12345` in the work item's title or, when the title has none, in its
description. Comments are never read, so a later comment cannot change which
CVE a run is about.

## Control labels

None. The agent reads no label and sets none.

## Configuration

There is nothing to configure in the repository. The agent works from the work
item's CVE identifier, the public advisory for it and the checkout.

### Variables

| Variable | Read by | Meaning |
|---|---|---|
| `CVE_ADVISORY_FILE` | pre-script | Optional. Path of a file holding the JSON the public GitHub advisory database returns for the CVE. Use it on a runner with no route to that database. |
| `RUNNER_TEMP`, `RUNNER_TEMP_PROJECT_DIR` | pre-script, post-script | The job's temporary directory on GitHub and on GitLab. The staged inputs go under it. |
| `POST_CVE_DRY_RUN` | pre-script, post-script | `1` prints the comment instead of posting it. |

## How the agent works

```
pre-cve (runner, no model)
   │   CVE identifier from the work item's title or description
   │   public advisory for that CVE: affected npm packages and ranges
   │   every npm lockfile in the checkout: which versions are locked
   │
   ├── no affected version locked ──► comment "Not affected", run skipped
   ├── the checks cannot read the case ──► comment says why, run skipped
   │
   ▼   a vulnerable version is locked: inputs staged
cve agent (sandbox, Pi)
   │   one tool, `cve`, from plugins/cve-assessment: advisory, lockfile
   │   evidence and listed source files, read-only. The model records an
   │   assessment: affected, not affected or uncertain, each prerequisite of
   │   the advisory with a finding, and the evidence it did not have.
   ▼
post-cve (runner)
       reads the recorded assessment, checks it is for the work item's CVE,
       posts one comment
```

The pre-script sends one request to the public GitHub advisory database, and
the request holds only the CVE identifier. It runs nothing from the checkout
and installs nothing.

The sandbox gets no tracker credential and no tracker access. The agent has no
shell, cannot edit files and cannot read a file the pre-script did not list.

The post-script treats the recorded assessment as untrusted. It reads a fixed
set of fields, accepts four outcome words, flattens and caps every text it
shows, and refuses a record that names a different CVE than the work item.

### What it does not do yet

- **npm only.** The pre-script reads `package-lock.json` and
  `npm-shrinkwrap.json`. A Yarn or pnpm lockfile that names the package is
  reported as not settled. An advisory about another ecosystem is reported as
  not assessed.
- **GitHub-hosted sources only** for the model step. The evidence tool
  refuses a checkout whose origin is not on github.com. The lockfile checks
  work anywhere.
- **One lockfile per run** in the model step. Every lockfile appears in the
  facts table, and the model assesses the first one that locks a vulnerable
  version.
- **Decisive answers need the dependency's source.** The evidence tool accepts
  "affected" or "not affected" only with references to the dependency's own
  code and to the repository's use of it. The pre-script stages the advisory
  and the repository's call sites, not the dependency's code, so a
  dependency that is only pulled in by another package ends as "not settled".
- **No fix.** The agent writes no plan and opens no pull request. A person
  decides what happens next.

## Source

[`harness/cve.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/cve.yaml),
[`agents/cve.md`](https://github.com/fullsend-ai/agents/blob/main/agents/cve.md),
[`scripts/pre-cve.src.sh`](https://github.com/fullsend-ai/agents/blob/main/scripts/pre-cve.src.sh),
[`scripts/post-cve.src.sh`](https://github.com/fullsend-ai/agents/blob/main/scripts/post-cve.src.sh),
[`scripts/cve`](https://github.com/fullsend-ai/agents/tree/main/scripts/cve).
The two extension folders, `plugins/cve-assessment` and `plugins/cve-init`,
are not in this repository yet.
