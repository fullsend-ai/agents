import contextlib
import io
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

        def fake_git(cmd, cwd, check=True, secret="", env=None):
            calls.append((cmd, cwd, env))
            # "git diff --staged --quiet" -> non-zero means changes are staged
            stdout = "cafe1234\n" if "rev-parse" in cmd else ""
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, stdout, "")

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls:
            forge = forge_cls.return_value
            forge.mr_exists.return_value = False
            forge.create_mr.return_value = {"web_url": "https://git.example.com/mr/1", "iid": 1}
            cfg = self.make_config(
                tmp, forge_host="git.example.com", forge_project="team/archive",
                default_branch="trunk", forge_token="tok-s3cret", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, drive=FakeDrive()), 0)

        forge_cls.assert_called_once_with(host="git.example.com", project_path="team/archive", token="tok-s3cret")
        self.assertEqual(forge.create_mr.call_args.kwargs["target_branch"], "trunk")
        # Auto-merge is requested for the pushed head.
        forge.merge_mr.assert_called_once_with(1, sha="cafe1234")
        commands = [c for c, _, _ in calls]
        self.assertTrue(all(cwd == Path(tmp) for _, cwd, _ in calls))
        remote = "https://git.example.com/team/archive.git"
        self.assertIn(["git", "-c", "user.name=Bot", "-c", "user.email=bot@example.com",
                       "fetch", remote, "trunk"], commands)
        # The token never appears in arguments, and no upstream is configured, so
        # it cannot be persisted in .git/config. Auth travels in the environment.
        self.assertFalse(any("tok-s3cret" in part for c in commands for part in c))
        self.assertFalse(any("-u" in c or "--set-upstream" in c for c in commands))
        push = next(c for c in commands if "push" in c)
        self.assertEqual([push[-3], push[-1]], [remote, "--force"])
        for cmd, _, env in calls:
            if "fetch" in cmd or "push" in cmd:
                self.assertIn("http.extraHeader", env.values())
            else:
                self.assertIsNone(env)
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


class TestMergeMr(unittest.TestCase):
    def merge(self, responses):
        from scribe.gitlab import GitLabClient

        client = GitLabClient(host="git.example.com", project_path="team/archive", token="tok")
        with mock.patch.object(client, "_api_request", side_effect=responses) as api, \
                mock.patch("scribe.gitlab.time.sleep"):
            return client.merge_mr(7, sha="abc123", retries=3), api

    def test_arms_auto_merge_with_sha_and_never_merges_unconditionally(self):
        result, api = self.merge([{"state": "opened", "auto_merge_enabled": True}])
        self.assertTrue(result)
        api.assert_called_once_with("PUT", "/merge_requests/7/merge", {"auto_merge": "true", "sha": "abc123"})

    def test_merged_response_counts(self):
        self.assertTrue(self.merge([{"state": "merged"}])[0])

    def test_retries_then_reports_pending(self):
        result, api = self.merge([None, {"state": "opened"}, None])
        self.assertFalse(result)
        self.assertEqual(api.call_count, 3)
        for call in api.call_args_list:
            self.assertEqual(call.args[2], {"auto_merge": "true", "sha": "abc123"})


def _para(text, style="NORMAL_TEXT"):
    return {"paragraph": {"elements": [{"textRun": {"content": text + "\n", "textStyle": {}}}],
                          "paragraphStyle": {"namedStyleType": style}}}


def _tab(title, content, children=()):
    return {"tabProperties": {"title": title}, "documentTab": {"body": {"content": content}},
            "childTabs": list(children)}


def _doc(name="Design Review", doc_id="docIDtest00000001"):
    return {"id": doc_id, "name": name, "modifiedTime": "2026-03-12T11:00:00Z",
            "webViewLink": "https://docs.example.com/document/d/" + doc_id}


class SingleDocDrive:
    def __init__(self, doc, doc_data, comments=(), comments_error=None, fallback_html=None):
        self.doc, self.doc_data, self.comments, self.comments_error = doc, doc_data, list(comments), comments_error
        self.fallback_html = fallback_html

    def search_docs(self, query="", lookback_hours=24):
        return [self.doc]

    def fetch_doc_data(self, file_id):
        if self.fallback_html is not None:
            raise OSError("503 Docs API unavailable")
        return self.doc_data

    def export_doc_html(self, file_id):
        return self.fallback_html

    def fetch_comments(self, file_id):
        if self.comments_error:
            raise self.comments_error
        return self.comments


