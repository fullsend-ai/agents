#!/usr/bin/env bash
# Test host-side retro evidence checks against controlled forge responses.
# No real GitHub/GitLab requests or fixture timestamps are needed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/retro-inflight.lib.sh
source "${SCRIPT_DIR}/lib/retro-inflight.lib.sh"

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT
mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/mock-api" <<'PY'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
if Path(sys.argv[0]).name == "gh":
    assert args[:3] == ["api", "--hostname", "github.com"], args
    endpoint = args[3]
    assert len(args) == 4, args
else:
    assert "--request" not in args and "--location" not in args, args
    # Token must ride in a -K config file, never as a PRIVATE-TOKEN argv header.
    assert "-K" in args, args
    assert not any(arg.startswith("PRIVATE-TOKEN:") for arg in args), args
    endpoint = args[-1].split("https://gitlab.com/api/v4/", 1)[1]
with Path("api-calls.jsonl").open("a") as stream:
    stream.write(json.dumps(endpoint) + "\n")
response = json.loads(Path(os.environ["API_FIXTURE"]).read_text()).get(endpoint)
if response is None:
    print("HTTP 404", file=sys.stderr)
    sys.exit(1)
if "error" in response:
    print("HTTP " + str(response["error"]), file=sys.stderr)
    sys.exit(1)
print(json.dumps(response))
PY
cp "${TEST_ROOT}/bin/mock-api" "${TEST_ROOT}/bin/gh"
cp "${TEST_ROOT}/bin/mock-api" "${TEST_ROOT}/bin/curl"
chmod +x "${TEST_ROOT}/bin/gh" "${TEST_ROOT}/bin/curl"
export PATH="${TEST_ROOT}/bin:${PATH}"

# Generate stable ages from this test's UTC clock. Backdating a commit would
# not control the updated_at/merged_at values that the forge actually returns.
python3 - "${TEST_ROOT}" <<'PY'
import copy
import datetime as dt
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
now = dt.datetime.now(dt.timezone.utc)
stamp = lambda days: (now - dt.timedelta(days=days)).isoformat()
sha = "a" * 40
policy = {"pr_freshness_days": 30, "arch_doc_window_days": 90,
          "max_candidates": 6, "arch_doc_paths": ["docs/ADRs", "docs/problems"]}
receipt = {"policy": policy, "repos_checked": ["org/repo"], "candidates_scanned": 4,
           "candidates_inspected": 1, "requests": 3, "read_gaps": [], "budget_exhausted": False}
finding = {"title": "Dispatch failure", "target_repo": "org/repo", "disposition": "covered",
           "governing_links": [{"url": "https://github.com/org/repo/pull/42", "kind": "open_pr"}],
           "overlap_reason": "The active implementation replaces the failing dispatch path.",
           "evidence_summary": "The patch includes a regression test for this observed failure."}
base = {"summary": "Retrospective summary", "proposals": [], "suppressed_findings": [finding],
        "in_flight_check": receipt}
pr = {"html_url": finding["governing_links"][0]["url"], "state": "open", "updated_at": stamp(1)}
api_base = {"repos/org/repo/pulls/42": pr}


def case(name, result=None, api=None, covered=0, supporting=0, unverified=0,
         requests=0, reason="", forge="github", gaps=0, maximum=6, settings=None,
         expected_policy=None, unverified_count=None, preserved=None):
    directory = root / name
    directory.mkdir()
    (directory / "result.json").write_text(json.dumps(base if result is None else result))
    (directory / "api.json").write_text(json.dumps(api_base if api is None else api))
    (directory / "expected.json").write_text(json.dumps({
        "covered": covered, "supporting_evidence": supporting, "unverified": unverified,
        "verification_requests": requests, "reason": reason, "forge": forge,
        "read_gaps": gaps,
        "settings": settings if settings is not None else {
            "RETRO_INFLIGHT_PR_FRESHNESS_DAYS": "30", "RETRO_ARCH_DOC_WINDOW_DAYS": "90",
            "RETRO_INFLIGHT_MAX_CANDIDATES": str(maximum),
            "RETRO_ARCH_DOC_PATHS": "docs/ADRs,docs/problems"},
        "policy": expected_policy if expected_policy is not None else {**policy, "max_candidates": maximum},
        "unverified_count": unverified if unverified_count is None else unverified_count,
        "preserved": preserved}))


