#!/usr/bin/env python3
"""extract-telemetry-attrs.py <run-telemetry.jsonl>

Prints a flat JSON object of the scalar attributes on fullsend's root "run"
span to stdout, or {} if the file is absent/unreadable or no "run" span is
found (e.g. a pre-ADR-0050 fullsend binary that never wrote the file).

This is the single parser all eval judges read from (agents#2370 review),
so a fix to span selection or value decoding only needs to happen once.

Root-span selection is by span name ("run") alone, not by an empty
parentSpanId: fullsend adopts an inbound TRACEPARENT via the W3C propagator
(internal/cli/run.go, ADR 0050 Level 1), so the root span of fullsend's own
trace can still carry a non-empty parentSpanId pointing at a remote parent
when the eval's environment propagates trace context. There is exactly one
"run" span per file under normal single-invocation usage (fullsend writes a
fresh telemetry file per sandbox run directory).
"""
import json
import sys


def decode_value(val):
    """Decode one OTLP attribute value. OTLP JSON technically always
    string-encodes int64 (intValue), but decode both encodings defensively,
    matching fullsend's own internal/evalmeasure/parse.go decodeAny."""
    if "intValue" in val:
        try:
            return int(val["intValue"])
        except (TypeError, ValueError):
            return None
    if "doubleValue" in val:
        try:
            return float(val["doubleValue"])
        except (TypeError, ValueError):
            return None
    if "stringValue" in val:
        return val["stringValue"]
    if "boolValue" in val:
        return bool(val["boolValue"])
    return None


def root_span_attrs(raw):
    """Scan OTLP JSON Traces lines (resourceSpans[].scopeSpans[].spans[]),
    merging across lines since a trace can be split across multiple JSONL
    records, and return the attribute dict of the span named "run"."""
    attrs = {}
    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            doc = json.loads(line)
        except json.JSONDecodeError:
            continue
        for rs in doc.get("resourceSpans", []):
            for ss in rs.get("scopeSpans", []):
                for span in ss.get("spans", []):
                    if span.get("name") != "run":
                        continue
                    for kv in span.get("attributes", []):
                        key = kv.get("key")
                        if not key:
                            continue
                        decoded = decode_value(kv.get("value", {}))
                        if decoded is not None:
                            attrs[key] = decoded
    return attrs


def main():
    if len(sys.argv) != 2:
        print("usage: extract-telemetry-attrs.py <run-telemetry.jsonl>", file=sys.stderr)
        return 2
    try:
        with open(sys.argv[1], encoding="utf-8") as f:
            raw = f.read()
    except OSError:
        raw = ""
    print(json.dumps(root_span_attrs(raw)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
