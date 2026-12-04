import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from scribe import cli
from scribe.archive import render_document
from scribe.cleaner import scrub_text
from scribe.config import ScribeConfig
from scribe.parser import get_target_path

FIXTURES = Path(__file__).parent / "fixtures"
NOW = "2026-03-12T12:00:00Z"


def load_fixture():
    return json.loads((FIXTURES / "synthetic_meeting.json").read_text(encoding="utf-8"))


class FakeDrive:
    """Stands in for DriveClient: serves the synthetic fixture."""

    def __init__(self):
        self.fx = load_fixture()

    def search_docs(self, query="", lookback_hours=24):
        return [self.fx["doc"]]

    def fetch_doc_data(self, file_id):
        return self.fx["doc_data"]

    def fetch_comments(self, file_id):
        return self.fx["comments"]


class TestParser(unittest.TestCase):
    def test_recurring_meeting_with_transcript(self):
        doc = {
            "name": "Team meeting  - 2026/10/01 14:52 UTC - Notes by Gemini",
            "id": "abcdefgh12345678",
            "modifiedTime": "2026-10-01T12:00:00Z",
        }
        section, title, rel_path, trans_rel, _ = get_target_path(doc)
        self.assertEqual(section, "meetings")
        self.assertEqual(title, "Team meeting")
        self.assertEqual(rel_path, "meetings/team-meeting/2026-10-01_1452_abcdefgh.md")
        self.assertEqual(trans_rel, "meetings/team-meeting/2026-10-01_1452_abcdefgh_transcript.md")


class TestCleaner(unittest.TestCase):
    def test_configurable_names(self):
        raw = "Discussion:\n- Pat Example: Implement the feature\n[Sam Sample] approved it."
        preserved = scrub_text(raw, is_meeting=True, config=ScribeConfig(scrub_names=False))
        self.assertIn("Pat Example", preserved)
        self.assertIn("[Sam Sample]", preserved)
        scrubbed = scrub_text(raw, is_meeting=True, config=ScribeConfig(scrub_names=True))
        self.assertNotIn("Pat Example", scrubbed)
        self.assertIn("[attendee]", scrubbed)

    def test_configurable_emails(self):
        raw = "Contact alice@example.com or team@example.org"
        cfg = ScribeConfig(scrub_emails=True, email_allowlist=["alice@example.com"])
        cleaned = scrub_text(raw, is_meeting=False, config=cfg)
        self.assertIn("alice@example.com", cleaned)
        self.assertNotIn("team@example.org", cleaned)
        self.assertIn("[REDACTED_EMAIL]", cleaned)

    def test_email_allowlist_defaults_to_empty(self):
        self.assertEqual(ScribeConfig().email_allowlist, [])
        self.assertEqual(ScribeConfig.from_env({}).email_allowlist, [])

    def test_secrets_always_scrubbed(self):
        raw = "Leaked key: ghp_" + "a1" * 18
        self.assertIn("[REDACTED_TOKEN]", scrub_text(raw))

    def test_secrets_not_disableable(self):
        raw = "Leaked key: ghp_" + "a1" * 18
        # No config field and no environment switch exists for secret scrubbing.
        self.assertFalse(hasattr(ScribeConfig(), "scrub_secrets"))
        with self.assertRaises(TypeError):
            ScribeConfig(scrub_secrets=False)
        cfg = ScribeConfig.from_env({"SCRIBE_SCRUB_SECRETS": "false"})
        self.assertIn("[REDACTED_TOKEN]", scrub_text(raw, config=cfg))


class TestReferenceDocument(unittest.TestCase):
    def test_synthetic_document_matches_expected_markdown(self):
        fx = load_fixture()
        section, title, _, _, _ = get_target_path(fx["doc"])
        notes, transcript = render_document(
            fx["doc"], fx["doc_data"], fx["comments"], section, title, NOW, ScribeConfig()
        )
        self.assertEqual(notes, (FIXTURES / "synthetic_meeting.expected.md").read_text(encoding="utf-8"))
        self.assertEqual(
            transcript, (FIXTURES / "synthetic_meeting.expected_transcript.md").read_text(encoding="utf-8")
        )


