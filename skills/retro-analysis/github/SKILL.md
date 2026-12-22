---
name: retro-analysis-github
description: >
  GitHub-specific CLI recipes for the retro-analysis skill. Use gh CLI
  to trace workflow runs, read logs, download artifacts, and search for
  duplicate issues and in-flight work on GitHub.
---

# Retro Analysis — GitHub CLI Recipes

## Workflow tracing

### From an issue

```bash
# Find triage dispatches (triggered by /fs-triage or label events)
gh run list --repo "$REPO_FULL_NAME" --workflow=fullsend.yaml \
  --json databaseId,status,conclusion,event,createdAt \
  -q '.[] | select(.event == "issue_comment" or .event == "issues")'
```

```bash
# Find the corresponding agent runs in the dispatch repo
gh run list --repo "$DISPATCH_REPO" --workflow=triage.yml --limit 10 \
  --json databaseId,status,conclusion,createdAt
```

```bash
# If the issue reached fs:code:ready (or legacy ready-to-code), find code dispatches
gh run list --repo "$DISPATCH_REPO" --workflow=code.yml --limit 10 \
  --json databaseId,status,conclusion,createdAt
```

### From a PR

```bash
# Find review dispatches
gh run list --repo "$DISPATCH_REPO" --workflow=review.yml --limit 10 \
  --json databaseId,status,conclusion,createdAt
```

```bash
# Find fix dispatches (if review requested changes)
gh run list --repo "$DISPATCH_REPO" --workflow=fix.yml --limit 10 \
  --json databaseId,status,conclusion,createdAt
```

## Reading agent logs and artifacts

```bash
# View job outcomes
gh run view <RUN_ID> --repo "$DISPATCH_REPO" --json jobs \
  -q '.jobs[] | "\(.name) \(.status)/\(.conclusion)"'

# Search logs for errors
gh run view <RUN_ID> --repo "$DISPATCH_REPO" --log 2>&1 \
  | grep -i "error\|fail\|exit code"

# Download session artifacts (JSONL traces)
gh run download <RUN_ID> --repo "$DISPATCH_REPO"
```

### Match a Review or Fix job to a PR

The dispatch workflow uses `event_payload.pull_request.number` and
`event_payload.pull_request.head.sha` to identify the PR and its head at
dispatch. A search for `event_payload` can match echoed workflow code or
expose comment text. Read the action inputs and environment instead.

Set `run_repo` to the repository that hosts the run and `job_id` to the
Review or Fix job ID from its Actions URL. The source repository is
`$REPO_FULL_NAME`. Skip the job and step columns in the CLI output and read
only the header of the Fullsend action.

```bash
set -o pipefail
gh run view --repo "$run_repo" --job "$job_id" --log |
  cut -f3- |
  awk -v repo="$REPO_FULL_NAME" '
    $2 == "##[group]Run" {
      header = ($3 == "./.defaults/")
      src = pr = sha = ""
      next
    }
    !header { next }
    { key = tolower($2) }
    key == "repo_full_name:" { src = $3 }
    key == "pr_number:"      { pr = $3 }
    key == "pr-head-sha:"    { sha = $3 }
    $2 == "##[endgroup]" {
      header = 0
      if (repo != "" && src == repo && pr ~ /^[1-9][0-9]*$/ &&
          length(sha) == 40 && sha ~ /^[0-9a-f]+$/)
        print pr, sha
    }' | sort -u
```

Use the pair only if the command succeeds and returns one distinct row.
If the logs are unavailable, incomplete or conflicting, report the mapping
as unknown. Never infer it from a timestamp or branch name. For Fix, check
the push result and the PR commit list separately to identify any commits
the job produced.

## Discovering the agents repo

```bash
# From an agent workflow run log, extract the agents repo
gh run view <RUN_ID> --repo "$DISPATCH_REPO" --log 2>&1 \
  | grep -oP 'Fetching agent \S+ from \K[^@]+' \
  | head -1
```

## Duplicate search

Share the request, candidate, text and time budgets from `retro-in-flight`
with the PR/document reads below. Use cached responses when their query
scope covers the finding; stop and report unread results instead of
paginating or restarting the budget for another proposal.

