# Running Joseph

How to install Joseph, log in, configure it and use it. The design is in [design-spec.md](design-spec.md).

## What it needs

- tmux and git on the `PATH` of the server.
- Claude Code, installed and logged in for the user the server runs as. Workers run as that user, with that user's tools, files and logins.
- A browser. Notifications also need the app to be reached over HTTPS, or from `localhost`.

## Install on NixOS

Add the flake as an input of your host's flake and import the module:

```nix
{
  inputs.joseph.url = "github:garth/joseph";

  outputs = { nixpkgs, joseph, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        joseph.nixosModules.default
        {
          services.joseph = {
            enable = true;
            user = "garth";
            group = "users";
            host = "joseph.example";
            origins = [ "https://joseph.example" ];
            repos.albaticket = "/home/garth/src/albaticket";
            pushContact = "mailto:you@example.com";
            extraPackages = [ ];
          };
        }
      ];
    };
  };
}
```

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Runs the server as a systemd service. |
| `package` | the flake's package | The Joseph release. |
| `user`, `group` | `joseph` | The account the server and every agent run as. The default is a system account made for Joseph, which has no Claude Code login. Name your own account to let agents work as you. |
| `listenAddress` | `127.0.0.1` | The address the web app listens on. |
| `port` | `4000` | The port the web app listens on. |
| `host` | `localhost` | The host name browsers use. It goes into login links. |
| `url` | `null` | The address browsers use, when it is not `http://<host>:<port>`, for example `https://joseph.example` behind a reverse proxy that handles HTTPS. Login links are made from it. |
| `origins` | `[ ]` | Further origins that may open the app's sockets, for when it is reached by more than one name, for example behind a reverse proxy. |
| `paths.database` | `/var/lib/joseph/joseph.db` | The SQLite database. |
| `paths.scratch` | `/var/lib/joseph/scratch` | Where scratch areas are made. |
| `paths.workspaces` | `/var/lib/joseph/workspaces` | Where git worktrees are made. |
| `paths.files` | `/var/lib/joseph/files` | Where each task's files area is made. The web app serves it at `/files`. |
| `paths.config` | `/var/lib/joseph/config` | The folder that holds the coordinator's `AGENTS.md`. |
| `repos` | `{ }` | The repositories tasks may work on, as name and path of a checkout the user can write to. |
| `secretKeyBaseFile` | `null` | A file with the key that signs browser sessions and agents' tokens. When unset, a key is made on first start and kept in `/var/lib/joseph`. |
| `pushContact` | `null` | A `mailto:` or `https:` address sent with notifications, so a push service can reach whoever runs the server. Some services refuse a made-up one. |
| `extraPackages` | `[ ]` | Packages added to the `PATH` of the server and its agents. |
| `environment` | `{ }` | Further environment variables. |

The service's `PATH` also takes in the user's own profile, so agents find what the user has installed. Stopping the service leaves agents running in tmux, and the server finds them again when it starts.

The module puts a `joseph` command on the system `PATH` for `joseph login`.

The licence is not a free one. The flake allows its own package; if you build it through the overlay instead, allow it yourself with `nixpkgs.config.allowUnfreePredicate`.

## Run from a checkout

```sh
mix setup
mix phx.server
```

The app is at <http://localhost:4000>. The coordinator's agent starts with the server. In development the `joseph` command is `bin/joseph`.

## Log in

Every page needs a logged-in browser. There are two ways in.

### A link from the terminal

On the machine Joseph runs on, as the user it runs as:

```sh
joseph login
```

It prints a QR code, the same address as text, and a short code such as `RCNB-C2YG`. The three are one login, which works once, for five minutes.

- Scan the QR code with a phone, or paste the address into a desktop browser, and press **Log in**.
- Or type the short code into the **Code** box on the login page. Capitals and the dash do not matter, and the whole address can be pasted there too.

Use the short code for the installed app. A phone keeps an installed app's logins apart from its browser's, so a link opened in the browser logs in the browser and leaves the app logged out.

- With the module's default account, run it as that account: `sudo -u joseph joseph login`.
- The address in the link is the one the server is configured with (`url`, or `host` and `port`). To use another, give it: `joseph login https://joseph.example`.

### A password

Once logged in, open **Settings** and set a password of at least 10 characters. After that the login page also takes the password, so you can log in when you cannot reach the terminal. There is no password until you set one, and you can remove it again. Five wrong passwords in a row start a wait of 30 seconds that doubles with each further one, up to an hour.

