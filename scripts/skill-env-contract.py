#!/usr/bin/env python3
"""Check env var names against fullsend's sandbox env contract schema.

Validates a fetched env-references.schema.json (fullsend ADR 0146) as a
Draft 2020-12 schema, then validates {"runtime": RUNTIME, "variables":
[VAR]} for each VAR against it. The schema's own per-runtime rules decide
reachability; its categories are never flattened into one allowlist.

Usage:
    skill-env-contract.py <schema.json> <runtime> [VAR ...]

Prints one line per VAR: VAR<TAB>STATUS<TAB>DETAIL, where STATUS is
    reachable         — the runner makes VAR reachable under RUNTIME
    deprecated        — reachable, but listed in $defs/deprecated
    harness_delivered — reachable only when the harness delivers VAR
    unreachable       — not reachable under RUNTIME

Exit codes:
    0 — schema valid and every VAR classified
    2 — schema unreadable, not JSON, not a valid Draft 2020-12 schema,
        missing expected definitions, or RUNTIME not accepted
"""

import copy
import json
import re
import sys

from jsonschema import Draft202012Validator
from jsonschema.exceptions import SchemaError

# $defs entries that describe the instance shape rather than a category.
NON_CATEGORY_DEFS = ("env_name", "runtime")


def fail(message):
    print(f"ERROR: {message}", file=sys.stderr)
    sys.exit(2)


def main(argv):
    if len(argv) < 3:
        fail("usage: skill-env-contract.py <schema.json> <runtime> [VAR ...]")
    schema_file, runtime, variables = argv[1], argv[2], argv[3:]

    try:
        with open(schema_file, encoding="utf-8") as f:
            schema = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"cannot parse sandbox env contract schema {schema_file}: {e}")

    try:
        Draft202012Validator.check_schema(schema)
    except SchemaError as e:
        fail(f"not a valid Draft 2020-12 schema: {e.message}")

    defs = schema.get("$defs") if isinstance(schema, dict) else None
    if not isinstance(defs, dict) or "harness_delivered" not in defs:
        fail("schema has no $defs/harness_delivered definition")
    categories = [name for name in defs if name not in NON_CATEGORY_DEFS]
    for name in categories:
        # Names are echoed into gate output; refuse anything unexpected.
        if not re.fullmatch(r"[A-Za-z0-9_]+", name):
            fail(f"unexpected $defs name in schema: {name!r}")

    full = Draft202012Validator(schema)
    # The same schema with harness delivery removed: a name valid only
    # under `full` needs the harness to deliver it.
    runner_only_schema = copy.deepcopy(schema)
    runner_only_schema["$defs"]["harness_delivered"] = False
    runner_only = Draft202012Validator(runner_only_schema)

    if not full.is_valid({"runtime": runtime, "variables": []}):
        fail(f"runtime {runtime!r} is not accepted by the schema")

    def matches(name, var):
        return Draft202012Validator({"$defs": defs, "$ref": f"#/$defs/{name}"}).is_valid(var)

    for var in variables:
        instance = {"runtime": runtime, "variables": [var]}
        matched = [name for name in categories if matches(name, var)]
        where = (
            f"schema category {', '.join(matched)}"
            if matched
            else f"in no schema category ({', '.join(categories)})"
        )
        if runner_only.is_valid(instance):
            status = "deprecated" if "deprecated" in matched else "reachable"
        elif full.is_valid(instance):
            status = "harness_delivered"
        else:
            status = "unreachable"
        print(f"{var}\t{status}\t{where}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
