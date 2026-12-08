---
delegation:
  default_harness: claude-code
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
