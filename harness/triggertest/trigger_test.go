// Tests for the CEL trigger expressions in the harness/ files.
//
// The CEL environment and evaluation mirror fullsend's
// internal/harness/trigger.go (one root variable, event, of dyn type, and a
// bool result), which cannot be imported from outside fullsend. Events are
// the NormalizedEvent v1 example fixtures from the fullsend version pinned in
// the repository root go.mod; cases the fixtures do not cover are derived
// from one with a small edit.
//
// This is its own module because the root module cannot be tidied without
// the fullsend checkout replace that the behaviour workflow sets up. Keep its
// cel-go version equal to fullsend's go.mod: bump it in the same change that
// moves the fullsend pin. renovate.json disables updates for this go.mod so
// the two cannot drift apart.
package triggertest

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/google/cel-go/cel"
	"github.com/google/cel-go/common/types"
	"go.yaml.in/yaml/v3"
)

func loadTrigger(t *testing.T, harnessFile string) string {
	t.Helper()
	data, err := os.ReadFile(harnessFile)
	if err != nil {
		t.Fatalf("reading %s: %v", harnessFile, err)
	}
	var h struct {
		Trigger string `yaml:"trigger"`
	}
	if err := yaml.Unmarshal(data, &h); err != nil {
		t.Fatalf("parsing %s: %v", harnessFile, err)
	}
	if strings.TrimSpace(h.Trigger) == "" {
		t.Fatalf("%s has no trigger", harnessFile)
	}
	return h.Trigger
}

// overlayWhen returns the when of the overlay in harness/<harnessFile> that
// sets key to "true" in env.<block>, where block is runner or sandbox. It
// fails unless exactly one overlay sets key in that block.
func overlayWhen(t *testing.T, harnessFile, block, key string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", harnessFile))
	if err != nil {
		t.Fatalf("reading %s: %v", harnessFile, err)
	}
	var h struct {
		Overlays []struct {
			When string                       `yaml:"when"`
			Env  map[string]map[string]string `yaml:"env"`
		} `yaml:"overlays"`
	}
	if err := yaml.Unmarshal(data, &h); err != nil {
		t.Fatalf("parsing %s: %v", harnessFile, err)
	}
	when, n := "", 0
	for _, o := range h.Overlays {
		if v, ok := o.Env[block][key]; ok {
			if v != "true" {
				t.Fatalf("an overlay in %s sets env.%s %s to %q, not \"true\"", harnessFile, block, key, v)
			}
			when = o.When
			n++
		}
	}
	if n != 1 {
		t.Fatalf("%d overlays in %s set env.%s %s, want 1", n, harnessFile, block, key)
	}
	return when
}

func compileTrigger(t *testing.T, expr string) cel.Program {
	t.Helper()
	env, err := cel.NewEnv(cel.Variable("event", cel.DynType))
	if err != nil {
		t.Fatalf("creating CEL env: %v", err)
	}
	ast, issues := env.Compile(expr)
	if issues != nil && issues.Err() != nil {
		t.Fatalf("compiling trigger: %v", issues.Err())
	}
	if !ast.OutputType().IsExactType(types.BoolType) {
		t.Fatalf("trigger must evaluate to bool, got %v", ast.OutputType())
	}
	prg, err := env.Program(ast)
	if err != nil {
		t.Fatalf("building CEL program: %v", err)
	}
	return prg
}

func fixturesDir(t *testing.T) string {
	t.Helper()
	// Resolve the fullsend version the repository root go.mod pins.
	cmd := exec.Command("go", "mod", "download", "-json", "github.com/fullsend-ai/fullsend")
	cmd.Dir = filepath.Join("..", "..")
	// An ancestor go.work or an exported GOFLAGS (-mod=vendor, -modfile)
	// would resolve a different module, or none.
	cmd.Env = append(os.Environ(), "GOWORK=off", "GOFLAGS=-mod=mod")
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("downloading the pinned fullsend module: %v", err)
	}
	var mod struct{ Dir string }
	if err := json.Unmarshal(out, &mod); err != nil || mod.Dir == "" {
		t.Fatalf("locating the pinned fullsend module in %q: %v", out, err)
	}
	return filepath.Join(mod.Dir, "docs", "normative", "normalized-event", "v1", "examples")
}

