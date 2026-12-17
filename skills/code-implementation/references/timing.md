# Time budget commands and thresholds

Referenced from `SKILL.md`'s "Time budget" section and step 9b.

Each Bash tool call runs in a new shell, so a variable assigned in one
call is unset in the next — never carry the clock in a shell variable.
Read `FULLSEND_ITERATION_DEADLINE` instead: the Unix time at which the
runner kills this iteration, refreshed before every iteration. When it
is unset or not a plain integer, fall back to the start-marker file
measured against `TIMEOUT_SECONDS`; the marker and `TIMEOUT_SECONDS`
are each used only if they are plain integers.

Write the start marker at the very beginning of step 1:

```bash
date +%s > /sandbox/workspace/agent-start
```

Before starting pre-commit (9b), before the direct-execution fallback
inside 9b, before each retry iteration (9c), and before commit (10),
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

- **Before 9b (pre-commit):** If less than 10% of the budget remaining,
  skip pre-commit entirely. Note: the post-script's authoritative
  pre-commit check runs **after the sandbox is destroyed** — failures
  caught there are terminal (`pre-commit-blocked`) and require human
  re-dispatch. Running hooks in-sandbox, even via direct execution
  when `pre-commit` itself cannot fetch repos (see step 9b STEP C),
  is almost always cheaper than a terminal post-script failure.
- **Before the direct-execution fallback in 9b:** if STEP B failed on
  infrastructure and less than 300s remains, skip the fallback,
  disclose it, and proceed to 9c (STEP C, RULE 1).
- **Before a retry in 9c:** If less than 20% of the budget remaining,
  do NOT retry. Commit what you have with a disclosure that tests
  failed, or stop if nothing is committable. A disclosed partial commit
  is better than a timeout with zero artifacts.
- **Before 10 (commit):** If less than 8% of the budget remaining, skip
  gitlint validation and commit immediately. A commit that fails gitlint
  CI is better than no commit at all.

## 9b fallback time recheck

Run this **only** when the `pre-commit run` in step 9b failed on
infrastructure. Re-check against a flat 300s floor (absolute, because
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
