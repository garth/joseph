# The sandbox for tasks

Build notes for `Joseph.Sandbox`: how a task's agent is started in a view of the machine made for that task alone. This file describes what is built; the moduledoc of `Joseph.Sandbox` lists the settings.

## What decides

Two things have to be true before a task runs in the sandbox, and neither is on by default.

- The server has bubblewrap's path (`config :joseph, Joseph.Sandbox, command:`, from `JOSEPH_TASK_SANDBOX`, which `services.joseph.sandbox.enable` sets). `Joseph.Sandbox.command/0` reads it.
- The policy's `sandbox` section says so for the task. `Joseph.Policy.sandboxed?/3` takes the workspace's type and, for a `repo` workspace, the repository's name, and answers `:off`, `:record` or `:on` with the setting that decided: a repository's entry comes before the workspace type's, which comes before `default`.

`Joseph.Sandbox.decide/1` puts the two together when a task first starts (`sandbox_mode/2` in `Joseph.Sessions.Server`). On `:on` the session's `sandbox` column is set to true in a transaction of its own, before the adapter is called, and it is never set back. A resume, a restart of the server and a hand-over all read that column and not the policy, so an agent is always resumed the way it was started. Joseph's own agent (`kind: "coordinator"`) is never sandboxed.

A policy that cannot be read stops new tasks anyway (`Joseph.Tasks` refuses them). `decide/1` gives `{:error, :policy_unreadable}` for the case where it breaks between that check and the launch, unless no sandbox is set up, in which case the task runs as it always has.

## Failing closed

`Joseph.Harness.launch_context/3` is the one place both adapter calls go through (`launch/1` and the `:exited` branch of `hand_over/2`). For a session with `sandbox: true` it calls `Joseph.Sandbox.check/2` and `Joseph.Sandbox.plan/2` and puts the `%Joseph.Sandbox{}` in the context; any error comes back as `{:error, {:sandbox, why}}` and the adapter is not called. `harness_failed/2` turns that into the `harness_error` event and the failure report with `Joseph.Sandbox.explain/1`, which writes one sentence a person can act on and ends "Nothing was started."