func loadFixture(t *testing.T, dir, name string) map[string]any {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		t.Fatalf("reading fixture %s: %v", name, err)
	}
	var ev map[string]any
	if err := json.Unmarshal(data, &ev); err != nil {
		t.Fatalf("parsing fixture %s: %v", name, err)
	}
	return ev
}

func sub(t *testing.T, m map[string]any, key string) map[string]any {
	t.Helper()
	v, ok := m[key].(map[string]any)
	if !ok {
		t.Fatalf("fixture field %q is %T, not an object", key, m[key])
	}
	return v
}

// triggerCase evaluates a harness trigger against a fixture, optionally
// edited first.
type triggerCase struct {
	name    string
	fixture string
	edit    func(t *testing.T, ev map[string]any)
	want    bool
}

func runTriggerCases(t *testing.T, harnessFile string, cases []triggerCase) {
	t.Helper()
	runCases(t, compileTrigger(t, loadTrigger(t, filepath.Join("..", harnessFile))), cases)
}

// runCases evaluates a compiled trigger or overlay when against each case.
func runCases(t *testing.T, prg cel.Program, cases []triggerCase) {
	t.Helper()
	dir := fixturesDir(t)
	for _, tc := range cases {
		for _, spelling := range []string{"legacy", "canonical", "mixed"} {
			t.Run(tc.name+"/"+spelling, func(t *testing.T) {
				ev := loadFixture(t, dir, tc.fixture)
				if tc.edit != nil {
					tc.edit(t, ev)
				}
				if spelling != "legacy" {
					useCanonicalLabels(t, ev, spelling == "mixed")
				}
				out, _, err := prg.Eval(map[string]any{"event": ev})
				if err != nil {
					t.Fatalf("evaluating trigger: %v", err)
				}
				got, ok := out.Value().(bool)
				if !ok {
					t.Fatalf("trigger result is %T, not bool", out.Value())
				}
				if got != tc.want {
					t.Errorf("trigger = %v, want %v", got, tc.want)
				}
			})
		}
	}
}

// Exercise the same authorization, command and event-shape cases against
// both naming generations. Mixed state must not alter stop/opt-in precedence.
func useCanonicalLabels(t *testing.T, ev map[string]any, mixed bool) {
	t.Helper()
	aliases := map[string]string{
		"ready-for-triage": "fs:triage:ready",
		"skip-triage":      "fs:triage:skip",
		"ready-to-code":    "fs:code:ready",
		"ready-for-review": "fs:review:ready",
		"fullsend-no-fix":  "fs:fix:no-fix",
		"fullsend-fix":     "fs:fix:opt-in",
	}
	// empty-event cases clear(ev); there is nothing to dual-read.
	state, _ := ev["state"].(map[string]any)
	if state != nil {
		if labels, ok := state["labels"].([]any); ok {
			converted := make([]any, 0, len(labels)*2)
			for _, label := range labels {
				name, _ := label.(string)
				if canonical, exists := aliases[name]; exists {
					if mixed {
						converted = append(converted, name)
					}
					converted = append(converted, canonical)
				} else {
					converted = append(converted, label)
				}
			}
			state["labels"] = converted
		}
	}
	if transition, _ := ev["transition"].(map[string]any); transition != nil {
		if label, ok := transition["label"].(map[string]any); ok {
			if name, ok := label["name"].(string); ok {
				if canonical, exists := aliases[name]; exists {
					label["name"] = canonical
				}
			}
		}
	}
}

func setCommand(t *testing.T, ev map[string]any, command string) {
	t.Helper()
	sub(t, sub(t, ev, "transition"), "comment")["command"] = command
}

func setLabel(ev map[string]any, name, action string) {
	ev["transition"] = map[string]any{
		"kind":  "label_changed",
		"label": map[string]any{"name": name, "action": action},
	}
}

// toMRNote turns a GitHub PR comment fixture into the GitLab MR-note shape:
// a change_proposal entity without linked_change_proposal.
func toMRNote(t *testing.T, ev map[string]any) {
	t.Helper()
	entity := sub(t, ev, "entity")
	entity["kind"] = "change_proposal"
	delete(entity, "linked_change_proposal")
	sub(t, ev, "source")["system"] = "gitlab"
}

