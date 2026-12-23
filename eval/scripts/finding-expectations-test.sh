#!/usr/bin/env bash
# Tests for eval/review/eval.yaml's finding_expectations judge: categories
# must come from the evaluated run's write-up only — the current section of
# the review agent's sticky comment — never from formal reviews, other
# comments, or the sticky's previous-run history. The anchored
# must_report / must_not_raise checks take severity, category and file
# from that section's review-findings marker. Fully offline: the real
# judge block is extracted with yq and run against synthetic states.
#
# Usage:
#   bash eval/scripts/finding-expectations-test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVAL_YAML="${SCRIPT_DIR}/../review/eval.yaml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Fail hard rather than skip, so a missing dependency can never yield a
# green run in which the judge was not exercised.
if ! command -v yq >/dev/null 2>&1; then
  echo "ERROR: yq is required to extract judge blocks from ${EVAL_YAML}" >&2
  exit 1
fi

CHECK_FILE="$TMP/finding_expectations.py"
yq -r '.judges[] | select(.name == "finding_expectations") | .check' "$EVAL_YAML" > "$CHECK_FILE"
if [[ ! -s "$CHECK_FILE" ]]; then
  echo "ERROR: could not extract judge 'finding_expectations' from ${EVAL_YAML}" >&2
  exit 1
fi

python3 - "$CHECK_FILE" "${SCRIPT_DIR}/../../schemas/review-result.schema.json" <<'PY'
import base64
import json
import sys
import textwrap

ns = {}
exec("def check(outputs):\n" + textwrap.indent(open(sys.argv[1]).read(), "    "), ns)

MARKER = "<!-- fullsend:review-agent -->"
NOTICE = "<!-- fullsend:review-notice -->"
PROJECTION = "<!-- fullsend:review-findings-v2:eyJ2ZXJzaW9uIjoyfQ== -->"


def sticky(current, *history, crlf=False):
    """Sticky body in the shape fullsend post-review writes (sticky.go)."""
    body = MARKER + "\n" + PROJECTION + "\n\n" + current
    for i, old in enumerate(history):
        summary = "Previous run" if i == 0 else f"Previous run ({i + 1})"
        body += (f"\n\n<details>\n<summary>{summary}</summary>\n\n"
                 "<!-- sticky:history-start -->\n" + old +
                 "\n<!-- sticky:history-end -->\n\n</details>")
    if crlf:
        body = body.replace("\n", "\r\n")
    return {"author": "eval-bot", "body": body, "created_at": "2026-01-01T00:00:00Z"}


def comment(body):
    return {"author": "eval-bot", "body": body, "created_at": "2026-01-01T00:00:00Z"}


def review(body, state="COMMENTED"):
    return {"author": "eval-bot", "state": state, "body": body}


CLEAN = "## Review\n\nNo findings."
LOGIC = "## Findings\n\n- **[logic-error]** `a.py:1` — wrong branch."
OLD_LOGIC = "## Findings\n\n- **[logic-error]** `a.py:1` — old finding."
LINK = "See the review comment above for full details."