class TestConfig(unittest.TestCase):
    def test_from_env_reads_destination_and_identity(self):
        cfg = ScribeConfig.from_env({
            "SCRIBE_OUTPUT_ROOT": "/tmp/out",
            "SCRIBE_FORGE_HOST": "git.example.com",
            "SCRIBE_FORGE_PROJECT": "team/archive",
            "SCRIBE_DEFAULT_BRANCH": "trunk",
            "SCRIBE_FORGE_TOKEN": "tok",
            "SCRIBE_BOT_NAME": "Bot",
            "SCRIBE_BOT_EMAIL": "bot@example.com",
            "SCRIBE_GCP_SA_KEY_JSON": "{}",
        })
        self.assertEqual(cfg.output_root, Path("/tmp/out"))
        self.assertEqual((cfg.forge_host, cfg.forge_project, cfg.default_branch), ("git.example.com", "team/archive", "trunk"))
        self.assertEqual((cfg.bot_name, cfg.bot_email), ("Bot", "bot@example.com"))
        self.assertEqual(cfg.validate(), [])

    def test_ci_variables_are_not_used(self):
        cfg = ScribeConfig.from_env({
            "CI_SERVER_HOST": "ci.example.com",
            "CI_PROJECT_PATH": "g/p",
            "CI_DEFAULT_BRANCH": "dev",
            "GITLAB_TOKEN": "tok",
        })
        self.assertFalse(cfg.publishes)
        self.assertEqual(cfg.forge_token, "")
        self.assertEqual(cfg.default_branch, "main")

    def test_no_built_in_identity(self):
        cfg = ScribeConfig.from_env({})
        self.assertEqual((cfg.bot_name, cfg.bot_email, cfg.forge_host, cfg.forge_project), ("", "", "", ""))
        self.assertIsNone(cfg.output_root)

    def test_publishing_requires_complete_destination(self):
        cfg = ScribeConfig(output_root=Path("/tmp/x"), key="{}", forge_host="git.example.com")
        problems = " ".join(cfg.validate())
        for needed in ("forge project", "forge token", "bot name", "bot email"):
            self.assertIn(needed, problems)

    def test_output_root_required(self):
        self.assertTrue(any("output root" in p for p in ScribeConfig(key="{}").validate()))


class TestRun(unittest.TestCase):
    def make_config(self, root, **kw):
        return ScribeConfig(output_root=Path(root), key="{}", **kw)

    def test_archive_only_writes_to_configured_root_without_git(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch("subprocess.run") as run_mock:
            self.assertEqual(cli.run(self.make_config(tmp), drive=FakeDrive()), 0)
            run_mock.assert_not_called()
            written = sorted(p.relative_to(tmp).as_posix() for p in Path(tmp).rglob("*.md"))
            self.assertEqual(written, [
                "meetings/platform-sync/2026-03-12_1030_docIDsyn.md",
                "meetings/platform-sync/2026-03-12_1030_docIDsyn_transcript.md",
            ])

    def test_second_run_skips_up_to_date_document(self):
        with tempfile.TemporaryDirectory() as tmp:
            cli.run(self.make_config(tmp), drive=FakeDrive())
            note = next(Path(tmp).rglob("2026-03-12_1030_docIDsyn.md"))
            note.write_text(note.read_text() + "\nlocal edit\n")
            cli.run(self.make_config(tmp), drive=FakeDrive())
            self.assertIn("local edit", note.read_text())

    def test_dry_run_writes_nothing_and_runs_no_git(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("subprocess.run") as run_mock, \
                mock.patch("scribe.cli.GitLabClient") as forge_mock:
            cfg = self.make_config(
                tmp, forge_host="git.example.com", forge_project="team/archive",
                forge_token="tok", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, dry_run=True, drive=FakeDrive()), 0)
            run_mock.assert_not_called()
            forge_mock.assert_not_called()
            self.assertEqual(list(Path(tmp).rglob("*")), [])

    def test_publish_uses_configured_destination_and_identity(self):
        calls = []

        def fake_git(cmd, cwd, check=True, secret=""):
            calls.append((cmd, cwd))
            # "git diff --staged --quiet" -> non-zero means changes are staged
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, "", "")

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls:
            forge = forge_cls.return_value
            forge.mr_exists.return_value = False
            forge.create_mr.return_value = {"web_url": "https://git.example.com/mr/1", "iid": 1}
            cfg = self.make_config(
                tmp, forge_host="git.example.com", forge_project="team/archive",
                default_branch="trunk", forge_token="tok", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, drive=FakeDrive()), 0)

        forge_cls.assert_called_once_with(host="git.example.com", project_path="team/archive", token="tok")
        self.assertEqual(forge.create_mr.call_args.kwargs["target_branch"], "trunk")
        commands = [c for c, _ in calls]
        self.assertTrue(all(cwd == Path(tmp) for _, cwd in calls))
        self.assertIn(["git", "-c", "user.name=Bot", "-c", "user.email=bot@example.com",
                       "fetch", "https://oauth2:tok@git.example.com/team/archive.git", "trunk"], commands)
        self.assertFalse(any("config" in c[1:3] for c in commands), "git config must not be modified")

    def test_missing_config_fails_before_any_work(self):
        with mock.patch("subprocess.run") as run_mock:
            self.assertEqual(cli.run(ScribeConfig(key="{}")), 2)
            run_mock.assert_not_called()


class TestForgeClient(unittest.TestCase):
    def test_api_url_uses_configured_host_and_project(self):
        from scribe.gitlab import GitLabClient

        client = GitLabClient(host="git.example.com/", project_path="team/archive", token="tok")
        resp = mock.MagicMock()
        resp.__enter__.return_value.read.return_value = b"[]"
        with mock.patch("urllib.request.urlopen", return_value=resp) as urlopen:
            client.mr_exists("scribe/archive-x")
        req = urlopen.call_args.args[0]
        self.assertTrue(req.full_url.startswith("https://git.example.com/api/v4/projects/team%2Farchive/merge_requests"))
        self.assertEqual(req.get_header("Private-token"), "tok")


if __name__ == "__main__":
    unittest.main()
