import argparse
import base64
import os
import subprocess
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional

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
    """Build the command-line parser, with ``config`` (from the environment) supplying the defaults."""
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


@dataclass
class _Context:
    """Everything one run shares across documents."""

    config: ScribeConfig
    root: Path
    drive: DriveClient
    dry_run: bool
    git: Callable[..., subprocess.CompletedProcess]
    gitlab: Optional[GitLabClient]
    remote_url: str


@dataclass
class _Plan:
    """Where one document goes, derived from its (sanitized) Drive metadata."""

    doc: Dict
    safe_url: str
    raw_name: str
    modified_time: str
    section: str
    item_title: str
    rel_path: str
    transcript_rel_path: str
    branch_name: str


@dataclass
class _Archived:
    """The rendered result of the archive pass for one document."""

    outputs: Dict[str, str]
    stale: List[str]
    has_transcript: bool
    is_update: bool


def _resolve_inside(root: Path, rel: str) -> Path:
    """Resolve ``root/rel`` (following symlinks) and refuse anything outside ``root``."""
    target = (root / rel).resolve()
    if not target.is_relative_to(root.resolve()):
        raise ValueError(f"refusing to use '{rel}': it resolves outside the output root")
    return target


def _plan_document(config: ScribeConfig, doc: Dict) -> _Plan:
    # Titles and links are external input: sanitize them before they reach
    # paths, branch names, logs, commit messages or merge request text.
    doc = {**doc, "name": scrub_metadata(doc.get("name", "Untitled Document"), config)}
    section, item_title, rel_path, transcript_rel_path, branch_tag = get_target_path(doc)
    return _Plan(
        doc=doc,
        safe_url=scrub_metadata(doc.get("webViewLink", ""), config),
        raw_name=doc["name"],
        modified_time=doc.get("modifiedTime", ""),
        section=section,
        item_title=item_title,
        rel_path=rel_path,
        transcript_rel_path=transcript_rel_path,
        branch_name=f"scribe/archive-{branch_tag}",
    )


def _archive_document(ctx: _Context, plan: _Plan) -> Optional[_Archived]:
    """Archive pass: decide whether the document needs work, fetch it and render it.

    Returns ``None`` when the document is skipped. Nothing is written."""
    root, config, drive, doc_id = ctx.root, ctx.config, ctx.drive, plan.doc["id"]
    target_file = _resolve_inside(root, plan.rel_path)
    if plan.transcript_rel_path:
        _resolve_inside(root, plan.transcript_rel_path)

    if not should_sync(plan.doc, target_file):
        print(f"Skip: '{plan.rel_path}' is already up-to-date ({plan.modified_time}).")
        return None

    print(f"\n--- Processing: '{plan.raw_name}' -> {plan.rel_path} ({doc_id}) ---")

    try:
        doc_data = drive.fetch_doc_data(doc_id)
    except Exception as e:
        print(f"WARNING: Could not fetch doc {doc_id} via Docs API: {e}. Falling back to HTML export.", file=sys.stderr)
        try:
            doc_data = {"fallback_html": drive.export_doc_html(doc_id)}
        except Exception as e2:
            print(f"ERROR: Fallback HTML export also failed: {e2}", file=sys.stderr)
            return None
        if plan.transcript_rel_path and (root / plan.transcript_rel_path).exists():
            # The HTML export has no tabs, so it cannot show whether the
            # transcript still exists. Do not treat its absence as removal:
            # leave the document unsynchronized so it is retried.
            print(f"WARNING: HTML fallback cannot establish transcript state for {doc_id}. Skipping so it is retried.", file=sys.stderr)
            return None
    try:
        raw_comments = drive.fetch_comments(doc_id)
    except Exception as e:
        # Do not archive without comments: the document stays unsynchronized and is retried.
        print(f"WARNING: Could not fetch comments for {doc_id}: {e}. Skipping so it is retried.", file=sys.stderr)
        return None

    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    notes_content, transcript_content = render_document(
        plan.doc, doc_data, raw_comments, plan.section, plan.item_title, now_iso, config
    )
    outputs = {plan.rel_path: notes_content}
    if transcript_content and plan.transcript_rel_path:
        outputs[plan.transcript_rel_path] = transcript_content
    # A transcript archived by an earlier version of the document that no
    # longer has one is obsolete: remove it so it cannot outlive the notes.
    stale = [plan.transcript_rel_path] if plan.transcript_rel_path and plan.transcript_rel_path not in outputs \
        and (root / plan.transcript_rel_path).exists() else []
    return _Archived(outputs, stale, bool(transcript_content), target_file.exists())


def _write_outputs(root: Path, archived: _Archived) -> None:
    """Write the rendered files and remove obsolete ones, all inside ``root``.

    Every path is checked before the first write, so a rejected path leaves the
    output root untouched."""
    writes = {_resolve_inside(root, path): content for path, content in archived.outputs.items()}
    removals = [_resolve_inside(root, path) for path in archived.stale]
    for out, content in writes.items():
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(content, encoding="utf-8")
    for path in removals:
        path.unlink()


