# The sandbox for tasks

Build notes for `Joseph.Sandbox`: how a task's agent is started in a view of the machine made for that task alone. This file describes what is built; the moduledoc of `Joseph.Sandbox` lists the settings.

## What decides

Two things have to be true before a task runs in the sandbox, and neither is on by default.

- The server has bubblewrap's path (`config :joseph, Joseph.Sandbox, command:`, from `JOSEPH_TASK_SANDBOX`, which `services.joseph.sandbox.enable` sets). `Joseph.Sandbox.command/0` reads it.
- The policy's `sandbox` section says so for the task. `Joseph.Policy.sandboxed?/3` takes the workspace's type and, for a `repo` workspace, the repository's name, and answers `:off` or `:on` with the setting that decided, such as `sandbox.repos.app=on`: a repository's entry comes before the workspace type's, which comes before `default`.

`Joseph.Sandbox.decide/1` puts the two together when a task first starts (`sandbox_mode/1` in `Joseph.Sessions.Server`). On `:on` the session's `sandbox` column is set to true in a transaction of its own, before the adapter is called, and it is never set back. The rule that decided is kept beside it in `sandbox_rule`, for a task that runs outside too, on a server that has a sandbox set up. That is what the mark on the task's card and page shows (`sandbox_mark/1` in `JosephWeb.JosephComponents`): inside or outside, and the rule. A session with no rule, as on a server with no sandbox, has no mark. A resume, a restart of the server and a hand-over all read that column and not the policy, so an agent is always resumed the way it was started. Joseph's own agent (`kind: "coordinator"`) is never sandboxed.

A policy that cannot be read stops new tasks anyway (`Joseph.Tasks` refuses them). `decide/1` gives `{:error, :policy_unreadable}` for the case where it breaks between that check and the launch, unless no sandbox is set up, in which case the task runs as it always has.

## Failing closed

`Joseph.Harness.launch_context/3` is the one place both adapter calls go through (`launch/1` and the `:exited` branch of `hand_over/2`). For a session with `sandbox: true` it calls `Joseph.Sandbox.check/2`, the adapter's `sandbox_needs/0` and `Joseph.Sandbox.plan/3`, and puts the `%Joseph.Sandbox{}` in the context; any error comes back as `{:error, {:sandbox, why}}` and the adapter is not called. `harness_failed/2` turns that into the `harness_error` event and the failure report with `Joseph.Sandbox.explain/1`, which writes one sentence a person can act on and ends "Nothing was started."

The reasons: `:not_set_up`, `:unusable` (bubblewrap ran a probe and failed, usually because user namespaces are off), `{:harness, name}` (the adapter's `capabilities/0` has no `sandbox: true`), `:direct_lane`, `:no_socket`, `:no_claude_login`, `{:folder, path}` (a folder of the policy's that is missing or may not be given), `{:home, reason}`, `{:workspace, text}` and `:policy_unreadable`. Add a clause to `why/1` for a new one, and keep the words free of paths the user did not set.

An adapter says it can run sandboxed with `sandbox: true` in `capabilities/0`, and may export `sandbox_needs/0` for what it needs of the user's inside: `{:ok, %{read: paths, write: paths}}`, or an error that stops the start (Claude Code gives its sign-in's folder and the user's instructions, and refuses with nothing to sign in with). Only `Joseph.Harness.ClaudeCode` does so far. An adapter that takes a context with `:sandbox` must start its agent through `Joseph.Harness.Tmux.launcher/4` with that context as the note, which is what puts the agent inside.

## The view

`Joseph.Sandbox.plan/3` makes the task's folders and builds the mount list with `Joseph.Sandbox.Mounts.args/1`. The list is an allow-list: nothing is mounted whole and then hidden.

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
| `.gitconfig` in the home, with a few of the user's git settings | `<sandboxes>/<session id>/gitconfig`, which the server writes | read |
| The user's `ignore` and `attributes` in `.config/git` | the same paths | read |
| The folders the policy gives the workspace (`sandbox.folders`) | the same paths | read, or write where the policy says so |
| What the adapter needs (`sandbox_needs/0`) | the same paths | as the adapter says |
| The folder of the Nix daemon's socket, when Nix does not trust the server's user | the same path | read |
| `/nix/store`, `/bin`, `/usr`, `/lib`, `/lib64` | the same paths | read |
| A fixed list of names in `/etc` | the same paths | read |
| `/proc`, `/dev`, `/run` | new, empty but for `/run/current-system` | |

