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
  repo_finish: pull-request # pull-request | push | none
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

<!-- An example of rules for kinds of work, not in force while
     it is inside this comment. To use the rules, move them out
     of it and change the names. A rule comes before the
     defaults, the ones chosen in the app's settings included.

- Use haiku at low effort for documentation.
- Use opus at high effort for coding.
-->

# Work on a repository

- Give a coding task a repo workspace, so that it has a
  branch of its own.
- repo_finish above says how such a task ends. The task is
  told the rule itself, so leave it out of the brief.
- Put the pull request's link in the summary.
