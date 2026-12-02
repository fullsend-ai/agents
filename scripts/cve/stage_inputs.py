#!/usr/bin/env python3
"""Checks that need no model, and input staging, for the cve agent.

Given one CVE and a checkout, this program reads the public advisory, looks
the affected npm packages up in the repository's lockfiles and writes
`checks.json`. When an affected version is locked it also stages what the CVE
evidence tool (the Pi extension in plugins/pi-cve) needs to assess the case.

It never runs anything from the checkout, never installs anything and never
reads a file the lockfile search did not name. The only network call is one
read of the public GitHub advisory database, and only the CVE identifier is
sent.

    stage_inputs.py --cve CVE-2099-12345 --repo DIR --repository owner/name \
        --branch main --sandbox-repo-root /sandbox/workspace/name --out DIR

Exit status: 0 when checks.json was written, whatever its outcome. 2 for a
usage error. 3 when the advisory could not be read or the checkout is unusable.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ADVISORY_API = "https://api.github.com/advisories"
CVE_RE = re.compile(r"^CVE-[0-9]{4}-[0-9]{4,7}$")
GHSA_RE = re.compile(r"^GHSA(-[23456789cfghjmpqrvwx]{4}){3}$")
REPOSITORY_RE = re.compile(r"^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+){1,6}$")
BRANCH_RE = re.compile(r"^[A-Za-z0-9._/-]{1,200}$")
PATH_RE = re.compile(r"^[A-Za-z0-9_./@+-]+$")
NPM_NAME_RE = re.compile(r"^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$")
SEMVER_RE = re.compile(
    r"^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z.-]+)?$")
COMPARATOR_RE = re.compile(r"^(<=|>=|<|>|=)\s*(\S+)$")

MAX_ADVISORY_BYTES = 512 * 1024
MAX_LOCKFILE_BYTES = 32 * 1024 * 1024
MAX_LOCKFILES = 40
MAX_SOURCE_PATHS = 32
MAX_DESCRIPTION_CHARS = 12000
SOURCE_SUFFIXES = (".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx", ".vue", ".svelte")
# Paths the evidence tool refuses to read; never offer them to it.
SENSITIVE_PARTS = (".env", ".npmrc", ".netrc", ".ssh", ".aws", "credentials", "id_rsa", "id_ed25519")


class StageError(Exception):
    """A condition that stops staging; the message is safe to show."""


# ----------------------------------------------------------------- versions

def parse_version(text):
    """A semver version as a sortable key, or None when the text is not one."""
    match = SEMVER_RE.match(text or "")
    if not match:
        return None
    major, minor, patch, pre = match.groups()
    if pre is None:
        return (int(major), int(minor), int(patch), 1, ())
    parts = tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in pre.split("."))
    return (int(major), int(minor), int(patch), 0, parts)


def parse_range(text):
    """An advisory range such as ">= 7.0.0, < 7.30.1" as (operator, key) pairs.

    Returns None for anything outside that plain comparator form, so an
    unknown range is never read as "not in range"."""
    comparators = []
    for part in (text or "").split(","):
        match = COMPARATOR_RE.match(part.strip())
        if not match:
            return None
        key = parse_version(match.group(2))
        if key is None:
            return None
        comparators.append((match.group(1), key))
    return comparators or None


def in_range(version_key, comparators):
    for operator, key in comparators:
        if operator == "<" and not version_key < key:
            return False
        if operator == "<=" and not version_key <= key:
            return False
        if operator == ">" and not version_key > key:
            return False
        if operator == ">=" and not version_key >= key:
            return False
        if operator == "=" and version_key != key:
            return False
    return True


# ----------------------------------------------------------------- advisory

def fetch_advisories(cve, token):
    """The advisories the public database holds for one CVE."""
    url = ADVISORY_API + "?" + urllib.parse.urlencode({"cve_id": cve, "per_page": "20"})
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "fullsend-cve-agent"}
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read(MAX_ADVISORY_BYTES + 1)
    except urllib.error.HTTPError as error:
        raise StageError(f"the advisory database answered HTTP {error.code}") from None
    except (urllib.error.URLError, TimeoutError, OSError):
        raise StageError("the advisory database could not be reached") from None
    if len(raw) > MAX_ADVISORY_BYTES:
        raise StageError("the advisory answer is larger than this program reads")
    return raw


def load_advisory(raw, cve):
    """Pick the advisory for the CVE and its npm entries.

    Returns (advisory object or None, list of {name, range, comparators, first_patched})."""
    try:
        data = json.loads(raw)
    except (ValueError, UnicodeDecodeError):
        raise StageError("the advisory answer is not JSON") from None
    candidates = data if isinstance(data, list) else [data]
    chosen, entries = None, []
    for advisory in candidates:
        if not isinstance(advisory, dict) or advisory.get("cve_id") != cve:
            continue
        ghsa = advisory.get("ghsa_id")
        if not isinstance(ghsa, str) or not GHSA_RE.match(ghsa) or advisory.get("withdrawn_at"):
            continue
        found = []
        for item in advisory.get("vulnerabilities") or []:
            package = (item or {}).get("package") or {}
            name, ecosystem = package.get("name"), package.get("ecosystem")
            if ecosystem != "npm" or not isinstance(name, str) or not NPM_NAME_RE.match(name):
                continue
            text = item.get("vulnerable_version_range")
            patched = item.get("first_patched_version")
            if isinstance(patched, dict):
                patched = patched.get("identifier")
            found.append({"name": name, "range": text if isinstance(text, str) else None,
                          "comparators": parse_range(text) if isinstance(text, str) else None,
                          "first_patched": patched if isinstance(patched, str) and parse_version(patched) else None})
        if chosen is None or (found and not entries):
            chosen, entries = advisory, found
    return chosen, entries


# ---------------------------------------------------------------- lockfiles

def git(repo, *args):
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False,
                            env={"PATH": os.environ.get("PATH", ""), "LANG": "C.UTF-8", "GIT_TERMINAL_PROMPT": "0",
                                 "GIT_CONFIG_NOSYSTEM": "1", "HOME": "/nonexistent"})
    if result.returncode != 0:
        raise StageError("git could not read the checkout")
    return result.stdout.decode("utf-8", "replace")


def tracked_files(repo):
    return [line for line in git(repo, "ls-files", "-z").split("\0") if line]


def regular_file(repo, relative, limit):
    """Bytes of a tracked regular file inside the checkout, or None."""
    if not PATH_RE.match(relative) or ".." in relative.split("/"):
        return None
    path = Path(repo) / relative
    try:
        if path.is_symlink() or not path.is_file() or path.resolve() != (Path(repo).resolve() / relative):
            return None
        if path.stat().st_size > limit:
            return None
        return path.read_bytes()
    except OSError:
        return None


def package_name_of(key, entry):
    if isinstance(entry.get("name"), str):
        return entry["name"]
    marker = "node_modules/"
    index = key.rfind(marker)
    return key[index + len(marker):] if index >= 0 else None


def npm_instances(lock, names):
    """Every locked copy of the named packages in an npm lockfile.

    Returns None when the lockfile has a shape this program does not read."""
    found = []
    packages = lock.get("packages")
    if isinstance(packages, dict):
        for key, entry in packages.items():
            if not key or not isinstance(entry, dict) or entry.get("link"):
                continue
            name = package_name_of(key, entry)
            if name in names:
                found.append({"package": name, "version": entry.get("version"), "path": key,
                              "dev": bool(entry.get("dev") or entry.get("devOptional"))})
        return found
    dependencies = lock.get("dependencies")
    if isinstance(dependencies, dict):
        def walk(tree, prefix):
            for name, entry in tree.items():
                if not isinstance(entry, dict):
                    continue
                path = f"{prefix}node_modules/{name}"
                if name in names:
                    found.append({"package": name, "version": entry.get("version"), "path": path,
                                  "dev": bool(entry.get("dev"))})
                if isinstance(entry.get("dependencies"), dict):
                    walk(entry["dependencies"], path + "/")
        walk(dependencies, "")
        return found
    return None


def read_lockfiles(repo, files, entries):
    """What each JavaScript lockfile in the checkout says about the affected packages."""
    names = sorted({entry["name"] for entry in entries})
    report = []
    lockfiles = sorted((f for f in files if "node_modules/" not in f and Path(f).name in
                        ("package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml")),
                       key=lambda f: (f.count("/"), f))
    if len(lockfiles) > MAX_LOCKFILES:
        raise StageError("the checkout has more lockfiles than this program reads")
    for relative in lockfiles:
        kind = {"package-lock.json": "npm", "npm-shrinkwrap.json": "npm", "yarn.lock": "yarn",
                "pnpm-lock.yaml": "pnpm"}[Path(relative).name]
        item = {"path": relative, "kind": kind, "read": False, "instances": [], "note": None}
        raw = regular_file(repo, relative, MAX_LOCKFILE_BYTES)
        if raw is None:
            item["note"] = "not a regular file of a readable size"
        elif kind == "npm":
            try:
                instances = npm_instances(json.loads(raw), set(names))
            except (ValueError, UnicodeDecodeError):
                instances = None
            if instances is None:
                item["note"] = "not an npm lockfile this program reads"
            else:
                item["read"] = True
                for instance in instances:
                    key = parse_version(instance["version"]) if isinstance(instance["version"], str) else None
                    verdicts = []
                    for entry in entries:
                        if entry["name"] != instance["package"]:
                            continue
                        if key is None or entry["comparators"] is None:
                            verdicts.append(None)
                        else:
                            verdicts.append(in_range(key, entry["comparators"]))
                    instance["in_range"] = True if True in verdicts else (None if None in verdicts else False)
                    instance["matched_range"] = next(
                        (entry["range"] for entry in entries if entry["name"] == instance["package"] and key is not None
                         and entry["comparators"] is not None and in_range(key, entry["comparators"])), None)
                    item["instances"].append(instance)
        else:
            # Not parsed. A lockfile that never names the package cannot lock
            # it; one that does is left for a person or a later reader.
            text = raw.decode("utf-8", "replace")
            mentioned = [name for name in names if name in text]
            item["read"] = not mentioned
            item["note"] = (f"names {', '.join(mentioned)}; {kind} lockfiles are not read by these checks" if mentioned
                            else None)
        report.append(item)
    return report


def decide(entries, lockfiles, has_manifest):
    """The outcome of the checks, and the reason in one sentence."""
    if not entries:
        return "unsupported", "The advisory names no npm package, and these checks read JavaScript lockfiles only."
    if not lockfiles:
        if has_manifest:
            return "undetermined", "The repository has a package.json but no lockfile, so no version is pinned to check."
        return "not_present", "The repository has no JavaScript dependency manifest or lockfile."
    instances = [i for item in lockfiles for i in item["instances"]]
    if any(i["in_range"] is True for i in instances):
        return "in_range", "A version inside the vulnerable range is locked."
    unread = [item["path"] for item in lockfiles if not item["read"]]
    if unread or any(i["in_range"] is None for i in instances):
        return "undetermined", "Not every lockfile or version could be read: " + ", ".join(unread or ["a version is not a plain semver version"]) + "."
    if instances:
        return "outside_range", "Every locked version is outside the vulnerable range."
    return "not_present", "No lockfile locks an affected package."


# ------------------------------------------------------------------ report

ORIGIN_RE = re.compile(r"^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
                       r"([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$")
SAFE_TEXT_RE = re.compile(r"[^A-Za-z0-9 .,:;()/_+@=<>-]")


def github_origin(repo):
    """owner/name when the checkout's origin is a plain github.com address, else None."""
    try:
        match = ORIGIN_RE.match(git(repo, "remote", "get-url", "origin").strip())
    except StageError:
        return None
    return match.group(1) if match else None


