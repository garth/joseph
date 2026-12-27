---
name: run-joseph-locally
description: Run Joseph (this repository's Phoenix app) from a checkout in isolation, beside the live service, and see a change working. Use when asked to start or run the app, look at a page, take or retake screenshots, check a change by eye or in a browser, or try the Android app on an emulator or a phone. Not for running tests or for changing code.
---

# Run Joseph locally

The live service usually runs on the same machine, as the same user, and you are probably one of its tasks. This starts a second server with a database, folders, socket, port and tmux server of its own, and shows how to log in, look at it and stop it.

For the Android app, get the server running as below and then read [android.md](android.md). Leave that file alone otherwise.

## Limits

- Never use the live service's port, database, folders, MCP socket or tmux server.
- Never make a login link on the live service. `joseph login` asks whichever server `JOSEPH_MCP_SOCKET` names, and in a task's shell that is the live one. Use `bin/joseph login`, and only after sourcing `dev/isolated-env.sh`.
- Use the made-up data below. Do not copy real conversations, files or credentials into a trial.
- Stop only what you started, by its PID. `pkill -f phx.server` also ends other tasks' servers.
- Do not start a real Joseph or a real task unless the work needs one. Both run an agent on the user's account and use its allowance.

## Which way to go

| You want | Use |
| --- | --- |
| A picture `dev/screenshots/run.sh` already takes | [run.sh](#pictures-runsh-takes), which does everything itself |
| Any other page, or to click through a change | An [isolated server](#start-a-server), then [look.mjs](#look-at-a-page) |
| The Android app | An isolated server, then [android.md](android.md) |

## Start a server

A fresh checkout needs its dependencies first:

```sh
mix deps.get
mix assets.setup
mix assets.build
(cd dev/screenshots && npm install --no-audit --no-fund)   # the browser driver
```

Pick a folder and a port. The folder's path has to be short, because a Unix socket's path is limited to about 100 bytes, so a long scratch folder will not do. Check that `ss -ltnH "sport = :4610"` prints nothing before you take the port.

```sh
mktemp -d /tmp/j.XXXX     # say it prints /tmp/j.Ab12
```

An agent's shell forgets its variables between commands. Begin **every** command that touches the server with these two lines, with the same folder and port each time:

```sh
export ISOLATED_ROOT=/tmp/j.Ab12 ISOLATED_PORT=4610
. dev/isolated-env.sh
```

The script drops the variables a shell may have from the live service and sets its own, so sourcing it again is safe. Joseph does not start (`JOSEPH_COORDINATOR=0`) and nothing reads the accounts' usage. The script's own comments list what it leaves to you, such as `JOSEPH_REPOS`.

Then, after those two lines, create the database, fill it and start the server:

```sh
export JOSEPH_CODEX=0 JOSEPH_COPILOT=0 JOSEPH_OPENCODE=0
mix ecto.create --quiet && mix ecto.migrate --quiet
SCREENSHOTS_RUN_DIR=$ISOLATED_ROOT mix run dev/screenshots/seed.exs > $ISOLATED_ROOT/seed.log 2>&1
setsid mix phx.server > $ISOLATED_ROOT/server.log 2>&1 < /dev/null &
for i in $(seq 60); do curl -sf localhost:$PORT/health && break; sleep 1; done
```

`{"status":"ok"}` means it is up. If it never comes, read `server.log`.

- The seed is the README's demo data: a conversation, tasks in every state, widgets, schedules and memory. It goes into an empty database once, so leave it out when you restart on the same folder. Leave it out altogether to see the empty app.
- The seed writes the ids of a few sessions to `$ISOLATED_ROOT/ids.env`. The task `PRICING_ID` is at `/sessions/<that id>`.
- The browser logs a 404 for `pricing-draft.png`, which only `run.sh` draws.
- Code changes reload by themselves. Restart after a change to `config/` or to a supervised process.
- To try a sandboxed task, also set `JOSEPH_TASK_SANDBOX` to bubblewrap's path and `JOSEPH_CLI` to a built release's `joseph` command, and turn the sandbox on in `$JOSEPH_CONFIG_DIR/AGENTS.md`. [sandbox.md](../../../docs/architecture/sandbox.md) says why the checkout's own `bin/joseph` will not do.

## Log in

After the two lines:

```sh
bin/joseph login | grep -o 'http://localhost[^ ]*'
```

The link works once, for five minutes. The code printed under it is the same login, for the Android app.

## Look at a page

`dev/screenshots/look.mjs` logs in, opens pages and photographs them. It keeps the login in `$ISOLATED_ROOT/browser.json`, so only the first run needs a link:

```sh
LOGIN_URL=$(bin/joseph login | grep -o 'http://localhost[^ ]*') \
  node dev/screenshots/look.mjs $ISOLATED_ROOT/look / '/?settings=1'
node dev/screenshots/look.mjs --phone --dark $ISOLATED_ROOT/look /
```

It prints the errors the page logs and the name of each file it writes. Open every picture and look at it. For a change people see, take both themes and both sizes.

To click or type first, give it a module that gets the [Playwright page](https://playwright.dev/docs/api/class-page):

```js
// act.mjs, run with: look.mjs --act act.mjs <out folder> <path>
export default async page => {
  await page.locator('#tasks-open').click();
  await page.waitForTimeout(500);
};
```

`#tasks-open` is on the phone's layout only. Overlays open from the address, as in `/?schedules=1`, `/?memory=1` and `/?settings=1`.

- Without a Chromium in `~/.cache/ms-playwright`, set `CHROMIUM_PATH`.
- Playwright has no name for F13 and above. Send such a key with CDP's `Input.dispatchKeyEvent`, as `assets/test/ptt_dom.test.mjs` does.
- axe cannot judge contrast on the glass surfaces and reports it as incomplete. Measure it from the picture's pixels, as `run.sh arrange` does.
- A picture of a push, a sound or the on-screen keyboard proves nothing about a phone. Say in your report what was only seen in a desktop browser.

## Pictures run.sh takes

`dev/screenshots/run.sh` makes its own server, seeds it, takes the README's pictures and cleans up. [dev/screenshots/README.md](../../../dev/screenshots/README.md) lists the names it knows and its settings. To look without touching `docs/screenshots/`:

```sh
SCREENSHOTS_PORT=4611 SCREENSHOTS_OUT=/path/to/a/folder dev/screenshots/run.sh session
```

- Its temporary folder goes under `TMPDIR`, which has to be short here too.
- Do not edit `run.sh` while it runs: bash reads a script as it goes.
- On a busy machine a run can time out. Run it again before you look for a fault.
- A change to the header or the phone's menu alters most of the README's pictures, so retake them all with no name.
- Two pictures of the same page differ in their clock times. To find other differences, run `magick compare -metric AE -fuzz 2% a.png b.png diff.png`, from `nix shell nixpkgs#imagemagick` if it is not installed.

## The server's tmux

A task's `$TMUX` names the live service's tmux server, and plain `tmux` follows it whatever `TMUX_TMPDIR` says. So `tmux ls` lists the live agents, and `tmux kill-server` would end them all, you included. After the two lines, always name the development server's socket:

```sh
tmux -L joseph-dev ls
```

It says there is no such file until the server has started an agent. An agent's tmux session is called `joseph-<session id>`.

To see a terminal on a page with no real agent, put a stand-in there after the seed and **before** the server starts, because at its start the server marks as stopped any running task without a tmux session:

```sh
. $ISOLATED_ROOT/ids.env
tmux -L joseph-dev new-session -d -s joseph-$PRICING_ID -x 110 -y 32 "bash dev/screenshots/mock-agent.sh"
```

If you do need a real Joseph, press **Start Joseph** (`#start-coordinator`) on the dashboard of a server without the seed, and stop it when you have finished. There is no message box until then.

## Show the user

Sourcing the script replaces `JOSEPH_FILES_DIR` with the trial's own. To pass a picture on, copy it from a shell that has not sourced it:

```sh
cp /tmp/j.Ab12/look/home.png "$JOSEPH_FILES_DIR"/ && echo "$JOSEPH_FILES_URL"
```

This repository is public. Commit only pictures of made-up data.

## Stop

After the two lines:

```sh
kill $(ss -ltnpH "sport = :$PORT" | grep -o 'pid=[0-9]*' | cut -d= -f2)
tmux -L joseph-dev kill-server
```

tmux complains if it had nothing running, which is fine. Check that `ss -ltnH "sport = :4610"` prints nothing, then remove the folder you made with `rm -r /tmp/j.Ab12`, spelling the path out. The checkout's own `joseph_dev.db` was never used.