`<sandboxes>` is `Joseph.Paths.get(:sandboxes)`. The namespaces are new for users, processes, IPC, the host name and cgroups; the network is the machine's own in this phase. The agent keeps the server user's number, so files it writes belong to that user.

Binds are sorted by depth, with a writable one after a read-only one at the same path, so a deeper mount is never hidden by a shallower one. Folders are bound, never single files that a program replaces by renaming, with the one exception of the few `/etc` files, which the task cannot write.

A worktree's git folders come from the server's own reading of them (`Joseph.Workspaces.Git.Dirs`), and `plan/3` refuses a worktree whose `.git` file points anywhere but under the listed repository's `worktrees/` folder, since a task can write that file. The repository's configuration and hooks stay read-only, so a sandboxed task cannot set a hook or a setting that the user's or the server's git would later run. Git's own housekeeping is off inside (`maintenance.auto`, `gc.auto`), because it would try to write `packed-refs` in the read-only folder.

The user's own git settings files are not in the view, because a settings file can hold a token: in an address, a header, a helper's command or a file it includes. `git_settings/1` reads the user's two files (`.config/git/config`, then `.gitconfig`) with `Joseph.Workspaces.Git.file_settings/1`, keeps the settings on a short list (`@git_settings`: the name and address for commits, and plain choices such as `pull.rebase`), and writes them to a file beside the task's home at every start. That file is mounted read-only at `.gitconfig`, so the task cannot change it, and a value with a control character or of more than 1024 bytes is left out. With none of those settings there is no file, and the task may keep a `.gitconfig` of its own. `ignore` and `attributes` are bound as they are, each only where it is a plain file, and never the folder: git keeps stored credentials in `.config/git` too. To give tasks another setting, add its name to the list; one that names a program, an address or a file does not belong there.

The policy's folders (`Joseph.Policy.sandbox_folders/2`: those under `all`, then those under the repository's name) are checked by `granted/2` at every start, each by where it really is, with the links in its path followed (`grantable?/2`). The start stops with `{:folder, path}` for a folder that is missing, or that is or holds the user's home or one of the server's own folders: the runtime folder, the files, the attachments, the configuration, the vault, the sandboxes, the workspaces, the scratch folders, the database's folder, and what the adapter mounts to write (Claude Code's sign-in). It stops too for a folder inside the runtime folder, the files, the attachments, the configuration, the vault, the sandboxes or the adapter's folder. A folder inside the user's home, the workspaces, the scratch folders or the database's folder is the policy's to give: a project's checkout is usually in one of them, and on many machines the database is in the folder that holds everything else.

The Nix daemon's socket goes in only when `nix_socket/0` finds that the daemon does not trust the server's user: it asks `nix store info --json` and reads `trusted`. A user Nix trusts can have the daemon build with any setting, which amounts to running anything on the machine as the daemon, so for such a user the socket stays out, and so it does when Nix gives no answer. With the socket in, the task's `NIX_REMOTE` is `daemon` and a Nix shell builds and fetches as it does outside. The daemon's builds do not run in the task's sandbox. They run in Nix's own.

The home is made once and kept, so what a task changes in its home is there after a resume. `Joseph.Sandbox.remove/1` deletes the home, `/tmp` and attachments view when the task's files are removed (`files_removed/2` in `Joseph.Sessions.Cleanup`).

## Attachments

The server keeps each attachment in a folder of its own under one root, for every task. A sandboxed task gets a view of that root with its own attachments only: `Joseph.Sandbox.attach/2` hard-links each plain file, or copies it when linking fails, into `<sandboxes>/<session id>/attachments/<attachment folder>`, and that folder is mounted read-only at the root's path. The paths the server names in a message are therefore the same inside. `plan/3` calls it at a start, and `sandbox_attach/2` in `Joseph.Sessions.Server` calls it before a message is typed to a running agent, so a file on a later message appears in the mounted folder without a restart.