def code(text):
    """A value shown as inline code. Anything outside a plain character set is dropped first."""
    return "`" + SAFE_TEXT_RE.sub("", str(text))[:120] + "`"


def render_checks(checks):
    """The facts the checks found, as Markdown for the work item comment.

    Every value is read from a file or an advisory, so it is shown as inline
    code after dropping characters outside a plain set: nothing here can
    start a link, a mention or markup."""
    lines = []
    if checks["ghsa"]:
        lines.append(f"Public advisory: [{checks['ghsa']}](https://github.com/advisories/{checks['ghsa']})")
        lines.append("")
    if checks["packages"]:
        lines += ["| Package the advisory names | Vulnerable range | First fixed version |", "|---|---|---|"]
        for package in checks["packages"]:
            lines.append(f"| {code(package['name'])} | {code(package['range'] or 'not stated')} | "
                         f"{code(package['first_patched'] or 'none stated')} |")
        lines.append("")
    if checks["lockfiles"]:
        lines.append(f"Lockfiles at commit {code(checks['commit'][:12])} of {code(checks['branch'])}:")
        lines.append("")
        lines += ["| Lockfile | Package | Locked version | Inside the vulnerable range |", "|---|---|---|---|"]
        for item in checks["lockfiles"]:
            path = code(item["path"]) if PATH_RE.match(item["path"]) else "a lockfile whose path is not shown"
            if not item["read"]:
                lines.append(f"| {path} | | not read | not known |")
            elif not item["instances"]:
                lines.append(f"| {path} | | not locked here | no |")
            for instance in item["instances"]:
                version = instance["version"] if isinstance(instance["version"], str) and parse_version(
                    instance["version"]) else "not a plain version"
                answer = {True: "**yes**", False: "no", None: "not known"}[instance["in_range"]]
                lines.append(f"| {path} | {code(instance['package'])} | {code(version)} | {answer} |")
    return "\n".join(lines).rstrip() + "\n"


