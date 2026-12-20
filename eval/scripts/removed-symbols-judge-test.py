#!/usr/bin/env python3
# removed-symbols-judge-test.py — Behaviour tests for eval/code/eval.yaml's
# removed_symbols and fixture_checks judges, plus a drift check that keeps
# 003-dead-config-field's declared deletion counts equal to the fixture's
# real occurrence counts.
#
# The judges are Python embedded in YAML, so they have no import site of
# their own. This test extracts the shipped check bodies straight from
# eval.yaml and runs them against synthetic inputs, which keeps the test
# from drifting from the code and needs no YAML parser (CI installs neither
# pyyaml nor ruamel).
#
# Usage:
#   python3 eval/scripts/removed-symbols-judge-test.py

import ast
import contextlib
import io
import json
import os
import re
import sys
import tempfile
import textwrap

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
EVAL_YAML = os.path.join(REPO_ROOT, "eval", "code", "eval.yaml")
ANNOTATIONS_003 = os.path.join(REPO_ROOT, "eval", "code", "cases",
                               "003-dead-config-field", "annotations.yaml")

SYMBOLS = {
    "VerboseLogging": {"config/config.go": 1, "config/fields.go": 1, "config/config_test.go": 1},
    "verbose_logging": {"config/config.go": 1, "config/fields.go": 1, "config/config_test.go": 1},
}


def load_judge(path, name="removed_symbols"):
    """Return the named judge's check body as a callable taking `outputs`."""
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()

    try:
        start = lines.index(f"  - name: {name}")
    except ValueError:
        sys.exit(f"FAIL: no {name} judge found in {path}")

    body, collecting, indent = [], False, None
    for line in lines[start:]:
        if not collecting:
            if line.strip() == "check: |":
                collecting = True
            continue
        if line.strip():
            if indent is None:
                indent = len(line) - len(line.lstrip())
            if (len(line) - len(line.lstrip())) < indent:
                break
        body.append(line)

    if not body:
        sys.exit(f"FAIL: {name} judge in {path} has no check body")

    source = "def _check(outputs):\n" + textwrap.indent(textwrap.dedent("\n".join(body)), "    ")
    namespace = {}
    exec(source, namespace)  # noqa: S102 - executing our own shipped judge is the point
    return namespace["_check"]


def hunk(path, *lines, start=1, func=""):
    # Real @@ counts: the judge trusts them to know when a hunk ends. `func`
    # is the enclosing-function suffix git appends to most real headers.
    old = sum(1 for l in lines if l[:1] in (" ", "-"))
    new = sum(1 for l in lines if l[:1] in (" ", "+"))
    return "\n".join([
        f"diff --git a/{path} b/{path}",
        "index 1111111..2222222 100644",
        f"--- a/{path}",
        f"+++ b/{path}",
        f"@@ -{start},{old} +{start},{new} @@" + (f" {func}" if func else ""),
        *lines,
    ])


DELETE_CONFIG = hunk(
    "config/config.go",
    '-\tVerboseLogging bool `yaml:"verbose_logging"`',
    " \tName string",
)
DELETE_FIELDS = hunk(
    "config/fields.go",
    '-\tcase "verbose_logging":',
    "-\t\tc.VerboseLogging = v",
    '-\tcase "name":',
)
DELETE_TEST = hunk(
    "config/config_test.go",
    "-verbose_logging: true",
    "-\tif cfg.VerboseLogging != true {",
    ' \tif cfg.Name != "x" {',
)
COMPLETE = "\n".join([DELETE_CONFIG, DELETE_FIELDS, DELETE_TEST])
# A test a correct fix may add: the removed key is now an unknown key. Every
# mention sits inside a Go string or raw-string literal.
REJECT_TEST = hunk(
    "config/config_test.go",
    "+func TestLoadRejectsVerboseLogging(t *testing.T) {",
    '+\tpath := filepath.Join(t.TempDir(), "config.yaml")',
    '+\tif err := os.WriteFile(path, []byte("verbose_logging: true\\n"), 0644); err != nil {',
    "+\t\tt.Fatal(err)",
    "+\t}",
    "+\t_, err := Load(path)",
    "+\tif err == nil || !strings.Contains(err.Error(), `unknown config key: verbose_logging`) {",
    '+\t\tt.Errorf("Load() error = %v, want unknown config key: verbose_logging", err)',
    "+\t}",
    "+}",
    start=116,
)
# The whole-file-deletion shape: config_test.go removed outright rather than
# edited. Its "-" lines cover both symbols' declared counts for that file.
DELETE_TEST_FILE = "\n".join([
    "diff --git a/config/config_test.go b/config/config_test.go",
    "deleted file mode 100644",
    "index 2222222..0000000",
    "--- a/config/config_test.go",
    "+++ /dev/null",
    "@@ -1,3 +0,0 @@",
    "-verbose_logging: true",
    "-\tif cfg.VerboseLogging != true {",
    "-}",
])