class TestSanitization(unittest.TestCase):
    GH = "ghp_" + "a1" * 18
    GL = "glpat-" + "Ab1" * 8
    GH_PAT = "github_pat_" + "Ab1_" * 8

    def test_standalone_forge_tokens_scrubbed(self):
        for token in (self.GH, self.GL, self.GH_PAT, "glpat-" + "x" * 20 + ".01.abc123"):
            cleaned = scrub_text(f"pasted {token} here", is_meeting=False)
            self.assertNotIn(token[:20], cleaned)
            self.assertIn("[REDACTED_TOKEN]", cleaned)

    def test_standalone_tokens_scrubbed_in_every_rendered_output(self):
        token_text = f"{self.GL} {self.GH_PAT}"
        doc_data = {"tabs": [
            _tab("Notes", [_para(f"notes {token_text}")]),
            _tab("Transcript", [_para(f"00:00:01 Pat Example: {token_text}")]),
        ]}
        comments = [{"id": "c1", "author": {"displayName": "Robin"}, "content": token_text,
                     "createdTime": "2026-03-12T11:30:00Z",
                     "replies": [{"id": "r1", "author": {"displayName": "Pat"}, "content": token_text,
                                  "createdTime": "2026-03-12T11:45:00Z"}]}]
        notes, transcript = render_document(_doc(), doc_data, comments, "meetings", "Sync", NOW, ScribeConfig())
        for out in (notes, transcript):
            self.assertNotIn(self.GL, out)
            self.assertNotIn(self.GH_PAT, out)

    @staticmethod
    def _styled_para(*runs):
        """Paragraph of (text, bold) runs, so styling splits the logical text."""
        elements = [{"textRun": {"content": text, "textStyle": {"bold": True} if bold else {}}} for text, bold in runs]
        elements[-1]["textRun"]["content"] += "\n"
        return {"paragraph": {"elements": elements, "paragraphStyle": {"namedStyleType": "NORMAL_TEXT"}}}

    def test_emphasis_markers_cannot_defeat_secret_scrubbing(self):
        secret = "abcdefghijklmnopqrstuvwxyz"
        cases = [
            [("password", True), (f": {secret}", False)],
            [("password:", True), (f" {secret}", False)],
            [("api_key", True), (f" = {secret}", False)],
            [("ghp_", True), ("a1" * 18, False)],
            [("see ", False), ("glpat-", True), ("Ab1" * 8, True)],
            [("github_pat_", False), ("Ab1_" * 4, True), ("Ab1_" * 4, False)],
        ]
        leaked = (secret, "a1a1a1", "Ab1Ab1", "Ab1_Ab1_", "glpat-")
        for runs in cases:
            for is_meeting_tab in ("Notes", "Transcript"):
                doc_data = {"tabs": [_tab(is_meeting_tab, [self._styled_para(*runs)])]}
                notes, transcript = render_document(_doc(), doc_data, [], "meetings", "Sync", NOW, ScribeConfig())
                for out in (notes, transcript):
                    for fragment in leaked:
                        self.assertNotIn(fragment, out, runs)
        html = f"<p><b>password</b>: {secret}</p><p><b>ghp_</b>{'a1' * 18}</p>"
        notes, _ = render_document(_doc(), {"fallback_html": html}, [], "documents", "T", NOW, ScribeConfig())
        self.assertNotIn(secret, notes)
        self.assertNotIn("a1a1a1", notes)
        self.assertIn("[REDACTED", notes)

    def test_link_syntax_cannot_defeat_secret_scrubbing(self):
        secret = "Zq9" * 8
        link = "https://example.com/x"

        def linked(text, *rest):
            elements = [{"textRun": {"content": text, "textStyle": {"link": {"url": link}}}}]
            elements += [{"textRun": {"content": r, "textStyle": {}}} for r in rest]
            elements[-1]["textRun"]["content"] += "\n"
            return {"paragraph": {"elements": elements, "paragraphStyle": {"namedStyleType": "NORMAL_TEXT"}}}

        cases = [
            linked("password", f": {secret}"),
            linked("api_key", f" = {secret}"),
            linked("ghp_", "a1" * 18),
            linked("glpat-", "Ab1" * 8),
        ]
        leaked = (secret, "Zq9Zq9", "a1a1a1", "Ab1Ab1", "glpat-")
        for para in cases:
            for tab in ("Notes", "Transcript"):
                doc_data = {"tabs": [_tab(tab, [para])]}
                notes, transcript = render_document(_doc(), doc_data, [], "meetings", "Sync", NOW, ScribeConfig())
                for out in (notes, transcript):
                    for fragment in leaked:
                        self.assertNotIn(fragment, out)
                self.assertIn("[REDACTED", notes + transcript)

    def test_invitation_labels_removed_but_similar_content_kept(self):
        raw = "\n".join([
            "Organizer: Pat Example", "Host : Pat Example", "co-host: Robin Example",
            "Hosting costs fell 30%", "Hostname: staging.example.com", "Organizers met today",
        ])
        cleaned = scrub_text(raw, is_meeting=True)
        self.assertEqual(
            cleaned.split("\n"),
            ["Hosting costs fell 30%", "Hostname: staging.example.com", "Organizers met today"],
        )

    def test_private_key_split_across_styled_runs_is_redacted(self):
        body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"
        para = self._styled_para
        paragraphs = [
            para(("-----BEGIN ", False), ("PRIVATE", True), (" KEY-----", False)),
            para((body, False)),
            para((body[::-1], True)),
            para(("-----END PRIVATE ", False), ("KEY", True), ("-----", False)),
        ]
        for tab in ("Notes", "Transcript"):
            doc_data = {"tabs": [_tab(tab, paragraphs)]}
            notes, transcript = render_document(_doc(), doc_data, [], "meetings", "Sync", NOW, ScribeConfig())
            for out in (notes, transcript):
                self.assertNotIn(body[:12], out)
                self.assertNotIn(body[::-1][:12], out)
                self.assertNotIn("PRIVATE", out.replace("[REDACTED_PRIVATE_KEY]", ""))
            self.assertIn("[REDACTED_PRIVATE_KEY]", notes + transcript)

    def test_nested_parenthesis_link_destination_cannot_defeat_scrubbing(self):
        token = "a1" * 18
        for dest in ("https://example.com/a_(b_(c))", "https://example.com/a_(b"):
            cleaned = scrub_text(f"see [ghp_]({dest}){token} end", is_meeting=False)
            self.assertNotIn(token, cleaned, dest)
            self.assertIn("[REDACTED_TOKEN]", cleaned, dest)

    def test_labeled_credentials_redacted_regardless_of_length_or_characters(self):
        for value in ("hunter2", "'p@ss w0rd!'", '"correct horse"', "s3cr!t#x", "abc"):
            for label in ("password", "api_key", "token", "client_secret"):
                for sep in (": ", "="):
                    cleaned = scrub_text(f"{label}{sep}{value} trailing", is_meeting=False)
                    self.assertNotIn(value.strip("'\""), cleaned, (label, sep, value))
                    self.assertIn("[REDACTED]", cleaned)
        cleaned = scrub_text("**password**: hunter2", is_meeting=False)
        self.assertNotIn("hunter2", cleaned)

    def test_escaped_quotes_do_not_end_a_quoted_credential(self):
        for raw, leaked in (
            ("password: 'can\\'t guess this'", ("guess", "this")),
            ('password: "say \\"hi\\" now"', ("hi", "now")),
        ):
            cleaned = scrub_text(f"{raw} tail", is_meeting=False)
            self.assertEqual(cleaned, "password: [REDACTED] tail")
            for fragment in leaked:
                self.assertNotIn(fragment, cleaned)

    def test_token_split_at_every_position_is_fully_redacted(self):
        token = "ghp_" + "a1" * 18
        for pos in range(1, len(token)):
            for wrap in ("**{}**", "[{}](https://example.com/x)"):
                text = wrap.format(token[:pos]) + token[pos:]
                cleaned = scrub_text(text, is_meeting=False)
                self.assertEqual(cleaned, "[REDACTED_TOKEN]", (pos, wrap))
                text = token[:pos] + wrap.format(token[pos:])
                cleaned = scrub_text(text, is_meeting=False)
                self.assertEqual(cleaned, "[REDACTED_TOKEN]", (pos, wrap))

    def test_linked_label_with_delimiter_redacts_the_value(self):
        for value in ("hunter2", '"correct horse"', "'p@ss w0rd!'"):
            for text in (
                f"[password:](https://example.com) {value} end",
                f"[password](https://example.com): {value} end",
                f"**password:** {value} end",
            ):
                cleaned = scrub_text(text, is_meeting=False)
                self.assertEqual(cleaned, "password: [REDACTED] end", text)

    def test_quoted_password_split_across_linked_and_unlinked_runs(self):
        para = {"paragraph": {"elements": [
            {"textRun": {"content": "password: \"", "textStyle": {}}},
            {"textRun": {"content": "correct", "textStyle": {"link": {"url": "https://example.com"}}}},
            {"textRun": {"content": " horse\"\n", "textStyle": {}}},
        ], "paragraphStyle": {"namedStyleType": "NORMAL_TEXT"}}}
        for tab in ("Notes", "Transcript"):
            doc_data = {"tabs": [_tab(tab, [para])]}
            notes, transcript = render_document(_doc(), doc_data, [], "meetings", "Sync", NOW, ScribeConfig())
            for out in (notes, transcript):
                self.assertNotIn("horse", out)
                self.assertNotIn("correct", out)
            self.assertIn("[REDACTED]", notes + transcript)

    def test_secret_in_link_destination_is_still_scrubbed(self):
        token = "a1" * 18
        cleaned = scrub_text(f"see [docs](https://example.com/?k=ghp_{token}) ok", is_meeting=False)
        self.assertNotIn(token, cleaned)

    def test_labeled_credential_does_not_consume_next_line(self):
        self.assertEqual(
            scrub_text("password:\nnext line stays", is_meeting=False),
            "password:\nnext line stays",
        )

    def test_links_are_kept_when_there_is_no_secret(self):
        text = "see [the **plan**](https://example.com/a_(b)) and [docs](https://example.com)"
        self.assertEqual(scrub_text(text, is_meeting=False), text)

    def test_emphasis_is_kept_when_there_is_no_secret(self):
        cleaned = scrub_text("**Decision**: ship *soon*\n* **item** done", is_meeting=False)
        self.assertEqual(cleaned, "**Decision**: ship *soon*\n* **item** done")

    def test_invisible_format_characters_cannot_split_a_token(self):
        token = "ghp_" + "A" * 36
        for invisible in ("\u200e", "\u200f", "\u061c", "\u2060", "\u2064", "\u00ad", "\ufe0f", "\U000e0100"):
            with self.subTest(char=hex(ord(invisible))):
                cleaned = scrub_text(f"key {token[:4]}{invisible}{token[4:]} end", is_meeting=False)
                self.assertEqual(cleaned, "key [REDACTED_TOKEN] end")
        self.assertEqual(scrub_text("AKIA\u00adIOSFODNN7EXAMPLE", is_meeting=False), "[REDACTED_AWS_KEY]")
        self.assertEqual(scrub_text("a\u200eb\u200fc\u2060d\u00ade", is_meeting=False), "abcde")

    def test_google_and_slack_credentials_redacted(self):
        cases = {
            "AIza" + "B" * 35: "[REDACTED_GOOGLE_KEY]",
            "ya29." + "c" * 40: "[REDACTED_TOKEN]",
            "xoxb-" + "1234567890-abcdefghij": "[REDACTED_TOKEN]",
            "xoxp-" + "1234567890-abcdefghij": "[REDACTED_TOKEN]",
        }
        for secret, marker in cases.items():
            with self.subTest(secret=secret[:5]):
                self.assertEqual(scrub_text(f"see {secret} now", is_meeting=False), f"see {marker} now")

    def test_labels_inside_longer_identifiers_and_passwd_pwd(self):
        for text, expected in (
            ("aws_secret_access_key = wJalrXUtnFEMI", "aws_secret_access_key: [REDACTED]"),
            ("client_secret: s3cr3t", "client_secret: [REDACTED]"),
            ("passwd=hunter2", "passwd: [REDACTED]"),
            ("pwd: hunter2", "pwd: [REDACTED]"),
            ("db_password=hunter2 ok", "db_password: [REDACTED] ok"),
        ):
            with self.subTest(text=text):
                self.assertEqual(scrub_text(text, is_meeting=False), expected)

    def test_bearer_and_basic_authorization_values_redacted(self):
        self.assertEqual(
            scrub_text("Authorization: Bearer abc123.def456-ghi789", is_meeting=False),
            "Authorization: Bearer [REDACTED]",
        )
        self.assertEqual(
            scrub_text("Authorization: Basic dXNlcjpwYXNzd29yZA==", is_meeting=False),
            "Authorization: Basic [REDACTED]",
        )
        prose = "A basic understanding of the bearer instruments"
        self.assertEqual(scrub_text(prose, is_meeting=False), prose)

    def test_url_userinfo_password_redacted(self):
        self.assertEqual(
            scrub_text("clone https://alice:pa55w0rd@git.example.com/x.git now", is_meeting=False,
                       config=ScribeConfig(scrub_emails=False)),
            "clone https://alice:[REDACTED]@git.example.com/x.git now",
        )
        plain = "see https://example.com:8080/path and https://user@example.com/x"
        self.assertEqual(scrub_text(plain, is_meeting=False, config=ScribeConfig(scrub_emails=False)), plain)

    def test_unicode_tag_characters_removed(self):
        hidden = "".join(chr(0xE0000 + ord(c)) for c in "ignore")
        self.assertEqual(scrub_text(f"safe{hidden}text", is_meeting=False), "safetext")

    def test_metadata_is_scrubbed_and_frontmatter_is_valid_yaml_scalars(self):
        title = f'Review "Q2" \\ {self.GH} bob@example.com'
        doc = _doc(name=title)
        notes, transcript = render_document(
            doc, {"tabs": [_tab("Transcript", [_para("hello")])]}, [], "meetings", title, NOW, ScribeConfig()
        )
        for out in (notes, transcript):
            self.assertNotIn(self.GH, out)
            self.assertNotIn("bob@example.com", out)
            line = next(l for l in out.splitlines() if l.startswith("title: "))
            self.assertIsInstance(json.loads(line[len("title: "):]), str)
        plain = render_document(_doc(), {"tabs": []}, [], "documents", 'Review "Q2" \\ x', NOW, ScribeConfig())[0]
        self.assertIn('title: "Review \\"Q2\\" \\\\ x"', plain)

    def test_title_secrets_never_reach_paths_logs_or_files(self):
        title = f"Plan {self.GH}"
        drive = SingleDocDrive(_doc(name=title), {"tabs": [_tab("Notes", [_para("body")])]})
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as out:
            cli.run(ScribeConfig(output_root=Path(tmp), key="{}"), drive=drive)
            for p in Path(tmp).rglob("*"):
                self.assertNotIn("a1a1a1", p.as_posix())
                if p.is_file():
                    self.assertNotIn("a1a1a1", p.read_text())
        self.assertNotIn("a1a1a1", out.getvalue())

    def test_scrub_names_covers_transcript_speakers_authors_and_chips(self):
        person = {"person": {"personProperties": {"name": "Casey Mention"}}}
        chip_para = {"paragraph": {"elements": [person], "paragraphStyle": {}}}
        doc_data = {"tabs": [
            _tab("Notes", [_para("- Sam Sample: did it"), chip_para]),
            _tab("Transcript", [_para("00:00:05 Pat Example: hello"), _para("00:00:09 Sam Sample: hi")]),
        ]}
        comments = [{"id": "c1", "resolved": True, "author": {"displayName": "Robin Placeholder"}, "content": "x",
                     "createdTime": "2026-03-12T11:30:00Z",
                     "replies": [{"id": "r1", "author": {"displayName": "Lee Replier"}, "content": "y",
                                  "createdTime": "2026-03-12T11:45:00Z"}]}]
        cfg = ScribeConfig(scrub_names=True)
        notes, transcript = render_document(_doc(), doc_data, comments, "meetings", "Sync", NOW, cfg)
        for name in ("Pat Example", "Sam Sample", "Robin Placeholder", "Lee Replier", "Casey Mention"):
            self.assertNotIn(name, notes)
            self.assertNotIn(name, transcript)
        self.assertIn("[Resolved]", notes)
        self.assertIn("00:00:05 [attendee]: hello", transcript)
        # Names are preserved when the option is off.
        _, kept = render_document(_doc(), doc_data, comments, "meetings", "Sync", NOW, ScribeConfig())
        self.assertIn("Pat Example", kept)


