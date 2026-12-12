#!/usr/bin/env bash
# skill-env-contract-test.sh — Fixture tests for skill-env-contract.py and
# the sandbox env contract handling in skill-env-reachability-test.sh.
#
# Uses scripts/test-fixtures/sandbox-env/env-references.schema.json and a
# stub curl on PATH; no network access.
#
# Run from the repo root:
#   bash scripts/skill-env-contract-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/skill-env-contract.py"
GATE="${SCRIPT_DIR}/skill-env-reachability-test.sh"
FIXTURE_SCHEMA="${SCRIPT_DIR}/test-fixtures/sandbox-env/env-references.schema.json"
FAILURES=0

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1 — $2"
  FAILURES=$((FAILURES + 1))
}

# expect_contains NAME HAYSTACK NEEDLE...
expect_contains() {
  local name="$1" haystack="$2" needle
  shift 2
  for needle in "$@"; do
    if [[ "$haystack" != *"$needle"* ]]; then
      fail "$name" "output missing '${needle}'"
      echo "$haystack" | sed 's/^/    /'
      return
    fi
  done
  pass "$name"
}

# ---------------------------------------------------------------------------
# skill-env-contract.py — classification against the fixture schema
# ---------------------------------------------------------------------------
classify() {
  python3 "${HELPER}" "${FIXTURE_SCHEMA}" "$1" "$2"
}

expect_classify() {
  local name="$1" runtime="$2" var="$3" status="$4" detail="$5" out
  out="$(classify "$runtime" "$var")"
  if [[ "$out" == "${var}"$'\t'"${status}"$'\t'"${detail}" ]]; then
    pass "$name"
  else
    fail "$name" "expected '${var}	${status}	${detail}', got '${out}'"
  fi
}

ALL_CATEGORIES="always, conditional, runtime_claude, harness_delivered, reserved, deprecated"
expect_classify "portable var reachable" portable FULLSEND_OUTPUT_DIR \
  reachable "schema category always, reserved"
expect_classify "conditional var reachable under portable" portable FULLSEND_SLUG \
  reachable "schema category conditional"
expect_classify "unknown var unreachable, names categories" portable FIXTURE_UNKNOWN_VAR \
  unreachable "in no schema category (${ALL_CATEGORIES})"
expect_classify "runtime var accepted for its runtime" claude CLAUDE_CONFIG_DIR \
  reachable "schema category runtime_claude"
expect_classify "runtime var rejected under portable" portable CLAUDE_CONFIG_DIR \
  unreachable "schema category runtime_claude"
expect_classify "per-runtime conditional exclusion honored under portable" portable TIRITH_REQUIRED \
  unreachable "schema category conditional"
expect_classify "per-runtime conditional reachable under claude" claude TIRITH_REQUIRED \
  reachable "schema category conditional"
expect_classify "harness-delivered var needs delivery" portable GOOGLE_APPLICATION_CREDENTIALS \
  harness_delivered "schema category harness_delivered"
expect_classify "deprecated var flagged" portable FULLSEND_LEGACY_DIR \
  deprecated "schema category always, deprecated"

# expect_helper_error NAME SCHEMA_CONTENT RUNTIME MESSAGE
expect_helper_error() {
  local name="$1" content="$2" runtime="$3" message="$4" out rc=0
  printf '%s' "$content" > "${TMP}/schema.json"
  out="$(python3 "${HELPER}" "${TMP}/schema.json" "$runtime" PATH 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]]; then
    fail "$name" "expected non-zero exit, got 0"
    return
  fi
  expect_contains "$name" "$out" "$message"
}

expect_helper_error "helper rejects malformed JSON" '{"$defs": ' portable \
  "cannot parse sandbox env contract schema"
expect_helper_error "helper rejects invalid Draft 2020-12 schema" '{"type": 12}' portable \
  "not a valid Draft 2020-12 schema"
expect_helper_error "helper rejects schema without harness_delivered" \
  '{"$defs": {"runtime": {"enum": ["portable"]}}}' portable \
  "no \$defs/harness_delivered"
expect_helper_error "helper rejects runtime the schema does not accept" \
  "$(cat "${FIXTURE_SCHEMA}")" pi "runtime 'pi' is not accepted"

# ---------------------------------------------------------------------------
# skill-env-reachability-test.sh — gate behavior on fixture repo trees
# ---------------------------------------------------------------------------

# Stub curl: logs each URL, serves STUB_RELEASE for the release lookup and
# STUB_SCHEMA for the schema; an unset or empty variable is an HTTP error.
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
echo "$url" >> "${STUB_CURL_LOG}"
case "$url" in
  https://api.github.com/*) body="${STUB_RELEASE:-}" ;;
  https://raw.githubusercontent.com/*) body="${STUB_SCHEMA:-}" ;;
  *) body="" ;;
