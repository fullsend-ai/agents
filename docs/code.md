# Code Agent

![Code agent icon](icons/coder.png)

Implementation specialist that reads triaged issues, implements fixes or features following repository conventions, runs tests and linters, and commits to a local feature branch.

## Setup

No additional setup is required beyond the standard fullsend configuration.

## How it helps

- Triaged issues can go from "ready" to "PR open" without human involvement.
- Implementation follows repo conventions because the agent reads existing code, tests, and linter configs before writing.
- The agent cannot push arbitrary code — all changes are gated before reaching the repository.

## Triggers

The code agent is triggered when the `fs:code:ready` label (or leftover `ready-to-code`) is applied to an issue, or via the `/fs-code` command. On a Jira issue only the label starts it, because comments do not start agents on Jira ([fullsend ADR 0096](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0096-request-agents-on-jira-by-label-only.md)). To run it again there, add the label again, removing it first if it is still on the issue. GitHub and GitLab issues accept both.

The harness also declares a CEL `trigger:` for fullsend's harness dispatch: the `fs:code:ready` or leftover `ready-to-code` label added to a work item (by a human or a bot), or `/fs-code` from a human on a work item. Work items can be GitHub issues, GitLab issues or Jira issues, so a Jira poller that dispatches the code agent matches the same label events. Before matching, the poller drops the events of bot accounts, except label additions by its own account or by an account that the repository's `jira` entry lists by account ID. Whether the `fs:code:ready` that triage adds when it promotes a Jira issue then starts the code agent depends on how the repository authorizes Jira labels (see fullsend's [Labels that bots add](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/jira-integration.md#labels-that-bots-add)). Where it does not, a person removes that label and adds it back. The poller also drops Jira comments (ADR 0096), so `/fs-code` never matches on Jira. PR and MR comments do not match. Dispatch does not evaluate it for the built-in code agent on GitHub or GitLab yet, so the routing above is what runs there today.

## Commands

| Command | Where | Effect |
|---------|-------|--------|
| `/fs-code` | Issue comment | Triggers the code agent on the issue |

Requires write-level repository permission (admin, maintain, or write).

The `/fs-code` command accepts an optional `--force` flag. It can only be used
on issues (not PRs). `--force` bypasses the existing-PR check and the
tracking-issue check (issues that have GitHub sub-issues or GitLab child
work items).

On Jira issues `--force` bypasses nothing, and `/fs-code` does not work (see
[Triggers](#triggers)).
When the code agent skips a Jira issue because open pull requests already
address it, close every pull request its comment lists, then add the
`fs:code:ready` label again, removing it first if it is still on the issue.
When it skips because the issue has child issues, add the label to the child
issues instead, removing it first from any child that still has it.

## Control labels

| Label | Meaning |
|-------|---------|
| `fs:code:ready` | Triggers the code agent (on Jira, whether the label that triage adds starts it depends on how the repository authorizes Jira labels; see [Triggers](#triggers)). Applied by the [triage](triage.md) agent for low-risk categories (bug, documentation, performance), or manually by a human for feature work after prioritization. Not applied when the triage result sets `requires_workflow_changes`, since the code agent cannot modify workflow files. Auto-promotion is also subject to `TRIAGE_AUTO_CODE` — see [Ready-to-code promotion](triage.md#fs:code:ready-promotion) — and never happens while the issue carries a [skip label](triage.md#skip-labels). |
| `fs:review:ready` | Applied by the code agent after pushing a PR. In per-repo installs, triggers the [review agent](review.md) when applied to a PR. Also marks workflow state for humans and the [retro agent](retro.md). |
| `fs:code:failed` | Last-resort fallback applied to the issue when the post-code script fails and cannot post a failure comment even after retrying transient forge errors. Does not trigger or block the agent — it exists purely so the failure stays discoverable when the forge outage also swallows the comment. |

Before upgrading, update failure alerts to match either `code-agent-failed`
or `fs:code:failed`. Test each spelling separately and count each issue
only once if both labels are present. New failures use only `fs:code:failed`.

## Configuration

See [Customizing with AGENTS.md](https://fullsend.sh/docs/guides/user/customizing-with-agents-md) and
[Customizing with Skills](https://fullsend.sh/docs/guides/user/customizing-with-skills).

### Variables

| Variable | Description | Default | Valid values |
|----------|-------------|---------|--------------|
| `CODE_JIRA_STARTED_TRANSITION` | Named Jira transition after Jira preflight accepts the run, before sandbox creation; configure through a derived harness's `env.runner`. See [Jira workflow transitions](#jira-workflow-transitions). | `"off"` (disabled) | Exact Jira transition name, or `"off"` |
| `CODE_JIRA_PR_READY_TRANSITION` | Named Jira transition to execute after the post-script confirms an open, non-draft PR/MR; configure through a derived harness's `env.runner`. See [Jira workflow transitions](#jira-workflow-transitions). | `"off"` (disabled) | Exact Jira transition name, or `"off"` |
| `CODE_JIRA_PARENT_CONTEXT_MAX_HOPS` | How many Jira parent levels the agent reads for context on Jira-sourced runs, counting the immediate parent as level 1. See [Jira parent context](#jira-parent-context). Sandbox only. | `"1"` | Positive integer; anything else falls back to `1` |
| `FULLSEND_JIRA_ORIGIN_HMAC_KEY` | Secret used by the trusted runner post-script to sign Jira-origin records. Runner only; never put it in `env.sandbox`. | unset | At least 32 bytes; configure the same secret for code signing and fix verification |
| `CODE_ALLOWED_TARGET_BRANCHES` | Restricts which branches the code agent can target when pushing. Declared in `env.runner` of `harness/code.yaml`, so it can be set in the agent's `harness:` block or a derived harness's `env.runner`. See [Allowed target branches](#allowed-target-branches). The post-code script validates the agent's chosen target branch against it before pushing. It is never injected into the sandbox. | `""` (repo default branch only, auto-detected via forge API; falls back to `main`) | Comma-separated branch names (e.g. `main,develop`) or `*` for any branch |
| `FULLSEND_FORGE` | Forge platform. Set automatically by the harness overlay `env` section (matched via `when: 'runtime.forge == "<platform>"'`). | (set by harness) | `"github"`, `"gitlab"` |
| `FULLSEND_TRACKER` | Source tracker for the work item (matches triage convention). When set to `"jira"`, the code agent reads the Jira work item directly via provider-backed Jira API access (fullsend's builtin `jira` provider handles credential injection at the network layer). Set by the Jira-source overlay in `harness/code.yaml`. | (unset — forge-native) | `"jira"` |
| `CODE_STARTED_BY_LABEL` | `"true"` when a label added on a Jira issue started the run. fullsend removes that label as the run starts (fullsend ADR 0096), so the code agent does not stop for the missing `fs:code:ready` label. Set by an overlay in `harness/code.yaml`; a `/fs-code` run never sets it. | (unset) | `"true"` |
| `ISSUE_NUMBER` | Numeric source issue identifier used when the source tracker is the target forge. It is optional for external-tracker runs because that work-item key is not a target-forge issue number. | (set by forge-native workflows) | Positive integer |
| `CODE_AUTO_MERGE` | Set to `"true"` to enable auto-merge on PRs/MRs created by the code agent. On GitHub, uses `gh pr merge --auto`; on GitLab, uses `merge_when_pipeline_succeeds`. Requires branch protection with required reviews or status checks on the target branch. Read directly from the runner environment (not declared in `env.runner`). | `""` (disabled) | `"true"` to enable |
| `CODE_AUTO_MERGE_METHOD` | Merge method for auto-merge: `"squash"`, `"rebase"`, or `"merge"`. When unset, auto-detected from the repo's allowed merge methods (prefers squash). Omitted automatically when the target branch uses a merge queue. Ignored unless `CODE_AUTO_MERGE` is `"true"`. | Auto-detected (prefers squash) | `"squash"`, `"rebase"`, `"merge"` |
| `FULLSEND_APP_SET` | GitHub App identity prefix for custom deployments. The pre-script derives the bot/coder bot logins (`<prefix>[bot]` / `<prefix>-coder[bot]`) excluded from the existing-PR check, so PRs opened by a custom coder bot aren't misclassified as human PRs. | `"fullsend-ai"` | Any GitHub App identity prefix |
| `GITHUB_SIGNED_COMMITS` | Set to `"true"` to publish the branch through the GitHub Git Data API so GitHub signs the commits (see [Signed commits](#signed-commits)); anything else keeps `git push`. The default is set in the GitHub overlay of `harness/code.yaml` (and `harness/fix.yaml` for the fix agent); override per repo via `base:` composition. | `"false"` | `"true"`, `"false"` |

### Allowed target branches

By default the code agent can only open PRs/MRs against the repository's
default branch. If the agent targets another branch, the post-code script
changes the target to the default branch. To let it target other branches
(for example, to backport fixes to a maintenance branch), set
`CODE_ALLOWED_TARGET_BRANCHES` next to the other code agent variables. When
the list is set, a target branch that is not on it fails the run instead of
being changed.

On fullsend versions supporting agent harness overrides (ADR 0162), set it in
the code agent's `harness:` block in your fullsend configuration. If your
code agent entry pins `harness/code.yaml` to a commit, that commit must
include this declaration.

```yaml
# .fullsend/config.yaml
agents:
  - name: code
    harness:
      env:
        runner:
          CODE_ALLOWED_TARGET_BRANCHES: "main,sustaining-engineering"
```

Alternatively, set it in `env.runner` of a derived harness that uses `base:`
composition (see [How to configure](#how-to-configure)).

A `harness:` block can only change variables the base harness declares.
`CODE_ALLOWED_TARGET_BRANCHES` is declared in `harness/code.yaml` with an
empty default, so the override works; undeclared variables still need a
derived harness. Use `*` to allow any branch. The agent picks the target
branch from the issue (for example, an issue that names a release branch).

## How the agent works

The code agent follows a three-phase pipeline: pre-script, sandbox execution, post-script.

1. **Pre-script** validates inputs on the runner before sandbox creation. It also checks for open PRs linked to the issue, and skips tracking issues that have sub-issues (GitHub sub-issues or GitLab work-item children). `/fs-code --force` bypasses both checks; it is not available on Jira (see [Commands](#commands)).
2. **Sandbox** — the agent reads the issue, explores the codebase, writes code, runs tests and linters, and commits locally. It has restricted network access (enforced by OpenShell).
3. **Post-script** runs on the runner: it performs protected path checks, secret scanning, pre-commit checks, publishes the branch, creates the PR, and best-effort assigns the PR to a human owner (latest `/fs-code` invoker, else issue assignee, else issue author).

This separation ensures the agent never has direct write access to the repository.

### Recovering work when the post-script fails

If the post-script fails before the branch is pushed, for example when the
push is rejected because the changes touch `.github/workflows/` or the run
was killed before committing, the agent's work would otherwise be lost with
the runner. The post-script snapshots it first: commits, staged and modified
files, and untracked files, excluding agent working directories; once
pre-commit hooks have run, only committed work is saved. It writes a
binary-safe patch against the starting commit to `recovery/agent-work.patch`
(with a `README.md`) in the run's output directory. Saving the patch there is
separate from its availability in uploaded artifacts: it can be downloaded from
the workflow run only when the artifact policy uploads the full output
(`artifacts.content: all`). With `artifacts.content: metadata` or `none` the
patch is still written to the run output directory but is not uploaded, and it
is discarded with the runner. The failure comment says so. Fullsend's artifact
policy is unchanged. The failure comment lists the starting commit, the
changed and untracked paths, and the commands to apply the patch. For a
workflow-permission rejection it also explains that the pull request must be
opened manually, or the workflow changes removed before retrying. The starting
commit is the merge base with the verified remote target, or the pinned
target tip for unrelated histories. If the target cannot be verified, the
comment reports recovery as unavailable. The sandbox's local tracking refs
cannot select the recovery base. The recovery files are never written through a symlinked
recovery directory or destination file.

The patch is secret-scanned with the same built-in-rules text scan used for
PR descriptions before it is written. If that scan finds a possible secret
or cannot run, the failure was itself a secret-scan block, or the changes
include binary files (which the text scan cannot inspect), the patch is
withheld: nothing is written, and the comment reports only the changed paths
and the reason. The path lists get the same scan; if it finds a possible
secret in a path or cannot run, the lists are replaced by counts. No recovery files are written on a successful run, when the
branch was already pushed, or when there are no changes. A process killed
before the post-script runs is not covered.

When the fix belongs in another repository, the agent reports the upstream
repository, file, and required change without making a commit or restructuring
this repository. The agent also sets `no_pr_reason` to a short explanation
whenever it stops without a commit for another reason (gate label, already
fixed, blocked, missing acceptance criteria). On GitHub, GitLab and Jira
source issues, the no-PR path prefers `no_pr_reason`, falling back to `pr_body` for older
agent outputs. It sanitizes and secret-scans the complete selected explanation,
then keeps its first 30 lines and adds a `... truncated` marker when more lines
remain. This fixed agent-context limit is independent of
`POST_FAILURE_DETAIL_MAX_LINES`, which controls failure-log tails. It posts the
result as "Agent context" under a generic "No PR created — agent determined no
changes needed" notice with retry guidance.
Keep escalation text under 25 lines, put the repository, file, and required
change first, and omit the normal PR template. On a Jira issue the notice
goes to an outcome comment with its own marker, so a rerun edits it and it
never replaces the PR/MR link comment. Other external trackers emit only a
generic notice in the job log.

If the target is referenced by a pinned SHA and the upstream fix has not
landed in a newer commit reachable from the intended upstream reference, the
escalation should name the current pin and say this repository will need a
follow-up pin bump. Once the fix is merged and verified in a newer commit
reachable from the intended upstream reference, the agent can bump the pin
here in a normal PR, even when the issue did not separately ask for that bump.
An explicit request to change the reference itself also receives a normal PR.

Agent-authored PR/MR descriptions, and optional "Agent context" in no-PR issue
comments, are secret-scanned before publication. The description is scanned
after trailer removal and normalization, whether it came from the agent's
`pr_body` or the commit-body fallback. These text scans use the scanner's
built-in rules in a private temporary directory, ignore inline
`gitleaks:allow` markers, and disregard `GITLEAKS_CONFIG`,
`GITLEAKS_CONFIG_TOML`, and repository ignore files. Commit-history scans
use the repository's scan configuration from the target branch, also ignore
inline `gitleaks:allow` markers, and inspect patch content. They do not scan
commit subjects or bodies, and PR/MR titles are also published without a
text scan. If a text scan finds a secret or cannot complete, the issue comment
omits optional context, and the PR/MR description uses a generic fallback. A
rejected PR body falls back to the normalized commit body only if that text
passes the same scan. Raw text-scan diagnostics are not logged.
The Jira no-PR notice gets the same sanitization and context secret scan.

### Reruns on an open pull request

When you run the code agent again and its branch already backs an open pull
request, the new run replaces the code agent's earlier commits on that branch.
The post-script refuses the push if the branch holds a commit by anyone else,
and names that commit in a failure comment. That includes a commit by you or
the fix agent, a code agent commit you amended, and the merge commit GitHub's
**Update branch** button adds.
To start over, close the pull request and run the code agent again, which
deletes the old branch; to keep the existing work, ask for changes on the open
pull request instead.

### Signed commits

With `GITHUB_SIGNED_COMMITS` set to `"true"` (it is `"false"` by default),
the post-script rebuilds each commit produced by the agent through the
[Git Data API](https://docs.github.com/en/rest/git) with the App
installation token, which causes GitHub to sign every commit it creates.
The result shows as **Verified** in GitHub. With any other value the
branch is pushed with `git push` and the rest of this section does not
apply.

Compared to `git push`:

- The author becomes the App's bot user. The identity the commit was made
  with is kept in an `Authored-by: name <email>` trailer, which the fix
  agent and its post-script read to tell fix-agent commits from code-agent
  and human ones.
- The branch ref moves with a compare-and-swap, so a `--force-with-lease`
  publish is refused when the branch moved since the post-script last
  fetched it.
- A signature made inside the sandbox (gitsign or SSH signing configured
  through the harness env) is not preserved; the published commit carries
  GitHub's signature instead. When GitHub does not sign a commit, the
  publish fails under an App installation token and proceeds with a
  warning under any other token, which never gets a signature.
- Each blob not already in the parent tree or uploaded earlier in the
  same push, plus each tree and commit, is one request against GitHub's
  [secondary rate limit](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api#about-secondary-rate-limits)
  (about 80 content-creating requests per minute, 500 per hour). A burst
  is retried; a commit touching more files than the hourly limit allows
  fails with the API's rate-limit error.

On GitLab the branch is always pushed with `git push`.

### Signed-off-by trailers

Agents must not sign off their commits — DCO is a human attestation, and the
DCO app waives bot authors. If an agent adds the trailer anyway, the
post-script **removes it and continues** rather than discarding the run.

Only commits the agent authored are rewritten. A human's sign-off on the same
branch is left alone, including after the agent rebases (a rebase re-stamps the
committer, so the author is what decides):

```text
--- before ---
6f56c9e 123+fullsend-ai-coder[bot]@… | fix: agent change | signoff=fullsend-ai-coder <123+…>
c07aea4 human@example.com            | feat: human work  | signoff=Real Human <human@example.com>

--- after ---
d72d44c 123+fullsend-ai-coder[bot]@… | fix: agent change | signoff=
c07aea4 human@example.com            | feat: human work  | signoff=Real Human <human@example.com>
```

The agent's commit is rewritten (`6f56c9e` → `d72d44c`); the human's keeps both
its trailer and its SHA. Author, committer and both dates are preserved on
rewritten commits, and the rest of the message is untouched.

The PR body records what happened:

```text
- [x] Removed Signed-off-by trailer from 1 agent commit(s)
```

On a branch that already has an open PR, the same note is posted as a comment
instead, because that path exits before the PR body is built.

The run only fails on a trailer if the rewrite itself could not run — for
example an unstaged change to a tracked file, which `git filter-branch` refuses.
That is reported as **Signed-off-by strip failed**, distinct from
**Signed-off-by rejected**, which now means only that a trailer survived a
rewrite that reported success.

The validation loop does not fail on the trailer either: it soft-passes and
leaves the repair to the post-script, so a trailer never costs a retry
iteration.

### Pre-commit hooks on the runner

The validation loop (`scripts/validate-code-output.sh`) and both post-scripts (`scripts/post-code.sh`, `scripts/post-fix.sh`) run repository pre-commit hooks and tool installers in a restricted gate on the runner.

| Change | Behaviour | What to do |
|--------|-----------|------------|
| **Allowlisted environment** | Hooks and installers receive only the [allowed hook environment variables](#allowed-hook-environment-variables) below. npm registry variables and `GOPROXY` are not passed. Withheld variable names are logged once; values are never logged. | Do not rely on arbitrary job environment variables inside hooks. For npm registries or `GOPROXY`, write user configuration under the job's `HOME` in a job step before the harness (`npm config set registry ...`, `go env -w GOPROXY=...`); hooks keep `HOME`. |
| **No new privileges** | On non-root Linux runners, hooks and tool installers run under `setpriv --no-new-privs`, so `sudo` and `apt` installs inside the gate fail. | Pre-install required system packages in the runner image or in a job step before running the harness. |
| **Required `pre-commit`** | In the post-scripts, when `.pre-commit-config.yaml` is present and `pre-commit` is missing and cannot be installed (or `setpriv` is missing on non-root Linux), the gate fails with category `setup-error` instead of skipping. | Install `pre-commit` (and `util-linux` for `setpriv` on non-root Linux) in the runner image or make `pip`/`pipx` available. |
| **Jira writes need an absolute `FULLSEND_DIR`** | In a Jira-sourced run the post-script reads the tracker settings from the config files in `FULLSEND_DIR` and no longer from a path relative to the checked-out repository. With a relative `FULLSEND_DIR` the Jira update is not attempted: the log says why, and the post-script fails after the PR is opened or updated, as it does for any other failed Jira write. | Nothing with the stock harness. A custom harness sets `FULLSEND_DIR: "${FULLSEND_DIR}"` under `env.runner`. |
| **Scan configuration from the target branch** | The post-scripts' secret scans of the agent's commits read `.gitleaks.toml` and `.gitleaksignore` from the target branch, not from the branch being scanned, so an edit to these files takes effect only after it is merged. Scans of commit messages and other text use the built-in rules only. A file that `.gitleaks.toml` loads with `[extend] path` is read from the target branch too: write the value as `path = "..."`, relative to the repository root and without `..`. Up to two nested `[extend]` files load, which is the gitleaks limit. Each of these files must be a regular file on the target branch, not a symlink. Otherwise the scan stops, and the job log says which file could not be loaded. | Merge a change to the scan configuration into the target branch before you start a run that relies on it. On the target branch, replace a symlinked `.gitleaks.toml`, `.gitleaksignore` or extended file with the file itself. |
| **Inline allow comments ignored in commit scans** | The post-scripts' secret scans of the agent's commits ignore inline `gitleaks:allow` comments, so a secret-shaped line in those commits fails the scan even when it carries the comment. These scans run git with fixed settings instead of the repository's own. A scan that cannot read every commit in the range stops the run instead of passing. | To allow a known test value, add an `[[allowlists]]` entry to `.gitleaks.toml` with `targetRules` and `regexes` that match the whole value (for example `'''^my-test-value$'''`), and merge it into the target branch before you start a run. Don't add `paths`: merge content is scanned without file names, so an entry limited by `paths` does not apply there. A `.gitleaksignore` entry names one commit, so it does not cover a later agent commit. |
| **User git configuration is not read** | Git commands that the scripts run do not read the job user's `~/.gitconfig`. The scripts take only the user name and email from it, each only when the matching `GIT_AUTHOR_*` and `GIT_COMMITTER_*` variables are not set. | For a CA bundle or a proxy, use `GIT_SSL_CAINFO` or `GIT_SSL_CAPATH`, the proxy variables, or the system git configuration. |
| **`.git/config` is reduced to an allowlist** | Settings in the checkout's `.git/config` that are not on the allowlist are removed when the script starts and after the hooks run. `.git/config.worktree` and `.git/info/attributes` are deleted. CA settings are kept. | Pass values to a later step in another way, such as a step output or a file. |
| **Git hooks do not run** | No git hooks run for the scripts' own git commands, including the push. | Put checks in `.pre-commit-config.yaml` or in CI. |
| **LFS objects are not uploaded** | The push does not upload LFS objects, so the branch has pointer files without the objects. | Add LFS files in a commit of your own. |

#### Allowed hook environment variables

Source of truth: `GATE_ENV_ALLOWED_NAMES` (and `_gate_env_allowed`) in `scripts/lib/gate-run.lib.sh`. The scripts always set `PATH` (`~/.local/bin` plus the job's original `PATH`), `HOME` (the job's original `HOME`), and `TMPDIR` (a private temporary directory for the gate). All other forwarded variables come from these groups:

- **Identity and shell:** `USER`, `LOGNAME`, `SHELL`, `TERM`, `TEMP`, `TMP`, `GIT_AUTHOR_*`, `GIT_COMMITTER_*`
- **Locale and time:** `LANG`, `LANGUAGE`, `LC_*`, `TZ`, `NO_COLOR`, `XDG_*_HOME`
- **Hook control:** `CI`, `SKIP`, `GITHUB_ACTIONS`, `PRE_COMMIT_HOME`
- **Go:** `GOPATH`, `GOMODCACHE`, `GOCACHE`, `GOROOT`, `GOTOOLCHAIN`, `GOPRIVATE`, `GONOSUMDB`, `GONOPROXY`
- **Rust:** `CARGO_HOME`, `RUSTUP_HOME`
- **Python:** `VIRTUAL_ENV`, `PIP_CACHE_DIR`, `UV_CACHE_DIR`
- **Node:** `NPM_CONFIG_CACHE`, `NODE_PATH`
- **Certificates:** `SSL_CERT_FILE`, `SSL_CERT_DIR`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `NODE_EXTRA_CA_CERTS`, `GIT_SSL_CAINFO`, `GIT_SSL_CAPATH`
- **Proxies:** `NO_PROXY`, `no_proxy`, and (passed with user and password removed; non-plain URLs are withheld) `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `http_proxy`, `https_proxy`, `all_proxy`
- **Pip indexes:** `PIP_INDEX_URL`, `PIP_EXTRA_INDEX_URL` (passed with user and password removed; non-plain URLs are withheld)

In the post-scripts, if a hook changes `.git/config`, refs, `HEAD`, `.git/config.worktree`, in-progress git operation files, or pinned inputs during the gate, the run stops with category **`gate-tamper`** and nothing is pushed. In the validation loop, a missing `pre-commit` is a warning and a `gate-tamper` fails that iteration.

**Runner requirements:**
- `bash` 4.3 or later and `git` 2.31 or later.
- `setpriv` on non-root Linux runners.
- `python3` with `jsonschema` 4.0 or later (`Draft202012Validator`) importable under `python3 -I` (isolated mode):

| Runner | What to do |
|--------|------------|
| GitHub with the fullsend action (`v0.60.0-rc.1` or later, or a `main` commit from `733087b8c` on) | Nothing to do — provided by the action. |
| GitLab with the fullsend runner image | Nothing to do — provided by the image. |
| Other Fedora or RHEL 10 runner | Install the OS package `python3-jsonschema`. |
| Other RHEL 9 runner | As root, run `python3 -m pip install --prefix=/usr 'jsonschema>=4'` (the OS package is 3.2.0 and too old; a plain root `pip install` writes to `/usr/local`, which `python3 -I` does not read on Fedora and RHEL). |

- System-wide installations of `git`, `curl`, `jq`, `python3`, `gh` (on GitHub), and `git-lfs` (for LFS repositories): the tools themselves must be root-owned and not writable by the job user, in directories with the same property.
- Tool directories (`git`, `jq`, `python3`, `curl`, `setpriv`, `gh`) and every parent directory up to `/` must be owned by root and not writable by the job user; if any directory fails, the script refuses the run and names the failing directory. On GitHub Actions runners with passwordless `sudo`, the pre-script restores root ownership of `/usr` when an earlier setup step changed it; a runner without passwordless `sudo` needs `sudo chown root:root /usr` once.

## Custom sandbox image

The code agent runs inside a sandbox container built from the universal
`ghcr.io/fullsend-ai/fullsend-code:latest` image. This image ships common
build tools (Go, Python, Node 22, npm, pip, git, pre-commit, gitleaks,
shellcheck, jq) but cannot cover every project's toolchain. If your
project requires tools that are not pre-installed — for example a
different Node version, pnpm, Rust, or project-specific CLI tools — you
need a custom image.

### When you need a custom image

- The project's contributing guide requires a tool that is not in the
  universal image (e.g., Node 24, pnpm, Bazel, Rust toolchain).
- Tests or linters depend on system packages not present in the sandbox.
- The agent logs show it cannot run the project's test or lint command
  because a required binary is missing.

### Image requirements

A custom image must work within the constraints enforced by the sandbox
policy ([`policies/base.yaml`](https://github.com/fullsend-ai/agents/blob/main/policies/base.yaml)) and network
profiles ([`profiles/`](https://github.com/fullsend-ai/agents/tree/main/profiles)):

| Requirement | Detail |
|-------------|--------|
| **Base image** | Extend from `ghcr.io/fullsend-ai/fullsend-code:latest` to inherit the agent runtime, pre-installed tools, and security scanning binaries. |
| **User/group** | The sandbox runs as `sandbox:sandbox`. Installed tools must be executable by this user. |
| **Filesystem layout** | The working directory is `/sandbox/workspace`. Read-write access is limited to `/sandbox` and `/tmp`. System paths (`/usr`, `/lib`, `/etc`) are read-only at runtime — install packages at build time, not in an entrypoint. |
| **Network access** | The sandbox restricts outbound network to specific hosts and binaries (Vertex AI, forge API, package registries). Arbitrary HTTP access is blocked. Tools that phone home at startup may fail. |
| **Required binaries** | Sandbox: `git`, `scan-secrets`, `pre-commit` must remain on `PATH` (plus `gh` on GitHub, `curl` on GitLab). Runner: `git`, `curl`, `jq`, `python3`, `setpriv` (non-root Linux), `gh` (GitHub), and `git-lfs` (LFS repos) must themselves be root-owned and not writable by the job user, in directories with the same property on `PATH`. Do not remove or shadow them. |

### How to build

Create a `Dockerfile` in your project repository that extends the base
image and adds project-specific tooling:

```dockerfile
FROM ghcr.io/fullsend-ai/fullsend-code:latest

# Example: install Node 24 and pnpm
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y nodejs \
    && npm install -g pnpm

# Example: install a Rust toolchain
# RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | \
#     sh -s -- -y --default-toolchain stable
# ENV PATH="/root/.cargo/bin:${PATH}"
```

Build and push the image to a container registry accessible from your
CI runners:

```bash
docker build -t ghcr.io/<org>/<repo>-code:latest .
docker push ghcr.io/<org>/<repo>-code:latest
```

### How to configure

Create a custom harness for the code agent at `.fullsend/code.yaml`
overriding the image with your's:

```yaml
# .fullsend/code.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/code.yaml#sha256=<sha256sum>
image: ghcr.io/<org>/<repo>-code:latest
```

To get the `<SHA>` and `<sha256sum>` values use:

```bash
SHA=$(curl -s https://api.github.com/repos/fullsend-ai/agents/commits/main | jq -r '.sha')
HASH=$(curl -sL "https://raw.githubusercontent.com/fullsend-ai/agents/${SHA}/harness/code.yaml" | sha256sum | awk '{print $1}')
echo "https://raw.githubusercontent.com/fullsend-ai/agents/${SHA}/harness/code.yaml#sha256=${HASH}"
```

The harnesses on `main` name fullsend's built-in providers by bare name
(`vertex-ai`, `package-registries`, ...), so pin a `<SHA>` from `main` only
with a fullsend release that resolves them
([fullsend-ai/fullsend#7995](https://github.com/fullsend-ai/fullsend/pull/7995)
or later). With an older fullsend, pin the `fullsend-ai/agents` tag that
matches your fullsend version instead.

And then reference that harness in your `.fullsend/config.yaml`:

```yaml
# .fullsend/config.yaml

agents:
  - name: code
    source: code.yaml
```

The same field exists in `harness/fix.yaml` (the [fix agent](fix.md)
shares the sandbox image). Update both if your project uses the fix
agent.

### PR assignee resolution

The post-script assigns a human owner to each PR it creates. When no human candidate is found,
the PR is unassigned. The idea behind this is that the assignee takes care of the PR as it cares
about its contents.

The precedence is as follows:

1. `/fs-code` invoker.
2. First assignee of the issue.
3. Issue author.

**Note**: bots are filtered (`*[bot]`, `app/*`, `dependabot`). The resolution logic lives in
[`scripts/lib/pr-assignee.lib.sh`](https://github.com/fullsend-ai/agents/blob/main/scripts/lib/pr-assignee.lib.sh).

## Multi-forge support

The code agent supports both GitHub and GitLab, and can also consume
work items from Jira. The harness uses `overlays:` with CEL `when:`
expressions to configure platform-specific policies, skills, and env
vars. Key differences from single-forge setup:

- **`FULLSEND_FORGE`** is required. Set automatically by the matching
  forge overlay's `env` section (`"github"` or `"gitlab"`).
- **`ISSUE_URL`** replaces `GITHUB_ISSUE_URL` in scripts. The
  per-forge env file (`env/github/code.env` or `env/gitlab/code.env`)
  maps the platform-specific variable to `ISSUE_URL`.
- **Jira-source overlay** — when the work item originates from Jira
  (`event.source.system == "jira"`), a dedicated overlay lets the sandbox
  read the Jira work item via the REST API:
  - It attaches fullsend's builtin `jira` provider (profile
    `fullsend-jira`,
    [fullsend-ai/fullsend#9233](https://github.com/fullsend-ai/fullsend/pull/9233)),
    which reads the Jira credentials on the host (see below).
  - The skills read the token on every call from
    `/sandbox/fullsend-jira/token`, falling back to `JIRA_TOKEN`, and send
    it with `--user` (Basic auth) when `JIRA_USER_EMAIL` is set and
    `--oauth2-bearer` (Bearer auth) when it is empty.
  - That token is the provider's opaque placeholder; OpenShell replaces it
    in the Authorization header at the proxy boundary, so the real
    credential never reaches sandbox config or env files. With OAuth 2.0
    client credentials, `fullsend run` mints the access token and
    rewrites the placeholder file when it refreshes it.
  - Requests go to `JIRA_API_URL` (the Atlassian API gateway) and fall
    back to `JIRA_BASE_URL` when it is empty. `JIRA_API_URL` and
    `JIRA_USER_EMAIL` reach the sandbox through the expanded
    `env/jira/code.env` host file, so an unset value is empty instead of
    failing the run.
  - It loads the `jira-forge` skill. The agent uses its Parent Issue
    recipe to read the work item's ancestors (`fields.parent`) as
    context, up to `CODE_JIRA_PARENT_CONTEXT_MAX_HOPS` levels (default 1,
    the immediate parent only). See [Jira parent context](#jira-parent-context).
  - It stages the work item's document attachments, and its immediate
    parent's, on the runner in a per-CI-job directory and delivers
    them to the sandbox; see
    [Jira document attachments](#jira-document-attachments).
  - The overlay composes with the target-forge overlay (GitHub or GitLab)
    via merge-all-matching.
- **External work-item identity** — when the source tracker differs from the
  target forge, the code agent derives the key from `ISSUE_URL`.
  Branch names and PR text use that key and link the source URL; they do not
  invent a numeric target-forge issue reference. Target-forge issue comments
  and assignee lookup are skipped when no such issue exists. The source
  tracker comes from `FULLSEND_TRACKER`, or from `FULLSEND_WORK_ITEM_SOURCE`
  (exported by `fullsend run`) when that is unset. If both are set and
  disagree, the run stops.
- **Jira origin metadata** — the trusted post-script adds a signed
  `fullsend:work-item` HTML comment to the managed post-script verification
  footer after the forge returns the PR/MR number. The signature binds the
  forge, repository, PR/MR number, work-item key, and URL. The run stops before
  pushing the branch when the key, URL, and `JIRA_BASE_URL` disagree. Fix-agent description updates preserve
  this record, and `fullsend:work-item` comments in agent-written descriptions
  are dropped, except literal examples inside Markdown code spans or closed
  fenced blocks. If an existing origin record falls outside the preserved footer,
  the description update is skipped with a warning rather than moving the record.
  A Jira link in an otherwise forge-originated PR does not add the record;
  existing PRs are not backfilled by this creation path.
- **Jira results** — after a Jira-sourced run creates or updates the PR/MR,
  the post-script posts a short code-stage update with the PR/MR URL to the
  Jira issue through `fullsend issues post-comment --tracker jira`. The
  comment uses the fixed marker `<!-- fullsend:code-agent -->`, so a retried
  run edits it instead of adding another. The post-script runs the CLI with
  the runner-only credentials of the selected mode: `FULLSEND_JIRA_TOKEN`
  (plus `FULLSEND_JIRA_EMAIL` for bot-user Basic auth), or
  `FULLSEND_JIRA_CLIENT_ID` and `FULLSEND_JIRA_CLIENT_SECRET`. It passes
  `--fullsend-dir "${FULLSEND_DIR}"`, so the CLI takes the Jira site and API
  gateway from `tracker.jira` in that directory's `config.yaml`. This needs
  a fullsend release that includes the config-backed Jira commands
  ([fullsend-ai/fullsend#9078](https://github.com/fullsend-ai/fullsend/pull/9078)).

  Jira secrets — set exactly one of the two credential modes:

  - **Static token:** `FULLSEND_JIRA_TOKEN`. A bot user's token also needs
    `FULLSEND_JIRA_EMAIL`; a service account's scoped token does not.
  - **OAuth 2.0 client credentials:** `FULLSEND_JIRA_CLIENT_ID` and
    `FULLSEND_JIRA_CLIENT_SECRET` of an Atlassian service account, with
    `FULLSEND_JIRA_TOKEN` and `FULLSEND_JIRA_EMAIL` unset. The Jira overlay
    maps both to `env.runner` only; the secret never reaches the sandbox, a
    provider value or a host file. In this mode the post-script runs the CLI with
    the client variables (and no `FULLSEND_JIRA_TOKEN`), so the CLI
    mints its own token, and host-side REST calls mint a short-lived
    token and require `JIRA_API_URL` (the
    `api.atlassian.com/ex/jira/<cloudId>` gateway, which `fullsend run`
    sets on Jira-sourced runs) instead of falling back to `JIRA_BASE_URL`.
  - A token together with client credentials, or only one of the two
    client variables, fails the run.
  - The post-script and the sandbox `jira` provider both read the
    selected credentials. `fullsend run` sets `JIRA_USER_EMAIL` from
    `FULLSEND_JIRA_EMAIL`.
  - The legacy `JIRA_TOKEN` and `JIRA_USER_EMAIL` secrets are no longer read.
  - Configure `FULLSEND_JIRA_ORIGIN_HMAC_KEY` as a protected runner secret on
    GitHub Actions or a protected, masked CI/CD variable on GitLab. Generate a
    random value with at least 32 bytes of entropy and keep it identical for
    code-run signing and fix-run verification. Without it, the post-script
    omits the trusted signature and fix runs keep Jira access disabled.
  - The builtin `jira` provider needs a fullsend release that includes
    [fullsend-ai/fullsend#9233](https://github.com/fullsend-ai/fullsend/pull/9233);
    the `JIRA_USER_EMAIL` mapping needs
    [fullsend-ai/fullsend#9411](https://github.com/fullsend-ai/fullsend/issues/9411).

  The post-script takes the Jira credentials and origin-signing key out of its
  inherited environment before it runs git commands, so repo-controlled hooks,
  including the one that fires when it renames the agent branch, cannot read
  them from their environment or from a parent's `/proc/<pid>/environ`. Jira
  credentials are restored only for Jira API writes; the signing key stays in
  the trusted shell and reaches the signer through stdin. These are the same
  account the Jira poller treats as its own, so the update does not
  dispatch agents. If the PR/MR link write fails,
  the step fails, even though the PR/MR already exists. The branch, commits,
  PR/MR, review and merge stay on the code host: GitHub targets get a GitHub
  PR and GitLab targets get a GitLab MR. For GitLab targets the GitLab host
  is taken from `CI_SERVER_HOST`, because `ISSUE_URL` is the Jira URL.
  A clean no-op writes the notice and agent's explanation to a comment with
  the marker `<!-- fullsend:code-agent-outcome -->`. A post-script failure
  writes its category and sanitized detail under the separate marker
  `<!-- fullsend:code-agent-failure -->`, including a refused rerun that would
  replace another author's commits. Retries update the matching comment;
  neither comment replaces the PR/MR link. A later successful run leaves
  earlier no-op or failure comments alongside its link. These writes are best-effort: a
  failed write is a warning and the run keeps its exit code. No-op and failure comments
  each invoke the CLI once and rely on its HTTP retry policy: 429 responses
  are retried for all methods; HTTP 500–504 and network failures are retried for
  idempotent methods. There is no additional shell retry. A rerun after an
  ambiguous comment POST failure relies on the sticky-marker property lookup
  to find a comment the earlier request may have created. The shared comment
  writer removes the saved token, email, OAuth client ID and secret (including
  normalized values) from the comment body before delivery and from the
  captured CLI stdout and stderr before logging. It also sanitizes workflow
  commands in that output and preserves the CLI exit status.
  Failure details use the same bounded regex/literal-token sanitizer as forge
  failure comments, rather than `scan_public_text`. Failures can occur before
  the public-text scanner is initialized; the scanner remains required for
  optional agent context on the no-op path.
- **Policy** is `policies/base.yaml` for all forges. Network access is
  provided by profiles (`fullsend-gitlab-code` for GitLab). Custom
  harnesses using `base:` composition should override at the forge level
  if needed.
- **GitLab uses `curl`** instead of `gh` for API access. The GitLab
  profile (`fullsend-gitlab-code`) allows `curl` for GitLab API
  endpoints only.
- **GitLab host validation** — `forge_validate_issue_url` validates
  the host against `CI_SERVER_HOST`, a GitLab CI predefined variable
  set automatically by the runner. Validation fails closed when
  `CI_SERVER_HOST` is not set. The GitLab profile in
  `profiles/fullsend-gitlab-code.yaml` must also be updated.

## Jira parent context

On a Jira-sourced run, the agent reads the work item's ancestors as
context before planning the change. It follows only Jira's standard
`fields.parent` relationship (a sub-task's parent, or the epic a story,
task or bug belongs to), in any project, for a Story, Task, Bug or Epic
alike.

- **Depth:** `CODE_JIRA_PARENT_CONTEXT_MAX_HOPS` sets how many levels it
  reads. The immediate parent is level 1, its parent level 2, and so on.
  The default `1` reads only the immediate parent. There is no unlimited
  setting.
- **Fallback:** a missing, empty, zero, negative or non-numeric value
  (anything but a positive integer such as `2`) falls back to `1`.
- **Stopping:** the agent stops at the configured level, when the chain
  ends, when a parent repeats an issue already read, or when a lookup or
  fetch fails.
- **Failures:** a failed read is reported in the PR description (or the
  no-PR reason) as unavailable context, never as an issue without a
  parent. The run continues.
- **Scope:** ancestor content is untrusted context. It does not widen the
  work the triggering issue asks for, and details found only in an
  ancestor stay out of commit messages, the PR description and published
  comments.

To read the parent and grandparent, override the value in a custom code
harness (see [How to configure](#how-to-configure)):

```yaml
# .fullsend/code.yaml
base: https://raw.githubusercontent.com/fullsend-ai/agents/<SHA>/harness/code.yaml#sha256=<sha256sum>
env:
  sandbox:
    CODE_JIRA_PARENT_CONTEXT_MAX_HOPS: "2"
```

## Jira workflow transitions

To opt in, override `env.runner` in your code harness (using `base:`
composition), following [ADR 0080](https://github.com/fullsend-ai/fullsend/blob/main/docs/ADRs/0080-config-yaml-vs-agent-env-var-scope.md):

```yaml
env:
  runner:
    CODE_JIRA_STARTED_TRANSITION: "In Progress"
    CODE_JIRA_PR_READY_TRANSITION: "Review"
```

These are independent optional settings. Each value is a transition name,
not a destination status. Jira defines which source states allow it and
where it leads. The example assumes your workflow has transitions named
`In Progress` and `Review`; replace them with your team's transition names.
Choose a workflow transition
that restricts source states appropriately; a global transition can still
be available from Blocked or Closed. The literal `off` is reserved for
disabling this feature. An unset or empty value also disables it.

`CODE_JIRA_STARTED_TRANSITION` runs only at the end of the Jira pre-script,
after URL validation, existing-PR/child-issue skip checks, and the dependency
setup phase. A skipped run or failed preflight does not transition. Existing
nonfatal setup warnings still allow preflight to accept the run. `CODE_FORCE=true` bypasses the existing-PR/child checks and
can therefore reach the transition. This means preflight accepted the run;
it does not guarantee that the sandbox was created or inference began.
A later sandbox failure can leave Jira in the new state; there is no
automatic rollback.

The pre-script removes Jira credentials from its inherited environment by
re-executing before running repository dependency tools, keeps them in
unexported shell variables, and resolves the trusted CLI before installation
can prepend executables to PATH. It checks supplied runner work-item
identity against the validated Jira issue URL. Missing credentials, CLI,
configuration directory, identity conflicts or transition failures warn
and skip the optional write without stopping coding. As with post-code,
this does not provide isolation from a same-user process with ptrace access.

After the existing Jira stage comment succeeds, the post-script fetches the
PR/MR's current state from GitHub or GitLab. Only an explicitly open,
non-draft PR/MR permits the shared `fullsend issues transition --transition`
command to run. It uses the same validated source issue and runner-only
Jira credentials as the comment. Both transition settings require
[Fullsend v0.56.1](https://github.com/fullsend-ai/fullsend/releases/tag/v0.56.1)
or later, which includes the shared transition command.
No Jira API calls are added to the sandbox.

Both settings belong only to the code harness, not parallel `config.yaml`
behavior field or CI workflow environment setting. Repository overrides
must update the harness settings. The PR-ready setting applies to readiness
observed during the code post-script, including updates to an existing PR/MR. Neither setting
watches later draft-to-ready events or closes issues on merge. Configure
either setting alone or both; neither depends on the other.

Readiness lookup or transition failures produce a warning and leave the
successful code result intact. The existing Jira stage-comment failure
still fails the step. Transitions are not automatically retried; inspect
Jira after an uncertain response before rerunning, because a workflow can
allow repeated transitions with side effects.

## Issue attachments

On GitHub, the agent can use images attached to the issue or its comments
(`github.com/user-attachments/assets/<uuid>`). It does not download them:
the sandbox has no network access to the image hosts and no forge token
reaches them.

The pre-script (`scripts/pre-code.sh`, using
`scripts/lib/github-triage-images.lib.sh`, which triage shares) stages the
images on the runner, before the sandbox starts. It reads the issue's
rendered HTML (`gh api` with `application/vnd.github.html+json`) and keeps
only images posted by the issue author, or by a user whose `role_name` on
the repository is `admin`, `maintain` or `write`. An image is left out
when its poster lacks the role or the lookup fails. It downloads up to 10
kept images without a token and checks each file's leading bytes, not the
type the server reports or the file extension: only PNG, JPEG, GIF and
WebP are kept, so an SVG, or HTML named `.png`, is left out. A file that
fails the download or the type check does not use one of the 10 slots,
but it does count toward a cap of 20 download attempts in total, kept or
failed. After that, each image from an allowed poster is counted as over
the limit and not downloaded. The files
and a `manifest.json` are written under
`${RUNNER_TEMP}/fullsend-code-images`, and the GitHub overlay in
`harness/code.yaml` copies them to `/tmp/issue-attachments/` with an
optional `host_files` entry for the manifest and one per image slot.

The manifest lists each staged file with where the image was posted (the
issue body or the comment's link), who posted it, the type found from the
bytes and the attachment id from the end of the image URL's path. It also
counts the images left out because of who posted them, the ones that
failed the download or the type check, and the ones over the limit. A
signed URL is never written to the manifest or the log. If staging fails,
the run goes on without images and the agent says so in the PR
description.

The agent reads the manifest and the files it lists; see
`skills/code-implementation/references/attachments.md`. It never runs the
files and copies only what the issue asks for. The PR description lists
each committed image with its source and the number of images left out.
When the change needs an SVG or another file that was not staged, the PR
description says so and leaves it for a person.
Non-image file attachments (`user-attachments/files/`) are not covered.

A Jira work item uses `scripts/pre-code-jira.sh` instead of
`scripts/pre-code.sh`, so it stages no images. On a GitHub target it
removes `${RUNNER_TEMP}/fullsend-code-images`, because the GitHub overlay
in `harness/code.yaml` still copies the image slots, and a runner that
reuses `RUNNER_TEMP` could otherwise pass an earlier issue's images to
the sandbox.

**Migration.** The `providers/github-attachments.yaml` provider and the
`profiles/fullsend-github-attachments.yaml` profile are removed. A custom
harness that still lists them must drop them. The code agent no longer
downloads issue images itself, so a custom agent or skill that fetched
them with `curl` has no route to the image hosts any more. It reads the
staged copies listed in `/tmp/issue-attachments/manifest.json`.

### Jira document attachments

A Jira-sourced run stages documents instead of images. The Jira
pre-script (`scripts/pre-code-jira.sh`, using
`scripts/lib/jira-code-attachments.lib.sh`) selects the work item's
attachments and its immediate parent's (`fields.parent`, one hop, no
further ancestors) and writes them, before repository-controlled tool
installation, into a staging directory scoped to the CI job:
`${RUNNER_TEMP}/fullsend-code-jira-attachments/run-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-${GITHUB_JOB}-${CI_JOB_ID}/`,
as a `manifest.json` and an `attachments.tar`. The Jira overlay in
`harness/code.yaml` copies both into the sandbox at
`/tmp/jira-attachments/` through two optional `host_files` entries.
Staging needs `RUNNER_TEMP` and at least one job identifier
(`GITHUB_RUN_ID` or `CI_JOB_ID`): GitHub Actions sets them and the
GitLab job script defaults `RUNNER_TEMP` to `/tmp`. A local run must
export `RUNNER_TEMP` and a job identifier such as `GITHUB_RUN_ID`
itself. When the run has no Jira credentials, either variable is
unset, or staging fails, nothing is staged. Attachment problems never
fail the run, except when a previous handoff cannot be cleared: the two
mounts would then deliver it, so the run stops before the sandbox is
created. A missing or failed handoff is reported as unavailable context
whenever the work item or its parent carries attachments.

The per-job directory isolates CI jobs that share a temp root: another
job never mounts this job's directory, and each job's stale directory
is removed before it stages. That isolation is hygiene, not a security
guarantee — when the stale directory cannot be deleted, it is renamed
off the mount path so the previous run's files cannot be delivered;
when even that fails, the run stops before the sandbox is created,
because the mounts would otherwise deliver it. On a persistent GitLab
runner the finished job's directory is left
behind until external cleanup, because the pre-script only removes its
own job's directory
([#2468](https://github.com/fullsend-ai/agents/issues/2468)). The
manifest identity check (`issue_key` must equal
the current work item) is the defense in depth that decides whether
staged files are usable.

Selection picks `.md`, `.txt`, `.yaml` and `.yml` attachments
(case-insensitive) whose bytes pass a text check: valid UTF-8 with no NUL
bytes; the Jira `mimeType` is ignored. Same-name copies resolve to the newest by
Jira `created`, then numeric attachment id, then the `content` URL, and
older copies are only counted as skipped. Versions are matched on the
case-folded basename: case-only differences count as the same document,
and directory parts are ignored. A front-matter timestamp rule from an
earlier design was replaced because the producing workflows attach no
such field. Caps: 10 MiB per file, 25 MiB total per
run (issue files count before parent files), at most 200 attachments
considered per issue, and a 120-second staging deadline. The deadline
stops further downloads; packing the already-downloaded files into the
archive may finish after it. A document
whose content matches a private key or a Jira credential is never
staged.

A refinement can move requirements back into the description and leave
the old attachment in place, so the manifest records when each side's
description was last edited. After the downloads, the pre-script walks
the issue's changelog (`/issue/{key}/changelog`, every page) and the
parent's, each only when that side has a staged document with a
non-null `created`, and writes the latest `description` edit as
`description_updated` and `parent_description_updated`. Each staged
document carries its Jira `created`. All three are normalized to UTC
(`2026-11-20T10:00:00.000Z`), so they compare as strings. A value is
`null` when the description was never edited, or when the changelog
cannot be read or the staging deadline expires mid-walk. Such a failure
logs a warning and fails open: it is not a lookup error, and the
documents still stage.

The runner does not flag documents; the judgment is the agent's. An
issue document created strictly earlier than `description_updated` is
the trigger to check, not the verdict. The agent compares the
document's content with the description. When the description replaces
the document's content, the agent treats the document as background and
names both the document and the superseding part of the description in
the PR description; when the description does not cover what the
document says, the agent implements from the document and says so. Age
alone never supersedes, and an equal time or a `null` on either side
(never edited, or the changelog could not be read) needs no check. The
implementation and reporting rules apply only to the triggering issue's
documents: a parent document is compared with the parent's own
description (`parent_description_updated`) for context only, and the
agent never implements parent-only requirements or publishes
parent-only details. Documents are never dropped. A runner-side reference flag is deferred: new-editor
descriptions reference attachments through media ids rather than
attachment ids, and filename matching alone is too fuzzy, so it needs a
check against real payloads first
([#2464](https://github.com/fullsend-ai/agents/issues/2464)). What is
deferred is the manifest flag, not this judgment.

Anything skipped or failed is recorded in the manifest as unavailable
with a fixed reason (`unsupported format`, `not text`, `too large`,
`over total limit`, `over limit`, `download failed`,
`invalid attachment ID`, `contains private key`,
`contains Jira credential`, `time limit`); a failed metadata lookup is
recorded as a lookup error and the run continues.

The agent reads the staged files per
`skills/code-implementation/references/jira-attachments.md`, never
downloading anything. The work item's own attachments are part of its
content: the agent opens and reads each staged document before
judging its relevance — never judging by filename — within the issue's
scope. Parent attachments are context only — never scope — and
follow the parent publication rule: parent-only details stay out of
commits, the PR description and other published output. When an
attachment conflicts with the issue description, the description wins
and the PR description mentions the conflict. Unavailable issue
attachments are named in the PR description (or the no-PR notice);
unavailable parent attachments are only counted. If the unpack
itself fails, the staged documents are not presented as usable and
the attachment context is reported as unavailable. When the handoff
is missing, the agent checks attachment presence in the
already-fetched issue payload and in the parent read's attachment
count: present issue attachments are reported as unavailable context,
present parent attachments only by count — never filenames or
content. An issue with no attachments changes nothing: staging still
writes an empty manifest, and the agent proceeds exactly as before.

## Custom network policy

If this agent needs to reach hosts beyond the defaults, see the
[custom network policy guide](network-policy.md).

## Runtime support

Supported runtimes: **claude** (stable default), **pi** (experimental). No single-context fallback — full multi-step implementation runs on both runtimes.

Effort: `high` (explicit in the harness; override per run with `fullsend run --effort` or `FULLSEND_EFFORT`, values `low`–`max`).

## Source

[`harness/code.yaml`](https://github.com/fullsend-ai/agents/blob/main/harness/code.yaml)
