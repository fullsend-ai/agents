# Time budget — commands and thresholds

Referenced from `SKILL.md`'s "Time budget" section and step 7b.

Each Bash tool call runs in a new shell, so a variable assigned in one
call is unset in the next — never carry the clock in a shell variable.
Read `FULLSEND_ITERATION_DEADLINE` instead: the Unix time at which the
runner kills this iteration, refreshed before every iteration. When it
is unset or not a plain integer, fall back to a start-marker file measured against
`TIMEOUT_SECONDS`; the marker and `TIMEOUT_SECONDS` are each used only if
they are plain integers.

Write the start marker at the very beginning:

```bash
date +%s > /sandbox/workspace/agent-start
```

Before starting pre-commit (7b), before the direct-execution fallback
inside 7b, before each retry iteration (7c), and before commit (8),
check remaining time, computing everything inside the one Bash call:

```bash
NOW=$(date +%s)
REMAINING=""
DEADLINE="${FULLSEND_ITERATION_DEADLINE:-}"
if [[ "$DEADLINE" =~ ^[0-9]+$ ]]; then
  DEADLINE="${DEADLINE#"${DEADLINE%%[!0]*}"}"
  DEADLINE="${DEADLINE:-0}"
  REMAINING=$((DEADLINE - NOW))
fi
if test -z "$REMAINING"; then
  STARTED=$(cat /sandbox/workspace/agent-start 2>/dev/null || true)
  BUDGET="${TIMEOUT_SECONDS:-}"
  if [[ "$STARTED" =~ ^[0-9]+$ ]] && [[ "$BUDGET" =~ ^[0-9]+$ ]]; then
    STARTED="${STARTED#"${STARTED%%[!0]*}"}"
    STARTED="${STARTED:-0}"
    BUDGET="${BUDGET#"${BUDGET%%[!0]*}"}"
    BUDGET="${BUDGET:-0}"
    ELAPSED=$((NOW - STARTED))
    REMAINING=$((BUDGET - ELAPSED))
  fi
fi
if test -n "$REMAINING"; then
  echo "::notice::Time check: ${REMAINING}s remaining"
else
  echo "::notice::Time check skipped: no deadline and no start marker"
fi
```

If the check is skipped, skip the thresholds — there is no budget to
measure against. A negative `REMAINING` means the deadline has passed:
every threshold is crossed.

Thresholds (fractions of the `TIMEOUT_SECONDS` budget, applied when it
is set, except the fallback floor, which is a flat 300s applied
whenever `REMAINING` is known — what it guards costs the same whatever
the budget is):
- **Before 7b (pre-commit):** < 10% remaining → skip pre-commit
- **Before the direct-execution fallback in 7b:** < 300s remaining →
  skip the fallback (its `pip install` steps risk a hard timeout),
  proceed to 7c and disclose the skip in the commit message
- **Before retry in 7c:** < 20% remaining → commit with disclosure
- **Before 8 (commit):** < 8% remaining → skip gitlint validation

## 7b fallback time recheck

Run this **only** when the `pre-commit run` in step 7b failed on
infrastructure (could not fetch hook repositories, or died before
executing any hook) — not after a pass, not after real hook errors. The
10% gate measured the fast path; the fallback `pip install`s each hook
at its pinned `rev` and can outrun a thin margin, timing out with no
commit at all. Re-check against a flat 300s floor (absolute, because
the cost does not scale with the budget):

```bash
RUN_FALLBACK=1
NOW=$(date +%s)
REMAINING=""
DEADLINE="${FULLSEND_ITERATION_DEADLINE:-}"
if [[ "$DEADLINE" =~ ^[0-9]+$ ]]; then
  DEADLINE="${DEADLINE#"${DEADLINE%%[!0]*}"}"
  DEADLINE="${DEADLINE:-0}"
  REMAINING=$((DEADLINE - NOW))
fi
if test -z "$REMAINING"; then
  STARTED=$(cat /sandbox/workspace/agent-start 2>/dev/null || true)
  BUDGET="${TIMEOUT_SECONDS:-}"
  if [[ "$STARTED" =~ ^[0-9]+$ ]] && [[ "$BUDGET" =~ ^[0-9]+$ ]]; then
    STARTED="${STARTED#"${STARTED%%[!0]*}"}"
    STARTED="${STARTED:-0}"
    BUDGET="${BUDGET#"${BUDGET%%[!0]*}"}"
    BUDGET="${BUDGET:-0}"
    ELAPSED=$((NOW - STARTED))
    REMAINING=$((BUDGET - ELAPSED))
  fi
fi
if test -z "$REMAINING"; then
  echo "::notice::Fallback time check skipped: no deadline and no start marker — no floor applied"
elif test "$REMAINING" -lt 300; then
  RUN_FALLBACK=0; echo "::warning::Direct-execution fallback skipped: ${REMAINING}s remaining < 300s floor"
else
  echo "::notice::Fallback time check: ${REMAINING}s remaining >= 300s floor — proceeding"
fi
```

Run it as one Bash call: a `REMAINING` or `STARTED` from an earlier
call is gone, and an unset variable reads as 0 in arithmetic.
Print on every path.

If `RUN_FALLBACK` is `0`: skip the fallback — `repo: local` hooks
included, since a local `entry` can fetch too and 7c's lint still runs —
treat 7b as finished, and put this in the commit message:

> Note: pre-commit hooks were not run. `pre-commit` could not
> complete (infrastructure failure), and the remaining time budget
> was below the floor for running the hooks directly.

Skipping consumes no run but closes 7b for this iteration.

If `1`, run the fallback as described in step 7b.