# ------------------------------------------------------------------ staging

def call_sites(repo, files, root, names):
    """Tracked source files under the scope that name an affected package in quotes."""
    prefix = "" if root == "." else root + "/"
    needles = []
    for name in names:
        needles += [f"'{name}'", f'"{name}"', f"'{name}/", f'"{name}/', f"`{name}`"]
    found = []
    for relative in sorted(files):
        if not relative.startswith(prefix) or not relative.endswith(SOURCE_SUFFIXES):
            continue
        parts = relative.split("/")
        if "node_modules" in parts or any(s in part for part in parts for s in SENSITIVE_PARTS):
            continue
        raw = regular_file(repo, relative, 1024 * 1024)
        if raw is None:
            continue
        text = raw.decode("utf-8", "replace")
        if any(needle in text for needle in needles):
            found.append(relative)
            if len(found) >= MAX_SOURCE_PATHS:
                break
    return found


def alert_snapshot(advisory, entry, lockfile_path):
    """An alert-shaped record built from the advisory. It is not a Dependabot alert."""
    package = {"ecosystem": "npm", "name": entry["name"]}
    description = advisory.get("description") if isinstance(advisory.get("description"), str) else ""
    return {
        "number": 1,
        "state": "open",
        "dependency": {"package": package, "manifest_path": lockfile_path},
        "security_advisory": {
            "ghsa_id": advisory["ghsa_id"],
            "cve_id": advisory["cve_id"],
            "summary": advisory.get("summary") if isinstance(advisory.get("summary"), str) else "",
            "description": description[:MAX_DESCRIPTION_CHARS],
            "severity": advisory.get("severity") if isinstance(advisory.get("severity"), str) else None,
        },
        "security_vulnerability": {
            "package": package,
            "severity": advisory.get("severity") if isinstance(advisory.get("severity"), str) else None,
            "vulnerable_version_range": entry["range"],
            "first_patched_version": {"identifier": entry["first_patched"]} if entry["first_patched"] else None,
        },
    }