func TestReviewTrigger(t *testing.T) {
	runTriggerCases(t, "review.yaml", []triggerCase{
		{name: "PR opened", fixture: "pr-opened.json", want: true},
		{name: "fork PR opened", fixture: "pr-opened-fork.json", want: true},
		{name: "PR synchronized", fixture: "pr-synchronized.json", want: true},
		{name: "MR opened", fixture: "gitlab-mr-opened.json", want: true},
		{
			name:    "PR marked ready",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "marked_ready"
			},
			want: true,
		},
		{
			name:    "ready-for-review label added to a PR",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":  "label_changed",
					"label": map[string]any{"name": "ready-for-review", "action": "added"},
				}
			},
			want: true,
		},
		{
			name:    "ready-for-review label added to a PR by a bot",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":  "label_changed",
					"label": map[string]any{"name": "ready-for-review", "action": "added"},
				}
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: true,
		},
		{
			name:    "/fs-review comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
			},
			want: true,
		},
		{
			name:    "/fs-review comment on a PR whose lookup failed",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: true,
		},
		{
			name:    "/fs-review comment on an MR",
			fixture: "gitlab-mr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":    "comment_added",
					"comment": map[string]any{"command": "/fs-review", "body": "/fs-review"},
				}
			},
			want: true,
		},
		{
			name:    "/fs-review comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
				delete(sub(t, ev, "entity"), "linked_change_proposal")
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: false,
		},
		{
			name:    "/fs-review comment by a bot",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{
			name:    "/fs-review comment edited on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "comment_edited"
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
			},
			want: false,
		},
		{
			name:    "/fs-review comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "comment")["command"] = "/fs-review"
			},
			want: false,
		},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{name: "/fs-vouch comment on a discussion", fixture: "discussion-fs-vouch-comment.json", want: false},
		{
			name:    "other label added to a PR",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":  "label_changed",
					"label": map[string]any{"name": "kind/bug", "action": "added"},
				}
			},
			want: false,
		},
		{
			name:    "ready-for-review label removed from a PR",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":  "label_changed",
					"label": map[string]any{"name": "ready-for-review", "action": "removed"},
				}
			},
			want: false,
		},
		{
			name:    "ready-for-review label added to an issue",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "label")["name"] = "ready-for-review"
			},
			want: false,
		},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		{
			name:    "PR reopened",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "reopened"
			},
			want: false,
		},
		{name: "PR closed", fixture: "pr-closed.json", want: false},
		{name: "MR merged", fixture: "gitlab-mr-merged.json", want: false},
		{name: "review requested changes", fixture: "review-changes-requested.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
	})
}

func TestRetroTrigger(t *testing.T) {
	runTriggerCases(t, "retro.yaml", []triggerCase{
		{name: "PR closed", fixture: "pr-closed.json", want: true},
		{
			name:    "PR merged",
			fixture: "pr-closed.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "merged"
			},
			want: true,
		},
		{
			name:    "PR closed by a bot",
			fixture: "pr-closed.json",
			edit: func(t *testing.T, ev map[string]any) {
				actor := sub(t, ev, "actor")
				actor["kind"] = "bot"
				actor["role"] = "none"
			},
			want: true,
		},
		{
			name:    "PR closed by its read-only author",
			fixture: "pr-closed.json",
			edit: func(t *testing.T, ev map[string]any) {
				actor := sub(t, ev, "actor")
				actor["role"] = "read"
				actor["is_entity_author"] = true
			},
			want: true,
		},
		{name: "MR merged", fixture: "gitlab-mr-merged.json", want: true},
		{
			name:    "/fs-retro comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-retro")
			},
			want: true,
		},
		{
			name:    "/fs-retro comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-retro")
				delete(sub(t, ev, "entity"), "linked_change_proposal")
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: true,
		},
		{
			name:    "/fs-retro comment on an MR",
			fixture: "gitlab-mr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{
					"kind":    "comment_added",
					"comment": map[string]any{"command": "/fs-retro", "body": "/fs-retro"},
				}
			},
			want: true,
		},
		{
			name:    "/fs-retro comment by a bot",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-retro")
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-retro comment edited on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "comment_edited"
				setCommand(t, ev, "/fs-retro")
			},
			want: false,
		},
		{
			name:    "/fs-retro comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-retro")
			},
			want: false,
		},
		{
			name:    "/fs-retro comment on a discussion",
			fixture: "discussion-fs-vouch-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-retro")
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{
			name:    "issue closed",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "closed"
			},
			want: false,
		},
		{
			name:    "PR reopened",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "reopened"
			},
			want: false,
		},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
		{name: "PR synchronized", fixture: "pr-synchronized.json", want: false},
		{name: "review requested changes", fixture: "review-changes-requested.json", want: false},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
	})
}