case("covered", covered=1, requests=1)
case("unset-policy-defaults", covered=1, requests=1, settings={})
extra_link = copy.deepcopy(base)
extra_link["suppressed_findings"][0]["governing_links"][0]["unexpected"] = "x" * 100000
case("strip-link-extra-fields", extra_link, covered=1, requests=1)
for name, update, reason in (
        ("stale", {"updated_at": stamp(31)}, "stale"),
        ("future", {"updated_at": stamp(-1)}, "timestamp"),
        ("closed", {"state": "closed"}, "closed"),
        ("wrong-identity", {"html_url": "https://github.com/org/other/pull/42"}, "identity")):
    changed = {"repos/org/repo/pulls/42": {**pr, **update}}
    case(name, api=changed, unverified=1, requests=1, reason=reason)
case("nonexistent", api={}, unverified=1, requests=1, reason="unreadable")
case("forbidden", api={"repos/org/repo/pulls/42": {"error": 403}}, unverified=1,
     requests=1, reason="unreadable")
wrong_repo = copy.deepcopy(base)
wrong_repo["suppressed_findings"][0]["governing_links"][0]["url"] = "https://github.com/other/repo/pull/42"
case("wrong-repository", wrong_repo, unverified=1, reason="repository")
wrong_kind = copy.deepcopy(base)
wrong_kind["suppressed_findings"][0]["governing_links"][0]["kind"] = "issue"
case("wrong-kind", wrong_kind, unverified=1, reason="kind")
malformed = copy.deepcopy(base)
malformed["suppressed_findings"].append(None)
case("malformed-sibling", malformed, covered=1, unverified=1, requests=1, reason="object")
malformed = copy.deepcopy(base)
malformed["suppressed_findings"] = "not an array"
case("malformed-container", malformed, unverified=1, reason="array")
for name, value in (("missing-receipt", None), ("malformed-receipt", [])):
    bad_receipt = copy.deepcopy(base)
    if value is None:
        del bad_receipt["in_flight_check"]
    else:
        bad_receipt["in_flight_check"] = value
    case(name, bad_receipt, unverified=1, reason="receipt", gaps=int(value is not None))
mismatch = copy.deepcopy(base)
mismatch["in_flight_check"]["policy"]["pr_freshness_days"] = 365
case("policy-mismatch", mismatch, unverified=1, reason="policy")
for name in ("no-match", "orthogonal"):
    unmatched = copy.deepcopy(base)
    unmatched["suppressed_findings"] = []
    if name == "orthogonal":
        unmatched["proposals"] = [{"orthogonal_rationale": "Independent parser failure."}]
    case(name, unmatched)
no_fields = {"summary": "Legacy summary", "proposals": []}
case("legacy", no_fields)
gaps = copy.deepcopy(base)
gaps["suppressed_findings"] = []
gaps["in_flight_check"]["read_gaps"] = ["Repository could not be read"]
gaps["in_flight_check"]["budget_exhausted"] = True
case("search-gaps", gaps, gaps=2)

architecture = copy.deepcopy(base)
architecture["suppressed_findings"][0]["disposition"] = "supporting_evidence"
architecture["suppressed_findings"][0]["governing_links"] = [
    {"url": f"https://github.com/org/repo/blob/{sha}/docs/ADRs/0098.md", "kind": "adr"},
    {"url": "https://github.com/org/repo/issues/12", "kind": "issue"}]
arch_api = {f"repos/org/repo/contents/docs/ADRs/0098.md?ref={sha}":
            {"type": "file", "path": "docs/ADRs/0098.md"},
            "repos/org/repo/issues/12": {"html_url": "https://github.com/org/repo/issues/12",
                                       "state": "open", "updated_at": stamp(2)}}
case("supporting-adr", architecture, arch_api, supporting=1, requests=2)
for name, path_setting in (("absolute", "/docs/ADRs"), ("parent", "docs/../ADRs"),
                           ("empty-segment", "docs//ADRs")):
    case("invalid-path-" + name, architecture, arch_api, unverified=1, gaps=1, reason="runner policy",
         settings={"RETRO_ARCH_DOC_PATHS": path_setting})
disabled = copy.deepcopy(architecture)
disabled["in_flight_check"]["policy"]["arch_doc_paths"] = []
case("disabled-doc-paths", disabled, arch_api, unverified=1, reason="configured architecture paths",
     settings={"RETRO_ARCH_DOC_PATHS": ""}, expected_policy={**policy, "arch_doc_paths": []})
