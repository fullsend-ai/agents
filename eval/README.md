# Eval Harness

Functional tests for fullsend agents. Each agent has its own eval
directory (`triage/`, `review/`, `code/`, `fix/`, `retro/`) containing
an `eval.yaml` config and a `cases/` directory with test case
definitions.

## Running evals

```bash
EVAL_ORG=my-org ./eval/run-functional.sh triage
EVAL_ORG=my-org ./eval/run-functional.sh review
```

Replace the agent name (`review`, `triage`, etc.) as needed. The
script runs three phases:

1. **Create workspaces** — sets up case directories
2. **Execute** — creates ephemeral GitHub repos, runs the agent against
   each test case, and tears down the repos
3. **Score** — evaluates agent output using LLM judges and deterministic
   checks defined in `eval.yaml`

Results are written to `eval/runs/<agent>/<run-id>/`.

### Selecting cases

To rerun only some of an agent's cases, name each one with `--case`. A
case ID is the case's directory name under `eval/<agent>/cases/`.
Repeat the flag to run several cases:

```bash
EVAL_ORG=my-org ./eval/run-functional.sh triage --case 001-bug-url-encoding
EVAL_ORG=my-org ./eval/run-functional.sh triage \
  --case 001-bug-url-encoding --case 003-feature-request
```

- Every ID is checked before any workspace, fixture repo or model call
  is created. An unknown ID is an error that lists the valid IDs.
- The run header prints the selected cases (`Selected: ...`).
- Only the selected cases are executed, retried and scored. A selected
  case is checked for a clean exit exactly as in a full run, and
  unselected cases are not reported as missing.
- Selected cases are staged into a temporary directory next to
  `cases/`, as release-tier cases are. Fixture-relative paths (such as
  a `repo` symlink to `../../repos/<name>`) still resolve.
