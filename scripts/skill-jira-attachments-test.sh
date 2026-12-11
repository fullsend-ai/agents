#!/usr/bin/env bash
# skill-jira-attachments-test.sh — Run the jira-forge Attachments recipes
# against a stubbed curl (#2244).
#
# The two code blocks are taken from skills/jira-forge/SKILL.md as written,
# so the test checks what the agent runs:
#   - the list recipe prints id, file name, media type and size, and an
#     issue without attachments lists [] after one request;
#   - the read recipe prints .txt and .md text, and fails (no output, file
#     removed) for an oversized, binary, non-UTF-8, redirected, truncated
#     or failed download;
#   - the read asks for redirect=false, never follows a redirect, and the
#     Jira credential placeholder never appears in the output.
#
# Run from the repo root: bash scripts/skill-jira-attachments-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILL="${REPO_ROOT}/skills/jira-forge/SKILL.md"
FAILURES=0

assert_pass() { echo "PASS: $1"; }
assert_fail() {
  echo "FAIL: $1 — $2"
  FAILURES=$((FAILURES + 1))
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# Print the fenced code block that contains the line MARKER.
extract_block() {
  awk -v marker="$1" '
    /^```/ {
      if (inside) { if (found) { printf "%s", buf; exit } inside = 0; buf = "" }
      else { inside = 1 }
      next
    }
    inside { buf = buf $0 "\n"; if (index($0, marker) == 1) found = 1 }
  ' "${SKILL}"
}

LIST_BLOCK="$(extract_block '# Attachments of an issue')"
READ_BLOCK="$(extract_block '# Read one text attachment')"
if [[ -z "${LIST_BLOCK}" || -z "${READ_BLOCK}" ]]; then
  echo "FAIL: recipes-present — Attachments recipes not found in ${SKILL}"
  exit 1
fi
assert_pass "recipes-present"

# Point the recipes at the test directory instead of the sandbox paths.
LIST_BLOCK="${LIST_BLOCK//\/sandbox\/fullsend-jira\/token/${tmp}/token}"
READ_BLOCK="${READ_BLOCK//\/sandbox\/fullsend-jira\/token/${tmp}/token}"
READ_BLOCK="${READ_BLOCK//\/tmp\/jira-attachments/${tmp}/attachments}"

# ---------------------------------------------------------------------------
# Fixtures and curl stub
# ---------------------------------------------------------------------------
mkdir -p "${tmp}/bin" "${tmp}/fixtures"
printf 'Requirement: show the unsupported-graph notice.\n' > "${tmp}/fixtures/101"
printf '# Spec\n\n- Learning resource must link the docs.\n' > "${tmp}/fixtures/102"
printf 'text\000with a NUL byte\n' > "${tmp}/fixtures/103"
printf '%070000d' 0 > "${tmp}/fixtures/104"
cp "${tmp}/fixtures/104" "${tmp}/fixtures/105"
printf '\377\376not utf-8\n' > "${tmp}/fixtures/108"
printf 'Requirement: the first half of a truncated document\n' > "${tmp}/fixtures/109"

# Attachment ids:
#   101 .txt, 102 .md — readable
#   103 NUL byte, 108 invalid UTF-8 — rejected after download
#   104 oversized with a known length — curl stops (exit 63)
#   105 oversized with no known length — written in full, rejected by size
#   106 303 redirect, 107 404 — rejected by status
#   109 valid UTF-8 partial body, status 200, curl exits nonzero (18) —
#       rejected because the transfer failed
cat > "${tmp}/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -u
log="${STUB_DIR}/calls.log"
printf '%s\n' "$*" >> "${log}"
out="" wout="" max="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out="$2"; shift ;;
    --write-out) wout="$2"; shift ;;
    --max-filesize) max="$2"; shift ;;
    --user|--oauth2-bearer) printf 'auth=%s\n' "$2" >> "${STUB_DIR}/auth.log"; shift ;;
    -L|--location) echo "redirect followed" >> "${STUB_DIR}/violations.log" ;;
    http*) url="$1" ;;
  esac
  shift
done
case "${url}" in
  */issue/PROJ-1\?fields=attachment)
    printf '%s' '{"fields":{"attachment":[{"id":"101","filename":"req.txt","mimeType":"text/plain","size":49,"content":"https://x/101","author":{}}]}}'
    exit 0 ;;
  */issue/PROJ-2\?fields=attachment)
    printf '%s' '{"fields":{"attachment":[]}}'
    exit 0 ;;
  */attachment/content/*\?redirect=false)
    id="${url##*/content/}"; id="${id%%\?*}"
    case "${id}" in
      106) : > "${out}"; printf '303'; exit 0 ;;
      107) printf '{"errorMessages":["not found"]}' > "${out}"; printf '404'; exit 0 ;;
    esac
    fixture="${STUB_DIR}/fixtures/${id}"
    if [[ "${id}" == 104 && -n "${max}" ]] && (( $(wc -c < "${fixture}") > max )); then
      exit 63
    fi
    cp "${fixture}" "${out}"
    [[ -n "${wout}" ]] && printf '200'
    # 109: a truncated transfer; curl wrote part of the body, reported 200
    # and still exited nonzero (18, partial file).
    [[ "${id}" == 109 ]] && exit 18
    exit 0 ;;
  *)
    echo "unexpected url ${url}" >> "${STUB_DIR}/violations.log"
    exit 22 ;;
esac
STUB
chmod +x "${tmp}/bin/curl"

TOKEN="placeholder-token-2244"

run_block() {
  local block="$1"
  rm -f "${tmp}/calls.log"
  STUB_DIR="${tmp}" PATH="${tmp}/bin:${PATH}" \
    JIRA_TOKEN="${TOKEN}" JIRA_USER_EMAIL="" JIRA_API_URL="" \
    JIRA_BASE_URL="https://example.atlassian.net" \
    ISSUE_URL="https://example.atlassian.net/browse/${2:-PROJ-1}" \
    bash -c "${block}"
}

calls() { [[ -f "${tmp}/calls.log" ]] && wc -l < "${tmp}/calls.log" | tr -d ' ' || echo 0; }

# ---------------------------------------------------------------------------
# List recipe
# ---------------------------------------------------------------------------
got="$(run_block "${LIST_BLOCK}" PROJ-1)"
want='[{"id":"101","filename":"req.txt","mimeType":"text/plain","size":49}]'
if [[ "$(jq -c . <<< "${got}")" == "${want}" ]]; then
  assert_pass "list-prints-attachment-metadata"
else
  assert_fail "list-prints-attachment-metadata" "got '${got}'"
fi

got="$(run_block "${LIST_BLOCK}" PROJ-2)"
if [[ "$(jq -c . <<< "${got}")" == "[]" && "$(calls)" == 1 ]]; then
  assert_pass "list-no-attachments-one-request"
else
  assert_fail "list-no-attachments-one-request" "got '${got}' after $(calls) request(s)"
fi

# ---------------------------------------------------------------------------
# Read recipe
# ---------------------------------------------------------------------------
read_attachment() {
  run_block "${READ_BLOCK//<attachment-id>/$1}" 2>"${tmp}/stderr"
}

for id in 101 102; do
  if got="$(read_attachment "${id}")" && [[ "${got}" == "$(cat "${tmp}/fixtures/${id}")" ]]; then
    assert_pass "read-text-${id}"
  else
    assert_fail "read-text-${id}" "got '${got}'"
  fi
done

for case in 103:nul 104:oversized-known 105:oversized-unknown 106:redirect 107:not-found 108:not-utf8 109:truncated-after-200; do
  id="${case%%:*}"
  name="${case#*:}"
  if got="$(read_attachment "${id}")"; then
    assert_fail "read-rejects-${name}" "exit 0, output '${got:0:60}'"
  elif [[ -n "${got}" ]]; then
    assert_fail "read-rejects-${name}" "printed '${got:0:60}'"
  elif [[ -e "${tmp}/attachments/${id}" ]]; then
    assert_fail "read-rejects-${name}" "left ${tmp}/attachments/${id} behind"
  elif ! grep -qF "attachment ${id} could not be read" "${tmp}/stderr"; then
    assert_fail "read-rejects-${name}" "no unavailable message on stderr"
  else
    assert_pass "read-rejects-${name}"
  fi
done

read_args="$(run_block "${READ_BLOCK//<attachment-id>/101}" >/dev/null 2>&1; cat "${tmp}/calls.log")"
if grep -qF '/rest/api/3/attachment/content/101?redirect=false' <<< "${read_args}" \
  && grep -qF -- '--max-filesize 65536' <<< "${read_args}"; then
  assert_pass "read-asks-redirect-false-with-size-cap"
else
  assert_fail "read-asks-redirect-false-with-size-cap" "curl args: ${read_args}"
fi

if [[ -s "${tmp}/violations.log" ]]; then
  assert_fail "stub-no-violations" "$(tr '\n' ';' < "${tmp}/violations.log")"
else
  assert_pass "stub-no-violations"
fi

# The placeholder reaches curl's auth flag, never the output.
all_output="$(for id in 101 102 103 106 107; do read_attachment "${id}" 2>&1 || true; done
  run_block "${LIST_BLOCK}" PROJ-1 2>&1)"
if grep -qxF "auth=${TOKEN}" "${tmp}/auth.log" && ! grep -qF "${TOKEN}" <<< "${all_output}"; then
  assert_pass "credential-not-in-output"
else
  assert_fail "credential-not-in-output" "placeholder missing from auth or present in output"
fi

echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All skill Jira attachment tests passed"
