---
name: gitlab
description: >-
  Use when interacting with GitLab projects, issues, or merge requests via curl
  against the GitLab REST API. Shared by all agents running on the GitLab forge.
---

# GitLab API

Use `curl` with the GitLab REST API. The environment provides `GITLAB_TOKEN`
for authentication. It does not provide `GITLAB_HOST`. Derive the host from
`ISSUE_URL` before your first request.

## Request values

Run this first, in its own Bash tool call, before any other GitLab command.
It extracts the host, project path, and issue IID from the issue URL and
prints them:

```bash
GITLAB_HOST=$(printf '%s\n' "$ISSUE_URL" | sed -nE 's|^https://([^/]+)/.*|\1|p')
REPO=$(printf '%s\n' "$ISSUE_URL" | cut -d/ -f4- | sed -E 's#/-/(issues|work_items)/[0-9]+$##')
REPO_ENCODED=$(printf '%s' "$REPO" | jq -sRr @uri)
ISSUE_NUMBER="${ISSUE_URL##*/}"
test -n "${GITLAB_HOST}" || echo "GITLAB_HOST is empty: ISSUE_URL is unset or not an https URL" >&2
if printf '%s' "${GITLAB_HOST}" | grep -Eqz '^[A-Za-z0-9.-]+$' && printf '%s' "${ISSUE_NUMBER}" | grep -Eqz '^[0-9]+$'; then
  printf 'GITLAB_HOST=%s\nREPO_ENCODED=%s\nISSUE_NUMBER=%s\n' "${GITLAB_HOST}" "${REPO_ENCODED}" "${ISSUE_NUMBER}"
else
  echo "GITLAB_HOST is not a plain hostname or ISSUE_NUMBER is not numeric" >&2
fi
```

If your agent works from a merge request or another GitLab URL instead of an
issue, derive the host the same way from that URL, or use your agent's own
GitLab skill setup. If `GITLAB_HOST` is still empty, make no request. Report
that the GitLab host could not be derived.

Also make no request if the command printed no values and instead warned that
`GITLAB_HOST` is not a plain hostname (it must match `^[A-Za-z0-9.-]+$`) or that
`ISSUE_NUMBER` is not numeric (it must match `^[0-9]+$`). Report that the values
are invalid instead of pasting anything into a command.

Otherwise, write the printed values literally into every request URL in place
of `<GITLAB_HOST>`, `<REPO_ENCODED>`, and `<ISSUE_NUMBER>`. Never write
`${GITLAB_HOST}` in a request URL. The sandbox's SSRF check reads the URL from
the command text before the shell runs. It sees the unexpanded variable, cannot
resolve it, and blocks the request even when the variable is set. Shell
variables also do not carry over between Bash tool calls.

## Token setup

