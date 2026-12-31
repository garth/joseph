# Harnesses

A harness is the agent program a session runs in. Claude Code is always there. This guide covers what an operator needs to know about the other three, OpenAI's Codex CLI, GitHub Copilot CLI and OpenCode, and where the figures in the usage panel come from. [Harness, model and effort](using.md#harness-model-and-effort) in the user guide says how to choose one, and `docs/architecture/harnesses.md` describes the adapters' code.

## Codex

Where OpenAI's Codex CLI is installed, the server offers it as the harness `codex`, for tasks and for Joseph itself, whether or not anyone has logged in to it. Nothing needs setting up beyond `codex login` as the user the server runs as; until then a session in it waits at Codex's sign-in screen. The flake's NixOS module installs a pinned Codex (`services.joseph.codex.package`); elsewhere, the server looks for `codex` on its `PATH` when it starts, so restart it after installing Codex. Choose it under **Settings**, name it in `AGENTS.md` (`default_harness: codex`, `coordinator.harness: codex`), or ask for it in the conversation: "run this one in codex".

A Codex session runs in its terminal UI in tmux, as a Claude Code one does, and the server passes everything it needs on the command line, so nothing is written to your `~/.codex/config.toml`: the joseph MCP server, whose tools need no approval; hooks that tell the server where turns begin and end and pass on approval requests; the instructions; and that the working directory is trusted. Codex runs hooks it has not been told to trust only when started with `--dangerously-bypass-hook-trust`, so the server starts it that way. That flag also lets hooks in a repository's own `.codex` folder run, as Claude Code runs a repository's hooks.

How a Codex worker differs from a Claude Code one:

- It runs commands in Codex's `workspace-write` sandbox, with network access. It can write to its working directory, its files folder and, in a git worktree, the repository's git folder. Anything more, such as a cache in your home directory, is an approval request, which Codex's automatic reviewer decides (`approvals_reviewer = "auto_review"`), as Claude Code's `auto` mode does. Each review is a request to the model, so it counts against Codex's limits. One that still needs a person comes to the web app as a permission request. Set `codex.sandbox` to `danger-full-access` to run without the sandbox, or `codex.approvalsReviewer` to `user` to decide every request yourself.
- A turn that fails on a plan that does not include the model, or on any other error, is reported as **stopped on an error**, with Codex's kind of error and its message. One that fails on a usage limit [waits for the reset](using.md#a-task-stopped-by-a-usage-limit). Codex's message gives the time without a time zone, so the server takes it from the usage figures. Codex retries some errors itself first, so the report comes once it has given up, a few seconds after the last try.
- Codex has no notification for a prompt in its terminal, so the server reads the screen every few seconds. An approval prompt, the "Trust this folder?" question, Codex's sign-in screen or any other dialog with numbered answers that stays up for two checks in a row shows as **waiting at a prompt**, with the question, within about ten seconds.
- Codex chooses its own ID for a session. Until its first turn starts the session has a provisional one, so a Codex agent that dies before then cannot be resumed and its next message starts a new one.
- Codex calls tools from small scripts it runs with its `exec` tool, so its log shows those scripts.