func TestTriageTrigger(t *testing.T) {
	runTriggerCases(t, "triage.yaml", []triggerCase{
		{name: "issue opened", fixture: "issue-opened.json", want: true},
		{
			name:    "issue edited",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "edited"
			},
			want: true,
		},
		{
			name:    "issue opened by a bot",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "issue edited by a bot",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "edited"
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "issue reopened",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "reopened"
			},
			want: false,
		},
		{
			name:    "issue opened with source.system jira",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "source")["system"] = "jira"
				sub(t, ev, "entity")["key"] = "PROJ-1"
			},
			want: true,
		},
		{
			name:    "ready-for-triage label added to an issue by a bot",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "label")["name"] = "ready-for-triage"
			},
			want: true,
		},
		{
			name:    "ready-for-triage label added to an issue by a human",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-for-triage", "added")
			},
			want: true,
		},
		{
			name:    "ready-for-triage label removed from an issue",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-for-triage", "removed")
			},
			want: false,
		},
		{
			name:    "ready-for-triage label added to a PR",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-for-triage", "added")
			},
			want: false,
		},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		{name: "/fs-triage comment on a Jira issue", fixture: "jira-fs-triage-comment.json", want: true},
		{
			name:    "/fs-triage comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
			},
			want: true,
		},
		{
			name:    "/fs-triage comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
				delete(sub(t, ev, "entity"), "linked_change_proposal")
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: true,
		},
		{
			name:    "/fs-triage comment by a bot",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-triage comment on an MR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
				toMRNote(t, ev)
			},
			want: true,
		},
		{
			name:    "/fs-triage comment edited",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
				sub(t, ev, "transition")["kind"] = "comment_edited"
			},
			want: false,
		},
		{
			name:    "/fs-triage comment on a discussion",
			fixture: "discussion-fs-vouch-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
		{name: "MR opened", fixture: "gitlab-mr-opened.json", want: false},
		{name: "PR closed", fixture: "pr-closed.json", want: false},
		{name: "review requested changes", fixture: "review-changes-requested.json", want: false},
		{
			name:    "issue opened with skip-triage",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "state")["labels"] = []any{"skip-triage"}
			},
			want: false,
		},
		{
			name:    "issue edited with skip-triage",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "edited"
				sub(t, ev, "state")["labels"] = []any{"kind/feature", "skip-triage"}
			},
			want: false,
		},
		{
			name:    "ready-for-triage label added to an issue with skip-triage",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "label")["name"] = "ready-for-triage"
				sub(t, ev, "state")["labels"] = []any{"ready-for-triage", "skip-triage"}
			},
			want: false,
		},
		{
			name:    "/fs-triage comment on an issue with skip-triage",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "state")["labels"] = []any{"skip-triage"}
			},
			want: true,
		},
		{
			name:    "issue opened with another label",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "state")["labels"] = []any{"needs-design"}
			},
			want: true,
		},
	})
}

// TestTriageSkipLabelOverrideOverlay checks the triage overlay that marks a
// human /fs-triage as an override of the skip labels (#2076).
func TestTriageSkipLabelOverrideOverlay(t *testing.T) {
	prg := compileTrigger(t, overlayWhen(t, "triage.yaml", "runner", "TRIAGE_SKIP_LABEL_OVERRIDE"))
	runCases(t, prg, []triggerCase{
		{name: "/fs-triage comment on a Jira issue", fixture: "jira-fs-triage-comment.json", want: true},
		{
			name:    "/fs-triage comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-triage")
				asIssueComment(t, ev)
			},
			want: true,
		},
		{
			name:    "/fs-triage comment by a bot",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		// Runs without a normalized event resolve overlays against an empty
		// event, where the skip must hold.
		{
			name:    "empty event",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				clear(ev)
			},
			want: false,
		},
	})
}

