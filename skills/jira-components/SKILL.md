---
name: jira-components
description: >-
  Use when recommending Jira component assignments for the issue being
  triaged. Jira-only skill that reads the project's components and the
  issue's current components from a file the pre-script stages. Produces
  component_actions in the agent result JSON.
---

# Jira Components

Recommend component assignments for the issue being triaged. Jira projects
can have a set of first-class components that categorize issues by area of
ownership. This skill reads the allowed components and recommends which
ones to assign.

Do not query Jira for components. The pre-script reads them with the
fullsend CLI before the sandbox starts and stages them in
`/tmp/jira-components/components.json`. That file is the only source of
component data.

## Step 1: Read the staged component data

```bash
jq '.' /tmp/jira-components/components.json
```

The file has a `status` field:

| `status` | Meaning | What to do |
|----------|---------|------------|
| `ok` | `available` lists the project's components (`name`, and `description` when set). `current` lists the names already on the issue. | Continue to Step 2. |
| `unsupported` | The tracker has no components. | Expected. Skip component assignment. |
| `denied` | Reading the components was refused (`read` says which read). | Skip component assignment. |
| `failed` | The components could not be read (`read` says which read). | Skip component assignment. |

Skip component assignment, without emitting `component_actions`, when:

- the file is missing or is not valid JSON;
- `status` is anything other than `ok`;
- `available` is not an array of objects with a string `name`, or `current`
  is not an array of strings;
- `available` is empty: the project defines no components.

When you skip, do not read the components another way. You may say in
`reasoning` that component data was unavailable and give the `status`.

## Step 2: Recommend components

Based on the issue content, the `available` components and the `current`
components:

- Recommend components to **add** if they clearly apply and are not in
  `current`.
- Recommend components to **remove** if they are in `current` and no
  longer apply.
- If no components clearly apply, do not emit `component_actions` at all.
  Silence is better than noise.
- Only recommend components whose `name` is in `available`. Do not invent
  components.

## Output

Include your recommendations in the `component_actions` field of the agent
result JSON:

```json
"component_actions": {
  "reason": "Single sentence explaining the component choices.",
  "actions": [
    { "action": "add", "component": "backend" },
    { "action": "remove", "component": "frontend" }
  ]
}
```

Write one concise sentence for `reason` that justifies the batch. Do not
include component justifications in the `comment` field -- the pipeline
appends the reason automatically.