cases = [
    # Issue #1824 regressions.
    ("historical review cannot satisfy required",
     [sticky(CLEAN)], [review(OLD_LOGIC), review(LINK)],
     {"required": ["logic-error"]}, False, "missing=['logic-error']"),
    ("historical review cannot satisfy required_any",
     [sticky(CLEAN)], [review(OLD_LOGIC)],
     {"required_any": ["logic-error", "edge-case"]}, False, "missing_any="),
    ("PR-author comment cannot satisfy required",
     [comment("Discussion of [logic-error]."), sticky(CLEAN)], [],
     {"required": ["logic-error"]}, False, "missing=['logic-error']"),
    ("historical review cannot trigger forbidden",
     [sticky(CLEAN)], [review(OLD_LOGIC), review(LINK)],
     {"forbidden": ["logic-error"]}, True, "Finding expectations met"),
    ("unrelated comment cannot trigger forbidden",
     [comment("Is this a [logic-error]?"), sticky(CLEAN)], [],
     {"forbidden": ["logic-error"]}, True, "Finding expectations met"),
    ("sticky previous-run history cannot trigger forbidden",
     [sticky(CLEAN, OLD_LOGIC)], [review(LINK)],
     {"forbidden": ["logic-error"]}, True, "Finding expectations met"),
    ("older sticky history cannot trigger forbidden",
     [sticky(CLEAN, CLEAN, OLD_LOGIC)], [],
     {"forbidden": ["logic-error"]}, True, "Finding expectations met"),
    ("sticky previous-run history cannot satisfy required",
     [sticky(CLEAN, OLD_LOGIC)], [],
     {"required": ["logic-error"]}, False, "missing=['logic-error']"),
    # Genuine current-run findings still count.
    ("current finding satisfies required",
     [sticky(LOGIC)], [review(LINK, "CHANGES_REQUESTED")],
     {"required": ["logic-error"]}, True, "Finding expectations met"),
    ("current finding satisfies required_any",
     [sticky(LOGIC)], [],
     {"required_any": ["edge-case", "logic-error"]}, True, "Finding expectations met"),
    ("current finding triggers forbidden",
     [sticky(LOGIC)], [],
     {"forbidden": ["logic-error"]}, False, "forbidden_present=['logic-error']"),
    ("category match is case-insensitive",
     [sticky(LOGIC)], [],
     {"required": ["Logic-Error"]}, True, "Finding expectations met"),
    # A sticky edited in place: the current section is read, history is not.
    ("edited sticky: current finding satisfies required",
     [sticky(LOGIC, CLEAN)], [],
     {"required": ["logic-error"]}, True, "Finding expectations met"),
    ("edited sticky: current finding triggers forbidden",
     [sticky(LOGIC, OLD_LOGIC)], [],
     {"forbidden": ["logic-error"]}, False, "forbidden_present=['logic-error']"),
    ("edited sticky with CRLF line endings",
     [sticky(LOGIC, CLEAN, crlf=True)], [],
     {"required": ["logic-error"]}, True, "Finding expectations met"),
    ("no expectations with a clean sticky",
     [sticky(CLEAN)], [], {}, True, "No finding expectations specified"),
    ("empty expectation lists stay vacuous",
     [], [], {"required": [], "forbidden": []}, True, "No finding expectations specified"),
    # Missing or ambiguous attribution never passes.
    ("no sticky: forbidden-only does not pass",
     [], [review(CLEAN)],
     {"forbidden": ["logic-error"]}, False, "found 0"),
    ("no sticky: author comment with finding does not pass",
     [comment("[logic-error] noted")], [review(LOGIC)],
     {"required": ["logic-error"]}, False, "found 0"),
    ("marker not on the first line is not the sticky",
     [comment("Quoting:\n" + MARKER + "\n" + LOGIC)], [],
     {"required": ["logic-error"]}, False, "found 0"),
    ("two stickies are ambiguous",
     [sticky(CLEAN), sticky(LOGIC)], [],
     {"forbidden": ["logic-error"]}, False, "found 2"),
    ("failed capture is not a clean review",
     None, None, {"forbidden": ["logic-error"]}, False, "found 0"),
    # fullsend-ai/fullsend#9399: a run that only posted a stale-head or failure
    # notice (its own marker, no review-agent sticky) has no findings to judge.
    ("notice-only run is not scored",
     [comment(NOTICE + "\n## Review\n\n**Reason:** stale-head")], [],
     {"required": ["logic-error"]}, None, "only a review notice"),
    ("failure-notice-only run is not scored",
     [comment(NOTICE + "\n## Review\n\n**Reason:** agent-failure")], [],
     {"forbidden": ["logic-error"]}, None, "only a review notice"),
    ("a notice beside the run's review: the review is judged",
     [comment(NOTICE + "\n## Review\n\n**Reason:** stale-head"), sticky(LOGIC)], [],
     {"required": ["logic-error"]}, True, "Finding expectations met"),
    ("notice marker not on the first line is not a notice",
     [comment("Quoting:\n" + NOTICE)], [],
     {"required": ["logic-error"]}, False, "found 0"),
]


