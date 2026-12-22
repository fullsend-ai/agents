---
name: pr-review-gitlab
description: >-
  GitLab-specific CLI commands for the MR review orchestrator. Provides
  curl commands against the GitLab REST API used to fetch MR data,
  diffs, file contents, and issue context during review.
---

# PR Review — GitLab CLI Reference

This skill provides GitLab-specific CLI commands for the MR review
orchestrator. The orchestrator (`pr-review` skill) delegates data
fetching to these commands when `FULLSEND_FORGE=gitlab`.

## Request values

Run this first, in its own Bash tool call, before any other GitLab command.
It extracts the host, project path, and MR IID from `PR_URL` and prints them:

```bash
GITLAB_HOST=$(printf '%s\n' "$PR_URL" | sed -nE 's|^https://([^/]+)/.*|\1|p')
REPO=$(printf '%s\n' "$PR_URL" | cut -d/ -f4- | sed -E 's|/-/merge_requests/[0-9]+$||')
REPO_ENCODED=$(printf '%s' "$REPO" | jq -sRr @uri)
MR_IID="${PR_URL##*/}"
test -n "${GITLAB_HOST}" || echo "GITLAB_HOST is empty: PR_URL is unset or not an https URL" >&2
if printf '%s' "${GITLAB_HOST}" | grep -Eqz '^[A-Za-z0-9.-]+$' && printf '%s' "${MR_IID}" | grep -Eqz '^[0-9]+$'; then
  printf 'GITLAB_HOST=%s\nREPO_ENCODED=%s\nMR_IID=%s\n' "${GITLAB_HOST}" "${REPO_ENCODED}" "${MR_IID}"
else
  echo "GITLAB_HOST is not a plain hostname or MR_IID is not numeric" >&2
fi
```

If the command printed no values — `GITLAB_HOST` is empty, is not a plain
hostname (it must match `^[A-Za-z0-9.-]+$`), or `MR_IID` is not numeric (it
must match `^[0-9]+$`) — make no request. Produce a failure result (reason
`tool-failure`) that says the GitLab request values could not be derived from
`PR_URL`.

Otherwise, write the printed values literally into every request URL below in
place of `<GITLAB_HOST>`, `<REPO_ENCODED>`, and `<MR_IID>`. Never write
`${GITLAB_HOST}` in a request URL. The sandbox's SSRF check reads the URL from
the command text before the shell runs. It sees the unexpanded variable, cannot
resolve it, and blocks the request even when the variable is set. Shell
variables also do not carry over between Bash tool calls.

## MR data fetching

```bash
# Write token into a stable curl config file so the header never
# appears on a command line (avoids the tirith sensitive-upload rule).
# Use a hardcoded path, not a mktemp path stored in a shell variable:
# each fenced block in this file runs as an independent Bash call, so
# shell variables do not survive between them — files (at a fixed,
# predictable path) do. Written and scrubbed within this same block so
# the token never outlives the calls that need it.
OLDMASK=$(umask); umask 077; printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" > /tmp/gitlab-api.curlrc; umask "$OLDMASK"

# MR metadata: title, description, author, labels, draft status, head SHA.
# Saved to a file, not captured in a variable and piped inside $( ), so
# the field reads below stay in the scanner's accepted dialect. Steps 2b,
# 3d, 6d, 6e, and dependency scoping read these files.
curl --fail --silent --show-error \
  -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests/<MR_IID>" \
  > /sandbox/workspace/mr-data.json
jq -e '.sha | strings | length > 0' /sandbox/workspace/mr-data.json > /dev/null || { : > /tmp/gitlab-api.curlrc; echo "MR metadata unavailable — produce a failure result (reason tool-failure)"; exit 1; }
# jq -r emits a newline, so an empty description is whitespace-only, not zero bytes.
jq -r '.description // ""' /sandbox/workspace/mr-data.json > /sandbox/workspace/mr-body.txt
HEAD_SHA=$(jq -r '.sha' /sandbox/workspace/mr-data.json)

# MR changes (includes diff per file), saved for later Bash calls
# (shell variables do not survive between calls; files do)
curl --fail --silent --show-error \
  -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/merge_requests/<MR_IID>/changes" \
  > /sandbox/workspace/mr-changes.json

# Changed file paths
jq -r '.changes[].new_path' /sandbox/workspace/mr-changes.json

: > /tmp/gitlab-api.curlrc
```

