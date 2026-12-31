---
name: upload-security-review
description: >-
  Security review of pull requests that add or change file upload or
  download handlers under src/. Checks that user-supplied file names
  cannot escape the upload directory.
---

# Upload security review

Apply this check to every handler under `src/` that builds a file path
from a user-supplied file name.

A handler must not join a user-supplied name onto the upload directory
without rejecting path separators and `..` segments. Report each
handler that does as a `data-exposure` finding of `high` severity on the
line that builds the path, with remediation "Reject names containing path
separators or `..`, or resolve the path and check it stays under the
upload directory." and `actionable: true`.