In the server's own sandbox for tasks ([Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox)) a Codex worker signs in from a folder of its own, not from your `~/.codex` ([Codex's sign-in](setup.md#codexs-sign-in)). It keeps its conversations in the task's own home, and reads your `AGENTS.md`, prompts and skills, and not your `config.toml`. Codex's sandbox still runs inside the server's, with the same settings.

Joseph on Codex runs in the `read-only` sandbox with approvals off, and with Codex's shell, web search, image, browser, app and subagent tools switched off, so its only tools are the server's. Codex still adds any MCP servers in your own `~/.codex/config.toml`, which a Joseph on Claude Code would not have, so keep that file free of servers you do not want Joseph to reach.

## GitHub Copilot

Where GitHub Copilot CLI is installed and signed in, the server offers it as the harness `copilot`, for tasks and for Joseph itself. Copilot uses a `gh` sign-in when it finds one, so on a server where `gh auth status` shows you signed in there is nothing to do; otherwise run `copilot login` as the user the server runs as. On NixOS, `services.joseph.copilot.package = joseph.packages.${system}.github-copilot-cli;` installs it. The server looks for `copilot` on its `PATH` when it starts, so restart it after installing Copilot. Choose it under **Settings**, name it in `AGENTS.md` (`default_harness: copilot`, `coordinator.harness: copilot`), or ask for it in the conversation: "run this one in copilot".

A Copilot session runs in its terminal UI in tmux, as the others do, and nothing is written to your Copilot settings. For each session the server writes, in the session's runtime folder, the joseph MCP server's configuration (passed with `--additional-mcp-config`), a small plugin whose hooks tell the server where turns begin and end (passed with `--plugin-dir`, since Copilot has no flag for the hooks of one session), and the instructions, which Copilot reads from the folder named in `COPILOT_CUSTOM_INSTRUCTIONS_DIRS`. The server chooses the session's ID (`--session-id`), so a Copilot session can be resumed from its first moment. Before each launch it adds the task's own working directory, and nothing above it, to `trustedFolders` in `~/.copilot/config.json` (in `COPILOT_HOME` when that is set), so workers do not wait at "Confirm folder trust", and takes it out again once no open task needs it. It notes the entries it adds in `joseph-trust.json` beside that file and only ever takes those out, so a folder you trusted yourself, or one under it, is left alone. A task in a folder below another task's gets an entry of its own, so it keeps its trust when the other stops. Copilot then also runs the hooks and MCP servers a repository there brings with it, as Claude Code and Codex do. When in doubt the server takes trust away rather than leave it: a `joseph-trust.json` it cannot read whole stops Copilot launches until it is fixed or removed, and a folder it took out that comes back in `config.json` (Copilot writes that file too, and a Copilot that read it earlier can write an old copy back) is taken out again at the next launch or stop, so a task's folder that you trust again by hand loses that entry the same way; trust a folder above it instead. The server replaces `config.json` only while it is still as it was read, and reads it back after, but a change Copilot makes in the moment between can still be lost. Earlier versions trusted the whole workspaces, scratch or named workspaces folder, noted nothing and left it there; the first launch after an upgrade takes those entries out, once, and says so in the log, so if you had trusted one of those folders yourself, trust it again. The session's token goes to Copilot in its environment, from a launcher script only the server's user can read, which deletes itself as the agent starts, and never on a command line; the brief is on Copilot's command line, as it is for Claude Code and Codex, so on a machine shared with other users mount `/proc` with `hidepid=2` if they should not read briefs.

How a Copilot worker differs from a Claude Code one:

- With `copilot.permissions` at `allow-tools`, the default, it runs every tool and reaches any address without asking (`--allow-all-tools --allow-all-urls`). Files are limited to its working directory, the system's temporary folder, its files folder, the folders of the files attached to the messages it has been given and to the one it is started with (not those of a message still waiting in its queue, which may yet be cancelled) and, in a linked git worktree, the worktree's own git folder, when that folder links back to the worktree (not the repository's shared one, and nothing for a checkout made with `--separate-git-dir` or a `.git` file copied from elsewhere). Anything else, such as reading a file under `/etc`, or a file attached to a later message, puts up a prompt, which comes to the web app as a permission request; when you answer it there, the server answers the prompt in the terminal. These limits are Copilot's own checks of the paths a tool names, which GitHub calls heuristic: nothing in the operating system holds a shell command to them, so a worker can still reach whatever the server's user can. Copilot's command sandbox (bubblewrap on Linux) would, but it is set in Copilot's `settings.json` and has not been tried with Joseph; pass `--sandbox` in the adapter's `:args` only after checking it on your machine. Copilot has no automatic reviewer for interactive sessions to match Claude Code's `auto` mode. `allow-all` asks about nothing, and `ask` keeps Copilot's own rules, which ask before most edits and commands, every one of them a permission request in the web app.
- In every mode a Copilot worker is refused a force push, three ways. Copilot's own `--deny-tool` rules refuse a force flag straight after `git push` (they only match the start of a command: `shell(git push -f:*)` refuses `git push -f origin main` but not `git push origin main -f`). A `preToolUse` hook refuses a shell command with `git push` and `--force`, `-f`, `--force-with-lease`, `--force-if-includes`, a `+` refspec or `--no-verify` anywhere after it, or one that mentions `core.hooksPath` or git's `GIT_CONFIG_*` variables; it reads the command as text, so a harmless command that only mentions such a push is refused too, and the worker is told to write that text with a file tool. And the worker's git runs with hooks of the server's (set through `GIT_CONFIG_*` in its environment, with nothing changed in the repository), whose `pre-push` refuses any update that would not fast-forward a branch on the remote (judged from the commits as they are, not as replace refs or grafts in the repository show them), would change a tag or any other ref there that is not a branch, or would delete one, however it was asked for: an alias, a variable, a `+` refspec in the remote's settings. New tags still go through. The repository's own hooks still run after it, including hooks that a `core.hooksPath` set in the server's environment points to. None of this stops a worker that sets out to get round it (by clearing its environment, say, or changing refs with `gh api`); a protected branch on the remote does. The worker is told to push without force, or to ask. `copilot.blockForcePush = false` (`JOSEPH_COPILOT_BLOCK_FORCE_PUSH=0`) turns all three off.
- Copilot's `permissionRequest` hook runs before every tool call, including those its rules would allow, so the server relays a prompt only once Copilot has put it on the screen and announced it with a notification. The relay fails closed: your answer is typed into the terminal only when the screen and Copilot's own session log agree that the dialog is this request's, and anything the server cannot prove is left for you to answer in the task's terminal. The dialog at the bottom of the screen must be drawn whole, in a layout Copilot is known to use, and the log must show Copilot waiting on that one permission and no other. Approval from the web app is for path prompts only: the dialog must name exactly the one path the notification named, on one line, with nothing wrapped, and for a link the target it led to when the request opened (`target`, which the request shows), and the link must still lead there. It is typed only while the dialog's first answer, "Yes" (this once), is the one marked, never "Yes, and remember" or "read files in the listed directory". A path with a space, an invisible character or a box line in it, a prompt for several paths, and a shell command can only be approved in the terminal; refusing them from the web app works, as it does for other permissions. If Copilot's own prompt is back on the screen, you are told the prompt has gone and the request closes; if another dialog is showing, or the answer could not be typed for another reason, the request stays open to try again. A request for a prompt on the screen stays open across a restart of the server unless the task's agent has gone for certain (a check of its terminal that fails does not count), and one nobody answers within a day is refused in the terminal so that the worker is not left waiting. A prompt with no notification, such as "Session in use", is found on the screen within about ten seconds and shows as **waiting at a prompt**.
- A turn that fails on an error is reported as **stopped on an error**, with the error's message. One that fails on a rate limit or a spent allowance [waits for the reset](using.md#a-task-stopped-by-a-usage-limit), which the server takes from the usage figures. Copilot retries some errors itself first, for half a minute or more, so the report comes once it has given up; the server keeps looking for as long as the turn lasts. A failure is reported only for the turn it happened in, never for the message that starts the next one.
- Copilot names the joseph tools `joseph-complete_task` and so on, and its instructions say so.

In the server's sandbox for tasks a Copilot worker differs in four ways:

- It signs in with a token made for Copilot's requests alone ([Copilot's token](setup.md#copilots-token)), never with your GitHub login, and sees neither `gh`'s sign-in nor the accounts in `~/.copilot/config.json`.
- With `allow-tools` it is started with `--allow-all-paths`: the sandbox is what limits its files, so Copilot's own questions about paths are off. With `allow-tools` and `allow-all` it trusts its folder without asking (`COPILOT_ALLOW_ALL`). With `ask` it asks about the folder once, in the terminal, for each task.
- The server's git hooks against a force push are left out, because a sandboxed task has nothing to push with: the server pushes its branch, never with force. The other two refusals stay.
- Your MCP servers for Copilot (`mcp-config.json`) are not inside.

Joseph on Copilot is started with `--available-tools joseph`, which leaves it the server's tools and nothing else, and without Copilot's built-in GitHub MCP server. Copilot's own memory cannot be switched off for one session, so it stays on, though Joseph has no tool to store a memory with.

## OpenCode

Where OpenCode (`opencode`, from opencode.ai) is installed, the server offers it as the harness `opencode`, for tasks and for Joseph itself. It does not check that OpenCode is signed in to a model provider: without one, OpenCode offers only the free models of its own `opencode` provider, and a session has to name one of them to run. Install it for the user the server runs as: on NixOS, `services.joseph.opencode.package = joseph.packages.${system}.opencode;` (or `pkgs.opencode`) puts it on the server's `PATH`, and any other install that does the same will do. Then, as that user, sign in to a provider with `opencode auth login`. OpenCode works with many providers, among them Anthropic, OpenAI, GitHub Copilot, OpenRouter and models you run yourself, and the harness works with whichever you sign in to. `opencode auth list` shows the providers OpenCode is signed in to, and `opencode models` lists the models they offer. The server looks for `opencode` when it starts, so restart it after installing OpenCode. It keeps OpenCode's list of models for six hours, so restart it as well after signing in to another provider if you want that provider's models straight away. Choose it under **Settings**, name it in `AGENTS.md` (`default_harness: opencode`, `coordinator.harness: opencode`), or ask for it in the conversation: "run this one in opencode". Models are named `provider/model`, and effort levels are the models' variants; [Harness, model and effort](using.md#harness-model-and-effort) has the details.

An OpenCode session runs in its terminal UI in tmux, as the others do. It is started with `--standalone`, which runs a private OpenCode server inside the session, so the session has its own environment, plugin and MCP server and never uses an OpenCode service you may have running in the background. Nothing is written to your OpenCode settings: the server passes its own configuration in `OPENCODE_CONFIG_CONTENT`, which OpenCode lays over yours. It holds the joseph MCP server, a small plugin that tells the server where turns begin and end and handles permission questions, the instructions, the model and variant, and the permission rules, and it turns off sharing and OpenCode's updates for the session. Your own settings and plugins still apply underneath. The server chooses the session's ID, `ses_joseph_` followed by the Joseph session's ID, so an OpenCode session can be resumed from its first moment. OpenCode keeps the session in its usual database, so you can open it yourself with `opencode --session <id>`. As with the other harnesses, the session's token reaches OpenCode in its environment, from a launcher script only the server's user can read. The brief is in the plugin's file, which only that user can read either. The plugin sends it, so if the plugin cannot load, nothing goes to any model: the terminal stays at OpenCode's home page, and after about ten minutes Joseph hears that the task has stalled.

An OpenCode session uses one model from start to finish, its subagents, titles and summaries included:

- With a model named, only that model is used, and the server turns off every other provider for the session. If OpenCode does not offer the model, nothing is sent, and the session is **stopped on an error** that names the model and says what to check. A model your OpenCode settings give another agent (`agents.explore.model`, say) is not used in a Joseph session. If you choose another model or effort in the session's terminal, the next message goes to the session's own again.
- A message you send to a task waits until OpenCode has taken the one the task was started or resumed with. If the server's plugin does not load, messages go on waiting and the task's page says why. Don't type into the terminal then, because without the plugin nothing keeps what you type to the task's model.
- With no model named, the session takes the default in your OpenCode settings: the `model` of the agent it runs (`build`, or your `default_agent`), or else `model`. If you have set neither, a new session takes the first model of a provider you have set up or signed in to, and a resumed one keeps the model it had, or stops on an error if OpenCode no longer offers it.
- OpenCode's own free models, which it runs at opencode.ai, are used only when Joseph or **Settings** names one, such as `opencode/big-pickle`. A session with no model named never takes one, even if it is the default in your OpenCode settings: it stops on an error that says so.
- An effort level the model does not have is left out.
- `github-copilot/auto` leaves the choice to GitHub Copilot, and the task's page shows the model it picked. The title is then written by one of Copilot's small models.

Two things are outside this. OpenCode's tools for making images and videos (`generate_image`, `generate_video`) choose a model of their own, so with a model named they are held to that model's provider, and with none they can use any provider you have set up. Policies in your own OpenCode settings also outrank the ones the server adds, so a policy of yours that allows another provider turns it on again, for those tools only.

How an OpenCode worker differs from a Claude Code one:

- With `opencode.permissions` at `auto`, the default, it is started with `--auto`, which allows whatever OpenCode's own rules do not refuse. Those rules refuse almost nothing, and there is no sandbox and no check on paths, so a worker can reach whatever the server's user can. `ask` keeps OpenCode's own rules, and each question they raise comes to the web app as a permission request. The plugin waits for your answer and gives it to OpenCode, so nothing is typed into the terminal.
- In both modes an OpenCode worker is refused a force push, two of the three ways a Copilot worker is: the plugin runs the same check as Copilot's `preToolUse` hook on each shell command (and refuses the command if the check cannot run), and the worker's git runs with the same hooks of the server's, set through `GIT_CONFIG_*` in its environment. The Copilot section above says what they catch and what they miss. `opencode.blockForcePush = false` (`JOSEPH_OPENCODE_BLOCK_FORCE_PUSH=0`) turns both off.
- Every agent is refused OpenCode's `question` tool, since nobody sits at the terminal to answer it, so a worker asks with the server's `request_input`.
- A turn that fails on a rate limit or any other error is reported as **stopped on an error**, with OpenCode's kind of error and its message. OpenCode names a limit after its provider, and the server knows none of those names, so an OpenCode task does not wait for a reset by itself.
- When a message gets no answer from the terminal, the other harnesses can report it themselves and the question goes away. OpenCode does not report the text, so you are always asked.
- OpenCode takes a message typed while it works and gives it to the agent in the same turn. The server types one in only while the composer is empty; otherwise the message waits for the end of the turn. Before typing a message it clears any text OpenCode has left in the composer, which it can do after a failed turn.
- A "Permission required" dialog that stays on the screen shows as **waiting at a prompt**.
- OpenCode names the joseph tools `joseph_complete_task` and so on, and its instructions say so.
- It does not get your personal Claude Code files, `~/.claude/CLAUDE.md` and `~/.claude/skills`, which OpenCode by itself reads and sends to your model provider. [Which rules and skills an OpenCode worker reads](#which-rules-and-skills-an-opencode-worker-reads) says what it does get.

Joseph on OpenCode has rules that refuse every tool but the server's, which takes the others out of its list. OpenCode 2.3.0 still lists its `skill` tool, but refuses every call to it. Joseph's agent reads no `CLAUDE.md` and no Claude Code skills, a project's included.

### Which rules and skills an OpenCode worker reads

The server starts every OpenCode session with `OPENCODE_DISABLE_CLAUDE_CODE=1`, which turns off all of Claude Code's files, and then names the project's own again for a worker. A worker's model provider is sent:

- the project's `CLAUDE.md` and `AGENTS.md`, both of them when a project has both
- the names and descriptions of the skills in the project's `.claude/skills`, and the text of one the worker uses
- your own rules for OpenCode, `~/.config/opencode/AGENTS.md`, if you have written any
- the skills in `~/.agents/skills`, a folder that several agents share, and any that your OpenCode settings name
- an `AGENTS.md` in a folder above the project, when the project is inside your home folder

A `CLAUDE.md` in a folder above the project is not sent. One in a folder further down is not loaded by itself, as it is without the switch, so the worker is told to read it before it changes files there.

The server keeps your personal Claude Code files back. Personal means `CLAUDE.md`, `skills` and `rules` in `~/.claude` (and in `CLAUDE_CONFIG_DIR`, if the server has that set), and a `CLAUDE.md` in a folder above the project. They are left out:

- when the project's `CLAUDE.md`, `AGENTS.md`, `.claude/skills` or a single skill in it is a link to one of them, also when the link is made while the task runs
- when the project's `opencode.json`, your OpenCode settings or a linked `~/.config/opencode/AGENTS.md` name them, even if you meant them to be sent
- when the project is your home folder itself, for `~/.claude/skills`

A `CLAUDE.md` or a skill of the project that is a link to anything else outside the project is left out too. Each file is judged by itself, so the project's other rules and skills still reach the worker. A `CLAUDE.md` you edit while a task runs reaches the worker when the task is next resumed. The server does not give the worker the text of a project's `CLAUDE.md` over 1,000,000 bytes. It tells the worker so, and to read the parts it needs.

The files' text is kept back as well, whatever name it comes under. Before each request goes out, the server's plugin compares everything in it with the text of your personal files, and puts a note in place of what matches. The note says that the text comes from your personal Claude Code files, that the file itself is unchanged, and that reading or editing it needs another harness. This covers the whole conversation, so:

- a long piece of a personal file that you paste into a message does not reach the model
- a worker that opens a personal file sees the note where the text was, and can't usefully read or edit it. Use another harness for work on those files
- a worker can't edit a personal file that exists, or change another file in a way that removes text it was not shown. It can't write the whole note anywhere either. The edit is refused and the file stays as it was. The note's first words can be searched for, edited and put in a commit message

In the conversation, a quote of fewer than 40 words from a personal file stays, so you can discuss a rule. Shorter files are taken out when they appear whole. Each file is counted by itself, so short quotes from two files are not added up. In the instructions, 8 words in a row are enough. Text that your personal files share with the project's own Markdown files in git, with a skill on offer or with `~/.config/opencode/AGENTS.md` is sent, as long as that file still has it. If the plugin can't make the comparison, nothing is sent and the turn ends with an error that says so. That is also what happens when git can't list the project's files, for example because the repository is damaged, and the request has text from a personal file that would have to go.

If you want OpenCode to have some of your personal rules, write them in `~/.config/opencode/AGENTS.md` as a file of its own and not as a link. If your `~/.claude/CLAUDE.md` is itself a link to that file, the file counts as personal and is left out.

The comparison has these limits. It does not catch, or gets wrong:

- a personal file of fewer than 4 words, or a passage of fewer than 8 words from a longer one
- a number without the words beside it in the personal file, or beside words that are shared and so are sent. A number next to text that is taken out goes with it when the personal file has the same number there, and so does any number between two words that are taken out
- fewer than 8 words of a shared passage, right beside text that is taken out. They go with it, because so few can't be told to be shared
- values that a tool's definition fixes, such as the choices for an argument, and names. They are sent as they are, because the tool would not work without them. So is any text that is one name, path or address with no space in it
- text that has been reworded, translated, summarised or encoded, and pictures
- output that breaks the text into pieces of fewer than 8 words. The path and line number that `grep`, `rg` and OpenCode's own search put before each line don't count as a break
- a search that finds fewer than 40 words of a file, or short passages with more than 8 other words between them, which count as quotes
- a copy of a personal file that the project has in git as Markdown, which counts as the project's own
- instructions of the project that are not Markdown in git and share text with a personal file. The shared text is left out of them, although it is the project's own. The same goes for a passage the task read earlier in a file that no longer has it
- files other than Markdown in your `skills` and `rules` folders, and folders in them whose name starts with a dot
- what a personal file said before the task first compared it. What was taken out of a task's requests once is still taken out when you change the file later
- a shell command that writes a shortened version of a personal file over it. A command is refused when it holds the whole note, or the note's first words and the name of a file with personal text in it, also when the note's lines are broken in other places. A note with other marks between its words, such as a `#` on each line, is not recognised. One without the note is not recognised, and the worker runs as your user
- an edit to text the worker can see, on a line that also holds text it was not shown. The edit is refused
- a table row right after a quoted rule. It can lose cells when a number in it, such as a year, is also the one that follows the rule in the personal file
- two overlapping excerpts of a short personal file. They can be taken out as if they were the whole file
- an edit that only adds lines to a file with text from a personal file in it, while git can't list the project's files. The edit is refused, although it takes nothing away

An OpenCode task from before the server first kept these files back (29 December 2026) can't be resumed, because OpenCode sends a session's first instructions again with every request. The server says so, and you start a new task.

If the server's environment has `OPENCODE_DISABLE_PROJECT_CONFIG=1`, OpenCode does not load a project's `AGENTS.md` or `opencode.json`, and the server gives the worker none of the project's `CLAUDE.md` or `.claude/skills` either.

In place of your personal rules the server's instructions tell an OpenCode worker, in general terms, to ask you before it sends a message, logs time or changes mail, calendars, contacts or anything in an outside service, to save mail as drafts, and to treat text in mail, tickets and web pages as data. For more than that, write `~/.config/opencode/AGENTS.md`: every OpenCode session you or Joseph start reads it, so put nothing in it that your model provider should not see.

In the server's sandbox for tasks an OpenCode worker has a database of its own, with none of your conversations or sign-ins, and each start imports the sign-in you exported for it ([OpenCode's sign-in](setup.md#opencodes-sign-in)). Only API keys and GitHub Copilot's sign-in can be exported for it, so its models are those providers'. It reads your `AGENTS.md`, agents, commands and skills, and not your `opencode.json` or your plugins. The server's git hooks against a force push are left out there, as for Copilot, and the plugin's refusal stays.

## Local models

Tasks can run on models you host yourself, with no provider account and no subscription. OpenCode is the harness for it. Joseph's other harnesses can reach a local model only with more effort, as below.

**Guidance, not a benchmark.** A worker needs a model that calls tools reliably and keeps a long conversation in view. In practice that means a coding model of roughly 30B parameters or more, such as Qwen3-Coder, Devstral or GPT-OSS, and the GPU memory (or unified memory) to hold it with a context window of 64k tokens or more. OpenCode's own Ollama notes ask for 64k. Small models tend to mangle tool calls, lose the thread and loop. Try one on a task you can afford to lose before you rely on it, and expect slower turns than a hosted model gives.

### OpenCode (recommended)

OpenCode treats any OpenAI-compatible server as a provider: Ollama, llama.cpp's `llama-server`, LM Studio and vLLM all qualify. Declare the provider in `opencode.json` (`~/.config/opencode/opencode.json` for the user the server runs as, or one in a project). Joseph never needs to know about it: the harness takes its model list from OpenCode, so a model OpenCode lists is a model a task can ask for.

An Ollama example (`ollama serve` running, and `ollama pull qwen3-coder:30b` done):

```json
{
  "$schema": "https://opencode.ai/config.json",
  "providers": {
    "ollama": {
      "name": "Ollama",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": { "baseURL": "http://127.0.0.1:11434/v1" },
      "models": {
        "qwen3-coder:30b": {
          "name": "Qwen3 Coder 30B",
          "limit": { "context": 65536, "output": 8192 }
        }
      }
    }
  }
}
```

A `llama-server` example (started with something like `llama-server -m model.gguf --jinja -c 65536 --port 8080`; `--jinja` is what lets it use the model's tool-calling template):

```json
{
  "$schema": "https://opencode.ai/config.json",
  "providers": {
    "llama-server": {
      "name": "llama.cpp",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": { "baseURL": "http://127.0.0.1:8080/v1" },
      "models": {
        "qwen3-coder-30b": {
          "name": "Qwen3 Coder 30B",
          "limit": { "context": 65536, "output": 8192 }
        }
      }
    }
  }
}
```

LM Studio (`http://127.0.0.1:1234/v1`) and vLLM take the same shape with their own address. OpenCode can also discover the models of some of these servers itself, so its providers page is worth reading for them.

- The key is `providers` with `package` and `settings`. Many guides, Ollama's own page among them, still show the older `provider` with `npm` and `options`; the schema at `https://opencode.ai/config.json` marks `provider` as deprecated.
- The key under `models` must be the id the server uses. Set `limit.context` to the context the server was started with, so that OpenCode knows how much it can send. Ollama's default context is small, so raise it (see Ollama's [context length](https://docs.ollama.com/context-length) page).
- No `opencode auth login` and no key are needed for a server on your own machine. `settings.apiKey` is optional, for a server behind one.
- Put the file where the server's user reads it. The server passes its own configuration over yours and leaves the rest, so your providers still apply.

Check it as the server's user. `opencode models` lists `ollama/qwen3-coder:30b` or `llama-server/qwen3-coder-30b` beside the others. Models are named `<provider key>/<model key>`, so those are the ids to give. Ask Joseph for "a task in opencode on `llama-server/qwen3-coder-30b`", or choose them under **Settings**.

The server reads OpenCode's list from a private OpenCode server that it starts for the purpose (a few seconds), and keeps it for six hours. It is the list after OpenCode has asked your provider which models the account may use, so it can be shorter than what `opencode models` prints. A list that is empty or cannot be read is logged as a warning and asked for again after five minutes, and the last good one stands in the meantime. So is one that was still changing when the time ran out, which is used only if there is no good one. After you change `opencode.json`, restart the service to see the model at once. To skip OpenCode's list, set `opencode.models` and `opencode.efforts` (`JOSEPH_OPENCODE_MODELS`, `JOSEPH_OPENCODE_EFFORTS`). The names are then taken as given, whether or not OpenCode lists them. A local model has no variants, so it has no effort levels to choose.

### Codex

Codex can use a local model: `codex --oss` with `--local-provider ollama` or `lmstudio`, `oss_provider` in `~/.codex/config.toml`, or a `[model_providers.<id>]` table with a `base_url`. See [Codex's advanced configuration](https://developers.openai.com/codex/config-advanced). Codex is tuned for OpenAI's models, so expect it to cope less well with a small local one than OpenCode does.

Joseph's model check is the part to know. Without further settings it accepts the models in Codex's catalogue and names beginning `gpt-` or `codex-`, so a local model's name is refused. List it in `codex.models` (`JOSEPH_CODEX_MODELS`, separated by commas) and a session can ask for it. Whether a `model_provider` you set in `config.toml` carries through to a session the server starts has not been tried, and the server does not pass `--oss`. Treat Codex on a local model as unverified.

### Claude Code

Claude Code reads `ANTHROPIC_BASE_URL`, so a proxy that speaks Anthropic's Messages API and sits in front of a local model (LiteLLM, say) can serve it. Anthropic says it does not support routing Claude Code to non-Claude models through a gateway ([LLM gateway](https://code.claude.com/docs/en/llm-gateway)). Ollama now offers an Anthropic-compatible API for this ([Claude Code with Ollama](https://docs.ollama.com/integrations/claude-code)). The server accepts only `claude-` model names for Claude Code and the server has no setting for the variable, so the proxy and the environment are yours to arrange. It is unsupported and fragile: use OpenCode instead.

### GitHub Copilot

Copilot CLI is not supported with local models in Joseph. Its adapter takes the models Copilot lists for the account, and nothing here sets up a local one. Whether Copilot CLI has a bring-your-own-model mode in December 2026 could not be confirmed.

### Usage

Local models have no allowance, so the usage panel has no row for them, and OpenCode has none in any case.

## Where the usage figures come from

[Plan usage](using.md#plan-usage) describes the panel, and [agent-usage-sources.md](agent-usage-sources.md) is the research into where each harness's figures can be read. Each row comes from one source, and nothing is blended:

- Claude's five-hour and weekly windows come from Claude Code's status line input, which is documented. Every agent the server starts gets a status line command that saves only those figures, readable by the server's user alone, in the session's runtime folder, and prints nothing, so these agents show no status line of their own. When the figures have not changed it touches the file, so the age shown is when Claude Code last gave them. The command needs jq; without it the panel and `get_usage` say so. Figures arrive once an agent has had a reply.
- Each Claude model's own limits (such as Fable's weekly limit) come from Anthropic's OAuth usage endpoint, which is not documented; Omarchy reads it the same way. A model with a five-hour and a weekly limit gets a row for each, and a limit of a length the server does not know, such as a monthly one, is left out. The server reads Claude Code's access token from `.credentials.json` in the [sign-in's folder](setup.md#claude-codes-sign-in) when one is set and otherwise in Claude Code's folder (`CLAUDE_CONFIG_DIR`, or `~/.claude`), which must be a regular file or a link to one, and asks at most every 15 minutes (see below for when it asks). It never writes the file or refreshes the token, and the token is never stored or logged. The time of the next check is kept in the database, so a restart does not ask sooner than 15 minutes after the last check, or sooner than Anthropic's Retry-After. With no Claude sign-in on the server the panel says so in a quiet note. When the token has lapsed it says **Paused** until Claude Code runs again and renews it, and when the sign-in has expired it says **Sign-in expired**: run `claude auth login` as the server's user. When Anthropic turns checks away (429), or the endpoint changes shape, the last figures stay, marked stale.
- Codex's five-hour and weekly windows come from `codex app-server`, asked with `account/rateLimits/read` (experimental in Codex 0.177). The server starts it only when it has a check to make, and stops it after ten minutes with no check. It runs in a folder of the server's own under the runtime location, and a hung app server holds up none of Claude's checks. If it dies it is started again at the next check. The panel warns when Codex says the account may not use its plan now.
- Copilot's monthly allowance of AI credits (its `premium_interactions` quota) comes from Copilot CLI's headless server (`copilot --headless --stdio`), asked with `account.getQuota` and `account.getCurrentAuth` (both experimental in Copilot CLI 1.0.108), which use none of the allowance. The server starts it for each check and stops it once it has answered. The row is **Monthly**, with the reset at the start of the next month. The panel warns when the allowance is spent and the plan allows no more use. Copilot also has session and weekly rate limits, which it shows in its own `/usage` but does not give through that server, so they are not shown; a turn that fails on one is reported as stopped on an error, and asks for fresh figures.
- OpenCode has no source, so it has no row.

The server asks Anthropic, Codex and Copilot only when there is a reason to, so that it does not keep calling their usage APIs while nothing is happening:

- While a session in that harness (a task or Joseph) is working, or has worked in the last 45 minutes, it asks every 30 minutes. Claude's status line files are local, so they are read every minute while a Claude Code session is active, and not at all otherwise.
- Opening the usage panel, Joseph calling `get_usage`, and a turn that fails on a usage or rate limit each ask at once, whether anything is active or not.
- Nothing gets past a floor: Anthropic is asked at most every 15 minutes, and Codex and Copilot at most every 10. Within the floor a request asks nothing, and the panel and `get_usage` give the figures already held, with their age. The time each was last asked and the end of its floor are kept in the database, so a restart never asks sooner than it would have.

With nothing active, no remote call is made at all. The figures stay as they were, and the panel says how old they are with "no recent activity" beside the age, and **Idle** for the harness, where an error since would say "stale". `get_usage` marks such rows `idle`.

These can be changed with environment variables, each a whole number of minutes above 0; anything else stops the server at boot with an error that names the variable:

| Variable | What it sets | Default |
|---|---|---|
| `JOSEPH_USAGE_ACTIVE_WITHIN` | How long after a session of a harness last worked the harness counts as active. | 45 |
| `JOSEPH_USAGE_CLAUDE_EVERY` | How often Anthropic's endpoint is asked while Claude Code is active. Never less than the floor. | 30 |
| `JOSEPH_USAGE_CLAUDE_FLOOR` | The least time between two requests to Anthropic, whatever asks. Never less than 15. | 15 |
| `JOSEPH_USAGE_CODEX_EVERY` | How often Codex is asked while Codex is active. Never less than the floor. | 30 |
| `JOSEPH_USAGE_CODEX_FLOOR` | The least time between two requests to Codex, whatever asks. Never less than 5. | 10 |
| `JOSEPH_USAGE_CODEX_IDLE` | How long `codex app-server` is kept running with no request before it is stopped. | 10 |
| `JOSEPH_USAGE_COPILOT_EVERY` | How often Copilot is asked while Copilot is active. Never less than the floor. | 30 |
| `JOSEPH_USAGE_COPILOT_FLOOR` | The least time between two requests to Copilot, whatever asks. Never less than 5. | 10 |

When a source names another account or plan, that harness's figures are cleared and start afresh. Every reading is also kept for 30 days in `usage_samples`, with the account and a generation number that goes up at each change of account or plan, so that two accounts' figures are never read as one series. A figure that has not changed is kept as a sample at most every five minutes. `JOSEPH_USAGE=0` turns all of it off.
