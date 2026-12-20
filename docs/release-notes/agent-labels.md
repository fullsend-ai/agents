## Breaking change to default agent labels

Default agents now write `fs:<agent>:<purpose>` labels. Before enabling these
writers, verify that the deployed Fullsend workflow and poller include
[fullsend #10249](https://github.com/fullsend-ai/fullsend/pull/10249) and that
agent pins and overlays include [agents #2379](https://github.com/fullsend-ai/agents/pull/2379)
or equivalent backports. Keep the previous writers until those readers and
your custom consumers recognize both spellings.

- **Triage and Retro** now request triage with `fs:triage:ready`. Test both
  that label and `ready-for-triage` in dispatch rules and custom CEL. For
  Jira Retro, set `RETRO_JIRA_LABELS=ready-for-triage` before upgrading if
  filters still require the old label. Remove the override once JQL and
  automation accept both names. An explicit empty value disables labels.
  This override does not affect Triage's own child issues.
- **Scribe** defaults to `fs:scribe:meeting-notes` in its result schema and
  Jira allowlist. Update validators, JQL and deduplication to recognize both
  `meeting-notes` and `fs:scribe:meeting-notes`. A legacy allowlist still
  permits the canonical label.
- **Code and Fix** now mark failures with `fs:code:failed` on issues and
  `fs:fix:failed` on pull requests. Update alerts, dashboards and CEL to also
  match `code-agent-failed` and `fix-agent-failed` respectively. Count each
  item once even if both names are present.

Review the [label inventory and rollout checks](https://github.com/fullsend-ai/fullsend/blob/main/docs/guides/user/migrating-agent-labels.md)
for review verdicts, queue labels and existing issues. Adding queue labels
in bulk can start new runs.