### Logging out

**Settings** (the cog in the page header) lists every logged-in browser and can log any of them out, the one you are using included.

## Notifications and installing the app

Open **Settings** on the device and choose **Turn on notifications**, then **Send a test**. You are notified when the coordinator says something to you and when a task is waiting for your decision. A device that already has the news on screen is not notified: the dashboard for a message from the coordinator, and the dashboard or the task's own page for a decision. With the page hidden, on another page, or on your other devices, the notification still comes.

- Browsers only allow this on a page loaded over HTTPS or from `localhost`.
- On an iPhone or iPad, first add Joseph to the Home Screen (Share, then Add to Home Screen, with "Open as Web App" switched on where the sheet offers it), log the installed app in with the short code from `joseph login`, and turn notifications on from there.
- The server needs to reach the browser makers' push services on the internet.

Any browser that supports it offers to install Joseph as an app.

## Tell Joseph what to do

The dashboard is a conversation with the coordinator. It does no work itself: it hands each piece of work to a task and reports back. What it says is shown as formatted Markdown. The list beside the conversation shows every task; a task's page has its terminal, its log, a box for sending it a message, and Cancel and Archive. Web addresses in the log are links. **Show archived tasks** above the list brings archived ones back into view.

On a phone, and on any screen narrower than 1024 pixels, the task list is in a panel that slides in from the right. The button with the list icon at the top of the page opens it, and it shows a number when tasks are waiting for you. The cross, a tap outside the panel or Escape closes it. A request for your decision is shown above the conversation.

**Reset conversation**, above the conversation, ends the coordinator's session and starts another that remembers nothing of this one. Use it when the conversation has grown long or gone astray. Tasks carry on and report to the new one.

If an agent is stopped by a permission prompt, the request appears on the dashboard and on the task's page with **Allow** and **Deny**.

### Harness, model and effort

Every session runs in a harness (Claude Code is the only one so far), with a model and an effort level. Each task in the list shows all three, and so do the top of a task's page and the header above the conversation, for the coordinator itself. You can also ask the coordinator what a task is running with.

| Shown | Meaning |
| --- | --- |
| `model opus` | The session was launched with that model. |
| `default model` | The choice was left to the harness, and the harness has not yet said what it chose. |
| `model claude-opus-5-5 (default)` | The choice was left to the harness, which reports this one. |
| `model opus (claude-opus-5-5 in use)` | Launched with `opus`; the harness reports the full name. |

Effort reads the same way. Claude Code reports what it is using at the end of each turn, so a session shows `default` until its first turn has ended. If you change the model in a session's terminal, the page follows at the end of the next turn.

To choose for one piece of work, say so in the conversation: "run this one on opus at high effort". The coordinator passes that to `start_task`. Claude Code takes the models `fable`, `opus`, `sonnet` and `haiku`, or a full model name beginning `claude-`, and the effort levels `low`, `medium`, `high`, `xhigh` and `max`. Anything else is refused before a session is made, and the coordinator tells you what the choices are. Joseph does not know which effort levels each model supports. Where a model lacks the level asked for, Claude Code picks its own, and the page shows both.

A session keeps what it was launched with. When work for a branch would go to the session already on it and you have asked for a different model or effort, nothing is started: the coordinator tells you what that session is running with and asks what you want. You can send the work to that session as it is, or cancel or finish it first.

For rules that always apply, and for the defaults, see the next section.

### Files from a task

A task can put files out for you to open: a screenshot, a report, a web page. The coordinator shows them in the conversation: a picture appears in place and opens full screen over the conversation when you click or tap it (close it with the cross, Escape or a tap on the dark part; **Open original** there opens the file itself), a page or a document is a link that opens in a new tab, and any other file is a download button. They are also listed under **Files** on the task's page. Each has an address of the form `https://<your address>/files/<task id>/<file name>`, which the agent prints in its terminal too. Only logged-in browsers can open them.

The agent has a folder for this, apart from the folder it works in, so nothing is put out by accident. A page among the files is shown sandboxed: its scripts run, but it cannot use your login or reach the rest of the app. Links inside the folder are not served. The files stay after the task is archived, so the conversation can go on showing them; the bin beside **Files** on the task's page deletes them. A video among them can be moved about in as it plays.