## The launch

`Joseph.Harness.Tmux.launcher/4` writes a different launcher for a sandboxed context. It exports nothing. The mount options and every variable the agent is to have, its tokens among them, go into `sandbox.args` in the session's runtime folder (mode 0600, each option ended by a zero byte). The launcher opens that file as descriptor 9, removes it, checks it is gone, and runs bubblewrap with `--clearenv`, a `--setenv` for each allowed name the tmux server's environment has, and `--args 9`. So the token is on no command line and in no file once the agent runs, and the agent's environment holds only what was named: `Joseph.Sandbox.pass/0`, the sandbox's own (`HOME` and git's settings) and the session's. A name that is not a shell identifier, or a zero byte in any option, raises before anything is written. `remove_launcher/1` discards a `sandbox.args` that a start left behind.

## The tasks' socket

A process that can open the main MCP socket with no token is taken for the server's own user (`joseph login`, `joseph phone`). A sandboxed task must not be able to, so it gets another socket: `Joseph.MCP.tasks_socket_path/0`, in a folder of its own beside the main one, mode 0700, which is the only part of the server's runtime folder mounted inside. `Joseph.MCP.Server` starts a second `Joseph.MCP.Listener` for it and its connections are started with `{:tasks, socket}`. `admit/2` in `Joseph.MCP.Connection` lets through a session with `sandbox: true` and an ended session's token (so a late hook gets its usual answer), and turns everything else into `:refused`: a caller with no token, a session that is not sandboxed, Joseph's own. `launch_context/3` points the agent's `JOSEPH_MCP_SOCKET` at it.

## Claude Code inside

- It signs in from the folder the server keeps Claude Code's sign-in in (`login_dir/0`, from `JOSEPH_CLAUDE_LOGIN_DIR`). The folder holds `.credentials.json` and nothing else of Claude Code's, and is mounted to write to, because Claude Code renews the sign-in by writing the file again. `CLAUDE_SECURESTORAGE_CONFIG_DIR` names it, and `launch_env/1` sets that for every Claude Code session the server starts, sandboxed or not: a session that kept the sign-in somewhere else would renew its own copy, and the copies would sign each other out. The variable is Claude Code's own and is not in its documentation, so check it when Claude Code is updated (`sandbox_inside_test.exs` runs a stand-in, not Claude Code).
- With no such folder it signs in with a token from `claude_token_file`, given as `CLAUDE_CODE_OAUTH_TOKEN`. The file is read at each start (`sandbox_token/0`). Such a token does not reach the connectors of the user's claude.ai account. With neither, the reason is `:no_claude_login` and nothing starts.
- Of the user's `~/.claude` it has, to read: `CLAUDE.md`, `rules`, `skills`, `commands`, `agents` and `settings.json`, each where it exists (`sandbox_needs/0`). So the user's own rules for agents hold inside. A hook that the settings name runs inside the sandbox, like everything else the agent starts. Plugins, conversations and the rest of the folder are not there.
- `Joseph.Harness.ClaudeCode.Trust.seed/2` writes the home's `.claude.json` with the workspace trusted and onboarding done, so the agent does not stop at a first-run screen. The user's own file is not touched. The task can write to its home, so the file there is read through `Joseph.VerifiedFile` and only when it is a plain file with one name at that very place; anything else is not read, and a new file is renamed into its place.
- `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`: the repository memory the server gives is the one memory.
- The transcript is in the task's home, so `Joseph.Harness.ClaudeCode.Transcript.projects_dir/1` looks there, and a hook's own `transcript_path` is ignored for a sandboxed session. `path/1` takes only a plain file that really is inside that home, with the links in its path followed.
- There is no status line, so no usage figures come from a sandboxed task.
- The agent's instructions gain `sandbox_rules/1` and, for a repository, `sandbox_finish/1` (`Joseph.Harness`): what is inside and what is missing in plain words, to carry on with the rest and list what was missed, and to commit and call `push_branch`, or for a repository under `sandbox.no_push` to commit and leave the work on the machine.

### The shared sign-in

The sign-in's folder is the one thing of the user's that a sandboxed Claude Code task can write, and every such task has the same one. What follows from that is accepted, and an operator should know it:

- A task can read the sign-in. The network is the machine's own in this phase, so a task that was led astray by text it read could use the sign-in as the account, or send it elsewhere. The file also holds the sign-ins of connectors added from Claude Code.
- A task can change or remove the file. Every Claude Code session on the server, Joseph's own included, then signs in again or stops at the sign-in screen until the user runs `/login` once. Claude Code does the same by itself when the provider refuses a sign-in: it empties the two tokens in the file and keeps the rest. That was seen with Claude Code 2.1.357 and an invented sign-in.
- A sign-in that was copied stays good until the user signs out of that session on claude.ai, so a new `/login` on the machine does not by itself end a copy's use.

The token file is the other choice ([setup.md](../setup.md#claude-codes-sign-in)): a task then has a token that lasts a year and no part in the user's own sign-in, and no claude.ai connectors. The server reads `.credentials.json` in the shared folder for the usage figures (`Joseph.Usage.ClaudeApi`) only as a plain file there, never through a link.

## What the server reads in a task's folders

A sandboxed task can write its workspace, its home, its `/tmp`, its files area and, for Claude Code, the sign-in's folder. It cannot write `<sandboxes>/<session id>` itself, its view of the attachments, the session's runtime folder or the repository's configuration and hooks. Where the server reads or writes in one of the folders the task can write, it takes nothing on trust from the path:

- The files area and artefacts are read through `Joseph.Files.open/2` and `Joseph.VerifiedFile` ([files.md](files.md)).
- The home's `.claude.json` and the transcript are read as described under [Claude Code inside](#claude-code-inside).
- Git runs in the worktree only for the task's own checks, with no network: whether it has unsaved work and which branch it is on (`Joseph.Workspaces.unsaved/1`, `worktree_branch/2`). Whatever reaches a remote, or `gh`, runs in the listed checkout or away from any repository.
- The mount points that `plan/3` makes in the home are made by bubblewrap, which refuses a destination that is a link and makes nothing outside the home when a folder on the way is one. Such a task does not start.
- `Joseph.Sandbox.remove/1` deletes with `File.rm_rf/1`, which removes a link and never what it points to.

The editor is outside this: it opens a task's folder as the server's user, with no sandbox ([editor.md](editor.md)).

## The push

A sandboxed task has no key or login for a remote, so the server pushes for it. `push_branch` is a tool only a session with `sandbox: true` is given (`available?/3` in `Joseph.MCP.Tools`), and `Joseph.Workspaces.Push.run/3` does the work:

- Only a `repo` workspace on a branch of its own has anything to push. The branch is the workspace row's, never one the task names.
- Everything else about the push is read in the server's own listed checkout of the repository (`Joseph.Workspaces.repo_path/1`), never in the worktree or in any file the task can write: which remote, its address, its default branch, the repository's name on GitHub and the git folders. The worktree is asked nothing. `Joseph.Workspaces.Git.worktree_branch/2` reads from that checkout's own list of worktrees that the task's worktree is one of them and is on the task's branch, and the push is refused otherwise, or when the repository is no longer listed.
- A repository under the policy's `sandbox.no_push` is refused (`Joseph.Policy.push?/2`).
- The remote's default branch has to be known and to be another branch. The remote itself is asked (`Git.default_branch/3` with `record: false`), because the record of it under `refs/` is in a folder the task writes to.
- `Joseph.Workspaces.Git.push_or_refused/3` runs `git push -- <remote> <branch>` through `Joseph.Workspaces.Git.Call`, which takes no option from the caller and writes the refspec itself, `refs/heads/<branch>:refs/heads/<branch>` with no `+`, so the push is never forced. It runs like a fetch: in the server's own git folder, with none of the repository's settings, hooks or helpers, to an allowed host only. It honours the remote's `pushurl` when there is one and refuses a remote with several. It refuses a remote that is a path on this machine, because the repository that takes such a push runs its own hooks as the server's user, and a repository that borrows objects from another (`objects/info/alternates`).
- With `repo_finish` at `pull-request`, `Joseph.Workspaces.pull_request/1` looks for an open pull request and `open_pull_request/5` opens one with `gh pr create` otherwise, away from the worktree, for the listed checkout's repository and with the default branch the remote gave as the base, with the task's title and text as the values of `--title=` and `--body=`. The address is recorded on the session as `complete_task` records one.

Every refusal is one of the server's own sentences. A push that fails after the branch went up is not undone, and a pull request that could not be opened comes back as a note beside `pushed: true`.

## Tests

- `test/joseph/sandbox/mounts_test.exs`: the option list, with no bubblewrap needed.
- `test/joseph/sandbox/launcher_test.exs`: the launcher and the options file, and one real run.
- `test/joseph/sandbox_test.exs`: `decide/1`, `check/2`, `explain/1`, `plan/3`, the policy's folders (through links, and beside the server's own), the git settings file, the Nix socket, attachments, removal.
- `test/joseph/sandbox_start_test.exs`: a task's start through `Joseph.Tasks` with the fake harness (`Joseph.Harness.Fake.sandbox/1` gives it the capability, and it sends `{:harness, :sandboxed, id, sandbox}` to the observer).
- `test/joseph/mcp/tasks_socket_test.exs`: who the tasks' socket serves.
- `test/joseph/sandbox_inside_test.exs`, tagged `:tmux`: the Claude Code adapter starts a stand-in `claude` in a real sandbox, and the stand-in reports what it could see, read, write and run, the sign-in's folder and the user's instructions among it. Every secret and sign-in in it is invented, and so is the home (`user_home:` in `Joseph.SandboxHelpers.set_up/1`).
- `test/joseph/workspaces/push_test.exs`: the push against a remote in the temporary folder (`config :joseph, :git_push_local` lets a test push to a path), where it goes when the worktree's own files name another repository, remote or default branch, and the pull request with a stand-in `gh`.
- `test/joseph/harness/claude_code/trust_test.exs`: `seed/2` with a link, a second name and a broken file in place of the state file.
- `test/joseph_web/live/sandbox_mark_test.exs`: the mark on the card and the page.

`Joseph.SandboxHelpers` (`test/support/sandbox_helpers.ex`) sets a sandbox up for a test and writes a policy. Tests that make a real sandbox are skipped, saying why, where bubblewrap is missing or cannot make one. `set_up/1` leaves the Nix socket out unless a test gives `nix:`. A stand-in program for such a test must be in a folder that is mounted inside (one the test's policy gives under `sandbox.folders`, or the working directory): the sandbox has a `/tmp` of its own, so a script under the tests' temporary folder is not there.

## What was checked by hand

On NixOS with bubblewrap 0.13 and Claude Code 2.1: the release's `joseph mcp` and `claude --version` run inside; a commit, a branch, a stash, a fetch and a rebase work in a worktree with the repository's git folder read-only; a Unix socket in a folder bound read-only can still be connected to, which is why the tasks' socket has a folder of its own. `claude auth status` in a sandbox with no network, an empty home and an invented `.credentials.json` in another folder reports a sign-in when `CLAUDE_SECURESTORAGE_CONFIG_DIR` names that folder and none without it.

A whole start was tried too, on an isolated development server with the sandbox on for every task, the real Claude Code and an invented sign-in in the folder: the task started in the sandbox, its hooks reported to the server, Claude Code listed Joseph's tools as connected through the tasks' socket, and the turn failed at the sign-in, as it should with an invented one. A renewal of a real sign-in inside a sandbox has not been tried.

With bubblewrap 0.13.1 and invented folders: a mount whose destination is a symbolic link is refused ("Can't mount on symlink destination"), and one whose destination has a link for a parent fails at making the parents, with an absolute target, a relative one and one under the old root alike. In each case nothing was made in the folder the link named.

A development server's own `bin/joseph` runs `mix` in the checkout, which is not in a sandboxed task's view, so such a server needs `JOSEPH_CLI` set to a built release's command (`nix build .#joseph`, then `result/bin/joseph`) before a sandboxed task's hooks and tools work.