func TestPrioritizeTrigger(t *testing.T) {
	runTriggerCases(t, "prioritize.yaml", []triggerCase{
		{
			name:    "/fs-prioritize comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
				delete(sub(t, ev, "entity"), "linked_change_proposal")
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: true,
		},
		{
			name:    "/fs-prioritize comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
			},
			want: true,
		},
		{
			name:    "/fs-prioritize comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
			},
			want: true,
		},
		{
			name:    "/fs-prioritize comment on an MR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
				toMRNote(t, ev)
			},
			want: true,
		},
		{
			name:    "/fs-prioritize comment by a bot",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-prioritize comment edited",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
				sub(t, ev, "transition")["kind"] = "comment_edited"
			},
			want: false,
		},
		{
			name:    "/fs-prioritize comment on a discussion",
			fixture: "discussion-fs-vouch-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-prioritize")
			},
			want: false,
		},
		{name: "/fs-triage comment on a Jira issue", fixture: "jira-fs-triage-comment.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
	})
}

// prioritizeOverlay holds the fields the prioritize overlays set.
type prioritizeOverlay struct {
	When      string   `yaml:"when"`
	Providers []string `yaml:"providers"`
	OpenShell struct {
		Profiles []string `yaml:"profiles"`
	} `yaml:"openshell"`
	Skills    []string             `yaml:"skills"`
	HostFiles []prioritizeHostFile `yaml:"host_files"`
	Env       struct {
		Runner  map[string]string `yaml:"runner"`
		Sandbox map[string]string `yaml:"sandbox"`
	} `yaml:"env"`
}

type prioritizeHostFile struct {
	Src    string `yaml:"src"`
	Dest   string `yaml:"dest"`
	Expand bool   `yaml:"expand"`
}