The sandbox's command scanner blocks any command that passes the token as a
`--header "PRIVATE-TOKEN: …"` argument (`analysis_incomplete`). Pass it
through a curl config file instead (fullsend-ai/agents#1190). Write the file
once, before your first request. Only your user can read it.

Run this setup command in its own Bash tool call. Do not combine it with any
GitLab fetch or other command in the same call; the scanner blocks a call that
mixes token-config setup with a request.

```bash
(umask 077; set -C; rm -f /tmp/gitlab-api.curlrc; printf 'header = "PRIVATE-TOKEN: %s"\nsilent\n' "$GITLAB_TOKEN" > /tmp/gitlab-api.curlrc)
```

Make every request in a separate, later Bash tool call. Each request reads
that file with `-K`:

```bash
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/..."
```

Do not put the token back on the command line or wrap the request in another
shell to get it past the scanner. If a request is still blocked, report that
you could not read the data. Do not continue as if you had read it.

The same applies when the sandbox's SSRF protection or network policy denies
a request, for example because `GITLAB_HOST` resolves to a private address the
policy does not authorize. A denial is final. Make no further requests to that
host. Do not retry with an alternate URL, host or IP form, header, curl option,
or environment variable. Report that the request was denied and follow your
agent's instructions for denied requests.

When you have made your last GitLab request, scrub the token in its own Bash
call: `: > /tmp/gitlab-api.curlrc`. If you need another request after that,
run the setup command again.

## Issues

```bash
# View an issue with full details
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/<ISSUE_NUMBER>"

# List issue comments (notes), oldest first, 100 per page. To read every
# note, repeat with &page=N (2, 3, ...) until a page returns fewer than 100
# notes or the X-Next-Page response header (curl -i shows it) is empty.
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/<ISSUE_NUMBER>/notes?per_page=100&sort=asc&page=1"

# The account this token belongs to: the one fullsend posts results as.
# Compare its id with a note's author.id to tell fullsend's own notes
# from anyone else's.
curl -K /tmp/gitlab-api.curlrc "https://<GITLAB_HOST>/api/v4/user"

# Who last edited each note, and when (the notes listing does not say).
# <REPO> is the project path: <REPO_ENCODED> with each %2F decoded to "/".
# Match a note by the number after the last "/" in its id
# ("gid://gitlab/Note/<id>", or "gid://gitlab/DiscussionNote/<id>" in a
# thread), which is the notes listing's id; lastEditedBy.id is
# "gid://gitlab/User/<id>", the account's id. Add
# "after": "<endCursor>" to "variables" while hasNextPage is true.
curl -K /tmp/gitlab-api.curlrc --header "Content-Type: application/json" \
  --data '{"query": "query($path: ID!, $iid: String!, $after: String) { project(fullPath: $path) { issue(iid: $iid) { notes(first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { id createdAt lastEditedAt lastEditedBy { id username } } } } } }", "variables": {"path": "<REPO>", "iid": "<ISSUE_NUMBER>"}}' \
  "https://<GITLAB_HOST>/api/graphql"

# List open issues
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues?state=opened&per_page=100"

# Search issues by keyword
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues?state=opened&search=keyword&per_page=30"
```

## Parent Work Item

GitLab models parents through the work item hierarchy: an issue's parent can
be an epic, a task's parent is an issue, and an epic's parent is another epic.
Epics belong to a group, not a project. This GraphQL query reads a work item's
parent with its title, description, and state. It looks the path up as a
project and as a group, so it also works for an epic.

Replace `<namespace-path>` and `<IID>` with literal values. For the issue
being triaged, use its unencoded project path (the part of `ISSUE_URL` between
the host and `/-/issues/` or `/-/work_items/`) and `<ISSUE_NUMBER>`. For the next ancestor, use the
parent's `namespace` and `iid` from the previous result.

`pipefail` makes a failed request exit non-zero instead of leaving the final
`jq` with empty input; treat a non-zero exit as a failed read.

```bash
set -o pipefail
jq -n --arg path "<namespace-path>" --arg iid "<IID>" --arg query '
  query($path: ID!, $iid: String!) {
    project(fullPath: $path) { workItem(iid: $iid) { ...parentFields } }
    group(fullPath: $path) { workItem(iid: $iid) { ...parentFields } }
  }
  fragment parentFields on WorkItem {
    widgets {
      ... on WorkItemWidgetHierarchy {
        parent {
          iid title state webUrl
          workItemType { name }
          namespace { fullPath }
          widgets { ... on WorkItemWidgetDescription { description } }
        }
      }
    }
  }' '{query: $query, variables: {path: $path, iid: $iid}}' \
  | curl -K /tmp/gitlab-api.curlrc --header "Content-Type: application/json" \
    --data @- "https://<GITLAB_HOST>/api/graphql" \
  | jq '{errors: .errors,
      found: ((.data.project.workItem // .data.group.workItem) != null),
      parent: ([(.data.project.workItem // .data.group.workItem).widgets[]? | .parent? // empty][0]
        | if . == null then null else {iid, title, state, webUrl, type: .workItemType.name,
            namespace: .namespace.fullPath,
            description: ([.widgets[]? | .description? // empty][0])} end)}'
```

`parent: null` with `found: true` means the work item has no parent. Treat
`errors`, `found: false`, or a failed request as a failed read.

## Merge Requests

```bash
# List open merge requests
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests?state=opened&per_page=50"

# Search merge requests by keyword
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests?state=opened&search=keyword&per_page=30"

# View a specific merge request
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests/<MR_IID>"

# Find MRs referencing a specific issue (targeted lookup for Existing-MR gate)
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/<ISSUE_NUMBER>/related_merge_requests"

# Find MRs that would close a specific issue
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/<ISSUE_NUMBER>/closed_by"
```

## Repository Contents

```bash
# List root directory files
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/repository/tree"

# Read a specific file (raw content)
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/repository/files/$(printf '%s' 'path/to/file' | jq -sRr @uri)/raw?ref=main"
```

## Cross-Project Searches

```bash
# Search issues in another project (use URL-encoded project path)
OTHER_PROJECT_ID=$(printf '%s' "group/other-project" | jq -sRr @uri)
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/${OTHER_PROJECT_ID}/issues?state=opened&search=keyword&per_page=30"

# Search merge requests in another project
curl -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/${OTHER_PROJECT_ID}/merge_requests?state=opened&search=keyword&per_page=30"
```

## Key Differences from GitHub

- Issues use `iid` (project-scoped) not `id` (global). Use `iid` in URLs.
- PRs are called "merge requests" (MRs). URL path is `/-/merge_requests/`.
- Project identifiers must be URL-encoded (`group%2Fsubgroup%2Fproject`).
- Labels support atomic `add_labels` and `remove_labels` parameters on issue PUT — no read-modify-write cycle needed.
- Comments are called "notes" in the API.