Run both passes for every proposal — fix-keyed and root-cause-keyed (see the
retro-analysis skill's "Before proposing" section).

**Search scope.** The fix-keyed pass searches the proposal's `target_repo`. The
root-cause pass must search **every repo the localization rules can route a
proposal to** — platform (`fullsend-ai/fullsend`), the discovered agents repo,
and the source repo (`$REPO_FULL_NAME`) — because a symptom fix and its root
cause can land in different layers (the #1931-workaround vs #1887-root-cause
case). Combine them with repeated `repo:` qualifiers, which GitHub OR-joins. Do
**not** use `org:` — it reaches private/unrelated sibling repos and risks leaking
private content into a public proposal.

```bash
# Fix-keyed: keyword search across title and body, open issues, in target_repo
gh api \
  "search/issues?q=<fix+keywords>+repo:<target_repo>+is:issue+is:open&per_page=20" \
  --jq '.items[] | {repo: (.repository_url | sub(".*/repos/"; "")), number: .number, title: .title, url: .html_url, body: .body}'

# Root-cause-keyed: subsystem/component keywords across the three layer repos
# the routing rules name — platform, agents, and source ($REPO_FULL_NAME).
# Name all three explicitly (not <target_repo>, which is only whichever layer
# this proposal routes to, and not org:, which reaches private/unrelated repos).
# No is:open — the close-reason rules (duplicate / not planned / completed) must
# apply across layers, so this returns closed issues too, with state_reason and
# closed_at projected for the 30-day not-planned rule.
gh api \
  "search/issues?q=<subsystem+or+root-cause+keywords>+repo:fullsend-ai/fullsend+repo:<agents-repo>+repo:$REPO_FULL_NAME+is:issue&per_page=20" \
  --jq '.items[] | {repo: (.repository_url | sub(".*/repos/"; "")), number: .number, title: .title, state: .state, state_reason: .state_reason, closed_at: .closed_at, url: .html_url, body: .body}'

# Fix-keyed closed issues: the fix-keyed pass above is open-only, so this
# applies the close-reason rules to fix-keyed hits in target_repo.
gh api \
  "search/issues?q=<fix+keywords>+repo:<target_repo>+is:issue+is:closed&per_page=20" \
  --jq '.items[] | {repo: (.repository_url | sub(".*/repos/"; "")), number: .number, title: .title, state: .state, state_reason: .state_reason, closed_at: .closed_at, url: .html_url, body: .body}'

# Follow a duplicate chain to its canonical. GitHub's native "close as duplicate"
# stores the canonical as structured data (GraphQL Issue.duplicateOf), NOT as
# text — gh issue view --json has no field for it, so query it first:
gh api graphql -f query='
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      issue(number: $number) {
        stateReason
        duplicateOf { number state stateReason url }
      }
    }
  }' -f owner=<owner> -f name=<repo> -F number=<candidate-number> \
  --jq '.data.repository.issue'
# When duplicateOf is null (duplicate recorded only in prose), fall back to the
# candidate's own body and comments for a "duplicate of #X" reference:
gh api 'repos/<candidate-repo>/issues/<candidate-number>' \
  --jq '{number, title, state, state_reason, body}'
gh api 'repos/<candidate-repo>/issues/<candidate-number>/comments?per_page=30' \
  --jq '.[] | {body}'
# Then fetch the referenced canonical directly (follow further links if it is
# itself a duplicate). Note its repo: the canonical may live in another layer.

# Reverse-reference search (distinct use): find issues/PRs that mention a
# candidate, e.g. a later issue that supersedes it.
gh api \
  "search/issues?q=<candidate-number>+repo:<target_repo>+is:issue&per_page=20" \
  --jq '.items[] | {number: .number, title: .title, state: .state, url: .html_url, body: .body}'
```

Record each considered candidate in `related_issues.found` using its
fully-qualified `owner/repo#N` form whenever it is not in the proposal's
`target_repo` — a bare `#N` renders as a link to `target_repo` and would point
at the wrong issue. Same-repo candidates may stay as the bare integer.

Use different keyword combinations within the remaining budget if the first
returns no results — the same idea can be filed under different titles.

## In-flight PRs and architectural documents

Use these recipes selectively for the shared `retro-in-flight` preflight,
not as an unconditional loop for every finding. Substitute URL-encoded
keywords, paths and UTC cutoffs derived from the configured windows. Search
only the explicit reachable layer repos; cache each response. Project list
results to metadata, and limit candidate text to 8 KiB before reading it.
One page is a sample: report truncation, including a search whose
`total_count` exceeds the returned items. No `--paginate`.

```bash
# Recent activity, not merely recently created PRs; one page per repo.
gh api 'repos/<layer-repo>/pulls?state=open&sort=updated&direction=desc&per_page=30' \
  --jq '.[] | {number, title, url: .html_url, updated_at, draft, head: .head.ref, base: .base.ref}'

# Keyword search where the activity list does not settle coverage.
gh api 'search/issues?q=<keywords>+repo:<layer-repo>+is:pr+is:open&sort=updated&order=desc&per_page=30' \
  --jq '{total_count, items: [.items[] | {number, title, url: .html_url, updated_at}]}'

# Recently merged work. The details endpoint below provides merged_at.
gh api 'search/issues?q=<keywords>+repo:<layer-repo>+is:pr+is:merged+merged:>=<window-cutoff>&sort=updated&order=desc&per_page=30' \
  --jq '{total_count, items: [.items[] | {number, title, url: .html_url}]}'

# Selected candidate: this endpoint exposes author_association (gh pr --json does not).
gh api 'repos/<candidate-repo>/pulls/<number>' \
  --jq '{number, title, state, updated_at, merged_at, draft, author_association, url: .html_url, body, head: {ref: .head.ref, repo: .head.repo.full_name}, base: .base.ref}'

# Inspect relevant implementation; a filename match alone is insufficient.
gh api 'repos/<candidate-repo>/pulls/<number>/files?per_page=30' \
  --jq '.[] | {filename, status, patch}'
```

Read explicit stack, closing-issue and ADR links in the selected candidate's
body first. If needed, use one page of
`repos/<candidate-repo>/issues/<number>/comments?per_page=30` for a stack link.
Follow at most one hop and only into the same three allowed repositories;
linked candidates and extra requests consume the shared budget. Retrieve
linked issues using `repos/<candidate-repo>/issues/<number>` for current
state, timestamps and body. Do not treat a search hit's `updated_at` as
`merged_at`, or author association as proof of semantic coverage.

For architecture, use the repository's actual default branch (from cached
repo metadata or one `repos/<layer-repo>` request), not an assumed `main`.
Resolve it once to its commit SHA and reuse that revision for document reads:

```bash
gh api 'repos/<layer-repo>/branches/<encoded-default-branch>' --jq '.commit.sha'

# One configured path at a time, only while the shared budget permits.
gh api 'repos/<layer-repo>/commits?sha=<default-branch-sha>&path=<encoded-doc-path>&since=<window-cutoff>&per_page=30' \
  --jq '.[] | {sha, url: .html_url, date: .commit.committer.date, message: .commit.message}'

# Select a relevant commit and find document paths; cached PR files can save this read.
gh api 'repos/<layer-repo>/commits/<sha>?per_page=30' \
  --jq '.files[] | {filename, status}'

# Read selected decision/problem text from the default branch, not a fork.
gh api -H 'Accept: application/vnd.github.raw+json' \
  'repos/<layer-repo>/contents/<encoded-file-path>?ref=<default-branch-sha>' \
  | head -c 8192
```

Also inspect older documents explicitly linked by active implementation;
the recent-commit scan alone cannot find all governing decisions. Record
missing paths, inaccessible refs and text truncation. Use the applicability,
accepted-status and active-implementation tests in `retro-in-flight`.
Cite documents as `https://github.com/<layer-repo>/blob/<default-branch-sha>/<file-path>`
with the full 40-character commit SHA, not a moving branch URL.