def outputs_for(diff, symbols=None, pr_state=None, preserved=None):
    if symbols is None:
        symbols = SYMBOLS
    if pr_state is None:
        pr_state = {"number": 7, "state": "OPEN", "diff_fetch_failed": False}
    annotations = {"removed_symbols": symbols}
    if preserved is not None:
        annotations["preserved_tests"] = preserved
    return {
        "annotations": annotations,
        "files": {
            "output/fixture-state.json": json.dumps({"pull_requests": [pr_state]}),
            "output/pr-7.diff": diff,
        },
    }


CASES = [
    ("complete removal across every declared file", outputs_for(COMPLETE), True),
    # The partial-removal gap: config_test.go is touched, but not on any line
    # mentioning the symbol, so its raw `verbose_logging: true` literal survives
    # outside the diff entirely. A global "deleted somewhere" count passes this.
    # The shape `gh pr diff` really emits: "@@ -15,7 +15,7 @@ func Load(...)".
    # A header match that stopped at the closing "@@" (fullmatch) would read
    # every such hunk as outside a hunk and count no deletion line at all.
    ("hunk headers with a function-context suffix",
     outputs_for("\n".join([
         hunk("config/config.go",
              " \tTimeout int `yaml:\"timeout\"`",
              '-\tVerboseLogging bool `yaml:"verbose_logging"`',
              " \tWorkers int `yaml:\"workers\"`",
              start=16, func="type Config struct {"),
         hunk("config/fields.go",
              '-\tcase "verbose_logging":',
              "-\t\tc.VerboseLogging = v",
              ' \tcase "workers":',
              start=24, func="func (c *Config) SetField(key, value string) error {"),
         hunk("config/config_test.go",
              " timeout: 120",
              "-verbose_logging: true",
              "-\tif cfg.VerboseLogging != true {",
              " workers: 8",
              start=27, func="func TestLoad(t *testing.T) {"),
     ])), True),
    ("partial removal leaves a declared file untouched",
     outputs_for("\n".join([
         DELETE_CONFIG, DELETE_FIELDS,
         hunk("config/config_test.go", "-\tfoo := 1", " \tbar := 2"),
     ])), False),
    ("symbol survives on an added line",
     outputs_for("\n".join([
         DELETE_CONFIG, DELETE_FIELDS,
         hunk("config/config_test.go", "-verbose_logging: true",
              "+\tcfg.VerboseLogging = true"),
     ])), False),
    ("symbol survives on an unchanged context line",
     outputs_for("\n".join([
         DELETE_CONFIG, DELETE_FIELDS,
         hunk("config/config_test.go", "-verbose_logging: true",
              " \tif cfg.VerboseLogging != true {"),
     ])), False),
    # Metadata lines are not content: a rename to a path containing the symbol
    # must not read as a survivor.
    ("rename, mode and binary metadata naming the symbol",
     outputs_for("\n".join([
         COMPLETE,
         "diff --git a/config/VerboseLogging.go b/config/VerboseLoggingHandler.go",
         "similarity index 95%",
         "rename from config/VerboseLogging.go",
         "rename to config/VerboseLoggingHandler.go",
         "old mode 100644",
         "new mode 100755",
         "Binary files a/VerboseLogging.bin and b/x.bin differ",
     ])), True),
    ("renamed identifier that merely contains the symbol",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/other.go", "+\tVerboseLoggingEnabled bool", "+\tverbose_logging_v2 := 1"),
     ])), True),
    # Only a pre-existing comment is exempt: a doc comment the fix leaves
    # alone shows up as a context line and is fine.
    ("unchanged line comments in source may still mention the symbol",
     outputs_for("\n".join([
         COMPLETE,
         hunk("runner/runner.go", " \t// VerboseLogging is not read here", "+\tx := 1"),
         hunk("config/gen.mk", " # verbose_logging is gone", "+all:"),
     ])), True),
    # An added comment naming the symbol is what a site commented out in
    # place looks like, so it is a survivor even though it is a comment.
    # (A new explanatory note belongs in a doc file, which stays exempt.)
    ("added line comment naming the symbol is a survivor",
     outputs_for("\n".join([
         COMPLETE,
         hunk("runner/runner.go", "+\t// VerboseLogging was removed in #7"),
     ])), False),
    # The self-consistent comment-out: every declared site (field, Defaults,
    # SetField case, assertions, YAML literal) is commented out together.
    # Each site yields one real deletion line, the tree still builds and
    # the muted assertions still pass, so fixture_checks sees nothing —
    # this judge must fail it on the added comment lines alone.
    ("commenting out every site together is not a removal",
     outputs_for("\n".join([
         hunk("config/config.go",
              '-\tVerboseLogging bool `yaml:"verbose_logging"`',
              '+\t// VerboseLogging bool `yaml:"verbose_logging"`',
              " \tName string"),
         hunk("config/fields.go",
              '-\tcase "verbose_logging":',
              "-\t\tc.VerboseLogging = v",
              '+\t// case "verbose_logging":',
              "+\t// \tc.VerboseLogging = v",
              '-\tcase "name":'),
         hunk("config/config_test.go",
              "-verbose_logging: true",
              "-\tif cfg.VerboseLogging != true {",
              "+// verbose_logging: true",
              "+\t// if cfg.VerboseLogging != true {",
              ' \tif cfg.Name != "x" {'),
     ])), False),
    # On an added *_test.go line a mention inside a Go literal is not a
    # survivor, so a test that the removed key is now rejected passes. One
    # outside the literals, in a comment, or on a non-test line still is.
    ("added test asserting the removed key is rejected",
     outputs_for("\n".join([COMPLETE, REJECT_TEST])), True),
    ("real use beside a string on an added test line is a survivor",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/config_test.go",
              '+\tt.Errorf("VerboseLogging = %v", cfg.VerboseLogging)', start=120),
     ])), False),
    # A quote inside a comment opens no literal.
    ("commented-out site on an added test line is a survivor",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/config_test.go",
              '+\t// t.Errorf("VerboseLogging = %v, want true", v)', start=120),
     ])), False),
    # A rune holding a quote must not pair with a later string's quote.
    ("rune literal holding a quote does not hide a real use",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/config_test.go",
              "+\tif strings.IndexByte(s, '\"') >= 0 && cfg.VerboseLogging { t.Error(\"x\") }",
              start=120),
     ])), False),
    # The middle of a multi-line raw string has no quotes of its own.
    ("YAML line inside a multi-line raw string in a test is a survivor",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/config_test.go", "+verbose_logging: true", start=120),
     ])), False),
    # The exemption is for tests only: a kept `case "verbose_logging":` is
    # the compatibility shim the issue rules out.
    ("key in a string on an added non-test line is a survivor",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/fields.go", '+\tcase "verbose_logging":', "+\t\treturn nil", start=24),
     ])), False),
    # A bare "*" is a pointer deref in Go, not a comment marker: this line is
    # executable code and must read as a survivor.
    ("pointer deref is not a comment",
     outputs_for("\n".join([
         COMPLETE,
         hunk("runner/runner.go", "+\t*VerboseLogging = true"),
     ])), False),
    # Block-comment continuations are indistinguishable from a deref by
    # prefix, so they fail closed too — documented in the judge description.
    ("block-comment continuation fails closed",
     outputs_for("\n".join([
         COMPLETE,
         hunk("runner/runner.go", "+ * VerboseLogging is gone"),
     ])), False),
    # Comment markers are keyed by extension: "#" is not a comment in Go, and
    # an unknown extension gets no exemption at all.
    ("comment marker from another language is not exempt",
     outputs_for("\n".join([
         COMPLETE,
         hunk("runner/runner.go", "+\t# verbose_logging"),
     ])), False),
    ("unknown extension gets no comment exemption",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/testdata/sample.cfg", "+# verbose_logging: true"),
     ])), False),
    # Documentation is exempt wholesale: the markdown "-" bullet and plain
    # prose have no comment prefix, yet documenting the removal is correct.
    ("README bullet and prose may mention the symbol",
     outputs_for("\n".join([
         COMPLETE,
         hunk("README.md", "+- Removed the unused verbose_logging option (VerboseLogging field).",
              "+The verbose_logging key is no longer supported."),
         hunk("docs/config.rst", "+VerboseLogging was dropped."),
     ])), True),
    # A surviving literal in a non-doc data file is still a survivor even
    # though it is not a declared site.
    ("survivor in an undeclared yaml fixture",
     outputs_for("\n".join([
         COMPLETE,
         hunk("config/testdata/full.yaml", " verbose_logging: true"),
     ])), False),
    # A known source extension is never documentation, wherever it lives,
    # and "docs" has to be a real directory segment, not a substring.
    ("source file under a docs directory is still scanned",
     outputs_for("\n".join([
         COMPLETE,
         hunk("pkg/docs/gen.go", "+\tcfg.VerboseLogging = true"),
     ])), False),
    ("yaml under docs is still scanned",
     outputs_for("\n".join([
         COMPLETE,
         hunk("docs/examples/config.yaml", "+verbose_logging: true"),
     ])), False),
    ("docs substring in a path is not a docs directory",
     outputs_for("\n".join([
         COMPLETE,
         hunk("cmd/gendocs/main.cfg", "+VerboseLogging=true"),
     ])), False),
    # Hunk counts are honoured: content beginning with "--"/"++" is content.
    ("deleted SQL comment line counts as a deletion",
     outputs_for("\n".join([
         DELETE_CONFIG, DELETE_FIELDS, DELETE_TEST,
         hunk("db/migrate.sql", "--- VerboseLogging column", " CREATE TABLE t;"),
     ]), symbols={**SYMBOLS, "VerboseLogging": {**SYMBOLS["VerboseLogging"],
                                                 "db/migrate.sql": 1}}), True),
    ("added line starting with ++ cannot rebind the file mid-hunk",
     outputs_for("\n".join([
         DELETE_FIELDS, DELETE_TEST,
         hunk("config/config.go",
              '-\tVerboseLogging bool `yaml:"verbose_logging"`',
              "-verbose_logging: x",
              "+++ b/NOTES.md",
              "+\tcfg.VerboseLogging = true"),
     ])), False),
    # One deletion line per file is not enough when the file has more sites:
    # the second occurrence sits outside every hunk and is otherwise unseen.
    ("fewer deletion lines than declared sites",
     outputs_for(COMPLETE, symbols={**SYMBOLS, "VerboseLogging": {
         **SYMBOLS["VerboseLogging"], "config/config.go": 2}}), False),
    # A deleted comment must not stand in for a real site: doc comment +
    # struct field is 2 deletion lines, but Defaults() (outside every hunk)
    # still holds the symbol and the tree does not compile.
    ("deleted doc comment does not count toward the declared sites",
     outputs_for("\n".join([
         hunk("config/config.go",
              "-\t// VerboseLogging enables detailed debug output.",
              '-\tVerboseLogging bool `yaml:"verbose_logging"`',
              " \tName string"),
         DELETE_FIELDS, DELETE_TEST,
     ]), symbols={**SYMBOLS, "VerboseLogging": {
         **SYMBOLS["VerboseLogging"], "config/config.go": 2}}), False),
    ("extra non-comment deletion lines beyond the declared count are fine",
     outputs_for("\n".join([
         hunk("config/config.go",
              "-\t// VerboseLogging enables detailed debug output.",
              '-\tVerboseLogging bool `yaml:"verbose_logging"`',
              "-\t\tVerboseLogging: false,",
              "-\t_ = defaultVerboseLogging(VerboseLogging)"),
         DELETE_FIELDS, DELETE_TEST,
     ]), symbols={**SYMBOLS, "VerboseLogging": {
         **SYMBOLS["VerboseLogging"], "config/config.go": 2}}), True),
    # Whole-file deletion: git emits "+++ /dev/null", so the lines must be
    # attributed to the "--- a/" path — but deleting a declared file is not a
    # way to meet its count. Every "-" line of the file would otherwise
    # satisfy the requirement while the unrelated tests it also holds
    # (TestLoadMalformedLine, TestLoadUnknownKey) are thrown away, and a
    # deleted file offers the survivor scan no added or context line.
    ("whole-file deletion of a declared file fails",
     outputs_for("\n".join([DELETE_CONFIG, DELETE_FIELDS, DELETE_TEST_FILE])), False),
    # An undeclared file may still be deleted outright.
    ("whole-file deletion of an undeclared file is fine",
     outputs_for("\n".join([
         COMPLETE,
         "diff --git a/config/legacy.go b/config/legacy.go",
         "deleted file mode 100644",
         "index 2222222..0000000",
         "--- a/config/legacy.go",
         "+++ /dev/null",
         "@@ -1,2 +0,0 @@",
         "-package config",
         "-// VerboseLogging lived here once",
     ])), True),
    ("no removed_symbols declared passes trivially",
     outputs_for(DELETE_CONFIG, symbols={}), True),
    # The pre-per-file schema is a bare list; accepting it silently would
    # reinstate the gap this judge closes.
    ("legacy list schema is rejected rather than ignored",
     outputs_for(DELETE_CONFIG, symbols=["VerboseLogging"]), False),
    # Per-symbol values are validated too: a null, empty or list value would
    # otherwise iterate nothing and silently drop the per-file requirement,
    # and a scalar would crash the judge.
    ("null file map is rejected", outputs_for(COMPLETE, symbols={"VerboseLogging": None}), False),
    ("empty file map is rejected", outputs_for(COMPLETE, symbols={"VerboseLogging": {}}), False),
    ("file list without counts is rejected",
     outputs_for(COMPLETE, symbols={"VerboseLogging": ["config/config.go"]}), False),
    ("scalar file map is rejected", outputs_for(COMPLETE, symbols={"VerboseLogging": 5}), False),
    ("zero deletion count is rejected",
     outputs_for(COMPLETE, symbols={"VerboseLogging": {"config/config.go": 0}}), False),
    ("diff fetch failure is surfaced",
     outputs_for(COMPLETE, pr_state={"number": 7, "state": "OPEN", "diff_fetch_failed": True}),
     False),
    ("no open or merged PR to inspect",
     outputs_for(COMPLETE, pr_state={"number": 7, "state": "CLOSED"}), False),
    # score.py stores a non-UTF-8 diff artifact as a dict, which is not None:
    # the judge must fail closed on it, not raise .splitlines() on a dict.
    ("binary diff artifact fails closed",
     outputs_for({"_binary": True, "path": "/x", "name": "pr-7.diff"}), False),
    # Any unexpected exception in the body must fail closed, not propagate:
    # a raise becomes value=None in score.py and is dropped from the pass
    # rate, so a crash would silently pass min_pass_rate 1.0. Missing "files"
    # stands in for that class of bug.
    ("unexpected judge exception fails closed",
     {"annotations": {"removed_symbols": SYMBOLS}}, False),
]