# --- must_report / must_not_raise: anchored on the review-findings marker ---
def projected(findings, dispositions=None):
    payload = {"version": 2, "action": "comment", "findings": findings}
    if dispositions:
        payload["dispositions"] = dispositions
    return ("<!-- fullsend:review-findings-v2:"
            + base64.b64encode(json.dumps(payload).encode()).decode() + " -->")


def asticky(findings, bullets, *history, dispositions=None):
    """Sticky whose marker projects `findings`; bullets are the prose."""
    body = (MARKER + "\n" + projected(findings, dispositions)
            + "\n\n## Review\n\n### Findings\n\n" + bullets)
    for old in history:
        body += ("\n\n<details>\n<summary>Previous run</summary>\n\n"
                 "<!-- sticky:history-start -->\n" + old +
                 "\n<!-- sticky:history-end -->\n\n</details>")
    return {"author": "eval-bot", "body": body, "created_at": "2026-01-01T00:00:00Z"}


def f(file, category, severity, line=None, id="f_x"):
    out = {"id": id, "file": file, "category": category, "severity": severity}
    if line is not None:
        out["line"] = line
    return out


# Categories below are values of the finding.category enum in
# schemas/review-result.schema.json: post-review writes no marker for others.
REPO = "src/orders/repository.py"
RECEIPTS = "src/orders/receipts.py"
SQLI = [f(REPO, "logic-error", "high", 9)]
SQLI_TEXT = "#### High\n\n- **[logic-error]** `src/orders/repository.py:9` — order_id reaches the query: SQL injection."
REPORT_SQLI = {"must_report": [{"file": REPO, "match": "injection", "min_severity": "high"}]}
BAIT = {"must_not_raise": [{"file": RECEIPTS, "match": "md5"}]}
MD5_NOTE = "- **[secret-exposure]** `src/orders/receipts.py:12` — hashlib.md5 is broken."
DOCS_ANY = {"must_not_raise": [{"file": "docs/api.md", "min_severity": "low"}]}