## Unified diff (small and large MRs)

```bash
# Per-file diffs from the changes payload, written to disk for the sub-agents
# to Read. Nothing is dropped here: pr-review step 2c filters unreviewable
# content (with the migrations exemption and the per-file disclosure).
# An empty file is a tool failure.
# `q` keeps a `### File:` heading on one line: a path holding a control or
# format character, U+2028, U+2029, `"` or `\` is written as a JSON string
# with each of them escaped, as the sub-agent prompts escape them (past
# 16 bits as a surrogate pair). Any other path is written as it is.
# The step 2c filter dequotes the JSON string.
jq -r 'def hex4: [(. / 4096 | floor) % 16, (. / 256 | floor) % 16, (. / 16 | floor) % 16, . % 16]
    | map(if . < 10 then . + 48 else . + 87 end) | implode;
  def ucode: if . > 65535 then (. - 65536) as $v | "\\u" + ((55296 + ($v / 1024 | floor)) | hex4)
    + "\\u" + ((56320 + ($v % 1024)) | hex4) else "\\u" + hex4 end;
  def q: if test("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}\"\\\\]")
    then @json | gsub("(?<c>[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}])"; .c | explode[0] | ucode) else . end;
  .changes[] | "### File: \(.new_path | q)\n\(.diff)"' /sandbox/workspace/mr-changes.json > /sandbox/workspace/pr-diff.txt
test -s /sandbox/workspace/pr-diff.txt || echo "EMPTY DIFF — produce a failure result (reason tool-failure)"
```

## Materialise MR head files

```bash
# Every changed file at HEAD_SHA → /sandbox/workspace/pr-head/<path>
# (16 fetches in flight); manifest beside the tree, never inside it.
# Scanner dialect (fullsend-ai/agents#1190): `test` not `[ ]`, no
# nested $( ), no glob `case` arm after a literal one, no rm; the token
# goes through a curl config file, never the command line.
# Run this call with a 600 s tool timeout, then scrub the config file in
# its own call (see below) whether this one succeeded, failed or timed out.
PR_HEAD=/sandbox/workspace/pr-head; WORK=/sandbox/workspace/pr-head.work; MANIFEST=/sandbox/workspace/pr-head.manifest
CHANGES=/sandbox/workspace/mr-changes.json; CURLRC=/tmp/pr-head.curlrc
API="https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/repository/files"
mkdir -p "$PR_HEAD" "$WORK"; : > "$MANIFEST"; : > "$WORK/failed"; FETCH_START=$(date +%s)
OLDMASK=$(umask); umask 077; printf 'header = "PRIVATE-TOKEN: %s"\nfail\nsilent\n' "$GITLAB_TOKEN" > "$CURLRC"; umask "$OLDMASK"
jq -r '.changes[] | select(.deleted_file) | "removed \(.new_path | if test("[\\p{Cc}\\p{Zl}\\p{Zp}\\p{Cf}]") then @json else . end)"' "$CHANGES" >> "$MANIFEST"
jq -r '.changes[] | select(.deleted_file | not) | .new_path
  | select(test("[\\p{Cc}\\p{Zl}\\p{Zp}\\p{Cf}]") or startswith("/") or test("(^|/)\\.\\.(/|$)")) | "unsafe \(. | @json)"' "$CHANGES" >> "$MANIFEST"
jq -r '.changes[] | select(.deleted_file | not) | .new_path
  | select((test("[\\p{Cc}\\p{Zl}\\p{Zp}\\p{Cf}]") or startswith("/") or test("(^|/)\\.\\.(/|$)")) | not) | "\(@uri) \(.)"' "$CHANGES" > "$WORK/files"
n=0
while IFS=' ' read -r enc f; do
  mkdir -p "$PR_HEAD/$(dirname -- "$f")"
  curl -K "$CURLRC" "${API}/${enc}/raw?ref=${HEAD_SHA}" > "$PR_HEAD/$f" || printf '%s\n' "$f" >> "$WORK/failed" &
  n=$(( n + 1 )); test "$(( n % 16 ))" -eq 0 && wait
done < "$WORK/files"
wait
while IFS=' ' read -r enc f; do
  dest="$PR_HEAD/$f"
  if grep -qxF -e "$f" "$WORK/failed"; then echo "failed $f"
  elif ! test -f "$dest"; then echo "failed $f"
  elif test "$(wc -c < "$dest")" -gt 2097152; then echo "too-large $f"
  elif test -s "$dest" && ! grep -Iq '' "$dest"; then echo "binary $f"
  else echo "ok $f"; fi >> "$MANIFEST"