custom_policy = {"pr_freshness_days": 60, "arch_doc_window_days": 120, "max_candidates": 4,
                 "arch_doc_paths": ["architecture", "design/problems"]}
custom_settings = {"RETRO_INFLIGHT_PR_FRESHNESS_DAYS": "60", "RETRO_ARCH_DOC_WINDOW_DAYS": "120",
                   "RETRO_INFLIGHT_MAX_CANDIDATES": "4", "RETRO_ARCH_DOC_PATHS": "architecture/, design/problems/"}
custom = copy.deepcopy(architecture)
custom["in_flight_check"]["policy"] = custom_policy
custom["suppressed_findings"][0]["governing_links"][0]["url"] = f"https://github.com/org/repo/blob/{sha}/architecture/0098.md"
custom_api = {f"repos/org/repo/contents/architecture/0098.md?ref={sha}":
              {"type": "file", "path": "architecture/0098.md"},
              "repos/org/repo/issues/12": {**arch_api["repos/org/repo/issues/12"], "updated_at": stamp(45)}}
case("matched-custom-policy", custom, custom_api, supporting=1, requests=2,
     settings=custom_settings, expected_policy=custom_policy)
for setting, value in (("RETRO_INFLIGHT_PR_FRESHNESS_DAYS", "0"),
                       ("RETRO_ARCH_DOC_WINDOW_DAYS", "bad"),
                       ("RETRO_INFLIGHT_MAX_CANDIDATES", "13"),
                       ("RETRO_INFLIGHT_PR_FRESHNESS_DAYS", ""),
                       ("RETRO_ARCH_DOC_WINDOW_DAYS", " 5")):
    case("invalid-" + setting.lower() + "-" + (value.strip() or "empty"), unverified=1, gaps=1,
         reason="runner policy", settings={setting: value})
per_setting = copy.deepcopy(base)
per_setting["in_flight_check"]["policy"] = {**custom_policy, "pr_freshness_days": 30}
case("invalid-setting-keeps-valid-settings", per_setting, unverified=1, gaps=1, reason="runner policy",
     settings={**custom_settings, "RETRO_INFLIGHT_PR_FRESHNESS_DAYS": "3651"},
     expected_policy=per_setting["in_flight_check"]["policy"])
upper = copy.deepcopy(base)
upper["in_flight_check"]["policy"] = {**policy, "pr_freshness_days": 3650, "arch_doc_window_days": 3650}
case("maximum-freshness-windows", upper, {"repos/org/repo/pulls/42": {**pr, "updated_at": stamp(1000)}},
     covered=1, requests=1, settings={"RETRO_INFLIGHT_PR_FRESHNESS_DAYS": "3650", "RETRO_ARCH_DOC_WINDOW_DAYS": "3650"},
     expected_policy=upper["in_flight_check"]["policy"])
boolean_policy = copy.deepcopy(base)
boolean_policy["in_flight_check"]["policy"]["pr_freshness_days"] = True
case("boolean-policy-is-not-integer", boolean_policy, unverified=1, reason="policy",
     settings={"RETRO_INFLIGHT_PR_FRESHNESS_DAYS": "1"}, expected_policy={**policy, "pr_freshness_days": 1})
preserve = copy.deepcopy(base)
preserve["suppressed_findings"][0].update({"overlap_reason": "reason " * 1000, "evidence_summary": "evidence " * 1000,
                                         "observed_at": "2026-01-01T00:00:00Z"})
preserve["suppressed_findings"][0]["governing_links"] = [
    {"url": "https://example.invalid/" + "x" * 1000, "kind": "open_pr", "unexpected": "ignored"} for _ in range(8)]
case("preserve-bounded-unverified-evidence", preserve, unverified=1, reason="overlap_reason",
     preserved=preserve["suppressed_findings"][0])
architecture_only = copy.deepcopy(architecture)
architecture_only["suppressed_findings"][0]["governing_links"].pop()
case("architecture-alone", architecture_only, arch_api, unverified=1, requests=1, reason="architecture-only")
architecture_merged = copy.deepcopy(architecture)
architecture_merged["suppressed_findings"][0]["governing_links"][1] = {
    "url": "https://github.com/org/repo/pull/42", "kind": "merged_pr"}