def _publish_document(ctx: _Context, plan: _Plan, archived: _Archived) -> None:
    """Publish pass: write, commit and push the archive branch and open a merge request."""
    config, gitlab, git = ctx.config, ctx.gitlab, ctx.git
    action_verb = "update" if archived.is_update else "archive"

    try:
        mr_open = gitlab.mr_exists(plan.branch_name)
    except RuntimeError as e:
        # Never push when the lookup failed: the branch may belong to an open MR.
        print(f"WARNING: {e}. Skipping {plan.rel_path} so it is retried.", file=sys.stderr)
        return
    if mr_open:
        print(f"Open MR already exists for branch {plan.branch_name}. Skipping.")
        return

    _write_outputs(ctx.root, archived)

    for path in [*archived.outputs, *archived.stale]:
        git("add", path)
    if git("diff", "--staged", "--quiet", check=False).returncode == 0:
        print(f"No changes staged for {plan.rel_path}. Skipping.")
        return

    commit_msg = f"chore({plan.section}): {action_verb} {plan.item_title}"
    git("commit", "-m", commit_msg)

    print(f"Pushing branch {plan.branch_name}...")
    # No -u/--set-upstream: tracking would persist the remote in .git/config.
    git("push", ctx.remote_url, plan.branch_name, "--force", auth=True)

    mr_desc = (
        f"Automated {action_verb} by Scribe for: **{plan.item_title}**\n\n"
        f"- Section: `{plan.section}`\n- Source: {plan.safe_url}\n- Target: `{plan.rel_path}`\n"
        f"- Google Drive Modified: `{scrub_metadata(plan.modified_time, config)}`"
    )
    if archived.has_transcript:
        mr_desc += f"\n- Transcript: `{plan.transcript_rel_path}`"

    print("Creating Merge Request...")
    mr = gitlab.create_mr(source_branch=plan.branch_name, target_branch=config.default_branch, title=commit_msg, description=mr_desc)
    if mr and "web_url" in mr:
        print(f"Successfully created MR: {mr['web_url']}")
        if config.auto_merge:
            head_sha = git("rev-parse", "HEAD").stdout.strip()
            merged = gitlab.merge_mr(mr["iid"], sha=head_sha)
            print(f"Merge status: {'Merged/Armed' if merged else 'Pending'}")
    else:
        print(f"Warning: Could not create MR: {mr}", file=sys.stderr)


def _discard_branch(ctx: _Context, plan: _Plan, archived: Optional[_Archived]) -> None:
    """Undo a failed publish: drop uncommitted files, return to the default branch and delete the local archive branch."""
    git = ctx.git
    git("reset", "--hard", check=False)
    paths = [*archived.outputs, *archived.stale] if archived else []
    if paths:
        git("clean", "-fdq", "--", *paths, check=False)
    if git("checkout", "-f", ctx.config.default_branch, check=False).returncode != 0:
        # No local default branch: detach so the archive branch is not checked out.
        git("checkout", "-f", "--detach", check=False)
    git("branch", "-D", plan.branch_name, check=False)


def run(config: ScribeConfig, dry_run: bool = False, drive: Optional[DriveClient] = None) -> int:
    """Archive the matching Drive documents; returns the process exit code (0 on success, 1 on a failed search, 2 on bad configuration)."""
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

    try:
        docs = drive.search_docs(query=config.query, lookback_hours=config.lookback_hours)
    except Exception as e:
        print(f"ERROR: Could not search Google Drive: {e}", file=sys.stderr)
        return 1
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

    ctx = _Context(config, root, drive, dry_run, git, gitlab, remote_url)

    for doc in docs:
        plan = archived = None
        branched = False
        try:
            plan = _plan_document(config, doc)
            if gitlab:
                # Decide whether to sync against the fresh remote default branch, not
                # a stale local checkout or a leftover archive branch.
                git("fetch", remote_url, config.default_branch, auth=True)
                git("checkout", "-B", plan.branch_name, "FETCH_HEAD")
                branched = True

            archived = _archive_document(ctx, plan)
            if archived is None:
                continue

            if dry_run:
                for path, content in archived.outputs.items():
                    print(f"[DRY-RUN] Would write {path} ({len(content)} bytes)")
                for path in archived.stale:
                    print(f"[DRY-RUN] Would remove {path}")
            elif gitlab:
                _publish_document(ctx, plan, archived)
            else:
                _write_outputs(root, archived)
                print(f"Wrote {', '.join(archived.outputs)}." + (f" Removed {', '.join(archived.stale)}." if archived.stale else ""))
        except (RuntimeError, OSError, ValueError) as e:
            # One document's failure must not stop the others.
            print(f"ERROR: {doc.get('id', '?')}: {e}. Skipping so it is retried.", file=sys.stderr)
            if branched:
                try:
                    _discard_branch(ctx, plan, archived)
                except (RuntimeError, OSError) as cleanup_error:
                    print(f"WARNING: could not clean up branch {plan.branch_name}: {cleanup_error}", file=sys.stderr)

    if gitlab:
        git("checkout", config.default_branch, check=False)

    print("\n=== Scribe Archive Completed Successfully ===")
    return 0


def main(argv: Optional[List[str]] = None) -> None:
    """Command-line entry point: parse flags over ``SCRIBE_*`` environment settings and run."""
    try:
        env_config = ScribeConfig.from_env()
    except ValueError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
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