The terminal on a task's page is the agent's own. Any number of browsers can watch it. **Take control** makes yours the only one that can type and resize until you release it. Hold Shift to select text with the mouse when the program in the terminal is using the mouse itself.

## Delegation policy: AGENTS.md

The coordinator's policy is `AGENTS.md` in the config folder (`paths.config`, or `JOSEPH_CONFIG_DIR`). Without a file, the starter template in `priv/templates/AGENTS.md` applies. The front matter is enforced by the server and the text below it is guidance for the coordinator. An edit to the front matter takes effect on the next task. A file the server cannot read as a policy, or one that names a model or effort its harness does not take, stops new tasks until it is fixed.

```markdown
---
delegation:
  default_harness: claude-code
  default_model: sonnet    # left out, the harness chooses
  default_effort: medium   # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
coordinator:
  model: opus              # the coordinator's own session
  effort: high
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_finish: pull-request # pull-request | push | none
---

# How to coordinate

- Never do work yourself; always delegate.

# Which harness, model and effort

- When the user names a model or effort, use it.
- Use haiku at low effort for README and other documentation edits.
- Use opus at max effort for anything that touches the scheduler.
```

Standing rules about which harness, model and effort to use for which kind of work go in the text, in plain language, as in the last section above. The coordinator reads the text when it starts, and its instructions list the harnesses, the models and effort levels each takes, and the defaults, so it can apply a rule when it calls `start_task`. A rule is guidance for the coordinator's judgement. The defaults in the front matter are applied by the server whenever the coordinator names nothing, and what you ask for in a message comes before both. An edit to the text reaches the coordinator the next time it starts, so use **New conversation** after changing the rules.

| Setting | Meaning |
| --- | --- |
| `default_model`, `default_effort` | What a task in the default harness is launched with when the coordinator names neither. Left out, or set to `default`, the harness chooses. They are not carried over to a task started in another harness. |
| `coordinator.harness`, `coordinator.model`, `coordinator.effort` | The same for the coordinator's own session. The harness is `default_harness` unless set. A change applies to the next conversation. |
| `reuse: per-workspace` | A repository and branch has one session at a time. More work for that branch goes to the session already there. |
| `reuse: new` | Every request is its own session. A second one for the same branch waits for the first. |
| `reuse: per-topic` | Enforced as `per-workspace`. Matching by subject is left to the coordinator. |
| `when_busy: queue` | Work for a session that is in the middle of a turn is sent to it as a message. Claude Code reads it during the turn; the session cannot complete without having been shown it. |
| `when_busy: new-session` | A second session is made, and waits until the first has finished with the workspace. |
| `when_busy: ask` | Nothing is done and the coordinator asks you. |
| `max_concurrent` | How many tasks may be in a turn at once. `0` means no limit. Tasks over the limit wait and start by themselves. |
| `workspaces.scratch_ttl` | How long a scratch area is kept after its task has finished: `7d`, `12h`, `30m`. |
| `workspaces.repo_finish` | How a task in a repository has to end: `pull-request` (the default), `push` or `none`. See below. |

A task works in an empty scratch area unless the coordinator names a repository, in which case it gets a git worktree on its own branch. Archiving a task removes its workspace. A worktree with work that is not committed is kept, and the branch always stays.

### How a task in a repository ends

Work that exists only in a task's worktree can be lost, so there is a standing rule for every task in a repository. The task commits all of its work on its own branch, pushes the branch to `origin`, and opens a pull request against the repository's default branch, or updates the one the branch already has. It never merges into the default branch or pushes to it. Merging is yours to do, from the pull request.

The server tells each such task the rule when it starts it, so the coordinator does not have to write it into a brief, and the server checks the worktree when the task calls `complete_task`:

| The worktree has | What happens |
| --- | --- |
| Nothing new, or everything committed and pushed | The task completes. A task that only read needs no commit, push or pull request. |
| Changes that are not committed, or files git neither tracks nor ignores | The task is not completed. It is told which files, and to commit and push them. |
| Commits that are on no remote | The task is not completed. It is told to push the branch. |
| Commits, in a repository with no remote | The task completes, and its report says that only this machine has the commits. |

A commit counts as not pushed when no remote has it and no other local branch has it either. A branch that holds only what it was made from is therefore clean, even when your own checkout is ahead of the remote. The check fetches nothing: it goes by what the machine last saw of the remote, which a push brings up to date.