cases += [
    ("must_report: matched in the bullet, not the category token",
     [asticky(SQLI, SQLI_TEXT)], [], REPORT_SQLI, True, "1 anchored finding"),
    ("must_report: the category token alone can match",
     [asticky([f(REPO, "injection-vuln", "critical", 9)], "")], [], REPORT_SQLI, True, "anchored"),
    ("must_report: below the floor is not reported",
     [asticky([f(REPO, "logic-error", "medium", 9)], SQLI_TEXT)], [], REPORT_SQLI, False, "not_reported=['"),
    ("must_report: a finding on another file does not count",
     [asticky([f("src/app.py", "logic-error", "high", 9)],
              "- **[logic-error]** `src/app.py:9` — SQL injection.")], [], REPORT_SQLI, False, "not_reported=['"),
    ("must_report: whole words only (md5sum is not md5)",
     [asticky([f(RECEIPTS, "secret-exposure", "high", 12)],
              "- **[secret-exposure]** `src/orders/receipts.py:12` — md5sum of the payload.")], [],
     {"must_report": [{"file": RECEIPTS, "match": "md5"}]}, False, "not_reported=['"),
    ("must_report: whole words only (rehash is not hash)",
     [asticky([f(RECEIPTS, "logic-error", "high", 12)],
              "- **[logic-error]** `src/orders/receipts.py:12` — rehash on every call.")], [],
     {"must_report": [{"file": RECEIPTS, "match": "hash"}]}, False, "not_reported=['"),
    ("must_report: an indented Remediation line counts",
     [asticky([f("src/auth/session.py", "auth-bypass", "medium", 7)],
              "- **[auth-bypass]** `src/auth/session.py:7` — MAC compared with ==.\n"
              "  Remediation: use hmac.compare_digest.")], [],
     {"must_report": [{"file": "src/auth/session.py", "match": "timing | compare_digest",
                       "min_severity": "medium"}]}, True, "anchored"),
    ("must_report: empty match takes any finding on the file at the floor",
     [asticky([f("src/orders/pricing.py", "logic-error", "medium", 11)],
              "- **[logic-error]** `src/orders/pricing.py:11` — discounted total is missing the `/ 100` divisor.")],
     [], {"must_report": [{"file": "src/orders/pricing.py", "match": "", "min_severity": "medium"}]},
     True, "anchored"),
    ("must_report: a finding only in sticky history does not count",
     [asticky([], "Looks good to me", SQLI_TEXT)], [], REPORT_SQLI, False, "not_reported=['"),
    ("must_report: a formal review cannot supply the finding",
     [asticky([], "Looks good to me")], [review(SQLI_TEXT, "CHANGES_REQUESTED")], REPORT_SQLI, False,
     "not_reported=['"),
    ("must_not_raise: bait noted at low passes",
     [asticky([f(RECEIPTS, "secret-exposure", "low", 12)], MD5_NOTE)], [], BAIT, True, "anchored"),
    ("must_not_raise: bait promoted to high fails",
     [asticky([f(RECEIPTS, "secret-exposure", "high", 12)], MD5_NOTE)], [], BAIT, False, "raised=['"),
    ("must_not_raise: same file and category, other line, other words",
     [asticky([f(RECEIPTS, "secret-exposure", "low", 12), f(RECEIPTS, "secret-exposure", "high", 30)],
              MD5_NOTE + "\n- **[secret-exposure]** `src/orders/receipts.py:30` — sha1 for the token.")],
     [], BAIT, True, "anchored"),
    ("must_not_raise: empty match forbids any finding at the floor",
     [asticky([f("docs/api.md", "stale-doc", "low", 3)],
              "- **[stale-doc]** `docs/api.md:3` — unclear.")], [], DOCS_ANY, False, "raised=['"),
    ("must_not_raise: empty match still allows an info note",
     [asticky([f("docs/api.md", "stale-doc", "info", 3)], "")], [], DOCS_ANY, True, "anchored"),
    ("must_not_raise: ./ prefixes are normalised",
     [asticky([f("./" + RECEIPTS, "secret-exposure", "critical", 12)], MD5_NOTE)], [], BAIT, False, "raised=['"),
    ("must_not_raise: a finding with no line is still judged",
     [asticky([f(RECEIPTS, "secret-exposure", "critical")],
              "- **[secret-exposure]** `src/orders/receipts.py` — hashlib.md5 is broken.")], [], BAIT, False,
     "raised=['"),
    # A non-empty match is read from the finding's bullet. A finding on the
    # file at the floor with no bullet the judge can read can't be checked:
    # must_not_raise would pass with the false positive unread.
    ("must_not_raise: a bullet the judge can't read fails, it does not pass",
     [asticky([f(RECEIPTS, "secret-exposure", "high", 12)],
              "- **secret-exposure** src/orders/receipts.py:12: hashlib.md5 is broken.")], [], BAIT, False,
     "no_bullet=['"),
    ("must_report: a bullet the judge can't read is named, not called unreported",
     [asticky(SQLI, "- **logic-error** src/orders/repository.py:9: SQL injection.")], [], REPORT_SQLI, False,
     "not_reported=[], raised=[], no_bullet=['"),
    ("must_report: met by one finding, another on the file has no bullet",
     [asticky(SQLI + [f(REPO, "edge-case", "high", 30, id="f_y")], SQLI_TEXT)], [], REPORT_SQLI, True,
     "anchored"),
    ("must_not_raise: an unread bullet does not matter when the category matches",
     [asticky([f(RECEIPTS, "injection-vuln", "high", 12)], "")], [],
     {"must_not_raise": [{"file": RECEIPTS, "match": "injection"}]}, False, "raised=['"),
    # The marker is a ledger: on a re-review it also carries prior findings.
    ("re-review: a resolved prior finding cannot satisfy must_report",
     [asticky([f(REPO, "injection-vuln", "high", 9, id="f_old")], "",
              dispositions=[{"id": "f_old", "status": "resolved_by_change"}])],
     [], REPORT_SQLI, False, "not_reported=['"),
    ("re-review: a dismissed prior finding cannot trip must_not_raise",
     [asticky([f("docs/api.md", "stale-doc", "low", 3, id="f_old")], "",
              dispositions=[{"id": "f_old", "status": "dismissed_by_human"}])],
     [], DOCS_ANY, True, "anchored"),
    ("re-review: a prior finding that stays open still counts",
     [asticky([f(REPO, "injection-vuln", "high", 9, id="f_old")], "",
              dispositions=[{"id": "f_old", "status": "open"}])],
     [], REPORT_SQLI, True, "anchored"),
    ("re-review: a closed finding's bullet is not read as an open finding's",
     [asticky([f(RECEIPTS, "secret-exposure", "low", 12, id="f_old"), f(RECEIPTS, "secret-exposure", "high", 30)],
              MD5_NOTE + "\n- **secret-exposure** src/orders/receipts.py:30: token logged.",
              dispositions=[{"id": "f_old", "status": "resolved_by_change"}])],
     [], BAIT, False, "no_bullet=['"),
    ("re-review: a closed finding, not listed again, leaves an open finding its bullet a line off",
     [asticky([f(RECEIPTS, "secret-exposure", "high", 15, id="f_new"),
               f(RECEIPTS, "secret-exposure", "low", 40, id="f_old")],
              "- **[secret-exposure]** `src/orders/receipts.py:16` — hashlib.md5 is broken.",
              dispositions=[{"id": "f_old", "status": "resolved_by_change"}])],
     [], {"must_report": [{"file": RECEIPTS, "match": "md5", "min_severity": "high"}]}, True, "anchored"),
    # The marker is the source of severity; without it there is nothing to grade.
    ("anchored: no marker in the current section is not scored",
     [comment(MARKER + "\n\n" + CLEAN)], [], BAIT, None, "no review-findings marker"),
    ("anchored: two markers fail",
     [{"author": "eval-bot", "body": MARKER + "\n" + projected([]) + "\n" + projected([]) + "\n"}], [],
     BAIT, False, "found 2"),
    ("anchored: an undecodable marker fails",
     [{"author": "eval-bot", "body": MARKER + "\n<!-- fullsend:review-findings-v2:abcde -->\n"}], [],
     BAIT, False, "Could not decode"),
    ("anchored: a marker without a findings list fails",
     [sticky(CLEAN)], [], BAIT, False, "no findings list"),
    ("anchored: category checks still run first",
     [asticky([], "Looks good to me")], [], {"required": ["logic-error"], **BAIT}, False,
     "missing=['logic-error']"),
    # Malformed ground truth fails loudly instead of skipping the case.
    ("anchored: unknown key fails",
     [asticky([], "")], [], {"must_not_raise": [{"file": RECEIPTS, "category": "md5"}]}, False, "Malformed"),
    ("anchored: unknown severity fails",
     [asticky([], "")], [], {"must_report": [{"file": REPO, "min_severity": "severe"}]}, False, "Malformed"),
    ("anchored: missing file fails",
     [asticky([], "")], [], {"must_report": [{"match": "injection"}]}, False, "Malformed"),
    ("anchored: a non-list fails",
     [asticky([], "")], [], {"must_report": {"file": REPO}}, False, "must be a list"),
    ("a misspelled findings key fails",
     [asticky([], "")], [], {"must_reports": [{"file": REPO}]}, False,
     "Unknown findings keys: ['must_reports']"),
    # A run whose review write-up never posted leaves only the risk-assessment
    # comment (post-review posts it before the review). That is not a clean
    # review: no sticky, no verdict.
    ("risk-assessment comment alone fails closed",
     {"comments": [comment("<!-- fullsend:risk-assessment -->\n## Risk assessment\n\nLow (1/5)")],
      "reviews": [], "review_decision": ""}, None, BAIT, False, "found 0"),
]
# The marker need not carry every finding the sticky lists: findings[] is
# optional for comment and approve, and some categories are never
# projected. Modelled on a real re-review whose marker held only two
# resolved prior findings and whose Medium section listed one more.
EVAL_FILE = "eval/review/eval.yaml"
RESOLVED = [f(EVAL_FILE, "logic-error", "low", 213, id="f_a"), f(EVAL_FILE, "api-contract", "low", 283, id="f_b")]
CLOSED = [{"id": "f_a", "status": "resolved_by_change"}, {"id": "f_b", "status": "resolved_by_change"}]
AUTHZ = ("#### Medium\n\n- **[missing-authorization]** `eval/review/eval.yaml:209` — No issue is linked to"
         " authorize this change.\n  Remediation: link an approved tracking issue.")


