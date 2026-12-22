#!/usr/bin/env bash
# extract-identifiers.sh — List identifier candidates from a unified diff for
# the docs-review identifier checklist.
#
# Run by the docs-review process (or the docs-currency sub-agent) inside the
# review sandbox:
#   bash "${CLAUDE_CONFIG_DIR}/skills/docs-review/scripts/extract-identifiers.sh" <diff-file>
# The invocation shape mirrors risk-tier1.sh's interim CLAUDE_CONFIG_DIR form
# (on Pi use PI_CODING_AGENT_DIR, on Codex use CODEX_HOME) until the #1672
# runtime-neutral skills-dir mechanism lands.
#
# Input: one diff file in either form pr-review writes to pr-diff.txt:
#   - git unified diff (`diff --git`, `---`/`+++`, `@@` hunks), or
#   - per-file patches, each introduced by a `### File: <path>` line.
#
# Output (tab-separated, on stdout), one block per changed file in diff order:
#   FILE <path> <candidate-count> [<old-path>]
#   HUNK <n> -<old-start>[,<len>] +<new-start>[,<len>]
#   ID   <origins> <hunks> <space-separated tokens>
# <old-path> appears only when the diff renames the file. HUNK rows number
# the file's `@@` hunks from 1 in diff order. Tokens with the same origins
# and hunk numbers share a row, sorted in byte order within each group.
# <origins> is the set of places each token occurs, in
# the fixed order `-` (removed line), `+` (added line), `@` (hunk header
# context). <hunks> lists the HUNK numbers it occurs in, comma-separated.
# A file with no candidates (binary, rename-only, mode change) still gets
# its FILE row with count 0.
#
# Candidate rule (mechanical; no stoplist, no language-specific rules):
# every maximal run of [A-Za-z0-9_.-] on a `+` or `-` line or in the text
# after a hunk header's closing `@@`, with trailing `.` and `-` removed,
# that still holds a letter, digit or underscore. Context lines are not
# read. Tokens keep their case and are de-duplicated per file. Non-ASCII
# bytes act as separators. Control characters in paths print as `?`.
# Choosing which candidates matter is the reviewer's job, not this script's.
#
# Exit codes: 0 success, 1 input error (missing, unreadable, empty, or not a
# diff), 2 usage error. On failure the script writes a diagnostic to stderr
# and nothing to stdout.
#
# Determinism: no network, no git, no clock reads, LC_ALL=C — output is a
# pure function of the input bytes.

set -euo pipefail
export LC_ALL=C

usage() {
  echo "usage: extract-identifiers.sh <diff-file>" >&2
}

die() {
  echo "extract-identifiers.sh: $1" >&2
  exit 1
}

if [ "$#" -ne 1 ]; then
  usage
  exit 2
fi

DIFF_FILE="$1"
test -e "${DIFF_FILE}" || die "diff file not found"
test ! -d "${DIFF_FILE}" || die "diff file is a directory"
test -r "${DIFF_FILE}" || die "diff file is not readable"

# shellcheck disable=SC2016 # awk program, not shell expansions
AWK_PROGRAM='
function fail(msg) {
  print "extract-identifiers.sh: " msg > "/dev/stderr"
  err = 1
  exit 1
}

function clean(p) {
  gsub(/[[:cntrl:]]/, "?", p)
  return p
}

# strip_side PATH PREFIX — drop a trailing tab field, surrounding quotes and
# the a/ or b/ side prefix from a ---/+++ path.
function strip_side(p, prefix) {
  sub(/\t.*$/, "", p)
  if (p ~ /^".*"$/) p = substr(p, 2, length(p) - 2)
  if (substr(p, 1, 2) == prefix) p = substr(p, 3)
  return p
}

# git_path REST — the path from "diff --git a/P b/P" (the b/ side).
function git_path(rest,   n, i, q) {
  if (rest ~ /^".*"$/) {
    q = rest
    while ((i = index(q, " \"")) > 0) q = substr(q, i + 1)
    return strip_side(q, "b/")
  }
  if ((length(rest) - 5) % 2 == 0) {
    n = (length(rest) - 5) / 2
    if (substr(rest, 1, 2) == "a/" && substr(rest, n + 3, 3) == " b/" \
        && substr(rest, 3, n) == substr(rest, n + 6)) return substr(rest, 3, n)
  }
  i = index(rest, " b/")
  if (i > 0) return substr(rest, i + 3)
  return rest
}

function new_file(p) {
  nf++
  path[nf] = clean(p)
  from[nf] = ""
  oldp = ""
  hunks[nf] = 0
  inh = 0
}

function add(t, org,   key, h) {
  key = nf SUBSEP t
  h = hunks[nf]
  if (!(key in where)) {
    cnt[nf]++
    tok[nf, cnt[nf]] = t
    where[key] = h
    last[key] = h
    orgs[key] = org
    return
  }
  if (last[key] != h) {
    where[key] = where[key] "," h
    last[key] = h
  }
  if (index(orgs[key], org) == 0) orgs[key] = orgs[key] org
}