architecture_merged["suppressed_findings"][0]["observed_at"] = stamp(5)
architecture_merged_api = {
    **arch_api, "repos/org/repo/pulls/42": {**pr, "state": "closed", "merged_at": stamp(3)}}
case("architecture-with-merged-only", architecture_merged, architecture_merged_api,
     unverified=1, requests=2, reason="requires open linked implementation")
issue_is_pr = copy.deepcopy(arch_api)
issue_is_pr["repos/org/repo/issues/12"]["pull_request"] = {}
case("issue-is-pr", architecture, issue_is_pr, unverified=1, requests=2, reason="pull request")
for name, observed, merged_age, accepted in (
        ("merged-covers", stamp(5), 3, True),
        ("merged-regression", stamp(1), 3, False),
        ("merged-missing-observation", None, 3, False),
        ("merged-too-old", stamp(100), 95, False)):
    merged_result = copy.deepcopy(base)
    merged_result["suppressed_findings"][0]["governing_links"][0]["kind"] = "merged_pr"
    if observed is not None:
        merged_result["suppressed_findings"][0]["observed_at"] = observed
    merged_api = {"repos/org/repo/pulls/42": {**pr, "state": "closed", "merged_at": stamp(merged_age)}}
    case(name, merged_result, merged_api, covered=int(accepted), unverified=int(not accepted), requests=1)
custom_merged = copy.deepcopy(base)
custom_merged["in_flight_check"]["policy"]["arch_doc_window_days"] = 120
custom_merged["suppressed_findings"][0]["governing_links"][0]["kind"] = "merged_pr"
custom_merged["suppressed_findings"][0]["observed_at"] = stamp(101)
case("matched-custom-merge-window", custom_merged,
     {"repos/org/repo/pulls/42": {**pr, "state": "closed", "merged_at": stamp(100)}}, covered=1, requests=1,
     settings={"RETRO_ARCH_DOC_WINDOW_DAYS": "120"}, expected_policy={**policy, "arch_doc_window_days": 120})

cached = copy.deepcopy(base)
cached["suppressed_findings"] *= 2
case("shared-link-cache", cached, covered=2, requests=1)
limited = copy.deepcopy(base)
limited["suppressed_findings"] *= 7
case("candidate-limit", limited, covered=6, unverified=1, requests=1, reason="run-wide limit")
overflow = copy.deepcopy(base)
overflow["suppressed_findings"] *= 10
case("candidate-overflow-count", overflow, covered=6, unverified=1, requests=1,
     reason="run-wide limit", unverified_count=4)
budget = copy.deepcopy(base)
budget["in_flight_check"]["policy"]["max_candidates"] = 12
budget["suppressed_findings"] = []
budget_api = {}
for number in range(12):
    item = copy.deepcopy(finding)
    item["governing_links"] = []
    for offset in range(4):
        identifier = number * 4 + offset + 1
        url = f"https://github.com/org/repo/pull/{identifier}"
        item["governing_links"].append({"url": url, "kind": "open_pr"})
        budget_api[f"repos/org/repo/pulls/{identifier}"] = {**pr, "html_url": url}
    budget["suppressed_findings"].append(item)
case("request-budget", budget, budget_api, covered=6, unverified=6, requests=24,
     reason="budget exhausted", maximum=12)

gitlab = copy.deepcopy(base)
gitlab["suppressed_findings"][0]["target_repo"] = "group/subgroup/repo"
gitlab_url = "https://gitlab.com/group/subgroup/repo/-/merge_requests/42"
gitlab["suppressed_findings"][0]["governing_links"][0]["url"] = gitlab_url
gitlab_api = {"projects/group%2Fsubgroup%2Frepo/merge_requests/42":
              {"web_url": gitlab_url, "state": "opened", "updated_at": stamp(1)}}
case("gitlab-nested-project", gitlab, gitlab_api, covered=1, requests=1, forge="gitlab")
# GitLab serves an issue at both /-/issues/<iid> and /-/work_items/<iid>; the
# API keeps the issues endpoint and may return either form as web_url.
gitlab_issue_endpoint = "projects/group%2Fsubgroup%2Frepo/issues/12"
for name, link_kind, web_kind in (("gitlab-work-item-link", "work_items", "issues"),
                                  ("gitlab-work-item-web-url", "issues", "work_items"),
                                  ("gitlab-work-item-both", "work_items", "work_items")):
    item = copy.deepcopy(gitlab)
    item["suppressed_findings"][0]["governing_links"] = [
        {"url": f"https://gitlab.com/group/subgroup/repo/-/{link_kind}/12", "kind": "issue"}]
    item_api = {gitlab_issue_endpoint: {
        "web_url": f"https://gitlab.com/group/subgroup/repo/-/{web_kind}/12",
        "state": "opened", "updated_at": stamp(1)}}
    case(name, item, item_api, covered=1, requests=1, forge="gitlab")