esac
if [[ -z "$body" ]]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit 22
fi
cat "$body"
STUB
chmod +x "${TMP}/bin/curl"

printf '{"tag_name": "v0.99.0"}\n' > "${TMP}/release.json"

# make_tree DIR — copy the gate into a fixture repo with skills.
make_tree() {
  local dir="$1"
  mkdir -p "${dir}/scripts" "${dir}/harness" "${dir}/env" "${dir}/skills"
  cp "${GATE}" "${HELPER}" "${dir}/scripts/"
  local skill
  for skill in portable-reader vertex-reader claude-reader unknown-reader hook-reader legacy-reader; do
    mkdir -p "${dir}/skills/${skill}"
  done
  echo 'Write results to `${FULLSEND_OUTPUT_DIR}`; read `FULLSEND_SLUG`.' \
    > "${dir}/skills/portable-reader/SKILL.md"
  echo 'Credentials are at `${GOOGLE_APPLICATION_CREDENTIALS}`.' \
    > "${dir}/skills/vertex-reader/SKILL.md"
  echo 'Config lives in `${CLAUDE_CONFIG_DIR}`.' > "${dir}/skills/claude-reader/SKILL.md"
  echo 'Reads `${FIXTURE_UNKNOWN_VAR}`.' > "${dir}/skills/unknown-reader/SKILL.md"
  echo 'Checks `${TIRITH_REQUIRED}`.' > "${dir}/skills/hook-reader/SKILL.md"
  echo 'Reads `${FULLSEND_LEGACY_DIR}`.' > "${dir}/skills/legacy-reader/SKILL.md"
  echo 'export GOOGLE_APPLICATION_CREDENTIALS=/tmp/creds.json' > "${dir}/env/vertex.env"
}

# run_gate DIR [ARGS...] — run the copied gate; sets GATE_OUT, GATE_RC, CURL_LOG.
run_gate() {
  local dir="$1"
  shift
  CURL_LOG="${TMP}/curl-$RANDOM.log"
  : > "${CURL_LOG}"
  GATE_RC=0
  GATE_OUT="$(STUB_CURL_LOG="${CURL_LOG}" PATH="${TMP}/bin:${PATH}" \
    bash "${dir}/scripts/skill-env-reachability-test.sh" "$@" 2>&1)" || GATE_RC=$?
}

expect_gate_rc() {
  local name="$1" want="$2"
  if [[ "$want" == "0" && "$GATE_RC" -ne 0 ]] || [[ "$want" != "0" && "$GATE_RC" -eq 0 ]]; then
    fail "$name" "unexpected exit ${GATE_RC}"
    echo "$GATE_OUT" | sed 's/^/    /'
    return 1
  fi
}

# Passing tree: harness_delivered var delivered by a host file and by env.sandbox.
PASS_TREE="${TMP}/pass-tree"
make_tree "${PASS_TREE}"
cat > "${PASS_TREE}/harness/host-file.yaml" <<'YAML'
host_files:
  - src: env/vertex.env
    dest: /sandbox/workspace/.env.d/vertex.env
skills:
  - skills/portable-reader
  - skills/vertex-reader
  - skills/legacy-reader
YAML
cat > "${PASS_TREE}/harness/env-sandbox.yaml" <<'YAML'
env:
  sandbox:
    GOOGLE_APPLICATION_CREDENTIALS: /tmp/creds.json
skills:
  - skills/vertex-reader
YAML

export STUB_RELEASE="${TMP}/release.json" STUB_SCHEMA="${FIXTURE_SCHEMA}"

run_gate "${PASS_TREE}"
if expect_gate_rc "gate passes with delivered vars" 0; then
  expect_contains "gate passes with delivered vars" "$GATE_OUT" \
    "PASS: portable-reader/host-file" \
    "PASS: vertex-reader/host-file" \
    "PASS: vertex-reader/env-sandbox" \
    "WARN: legacy-reader/host-file — FULLSEND_LEGACY_DIR is deprecated"
fi
expect_contains "release mode reports the selected tag" "$GATE_OUT" \
  "Sandbox env contract: fullsend-ai/fullsend refs/tags/v0.99.0 (runtime: portable)"
expect_contains "release mode fetches through the tag URL" "$(cat "${CURL_LOG}")" \
  "https://api.github.com/repos/fullsend-ai/fullsend/releases/latest" \
  "https://raw.githubusercontent.com/fullsend-ai/fullsend/refs/tags/v0.99.0/docs/normative/sandbox-env/v1/env-references.schema.json"

