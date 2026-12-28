#!/usr/bin/env bash
# shellcheck shell=bash
# Per-entry validation of optional retro findings. Bundled into post-retro.
# API checks establish identity and freshness, not semantic overlap: that
# judgment remains the agent's, with its evidence preserved for review.

[[ -n "${RETRO_INFLIGHT_SH_LOADED:-}" ]] && return 0
RETRO_INFLIGHT_SH_LOADED=1

retro_inflight_report() {
  local origin
  if [[ "${FULLSEND_FORGE}" == "github" ]]; then
    origin=$(_github_server_url)
  else
    # A Jira-only origin can have no forge host configured. Keep legacy
    # output working; new governing links will be unverified without a host.
    origin=$(_gitlab_trusted_origin 2>/dev/null || true)
  fi
  python3 - "$1" "${FULLSEND_FORGE}" "${origin}" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlsplit

result = json.loads(Path(sys.argv[1]).read_text())
forge, origin = sys.argv[2:]
now = dt.datetime.now(dt.timezone.utc)
started = time.monotonic()
cache = {}
requests = 0
config_gaps = []
policy_error = ""


def integer(name, default, maximum):
    # Absent settings use the default. A present but empty, malformed or
    # out-of-range value fails closed: suppressions stay unverified.
    global policy_error
    value = os.environ.get(name, str(default))
    if not re.fullmatch(r"[0-9]+", value) or not 1 <= int(value) <= maximum:
        config_gaps.append(f"{name} must be between 1 and {maximum}; using {default} for the report")
        policy_error = policy_error or f"Invalid {name} runner policy; suppressions cannot be verified"
        return default
    return int(value)


def timestamp(value):
    if not isinstance(value, str):
        raise ValueError("missing activity timestamp")
    parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None or parsed > now + dt.timedelta(minutes=5):
        raise ValueError("invalid activity timestamp")
    return parsed


def recent(value, days):
    return now - timestamp(value) <= dt.timedelta(days=days)


def api(endpoint):
    global requests
    if endpoint in cache:
        return cache[endpoint]
    if requests >= 24 or time.monotonic() - started >= 120:
        raise ValueError("host verification budget exhausted")
    requests += 1
    if forge == "github":
        command = ["gh", "api", "--hostname", urlsplit(origin).netloc, endpoint]
        curl_config = None
    else:
        # Keep GITLAB_TOKEN out of argv (readable in /proc). File-based curl
        # config matches the gitlab skill recipe: header never lands in ps.
        curl_config = tempfile.NamedTemporaryFile("w", delete=False)
        try:
            curl_config.write('header = "PRIVATE-TOKEN: '
                              + os.environ.get("GITLAB_TOKEN", "").replace("\\", "\\\\").replace('"', '\\"')
                              + '"\n')
            curl_config.close()
            command = ["curl", "--fail", "--silent", "--show-error",
                       "--connect-timeout", "5", "--max-time", "10",
                       "--max-filesize", "262144", "-K", curl_config.name,
                       origin + "/api/v4/" + endpoint]
        except Exception:
            Path(curl_config.name).unlink(missing_ok=True)
            raise
    # Never follow a model-provided URL with host credentials. Endpoints are
    # constructed below from validated repository, number and pinned path.
    with tempfile.TemporaryFile() as output:
        try:
            completed = subprocess.run(command, stdout=output, stderr=subprocess.DEVNULL,
                                       timeout=min(12, max(1, 120 - (time.monotonic() - started))),
                                       check=False)
            if completed.returncode or output.tell() > 262144:
                raise ValueError("governing link unreadable or response too large")
            output.seek(0)
            value = json.load(output)
            if not isinstance(value, dict):
                raise ValueError("unexpected forge response")
        except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as error:
            raise ValueError("governing link could not be verified") from error
        finally:
            if curl_config is not None:
                Path(curl_config.name).unlink(missing_ok=True)
    cache[endpoint] = value
    return value


def text_field(item, name, limit):
    value = item.get(name)
    if not isinstance(value, str) or not value.strip() or len(value) > limit:
        raise ValueError(f"missing or invalid {name}")
    return value.strip()


def gitlab_issue_url(value):
    # The issues API may use either route for the same issue. Keep the
    # repository, origin and query intact for the identity check.
    parsed = urlsplit(value)
    path = re.sub(r"/-/work_items/([1-9][0-9]*)\Z", r"/-/issues/\1", parsed.path)
    return parsed._replace(path=path).geturl()


def default_port(scheme):
    scheme = (scheme or "").lower()
    if scheme == "https":
        return 443
    if scheme == "http":
        return 80
    return None


def origin_key(value):
    parsed = urlsplit(value)
    scheme = (parsed.scheme or "").lower()
    return scheme, parsed.hostname or "", parsed.port or default_port(scheme)


def same_origin(left, right):
    return origin_key(left) == origin_key(right)


def strip_repo_prefix(path, repo):
    # GitHub and GitLab match owner, group and repository segments without
    # regard to case. The rest (numbers, git file paths) must match exactly.
    # Only ASCII is case-folded, so a Unicode look-alike cannot match.
    prefix = "/" + repo + "/"
    head = path[:len(prefix)]
    if not head.isascii() or head.lower() != prefix.lower():
        return None
    return path[len(prefix):]


def same_resource_url(left, right, repo):
    a, b = urlsplit(left), urlsplit(right)
    rest = strip_repo_prefix(a.path, repo)
    return (same_origin(left, right) and rest is not None and
            rest == strip_repo_prefix(b.path, repo) and a.query == b.query)


def repo_relative_path(url, trusted_origin, repo):
    parsed = urlsplit(url)
    if not same_origin(url, trusted_origin):
        raise ValueError("governing link host or repository does not match target_repo")
    rest = strip_repo_prefix(parsed.path, repo)
    if rest is None:
        raise ValueError("governing link host or repository does not match target_repo")
    return rest


def check_link(link, finding):
    if not isinstance(link, dict):
        raise ValueError("invalid governing link")
    url = text_field(link, "url", 1024)
    if len(quote(url, safe=":/?.=&%_-").encode()) > 512:
        raise ValueError("governing URL exceeds the report link budget")
    kind = link.get("kind")
    repo = finding["target_repo"]
    gitlab_issue = forge == "gitlab" and kind == "issue"
    if gitlab_issue:
        url = gitlab_issue_url(url)
    path = repo_relative_path(url, origin, repo)
    prefix = "" if forge == "github" else "-/"
    pr_path = "pull" if forge == "github" else "merge_requests"
    resource = "issues" if kind == "issue" else pr_path
    if kind in ("open_pr", "merged_pr", "issue"):
        match = re.fullmatch(re.escape(prefix + resource) + r"/([1-9][0-9]*)", path)
        if not match:
            raise ValueError("governing link kind does not match URL")
        number = match[1]
        if forge == "github":
            endpoint = f"repos/{repo}/{'issues' if kind == 'issue' else 'pulls'}/{number}"
        else:
            endpoint = f"projects/{quote(repo, safe='')}/{resource}/{number}"
        data = api(endpoint)
        if gitlab_issue and isinstance(data.get("web_url"), str):
            data = {**data, "web_url": gitlab_issue_url(data["web_url"])}
        returned = data.get("html_url" if forge == "github" else "web_url")
        if not isinstance(returned, str) or not same_resource_url(returned, url, repo):
            raise ValueError("forge response identity does not match governing link")
        if kind == "issue" and "pull_request" in data:
            raise ValueError("issue link resolves to a pull request")
        if kind == "merged_pr":
            merged = data.get("merged_at")
            if not recent(merged, doc_days):
                raise ValueError("merged implementation is outside the recent window")
            if timestamp(finding.get("observed_at")) > timestamp(merged):
                raise ValueError("finding recurred after the implementation merged")
        elif data.get("state") not in ("open", "opened") or not recent(data.get("updated_at"), pr_days):
            raise ValueError("governing work is closed or stale")
        return True
    if kind not in ("adr", "problem_doc"):
        raise ValueError("unknown governing link kind")
    match = re.fullmatch(re.escape(prefix + "blob/") + r"([0-9a-f]{40})/(.+)", path)
    if not match:
        raise ValueError("architecture link must pin a full commit SHA")
    ref, doc_path = match.groups()
    if any(part in ("", ".", "..") for part in doc_path.split("/")) or not any(
            doc_path.startswith(root + "/") for root in doc_paths):
        raise ValueError("document is outside configured architecture paths")
    if forge == "github":
        data = api(f"repos/{repo}/contents/{quote(doc_path, safe='/')}?ref={ref}")
        if data.get("type") != "file" or data.get("path") != doc_path:
            raise ValueError("architecture link does not resolve to a file")
    else:
        data = api(f"projects/{quote(repo, safe='')}/repository/files/{quote(doc_path, safe='')}?ref={ref}")
        if data.get("file_path") != doc_path:
            raise ValueError("architecture link does not resolve to a file")
    # An architecture document alone is not evidence of unfinished work.
    return False


report = {"covered": [], "supporting_evidence": [], "unverified": [], "read_gaps": []}
pr_days = integer("RETRO_INFLIGHT_PR_FRESHNESS_DAYS", 30, 3650)
doc_days = integer("RETRO_ARCH_DOC_WINDOW_DAYS", 90, 3650)
max_candidates = integer("RETRO_INFLIGHT_MAX_CANDIDATES", 6, 12)
doc_paths = [part.strip().rstrip("/") for part in os.environ.get(
    "RETRO_ARCH_DOC_PATHS", "docs/ADRs,docs/problems").split(",") if part.strip()]
if any(not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", root) or
       any(part in (".", "..") for part in root.split("/")) for root in doc_paths):
    config_gaps.append("Invalid RETRO_ARCH_DOC_PATHS; using docs/ADRs,docs/problems for the report")
    policy_error = policy_error or "Invalid RETRO_ARCH_DOC_PATHS runner policy; suppressions cannot be verified"
    doc_paths = ["docs/ADRs", "docs/problems"]
report["read_gaps"].extend(config_gaps)
report["policy"] = {"pr_freshness_days": pr_days, "arch_doc_window_days": doc_days,
                    "max_candidates": max_candidates, "arch_doc_paths": doc_paths}
receipt = result.get("in_flight_check")
if not isinstance(receipt, dict):
    policy_error = policy_error or "Missing or malformed in_flight_check policy receipt"
if receipt is not None:
    if not isinstance(receipt, dict):
        report["read_gaps"].append("Malformed in_flight_check receipt")
    else:
        gaps = receipt.get("read_gaps", [])
        if isinstance(gaps, list):
            report["read_gaps"].extend(str(gap)[:512] for gap in gaps[:8])
        else:
            report["read_gaps"].append("Malformed read_gaps receipt")
        if receipt.get("budget_exhausted") is True:
            report["read_gaps"].append("Sandbox retrieval budget exhausted; coverage is incomplete")
        report["agent_reported"] = {key: receipt[key] for key in (
            "candidates_scanned", "candidates_inspected", "requests")
            if type(receipt.get(key)) is int and 0 <= receipt[key] <= 10000}
        if json.dumps(receipt.get("policy"), sort_keys=True) != json.dumps(report["policy"], sort_keys=True):
            policy_error = policy_error or "Sandbox policy receipt is missing or differs from runner policy; configure both env sections identically"
findings = result.get("suppressed_findings", [])
if not isinstance(findings, list):
    report["unverified"].append({"title": "suppressed_findings", "reason": "Expected an array; inspect agent-result.json"})
    findings = []
if len(findings) > max_candidates:
    report["unverified"].append({"title": "Additional findings", "count": len(findings) - max_candidates,
                                 "reason": f"{len(findings) - max_candidates} entries exceed the run-wide limit; inspect agent-result.json"})
for index, finding in enumerate(findings[:max_candidates]):
    title = f"Finding {index + 1}"
    try:
        if not isinstance(finding, dict):
            raise ValueError("finding is not an object")
        title = text_field(finding, "title", 256)
        repo = text_field(finding, "target_repo", 256)
        if not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+", repo) or any(
                part in (".", "..") for part in repo.split("/")):
            raise ValueError("invalid target_repo")
        disposition = finding.get("disposition")
        if disposition not in ("covered", "supporting_evidence"):
            raise ValueError("invalid disposition")
        reason = text_field(finding, "overlap_reason", 2048)
        evidence = text_field(finding, "evidence_summary", 2048)
        if len(reason) < 10 or len(evidence) < 10:
            raise ValueError("concrete overlap reason and evidence are required")
        links = finding.get("governing_links")
        if not isinstance(links, list) or not 1 <= len(links) <= 4:
            raise ValueError("one to four direct governing links are required")
        if policy_error:
            raise ValueError(policy_error)
        # Do not short-circuit: every supplied link must resolve correctly.
        verified = [check_link(link, finding) for link in links]
        if not any(verified):
            raise ValueError("architecture-only suppression lacks active linked implementation")
        if any(link["kind"] in ("adr", "problem_doc") for link in links) and not any(
                link["kind"] in ("open_pr", "issue") for link in links):
            raise ValueError("architecture suppression requires open linked implementation")
        report[disposition].append({"title": title, "target_repo": repo,
                                    "governing_links": [{"url": link["url"], "kind": link["kind"]} for link in links],
                                    "overlap_reason": reason,
                                    "evidence_summary": evidence})
    except (ValueError, TypeError, OverflowError) as error:
        pending = {"title": title, "reason": str(error)}
        # Preserve the observation even when the API is inaccessible. These
        # fields are explicitly unverified, not links the host vouched for.
        if isinstance(finding, dict):
            for key in ("target_repo", "overlap_reason", "evidence_summary", "observed_at"):
                if isinstance(finding.get(key), str):
                    pending[key] = finding[key][:2048]
            if isinstance(finding.get("governing_links"), list):
                pending["governing_links"] = [
                    {key: link[key][:512] for key in ("url", "kind") if isinstance(link.get(key), str)}
                    for link in finding["governing_links"][:4] if isinstance(link, dict)]
        report["unverified"].append(pending)