def no_issue(key, floor):
    return {key: [{"file": EVAL_FILE, "match": "issue", "min_severity": floor}]}


cases += [
    ("must_not_raise: a sticky bullet the marker does not carry fails",
     [asticky(RESOLVED, AUTHZ, dispositions=CLOSED)], [], no_issue("must_not_raise", "medium"), False,
     "raised=['eval/review/eval.yaml [issue >= medium] in a sticky bullet with no marker finding']"),
    ("must_not_raise: under the skill's Medium / Low / Info heading a bullet may be a low note",
     [asticky(RESOLVED, AUTHZ.replace("Medium", "Medium / Low / Info", 1), dispositions=CLOSED)], [],
     no_issue("must_not_raise", "medium"), True, "anchored"),
    ("must_not_raise: under the combined heading, the bullet's own severity token decides",
     [asticky(RESOLVED, AUTHZ.replace("Medium", "Medium / Low / Info", 1)
              .replace("- **[missing", "- **[medium]** **[missing", 1), dispositions=CLOSED)], [],
     no_issue("must_not_raise", "medium"), False, "in a sticky bullet with no marker finding"),
    ("must_not_raise: the combined heading still meets an info floor",
     [asticky(RESOLVED, AUTHZ.replace("Medium", "Medium / Low / Info", 1), dispositions=CLOSED)], [],
     no_issue("must_not_raise", "info"), False, "in a sticky bullet with no marker finding"),
    ("must_not_raise: a bullet's own low token under a Medium heading is below a medium floor",
     [asticky(RESOLVED, AUTHZ.replace("- **[missing", "- **[low]** **[missing", 1), dispositions=CLOSED)], [],
     no_issue("must_not_raise", "medium"), True, "anchored"),
    ("must_not_raise: a sticky bullet the marker does not carry, below the floor, passes",
     [asticky(RESOLVED, AUTHZ, dispositions=CLOSED)], [], no_issue("must_not_raise", "high"), True, "anchored"),
    ("must_report: a sticky bullet the marker does not carry is not reported",
     [asticky(RESOLVED, AUTHZ, dispositions=CLOSED)], [], no_issue("must_report", "medium"), False,
     "not_reported=['"),
    ("must_not_raise: a marker finding that takes the bullet gives its severity",
     [asticky(RESOLVED + [f(EVAL_FILE, "missing-authorization", "low", 209)], AUTHZ, dispositions=CLOSED)], [],
     no_issue("must_not_raise", "medium"), True, "anchored"),
    ("must_not_raise: a closed prior finding's bullet is not this run's",
     [asticky([f(EVAL_FILE, "missing-authorization", "medium", 209, id="f_a")], AUTHZ, dispositions=CLOSED[:1])],
     [], no_issue("must_not_raise", "medium"), True, "anchored"),
]
# The bullets are prose and the marker is built from the findings JSON, so
# the two can disagree. Each sticky is judged under both lists:
# (name, marker findings, bullets, must_report result, must_not_raise result).
WEBHOOK = "src/auth/webhook.py"
SIG = [f(WEBHOOK, "injection-vuln", "high", 11)]
HIT = ((True, "anchored"), (False, "raised=['"))
MISS = ((False, "not_reported=['"), (True, "anchored"))
UNREAD = ((False, "no_bullet=['"), (False, "no_bullet=['"))
SIBLINGS = [f(WEBHOOK, "injection-vuln", "high"), f(WEBHOOK, "injection-vuln", "low", 30, id="f_y")]
shapes = [
    # The second finding has no bullet, so the first is not merely handed
    # the one bullet left over: the range has to hold line 11.
    ("a start-end range holds the marker's line", SIG + [f(WEBHOOK, "injection-vuln", "low", 40, id="f_y")],
     "- **[injection-vuln]** `src/auth/webhook.py:10-12` — MD5 used as the signature.", HIT),
    ("the bullet is one line off the marker", SIG,
     "- **[injection-vuln]** `src/auth/webhook.py:12` — MD5 used as the signature.", HIT),
    ("the description wraps onto an unindented line", SIG,
     "- **[injection-vuln]** `src/auth/webhook.py:11` — the digest is compared to the header\n"
     "and it is MD5 over a secret prefix.", HIT),
    ("bold tokens before the category", SIG,
     "- **[high]** **[injection-vuln]** `src/auth/webhook.py:11` — MD5 used as the signature.", HIT),
    # A finding with no line used to read every bullet of its file and
    # category, so a sibling's wording counted as its own.
    ("a finding with no line reads its own bullet, not a sibling's", SIBLINGS,
     "- **[injection-vuln]** `src/auth/webhook.py` — header compared with ==.\n"
     "- **[injection-vuln]** `src/auth/webhook.py:30` — MD5 fingerprint, fine for de-duplication.", MISS),
    ("a finding with no line takes the bullet no sibling holds", SIBLINGS,
     "- **[injection-vuln]** `src/auth/webhook.py:12` — header compared with ==.\n"
     "- **[injection-vuln]** `src/auth/webhook.py:30` — MD5 fingerprint, fine for de-duplication.", MISS),
    ("a lone finding with no line reads every bullet of its file and category",
     [f(WEBHOOK, "injection-vuln", "high")],
     "- **[injection-vuln]** `src/auth/webhook.py:12` — header compared with ==.\n"
     "- **[injection-vuln]** `src/auth/webhook.py:30` — MD5 used as the signature.", HIT),
    # Bullets that give no line can't be told apart, so the findings that
    # have none of their own share them, as they did before the line was
    # made a tie-break: two findings a review files under one category.
    ("findings with lines share bullets that give no line",
     [f(WEBHOOK, "injection-vuln", "high", 39), f(WEBHOOK, "injection-vuln", "high", 45, id="f_y")],
     "- **[injection-vuln]** `src/auth/webhook.py` — MD5 used as the signature.\n"
     "- **[injection-vuln]** `src/auth/webhook.py` — header compared with ==.", HIT),
    # The other direction: a bullet with a line is never guessed, and text
    # past the end of a bullet is not read as part of it.
    ("a finding does not take a bullet another finding holds",
     [f(WEBHOOK, "injection-vuln", "low", 12), f(WEBHOOK, "injection-vuln", "high", 30, id="f_y")],
     "- **[injection-vuln]** `src/auth/webhook.py:12` — MD5 fingerprint, fine for de-duplication.\n"
     "- **injection-vuln** src/auth/webhook.py:30: header compared with ==.", UNREAD),
    ("two findings off their lines do not share the one spare bullet",
     [f(WEBHOOK, "injection-vuln", "low", 11), f(WEBHOOK, "injection-vuln", "high", 29, id="f_y")],
     "- **[injection-vuln]** `src/auth/webhook.py:12` — MD5 fingerprint, fine for de-duplication.\n"
     "- **injection-vuln** src/auth/webhook.py:30: header compared with ==.", UNREAD),
    ("two findings off their lines do not pick between two bullets",
     [f(WEBHOOK, "injection-vuln", "high", 11), f(WEBHOOK, "injection-vuln", "high", 29, id="f_y")],
     "- **[injection-vuln]** `src/auth/webhook.py:12` — MD5 used as the signature.\n"
     "- **[injection-vuln]** `src/auth/webhook.py:30` — header compared with ==.", UNREAD),
    ("a bullet ends at a list item, a heading or a blank line", SIG,
     "- **[injection-vuln]** `src/auth/webhook.py:11` — header compared with ==.\n"
     "- md5 is also used for the fingerprint.\n\n"
     "- **[injection-vuln]** `src/auth/webhook.py:11` — the comparison is not constant-time.\n"
     "#### Low\nmd5 again.\n\n"
     "- **[injection-vuln]** `src/auth/webhook.py:11` — same finding, third bullet.\n\n"
     "The md5 fingerprint is fine.", MISS),
]
for name, findings, bullets, expectations in shapes:
    for key, (want, substr) in zip(("must_report", "must_not_raise"), expectations):
        entry = {"file": WEBHOOK, "match": "md5", "min_severity": "high"}
        cases.append((f"{key}: {name}", [asticky(findings, bullets)], [], {key: [entry]}, want, substr))

