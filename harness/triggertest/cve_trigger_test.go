package triggertest

import "testing"

// TestCveTrigger covers harness/cve.yaml: a person's /fs-cve comment on a
// work item starts the agent, on any of the three trackers. Nothing else
// does: no label, no bot, no pull request and no merge request.
func TestCveTrigger(t *testing.T) {
	runTriggerCases(t, "cve.yaml", []triggerCase{
		{
			name:    "/fs-cve comment on a GitHub issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
				asIssueComment(t, ev)
			},
			want: true,
		},
		{
			name:    "/fs-cve comment on a GitLab issue",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
				asIssueComment(t, ev)
				sub(t, ev, "source")["system"] = "gitlab"
			},
			want: true,
		},
		{
			name:    "/fs-cve comment on a Jira issue",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
			},
			want: true,
		},
		{
			name:    "/fs-cve comment by a bot",
			fixture: "jira-fs-triage-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
				sub(t, ev, "actor")["kind"] = "bot"
			},
			want: false,
		},
		{
			name:    "/fs-cve comment on a PR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
			},
			want: false,
		},
		{
			name:    "/fs-cve comment on an MR",
			fixture: "fs-fix-comment.json",
			edit: func(t *testing.T, ev map[string]any) {
				setCommand(t, ev, "/fs-cve")
				toMRNote(t, ev)
			},
			want: false,
		},
		{
			name:    "a label added to an issue",
			fixture: "issue-opened.json",
			edit: func(t *testing.T, ev map[string]any) {
				setLabel(ev, "fullsend-cve", "added")
			},
			want: false,
		},
		{name: "/fs-triage comment on a Jira issue", fixture: "jira-fs-triage-comment.json", want: false},
		{name: "/fs-fix comment on a PR", fixture: "fs-fix-comment.json", want: false},
		{name: "issue opened", fixture: "issue-opened.json", want: false},
		{name: "PR opened", fixture: "pr-opened.json", want: false},
	})
}
