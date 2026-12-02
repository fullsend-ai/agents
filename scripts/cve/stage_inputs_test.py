#!/usr/bin/env python3
"""Tests for scripts/cve/stage_inputs.py. No network: every advisory comes from a file.

Run from the repo root:
    python3 scripts/cve/stage_inputs_test.py
"""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("stage_inputs", HERE / "stage_inputs.py")
stage_inputs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage_inputs)

CVE = "CVE-2099-12345"
GHSA = "GHSA-2345-6789-cfgh"


def advisory(vulnerabilities, cve=CVE, withdrawn=None, description="Widget reads past a buffer in `parseHeader`."):
    return {"ghsa_id": GHSA, "cve_id": cve, "summary": "widget: buffer over-read", "description": description,
            "severity": "high", "withdrawn_at": withdrawn,
            "vulnerabilities": [{"package": {"ecosystem": eco, "name": name}, "vulnerable_version_range": rng,
                                 "first_patched_version": fixed} for eco, name, rng, fixed in vulnerabilities]}


WIDGET = [("npm", "widget", ">= 1.0.0, < 1.2.9", "1.2.9")]


class Repo:
    """A throwaway git checkout with a github.com origin."""

    def __init__(self, files, origin="https://github.com/example-org/example-service.git"):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "example-service"
        self.root.mkdir()
        for name, content in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content if isinstance(content, str) else json.dumps(content))
        git = ["git", "-C", str(self.root), "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
               "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
        if origin:
            subprocess.run([*git, "remote", "add", "origin", origin], check=True)
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "fixture"], check=True)
        self.out = Path(self.tmp.name) / "out"

    def run(self, adv, cve=CVE, repository="example-org/example-service"):
        advisory_file = Path(self.tmp.name) / "advisory.json"
        advisory_file.write_text(json.dumps(adv))
        code = stage_inputs.main(["--cve", cve, "--repo", str(self.root), "--repository", repository,
                                  "--branch", "main", "--sandbox-repo-root", "/sandbox/workspace/example-service",
                                  "--out", str(self.out), "--advisory-file", str(advisory_file)])
        checks = json.loads((self.out / "checks.json").read_text()) if (self.out / "checks.json").exists() else None
        return code, checks

    def close(self):
        self.tmp.cleanup()


def lock_v3(packages):
    return {"name": "example-service", "lockfileVersion": 3, "requires": True,
            "packages": {"": {"name": "example-service"}, **packages}}


class VersionTests(unittest.TestCase):
    def test_orders_versions_as_semver_does(self):
        order = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11",
                 "1.0.0-rc.1", "1.0.0", "1.0.1", "1.2.0", "1.10.0", "2.0.0"]
        keys = [stage_inputs.parse_version(v) for v in order]
        self.assertNotIn(None, keys)
        self.assertEqual(keys, sorted(keys))

    def test_build_metadata_does_not_change_the_order(self):
        self.assertEqual(stage_inputs.parse_version("1.2.3+build.5"), stage_inputs.parse_version("1.2.3"))

    def test_refuses_what_is_not_a_plain_version(self):
        for text in ["", "1.2", "latest", "^1.2.3", "git+https://example.invalid/x.git", "1.2.3.4", "01.2.3", None]:
            self.assertIsNone(stage_inputs.parse_version(text), text)

    def test_ranges(self):
        inside = lambda version, rng: stage_inputs.in_range(stage_inputs.parse_version(version),
                                                            stage_inputs.parse_range(rng))
        self.assertTrue(inside("7.29.0", ">= 7.0.0, < 7.30.1"))
        self.assertFalse(inside("7.30.1", ">= 7.0.0, < 7.30.1"))
        self.assertFalse(inside("6.9.9", ">= 7.0.0, < 7.30.1"))
        self.assertTrue(inside("1.4.0", "<= 1.4.0"))
        self.assertFalse(inside("1.4.1", "<= 1.4.0"))
        self.assertTrue(inside("2.0.0", "= 2.0.0"))
        self.assertTrue(inside("3.0.0-rc.1", "< 3.0.0"))

    def test_an_unknown_range_form_is_not_read(self):
        for text in ["", "^1.2.3", ">= 1.0.0 < 2.0.0", "1.x", ">= one", None]:
            self.assertIsNone(stage_inputs.parse_range(text), text)