work_item = copy.deepcopy(gitlab)
work_item["suppressed_findings"][0]["governing_links"] = [
    {"url": "https://gitlab.com/group/subgroup/repo/-/work_items/12", "kind": "issue"}]
for name, web_url in (("gitlab-work-item-other-project", "https://gitlab.com/group/other/-/issues/12"),
                      ("gitlab-work-item-other-origin", "https://gitlab.example.com/group/subgroup/repo/-/issues/12"),
                      ("gitlab-work-item-other-query", "https://gitlab.com/group/subgroup/repo/-/issues/12?foo=1"),
                      ("gitlab-work-item-other-iid", "https://gitlab.com/group/subgroup/repo/-/issues/13")):
    case(name, work_item, {gitlab_issue_endpoint: {"web_url": web_url, "state": "opened",
                                                    "updated_at": stamp(1)}},
         unverified=1, requests=1, forge="gitlab", reason="identity")
mr_work_item = copy.deepcopy(gitlab)
mr_work_item["suppressed_findings"][0]["governing_links"][0]["url"] = (
    "https://gitlab.com/group/subgroup/repo/-/work_items/42")
case("gitlab-work-item-not-merge-request", mr_work_item, gitlab_api, unverified=1, forge="gitlab", reason="kind")
mr_identity = {"projects/group%2Fsubgroup%2Frepo/merge_requests/42": {
    "web_url": "https://gitlab.com/group/subgroup/repo/-/work_items/42", "state": "opened",
    "updated_at": stamp(1)}}
case("gitlab-merge-request-no-work-item-equivalence", gitlab, mr_identity, unverified=1, requests=1,
     forge="gitlab", reason="identity")
github_work_item = copy.deepcopy(base)
github_work_item["suppressed_findings"][0]["governing_links"] = [
    {"url": "https://github.com/org/repo/-/work_items/12", "kind": "issue"}]
case("github-rejects-gitlab-work-item", github_work_item, unverified=1, reason="kind")
gitlab_host = copy.deepcopy(gitlab)
gitlab_host["suppressed_findings"][0]["governing_links"][0]["url"] = (
    "https://GitLab.com/group/subgroup/repo/-/merge_requests/42")
case("gitlab-host-case", gitlab_host, gitlab_api, covered=1, requests=1, forge="gitlab")
gitlab_api["projects/group%2Fsubgroup%2Frepo/merge_requests/42"]["updated_at"] = stamp(40)
case("gitlab-stale", gitlab, gitlab_api, unverified=1, requests=1, forge="gitlab", reason="stale")
gitlab_arch = copy.deepcopy(gitlab)
gitlab_arch["suppressed_findings"][0]["disposition"] = "supporting_evidence"
gitlab_arch["suppressed_findings"][0]["governing_links"] = [
    {"url": f"https://gitlab.com/group/subgroup/repo/-/blob/{sha}/docs/ADRs/0098.md", "kind": "adr"},
    {"url": "https://gitlab.com/group/subgroup/repo/-/issues/12", "kind": "issue"}]
gitlab_arch_api = {f"projects/group%2Fsubgroup%2Frepo/repository/files/docs%2FADRs%2F0098.md?ref={sha}":
                   {"file_path": "docs/ADRs/0098.md"},
                   "projects/group%2Fsubgroup%2Frepo/issues/12":
                   {"web_url": "https://gitlab.com/group/subgroup/repo/-/issues/12",
                    "state": "opened", "updated_at": stamp(1)}}
case("gitlab-supporting-adr", gitlab_arch, gitlab_arch_api, supporting=1, requests=2, forge="gitlab")

# Forges match owner, group and repository names without regard to case.
# Git file paths and resource numbers after the repository stay exact.
mixed = copy.deepcopy(base)
mixed["suppressed_findings"][0]["target_repo"] = "MyOrg/MyRepo"
mixed["suppressed_findings"][0]["governing_links"][0]["url"] = "https://github.com/MyOrg/MyRepo/pull/42"
case("repo-case-target-mixed", mixed, {"repos/MyOrg/MyRepo/pulls/42":
                                        {**pr, "html_url": "https://github.com/myorg/myrepo/pull/42"}},
     covered=1, requests=1)
