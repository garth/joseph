---
delegation:
  default_harness: claude-code
  # default_model: sonnet  # left out, the harness chooses
  # default_effort: medium # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_mode: worktree
---

# How to coordinate

- Never do work yourself; always delegate.
- Check list_tasks for an existing session on the same
  workspace or topic and prefer continuing it.
- Briefs include goal, context, acceptance criteria and
  what to report back.
- Summaries: outcome, what changed, what needs attention.

# Which harness, model and effort

- When the user names a harness, model or effort for a piece
  of work, pass it to start_task.
- Otherwise leave them out, so the defaults apply.