report["verification_requests"] = requests
Path("retro-inflight-report.json").write_text(json.dumps(report, indent=2) + "\n")


def markdown(value, limit):
    # Keep each entry readable and bounded even with hostile Markdown/control
    # text. Complete reasons remain in the JSON report and original output.
    value = re.sub(r"[\x00-\x1f\x7f]", " ", value)
    value = re.sub(r"([\\`*_{}\[\]()<>#!|])", r"\\\1", value)
    encoded = value.encode(errors="replace")
    return encoded[:limit].decode(errors="ignore") + ("…" if len(encoded) > limit else "")


lines = []
for disposition, heading in (("covered", "Covered by in-flight or existing work (not filed)"),
                             ("supporting_evidence", "Supporting evidence (not filed)")):
    if report[disposition]:
        lines.extend(["### " + heading, ""])
        for finding in report[disposition]:
            lines.append("- **" + markdown(finding["title"], 96) + "** — " +
                         markdown(finding["overlap_reason"], 160) + " Evidence: " +
                         markdown(finding["evidence_summary"], 160))
            link = finding["governing_links"][0]
            lines.append("  [" + link["kind"] + "](" + quote(link["url"], safe=":/?.=&%_-") + ")" +
                         (" (additional governing links in the report)" if len(finding["governing_links"]) > 1 else ""))
        lines.append("")