- `--case` is supported only in the `full` tier. With `EVAL_TIER=release`,
  set explicitly or by the cross-repo default (see [Tiers](#tiers)), the
  script exits with an error.

Without `--case`, every case in the tier runs, as before.

### Artifact layout

A case that fails before the agent runs (a non-zero exit that is not a
timeout, with no turns, cost or tokens) is retried once
(`EVAL_MAX_ATTEMPTS`, default 2, is the number of attempts in all). Every
run, with or without a retry, has this layout:

```
eval/runs/<agent>/<run-id>/
├── attempts/
│   ├── 1/                 # every case
│   │   ├── cases/<case>/
│   │   └── run_result.json
│   └── 2/                 # only the cases retried; absent with no retry
│       ├── cases/<case>/
│       └── run_result.json
├── final.json             # the attempt that counts, per case
├── run_result.json        # each case's record from its final attempt
├── summary.yaml
└── score.log
```

- **`attempts/<n>/`** is attempt `<n>`'s output as `execute.py` wrote it
  (plus each case's copied `output/`). Attempt 1 runs every case; each
  later attempt runs only the cases that still failed before the agent
  ran, so it holds just those. Attempts are never moved, overwritten or
  deleted. An attempt that could not start, or whose output could not be
  copied, is left as it is and does not count for any case.
- **`final.json`** maps each case to the attempt that counts for it, for
  example `{"001-case": 1, "002-case": 2}`: the latest attempt that
  produced output for the case. A retry only re-runs some cases, so the
  final attempt is per case, not one directory for the run. It is a file
  rather than a `final` symlink because `upload-artifact` follows
  symlinks and would upload a second copy of the attempt.
- **`run_result.json`** starts as attempt 1's, and each retried case's
  record in `per_case` is replaced by its final attempt's, with the
  run-level totals recomputed from `per_case`. It is the only
  `run_result.json` at the top of a run directory, so run discovery
  (`eval/runs/<agent>/*/run_result.json`) and `aggregate-nightly.sh`
  see one run.
- **Scoring** (`score.py`), the case-failure checks and the exit code
  read only each case's final attempt. `score.py` reads
  `<run-id>/cases/`, so while it runs that directory is a scoring view:
  one symlink per case in `final.json`, to `attempts/<n>/cases/<case>`.
  It is removed after scoring and is not part of the layout above.

CI scrubs and uploads all of `eval/runs/`, so every attempt is in the
uploaded artifact.

### Tiers

`EVAL_TIER` selects how many cases run and what gates the result:

- **`full`** (default) — runs every case in `cases/`, as described above,
  or only the cases named with `--case` (see
  [Selecting cases](#selecting-cases)).
  This is what local runs, merge-queue runs, the nightly run and PRs with
  the `eval-full` label use.
- **`release`** — runs only this agent's case(s) whose `annotations.yaml`
  sets `release: true`. If the agent has no `release: true` case, the
  script prints a notice and exits 0.

Both tiers gate on the same things: a non-zero case exit (including a
sandbox, provider or harness that would not load) and the deterministic
contract judges `pr_created`, `new_commit` and `sandbox_started`. The
other judges run and are reported, but don't fail the run:

- LLM quality judges (name ends in `_quality`, e.g. `review_quality`,
  `triage_quality`)
- live-model behaviour checks: `finding_expectations`, `required_labels`,
  `forbidden_labels`, `risk_label_present`, `expected_files`,
  `expected_state`, `expected_review_action`, `cause_lists`
- the `max_turns`/`max_cost` budget judges

Their thresholds stay in each `eval.yaml`; `run-functional.sh` drops
them from the runtime copy of the config only. That includes a quality
judge's `max_error_rate`, so a judge that errors (for example a 400 from
the judge model) no longer fails the run or triggers a scoring retry: it
shows up only as a `JUDGE ERROR` line in the log and in the summary's
error count. After scoring, every check that failed on a case is logged
as `CASE CHECK FAILED: [<judge>] <case>: <reason>`, and every judge that
gave a case no verdict as `CASE JUDGE ERROR: [<judge>] <case>: <error>`,
gating or report-only alike; these lines change no exit code. A case
that fails before the agent runs is still an
infrastructure failure (exit 3). Review has no
`max_turns` judge, because its turn count does not track the work done.

If `EVAL_TIER` is unset, it defaults to `release` when running as a
cross-repo `workflow_call` under GitHub Actions (`GITHUB_ACTIONS=true` and
`GITHUB_REPOSITORY` set to something other than `fullsend-ai/agents`) —
this is how the fullsend release gate calls into this repo's functional
tests — and to `full` otherwise. Setting `EVAL_TIER` explicitly always
wins over the default.

```bash
EVAL_ORG=my-org EVAL_TIER=release ./eval/run-functional.sh review
```

In CI (`.github/workflows/functional-tests.yml`), each change runs the
full tier once:

| Event | Tier |
|---|---|
| Pull request | `release`. With the `eval-full` label, `full`, from the next push or `/ok-to-test <sha>` run (adding the label alone starts no run). |
| Merge queue | `full`, on the commit that lands |
| Nightly (`functional-tests-nightly.yml`) | `full`, every agent; each run report-only, the nightly fails on the [3-run verdict](#nightly-verdict) |
| Manual dispatch, cross-repo `workflow_call` | the `tier` input, or the script default |

There is no run on push to `main`: the merge queue already tested that
commit.

### Nightly verdict

A single run's behaviour checks and quality judges are report-only, but
the nightly full tier can fail on them over its last 3 runs.
`eval/scripts/aggregate-nightly.sh` takes the agent's checked-in
`eval.yaml` and 1 to 3 runs' `summary.yaml` files, newest first:

```bash
eval/scripts/aggregate-nightly.sh eval/review/eval.yaml \
  tonight/summary.yaml last-night/summary.yaml two-nights-ago/summary.yaml
```

- **Behaviour checks** (`finding_expectations`, `required_labels`,
  `forbidden_labels`, `risk_label_present`, `expected_files`,
  `expected_state`, `expected_review_action`, `cause_lists`) with a
  `min_pass_rate`: a
  case fails the check when it is `false` in at least
  2 of the given runs. The nightly pass rate is the share of cases that
  do not fail, and is compared with `min_pass_rate`. A flake that hits a
  different case each night passes; a case that keeps failing does not.
  `cause_lists` has no `min_pass_rate` yet: it is scored in each run's
  summary but is not part of the nightly verdict until triage cases 007
  and 013-021 have run live three times (fullsend-ai/agents#2043).
- **Quality judges** (`*_quality`) with a `min_mean`: the verdict fails
  when the median of 3 non-null per-run means is below `min_mean`. With
  fewer than 3, the judge reports "insufficient history" and does not
  fail.
- Missing data counts as neither pass nor fail: a case or judge absent
  from a run, a null value, or a judge with `scored_cases: 0`. A case
  that failed before the agent ran (as on an infrastructure night) is
  skipped for every judge, so each run's pass rate and mean are computed
  from `per_case` over the cases that reached the agent. The
  `run_result.json` beside each `summary.yaml` decides this, with
  `run-functional.sh`'s own rule: a non-zero exit that is not a timeout
  (`-1`, `124`, `137`) with no turns, no cost and no tokens. A timed-out
  case reached the agent and counts. Without a `run_result.json`, every
  case counts as reached.
- The budget judges and the contract judges are not aggregated; the
  contract judges already gate every run.

The script prints one line per judge with each run's value, then
`NIGHTLY VERDICT: PASS` or `FAIL`, and appends a Markdown table to
`GITHUB_STEP_SUMMARY` when it is set. It exits 0 on PASS, 1 on FAIL and
2 on a usage or input error (no summaries, more than 3, or a file that
is missing, not valid YAML or not shaped like its kind). Pass only the
summaries that exist: a missing previous run is not an error.

### Linting cases

Validate that all test cases have the required annotations before
running:

```bash
bash eval/lint-cases.sh <agent>
bash eval/lint-measurements.sh
python3 eval/lint-release-cases.py
```

Every agent with an `eval/*/eval.yaml` must have at least one case with
boolean `release: true` in its `annotations.yaml`. This lint is intentionally
stricter than the runner's text comparison: the runner also selects a quoted
`release: "true"`, but the lint rejects that string. Lowercase YAML boolean
`true` counts, including the explicitly tagged `release: !!bool true` form.
Aliases and duplicate release keys do not establish coverage. An annotation
with a top-level merge key is rejected even alongside a literal release marker;
the lint does not emulate the runner’s merge precedence.
The release coverage lint runs in pre-commit and CI, including when the last
release case is deleted. It requires Python 3 and PyYAML (`python3 -m pip install PyYAML==6.0.3`);
pre-commit installs its own dependency. The offline fixture tests also require yq. Run them with
`bash eval/lint-release-cases-test.sh`; they also run in `make script-test`.
The script-test CI job installs PyYAML for these tests. The runtime skip
behavior described under [Tiers](#tiers) is unchanged.

## Prerequisites

- **agent-eval-harness** — `pip install -e eval/.agent-eval-harness`
- **fullsend** — must be on `PATH`
- **openshell** — must be on `PATH`
- **yq**, **jq**, **gh**, **git**, **uuidgen** — used by setup/teardown hooks

### Harness submodule

The eval harness scripts live in `eval/.agent-eval-harness`. Initialize
the submodule before running:

```bash
git submodule sync eval/.agent-eval-harness
git submodule update --init eval/.agent-eval-harness
```

The eval scripts are written against the harness version the submodule pins
(1.56.3, the first release that confines agent judges with a deny list), so
`run-functional.sh` checks the harness checkout it uses before every run and
refuses rather than score with an older one. `AGENT_EVAL_HARNESS_DIR` may
point at another clone, for example a newer one while developing; the
harness scripts import `agent_eval` from their own checkout, so that is the
version that runs. It must be a plain release version (`N.N.N`) at or above
the pin; a newer clone is fine, prereleases and placeholders are refused. The
pinned version is read from the submodule commit this checkout records, not
from whatever is on disk under `eval/.agent-eval-harness`, so the evals need
a git clone of this repository with the submodule initialised, even when
`AGENT_EVAL_HARNESS_DIR` points the run at another checkout. For an old
checkout, update the submodule or point `AGENT_EVAL_HARNESS_DIR` at a newer
one. `pip install -e eval/.agent-eval-harness` is still needed for the
harness's third-party dependencies; the check only requires it to exist, so an
editable install of an older checkout that lacks a dependency shows up as an
import error from the first harness script, and the fix is to re-run it.

### GCP credentials

A GCP service account with Vertex AI access is required for model
calls during both execution and scoring.

## Environment variables

### Required

| Variable | Description |
|----------|-------------|
| `GH_TOKEN` | GitHub PAT used by all eval scripts. See [required scopes](#required-token-scopes) below. Falls back to `gh auth token` if unset. In GitHub Actions, this is populated from the `EVAL_GH_TOKEN` repository secret. |
| `EVAL_ORG` | GitHub org or user where ephemeral repos are created (e.g. `my-test-org`). |

### Optional

| Variable | Description |
|----------|-------------|
| `FULLSEND_DIR` | Path to the fullsend scaffold directory. Defaults to the repo root. |
| `EVAL_TIMEOUT` | Runner timeout in seconds, honoured only when the agent's `eval.yaml` `execution.env` does not set it. The code, review and fix evals pin `1700` and retro pins `540` there, which replaces any value in the environment; triage uses the environment, defaulting to `1800` (30 min). |
| `EVAL_REPO_VISIBILITY` | Visibility of the ephemeral repos `setup-fixture.sh` creates: `private` (the default: a fixture is a throwaway copy of someone else's repository, and a public copy is indexed, scanned and acted on by automation as if it were meant to be published) or `public`; any other value is an error before anything is created. The snapshot commit and push bypass the developer's local git hooks only for `private`; for `public` the hooks (a secret scanner, for one) run and the script warns. The CI evals use the default. |
| `EVAL_RUNTIME` | Run every case under this runtime (`claude`, `codex` or `pi`) via `fullsend run --runtime`, instead of the workspace config. |
| `EVAL_MODEL` | Model override for every case (alias, id or `provider/id`, e.g. `google-vertex/gemini-2.5-flash`) via `fullsend run --model`. |
| `EVAL_EFFORT` | Effort override via `fullsend run --effort`. |
| `EVAL_FORGE` | Forge passed to `fullsend run --forge`. Defaults to `github`; a local run otherwise resolves no forge and fullsend's pre-code step fails. |
| `EVAL_SANDBOX_BINARY` | Optional: a specific Linux `fullsend` binary to copy into the sandbox, passed as `fullsend run --fullsend-binary`. Unset, `fullsend` picks the binary itself: its own executable on Linux, and on another OS a Linux build it fetches or makes. |
| `OPENAI_API_KEY` | Passed through to `fullsend run` for the pi and codex runtimes when set (kept on the runner per ADR 0092). |
| `EVAL_TIER` | `full` or `release` — see [Tiers](#tiers) above. Defaults to `release` under a cross-repo Actions `workflow_call`, `full` otherwise. |
| `GOOGLE_APPLICATION_CREDENTIALS` | GCP service account key file for Vertex AI. |
| `ANTHROPIC_VERTEX_PROJECT_ID` | GCP project ID for Anthropic Vertex. |
| `GOOGLE_CLOUD_PROJECT` | GCP project ID. |
| `CLOUD_ML_REGION` | GCP region for Cloud ML. |
| `AGENT_EVAL_HARNESS_DIR` | Path to the agent-eval-harness checkout to run. Defaults to `eval/.agent-eval-harness`. The submodule must still be initialised: the pinned version is read from it. |

### Derived (set automatically by the runner)

The runner script (`run-fullsend.sh`) derives these from `GH_TOKEN` and
passes them to the agent under test:

| Variable | Source | Purpose |
|----------|--------|---------|
| `PUSH_TOKEN` | `GH_TOKEN` | Push access for the agent's feature branch. |
| `REVIEW_TOKEN` | `GH_TOKEN` | Identity token for posting review comments. See [#245](https://github.com/fullsend-ai/agents/issues/245) for plans to use a separate identity. |

## Required token scopes

`GH_TOKEN` must be a PAT (classic) with the following scopes:

| Scope | Script | Operation |
|-------|--------|-----------|
| `repo` | `setup-fixture.sh` | `gh repo create`, `git clone`, `git push` |
| `repo` | `run-fullsend.sh` | `git clone` the ephemeral repo |
| `repo` | `capture-fixture.sh` | `gh issue view`, `gh pr view` |
| `delete_repo` | `teardown-fixture.sh` | `gh repo delete` |

The `repo` scope grants full control of repositories, which includes
the ability to create PRs and post comments during the agent run.

## Test case structure

Each case directory under `eval/<agent>/cases/` contains:

- `input.yaml` — fixture definition (forge, fixture type, title, body,
  PR files). `${REPO_URL}` in a fixture body expands to the ephemeral GitHub
  repository URL. Issue cases may set `labels`, applied before the agent runs
  (e.g. `fs:code:ready` for a code case). GitHub issue cases may also set
  `comments`, a list of comment bodies posted oldest first before the agent
  runs (e.g. earlier triage analyses for a re-triage case). The eval account
  posts them, so the triage agent never trusts them as its own: re-triage
  cases exercise its rebuild path (fullsend-ai/agents#2043 tracks a
  bot-authored baseline). Pull-request cases may add
  `followup_files`, `commit_message` (default `eval: fixture changes`),
  and a `prior_review` body/provenance to exercise a re-review. Each PR
  file is written ending with exactly one final newline, whatever block
  style its `content` uses.
- `annotations.yaml` — expected outcomes (labels, final `state`, review
  expectations, and for review cases an optional `review_action` list of
  actions allowed in the review-findings marker, which can keep an agent's
  approve after a post-review downgrade), for triage cases an optional
  `cause_lists` block checked against the `triage-state-v1` marker of the
  run's own comment (`seeded_comments`, required: how many
  `fixture.comments` precede the run, 0 for none; `open` and `ruled_out`,
  lists of phrase groups matched in the cause names; `forbidden_open` and
  `forbidden_ruled_out`, phrases (or groups that must all be in one name)
  no open or ruled-out cause may match;
  `verified_open` and `unverified_open`, groups whose open cause must or
  must not be verified; a case without the block is not scored by that
  check), and the
  report-only budgets:
  `max_cost_usd`, plus `max_turns` where the eval has a `max_turns` judge.
  Set `release: true` to include the case in `EVAL_TIER=release` runs (see
  [Tiers](#tiers) above).
- `repo/` (optional) — base repo contents pushed to main before the
  fixture is created

Every file, endpoint, symbol and label that a case's issue or PR refers
to must exist in its fixture repo (`repo/`, plus the PR's files) or in
the fixture's `labels`. The expected outcome in `annotations.yaml` must
be what a careful engineer would conclude from that repo alone: an agent
that checks the code and finds a gap will rightly answer `needs-info`.
A re-triage case may name things the repo cannot contain inside its seeded
`comments` (for example a cause supported only by an earlier analysis), when
carrying that state forward is what the case grades.
When a case needs code that the shared fixture repo lacks, give the case
its own repo under `eval/<agent>/repos/` rather than changing the shared
one (e.g. triage cases 001 and 003).

### Re-triage coverage

Triage cases 013-021 grade how a re-triage carries `open_causes` and
`ruled_out` (`agents/triage.md` step 2e), on the run's decoded
`triage-state-v1` marker: a ruling kept (013), legacy analyses rebuilt
(014), forged state and rulings ignored (015, 017), a cause the newest
analysis left out kept (016), a ruling revived by evidence but not by a
bare claim (018), every ruling kept when the readable lists are condensed
(019), a refutation in a triage question carried into the next analysis
(020), and a cause found only in a legacy `Previous run` fold carried as
unverified (021). `eval/scripts/cause-lists-test.sh` checks the judge
against a correct answer and its regressions for 013, 016 and 018-021,
and guards the fixtures of 013-021 against drift: their comments and
states (each seeded state's text for 018-020 must be what
`triage_state_compose` posts for it), and the code in the shared
`python-webapp` repo their `repo/` symlinks point at.

Not covered yet, and why:

- **A trusted baseline.** `setup-fixture.sh` posts every seeded comment
  with `GH_TOKEN`, the eval account's token, and the eval workflows have
  no GitHub App credentials, so every case takes the no-trusted-baseline
  rebuild. Covering the trusted path needs a GitHub App named
  `<EVAL_ORG>-triage` (a name step 2e trusts) installed on `EVAL_ORG`,
  its key as a workflow secret, and a per-comment identity field in
  `fixture.comments`.
- **GitLab and Jira.** `setup-fixture.sh` creates GitHub repositories and
  fixtures only, so there is nothing to seed notes or Jira comments on,
  and the Jira state lives in the `fullsend.triage-state` comment
  property, which no fixture can set. Writing the state on each tracker
  is covered by the mocked tests in `scripts/post-triage-test.sh`;
  nothing exercises step 2e reading it there.

## Lifecycle

Each test case follows this lifecycle:

1. **`setup-fixture.sh`** — creates an ephemeral GitHub repo under
   `EVAL_ORG`, pushes test content, and creates the fixture (issue or PR).
2. **`run-fullsend.sh`** — clones the ephemeral repo and runs the agent
   pipeline against it.
3. **`capture-fixture.sh`** — snapshots the fixture state (labels,
   comments, reviews) into `fixture-state.json` for judges.
4. **`teardown-fixture.sh`** — deletes the ephemeral repo.

## Known issues

- **Self-review 422.** The runner reuses `GH_TOKEN` as `REVIEW_TOKEN`.
  If the token owner is also the PR author, GitHub rejects
  `REQUEST_CHANGES` reviews on your own PR. Use a token from a
  different account or a GitHub App installation token.
  See [#245](https://github.com/fullsend-ai/agents/issues/245).

- **fullsend `UploadFile` bug.** In fullsend v0.31.0, `UploadFile`
  fails when the source filename matches the destination basename.
  See [fullsend-ai/fullsend#5231](https://github.com/fullsend-ai/fullsend/issues/5231).

- **`checkStatus` drops string errors.** fullsend's `checkStatus` does
  not handle string-typed error responses from the GitHub API, causing
  silent failures.

## Measurement manifests (online scoring)

Per-agent manifests under [`eval/measurements/`](./measurements/) are the
**default online-scoring policy** for stock agents (which scorers run after
managed jobs via `fullsend eval-measure`). They are **not** functional PR-gate
scenarios under `eval/<agent>/`.

Scorer *implementations* live in `fullsend-ai/fullsend`; this repo only
declares defaults. Jobs fetch these files from `agents@v0` unless a consumer
overrides under `FULLSEND_DIR`. See [`eval/measurements/README.md`](./measurements/README.md)
and [fullsend#6036](https://github.com/fullsend-ai/fullsend/pull/6036) (ADR 0087
lands with that PR).