lower = copy.deepcopy(base)
case("repo-case-target-lower", lower, {"repos/org/repo/pulls/42":
                                       {**pr, "html_url": "https://github.com/Org/Repo/pull/42"}},
     covered=1, requests=1)
mixed_arch = copy.deepcopy(architecture)
mixed_arch["suppressed_findings"][0]["target_repo"] = "MyOrg/MyRepo"
mixed_arch["suppressed_findings"][0]["governing_links"] = [
    {"url": f"https://github.com/myorg/myrepo/blob/{sha}/docs/ADRs/0098.md", "kind": "adr"},
    {"url": "https://github.com/myorg/myrepo/issues/12", "kind": "issue"}]
mixed_arch_api = {f"repos/MyOrg/MyRepo/contents/docs/ADRs/0098.md?ref={sha}":
                  {"type": "file", "path": "docs/ADRs/0098.md"},
                  "repos/MyOrg/MyRepo/issues/12": {"html_url": "https://github.com/MyOrg/MyRepo/issues/12",
                                                   "state": "open", "updated_at": stamp(2)}}
case("repo-case-supporting-adr", mixed_arch, mixed_arch_api, supporting=1, requests=2)
doc_case = copy.deepcopy(mixed_arch)
doc_case["suppressed_findings"][0]["governing_links"][0]["url"] = (
    f"https://github.com/myorg/myrepo/blob/{sha}/docs/ADRs/0098.MD")
doc_case_api = {**mixed_arch_api, f"repos/MyOrg/MyRepo/contents/docs/ADRs/0098.MD?ref={sha}":
                {"type": "file", "path": "docs/ADRs/0098.md"}}
case("repo-case-doc-path-exact", doc_case, doc_case_api, unverified=1, requests=1,
     reason="does not resolve to a file")
case("repo-case-number-exact", mixed, {"repos/MyOrg/MyRepo/pulls/42":
                                       {**pr, "html_url": "https://github.com/myorg/myrepo/pull/43"}},
     unverified=1, requests=1, reason="identity")
gitlab_mixed = copy.deepcopy(gitlab)
gitlab_mixed["suppressed_findings"][0]["target_repo"] = "Group/SubGroup/Repo"
gitlab_mixed_api = {"projects/Group%2FSubGroup%2FRepo/merge_requests/42":
                    {"web_url": gitlab_url, "state": "opened", "updated_at": stamp(1)}}
case("gitlab-repo-case", gitlab_mixed, gitlab_mixed_api, covered=1, requests=1, forge="gitlab")
gitlab_canonical = copy.deepcopy(gitlab)
gitlab_canonical_api = {"projects/group%2Fsubgroup%2Frepo/merge_requests/42":
                        {"web_url": "https://gitlab.com/Group/SubGroup/Repo/-/merge_requests/42",
                         "state": "opened", "updated_at": stamp(1)}}
case("gitlab-canonical-case", gitlab_canonical, gitlab_canonical_api, covered=1, requests=1, forge="gitlab")
PY