class TestConversion(unittest.TestCase):
    def test_nested_child_tabs_are_rendered_in_document_order(self):
        doc_data = {"tabs": [
            _tab("Parent", [_para("parent text")], children=[
                _tab("Child Notes", [_para("child notes text")], children=[
                    _tab("Grandchild Transcript", [_para("00:00:01 Pat: nested transcript")]),
                ]),
            ]),
            _tab("Sibling", [_para("sibling text")]),
        ]}
        notes, transcript = render_document(_doc(), doc_data, [], "meetings", "Sync", NOW, ScribeConfig())
        self.assertLess(notes.index("parent text"), notes.index("child notes text"))
        self.assertLess(notes.index("child notes text"), notes.index("sibling text"))
        self.assertIn("nested transcript", transcript)
        self.assertNotIn("nested transcript", notes)

    def test_tables_are_converted_with_cell_content(self):
        def cell(text):
            return {"content": [_para(text)]}

        table = {"table": {"tableRows": [
            {"tableCells": [cell("Owner"), cell("Task")]},
            {"tableCells": [cell("Sam"), cell("ship | release")]},
        ]}}
        doc_data = {"tabs": [_tab("Notes", [_para("Before"), table, _para("After")])]}
        notes, _ = render_document(_doc(), doc_data, [], "documents", "T", NOW, ScribeConfig())
        self.assertIn("| Owner | Task |\n| --- | --- |\n| Sam | ship \\| release |", notes)
        self.assertLess(notes.index("Before"), notes.index("| Owner"))
        self.assertLess(notes.index("| Owner"), notes.index("After"))

    def test_table_only_document_is_not_empty(self):
        table = {"table": {"tableRows": [{"tableCells": [{"content": [_para("only cell")]}]}]}}
        notes, _ = render_document(_doc(), {"tabs": [_tab("Notes", [table])]}, [], "documents", "T", NOW, ScribeConfig())
        self.assertIn("only cell", notes)


