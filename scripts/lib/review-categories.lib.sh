#!/usr/bin/env bash
# shellcheck shell=bash
# review-categories.lib.sh — Review category table for the host review scripts.
#
# Byte-for-byte copy of skills/pr-review/references/category-dimensions.tsv,
# the single source of the category table. The skill copy reaches the sandbox
# (merge-findings.sh); this copy reaches the bundled pre-review and
# post-review scripts. scripts/merge-findings-test.sh fails when they differ.
# Bundled inline by bundle-sh.sh at build time.

[[ -n "${REVIEW_CATEGORIES_SH_LOADED:-}" ]] && return 0
REVIEW_CATEGORIES_SH_LOADED=1

review_category_table() {
  cat <<'TSV'
# pr-review category table: the single source for which review dimension owns
# each finding category. Columns: dimension<TAB>category. A dimension of "-"
# marks a non-dimensional (orchestrator-only) category, never remapped.
# Within a dimension, row order is the persona's declared category order; its
# first row is the step 6b stray-category remap target (merge-findings.sh).
# Mirrored by scripts/lib/review-categories.lib.sh (byte-for-byte), the
# schemas/review-result.schema.json category enum, the re-review.md table,
# upstream persona categories frontmatter, and the challenger.md category
# lists; scripts/merge-findings-test.sh fails when any copy drifts.
correctness	logic-error
correctness	nil-deref
correctness	off-by-one
correctness	edge-case
correctness	api-contract
correctness	missing-test
correctness	test-inadequate
correctness	pattern-violation
correctness	test-weakened
correctness	test-removed
correctness	mock-loosened
correctness	assertion-weakened
correctness	coverage-reduced
correctness	test-poisoning
correctness	split-payload
correctness	stale-reference
security	auth-bypass
security	rbac-violation
security	data-exposure
security	privilege-escalation
security	injection-vuln
security	sandbox-escape
security	xss
security	ssrf
security	insecure-deserialization
security	prompt-injection
security	unicode-steganography
security	bidi-override
security	homoglyph-attack
security	instruction-smuggling
security	fail-open
security	permission-expansion
security	permission-reduction
security	role-escalation
security	workflow-permission
security	secret-exposure
intent-coherence	scope-exceeded
intent-coherence	tier-mismatch
intent-coherence	unauthorized-change
intent-coherence	scope-creep
intent-coherence	missing-authorization
intent-coherence	misleading-label
intent-coherence	design-direction
intent-coherence	complexity-ratio
intent-coherence	misplaced-abstraction
intent-coherence	architectural-conflict
intent-coherence	design-smell
intent-coherence	over-engineering
intent-coherence	under-engineering
intent-coherence	scope-bundling
style-conventions	naming-convention
style-conventions	error-handling-idiom
style-conventions	api-shape
style-conventions	code-organization
style-conventions	doc-style
style-conventions	pattern-inconsistency
docs-currency	stale-doc
docs-currency	missing-doc
docs-currency	incorrect-doc
docs-currency	incomplete-doc
cross-repo-contracts	breaking-api
cross-repo-contracts	breaking-schema
cross-repo-contracts	breaking-config
cross-repo-contracts	breaking-cli
cross-repo-contracts	missing-deprecation
cross-repo-contracts	missing-version-bump
cross-repo-contracts	backward-incompatible
user-experience	uxd-evaluate-code-heuristics
-	protected-path
-	provenance-warning
-	excluded-content
-	scope-authorization-implicit
-	sub-agent-failure
TSV
}

# JSON array of the closed schema enum's dimension categories (every table row
# whose dimension is not "-"), in table order. Pass it to jq with --argjson.
review_dimension_categories_json() {
  review_category_table | jq -Rnc '
    [inputs | select(length > 0 and (startswith("#") | not))
     | split("\t") | select(.[0] != "-") | .[1]]'
}