class OutcomeTests(unittest.TestCase):
    def check(self, files, adv, expect, **kwargs):
        repo = Repo(files, **{k: v for k, v in kwargs.items() if k == "origin"})
        try:
            code, checks = repo.run(adv)
            self.assertEqual(code, 0)
            self.assertEqual(checks["outcome"], expect, checks["reason"])
            return repo, checks
        except Exception:
            repo.close()
            raise

    def test_a_locked_version_inside_the_range_is_staged(self):
        repo, checks = self.check(
            {"package.json": {"name": "example-service"},
             "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.3", "dev": True}}),
             "src/app.js": "const widget = require('widget');\n", "src/other.js": "module.exports = 1;\n"},
            advisory(WIDGET), "in_range")
        try:
            staged = checks["staged"]
            self.assertEqual((staged["lockfile"], staged["package"], staged["version"]),
                             ("package-lock.json", "widget", "1.2.3"))
            self.assertEqual(staged["source_paths"], ["src/app.js"])
            operator = json.loads((repo.out / "operator.json").read_text())
            self.assertEqual(operator["repoRoot"], "/sandbox/workspace/example-service")
            self.assertEqual(operator["caseDir"], "/sandbox/workspace/output/cve-case")
            self.assertEqual(operator["repository"], "example-org/example-service")
            self.assertEqual(operator["sourcePaths"], ["src/app.js"])
            alert = json.loads((repo.out / "inputs" / "alert.json").read_text())
            self.assertEqual(alert["security_advisory"]["cve_id"], CVE)
            self.assertEqual(alert["security_vulnerability"]["vulnerable_version_range"], ">= 1.0.0, < 1.2.9")
            self.assertEqual(alert["dependency"]["manifest_path"], "package-lock.json")
            profile = json.loads((repo.out / "inputs" / "profile.json").read_text())
            self.assertEqual(profile["target"], {"repository": "example-org/example-service", "branch": "main"})
            self.assertEqual(profile["scope"]["inputs"], ["package.json", "package-lock.json"])
            payload = json.loads((repo.out / "payload.json").read_text())
            self.assertEqual(sorted(payload["files"]), ["alert.json", "external/advisory.json", "profile.json"])
            self.assertIn("**yes**", (repo.out / "checks.md").read_text())
        finally:
            repo.close()

    def test_every_locked_version_outside_the_range(self):
        repo, checks = self.check(
            {"package.json": {}, "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.9"}})},
            advisory(WIDGET), "outside_range")
        try:
            self.assertIsNone(checks["staged"])
            self.assertFalse((repo.out / "operator.json").exists())
        finally:
            repo.close()

    def test_a_package_no_lockfile_names(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3({"node_modules/other": {"version": "1.2.3"}})},
                             advisory(WIDGET), "not_present")
        repo.close()

    def test_a_nested_copy_is_found(self):
        repo, checks = self.check(
            {"package.json": {}, "package-lock.json": lock_v3({
                "node_modules/widget": {"version": "1.2.9"},
                "node_modules/parent/node_modules/widget": {"version": "1.1.0"}})},
            advisory(WIDGET), "in_range")
        try:
            self.assertEqual(checks["staged"]["version"], "1.1.0")
        finally:
            repo.close()

    def test_a_scoped_package_and_an_alias(self):
        adv = advisory([("npm", "@scope/widget", "< 2.0.0", "2.0.0")])
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/@scope/widget": {"version": "1.0.0"}})}, adv, "in_range")
        repo.close()
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/nickname": {"name": "@scope/widget", "version": "1.0.0"}})}, adv, "in_range")
        repo.close()

    def test_a_second_lockfile_is_read_too(self):
        repo, checks = self.check(
            {"package.json": {}, "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.9"}}),
             "tools/x/package.json": {}, "tools/x/package-lock.json": lock_v3({"node_modules/widget": {"version": "1.0.0"}})},
            advisory(WIDGET), "in_range")
        try:
            self.assertEqual(checks["staged"]["lockfile"], "tools/x/package-lock.json")
            self.assertEqual(checks["staged"]["root"], "tools/x")
        finally:
            repo.close()

    def test_a_version_one_lockfile(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": {
            "lockfileVersion": 1, "dependencies": {"parent": {"version": "1.0.0", "dependencies": {
                "widget": {"version": "1.2.0"}}}}}}, advisory(WIDGET), "in_range")
        repo.close()

    def test_a_version_that_is_not_plain_is_never_read_as_safe(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/widget": {"version": "git+https://example.invalid/widget.git#abc"}})},
            advisory(WIDGET), "undetermined")
        repo.close()

    def test_a_range_this_program_cannot_read_is_never_read_as_safe(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/widget": {"version": "1.2.3"}})},
            advisory([("npm", "widget", "^1.0.0", "1.2.9")]), "undetermined")
        repo.close()

    def test_a_broken_lockfile_is_never_read_as_safe(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": "{not json"}, advisory(WIDGET), "undetermined")
        repo.close()

    def test_a_yarn_lockfile_that_names_the_package_is_left_open(self):
        repo, checks = self.check({"package.json": {}, "yarn.lock": 'widget@^1.0.0:\n  version "1.2.3"\n'},
                                  advisory(WIDGET), "undetermined")
        try:
            self.assertIn("yarn", checks["lockfiles"][0]["note"])
        finally:
            repo.close()

    def test_a_yarn_lockfile_that_never_names_the_package(self):
        repo, _ = self.check({"package.json": {}, "yarn.lock": 'other@^1.0.0:\n  version "1.2.3"\n'},
                             advisory(WIDGET), "not_present")
        repo.close()

    def test_a_manifest_without_a_lockfile_is_left_open(self):
        repo, _ = self.check({"package.json": {"dependencies": {"widget": "^1.0.0"}}}, advisory(WIDGET), "undetermined")
        repo.close()

    def test_a_repository_with_no_javascript(self):
        repo, _ = self.check({"main.go": "package main\n"}, advisory(WIDGET), "not_present")
        repo.close()

    def test_an_advisory_about_another_ecosystem(self):
        repo, _ = self.check({"go.mod": "module example\n"}, advisory([("go", "example.com/widget", "< 1.2.9", "1.2.9")]),
                             "unsupported")
        repo.close()

    def test_an_advisory_for_another_cve_is_not_used(self):
        repo, checks = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/widget": {"version": "1.2.3"}})}, advisory(WIDGET, cve="CVE-2099-99999"), "unsupported")
        try:
            self.assertIsNone(checks["ghsa"])
        finally:
            repo.close()

    def test_a_withdrawn_advisory_is_not_used(self):
        repo, _ = self.check({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/widget": {"version": "1.2.3"}})}, advisory(WIDGET, withdrawn="2099-01-01T00:00:00Z"),
            "unsupported")
        repo.close()

    def test_a_checkout_hosted_elsewhere_is_not_staged(self):
        repo, checks = self.check(
            {"package.json": {}, "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.3"}})},
            advisory(WIDGET), "in_range", origin="https://gitlab.example.com/group/example-service.git")
        try:
            self.assertIsNone(checks["staged"])
            self.assertIn("hosted on GitHub", checks["reason"])
        finally:
            repo.close()

    def test_a_checkout_of_another_repository_is_refused(self):
        repo = Repo({"package.json": {}, "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.3"}})})
        try:
            code, _ = repo.run(advisory(WIDGET), repository="example-org/another-service")
            self.assertEqual(code, 3)
        finally:
            repo.close()