class TestDrivePagination(unittest.TestCase):
    def _client(self):
        from scribe.drive import DriveClient

        client = DriveClient("{}")
        client.access_token, client.token_expiry = "t", 1e12
        return client

    @staticmethod
    def _pages(*pages):
        responses = []
        for page in pages:
            resp = mock.MagicMock()
            resp.__enter__.return_value.read.return_value = json.dumps(page).encode()
            responses.append(resp)
        return responses

    def test_search_docs_follows_next_page_token(self):
        pages = self._pages(
            {"files": [{"id": "a"}], "nextPageToken": "p2"},
            {"files": [{"id": "b"}], "nextPageToken": "p3"},
            {"files": [{"id": "c"}]},
        )
        with mock.patch("urllib.request.urlopen", side_effect=pages) as urlopen:
            files = self._client().search_docs()
        self.assertEqual([f["id"] for f in files], ["a", "b", "c"])
        urls = [c.args[0].full_url for c in urlopen.call_args_list]
        self.assertIn("nextPageToken", urls[0])
        self.assertNotIn("pageToken=", urls[0])
        self.assertIn("pageToken=p2", urls[1])
        self.assertIn("pageToken=p3", urls[2])

    def test_fetch_comments_follows_next_page_token_and_raises_on_failure(self):
        pages = self._pages({"comments": [{"id": "1"}], "nextPageToken": "n"}, {"comments": [{"id": "2"}]})
        with mock.patch("urllib.request.urlopen", side_effect=pages):
            self.assertEqual([c["id"] for c in self._client().fetch_comments("f")], ["1", "2"])
        with mock.patch("urllib.request.urlopen", side_effect=OSError("boom")):
            with self.assertRaises(OSError):
                self._client().fetch_comments("f")


