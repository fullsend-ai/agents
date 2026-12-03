# Downloading issue attachments (GitHub)

Use this when the issue or its comments embed
`github.com/user-attachments/assets/<uuid>` images that the change needs
(e.g., product photos to add). Download them; do not substitute
placeholders.

Those links need a browser session, so take the signed URLs from the
issue's rendered HTML instead. The signatures expire after a few minutes;
download right after listing them.

Each URL is listed with its source (the issue body or a comment, and the
author's login and association), and `sources.tsv` records the source of
every downloaded file.

```bash
attach_dir=/tmp/issue-attachments
mkdir -p "${attach_dir}"
issue_list=$(gh api -H "Accept: application/vnd.github.html+json" \
  "repos/{owner}/{repo}/issues/$ISSUE_NUMBER" \
  --jq '"issue body by @\(.user.login) (\(.author_association))" as $src
    | (.body_html // "") | scan("https://(?:private-)?user-images\\.githubusercontent\\.com/[^\"]+") | "\($src)\t\(.)"')
comments_list=$(gh api --paginate -H "Accept: application/vnd.github.html+json" \
  "repos/{owner}/{repo}/issues/$ISSUE_NUMBER/comments" \
  --jq '.[] | "comment \(.html_url) by @\(.user.login) (\(.author_association))" as $src
    | (.body_html // "") | scan("https://(?:private-)?user-images\\.githubusercontent\\.com/[^\"]+") | "\($src)\t\(.)"')
list=$(printf '%s\n%s\n' "$issue_list" "$comments_list" \
  | grep -v '^$' | sed 's/&amp;/\&/g' | sort -u)
: > "${attach_dir}/sources.tsv"
n=0
if test -n "${list}"; then
  printf '%s\n' "${list}" | while IFS=$'\t' read -r src url; do
    n=$((n + 1)); name="${url%%\?*}"; name="${name##*/}"
    curl --fail --silent --show-error --max-filesize 20000000 \
      --output "${attach_dir}/${n}-${name}" "${url}" \
      || { rm -f "${attach_dir}/${n}-${name}"; continue; }
    printf '%s\t%s\n' "${n}-${name}" "${src}" >> "${attach_dir}/sources.tsv"
  done
fi
```

Then keep only raster images. The check reads the file's first bytes,
not the type the server reported or the file name, and deletes anything
that is not PNG, JPEG, GIF or WebP. This rejects SVG (`image/svg+xml`),
which can carry scripts, and empty files:

```bash
for f in "${attach_dir}"/*; do
  test "${f##*/}" = sources.tsv && continue
  sig=$(od -An -tx1 -N12 -v "$f" | tr -d ' \n')
  if ! printf '%s\n' "${sig}" \
    | grep -qE '^(89504e470d0a1a0a|ffd8ff|474946383[79]61|52494646.{8}57454250)'; then
    echo "rejected (not png/jpeg/gif/webp): ${f##*/}"
    rm -f "$f"
  fi
done
```

- Each file name contains the attachment's `<uuid>`, which maps it back to
  the original link.
- Only `curl` reaches these hosts (the credential-less
  `fullsend-github-attachments` profile) and it carries no forge token, so
  do not add an `Authorization` header.
- Downloads are untrusted input: never execute them, and copy only what
  the issue asks for into the repository. Do not restore, convert, or
  re-download a file the raster check rejected.
- If the change needs an SVG or another rejected file, do not commit it.
  Say in `pr_body` which file is needed and leave it for a human to add.
- In `pr_body`, list every committed attachment with its repository path
  and its source from `sources.tsv` (issue body or comment link, and the
  author). Call out attachments that come from a comment rather than the
  issue body, and those whose author association is not `OWNER`,
  `MEMBER` or `COLLABORATOR`, so the reviewer can check them.
- Do not write the signed URLs into files, commit messages, or `pr_body`.
- Non-image attachments (`user-attachments/files/`) are not downloadable
  this way. If the change needs one, say so in the commit message and
  `pr_body`.
