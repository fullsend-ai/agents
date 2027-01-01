#!/usr/bin/env bash
# shellcheck shell=bash
# Shared boundary for model-proposed contextual labels. Deterministic agent
# writers apply their own labels outside this boundary.

[[ -n "${LABEL_GUARD_SH_LOADED:-}" ]] && return 0
LABEL_GUARD_SH_LOADED=1

# Keep one inventory for shell callers and JSON label arrays. Prefixes reserve
# the whole namespace, including unknown fs: owners and malformed budgets.
# The coordination prefixes of shared Jira projects (fullsend ADR 0186:
# candidate:, lead:, retry:, target:, force-target:) are host-written or
# person-written only there, so agent output never sets or clears them. They
# are reserved only when fullsend run says the repository uses shared Jira
# (FULLSEND_SHARED_JIRA=1); elsewhere they stay ordinary labels.
LABEL_RESERVED_PREFIXES='fs:|risk/|fullsend-fix-budget/'
if [[ "${FULLSEND_SHARED_JIRA:-}" == "1" ]]; then
  LABEL_RESERVED_PREFIXES+='|candidate:|lead:|retry:|target:|force-target:'
fi
LABEL_RESERVED_OR_LEGACY_RE="^(${LABEL_RESERVED_PREFIXES})|^(ready-for-triage|ready-to-code|ready-for-review|skip-triage|needs-info|duplicate|blocked|triaged|question|not-planned|completed|pr-open|ready-for-merge|requires-manual-review|rejected|fullsend-no-fix|fullsend-fix|needs-human|code-agent-failed|fix-agent-failed|meeting-notes|bug|documentation|feature)\$"

label_has_edge_whitespace() {
  [[ "$1" =~ (^[[:space:]]|[[:space:]]$) ]]
}

label_has_double_colon() {
  [[ "$1" == *::* ]]
}

label_is_reserved_or_legacy_control() {
  local label="${1,,}"
  [[ "${label}" =~ ${LABEL_RESERVED_OR_LEGACY_RE} ]]
}

# Accept a JSON array; preserve names verbatim until after validation. In
# particular, neither commas nor newlines in one label may become two labels,
# and double quotes are rejected so a quoted "fs:..." cannot slip the ^fs:
# reserved check.
label_filter_untrusted_json() {
  jq -c --arg reserved "${LABEL_RESERVED_OR_LEGACY_RE}" '
    [ .[]? | select(type == "string")
      | select(test("^\\s|\\s$") | not)
      | select(contains("::") | not)
      | select(ascii_downcase | test($reserved) | not)
      | select(length > 0 and (test("[,\"\\x00-\\x1f\\x7f]") | not))
    ]
  ' <<<"$1"
}