The reasons: `:not_set_up`, `:unusable` (bubblewrap ran a probe and failed, usually because user namespaces are off), `{:harness, name}` (the adapter's `capabilities/0` has no `sandbox: true`), `:direct_lane`, `:no_socket`, `:no_claude_token`, `{:home, reason}`, `{:workspace, text}` and `:policy_unreadable`. Add a clause to `why/1` for a new one, and keep the words free of paths the user did not set.

An adapter says it can run sandboxed with `sandbox: true` in `capabilities/0`, and may export `sandbox_ready/0` for what it needs besides (Claude Code checks its token file). Only `Joseph.Harness.ClaudeCode` does so far. An adapter that takes a context with `:sandbox` must start its agent through `Joseph.Harness.Tmux.launcher/4` with that context as the note, which is what puts the agent inside.

## Record mode

Under `record` the task starts exactly as it does with the sandbox off. `sandbox_recorded/3` writes a `sandbox_recorded` event to the task's log with `would: "start"`, or `would: "not_start"` and the reason, and the rule that decided. It is there to find out, on real work, which tasks a sandbox would refuse before `on` refuses them. It does not yet record what a task that did start would have missed inside.

## The view

`Joseph.Sandbox.plan/2` makes the task's folders and builds the mount list with `Joseph.Sandbox.Mounts.args/1`. The list is an allow-list: nothing is mounted whole and then hidden.

| Inside | From | Access |
| --- | --- | --- |
| The server user's home path | `<sandboxes>/<session id>/home` | write |
| `/tmp` | `<sandboxes>/<session id>/tmp` | write |
| The task's working directory | the same path | write |
| The repository's `objects`, `refs` and `logs`, and the worktree's own folder under `worktrees/` | the same paths | write |
| The rest of the repository's git folder | the same path | read |
| The task's files area | the same path | write |
| The attachments' root | `<sandboxes>/<session id>/attachments` | read |
| The session's runtime folder | the same path | read |
| The folder of the tasks' socket | the same path | read |
| `/nix/store`, `/bin`, `/usr`, `/lib`, `/lib64` and the configured extra folders | the same paths | read |
| A fixed list of names in `/etc` | the same paths | read |
| `/proc`, `/dev`, `/run` | new, empty but for `/run/current-system` | |

`<sandboxes>` is `Joseph.Paths.get(:sandboxes)`. The namespaces are new for users, processes, IPC, the host name and cgroups; the network is the machine's own in this phase. The agent keeps the server user's number, so files it writes belong to that user.

Binds are sorted by depth, with a writable one after a read-only one at the same path, so a deeper mount is never hidden by a shallower one. Folders are bound, never single files that a program replaces by renaming, with the one exception of the few `/etc` files, which the task cannot write.

A worktree's git folders come from the server's own reading of them (`Joseph.Workspaces.Git.Dirs`), and `plan/2` refuses a worktree whose `.git` file points anywhere but under the listed repository's `worktrees/` folder, since a task can write that file. The repository's configuration and hooks stay read-only, so a sandboxed task cannot set a hook or a setting that the user's or the server's git would later run. Git's own housekeeping is off inside (`maintenance.auto`, `gc.auto`), because it would try to write `packed-refs` in the read-only folder.

The home is made once. `home_template` is copied into it then and not again, so what a task changes in its home is kept across a resume. `Joseph.Sandbox.remove/1` deletes the home, `/tmp` and attachments view when the task's files are removed (`files_removed/2` in `Joseph.Sessions.Cleanup`).

## Attachments

The server keeps each attachment in a folder of its own under one root, for every task. A sandboxed task gets a view of that root with its own attachments only: `Joseph.Sandbox.attach/2` hard-links each plain file, or copies it when linking fails, into `<sandboxes>/<session id>/attachments/<attachment folder>`, and that folder is mounted read-only at the root's path. The paths the server names in a message are therefore the same inside. `plan/2` calls it at a start, and `sandbox_attach/2` in `Joseph.Sessions.Server` calls it before a message is typed to a running agent, so a file on a later message appears in the mounted folder without a restart.

## The launch

`Joseph.Harness.Tmux.launcher/4` writes a different launcher for a sandboxed context. It exports nothing. The mount options and every variable the agent is to have, its tokens among them, go into `sandbox.args` in the session's runtime folder (mode 0600, each option ended by a zero byte). The launcher opens that file as descriptor 9, removes it, checks it is gone, and runs bubblewrap with `--clearenv`, a `--setenv` for each allowed name the tmux server's environment has, and `--args 9`. So the token is on no command line and in no file once the agent runs, and the agent's environment holds only what was named: `Joseph.Sandbox.pass/0`, the sandbox's own (`HOME` and git's settings) and the session's. A name that is not a shell identifier, or a zero byte in any option, raises before anything is written. `remove_launcher/1` discards a `sandbox.args` that a start left behind.

## The tasks' socket

A process that can open the main MCP socket with no token is taken for the server's own user (`joseph login`, `joseph phone`). A sandboxed task must not be able to, so it gets another socket: `Joseph.MCP.tasks_socket_path/0`, in a folder of its own beside the main one, mode 0700, which is the only part of the server's runtime folder mounted inside. `Joseph.MCP.Server` starts a second `Joseph.MCP.Listener` for it and its connections are started with `{:tasks, socket}`. `admit/2` in `Joseph.MCP.Connection` lets through a session with `sandbox: true` and an ended session's token (so a late hook gets its usual answer), and turns everything else into `:refused`: a caller with no token, a session that is not sandboxed, Joseph's own. `launch_context/3` points the agent's `JOSEPH_MCP_SOCKET` at it.

## Claude Code inside

- It signs in with a token from `claude_token_file`, given as `CLAUDE_CODE_OAUTH_TOKEN`. The file is read at each start (`sandbox_token/0`): a missing or odd one is `:no_claude_token` and nothing starts. The user's own login is not mounted.
- `Joseph.Harness.ClaudeCode.Trust.seed/2` writes the home's `.claude.json` with the workspace trusted and onboarding done, so the agent does not stop at a first-run screen. The user's own file is not touched.
- `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`: the repository memory the server gives is the one memory.
- The transcript is in the task's home, so `Joseph.Harness.ClaudeCode.Transcript.projects_dir/1` looks there, and a hook's own `transcript_path` is ignored for a sandboxed session.
- There is no status line, so no usage figures come from a sandboxed task.
- The agent's instructions gain `sandbox_rules/1` and, for a repository, `sandbox_finish/1` (`Joseph.Harness`): what is missing in plain words, to carry on with the rest and list what was missed, and to commit without pushing, since the sandbox has no credentials to push with yet.

## Tests

- `test/joseph/sandbox/mounts_test.exs`: the option list, with no bubblewrap needed.
- `test/joseph/sandbox/launcher_test.exs`: the launcher and the options file, and one real run.
- `test/joseph/sandbox_test.exs`: `decide/1`, `check/2`, `explain/1`, `plan/2`, the home template, attachments, removal.
- `test/joseph/sandbox_start_test.exs`: a task's start through `Joseph.Tasks` with the fake harness (`Joseph.Harness.Fake.sandbox/1` gives it the capability, and it sends `{:harness, :sandboxed, id, sandbox}` to the observer).
- `test/joseph/mcp/tasks_socket_test.exs`: who the tasks' socket serves.
- `test/joseph/sandbox_inside_test.exs`, tagged `:tmux`: the Claude Code adapter starts a stand-in `claude` in a real sandbox, and the stand-in reports what it could see, read, write and run. Every secret in it is invented.

`Joseph.SandboxHelpers` (`test/support/sandbox_helpers.ex`) sets a sandbox up for a test and writes a policy. Tests that make a real sandbox are skipped, saying why, where bubblewrap is missing or cannot make one. A stand-in program for such a test must be in a folder that is mounted inside (a `read_only` entry, or the working directory): the sandbox has a `/tmp` of its own, so a script under the tests' temporary folder is not there.

## What was checked by hand

On NixOS with bubblewrap 0.13 and Claude Code 2.1: the release's `joseph mcp` and `claude --version` run inside; a commit, a branch, a stash, a fetch and a rebase work in a worktree with the repository's git folder read-only; a Unix socket in a folder bound read-only can still be connected to, which is why the tasks' socket has a folder of its own.