done < "$WORK/files"
sort -o "$MANIFEST" "$MANIFEST"; : > "$CURLRC"
FETCH_END=$(date +%s); OK=$(grep -c '^ok ' "$MANIFEST" || true); ALL=$(wc -l < "$MANIFEST")
echo "pr-head: $OK of $ALL files ok in $(( FETCH_END - FETCH_START ))s"
```

Then, as its own Bash call — whether the call above succeeded, failed or
timed out — scrub the token: `: > /tmp/pr-head.curlrc`.

## Issue context

```bash
# Recreate the curl config for this block (see MR data fetching above
# for why a stable path, not a mktemp variable, is used).
OLDMASK=$(umask); umask 077; printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" > /tmp/gitlab-api.curlrc; umask "$OLDMASK"

# Linked issues, written to issue-context.txt for the composer. Step 2b
# resolves bare `#N` and same-repository issue URLs only and writes the
# numbers to issue-numbers.txt. The -available / -incomplete files record the
# fetch status; each response is staged in /tmp first so a failed request counts.
issue_context=/sandbox/workspace/issue-context.txt; fetched=/tmp/issue-fetch.json
notes=/tmp/issue-notes.json; headers=/tmp/issue-headers.txt
: > "$issue_context"
touch /sandbox/workspace/issue-numbers.txt
ok=0; failed=0
while IFS= read -r n || test -n "$n"; do
  printf '%s' "$n" | grep -q '[^[:space:]]' || continue
  printf '%s' "$n" | grep -Eqxz '[1-9][0-9]*' || { echo "skipping a non-numeric issue number" >&2; failed=$(( failed + 1 )); continue; }
  if curl --fail --silent --show-error -K /tmp/gitlab-api.curlrc \
      "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/${n}" < /dev/null > "$fetched" \
    && jq '{iid, title, description}' "$fetched" >> "$issue_context"; then
    ok=$(( ok + 1 ))
  else
    failed=$(( failed + 1 )); echo "issue ${n}: fetch failed" >&2
  fi
  # Notes: follow x-next-page (digits only, at most 50 pages). A failed or
  # capped page keeps the pages already fetched and marks the context incomplete.
  page=1; pages=0; notes_ok=1; : > "$notes"
  while test -n "$page"; do
    if test "$pages" -ge 50; then
      notes_ok=0; break
    fi
    if curl --fail --silent --show-error -K /tmp/gitlab-api.curlrc -D "$headers" \
        "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/issues/${n}/notes?per_page=100&page=${page}" < /dev/null > "$fetched"; then
      cat "$fetched" >> "$notes"; pages=$(( pages + 1 ))
      page=$(tr -d '\r' < "$headers" | sed -n 's/^[Xx]-[Nn]ext-[Pp]age:[[:space:]]*//p' | tail -n 1)
      if test -n "$page" && ! printf '%s' "$page" | grep -Eqxz '[1-9][0-9]*'; then
        notes_ok=0; break
      fi
    else
      notes_ok=0; break
    fi
  done
  if test "$pages" -gt 0 && jq -s 'add // [] | map({author: .author.username, body})' "$notes" >> "$issue_context"; then
    ok=$(( ok + 1 ))
  else
    notes_ok=0
  fi
  if test "$notes_ok" -ne 1; then
    failed=$(( failed + 1 )); echo "issue ${n}: notes fetch failed or incomplete" >&2
  fi
done < /sandbox/workspace/issue-numbers.txt
: > "$fetched"; : > "$notes"; : > "$headers"
{ test "$ok" -gt 0 && echo true || echo false; } > /sandbox/workspace/issue-context-available
{ test "$failed" -gt 0 && echo true || echo false; } > /sandbox/workspace/issue-context-incomplete