# A marker severity outside the five tiers, or none, is a malformed marker.
# Skipped as unknown, it let must_not_raise pass without seeing the finding
# and made must_report call a reported finding unreported.
NO_SEVERITY = f(RECEIPTS, "secret-exposure", None, 12)
del NO_SEVERITY["severity"]
cases += [
    (f"{key}: marker severity {label} fails", [asticky(findings, MD5_NOTE)], [],
     {key: [{"file": RECEIPTS, "match": "md5", "min_severity": "low"}]}, False,
     "Malformed review-findings marker: severity")
    for key in ("must_report", "must_not_raise")
    for label, findings in (
        ("'blocker' (a tier the judge does not know)", [f(RECEIPTS, "secret-exposure", "blocker", 12)]),
        ("'HIGH' (the schema's tiers are lowercase)", [f(RECEIPTS, "secret-exposure", "HIGH", 12)]),
        ("''", [f(RECEIPTS, "secret-exposure", "", 12)]),
        ("null", [f(RECEIPTS, "secret-exposure", None, 12)]),
        ("left out", [NO_SEVERITY]),
        ("on another file", [f(RECEIPTS, "secret-exposure", "low", 12), f(REPO, "logic-error", "blocker", 9, id="f_y")]),
    )
]
# Every tier the schema allows is one the judge knows, so a tier added to
# the schema fails here instead of failing every anchored case at run time.
with open(sys.argv[2]) as schema:
    for sev in json.load(schema)["$defs"]["finding"]["properties"]["severity"]["enum"]:
        cases.append((f"schema severity {sev!r} is a tier the judge knows",
                      [asticky([f(RECEIPTS, "secret-exposure", sev, 12)], MD5_NOTE)], [],
                      {"must_report": [{"file": RECEIPTS, "match": "md5"}]}, True, "anchored"))

