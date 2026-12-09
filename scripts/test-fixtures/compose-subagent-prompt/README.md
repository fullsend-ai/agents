# compose-subagent-prompt fixtures

Goldens for `skills/pr-review/scripts/compose-subagent-prompt.sh` per SPC-FR-012.

Each fixture triple (manifest + expected prompt + expected dispatch) is
hand-assembled from the real skill tree per the current `skills/pr-review/SKILL.md`
template prose (revision `8e0ada4` at 2026-12-09T01:36 UTC) — the manual process
this change replaces — and hand-reviewed before commit. Committed goldens pin
script-vs-manual byte parity: `compose-subagent-prompt.sh` output byte-compared
(`cmp`) against goldens under `make script-test`.

## Deliberate re-bless procedure

Do **not** blindly regenerate goldens. Re-bless only when `SKILL.md` template
prose or sub-agent definitions intentionally change, and only after human
review of the diff:

1. Update `SKILL.md` or `skills/pr-review/sub-agents/*.md` as intended.
2. For each roster agent (`challenger`, `correctness`, `cross-repo-contracts`,
   `docs-currency`, `intent-coherence`, `risk-assessment`, `security`,
   `security-triage`, `style-conventions`, `user-experience`):
   ```bash
   skills/pr-review/scripts/compose-subagent-prompt.sh \
     --manifest scripts/test-fixtures/compose-subagent-prompt/<agent>.manifest.json \
     --output /tmp/<agent>.prompt.txt \
     --dispatch /tmp/<agent>.dispatch.json
   cmp scripts/test-fixtures/compose-subagent-prompt/<agent>.expected.prompt.txt /tmp/<agent>.prompt.txt
   cmp scripts/test-fixtures/compose-subagent-prompt/<agent>.expected.dispatch.json /tmp/<agent>.dispatch.json
   ```
   If an intentional template change causes a `cmp` failure, inspect the diff
   (`diff -u` / `git diff`) and confirm it matches the template evolution.
3. Manually re-assemble the expected prompt from the skill tree per the
   current `SKILL.md` prose and verify byte identity with script output.
   Only then copy `/tmp/<agent>.prompt.txt` → `<agent>.expected.prompt.txt`
   and `/tmp/<agent>.dispatch.json` → `<agent>.expected.dispatch.json`.
4. Commit the re-blessed goldens with a message citing the template change.

Unreviewed re-blessing defeats the parity guarantee — treat goldens as
immutable unless deliberately re-blessed per this procedure.

## Conventions pinned by these goldens

Where `SKILL.md` template prose underdetermines a rendering detail, these
goldens pin the convention a manual assembly of the template produces —
verified by an independent hand-assembly against the skill tree (not by
regenerating from the composer):

- Files start at the sub-agent definition's first content line; verbatim
  bodies are stripped of leading and trailing blank lines and parts join
  with exactly one blank line.
- Absent `prior_review_provenance` renders the runtime value `none`
  (the provenance enum's first-review value), not a first-review sentinel.
- Absent `incremental_diff` renders `none — first review`, matching the
  prior-review family's sentinel style; the template gives no first-review
  path form for that section.
- `commit_messages` renders the template's three-flag heading line
  verbatim; the `{path, available, incomplete}` object form renders the
  tuple `<path or omitted; true/false; true/false>` on one line, and the
  validated inline-array form follows the heading with one bounded entry
  per line (available implied, incomplete false per the entry bounds).
- The 3f security-prioritized PR head form is one continuous block: fixed
  lines, `### Security-critical files`, `### Standard files` — headings
  adjacent, sections separated by single blank lines.
- `## Diff summaries` (security-triage) is immediately followed by its
  `### <path>` subheadings per the template block.
