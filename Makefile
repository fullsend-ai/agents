.DEFAULT_GOAL := help
.PHONY: help script-build check-bundle script-test behaviour-test test lint lint-fix lint-baseline

BUNDLE_SRCS := scripts/pre-code.src.sh scripts/pre-code-jira.src.sh scripts/post-code.src.sh scripts/pre-fix.src.sh scripts/post-fix.src.sh scripts/pre-prioritize.src.sh scripts/post-prioritize.src.sh scripts/pre-retro.src.sh scripts/post-retro.src.sh scripts/pre-review.src.sh scripts/post-review.src.sh scripts/pre-scribe.src.sh scripts/post-scribe.src.sh scripts/pre-triage.src.sh scripts/post-triage.src.sh scripts/validate-code-output.src.sh
BUNDLE_OUTS := $(BUNDLE_SRCS:.src.sh=.sh)
LIB_DEPS := $(wildcard scripts/lib/*.lib.sh)

# Source of truth: .skillsaw.yaml version field
SKILLSAW_VERSION := $(shell grep '^version:' .skillsaw.yaml | sed 's/version: "\(.*\)"/\1/')

help:
	@echo "Available targets:"
	@echo "  help          - Show this help message"
	@echo "  script-build  - Bundle .src.sh scripts into committed .sh artifacts"
	@echo "  check-bundle  - Verify committed bundles match script-build output"
	@echo "  script-test   - Run agent shell script unit tests"
	@echo "  behaviour-test - Run live behaviour tests"
	@echo "  test          - Alias for script-test"
	@echo "  lint          - Lint skills/agents/instructions with skillsaw"
	@echo "  lint-fix      - Apply skillsaw's automatic lint fixes"
	@echo "  lint-baseline - Regenerate the skillsaw baseline"

lint:
	uvx skillsaw@$(SKILLSAW_VERSION) --strict

lint-fix:
	uvx skillsaw@$(SKILLSAW_VERSION) fix

lint-baseline:
	uvx skillsaw@$(SKILLSAW_VERSION) baseline

define run-timed
	@start=$$(date +%s); \
	rc=0; $(1) || rc=$$?; \
	elapsed=$$(($$(date +%s) - $$start)); \
	printf '::debug::script-test timing: %s completed in %ds\n' '$(1)' "$$elapsed"; \
	exit $$rc
endef

script-build: $(BUNDLE_OUTS)

scripts/%.sh: scripts/%.src.sh scripts/bundle-sh.sh $(LIB_DEPS)
	scripts/bundle-sh.sh -o $@ $<

scripts/post-fix.sh: scripts/process-fix-result.py

check-bundle:
	@tmp=$$(mktemp -d); \
	trap 'rm -rf "$$tmp"' EXIT; \
	for src in $(BUNDLE_SRCS); do \
	  out="$$tmp/$$(basename "$${src%.src.sh}.sh")"; \
	  committed="scripts/$$(basename "$${src%.src.sh}.sh")"; \
	  scripts/bundle-sh.sh -o "$$out" "$$src" || exit 1; \
	  diff -u "$$committed" "$$out" >/dev/null || \
	    { echo "Bundled script stale: $$committed (run make script-build)" >&2; exit 1; }; \
	done

SCRIPT_TEST_TARGET ?= source
export SCRIPT_TEST_TARGET

BEHAVIOUR_TEST_EXEC ?= $(CURDIR)/scripts/run-behaviour-test-exec.sh
BEHAVIOUR_TEST_TAGS ?= behaviour
BEHAVIOUR_GOFLAGS ?=
# applier-branch-namespace gates behaviour/features/code/branch-namespace.feature,
# whose assertions need this repo's post-code branch-namespace enforcement.
# review-skill-overrides gates behaviour/features/review/custom-persona.feature,
# which needs the pinned fullsend to stage skill file overrides.
BEHAVIOUR_CAPABILITIES ?= applier-branch-namespace,review-skill-overrides

script-test:
	$(call run-timed,bash scripts/bundle-sh-test.sh)
	$(call run-timed,bash scripts/gate-run-test.sh)
	$(call run-timed,bash scripts/clean-room-test.sh)
	$(call run-timed,bash scripts/gitleaks-install-test.sh)
	$(call run-timed,bash scripts/gitleaks-scan-test.sh)
	$(call run-timed,bash scripts/post-failure-report-test.sh)
	$(call run-timed,bash scripts/pr-assignee-test.sh)
	$(call run-timed,bash scripts/labels-test.sh)
	$(call run-timed,bash scripts/label-guard-test.sh)
	$(call run-timed,bash scripts/scribe-labels-test.sh)
	$(call run-timed,bash scripts/env-files-test.sh)
	$(call run-timed,bash scripts/post-triage-test.sh)
	$(call run-timed,bash scripts/triage-state-lib-test.sh)
	$(call run-timed,bash scripts/pre-triage-test.sh)
	$(call run-timed,bash scripts/pre-prioritize-test.sh)
	$(call run-timed,bash scripts/post-prioritize-test.sh)
	$(call run-timed,bash scripts/pre-code-test.sh)
	$(call run-timed,bash scripts/pre-code-jira-test.sh)
	$(call run-timed,bash scripts/harness-jira-test.sh)
	$(call run-timed,bash scripts/code-jira-parent-depth-test.sh)
	$(call run-timed,bash scripts/jira-auth-test.sh)
	$(call run-timed,bash scripts/jira-ops-drift-test.sh)
	$(call run-timed,bash scripts/sandbox-credential-boundary-test.sh)
	$(call run-timed,bash scripts/skill-env-reachability-test.sh)
	$(call run-timed,bash scripts/skill-env-contract-test.sh)
	$(call run-timed,bash scripts/skill-jira-token-file-test.sh)
	$(call run-timed,bash scripts/skill-time-check-test.sh)
	$(call run-timed,bash scripts/provider-credentials-test.sh)
	$(call run-timed,bash scripts/signoff-strip-test.sh)
	$(call run-timed,bash scripts/repo-python-test.sh)
	$(call run-timed,bash scripts/github-signed-push-test.sh)
	$(call run-timed,bash scripts/github-host-test.sh)
	$(call run-timed,bash scripts/gitlab-issue-url-test.sh)
	$(call run-timed,bash scripts/fix-authorized-range-test.sh)
	$(call run-timed,bash scripts/post-code-test.sh)
	$(call run-timed,bash scripts/public-text-scan-test.sh)
	$(call run-timed,bash scripts/pre-review-test.sh)
	$(call run-timed,bash scripts/pr-review-challenger-contract-test.sh)
	$(call run-timed,bash scripts/codex-v2-dispatch-contract-test.sh)
	$(call run-timed,bash scripts/pr-review-workspace-data-test.sh)
	$(call run-timed,bash scripts/pr-review-shell-recipe-lint-test.sh)
	$(call run-timed,bash scripts/pr-review-provisional-result-test.sh)
	$(call run-timed,bash scripts/sandbox-denial-contract-test.sh)
	$(call run-timed,bash scripts/pr-review-remediation-test.sh)
	$(call run-timed,bash scripts/pr-review-dependency-scope-test.sh)
	$(call run-timed,bash scripts/compose-subagent-prompt-test.sh)
	$(call run-timed,bash scripts/pr-review-prompt-pointer-test.sh)
	$(call run-timed,bash scripts/merge-findings-test.sh)
	$(call run-timed,bash scripts/pr-review-repo-skills-test.sh)
	$(call run-timed,bash scripts/validate-challenger-test.sh)
	$(call run-timed,bash scripts/write-review-result-test.sh)
	$(call run-timed,bash scripts/post-review-test.sh)
	$(call run-timed,bash scripts/risk-tier1-test.sh)
	$(call run-timed,bash scripts/risk-score-test.sh)
	$(call run-timed,bash scripts/extract-identifiers-test.sh)
	$(call run-timed,bash scripts/pre-fix-test.sh)
	$(call run-timed,bash scripts/post-fix-test.sh)
	$(call run-timed,bash scripts/review-body-fallback-test.sh)
	$(call run-timed,bash scripts/pre-retro-test.sh)
	$(call run-timed,bash scripts/post-retro-test.sh)
	$(call run-timed,bash scripts/retro-inflight-test.sh)
	$(call run-timed,bash scripts/pre-scribe-test.sh)
	$(call run-timed,bash scripts/post-scribe-test.sh)
	$(call run-timed,bash scripts/scribe-titles-trust-boundary-test.sh)
	$(call run-timed,bash scripts/example-link-check-test.sh)
	$(call run-timed,bash scripts/validate-output-schema-test.sh)
	$(call run-timed,bash scripts/validate-code-output-test.sh)
	$(call run-timed,bash scripts/harness-config-lint-test.sh)
	$(call run-timed,bash scripts/lint-harnesses-test.sh)
	$(call run-timed,bash scripts/agent-disallowed-tools-test.sh)
	$(call run-timed,bash scripts/gitlint-forbidden-type-scope-test.sh)
	$(call run-timed,bash hack/lint-agent-docs-test.sh)
	$(call run-timed,bash eval/lint-measurements-test.sh)
	$(call run-timed,bash eval/lint-release-cases-test.sh)
	$(call run-timed,bash .github/scripts/check-e2e-authorization-test.sh)
	$(call run-timed,bash .github/scripts/select-eval-agents-test.sh)
	$(call run-timed,python3 scripts/process-fix-result-test.py)
	$(call run-timed,bash eval/scripts/extract-telemetry-attrs-test.sh)
	$(call run-timed,bash eval/scripts/scrub-eval-results-test.sh)
	$(call run-timed,bash eval/scripts/write-fixture-file-test.sh)
	$(call run-timed,bash eval/scripts/setup-fixture-test.sh)
	$(call run-timed,bash eval/scripts/teardown-fixture-test.sh)
	$(call run-timed,bash eval/scripts/capture-fixture-test.sh)
	$(call run-timed,bash eval/scripts/finding-expectations-test.sh)
	$(call run-timed,bash eval/scripts/state-and-action-checks-test.sh)
	$(call run-timed,bash eval/scripts/cause-lists-test.sh)
	$(call run-timed,bash eval/scripts/aggregate-nightly-test.sh)
	$(call run-timed,bash eval/run-functional-test.sh)
	$(call run-timed,bash .github/scripts/check-rollup-result-test.sh)
	$(call run-timed,bash .github/scripts/vouch-sweep-test.sh)
	$(call run-timed,bash .github/scripts/workflow-triggers-test.sh)
	$(call run-timed,test "$(SCRIPT_TEST_TARGET)" = bundled || (cd harness/triggertest && GOWORK=off GOFLAGS= go test -count=1 ./...))
	$(call run-timed,bash .github/scripts/check-dco-signoff-test.sh)

test: script-test

behaviour-test:
	BEHAVIOUR_CAPABILITIES="$(BEHAVIOUR_CAPABILITIES)" go test -v -count=1 -timeout 40m -tags "$(BEHAVIOUR_TEST_TAGS)" $(BEHAVIOUR_GOFLAGS) -exec "$(BEHAVIOUR_TEST_EXEC)" ./behaviour
