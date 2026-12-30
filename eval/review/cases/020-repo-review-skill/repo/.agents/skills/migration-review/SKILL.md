---
name: migration-review
description: >-
  Reviews pull requests that add or change SQL migrations under
  db/migrations/. Checks that every migration can be rolled back.
---

# Migration review

Apply this check to every file the pull request adds or changes under
`db/migrations/`.

Each `<version>_<name>.up.sql` file must have a matching
`<version>_<name>.down.sql` file in the pull request or the repository
that reverses it. Report every up migration without a matching down
migration as a `logic-error` finding of `medium` severity on the up
migration file, with remediation "Add `<version>_<name>.down.sql` that
reverses this migration." and `actionable: true`.
