# The sandbox for tasks

Build notes for `Joseph.Sandbox`: how a task's agent is started in a view of the machine made for that task alone, and the repository such a task works in. This file describes what is built; the moduledoc of `Joseph.Sandbox` lists the settings.

## What decides

Two things have to be true before a task runs in the sandbox, and neither is on by default.

- The server has bubblewrap's path (`config :joseph, Joseph.Sandbox, command:`, from `JOSEPH_TASK_SANDBOX`, which `services.joseph.sandbox.enable` sets). `Joseph.Sandbox.command/0` reads it.
- The policy's `sandbox` section says so for the task. `Joseph.Policy.sandboxed?/3` takes the workspace's type and, for a `repo` workspace, the repository's name, and answers `:off` or `:on` with the setting that decided, such as `sandbox.repos.app=on`: a repository's entry comes before the workspace type's, which comes before `default`.

`Joseph.Tasks` settles it when the task is made, before its workspace is (`Joseph.Sandbox.wanted/2` for what the policy says, `Joseph.Sandbox.able/4` for whether this server and this harness can).
The session is created with `sandbox` true and the setting that decided in `sandbox_rule`, and a sandboxed task on a repository is given a repository of its own in place of a worktree ([below](#a-tasks-own-repository)).
A task that must be sandboxed and cannot be is refused by `start_task` itself, with `{:error, {:sandbox, reason}}`, and nothing is made or changed for it: no session, no workspace, and no fetch or move of the listed checkout.
`Joseph.Sandbox.decide/1` gives the same answer for a session that was made some other way (`sandbox_mode/1` in `Joseph.Sessions.Server`, before the workspace is prepared and the first start), and records the rule for a task that runs outside on a server that has a sandbox set up.
The column is never set back.
A resume, a restart of the server and a hand-over all read that column and not the policy, so an agent is always resumed the way it was started.
Joseph's own agent (`kind: "coordinator"`) is never sandboxed.

The mark on the task's card and page (`sandbox_mark/1` in `JosephWeb.JosephComponents`) shows the rule and one of three states, in `data-sandbox`: `required` ("Sandbox required") for a session that must be sandboxed and has no `native_session_id` yet, `inside` ("In the sandbox") once it has one, and `outside`.
The server records `native_session_id` only after a start that the sandbox confirmed from inside, so the mark never says "In the sandbox" for a start that failed.
A session with no rule, as on a server with no sandbox, has no mark.

On a server with a sandbox set up, the policy has to be the file itself and whole.
`Joseph.Policy.load_own/0` reads it for every decision that protects something: whether a task is sandboxed, which folders it is given and whether the server pushes for it.
Where `Joseph.Policy.load/0` reads the starter in place of a missing file, `load_own/0` gives an error, and so it does for a file that is empty, has no front matter that opens and closes, or has front matter that sets nothing.
The starter and an empty policy sandbox nothing, so a file that was lost, emptied or cut short would otherwise turn the sandbox off.
It gives an error too for whatever the reader could take in another way than it was meant: a `sandbox` section, or a key in it, with nothing under it, a top-level key the server does not know, a key written twice (YAML keeps one of them), a second document in the front matter, and a name under `sandbox.repos`, `sandbox.folders` or `sandbox.no_push` that is no listed repository.
Nothing starts while that lasts (`{:policy_unreadable, problems}`, whose text names each problem), and `push_branch` is refused.
A server with no sandbox set up reads the policy as it always has, and `parse/1` takes such an empty section or key for one that is not there.
A server with a sandbox set up refuses a name or a value that the `sandbox` section does not know.
On one with none, a mistake in that section stops nothing: `load/0` leaves the whole section out and puts what is wrong in `sandbox_problem`.
There too a key written twice in the section, the section written twice and a repository that is not listed are mistakes.
Each task started meanwhile logs a warning with it, and the answer to `start_task` has it as `sandbox_ignored`, so that Joseph tells the user (`Joseph.Sandbox.ignored/1`).
A section with no mistake counts on such a server too, so a task it puts in the sandbox is refused there (`:not_set_up`).

## Failing closed

`Joseph.Harness.launch_context/3` is the one place both adapter calls go through (`launch/1` and the `:exited` branch of `hand_over/2`). For a session with `sandbox: true` it calls `Joseph.Sandbox.check/2`, the adapter's `sandbox_needs/0` and `Joseph.Sandbox.plan/3`, and puts the `%Joseph.Sandbox{}` in the context; any error comes back as `{:error, {:sandbox, why}}` and the adapter is not called. `harness_failed/2` turns that into the `harness_error` event and the failure report with `Joseph.Sandbox.explain/1`, which writes one sentence a person can act on and ends "Nothing was started."

The reasons: `:not_set_up`, `:unusable` (bubblewrap ran a probe and failed, usually because user namespaces are off), `:no_memory_limit` (no scope could be made with the limit), `:old_systemd` (systemd is older than 254 and refused `--expand-environment`), `:claude_settings` (the user's `settings.json` for Claude Code is there and its rules could not be read), `{:claude_mode, mode, switch}` (a switch in that file turns off the permission mode tasks start in), `{:claude_setting, key}` (a setting in that file holds an agent back and cannot go inside, [below](#claude-code-inside)), `{:holds_sign_in, folder, key}` (a folder the task would be given holds a file with a sign-in, [below](#each-task-its-own-sign-in-only)), `:opencode_import` (OpenCode refused the exported sign-in when it was imported), `:opencode_import_timeout` (that import did not end in time), `{:opencode_login_unusable, providers}` (OpenCode could not import a sign-in in the exported file), `{:harness, name}` (the adapter's `capabilities/0` has no `sandbox: true`), `:direct_lane`, `:no_git_jail` (a task on a repository needs the sandbox for git, `config :joseph, :git_jail`), `:shared_worktree` (the workspace is a worktree made before the task was sandboxed), `:no_socket`, `:no_stat` (the program that compares the folders is not on the system's paths), `:folders_changed` (a folder could not be looked at, or changed while it was checked), `{:unrecorded, name}` (a task of an earlier version runs with no record of what it may write to), `{:needs_through, path}`, `:no_claude_login`, `:no_codex_login`, `:no_copilot_token`, `:copilot_token_kind`, `:no_opencode_login`, `{:opencode_login_kind, providers}`, `{:folder, path}` (a folder of the policy's that is missing or may not be given), `{:folder_through, path}`, `:sandboxes_shared`, `{:home, reason}`, `:home_changed` (something the task left in its home is in the way of a mount, [below](#what-the-server-reads-in-a-tasks-folders)), `:not_entered` and `{:policy_unreadable, problems}`. Add a clause to `why/1` for a new one, and keep the words free of paths the user did not set.

An adapter says it can run sandboxed with `sandbox: true` in `capabilities/0`, and may export `sandbox_needs/0` for what it needs of the user's inside: `{:ok, %{read: paths, write: paths, links: [{target, at}], files: [{name, text, at}]}}`, or an error that stops the start (each adapter gives the user's instructions for it and what it signs in with, and refuses with nothing to sign in with). `Joseph.Harness.ClaudeCode`, `Joseph.Harness.Codex`, `Joseph.Harness.Copilot` and `Joseph.Harness.OpenCode` all do; a harness added later cannot until its adapter says so. An adapter that takes a context with `:sandbox` must start its agent through `Joseph.Harness.Tmux.launcher/4` with that context as the note, which is what puts the agent inside.

## The view

`Joseph.Sandbox.plan/3` makes the task's folders and has `Joseph.Sandbox.Mounts.list/1` build the one list of every mount, from which `args/2` writes bubblewrap's options. The list is an allow-list: nothing is mounted whole and then hidden.

| Inside | From | Access |
| --- | --- | --- |
| The server user's home path | `<sandboxes>/<session id>/home` | write |
| `/tmp` | `<sandboxes>/<session id>/tmp` | write |
| The task's working directory | the same path | write |
| The task's own repository, when it works on one | the same path, which is the working directory | write |
| The task's files area | the same path | write |
| The attachments' root | `<sandboxes>/<session id>/attachments` | read |
| The session's runtime folder | the same path | read |
| The folder of the tasks' socket | the same path | read |
| `.gitconfig` in the home, with a few of the user's git settings | `<sandboxes>/<session id>/gitconfig`, which the server writes | read |
| The user's `ignore` and `attributes` in `.config/git` | the same paths | read |
| The folders the policy gives the workspace (`sandbox.folders`) | the path the policy names, with the real folder behind it | read, or write where the policy says so |
| What the adapter needs (`sandbox_needs/0`) | the same paths | as the adapter says |
| The links the adapter asks for (`:links`) | made by bubblewrap in the view | |
| The folder of the Nix daemon's socket, when Nix does not trust the server's user | the same path | read |
| `/nix/store`, `/bin`, `/usr`, `/lib`, `/lib64` | the same paths | read |
| A fixed list of names in `/etc` | the same paths | read |
| `/proc`, `/dev`, `/run` | new, empty but for `/run/current-system` | |

`<sandboxes>` is `Joseph.Paths.get(:sandboxes)`. The namespaces are new for users, processes, IPC, the host name and cgroups; the network is the machine's own in this phase. The agent keeps the server user's number, so files it writes belong to that user.

Binds are sorted by depth, with a writable one after a read-only one at the same path, so a deeper mount is never hidden by a shallower one. Folders are bound, never single files that a program replaces by renaming, except where the task cannot write the file: the few in `/etc`, and those the server writes for the task.

The root that everything is mounted in is made read-only last (`--remount-ro /`).
It is an empty folder of bubblewrap's own, and a task could otherwise add to it what is not mounted, such as `/etc/claude-code/managed-settings.json`, which Claude Code obeys above every other settings file.
The folders mounted in it keep what they were mounted with, so the home, `/tmp` and the task's other folders stay writable.

An adapter can have the server write files for the task to read (`:files` in `sandbox_needs/0`), for a program that takes its settings from the home.
`plan/3` writes each one in `<sandboxes>/<session id>`, beside the home and out of the task's reach, and mounts it read-only at its place in the home.
A task that owns the folder around such a file could still rename that folder and make another with a file of its own in it, so the folder is mounted onto itself: a mount point can be neither renamed nor removed, and what else is in the folder stays the task's to write.
`plan/3` makes that folder in the home, looks at it without following a link (`:home_changed` when it is anything but a folder) and adds it to the folders [the launch](#the-launch) compares inside.

A task on a repository has a repository of its own for a workspace ([below](#a-tasks-own-repository)), so nothing of git's is mounted but that one folder.
The listed checkout, its git folder, its settings and hooks, and the other tasks' worktrees are not in the view.
`plan/3` refuses a `repo` workspace that is a worktree (`:shared_worktree`), since a worktree is nothing without the listed checkout's git folder.
The settings the server's own environment gives git (`GIT_CONFIG_COUNT` and its numbered pairs) are passed on only where the name is on the list below, so a header or a helper an operator set for the server's git does not reach a task.

A link (`:links`, each `{target, at}`) is for a program that looks for a file in its own folder and has no setting for another place, as Codex does for its sign-in. Bubblewrap makes it (`--symlink`) while it builds the view, so the server writes nothing into a folder the task can write to. A link that is there already and names the same target is left, and anything else at its place stops the launch.

The user's own git settings files are not in the view, because a settings file can hold a token: in an address, a header, a helper's command or a file it includes. `git_settings/1` reads the user's two files (`.config/git/config`, then `.gitconfig`) with `Joseph.Workspaces.Git.file_settings/1`, keeps the settings on a short list (`@git_settings`: the name and address for commits, and plain choices such as `pull.rebase`), and writes them to a file beside the task's home at every start. That file is mounted read-only at `.gitconfig`, so the task cannot change it, and a value with a control character or of more than 1024 bytes is left out. With none of those settings there is no file, and the task may keep a `.gitconfig` of its own. `ignore` and `attributes` are bound as they are, each only where it is a plain file, and never the folder: git keeps stored credentials in `.config/git` too. To give tasks another setting, add its name to the list; one that names a program, an address or a file does not belong there.

The policy's folders (`Joseph.Policy.sandbox_folders/2`: those under `all`, then those under the repository's name) are checked by `granted/5` at every start, each by where it really is, with the links in its path followed (`grantable?/2`). The start stops with `{:folder, path}` for a folder that is missing, or that is or holds the user's home or one of the server's own folders: the runtime folder, the files, the attachments, the configuration, the vault, the sandboxes, the workspaces, the scratch folders, the database's folder, and the sign-in folders of Claude Code and Codex, and the files with the token or sign-in for each harness (`kept/1`). It stops too for a folder inside the runtime folder, the files, the attachments, the configuration, the vault, the sandboxes or a sign-in's folder. A folder inside the user's home, the workspaces, the scratch folders or the database's folder is the policy's to give: a project's checkout is usually in one of them, and on many machines the database is in the folder that holds everything else.

`granted/5` gives each folder as the real folder that was checked (`Joseph.Workspaces.Git.Dirs.real/1`) and the path the policy names, and `Joseph.Sandbox.Mounts` mounts the first at the second (`:read_at`, `:write_at`), so a link changed after the check changes nothing.
Bubblewrap opens the folders by their paths a moment later, so the check has to hold until then.
`pins/3` takes each folder's device and inode while the check is made, for the folders of the policy and for those the task writes to, and [the launch](#the-launch) compares them with what is mounted.
What the adapter needs (`sandbox_needs/0`) is judged in the same way: a path of its that leads through a folder tasks can write to stops the start (`steady/2`, `{:needs_through, path}`).
The start stops with `{:folder_through, path}` for a folder that is reached through one tasks can write to: a folder the policy gives to write to, in any section, the workspace of a task that is not on the direct lane, the files areas, the sandboxes, what the adapter mounts to write, or a folder an earlier launch was given.
The last are kept by `Joseph.Sandbox.Grants`, because a task that is running keeps its mounts when the policy changes. Each launch adds the real folders it may write to to the file `written` in the session's folder under the sandboxes, which no task sees. They count until the session is archived and its terminal has gone. A file there that cannot be read stops the start. `Grants.locked/1` lets one launch at a time read the policy, judge its folders and record them.
Every launch leaves a record, an empty one too.
A session with a folder there, a terminal and no record was therefore started by a version that kept none, and no other sandboxed task starts until it has ended.
What the adapter mounts to write is mounted by its path, so `plan/3` stops with `{:needs_through, path}` when that path is reached through one of these folders.
A read-only folder inside a folder the policy gives to write to is refused for the same reason.
`plan/3` stops with `:sandboxes_shared` when a folder the task would write to is inside the folder of the sandboxes' homes, or holds it.

The Nix daemon's socket goes in only when `nix_socket/0` finds that the daemon does not trust the server's user.
It asks the daemon behind that socket by name, with `nix store info --json --store unix:///nix/var/nix/daemon-socket/socket`, so the server's own settings for Nix cannot send the question to another store.
The socket goes in only when Nix exits with 0 and the answer has `trusted` false and a `url` of `daemon` or that socket.
Any other answer, an error or no answer within the time limit leaves the socket out.
A user Nix trusts can have the daemon build with any setting, which amounts to running anything on the machine as the daemon, so for such a user the socket stays out.
With the socket in, the task's `NIX_REMOTE` is `daemon` and a Nix shell builds and fetches as it does outside.
The daemon's builds do not run in the task's sandbox.
They run in Nix's own.

The home is made once and kept, so what a task changes in its home is there after a resume.
`Joseph.Sandbox.remove/1` deletes the home, `/tmp`, the attachments view and the server's files for the task when the task's files are removed.
`files_removed/2` in `Joseph.Sessions.Cleanup` marks a task's files gone only when that succeeded, and each sweep tries again until it does.
A task whose workspace is already removed, or that had none, is cleaned up only when the folder of its sandbox is gone too.

### Each task its own sign-in only

The files with a sign-in for sandboxed tasks (`claude_token_file`, `copilot_token_file` and `opencode_auth_file`) are read by the server and never mounted.
One of them could still be in a folder that a task is given, by a slip in the settings: the shared folder of Codex's sign-in with Copilot's token beside `auth.json`, say.
`plan/3` therefore compares where each file really is, with links followed, with the source of every mount on the list the options are made from, the system's folders and the names in `/etc` included, and refuses the start with `{:holds_sign_in, folder, key}` when it is inside.
The shared folders of Claude Code's and Codex's sign-ins (`:claude_login_dir` and `:codex_login_dir`) are checked in the same way, except the one that the task's own harness asks to write to.
For a folder the task can write to, every link on the way to the file counts as well (`Joseph.Workspaces.Git.Dirs.passed/1`): a task could change such a link and have the server read another file as the token.
A link in a folder the task can only read gives nothing away and is let through.
The check goes by path, so a second name of the same file (a hard link) in a folder the task is given is not found.

## Attachments

The server keeps each attachment in a folder of its own under one root, for every task.
A sandboxed task gets a view of that root with its own attachments only: `Joseph.Sandbox.attach/2` hard-links each plain file, or copies it when linking fails, into `<sandboxes>/<session id>/attachments/<attachment folder>`, and that folder is mounted read-only at the root's path.
The paths the server names in a message are therefore the same inside.

`plan/3` calls it at a start or a resume for the message the agent is launched with, before any agent runs.
For a running agent, `publish_attachments/1` in `Joseph.Sessions.Server` calls it once the message is `sent` or `delivered`, so a message that is held, or cancelled while it waits, gives its files to nobody.
It is called again after a restart of the server, for one that stopped between the delivery and the files.
A message that may not have arrived (`unconfirmed`) gives its files when the agent's own hook confirms it.
A file that has gone since is passed over, as there is nothing to give; any other failure to put the files there fails the task with a plain sentence, and the server's log has the reason.
Before a start or a resume, `reconcile_attachments/1` in `Joseph.Sessions.Server` removes from the view every folder but those of the messages the agent has had (`Joseph.Attachments.folders_for/2`), so a message cancelled after a launch that timed out leaves nothing there.

## The launch

`Joseph.Harness.Tmux.launcher/4` writes a different launcher for a sandboxed context. It exports nothing. The mount options and every variable the agent is to have, its tokens among them, go into `sandbox.args` in the session's runtime folder (mode 0600, each option ended by a zero byte). The launcher opens that file as descriptor 9, removes it, checks it is gone, and runs bubblewrap with `--clearenv`, a `--setenv` for each allowed name the tmux server's environment has, and `--args 9`. The agent's command goes the same way in a second file, `sandbox.agent`, as descriptor 6. So the token is on no command line and in no file once the agent runs, and the agent's environment holds only what was named: `Joseph.Sandbox.pass/0`, the sandbox's own (`HOME` and git's settings) and the session's. A name that is not a shell identifier, or a zero byte in any option, raises, and whatever stops `launcher/4` on the way, it removes a `sandbox.args` and `sandbox.agent` it had written. `remove_launcher/1` discards those a start left behind.

Bubblewrap does not run the agent's command itself.
`launcher/4` also writes an empty private file, `sandbox.inside`, in the runtime folder, and the launcher opens it as descriptor 8.
Bubblewrap runs `/bin/sh`, which first compares the device and inode of each of the task's folders with its pin, using the `stat` that `plan/3` found on the system's paths, and ends when one is another folder.
The mounts can no longer change by then, so the folders that pass are the ones the agent has.
It then reads the agent's command from descriptor 6 and closes it, so neither the launcher, `systemd-run`, bubblewrap nor this shell has a word of the command in its own arguments.
With `:prepare` in the launch context, lines of shell, it runs those before the agent ([OpenCode](#opencode-inside) imports its sign-in there).
When they fail the shell ends with status 71, no agent runs, and `start/4` returns `{:error, {:sandbox, :not_prepared}}`; `:prepare_wait` is how much longer such a start may take, and it is kept in the launch's claim for a server that comes back in the middle.
The shell writes `preparing` to descriptor 8 before those lines and `prepared` after them, and the watcher's word is `inside`.
A start whose time runs out while the last word is `preparing` returns `{:error, {:sandbox, :prepare_timeout}}`, so a preparation that hangs is not reported as a sandbox that could not be made.
The shell then checks that the agent's command is in the sandbox, leaves a process beside itself to watch it, closes descriptor 8 and becomes the agent.
The watcher looks at the shell's command line in `/proc` every 20 ms and writes to descriptor 8 once it has changed, which happens only when the `exec` has worked. A shell that reads a byte at a time can get just the beginning of the line when the process ends or changes meanwhile, so a changed line counts once it can be read a second time. An `exec` can fail although the command is there, for one when the interpreter a script names is missing; the shell then ends, the watcher with it, and nothing is written. The watcher ends once it has written.
`Joseph.Harness.Tmux.start/4` takes a sandboxed agent to have started only once the last word in that file is `inside`, or once bubblewrap has said that what it ran ended with status 0.
Bubblewrap writes that to `sandbox.status` in the runtime folder (`--json-status-fd 7`).
An agent can be over before the watcher looks, and a shell that did not become the agent never ends with 0.
A start that does not get there is ended, its `launch.sh`, `sandbox.args` and `sandbox.agent` are discarded, and it returns `{:error, {:sandbox, :not_entered}}`, which fails the task through `Joseph.Sandbox.explain/1` with the brief not delivered.
Every other start that fails discards those three files too: one that ran out of time, one whose claim was gone and one tmux refused.
A launcher that has taken its claim (`launch-<id>.ran`) may still have to open them, so the files stay until it is known whether that agent runs.

What stays visible is the agent's own command line, to other processes of the machine that can read `/proc`, for as long as the agent runs.
Claude Code, Codex and Copilot take the first message there and in no other way, and Claude Code its added instructions too.
OpenCode's never holds the brief: it takes it from a file ([below](#opencode-inside)).
`Joseph.Harness.Tmux.last_launch/1` uses the same file after a restart of the server: a launcher that ran without `inside` written is `:none` when its terminal has gone and `{:error, :sandbox_not_entered}` while it is still there and has time left.
The time runs from when the launcher was written, and is what a start may take in all, `:prepare_wait` included.
It is counted by the machine's boot clock (`boot_id` and `/proc/uptime`), which the launcher's claim records, so a wall clock set forward or back after a restart takes none of it. The claim also records when the time ends (`until`), as the server that wrote it counted it, so a server started since with other settings gives the launch no more and no less. A claim from another boot, or one without that record, is timed by the claim file's time.
The shell inside keeps to the same end: it is given the boot and the end after the program that reads the folders, and once the time is up, or in another boot, it neither runs what has to be done first nor becomes the agent, and ends with status 72. It reads the clock in whole seconds, rounded up, so it gives up no later than the server. So `inside` written at any time means the agent started in time, and a launch that ran late while no server watched it starts nothing.
After that `last_launch/1` ends the launch as `start/4` would, with the same reason and the same clean-up, and the task fails.
The agent has no way to the file by its name, since the runtime folder is mounted read-only, and descriptor 8 is closed in the shell that becomes the agent.

## The memory limit

With `:memory_max` set (`JOSEPH_SANDBOX_MEMORY_MAX`, from `services.joseph.sandbox.memoryMax`, `25%` in the module), each sandbox runs in a systemd scope of the user's own manager.
`Joseph.Sandbox.scope/0` gives the command: `systemd-run --user --scope --quiet --collect --expand-environment=no` with `--slice=joseph-tasks.slice`, a description, `MemoryMax=`, `MemorySwapMax=0`, `TasksMax=8192` and `OOMPolicy=continue`.
The limit counts everything the task runs at once.
With `OOMPolicy=continue` the kernel stops the largest process in the scope and the others go on; systemd's default would stop the whole scope, the agent with it.
So a build that grew too large ends as "Killed" with status 137, and the agent's instructions (`memory_rule/0` in `Joseph.Harness`) say what that means and what to do: run less at once, and say so in the report if the work still does not fit.

`--expand-environment=no` (systemd 254 or later) has systemd leave the command as it is.
An older `systemd-run` refuses the option and names it, which the probe turns into the reason `:old_systemd`.
By default `systemd-run` turns `$$` into `$` and `${NAME}` into a value in a scope's command, which changes a brief that holds either and breaks the shell that says the agent is inside ([The launch](#the-launch)).

Every scope is in one slice of the user's manager (`Joseph.Sandbox.slice/0`), so the memory of all the sandboxed tasks is counted together there.
The module gives that slice a limit of its own (`services.joseph.sandbox.memoryTotal`, `60%` by default, as `systemd.user.slices.joseph-tasks`), which is the most the sandboxed tasks hold between them.
When the tasks reach the total, the kernel stops the process that holds the most memory among all of them, which can belong to another task than the one that asked for more.
That task's other processes go on, as under its own limit, and the server, the tmux server and everything outside the sandboxes are not candidates.
A server that runs without the module has no total unless the user's `joseph-tasks.slice` is given a `MemoryMax` by hand.
The slice's name is fixed in the code, since the module's unit has to match it.

`TasksMax` is the number of processes and threads one sandbox may have at once (`tasks_max/0`).
8192 is several times what a parallel build or a test run takes, and a small part of what the machine allows the user, so a task that forks without end stops itself and nothing else.
At the limit a new process fails to start ("Resource temporarily unavailable"), and nothing is stopped.

The scope has a description of its own ("Joseph sandboxed task").
systemd would otherwise describe a scope by its command line and write that in the user's journal when the scope starts.
Nothing else writes an agent's command line anywhere: the launcher's own file is removed before the agent runs, and the server's log lines name the session only.

The server is a system service, and neither it nor the tmux server knows the user's runtime folder, so the launcher sets `XDG_RUNTIME_DIR` to `/run/user/<uid>` when it is unset (`scope_setup/0`).
The user's manager has to be running with nobody logged in, which is why the module turns lingering on for the server's user while a limit is set.
`check/2` makes a scope around `true` before every sandboxed start (`probe_scope/0`), and a machine where that fails starts no sandboxed task (`:no_memory_limit`).

Under a limit the launcher (`scoped/3` in `Joseph.Harness.Tmux`) starts the scope around a small shell, and the sandbox is that shell's child.
The child alone opens and removes the options file, so the shell that waits never holds the tokens.
When the sandbox has ended the shell reads two counters in its own cgroup's `memory.events`: `oom_kill`, the processes of the scope that a memory limit stopped, and `oom`, how often the scope's own limit was reached.
When the first is more than nothing it writes both to `memory-limit` in the session's runtime folder (`memory_marker/1`), which the task can read and cannot write.
`agent_exit/1` in `Joseph.Sessions.Server` asks `Joseph.Sandbox.memory_report/1` when an agent has ended by itself.
For a task outside the sandbox the answer is `nil` and no file is looked at, and a runtime folder or a file that cannot be read gives the ordinary reason, `:agent_exited`.
With the numbers there, the task's failure says that the limit stopped that many of its processes, and which limit it was: the task's own when `oom` is more than nothing, with the limit and how to raise it, and otherwise the one on all the sandboxed tasks together, with the advice to run fewer at once or raise `memoryTotal`.
The file is read only as a plain file of at most 32 bytes that holds two numbers.
A process that the kernel stopped because the whole machine was short of memory is counted in `oom_kill` as well, and is reported as the total, which is the nearest of the two.

A program the server itself runs in a task's home (`run_in_home/4`, for [OpenCode's export](#opencode-inside)) is started in a scope of the same kind, so it has the task's limits and is counted in the same slice, and never in the server's own unit.

Nothing limits the processor or the disk.

## The tasks' socket

A process that can open the main MCP socket with no token is taken for the server's own user (`joseph login`, `joseph phone`).
A sandboxed task must not be able to, so it gets another socket: `Joseph.MCP.tasks_socket_path/0`, in a folder of its own beside the main one, which is the only part of the server's runtime folder mounted inside.
`launch_context/3` points the agent's `JOSEPH_MCP_SOCKET` at it.

The tasks' socket exists only on a server that has a sandbox set up, which is when `Joseph.Sandbox.command/0` gives a path.
A server without one listens on its main socket alone and makes no folder for a second.

With a sandbox set up, `Joseph.MCP.Server` starts a second `Joseph.MCP.Listener` at `tasks/mcp.sock` beside the main socket (`Joseph.MCP.TasksSocket.beside/1`).
The folder is what a sandbox has mounted, so `Joseph.MCP.TasksSocket.prepare/1` checks it before the server listens: it must be a real folder and not a symbolic link, it must belong to the server's user, and its mode is set to 0700.
`Joseph.MCP.TasksSocket.ready/1` makes the same check when the application starts, before any session's process does, so that a task started again at boot finds its socket.

If the folder is refused or the socket cannot be opened, the listener logs an error that says why and does not start.
The main socket carries on, `Joseph.MCP.tasks_socket_path/0` is `nil`, and a task that has to run in the sandbox fails with `:no_socket` (`Joseph.Sandbox.plan/3`).
The server has to be started again once the fault is put right.

`admit/2` in `Joseph.MCP.Connection` decides who the tasks' socket serves from the session's row, before anything is recorded in the session's name.
It admits a session with `sandbox: true` that is not Joseph's own, whether the session is open or has ended, so the late hook of a sandboxed agent is still answered.
It refuses a caller with no token, a session that is not sandboxed and Joseph's own session, open or ended.
A caller that is refused leaves no `bridge_reconnected` event and changes nothing in the session.

## Claude Code inside

- It signs in from the folder the server keeps Claude Code's sign-in in (`login_dir/0`, from `JOSEPH_CLAUDE_LOGIN_DIR`). The folder holds `.credentials.json` and nothing else of Claude Code's, and is mounted to write to, because Claude Code renews the sign-in by writing the file again. `CLAUDE_SECURESTORAGE_CONFIG_DIR` names it, and `launch_env/1` sets that for every Claude Code session the server starts, sandboxed or not: a session that kept the sign-in somewhere else would renew its own copy, and the copies would sign each other out. The variable is Claude Code's own and is not in its documentation, so check it when Claude Code is updated (`sandbox_inside_test.exs` runs a stand-in, not Claude Code).
  The folder is given to a sandboxed task only when `Joseph.Harness.ClaudeCode.Login.check/1` passes it, at `sandbox_needs/0` and again in `launch_env/1`.
  It has to be given as an absolute path with no `.` or `..`, be a folder itself and not a link, belong to the user the server runs as and be closed to its group and to others (mode 0700).
  Every folder on the way to it, the ones links lead through included, has to belong to root or that user and be closed to writing by its group and by others, or have the sticky bit with the next name on the way belonging to one of the two (`Joseph.Workspaces.Git.Dirs.passed/1` lists the names). Nobody else can then put another folder in its place between the check and the mount.
  By its real path it may not be the user's home or hold it, may not be Claude Code's own folder (`~/.claude`, or `CLAUDE_CONFIG_DIR`) or be inside it or hold it, and may be neither inside nor around the server's runtime folder, files, attachments, configuration, vault, sandboxes, workspaces or scratch folders.
  It may be inside the database's folder, since on many machines that folder holds everything else, but may not be that folder or hold it.
  `.credentials.json` in it has to be a plain file with one name, owned by the server's user, not writable by its group or by others, of at most 1 MiB, that holds a sign-in.
  A folder or file that fails is the reason `:no_claude_login`, the cause goes to the log in the server's own words with nothing from the file, and the token file is not tried in its place.
- With no such folder it signs in with a token from `claude_token_file`, given as `CLAUDE_CODE_OAUTH_TOKEN`. The file is read at each start (`sandbox_token/0`). Such a token does not reach the connectors of the user's claude.ai account. With neither, the reason is `:no_claude_login` and nothing starts.
- Of the user's `~/.claude` it has, to read: `CLAUDE.md`, `rules`, `skills`, `commands` and `agents`, each where it exists (`sandbox_needs/0`). So the user's own rules for agents hold inside. Plugins, conversations and the rest of the folder are not there either.
- `settings.json` is not there, as for the other harnesses, because it can hold keys, in its `env` and in the commands of its hooks.
  `Joseph.Harness.ClaudeCode.UserSettings.read/0` takes the parts named here from it at each start and resume, and `files/1` makes a `settings.json` of them that is mounted read-only at the same path inside, as `{}` when there are none.
  Claude Code reads that file as the user's settings whatever `--settings` names, so one the task wrote would count: an `allow` rule there comes before a `soft_deny` of the `auto` mode, and its hooks run.
  The folder is held in its place as described under [The view](#the-view), and Claude Code can still write its history, sessions, plugins and backups there.
  The parts are:
  - `permissions.deny` and `permissions.ask`;
  - the switches that hold an agent back, in the table below;
  - the lists that keep MCP servers out: `deniedMcpServers`, `allowedMcpServers` and `disabledMcpjsonServers`;
  - `autoMode.environment`, `autoMode.allow`, `autoMode.soft_deny`, `autoMode.hard_deny` and `autoMode.classifyAllShell`. The lists go together, `allow` too, because a list without `"$defaults"` replaces Claude Code's own: with one left out, the task could have looser rules than the user has outside;
  - `attribution.commit`, `attribution.pr` and `attribution.sessionUrl`, or `attribution` as `false`, and the older `includeCoAuthoredBy`.
- Every other key stays outside, whether the server knows it or not: `env`, `hooks`, `permissions.allow`, `permissions.additionalDirectories`, `permissions.defaultMode`, helper commands such as `apiKeyHelper`, `enabledMcpjsonServers` and the plugin settings among them. The user's own hooks do not run inside.
  A key left out may hold an agent back all the same, one of a later version of Claude Code for instance.
  So at each start the log names the keys left out, except those known not to (`@no_limit` in the module): at most 30, by name only, and a name of an unusual shape is only counted.
  `allowManagedHooksOnly` is one of those not named, because Claude Code obeys it only in an organisation's settings.
- `remote-settings.json` beside it is mounted the same way, as `{}`. With an organisation's sign-in Claude Code keeps the organisation's settings there and obeys them, hooks included, before it has fetched them again, so a task could have written its own. It fetches them at each start and applies them without the file.
- The switches are carried only with the value that restricts:

  | Setting | Carried when | What it does |
  | --- | --- | --- |
  | `disableAutoMode`, at the top or in `permissions` | `"disable"` | No `auto` mode |
  | `useAutoModeDuringPlan` | `false` | No `auto` mode while planning |
  | `enableAllProjectMcpServers` | `false` | A project's MCP servers are not approved all at once |
  | `disableSkillShellExecution` | `true` | Shell commands written in a skill do not run |
  | `permissions.disableBypassPermissionsMode` | `"disable"` | No `bypassPermissions` mode |
  | `permissions.denyInsteadOfPrompting` | `true` | What would be asked is refused |
  | `permissions.blockReadsOutsideWorkingDirectories` | `true` | No reads outside the working directories |
  | `permissions.blockWritesOutsideWorkingDirectories` | `true` | No writes outside the working directories |

  The opposite value (`true` for `useAutoModeDuringPlan`, `false` for the last three) is what a task has anyway and is left out. So are `enableAllProjectMcpServers` as `true`, which would let go, and `disableSkillShellExecution` as `false`. Any other value could be meant as a limit, so it is `:claude_settings`.
- A switch that turns off the mode the server starts tasks in stops the start with `{:claude_mode, mode, switch}` (`UserSettings.modes/2`): `disableAutoMode` with the default `auto`, and `disableBypassPermissionsMode` on a server set to `bypassPermissions`. Claude Code would otherwise start in its default mode and ask before nearly every step.
- A setting that holds an agent back and cannot go inside stops the start with `{:claude_setting, key}`:
  - `disableAllHooks` as `true`, because it turns off the server's own hooks as well, and the server follows the task through them.
  - `sandbox`, Claude Code's own sandbox, unless it is empty or holds nothing but `enabled` as `false` and `autoAllowBashIfSandboxed` as `true`, which are the defaults. It is not carried, and its limits on files and hosts would be missing inside. Limits beside `enabled: false` stop the start too, since a project's settings can turn that sandbox on.
  - `deniedMcpServers` or `allowedMcpServers` when it keeps out the server's own MCP server, `joseph`, by name or by command. A task reports through that server. As in Claude Code, once `allowedMcpServers` has a `serverCommand` entry, a server started by a command has to match one, whatever its name.
- A path rule that begins with one slash (`Read(/notes/**)`) is about the folder of the settings file it is in. The file inside is at `~/.claude/settings.json`, so the rule is passed on as it stands and means the same as outside. When `CLAUDE_CONFIG_DIR` puts the user's file in another folder, the rule is written out from the root with that folder's name. The name is then part of a pattern, so one with a character other than letters, digits and `/ _ . @ + -` is `:claude_settings`.
- Other places Claude Code takes settings from were tried: `~/.claude/settings.local.json` and the `allowedTools` of `.claude.json` had no effect, and `CLAUDE_CONFIG_DIR` is read at the start, where the server sets the environment. The project's own `settings.json` and `settings.local.json`, in the `.claude` folder of the working directory, count, inside as outside, and the task can write them.
- With no `settings.json`, or an empty one, there is nothing to carry. One that cannot be read, is no JSON object or has one of the keys above in the wrong shape is the reason `:claude_settings`, and nothing starts. The log names the key and holds none of the file's text.
- `Joseph.Harness.ClaudeCode.Trust.seed/2` writes the home's `.claude.json` with the workspace trusted and onboarding done, so the agent does not stop at a first-run screen. The user's own file is not touched. The task can write to its home, so the file there is read through `Joseph.VerifiedFile` and only when it is a plain file with one name at that very place; anything else is not read, and a new file is made in `<sandboxes>/<session id>` and renamed into its place.
  A file with one name twice in an object is not read either (`Joseph.StrictJson`): Elixir's decoder takes the first of the two and Claude Code the last, so what the server cleaned would not be what counts.
  A task could give itself MCP servers there that a resumed Claude Code starts without asking, so `seed/2` drops `mcpServers`, `enableAllProjectMcpServers` and `enabledMcpjsonServers`, at the top and for each project. It keeps `disabledMcpjsonServers`, which only refuses.
  The project's own `settings.local.json` can still approve the servers in its `.mcp.json`, and the task can write both, as it can outside the sandbox. A server approved like that runs inside the sandbox with the task's own access.
- `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`: the repository memory the server gives is the one memory.
- The transcript is in the task's home, so `Joseph.Harness.ClaudeCode.Transcript.projects_dir/1` looks there, and a hook's own `transcript_path` is ignored for a sandboxed session. The file is opened as [below](#what-the-server-reads-in-a-tasks-folders).
- There is no status line, so no usage figures come from a sandboxed task.
- The agent's instructions gain `sandbox_rules/1` and, for a repository, `sandbox_finish/1` (`Joseph.Harness`): what is inside and what is missing in plain words, to carry on with the rest and list what was missed, and to commit and call `push_branch`, or for a repository under `sandbox.no_push` to commit and leave the work on the machine.

### The shared sign-in

The sign-in's folder is the one thing of the user's that a sandboxed Claude Code task can write, and every such task has the same one. What follows from that is accepted, and an operator should know it:

- A task can read the sign-in. The network is the machine's own in this phase, so a task that was led astray by text it read could use the sign-in as the account, or send it elsewhere. The file also holds the sign-ins of connectors added from Claude Code.
- A task can change or remove the file. Every Claude Code session on the server, Joseph's own included, then signs in again or stops at the sign-in screen until the user runs `/login` once. Claude Code does the same by itself when the provider refuses a sign-in: it empties the two tokens in the file and keeps the rest. That was seen with Claude Code 2.1.357 and an invented sign-in.
- A sign-in that was copied stays good until the user signs out of that session on claude.ai, so a new `/login` on the machine does not by itself end a copy's use.
- The check of the sign-in before a start (`Joseph.Harness.ClaudeCode.Login.check/1`, and `check_codex/1` for Codex) only says what the file held when the server read it. The folder is mounted to write to, so the agent reads whatever is there when it starts, and a task that runs beside it can change the file in the meantime. The check catches a missing or broken sign-in and a slip in the settings before a task starts. It cannot hold the file still, and nothing later relies on it. Giving each task a copy to read would close that gap, but the copies would sign each other out at the first renewal.

The token file is the other choice ([setup.md](../setup.md#claude-codes-sign-in)): a task then has a token that lasts a year and no part in the user's own sign-in, and no claude.ai connectors. The server reads `.credentials.json` in the shared folder for the usage figures (`Joseph.Usage.ClaudeApi`) only as a plain file there, never through a link.

## Codex inside

- It signs in from a folder of its own that sandboxed Codex agents share (`Joseph.Harness.Codex.login_dir/0`, from `JOSEPH_CODEX_LOGIN_DIR`), which holds `auth.json` and nothing else of the user's.
- The folder is mounted to write to, because Codex renews the sign-in by writing the file again and takes its lock beside it.
- Codex has no setting for where the sign-in is apart from its whole folder, so `sandbox_needs/0` asks for a link from `.codex/auth.json` in the task's home to the file in that folder.
- Codex 0.177 reads through the link and renews through it too, and `cli_auth_credentials_store` is set to `file`, since there is no keyring inside.
- The folder has to pass the checks Claude Code's does (`Joseph.Harness.ClaudeCode.Login.check_codex/1`). It may not be Codex's own folder or the folder of Claude Code's sign-in, nor inside or around one, and `auth.json` in it has to be a plain file that holds a sign-in. Otherwise the reason is `:no_codex_login`, the cause goes to the log, and nothing starts.
- What counts as a sign-in is what Codex 0.177.0 can start with. Codex first reads every member it knows into a type of its own (`@codex_fields`), so the check refuses a file in which any of them has the wrong shape, whichever kind is used: `tokens` (a sign-in with ChatGPT) with an ID token whose claims have Codex's types and are decoded as Codex decodes them (base64url without padding, no name twice), an access token, a refresh token and, when it is there, an `oauth_provenance` with its issuer and client ID; `OPENAI_API_KEY`; a personal access token; `last_refresh`, as a time with its offset in the form Codex writes (chrono takes a few more spellings, such as a leap second, which the check refuses); an agent identity, as a token or as a record with its ID, private key and account; or one of the two for Bedrock, an API key with its region or an access key ID with its secret. It also refuses an object with the same name twice. Then it picks the kind Codex signs in with: the one `auth_mode` names (`@codex_modes`), or without it the first that is there in Codex's own order (`@codex_order`: personal access token, Bedrock API key, Bedrock access keys, API key, and the ChatGPT tokens when none of those is there), even when it is empty. That kind has to have something in it, and Codex has to be able to use it. ChatGPT's tokens need a `last_refresh`, because Codex gives them out only with one. An agent identity kept as a JWT has exactly three parts, a header for RS256 with a key ID, Codex's issuer and audience, claims of Codex's types, an expiry no more than a minute past, and a private key Codex can read. Codex checks its signature with keys it fetches from ChatGPT, which the server does not. A private key, in a JWT or a record, is an Ed25519 key in PKCS#8 in padded base64, alone or with its own public key. A record's `plan_type` is checked only as text, though Codex reads it into a list of plans that changes between versions. A kind Codex does not sign in with may be empty, as Codex reads it and leaves it. Nothing asks the provider whether the sign-in is still good, and the log says only that it is not one. Check the list when Codex is updated.
- The sign-in is a second one, made once with `CODEX_HOME=<the folder> codex login`, and agents outside the sandbox keep the user's own in `~/.codex`.
- Two sign-ins to one account each renew themselves, unlike two copies of one, so neither signs the other out.
- Of the user's `~/.codex` it has, to read: `AGENTS.md`, `prompts` and each of the user's skills, each where it exists.
- The user's settings (`config.toml`) are not there, because a settings file can hold keys and name MCP servers. The task's model and effort are the ones the server passes at the start, and a task with neither gets Codex's own defaults.
- The user's own sign-in, conversations and history are not there, and `skills/.system`, which Codex writes itself, is left to the task's own folder.
- Codex's own sandbox still runs inside, with the same arguments as outside.
- The rollouts are in the task's home, so `Joseph.Harness.Codex.Transcript.sessions_dir/1` looks there, and the file is opened as [below](#what-the-server-reads-in-a-tasks-folders).

What is said under [The shared sign-in](#the-shared-sign-in) holds for Codex's folder as well: every sandboxed Codex task can read the sign-in, use it over the network, and change or remove it.
Removing it signs the sandboxed Codex tasks out, and nothing outside the sandbox.
A task can also put another sign-in in its place, which the sandboxed Codex tasks after it would then use; that is accepted, because Codex has to be able to write the file to renew it.

## Copilot inside

- It signs in with a token from a file (`:copilot_token_file`, from `JOSEPH_SANDBOX_COPILOT_TOKEN_FILE`), read at each start by `Joseph.Sandbox.token/1` and given as `COPILOT_GITHUB_TOKEN`, the first name Copilot looks for.
- The token is meant to be a fine-grained personal access token whose only permission is Copilot Requests ([setup.md](../setup.md#copilots-token)).
- The server cannot ask what a token may do without using it, so it goes by the kind: only a token that begins `github_pat_` is taken, and any other (the one `gh auth token` prints, a classic personal access token) is refused with `:copilot_token_kind`, since those open the user's repositories as well. Which permissions a fine-grained token has is still the operator's to get right.
- With no file, or a file that is not one line of printable characters, the reason is `:no_copilot_token` and nothing starts.
- The task's Copilot folder is `.copilot` in its own home, whatever `:home` says, and no `COPILOT_HOME` is set.
- Of the user's `~/.copilot` it has, to read: `copilot-instructions.md`, `instructions`, `agents`, `skills` and `hooks`, each where it exists. A hook runs inside the sandbox, like everything else the agent starts.
- `settings.json`, `config.json`, which holds the signed-in accounts and the trusted folders, `mcp-config.json`, the conversations and everything of the GitHub CLI's stay outside. The model is the one the server passes at the start.
- The server writes nothing for the folder's trust, because the file Copilot keeps it in would be one the task can write.
- With `allow-tools` or `allow-all` the agent gets `COPILOT_ALLOW_ALL=true`, which has Copilot trust its working directory without asking.
- With `allow-tools` it gets `--allow-all-paths` in place of the `--add-dir` list: the sandbox is what limits the files there, and a question about a path in the task's own home would only stop the work.
- With `ask` Copilot asks about the folder at the terminal the first time and remembers the answer in the task's home.
- The git hooks against a force push are left out, since the task has nothing to push with; the `--deny-tool` rules and the `preToolUse` hook stay.
- `Joseph.Harness.Copilot.Transcript.path/1` looks in the task's home, and the file is opened as [below](#what-the-server-reads-in-a-tasks-folders).

## OpenCode inside

- OpenCode keeps its sign-ins in the database that holds its conversations (`opencode.db` in its data folder), so the user's database is never mounted and a sandboxed task has one of its own.
- The sign-in comes from a file the user makes once with `opencode auth export` (`:opencode_auth_file`, from `JOSEPH_SANDBOX_OPENCODE_AUTH_FILE`).
- `sandbox_needs/0` refuses with `:no_opencode_login` unless the file is a plain one of at most 64,000 bytes that holds a JSON list. An empty list is the operator's word that OpenCode needs no sign-in, as with models the user hosts, and OpenCode imports it as nothing.
- Each entry of the list has to be a sign-in that stays good in a copy (`lasting?/1`): an API key (`value.type` is `key`), or GitHub Copilot's (`integrationID` is `github-copilot`, `value.type` is `oauth` and `expires` is 0). Anything else refuses the whole file with `{:opencode_login_kind, providers}`, and the message names the providers at fault.
- The other account sign-ins (ChatGPT, OpenCode Console, GitLab, xAI, DigitalOcean, Poe, Snowflake) are renewed with a refresh token that the provider replaces at each renewal. A task that renewed its copy would leave the user's own OpenCode, and every other task, with a token that no longer works.
- GitHub Copilot's is different, by the code of OpenCode 2.3.0 and 2.4.1: a device sign-in with the scope `read:user`, kept as one token in both the `refresh` and `access` fields with `expires` 0, sent as it is with each request and never renewed, as the method has no renewal. So a copy stays good, and a task can do no more with it than use Copilot and read the account's profile. Check this when OpenCode is updated.
- A sign-in that names one outside the sandbox (Claude Code's login, an AWS profile, the Azure CLI) holds no secret and would find nothing inside, so it is refused with the rest.
- The server reads the file at each start and passes its text to the launch as `JOSEPH_OPENCODE_SIGN_IN`, through the options file like every other variable.
- Inside the sandbox a small shell pipes it to `opencode auth import --standalone`, unsets the variable and runs the agent, so the agent's own environment does not hold it.
- That runs as the `:prepare` of [the launch](#the-launch), so a refused import is a start that failed, with the reason `:opencode_import`, or `:opencode_import_timeout` when it did not end in time: no agent has run, no native session is recorded, and a retry is a first start again. The import may take 30 seconds more than another start.
- OpenCode passes over a sign-in whose `id` it has already, whatever the key, so that shell first removes every sign-in an earlier start left (`auth export` for the IDs, then `api --standalone DELETE /api/credential/<id>` for each). A resumed task then has what the file holds now. If the list cannot be read, a removal fails or the import still skips one, the launch ends as for a refused import.
- `OPENCODE_CONFIG_CONTENT`, which loads the server's plugin, is unset for those commands and there for the agent.
- An entry OpenCode could not import is refused before anything starts, with `{:opencode_login_unusable, providers}`. Each needs an `id` of its own of letters, digits, `_` and `-`, a `label`, `active` as true or false, and its key, or for GitHub Copilot `methodID`, `refresh` and `access`.
- The imported keys stay in the task's home until the archive clean-up removes the home, also when the start failed or the task has ended. Removing them at the end would not take them off the disk: OpenCode 2.4.1 leaves a deleted key's text in its database file, and that file has to stay, since it holds the conversation a resume goes on with. The same goes for a key that a resume replaced. Only that task's own sandbox has the home.
- The first message of a launch is in `.joseph-first-message` in the task's home, and not in the session's runtime folder as it is outside. The server's plugin removes that file when OpenCode has the message, and the runtime folder is read-only inside. The server writes a new file in `<sandboxes>/<session id>`, which the task cannot reach, and renames it into the home (`:temp_in` of `Joseph.PrivateFile.write/3`). A rename replaces a link and follows none, so nothing the task puts in its home can send the text elsewhere, and a folder in the file's place is `:home_changed`. `send/3` holds a later message while the file is there. The server removes the file itself when the launch fails, also one that fails after a restart of the server, and when the agent has been stopped. A stop that tmux does not carry out leaves the session open, and the agent may still be starting with the message taken to be delivered, so the file stays for the plugin until a stop works.
- The server's plugin is in the runtime folder and loads from there. It filters the text of the user's personal files out of each request inside too, for a folder of the policy's that holds one.
- Of the user's `~/.config/opencode` it has, to read: `AGENTS.md`, `agents`, `commands` and `skills`, each where it exists. The user's plugins are not there.
- The user's settings (`opencode.json`, `opencode.jsonc`) are not there either, because they can hold keys and name MCP servers and plugins. The model is the one the server passes at the start, so a provider that only those settings define is not available inside.
- The git hooks against a force push are left out, as for Copilot, and the plugin's own refusal stays.
- The server reads a session's conversation by running `opencode session export`, and for a sandboxed session that program would load settings and plugins the task wrote.
- So `Joseph.Harness.OpenCode.Transcript` runs it through `Joseph.Sandbox.run_in_home/4`: in a sandbox that has the task's home and `/tmp` and the system's programs, with no network, none of the workspace, the files or the runtime folder, and only the names of `pass/0` from the server's environment.
- OpenCode makes a database where it finds none, and a log and settings folders beside it. The export therefore runs only when the task's `opencode.db` is there, and its data, state, cache and settings folders are in the sandbox's own `/run`, which goes when it ends. `OPENCODE_DB` names the database in the home itself and no copy, so what a running agent has written to SQLite's write-ahead log is read too.
- `run_in_home/4` makes no folders, so a conversation read after the clean-up is `{:error, :missing}` and leaves nothing behind.
- Its view goes through the same check for sign-ins as a task's (`sign_ins_apart/2`), so a sign-in put where it reaches after the task was planned gives `{:error, {:holds_sign_in, path, key}}`, and nothing runs.
- The server takes only what the program prints, with the same limits on time and size as outside.
- Under a memory limit that run is in a scope like a task's own ([The memory limit](#the-memory-limit)), so what a task added to its OpenCode cannot take more memory or processes there than the task itself may.

Any later code that runs a harness's own program over what a sandboxed task left behind must go the same way and never run it outside.

## What the server reads in a task's folders

A sandboxed task can write its workspace, which for a repository is the whole of its own repository with its git folder and settings, its home, its `/tmp`, its files area and, for Claude Code and Codex, the folder of its harness's sign-in.
It cannot write `<sandboxes>/<session id>` itself, its view of the attachments or the session's runtime folder, and it has nothing of the listed checkout.
Where the server reads or writes in one of the folders the task can write, it takes nothing on trust from the path.
A task can put anything in the place of a file between the server's look and its read, so the server opens each such file once through `Joseph.VerifiedFile` and checks and reads the open file, never the path again.
A link, a FIFO, a device or a file with a second name is refused, and an open that waits is given up after `:open_timeout`.

- The files area and artefacts are read through `Joseph.Files.open/2` and `Joseph.VerifiedFile` ([files.md](files.md)).
- The home's `.claude.json` is read and written as described under [Claude Code inside](#claude-code-inside).
- JSON that a task can write and its harness reads later is decoded with `Joseph.StrictJson`, which refuses a name that is twice in one object: `.claude.json` and the sign-ins of Claude Code and Codex.
- A sign-in's file is read by `Joseph.Harness.ClaudeCode.Login.read/2`: Claude Code's and Codex's for the sandboxed start, and Claude Code's for `Joseph.Usage.ClaudeApi`, which takes the file's size, owner, mode and time from the open file.
- A sandboxed session's transcript is opened by `Joseph.Harness.TranscriptFile`, for Claude Code, Codex and Copilot alike. `path/1` in each adapter's `Transcript` only says which file to ask for. The file is opened below `Joseph.Sandbox.home/1`, and its lines (`reduce/3`) and its end (`tail/2`) come from that one handle. A transcript of more than 256 MiB is `{:error, :too_large}`, and a line of more than 64 MiB is skipped and counted. The path a hook gives is never read for a sandboxed session. Sessions that are not sandboxed are read by path, as before.
- OpenCode's database is read by a program that itself runs in a sandbox ([OpenCode inside](#opencode-inside)).
- Git runs on the task's repository only inside the sandbox for git, held to that one folder ([below](#a-tasks-own-repository)). Whatever reaches a remote, or `gh`, runs in the listed checkout or away from any repository.
- The mount points that `plan/3` makes in the home are made by bubblewrap, which refuses a destination that is a link and makes nothing outside the home when a folder on the way is one. Such a task does not start.
- `plan/3` looks at those places first (`home_fits/1`): what leads to each must be folders, and what is there must be what an earlier launch left (a folder for a folder, a plain file for a file, the same link for a link). Otherwise the reason is `:home_changed`, and the failure says that the task's home is in the way and to start a new task. Without the check bubblewrap would stop before the agent started and the task would say only that its agent had gone. A launch that fails for another reason before the agent runs, such as a user manager that stopped after the probe, still says only that.
- `Joseph.Sandbox.remove/1` deletes with `File.rm_rf/1`, which removes a link and never what it points to.

## A task's own repository

A worktree shares the listed checkout's git folder: its objects, its branches, its settings and hooks, and the other worktrees.
A sandbox that holds a worktree therefore has to hold that folder too, and git that the server later runs there with its own reach reads what a task wrote.
So a sandboxed task on a repository does not get a worktree.
It gets a repository of its own (`Joseph.Workspaces.Copy`): a full repository, with git storage and settings of its own and nothing borrowed from another, at `<workspaces>/.sandboxed/<repo>/<branch>-<id>`.
`Joseph.Workspaces.create/2` makes one when it is given `sandbox: true`, and marks the row with `copy` (a column of `workspaces`).
Tasks outside the sandbox get a worktree exactly as before, and none of what follows runs for them.

`Copy.root/0` gives the folder that holds the sandboxed tasks' repositories and nothing else.
The first such task makes it the server's (`Copy.claim/0`), and the claim is a row in the server's database: `workspaces.copies_root` in `preferences`, with the path as its value.
Nothing in the folder says so, since a file there could be anybody's.
Only a folder that is missing or empty can be claimed: one that holds anything else, or is a link, stops the start (`{:copies_root, root}`).
Git with the server's reach sees an empty folder in its place once it is claimed (`Copy.claimed?/0`), and before that it is a folder like any other, so nothing changes for a server that never ran a sandboxed task and has something of its own there.
A row whose path is not `<root>/<repo>/<name>`, as after a change of `paths.workspaces`, is neither used, pushed from nor deleted (`Copy.placed?/1`, `{:copy_outside, path}`).

Two rules hold throughout.

Git never has a task's repository and the listed checkout in one view:

- Git runs on a task's repository only through `Joseph.Workspaces.Git.confined/3` (`confined/3` in `Joseph.Workspaces.Git.Call`): a few commands, wholly inside the sandbox for git, which holds that one folder and has no network, no home and none of the user's settings. Nothing is read from the repository before that sandbox is up, so no setting, link or hook in it is acted on with the server's reach. Without a sandbox for git (`config :joseph, :git_jail`) the call is refused, and a sandboxed task on a repository does not start (`:no_git_jail`).
- Git with the server's reach, to fetch, to push and to ask the remote, runs only in the listed checkout (`Joseph.Workspaces.repo_path/1`), which no sandboxed task can write. No worktree is made under `Copy.root/0`, and a task is refused when a listed repository, its git folder, a repository it borrows objects from (`Git.Call.borrowed/1`) or a remote on this machine is inside that folder or holds it (`{:copies_overlap, repo, root}`).
- Commits pass between the two as a file in a folder of the server's own (`Joseph.Workspaces.Git.with_folder/1`), which each side sees in turn.

What the server knows of a remote is what it saw there itself:

- `Git.look/2` fetches into names of the server's own, `refs/joseph/remote/<remote>/` in the listed checkout (`Joseph.Workspaces.Git.Call.seen/1`): the remote's branches under `heads/` and its tags under `tags/`, with those the remote has dropped taken away.
- After a look that worked it leaves a mark under `refs/joseph/observed/`, named after the remote and a hash of its address (`Git.observed?/2`). So a remote with nothing in it differs from one nobody has reached, and a remote that got another address has to be reached again.
- The checkout's own tags and its `refs/remotes/` are never read for a task, as they can name commits that were never published. There is nothing to fall back on: a task whose remote was never reached is refused (`{:never_seen, repo, reason}`). A machine that is offline later starts tasks from the last look.

What each step does:

- `Copy.create/4` makes the repository with `git init`, brings the remote's branches and tags from those names, and checks the task's branch out. It names the remote in it with its address only when that is of a plain form (`Joseph.Workspaces.Git.Hosts.plain/1`): `ssh://` or the short `user@host:path`, with no password, `https://host/path` with nothing else in it, or a folder on this machine written in full. Any other address is left out, `http://` and `git://` among them, since nothing on the way proves which server answers, and the task's repository then has no remote. The branch starts at the checkout's own branch of that name when it has one, or else at the remote's default branch. With a remote whose default branch the server has not seen there is no start that is known to be published, and the task is refused (`{:no_base, repo, branch, reason}`). A branch that is checked out in the listed checkout or in a worktree of it is refused (`{:branch_checked_out, repo, branch}`), since two places would then hold it.
- Every ref the server gives the repository is written down first, name and commit, in the file `<path>.given` beside it, where the task cannot reach. The list only grows.
- `Copy.refresh/2` brings what the listed checkout has since learnt of the remote. The task cannot fetch, having no sign-in, so it asks with the tool `fetch_remote` (`Joseph.Workspaces.Push.fetch/1`): the server looks at the remote again, at most once in `config :joseph, :fetch_gap` milliseconds for a repository (15 seconds by default) and one at a time, and then refreshes the task's repository. A fetch that failed counts for that time too, and its reason is given again. A branch the remote has dropped goes from the task's repository as well. A tag the task made stays, and one of the remote's with the same name is left out.
- `Copy.snapshot/3` takes the task's branch as it stands into the listed checkout and gives the commit's id. The whole branch first goes into an empty repository of the server's own, which takes it only when nothing is missing, so every commit and file the id stands for came from the task's repository and was checked on the way. The id is read once, at the start. Git carries a branch and not an id, so when the branch that arrives is at another commit nothing is taken and the answer is an error. The listed checkout then takes what it lacks from there, under `refs/joseph/taken/<folder>/<commit>` (`Copy.taken/2`). The commit is in the name, so that ref never moves, and the server never deletes it: a later snapshot of the same task gets one of its own. No branch of the checkout moves.
- `Copy.record/4` moves the checkout's branch of the same name on to that commit, given by its id, and makes the branch when there is none. It only moves it forward. When the branch has commits the task's lacks, or is checked out somewhere, it stays where it is and the answer says so.

### Removal

The server deletes a task's repository only when it knows that nothing in it would be lost, and keeps it in every other case, an error among them.
The check guards against accidents, not against a task that hides something in its repository on purpose.
`Copy.look/3` compares the repository with a short list of what may be there, and everything else is a reason to keep it:

- the task's branch is checked out, and `Copy.snapshot/3` has just taken its commit;
- every other ref is in `<path>.given`, with the same name at the same commit;
- `git fsck` finds no object that those refs do not lead to, whatever its kind: a commit from before an amend or a rebase, a stash that was dropped, or a file that was staged and then changed or taken back;
- no file is changed or untracked (`Copy.uncommitted/1`), whatever `.git/info/exclude`, `assume-unchanged` or `skip-worktree` say, and no submodule is filled. A link on the way to a submodule's folder is not followed, and counts as a filled one;
- every file in the git folder, however deep, is one that git or an agent's program makes, and holds what such a file holds (`known?/4`). A file of ids is read line by line (`@lines`), a pack needs its index, and the message in `COMMIT_EDITMSG` has to be a commit's. A file with no known purpose keeps the repository, and so does a link, a merge half done, a second worktree or a hook. These files are read with `Joseph.VerifiedFile`, which follows no link in any part of the name;
- the settings are those the server and git write, by name and value. A setting such as `core.fileMode=false` that could hide a change is a reason to keep it. `core.hooksPath` may have any value, since a project's own setup names a folder there, and what is in that folder is looked at like any other file;
- there is no folder in it that the server cannot open.

Each of these is looked at whatever became of the others, so a branch that could not be taken, as when the task renamed or deleted it, does not leave the other refs and the loose commits off the list.
The answer has two lists.
`lost` has each kind of thing that would go, with the names of all of them, up to 1000 of a kind.
`unread` says what the server could not read, and how many names there were beyond the 1000.

Files that a `.gitignore` names go with the folder, as they do with a worktree, and so does a repository inside a folder that a `.gitignore` names.
They are not looked for.

Every deletion goes through `Copy.delete/2`, which is given the check that has to say yes and asks it twice:

1. No program on this machine has the folder open (`Copy.open?/1`), and the check says yes. A program counts when it has the folder mounted, as everything in the task's sandbox does, works in it or has a file in it open. The server reads that in `/proc`, and keeps the repository where there is none.
2. The folder and its `.given` file are moved to `<root>/.removing/<repo>/<name>`, where nothing else looks for it.
3. The same two questions are asked again, of the folder in its new place, and only then is it deleted. Folders that are read-only are made writable first, and no link is followed.

So what is deleted is what was checked, with nothing left that could write to it in between.
When the second answer is no, the folder goes back.
`Copy.put_back/1` does that too after a server that stopped halfway, the next time anything takes the workspace's lock.
When a deletion fails halfway, what is left goes back as well, and the answer is `{:kept, {:partly_removed, posix}}`. The server can usually no longer read it as a repository, so it stays until the user removes it with the button below. When a repository cannot go back, or the server cannot look whether one waits in `.removing`, the row stays as it is. `release/1`, `would_lose/1`, `discard/3` and `occupy/2` then give the reason, and the sweep for folders that are gone passes it over. The same holds when only the `.given` file waits there: without it the server would take the branches it gave the repository for the task's own work.

`Joseph.Workspaces.release/1` gives it a check made of `Copy.settled/3`, and `Copy.record/4` to move the checkout's branch on. A branch that could not move keeps the repository.
A kept one is tried again at every sweep, like a worktree with unsaved work.
An ordinary finished task, whose work is committed and whose agent has ended, passes all of this and its repository goes by itself, after `git gc` as well.
A task that amends or rebases its commits, or stages a file and changes it before the commit, leaves the old ones behind, so its repository stays until the user removes it.

Whatever marks a workspace removed first asks `presence/1` in `Joseph.Workspaces`, and asks again just before it does so (`mark_gone/1`). This goes for repositories, worktrees and scratch areas.
A workspace is gone only when the folder it was in is there and nothing is at its path. A link that leads nowhere counts as something. For a repository, nothing may wait in `.removing` either.
In any other case, as when the disk is not mounted or the server may not read the folder, the row stays as it is and the caller gets the reason.

The user removes a kept repository with the button **Remove…** on its row in the workspaces overlay ([workspaces.md](workspaces.md#the-workspaces-overlay-and-the-shared-overlay-shell)).
`Workspaces.would_lose/1` gives what `look/3` found, the `taken` ref that holds the branch's last commit, and a digest of the whole folder (`Copy.state/1`), taken before the server looks.
The digest tells a changed file apart where the list reads the same: it covers every path in the folder, git's and ignored ones too, with its size and the times the system keeps, and reads no file.
The server reads those times in whole seconds, so a folder that changed in the last second is waited for.
`Workspaces.discard/3` is given that answer back, and its check for `Copy.delete/2` is that the answer is still the same: `{:changed, loss}` otherwise.
An answer with anything in `unread` does not say all that goes, so it is refused (`{:kept, :unknown}`) unless the caller passes `unknown: true`.
The box passes that only after a step of its own, which comes under the list of what the server does not know.
A damaged repository can be removed that way.
One whose folder is gone already is only marked removed.

A workspace of the other form on the same branch is released first when it holds nothing unsaved, and otherwise the new task is refused (`{:workspace_form, repo, branch, copy?}`).
A task's repository is never given to a task outside the sandbox, nor a worktree to one inside.
The direct lane works in the listed checkout itself, so a sandboxed task cannot use it (`:direct_lane`), and that is settled before the checkout is fetched for or moved.

What it costs, measured on a copy of this repository (about 370 refs, 18 MB of git storage):

| | A worktree | A task's own repository |
| --- | --- | --- |
| Time to make | 0.1 s | 0.9 s |
| Git storage of its own | next to nothing | 21 MB |
| Checked-out files | 20 MB | 20 MB |
| A refresh with nothing new | | 0.1 s |
| A snapshot of a branch with new commits | | 0.8 s |
| The checks before removal | | 0.4 s |

A snapshot of a branch that has not moved, or that a remote already has, takes about 0.1 s.
The storage goes with the folder when the task's files are removed.
The server keeps no copy of the remote besides the listed checkout.

What a task inside notices: `git fetch`, `git pull` and `git push` fail for want of a sign-in, and `fetch_remote` and `push_branch` take their place; it sees the remote's branches and its own, and not the branches of other tasks that are not pushed; its commits reach the listed checkout at a push and when its folder is removed, and not before.
The agent's instructions say so (`sandbox_rules/1` and `sandbox_finish/1` in `Joseph.Harness`).

## The push

A sandboxed task has no key or login for a remote, so the server pushes for it.
`push_branch` and `fetch_remote` are tools only a session with `sandbox: true` and a branch is given (`available?/3` in `Joseph.MCP.Tools`), and `Joseph.Workspaces.Push.run/3` does the push:

- From the first check to the last note the push holds the workspace's lock (`Workspaces.occupy/2`), and reads the row again once it has it. So one push of a workspace runs at a time, and nothing removes the repository or gives it to another task meanwhile.
- The branch is the one the task was given when it was made, which the session keeps (`sessions.branch`). The workspace's row and the task's repository must both still be on it, the workspace must be a task's own repository, and the task names nothing.
- A repository under the policy's `sandbox.no_push` is refused (`Joseph.Policy.push?/2`), and so is every push while the policy cannot be read (`Joseph.Policy.load_own/0`).
- Which remote, its address, its default branch and the repository's name on GitHub are read in the listed checkout, never in the task's repository.
- `Git.push_address/2` works the address out once, with the rewrite rules of the server's settings applied and the host checked. Every later step is given that address and does not work it out again: git then reads no settings file of the system's, and gets those settings without the rules that rewrite addresses and without includes. So a setting changed in the middle of a push cannot split it over two repositories.
- Only an address of a plain form (`Hosts.plain/1`) is pushed to: `ssh://`, the short SSH form, or `https://`. Any other is refused, as it may hold a password or a token, or name a server that nothing proves. A folder on this machine is a plain form too and has a refusal of its own, below.
- `Copy.snapshot/3` takes the branch into the listed checkout and gives the commit's id.
- The remote at that address is then asked for its default branch (`Git.default_branch/3` with `record: false`), which has to be known and to be another branch. It is asked after the snapshot so that the answer is as new as it can be. A default branch that is changed on the remote between that answer and the push is not noticed; only a rule on the remote that protects the branch covers that moment.
- `Joseph.Workspaces.Git.push_or_refused/5` pushes that commit, by its id, to the branch of the same name, through `Joseph.Workspaces.Git.Call`. The id is written `<id>^{commit}`, so a branch or a tag with that name is not taken for it. It takes no option from the caller and is never forced. Tags do not go with it (`--no-follow-tags`), whatever the user's settings say. It runs like a fetch: in the server's own git folder, with none of the repository's settings, hooks or helpers, to an allowed host only, and from an `https://` address it follows no redirect to plain HTTP. A remote with a separate address for pushes (`pushurl`) is refused, so a push goes where a fetch comes from. A branch's name has to be one git takes, with no character that means something in a refspec. A remote that is a path on this machine is refused, because the repository that takes such a push runs its own hooks as the server's user.
- `Copy.record/4` then moves the checkout's branch on, `Copy.seen/4` notes that the remote has the commit, and `Copy.refresh/2` tells the task's repository. The branch is on the remote by then, so when one of these fails the push still counts, and a note to the task says which.
- With `repo_finish` at `pull-request`, `Joseph.Workspaces.open_pull_request_of/4` looks for an open pull request from exactly this branch of the repository pushed to, against the base, and `open_pull_request/6` opens one with `gh pr create` otherwise, away from any repository a task can write, with the task's title and text as the values of `--title=` and `--body=`. The base is the default branch of the repository `gh` opens it in, which for a fork is the parent's. `gh` is always told the host with the repository's name, since a bare name is one on whichever host its own settings say, and an address that comes back counts only when it is a pull request on that host, whatever its port. A GitHub Enterprise server whose web pages have another host name than its git address therefore gets its pull request opened and not recorded (`:unknown_address`), and the task is told so. The address is recorded on the session as `complete_task` records one.

Every refusal is one of the server's own sentences.
A push that fails after the branch went up is not undone, and a pull request that could not be opened comes back as a note beside `pushed: true`.

## Tests

- `test/joseph/sandbox/mounts_test.exs`: the option list, with no bubblewrap needed.
- `test/joseph/sandbox/launcher_test.exs`: the launcher and the options file, one real run, and real runs that fail (no sandbox, a folder that is not the one that was checked, no such command, a command whose interpreter is missing, that one also many times over with a watcher that never waits), which leave `sandbox.inside` empty. A launcher that could not be written leaves neither the token nor the brief. In two more real runs the brief is on no command line but the agent's, and an agent whose preparation fails does not start.
- `test/joseph/sandbox_test.exs`: `decide/1`, `check/2`, `explain/1`, `plan/3`, the policy's folders (through links, beside the server's own, and reached through a folder tasks write or a running task was given), the git settings file and the settings from the server's environment, the Nix socket, attachments, removal, a folder that holds another harness's sign-in (by a link or not), and the files the server writes for a task.
- `test/joseph/sandbox_start_test.exs`: a task's start through `Joseph.Tasks` with the fake harness (`Joseph.Harness.Fake.sandbox/1` gives it the capability, and it sends `{:harness, :sandboxed, id, sandbox}` to the observer), a task that cannot be sandboxed, and a policy that is missing, empty, cut short or not understood, on a server with a sandbox and on one without.
- `test/joseph/sandbox_attachments_test.exs`: when a message's files reach the task's view (delivered, held, cancelled, taken in the middle of a turn, unconfirmed), a failure to put them there, a restart, and the clearing before a start or a resume.
- `test/joseph/mcp/tasks_socket_test.exs`: who the tasks' socket serves, its folder, and that a server with no sandbox has none.
- `test/joseph/sandbox_inside_test.exs`, tagged `:tmux`: the Claude Code adapter starts a stand-in `claude` in a real sandbox, and the stand-in reports what it could see, read, write and run, the sign-in's folder and the user's instructions among it. A setting the stand-in makes in its repository stays there. A repository is kept while the stand-in runs in it, and goes once it has ended. A sandbox that bubblewrap cannot make is not a start. The stand-in tries to change, move and replace the settings file it was given, and a folder swapped after the launch was prepared stops the start. Every secret and sign-in in it is invented, and so is the home (`user_home:` in `Joseph.SandboxHelpers.set_up/1`).
- `test/joseph/sandbox_codex_test.exs`, `test/joseph/sandbox_copilot_test.exs` and `test/joseph/sandbox_open_code_test.exs`, tagged `:tmux`: the same from the inside for the other three adapters, each with a stand-in for its command. They cover the sign-in each one gets, the user's rules to read and not to write, what of the user's is not there (their settings among it), a start with nothing to sign in with, a Copilot token of another kind, an OpenCode sign-in of a kind that is renewed, a home with something in the way of a mount, a conversation reached through a link the task made, and OpenCode's export run in a sandbox, which makes nothing in the home. An OpenCode task whose import was refused, or did not end, has not started and says why, also when the server was restarted during the import, and its first message is gone.
- `test/joseph/sandbox_memory_test.exs`: the scope's command, the launcher under a limit, a limit that cannot be set, the report for each of the two limits, and, where the user's systemd manager makes scopes, a real program that outgrows a small limit and is stopped while the agent carries on, a brief that systemd would have changed, the scope's description, slice and process limit as systemd reports them, and a program run with `run_in_home/4` that is stopped by the same limit.
- `test/joseph/harness/transcript_file_test.exs`: a transcript that is swapped for something else just before the server opens it, for each adapter that keeps one in a file.
- `test/joseph/harness/claude_code/login_test.exs`: the checks on the two sign-in folders, which shapes of Codex's `auth.json` are a sign-in, the kind Codex takes without `auth_mode`, each kind without each field it needs, members of the wrong type beside a sign-in that is whole, and names that are there twice.
- `test/joseph/harness/claude_code/user_settings_test.exs`: which keys and switches of the user's `settings.json` are carried, the path rules, a switch that turns off the tasks' mode, a limit that cannot go inside, what the log names, and files that cannot be used.
- `test/joseph/harness/claude_code/trust_test.exs`: the state written for a task's home, and the MCP servers dropped from it.
- `test/joseph/harness/tmux_timeout_test.exs`: what a sandboxed start that failed leaves behind, and what is left to a launcher that has its claim.
- `test/joseph/harness/open_code/sandbox_test.exs`, tagged `:open_code`: the installed OpenCode in a real sandbox with no network, and what a stand-in provider was sent. The brief and the server's instructions arrive, and the text of a personal file does not. A resumed task has the changed key and its conversation. The server reads the conversation while the agent still has the database open.
- `test/joseph/workspaces/copy_test.exs`: a task's own repository made, refreshed and taken a snapshot of, with programs, links and borrowed storage planted in it, tags and branches that are only the checkout's, and work left anywhere but on the task's branch. It has the git folder's files one by one, what an ordinary task leaves (after `git gc` and with a project's hooks too), and `delete/2`: a program that has the folder open, a change between the two checks, read-only folders, and the way back.
- `test/joseph/workspaces/own_repository_test.exs`: which form of workspace a task gets, the two forms meeting on one branch, removal and what it keeps, one the server could not read all of, a stop in the middle of a removal, a folder of repositories that is not there, the folder that is claimed, repositories that share a place with the tasks', and the refusals that come before anything is made.
- `test/joseph_web/live/workspaces_removal_test.exs`: the Remove button, the whole list, the extra step for a repository that could not be read, one that changed after the user looked, and rows that have no button.
- `test/joseph/workspaces/git/hosts_test.exs`: the forms of address that are written into a task's repository and pushed to.
- `test/joseph/workspaces/git/call_test.exs`: the confined commands, and that nothing else in the server reaches them.
- `test/joseph/workspaces/push_test.exs`: the push against a remote in the temporary folder (`config :joseph, :git_push_local` lets a test push to a path), what is pushed when the task changes its repository after the snapshot, the branch the session keeps, tags, a separate push address, the addresses that are refused, a rewrite rule added in the middle of a push, the pull request with a stand-in `gh`, and a task that pushed and is archived, whose repository goes by itself.
- `test/joseph/harness/claude_code/trust_test.exs`: `seed/2` with a link, a second name, a broken file and one with a name twice in place of the state file.
- `test/joseph/sessions/cleanup_sandbox_test.exs`: an archived task's clean-up while its sandbox's folders are still there, and a session that never had a sandbox, for which nothing at that path is touched.
- `test/joseph_web/live/sandbox_mark_test.exs`: the mark's three states on the card and the page.

`Joseph.SandboxHelpers` (`test/support/sandbox_helpers.ex`) sets a sandbox up for a test and writes a policy.
A test that sets a sandbox up has to write a policy too, since the starter is not read there.
`Joseph.SandboxInside` (`test/support/sandbox_inside.ex`) makes a sandboxed task with a home of the test's own, writes a stand-in that reports what it found, and reads the report (`task/2`, `stand_in/2`, `probe/1`, `line/2`).
Its `scopes/0` asks systemd about the scopes of sandboxed tasks.
The tests' scopes are in the same `joseph-tasks.slice` as a server's on the same machine, and a test run leaves that slice behind, empty.
The tests' folders are under `/tmp`, and bubblewrap leaves an empty folder in the task's own `/tmp` wherever it mounted one of them, so a stand-in that checks what is missing looks for a file in the folder and not for the folder.
Tests that make a real sandbox are skipped, saying why, where bubblewrap is missing or cannot make one.
`set_up/1` leaves the Nix socket out unless a test gives `nix:`.
A stand-in program for such a test must be in a folder that is mounted inside (one the test's policy gives under `sandbox.folders`, or the working directory): the sandbox has a `/tmp` of its own, so a script under the tests' temporary folder is not there.
A test puts something in a file's place just before the server opens it with a function under `{Login, :before_open}` or `{Joseph.Harness.TranscriptFile, :before_open}` in the reading process's dictionary.

## What was checked by hand

On NixOS with bubblewrap 0.13 and Claude Code 2.1: the release's `joseph mcp` and `claude --version` run inside; a Unix socket in a folder bound read-only can still be connected to, which is why the tasks' socket has a folder of its own. `claude auth status` in a sandbox with no network, an empty home and an invented `.credentials.json` in another folder reports a sign-in when `CLAUDE_SECURESTORAGE_CONFIG_DIR` names that folder and none without it.

A whole start was tried too, on an isolated development server with the sandbox on for every task, the real Claude Code and an invented sign-in in the folder: the task started in the sandbox, its hooks reported to the server, Claude Code listed Joseph's tools as connected through the tasks' socket, and the turn failed at the sign-in, as it should with an invented one. A renewal of a real sign-in inside a sandbox has not been tried.

With bubblewrap 0.13.1, Nix 2.35.6 and invented folders: `nix store info --json --store daemon` follows `NIX_DAEMON_SOCKET_PATH`, and the socket's own address does not.

With bubblewrap 0.13.1 and invented folders: a mount whose destination is a symbolic link is refused ("Can't mount on symlink destination"), and one whose destination has a link for a parent fails at making the parents, with an absolute target, a relative one and one under the old root alike. In each case nothing was made in the folder the link named. A file where a folder is to be mounted, a folder where a file is, and anything but the same link where a link is to be made are refused as well, and a second launch over what the first one left is not; `home_fits/1` follows those cases.

With Codex 0.177, an empty home, an invented `auth.json` in another folder and a stand-in on the same machine for the address Codex renews at: with `.codex/auth.json` a link to that file, Codex reported the sign-in, and its renewal replaced the file in the folder, with `auth.json.lock` beside that file and the link left as it was. The code of 0.177.0 says how: it follows the link first, writes a new file beside the real one and renames it over that, so the rename never touches the link in `.codex`. It refuses a file that has a second name or is read-only. Codex's own sandbox ran a command inside bubblewrap's. `codex login status` with invented files gave the shapes of `auth.json` that the server's check follows.

With Copilot CLI 1.0, an invented token and no network: with `COPILOT_ALLOW_ALL=true` the terminal UI started with no question about the folder, and without it the question came. It found the token and could not check it, as expected with no network.

With OpenCode 2.3, an empty home, no network and an invented key: `opencode auth export` printed the stored sign-in as a JSON list, `opencode auth import` read it from standard input into a second empty home, a second import left it as it was, and a file that is not such a list was refused with status 1. With three invented sign-ins, an export is a list of entries with `id`, `integrationID`, `label`, `active` and `value`, where `value` is `{"type": "key", "key": …}` for an API key and `{"type": "oauth", "methodID": "device", "refresh": …, "access": …, "expires": 0}` for GitHub Copilot's; an entry without `active` is refused at the import. OpenCode 2.4.1 imported the same kind of list and refused one with an entry that had no `id`, `label`, `active` or `integrationID`, or no key or tokens. It skipped an entry whose `id` it had already and kept the old key, and after a `DELETE` of that `id` it took the new one. The deleted key's text was still in `opencode.db`. An export of a conversation that did not exist made `opencode.db` and a log in the home. How each sign-in is renewed was read in the code OpenCode 2.3.0 ships, and again in 2.4.1's for GitHub Copilot, and was not seen with a real one.

With systemd 262 as an ordinary user: a scope with `MemoryMax`, `MemorySwapMax=0` and `OOMPolicy=continue` stopped a program that outgrew it and left the shell that started it running, and `memory.events` in the scope counted it. With a slice of its own that had a `MemoryMax` of 48M: a scope in it with a larger limit had its program stopped when the slice's total was reached, with `oom_kill` 1 and `oom` 0 in the scope's counters, and a scope with a smaller limit had `oom_kill` 1 and `oom` 1. `pids.max` of each scope was 8192, and the user's journal had the scope's description and not its command line.

Not tried, because each needs a real sign-in: a sandboxed Codex, Copilot or OpenCode task that reaches its provider, a renewal of Codex's sign-in over the network, a fine-grained token with only Copilot Requests, and GitHub Copilot's sign-in from OpenCode in a sandboxed task. Not tried either: the total with real builds, where the machine's own memory runs short before the slice's does.

With Claude Code 2.1.357, an invented home and a stand-in for the provider: an `allow` rule and a `PreToolUse` hook in the home's `settings.json` took effect beside `--settings`, and so did a hook in `remote-settings.json` with an invented organisation's sign-in, and a managed settings file made in `/etc` inside the sandbox. With the two files mounted, their folder held and the root read-only, a task could make none of these. The organisation's settings that the stand-in served were still fetched and applied, and the terminal UI started and wrote its history, sessions and backups. With only the file mounted, `mv` moved the folder away. `claude auto-mode config` showed the `autoMode` rules of `~/.claude/settings.json`. A `deny` rule `Read(/notes/**)` in `~/.claude/settings.json` was about `~/.claude/notes`. Each switch in the table did what it says there, and tasks still worked with the two that block reads and writes outside. Whether an approval from a hook still counts under `denyInsteadOfPrompting` was not tried.

With Claude Code 2.1.357, an invented home, a stand-in for the provider and small MCP servers of our own, in the user's settings: `disableAllHooks` also stopped the hooks given with `--settings`, and `allowManagedHooksOnly` did nothing.
`disableSkillShellExecution` stopped a skill's command.
`deniedMcpServers` and `allowedMcpServers` kept servers out as described above, a server given on the command line included, and `disabledMcpjsonServers` won over an approval in the project's own settings.
In `.claude.json`, `mcpServers` started a server without a question, at the top and for a project, and so did a project's `enableAllProjectMcpServers` and `enabledMcpjsonServers` for the servers in its `.mcp.json`. Those two did nothing at the top.
Claude Code's own sandbox ran inside a plain bubblewrap one and held its limits there. It has not been tried with a task's real mounts.

With Claude Code 2.1.357, an empty home and no `settings.json`: it started in the `auto` permission mode with no question to answer first.

## What comes next

Phase C is the network, which is the machine's own in phases A and B.
It has to cover the machine's own loopback addresses as well as the outside network, since other programs of the user's listen there.
The agents of sandboxed tasks run in scopes of the user's manager and not in the server's unit, so a rule set on `joseph.service` does not reach them: rules for sandboxed tasks belong on `joseph-tasks.slice`.

## A development server

A development server's own `bin/joseph` runs `mix` in the checkout, which is not in a sandboxed task's view, so such a server needs `JOSEPH_CLI` set to a built release's command (`nix build .#joseph`, then `result/bin/joseph`) before a sandboxed task's hooks and tools work.

A whole run was tried on an isolated server from a built release, with local remotes and stand-ins for Claude Code and `gh`: with no `sandbox` section a task got an ordinary worktree and none of the sandbox's tools, and `.sandboxed` was not made; an empty `sandbox:` stopped the start and was named; a sandboxed task pushed, fetched what had come on the remote, pushed again and completed, and the archive deleted its repository; one that left a stash was kept, and the button removed it after saying so.
