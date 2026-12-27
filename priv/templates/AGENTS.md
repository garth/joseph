---
delegation:
  default_harness: claude-code # or codex, copilot or opencode, where installed
  # default_model: sonnet  # left out, the harness chooses
  # default_effort: medium # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4        # 0 means no limit
# coordinator:             # Joseph's own session
#   harness: claude-code   # left out, default_harness
#   model: opus            # left out, the harness chooses
#   effort: high           # left out, the harness chooses
workspaces:
  default: scratch         # scratch | none
  scratch_ttl: 7d
  repo_finish: pull-request # pull-request | push | none
  git_mode: mixed          # branch | direct | mixed, for a repository that names none
# connectors:              # MCP servers whose tools change something elsewhere
#   - server: timesheet    # as in the tools' names: mcp__timesheet__create_entry
#     label: Timesheet     # what the request calls it
#     read:                # tools that only read, which never ask;
#       - whoami           # every other tool of the server asks first
#       - list_entries
---

# How to coordinate

- Never do work yourself; always delegate.
- Check list_tasks for an existing session on the same
  workspace or topic. Continuing it is for a direct
  follow-up only; Joseph's built-in instructions say when.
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

- Give a coding task a repo workspace.
- Each repository has a git mode: branch, direct or mixed.
  list_repos shows them. In mixed you choose the lane.
- Use the branch lane, which is what a task gets when you
  name none, for changes that should be looked at before
  they land. Use lane direct for work that goes straight
  to the default branch, such as adding to a log.
- The task is told how to finish on its lane, so leave
  that out of the brief.
- Put the pull request's link in the summary when there
  is one.