function tokens(s, org,   t) {
  while (match(s, /[A-Za-z0-9_.-]+/)) {
    t = substr(s, RSTART, RLENGTH)
    s = substr(s, RSTART + RLENGTH)
    sub(/[.-]+$/, "", t)
    if (t ~ /[A-Za-z0-9_]/) add(t, org)
  }
}

function hunk_header(line,   hdr, range, parts, o, n, oc, nc) {
  if (!match(line, /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/))
    fail("malformed hunk header at input line " NR)
  if (nf == 0) fail("hunk before any file header at input line " NR)
  hdr = substr(line, 1, RLENGTH)
  range = substr(hdr, 4, length(hdr) - 6)
  split(range, parts, " ")
  o = substr(parts[1], 2)
  n = substr(parts[2], 2)
  split(o, oc, ",")
  split(n, nc, ",")
  ro = (index(o, ",") ? oc[2] + 0 : 1)
  rn = (index(n, ",") ? nc[2] + 0 : 1)
  hunks[nf]++
  hrange[nf, hunks[nf]] = range
  inh = (ro > 0 || rn > 0)
  tokens(substr(line, RLENGTH + 1), "@")
}

function header(line,   p) {
  if (substr(line, 1, 11) == "diff --git ") { new_file(git_path(substr(line, 12))); return }
  if (substr(line, 1, 10) == "### File: ") { new_file(substr(line, 11)); return }
  if (substr(line, 1, 3) == "@@ ") { hunk_header(line); return }
  if (nf == 0 || hunks[nf] > 0) return
  if (substr(line, 1, 4) == "--- ") {
    oldp = strip_side(substr(line, 5), "a/")
  } else if (substr(line, 1, 4) == "+++ ") {
    p = strip_side(substr(line, 5), "b/")
    if (p != "/dev/null") {
      path[nf] = clean(p)
      if (oldp != "" && oldp != "/dev/null" && oldp != p) from[nf] = clean(oldp)
    }
  } else if (substr(line, 1, 12) == "rename from ") {
    from[nf] = clean(substr(line, 13))
  } else if (substr(line, 1, 10) == "rename to ") {
    path[nf] = clean(substr(line, 11))
  }
}

{
  sub(/\r$/, "")
  c = substr($0, 1, 1)
  if (inh) {
    if (c == "+") { tokens(substr($0, 2), "+"); rn-- }
    else if (c == "-") { tokens(substr($0, 2), "-"); ro-- }
    else if (c == " " || $0 == "") { ro--; rn-- }
    else if (c == "\\") { next }
    else fail("incomplete hunk before input line " NR)
    if (ro < 0 || rn < 0) fail("hunk exceeds declared length at input line " NR)
    if (ro == 0 && rn == 0) inh = 0
    next
  }
  if (nf && hunks[nf] && c ~ /^[ +-]$/)
    fail("hunk exceeds declared length at input line " NR)
  header($0)
}

END {
  if (err) exit 1
  if (inh) fail("incomplete hunk at end of input")
  if (NR == 0) fail("diff file is empty")
  if (nf == 0) fail("no file sections found (expected diff --git or ### File: headers)")
  for (i = 1; i <= nf; i++) {
    printf "%d\t0\t\tFILE\t%s\t%d%s\n", i, path[i], cnt[i] + 0, (from[i] != "" ? "\t" from[i] : "")
    for (h = 1; h <= hunks[i]; h++)
      printf "%d\t1\t%09d\tHUNK\t%d\t%s\n", i, h, h, hrange[i, h]
    for (j = 1; j <= cnt[i]; j++) {
      t = tok[i, j]
      key = i SUBSEP t
      o = ""
      if (index(orgs[key], "-")) o = o "-"
      if (index(orgs[key], "+")) o = o "+"
      if (index(orgs[key], "@")) o = o "@"
      printf "%d\t2\t\tID\t%s\t%s\t%s\n", i, o, where[key], t
    }
  }
}
'

RAW="$(awk "${AWK_PROGRAM}" < "${DIFF_FILE}")" || exit 1

# Sort by file, row type and hunk order, then group identifiers by their
# exact provenance. A space cannot occur in a token. Keep long rows readable.
printf '%s\n' "${RAW}" |
  sort -t "$(printf '\t')" -k1,1n -k2,2n -k3,3 -k5,5 -k6,6 -k7,7 |
  cut -f4- |
  awk -F '\t' '
    function flush() {
      if (row != "") print row
      row = ""
    }
    $1 != "ID" { flush(); print; next }
    {
      if ($2 != origins || $3 != hunks || length(row) + length($4) >= 1000) flush()
      origins = $2
      hunks = $3
      row = (row == "" ? $0 : row " " $4)
    }
    END { flush() }
  '