class SafetyTests(unittest.TestCase):
    def test_hostile_text_cannot_become_markup_in_the_comment(self):
        repo = Repo({"package.json": {}, "package-lock.json": lock_v3(
            {"node_modules/widget": {"version": "1.2.3"},
             "node_modules/x/node_modules/widget": {"version": "1.0.0](https://evil.example) @everyone <img>"}})})
        try:
            code, _ = repo.run(advisory(WIDGET))
            self.assertEqual(code, 0)
            text = (repo.out / "checks.md").read_text()
            for bad in ["evil.example", "@everyone", "<img>", "]("]:
                self.assertNotIn(bad, text.replace(f"]({'https://github.com/advisories/' + GHSA})", ""))
            self.assertIn("not a plain version", text)
        finally:
            repo.close()

    def test_sensitive_and_vendored_files_are_never_offered_as_sources(self):
        repo = Repo({"package.json": {}, "package-lock.json": lock_v3({"node_modules/widget": {"version": "1.2.3"}}),
                     "src/app.js": "import w from 'widget'\n", ".env.js": "require('widget')\n",
                     "node_modules/widget/index.js": "require('widget')\n",
                     "credentials/load.js": "require('widget')\n"})
        try:
            _, checks = repo.run(advisory(WIDGET))
            self.assertEqual(checks["staged"]["source_paths"], ["src/app.js"])
        finally:
            repo.close()

    def test_arguments_are_checked(self):
        repo = Repo({"package.json": {}})
        try:
            base = ["--repo", str(repo.root), "--repository", "example-org/example-service", "--branch", "main",
                    "--sandbox-repo-root", "/sandbox/workspace/example-service", "--advisory-file", "/dev/null"]
            self.assertEqual(stage_inputs.main(["--cve", "CVE-1; rm -rf /", "--out", str(repo.out), *base]), 3)
            self.assertEqual(stage_inputs.main(["--cve", CVE, "--out", str(repo.root / "inside"), *base]), 3)
            bad_root = [a if a != "/sandbox/workspace/example-service" else "/etc" for a in base]
            self.assertEqual(stage_inputs.main(["--cve", CVE, "--out", str(repo.out), *bad_root]), 3)
        finally:
            repo.close()


if __name__ == "__main__":
    unittest.main(verbosity=1)
