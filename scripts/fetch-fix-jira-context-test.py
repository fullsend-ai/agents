#!/usr/bin/env python3
"""Exercise origin validation and the runner's read-only Jira command."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "jira_context", Path(__file__).with_name("fetch-fix-jira-context.py")
)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
ORIGIN = {"source": "jira", "key": "TEST-42", "url": "https://test.atlassian.net/browse/TEST-42"}
RECORD = "<!-- fullsend:work-item " + json.dumps(ORIGIN) + " -->"
BODY = "Description\n\n### Post-script verification\n" + RECORD
ISSUE = {"number": 42, "url": ORIGIN["url"], "body": "Updated requirement", "comments": [{"body": "New requirement"}]}


class ContextTests(unittest.TestCase):
    def test_single_origin(self):
        self.assertEqual(context.read_origin(BODY), ORIGIN)

    def test_incidental_links_and_code_examples_do_not_establish_origin(self):
        for body in (ORIGIN["url"], "```html\n" + BODY + "\n```", "`" + RECORD + "`"):
            with self.subTest(body=body), patch.object(context, "run_json") as run:
                self.assertEqual(context.fetch_context({"body": body})["status"], "no_origin")
                run.assert_not_called()

    def test_reject_ambiguous_misplaced_and_malformed_origins(self):
        bodies = [None, 42, RECORD, RECORD + "\n" + BODY, BODY + "\n" + RECORD,
                  BODY.replace('"source": "jira"', '"source": "github"'),
                  BODY.replace("TEST-42", "TEST-43", 1),
                  BODY.replace("https://test.atlassian.net", "https://evil.example"),
                  BODY.replace(" -->", ""),
                  BODY.replace('"TEST-42"', 'null')]
        for body in bodies:
            with self.subTest(body=body), patch.object(context, "run_json") as run:
                self.assertEqual(context.fetch_context({"body": body})["status"], "invalid_origin")
                run.assert_not_called()

    @patch.dict(os.environ, {"FULLSEND_DIR": "/trusted/.fullsend"})
    def test_fetches_each_run_with_only_read_command(self):
        with patch.object(context, "configured_jira", return_value={"base_url": "https://test.atlassian.net", "project": "TEST"}), \
                patch.object(context, "run_json", side_effect=[ISSUE, {**ISSUE, "body": "Latest requirement"}]) as run:
            for expected_body in ("Updated requirement", "Latest requirement"):
                result = context.fetch_context({"body": BODY, "created_at": "2026-11-01T00:00:00Z"})
                self.assertEqual(result["status"], "available")
                self.assertEqual(result["issue"]["body"], expected_body)
                self.assertEqual(result["history_status"], "not_available")
            self.assertEqual(run.call_count, 2)
            self.assertEqual(run.call_args.args[0], [
                "fullsend", "issues", "get", "--tracker", "jira", "--fullsend-dir",
                "/trusted/.fullsend", "--project", "TEST", "--number", "42"])

    @patch.dict(os.environ, {"FULLSEND_DIR": "/trusted/.fullsend"})
    def test_mismatched_tenant_never_fetches(self):
        with patch.object(context, "configured_jira", return_value={"base_url": "https://other.atlassian.net", "project": "TEST"}), \
                patch.object(context, "run_json") as run:
            self.assertEqual(context.fetch_context({"body": BODY})["status"], "tenant_mismatch")
            run.assert_not_called()

    @patch.dict(os.environ, {"FULLSEND_DIR": "/trusted/.fullsend"})
    def test_missing_tools_failed_auth_and_malformed_responses_are_nonfatal(self):
        with patch.object(context, "configured_jira", return_value={"base_url": "https://test.atlassian.net", "project": "TEST"}):
            for error in (FileNotFoundError(), subprocess.TimeoutExpired("fullsend", 90),
                          subprocess.CalledProcessError(1, "fullsend", stderr="secret"), ValueError()):
                with self.subTest(error=error), patch.object(context, "run_json", side_effect=error):
                    result = context.fetch_context({"body": BODY})
                    self.assertEqual(result["status"], "unavailable")
                    self.assertNotIn("secret", json.dumps(result))
            for issue in ({**ISSUE, "url": "https://other.atlassian.net/browse/TEST-42"},
                          {**ISSUE, "number": 43}):
                with patch.object(context, "run_json", return_value=issue):
                    self.assertEqual(context.fetch_context({"body": BODY})["status"], "identity_mismatch")
            with patch.object(context, "run_json", return_value={**ISSUE, "comments": None}):
                self.assertEqual(context.fetch_context({"body": BODY})["status"], "unavailable")

    @patch.dict(os.environ, {}, clear=True)
    def test_no_config_does_not_fetch(self):
        with patch.object(context, "run_json") as run:
            self.assertEqual(context.fetch_context({"body": BODY})["status"], "unavailable")
            run.assert_not_called()

    @patch.dict(os.environ, {"FULLSEND_DIR": "/trusted/.fullsend"})
    def test_project_must_match_trusted_configuration(self):
        for project in (None, "OTHER"):
            with patch.object(context, "configured_jira", return_value={
                    "base_url": "https://test.atlassian.net", "project": project}), \
                    patch.object(context, "run_json") as run:
                self.assertEqual(context.fetch_context({"body": BODY})["status"], "project_mismatch")
                run.assert_not_called()

    @patch.dict(os.environ, {"FULLSEND_DIR": "/trusted/.fullsend"})
    def test_acceptance_criteria_refetched_and_preserves_rich_text(self):
        rich = {"type": "doc", "content": [{"type": "text", "text": "Updated criteria"}]}
        with patch.object(context, "configured_jira", return_value={
                "base_url": "https://test.atlassian.net", "project": "TEST"}):
            for field, value, status in (("", None, "not_configured"),
                                         ("--help", None, "invalid_field"),
                                         ("customfield_10718", None, "unavailable"),
                                         ("customfield_10718", "", "available"),
                                         ("customfield_10718", "First criteria", "available"),
                                         ("customfield_10718", rich, "available")):
                with self.subTest(value=value), patch.dict(os.environ, {
                        "FIX_JIRA_ACCEPTANCE_CRITERIA_FIELD": field}), \
                        patch.object(context, "run_json", return_value={
                            **ISSUE, "custom_fields": {field: value}, "unexpected": "omit"}) as run:
                    result = context.fetch_context({"body": BODY})
                    self.assertEqual(result["status"], "available")
                    self.assertEqual(result["acceptance_criteria"]["status"], status)
                    self.assertEqual(result["issue"]["body"], ISSUE["body"])
                    self.assertNotIn("unexpected", result["issue"])
                    if status == "available":
                        self.assertEqual(result["acceptance_criteria"]["value"], value)
                    args = run.call_args.args[0]
                    self.assertEqual("--fields" in args, field.startswith("customfield_"))
                    if "--fields" in args:
                        self.assertEqual(args[-2:], ["--fields", field])

    def test_tracker_overlay_replaces_whole_base(self):
        with tempfile.TemporaryDirectory() as directory:
            for name in ("config.yaml", "config.base.yaml"):
                (Path(directory) / name).touch()
            for trackers, expected in (([None, {"jira": {"base_url": "https://test.atlassian.net/", "project": "TEST"}}],
                                        {"base_url": "https://test.atlassian.net/", "project": "TEST"}),
                                       ([{"github": {}}], {})):
                with patch.object(context, "run_json", side_effect=trackers):
                    self.assertEqual(context.configured_jira(directory), expected)


if __name__ == "__main__":
    unittest.main()
