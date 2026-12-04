import argparse
import base64
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional

from scribe.archive import render_document
from scribe.cleaner import scrub_metadata
from scribe.config import ScribeConfig
from scribe.drive import DriveClient
from scribe.gitlab import GitLabClient
from scribe.parser import get_target_path
from scribe.state import should_sync


def run_cmd(
    cmd: List[str], cwd: Path, check: bool = True, secret: str = "", env: Optional[Dict[str, str]] = None
) -> subprocess.CompletedProcess:
    """Run a git command. ``secret`` is masked in any error that is raised."""
    try:
        return subprocess.run(cmd, cwd=cwd, check=check, capture_output=True, text=True, env=env)
    except subprocess.CalledProcessError as e:
        mask = (lambda s: s.replace(secret, "***")) if secret else (lambda s: s)
        raise RuntimeError(f"command failed ({e.returncode}): {mask(' '.join(cmd))}\n{mask(e.stderr or '')}") from None


def build_parser(config: ScribeConfig) -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Scribe: archive Google Drive meeting notes and documents")
    p.add_argument("--output-root", type=Path, default=config.output_root, help="Directory the Markdown is written to (a git checkout when publishing)")
    p.add_argument("--key", default=config.key, help="GCP service-account key: file path or raw JSON")
    p.add_argument("--query", default=config.query, help="Optional Drive name filter")
    p.add_argument("--lookback", type=int, default=config.lookback_hours, help="Lookback hours (modifiedTime)")
    p.add_argument("--forge-host", default=config.forge_host, help="GitLab host to publish to, e.g. gitlab.example.com (token: SCRIBE_FORGE_TOKEN)")
    p.add_argument("--forge-project", default=config.forge_project, help="GitLab project path, e.g. group/project")
    p.add_argument("--default-branch", default=config.default_branch, help="Branch the merge requests target")
    p.add_argument("--bot-name", default=config.bot_name, help="Git author name for archive commits")
    p.add_argument("--bot-email", default=config.bot_email, help="Git author email for archive commits")
    p.add_argument("--auto-merge", action=argparse.BooleanOptionalAction, default=config.auto_merge, help="Auto merge MRs")
    p.add_argument("--scrub-emails", action=argparse.BooleanOptionalAction, default=config.scrub_emails, help="Scrub email addresses")
    p.add_argument("--scrub-names", action=argparse.BooleanOptionalAction, default=config.scrub_names, help="Scrub speaker and participant names")
    p.add_argument("--dry-run", action="store_true", help="Fetch and render only: write no files, run no git commands, contact no forge")
    return p