run_gate "${PASS_TREE}" --main
expect_gate_rc "main mode passes" 0 || true
expect_contains "main mode targets refs/heads/main" "$(cat "${CURL_LOG}")" \
  "https://raw.githubusercontent.com/fullsend-ai/fullsend/refs/heads/main/docs/normative/sandbox-env/v1/env-references.schema.json"
if grep -q "api.github.com" "${CURL_LOG}"; then
  fail "main mode skips release lookup" "release API was called"
else
  pass "main mode skips release lookup"
fi

run_gate "${PASS_TREE}" --bogus
expect_gate_rc "unknown argument fails" 1 && pass "unknown argument fails"

# Failing tree: one harness that delivers nothing.
FAIL_TREE="${TMP}/fail-tree"
make_tree "${FAIL_TREE}"
cat > "${FAIL_TREE}/harness/bare.yaml" <<'YAML'
skills:
  - skills/vertex-reader
  - skills/claude-reader
  - skills/unknown-reader
  - skills/hook-reader
YAML

run_gate "${FAIL_TREE}"
if expect_gate_rc "gate fails on unreachable vars" 1; then
  pass "gate fails on unreachable vars"
fi
expect_contains "harness-delivered var without delivery fails" "$GATE_OUT" \
  "FAIL: vertex-reader/bare — skill vertex-reader: GOOGLE_APPLICATION_CREDENTIALS not delivered by harness bare (schema category harness_delivered"
expect_contains "runtime-specific var fails under portable" "$GATE_OUT" \
  "FAIL: claude-reader/bare — skill claude-reader: CLAUDE_CONFIG_DIR not in env.sandbox of harness bare and unreachable under runtime portable (schema category runtime_claude)"
expect_contains "unknown var fails with category names" "$GATE_OUT" \
  "FAIL: unknown-reader/bare — skill unknown-reader: FIXTURE_UNKNOWN_VAR not in env.sandbox of harness bare and unreachable under runtime portable (in no schema category (${ALL_CATEGORIES}))"
expect_contains "conditional var excluded under portable fails" "$GATE_OUT" \
  "FAIL: hook-reader/bare — skill hook-reader: TIRITH_REQUIRED not in env.sandbox of harness bare and unreachable under runtime portable (schema category conditional)"

# Fail-closed: lookup, fetch, parse, and schema errors.
# expect_gate_error NAME MESSAGE — run the passing tree; expect failure.
expect_gate_error() {
  local name="$1" message="$2"
  run_gate "${PASS_TREE}"
  if expect_gate_rc "$name" 1; then
    expect_contains "$name" "$GATE_OUT" "$message"
  fi
  if grep -q "refs/heads/main" "${CURL_LOG}"; then
    fail "$name" "fell back to refs/heads/main"
  fi
}

STUB_RELEASE="" expect_gate_error "release lookup failure fails closed" \
  "ERROR: cannot look up the latest fullsend-ai/fullsend release"
if grep -q "raw.githubusercontent.com" "${CURL_LOG}"; then
  fail "release lookup failure fetches nothing" "schema fetched without a release"
else
  pass "release lookup failure fetches nothing"
fi

printf 'not json' > "${TMP}/release-bad.json"
STUB_RELEASE="${TMP}/release-bad.json" expect_gate_error "unparseable release fails closed" \
  "ERROR: cannot parse the latest fullsend-ai/fullsend release response"

printf '{"tag_name": "v1.0.0-rc.1"}' > "${TMP}/release-rc.json"
STUB_RELEASE="${TMP}/release-rc.json" expect_gate_error "pre-release tag fails closed" \
  "ERROR: latest fullsend-ai/fullsend release tag is not a stable version: v1.0.0-rc.1"

STUB_SCHEMA="" expect_gate_error "schema fetch failure fails closed" \
  "ERROR: cannot fetch the sandbox env contract from https://raw.githubusercontent.com/fullsend-ai/fullsend/refs/tags/v0.99.0/"

printf '{"$defs": ' > "${TMP}/schema-bad.json"
STUB_SCHEMA="${TMP}/schema-bad.json" expect_gate_error "malformed schema JSON fails closed" \
  "ERROR: cannot parse sandbox env contract schema"

printf '{"type": 12}' > "${TMP}/schema-invalid.json"
STUB_SCHEMA="${TMP}/schema-invalid.json" expect_gate_error "invalid schema fails closed" \
  "ERROR: not a valid Draft 2020-12 schema"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All skill env contract tests passed"