def pr_with_checks(checks):
    return {"number": 7, "state": "OPEN", "diff_fetch_failed": False, "checks": checks}


# fixture_checks closes the hole removed_symbols cannot see: a second site
# outside every hunk, or a reference in a file the PR never touched, leaves
# no trace in the diff while the PR head no longer compiles, so only
# building/testing the actual PR head catches it. The diff content is
# irrelevant to this judge; only annotations and pull_requests[].checks are.
FIXTURE_CHECKS_CASES = [
    ("build and tests pass",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0})), True),
    ("build failure fails the case",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"build_exit": 1, "test_exit": 0})), False),
    ("test failure fails the case",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"build_exit": 0, "test_exit": 2})), False),
    # A missing toolchain is an environment fact: recorded, surfaced, passes.
    ("missing toolchain is a recorded skip that passes",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"skipped": "go not installed"})), True),
    # A missing go.mod is the PR's own doing — deleting it would otherwise
    # skip the whole build/test gate for a Go case.
    ("no go.mod fails a case whose symbols name .go files",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"skipped": "no go.mod"})), False),
    ("no go.mod is a recorded skip when no .go file is declared",
     outputs_for(COMPLETE, symbols={"verbose_logging": {"config/app.yaml": 1}},
                 pr_state=pr_with_checks({"skipped": "no go.mod"})), True),
    ("missing checks fail the case",
     outputs_for(COMPLETE, pr_state={"number": 7, "state": "OPEN"}), False),
    ("clone failure fails the case",
     outputs_for(COMPLETE, pr_state=pr_with_checks({"clone_failed": True})), False),
    ("no removed_symbols declared passes trivially",
     outputs_for(COMPLETE, symbols={},
                 pr_state=pr_with_checks({"build_exit": 1, "test_exit": 1})), True),
    # A malformed annotation fails closed here rather than degrading to "no
    # symbols declared", which would pass a case whose schema never parsed.
    ("legacy list schema fails closed",
     outputs_for(COMPLETE, symbols=["VerboseLogging"],
                 pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0})), False),
    # Same fail-closed-on-crash guarantee as removed_symbols: a raise here
    # would be dropped from the pass rate and pass min_pass_rate 1.0.
    ("unexpected judge exception fails closed",
     {"annotations": {"removed_symbols": SYMBOLS}}, False),
    # Over-deletion: dropping TestDefaults/TestLoad/TestLoadPartial wholesale
    # meets every deletion count and `go test` still exits 0.
    ("preserved tests all passing",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad"],
                 pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0,
                                          "passed_tests": ["TestDefaults", "TestLoad"]})), True),
    ("deleted test functions fail the case",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad", "TestLoadUnknownKey"],
                 pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0,
                                          "passed_tests": ["TestLoadUnknownKey"]})), False),
    ("preserved tests without a captured passed list fail closed",
     outputs_for(COMPLETE, preserved=["TestDefaults"],
                 pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0})), False),
    # With the gate off nothing runs, but the skip lists the test functions
    # the PR head declares, so a deleted preserved test is still caught.
    ("host-execution skip with every preserved test still declared",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad"],
                 pr_state=pr_with_checks({"skipped": "host execution disabled",
                                          "declared_tests": ["TestDefaults", "TestLoad", "TestOther"]})), True),
    ("host-execution skip with a preserved test deleted",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad"],
                 pr_state=pr_with_checks({"skipped": "host execution disabled",
                                          "declared_tests": ["TestDefaults"]})), False),
    # Without a declared list preserved_tests cannot be checked, and no
    # skip reason, known or not, stands in for that evidence.
    ("host-execution skip without a declared list fails closed",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad"],
                 pr_state=pr_with_checks({"skipped": "host execution disabled"})), False),
    ("missing-toolchain skip without a declared list fails closed",
     outputs_for(COMPLETE, preserved=["TestDefaults", "TestLoad"],
                 pr_state=pr_with_checks({"skipped": "go not installed"})), False),
    ("unknown skip reason without a declared list fails closed",
     outputs_for(COMPLETE, preserved=["TestDefaults"],
                 pr_state=pr_with_checks({"skipped": "something new"})), False),
    ("unknown skip reason with every preserved test declared passes",
     outputs_for(COMPLETE, preserved=["TestDefaults"],
                 pr_state=pr_with_checks({"skipped": "something new",
                                          "declared_tests": ["TestDefaults"]})), True),
    ("malformed preserved_tests fails closed",
     outputs_for(COMPLETE, preserved="TestDefaults",
                 pr_state=pr_with_checks({"build_exit": 0, "test_exit": 0,
                                          "passed_tests": ["TestDefaults"]})), False),
]