_github_server_url() { printf '%s\n' https://github.com; }
_gitlab_trusted_origin() { printf '%s\n' https://gitlab.com; }
export GITLAB_TOKEN=fixture-token

FAILURES=0
for expected in "${TEST_ROOT}"/*/expected.json; do
  case_dir=$(dirname "${expected}")
  export API_FIXTURE="${case_dir}/api.json"
  export FULLSEND_FORGE
  FULLSEND_FORGE=$(jq -r .forge "${expected}")
  for setting in RETRO_INFLIGHT_PR_FRESHNESS_DAYS RETRO_ARCH_DOC_WINDOW_DAYS \
    RETRO_INFLIGHT_MAX_CANDIDATES RETRO_ARCH_DOC_PATHS; do
    if jq -e --arg name "${setting}" '.settings | has($name)' "${expected}" >/dev/null; then
      export "${setting}=$(jq -r --arg name "${setting}" '.settings[$name]' "${expected}")"
    else
      unset "${setting}"
    fi
  done
  if ! (
    cd "${case_dir}"
    retro_inflight_report result.json > output.log
    retro_outcome_metrics 0 > outcome.log
    python3 - <<'PY'
import json
from pathlib import Path

expected = json.loads(Path("expected.json").read_text())
actual = json.loads(Path("retro-inflight-report.json").read_text())
outcome = json.loads(Path("retro-outcome-metrics.json").read_text())
for key in ("covered", "supporting_evidence", "unverified", "read_gaps"):
    assert len(actual[key]) == expected[key], (key, actual, expected)
assert actual["verification_requests"] == expected["verification_requests"], actual
assert actual["policy"] == expected["policy"], actual
assert outcome["suppressed_unverified"] == expected["unverified_count"], outcome
calls = Path("api-calls.jsonl")
assert (len(calls.read_text().splitlines()) if calls.exists() else 0) == expected["verification_requests"]
if expected["reason"]:
    assert expected["reason"] in json.dumps(actual["unverified"]), actual
summary = Path("retro-inflight-summary.md").read_text()
for item in actual["covered"] + actual["supporting_evidence"]:
    assert item["title"] in summary and item["overlap_reason"] in summary, summary
    assert item["governing_links"][0]["url"] in summary, summary
    if len(item["governing_links"]) > 1:
        assert "additional governing links in the report" in summary, summary
    assert all(set(link) == {"url", "kind"} for link in item["governing_links"]), item
if expected["preserved"]:
    retained = actual["unverified"][0]
    original = expected["preserved"]
    for key in ("target_repo", "overlap_reason", "evidence_summary", "observed_at"):
        assert retained[key] == original[key][:2048], retained
    assert retained["governing_links"] == [
        {key: link[key][:512] for key in ("url", "kind")} for link in original["governing_links"][:4]], retained
if actual["unverified"]:
    assert "Unverified suppressions" in summary, summary
assert Path("output.log").read_text().startswith("RETRO_INFLIGHT_REPORT="), "missing log report"
PY
  ); then
    echo "FAIL: retro-inflight-$(basename "${case_dir}")"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: retro-inflight-$(basename "${case_dir}")"
  fi
done

# Outcome counters survive missing/malformed runtime metrics and post failures.
for metrics_case in missing malformed nonobject empty valid; do
  if ! (
    cd "${TEST_ROOT}/covered"
    case "${metrics_case}" in
      missing) rm -f metrics.json ;;
      malformed) printf '{broken' > metrics.json ;;
      nonobject) printf '[1,2,3]' > metrics.json ;;
      empty) printf '{}' > metrics.json ;;
      valid) printf '%s\n' '{"total_cost_usd":0.25,"num_turns":3,"token_usage":{"input_tokens":123},"tool_calls":4,"per_model_usage":{"model":{"cost_usd":0.25}}}' > metrics.json ;;
    esac
    PROPOSAL_COUNT=3 FILED_COUNT=1 FILTERED_COUNT=1 EXISTING_COUNT=1 FAILED_COUNT=2 \
      ALLOWLIST_COUNT=3 RECEIPT_COUNT=4 INFLIGHT_COUNT=5 SUMMARY_ONLY_COUNT=7 \
      retro_outcome_metrics 1 > metrics.log
    python3 - "${metrics_case}" <<'PY'
import json
from pathlib import Path
import sys

result = json.loads(Path("retro-outcome-metrics.json").read_text())
assert result["post_exit_status"] == 1 and result["suppressed_covered"] == 1, result
assert [result[key] for key in ("proposals_emitted", "proposals_filed", "proposals_filtered_evidence_title",
                               "proposals_existing", "proposals_failed", "proposals_skipped_allowlist",
                               "proposals_skipped_receipt", "proposals_skipped_inflight",
                               "proposals_summary_only")] == [
    3, 1, 1, 1, 2, 3, 4, 5, 7], result
assert result["run_metrics"]["present"] == (sys.argv[1] == "valid"), result
if sys.argv[1] == "valid":
    assert result["run_metrics"]["total_cost_usd"] == 0.25, result
    assert result["run_metrics"]["token_usage"] == {"input_tokens": 123}, result
assert Path("metrics.log").read_text().startswith("RETRO_OUTCOME_METRICS="), result
PY
  ); then
    echo "FAIL: retro-inflight-metrics-${metrics_case}"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: retro-inflight-metrics-${metrics_case}"
  fi
done

if [[ "${FAILURES}" -ne 0 ]]; then
  echo "${FAILURES} retro in-flight test(s) failed"
  exit 1
fi
echo "All retro in-flight tests passed"