// TestPrioritizeOverlays checks that harness/prioritize.yaml selects its
// per-forge settings by runtime.forge alone, as the forge map it replaced
// did (#1016): exactly one overlay matches each forge, with or without a
// normalized event and whatever the event's source system, and its settings
// equal the old forge.<platform> block. Merging that one overlay is then the
// whole resolution. The CEL environment and the treatment of an evaluation
// error as no match mirror fullsend's internal/harness EvaluateOverlay and
// ResolveOverlays.
func TestPrioritizeOverlays(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "prioritize.yaml"))
	if err != nil {
		t.Fatalf("reading prioritize.yaml: %v", err)
	}
	var h struct {
		Forge    any                 `yaml:"forge"`
		Overlays []prioritizeOverlay `yaml:"overlays"`
	}
	if err := yaml.Unmarshal(data, &h); err != nil {
		t.Fatalf("parsing prioritize.yaml: %v", err)
	}
	if h.Forge != nil {
		t.Fatal("prioritize.yaml still has a forge: block; it cannot coexist with overlays")
	}

	env, err := cel.NewEnv(
		cel.Variable("event", cel.DynType),
		cel.Variable("runtime", cel.DynType),
		cel.Variable("config", cel.DynType),
	)
	if err != nil {
		t.Fatalf("creating CEL env: %v", err)
	}
	prgs := make([]cel.Program, len(h.Overlays))
	for i, o := range h.Overlays {
		ast, issues := env.Compile(o.When)
		if issues != nil && issues.Err() != nil {
			t.Fatalf("compiling overlays[%d].when: %v", i, issues.Err())
		}
		if !ast.OutputType().IsExactType(types.BoolType) {
			t.Fatalf("overlays[%d].when must evaluate to bool, got %v", i, ast.OutputType())
		}
		if prgs[i], err = env.Program(ast); err != nil {
			t.Fatalf("building overlays[%d] program: %v", i, err)
		}
	}
	matching := func(ev map[string]any, forge string) []int {
		var idx []int
		for i, prg := range prgs {
			out, _, err := prg.Eval(map[string]any{
				"event":   ev,
				"runtime": map[string]any{"forge": forge},
				"config":  map[string]any{},
			})
			if err != nil {
				continue
			}
			if b, _ := out.Value().(bool); b {
				idx = append(idx, i)
			}
		}
		return idx
	}

	envFile := func(f string) []prioritizeHostFile {
		return []prioritizeHostFile{{Src: "env/" + f + "/prioritize.env", Dest: "/sandbox/workspace/.env.d/prioritize.env", Expand: true}}
	}
	want := map[string]prioritizeOverlay{}
	gh := prioritizeOverlay{Providers: []string{"github-ro"}, Skills: []string{"skills/github-forge"}, HostFiles: envFile("github")}
	gh.Env.Runner = map[string]string{
		"ISSUE_URL":      "${GITHUB_ISSUE_URL}",
		"GH_TOKEN":       "${GH_TOKEN}",
		"ORG":            "${ORG}",
		"PROJECT_NUMBER": "${PROJECT_NUMBER}",
		"FULLSEND_FORGE": "github",
	}
	gh.Env.Sandbox = map[string]string{"ISSUE_URL": "${GITHUB_ISSUE_URL}", "FULLSEND_FORGE": "github"}
	want["github"] = gh
	gl := prioritizeOverlay{Providers: []string{"providers/gitlab-ro.yaml"}, Skills: []string{"skills/gitlab-forge"}, HostFiles: envFile("gitlab")}
	gl.OpenShell.Profiles = []string{"profiles/fullsend-gitlab-ro.yaml"}
	gl.Env.Runner = map[string]string{
		"ISSUE_URL":      "${GITLAB_ISSUE_URL}",
		"GITLAB_TOKEN":   "${GITLAB_TOKEN}",
		"FULLSEND_FORGE": "gitlab",
	}
	gl.Env.Sandbox = map[string]string{"ISSUE_URL": "${GITLAB_ISSUE_URL}", "FULLSEND_FORGE": "gitlab"}
	want["gitlab"] = gl
	// Jira credentials stay runner-only: the sandbox gets the builtin jira
	// provider's placeholder, never JIRA_TOKEN or a FULLSEND_JIRA_* value.
	jira := prioritizeOverlay{Providers: []string{"jira"}, Skills: []string{"skills/jira-forge"}, HostFiles: envFile("jira")}
	jira.Env.Runner = map[string]string{
		"ISSUE_URL":                   "${FULLSEND_WORK_ITEM_URL}",
		"JIRA_TOKEN":                  "${FULLSEND_JIRA_TOKEN}",
		"JIRA_USER_EMAIL":             "${FULLSEND_JIRA_EMAIL}",
		"FULLSEND_JIRA_CLIENT_ID":     "${FULLSEND_JIRA_CLIENT_ID}",
		"FULLSEND_JIRA_CLIENT_SECRET": "${FULLSEND_JIRA_CLIENT_SECRET}",
		"FULLSEND_DIR":                "${FULLSEND_DIR}",
		"JIRA_BASE_URL":               "${JIRA_BASE_URL}",
		"FULLSEND_FORGE":              "jira",
	}
	jira.Env.Sandbox = map[string]string{
		"ISSUE_URL":      "${FULLSEND_WORK_ITEM_URL}",
		"JIRA_BASE_URL":  "${JIRA_BASE_URL}",
		"FULLSEND_FORGE": "jira",
	}
	want["jira"] = jira

	dir := fixturesDir(t)
	events := []struct {
		name string
		ev   map[string]any
	}{
		// Scheduled scoring and manual runs resolve overlays against an
		// empty event.
		{"no event", map[string]any{}},
		{"github event", loadFixture(t, dir, "issue-opened.json")},
		{"gitlab event", loadFixture(t, dir, "gitlab-mr-opened.json")},
		{"jira event", loadFixture(t, dir, "jira-fs-triage-comment.json")},
	}
	for _, forge := range []string{"github", "gitlab", "jira"} {
		for _, e := range events {
			t.Run(forge+"/"+e.name, func(t *testing.T) {
				idx := matching(e.ev, forge)
				if len(idx) != 1 {
					t.Fatalf("runtime.forge %q matches overlays %v, want exactly one", forge, idx)
				}
				got := h.Overlays[idx[0]]
				got.When = ""
				if !reflect.DeepEqual(got, want[forge]) {
					t.Errorf("runtime.forge %q resolves\n%+v\nwant\n%+v", forge, got, want[forge])
				}
			})
		}
	}
	// Without a runtime forge nothing matches, whatever the event: Jira in
	// particular stays opt-in through runtime.forge.
	for _, e := range events {
		if idx := matching(e.ev, ""); len(idx) != 0 {
			t.Errorf("empty runtime.forge with %s matches overlays %v, want none", e.name, idx)
		}
	}
}

// asIssueComment turns the GitHub PR comment fixture into a comment on a
// standalone issue.
func asIssueComment(t *testing.T, ev map[string]any) {
	t.Helper()
	delete(sub(t, ev, "entity"), "linked_change_proposal")
	delete(sub(t, ev, "state"), "change_proposal")
}