def run(config: ScribeConfig, dry_run: bool = False, drive: Optional[DriveClient] = None) -> int:
    problems = config.validate(dry_run=dry_run)
    if problems:
        for msg in problems:
            print(f"ERROR: {msg}", file=sys.stderr)
        return 2

    root = Path(config.output_root)

    if drive is None:
        key = config.key.strip()
        if not key.startswith("{") and not Path(key).is_file():
            print("ERROR: Google service-account key file not found", file=sys.stderr)
            return 2
        drive = DriveClient(key)

    print("=== Starting Scribe Archive (Meetings & Documents) ===")
    print(f"Query Filter: '{config.query}' (empty = all shared files)")
    print(f"Lookback:     {config.lookback_hours} hours (modifiedTime)")
    print(f"Scrubbing:    secrets=always, emails={config.scrub_emails}, names={config.scrub_names}")
    print(f"Output root:  {root}")

    docs = drive.search_docs(query=config.query, lookback_hours=config.lookback_hours)
    print(f"Found {len(docs)} matching Google Doc(s).")
    if not docs:
        print("Nothing to archive.")
        return 0

    publish = config.publishes and not dry_run
    gitlab = None
    remote_url = ""
    git_env: Optional[Dict[str, str]] = None
    if publish:
        gitlab = GitLabClient(host=config.forge_host, project_path=config.forge_project, token=config.forge_token)
        # The remote URL carries no credentials, so nothing secret is stored in
        # .git/config or passed in process arguments. Authentication is supplied
        # per command through the environment (GIT_CONFIG_*), never persisted.
        remote_url = f"https://{config.forge_host}/{config.forge_project}.git"
        basic = base64.b64encode(f"oauth2:{config.forge_token}".encode("utf-8")).decode("ascii")
        idx = int(os.environ.get("GIT_CONFIG_COUNT", "0") or 0)
        git_env = {
            **os.environ,
            "GIT_CONFIG_COUNT": str(idx + 1),
            f"GIT_CONFIG_KEY_{idx}": "http.extraHeader",
            f"GIT_CONFIG_VALUE_{idx}": f"Authorization: Basic {basic}",
        }
        print(f"Publishing to: {config.forge_host}/{config.forge_project} (branch {config.default_branch})")

    # Identity is passed per command; the repository's git config is never modified.
    git_id = ["-c", f"user.name={config.bot_name}", "-c", f"user.email={config.bot_email}"]

    def git(*args: str, check: bool = True, auth: bool = False):
        kwargs = {"env": git_env} if auth else {}
        return run_cmd(["git", *git_id, *args], cwd=root, check=check, secret=config.forge_token, **kwargs)

    for doc in docs:
        doc_id = doc["id"]
        # Titles and links are external input: sanitize them before they reach
        # paths, branch names, logs, commit messages or merge request text.
        doc = {**doc, "name": scrub_metadata(doc.get("name", "Untitled Document"), config)}
        safe_url = scrub_metadata(doc.get("webViewLink", ""), config)
        raw_name = doc["name"]
        modified_time = doc.get("modifiedTime", "")

        section, item_title, rel_path, transcript_rel_path, branch_tag = get_target_path(doc)
        target_file = root / rel_path
        branch_name = f"scribe/archive-{branch_tag}"

        if gitlab:
            # Decide whether to sync against the fresh remote default branch, not
            # a stale local checkout or a leftover archive branch.
            git("fetch", remote_url, config.default_branch, auth=True)
            git("checkout", "-B", branch_name, "FETCH_HEAD")

        if not should_sync(doc, target_file):
            print(f"Skip: '{rel_path}' is already up-to-date ({modified_time}).")
            continue

        print(f"\n--- Processing: '{raw_name}' -> {rel_path} ({doc_id}) ---")

        try:
            doc_data = drive.fetch_doc_data(doc_id)
        except Exception as e:
            print(f"WARNING: Could not fetch doc {doc_id} via Docs API: {e}. Falling back to HTML export.", file=sys.stderr)
            try:
                doc_data = {"fallback_html": drive.export_doc_html(doc_id)}
            except Exception as e2:
                print(f"ERROR: Fallback HTML export also failed: {e2}", file=sys.stderr)
                continue
            if transcript_rel_path and (root / transcript_rel_path).exists():
                # The HTML export has no tabs, so it cannot show whether the
                # transcript still exists. Do not treat its absence as removal:
                # leave the document unsynchronized so it is retried.
                print(f"WARNING: HTML fallback cannot establish transcript state for {doc_id}. Skipping so it is retried.", file=sys.stderr)
                continue
        try:
            raw_comments = drive.fetch_comments(doc_id)
        except Exception as e:
            # Do not archive without comments: the document stays unsynchronized and is retried.
            print(f"WARNING: Could not fetch comments for {doc_id}: {e}. Skipping so it is retried.", file=sys.stderr)
            continue

        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        notes_content, transcript_content = render_document(
            doc, doc_data, raw_comments, section, item_title, now_iso, config
        )
        outputs = {rel_path: notes_content}
        if transcript_content and transcript_rel_path:
            outputs[transcript_rel_path] = transcript_content
        # A transcript archived by an earlier version of the document that no
        # longer has one is obsolete: remove it so it cannot outlive the notes.
        stale = [transcript_rel_path] if transcript_rel_path and transcript_rel_path not in outputs \
            and (root / transcript_rel_path).exists() else []

        if dry_run:
            for path, content in outputs.items():
                print(f"[DRY-RUN] Would write {path} ({len(content)} bytes)")
            for path in stale:
                print(f"[DRY-RUN] Would remove {path}")
            continue

        is_update = target_file.exists()
        action_verb = "update" if is_update else "archive"

        if gitlab:
            try:
                mr_open = gitlab.mr_exists(branch_name)
            except RuntimeError as e:
                # Never push when the lookup failed: the branch may belong to an open MR.
                print(f"WARNING: {e}. Skipping {rel_path} so it is retried.", file=sys.stderr)
                continue
            if mr_open:
                print(f"Open MR already exists for branch {branch_name}. Skipping.")
                continue

        for path, content in outputs.items():
            out = root / path
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(content, encoding="utf-8")
        for path in stale:
            (root / path).unlink()

        if not gitlab:
            print(f"Wrote {', '.join(outputs)}." + (f" Removed {', '.join(stale)}." if stale else ""))
            continue

        for path in [*outputs, *stale]:
            git("add", path)
        if git("diff", "--staged", "--quiet", check=False).returncode == 0:
            print(f"No changes staged for {rel_path}. Skipping.")
            continue

        commit_msg = f"chore({section}): {action_verb} {item_title}"
        git("commit", "-m", commit_msg)

        print(f"Pushing branch {branch_name}...")
        # No -u/--set-upstream: tracking would persist the remote in .git/config.
        git("push", remote_url, branch_name, "--force", auth=True)

        mr_desc = (
            f"Automated {action_verb} by Scribe for: **{item_title}**\n\n"
            f"- Section: `{section}`\n- Source: {safe_url}\n- Target: `{rel_path}`\n"
            f"- Google Drive Modified: `{scrub_metadata(modified_time, config)}`"
        )
        if transcript_content:
            mr_desc += f"\n- Transcript: `{transcript_rel_path}`"

        print("Creating Merge Request...")
        mr = gitlab.create_mr(source_branch=branch_name, target_branch=config.default_branch, title=commit_msg, description=mr_desc)
        if mr and "web_url" in mr:
            print(f"Successfully created MR: {mr['web_url']}")
            if config.auto_merge:
                merged = gitlab.merge_mr(mr["iid"], auto_merge=True)
                print(f"Merge status: {'Merged/Armed' if merged else 'Pending'}")
        else:
            print(f"Warning: Could not create MR: {mr}", file=sys.stderr)

    if gitlab:
        git("checkout", config.default_branch, check=False)

    print("\n=== Scribe Archive Completed Successfully ===")
    return 0


def main(argv: Optional[List[str]] = None) -> None:
    env_config = ScribeConfig.from_env()
    args = build_parser(env_config).parse_args(argv)

    config = ScribeConfig(
        output_root=args.output_root,
        key=args.key,
        query=args.query,
        lookback_hours=args.lookback,
        forge_host=args.forge_host,
        forge_project=args.forge_project,
        default_branch=args.default_branch,
        forge_token=env_config.forge_token,
        bot_name=args.bot_name,
        bot_email=args.bot_email,
        auto_merge=args.auto_merge,
        scrub_emails=args.scrub_emails,
        scrub_names=args.scrub_names,
        email_allowlist=env_config.email_allowlist,
    )
    sys.exit(run(config, dry_run=args.dry_run))


if __name__ == "__main__":
    main()