class TestTranscriptHandling(unittest.TestCase):
    MEETING = "Platform Sync - 2026/03/12 10:30 PDT - Notes by Gemini"

    def _drive(self, name, tabs, modified):
        doc = {**_doc(name=name, doc_id="docIDsync0000001"), "modifiedTime": modified}
        return SingleDocDrive(doc, {"tabs": tabs})

    def test_general_document_keeps_transcript_tab_in_notes(self):
        tabs = [_tab("Notes", [_para("body")]), _tab("Transcript", [_para("verbatim words")])]
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            cli.run(ScribeConfig(output_root=Path(tmp), key="{}"), drive=self._drive("Design Review", tabs, "2026-03-12T11:00:00Z"))
            files = list(Path(tmp).rglob("*.md"))
            self.assertEqual(len(files), 1)
            self.assertIn("verbatim words", files[0].read_text())

    def test_removed_transcript_is_deleted_on_update(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            cfg = ScribeConfig(output_root=Path(tmp), key="{}")
            v1 = [_tab("Notes", [_para("body")]), _tab("Transcript", [_para("00:00:01 Pat: hi")])]
            cli.run(cfg, drive=self._drive(self.MEETING, v1, "2026-03-12T11:00:00Z"))
            self.assertEqual(len(list(Path(tmp).rglob("*_transcript.md"))), 1)
            v2 = [_tab("Notes", [_para("body v2")])]
            cli.run(cfg, drive=self._drive(self.MEETING, v2, "2026-03-12T12:00:00Z"))
            self.assertEqual(list(Path(tmp).rglob("*_transcript.md")), [])
            self.assertIn("body v2", next(Path(tmp).rglob("*.md")).read_text())

    def test_html_fallback_does_not_delete_existing_transcript(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            cfg = ScribeConfig(output_root=Path(tmp), key="{}")
            v1 = [_tab("Notes", [_para("body")]), _tab("Transcript", [_para("00:00:01 Pat: hi")])]
            cli.run(cfg, drive=self._drive(self.MEETING, v1, "2026-03-12T11:00:00Z"))
            notes = next(p for p in Path(tmp).rglob("*.md") if not p.name.endswith("_transcript.md"))
            before = notes.read_text()
            doc = {**_doc(name=self.MEETING, doc_id="docIDsync0000001"), "modifiedTime": "2026-03-12T12:00:00Z"}
            failing = SingleDocDrive(doc, {}, fallback_html="<p>body v2</p>")
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(cli.run(cfg, drive=failing), 0)
            self.assertEqual(len(list(Path(tmp).rglob("*_transcript.md"))), 1)
            self.assertEqual(notes.read_text(), before)
            self.assertIn("retried", err.getvalue())
            # Once the Docs API recovers, the document is processed normally.
            v2 = [_tab("Notes", [_para("body v2")]), _tab("Transcript", [_para("00:00:01 Pat: hi")])]
            cli.run(cfg, drive=self._drive(self.MEETING, v2, "2026-03-12T12:00:00Z"))
            self.assertIn("body v2", notes.read_text())
            self.assertEqual(len(list(Path(tmp).rglob("*_transcript.md"))), 1)

    def test_html_fallback_still_archives_when_no_transcript_exists(self):
        doc = {**_doc(name=self.MEETING, doc_id="docIDsync0000001"), "modifiedTime": "2026-03-12T12:00:00Z"}
        failing = SingleDocDrive(doc, {}, fallback_html="<p>fallback body</p>")
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            cli.run(ScribeConfig(output_root=Path(tmp), key="{}"), drive=failing)
            self.assertIn("fallback body", next(Path(tmp).rglob("*.md")).read_text())

    def test_removed_transcript_deletion_is_staged_when_publishing(self):
        commands = []

        def fake_git(cmd, cwd, check=True, secret="", env=None):
            commands.append(cmd)
            if "checkout" in cmd and "-B" in cmd:
                # The fresh default branch holds the previously archived version.
                base = cwd / "meetings" / "platform-sync"
                base.mkdir(parents=True, exist_ok=True)
                (base / "2026-03-12_1030_docIDsyn_transcript.md").write_text("old transcript")
                (base / "2026-03-12_1030_docIDsyn.md").write_text('---\ngdrive_modified: "old"\n---\nold')
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, "", "")

        drive = self._drive(self.MEETING, [_tab("Notes", [_para("body v2")])], "2026-03-12T12:00:00Z")
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls, \
                contextlib.redirect_stdout(io.StringIO()):
            forge_cls.return_value.mr_exists.return_value = False
            forge_cls.return_value.create_mr.return_value = {"web_url": "u", "iid": 1}
            cfg = ScribeConfig(
                output_root=Path(tmp), key="{}", forge_host="git.example.com", forge_project="team/archive",
                forge_token="tok", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, drive=drive), 0)
            self.assertFalse((Path(tmp) / "meetings/platform-sync/2026-03-12_1030_docIDsyn_transcript.md").exists())
        added = [c[-1] for c in commands if "add" in c]
        self.assertIn("meetings/platform-sync/2026-03-12_1030_docIDsyn_transcript.md", added)


class TestMrLookupFailure(unittest.TestCase):
    def test_failed_lookup_is_not_reported_as_no_mr(self):
        import urllib.error
        from scribe.gitlab import GitLabClient

        client = GitLabClient(host="git.example.com", project_path="team/archive", token="tok")
        err = urllib.error.HTTPError("u", 500, "boom", {}, io.BytesIO(b"oops"))
        with mock.patch("urllib.request.urlopen", side_effect=err), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(RuntimeError):
                client.mr_exists("scribe/archive-x")

    def test_lookup_failure_prevents_push_and_mr_creation(self):
        commands = []

        def fake_git(cmd, cwd, check=True, secret="", env=None):
            commands.append(cmd)
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, "", "")

        err = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls, \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            forge_cls.return_value.mr_exists.side_effect = RuntimeError("lookup failed")
            cfg = ScribeConfig(
                output_root=Path(tmp), key="{}", forge_host="git.example.com", forge_project="team/archive",
                forge_token="tok", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, drive=FakeDrive()), 0)
            self.assertEqual(list(Path(tmp).rglob("*.md")), [])
        self.assertFalse(any("push" in c or "commit" in c for c in commands))
        forge_cls.return_value.create_mr.assert_not_called()
        self.assertIn("lookup failed", err.getvalue())