func TestCodeTrigger(t *testing.T) {
	runTriggerCases(t, "code.yaml", []triggerCase{
		{
			name:    "/fs-code comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				asIssueComment(t, ev)
			},
			want: true,
		},
		{
			name:    "/fs-code comment on a GitLab issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				asIssueComment(t, ev)
				sub(t, ev, "source")["system"] = "gitlab"
			},
			want: true,
		},
		{
			name:    "/fs-code comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
			},
			want: true,
		},
		{name: "ready-to-code label added to an issue by a bot", fixture: "ready-to-code-labeled.json", want: true},
		{
			name:    "ready-to-code label added to an issue by a human",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-to-code", "added")
			},
			want: true,
		},
		{
			name:    "ready-to-code label added to a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-to-code", "added")
			},
			want: true,
		},
		{
			name:    "/fs-code comment by a bot",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-code comment edited",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				sub(t, ev, "transition")["kind"] = "comment_edited"
			},
			want: false,
		},
		{
			name:    "/fs-code comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
			},
			want: false,
		},
		{
			name:    "/fs-code comment on an MR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				toMRNote(t, ev)
			},
			want: false,
		},
		{
			name:    "/fs-code comment on a discussion",
			fixture: "discussion-fs-vouch-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
			},
			want: false,
		},
		{
			name:    "/fs-code comment from a manual source",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
				sub(t, ev, "source")["system"] = "manual"
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{
			name:    "ready-to-code label removed from an issue",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "label")["action"] = "removed"
			},
			want: false,
		},
		{
			name:    "ready-to-code label added to a PR",
			fixture: "pr-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-to-code", "added")
			},
			want: false,
		},
		{
			name:    "other label added to an issue",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "label")["name"] = "ready-for-triage"
			},
			want: false,
		},
		{name: "/fs-triage comment on a Jira issue", fixture: "jira-fs-triage-comment.json", want: false},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
		{name: "review requested changes", fixture: "review-changes-requested.json", want: false},
	})
}

// TestCodeStartedByLabelOverlay checks the code overlay that tells the agent
// a label added on Jira started the run. fullsend removes that label as the
// run starts (fullsend ADR 0096), under the same three conditions.
func TestCodeStartedByLabelOverlay(t *testing.T) {
	prg := compileTrigger(t, overlayWhen(t, "code.yaml", "sandbox", "CODE_STARTED_BY_LABEL"))
	runCases(t, prg, []triggerCase{
		{
			name:    "ready-to-code label added to a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-to-code", "added")
			},
			want: true,
		},
		{
			name:    "differently named label added to a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "agent-code", "added")
			},
			want: true,
		},
		{
			name:    "ready-to-code label removed from a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "ready-to-code", "removed")
			},
			want: false,
		},
		{
			name:    "label change without a label on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				ev["transition"] = map[string]any{"kind": "label_changed"}
			},
			want: false,
		},
		{
			name:    "/fs-code comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-code")
			},
			want: false,
		},
		{name: "ready-to-code label added to a GitHub issue", fixture: "ready-to-code-labeled.json", want: false},
		{
			name:    "ready-to-code label added to a GitLab issue",
			fixture: "ready-to-code-labeled.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "source")["system"] = "gitlab"
			},
			want: false,
		},
		// Runs without a normalized event resolve overlays against an empty
		// event, where the agent keeps its label check.
		{
			name:    "empty event",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				clear(ev)
			},
			want: false,
		},
	})
}