def default_profile(repository, branch, root, lockfile_path, package):
    at = (lambda name: name) if root == "." else (lambda name: f"{root}/{name}")
    return {
        "schemaVersion": 1,
        "id": "cve-agent-npm",
        "target": {"repository": repository, "branch": branch},
        "packageManager": {"name": "npm", "version": None},
        "scope": {"root": root, "manifest": at("package.json"), "lockfile": lockfile_path,
                  "inputs": [at("package.json"), lockfile_path]},
        "changePaths": [lockfile_path, at("package.json")],
        "checks": [{"id": "dependency-tree",
                    "purpose": f"List the installed copies of {package} and what requires them",
                    "cwd": root, "argv": ["npm", "ls", package, "--all"], "env": {}}],
        "context": [],
        "policy": {"updateExclusions": [], "advisoryNotes": []},
    }


def write_json(path, value):
    data = (json.dumps(value, indent=2, sort_keys=False) + "\n").encode()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return data


def stage(args, advisory, entries, lockfiles, files, head):
    """Write the evidence tool's inputs for the first lockfile that locks an affected version."""
    chosen = next(item for item in lockfiles if any(i["in_range"] is True for i in item["instances"]))
    hit = next(i for i in chosen["instances"] if i["in_range"] is True)
    entry = next(e for e in entries if e["name"] == hit["package"] and e["range"] == hit["matched_range"])
    lockfile_path = chosen["path"]
    root = str(Path(lockfile_path).parent).replace("\\", "/")
    root = "." if root in ("", ".") else root
    manifest = "package.json" if root == "." else f"{root}/package.json"
    if manifest not in files:
        raise StageError(f"{lockfile_path} has no package.json beside it")
    if Path(lockfile_path).name != "package-lock.json":
        raise StageError(f"{lockfile_path} is not named package-lock.json, which the evidence tool requires")

    out = Path(args.out)
    staged = {
        "alert.json": write_json(out / "inputs" / "alert.json", alert_snapshot(advisory, entry, lockfile_path)),
        "profile.json": write_json(out / "inputs" / "profile.json",
                                   default_profile(args.repository, args.branch, root, lockfile_path, hit["package"])),
        "external/advisory.json": write_json(out / "inputs" / "external" / "advisory.json", advisory),
    }
    sources = call_sites(args.repo, files, root, [hit["package"]])
    operator = {
        "schemaVersion": 1,
        "repoRoot": args.sandbox_repo_root,
        "stagedRoot": "/sandbox/workspace/cve-inputs",
        "snapshotPath": "alert.json",
        "profilePath": "profile.json",
        "repository": args.repository,
        "alertNumber": 1,
        "caseId": f"{args.cve.lower()}-{head[:12]}",
        "caseDir": "/sandbox/workspace/output/cve-case",
        "sourcePaths": sources,
        "externalSources": [{
            "path": ".cve-case/external/advisory.json", "stagedPath": "external/advisory.json", "role": "advisory",
            "provenance": {"url": f"{ADVISORY_API}/{advisory['ghsa_id']}", "revision": None, "package": None,
                           "version": None},
        }],
    }
    write_json(out / "operator.json", operator)
    payload = {"schema_version": 1, "files": {
        name: {"sha256": hashlib.sha256(data).hexdigest(), "base64": base64.b64encode(data).decode()}
        for name, data in staged.items()}}
    (out / "payload.json").write_bytes(json.dumps(payload, separators=(",", ":")).encode())
    return {"lockfile": lockfile_path, "root": root, "package": hit["package"], "version": hit["version"],
            "range": entry["range"], "first_patched": entry["first_patched"], "source_paths": sources}