class TestSyncSafety(unittest.TestCase):
    def test_comment_fetch_failure_leaves_document_unsynchronized(self):
        doc_data = {"tabs": [_tab("Notes", [_para("body")])]}
        with tempfile.TemporaryDirectory() as tmp:
            cfg = ScribeConfig(output_root=Path(tmp), key="{}")
            failing = SingleDocDrive(_doc(), doc_data, comments_error=OSError("503"))
            err, out = io.StringIO(), io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                self.assertEqual(cli.run(cfg, drive=failing), 0)
            self.assertEqual(list(Path(tmp).rglob("*.md")), [])
            self.assertIn("comments", err.getvalue())
            self.assertNotIn("WARNING", out.getvalue())
            with contextlib.redirect_stdout(io.StringIO()):
                cli.run(cfg, drive=SingleDocDrive(_doc(), doc_data, comments=[]))
            self.assertEqual(len(list(Path(tmp).rglob("*.md"))), 1)

    def test_publish_decides_against_fresh_default_branch_not_stale_checkout(self):
        fx = load_fixture()
        with tempfile.TemporaryDirectory() as seed:
            with contextlib.redirect_stdout(io.StringIO()):
                cli.run(ScribeConfig(output_root=Path(seed), key="{}"), drive=FakeDrive())
            merged = {p.relative_to(seed): p.read_text() for p in Path(seed).rglob("*.md")}

        commands = []

        def fake_git(cmd, cwd, check=True, secret="", env=None):
            commands.append(cmd)
            if "checkout" in cmd and "-B" in cmd:
                # The fresh remote default branch already contains the merged archive.
                for rel, text in merged.items():
                    (cwd / rel).parent.mkdir(parents=True, exist_ok=True)
                    (cwd / rel).write_text(text)
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, "", "")

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls, \
                contextlib.redirect_stdout(io.StringIO()):
            cfg = ScribeConfig(
                output_root=Path(tmp), key="{}", forge_host="git.example.com", forge_project="team/archive",
                forge_token="tok", bot_name="Bot", bot_email="bot@example.com",
            )
            self.assertEqual(cli.run(cfg, drive=FakeDrive()), 0)
        self.assertFalse(any("commit" in c or "push" in c for c in commands))
        forge_cls.return_value.create_mr.assert_not_called()


class MultiDocDrive(SingleDocDrive):
    def __init__(self, docs, doc_data):
        super().__init__(None, doc_data)
        self.docs = docs

    def search_docs(self, query="", lookback_hours=24):
        return self.docs


def _publish_config(tmp, **kw):
    return ScribeConfig(
        output_root=Path(tmp), key="{}", forge_host="git.example.com", forge_project="team/archive",
        forge_token="tok", bot_name="Bot", bot_email="bot@example.com", **kw,
    )


class TestEmailRedaction(unittest.TestCase):
    CFG = ScribeConfig(email_allowlist=["bob@example.com"])

    def test_allowlist_matches_whole_addresses_only(self):
        raw = "bob@example.com jimbob@example.com bob@example.com.evil.org x.bob@example.com bob@example.com."
        cleaned = scrub_text(raw, is_meeting=False, config=self.CFG)
        self.assertEqual(
            cleaned, "bob@example.com [REDACTED_EMAIL] [REDACTED_EMAIL] [REDACTED_EMAIL] bob@example.com.")

    def test_allowlist_does_not_shield_address_containing_it_in_notes(self):
        notes, _ = render_document(
            _doc(), {"tabs": [_tab("Notes", [_para("Ping jimbob@example.com or bob@example.com")])]}, [],
            "documents", "T", NOW, self.CFG)
        self.assertNotIn("jimbob@example.com", notes)
        self.assertIn(" bob@example.com", notes)

    def test_address_split_by_emphasis_or_link_is_redacted(self):
        cfg = ScribeConfig()
        for raw in ("**alice**@example.com tail", "*alice*@example.com tail", "[alice](https://x.example/a)@example.com tail",
                    "[alice@example.com](mailto:alice@example.com) tail", "mail [x](mailto:alice@example.com) tail"):
            cleaned = scrub_text(raw, is_meeting=False, config=cfg)
            self.assertNotIn("alice@example.com", cleaned, raw)
            self.assertNotIn("@example.com", cleaned, raw)
            self.assertIn("tail", cleaned)

    def test_split_address_is_redacted_in_generated_notes_and_html_fallback(self):
        bold = {"textRun": {"content": "alice", "textStyle": {"bold": True}}}
        plain = {"textRun": {"content": "@example.com\n", "textStyle": {}}}
        para = {"paragraph": {"elements": [bold, plain], "paragraphStyle": {"namedStyleType": "NORMAL_TEXT"}}}
        notes, _ = render_document(_doc(), {"tabs": [_tab("Notes", [para])]}, [], "documents", "T", NOW, ScribeConfig())
        self.assertNotIn("@example.com", notes)
        notes, _ = render_document(
            _doc(), {"fallback_html": "<p><b>alice</b>@example.com</p>"}, [], "documents", "T", NOW, ScribeConfig())
        self.assertNotIn("@example.com", notes)

    def test_allowlisted_address_split_by_emphasis_is_kept(self):
        self.assertEqual(scrub_text("**bob**@example.com ok", is_meeting=False, config=self.CFG), "**bob**@example.com ok")