for key, heading in (("unverified", "Unverified suppressions — needs review"),
                     ("read_gaps", "In-flight search gaps")):
    if report[key]:
        lines.extend(["### " + heading, ""])
        for entry in report[key]:
            message = (entry["title"] + ": " + entry["reason"]) if isinstance(entry, dict) else entry
            lines.append("- " + markdown(message, 200))
        lines.append("")
if lines:
    lines.append("Full findings and evidence: `retro-inflight-report.json` and `agent-result.json` in the run output. "
                 "Coverage is agent judgment; link identity and freshness are checked on the host.")
Path("retro-inflight-summary.md").write_text("\n".join(lines) + ("\n" if lines else ""))
# JSON is one physical log line; model text cannot inject workflow commands.
print("RETRO_INFLIGHT_REPORT=" + json.dumps(report, ensure_ascii=True, separators=(",", ":")))
PY
}

retro_outcome_metrics() {
  local exit_status="$1"
  # Metrics are emitted even when comment publication fails. They are local
  # run output + logs, not part of fullsend's metadata-only artifact allowlist.
  python3 - "${exit_status}" "${PROPOSAL_COUNT:-0}" "${FILED_COUNT:-0}" \
    "${FILTERED_COUNT:-0}" "${EXISTING_COUNT:-0}" "${FAILED_COUNT:-0}" \
    "${ALLOWLIST_COUNT:-0}" "${RECEIPT_COUNT:-0}" "${INFLIGHT_COUNT:-0}" \
    "${SUMMARY_ONLY_COUNT:-0}" <<'PY' || true
import json
from pathlib import Path
import sys


def read_object(path):
    try:
        value = json.loads(Path(path).read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


report = read_object("retro-inflight-report.json")
metrics = read_object("metrics.json")
outcome = dict(zip(("post_exit_status", "proposals_emitted", "proposals_filed",
                    "proposals_filtered_evidence_title", "proposals_existing",
                    "proposals_failed", "proposals_skipped_allowlist",
                    "proposals_skipped_receipt", "proposals_skipped_inflight",
                    "proposals_summary_only"),
                   map(int, sys.argv[1:])))
for key in ("covered", "supporting_evidence", "unverified"):
    outcome["suppressed_" + key] = sum(entry.get("count", 1) for entry in report.get(key, []))
outcome["verification_requests"] = report.get("verification_requests", 0)
outcome["agent_reported"] = report.get("agent_reported", {})
outcome["read_gap_count"] = len(report.get("read_gaps", []))
outcome["policy"] = report.get("policy", {})
outcome["run_metrics"] = {"present": bool(metrics)}
for key in ("total_cost_usd", "num_turns", "tool_calls", "token_usage", "per_model_usage"):
    if key in metrics:
        outcome["run_metrics"][key] = metrics[key]
Path("retro-outcome-metrics.json").write_text(json.dumps(outcome, indent=2) + "\n")
print("RETRO_OUTCOME_METRICS=" + json.dumps(outcome, separators=(",", ":")))
PY
}
