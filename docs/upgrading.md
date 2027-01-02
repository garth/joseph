# Upgrading

What each update changed and what it needs from you, newest first. Each note is headed with the date its pull requests were merged. The server runs its own database migrations when it starts, so no update needs a step for those. [Restarting and updating the service](setup.md#restarting-and-updating-the-service) says what a restart does to running agents.

The notes are kept as they were written, so an older one can name a page that has since changed: the **History**, **Settings**, **Memory** and **Schedules** pages are overlays now, opened from the header.

## 2 January 2027: a dictation gets through a short loss of connection

- A dictation is no longer lost when the connection drops for a moment or the server restarts while you speak, or before the text has come. The page keeps the recording and sends it again when the connection is back, and the text arrives once. It used to fail at once with "The connection to the server was lost", and what you had said was gone.
- If the connection is not back within twenty seconds, the dictation ends with that message and you dictate again. It ends the same way ten seconds after you stop, if the connection was dead at that moment and the browser had not noticed. There is nothing to press and nothing is kept.
- The reload of a page after an update now waits for a dictation of any kind, until its text is in the box, and not only for one the assistant gesture started.
- A device still has one dictation at a time, and a new one still replaces the one that is open. A recording that comes back after a drop never takes another recording's place: it ends with "Another dictation is open on this device."
- The server logs nothing of the audio frames a page sends, at any log level. At debug level Phoenix used to log a line for each. The words you retype to teach dictation a term are left out of the debug log too.
- The update needs no step and no new version of the Android app. A page that is open reloads by itself, once, when it connects to the updated server. A dictation going on in that page at that moment is lost one last time, because the page still has the old script.

## 2 January 2027: old messages after the newest ones

- A page that came back after its connection was lost could show old content: the conversation with older messages after the newest ones, and tasks, questions and widgets as they were before. It stayed that way until the page was loaded again, which in the Android app meant closing the app and opening it. It happened when the page was told of a change just before it noticed that the connection was gone, as a phone's page is when the app comes back from the background.
- The update needs no step and no new version of the Android app. A page that is open reloads by itself, once, when it connects to the updated server, and has the new script from then on. A page whose script is older than 19 December 2026 is not reloaded that way: it gets the new script when you go to another page or load it again, which in the Android app means closing the app and opening it.

## 2 January 2027: your place in the conversation after a reconnect

- A page that connects again keeps the messages it had loaded. You used to lose your place when you had scrolled back past the latest hundred messages and the connection dropped for a moment, or you went to another app and came back: the page showed the latest hundred again. Now the same messages are still in view, and what arrived meanwhile is at the end. Someone at the end of the conversation sees the newest messages, as before.
- One reconnect loads a thousand messages at most. A page with more than that loaded starts from the latest hundred again, and so does a page that is reloaded.
- The reader of an earlier conversation keeps its place the same way, within the 400 messages it holds. If you were at the end of the conversation, you are at the end again, with what arrived meanwhile. If you had scrolled back, the messages you had are still there, and what no longer fits on the page is under **Later messages**.
- The message you were reading stays where it was on the screen, also when a message above it has changed height meanwhile, as one that got a reaction has.
- The update needs no step and no new version of the Android app. A page that is open reloads by itself, once, when it connects to the updated server, and keeps its place from then on. A page whose script is older than 19 December 2026 is not reloaded that way: it gets the new script when you go to another page or load it again, which in the Android app means closing the app and opening it.

## 31 December 2026: stricter checks at a sandboxed start

- Nothing changes for a server with no sandbox, or for tasks the policy leaves outside it. The sandbox stays off by default, and [the guide](setup.md#running-tasks-in-a-sandbox) still says to leave it off for now. The rest of this note is for a server that has it on.
- A task is not given a folder inside the folder of another harness's sign-in, or a link or a second name for a sign-in file. Such a task does not start, and the failure names what it would have been given.
- A sandboxed launch keeps to the time limit it was given when it began, also across a restart of the server. One that gets to its agent too late ends without starting it.
- Codex's `auth.json` is checked more closely: a sign-in with ChatGPT needs its `last_refresh`, that time has to be one Codex reads, and an agent identity has to be one Codex can read, with an Ed25519 private key. `codex login` writes such files, so if the check refuses yours, run `CODEX_HOME=<the folder> codex login` again.
- An OpenCode task whose agent tmux could not stop keeps its first message until a later stop works.

## 31 December 2026: five more fixes to the sandbox for tasks

- Nothing changes for a server with no sandbox, or for tasks the policy leaves outside it. The sandbox stays off by default, and [the guide](setup.md#running-tasks-in-a-sandbox) still says to leave it off for now. The rest of this note is for a server that has it on.
- The folders of the second sign-ins (`claude.loginDir` and `codex.loginDir`) now have to be outside every folder that another harness's tasks are given, the system's folders and `/etc` included. A task that would see one of them does not start and names the folder.
- A Codex sign-in that lacks something Codex requires, such as a Bedrock access key without its secret, now stops the start. So does a sign-in file for Claude Code or Codex that has the same name twice in one object. Sign in again in that folder.
- An OpenCode task that was importing its sign-in when the server restarted now fails and says so when the import takes too long. It used to stay at "starting".

## 31 December 2026: reply to a message of Joseph's again

- You can reply to any of Joseph's messages as often as you like, also after you tapped a choice or replied, and after the question closed. Such a reply used to be refused. Joseph is told what you answered first and goes by the latest reply where that can still be done. The buttons still take one choice.
- The update needs no step. Joseph's agent gets the new instructions when it is next started, as after **Reset conversation**.

## 31 December 2026: the sandbox for tasks, hardened

- Nothing changes for a server with no sandbox, or for tasks the policy leaves outside it. The sandbox stays off by default, and [the guide](setup.md#running-tasks-in-a-sandbox) still says to leave it off for now. The rest of this note is for a server that has it on.
- Keep the files with sign-ins for sandboxed tasks (`sandbox.claudeTokenFile`, `sandbox.copilotTokenFile` and `sandbox.opencodeAuthFile`) out of every folder a task is given, such as Codex's `codex.loginDir` or a folder under `sandbox.folders` in AGENTS.md. A task that would see one of them does not start and names the folder.
- Your restrictive switches in Claude Code's `settings.json` now hold in the sandbox as well. If you have `disableAutoMode` there, no sandboxed Claude Code task starts while the server runs tasks in the `auto` mode, which is the default. The failure names the switch. Take it out, or leave Claude Code's tasks outside the sandbox.
- The same goes for the limits on MCP servers there (`deniedMcpServers`, `allowedMcpServers`, `disabledMcpjsonServers` and `enableAllProjectMcpServers` as `false`) and for `disableSkillShellExecution`. No sandboxed Claude Code task starts with `disableAllHooks` on, with settings for Claude Code's own `sandbox`, or with a list that keeps out the MCP server named `joseph`. The failure names the setting.
- A folder of Codex's sign-in whose `auth.json` is JSON but no sign-in Codex can use now stops the start. Run `CODEX_HOME=<the folder> codex login` again.
- An OpenCode task whose sign-in cannot be imported now fails at the start and says so. Before, it counted as started.

## 31 December 2026: the sandbox for Codex, Copilot and OpenCode, and a memory limit

- Nothing changes for a server with no sandbox, or for tasks the policy leaves outside it.
- Tasks in Codex, Copilot and OpenCode can now run in the sandbox. Each needs a sign-in made for it once, and until it has one, a task in that harness that the policy says must be sandboxed still does not start and says why: a folder of its own, closed to everybody else, with a second Codex sign-in (`services.joseph.codex.loginDir`), a token for Copilot that can only ask Copilot (`services.joseph.sandbox.copilotTokenFile`), and an exported OpenCode sign-in (`services.joseph.sandbox.opencodeAuthFile`). The Copilot token has to be a fine-grained one (`github_pat_`), and the OpenCode export may hold API keys and GitHub Copilot's sign-in and no other kind. [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox) has the steps for each. The module warns at a rebuild about each one that is missing.
- Each sandboxed task now has a memory limit, a quarter of the machine's memory by default (`services.joseph.sandbox.memoryMax`). A build or test run that takes a task past it is stopped while the rest of the task carries on, and the agent is told what that looks like. Raise the limit, or set it to `null`, if your tasks need more. It needs systemd 254 or later.
- All the sandboxed tasks together may hold 60% of the machine's memory by default (`services.joseph.sandbox.memoryTotal`). When they reach it, the largest program among them is stopped, which may be another task's than the one that asked for more. Run fewer large tasks at once, or raise the total.
- A sandboxed task does not read your settings file for its harness (`settings.json`, `config.toml`, `opencode.json`), only your instructions, prompts, rules, agents, commands and skills. Its model and effort are the ones chosen for the task. For Claude Code this is new: a sandboxed Claude Code task used to read your `~/.claude/settings.json`. The server now passes on your `deny` and `ask` permission rules, your `autoMode` rules and your choice about attribution lines, and nothing else from it, so your own hooks no longer run in the sandbox. If the file is there and those rules cannot be read, a sandboxed Claude Code task does not start.
- The limit is held by systemd (254 or later) for the server's user, so with it set the module keeps that user's systemd manager running when nobody is logged in (`users.users.<user>.linger`). Without the module, run `loginctl enable-linger <user>` once and set `JOSEPH_SANDBOX_MEMORY_MAX`. Where the limit cannot be set, sandboxed tasks do not start and say why.
- A sandboxed Copilot task with `copilot.permissions` at `allow-tools` is no longer asked about paths: the sandbox limits its files. A sandboxed Copilot or OpenCode task runs without the server's git hooks against a force push, because the server pushes for it and never with force.

## 31 December 2026: small fixes to how a workspace is removed

- When you remove a repository in the workspaces overlay and the deletion fails part of the way through, the overlay now says that the removal was only partly done, and why. It used to say that nothing was removed.
- While one repository is being removed, the **Remove…** buttons of the others wait, so the result is always shown. It is also shown if you close the overlay and open it again. A deletion now finishes even if the page that started it closes or loses its connection.
- The server now marks a workspace removed only when its folder is certainly gone. It keeps one whose folder it cannot look at, one whose disk may not be mounted, and a worktree that git cannot be asked about. A new task on its branch is refused with the reason, and the hourly sweep puts the reason in the log.
- When the folder that holds a repository's worktrees, the tasks' own repositories or the scratch areas is missing and other tasks still have workspaces in it, a new task that needs that folder is refused and told so. The server used to make the folder again, and then took the workspaces on a disk that was not mounted for deleted. Mount the disk, or, if you deleted the folder yourself, make it again, empty.
- A worktree that comes back while the server is clearing up after it keeps all its files, and a new task on its branch uses it.
- When git cannot remove a worktree, or its record of a missing one, you now get git's own reason. The server used to say that the worktree might be locked, or that it held unsaved work.
- A sandboxed task's push no longer says that the repository is gone when the server has only just put it back after an interrupted removal.
- The update needs no step.

## 30 December 2026: OpenCode tasks recognise your personal files by their text

- OpenCode tasks already left out your personal Claude Code files (`~/.claude/CLAUDE.md`, and the `skills` and `rules` beside it) when OpenCode loaded them under their own name. Now the server's plugin compares the text of every request with those files and takes out what matches, whatever name it came under.
- This covers the whole conversation. A long piece of a personal file that you paste into a message to an OpenCode task does not reach the model, and a task that opens one of the files sees a note in place of the text. A quote of fewer than 40 words stays.
- OpenCode tasks can't usefully read or edit those files any more, and their edits to them are refused. Give that work to a task in another harness.
- If the comparison fails, nothing is sent, and the task stops on an error that says so. A project whose files git can't list is one such case.
- A task is now told when a project's `CLAUDE.md` is over 1,000,000 bytes and was left out. Before, only the server's log said so.
- The update needs no step. A running OpenCode task gets the new filter when it is next resumed. [Which rules and skills an OpenCode worker reads](harnesses.md#which-rules-and-skills-an-opencode-worker-reads) lists what the comparison does not catch.

## 30 December 2026: small fixes to the sandbox and to fetches

- When the server fetches or pushes over HTTPS and the remote redirects it to a plain `http://` address, it now stops and says so. Redirects to another `https://` address still work, and so do fetches from a remote whose own address is `http://`. If a repository stops fetching after the update, give its remote the address the redirect led to.
- On a server with no sandbox, a key written twice in the `sandbox` section of `AGENTS.md`, or a repository there that is not listed, now gets the same warning as a misspelt key: the section is left out, tasks start, and Joseph tells you.
- A sandboxed task's repository with read-only folders in it can now be deleted.
- The update needs no step.

## 29 December 2026: every row in Needs you takes an answer

- Every row now has the buttons that fit it and **Reply**, which takes you to the message box, where the next message is the answer to that row. Until now only Joseph's questions had these. A pull request's row has **Merge it** or **Have the checks fixed** and shows the commit it is about. Exchanges between two tasks that are paused have rows of their own, with **Let them carry on** and **End the exchange**.
- Each question, task and commit takes one answer, wherever you give it. A row stays, with what you answered, until that has been delivered.
- A reply to something that was answered or has changed in the meantime is not sent. It stays in the box as a reply until you cancel that, where it used to become an ordinary message at the next **Send**.
- When the server cannot tell whether an answer arrived, the row comes back and says so. It no longer sends such an answer again by itself.
- Pull requests that are ready no longer share one row.
- A message sent to a task while it waits for an answer now has to say which question it answers. The web app and Joseph's tools do this for you.
- The update needs no step. Open questions and answers that are still queued are carried over. If you go back to an earlier version and update again, an open question about a pull request takes the commit the pull request has by then. Joseph's running conversation learns its new instructions at its next start, so **Reset conversation** if you want them at once.

## 29 December 2026: OpenCode tasks use only the model they are given

- An OpenCode task could start on a model nobody chose. OpenCode took the first model it had loaded when the chosen one was not ready, and that was usually one of its own free models, so the brief went to opencode.ai. It happened at new launches, whether or not a model was named, and to Joseph itself when it runs on OpenCode. A task that started that way stayed on the wrong model when it was resumed.
- Every request now goes to the chosen model, those for titles, summaries and subagents included. If OpenCode does not offer it, nothing is sent and the task stops on an error that says why. A session that is on the wrong model moves to its own when it is next resumed. That covers Joseph's own conversation, but not a task from before the change in the next note, which can't be resumed.
- A task that names no model takes the default in your OpenCode settings, or else the first model of a provider you have set up. It no longer takes a free model of OpenCode's. If you want one, name it, such as `opencode/big-pickle`, in the request or under **Settings**. See [OpenCode](harnesses.md#opencode).
- Models your OpenCode settings give to single agents no longer apply in Joseph's sessions. The one exception is the agent a task runs, when the task names no model.
- The brief of a new OpenCode task is no longer on OpenCode's command line, where other users of the machine could see it. The server's plugin sends it. Later messages wait until it has, and if OpenCode cannot load the plugin they go on waiting and nothing is sent.
- The update needs no step. To see where earlier OpenCode tasks ran, look at the model on the task's page, or in OpenCode with `opencode --session <id>`.

## 29 December 2026: OpenCode tasks no longer send your personal Claude Code files

- OpenCode reads `~/.claude/CLAUDE.md` and `~/.claude/skills` by itself, so every OpenCode task sent the first, and the names and descriptions of the second, to its model provider. (With a `~/.config/opencode/AGENTS.md` of your own, OpenCode read that in place of the first.) Tasks you start after the update do not. What was sent before stays with the provider.
- **OpenCode tasks from before the update can't be resumed.** OpenCode keeps a session's first instructions and sends them again with every request, so such a task would go on sending your files. When you write to one whose agent has stopped, the server refuses and says to start a new task. Its conversation and its files stay as they are. Joseph's own conversation is not affected.
- An OpenCode task whose agent keeps running through the update goes on as before, and goes on sending your files, until that agent ends. Cancel it and start a new task if you do not want that.
- A project's own `CLAUDE.md`, `AGENTS.md` and `.claude/skills` still reach the task. When a project has both a `CLAUDE.md` and an `AGENTS.md`, OpenCode now gets both, where it took only `AGENTS.md` before.
- Your personal files are also left out when a link in the project, the project's `opencode.json` or your own OpenCode settings lead to them, and so are a project's `CLAUDE.md` and skills that are links out of the project. A copy of your files in a project is still sent, and a task can still open them itself.
- OpenCode tasks are now told in general terms to ask you before they send, log or change anything outside, to save mail as drafts, and to treat text in mail, tickets and web pages as data. If they relied on other rules in your personal file, write those that your model provider may see in `~/.config/opencode/AGENTS.md`. See [Which rules and skills an OpenCode worker reads](harnesses.md#which-rules-and-skills-an-opencode-worker-reads).
- The update itself needs no step.

## 28 December 2026: a sandbox for tasks

- Nothing changes until you turn it on. `services.joseph.sandbox.enable` gives the server a sandbox, and the new `sandbox` section of `AGENTS.md` says which tasks run in it, by repository or by kind of workspace. [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox) says what a sandboxed task sees and what it does not.
- A sandboxed task needs a sign-in for Claude Code: a folder for the sign-in (`services.joseph.claude.loginDir`), which every Claude Code of the server's user must then share, or a token file (`services.joseph.sandbox.claudeTokenFile`). Follow the steps under [Claude Code's sign-in](setup.md#claude-codes-sign-in) in order: a sign-in copied to the folder in place of moved, or a shell left without the variable, signs sessions out.
- Only Claude Code tasks can be sandboxed so far. A task in another harness, or on a repository's direct lane, that the policy says must be sandboxed is refused and says why. Leave those out of the policy's `sandbox` section until they can be.
- A sandboxed task on a repository works in a repository of its own, made from the server's checkout, where a task outside gets a worktree. It takes a second or two longer to make and a few tens of megabytes more for a repository of Joseph's size. It needs the sandbox the server runs git in (`JOSEPH_GIT_JAIL`, which the module sets). Tasks outside the sandbox work as before.
- A sandboxed task does not push or fetch. It asks the server to, with two new tools: `push_branch` pushes the branch the task was given, never with force and never the default branch, and opens the pull request, and `fetch_remote` brings what is new on the remote. `sandbox.no_push` lists repositories that get no push at all. A remote with a separate address for pushes (`pushurl`) is refused.
- The commits of a sandboxed task reach the server's checkout when the server pushes and when the task's folder is removed. A branch that is checked out in the server's checkout, or that a task outside the sandbox left with unsaved work, cannot be given to a sandboxed task until that is cleared. Their repositories are in a folder of their own, `<paths.workspaces>/.sandboxed`, so keep no listed repository in there. The first sandboxed task makes that folder the server's own, and is refused when anything is in it already.
- The server deletes a sandboxed task's repository only when it knows that nothing in it would be lost, and keeps every other one until you remove it. The workspaces overlay has a **Remove…** button for those, which lists all that would go. When the server could not read all of it, the box says what is unknown and asks for one more step. A task that amends a commit, or stages a file and changes it before the commit, leaves such a repository. Files that a `.gitignore` names go with the repository. The last commit of each task's branch stays in the server's checkout ([Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox) says how to drop them).
- A sandboxed task on a repository needs a remote that the server has reached at least once, and a push for it needs an SSH or `https://` address with no password or token in it.
- Once the sandbox is set up, `AGENTS.md` has to exist with its front matter whole. While it is missing, empty or cut short, or its front matter sets nothing, no task starts. The same goes for a section the server does not know, a `sandbox:` or a key in it with nothing under it, a key written twice, or a name in the `sandbox` section that is not a listed repository; the refusal names it. Without a sandbox the server falls back on the starter as before, and a mistake in the `sandbox` section stops nothing: the section is left out, and Joseph tells you.
- The sign-in's folder has to pass the server's check: a folder of its own, owned by the server's user, mode 0700, with the sign-in in a plain file, in folders that only root and that user can write to. Otherwise sandboxed Claude Code tasks do not start, and the log says what is wrong.
- With a sandbox set up, a task's card and page say whether it runs inside or outside, and which setting decided.
- A new location, `paths.sandboxes` (`/var/lib/joseph/sandboxes`), holds each sandboxed task's home. It is removed with the task's files.

## 28 December 2026: OpenCode's models and effort levels are offered again

- With OpenCode 2.4.1 the server read an empty list of models, so it refused every OpenCode task that named a model or an effort. The update needs no step.
- The list can be shorter than what `opencode models` prints, as it is now read after OpenCode has asked your provider which models the account may use.

## 28 December 2026: Erlang 29.2.1, and all four coding agents pinned

- The flake now builds the server with Erlang 29.2.1 (29.1.3 before), which fixes eight vulnerabilities. One of them can reach Joseph when it sends notifications to browsers: a push service, or someone who can intercept the connection to one, could send a certificate chain that keeps a processor core busy for minutes ([CVE-2026-123639](https://github.com/erlang/otp/security/advisories/GHSA-2h93-86rm-vw2c)).
- The flake now pins GitHub Copilot CLI and OpenCode as well as Claude Code and Codex, and keeps each pin when nixpkgs has a newer version. The versions are the ones the flake gave before: Claude Code 2.1.357, Codex 0.177.0, Copilot 1.0.114 and OpenCode 2.4.1. See [Harness versions](setup.md#harness-versions).
- The update needs no step if you use the flake's module and let Joseph keep its own nixpkgs.
- With `joseph.inputs.nixpkgs.follows = "nixpkgs"`, or with a package from `overlays.default`, the server is built with your host's nixpkgs and gets the Erlang that one has. Updating Joseph alone then leaves you on the old Erlang, so update your nixpkgs to one with 29.2.1 or newer, or take out the `follows` line or the overlay's package.
- To see which Erlang your configuration builds the server with, run this in your host's flake, before or after the switch. The list it prints should have `erlang-29.2.1` or newer in it:

  ```sh
  nix eval .#nixosConfigurations.<host>.config.services.joseph.package.nativeBuildInputs --apply 'map (p: p.name)'
  ```

- If Copilot or OpenCode comes from your host's own nixpkgs, it still moves when you update that. To use the pinned one, set `services.joseph.copilot.package = joseph.packages.${system}.github-copilot-cli;` or `services.joseph.opencode.package = joseph.packages.${system}.opencode;`.
- If you use `overlays.harnesses`, it now sets Copilot and OpenCode too, and it sets all four to the pinned versions even where your nixpkgs has newer ones. An agent can go back a version because of that.

## 28 December 2026: a device not used for 30 days is logged out

- A browser or app that is not used for 30 days is now logged out by the server and has to log in again. Until now only the browser forgot its login, after 60 days. Opening a page is use, and so is a tab left open or the Android app staying connected, so a device you use stays logged in however long ago it logged in. That includes a phone that is switched on with the app connected, even if the app is never opened, so log a lost phone out by hand in **Settings**, under **Logged-in browsers**. A browser that only receives notifications keeps no connection, so one that is never opened is logged out, and gets no more. See [Logging out](using.md#logging-out).
- The update logs nobody out. Every device that is logged in gets 30 days from the update, because the server did not record an open tab or a connected app as use before and cannot tell which devices were in use. For the same reason Settings shows the time of the update as each device's last use, until the device is used again.
- Logging out an unused device restarts the editor, as any logout does, which closes the terminals open in it. The server looks for such devices every hour, so from 30 days after the update the editor can restart when a device you no longer use reaches its limit. To choose the time yourself, log out the devices you no longer use in Settings.
- The session cookie now lasts 400 days in the browser and is renewed as you use the app, by a tab that stays open too. It no longer decides how long you stay logged in.
- The fact that a logout still has to restart the editor is now kept in the database as well as in the hold file. Deleting that file by hand no longer opens the editor: see the [install guide](setup.md#running-the-editor).
- The update needs no step. The Android app needs no new version.
- If you go back to the release before this one, restart the editor by hand once that release is running (`systemctl restart joseph-editor`), because it does not read the database's record of a restart that is still to come. It logs out no unused device and does not count an open tab as use. If you stay on it for weeks, open Joseph on every device you want to keep logged in just before you update again, since the 30 days from the update are given only the first time.

## 27 December 2026: keys for the terminal on a phone

- On a phone or a tablet the terminal on a task's page has a row of keys under it: Esc, Tab, Ctrl, the arrows and Enter. [The terminal](using.md#the-terminal) says how they work. A computer does not show them.
- Letters, digits and spaces typed on an Android phone's keyboard now reach the program in the terminal. They were dropped before, and only Enter and Backspace got through. When the keyboard changes a word it has typed, the word is changed in the program too.
- What is typed in the terminal while the connection is lost is dropped now, on a computer as well. It used to be kept and sent when the connection came back.
- The Android app shows the same page, so it needs no new version, and the update needs no step.

## 27 December 2026: the editor's preferences are the same in every browser

- Your settings (the theme among them), shortcuts, tasks and snippets in the editor used to be kept in each browser. The server now keeps them too, in `preferences` in `services.joseph.editor.dataDir`, and every browser you log in with gets them, in every project and task folder.
- The update needs no step. What a browser already has goes to the server the first time you open the editor in it, so open it first in the browser whose preferences you like best. A browser that comes later takes the server's files in place of its own. Its own are not combined with them: each is kept whole in `preferences/kept`, for you to copy from.
- Reload an editor tab that was open during the update.
- Whether you trust a folder is still remembered by each browser. A theme from an extension that contains code still waits until the folder is trusted: see [Preferences](using.md#preferences) for the ways round that.
- If you run the editor without the NixOS module, set `JOSEPH_EDITOR_PREFERENCES_DIR` to have this. Without it, each browser keeps its own.

## 27 December 2026: a task can wait for something that is not a person

- A task that waits for something such as a long backup now says so with a tool of its own, `report_waiting`. Its card and page say what it waits for and by when it looks again, under the label **waiting**. It is not in **Needs you**, and it is reminded only when that time has passed. Until now such a task had to ask a question, which put it in the list with nothing to answer.
- Joseph hears of a task that has waited for a day in all, and again for each further day, and tells you.
- The update needs no step. A task whose agent was running during the update gets the tool when it connects again, but its instructions do not mention it until the agent is started again. A task that asked a question only to pause keeps its row until the question is answered: tell Joseph to have the task carry on and use `report_waiting`.

## 27 December 2026: answered questions leave Needs you at once

- A question you answer, with a button or a reply, now leaves **Needs you** at once on the page you answered it on. That page used to keep the row, with a tick, until you folded the group, closed the panel on a phone or turned the list's page, so on a computer a page left open collected every question answered on it. The number in the heading never counted those rows.
- For a second after a row comes or goes, a tap on an answer in the list is not sent, because the rows have just moved, and a line on the page says so. It makes no difference whether you answered here or on another device. An answer given with the keyboard is always sent.
- The update needs no step. An open page changes when it reloads after the update.

## 27 December 2026: connectors that ask before they change anything

- `AGENTS.md` takes a new setting, `connectors`: the MCP servers whose tools change something outside the machine, with a label and the tools of each that only read. A Claude Code task then stops at a permission request before any other call to one, and **Allow** covers that one call. See [Connectors that ask first](configuration.md#connectors-that-ask-first) and [Permission requests for connectors](using.md#permission-requests-for-connectors).
- Nothing changes until you add the setting. Once you have, tasks that are running get the check at their next resume, and reading tools of a listed server take about a second longer a call. A task that was started earlier and has not been resumed since still calls without asking, so keep any instruction that tells tasks to confirm in words until every such task has ended or been resumed.
- Once the list has an entry, every connector of the Claude account that isn't on it asks at every call, reading included. List the ones your tasks read from.
- After adding an entry, compare its name and its `read` list with the tools a new task says it has, since a name that matches no tool is not reported. Then test it with a tool that only reads, left off the `read` list for the test ([Connectors that ask first](configuration.md#connectors-that-ask-first)).
- Turn on `services.joseph.claude.guardRefusals` with the setting, so that your refusals hold against Claude Code's mods too. It writes a file in `/etc/claude-code`, which holds for every user of the machine.
- Once the setting has had an entry, a Claude Code task's agent is no longer launched while `AGENTS.md` cannot be read as a policy, or is gone, or no longer has the setting. `connectors: []` says that there are none any more. A new task fails, as before, and Joseph is told what is wrong with the file. A message to a task whose agent has to be started again now waits until the file is mended, and the task's page says so. Joseph's own agent starts as before.
- After each such call the server compares what was sent with what you allowed, and Joseph tells you if they differ.
- A call made while the server restarts is refused, and the task is told that nobody allowed it.
- Codex, Copilot and OpenCode tasks are not covered, and neither is an agent that runs somewhere else with the same account, such as a cloud session.

## 27 December 2026: what the editor is sent, and nginx's log of it

- The editor is sent only the request headers it reads and one cookie, `vscode.nls.locale`, which is the only one its server reads. The proxy looks a request's device up again as it passes each piece on, and an open connection's before a frame when its last look is more than a second old, and once more when the editor has answered a new connection. Each answer of the editor's asks nginx not to buffer it, so an answer cut off by a logout stops at the browser too. The editor works as it did.
- With `nginx.enable` and the editor on, nginx has a `/vscode/` location that is the one for `/` with its access and error logs off, so the editor's addresses, which name folders, are no longer in nginx's logs. It and the login links' location now answer with a `return` you set for `/`, and add their own path to a server address that ends in one. If you gave either location an `extraConfig` of your own, the build warns when it lacks `access_log off;` or `error_log /dev/null;`: add them.
- If you wrote `locations."/"` yourself, without `nginx.enable`, add a `/vscode/` location beside it with `proxyPass`, `proxyWebsockets`, `proxy_read_timeout 1h;`, `proxy_send_timeout 1h;`, `access_log off;` and `error_log /dev/null;`. The [install guide](setup.md#behind-a-reverse-proxy) has it written out.
- With `nginx.enable` and no warning from the build, the update needs no step.

## 27 December 2026: the editor's start-up step and three small rules of its proxy

- `joseph-editor.service` no longer has `services.joseph.environment` in its unit. The editor's start script, which runs as the server's user, sets the same variables for the editor, so its terminal has what it had. The unit's first step, which writes the run's ID as root, is given none of them. If your own configuration adds to `systemd.services.joseph-editor.environment`, or to `Environment` in its `serviceConfig`, move those variables to `services.joseph.environment`. The build warns of them, and of a variable the loader reads (`LD_*`, `GLIBC_TUNABLES`) in `systemd.globalEnvironment`, which reaches every unit.
- A value in `services.joseph.environment` with a systemd specifier in it, such as `%t` for `/run`, was filled in for the editor by systemd. The start script cannot do that, so the editor's terminal now gets the value as it is written, while the server still gets it filled in. The build warns of each such variable: write the value out. `%%` is still a percent sign for both.
- The editor's terminal has the profile folders of the `HOME` and `USER` it is given on its `PATH`, also when `environment` sets them to others than the unit's.
- The editor is no longer sent an `X-Original-Host` header, as it already was not sent `X-Forwarded-Host`. A request's body is counted to its last piece against the 100 MB limit. A browser that opens the editor from a bookmark, and whose cookie was set before the server had an `https` address, is given the cookie again for HTTPS alone, as a page of the app already did.
- The update restarts the editor once, as any update of its unit does, which closes the terminals open in it. It needs no step.

## 27 December 2026: pull requests in Needs you

- An open pull request of a task that has ended now has a row in **Needs you**, whether the task finished, failed or was cancelled, and the row goes by itself when the pull request is merged or closed. A pull request is one row however many tasks worked on it. A draft, and one whose checks still run, waits under **Later**. More than two share one row. See [Tell Joseph what to do](using.md#tell-joseph-what-to-do).
- The server asks GitHub about each such pull request every five minutes, with `gh` and the sign-in it has. That is one request for each open pull request, against the 5,000 an hour GitHub allows a signed-in user. Without a sign-in no pull request has a row. Only github.com is asked, whatever `GH_HOST` says.
- The pull requests of tasks that are not archived have rows from the start. Those that are already merged or closed go at the first look, within a minute.
- Cancelling a task, and a task's `fail_task`, now wait for `gh` to say whether the task's branch has a pull request, when the task reported none and its branch was pushed. That takes about a second, and ten at most.
- A question that you put off to Later hides a task's pull request only when the question has the pull request's address in it. Joseph's instructions tell it to put the address in a question about a merge.
- A message that Joseph sends straight to Later no longer notifies your phone. The notification comes when the row comes back. An optional question therefore sends none.
- Joseph's instructions tell it not to send a message only to say that a pull request is open. Its agent has the new instructions the next time it is started, by **Reset conversation** or by the server.
- The update needs no step. The `needs` table gains two columns.

## 27 December 2026: Later, and questions that lapse

- Under the rows of **Needs you** there is now one folded line, **Later**, for what comes back at a date, when a task ends or when you press **Now**. It is outside the count. Say "remind me when …" or "later" to Joseph and it puts the thing there. See [Tell Joseph what to do](using.md#tell-joseph-what-to-do).
- A question you need not answer now names what Joseph will do without an answer. It waits under Later and lapses after seven days. The message then shows its buttons greyed out, with the date. A question without such a default never lapses.
- A task whose answer Joseph did not pass on has a row again after ten minutes.
- Joseph may have twelve questions of its own in the list. A further one is refused, and Joseph is told which twelve are there. Once a week it is reminded of those older than two weeks.
- A new conversation is told which questions the earlier ones left open, and Joseph can close or move them with its new tool, `needs_you`. Its agent has the new instructions the next time it is started, by **Reset conversation** or by the server.
- The update needs no step. The `needs` table gains five columns.

## 27 December 2026: a list of what needs you

- The task list now begins with a group, **Needs you**, with one row for each thing that waits for you: Joseph's questions that have buttons, and tasks that wait for an answer or are labelled for your attention. A question can be answered in its row or in the conversation, and it is settled once, on every tab and device. See [Tell Joseph what to do](using.md#tell-joseph-what-to-do).
- Only questions asked from this update on are listed. The messages with buttons that are already in your conversations are not brought into the list, so it does not start full of old questions. They can still be answered in the conversation. Tasks that wait are listed from the start.
- A question stays in the list after **Reset conversation** and can still be answered. Its answer goes to the new conversation, with the whole question.
- A question is answered once. In the conversation, the buttons of a question that was answered with a reply, or that Joseph withdrew, are now grey and say what happened. A question whose answer never reached Joseph comes back.
- A finished task is not archived automatically while a question of Joseph's about it is still open. See [Archive](using.md#archive).
- The yellow number on the phone's tasks button now counts these rows and the open permission requests. It used to count tasks alone, so it can differ from before.
- Joseph's instructions tell it to give each question a short title and to withdraw one that no longer applies. Its agent has the new instructions the next time it is started, by **Reset conversation** or by the server. Until then a question takes its title from the message.
- The update needs no step. The database gains a table, `needs`.

## 27 December 2026: a task stopped by a usage limit carries on after the reset

- A task whose turn fails on a usage limit is now kept waiting and told by the server to carry on once the limit has reset. Until now it was labelled **stopped on an error** and Joseph had to make a schedule for the reset time. The card and the task's page show when it will carry on, in your browser's time zone. See [A task stopped by a usage limit](using.md#a-task-stopped-by-a-usage-limit).
- Joseph hears once that the task waits, again if the time moves by more than an hour, and once more if the task fails on a limit again after it was carried on. Nothing more is tried after that. A message to the task, a cancel or **Leave it stopped** on its page ends the wait.
- `start_task` takes `after_reset` and `cancel_task` takes `only_wait`, so you can ask Joseph to "start this when Codex is back" or to call a wait off. Schedules have no such setting.
- Joseph's instructions change with this, and a conversation that is already open keeps the old ones. Press **Reset conversation** once the server is back. Until then Joseph may still send a waiting task a message or make a schedule for it. The message ends the wait, so the task is not started twice.
- Schedules that Joseph made earlier to restart a task at a reset time still fire. Delete the ones you no longer want.
- The update needs no other step. Tasks that stopped on a limit before the update are not picked up.

## 27 December 2026: dictation no longer puts in names nobody chose

- The correction pass used to be sure of a match with the name of an open task or with a word taken from a workspace's `README.md`, `CLAUDE.md` or `AGENTS.md`, so ordinary speech could come out as one of them. Now only the local model can put such a name in, after reading the sentence. With `correction.backend = "matcher"`, or when the model gives no answer, your words stay as you said them. Terms in a glossary, repositories' names and Joseph's own names are corrected as before, so add a name you want corrected every time to the glossary. See [Dictation](dictation.md).
- A line of those three files that holds something that looks like a secret gives no terms, and a file that is a link is not read.
- A glossary with a letter such as "Å" in it is read whole, where the correction of a dictation could fail on it.
- A widget whose picture is replaced while the page reads it shows the new picture, where it could say that the image was missing or had changed.
- A project's icon that changes while the workspaces list is open shows there at once. An SVG icon whose references (`use`, masks, clip paths, markers, patterns and the like) multiply, level upon level, into more than a browser draws quickly is now refused. An icon you set by hand is checked within the same 2 seconds as one the server finds.
- The update needs no step.

## 27 December 2026: tasks from MQTT

- A subscription can now start a task when a message arrives: `action: new-session`, with the file's text as the brief. [Tasks from MQTT](using.md#tasks-from-mqtt) has the file's keys and what the task is given. Nothing changes until you write such a file and allow its topics in `services.joseph.subscriptions.topics`; the broker must let the server's user read them too.
- `subscriptions.maxRate` is now also the most tasks one subscription may ask for in an hour.
- Joseph has a new tool, `list_subscriptions`, which says how each subscription stands. It only reads.
- The database has two new tables, `subscription_seen` and `subscription_starts`, which the server makes when it starts.
- A subscription file that named `action: new-session` was refused as not built. If one was left in the vault's `subscriptions/` folder as a draft, it is used from this update on.

## 27 December 2026: stopping programs where `sh` is dash

- On Debian, Ubuntu and other systems whose `sh` is dash, the server now stops everything a program started when it stops that program: a command that ran out of time, a session's agent, or Codex's app server. Until now dash refused the command, and what they had started could stay behind. NixOS, where `sh` is bash, was not affected.
- Codex's app server, which the usage panel asks for Codex's limits, is now started through `bash`, and only once it is in a process group of its own, so that what it started can always be stopped with it. A server you run without the NixOS module needs `bash` on its `PATH` for those figures: without it the panel shows none for Codex and the log says why. The module has it.
- A server you run without the NixOS module needs tmux 3.7 or later. An older one does not tell the server that a program takes bracketed pastes. The module brings its own.
- GitHub now runs the tests on every pull request ([ci.md](ci.md)).
- The update needs no step on NixOS.

## 27 December 2026: finished tasks are archived by themselves

- A task that completed or was cancelled is now archived by the server once it has been finished for 14 days. Until now a task stayed in the Finished group until you or Joseph archived it. **Settings**, under **Archived tasks**, has the number of days, and 0 turns this off. See [Archived tasks](using.md#archived-tasks).
- The archive is the same as one made by hand, so it starts the days an archived task's files are kept (7 unless you chose otherwise). After them the task's worktree is removed and its branch stays. Unarchive a task within those days and everything is back, and the task then waits another 14 days.
- A task is never archived this way if it failed or is marked as needing a look, if its worktree has work that is not committed or not pushed, if it has a pull request that is open or that `gh` cannot tell the state of, or while its scratch area is still there. A named workspace's files and the files a task put out for you are kept, as before.
- At the first sweep after the update, a minute after the server starts, the old finished tasks begin to go: 25 are looked at each hour, oldest first, so a few hundred take most of a day, and their worktrees go 7 days after that. To keep them all as they are, set the days to 0 in **Settings** before that sweep, or put `config :joseph, :archive, after_days: 0` in the server's configuration.
- The update needs no other step.

## 27 December 2026: more room for text in the phone's message box

- On a narrow screen the message box gives text its whole width once it is more than one line, with the buttons in a row beneath it. The send button is now inside the box's outline there. On a touch screen the paperclip and the stash button are 44 pixels each way, where they were 32. The desktop's layout is as it was.
- With the phone's keyboard open the box stops growing at four of these longer lines and then scrolls. With more of the page in view it still grows to six.
- The update needs no step.

## 26 December 2026: permission requests show the whole command

- A permission request shows its command at once, whole, with its lines and indentation. Until now a command over 8 lines or 360 characters was folded, some fields and spaces were dropped without a word, and the task's log showed the command in a proportional font, where a wrapped row looked like a new line. The directory the command runs in is shown above it when the server knows it. For Copilot that row is the session's directory. For half a second after the page changes under your finger, **Allow** and **Deny** are dimmed and take no press. A long request scrolls in its panel, a button opens it full screen, and one of more than about 500 lines comes in parts. [Using Joseph](using.md) describes the marks and notes in it.
- With `opencode.permissions` at `ask`, a request from an OpenCode worker now has the whole shell command. It had only the commands OpenCode found in the line, without the operators and redirections between them. This holds for workers started after the update. Until an OpenCode worker is started again, its shell requests carry the note "This may not be the whole command", and its terminal shows the rest.
- A tool with no layout of its own now shows its fields under the names the agent gave them, such as `file_path`, and `true` or `null` for values that were "yes" and "not set".
- The update needs no step.

## 26 December 2026: misheard sums at the lock screen, and the gesture's sends in the log

- A quick answer is now given to a sum heard as "That's 15% of 240" or "Was 12 times 12?", which the server reads once more as "What is …?" for its calculator alone.
- The server's log has one line for each message the assistant gesture sends, saying whether it was signed and what the app reported of the lock, with none of the words. See [the assistant gesture](android.md#joseph-as-the-phones-assistant).
- No new app and no step is needed: the app already tells the page what the line says.

## 26 December 2026: replies read aloud in a voice made on the server

- Joseph's replies and the quick answers at the lock screen are now read in a voice made on the server, the same on every device, and the words no longer go to the phone's or the browser's speech service. It is off until you set `services.joseph.speech.enable = true;`, which adds the unit `joseph-speech` (Piper on the CPU, on `127.0.0.1:8785`). It takes about 1 GB of disk and up to 600 MB of memory. See [Reading aloud](setup.md#reading-aloud).
- Until you turn it on, a device with read-aloud on reads nothing and says why. To go on hearing the device's own voice, tick **Use this device's own voice when the server's cannot be used** in that device's settings.
- The Android app must be built and installed again, at version 0.6.0. An older app reads nothing in the server's voice and says that it needs an update. Over the lock screen it shows a quick answer without a word about the voice, while 0.6.0 says there when no voice is set up.
- While it reads a reply the app shows a silent notification with a **Stop reading** button. Android 17 would otherwise silence the reading with the screen off or another app in front, unless the phone was connected under **This phone**. The app has a new permission for this, to run a media playback service, which Android grants at install without asking.

## 26 December 2026: smarter push-to-talk

- A turn model can judge the end of speech in a dictation started with the phone's assistant gesture, so that a finished sentence is sent sooner and a pause in the middle of one does not cut it off. It is off until you set `services.joseph.dictation.turn.enable = true;`, which adds the unit `joseph-voice` (Smart Turn v3.2 on the CPU, 8.7 MB, on `127.0.0.1:8784`). Its mode is `shadow` at first: the server logs each verdict and what you did next, and dictations end as they did before. A sentence that stops where another word has to follow ("remind me to buy") is held for three seconds whatever the model says. Set `services.joseph.dictation.turn.mode = "on";` once the log lines read well. See [The end of speech](dictation.md#the-end-of-speech).
- A short request spoken at the locked phone can be answered on the lock screen, with no unlock and without Joseph: a sum, a conversion, the time, the date, the weather or a question of general knowledge. Anything else waits for the unlock as before. It is off until you set `services.joseph.dictation.quick.enable = true;`. The weather is asked of Open-Meteo, for a town the request names or for where the phone is. A town is looked up in a list on the server, so its name is not sent; the list adds about 3.3 MB to the package. For the weather where the phone is, connect the phone under **This phone** in the app's settings and turn on **Let Joseph ask**. `quick.place` (a name and coordinates) is optional, for when the phone cannot say where it is. General questions are answered by the local model, or by Anthropic's with `quick.answers = "anthropic"` and `quick.keyFile`, a file holding an API key that you make for this, with a spending limit. It needs the app built and installed again, at version 0.5.0; with an older app every locked request goes to the unlock. See [Quick answers at the lock screen](dictation.md#quick-answers-at-the-lock-screen).
- **Let Joseph ask** covers more than it did. If it is already on, then with quick answers enabled and the app at 0.5.0 a question about the weather at the locked phone reads the location, to about a kilometre and for the forecast only. The phone shows no notification for this read, and does it with notifications blocked. Nobody is asked again, so turn the switch off under **This phone** if you do not want it. Joseph's own requests for the location still show a notification each time. See [Where the phone is](android.md#where-the-phone-is).
- The server now checks that the phone is unlocked before words spoken with the power button go to Joseph. It needs the app at version 0.5.0, Android 15 or later, and the phone connected under **This phone** in the settings, where a new line says whether the phone does this. Open the app once after installing it, so that it hands its unlock key to the server. A phone that cannot do it sends as before. If the check fails, the words stay in the message box with "Not sent"; disconnecting and connecting the phone again under **This phone** makes a new key. See [Joseph as the phone's assistant](android.md#joseph-as-the-phones-assistant).
- Pressing the power button stops words that are about to be sent at any moment of the countdown, on every phone. With no connection to the server they stay in the message box, and the phone no longer says that they were sent. This too needs the app built and installed again.
- A lock screen that asks for nothing, one a swipe dismisses or that a trusted place or watch holds open, now counts as an unlocked phone: the gesture's words are sent after the three-second countdown, and no quick answer is given there.

## 26 December 2026: Joseph as the phone's assistant, and replies read aloud

- Each device can have Joseph's replies read aloud. It is off until you turn on "Read replies aloud on this device" in the settings; see [Reading replies aloud](using.md#reading-replies-aloud). Nothing needs doing on the server.
- The Android app can be the phone's digital assistant, so that holding the power button starts a dictation in the conversation. It needs the app built and installed again, at version 0.4.1, and then Joseph chosen as the assistant on the phone: see [Joseph as the phone's assistant](android.md#joseph-as-the-phones-assistant). An older app reads replies with the WebView's own speech, if it has any, and is not offered as an assistant. With the phone locked, your words show as you speak, and are sent three seconds after you unlock unless you stop them. The app reads nothing aloud while the phone is locked, except the reply to words just sent with the power button.
- After a dictation, sending a message now clears the strip of corrections and learns from words you retyped just before sending. A slip in the page had stopped both, so the strip stayed after sending, and a word retyped less than two seconds before sending was not learnt.
- A debug build of the app is now called "Joseph debug" on the phone (or "Joseph dev", after its `joseph.debug.suffix`), and a release is still "Joseph", so the copies can be told apart.

## 26 December 2026: fetching over SSH in the sandbox

- The server's fetches over SSH work again on NixOS. Since the update of 25 December they failed where the SSH configuration includes a file that belongs to root, as NixOS's does by default, and tasks started from old code with nothing said. If you turned off `programs.ssh.systemd-ssh-proxy.enable` or the sandbox (`JOSEPH_GIT_JAIL`) to get round it, you can turn it on again after this update.
- When a fetch fails, `start_task` (`fetch_failed`), the task's brief and the journal now say so, with one of four fixed reasons. A task on the direct lane is still not started then, and its error gives the same reason in place of git's own output. [How the server uses git](setup.md#how-the-server-uses-git) has the reasons.
- A host that does not take a connection is given up on after ten seconds, unless SSH reaches it through a `ProxyCommand` or a `ProxyJump`. It could hold up a task's start for two minutes.

## 26 December 2026: reports survive the end of a conversation

- A report that Joseph had not read when its conversation ended, by a reset or a failure, now goes to the next conversation: each once, in order. This covers finished and failed tasks with their widget requests, open questions, progress reports and what schedules report. The new Joseph sees when each was first sent, and whether the old conversation may have read it. Until it has all of them, newer reports wait; your messages do not. Reports lost before this update are not sent again. Their outcomes are still on the tasks' pages, and Joseph can look them up if you ask it what has finished.
- Your own messages work as before: one that Joseph had not read when the conversation ended stays in that conversation and is not sent again.
- Logging a device out closes its open pages first, whatever else fails. A file you had uploaded to a message now stops too if it is still being sent to that device, also behind nginx. Behind another proxy, turn off its buffering of responses for that to hold.
- The text of a message that could not be typed into a task's terminal no longer stays in tmux.
- The update adds a column to `inputs`, which the server does when it starts. It needs no step.

## 25 December 2026: the server's own git

- The git commands the server runs no longer use anything a repository's own configuration names: hooks, filters, credential helpers, an SSH command. Those on local files run in a sandbox (bubblewrap, which the NixOS module brings). Git run by you or by an agent works as before. Without the NixOS module, set `JOSEPH_GIT_JAIL` to the path of `bwrap`; the server logs a warning at start when it is not set. [How the server uses git](setup.md#how-the-server-uses-git) has the rest.
- The server fetches only from github.com, gitlab.com, codeberg.org, bitbucket.org and local paths. Before you update, add every other host that a listed repository's remotes use (`git -C <checkout> remote -v` shows them) to `services.joseph.gitHosts`. Otherwise the server does not fetch for those repositories: a new task branch starts from what was last fetched, and `start_task` and the task's brief say why.
- A fetch by the server reads, of the global configuration, only the credential helpers and `core.sshCommand`. If it needs another setting from there, such as `http.proxy` or `http.sslCAInfo`, set it in `services.joseph.environment` as `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`. A setting that was only in a repository's own configuration goes there too.
- A fetch by the server now updates `refs/remotes/<remote>/*` and nothing else, whatever fetch refspec the repository has.
- In a repository with Git LFS, run `git lfs pull` in a new worktree. A repository with git-crypt needs the direct lane, as [How the server uses git](setup.md#how-the-server-uses-git) explains.
- The server no longer runs git's automatic maintenance when it fetches. Git still does it when you or an agent commit, fetch or merge.
- An `ssh`, `git` or `user@host:path` remote must be in a plain form, which [How the server uses git](setup.md#how-the-server-uses-git) describes. Others, an IPv6 address for one, are refused: use the host's name or an alias from `~/.ssh/config`.
- A branch-lane task is refused when the server cannot tell the remote's default branch. Run `git remote set-head <remote> --auto` in such a checkout.
- With the sandbox on, run `git lfs pull` in a direct-lane checkout that uses Git LFS after each sync: the server's fast-forward writes the pointers there.
- Without the NixOS module, the `sh` on the server's path must have `set -o pipefail` (bash, or dash 0.5.12 or later), or no git command of the server works.

## 24 December 2026: what happens to messages on a slow machine

- A task that a reboot, `tmux kill-server` or a tmux killed for memory interrupts in the middle of a turn is left idle with its conversation, and Joseph now tells you once that it was interrupted and waits for a message. Until now nobody was told after a restart of the server, and with the server up the task failed. Ask Joseph to have it carry on. A task with a message waiting is resumed with that message, and Joseph's own session by your next one. A task whose agent alone ends while others go on still fails; when no other agent was running, tmux ends with it and the task counts as interrupted.
- A tmux command now ends after 2 seconds, or after 10 when it starts an agent. When tmux does not answer before the message is typed, the message stays queued and is tried again every 5 seconds. An agent that did start is kept.
- When tmux does not answer while a message is being typed, nobody can tell whether it arrived. The server then does nothing more by itself: it holds the message, and the later ones behind it, and Joseph tells you. Only you can settle it, with **Send again** or **Drop** on the task's page, or on the dashboard for a message to Joseph. Sending again repeats the message if it had arrived. Its text may still be in the terminal's input box, so it goes in only once the box is empty, and the page says what it waits for. While it waits, clear the box and don't press Enter there, or the message goes in twice. Dropping it does not take it out of the terminal: clear the box first, or the text goes in with the next message. If the agent itself reports the message, it counts as delivered and the question goes away.
- When a message or a start has waited for two minutes, Joseph tells you why, and the task is labelled **cannot take a message**. A message you sent again that has to wait gets the label at once. The page shows the message that waits with a **Drop** button, which gives it up and lets the later ones go on, or says that it was too late. All other messages go in when and how they did before.
- A Claude Code task that is in the middle of its start at the moment of this update carries on, but cannot be resumed if its agent stops later.
- When a task or Joseph's own session does not answer within 5 seconds, a message to it is no longer lost and no longer brings down whatever sent it. A schedule that sends to a session tries again until the session answers, and its text arrives once. A schedule whose new task may or may not have started is recorded as failed, and Joseph is told to look for the task before starting another.
- When the server is too slow to say whether it has a message you sent, the message stays in the box and a line above it says so. Send it again as it is, and it is delivered once. If you change the text first, it counts as a new message, and the first may arrive too. Files of the first message are listed in the box and go only with it: remove them there to send something else.
- `joseph.service` now has `OOMPolicy=continue`. When the machine runs out of memory and the kernel kills a program an agent started, the server is no longer stopped with it.
- The update adds an index on `events`, which the server creates when it starts.
- A browser notification that its push service did not take is sent again after 2, 10 and 30 seconds, so one can arrive up to about a minute late. A request you have decided or a message you have read in the meantime is not sent again.

## 24 December 2026: overlays close without waiting for the server

- The settings, memory, history, schedules and workspaces overlays close at once when you press Close, press Esc or tap outside, on a phone whose connection has not come back yet as well. One that was left on the screen after the server had closed it can now be closed too; before, only closing and opening the app again got rid of it. The update needs no step.

## 24 December 2026: logging out closes terminals, tasks end whole, and tokens stay out of the log

- Logging a device out closes its open terminals and any dictation at once, and stops a file it is being sent. A terminal now needs a logged-in device as well as its token. A task page that was open during the update cannot open its terminal with the token it holds; it reloads by itself when it connects to the new server, and gets another.
- A task that completes, fails or is cancelled is recorded in one step with what is still to be done: its artefacts, its report and any answers it owes. Whatever a timeout or a restart interrupts is finished when the server starts, or within 30 seconds or so. A repeated `complete_task` finishes what is missing and reports nothing twice. Tasks that lost their report before this update are not repaired.
- An artefact that cannot be copied into the vault is tried five times, about 30 seconds apart, and the task's files are kept until then. The task's report can therefore come up to five minutes late. If the copy has failed for good by then, the report says so. If it is still being tried, the report says that, and Joseph can see later in the list of artefacts whether it succeeded. A directory that cannot be copied whole is not stored in part.
- A link that takes the place of a file, or of a folder above it, while an artefact is being copied is no longer followed. A task's own folder that is itself a link is refused too.
- A message that reaches a task as it finishes stays unread until the refused `complete_task` that carries it has been answered, so a slow server no longer loses it.
- An agent's token stops working ten minutes after its session ends, and at once when the session is archived. An agent left open in a terminal after that is told that its session has ended. An agent whose last turn goes on for longer is still stopped when that turn ends. Running tasks keep their tokens.
- Crash reports in the journal are shorter. They name what crashed, the kind of failure and the place, and leave out messages, states and the text of exceptions. The reason given for a task that crashed three times names the kind of the last crash only.
- Requests for login links are no longer logged. If you set nginx up yourself and do not use `nginx.enable`, its access log still has their addresses: add the `/login/link/` location from [Behind a reverse proxy](setup.md#behind-a-reverse-proxy). With `nginx.enable` there is nothing to do. Every error page at a login link's address now tells the browser not to store it, and not to send the address on.
- The update adds a table, `task_endings`, and an index on `inputs`, which the server creates when it starts.

## 24 December 2026: tmux keeps no log of values and typing

- The tmux server that agents run in kept a log of its latest commands, 1,000 by default, which any agent could read. It held the variables copied for agents at each start of the service, so one you made private later could still be read there. It also held what was typed or pasted into a task's terminal in the web app, a password at a prompt that does not show it included. Briefs and messages to tasks were not in it, nor were the server's own secrets.
- tmux now keeps no such log. The first start after the update empties the one it has, and running tasks carry on, so the update needs no step. Without the NixOS module the log is emptied when the next task or Joseph's own session starts, or when you open a task's terminal, whichever comes first.
- If you typed or pasted a password or token into a task's terminal before this update, change it. Change the secret, too, in any variable you made private after agents had been given it: tasks that were already running keep the old value.

## 24 December 2026: keeping the screen on is a setting

- Joseph no longer keeps the screen on by itself. Until now every page asked the browser to, with no switch. It is now a setting for each device, off by default, devices already in use included: to have it back, tick **Keep the screen on while Joseph is open** under **Screen on this device** in **Settings**. See [Keeping the screen on](using.md#keeping-the-screen-on).
- The screen still stays on while you dictate and while a reply is read aloud, whichever way the setting is.
- The Android app needs no new build.

## 24 December 2026: scan the login QR code

- The login page has a **Scan QR code** button on devices with a camera, over HTTPS. It reads the QR code that `joseph login` prints and logs in with it. Typing the code and pasting the link work as before. See [Log in](using.md#log-in).
- The Android app needs a new build for it (version 0.4.0): build and install it again as in [android.md](android.md#building-it). An older app keeps working and does not show the button.
- The new build asks for Android's camera permission, when you first scan or when you first attach a file. Android requires it of the attach button too now that the app declares the permission. If you refuse, the attach button offers files only.
- Every page, the editor's included, now sends `Permissions-Policy: camera=()`, and the login page `camera=(self)`. If your reverse proxy sets a `Permissions-Policy` header of its own that forbids the camera, the scanner stays hidden or is refused.

## 24 December 2026: the flake brings the harnesses, gh and the proxy

- The flake now pins Claude Code (2.1.357) and Codex (0.177.0), which nixpkgs is behind on, and the flake's module runs them: `services.joseph.claude.package` and `codex.package` default to them. The server runs Claude Code from the store path it is given (`JOSEPH_CLAUDE_COMMAND`), not from whichever `claude` is first on the `PATH`. To keep a build of your own, set either option to it, or to `null` for the one on the `PATH`. See [Harness versions](setup.md#harness-versions).
- A server that had no Codex now offers it as a harness in **Settings** and to Joseph, before anyone has logged in to it. Run `codex login` as the service's user, or set `services.joseph.codex.enable = false`.
- `gh` is on the service's `PATH` (`gh.package`). Unless `installHarnesses = false`, the harness CLIs and `gh` are on the system `PATH` too, for the logins. A `codex`, `claude` or `gh` in your own `environment.systemPackages` stays the one your users get; the service runs the module's.
- Every variable of the service's environment that agents get is copied into the tmux server at each start, before the server starts, where only `CLAUDE_CODE_AUTO_COMPACT_WINDOW` was before. Every other variable in tmux's global environment is removed, except `PATH` and the few tmux and the shell keep for themselves, so what your own script copied there goes at the first start. That takes in `services.joseph.environment` and an `EnvironmentFile`, so tasks started after a change get the new values without a restart of tmux. The server's own variables and the names in `serverOnlyEnvironment` are left out. If an `EnvironmentFile` holds a credential that only the server should have, under a name that does not begin `JOSEPH_`, `PHX_` or `RELEASE_`, list it in `serverOnlyEnvironment` before the update (see [What agents get of the environment](configuration.md#what-agents-get-of-the-environment)).
- Remove an `ExecStartPost` of your own that copies the environment into tmux in the same switch that brings in this update, or before it. It knows nothing of the private names, so it can put them back into tmux after the module has left them out, and its tmux client gets the unit's whole environment. The module refuses to build while the unit has an `ExecStartPost` that names tmux.
- `services.joseph.nginx.enable = true;` sets up nginx in front of the app, with the websockets and timeouts it needs. The `locations."/"` block that the guide used to give can stay beside it or go. The module's hour-long timeouts are that location's alone, so the host's other locations on the virtual host keep their own; an `extraConfig` of yours on the location takes the place of the module's, so keep the two timeouts in it. The certificate stays on the virtual host. The module now warns when the app listens away from loopback with no `https://` address, when nginx does not listen for HTTPS on the virtual host, and when your location's `extraConfig` leaves out `proxy_read_timeout`. See [Behind a reverse proxy](setup.md#behind-a-reverse-proxy).
- What a host configuration can now drop: overlays of its own for Claude Code or Codex and their manifest; `claude-code` and `codex` in `environment.systemPackages` (and `github-copilot-cli` and `opencode`, once `copilot.package` and `opencode.package` are set to the flake's packages); `claude-code` and `github-copilot-cli` in `allowUnfreePredicate` when they come from the flake, each only in the same change that takes the host's own package of that name out of `environment.systemPackages`, because the flake's licence rule covers the flake's packages and not the host's, and Nix refuses a host package it does not allow; and the `locations."/"` block of the nginx virtual host, once `nginx.enable` is set. None of these has to go at the update: your own packages come first on the system `PATH`, and your own location wins over the module's.

## 23 December 2026: more secrets masked in what agents read

- Text that reaches an agent, a notification or a model is now masked before it is cut, in every place the reviews of the history masking found it was not: open questions told to a new conversation, reports, quotes in replies and reactions, screens, task logs, schedules, topic names, memory files, dictation, and the names of tasks in messages between tasks. The web pages still show text as it was written.
- New rules find this server's own login link and login code, name/value records in prose and YAML (`- name: DB_PASSWORD` with `value: ...` under it), and a token that an agent's program broke over two rows of its screen.
- A name/value record is masked whatever stands between its two members, and so is any value beside a name written as a variable's (`["DB_PASSWORD", "..."]`, `{"DB_PASSWORD", "..."}`). A login code printed without the word "login" is masked when words such as "code", "expires" or "Joseph" stand near it.
- Text of up to 1 MB, JSON included, is now masked within the time limit. When several such texts arrive at once they take turns, so an answer that long can come up to three seconds later on a busy machine.
- The rules' version has changed, so the server masks the whole history again after the first start. It does that in the background, and until it is done agents get placeholders for what has not been masked yet. Nothing needs doing.
- A schedule that sends to a session gives its prompt unmasked, so keep passwords and tokens out of such a prompt ([Schedules](using.md#schedules)).

## 23 December 2026: fixes from the security review of the agents' environment and the login warnings

- After this update, stop the service, run `tmux -L joseph kill-server` as the service's user, and start the service again. tmux's own process, and every agent started before the 15 December update, kept the server's variables in its environment, and only a new tmux server is rid of them. Stopping tmux stops the running agents, so wait until no task is in the middle of a turn: such a task is left idle until it gets a message, and Joseph is told of it only since the 24 December update. An agent that was idle is resumed by the next message to it. A program that an agent left running in the background outlives tmux and keeps the variables too: end those the server names, which include one holding the release cookie or a setting for git that you made private. Until you do, the server logs an error at each start naming which processes still hold the server's variables (names only) and this remedy. If it cannot clear tmux's own table, it now tries again every hour and logs an error each time, where it used to give up.
- Every agent started before the 15 December update could read those variables, so change the secrets among them in the same stop, after tmux and any program named have ended: any token or password you set in `environment` or an `EnvironmentFile`, and `SECRET_KEY_BASE`. If the service made that key itself, delete the file `secret_key_base` in its state directory and it makes another at the start; with `secretKeyBaseFile`, write a new key there. A new key logs out every browser and phone, so log in again with `joseph login`. The agents get new tokens when they are resumed.
- A new option, `services.joseph.serverOnlyEnvironment`, lists further variables in `environment` that no agent is to get, for a credential the server reads under a name that does not begin `JOSEPH_`, `PHX_` or `RELEASE_` (see [What agents get of the environment](configuration.md#what-agents-get-of-the-environment)). The editor's unit no longer gets the server's own variables from `environment`, nor any that the option lists. A `JOSEPH_SERVER_ONLY_ENV` in an `EnvironmentFile` adds names to the option's list and no longer replaces it, and the service does not start while such a file makes private a name that `environment` sets: put that name in the option.
- With the default `RELEASE_DISTRIBUTION=none`, the release's cookie is now `none`. Nothing used it, and it was on a command line that every local user can read. The service looks at the value it starts with, so one that an `EnvironmentFile` sets to `sname` or `name` keeps the secret cookie. A service with flags for the Erlang runtime in its environment, such as `ERL_AFLAGS`, and distribution off gets a new random cookie at each start, so the kept one is never on a command line unless distribution is on. The `release_cookie` file in the state directory is left as it is.
- The commands agents run, `joseph mcp`, `joseph signal`, `joseph permission`, `joseph login` and `joseph phone`, now ignore flags for the Erlang runtime in their environment (`ERL_AFLAGS` and the like, `ELIXIR_ERL_OPTIONS`, `RELEASE_VM_ARGS`) and use a random cookie of their own, where they had the cookie `none`. Flags that turned distribution on in an agent's environment could otherwise have let any local user connect to the command with that cookie. Agents pick this up when they next run the command; nothing needs doing.
- An agent's launcher now refuses to run when it cannot remove itself, and the task's start fails with an error in the log.
- When `serverOnlyEnvironment` lists one of git's numbered variables, such as `GIT_CONFIG_VALUE_0`, that setting is left out for everything the server starts and the others are numbered again. Leaving out one variable alone would make git refuse to run.
- The notification and the page notice of a new login now end with the device's ID, such as "(ID 3f2a9c1b)", and **Settings** shows the same ID and login time beside each logged-in browser. The time is on the clock of the devices logged in before, never one the new device reported. Settings that is open lists a new browser at once.
- A login now counts as told of only when the notification is queued for every phone, each browser's push service has taken it or refused it for good, and at least one device has it. Until then it is tried again for a day, and a restart of the server at any moment, however long it was down, no longer loses it. The same notice can come twice, the second in the place of the first. Each device is told of the logins it was logged in for: one in a batch of new logins hears of those after it, and one logged out hears nothing of later logins. A browser that logs in again with the same push subscription hears of the logins made since its older login, except those made while it was logged out, and its page shows them. A device hears of two logins in the order they were made.
- A login that nobody could be told of does not count as told of. It is looked for again every hour, and the next browser or app you log in shows it, even though that login came later. So a user who was logged out just after someone else logged in hears of it on logging in again. The second device of a new server shows the first one's login for the same reason.
- A push service has 20 seconds to take a notification, and one that never finishes its answer no longer holds up the other devices. The server sends no more than eight notifications at once. One whose name leads to a private address, as a DNS blocker or a captive portal can make it, is tried again.
- The migrations add columns to `devices`, and one marks the devices already there as told of, except those that logged in during the last hour the server you are replacing ran, however long it was then stopped. It may have been stopped before it told of those, so you can get a notification about a login you already know of.
- A notification of several logins names the first three by ID and says how many more there are. The time of a login stays on the clock it was first told on, even when a browser later reports another time zone.
- A login notice counts as seen only when a page of the device has had it on screen, so one that arrived while the page was in the background, or that another message replaced there, comes up again on the next page.
- The server refuses a push subscription whose key cannot be used, and a browser's subscription moves to another device only when that device gives the same keys. One subscription that cannot be sent to no longer stops the others. When the server has refused a browser's subscription, **Settings** on that browser says so and offers to turn notifications on again.
- The server posts notifications only to push services on the public internet, over HTTPS on the usual port, and follows no redirect. The browser makers' services are all of that kind. A push service of your own on a private address no longer works.
- Build and install the Android app again (version 0.3.2) to have it show a notification of its own when another browser logs the phone out. Android then lists a new notification category for the app, "Logins", which this and the notices of new logins use. An older app still works as before.

## 23 December 2026: messages between tasks

- Tasks can now message each other once Joseph has linked them, as [Tasks that message each other](using.md#tasks-that-message-each-other) describes. This is phase 1 of [the messaging plan](inter-session-messaging-plan.md). Three tables are new, `session_links`, `message_chains` and `messages`, and the migration makes them at the next start.
- Workers have two new tools, `send_message` and `list_peers`. Joseph has `link_tasks`, `unlink_tasks`, `resume_chain` and `end_chain`, and `start_task` takes `peers` and `peer_purpose`. Agents started before the update get the new tools and instructions at their next start; Joseph gets them in its next conversation.
- `AGENTS.md` takes `limits:` and `links.across_repositories` ([Delegation policy](configuration.md#delegation-policy-agentsmd)). Left out, the defaults apply, and links between tasks on different repositories are off. Nothing needs doing.
- Any text that imitates the server's `<joseph-message>` envelope is now escaped in every input, as `<joseph-attachments>` already was. In a peer's message, every tag that begins `joseph-` is escaped.
- The limits count over each link as well as each chain, and a message that is no reply carries on the chain of the link's latest message while that message is less than 30 minutes old (`limits.chain_join_window`), so two tasks cannot get round the limits by starting new chains. While one chain is paused, every new message between the two tasks waits for Joseph, and when Joseph resumes or ends it the waiting messages go in order, each checked against the limits again, so a backlog that breaks one pauses its chain again.
- A task that waited for its peer past `limits.peer_reply_wait`, counted from when its question reached the peer, is marked `peer_no_reply` and counts as needing a look, as does a task with a paused chain. With `peer_reply_wait: 0` a task does not wait for a reply at all.

## 23 December 2026: workspaces whose folders have gone

- A task's scratch area or worktree whose folder was removed by something other than the server, such as an agent running `git worktree remove` to take its branch, used to stay listed until the task's archive grace period ended. The server now looks for such folders a minute after it starts and at every hourly sweep, marks the workspace removed, prunes git's record of a worktree and notes it in the task's log. The archived task's card then says its files have been removed. A workspace that a task still open is using is left alone, and so is one whose parent folder has gone too, since its disk may only be unmounted. Nothing needs doing: the first start after the update puts right the rows left over from before.
- The Nix build has a new version of a dependency, Mint 1.12.1, so a host that pins the flake builds the release's dependencies again.

## 21 December 2026: open a workspace in a terminal

- Each row of the workspaces overlay has a terminal button beside the VS Code one, **Open in terminal**. It copies an SSH command that opens a shell in that folder, for you to paste into your own terminal (see [Opening a workspace in a terminal](using.md#opening-a-workspace-in-a-terminal)).
- The NixOS module sets `JOSEPH_SSH_DESTINATION` from the new option `services.joseph.sshDestination`. Left unset, the option's default is `${cfg.user}@${cfg.host}`, the service's user at `services.joseph.host`. A host that runs the service as the account you log in with, such as `user = "alice"` and `host = "joseph.example"`, gets `alice@joseph.example` and needs no change. With the default `joseph` user, the command logs in only if your SSH key is in that account's `authorized_keys`: set `services.joseph.sshDestination`, such as `"alice@server.example"`, to log in as yourself or under another host name.

## 21 December 2026: permission notifications say only what kind of tool

- The notification for a permission request, on the phone and in the browser, could show a password or a token in full, in a value, a field's name, an MCP tool's name or a Copilot prompt's title. Its text is now the server's own words and nothing from the request: what the tool is for, as "It wants to run a shell command." or "It wants to edit a file.", "It wants to use Joseph's complete_task tool." for one of Joseph's tools, "It wants to use a tool." for any tool the server does not know, an MCP server's tools among them, and "It is waiting at a permission prompt." for Copilot. The title still names the task. The command, the file and the rest are on the request's card, as before.
- When the server starts, it gives every permission notification that a phone has not yet acknowledged the words "It wants to use a tool.", so a phone that was away does not get the old text when it connects again. Nothing needs doing on the server.
- Two copies of the old text can remain. A notification already on a phone or in a browser stays until it is cleared, and one sent to a browser through its push service before the update can still arrive for up to a day, since a push service keeps a message that long and the server cannot take it back. If a task asked with a credential in the day before the update, clear that notification on each device.

## 19 December 2026: notifications from MQTT

- The server can connect to an MQTT broker on the same machine and send a notification when NUT reports a change in the UPS. Nothing changes until you set `services.joseph.subscriptions` and write a subscription file: see [Connecting to an MQTT broker](setup.md#connecting-to-an-mqtt-broker) and [Notifications from MQTT](using.md#notifications-from-mqtt).
- The vault has a new folder, `subscriptions/`, and the database three new tables, `subscription_states`, `subscription_held` and `subscription_sent`, which the server makes when it starts.
- The Nix build has a new dependency, `tortoise311`, so a host that pins the flake builds the release's dependencies again.

## 19 December 2026: push-to-talk off until you choose a key, and fixes to the reload after an update

- Push-to-talk is off on a device until you choose its key under "Push-to-talk on this device" in the settings. A device that used the old default (Right Option on a Mac, Right Control elsewhere, Volume down in the app) without choosing it has push-to-talk off after the update: choose the key once to have it back. The list marks that key "(suggested)". A key you chose before is kept.
- A right-hand modifier chosen for push-to-talk counts only once it has been held alone for a quarter of a second, so Right Control+C and other shortcuts with it work as before.
- While Right Control is held for push-to-talk, Shift+Enter in the message box is a new line again. It sent the message before.
- Push-to-talk does nothing while a dialog, an overlay or the phone's menu is open over the page, and the Android app's presses are ignored while the settings wait for a key or once another key is chosen. The app's keys are offered only where the app could give the page its bridge. A right-hand modifier pressed while another modifier, such as Shift, is already held is a shortcut, and choosing Off now holds after a reload even when the browser could not store it.
- Build and install the Android app again (version 0.3.1) so that its presses name the key: a press of the volume key you had chosen a moment before switching to the other one is then ignored. An older app still works as before.
- The reload after an update now keeps what you typed on a task's page as well as on the dashboard, and each tab gets back its own text, where before a reload could bring back what another tab typed. Files chosen and not yet sent are still lost. The reload keeps the part of the address after `#`, even one added after the page was loaded, adds no second entry for the page to the browser's history, and a page that still gets the old files after its reload is not reloaded again.
- At this update only, a page left open across it is not reloaded at once, because its script could not keep the text in a task's message box or tell one tab's text from another's. It reloads when you go to another page, or you can reload it yourself once you have sent what you typed. Until then it runs the script it had.

## 18 December 2026: a task's question is reported once

- A task that asks the same question again before anyone has answered it no longer sends Joseph a second report, so you see the question once. If the first report never reached Joseph, as when the conversation was reset in between, the repeat is passed on to the new conversation. A different question asked while one is open is passed on as replacing the earlier one. Workers started after the update are also told that a question stays open while they do other work.
- Each new conversation of Joseph's is told of every question a task is still waiting to have answered, so a question whose report went nowhere is not lost and the task need not ask again.
- Press **Reset conversation** once the server is back, so that Joseph's instructions say what a replacing question means. The new conversation is then told of each open question once.
- One question can reach Joseph twice, once only: a question a task had open when you updated, which the task asks again before you reset the conversation. The report sent before the update had no key to match the new one against.
- The update changes an index on the inputs table, which the server does when it starts. An idempotency key now belongs to its sender, so a new conversation of Joseph's sending with a key an earlier conversation used sends a new message.

## 17 December 2026: links from the Android app open in the browser

- In the Android app, a link to a task's files (a page, PDF or video an agent made, under `/files/`) now opens in the phone's browser, as links to other sites already did, and an `intent:` link opens the app it names. The browser needs its own login to Joseph the first time: log in there, then press the link again. Download links still save the file in the app. Build and install the app again to get this.

## 17 December 2026: push-to-talk keys a MacBook has, and pages that reload after an update

- Push-to-talk's default key is now Right Option on a Mac, Right Control on other computers and Volume down in the Android app. F13, which no MacBook has, is still in the list. A key chosen before is kept.
- A page left open across an update now reloads itself when it reconnects, so it runs the new JavaScript (`JosephWeb.StalePage`). Before, such a page drew the new settings with the old script, and the push-to-talk list stayed empty. What you typed in the message box is kept.

## 17 December 2026: push-to-talk from a key

- With dictation on, holding F13 dictates into the message box and letting go stops it, on every device. To use another key, or to turn it off on a device, see "Push-to-talk on this device" in the settings and [Push-to-talk from a key or a button](dictation.md#push-to-talk-from-a-key-or-a-button). Nothing needs doing on the server.
- The volume keys and a wired headset's button need the Android app built and installed again, at version 0.3.0 or later. An older app shows the page's keys only.

## 16 December 2026: OpenCode

This version adds OpenCode as a fourth harness, `opencode`.

- Nothing to migrate. OpenCode is offered when the server finds `opencode` on its `PATH` as it starts, or when `services.joseph.opencode.package` is set (`pkgs.opencode`). Set `services.joseph.opencode.enable = false;` to leave it out. See [OpenCode](harnesses.md#opencode).
- Before using it, sign in to at least one model provider as the user the server runs as, with `opencode auth login`. Any provider OpenCode supports will do. `opencode auth list` shows what it is signed in to.
- Models are named `provider/model`, as OpenCode names them, and effort levels are the models' variants (see [Harness, model and effort](using.md#harness-model-and-effort)). The options `opencode.models`, `opencode.efforts`, `opencode.permissions` (`auto` by default, or `ask`) and `opencode.blockForcePush` are in [configuration.md](configuration.md).
- The usage panel has no figures for OpenCode.
- Press **Reset conversation** once the server is back, so that Joseph's instructions list the new harness and its models.

## 15 December 2026: workspace icons

- A repository or a named workspace can have an icon, shown at the top left of its tasks' cards and pages and in the workspaces overlay. See [Workspace icons](using.md#workspace-icons).
- About ten seconds after the update starts the server, it looks for the favicon of every listed repository and named workspace and keeps what it finds in a new table, `workspace_icons`. Nothing needs doing. To change or take away an icon, ask Joseph.

## 15 December 2026: the Schedules page is now the schedules overlay

PR #214.

- The Schedules page is gone. The clock in the header (Schedules in the menu on a phone) opens the schedules overlay as before, and a schedule in it now opens to show everything in its file, the whole brief included, with buttons to pause, resume and delete it. Delete asks first.
- `/schedules` leads to the overlay, and an old link to one schedule (`/schedules#schedule-<id>`) opens that schedule.
- The time zone picker and the Lane box are gone. To move a schedule to another zone or lane, ask Joseph, or edit the file. A schedule's zone is shown only when it is not your browser's.
- Nothing needs doing.

## 15 December 2026: the Memory page is now the Memory overlay

PR #212.

- The light bulb in the header lists what Joseph remembers, as before. Choosing a memory now opens it in the overlay, where you can edit or delete it. The `/memory` page has gone, and its old addresses, bookmarks included, open the overlay on the same memory.
- Importing a Claude Code memory folder has no button any more.
- Back, Esc and the arrow beside the title go from a memory to the list before they close the overlay. In the Android app, Back does the same.

## 15 December 2026: overlays keep above the keyboard

PR #211.

- On a phone, an overlay with a field in it (Settings now, more later) moves up to sit on the on-screen keyboard while you type, and the field stays in view. Nothing needs doing.

## 15 December 2026: Joseph spares the plans' allowances

Joseph's built-in instructions now carry rules that keep a plan from running out: continue a session only for a direct follow-up, keep messages short, check `get_usage` before heavy work and step down one level when a weekly window is ahead of an even pace, keep a retry's model and effort, and review in at most two rounds. They apply to every install and need no step. Rules in your `AGENTS.md` come after them and win where they differ. The starter template no longer says to prefer continuing a session, but an `AGENTS.md` you already have is not touched.

## 15 December 2026: Claude Code sessions compact at about 200k tokens

- The NixOS module has a new option, `services.joseph.claude.autoCompactWindow`, `233000` by default. It sets `CLAUDE_CODE_AUTO_COMPACT_WINDOW` for the service and for its tmux server, so Claude Code sessions compact at about 200000 tokens. Claude Code 2.1.331 had them running to 967000 on Opus 5.5 and Haiku 5.5.
- Rebuild and switch. Tasks started afterwards get the window; running tasks and Joseph's current session keep theirs until they restart.
- To keep Claude Code's own choice, set `services.joseph.claude.autoCompactWindow = null;`. A `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in `services.joseph.environment` still wins over the option, so an existing line there keeps working and can be dropped if its value is the one you want. See [Compaction of Claude Code sessions](configuration.md#compaction-of-claude-code-sessions).

## 15 December 2026: dictation's second pass uses the right context

- The correction pass reads recent messages from the task you are dictating into, not always from Joseph's conversation, and the names of open tasks are terms it can match. Transcript and candidate words are escaped in its prompt.
- Workspaces can have a dictation glossary of their own (`dictation/workspaces/<name>.md` in the vault), and terms are harvested from a workspace's README, CLAUDE.md and AGENTS.md. See [Workspace terms](dictation.md#workspace-terms). No step is needed.
- A short note shows when the correction pass fell back, and each pass sends telemetry. No step is needed.

## 15 December 2026: Joseph's tools give shorter answers

- Joseph's most used tools give back less, so its context fills more slowly and each of its turns uses less of the plan: `notify_user` gives the message's number and topics only, `start_task`, `cancel_task` and `archive_task` a short summary of the task, and `list_tasks` a short line for each task unless Joseph asks for `full`. `list_schedules` gives the start of each prompt, and the new `get_schedule` gives one schedule whole (see [Short results](design-spec.md#mcp-interface)).
- Reports from tasks reach Joseph as JSON on one line, without the fields that are empty.
- Nothing to do. A conversation that was open before the update has the old instructions until it is reset, and it copes, since every answer still names what it gives; reset it to give Joseph the new instructions.
- The web app and the Android app read none of this and are unchanged.

## 15 December 2026: memory no longer imports from Claude Code

The **Import from Claude Code** section is gone from the **Memory** page. Memories already imported stay where they are, and their `source: imported` still validates. Nothing needs doing.

## 15 December 2026: the conversation is drawn a hundred messages at a time

PR #204.

- The dashboard draws the latest hundred messages of the conversation, and of a topic or a task when one is in view, and loads the hundred before them as you scroll up or press **Earlier messages** (see [Tell Joseph what to do](using.md#tell-joseph-what-to-do)). A long conversation now opens as fast as a short one.
- Your browser's find-in-page no longer reaches the whole conversation, only the messages that are loaded. The search in the **History** overlay covers all of it.
- The scroll bar shows your place in what is loaded, not in the whole conversation.
- A reload, or a page that reconnects after a long time away, goes back to the latest hundred.
- The History page is as it was: it already read a conversation in windows.

## 15 December 2026: Joseph can ask the phone where it is

PR #196.

- It is off until you turn it on. Build and install the app again, then in the app open **Settings**, **This phone**, **Let Joseph ask**, answer the app's question and Android's, and choose **Allow all the time** on the page Android opens (see [Where the phone is](android.md#where-the-phone-is)).
- The phone shows a notification each time its location is read, and gives no location when it cannot show one. The same section says how often it can be asked and where copies of an answer end up.

## 15 December 2026: the phone tells the server where adb is

PR #194.

- Build and install the app again. With the phone connected, `joseph phone adb-connect` on the server's machine connects adb with nobody looking the address up, and `joseph phone adb-address` prints the address (see [adb to the phone](android.md#adb-to-the-phone)).
- Pair the server's adb with the phone once by hand, and turn on **Disable adb authorisation timeout** in the phone's Developer options.
- The server takes an address only when the tailnet lists it as an Android node's, so the service has to be able to run `tailscale status --json`. Where it cannot, name the phone's addresses in `JOSEPH_PHONE_ADDRESSES` (see [Environment variables](configuration.md#environment-variables)), or no address is taken.
- Joseph is not told of the commands by this update. A line in its memory or in `AGENTS.md` tells it.

## 15 December 2026: notifications in the Android app

PR #191.

- Build and install the app again, and connect the phone if it is not connected (the note below). With the phone connected, notifications are on, and **Notifications on this device** in the app's settings has **Send a test** and **Turn off**.
- They arrive over the app's own connection, with no push service. One sent while the phone could not reach the server arrives when it can again, unless it has waited more than a day.
- A notification on the phone clears itself once the conversation has been read on any device, or the decision has been made. A browser's notification is cleared only by a page on that same device.
- The notice of a new login (two notes below) reaches a connected app as a notification too, and stays until it is dismissed.

## 15 December 2026: the Android app keeps a connection of its own

PR #189.

The Android app can keep a connection to the server open while it is closed. Nothing uses the connection yet: notifications, and the address adb is reached at, are to travel over it. A server nobody uses the Android app with needs nothing.

- Build and install the app again. The connection is in the app's own code, which an older build does not have, and an older build shows no **This phone** section.
- In the app, open **Settings**, find **This phone** and press **Connect this phone** (see [Connecting the phone](android.md#connecting-the-phone)).
- The app has to be built with an address the server knows as its own (`url`, or one listed in `origins`), because it signs that address when it connects.
- A proxy in front of the server has to pass the websocket at `/app/socket`. One that already passes websockets on every path needs no change.

## 15 December 2026: agents lose the server's environment, and new logins are announced

- An agent no longer gets the server's own environment variables: every `JOSEPH_*`, `PHX_*` and `RELEASE_*` variable, `SECRET_KEY_BASE`, `DATABASE_PATH`, `PORT` and the others listed in [What agents get of the environment](configuration.md#what-agents-get-of-the-environment). It still gets `JOSEPH_MCP_SOCKET`, `JOSEPH_MCP_TOKEN`, `JOSEPH_FILES_DIR` and `JOSEPH_FILES_URL`, and everything of yours, such as `DOCKER_HOST` and the toolchain variables. If a script of yours read one of the server's variables inside a task (`JOSEPH_URL`, `JOSEPH_REPOS`, `PORT`), it now finds it unset. A variable you set for tasks must not have a name that begins `JOSEPH_`, `PHX_` or `RELEASE_`.
- Nothing needs doing at the update. Agents started from then on are clean, including those started by a tmux server from before it, which still holds the old environment: the server takes its own variables out of what that tmux server hands on when it starts, and each agent's launcher removes them again. Agents that were already running keep the environment they were started with until they end. The old tmux server's own process holds the variables until it exits, which it does at a reboot or once no agent is left in it.
- If your host copies `services.joseph.environment` into the running tmux server when the service starts, as a way to give new variables to tasks without a reboot, that still works and needs no change.
- Each new login is announced to the devices already logged in, by notification and on open pages: see [When a new device logs in](using.md#when-a-new-device-logs-in). **Settings** now says "with a login code" for a device that logged in with the short code. Nothing recorded which of the two a device from before the update used, so a migration marks those as "with a login link or code".
- A browser with notifications turned on now files its subscription under the device it is logged in as each time it loads a page. One that had lost its cookie and logged in again was still being sent notifications under its old, forgotten device.

## 14 December 2026: the worktrees folder and the direct lane in the listed checkout

PR #179.

This version makes each new task worktree at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>` in place of `<paths.workspaces>/<repo>/<branch>-<id>`, and runs the direct lane in the listed checkout itself instead of a clone at `<paths.workspaces>/<repo>/direct`.

- Nothing moves when the server starts, and no database migration is needed. Worktrees made before keep working where they are, from the path the server stored for each.
- To move them, stop the service and run `Joseph.Workspaces.Layout.relocate/0` in a copy of the release that has the service's environment. It cannot be sent to the running server: the installed service is not a node (`RELEASE_DISTRIBUTION=none`), so `joseph rpc` has nothing to reach. Nor may it run in a second copy of the release while the server is up, because the lock on each workspace is held inside the server and a second copy would not see it.

  By hand, as the user the service runs as:

  1. Look first, which changes nothing and may run while the server is up. `pending/0` needs the database alone:

     ```sh
     joseph-release eval '{:ok, _} = Application.ensure_all_started(:ecto_sqlite3); {:ok, _} = Joseph.Repo.start_link(); IO.inspect(Joseph.Workspaces.Layout.pending(), limit: :infinity)'
     ```

     `joseph-release` is beside the `joseph` command in the package (`$(dirname "$JOSEPH_CLI")/joseph-release` in the unit's environment). Give it the unit's `Environment=` settings (`systemctl show joseph -p Environment`) and `SECRET_KEY_BASE` and `RELEASE_COOKIE` from the files of those names in the state directory, leave `PHX_SERVER` out, and set `JOSEPH_COORDINATOR=0` and a `RELEASE_TMP` of its own.
  2. Stop the service (`sudo systemctl stop joseph`). The agents keep running in tmux, and a worktree with a task that is not finished is skipped.
  3. Copy the database.
  4. Run `relocate/0` the same way. It notes each move in the logs of the sessions that used the worktree, so the expression has to start what a session's log is written through as well as the database: `Joseph.Repo`, `Joseph.PubSub`, `Joseph.Sessions.Registry`, `Joseph.Sessions.TaskSupervisor`, `Joseph.Sessions.CrashBudget` (after `Joseph.Sessions.CrashBudget.create_table/0`) and `Joseph.Sessions.Supervisor`. Start nothing else of the application, and never `Joseph.Sessions.Resumer`, which would start the processes of the tasks that are running. The moduledoc of `Joseph.Workspaces.Layout` lists the same.
  5. Rename anything kept by the old paths, such as Claude Code's folder for each working directory under `~/.claude/projects/`, from the `from` and `to` of each move in the answer.
  6. Start the service and check `/health`.

  A host can wrap these steps in a script. The one for the host this was written on is described in that host's own README, not here.

  `relocate` runs `git worktree move` for each worktree in the old place and records the new path. It skips, and says why, a worktree a task is still working in (run it again later), one whose directory has gone, one git refuses to move (a locked worktree, or one with submodules) and one whose new place is taken. It also points each repository's direct lane at the listed checkout, unless its old clone holds work that exists nowhere else or a task is working there. Running it again does no harm. Its answer lists each move `from` and `to`, which you need to rename anything kept by the old path, such as Claude Code's own folders for each working directory under `~/.claude/projects/`. `pending/0` gives the same answer with nothing changed.
- The old `direct` clone is never deleted by the server. Once `relocate` (or the next task on the direct lane) has pointed the lane at the listed checkout, delete the folder yourself. If it holds work, the next task on the direct lane fails and says so, as for any checkout that is not as a finished task leaves it.
- Under `direct` and `mixed`, keep the listed checkout on its default branch and clean, since tasks on the direct lane now work there (see [The direct lane](configuration.md#the-direct-lane)).
- Press **Reset conversation** once the server is back, so that Joseph's instructions describe the direct lane as it is now.

## 13 December 2026: a task's events and notifications are masked

PR #172.

This version fixes what a security review of the masking found. Nothing to configure.

- Joseph's `get_task` now masks a task's events as it reads them, gives 100 at most, and masks a task's name and an artefact's summary wherever its tools show them. A task is still given its brief as Joseph wrote it.
- More secrets are found: a token before a full stop, a comma, a bracket, Markdown (underscores too) or the rest of an address; Claude Code's OAuth tokens and Tailscale keys; `**Password**:` and other Markdown round a name, and a `### Password` heading with the value under it; no-break spaces and full-width colons; `pw`, `pwd`, `PASS` and `DB_PASS`; cookies; a token as the user of an address; `?sig=`, `?code=`, `;jsessionid=` and other secrets in an address's query; the passwords given to `mysql`, `sshpass`, `docker login`, `redis-cli`, `mongosh`, `7z`, `zip`, `ldapsearch`, `openssl`, `smbclient` and `curl -b`; and a password in a Markdown table.
- Fewer ordinary texts are masked: test results and folders (`PASS: test/x_test.exs`, `Pass: 2314`, `PWD=/home/...`), an address's ordinary query (`?key=value`), a type in a table (`VARCHAR(255)`), `Set-Cookie: SameSite=Lax`, a session's ID, and a task named "Fix the token: refresh on expiry".
- What a task wrote when it stopped without a report, and the error of a turn that failed, are masked before Joseph sees them, and so is a schedule's prompt in Joseph's schedule tools.
- The rules and the code that applies them changed, so the server masks the history again in the background when it starts, newest conversation first. On a database of a few thousand messages that takes a few seconds; until a message has its new copy, Joseph's tools show `[not yet checked for secrets]` in its place. From now on any change to that code masks the history again by itself.
- A notification's text is masked before it is sent, and a message that cannot be checked in time arrives as "New message from Joseph". The end of a task's screen in a report of a prompt it waits at, or of a quiet turn, is masked before Joseph sees it, and so are the recent messages the dictation checker's model is given.

## 12 December 2026: the history is masked when it is written

PRs #137 and #142.

This version masks each message of Joseph's conversations once, as it is written, and Joseph's history tools read only those masked copies. The rules are the gitleaks set and a few of the server's own (see [What a task did](using.md#what-a-task-did) for what counts as a secret).

- A database migration runs by itself when the server starts. It adds the table `event_masks`, empty. The server then masks the conversations already kept, in the background, newest first, which takes a few seconds for a database of tens of megabytes. Until a message has its masked copy, Joseph's tools show `[not yet checked for secrets]` in its place and searches leave it out.
- The **History** page shows every message as it was written, as before, but its search now matches the masked text, as Joseph's does, so a word that is only inside a secret is not found there either.
- Nothing to configure. A later update that changes the rules masks the history again the same way.

## 12 December 2026: widgets and the grouped task list

PRs #116 and #117 for widgets, with the phases that followed them.

This version adds widgets (see [Widgets](using.md#widgets)), grouping of the task list by status, and the notice of waiting tasks on other pages.

- Nothing to migrate in the database. The widgets are files in a new folder of the vault, `widgets/`, which the server makes when Joseph first writes one, and they are backed up with the rest of the vault. Their limits can be changed through `environment` (see [Widgets](using.md#widgets)).
- Press **Reset conversation** once the server is back, so that Joseph's instructions say how to build and look after widgets. Its new tools appear when its bridge reconnects, but without those instructions.
- The task list no longer lifts tasks that wait for you from other pages above the page you are reading. It keeps its order, and a notice says where they are (see [Tell Joseph what to do](using.md#tell-joseph-what-to-do)).

## 12 December 2026: archive clean-ups finish, and conversations are numbered

PRs #111 and #112.

This version fixes the clean-up of archived tasks that came with the history of conversations, and numbers the conversations.

- Three database migrations run by themselves when the server starts. The first adds `files_removed_at` to sessions, and sets it for archived tasks whose scratch area or worktree is gone, or whose workspace is never removed. The first sweep, within the hour, retries every other task marked as cleaned up: it removes what nothing else uses and has no uncommitted work, and leaves the rest. Among those are worktrees the version before the grace period kept, which the update to the history version marked as cleaned up, and the directories that tasks with no workspace started in, which the old clean-up could leave behind. The second adds `branch` to sessions, the task branch each task asked for, and fills it in from its worktree. The third numbers Joseph's conversations in the order they began; from then on each new one gets the next number when it is made, which the **History** page and Joseph's tools go by.
- If an older version left two of Joseph's conversations open, the server ends all but the newest, the one in use, when it starts.
- A completed, failed, cancelled or archived task can no longer use its tools, apart from repeating the call that finished it. Nothing to do.

## 11 December 2026: GitHub Copilot

PR #109.

This version adds GitHub Copilot CLI as a third harness, `copilot`.

- Nothing to migrate. Copilot is offered when the server finds `copilot` on its `PATH` as it starts, which on NixOS includes the system profile (`environment.systemPackages = [ pkgs.github-copilot-cli ];`), or set `services.joseph.copilot.package`. It must be signed in as the user the server runs as, by `copilot login` or a `gh` sign-in. Set `services.joseph.copilot.enable = false;` to leave it out. See [GitHub Copilot](harnesses.md#github-copilot).
- Press **Reset conversation** once the server is back, so that Joseph's instructions list the new harness and its models.

## 11 December 2026: the history of conversations and the archive grace period

PRs #106 and #107.

This version adds the **History** page and Joseph's tools for reading earlier conversations, and keeps an archived task's files for a while (see [Archived tasks](using.md#archived-tasks)).

- A database migration runs by itself when the server starts. It adds `cleaned_up_at` to sessions and marks every task archived before the update as cleaned up, since their files were removed when they were archived.
- From now on an archived task's scratch area or worktree is kept for 7 days, so the workspaces take more room than before. Set **Archived tasks** under **Settings** to 0 to have them removed at archive, as before.
- Conversations from before the update are on the **History** page too, since the server never deleted them.
- Press **Reset conversation** once the server is back, so that Joseph's instructions say how to read earlier conversations. Its new tools appear when its bridge reconnects, but without those instructions.

## 11 December 2026: memory

PR #86.

This version gives Joseph a memory (see [Memory](using.md#memory)).

- Nothing to migrate in the database. The memory is files in the vault, in two new folders, `coordinator/` and `repos/`, which the server makes as it first writes them. They are backed up with the rest of the vault.
- Memory is on from the start.
- Press **Reset conversation** once the server is back, so that Joseph's agent is started with the memory rules and the index, and with Claude Code's own auto memory off.
- Workers started before the update have no memory tool and no repository memory until they finish.

## 11 December 2026: Codex

PR #82.

This version adds OpenAI's Codex CLI as a second harness, and a choice of harness under **Settings**.

- A database migration runs by itself when the server starts. It moves the model and effort saved under **Settings** to Claude Code's own keys, since each harness now keeps its own.
- Codex is offered when the server finds `codex` on its `PATH` as it starts, which on NixOS includes the system profile. Log it in once as the user the server runs as with `codex login`, or set `services.joseph.codex.enable = false;` to leave it out. See [Codex](harnesses.md#codex).
- Press **Reset conversation** once the server is back, so that Joseph's instructions list the new harness and its models.

## 9 December 2026: progress notes, reactions, the task filter, search and attachments

PRs #34, #36, #39, #40, #41 and #44, with the bridge that reconnects from PR #10.

This version adds progress notes, emoji reactions, filtering the conversation by task, task search, attachments and the elapsed time of tasks. Before and after the update:

- Three database migrations run by themselves when the server starts: `started_at` and `ended_at` on sessions (filled in for older sessions from their logs), `progress` on sessions, and the `attachments` table. Back up the database first if you want a way back.
- Attachments are kept in a new directory, `paths.uploads` (`/var/lib/joseph/uploads` by default, `JOSEPH_UPLOADS_DIR` without NixOS). The service makes it at start. It is not in the vault, so add it to your backups if you want attachments kept, and keep it outside `paths.workspaces`, `paths.scratch` and every repository. Its limits are set through `environment` (see [Attaching files](using.md#attaching-files)).
- `JOSEPH_IDLE_WINDOW` is new and optional: notifications are now held while you use the app on any device.
- Press **Reset conversation** once the server is back. Joseph's agent keeps the instructions it was started with, so only a new conversation learns about reactions, attachments, progress reports and the filter by task. Its tool list is read again when its bridge reconnects, so the new tools appear before that, without the instructions that say how to use them.
- Workers already running keep their old instructions as well, so until they finish nothing tells them when to mark a note as important.
- Agents started before the update keep Claude Code's faster wheel scrolling in the terminal until they are started again (see [The terminal](using.md#the-terminal)).