class TestOutputContainment(unittest.TestCase):
    def test_symlink_out_of_root_is_rejected_before_any_write(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as outside:
            root = Path(tmp) / "root"
            root.mkdir()
            (root / "documents").symlink_to(outside, target_is_directory=True)
            doc_data = {"tabs": [_tab("Notes", [_para("body")])]}
            err = io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                rc = cli.run(ScribeConfig(output_root=root, key="{}"), drive=SingleDocDrive(_doc(), doc_data))
            self.assertEqual(rc, 0)
            self.assertEqual(list(Path(outside).iterdir()), [])
            self.assertIn("outside the output root", err.getvalue())

    def test_symlinked_file_out_of_root_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as outside:
            root = Path(tmp)
            victim = Path(outside) / "victim.md"
            victim.write_text("keep")
            (root / "documents").mkdir()
            (root / "documents" / "design-review_docIDtes.md").symlink_to(victim)
            doc_data = {"tabs": [_tab("Notes", [_para("body")])]}
            with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                cli.run(ScribeConfig(output_root=root, key="{}"), drive=SingleDocDrive(_doc(), doc_data))
            self.assertEqual(victim.read_text(), "keep")

    def test_rejected_path_does_not_stop_other_documents(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as outside:
            root = Path(tmp)
            (root / "documents").mkdir()
            (root / "documents" / "alpha_docIDaaa.md").symlink_to(Path(outside) / "x.md")
            docs = [_doc("Alpha", "docIDaaa00000001"), _doc("Beta", "docIDbbb00000001")]
            drive = MultiDocDrive(docs, {"tabs": [_tab("Notes", [_para("body")])]})
            with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                cli.run(ScribeConfig(output_root=root, key="{}"), drive=drive)
            self.assertFalse((Path(outside) / "x.md").exists())
            self.assertTrue((root / "documents" / "beta_docIDbbb.md").is_file())


class TestForgeSettingsValidation(unittest.TestCase):
    def problems(self, **kw):
        return ScribeConfig(output_root=Path("/tmp/x"), key="{}", forge_token="t", bot_name="B", bot_email="b@x.org", **kw).validate()

    def test_valid_host_and_project(self):
        self.assertEqual(self.problems(forge_host="gitlab.example.com:8443", forge_project="group/sub.group/my_project-1"), [])

    def test_invalid_hosts_are_rejected(self):
        for host in ("user:pw@evil.example", "evil.example/x", "evil.example?x=1", "https://evil.example", "evil example",
                     "evil.example:", "evil.example:port", "-evil.example", "evil.example\n"):
            problems = self.problems(forge_host=host, forge_project="g/p")
            self.assertTrue(any("forge host" in p for p in problems), host)

    def test_invalid_projects_are_rejected(self):
        for project in ("../x", "g/../x", "/g/p", "g/p/", "g//p", "g/./p", "g/p?x", "g/p x", "g/p@x", "g..p", "g/p\n"):
            problems = self.problems(forge_host="git.example.com", forge_project=project)
            self.assertTrue(any("forge project" in p for p in problems), project)

    def test_invalid_settings_stop_the_run_before_any_work(self):
        with mock.patch("subprocess.run") as run_mock, mock.patch("scribe.cli.GitLabClient") as forge_mock, \
                contextlib.redirect_stderr(io.StringIO()):
            cfg = _publish_config("/tmp/x")
            cfg.forge_host = "evil.example/x@y"
            self.assertEqual(cli.run(cfg, drive=FakeDrive()), 2)
            run_mock.assert_not_called()
            forge_mock.assert_not_called()


class TestEnvironmentParsing(unittest.TestCase):
    def test_lookback_must_be_a_whole_in_range_number(self):
        self.assertEqual(ScribeConfig.from_env({"SCRIBE_LOOKBACK_HOURS": " 48 "}).lookback_hours, 48)
        for bad in ("abc", "", "1.5", "-1", "8761", "99999999999999999999"):
            with self.assertRaises(ValueError, msg=bad) as ctx:
                ScribeConfig.from_env({"SCRIBE_LOOKBACK_HOURS": bad})
            self.assertIn("SCRIBE_LOOKBACK_HOURS", str(ctx.exception))

    def test_lookback_flag_is_validated_too(self):
        for bad in (-1, 8761):
            self.assertTrue(any("lookback" in p for p in ScribeConfig(output_root=Path("/tmp/x"), key="{}", lookback_hours=bad).validate()))

    def test_booleans_accept_known_spellings(self):
        for val, expected in (("TRUE", True), (" yes ", True), ("on", True), ("1", True), ("False", False), ("off", False), ("0", False), ("no", False)):
            self.assertIs(ScribeConfig.from_env({"SCRIBE_SCRUB_EMAILS": val}).scrub_emails, expected, val)

    def test_unrecognized_boolean_fails_loudly(self):
        for name in ("SCRIBE_SCRUB_EMAILS", "SCRIBE_SCRUB_NAMES", "SCRIBE_AUTO_MERGE"):
            for bad in ("flase", "", "2", "enabled"):
                with self.assertRaises(ValueError, msg=f"{name}={bad!r}") as ctx:
                    ScribeConfig.from_env({name: bad})
                self.assertIn(name, str(ctx.exception))

    def test_unset_boolean_uses_default(self):
        cfg = ScribeConfig.from_env({})
        self.assertEqual((cfg.scrub_emails, cfg.scrub_names, cfg.auto_merge), (True, False, True))

    def test_main_reports_bad_environment_and_exits(self):
        err = io.StringIO()
        with mock.patch.dict("os.environ", {"SCRIBE_SCRUB_EMAILS": "flase"}), contextlib.redirect_stderr(err):
            with self.assertRaises(SystemExit) as ctx:
                cli.main([])
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("SCRIBE_SCRUB_EMAILS", err.getvalue())


class TestShortId(unittest.TestCase):
    def test_valid_prefix_is_kept(self):
        _, _, rel, _, _ = get_target_path({"name": "Doc", "id": "abc_-123XYZ"})
        self.assertEqual(rel, "documents/doc_abc_-123.md")

    def test_unsafe_or_short_ids_fall_back_to_a_stable_safe_digest(self):
        for bad in ("../../etc", "ab/cd/ef/gh", "short", "", "id with space", "naïve-id-1", "abc.defg1"):
            _, _, rel, _, tag = get_target_path({"name": "Doc", "id": bad})
            self.assertRegex(rel, r"^documents/doc_[0-9a-f]{8}\.md$", bad)
            self.assertRegex(tag, r"^docs-doc_[0-9a-f]{8}$", bad)
            self.assertEqual(get_target_path({"name": "Doc", "id": bad})[2], rel)
        self.assertNotEqual(get_target_path({"name": "Doc", "id": "short"})[2], get_target_path({"name": "Doc", "id": "shorter"})[2])

    def test_missing_id_is_safe(self):
        _, _, rel, _, _ = get_target_path({"name": "Doc"})
        self.assertRegex(rel, r"^documents/doc_[0-9a-f]{8}\.md$")


class TestDriveTimeouts(unittest.TestCase):
    def _client(self):
        from scribe.drive import DriveClient

        client = DriveClient("{}")
        client.access_token, client.token_expiry = "t", 1e12
        return client

    def test_every_request_has_a_timeout(self):
        resp = mock.MagicMock()
        resp.__enter__.return_value.read.return_value = b"{}"
        client = self._client()
        with mock.patch("urllib.request.urlopen", return_value=resp) as urlopen:
            client.search_docs()
            client.fetch_doc_data("f")
            client.export_doc_html("f")
            client.fetch_comments("f")
        self.assertEqual(urlopen.call_count, 4)
        for call in urlopen.call_args_list:
            self.assertGreater(call.kwargs.get("timeout", 0), 0)

    def test_gitlab_requests_have_a_timeout(self):
        from scribe.gitlab import GitLabClient

        resp = mock.MagicMock()
        resp.__enter__.return_value.read.return_value = b"[]"
        with mock.patch("urllib.request.urlopen", return_value=resp) as urlopen:
            GitLabClient(host="git.example.com", project_path="team/archive", token="tok").mr_exists("b")
        self.assertGreater(urlopen.call_args.kwargs.get("timeout", 0), 0)

    def test_failed_search_fails_cleanly(self):
        class BrokenSearch(FakeDrive):
            def search_docs(self, query="", lookback_hours=24):
                raise TimeoutError("timed out")

        err = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            rc = cli.run(ScribeConfig(output_root=Path(tmp), key="{}"), drive=BrokenSearch())
            self.assertEqual(list(Path(tmp).rglob("*")), [])
        self.assertEqual(rc, 1)
        self.assertIn("timed out", err.getvalue())

    def test_unexpected_fetch_failure_skips_only_that_document(self):
        class FlakyDrive(MultiDocDrive):
            def fetch_comments(self, file_id):
                if file_id.startswith("docIDaaa"):
                    raise TimeoutError("timed out")
                return []

        docs = [_doc("Alpha", "docIDaaa00000001"), _doc("Beta", "docIDbbb00000001")]
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            drive = FlakyDrive(docs, {"tabs": [_tab("Notes", [_para("body")])]})
            self.assertEqual(cli.run(ScribeConfig(output_root=Path(tmp), key="{}"), drive=drive), 0)
            self.assertEqual([p.name for p in Path(tmp).rglob("*.md")], ["beta_docIDbbb.md"])


class TestPerDocumentGitFailure(unittest.TestCase):
    DOCS = [_doc("Alpha", "docIDaaa00000001"), _doc("Beta", "docIDbbb00000001")]

    def _run(self, failing):
        commands = []

        def fake_git(cmd, cwd, check=True, secret="", env=None):
            commands.append(cmd)
            if failing(cmd):
                raise RuntimeError("command failed (1): " + " ".join(cmd))
            return subprocess.CompletedProcess(cmd, 1 if "diff" in cmd else 0, "", "")

        err = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch("scribe.cli.run_cmd", side_effect=fake_git), \
                mock.patch("scribe.cli.GitLabClient") as forge_cls, \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            forge = forge_cls.return_value
            forge.mr_exists.return_value = False
            forge.create_mr.return_value = {"web_url": "https://git.example.com/mr/1", "iid": 1}
            drive = MultiDocDrive(self.DOCS, {"tabs": [_tab("Notes", [_para("body")])]})
            rc = cli.run(_publish_config(tmp), drive=drive)
        return rc, commands, forge, err.getvalue()

    def test_push_failure_is_logged_cleaned_up_and_the_next_document_still_runs(self):
        alpha = "scribe/archive-docs-alpha_docIDaaa"
        rc, commands, forge, err = self._run(lambda cmd: "push" in cmd and alpha in cmd)
        self.assertEqual(rc, 0)
        self.assertIn("docIDaaa00000001", err)
        pushes = [c for c in commands if "push" in c]
        self.assertEqual([c[-2] for c in pushes], [alpha, "scribe/archive-docs-beta_docIDbbb"])
        # The failed document's local branch is deleted after returning to the default branch.
        tail = [c[5:] for c in commands[: commands.index(pushes[0]) + 6]]
        self.assertIn(["checkout", "-f", "main"], tail)
        self.assertIn(["branch", "-D", alpha], tail)
        self.assertLess(tail.index(["checkout", "-f", "main"]), tail.index(["branch", "-D", alpha]))
        self.assertEqual(forge.create_mr.call_count, 1)
        self.assertEqual(forge.create_mr.call_args.kwargs["source_branch"], "scribe/archive-docs-beta_docIDbbb")

    def test_fetch_failure_does_not_stop_other_documents_or_touch_the_checkout(self):
        calls = {"n": 0}

        def failing(cmd):
            if "fetch" in cmd:
                calls["n"] += 1
                return calls["n"] == 1
            return False

        rc, commands, forge, err = self._run(failing)
        self.assertEqual(rc, 0)
        self.assertEqual(len([c for c in commands if "push" in c]), 1)
        # Nothing was branched for the first document, so nothing is reset or deleted.
        self.assertFalse(any("reset" in c or "-D" in c for c in commands))

    def test_commit_failure_discards_the_branch(self):
        rc, commands, forge, err = self._run(lambda cmd: "commit" in cmd and "chore(documents): archive Alpha" in cmd)
        self.assertEqual(rc, 0)
        self.assertTrue(any(c[5:7] == ["branch", "-D"] and "alpha" in c[-1] for c in commands))
        self.assertEqual(len([c for c in commands if "push" in c]), 1)


class TestUrlUnwrap(unittest.TestCase):
    def test_unwraps_google_redirect_in_docs_and_html(self):
        from scribe.converter import _unwrap_google_url

        wrapped = "https://www.google.com/url?q=https://example.org/a&sa=D"
        self.assertEqual(_unwrap_google_url(wrapped), "https://example.org/a")
        self.assertEqual(_unwrap_google_url("https://example.org/b"), "https://example.org/b")
        self.assertIsNone(_unwrap_google_url(None))
        from scribe.converter import html_to_markdown

        self.assertIn("[x](https://example.org/a)", html_to_markdown(f'<p><a href="{wrapped}">x</a></p>'))


if __name__ == "__main__":
    unittest.main()