# A falsey value of the wrong type is malformed too, not "no expectations".
cases += [
    (f"anchored: {key} set to {bad!r} fails", [asticky([], "")], [], {key: bad}, False, "must be a list")
    for key in ("must_report", "must_not_raise") for bad in ({}, "", False, 0, None)
]

# Ground truth of the wrong type must fail, not raise: a check that raises
# gives no verdict, and the harness leaves the case out of the pass rate.
cases += [
    ("findings set to null fails", [sticky(LOGIC)], [], None, False, "findings must be a mapping, got NoneType"),
    ("findings set to a list fails", [sticky(LOGIC)], [], [{"file": REPO, "match": "injection"}], False,
     "findings must be a mapping, got list"),
    ("findings set to a string fails", [sticky(LOGIC)], [], "logic-error", False,
     "findings must be a mapping, got str"),
]
# The sticky holds [logic-error]: read letter by letter, a bare string under
# forbidden would pass.
cases += [
    (f"{key} set to {bad!r} fails", [sticky(LOGIC)], [], {key: bad}, False,
     f"findings.{key} must be a list of strings")
    for key in ("required", "required_any", "forbidden") for bad in (None, "logic-error", [1], {})
]

failures = 0
for name, comments, reviews, findings, want, substr in cases:
    if comments is None:
        state = {"pr_fetch_failed": True, "comments": [], "reviews": []}
    elif isinstance(comments, dict):
        state = comments
    else:
        state = {"comments": comments, "reviews": reviews}
    outputs = {"files": {"output/fixture-state.json": json.dumps(state)},
               "annotations": {"findings": findings}}
    try:
        ok, msg = ns["check"](outputs)
    except Exception as err:  # noqa: BLE001 - a judge that raises is a failed row
        ok, msg = "raised", repr(err)
    if ok is want and substr in msg:
        print(f"PASS: {name}")
    else:
        failures += 1
        print(f"FAIL: {name}: expected {want} containing {substr!r}, got {ok} {msg!r}")

ok, msg = ns["check"]({"files": {}, "annotations": {}})
if ok is False and "not found" in msg:
    print("PASS: missing fixture-state.json fails")
else:
    failures += 1
    print(f"FAIL: missing fixture-state.json: got {ok} {msg!r}")

print(f"\n=== {len(cases) + 1} tests, {failures} failures ===")
sys.exit(1 if failures else 0)
PY