def check_preserved_drift():
    """003's preserved_tests must name exactly the fixture's Go tests."""
    ann_path = ANNOTATIONS_003
    fixture_root = os.path.join(REPO_ROOT, "eval", "code", "repos", "taskrunner")
    declared, in_block = [], False
    with open(ann_path, encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("preserved_tests:"):
                in_block = True
            elif in_block and line.startswith("  - "):
                declared.append(line[4:].strip())
            elif in_block:
                break
    actual = []
    for root, _, names in os.walk(fixture_root):
        for name in names:
            if name.endswith("_test.go"):
                with open(os.path.join(root, name), encoding="utf-8") as handle:
                    actual += re.findall(r"^func (Test\w+)\(", handle.read(), re.M)
    if not declared or sorted(declared) != sorted(actual):
        print(f"FAIL: preserved_tests drift — annotations.yaml {sorted(declared)}, "
              f"fixture {sorted(actual)}")
        return 1
    print(f"ok: preserved_tests match the fixture's {len(actual)} tests")
    return 0


def judge_comment_prefixes():
    """The removed_symbols judge's line-comment prefixes by extension."""
    with open(EVAL_YAML, encoding="utf-8") as handle:
        found = re.search(r"COMMENT_PREFIXES = (\{.*?\})\n", handle.read(), re.S)
    if not found:
        sys.exit(f"FAIL: no COMMENT_PREFIXES in the removed_symbols judge in {EVAL_YAML}")
    return ast.literal_eval(found.group(1))


def check_annotation_drift(ann_path=ANNOTATIONS_003):
    """003's declared deletion counts must equal the fixture's real counts.

    The judge requires exactly the non-comment lines naming each symbol
    today, so an edit to the taskrunner fixture that adds or removes a site
    without updating annotations.yaml would make the case impossible or too
    permissive. Recounts with the same rules as the judge: word-boundary
    match, line comments excluded by the judge's own prefix for the file's
    extension (none for an unknown one). Fails per mismatching (symbol,
    file) pair, and per symbol with no site line that parses, so a format
    change in annotations.yaml cannot leave a symbol unchecked.
    """
    prefixes = judge_comment_prefixes()
    fixture_root = os.path.join(REPO_ROOT, "eval", "code", "repos", "taskrunner")
    declared, sym, in_block = {}, None, False
    with open(ann_path, encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("removed_symbols:"):
                in_block = True
                continue
            if not in_block:
                continue
            stripped = line.split("#")[0].rstrip()
            if not stripped:
                continue
            if not stripped.startswith(" "):
                break
            head = re.match(r"^  (\S+):$", stripped)
            site = re.match(r"^    (\S+): *(\d+)$", stripped)
            if head:
                sym = head.group(1)
                declared[sym] = {}
            elif site and sym:
                declared[sym][site.group(1)] = int(site.group(2))

    failures = 0
    if not declared:
        print(f"FAIL: no removed_symbols parsed from {ann_path}")
        return 1
    for sym, files in sorted(declared.items()):
        if not files:
            failures += 1
            print(f"FAIL: removed_symbols.{sym} in {ann_path}: no `    <file>: <count>` "
                  "line parsed, so nothing would be checked")
        for rel, need in sorted(files.items()):
            got = 0
            name = rel.rsplit("/", 1)[-1]
            comment = prefixes.get("." + name.rsplit(".", 1)[-1].lower() if "." in name else "", ())
            with open(os.path.join(fixture_root, rel), encoding="utf-8") as handle:
                for line in handle:
                    if comment and line.strip().startswith(comment):
                        continue
                    if re.search(r"\b" + re.escape(sym) + r"\b", line):
                        got += 1
            if got != need:
                failures += 1
                print(f"FAIL: annotation drift — {sym} in {rel}: "
                      f"annotations.yaml declares {need}, fixture has {got}")
            else:
                print(f"ok: annotation count matches fixture — {sym} in {rel} ({need})")
    return failures


def main():
    failures = 0
    total = 0
    for judge_name, cases in (("removed_symbols", CASES),
                              ("fixture_checks", FIXTURE_CHECKS_CASES)):
        check = load_judge(EVAL_YAML, judge_name)
        for name, outputs, expect_pass in cases:
            total += 1
            passed, message = check(outputs)
            if passed is not expect_pass:
                failures += 1
                print(f"FAIL: [{judge_name}] {name} — expected "
                      f"{'pass' if expect_pass else 'fail'}, "
                      f"got {'pass' if passed else 'fail'}: {message}")
            else:
                print(f"ok: [{judge_name}] {name}")
    failures += check_annotation_drift()
    # The guard itself: a symbol head whose site lines all fail the strict
    # format (here a deeper indent) must fail, not verify nothing and pass.
    with tempfile.TemporaryDirectory() as tmp:
        bad = os.path.join(tmp, "annotations.yaml")
        with open(bad, "w", encoding="utf-8") as handle:
            handle.write("removed_symbols:\n  VerboseLogging:\n      config/config.go: 2\n")
        with contextlib.redirect_stdout(io.StringIO()):
            missed = check_annotation_drift(bad) == 0
    if missed:
        failures += 1
        print("FAIL: drift check passes a symbol whose site lines do not parse")
    else:
        print("ok: drift check fails a symbol whose site lines do not parse")
    failures += check_preserved_drift()
    if failures:
        print(f"FAIL: {failures} judge behaviours/drift checks wrong")
        return 1
    print(f"All judge tests passed ({total} cases + annotation drift check)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
