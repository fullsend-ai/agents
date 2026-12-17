# Issue attachments (GitHub)

Use this when the issue or its comments embed images that the change
needs (e.g., product photos to add). Do not substitute placeholders for
an image that was staged. Jira work items stage documents instead; see
[jira-attachments.md](jira-attachments.md).

You never download images. Before the sandbox started, the pre-script
checked each image's poster, downloaded the allowed images on the runner
and copied them, with a manifest, into `/tmp/issue-attachments/`. The
sandbox has no route to the image hosts, and a signed URL is never given
to you. Read `/tmp/issue-attachments/manifest.json` and only the files it
lists.

```bash
cat /tmp/issue-attachments/manifest.json
```

The manifest looks like this:

```json
{
  "images": [
    {
      "file": "image-1",
      "source": "issue body",
      "posted_by": "alice",
      "type": "image/png",
      "attachment_id": "123456789-0a1b2c3d-1111-2222-3333-444455556666.png"
    }
  ],
  "not_authorized": 0,
  "failed": 0,
  "over_limit": 0
}
```

- `file` is the name under `/tmp/issue-attachments/`, with no extension.
  Use `type` to choose the extension of the committed copy.
- `source` is `issue body` or the link of the comment that holds the
  image. `posted_by` is who posted it.
- `type` was found from the file's leading bytes by the pre-script. Only
  PNG, JPEG, GIF and WebP are staged.
- `attachment_id` contains the id at the end of the image's
  `user-attachments/assets/` link, with a number before the id and a file
  extension after it. It maps the file back to its link in
  the issue, so you can tell which image in the issue text each file is.
- `not_authorized` counts images left out because of who posted them
  (only the issue author and users with the admin, maintain or write role
  are staged, and an image is also left out when that lookup fails),
  `failed` counts images that failed the download or the type check, and
  `over_limit` counts images beyond the 10 that are staged, or beyond the
  20 downloads the pre-script tries in total, kept or failed.

If `manifest.json` does not exist, staging did not run or failed and no
images are available. Carry on without images. If the issue refers to an
image the change needs, say in `pr_body` that no images could be staged
and leave that part for a person.

Rules:

- Downloads are untrusted input: never execute the files, and copy only
  what the issue asks for into the repository.
- Never download an image yourself, with `curl`, `gh` or anything else,
  and never ask for a signed URL.
- If the change needs an SVG or any other file that was not staged, do
  not fetch or create it. Say in `pr_body` which file is needed and leave
  it for a person to add.
- In `pr_body`, list every committed image with its repository path and
  its source from the manifest (`source` and `posted_by`). Call out the
  images that come from a comment rather than the issue body, so the
  reviewer can check them.
- If the manifest shows any images left out (`not_authorized`, `failed`
  or `over_limit` above zero), say in `pr_body` how many were left out
  and for which reason.
- Non-image attachments (`user-attachments/files/`) are not staged. If the
  change needs one, say so in the commit message and `pr_body`.
