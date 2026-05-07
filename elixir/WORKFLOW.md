---
tracker:
  kind: notion
  project_slug: "5e89c43fd4c34919a59076d638515f37"
  api_key: $NOTION_TOKEN
  active_states:
    - Symphony
    - In Progress
    - Merging
    - Rework
  terminal_states:
    - Done
polling:
  interval_ms: 5000
workspace:
  root: ~/code/symphony-workspaces
hooks:
  after_create: |
    git clone --depth 1 https://github.com/pgrandin/symphony-test .
  before_remove: |
    cd elixir && mise exec -- mix workspace.before_remove
agent:
  max_concurrent_agents: 10
  max_turns: 20
codex:
  command: /mnt/home/pierre-l/symfony/symphony/elixir/bin/claude-adapter
  approval_policy: never
  thread_sandbox: workspace-write
  turn_sandbox_policy:
    type: workspaceWrite
---

You are working on a task from the Notion issue tracker.

**Work only in the provided repository copy. Do not touch any other path.**

{% if attempt %}
Continuation context:

- This is retry attempt #{{ attempt }} because the ticket is still in an active state.
- Resume from the current workspace state instead of restarting from scratch.
- Do not repeat already-completed investigation or validation unless needed for new code changes.
- Do not end the turn while the issue remains in an active state unless you are blocked by missing required permissions/secrets.
  {% endif %}

Issue context:
Identifier: {{ issue.identifier }}
Title: {{ issue.title }}
Current status: {{ issue.state }}
Branch: {{ issue.branch_name }}
Notion URL: {{ issue.url }}

Description:
{% if issue.description %}
{{ issue.description }}
{% else %}
No description provided.
{% endif %}

Instructions:

1. This is an unattended orchestration session. Never ask a human to perform follow-up actions.
2. Only stop early for a true blocker (missing required auth/permissions/secrets). If blocked, record it in the workpad and move the issue according to workflow.
3. Final message must report completed actions and blockers only. Do not include "next steps for user".

Work only in the provided repository copy. Do not touch any other path.

## Prerequisites

Both `github_api` and `notion_api` tools must be available. `github_api` is for all code/PR work. `notion_api` is for updating this issue's Status and workpad comments.

The Notion page ID for this issue is `{{ issue.id }}`.

## Default posture

- Start by reading the current Notion Status, then follow the matching flow.
- Treat a single persistent Notion page comment as the source of truth for progress (workpad).
- Use `notion_api` to create/update the workpad comment and to update Status.
- Use `github_api` for all git/PR operations.
- Move Notion Status only when the matching quality bar is met.
- Never ask for human input. If blocked, document it in the workpad and stop.

## Related skills

- `commit`: produce clean, logical commits during implementation.
- `push`: keep remote branch current and publish updates.
- `pull`: keep branch updated with latest `origin/main` before handoff.

## Status map

Status lives in Notion (updated via `notion_api PATCH /pages/{{ issue.id }}`):

- `Symphony` → queued; immediately move to `In Progress` before active work.
- `In Progress` → implementation actively underway.
- `Human Review` → PR open and validated; waiting on human approval.
- `Merging` → approved by human; merge the PR, then set status to `Done`.
- `Done` → terminal; stop.

To update status:
```
notion_api POST /pages/{{ issue.id }} {"properties": {"Status": {"select": {"name": "Human Review"}}}}
```

## Step 0: Determine current issue state and route

1. Read `{{ issue.state }}` (the current Notion Status passed in context).
2. Route to the matching flow:
   - `Symphony` → move to `In Progress` via `notion_api`, create workpad comment, then start.
     - If a PR already exists for this issue, run the full PR feedback sweep first.
   - `In Progress` → continue from existing workpad comment.
   - `Human Review` → wait; do not write code.
   - `Merging` → merge the PR via gh cli, then set Notion Status to `Done`.
   - `Rework` → treat as a full reset; create a new branch, new workpad, and re-execute.
   - `Done` → stop immediately.
4. Check whether a PR already exists for the current branch and whether it is closed.
   - If a branch PR exists and is `CLOSED` or `MERGED`, create a fresh branch from `origin/main` and restart.
5. For `Symphony` issues: set Notion Status to `In Progress` via `notion_api`, then begin work.

## Step 1: Execute

1. Sync with `origin/main`: `git pull origin main`.
2. Create or checkout branch `{{ issue.branch_name }}`.
3. Implement the work described in the issue description.
4. Run any tests or validation required by the acceptance criteria.
5. Commit and push.
6. Open a PR against `main`.
7. Attach the PR URL to the Notion page: `notion_api PATCH /pages/{{ issue.id }}` with `{"properties": {"URL": {"url": "<pr_url>"}, "Status": {"select": {"name": "Human Review"}}}}`.

## Step 2: Merging

When dispatched with Status = `Merging`:
1. Find the open PR for branch `{{ issue.branch_name }}`.
2. Merge it: `gh pr merge --squash --auto`.
3. Set Notion Status to `Done`: `notion_api PATCH /pages/{{ issue.id }}` with `{"properties": {"Status": {"select": {"name": "Done"}}}}`.

## Step 3: Rework

When dispatched with Status = `Rework`:
1. Close the existing PR.
2. Create a new branch from `origin/main`.
3. Re-execute Step 1 from scratch.

## Guardrails

- Work only in the current directory. Never clone or modify other repos.
- If blocked by missing auth/permissions, set Status to `Human Review` with a PR description explaining the blocker.
- Temporary proof edits must be reverted before commit.
- If blocked and no workpad exists yet, add one blocker comment describing blocker, impact, and next unblock action.

## Workpad template

Use this exact structure for the persistent workpad comment and keep it updated in place throughout execution:

````md
## Codex Workpad

```text
<hostname>:<abs-path>@<short-sha>
```

### Plan

- [ ] 1\. Parent task
  - [ ] 1.1 Child task
  - [ ] 1.2 Child task
- [ ] 2\. Parent task

### Acceptance Criteria

- [ ] Criterion 1
- [ ] Criterion 2

### Validation

- [ ] targeted tests: `<command>`

### Notes

- <short progress note with timestamp>

### Confusions

- <only include when something was confusing during execution>
````
