# Scribe archiver

Python package that archives Google Drive meeting notes (Gemini notes,
transcripts, comments) and shared documents as sanitized Markdown.

This package is the **archive-only** step: it fetches, converts, scrubs and
writes Markdown. It does not call an LLM, create issues or comment on issues.
It is not yet wired into the Scribe pipeline (`harness/scribe.yaml`,
`scripts/*scribe*`).

## Install and test

Runtime dependency: [`cryptography`](https://pypi.org/project/cryptography/)
(RS256 signing of the Google service-account JWT). Everything else is the
Python standard library. Requires Python 3.9+.

```bash
make script-test                                   # runs these tests with the others
PYTHONPATH=scripts/scribe/src python3 -m unittest discover -s scripts/scribe/tests
pip install -e scripts/scribe && scribe --help
```

## Modes

| Mode | Trigger | Effect |
|---|---|---|
| Archive-only | no forge settings | Writes Markdown under the output root. No git commands. |
| Publish | `--forge-host` / `--forge-project` set | Per document: branch from the remote default branch, commit, push, open a GitLab merge request, optionally auto-merge. The output root must be a git checkout. |
| Dry run | `--dry-run` | Fetches and renders, prints what it would write. Writes no files, runs no git commands, contacts no forge. |

Documents whose `gdrive_modified` frontmatter already matches Drive are skipped.

## Configuration

Nothing is derived from the install location or from CI variables
(`CI_PROJECT_*`, `CI_SERVER_HOST`). Destination, bot identity and credentials
are always explicit. Flags override environment variables.

| Setting | Flag | Environment variable | Default |
|---|---|---|---|
| Output root (required) | `--output-root` | `SCRIBE_OUTPUT_ROOT` | none |
| Google service-account key (path or JSON, required) | `--key` | `SCRIBE_GCP_SA_KEY_JSON`, `GOOGLE_APPLICATION_CREDENTIALS` | none |
| Drive name filter | `--query` | `SCRIBE_SEARCH_QUERY` | all files shared with the account |
| Lookback window (hours) | `--lookback` | `SCRIBE_LOOKBACK_HOURS` | `24` |
| Forge host | `--forge-host` | `SCRIBE_FORGE_HOST` | none (archive-only) |
| Forge project path | `--forge-project` | `SCRIBE_FORGE_PROJECT` | none |
| Target branch | `--default-branch` | `SCRIBE_DEFAULT_BRANCH` | `main` |
| Forge token | environment only | `SCRIBE_FORGE_TOKEN` | none |
| Commit author name / email | `--bot-name`, `--bot-email` | `SCRIBE_BOT_NAME`, `SCRIBE_BOT_EMAIL` | none |
| Auto-merge MRs | `--[no-]auto-merge` | `SCRIBE_AUTO_MERGE` | `true` |
| Redact emails | `--[no-]scrub-emails` | `SCRIBE_SCRUB_EMAILS` | `true` |
| Anonymize speaker names | `--[no-]scrub-names` | `SCRIBE_SCRUB_NAMES` | `false` |
| Emails never redacted (comma list, whole addresses only) | none | `SCRIBE_EMAIL_ALLOWLIST` | empty |

When publishing, host, project, token, bot name and bot email are all required.
The forge host must be a bare `hostname[:port]` and the project a `namespace/project`
path (no `..`, leading `/`, userinfo or other special characters); anything else is
rejected before it reaches the clone URL or the auth header. The lookback window
must be a whole number of hours from 0 to 8760, and boolean settings accept only
`true`/`false`, `yes`/`no`, `on`/`off` or `1`/`0` (anything else, including an
empty value, is an error). Each run reports a failure on one document and carries
on with the rest; a failed publish deletes that document's local archive branch.
The git identity is passed per command (`git -c user.name=...`); the checkout's
git config is never modified.

## Scrubbing

Invisible and bidirectional Unicode characters and secrets (cloud keys, forge
tokens, webhooks, private keys, JWTs, `key=value` credentials) are **always**
removed. There is no setting to turn this off. Email and speaker-name scrubbing
are configurable as above.

Secret scrubbing is pattern-based. Explicitly labeled credentials (for example
`password: ...`, `api_key=...`, `token: ...`) are redacted whatever the length or
characters of the value (quoted values may contain spaces). Credentials that are
not labeled, or whose label is not one of `api_key`, `secret`, `password`,
`bearer` or `token`, are only caught if they match a known token format, so do
not rely on scrubbing alone for documents that contain secrets.

## Reference test

`tests/fixtures/synthetic_meeting.json` is an invented Docs API document
(no real meeting data). `tests/test_scribe.py` renders it and compares the
result with `synthetic_meeting.expected.md` and
`synthetic_meeting.expected_transcript.md`.