func TestFixTrigger(t *testing.T) {
	runTriggerCases(t, "fix.yaml", []triggerCase{
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: true},
		{
			name:    "/fs-fix comment on an MR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				toMRNote(t, ev)
			},
			want: true,
		},
		{name: "review requested changes", fixture: "review-changes-requested.json", want: true},
		{
			name:    "review requested changes on a bot PR without fullsend-fix",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "state")["labels"] = []any{}
			},
			want: true,
		},
		{
			name:    "review requested changes on a human PR with fullsend-fix",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "state"), "change_proposal")["author_id"] = "alice"
			},
			want: true,
		},
		{
			name:    "review requested changes on a human PR without fullsend-fix",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "state"), "change_proposal")["author_id"] = "alice"
				sub(t, ev, "state")["labels"] = []any{}
			},
			want: false,
		},
		{
			name:    "review requested changes on a PR labeled fullsend-no-fix",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "state")["labels"] = []any{"fullsend-fix", "fullsend-no-fix"}
			},
			want: false,
		},
		{
			name:    "review requested changes on a fork PR",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "state"), "change_proposal")["is_fork"] = true
			},
			want: false,
		},
		{
			name:    "review requested changes by a human",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["kind"] = "human"
				sub(t, ev, "actor")["id"] = "alice"
				sub(t, sub(t, ev, "transition"), "review")["reviewer_id"] = "alice"
			},
			want: false,
		},
		{
			name:    "review requested changes by a non-review bot",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["id"] = "dependabot[bot]"
				sub(t, sub(t, ev, "transition"), "review")["reviewer_id"] = "dependabot[bot]"
			},
			want: false,
		},
		{
			name:    "review approved",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "review")["state"] = "approved"
			},
			want: false,
		},
		{
			name:    "review commented",
			fixture: "review-changes-requested.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "transition"), "review")["state"] = "commented"
			},
			want: false,
		},
		{
			name:    "/fs-fix comment by a bot",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-fix comment edited",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, ev, "transition")["kind"] = "comment_edited"
			},
			want: false,
		},
		{
			name:    "/fs-fix comment on a fork PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				sub(t, sub(t, ev, "state"), "change_proposal")["is_fork"] = true
			},
			want: false,
		},
		{
			name:    "/fs-fix comment on a PR whose lookup failed",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, ev, "state"), "change_proposal")
			},
			want: false,
		},
		{
			name:    "/fs-fix comment on an issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				asIssueComment(t, ev)
			},
			want: false,
		},
		{
			name:    "/fs-fix comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-fix")
			},
			want: false,
		},
		{
			name:    "/fs-fix comment on a discussion",
			fixture: "discussion-fs-vouch-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-fix")
			},
			want: false,
		},
		{
			name:    "/fs-fix-stop comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-fix-stop")
			},
			want: false,
		},
		{
			name:    "comment without a command",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				delete(sub(t, sub(t, ev, "transition"), "comment"), "command")
			},
			want: false,
		},
		{
			name:    "/fs-review comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-review")
			},
			want: false,
		},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
		{name: "PR synchronized", fixture: "pr-synchronized.json", want: false},
		{name: "MR opened", fixture: "gitlab-mr-opened.json", want: false},
		{name: "PR closed", fixture: "pr-closed.json", want: false},
		{name: "ready-to-code label added to an issue", fixture: "ready-to-code-labeled.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
	})
}

// Dispatch skips an agent whose trigger errors (for example on a missing
// key), so every trigger must evaluate cleanly on every fixture shape.
func TestTriggersEvaluateOnEveryFixture(t *testing.T) {
	dir := fixturesDir(t)
	files, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil || len(files) == 0 {
		t.Fatalf("listing fixtures in %s: %v", dir, err)
	}
	harnessFiles, err := filepath.Glob(filepath.Join("..", "*.yaml"))
	if err != nil {
		t.Fatalf("listing harness files: %v", err)
	}
	tested := 0
	for _, harnessFile := range harnessFiles {
		if !hasTrigger(t, harnessFile) {
			continue
		}
		tested++
		prg := compileTrigger(t, loadTrigger(t, harnessFile))
		for _, f := range files {
			t.Run(filepath.Base(harnessFile)+"/"+filepath.Base(f), func(t *testing.T) {
				ev := loadFixture(t, dir, filepath.Base(f))
				if _, _, err := prg.Eval(map[string]any{"event": ev}); err != nil {
					t.Errorf("evaluating trigger: %v", err)
				}
			})
		}
	}
	if tested == 0 {
		t.Fatal("no harness file in harness/ declares a trigger")
	}
}

func hasTrigger(t *testing.T, harnessFile string) bool {
	t.Helper()
	data, err := os.ReadFile(harnessFile)
	if err != nil {
		t.Fatalf("reading %s: %v", harnessFile, err)
	}
	var h struct {
		Trigger string `yaml:"trigger"`
	}
	if err := yaml.Unmarshal(data, &h); err != nil {
		t.Fatalf("parsing %s: %v", harnessFile, err)
	}
	return strings.TrimSpace(h.Trigger) != ""
}