# --------------------------------------------------------------------- main

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--cve", required=True)
    parser.add_argument("--repo", required=True, help="the checkout to read")
    parser.add_argument("--repository", required=True, help="owner/name of the checkout")
    parser.add_argument("--branch", required=True)
    parser.add_argument("--sandbox-repo-root", required=True, help="where the checkout sits inside the sandbox")
    parser.add_argument("--out", required=True, help="an empty directory outside the checkout")
    parser.add_argument("--advisory-file", help="read the advisory from this file instead of the network")
    args = parser.parse_args(argv)

    try:
        if not CVE_RE.match(args.cve):
            raise StageError("--cve is not a CVE identifier")
        if not REPOSITORY_RE.match(args.repository):
            raise StageError("--repository is not an owner/name path")
        if not BRANCH_RE.match(args.branch) or ".." in args.branch:
            raise StageError("--branch is not a plain branch name")
        if not args.sandbox_repo_root.startswith("/sandbox/workspace/") or ".." in args.sandbox_repo_root.split("/"):
            raise StageError("--sandbox-repo-root must be under /sandbox/workspace/")
        repo = Path(args.repo).resolve(strict=True)
        out = Path(args.out).resolve()
        if out == repo or repo in out.parents or out in repo.parents:
            raise StageError("--out must be outside the checkout")
        out.mkdir(parents=True, exist_ok=True)
        if any(out.iterdir()):
            raise StageError("--out must be empty")
        args.repo, args.out = str(repo), str(out)

        if args.advisory_file:
            raw = Path(args.advisory_file).read_bytes()[:MAX_ADVISORY_BYTES + 1]
        else:
            raw = fetch_advisories(args.cve, os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "")
        advisory, entries = load_advisory(raw, args.cve)
        head = git(repo, "rev-parse", "HEAD").strip()
        files = tracked_files(repo)
        lockfiles = read_lockfiles(repo, files, entries) if entries else []
        has_manifest = any(Path(f).name == "package.json" and "node_modules/" not in f for f in files)
        if advisory is None:
            outcome, reason = "unsupported", "The public advisory database has no advisory for this CVE."
        else:
            outcome, reason = decide(entries, lockfiles, has_manifest)

        checks = {
            "schema_version": 1,
            "cve": args.cve,
            "ghsa": advisory.get("ghsa_id") if advisory else None,
            "advisory_summary": (advisory.get("summary") or "")[:300] if advisory else None,
            "repository": args.repository,
            "branch": args.branch,
            "commit": head,
            "packages": [{"name": e["name"], "range": e["range"], "first_patched": e["first_patched"]} for e in entries],
            "lockfiles": [{"path": i["path"], "kind": i["kind"], "read": i["read"], "note": i["note"],
                           "instances": [{k: x.get(k) for k in ("package", "version", "path", "dev", "in_range")}
                                         for x in i["instances"]]} for i in lockfiles],
            "outcome": outcome,
            "reason": reason,
            "staged": None,
        }
        if outcome == "in_range":
            origin = github_origin(repo)
            if origin is None:
                checks["reason"] += (" No assessment ran: the evidence tool reads repositories hosted on GitHub,"
                                     " and this checkout's origin is elsewhere.")
            elif origin.lower() != args.repository.lower():
                raise StageError("the checkout's origin is not the repository this run was started for")
            else:
                checks["staged"] = stage(args, advisory, entries, lockfiles, files, head)
        write_json(out / "checks.json", checks)
        (out / "checks.md").write_text(render_checks(checks))
        print(f"cve checks: {args.cve} {outcome}")
        return 0
    except StageError as error:
        print(f"stage_inputs: {error}", file=sys.stderr)
        return 3
    except FileNotFoundError:
        print("stage_inputs: a named path does not exist", file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
