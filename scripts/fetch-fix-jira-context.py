#!/usr/bin/env python3
"""Read current Jira context on the runner; never put credentials in the output."""

import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys


spec = importlib.util.spec_from_file_location(
    "fix_result", Path(__file__).with_name("process-fix-result.py")
)
fix_result = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fix_result)


def read_origin(body):
    """Accept one live record in the managed footer, never an incidental link."""
    if not isinstance(body, str):
        raise ValueError("invalid proposal body")
    body = fix_result._normalize_newlines(body)
    records = fix_result._work_item_origins(body)
    if not records:
        return None
    _, footer = fix_result._managed_parts(body)
    if (len(records) != 1 or fix_result._work_item_origins(footer) != records
            or not fix_result.managed_sections_exposed(body, body)):
        raise ValueError("ambiguous or misplaced origin metadata")
    match = re.fullmatch(r'<!-- fullsend:work-item (\{.*\}) -->', records[0])
    if not match:
        raise ValueError("invalid origin metadata")
    origin = json.loads(match[1])
    if not isinstance(origin, dict) or set(origin) != {"source", "key", "url"}:
        raise ValueError("invalid origin metadata")
    if origin["source"] != "jira" or not isinstance(origin["key"], str):
        raise ValueError("invalid origin metadata")
    if not re.fullmatch(r"[A-Z][A-Z0-9]*-[1-9][0-9]*", origin["key"]):
        raise ValueError("invalid Jira key")
    if not isinstance(origin["url"], str) or not re.fullmatch(
        r"https://[a-zA-Z0-9-]+\.atlassian\.net/browse/" + re.escape(origin["key"]), origin["url"]
    ):
        raise ValueError("invalid Jira URL")
    return origin


def run_json(args, **kwargs):
    return json.loads(subprocess.run(
        args, check=True, capture_output=True, text=True, timeout=90, **kwargs
    ).stdout)


def configured_jira(directory):
    # Match fullsend's whole-object tracker merge: an overlay tracker
    # replaces the base tracker; null inherits it.
    for name in ("config.yaml", "config.base.yaml"):
        path = Path(directory) / name
        if path.is_file():
            tracker = run_json(["yq", "-o=json", ".tracker", str(path)])
            if tracker is not None:
                return tracker.get("jira", {})
    return {}


def fetch_context(proposal):
    result = {"status": "no_origin"}
    try:
        origin = read_origin(proposal["body"])
    except (ValueError, TypeError, KeyError):
        return {"status": "invalid_origin"}
    if origin is None:
        return result
    result = {"status": "unavailable", "origin": origin,
              "proposal_created_at": proposal.get("created_at")}
    directory = os.environ.get("FULLSEND_DIR", "")
    if not directory:
        return result
    try:
        # Never route to a tenant taken from PR prose. The installed CLI
        # reads its connection settings from the trusted runner config.
        jira = configured_jira(directory)
        if jira.get("base_url", "").rstrip("/") != origin["url"].split("/browse/")[0]:
            return {**result, "status": "tenant_mismatch"}
        project, number = origin["key"].rsplit("-", 1)
        if jira.get("project") != project:
            return {**result, "status": "project_mismatch"}
        field = os.environ.get("FIX_JIRA_ACCEPTANCE_CRITERIA_FIELD", "")
        field_valid = bool(re.fullmatch(r"customfield_[0-9]+", field))
        args = [
            "fullsend", "issues", "get", "--tracker", "jira",
            "--fullsend-dir", directory, "--project", project, "--number", number,
        ]
        if field_valid:
            args.extend(["--fields", field])
        issue = run_json(args)
        if issue.get("url") != origin["url"] or str(issue.get("number")) != number:
            return {**result, "status": "identity_mismatch"}
        if not isinstance(issue.get("body"), str) or not isinstance(issue.get("comments"), list):
            return result
        criteria = {"status": "not_configured" if not field else "invalid_field"}
        if field_valid:
            fields = issue.get("custom_fields")
            value = fields.get(field) if isinstance(fields, dict) else None
            criteria = {"status": "available" if value is not None else "unavailable",
                        "field": field}
            if value is not None:
                criteria["value"] = value
        # Stage only the fields the fix procedure consumes, rather than an
        # arbitrary CLI response. This is not a content-injection filter.
        issue = {key: issue.get(key) for key in ("number", "url", "title", "body", "comments")}
        return {**result, "status": "available", "issue": issue,
                "acceptance_criteria": criteria,
                "history_status": "not_available"}
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, AttributeError):
        # Do not expose CLI stderr: it may contain authentication details.
        return result


def main():
    try:
        result = fetch_context(json.load(sys.stdin))
    except (ValueError, TypeError, KeyError):
        result = {"status": "proposal_unavailable"}
    print(json.dumps(result))


if __name__ == "__main__":
    main()