A task that really cannot commit or push (the remote refuses it, say) can complete by giving its reason. Its report then begins with what is left in the worktree and why, the coordinator is told to put that first in its summary to you, and the session's log has a `Completion refused` entry for each attempt that was turned back.

The pull request's address is kept on the task. The task gives it when it completes. If it gives none and the branch has been pushed, the server asks `gh pr view` for it, which needs `gh` installed and logged in for the user the service runs as; if `gh` is missing or has no answer within ten seconds, the task has no pull request recorded. The address is shown as a link on the task in the dashboard's list and at the top of the task's page, the coordinator includes it in its summary, and `list_tasks` and `get_task` return it as `pr_url`.

To change the rule, set `workspaces.repo_finish` in the front matter of AGENTS.md. It applies to tasks started after the edit, and to every completion from then on:

| Value | The task is told to | Completion with work not committed or pushed |
| --- | --- | --- |
| `pull-request` | Commit, push the branch and open a pull request | Refused |
| `push` | Commit and push the branch | Refused |
| `none` | Nothing | Allowed, and named in the report |

With `none`, say in the text of AGENTS.md, or in the conversation, what you want done with a task's branch, and the coordinator will put it in the brief. Rules that add to the standing one, such as a naming scheme for branches or who should review, go in the text too. If AGENTS.md cannot be read as a policy, `pull-request` applies, so a slip in the file does not switch the check off.

Agents open pull requests with `gh`, so it has to be installed and logged in (`gh auth login`, or a `GH_TOKEN` in the service's environment) for the user the service runs as, and that user has to be able to push to `origin`.

## Environment variables

The NixOS module sets these from its options. Set them yourself when running a release or a checkout another way.

| Variable | Meaning |
| --- | --- |
| `PHX_SERVER` | Set to serve the web app from a release. |
| `PHX_HOST`, `PORT` | The host name browsers use, and the port. |
| `JOSEPH_URL` | The address browsers use, when a proxy in front of Joseph handles HTTPS. |
| `JOSEPH_LISTEN_ADDRESS` | The address to listen on. `127.0.0.1` by default. |
| `JOSEPH_ORIGINS` | Further origins allowed to open the app's sockets, separated by commas. |
| `SECRET_KEY_BASE` | The key that signs browser sessions and agents' tokens. Required in a release. |
| `DATABASE_PATH` | The SQLite database file. Required in a release. |
| `JOSEPH_SCRATCH_DIR`, `JOSEPH_WORKSPACES_DIR` | Where scratch areas and worktrees are made. |
| `JOSEPH_FILES_DIR` | Where each task's files area is made. Agents see their own folder under the same name. |
| `JOSEPH_CONFIG_DIR` | The folder that holds `AGENTS.md`. |
| `JOSEPH_RUNTIME_DIR` | Per-session files for harnesses. Nothing in it needs to outlive a reboot. |
| `JOSEPH_MCP_SOCKET` | The Unix socket that the `joseph` command talks to. |
| `JOSEPH_CLI` | The path of the `joseph` command as agents see it. |
| `JOSEPH_REPOS` | Repositories tasks may work on: `name=path:name=path`. |
| `JOSEPH_PUSH_CONTACT` | The contact address sent with notifications. |
| `JOSEPH_COORDINATOR` | `0` stops the coordinator from starting with the server. |

## The `joseph` command

| Command | Who runs it | What it does |
| --- | --- | --- |
| `joseph login [address]` | You | Prints a one-time login as a QR code, an address and a short code. |
| `joseph mcp` | Agents | The MCP bridge to the server. |
| `joseph signal <event>` | Agents' hooks | Tells the server a turn has begun or ended. |
| `joseph permission` | Agents' hooks | Passes a permission prompt to the server and waits for the decision. |
| anything else | You | Goes to the release's own script (`start`, `remote`, `eval`). |

## Where things are kept

- The database holds sessions, their logs, devices and push subscriptions. Back it up with whatever you use.
- Agents run in a tmux server of Joseph's own. `tmux -L joseph attach` shows them from a terminal (`tmux -L joseph-dev attach` for a server started from a checkout).
- Claude Code asks before working in a directory it has not seen. Joseph marks the scratch location and each listed repository as trusted in `~/.claude.json`, so workers do not wait at that question.
