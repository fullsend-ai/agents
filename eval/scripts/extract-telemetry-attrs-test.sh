#!/usr/bin/env bash
# Tests for extract-telemetry-attrs.py: the root "run" span's scalar
# attributes are extracted correctly across the shapes fullsend's telemetry
# can take, including a remote-parented root span (agents#2370 review).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTRACTOR="${SCRIPT_DIR}/extract-telemetry-attrs.py"
FAILURES=0
TESTS=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

check_json() {
  local name="$1" expected="$2" file="$3" actual
  TESTS=$((TESTS + 1))
  actual="$(python3 "$EXTRACTOR" "$file")"
  if python3 -c "import json,sys; sys.exit(0 if json.loads(sys.argv[1]) == json.loads(sys.argv[2]) else 1)" \
      "$actual" "$expected"; then
    echo "PASS: $name"
  else
    echo "FAIL: $name (expected '$expected', got '$actual')"
    FAILURES=$((FAILURES + 1))
  fi
}

# A root "run" span with a string-encoded intValue (OTLP JSON convention)
# plus a doubleValue, alongside an unrelated child "agent" span that must be
# ignored.
cat > "$TMP/complete.jsonl" <<'JSONL'
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"a","spanId":"1","name":"run","attributes":[{"key":"fullsend.num_turns","value":{"intValue":"8"}},{"key":"fullsend.cost_usd","value":{"doubleValue":0.54}}]},{"traceId":"a","spanId":"2","parentSpanId":"1","name":"agent","attributes":[{"key":"iteration","value":{"intValue":"1"}}]}]}]}]}
JSONL
check_json "root span attrs extracted, child span ignored" \
  '{"fullsend.num_turns": 8, "fullsend.cost_usd": 0.54}' "$TMP/complete.jsonl"

# A trace split across two JSONL lines (the exporter can write spans as
# they complete, not necessarily all on one line), with a numeric-encoded
# intValue instead of the OTLP-conventional string encoding.
cat > "$TMP/split.jsonl" <<'JSONL'
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"b","spanId":"1","name":"run","attributes":[{"key":"fullsend.num_turns","value":{"intValue":3}},{"key":"fullsend.cost_usd","value":{"doubleValue":0.02}}]}]}]}]}
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"b","spanId":"2","parentSpanId":"1","name":"agent","attributes":[]}]}]}]}
JSONL
check_json "trace split across lines merges, numeric intValue decodes" \
  '{"fullsend.num_turns": 3, "fullsend.cost_usd": 0.02}' "$TMP/split.jsonl"

# A root "run" span with a non-empty parentSpanId, as it has when the eval's
# environment propagates an inbound TRACEPARENT (internal/cli/run.go adopts
# it via the W3C propagator). Selection by name alone must still find it.
cat > "$TMP/remote-parent.jsonl" <<'JSONL'
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"c","spanId":"1","parentSpanId":"deadbeefdeadbeef","name":"run","attributes":[{"key":"fullsend.num_turns","value":{"intValue":"5"}}]}]}]}]}
JSONL
check_json "root span with a remote parent (inherited TRACEPARENT) is still selected" \
  '{"fullsend.num_turns": 5}' "$TMP/remote-parent.jsonl"

# No "run" span at all (e.g. a pre-ADR-0050 fullsend binary, or a file that
# only captured child spans) yields an empty object, not an error.
cat > "$TMP/no-run-span.jsonl" <<'JSONL'
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"d","spanId":"1","name":"sandbox_create","attributes":[]}]}]}]}
JSONL
check_json "no run span yields an empty object" '{}' "$TMP/no-run-span.jsonl"

# A truncated/corrupt line is skipped rather than failing the whole file.
cat > "$TMP/corrupt.jsonl" <<'JSONL'
not-json
{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"e","spanId":"1","name":"run","attributes":[{"key":"fullsend.num_turns","value":{"intValue":"1"}}]}]}]}]}
JSONL
check_json "a corrupt line is skipped, the rest of the file still parses" \
  '{"fullsend.num_turns": 1}' "$TMP/corrupt.jsonl"

# The file does not exist (e.g. an old fullsend binary that never wrote
# run-telemetry.jsonl at all): no traceback, just an empty object.
check_json "a missing file yields an empty object" '{}' "$TMP/does-not-exist.jsonl"

echo
if [[ ${FAILURES} -eq 0 ]]; then
  echo "All ${TESTS} tests passed"
  exit 0
else
  echo "${FAILURES} of ${TESTS} test(s) failed"
  exit 1
fi