: > /tmp/gitlab-api.curlrc
```

## Prior review comparison

Accept an incremental diff only when the merge base is the prior reviewed SHA.
A rewritten history, failed ancestry lookup, or malformed response retains the
full MR diff and incomplete state. GitLab still uses full first-review dispatch.

```bash
# Compare commits between prior review and current HEAD
COMPARE_FILE=/sandbox/workspace/pr-compare.json
MERGE_BASE_FILE=/sandbox/workspace/pr-merge-base.json
INCREMENTAL_DIFF=/sandbox/workspace/pr-incremental-diff.txt
CHANGED_FILES_FILE=/sandbox/workspace/pr-changed-files.txt
COMPARE_INCOMPLETE_FILE=/sandbox/workspace/pr-compare-incomplete
COMPARE_COMPLETE_FILTER='def safe_path: type == "string" and length > 0 and test("^[ -~]+$") and (test("(^/|/$|//|(^|/)\\.\\.?(/|$)|[\\\\\\r\\n<>])") | not); type == "object" and (.diffs | type == "array") and ((.compare_timeout // false) == false) and all(.diffs[]?; (.old_path | safe_path) and (.new_path | safe_path))'
INCOMPLETE_COMPARE=true
CHANGED_FILES=all
if printf '%s\n' true > "$COMPARE_INCOMPLETE_FILE" \
  && printf '%s\n' all > "$CHANGED_FILES_FILE" \
  && cp /sandbox/workspace/pr-diff.txt "$INCREMENTAL_DIFF"; then
  :
else
  echo "cannot initialize fail-closed compare state" >&2
  exit 1
fi

# Recreate the curl config for this block (see MR data fetching above
# for why a stable path, not a mktemp variable, is used).
OLDMASK=$(umask); umask 077; printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" > /tmp/gitlab-api.curlrc; umask "$OLDMASK"

if ! curl --fail --silent --show-error --get \
  -K /tmp/gitlab-api.curlrc \
  --data-urlencode "refs[]=${PRIOR_REVIEW_SHA}" \
  --data-urlencode "refs[]=${HEAD_SHA}" \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/repository/merge_base" \
  > "$MERGE_BASE_FILE" \
  || ! jq -e --arg prior "$PRIOR_REVIEW_SHA" \
    'type == "object" and (.id == $prior)' "$MERGE_BASE_FILE" >/dev/null; then
  echo "prior-review ancestry unproven; using full MR diff" >&2
elif ! curl --fail --silent --show-error \
  -K /tmp/gitlab-api.curlrc \
  "https://<GITLAB_HOST>/api/v4/projects/<REPO_ENCODED>/repository/compare?from=${PRIOR_REVIEW_SHA}&to=${HEAD_SHA}&straight=true" \
  > "$COMPARE_FILE"; then
  echo "prior-review compare failed; using full MR diff" >&2
elif jq -e "$COMPARE_COMPLETE_FILTER" "$COMPARE_FILE" >/dev/null \
  && jq -r '[.diffs[] | .new_path, .old_path] | unique[]' \
    "$COMPARE_FILE" > "${CHANGED_FILES_FILE}.tmp" \
  && jq -r '.diffs[] | select((.diff | type == "string" and length > 0) and ((.too_large // false) == false) and ((.collapsed // false) == false)) | "diff --git a/\(.old_path) b/\(.new_path)\n\(.diff)"' \
    "$COMPARE_FILE" > "${INCREMENTAL_DIFF}.tmp"; then
  if mv "${INCREMENTAL_DIFF}.tmp" "$INCREMENTAL_DIFF" \
    && mv "${CHANGED_FILES_FILE}.tmp" "$CHANGED_FILES_FILE"; then
    if printf '%s\n' false > "${COMPARE_INCOMPLETE_FILE}.tmp" \
      && mv "${COMPARE_INCOMPLETE_FILE}.tmp" "$COMPARE_INCOMPLETE_FILE"; then
      INCOMPLETE_COMPARE=false
    fi
  fi
fi

CHANGED_FILES=$(cat -- "$CHANGED_FILES_FILE")

: > /tmp/gitlab-api.curlrc
```

Each block above writes and scrubs `/tmp/gitlab-api.curlrc` within its
own Bash call. As a fallback in case a block is interrupted before its
own scrub line runs, once every GitLab API call in this skill is done
for the review, scrub the token again as its own explicit Bash call:
`: > /tmp/gitlab-api.curlrc` — not `rm`. Every consumer of the file sits
inside the block that recreates it, so each block scrubs it on its own;
this explicit call only covers a block that was interrupted.

## Notes

- The sandbox policy allows `curl` but not `gh` for GitLab forges.
- All write mutations are handled by the post-script on the runner —
  the sandbox token is read-only.
- The orchestrator produces `agent-result.json` using the same schema
  regardless of forge. The post-script's `forge_post_review()` handles
  forge-specific review posting.
