# Running Joseph

How to install Joseph, log in, configure it and use it. The design is in [design-spec.md](design-spec.md).

The words this guide uses:

- Joseph is the agent you talk to. It does no work itself: it hands each piece of work to a task and reports back.
- The server is the program that runs Joseph and everything else, and the web app is what it shows in your browser. The product as a whole is called Joseph too, as in "install Joseph".
- A task is one piece of work that Joseph has handed out. A worker is the agent that does a task. The settings call workers **Session agents**.
- A session is one agent's conversation, with its log and its terminal. Each task is a session, and so is Joseph's own conversation with you.

## What it needs

- tmux and git on the `PATH` of the server, and jq for the usage panel's Claude figures.
- GNU coreutils, which the NixOS module puts on the `PATH`: `timeout` puts a time limit on git commands and, with `kill`, on the small `sh` helpers that open the files the server reads from the vault and the files areas (on Linux the server never opens such a file itself, so a FIFO put in its place cannot hold it up), `df` tells the clean-up of archived tasks when a disk runs short, and Copilot's catalogue and usage figures need a `dd` that takes `iflag=count_bytes`.
- Claude Code, installed and logged in for the user the server runs as. Workers run as that user, with that user's tools, files and logins.
- Optionally, OpenAI's Codex CLI, installed and logged in (`codex login`) for the same user. The server offers it as the harness `codex` when it finds `codex` on its `PATH`. See [Codex](#codex).
- Optionally, GitHub Copilot CLI, installed and signed in for the same user (`copilot login`, or a `gh` sign-in, which Copilot uses). The server offers it as the harness `copilot` when it finds `copilot` on its `PATH`. See [GitHub Copilot](#github-copilot).
- A browser. Notifications also need the app to be reached over HTTPS, or from `localhost`.
- For dictation, which is optional: a GPU with a Vulkan driver, or a CPU that can wait a few seconds longer. See [Dictation](dictation.md#hardware-requirements).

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
            repos.fitness = {
              path = "/home/garth/src/fitness";
              mode = "direct";
            };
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
| `url` | `null` | The address browsers use, when it is not `http://<host>:<port>`, for example `https://joseph.example` behind a reverse proxy that handles HTTPS. Login links and the addresses of tasks' files are made from it. |
| `origins` | `[ ]` | Further origins that may open the app's sockets, for when it is reached by more than one address, for example behind a reverse proxy and at `http://localhost:4000` on the machine itself. An origin is matched exactly, scheme, host and port: one written without a scheme or a port (`//10.0.0.5`) takes those of `url`. |
| `paths.database` | `/var/lib/joseph/joseph.db` | The SQLite database. |
| `paths.scratch` | `/var/lib/joseph/scratch` | Where scratch areas are made. |
| `paths.workspaces` | `/var/lib/joseph/workspaces` | Where task worktrees are made, each at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>`. A good place for each listed checkout too, at `<paths.workspaces>/<repo>/repo`, so that one folder holds a repository and its worktrees; the server does not require it. |
| `paths.files` | `/var/lib/joseph/files` | Where each task's files area is made. The web app serves it at `/files`. |
| `paths.uploads` | `/var/lib/joseph/uploads` | Where the files you attach to messages are kept. The web app serves them at `/uploads`. Keep it outside `paths.workspaces`, `paths.scratch` and every repository. See [Attaching files](#attaching-files). |
| `paths.vault` | `/var/lib/joseph/vault` | The vault: what is worth keeping, each kind in a folder of its own. Point a sync or backup tool at it. |
| `paths.config` | `/var/lib/joseph/config` | The folder that holds Joseph's `AGENTS.md`. |
| `repos` | `{ }` | The repositories tasks may work on, by name. Each is the path of a checkout the user can write to, or a set with that `path` and a `mode`: `branch`, `direct` or `mixed`. Under `direct` and `mixed`, tasks on the direct lane work in that checkout itself. See [Git modes](#git-modes). |
| `secretKeyBaseFile` | `null` | A file with the key that signs browser sessions and agents' tokens. When unset, a key is made on first start and kept in `/var/lib/joseph`. |
| `pushContact` | `null` | A `mailto:` or `https:` address sent with notifications, so a push service can reach whoever runs the server. Some services refuse a made-up one. |
| `extraPackages` | `[ ]` | Packages added to the `PATH` of the server and its agents. |
| `codex.enable` | `true` | Offer OpenAI's Codex CLI as the harness `codex` when it is found. `false` never offers it. See [Codex](#codex). |
| `codex.package` | `null` | The Codex package, added to the `PATH` and run as the harness's command. Unset, `codex` is looked for on the `PATH`. |
| `codex.models`, `codex.efforts` | `[ ]` | The models and effort levels a Codex session may ask for. Empty, they come from Codex's own catalogue for the account it is logged in with. |
| `codex.sandbox` | `workspace-write` | The sandbox Codex workers run commands in: `read-only`, `workspace-write` or `danger-full-access`, or `null` for Codex's own setting. |
| `codex.approvalPolicy` | `on-request` | When a Codex worker asks for approval: `on-request` or `never`, or `null` for Codex's own setting. |
| `codex.approvalsReviewer` | `auto_review` | Who decides a Codex worker's approval requests: `auto_review`, Codex's automatic reviewer, or `user`, which sends each one to the web app. `null` leaves it to Codex. |
| `copilot.enable` | `true` | Offer GitHub Copilot CLI as the harness `copilot` when it is found. `false` never offers it. See [GitHub Copilot](#github-copilot). |
| `copilot.package` | `null` | The Copilot CLI package (`pkgs.github-copilot-cli`), added to the `PATH` and run as the harness's command. Unset, `copilot` is looked for on the `PATH`. |
| `copilot.models`, `copilot.efforts` | `[ ]` | The models and effort levels a Copilot session may ask for. Empty, they are the ones Copilot lists for the account it is signed in with. |
| `copilot.permissions` | `allow-tools` | How Copilot workers run: `allow-tools` (every tool and address without asking, files outside the task's folders asked about), `allow-all` (nothing asked) or `ask` (Copilot's own rules, which ask before most edits and commands). |
| `copilot.blockForcePush` | `true` | Refuse Copilot workers a force push in every mode: `git push` with `--force`, `-f`, `--force-with-lease`, `--force-if-includes`, a `+` refspec or `--no-verify`, and, through git hooks of the server's, any push that would not fast-forward a remote branch, would change a remote tag or other ref that is not a branch, or would delete one. |
| `dictation.enable` | `false` | Speech to text in the message box. It and the other `dictation` options are in [Dictation](dictation.md#turning-it-on). |
| `editor.enable` | `false` | VS Code in the browser for the workspaces, as `joseph-editor.service`. See [The editor](#the-editor). |
| `editor.package` | `pkgs.openvscode-server` | The openvscode-server package, from the host's nixpkgs. |
| `editor.dataDir` | `/var/lib/joseph/editor` | Where the editor keeps its settings and the extensions you install. |
| `editor.reconnectionGraceTime` | `900` | Seconds the editor keeps a window's extension processes for a browser that went away without closing it. It does not end a terminal. |
| `editor.extraArgs` | `[ ]` | Further arguments for openvscode-server. |
| `environment` | `{ }` | Further environment variables. |

The service's `PATH` also takes in the user's own profile, so agents find what the user has installed. Stopping the service leaves agents running in tmux, and the server finds them again when it starts; see [Restarting and updating the service](#restarting-and-updating-the-service).

Some settings have no option of their own: `JOSEPH_DEFAULT_TIME_ZONE` (see [Time zones](#time-zones)), `JOSEPH_IDLE_WINDOW` (see [Notifications and installing the app](#notifications-and-installing-the-app)), the limits on attachments (see [Attaching files](#attaching-files)), the limits on widgets (see [Widgets](#widgets)) and the plan usage settings (see [Plan usage](#plan-usage)). Set them through `environment`, for example `environment.JOSEPH_UPLOAD_MAX_MB = "50";`.

The server runs its own database migrations when it starts, so an update needs no step of its own for them. The service makes the directories in `paths.*` when it starts, if they are missing. The exception is `paths.config`, which you provide.

The module puts a `joseph` command on the system `PATH` for `joseph login`.

The licence is not a free one. The flake allows its own package; if you build it through the overlay instead, allow it yourself with `nixpkgs.config.allowUnfreePredicate`.

## Run from a checkout

```sh
mix setup
mix phx.server
```

The app is at <http://localhost:4000>. Joseph's agent starts with the server. In development the `joseph` command is `bin/joseph`, so `bin/joseph login` prints the login link. The database is `joseph_dev.db` in the checkout, or the file `JOSEPH_DEV_DATABASE` names; it does not read `DATABASE_PATH`. It does read `PORT`, the locations, `JOSEPH_MCP_SOCKET` and the other `JOSEPH_*` settings under [Environment variables](#environment-variables), so on a machine with an installed service, point those somewhere of the checkout's own before you start it, and set `JOSEPH_COORDINATOR=0` unless you want a second Joseph.

## Log in

Every page needs a logged-in browser. There are two ways in.

### A link from the terminal

On the machine the server runs on, as the user it runs as:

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

Once logged in, open **Settings** (the cog in the header, or Settings in the menu on a phone) and set a password of at least 10 characters. After that the login page also takes the password, so you can log in when you cannot reach the terminal. There is no password until you set one, and you can remove it again. Five wrong passwords in a row start a wait of 30 seconds that doubles with each further one, up to an hour. Wrong login codes count with them, and so does a wrong current password on the Settings page. While a wait runs, a fresh link from `joseph login` still logs you in, whether you open it or paste it into the code box. A pasted link must be the whole link and nothing else; anything more is taken as a code.

### Logging out

**Settings** (the cog in the page header, or Settings in the menu on a phone) lists every logged-in browser and can log any of them out, the one you are using included.

## Notifications and installing the app

Open **Settings** on the device and choose **Turn on notifications**, then **Send a test**. You are notified when Joseph says something to you and when a task is waiting for your decision, but only while you are away. A notification passes through your browser's push service and shows on a locked screen, so anything in it that looks like a password, token or key is replaced with `[redacted]`, and a message that cannot be checked in time arrives as "New message from Joseph". As long as you are using Joseph on any device, no device is notified. A page counts as in use while it is open, on screen, and you touched it (a click, a key, a touch, the mouse or the scroll wheel) within the last two minutes; `JOSEPH_IDLE_WINDOW` changes that. A page that is hidden behind another tab or app, a locked phone, or a window left untouched for longer does not count, and neither does a page whose browser has closed or lost its connection.

When the last page in use stops counting, you get one notification for what arrived in the meantime and you have not seen: the messages from Joseph that came while no page in use showed the conversation, and the decisions that are still waiting. A single item comes as it would have; several come as one notification that opens the dashboard.

Even while you are away, a device that has the news on screen is not notified: the dashboard for a message from Joseph, and the dashboard or the task's own page for a decision.

- Browsers only allow this on a page loaded over HTTPS or from `localhost`.
- On an iPhone or iPad, first add Joseph to the Home Screen (Share, then Add to Home Screen, with "Open as Web App" switched on where the sheet offers it), log the installed app in with the short code from `joseph login`, and turn notifications on from there.
- The server needs to reach the browser makers' push services on the internet.

### Keeping the screen awake

While Joseph is open and on screen, the web app asks the browser to keep the screen from sleeping (the Screen Wake Lock API). The browser drops the request whenever the page is hidden, so the app asks again when you come back. A browser that lacks the API, or refuses, is left alone with no message. On an iPhone or iPad the installed Home Screen app needs iOS 18.4 or later; before that, Safari honoured the request in a tab but not in the installed app. There is no switch for it.

Any browser that supports it offers to install Joseph as an app.

On a phone Joseph uses the whole screen: the conversation and the task list scroll right up under the status bar and down to the bottom edge, under the glass of the header and the message box. On an iPhone this needs the app to be added to the Home Screen after the change that brought it (December 2026). iOS reads how the app treats the status bar only when it is added, so an app added before then has to be removed from the Home Screen and added again. In the light theme the status bar's white text sits on a dark strip. The Android app (below) does the same under clear status and navigation bars, whose icons turn dark in the light theme. In the web app installed from Chrome on Android the page stops below the status bar, which is painted the page's own lavender or dark purple to look like the iPhone's; it takes the colour from the page each time it loads.

On a phone the header holds only the menu button and the Joseph icon on the left (the icon goes to the conversation from every page), the server's CPU and memory, the widgets and usage buttons and, on the main page, the tasks button. The menu button opens a menu that slides in from the left with a link to every page: Home, Server status, Schedules (with the schedule that runs next), Workspaces, Memory, History and Settings; Schedules, Workspaces, Memory and History open their overlays. A tap outside it, Esc, its close button or a link closes it.

## The Android app

`android/` in the repository is an Android app that shows Joseph's web app and adds what a browser tab does not give it on a phone. It needs Android 14 or later. So far it does this:

- It opens the server it was built for and nothing else. A link to any other site opens in the phone's browser.
- For the server's host it trusts the certificate authority it was built with and no other, so a server behind a private CA works without adding that CA to the phone.
- The attach button offers the camera beside the phone's files. The camera takes one photo for each press, and several files can be chosen at once.
- Other apps can share files and text to Joseph. They land in the message box of the conversation, or of the session page if that is the page showing, and are sent when you send the message.
- A file the server offers as a download is saved to the phone's Downloads.
- When the server cannot be reached, the app says so and offers to try again.
- Back closes whatever is open over the page before it goes back a page: a picture or document on show, an overlay from the header (workspaces, history, memory, schedules, widgets, plan usage), the menu or the list of topics, the one opened last first.
- The microphone button in the message box works, once the server has [dictation](dictation.md) turned on. Android asks the first time whether Joseph may record audio, and the app lets only the server's own pages use the microphone.
- The page fills the whole screen. The conversation and the task list scroll under the clear status bar and navigation bar, and the header and the message box stay clear of them. This needs Android System WebView 136 or later, which an up-to-date phone has; with an older one the app keeps the page below the status bar and above the navigation bar. An app built before 11 December 2026 keeps the page clear of the bars, so build and install it again to get this.

- It keeps a connection of its own to the server open while it is closed, once you have turned that on (see [Connecting the phone](#connecting-the-phone) below), and notifications arrive over it.

The rest of what is planned for the app is in [#46](https://github.com/garth/joseph/issues/46).

### Building it

The app is built with Gradle, inside the repository. It is not an output of the flake. On a machine with Nix, `android/shell.nix` brings a JDK, Gradle and the Android SDK, from the nixpkgs revision the flake is locked to:

```sh
cd android
nix-shell
gradle assembleDebug -Pjoseph.url=https://joseph.example -Pjoseph.ca=/path/to/ca.crt
```

Entering the shell accepts the Android SDK's licence. Without Nix, install JDK 21, Gradle 9 and the Android SDK (platform `android-37.0` and build tools 37.0.0) and set `ANDROID_HOME`.

The app is built for one server. The settings below are given with `-P` on the command line or as lines in `android/local.properties`, which git ignores.

| Setting | What it is |
| --- | --- |
| `joseph.url` | The address the phone reaches the server at, for example `https://joseph.example`. Required. It must be one of the origins the server accepts (see [When the page cannot connect](#when-the-page-cannot-connect)). |
| `joseph.ca` | The certificate of a private CA, as a PEM file, when the server's certificate comes from one. Leave it out for a certificate from a public CA. Give the certificate only, never the CA's key. |
| `joseph.debug.suffix` | The ending of a debug build's application ID, `.debug` unless given. With another, such as `.dev`, a debug build for a development server sits beside the debug build for the server you use, as an app of its own with its own login. |
| `joseph.keystore` | A keystore to sign a release build with. |
| `joseph.keystore.password`, `joseph.key.alias`, `joseph.key.password` | The keystore's password, and the key's name and password. |

`gradle assembleDebug` writes `android/app/build/outputs/apk/debug/app-debug.apk`. A debug build is a different app to the phone (`io.github.garth.joseph.debug`), so it can sit beside a release build. `gradle assembleRelease` writes a release build, signed when a keystore is given and unsigned when not. Keep the keystore outside the repository and outside the vault.

`gradle test -Pjoseph.url=http://localhost:4000` runs the app's unit tests.

### Installing it and logging in

Install the file with adb, over USB or over the network:

```sh
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
```

Open the app. It shows the login page. Run `joseph login` on the server and type the short code into the page, as for an installed web app: the app keeps its own cookies, so a link opened in the phone's browser does not log it in. The password works too, if one is set.

The app is then listed under **Settings** as "Joseph app on Android", and logging it out there logs the app out.

### Connecting the phone

The pages the app shows are logged in, but they stop when the app is closed. For what the app does in the background it keeps a connection of its own to the server, which you turn on once:

1. In the app, open **Settings** (in the menu) and find **This phone**. The section is only there inside the app.
2. Press **Connect this phone**. Android asks whether Joseph may show notifications, and, the first time, whether it may run in the background without battery restrictions. Allow both: the first shows the connection's own notification, and without the second Android may put the connection to sleep while the phone is idle.
3. The section then says "Connected since" and a time, and the list of logged-in browsers marks the app as "app connected".

While it is on, Android shows a permanent, silent notification, "Connected to Joseph", or "Not connected to Joseph since" a time while the server cannot be reached. To hide it, long-press it and turn off the "Connection to Joseph" category. The connection goes on either way. The app reconnects by itself when the network or the server comes back, and starts the connection again after the phone restarts, once the phone has been unlocked.

With the phone connected, notifications are on. Joseph's messages and requests for your decision arrive as Android notifications while no page is in use on any device, as they do in a browser, and a press on one opens the conversation or the task's page in the app. A notification clears itself once you have read the conversation on any device, or the decision has been made. A message sent while the phone could not reach the server arrives when it can again, unless it has waited more than a day.

**Notifications on this device**, in the settings inside the app, has **Send a test** and **Turn off**. If it says Android does not let Joseph show notifications, allow them for Joseph in the phone's own settings. Android lists two categories for the app, "Messages from Joseph" and "Decisions", and either can be silenced there.

### Where the phone is

Joseph can ask the phone where it is, when you ask it for something that needs that. It is off until you turn it on:

1. In the app's settings, under **This phone**, press **Let Joseph ask**. The app asks you itself whether Joseph may.
2. Android then asks for the location, and after that sends you to its own settings to choose **Allow all the time**. The connection answers while the app is closed, and Android only lets it read the location then with that choice.

After that the section says "On". If it says Android does not allow it, or only while the app is open, change that on the app's page in the phone's settings. The phone also has to be allowed to show notifications, the "Phone access" kind among them: it gives its location only when it can show you that it was read, and the section says so when it cannot.

Joseph asks one phone only: the one whose app was connected first. If you have connected the app on more than one device, the others say which one that is. To move it, disconnect the first in its app.

Each time Joseph reads the location, the phone shows a notification, "Joseph read this phone's location", one for each read, and from the second in an hour it says how many there were. It is one fix on request. The server asks the phone at most once a minute and six times an hour, and the phone itself gives its location at most every half minute and twelve times an hour, so asking cannot be turned into a track. **Stop letting Joseph ask** turns it off again, at once even for a request that is waiting, and so does disconnecting the phone.

What is kept: the server keeps no record of where the phone was. Joseph's log records that it asked and how accurate the answer was, never the place, and the times of the last hour's requests are kept to hold the limits. The place itself is in what Joseph has read, though. It goes to the model Joseph runs on, it stays in Joseph's transcript on the server like the rest of that conversation, and what Joseph then says about it stays in the conversation's history like any other message. Joseph is told to say where you are in words and not to repeat the coordinates unless you ask for them.

### adb to the phone

Android's Wireless debugging listens on a port that changes each time it is switched on, so the address for `adb connect` used to be looked up on the phone. With the phone connected, the app finds the port itself and tells the server, and this connects with nobody looking anything up:

```sh
joseph phone adb-connect
```

It runs `adb connect` with the address the phone reported, asking the phone afresh first when its app is connected. `joseph phone adb-address` prints the address alone, for a script: `adb -s "$(joseph phone adb-address)" shell`. Both are for a person or a task on the server's own machine, like `joseph login`. The **This phone** section of the settings shows the address and when the phone said it.

What this does not do:

- It does not pair. The phone has to trust this machine's adb key first, which is done once by hand: on the phone, **Developer options**, **Wireless debugging**, **Pair device with pairing code**, and on the server `adb pair <address>:<port>` with the code shown. Turn on **Disable adb authorisation timeout** in Developer options as well, or Android forgets a key that has gone unused for seven days.
- It does not switch Wireless debugging on. After the phone restarts, and after it leaves the Wi-Fi it is allowed on, switch it on again on the phone. The app reports the new port when the phone is next unlocked, and `joseph phone adb-connect` asks for it anyway.
- The server connects to nothing by itself. Only the command does, when it is run.

The server does not take the app's word for whose address it is, since a report is only as trustworthy as the login behind it. It takes an address only when it knows it as the phone's by its own means: it asks the tailnet (`tailscale status --json`) and the address has to belong to another node whose system is Android. So a report cannot point `adb` at the server itself, at another machine or outside the tailnet. If the server cannot run `tailscale`, name the phone's addresses in `JOSEPH_PHONE_ADDRESSES` instead, or no address is taken at all. The first app to report a phone's address keeps it: a second login that reports the same phone is not believed until the first is logged out, and **Settings** shows which device the address comes from. A phone set up with a fixed port (`adb tcpip 5555`, or a persistent one on a build that allows it) is reported the same way.

**Disconnect** in the same section stops it, once you have confirmed in a question the app itself puts. Logging the app out, from the app or from **Settings** on another device, stops it too, and after logging in again you press **Connect this phone** again.

What makes this safe to leave on: the app proves who it is with a key that is made inside the phone's Android Keystore and cannot be copied out of it, the server stores only the public half, and nothing secret is sent when the app connects. The key belongs to the app's login, so logging the app out makes it useless.

The app has to reach the server at an address the server knows as its own: `url`, or one listed in `origins`. The app signs that address when it connects, and a server that does not know it refuses the connection.

A proxy in front of the server has to pass the websocket at `/app/socket`, as it does the web app's own. The server sends something every 45 seconds, so nginx's default limit of 60 seconds on an idle connection (`proxy_read_timeout`) is enough.

### When the page cannot connect

The server's sockets accept only its own address (`url`, or `http://<host>:<port>`) and those listed in `origins`, each matched exactly: scheme, host and port. A page opened at any other address loads but never connects, so nothing on it works. The server lists the addresses it accepts in every page, and a page opened at another one says so in a box at the top, naming both addresses. In a browser, open the page at the address it names, or add the address you used to `services.joseph.origins` (`JOSEPH_ORIGINS`). In the Android app, the box names the address the app was built for: build it again with `-Pjoseph.url=` set to the address the server names, or add the app's address to `services.joseph.origins`.

A server run from a checkout in development accepts every origin, so it never shows the box.

### Trying it against a development server

An `http` address is allowed for the host in `joseph.url` and for no other, which is how the app reaches a server run from a checkout. With the phone attached over adb:

```sh
adb reverse tcp:4000 tcp:4000
gradle assembleDebug -Pjoseph.url=http://localhost:4000
```

## Tell Joseph what to do

The dashboard is a conversation with Joseph. Joseph does no work itself: it hands each piece of work to a task and reports back. What it says is shown as formatted Markdown. The conversation stays at its end as messages arrive. While you are scrolled back it stays where you are, and a button at the bottom goes to the latest message and counts what has arrived since. A task's log does the same. The list beside the conversation shows the tasks, twenty to a page; a task's page has its terminal, its log, a box for sending it a message, and Cancel and Archive. Each task in the list shows how long it has run, or how long it took once it has ended, and when it started, in your time zone. The time is time on the clock from the start to the end, so time a task spent waiting for an answer counts. A task that is still in the queue says **waiting to start**. The task's page gives the start and the end to the second, and how long the task was queued if it had to wait. Web addresses in the log are links.

The list is grouped by status, each group newest first: **Queued** (waiting for a place to start), **Active** (starting or running), **Paused** (waiting for an answer, idle, or labelled for your attention as described below), **Finished** (completed, failed or cancelled) and **Archived**. A group with no tasks has no header. Click or tap anywhere on a group's header to close it, so that only the header and its task count stay, or to open it again; the chevron at its right end shows which. Every group starts open except Archived, which starts closed. Only the Active title is blue and the Paused title yellow, as the status chips are. What you opened or closed is in the address (`/?collapsed=paused+finished`, or `/?expanded=archived`), not saved on the server, so it is per device, survives a reload and works with the back button. A closed group's tasks are not read from the database.

Joseph can answer with an emoji in place of a message. When you ask for something simple and it has nothing to report, or you thank it, it may put a thumbs up or another emoji on your message, and that is its whole answer. When Joseph asks a question with a few fixed answers, such as yes or no, it can offer them as emoji buttons under its message. Press one and Joseph gets your answer and acts on it. You can choose once for each message: your choice is marked, the others are greyed, and it cannot be changed, so answer in words if you want to say something else. You can also ignore the buttons and type. Joseph may give each emoji a few words of its own, which are shown on the button beside it, so you can read them on a phone too; the buttons wrap onto more lines when there is not room for them on one.

**Previous** and **Next** under the list turn the page, and between them the list says which tasks it shows, such as `21 to 40 of 57`. The page is in the address (`/?page=2`), so a reload or the back button returns to it. The list keeps its order whatever is waiting. Instead, **Previous** and **Next** show what lies on the pages that way: a button turns yellow when a task on any page in its direction waits for you, and blue when none waits but one is running there. Yellow wins over blue, and queued tasks colour neither. The button also has a dot, which pulses for running tasks, and its label and tooltip say what is there, such as "Next page, older tasks, tasks waiting for you". A new task joins the first page at once; on a later page the list stays as you have it, and a line above it offers the new tasks.

The magnifying glass at the top of the list searches the tasks. Type part of a task's name, its repository, its branch or the name of its named workspace; each word you type has to be found in one of them, and case does not matter. The search covers every task, not only the page on show, and the colours of **Previous** and **Next** count only the tasks the search finds. Archived tasks are found too, in the Archived group, which stays closed until you open it. Status is not searched. The search is in the address (`/?search=report`), so a reload keeps it. The cross or Escape closes it and brings back the whole list.

On a phone, and on any screen narrower than 1024 pixels, the task list is in a panel that slides in from the right. The button with the list icon at the top of the page opens it, and it shows a number when tasks are waiting for you. The cross, a tap outside the panel or Escape closes it. A request for your decision is shown above the conversation.

If something comes in while you are half way through a message, you can put the message aside. There is one button for this, at the right-hand end of the message box, and it changes with what the box holds. While the box has text, the button stashes it and clears the box; Ctrl+S (Cmd+S on a Mac) while typing does the same. While the box is empty and something is stashed, the button opens the list of stashed drafts, newest first, and choosing a draft takes it out of the list and puts it back in the box. In both cases the button shows how many drafts are stashed. With an empty box and nothing stashed there is no button. A box that holds only spaces or line breaks counts as empty. A draft is only put back into an empty box, so to get at the list while you are typing, stash what you have first. The bin beside a draft deletes it after a second press. Drafts are kept on the server, so they are the same on every device you are logged in on, and they stay when the conversation is reset. The box also remembers what you were typing if the page is reloaded, on that device only.

Tasks and messages are coloured by topic, so that you can see which belong together when several things are under way in one conversation (a topic is a broad area, such as Fitness or the website, that Joseph files each message under, and the button in the conversation's toolbar shows one topic at a time). A message from Joseph has its topic's colour down its right edge, with the names of its topics above its text, each beside a dot in its colour. Your own message has the colour down its left edge once it has a topic, which it usually takes from Joseph's answer. A message with several topics takes the colour of the first. Each task in the list has the colour of its first topic down its left edge, with its topics named under its name, and so have the header of the task's own page and a permission request from the task. A message or task with no topic, or only General, has a grey edge (your own messages have none). The topic picker has a dot in each topic's colour, and its button's tag takes the colour of the topic you are viewing. The colours change as soon as Joseph files a message, sorts older ones, or renames or merges a topic.

Click or tap a task in the list to see only what Joseph has said about it. The conversation then shows Joseph's messages about that task alone, with a bar at the top giving the task's name, with its topic's colour down the edge, a link to the task's page and **Show all**. Your own messages are left out while the filter is on, since nothing records which task each one was about, and so is an emoji Joseph put on one of them. Click the task again, or **Show all**, to go back to the whole conversation at its latest message. New messages about other things are not shown while the filter is on, and **Show all** counts them. You can still send Joseph a message; the filter stays on, and your message is counted with the others. The filter is in the page's address (`/?task=<id>`), so it survives a reload, works with the back button and can be bookmarked; an address naming a task that does not exist or is archived shows the whole conversation. On a phone, tapping a task closes the tasks panel. Each task has a separate button with a terminal icon on its right edge, **Open session**, that opens the task's page; the bar over a filtered conversation has one too. Under it, a task that has completed, failed or been cancelled has an **Archive task** button, which archives it at once and takes it out of the list. With the Archived group open, an archived task has **Unarchive task** in the same place, which puts it back as it ended: completed, failed or cancelled. Neither asks first, since each undoes the other, and a second tap within a second on the button that took the first one's place is ignored. The focus moves to that button, or to the next card when the task leaves the list, and a screen reader hears "Archived" or "Unarchived" with the task's name. An archived task's scratch area or worktree is kept for a while (see [Archived tasks](#archived-tasks)), and its card says until when, or that the files have been removed. Unarchiving within that time brings back everything as it was, workspace included, so `promote_workspace` works again. After it, unarchiving brings back the task and its log alone: the scratch area or worktree has gone (the branch is still there). The agent's own runtime files always go at archive. A message matches a task only if the server recorded which tasks it was about. Messages written before the server kept that show only in the whole conversation.

The page of the list, the closed and opened groups, the search and the filter by task are kept in the address together (`/?page=2&collapsed=paused&search=report&task=<id>`), and changing one keeps the others, except that closing or opening a group, or changing the search, goes back to the first page.

There are twelve colours. Each new topic in a conversation takes the colour fewest topics have, so the first twelve topics all differ; after that colours are shared. A topic keeps its colour for the rest of the conversation, through a rename, and is the same on every device. When two topics are merged, the merged messages take the colour of the topic they joined. A new conversation starts with no topics, so the colours start again. Joseph says which tasks each message is about. When it does not, the server takes the task whose report Joseph is answering and any tasks it has just started, which is sometimes wrong. Those tasks decide which messages a filter by task shows.

**Reset conversation**, above the conversation, ends Joseph's session and starts another, which starts without this one in its context. Use it when the conversation has grown long or gone astray. Tasks carry on and report to the new one. The old agent is stopped first: if the server cannot make sure it has gone, nothing new is started, the page says so, and you can try again. Cancelling a task works the same way: a task whose agent may still be running stays open.

Nothing is lost by a reset. The **History** overlay (the speech bubbles in the header, History in the menu on a phone, or `/?history=1`) opens over the page you are on and lists every conversation, newest first, with when it began and ended, how many messages it holds and its first line, and searches the messages of all of them, newest first, in any case (`strasse` finds `Straße`). The search matches the messages with their secrets masked, as Joseph's search does, so a word that is only inside a password or token is not found. A search reads the newest 50,000 events at most; when it stops there before it has found everything, it says so and offers to search each older conversation on its own. Choose one to read it as it was, pictures and reactions included, on a page of its own (`/history/<number>`), whose list button brings the overlay back. The new Joseph is told the number of the conversation before its own and when and how it ended, and it reads that conversation's last messages, or searches any earlier one, with its own tools, so you can say "go on with what we were doing" or ask about something from last week. Old conversations are never removed.

If an agent is stopped by a permission prompt, the request appears on the dashboard and on the task's page with **Allow** and **Deny**.

A task sometimes stops and waits without telling anyone, for example by writing a question in its terminal. The server reminds it once to use its tools. If it stops again, Joseph is told what the task wrote and puts the question to you or tells the task to carry on. Such a task is labelled **stopped, no report** in the task list, and its page shows what it wrote last. A task that has been running for ten minutes with nothing new in its log or its terminal is labelled **running, gone quiet**, and Joseph tells you about it: open its page and look at the terminal. A task whose turn ended in an error, such as a rate limit, is labelled **stopped on an error**: Joseph hears of it at once, sends the task on if the error looks passing, and otherwise tells you what it says. A task whose agent has put up a prompt in its own terminal that the dashboard cannot answer is labelled **waiting at a prompt**: Joseph tells you what the prompt asks, and you answer it in the terminal on the task's page. All of these count in the number on the tasks button.

On a phone the tasks button also has a dot that shows where the tasks that are not archived stand. It is amber while a task is queued or starting (when a task needs you the number takes its place, in the same colour), blue and pulsing while any task is running, and green once every task has completed or is idle. A task that failed or was cancelled counts as finished. With no tasks there is no dot. The button's name says the same in words for a screen reader, such as "Tasks, 2 running".

Workers cannot use Claude Code's own question dialog or its plan mode, since nobody is at their terminal to answer. They are launched without those tools and ask with a tool of their own, so a question from a task always reaches you through Joseph. A Codex worker still has Codex's own question tool, so its instructions say that nobody answers that tool and that it must ask with the server's. Codex's plan mode is only entered by a person at the terminal. A Copilot worker is started with `--no-ask-user`, which takes away Copilot's question form, and Copilot's plan mode is only entered by a person at the terminal too.

### Harness, model and effort

Every session runs in a harness, with a model and an effort level. The harnesses are Claude Code (`claude-code`) and, where they are installed, OpenAI's Codex CLI (`codex`) and GitHub Copilot CLI (`copilot`). Sessions in them run side by side, Joseph can run in any of them, and Joseph in one harness starts tasks in another just as well. The top of a task's page and the header above the conversation, for Joseph itself, show all three as the table below describes. You can also ask Joseph what a task is running with.

A task in the list has less room, so its card shows a short label such as `claude-code · opus 5.5 · medium`: the harness, then the model and the effort the harness reports, or what the task was launched with until it has reported. A full model name is cut to its family and version, so `claude-opus-5-5` is `opus 5.5`. A choice left to the harness that it has not reported yet is left out. Hold the pointer over the label for the full one.

| Shown | Meaning |
| --- | --- |
| `model opus` | The session was launched with that model. |
| `default model` | The choice was left to the harness, and the harness has not yet said what it chose. |
| `model claude-opus-5-5 (default)` | The choice was left to the harness, which reports this one. |
| `model opus (claude-opus-5-5 in use)` | Launched with `opus`; the harness reports the full name. |

Effort reads the same way. The server reads both from the transcript the harness keeps: Claude Code writes each reply with the model and the effort it was made with, Codex writes each turn's model and effort in its rollout, and Copilot writes each change of model and effort, and the model of each reply, in its session log. When a Codex turn names no effort, the page shows the model's default effort from Codex's catalogue. It looks every few seconds while a turn runs, so a session shows `default` only until its agent's first reply. If you change the model or the effort in a session's terminal, the page follows about half a minute after the next reply. When the server starts, it also fills in sessions that closed without these recorded, for as long as the harness still has their transcripts.

To choose for one piece of work, say so in the conversation: "run this one on opus at high effort". Joseph passes that to `start_task`. Claude Code takes the models `fable`, `opus`, `sonnet` and `haiku`, or a full model name beginning `claude-`, and the effort levels `low`, `medium`, `high`, `xhigh` and `max`. Codex takes the models its own catalogue lists for the account it is logged in with (Codex keeps the catalogue in `~/.codex/models_cache.json`), or the ones set in `codex.models`, or a full model name beginning `gpt-` or `codex-`, and the effort levels those models take. Copilot takes the models it lists for the account it is signed in with (or the ones set in `copilot.models`) and the effort levels those models take; it has no short names, and since Copilot carries on with its own default when given a model it does not know, a name not on its list is always refused. Anything else is refused before a session is made, and Joseph tells you what the choices are. The server does not know which effort levels each model supports. Where a model lacks the level asked for, Claude Code picks its own, and the page shows both.

A session keeps what it was launched with. When work for a branch would go to the session already on it and you have asked for a different model or effort, nothing is started: Joseph tells you what that session is running with and asks what you want. You can send the work to that session as it is, or cancel or finish it first.

The defaults, for tasks and for Joseph, are chosen under **Settings** or in `AGENTS.md`, as the next section describes. For rules that always apply, see [Delegation policy: AGENTS.md](#delegation-policy-agentsmd).

### Defaults for harness, model and effort

**Settings** has a section with two groups: **Joseph**, for the agent you talk to, and **Session agents**, for the agents it starts for tasks. Each has a model and an effort level, chosen from what the harness takes, and, when there is more than one harness, a **Harness**. The section is called **Harness, model and effort** then, and **Model and effort** when there is only one. For Claude Code, **Another model** takes a full model name beginning `claude-`, and for Codex one beginning `gpt-` or `codex-`. Copilot takes only the models it lists. A name the harness does not take is refused, with the choices.

Each harness keeps its own model and effort. Choose a harness in the list and the page shows what was saved for that one; **Save** saves the harness and its model and effort together. A task Joseph starts in a harness other than the default one gets the model and effort saved here for that harness, so you can set, for example, opus for Claude Code and a GPT model for Codex, and switch between them.

What you choose is kept in the database and comes before `AGENTS.md`. **Default** means what `AGENTS.md` says (`coordinator.model` and `coordinator.effort`, `delegation.default_model` and `default_effort`), or the harness's own choice where it says nothing; the entry tells you which. The model and effort in `AGENTS.md` belong to the harness `AGENTS.md` names, so they never apply to another one. The harness marked **from AGENTS.md** is the one it names, and choosing it follows `AGENTS.md` if that changes later. The `coordinator` in those keys, and in a few other names in the configuration, is Joseph: the keys keep the word the agent was first called by. **Back to the defaults** clears the harness chosen for a group and the model and effort chosen for the harness shown.

- Session agents: the next task started without a model or effort of its own uses the new values. Tasks already running are not changed. A task you ask Joseph to run on a particular model or effort still gets that, and so does one that a rule in `AGENTS.md` covers.
- Joseph: a conversation keeps what it was started with, so a change applies from the next one. **Reset conversation** on the front page starts it.

If a harness no longer takes a saved value, because its models changed, the value is passed over and the page says so. A saved harness that is no longer installed is passed over too, and the one in `AGENTS.md` applies.

The page sets defaults. Two things come before them for a task:

- What you ask for in the conversation: "run this one on opus at high effort". Joseph passes that model and effort to `start_task` for that task alone.
- A rule in the text of `AGENTS.md`, below the front matter. Joseph reads the text when a conversation starts and passes the model and effort a rule names when it starts work of that kind. For example:

  ```markdown
  # Which harness, model and effort

  - Use haiku at low effort for documentation.
  - Use opus at high effort for coding.
  ```

A rule is plain language, so it holds as far as Joseph can tell which kind of work a request is. The order for a task is: what you ask for in a message, a rule in `AGENTS.md`, the choice on this page, `default_model` and `default_effort` in the front matter of `AGENTS.md`, then the harness's own choice. The first two reach the server as what Joseph passes to `start_task`. For Joseph's own session the order is the choice on this page, `coordinator.model` and `coordinator.effort` in `AGENTS.md`, then the harness's own choice. See [Delegation policy: AGENTS.md](#delegation-policy-agentsmd) for more on rules.

### Codex

Where OpenAI's Codex CLI is installed and logged in, the server offers it as the harness `codex`, for tasks and for Joseph itself. Nothing needs setting up beyond `codex login` as the user the server runs as: the server looks for `codex` on its `PATH` when it starts, so restart it after installing Codex. Choose it under **Settings**, name it in `AGENTS.md` (`default_harness: codex`, `coordinator.harness: codex`), or ask for it in the conversation: "run this one in codex".

A Codex session runs in its terminal UI in tmux, as a Claude Code one does, and the server passes everything it needs on the command line, so nothing is written to your `~/.codex/config.toml`: the joseph MCP server, whose tools need no approval; hooks that tell the server where turns begin and end and pass on approval requests; the instructions; and that the working directory is trusted. Codex runs hooks it has not been told to trust only when started with `--dangerously-bypass-hook-trust`, so the server starts it that way. That flag also lets hooks in a repository's own `.codex` folder run, as Claude Code runs a repository's hooks.

How a Codex worker differs from a Claude Code one:

- It runs commands in Codex's `workspace-write` sandbox, with network access. It can write to its working directory, its files folder and, in a git worktree, the repository's git folder. Anything more, such as a cache in your home directory, is an approval request, which Codex's automatic reviewer decides (`approvals_reviewer = "auto_review"`), as Claude Code's `auto` mode does. Each review is a request to the model, so it counts against Codex's limits. One that still needs a person comes to the web app as a permission request. Set `codex.sandbox` to `danger-full-access` to run without the sandbox, or `codex.approvalsReviewer` to `user` to decide every request yourself.
- A turn that fails on a usage limit, a rate limit, a plan that does not include the model, or any other error is reported as **stopped on an error**, with Codex's kind of error and its message. Codex retries some errors itself first, so the report comes once it has given up, a few seconds after the last try.
- Codex has no notification for a prompt in its terminal, so the server reads the screen every few seconds. An approval prompt, the "Trust this folder?" question, Codex's sign-in screen or any other dialog with numbered answers that stays up for two checks in a row shows as **waiting at a prompt**, with the question, within about ten seconds.
- Codex chooses its own ID for a session. Until its first turn starts the session has a provisional one, so a Codex agent that dies before then cannot be resumed and its next message starts a new one.
- Codex calls tools from small scripts it runs with its `exec` tool, so its log shows those scripts.

Joseph on Codex runs in the `read-only` sandbox with approvals off, and with Codex's shell, web search, image, browser, app and subagent tools switched off, so its only tools are the server's. Codex still adds any MCP servers in your own `~/.codex/config.toml`, which a Joseph on Claude Code would not have, so keep that file free of servers you do not want Joseph to reach.

### GitHub Copilot

Where GitHub Copilot CLI is installed and signed in, the server offers it as the harness `copilot`, for tasks and for Joseph itself. Copilot uses a `gh` sign-in when it finds one, so on a server where `gh auth status` shows you signed in there is nothing to do; otherwise run `copilot login` as the user the server runs as. The server looks for `copilot` on its `PATH` when it starts, so restart it after installing Copilot. Choose it under **Settings**, name it in `AGENTS.md` (`default_harness: copilot`, `coordinator.harness: copilot`), or ask for it in the conversation: "run this one in copilot".

A Copilot session runs in its terminal UI in tmux, as the others do, and nothing is written to your Copilot settings. For each session the server writes, in the session's runtime folder, the joseph MCP server's configuration (passed with `--additional-mcp-config`), a small plugin whose hooks tell the server where turns begin and end (passed with `--plugin-dir`, since Copilot has no flag for the hooks of one session), and the instructions, which Copilot reads from the folder named in `COPILOT_CUSTOM_INSTRUCTIONS_DIRS`. The server chooses the session's ID (`--session-id`), so a Copilot session can be resumed from its first moment. Before each launch it adds the task's own working directory, and nothing above it, to `trustedFolders` in `~/.copilot/config.json` (in `COPILOT_HOME` when that is set), so workers do not wait at "Confirm folder trust", and takes it out again once no open task needs it. It notes the entries it adds in `joseph-trust.json` beside that file and only ever takes those out, so a folder you trusted yourself, or one under it, is left alone. A task in a folder below another task's gets an entry of its own, so it keeps its trust when the other stops. Copilot then also runs the hooks and MCP servers a repository there brings with it, as Claude Code and Codex do. When in doubt the server takes trust away rather than leave it: a `joseph-trust.json` it cannot read whole stops Copilot launches until it is fixed or removed, and a folder it took out that comes back in `config.json` (Copilot writes that file too, and a Copilot that read it earlier can write an old copy back) is taken out again at the next launch or stop, so a task's folder that you trust again by hand loses that entry the same way; trust a folder above it instead. The server replaces `config.json` only while it is still as it was read, and reads it back after, but a change Copilot makes in the moment between can still be lost. Earlier versions trusted the whole workspaces, scratch or named workspaces folder, noted nothing and left it there; the first launch after an upgrade takes those entries out, once, and says so in the log, so if you had trusted one of those folders yourself, trust it again. The session's token goes to Copilot in its environment, from a launcher script only the server's user can read, which deletes itself as the agent starts, and never on a command line; the brief is on Copilot's command line, as it is for Claude Code and Codex, so on a machine shared with other users mount `/proc` with `hidepid=2` if they should not read briefs.

How a Copilot worker differs from a Claude Code one:

- With `copilot.permissions` at `allow-tools`, the default, it runs every tool and reaches any address without asking (`--allow-all-tools --allow-all-urls`). Files are limited to its working directory, the system's temporary folder, its files folder, the folders of the files attached to the messages it has been given and to the one it is started with (not those of a message still waiting in its queue, which may yet be cancelled) and, in a linked git worktree, the worktree's own git folder, when that folder links back to the worktree (not the repository's shared one, and nothing for a checkout made with `--separate-git-dir` or a `.git` file copied from elsewhere). Anything else, such as reading a file under `/etc`, or a file attached to a later message, puts up a prompt, which comes to the web app as a permission request; when you answer it there, the server answers the prompt in the terminal. These limits are Copilot's own checks of the paths a tool names, which GitHub calls heuristic: nothing in the operating system holds a shell command to them, so a worker can still reach whatever the server's user can. Copilot's command sandbox (bubblewrap on Linux) would, but it is set in Copilot's `settings.json` and has not been tried with Joseph; pass `--sandbox` in the adapter's `:args` only after checking it on your machine. Copilot has no automatic reviewer for interactive sessions to match Claude Code's `auto` mode. `allow-all` asks about nothing, and `ask` keeps Copilot's own rules, which ask before most edits and commands, every one of them a permission request in the web app.
- In every mode a Copilot worker is refused a force push, three ways. Copilot's own `--deny-tool` rules refuse a force flag straight after `git push` (they only match the start of a command: `shell(git push -f:*)` refuses `git push -f origin main` but not `git push origin main -f`). A `preToolUse` hook refuses a shell command with `git push` and `--force`, `-f`, `--force-with-lease`, `--force-if-includes`, a `+` refspec or `--no-verify` anywhere after it, or one that mentions `core.hooksPath` or git's `GIT_CONFIG_*` variables; it reads the command as text, so a harmless command that only mentions such a push is refused too, and the worker is told to write that text with a file tool. And the worker's git runs with hooks of the server's (set through `GIT_CONFIG_*` in its environment, with nothing changed in the repository), whose `pre-push` refuses any update that would not fast-forward a branch on the remote (judged from the commits as they are, not as replace refs or grafts in the repository show them), would change a tag or any other ref there that is not a branch, or would delete one, however it was asked for: an alias, a variable, a `+` refspec in the remote's settings. New tags still go through. The repository's own hooks still run after it, including hooks that a `core.hooksPath` set in the server's environment points to. None of this stops a worker that sets out to get round it (by clearing its environment, say, or changing refs with `gh api`); a protected branch on the remote does. The worker is told to push without force, or to ask. `copilot.blockForcePush = false` (`JOSEPH_COPILOT_BLOCK_FORCE_PUSH=0`) turns all three off.
- Copilot's `permissionRequest` hook runs before every tool call, including those its rules would allow, so the server relays a prompt only once Copilot has put it on the screen and announced it with a notification. The relay fails closed: your answer is typed into the terminal only when the screen and Copilot's own session log agree that the dialog is this request's, and anything the server cannot prove is left for you to answer in the task's terminal. The dialog at the bottom of the screen must be drawn whole, in a layout Copilot is known to use, and the log must show Copilot waiting on that one permission and no other. Approval from the web app is for path prompts only: the dialog must name exactly the one path the notification named, on one line, with nothing wrapped, and for a link the target it led to when the request opened (`target`, which the request shows), and the link must still lead there. It is typed only while the dialog's first answer, "Yes" (this once), is the one marked, never "Yes, and remember" or "read files in the listed directory". A path with a space, an invisible character or a box line in it, a prompt for several paths, and a shell command can only be approved in the terminal; refusing them from the web app works, as it does for other permissions. If Copilot's own prompt is back on the screen, you are told the prompt has gone and the request closes; if another dialog is showing, or the answer could not be typed for another reason, the request stays open to try again. A request for a prompt on the screen stays open across a restart of the server unless the task's agent has gone for certain (a check of its terminal that fails does not count), and one nobody answers within a day is refused in the terminal so that the worker is not left waiting. A prompt with no notification, such as "Session in use", is found on the screen within about ten seconds and shows as **waiting at a prompt**.
- A turn that fails on a rate limit, a spent allowance or any other error is reported as **stopped on an error**, with the error's message. Copilot retries some errors itself first, for half a minute or more, so the report comes once it has given up; the server keeps looking for as long as the turn lasts. A failure is reported only for the turn it happened in, never for the message that starts the next one.
- Copilot names the joseph tools `joseph-complete_task` and so on, and its instructions say so.

Joseph on Copilot is started with `--available-tools joseph`, which leaves it the server's tools and nothing else, and without Copilot's built-in GitHub MCP server. Copilot's own memory cannot be switched off for one session, so it stays on, though Joseph has no tool to store a memory with.

### Progress of tasks

A worker writes progress notes as it goes. The latest one of an open task is on its card on the front page and at the top of its page, and a note the worker marked as important has a flag there and in the task's log. A task that has been working for 15 minutes with no note shows "No progress note for 15 min" instead, counting up. At that point the server also reminds the worker, once, to write one. If another 15 minutes pass with nothing, Joseph is told, looks at what the task is doing and gives you a line. A task that has gone quiet altogether is reported as stalled instead, never as both.

**Settings** has a **Progress of tasks** section with three choices:

- **Off**: Joseph is told nothing of progress. You still hear when a task ends or needs you, and the card still shows the notes.
- **Important only**, the default: Joseph passes on notes a task marks as important, such as a change of plan, and tells you when a task has worked a long time with no note.
- **Everything**: as important only, and Joseph also gets the routine notes, at most a batch every five minutes for each task, and gives you a line when they say something new.

A change applies at once, to tasks already running too. To treat one task differently, say so when you ask for it ("keep me posted on every step of this one", or "don't tell me about this one until it's done"); Joseph passes `progress` to `start_task` for that task alone. Schedules do not take this yet.

The waits are set in the server's configuration, in milliseconds or `nil` to turn a step off: `config :joseph, :progress_reminder_after` (15 minutes, for the line and the reminder), `:no_progress_report_after` (15 minutes after the reminder), `:no_progress_report_every` (at most one report an hour for a task) and `:progress_batch_every` (5 minutes, for **Everything**).

### Archived tasks

Archiving a task stops its agent and removes the agent's own runtime files at once, but keeps the task's scratch area or worktree, or the empty directory a task with no workspace started in, for 7 days. Unarchive it within that time and everything is back as it was. After it, a sweep that runs every hour removes them. **Settings** has an **Archived tasks** section where you set the number of days, a whole number from 0 to 365; 0 removes the files when the task is archived, as before. A change applies from the next sweep, to tasks archived earlier too. With **Show archived** on, an archived task's card says until when its files are kept (adding "unless disk space runs low" while the early removal below is on), or that they have been removed. A workspace that another task still uses is kept until that task has gone the same way, and the card says so. So is a worktree with work that is not committed, which the card shows as not removed yet; each sweep tries again until the files are gone. A named workspace, a repository's own checkout (where the direct lane works) and the files a task put out for you are never removed by this.

When the disk that holds the workspaces, or the one that holds the scratch areas, has less than 10% free, the sweep removes before their time the files of archived tasks that are on that disk, oldest archive first, until it has 10% free again. So the days set in **Settings** are the most a task's files are kept, not a promise. The disk is measured again just before anything goes, and a task whose files could not all go early (a worktree with work that is not committed, say) keeps them until its own time unless the disk is short of space again then. When the clean-up cannot be sure that it may delete, because another archive, unarchive or removal is busy with the task or `df` does not answer, it keeps the files and tries again at the next sweep. Archiving or unarchiving a task while its files are being removed waits for the removal to finish. `config :joseph, :archive, low_disk_percent:` changes the figure, and `nil` turns this off. `config :joseph, :archive, keep_days:` sets the days used when none have been chosen in **Settings**.

### Files from a task

A task can put files out for you to open: a screenshot, a report, a web page. Joseph shows them in the conversation: a picture appears in place and opens full screen over the conversation when you click or tap it (close it with the cross, Escape or a tap on the dark part; **Open original** there opens the file itself), a link to a picture opens it the same way, a link to a Markdown document (`.md` or `.markdown`) opens it in the document viewer, another page or document is a link that opens in a new tab, and any other file is a download button. The document viewer shows the document over the page in the app's light or dark theme, following the device as it changes, and fills the screen on a phone. Its bar has the title (the document's first heading, or its file name), **Raw**, which opens the file as it is in a new tab, a download button and the close button; Escape, the cross, a click beside it on a wide screen and a phone's back gesture close it. In the Android app, Back closes the picture or document on show (the picture first, when one is open over a document) before it goes back a page. A link in the document to another document in the same task's files opens that one in its place, a link to one of its headings goes there, a picture in it opens in the image viewer, and a link to anywhere else opens in a new tab. A document over a megabyte (`config :joseph, :documents, max_bytes:`) is not rendered, nor is one whose page would be over four megabytes (`max_html_bytes`), as a short document that uses one reference link thousands of times can be, or that takes more than five seconds to render (`render_timeout`, in milliseconds); the viewer says so and offers the file as it is. When a message has several pictures or links to pictures, the arrows at the sides and the left and right arrow keys step through them. Ctrl, Cmd or Shift with a click, or the middle button, opens a picture in a new tab. They are also listed under **Files** on the task's page, where a Markdown document opens in the document viewer too. Each has an address of the form `https://<your address>/files/<task id>/<file name>`, which the agent prints in its terminal too. Only logged-in browsers can open them.

The agent has a folder for this, apart from the folder it works in, so nothing is put out by accident. A page among the files is shown sandboxed: its scripts run, but it cannot use your login or reach the rest of the app. Links inside the folder are not served, and nor is a file that has more than one name (a hard link). The files stay after the task is archived, so the conversation can go on showing them; the bin beside **Files** on the task's page deletes them. A video among them can be moved about in as it plays.

### Dictation

With dictation turned on, the message box on the dashboard and on a task's page has a microphone beside the paperclip. Tap it, speak and tap again, or hold it while you speak and let go. On a phone a panel above the box shows while it records, says which of the two will stop it, and stops it when tapped. The words go into the box where the caret was, for you to read and send; nothing is sent by itself. While you speak, a row above the box shows what a small, quick model hears, in faint ink, until the final text takes its place. Escape throws a dictation away. The audio is turned into text on the server and is never kept. Misheard names are then put right, and a strip of chips above the box shows each change: press one to put the words back. Dictation learns from that, and from words you retype.

It is off until `services.joseph.dictation.enable = true;` is set (without the module, until `JOSEPH_WHISPER_URL` is), and it needs a GPU to be quick. [Dictation](dictation.md) has how it works, the options, the hardware it needs and what to do without a GPU. Words it should know go in `dictation/glossary.md` in the vault, one list item each; what it learns is in `learned.md` and `rejected.md` beside it.

### Attaching files

You can attach files to a message, on the dashboard and in the message box of a task's page. Press the paperclip beside the box to choose them; on a phone that offers the photo library, the camera and your files. You can also drop files on the conversation (on a task's page, on the terminal or the message box), or paste them into the box: a screenshot on the clipboard is attached, and so are files copied in a file manager. Pasting text still pastes text.

Each file starts to upload at once and appears above the box with its name, its size and its progress. The cross beside it takes it off again. A message can be files with no text. It is not sent while a file is still uploading, and a file that was refused has to be taken off first. In the conversation your message shows its pictures small, and a click or tap opens one full screen; any other file is a button that downloads it.

Joseph cannot open a file itself. It gets the name, type, size and place of each one, and passes the files to the task that does the work, which opens them from the server's disk. On a task's page the files go straight to that task, and the task's log shows the message as the task received it, with the list of files the server added at its end. If Joseph answers a message of files with an emoji, its log quotes your text, or the files' names when there was no text.

A message takes 10 files of up to 25 MB each, of any type. Three environment variables change that (set them through `environment` in the NixOS module):

| Variable | Default | Meaning |
| --- | --- | --- |
| `JOSEPH_UPLOAD_MAX_MB` | `25` | The most megabytes in one file. |
| `JOSEPH_UPLOAD_MAX_FILES` | `10` | The most files in one message. |
| `JOSEPH_UPLOAD_TYPES` | any type | The extensions that are taken, separated by commas, such as `.png,.jpg,.pdf`. |

The server checks all three, whatever the browser says.

The files are kept in `paths.uploads` (`JOSEPH_UPLOADS_DIR`), each in a folder named after a random id, under a name the server makes from the one the file came with. They can be read by the account the server runs as and by nobody else, and are never executable. A file that is still uploading, or waiting for you to press send, is held the same way in `.staging` inside that directory, and never in `/tmp`. Only logged-in browsers can open `/uploads/...`. A PNG, JPEG, GIF, WebP or AVIF picture is shown as it is, and every other file, an HTML page or an SVG included, is only ever handed over as a download, so nothing you attach can run as a page of the app.

Attachments are kept until you delete them, so the conversation can go on showing them. To clear them, delete the folders under `paths.uploads`, all of them or the older ones, and leave `.staging` alone:

```sh
find /var/lib/joseph/uploads -mindepth 1 -maxdepth 1 -type d ! -name .staging -mtime +90 -exec rm -r {} +
```

A message whose file has gone shows it as deleted, and Joseph is told so if it tries to pass the file on. The uploads are not in the vault, so whatever backs up the vault does not back them up; see [Restoring a server](#restoring-a-server).

A proxy in front of the app needs no larger request size for this. Uploads travel over the app's WebSocket in pieces of 64 kB, which a limit on request bodies such as nginx's `client_max_body_size` does not count. The proxy does have to pass WebSockets, as it does for the rest of the app. If a browser has fallen back to long polling, each piece is sent as about 90 kB of a request, and the pieces of files that upload at the same moment can share one request: with the default of 10 files that stays under the 1 MB nginx allows by default. If you raise `JOSEPH_UPLOAD_MAX_FILES` above 12, raise `client_max_body_size` as well, by 90 kB for each file.

Stashing a draft stashes its text only. Files waiting above the box stay there, and are lost if you close the page before sending.

### Artefacts

When a task completes it names what it produced. A file or folder among those, in the directory the task worked in or in its files folder, is copied into the vault under `artefacts/<date>/<task name and ID>/`, so it is still there after the task's scratch area has been removed. A web address is recorded as a link, and anything else as a note. Nothing is copied from outside the task's own directories, and links between files are not followed.

Joseph can list what is in the store and tell a later task where to find it. The store has no page in the web app yet: open the files in the vault, or ask for one to be put in a task's files folder.

### Memory

Joseph remembers things across conversations: your preferences and corrections, facts about you and your projects, and lessons from how earlier conversations went. It saves, changes and deletes these on its own judgement and tells you in a line each time ("Saved to memory: …"). Ask it what it remembers, or tell it to forget something. A new conversation (**Reset conversation**) keeps the memory, and so does a change of Joseph's harness.

Each memory is a Markdown file in the vault: Joseph's own in `coordinator/`, and what it has learnt about a repository in `repos/<name>/`. Each folder has an index, `MEMORY.md`, which goes into the instructions at launch. A repository's memory is given to every task on that repository, whatever its harness, and tasks can read it but not change it. A task can suggest something for it when it finishes, and Joseph decides whether to keep it. Passwords, tokens and keys are refused.

The light bulb in the header (Memory in the menu on a phone, or `/?memory=1`) opens an overlay that lists what Joseph has kept, by type, for itself or for one repository. Choose a memory to open it on the **Memory** page (`/memory`), where you can read it, edit it, delete it, or import a folder of Claude Code's own memories (from `~/.claude/projects/*/memory`). You can also edit the files in the vault directly. Joseph reads them as they are whenever it looks, and the index in its instructions is read again the next time it starts. **Settings** has a switch that turns memory off: Joseph and tasks then neither see nor change it, and the files stay where they are.

Claude Code has an auto memory of its own. While Joseph's memory is on, Joseph's own agent is started with it turned off, so that Joseph has one memory and it is the server's. Workers keep Claude Code's memory as usual, beside the repository's memory from Joseph. Codex's memory feature is off for Joseph's agent. Copilot's memory cannot be turned off for one session; Joseph on Copilot has no tool to write to it, but Copilot may still add what it recalls to Joseph's messages.

### Widgets

Ask Joseph for a widget and it builds one: a small card for something you want to keep an eye on, such as today's calories against a target, whether a build is passing, or the days to a holiday. The squares icon in the header opens the widgets over whatever page you are on, and carries a dot while a widget has changed since you last looked. The dot is cleared on every device when you open the widgets on any of them. `?widgets=1` in the address opens them.

A schedule can keep a widget fresh: ask for "a widget with my calories today, updated every half hour from the food log", and Joseph makes the widget and a schedule whose task reads the log. Tasks cannot write widgets. They send the figures to Joseph as widget requests, which the server checks and keeps, and Joseph applies them without the figures passing through its conversation. It applies routine figures quietly and tells you when it makes, changes, deletes or restores a widget, or turns a request down. When a schedule is set up to feed a widget, Joseph names it as the widget's feeder, and that schedule's figures go straight into the widget without waiting for Joseph; the card then says it was updated by the schedule. Anything else the schedule asks for, such as deleting the widget or changing its layout, still goes through Joseph. A card whose figures are older than the widget expects fades and says Stale.

The Arrange button at the top of the widgets puts them in order: move a card up or down (or drag it by its grip on a desktop), make it Wide to take both columns on a wide screen, hide it, or delete it, which asks first. Changes are saved at once. Hidden and deleted widgets are listed at the end, where Show and Restore bring them back. When you delete a widget Joseph is told, so that it can offer to stop whatever keeps it up to date; hiding one tells it nothing. You can also ask Joseph to arrange them for you. The speech-bubble button on each card puts a line about that widget in the message box, ready for your question.

Widgets are files in the vault's `widgets/` folder, one folder each, which you can read and edit; your arrangement is `widgets/layout.json`. A widget that is deleted moves to `widgets/.deleted/` and can be brought back; the latest 20 deleted copies are kept (`max_deleted` in `config :joseph, :widgets`), and they do not count towards the limit for all widgets. A widget can hold series of figures over time, such as your weight each day, and draw them as a chart or a small sparkline: ask for "my weight over 90 days against a target of 78 kg by March". A figure can be drawn as a ring or a gauge as well as a bar, and a chart as lines, bars or filled areas, stacked if you like. A series of entries, such as each meal as you log it, can be drawn as daily (or hourly, or weekly) totals, counted in the widget's time zone. A widget can show a picture too, such as a rain radar map or a chart a task drew: the task puts the image in its files area, and it is copied into the widget, so the card never loads anything from another site. Pictures can be PNG, JPEG, WebP or GIF, up to 2 MB and 4,096 pixels a side, ten to a widget; SVG is refused. When a widget's data is older than it should be, Joseph is told once and looks into why. Each series is a CSV file in the widget's folder, one point to a line. Widgets have limits: 100 of them, 1 MB for a series, 8 MB for a widget and 200 MB for them all. Raise them with `JOSEPH_WIDGETS_MAX_COUNT`, `JOSEPH_WIDGETS_MAX_SERIES_MB`, `JOSEPH_WIDGETS_MAX_WIDGET_MB` and `JOSEPH_WIDGETS_MAX_TOTAL_MB` (in `services.joseph.environment` on NixOS), or with `config :joseph, :widgets` in a checkout, which also takes `max_spec_bytes`, `max_data_bytes`, `max_notes_bytes`, `max_nodes`, `max_depth`, `max_images`, `max_image_bytes` and `max_image_side`. A change that would pass a limit is refused, never trimmed, and Joseph tells you. A series of one point a day takes about 30 KB a year.

### What a task did

Joseph can read a task's own log: the messages the task was given, what it wrote in its terminal, the commands and other tools it ran and what they answered, each with its time. It can also read what the task's terminal shows at the moment, which is where a permission prompt or a question shows. So when a task sits idle without a report, runs for a long time with nothing new, or reports something that does not add up, ask Joseph what the task is doing or what happened. It looks before it answers, and before it cancels a task that seems stuck.

The log is the transcript the harness keeps. For Claude Code that is a file under `~/.claude/projects/`, or under `projects` in `CLAUDE_CONFIG_DIR` when that is set for the server, and the server finds it by the session's ID. For Codex it is the rollout under `~/.codex/sessions/`, or `sessions` in `CODEX_HOME`, found by the ID Codex gave the session. For Copilot it is `events.jsonl` in `~/.copilot/session-state/<session ID>/`, or under `session-state` in `COPILOT_HOME`. Codex calls tools, the joseph tools included, from small scripts it runs with its `exec` tool, so a Codex log shows those scripts and what they printed. It is still there after the task has ended and after it is archived, until the harness clears its old transcripts. The screen is only there while the task is alive.

Joseph gets a page of the log at a time, the latest entries first, with long entries shortened. A log holds command output, file contents and text from the web, so Joseph is told to treat it as a record and never as instructions. Secrets are replaced with `[redacted]` before Joseph sees them, by the gitleaks rules (vendored in `priv/secrets/`; `dev/secrets/update.sh` updates them) and a few of the server's own: tokens of known providers by their shape (GitHub, GitLab, AWS, Anthropic, OpenAI, Slack, Stripe, Google, JSON Web Tokens and about two hundred more), private keys, high-entropy values given to names such as `api_key`, and, whatever their entropy, values given to a name ending in `password`, `passphrase`, `secret`, `token`, `credentials` or a kind of key, or in capitals ending in `KEY`, or to `pw`, `pwd`, `PASS` or `DB_PASS`, in prose, shell, YAML, JSON or a Markdown table, with Markdown round the name or a no-break space or full-width colon by it; the credentials in an `Authorization` header, all of it when the scheme is not a known one, and after `Bearer` or `Basic`; cookies; Claude Code's OAuth tokens and Tailscale keys; the password in an address, or a token as its user; secrets in an address's query (`?sig=`, `?key=`); and the password in `mysql -pX` or `sshpass -p X`. A token is found whatever follows it: a full stop, a bracket or the rest of an address. Where it cannot tell where such a value ends, more is replaced: after `password:` the rest of the line goes, and a quote that never closes takes the rest of the text. A text over 1 MB, or one that cannot be scanned within its time limit, is withheld whole. A secret under any other name, printed with nothing to mark it, or encoded, is not caught. The transcript file itself is not changed.

The task's page in the web app does not show this log. It shows the terminal and the events the server recorded.

### Plan usage

The chart icon in the header opens the **Usage** panel over whatever page you are on. On a wide screen it hangs under the icon; on a phone it comes up from the bottom as a sheet. The icon, Esc, a click or tap outside the panel and its close button all close it, and the focus goes back to the icon. While it is open it follows new figures as they arrive. The address `/usage` opens it over the dashboard.

The panel shows how much of each plan's allowance is used: the Claude subscription behind Claude Code, the ChatGPT plan behind Codex and the GitHub Copilot plan behind Copilot. Each window or model limit has a row with a meter, the share used, when it resets and how old the figure is. The tick on a meter marks where an even pace through the window would be now. Joseph reads the same figures with its `get_usage` tool.

Each row comes from one source, and nothing is blended:

- Claude's five-hour and weekly windows come from Claude Code's status line input, which is documented. Every agent the server starts gets a status line command that saves only those figures, readable by the server's user alone, in the session's runtime folder, and prints nothing, so these agents show no status line of their own. When the figures have not changed it touches the file, so the age shown is when Claude Code last gave them. The command needs jq; without it the panel and `get_usage` say so. Figures arrive once an agent has had a reply.
- Each Claude model's own limits (such as Fable's weekly limit) come from Anthropic's OAuth usage endpoint, which is not documented; Omarchy reads it the same way. A model with a five-hour and a weekly limit gets a row for each, and a limit of a length the server does not know, such as a monthly one, is left out. The server reads Claude Code's access token from `.credentials.json` in Claude Code's folder (`CLAUDE_CONFIG_DIR`, or `~/.claude`), which must be a regular file or a link to one, and asks at most every 15 minutes (see below for when it asks). It never writes the file or refreshes the token, and the token is never stored or logged. The time of the next check is kept in the database, so a restart does not ask sooner than 15 minutes after the last check, or sooner than Anthropic's Retry-After. With no Claude sign-in on the server the panel says so in a quiet note. When the token has lapsed it says **Paused** until Claude Code runs again and renews it, and when the sign-in has expired it says **Sign-in expired**: run `claude auth login` as the server's user. When Anthropic turns checks away (429), or the endpoint changes shape, the last figures stay, marked stale.
- Codex's five-hour and weekly windows come from `codex app-server`, asked with `account/rateLimits/read` (experimental in Codex 0.177). The server starts it only when it has a check to make, and stops it after ten minutes with no check. It runs in a folder of the server's own under the runtime location, and a hung app server holds up none of Claude's checks. If it dies it is started again at the next check. The panel warns when Codex says the account may not use its plan now.
- Copilot's monthly allowance of AI credits (its `premium_interactions` quota) comes from Copilot CLI's headless server (`copilot --headless --stdio`), asked with `account.getQuota` and `account.getCurrentAuth` (both experimental in Copilot CLI 1.0.108), which use none of the allowance. The server starts it for each check and stops it once it has answered. The row is **Monthly**, with the reset at the start of the next month. The panel warns when the allowance is spent and the plan allows no more use. Copilot also has session and weekly rate limits, which it shows in its own `/usage` but does not give through that server, so they are not shown; a turn that fails on one is reported as stopped on an error, and asks for fresh figures.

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

When a source names another account or plan, that harness's figures are cleared and start afresh. Every reading is also kept for 30 days in `usage_samples`, for the burn rate planned next, with the account and a generation number that goes up at each change of account or plan, so that two accounts' figures are never read as one series. A figure that has not changed is kept as a sample at most every five minutes. `JOSEPH_USAGE=0` turns all of it off.

### The terminal

The terminal on a task's page is the agent's own. Any number of browsers can watch it. A window on its own just types into it and sets its size. When another window is attached to the same task, the bar above the terminal says so and offers **Take control**, which makes yours the only window that can type and resize until you release it or the other windows leave; the others then show "Watching: another window has control".

Below the terminal is a message box. Typing in the terminal sends keystrokes straight to the program, whatever it is doing, and nothing is recorded. A message sent from the box goes into the task's input queue instead: it is recorded in the log with your device, delivered when the agent is ready for it (during a turn if the agent can take it then, otherwise when the turn ends), and never dropped. On a phone the box is also the easier place to write a long message. Hold Shift to select text with the mouse when the program in the terminal is using the mouse itself.

The wheel or a trackpad scrolls the terminal one line for each line's height of movement, about as far as it would scroll the page. Where the program uses the mouse, as Claude Code does in its fullscreen mode, the scrolling is sent to the program and it scrolls its own history; hold Shift to keep it from the program. Otherwise it moves the scrollback the page holds, or is sent as arrow keys to a full-screen program that does not use the mouse. A hard flick is held to a page at once and five pages a second. The server starts Claude Code with `wheelScrollAccelerationEnabled` set to `false`, so that it scrolls one line for each step and does not speed up on top of that; an agent started before this was added keeps the faster scrolling until it is started again. Another program may scroll several lines for each step, as `less` and Vim do.

Copy and paste work with the browser's clipboard:

- Claude Code uses the mouse itself. Drag over text in it and it copies the selection when you let go; the server passes the copy on to your browser's clipboard, and the bar above the terminal says how many characters were copied. Anything else a program in the terminal copies, to a tmux buffer or with an OSC 52 sequence, arrives the same way.
- Shift and drag selects in the browser instead, and copies when you let go. So does a double click on a word where the program is not using the mouse. A selection made this way covers what is on screen and the scrollback the page holds; a full-screen program such as Claude Code keeps its own history, so scroll and select inside it without Shift.
- Paste with the keyboard (Ctrl+V, or Cmd+V on a Mac), the browser's menu or the paste button on the bar (a clipboard). A paste of several lines goes in as one piece when the program has asked for bracketed paste, as Claude Code and most shells do, so nothing runs until you press Enter. One paste can be up to 1 MB.
- The copy button on the bar (two sheets of paper) copies the selection if there is one and otherwise the whole screen as it shows, and shows a tick for a moment once it has. On a phone, where you cannot drag over the terminal, use copy for the screen and paste for the clipboard.
- Some browsers, Safari on an iPhone among them, only let a page write to the clipboard right after a tap. When that happens the copy button gets a dot and a brighter fill, and a screen reader calls it "Copy ready": tap it and the text is on the clipboard. The same happens when the page was in the background at the time of the copy.

A program in the terminal can put text on your clipboard but cannot read it. The clipboard is read only when you paste. tmux's paste buffers belong to the one tmux server that every agent runs in, so a copy made in one task's terminal also reaches the terminal of any other task you have open.

## Delegation policy: AGENTS.md

Joseph's policy is `AGENTS.md` in the config folder (`paths.config`, or `JOSEPH_CONFIG_DIR`). Without a file, the starter template in `priv/templates/AGENTS.md` applies. The front matter is enforced by the server and the text below it is guidance for Joseph. An edit to the front matter takes effect on the next task. A file the server cannot read as a policy, or one that names a model or effort its harness does not take, stops new tasks until it is fixed.

```markdown
---
delegation:
  default_harness: claude-code # or codex or copilot, where installed
  default_model: sonnet    # left out, the harness chooses
  default_effort: medium   # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
coordinator:               # Joseph's own session
  model: opus
  effort: high
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_finish: pull-request # pull-request | push | none
  git_mode: mixed          # branch | direct | mixed
---

# How to coordinate

- Never do work yourself; always delegate.

# Which harness, model and effort

- When the user names a model or effort, use it.
- Use haiku at low effort for README and other documentation edits.
- Use opus at max effort for anything that touches the scheduler.
```

Standing rules about which harness, model and effort to use for which kind of work go in the text, in plain language, as in the last section above. Joseph reads the text when it starts, and its instructions list the harnesses, the models and effort levels each takes, and the defaults, so it can apply a rule when it calls `start_task`. A rule is guidance for Joseph's judgement. When Joseph names nothing, the server applies what you chose under **Settings**, and failing that the defaults in the front matter. What you ask for in a message comes before all of these. An edit to the text reaches Joseph the next time it starts, so use **Reset conversation** after changing the rules.

Some habits are built into Joseph's own instructions, so a fresh install and an existing `AGENTS.md` both have them: it names a task by its name in a message (the task ID goes only in the `about` list), and it links to files in a task's files area by file name, never to a folder.

| Setting | Meaning |
| --- | --- |
| `default_model`, `default_effort` | What a task in the default harness is launched with when Joseph names neither. Left out, or set to `default`, the harness chooses. They are not carried over to a task started in another harness. A value chosen under **Settings** in the web app comes before these. |
| `coordinator.harness`, `coordinator.model`, `coordinator.effort` | The same for Joseph's own session. The harness is `default_harness` unless set. A change applies to the next conversation. A model or effort chosen under **Settings** comes before these. |
| `reuse: per-workspace` | A repository and branch, or a named workspace, has one session at a time. More work for it goes to the session already there. |
| `reuse: new` | Every request is its own session. A second one for the same branch waits for the first. |
| `reuse: per-topic` | Enforced as `per-workspace`. Matching by subject is left to Joseph. |
| `when_busy: queue` | Work for a session that is in the middle of a turn is sent to it as a message. Claude Code, Codex and Copilot read it during the turn; the session cannot complete without having been shown it. |
| `when_busy: new-session` | A second session is made, and waits until the first has finished with the workspace. |
| `when_busy: ask` | Nothing is done and Joseph asks you. |
| `max_concurrent` | How many tasks may be in a turn at once. `0` means no limit. Tasks over the limit wait and start by themselves. |
| `workspaces.default` | Where a task works when Joseph does not say: `scratch` or `none`. |
| `workspaces.scratch_ttl` | How long a scratch area is kept after its task has finished: `7d`, `12h`, `30m`. |
| `workspaces.repo_finish` | How a task in a repository has to end: `pull-request` (the default), `push` or `none`. See below. |
| `workspaces.git_mode` | The git mode of a repository that names none in the server's configuration: `branch`, `direct` or `mixed` (the default). See [Git modes](#git-modes). |

Joseph chooses where each task works:

| Workspace | What the task gets | What happens to it |
| --- | --- | --- |
| `scratch` | An empty directory. | Removed once the task has been archived for the days set under [Archived tasks](#archived-tasks), or once the task has been finished for `scratch_ttl` and is not archived. |
| `repo` | A place to work on a listed repository. On the branch lane it is a git worktree on a branch of its own, at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>`. On the direct lane it is the default branch, in the listed checkout itself. See [Git modes](#git-modes). | A worktree is removed once the task has been archived for those days. One with work that is not committed is kept, and the branch always stays. A new task on the same branch while the worktree is kept works in it. The listed checkout is never removed. |
| `named` | A directory in the vault, under `workspaces/`, with a name such as `research/espresso`. A later task that gives the same name works in the same directory. | Kept. The server never removes it; delete the directory yourself when you are done with it. |
| `none` | Nothing, for a task that only uses tools. Its agent starts in an empty directory. | That directory is removed once the task has been archived for those days. |

A name for a named workspace is one or more parts joined by `/`. Each part begins with a letter or a digit and goes on with letters, digits, `.`, `_` and `-`. One named workspace cannot be inside another. A request for a named workspace that a task is already working in goes to that task, as it does for a repository and branch.

If a task's scratch area turns out to be worth keeping, ask Joseph to keep it. Once the task has finished, and while its area is still there, Joseph can move the area into the vault as a named workspace (`promote_workspace`). That includes an archived task whose area has not been removed yet.

## Work on a repository

Two settings govern work on a repository, and they answer different questions:

- The **git mode** says where a task works: on a branch of its own, or directly on the default branch. Each repository has one, set in the server's configuration, and `workspaces.git_mode` in AGENTS.md is only the mode of a repository that names none.
- **`workspaces.repo_finish`** in AGENTS.md says what a task has to do with its work before it may complete: push it and open a pull request, push it, or nothing. It is one rule for every repository.

So the mode chooses the lane, and `repo_finish` chooses how strict the ending is on whichever lane the task is on.

### Git modes

A task works on a repository in one of two ways, called lanes:

- On the branch lane the task gets a git worktree of the listed checkout, on a branch of its own. A new branch is cut from the remote's default branch as it is after a fetch, so a stale checkout does not give a task old files. If the fetch fails, the branch is cut from what the machine last saw of the remote, and in a repository with no remote from the checkout's current commit. The task ends by pushing its branch and opening a pull request.
- On the direct lane the task works on the repository's default branch itself and ends by pushing to it, with no pull request. One task works there at a time.

Each repository has a git mode that says which lanes are open:

| Mode | What tasks do | Use it for |
| --- | --- | --- |
| `branch` | Every task takes the branch lane. A request for the direct lane is refused and nothing starts. | A repository whose changes should all go through a pull request. |
| `direct` | Every task takes the direct lane. A request for a task branch is refused and nothing starts. | A repository where each piece of work builds on the last and nothing waits for review, such as a log that is added to several times a day. |
| `mixed` | Joseph chooses the lane for each task. A task takes the branch lane when Joseph does not say, since that lane cannot put work on the default branch that nobody has looked at. The same goes for a scheduled task, unless its schedule names a lane. | A repository that gets both kinds of work. |

Set the mode with the repository, in the NixOS configuration:

```nix
services.joseph.repos = {
  albaticket = "/home/garth/src/albaticket";   # no mode of its own
  joseph = {
    path = "/home/garth/src/joseph";
    mode = "branch";
  };
  fitness = {
    path = "/home/garth/src/fitness";
    mode = "direct";
  };
};
```

Without NixOS, list the modes in `JOSEPH_REPO_MODES` beside `JOSEPH_REPOS`. A repository that names no mode has `workspaces.git_mode` from AGENTS.md, and that is `mixed` unless you set it. A repository given as a path alone, which was the only form before there were modes, is therefore `mixed`: set `branch` on any repository that must never be pushed to directly.

Joseph sees each repository's mode (`list_repos`, and its instructions list them when it starts) and each task's lane (`list_tasks` and `get_task`, under `workspace`). You can tell it which lane to use in a message, as in "log this straight to main", or write a rule in the text of AGENTS.md.

### The direct lane

The direct lane works in the listed checkout itself, on its default branch. There is no second clone, and no worktree either: git does not let a worktree check out a branch that the main checkout already has. The repository must have a remote. The server uses the checkout's own remote, `origin` or, when there is no `origin`, the first one, whatever it is called.

Because a task works in your checkout, the server checks it before each task's agent starts, in this order: it must be on the default branch, with nothing that is not committed; then the server fetches, and it must have no commit the remote lacks; then the server fast-forwards the default branch to where the remote has it. It never does anything but fast-forward. If any check fails, the server changes nothing, the task fails before its agent is launched, and Joseph is told what was found and where, so that it can ask you. What is there may be the only copy of your work or of an earlier task's. The same happens when the remote cannot be reached. To put it right, go to the checkout and commit and push, stash or discard what is there, or switch back to the default branch, or have Joseph send a task in a scratch workspace to do it. The next task then starts.

So keep the listed checkout on its default branch and clean if the repository uses the direct lane, and do your own work in a worktree or another clone. The task branches of the branch lane are local branches of the same repository, and each lives in its own worktree under `<paths.workspaces>/<repo>/worktrees/`, so they never get in the direct lane's way.

The default branch is the one the remote names as its default.

Only one session works in the checkout at a time. A second request for the direct lane of the same repository is handled like any request for a busy workspace: `reuse` and `when_busy` decide whether it goes to the session already there as a message, waits as a session of its own, or comes back to you as a question. A session that waited gets its own checks, fetch and fast-forward when it starts.

The task is told to commit on the default branch and push with `git push <remote> <branch>`, and to open no pull request. If the push is rejected because someone else pushed first, it is told to run `git pull --rebase <remote> <branch>`, settle any conflict and push again, and never to force a push. `complete_task` is refused while the checkout has changes that are not committed, or commits that the remote's default branch does not have, as on the branch lane, and the task's `pr_url` stays empty. A commit on the default branch counts as not pushed even when a task branch in the same repository happens to contain it. Once the task has pushed, the checkout is level with the remote, so there is nothing to catch up afterwards.

### How a task in a repository ends

Work that exists only in a task's worktree can be lost, so there is a standing rule for every task in a repository. This section describes it for a task on a branch of its own; the direct lane's version is above. The task commits all of its work on its own branch, pushes the branch to `origin`, and opens a pull request against the repository's default branch, or updates the one the branch already has. It never merges into the default branch or pushes to it. Merging is yours to do, from the pull request.

The server tells each such task the rule when it starts it, so Joseph does not have to write it into a brief, and the server checks the worktree when the task calls `complete_task`:

| The worktree has | What happens |
| --- | --- |
| Nothing new, or everything committed and pushed | The task completes. A task that only read needs no commit, push or pull request. |
| Changes that are not committed, or files git neither tracks nor ignores | The task is not completed. It is told which files, and to commit and push them. |
| Commits that are on no remote | The task is not completed. It is told to push the branch. |
| Commits, in a repository with no remote | The task completes, and its report says that only this machine has the commits. |

A commit counts as not pushed when no remote has it and no other local branch has it either. A branch that holds only what it was made from is therefore clean, even when your own checkout is ahead of the remote. The check fetches nothing: it goes by what the machine last saw of the remote, which a push brings up to date.

A task that really cannot commit or push (the remote refuses it, say) can complete by giving its reason. Its report then begins with what is left in the worktree and why, Joseph is told to put that first in its summary to you, and the session's log has a `Completion refused` entry for each attempt that was turned back.

The pull request's address is kept on the task. The task gives it when it completes. If it gives none and the branch has been pushed, the server asks `gh pr view` for it, which needs `gh` installed and logged in for the user the service runs as; if `gh` is missing or has no answer within ten seconds, the task has no pull request recorded. The address is shown as a link on the task in the dashboard's list and at the top of the task's page, Joseph includes it in its summary, and `list_tasks` and `get_task` return it as `pr_url`.

To change the rule, set `workspaces.repo_finish` in the front matter of AGENTS.md. It applies to tasks started after the edit, and to every completion from then on:

| Value | The task is told to | Completion with work not committed or pushed |
| --- | --- | --- |
| `pull-request` | Commit, push the branch and open a pull request | Refused |
| `push` | Commit and push the branch | Refused |
| `none` | Nothing | Allowed, and named in the report |

With `none`, say in the text of AGENTS.md, or in the conversation, what you want done with a task's branch, and Joseph will put it in the brief. Rules that add to the standing one, such as a naming scheme for branches or who should review, go in the text too. If AGENTS.md cannot be read as a policy, `pull-request` applies, so a slip in the file does not switch the check off.

The values of `repo_finish` are named for the branch lane. On the direct lane, `pull-request` and `push` both mean commit and push to the default branch, and `none` switches the rule and the check off there as well.

Agents open pull requests with `gh`, so it has to be installed and logged in (`gh auth login`, or a `GH_TOKEN` in the service's environment) for the user the service runs as, and that user has to be able to push to `origin`.

## Schedules

A schedule is a file in the vault, in `schedules/` (`/var/lib/joseph/vault/schedules/` unless `paths.vault` says otherwise), named `<id>.md`. The ID is lower-case letters, digits, `-` and `_`, begins with a letter or a digit, and has at most 64 characters. The front matter says when the schedule fires and what a firing does, and the text below it is the brief or message that is sent:

```markdown
---
when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
tz: America/Toronto
action: new-session        # new-session | send-to-session
workspace: { type: repo, repo: albaticket }
harness: claude-code
model: opus                # or default; leave out for the configured default
effort: high
overlap: skip              # skip | queue | parallel
missed: run-once           # skip | run-once | run-all
report: digest             # digest | interrupt | silent-unless-attention
---
Check for outdated NuGet and npm packages, update patch
versions, run the tests, and open a PR if they pass.
```

| Key | Default | Meaning |
| --- | --- | --- |
| `when`, `every` or `at` | none; give exactly one | A cron expression of five fields, an interval such as `6h`, `30m` or `1d`, or one date and time. A date and time with no offset is a time on the clock in `tz`; one that ends in `Z` is an instant in UTC. |
| `tz` | `Etc/UTC` | The time zone `when` and `at` are read in, by its IANA name. It has to be a zone the time zone database has. See [Time zones](#time-zones). |
| `action` | `new-session` | `new-session` starts a task with the text as its brief. `send-to-session` sends the text to the session named by `session`. |
| `session` | | The session to send to. Needed with `send-to-session`, and only allowed there. |
| `workspace`, `harness` | what `AGENTS.md` says | Where and in what a new session runs, as for any task. Only with `new-session`. A `repo` workspace takes `repo` and an optional `branch`, and may name a `lane`; see [The lane of a scheduled task](#the-lane-of-a-scheduled-task). |
| `model`, `effort` | the configured default | What each task the schedule starts runs with, as `start_task`'s `model` and `effort`: they come before the model and effort chosen under **Settings** and in `AGENTS.md`, and `default` leaves the choice to the harness. Only with `new-session`. A value the harness (the schedule's own, or the default harness) does not take is refused when the schedule is written, and a file that has one is listed with the problem and fails each run. When Joseph changes a schedule, it keeps the model and effort the schedule has unless you ask for others or ask for them to be cleared. |
| `id` | the file's name | May be left out. If given, it has to match the file's name. |
| `overlap` | `skip` | What to do when the last run is still going. |
| `missed` | `run-once` | What to do about runs that fell while the server was down. |
| `report` | `digest` | How Joseph tells you about a run. |
| `paused` | `false` | `true` keeps the schedule from firing. |

Add, edit or delete a file at any time. The server reads the folder again every five seconds, so there is nothing to restart and nothing to rebuild; schedules are never part of the NixOS configuration. The files may equally arrive through whatever syncs the vault.

A file that cannot be read as a schedule is left out, and the server's log says why, with every problem found in the file (`journalctl -u joseph` on NixOS). The Schedules page lists such files too. The other schedules are not affected, and the file is taken up again once it is mended. Any other key in the front matter counts as a problem, so a misspelt one is caught. Every `.md` file in the folder is taken for a schedule; files of other kinds, and names that begin with a dot, are ignored.

You do not have to write the files yourself. Ask Joseph: "run the dependency check every weekday at 07:30", "remind me at nine tonight to call the vet", "in two hours, look at the build again". Joseph makes the schedule with its `create_schedule` tool and tells you when it will next run. It can also list, pause, resume and delete schedules. The Schedules page (the clock in the header, or Schedules in the menu on a phone) shows them all, with a button to pause each. It says when each one runs in words, such as "Every Monday at 07:30" or "Every 6 hours", with the expression from the file in small type below; one it cannot put in words is shown as the expression.

### Time zones

The server keeps time in UTC. Every instant it stores is UTC and every calculation is done there, whatever time zone the machine is set to. Nothing about scheduling reads the machine's zone, so you do not have to change it.

Your own zone comes from your browser. Each page tells the server the browser's zone by its IANA name, such as `America/Toronto`, when it connects and again whenever you come back to it. A name is used because an offset such as `-05:00` is wrong for half the year. The server keeps the zone last reported by each logged-in browser.

When you ask for something at a time on the clock, that time is in your zone:

- Joseph passes the time on as you said it and never converts it. The server places it in the zone of the browser your last message came from. If that message came from no browser, it uses the zone a browser reported most recently.
- If you name a zone or a place ("21:00 London time"), that zone is used.
- The zone is written into the schedule's file as `tz`, and Joseph tells you the next run as your clock will show it, with the zone.
- If no browser has reported a zone yet, a schedule that goes by the clock is refused and Joseph asks which zone you mean. Set `JOSEPH_DEFAULT_TIME_ZONE` to an IANA name to give the server a zone for that case.

A schedule keeps the zone it was made in. "21:00" in `America/Toronto` fires at 21:00 in Toronto in winter and in summer, and it still does when you open the app from another country. To move a schedule, change its zone on the Schedules page, edit `tz` in its file, or ask Joseph. The same times on the clock then apply in the new zone.

`every` is a plain interval and counts seconds, so `1d` is 24 hours even on a night when the clocks change. An `at` that ends in `Z`, such as `2026-12-20T14:00:00Z`, is an instant in UTC. Neither has a zone, and "in two hours" is stored as such an instant. A file with no `tz` is in UTC.

On the two days a year when a zone's clocks change:

- A time that the clocks skip when they go forward (02:30 on a night when 02:00 becomes 03:00) fires once, at the moment of the change.
- A time that comes twice when the clocks go back (01:30 on a night when 02:00 becomes 01:00) fires once, at the first of the two. A cron expression whose hour is `*` or `*/n` fires in both hours, because it asks for every hour that passes.

The Schedules page shows each next and last run in your browser's zone, like every other time in the web app. It names the schedule's own zone, and when that differs from your browser's it gives the time there as well.

The zone rules come from the IANA time zone database, built into the server through the `tz` package. It needs no network and does not use the machine's copy of the database. Governments change their rules a few times a year, and a new release of the data arrives when the package is updated: `mix deps.update tz`, then the new `hash` in `nix/package.nix`, then a rebuild.

### What the scheduler does

The scheduler looks once a second for schedules that are due. A schedule that is new, or whose file has changed, counts from the moment the server reads it, so a paused schedule that is resumed does not make up for what it missed.

From the `sm` width up, the clock in the header of every page links to the Schedules page. The link also shows the schedule that runs next: its name, and below it how long until it runs ("in 35 min", "in 2 h 10 min", "in 3 days", "now"). Paused schedules are left out. When nothing is due to run, the link is the clock alone. A screen reader hears the next run, and the tooltip gives its full name and its time in your zone. On a phone the clock is not in the header: Schedules in the menu shows the same schedule and countdown under its name.

- `action: new-session` starts a task through the delegation policy, as if Joseph had started it. The task's origin is `schedule/<id>`, and its report goes to Joseph.
- `action: send-to-session` sends the text to the session named by `session`, by name or ID. `session: coordinator` sends it to Joseph as a report, which is how a reminder reaches you.
- `missed` applies to a run whose time passed more than a minute ago, which means the server was not running. `skip` drops it, `run-once` runs once however many were missed, and `run-all` runs once for each.
- `overlap: skip` drops a run while the task from the run before has not ended. `queue` and `parallel` both hand the run to the delegation policy, where `max_concurrent` and `when_busy` decide whether it waits. A queue kept by the scheduler itself is not built yet.
- A run that cannot start is reported to Joseph. After three in a row the schedule is paused in its file.

### The lane of a scheduled task

A schedule whose workspace is a repository can say which [lane](#git-modes) its tasks take:

```yaml
workspace: { type: repo, repo: notes, lane: direct }
```

`lane` is `branch` or `direct`, and it means what it does for any task. Leave it out and each run takes the lane the repository's git mode gives a task that names none: the branch lane in a `branch` or `mixed` repository, the direct lane in a `direct` one. So a scheduled task in a `mixed` repository takes the branch lane unless the schedule names `direct`, and a schedule file written before there were lanes keeps its meaning. The direct lane takes no `branch`, and only a `repo` workspace has a lane.

Ask Joseph for the lane in words ("every evening, add the day's notes straight to main"), or write it in the file. To change it later, use the Lane box on the Schedules page, which appears for a schedule in a `mixed` repository and for any schedule that names a lane, edit the file, or ask Joseph, which sends the whole schedule again.

The lane is checked against the repository's mode when the schedule is made or changed, with the same refusal a task gets: `direct` in a `branch` repository and `branch` in a `direct` one are refused, and nothing is written. Two things can still leave a schedule with a lane its repository does not allow: a file edited by hand, and a mode changed after the schedule was made. Such a schedule is never moved to the other lane. Each run fails and Joseph tells you the reason, the third failure in a row pauses the schedule, and until then the Schedules page marks it "cannot run" and says why. Take the lane off, change it, or put the repository's mode back. A `lane` that is neither word, or one on a workspace that is not a repository, makes the file one that cannot be read as a schedule, like any other mistake in it.

Only one session works on a repository's direct lane at a time, so a run can find it taken:

- By the task from the schedule's own last run. `overlap` decides, and `skip`, the default, drops the run. The Schedules page shows `skipped_overlap` as the last outcome.
- By any other session. The delegation policy decides, as for any busy workspace. With the default `when_busy: queue` the brief goes to the session already there as a message, and that session does the work when its turn ends (`joined`). With `reuse: new` or `when_busy: new-session` the run becomes a session of its own that waits and starts when the lane is free (`queued`). With `when_busy: ask` nothing starts (`skipped_busy`), and Joseph is told which task is in the way and asks you what to do.

In each case the run is in the log and on the Schedules page, and the next run comes at its usual time.

### The editor

With `services.joseph.editor.enable = true`, a workspace opens in VS Code in the browser. The workspaces overlay has **Open in VS Code** on each row and a task's page has it beside its workspace. The link opens a new tab with that folder: the file tree, search, the git view, extensions and a terminal.

The editor is [openvscode-server](https://github.com/gitpod-io/openvscode-server), run as `joseph-editor.service` by the account the server runs as. Its version is the one in the host's nixpkgs, so it changes only when you update that. Telemetry is off. Extensions come from [Open VSX](https://open-vsx.org), not Microsoft's marketplace, which only Microsoft's own builds may use; the ones you install are kept in `editor.dataDir` and run as that account.

How it is kept private:

- The editor listens on a Unix socket, `/run/joseph-editor/editor.sock`, in a folder only the server's account can enter. It has no TCP port, on loopback or anywhere else, and no login of its own.
- The web app serves it under `/vscode` and passes on only what a logged-in browser asks for. A browser that is not logged in gets the login page, and nothing it sends reaches the editor.
- Nothing another site starts reaches the editor. The browser says where each request began (`Sec-Fetch-Site`), which a page cannot change, and the web app passes on only requests that a page of the app or of the editor started. The editor's own page may also be opened from a bookmark, an address you type, or a link in another program. A link, pop-up, frame or form on another website is refused, and so is a browser too old to send that header (before Safari 16.4, Chrome 76 or Firefox 90). The editor's websockets must also come from the app's own origin exactly, scheme, host and port: `services.joseph.url`, and each of `origins`, which takes the scheme and port of `url` when written without them (`//10.0.0.5`).
- Two of the editor's pages open as a page at all: the editor itself, and the page that hosts its extension worker, which opens only as a frame inside the editor. Everything else the editor has, the other HTML in its package included, is sandboxed and cannot run a script as a page of the app.
- A link names a workspace, never a path: `/code/<workspace id>` or `/code/repo/<name>`. The server looks up the folder and checks it before it sends the browser to `/vscode/?folder=<path>`, and checks the folder again when the editor's page is asked for. A folder opens only when it is a workspace the server knows, or inside one: a listed repository's checkout, a task's worktree, a scratch area, a named workspace, or the private folder of a task with no workspace. It must be in `paths.workspaces`, `paths.scratch` or the vault's `workspaces` folder (a listed checkout may be wherever `repos` puts it), written with no `..`, and with no symbolic link anywhere on the way down. **Open Folder** inside the editor is held to the same rule, and a `.code-workspace` file or an empty window is refused.
- The editor's address takes `folder` and nothing else. VS Code would also read a `payload` there, which can name an extension to load and run, so an address with one is refused.
- A file from a workspace never opens as a page of the app, where a script in it could act as you. The editor's previews run in a separate origin (`vscode-cdn.net`, Microsoft's host for them), so the browser needs the internet for a Markdown preview or an extension's page.
- Your session cookie is not passed to the editor, nor is an `Authorization` header, the address of the page you came from, or what a proxy in front of the server said of the request (`Forwarded`, `X-Forwarded-*`). The server logs which folder a browser opened and why a request was refused, never a query string or a header.
- Logging a device out, from its own menu or in the settings, restarts the editor. Its connections are closed at once, and so is every other browser's, and nobody is let back in until the editor has restarted, which takes a second or two; a browser that opens the editor meanwhile gets a page that says so and tries again by itself. The restart ends every terminal open in the editor and whatever runs in it, on every device, so save your files before you log a device out. This is deliberate: the editor keeps a terminal running after its browser has gone, a closed connection does not end it, and the editor cannot say which browser opened which.
- The editor is shut before the device is logged out, and the server keeps that in a file (`/run/joseph/editor-hold`), so restarting the server does not open the editor again. It opens only when the server sees another run of `joseph-editor.service`: systemd writes the unit's invocation ID to `/run/joseph-editor-run/id` as root before each start, where the server's account can read it and cannot change it. That account still owns the hold file and can restart the server, so this does not stop someone with a shell as that account from opening the editor again (see below). If the restart never happens (the path unit is stopped, say), `/vscode` answers 503 until you restart the editor yourself: `systemctl restart joseph-editor`.

What it does not do: the restart at a logout ends what a terminal started in the ordinary way, which is everything in the editor's control group. It does not contain someone who had a shell there. A process can leave that group before the restart (`systemd-run --user`, a tmux server of the same account, cron), and one running as the server's account can delete the server's own files. As with a task's terminal, the login is the boundary: log a device out because you no longer use it, and do not count on that to undo what was done from it.

The folder rule is likewise about what the links and the editor's page open. The editor's terminal is a shell as the server's account, and **File > Open File** reads anything that account can. A logged-in browser already has that reach through a task's terminal, so the login is what protects the machine. Do not turn the editor on where a logged-in browser should not have a shell. The same goes for what you open in it: an extension you install runs as that account, and so does whatever a repository's files make the editor run once you trust the folder.

Known limits:

- Signing in to GitHub or another service from inside the editor does not complete. Such a sign-in sends the browser back from the other site to the editor's `callback` page, which is a request another site starts, so it is refused. Git on the host keeps using the credentials the server's account has.
- An action of the editor that reloads it with more than a folder in its address is refused. Starting an extension under development (F5) is one: it adds a `payload`.
- A terminal runs until its shell exits or the editor restarts. Closing the tab does not end it, and neither does `editor.reconnectionGraceTime`, which only bounds how long the editor keeps a window's extension processes for a browser that went away (15 minutes; openvscode-server's own default is three hours). After a longer sleep the page has to be reloaded. Run long jobs in a task, not in the editor's terminal.

It uses about 150 MB when idle and a few hundred with a window open. Without `editor.enable`, the links are not drawn and `/code` and `/vscode` answer 404.

Running a release or a checkout another way, start openvscode-server yourself and name its socket in `JOSEPH_EDITOR_SOCKET`:

```sh
umask 077
rm -f "$XDG_RUNTIME_DIR/joseph-editor.sock"
openvscode-server --socket-path "$XDG_RUNTIME_DIR/joseph-editor.sock" \
  --server-base-path /vscode --without-connection-token \
  --telemetry-level off --accept-server-license-terms
```

The editor does not start over a socket file that a killed one left behind, hence the `rm`. `--server-base-path` must be `/vscode`. `--without-connection-token` is safe only because the socket is closed to other accounts, so keep the `umask` and never give it `--host` or `--port`.

Run that way, the editor also has to be restarted when a device is logged out. Name a file in `JOSEPH_EDITOR_RESTART_FILE`: the server writes it at each logout, and whatever runs the editor should watch it and restart the editor, ending everything it started (the NixOS module uses a systemd path unit and `systemctl try-restart`). From the logout on, the server answers 503 under `/vscode` until it sees another run of the editor, and writes the file again every ten seconds while it does not. With no such file the editor stays shut after a logout until you restart it yourself.

How the server tells one run from the next: name a file in `JOSEPH_EDITOR_RUN_FILE` and have whatever starts the editor write something new there before each start, a random ID for instance. It proves the most when the server's account cannot write it, as in the NixOS module. Without it the server goes by the socket file (its device, inode and change time), which any process of that account can change, so a terminal left running in the editor could make the server open it again. A logout while the server cannot tell which run is there (no socket, or no run file yet) costs a second restart: the first run it sees may be the old one.

The hold is kept in `JOSEPH_EDITOR_HOLD_FILE`, or `editor-hold` in the runtime location, so it is still there after the server restarts. Delete that file only when you have restarted the editor yourself and the server cannot see that you did.

In development the editor works only at the address the server is configured with, `http://localhost:<PORT>`, since its websockets must come from that origin. `http://127.0.0.1:<PORT>` is another origin and gets no terminal.

## Pages

| Address | What it is |
| --- | --- |
| `/` | The dashboard: the conversation with Joseph, requests for your decision and the task list. |
| `/sessions/<id>` | One session's page: its terminal, log and files. Joseph's own session has one too. |
| `/?history=1` | Opens the history overlay, every conversation with Joseph with a search, over the dashboard; `/history` leads there too, and `/history/<number>` shows one conversation. |
| `/schedules` | The schedules, each with its time zone and lane to change. The clock in the header (Schedules in the menu on a phone, or `/?schedules=1`) opens an overlay that lists them and pauses or resumes each. |
| `/usage` | Opens the usage panel over the dashboard (see [Plan usage](#plan-usage)). |
| `/memory` | What Joseph remembers, for itself and for each repository, to read, edit, delete or import. The light bulb in the header (`/?memory=1`) opens the list as an overlay. |
| `/?workspaces=1` | Opens the workspaces overlay, the list of every workspace with its size, over the dashboard. Its header button is beside the widgets button. |
| `/?settings=1` | Opens the settings over the dashboard: notifications, the password, harness, model and effort, how much you hear of tasks' progress, how long archived tasks' files are kept, the memory switch, logged-in browsers, and a link to the server status page. The cog in the header opens them over any page, and `/settings` leads here. |
| `/login` | The login page. |
| `/files/<session id>/<file>` | A file a task put out. |
| `/documents/<session id>/<file>` | A Markdown file a task put out, rendered for the document viewer. |
| `/uploads/<id>/<file>` | A file you attached to a message. |
| `/widgets/<id>/images/<name>` | A picture on a widget. |
| `/code/<workspace id>`, `/code/repo/<name>` | Opens a workspace, or a listed repository's checkout, in the editor (see [The editor](#the-editor)). |
| `/vscode/` | The editor itself, passed through to logged-in browsers. |
| `/dashboard/live` | Phoenix LiveDashboard, a look inside the running server (see [Looking inside the server](#looking-inside-the-server)). |
| `/health` | The health check. Besides it, only the login page and the app's static files, such as its scripts and icons, need no login. |

## Health check

`GET /health` answers `200` with `{"status":"ok"}` when the app is up and its database answers a query, and `503` with `{"status":"unavailable"}` when the database does not. It needs no login and says nothing about you, your sessions or the configuration, so a monitor or a script run after a deploy can call it:

```sh
curl -fsS http://127.0.0.1:4000/health
```

It is answered ahead of the request log, so a monitor that calls it every few seconds fills no log. There are no other names for it: `/healthz` and `/up` are not answered.

## Looking inside the server

`/dashboard/live` is Phoenix LiveDashboard, behind the same device login as every other page. It shows the processes and their message queues, memory, the ports, ETS tables and applications, and, under Metrics, request and database query times, the number of sessions in each status, the inputs waiting in session queues, the session and terminal processes running, the longest message queue of a session process and the dispatcher's. The metrics are taken every ten seconds and kept only while the page is open.

OS Data shows the host's CPU load and use, its memory and its disks, which Erlang's `os_mon` reads. The release includes `os_mon` and starts it with the server. It checks the disks every 30 minutes with `df`, which the NixOS module puts on the service's `PATH` with coreutils, and it looks at the system's memory once a minute. A disk that passes 80% full, or memory that passes 80% in use, logs one notice from `alarm_handler` when it does and another when it drops back.

Ecto Stats shows Joseph's SQLite database through `ecto_sqlite3_extras`: the total size, the size of each table and index, the autoincrement counters, the PRAGMA values, SQLite's compile options and an integrity check. Each of these is a fixed `SELECT`, and nothing typed on the page goes into the SQL: its search box and sorting work on the rows after they come back.

The settings end with a link to `/dashboard/live`, and the header shows the host's CPU and memory as two small meters, labelled CPU and Mem, at every width (on the narrowest phones the labels are left out and the meters are shorter). They are sampled once every five seconds for the whole server, however many pages are open, and clicking them opens the OS Data page. Each shows a dash when `os_mon` gives no figure.

It can look but not act: the button that kills a process is turned off, the request logger page is left out, and no environment variables are shown. Anyone with a logged-in device can open it, so treat a device login as giving that much as well.

The server has no remote shell: the release runs with `RELEASE_DISTRIBUTION=none`, so `joseph remote` does not attach.

Every log line from a session's process, or from the process that drives its terminal, carries `session_id=<id>`, so `journalctl -u joseph | grep session_id=<id>` follows one task.

## Environment variables

The NixOS module sets these from its options. Set them yourself when running a release or a checkout another way.

| Variable | Meaning |
| --- | --- |
| `PHX_SERVER` | Set to serve the web app from a release. |
| `PHX_HOST`, `PORT` | The host name browsers use, and the port. `localhost` and `4000` by default. |
| `JOSEPH_URL` | The address browsers use, when a proxy in front of the web app handles HTTPS. Login links and the addresses of tasks' files are made from it. When it is an `https` address, the session cookie is set for HTTPS alone (`Secure`), so a browser logs in only over HTTPS, or at `localhost`, which browsers treat as secure. A browser that was logged in before gets its cookie again that way on its next page. |
| `JOSEPH_LISTEN_ADDRESS` | The address to listen on. `127.0.0.1` by default. |
| `JOSEPH_ORIGINS` | Further origins allowed to open the app's sockets, separated by commas: `https://joseph.example,http://localhost:4000`. Each is matched exactly, scheme, host and port, and so is the app's own address (`JOSEPH_URL`, or `PHX_HOST` and `PORT`). One written without a scheme or a port takes those of the app's address. A page opened at any other address loads, cannot connect and says so (see [When the page cannot connect](#when-the-page-cannot-connect)). |
| `SECRET_KEY_BASE` | The key that signs browser sessions and agents' tokens. Required in a release. |
| `DATABASE_PATH` | The SQLite database file. Required in a release. |
| `JOSEPH_DEV_DATABASE` | The database of a development server run from a checkout, which reads no `DATABASE_PATH`. `joseph_dev.db` in the checkout by default. |
| `POOL_SIZE` | How many connections to the database a release keeps open. `5` by default. |
| `JOSEPH_SCRATCH_DIR`, `JOSEPH_WORKSPACES_DIR` | Where scratch areas and worktrees are made. |
| `JOSEPH_EDITOR_SOCKET` | The Unix socket of an openvscode-server for the web app to serve under `/vscode`. Unset, there is no editor. See [The editor](#the-editor). |
| `JOSEPH_EDITOR_RESTART_FILE` | A file the server writes when a device is logged out, for whatever runs the editor to watch and restart it. The editor stays shut from the logout until it has restarted. |
| `JOSEPH_EDITOR_RUN_FILE` | A file whose contents differ for each run of the editor, written by whatever starts it, by which the server knows the editor has restarted. Unset, it goes by the socket file, which proves less. |
| `JOSEPH_EDITOR_HOLD_FILE` | Where the server keeps the fact that the editor is shut, so that a restart of the server does not open it. Unset, `editor-hold` in the runtime location. |
| `JOSEPH_FILES_DIR` | Where each task's files area is made. Agents see their own folder under the same name. |
| `JOSEPH_UPLOADS_DIR` | Where the files attached to messages are kept. It must be outside the workspaces, the scratch areas and every repository, or the server refuses to store an attachment. |
| `JOSEPH_UPLOAD_MAX_MB`, `JOSEPH_UPLOAD_MAX_FILES`, `JOSEPH_UPLOAD_TYPES` | The limits on attachments: megabytes in a file (25), files in a message (10) and the extensions taken (any). See [Attaching files](#attaching-files). |
| `JOSEPH_WIDGETS_MAX_COUNT`, `JOSEPH_WIDGETS_MAX_SERIES_MB`, `JOSEPH_WIDGETS_MAX_WIDGET_MB`, `JOSEPH_WIDGETS_MAX_TOTAL_MB` | The limits on widgets: how many (100), megabytes in a series (1), in a widget (8) and in them all (200). A whole number above 0; anything else stops the server at boot with an error that names the variable. See [Widgets](#widgets). |
| `JOSEPH_VAULT_DIR` | The vault. |
| `JOSEPH_DEFAULT_TIME_ZONE` | The IANA name of the zone to make a schedule in when no browser has reported one, such as `America/Toronto`. Without it such a schedule is refused until a zone is known. |
| `JOSEPH_CONFIG_DIR` | The folder that holds `AGENTS.md`. |
| `JOSEPH_RUNTIME_DIR` | Per-session files for harnesses. Nothing in it needs to outlive a reboot. |
| `JOSEPH_MCP_SOCKET` | The Unix socket that the `joseph` command talks to. |
| `JOSEPH_CLI` | The path of the `joseph` command as agents see it. |
| `JOSEPH_REPOS` | Repositories tasks may work on: `name=path:name=path`. |
| `JOSEPH_REPO_MODES` | The git mode of any of those repositories that names one: `name=mode:name=mode`, where a mode is `branch`, `direct` or `mixed`. The server does not start with a mode it does not know or a name `JOSEPH_REPOS` does not list. |
| `JOSEPH_PUSH_CONTACT` | The contact address sent with notifications. |
| `JOSEPH_USAGE` | `0` turns off plan usage: nothing is read and Claude Code agents get no status line command. On by default. |
| `JOSEPH_USAGE_ACTIVE_WITHIN`, `JOSEPH_USAGE_CLAUDE_EVERY`, `JOSEPH_USAGE_CLAUDE_FLOOR`, `JOSEPH_USAGE_CODEX_EVERY`, `JOSEPH_USAGE_CODEX_FLOOR`, `JOSEPH_USAGE_CODEX_IDLE`, `JOSEPH_USAGE_COPILOT_EVERY`, `JOSEPH_USAGE_COPILOT_FLOOR` | How often plan usage is read, in minutes. See [Plan usage](#plan-usage). |
| `JOSEPH_IDLE_WINDOW` | How many seconds a page of the app counts as in use after you last touched it. No notification is pushed while one is. A whole number above 0; anything else stops the server at boot with an error that names the variable. `120` by default. |
| `JOSEPH_TAILNET` | The ranges the tailnet gives addresses from, separated by commas, when they are not Tailscale's own (`100.64.0.0/10,fd7a:115c:a1e0::/48`). An address the Android app reports for adb is taken only inside them. |
| `JOSEPH_PHONE_ADDRESSES` | The phone's own addresses on the tailnet, separated by commas, such as `100.64.0.5`. With it, an address the Android app reports for adb is taken only when it is one of these, and the tailnet is not asked. |
| `JOSEPH_TAILSCALE` | The `tailscale` program the server asks which node is the phone, when it is not the `tailscale` on the `PATH`. |
| `JOSEPH_ADB` | The `adb` program `joseph phone adb-connect` runs, when it is not the `adb` on the `PATH`. |
| `JOSEPH_WHISPER_URL` | The address of `whisper-server`, such as `http://127.0.0.1:8781`. Without it there is no dictation. See [Dictation](dictation.md). |
| `JOSEPH_WHISPER_INTERIM_URL` | The address of the second `whisper-server`, with a small model, for live text while the user speaks. Without it there is no live text. |
| `JOSEPH_DICTATION_INTERIM` | `0` or `false` turns live text off even with `JOSEPH_WHISPER_INTERIM_URL` set. |
| `JOSEPH_DICTATION_INTERIM_EVERY` | Milliseconds of new audio between live passes, at least 200. `1000` by default. |
| `JOSEPH_LLM_URL` | The address of the local model's `llama-server`, for dictation's correction pass. |
| `JOSEPH_LLM_RESTART_FILE` | A file the server writes when the local model needs a restart; the module watches it with a systemd path unit. |
| `JOSEPH_WHISPER_RESTART_FILE` | The same for `whisper-server`, written when its text looks like a broken GPU's output. |
| `JOSEPH_DICTATION_CORRECTION` | `off`, `matcher` or `local` (the default): how a dictation is corrected. `local` with no `JOSEPH_LLM_URL` is `off`. |
| `JOSEPH_DICTATION_CLAUDE` | `true` turns on the pass through Claude, which is not built yet. Off by default. |
| `JOSEPH_DICTATION_MAX_SECONDS` | The longest dictation, in seconds. `120` by default. |
| `JOSEPH_COORDINATOR` | `0` stops Joseph's agent from starting with the server. The variable keeps an earlier name for Joseph. |
| `JOSEPH_CODEX` | `0` or `false` never offers Codex as a harness. Otherwise it is offered when `codex` is on the `PATH` or `JOSEPH_CODEX_COMMAND` names it. |
| `JOSEPH_CODEX_COMMAND` | The Codex command. |
| `JOSEPH_CODEX_MODELS`, `JOSEPH_CODEX_EFFORTS` | The models and effort levels a Codex session may ask for, separated by commas. Without them, those Codex's catalogue lists. |
| `JOSEPH_CODEX_SANDBOX`, `JOSEPH_CODEX_APPROVAL_POLICY`, `JOSEPH_CODEX_APPROVALS_REVIEWER` | How Codex workers run: `workspace-write`, `on-request` and `auto_review` by default. `default` leaves one to Codex's own configuration. |
| `JOSEPH_COPILOT` | `0` or `false` never offers Copilot as a harness. Otherwise it is offered when `copilot` is on the `PATH` or `JOSEPH_COPILOT_COMMAND` names it. |
| `JOSEPH_COPILOT_COMMAND` | The Copilot CLI command. |
| `JOSEPH_COPILOT_MODELS`, `JOSEPH_COPILOT_EFFORTS` | The models and effort levels a Copilot session may ask for, separated by commas. Without them, those Copilot lists for the account. |
| `JOSEPH_COPILOT_PERMISSIONS` | How Copilot workers run: `allow-tools` (the default), `allow-all` or `ask`. See [GitHub Copilot](#github-copilot). |
| `JOSEPH_COPILOT_BLOCK_FORCE_PUSH` | `0` or `false` lets Copilot workers force push. Refused by default. |

Without the module, a location left unset is in a folder named `joseph` (`joseph-dev` when the server runs from a checkout). The scratch areas, worktrees, files, uploads and vault are `scratch`, `workspaces`, `files`, `uploads` and `vault` in that folder under `$XDG_DATA_HOME` (`~/.local/share` when unset). The config folder is that folder under `$XDG_CONFIG_HOME` (`~/.config`). The runtime files (`sessions`) and the socket (`mcp.sock`) are in that folder under `$XDG_RUNTIME_DIR`, or under the system's temporary directory when that is unset.

## The `joseph` command

| Command | Who runs it | What it does |
| --- | --- | --- |
| `joseph login [address]` | You | Prints a one-time login as a QR code, an address and a short code. |
| `joseph mcp` | Agents | The MCP bridge to the server. |
| `joseph signal <event>` | Agents' hooks | Tells the server a turn has begun or ended. |
| `joseph permission` | Agents' hooks | Passes a permission prompt to the server and waits for the decision. `joseph permission copilot` is Copilot's notification hook: a prompt on Copilot's screen becomes a permission request, which the server answers on the screen. |
| anything else | You | Goes to the release's own script (`start`, `remote`, `eval`). |

## Where things are kept

- The database holds sessions, their logs, devices and push subscriptions, stashed drafts, a record of each attached file (the file itself is in the uploads location), what you chose under **Settings** (the harness, model, effort and progress level, how many days archived tasks' files are kept and the memory switch), the order of the task list, when the widgets last changed and when you last looked at them, and each schedule's last and next run. Back it up with whatever you use.
- Agents run in a tmux server kept for them. `tmux -L joseph attach` shows them from a terminal (`tmux -L joseph-dev attach` for a server started from a checkout).
- The vault (`paths.vault`) holds what is worth keeping, each kind in a folder of its own. So far that is `workspaces/`, the named workspaces, `artefacts/`, what tasks handed over when they completed, `schedules/`, the schedule files, `coordinator/` and `repos/`, Joseph's memory (see [Memory](#memory)), `widgets/`, the widgets and their arrangement (see [Widgets](#widgets)), and `dictation/`, the dictation glossary and what dictation has learned. Sync it or back it up with whatever you use; see [Restoring a server](#restoring-a-server).
- The uploads location (`paths.uploads`) holds the files you attached to messages, one folder for each. Nothing removes them; see [Attaching files](#attaching-files) for how to clear them. It is outside the vault, so back it up separately if you want the attachments kept.
- Claude Code asks before working in a directory it has not seen. The server marks the scratch location, the vault's `workspaces/` folder and each listed repository as trusted in `~/.claude.json`, so workers do not wait at that question. Claude Code asks about the repository a worktree belongs to, so that covers the task worktrees, and the direct lane works in the listed checkout itself.
- Codex is told on its command line that the session's working directory, and nothing else, is trusted, so nothing is written to `~/.codex/config.toml`. In a git worktree that is enough, though Codex's own question would trust the whole repository. Codex keeps its rollouts in `~/.codex/sessions/`.
- Copilot keeps the folders a person trusted in `trustedFolders` in `~/.copilot/config.json` (in `COPILOT_HOME` when that is set). The server adds a task's own working directory there while the task needs it, notes the entry in `joseph-trust.json` beside that file, and takes out only the entries it noted. Copilot keeps each session's log in `~/.copilot/session-state/`.

## Restarting and updating the service

The unit has `KillMode=process`, so a restart of `joseph.service` stops the server alone. The tmux server and the agents in it keep running, and so does each agent's `joseph mcp` bridge, which connects again when the socket is back. Joseph, and any worker that was open before the restart, carries on in the same conversation. `GET /health` answers again once the server is back (see [Health check](#health-check)).

- A tool call made while the server is down waits for it for up to a minute. After that the agent gets an error that says the call was not made, and it can call again later.
- A call that was in the middle of being handled when the server was killed gets an error that says nobody knows whether it took effect. On an ordinary stop the server finishes and answers such a call first.
- A hook that fires while the server is down (`joseph signal`, `joseph permission`) waits for up to thirty seconds. If the server stays down longer, a turn that ended in that time is not recorded as ended, and the session shows as running until its next message or until the report on a quiet task comes.
- When a new version has other tools, the agent reads the list again after the bridge has connected. Its instructions are still the ones it was started with, so start a new conversation with Joseph after an update that changes them.
- Each time a bridge connects again, the session's log gets a `bridge_reconnected` entry. After a restart, look for it on Joseph's page.
- A session that was started by a version from before the bridge could reconnect loses its tools at the restart that installs this one, because its bridge is the old program. Start a new conversation with Joseph after that one update.

### Updating to the version with the worktrees folder

This version makes each new task worktree at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>` in place of `<paths.workspaces>/<repo>/<branch>-<id>`, and runs the direct lane in the listed checkout itself instead of a clone at `<paths.workspaces>/<repo>/direct`.

- Nothing moves when the server starts, and no database migration is needed. Worktrees made before keep working where they are, from the path the server stored for each.
- To move them, stop the service and run `Joseph.Workspaces.Layout.relocate/0` in a copy of the release that has the service's environment. It cannot be sent to the running server: the installed service is not a node (`RELEASE_DISTRIBUTION=none`), so `joseph rpc` has nothing to reach. Nor may it run in a second copy of the release while the server is up, because the lock on each workspace is held inside the server and a second copy would not see it.

  On the NixOS host this was written for, `scripts/relocate-workspaces.sh` in the host's configuration repository (`/etc/nixos`, github.com/garth/joseph-nixos) does all of it. Run it first to see what it would do, which leaves the server up, and then to do it:

  ```sh
  sudo /etc/nixos/scripts/relocate-workspaces.sh --dry-run
  sudo /etc/nixos/scripts/relocate-workspaces.sh
  ```

  The script stops `joseph.service`, copies the database, and runs `joseph-release eval` as the service's user with the unit's `Environment=` settings and the two secrets from the state directory, without `PHX_SERVER`, with `JOSEPH_COORDINATOR=0` and with a `RELEASE_TMP` of its own. The expression starts the database and, because `relocate/0` notes each move in the logs of the sessions that used the worktree, what a session's log is written through: `Joseph.PubSub`, `Joseph.Sessions.Registry`, `Joseph.Sessions.TaskSupervisor`, `Joseph.Sessions.CrashBudget` and `Joseph.Sessions.Supervisor`. It does not start the rest of the application, and never `Joseph.Sessions.Resumer`, which would start the processes of the tasks that are running. Then it renames Claude Code's folders for the moved worktrees and starts the service again. To do the same by hand elsewhere, follow the script.

  `relocate` runs `git worktree move` for each worktree in the old place and records the new path. It skips, and says why, a worktree a task is still working in (run it again later), one whose directory has gone, one git refuses to move (a locked worktree, or one with submodules) and one whose new place is taken. It also points each repository's direct lane at the listed checkout, unless its old clone holds work that exists nowhere else or a task is working there. Running it again does no harm. Its answer lists each move `from` and `to`, which you need to rename anything kept by the old path, such as Claude Code's own folders for each working directory under `~/.claude/projects/`. `pending/0` gives the same answer with nothing changed.
- The old `direct` clone is never deleted by the server. Once `relocate` (or the next task on the direct lane) has pointed the lane at the listed checkout, delete the folder yourself. If it holds work, the next task on the direct lane fails and says so, as for any checkout that is not as a finished task leaves it.
- Under `direct` and `mixed`, keep the listed checkout on its default branch and clean, since tasks on the direct lane now work there (see [The direct lane](#the-direct-lane)).
- Press **Reset conversation** once the server is back, so that Joseph's instructions describe the direct lane as it is now.

### Updating to the version that masks the history when it is written

This version masks each message of Joseph's conversations once, as it is written, and Joseph's history tools read only those masked copies. The rules are the gitleaks set and a few of the server's own (see [What a task did](#what-a-task-did) for what counts as a secret).

- A database migration runs by itself when the server starts. It adds the table `event_masks`, empty. The server then masks the conversations already kept, in the background, newest first, which takes a few seconds for a database of tens of megabytes. Until a message has its masked copy, Joseph's tools show `[not yet checked for secrets]` in its place and searches leave it out.
- The **History** page shows every message as it was written, as before, but its search now matches the masked text, as Joseph's does, so a word that is only inside a secret is not found there either.
- Nothing to configure. A later update that changes the rules masks the history again the same way.

### Updating to the version that masks a task's events and notifications

This version fixes what a security review of the masking found. Nothing to configure.

- Joseph's `get_task` now masks a task's events as it reads them, gives 100 at most, and masks a task's name and an artefact's summary wherever its tools show them. A task is still given its brief as Joseph wrote it.
- More secrets are found: a token before a full stop, a comma, a bracket, Markdown (underscores too) or the rest of an address; Claude Code's OAuth tokens and Tailscale keys; `**Password**:` and other Markdown round a name, and a `### Password` heading with the value under it; no-break spaces and full-width colons; `pw`, `pwd`, `PASS` and `DB_PASS`; cookies; a token as the user of an address; `?sig=`, `?code=`, `;jsessionid=` and other secrets in an address's query; the passwords given to `mysql`, `sshpass`, `docker login`, `redis-cli`, `mongosh`, `7z`, `zip`, `ldapsearch`, `openssl`, `smbclient` and `curl -b`; and a password in a Markdown table.
- Fewer ordinary texts are masked: test results and folders (`PASS: test/x_test.exs`, `Pass: 2314`, `PWD=/home/...`), an address's ordinary query (`?key=value`), a type in a table (`VARCHAR(255)`), `Set-Cookie: SameSite=Lax`, a session's ID, and a task named "Fix the token: refresh on expiry".
- What a task wrote when it stopped without a report, and the error of a turn that failed, are masked before Joseph sees them, and so is a schedule's prompt in Joseph's schedule tools.
- The rules and the code that applies them changed, so the server masks the history again in the background when it starts, newest conversation first. On a database of a few thousand messages that takes a few seconds; until a message has its new copy, Joseph's tools show `[not yet checked for secrets]` in its place. From now on any change to that code masks the history again by itself.
- A notification's text is masked before it is sent, and a message that cannot be checked in time arrives as "New message from Joseph". The end of a task's screen in a report of a prompt it waits at, or of a quiet turn, is masked before Joseph sees it, and so are the recent messages the dictation checker's model is given.

### Updating to the version with widgets

This version adds widgets (see [Widgets](#widgets)), grouping of the task list by status, and the notice of waiting tasks on other pages.

- Nothing to migrate in the database. The widgets are files in a new folder of the vault, `widgets/`, which the server makes when Joseph first writes one, and they are backed up with the rest of the vault. Their limits can be changed through `environment` (see [Widgets](#widgets)).
- Press **Reset conversation** once the server is back, so that Joseph's instructions say how to build and look after widgets. Its new tools appear when its bridge reconnects, but without those instructions.
- The task list no longer lifts tasks that wait for you from other pages above the page you are reading. It keeps its order, and a notice says where they are (see [Tell Joseph what to do](#tell-joseph-what-to-do)).

### Updating to the version that finishes archive clean-ups

This version fixes the clean-up of archived tasks that came with the history of conversations, and numbers the conversations.

- Three database migrations run by themselves when the server starts. The first adds `files_removed_at` to sessions, and sets it for archived tasks whose scratch area or worktree is gone, or whose workspace is never removed. The first sweep, within the hour, retries every other task marked as cleaned up: it removes what nothing else uses and has no uncommitted work, and leaves the rest. Among those are worktrees the version before the grace period kept, which the update to the history version marked as cleaned up, and the directories that tasks with no workspace started in, which the old clean-up could leave behind. The second adds `branch` to sessions, the task branch each task asked for, and fills it in from its worktree. The third numbers Joseph's conversations in the order they began; from then on each new one gets the next number when it is made, which the **History** page and Joseph's tools go by.
- If an older version left two of Joseph's conversations open, the server ends all but the oldest, the one in use, when it starts.
- A completed, failed, cancelled or archived task can no longer use its tools, apart from repeating the call that finished it. Nothing to do.

### Updating to the version with GitHub Copilot

This version adds GitHub Copilot CLI as a third harness, `copilot`.

- Nothing to migrate. Copilot is offered when the server finds `copilot` on its `PATH` as it starts, which on NixOS includes the system profile (`environment.systemPackages = [ pkgs.github-copilot-cli ];`), or set `services.joseph.copilot.package`. It must be signed in as the user the server runs as, by `copilot login` or a `gh` sign-in. Set `services.joseph.copilot.enable = false;` to leave it out. See [GitHub Copilot](#github-copilot).
- Press **Reset conversation** once the server is back, so that Joseph's instructions list the new harness and its models.

### Updating to the version with the history of conversations

This version adds the **History** page and Joseph's tools for reading earlier conversations, and keeps an archived task's files for a while (see [Archived tasks](#archived-tasks)).

- A database migration runs by itself when the server starts. It adds `cleaned_up_at` to sessions and marks every task archived before the update as cleaned up, since their files were removed when they were archived.
- From now on an archived task's scratch area or worktree is kept for 7 days, so the workspaces take more room than before. Set **Archived tasks** under **Settings** to 0 to have them removed at archive, as before.
- Conversations from before the update are on the **History** page too, since the server never deleted them.
- Press **Reset conversation** once the server is back, so that Joseph's instructions say how to read earlier conversations. Its new tools appear when its bridge reconnects, but without those instructions.

### Updating to the version with memory

This version gives Joseph a memory (see [Memory](#memory)).

- Nothing to migrate in the database. The memory is files in the vault, in two new folders, `coordinator/` and `repos/`, which the server makes as it first writes them. They are backed up with the rest of the vault.
- Memory is on from the start. To import what Claude Code already knows, open **Memory**, choose a folder under **Import from Claude Code** (the one named after your home directory holds what Claude Code learnt in sessions started there) and press **Import**. Then delete anything Joseph does not need. `~/.claude/CLAUDE.md` is guidance for coding sessions, not memory, and stays where it is.
- Press **Reset conversation** once the server is back, so that Joseph's agent is started with the memory rules and the index, and with Claude Code's own auto memory off.
- Workers started before the update have no memory tool and no repository memory until they finish.

### Updating to the version with Codex

This version adds OpenAI's Codex CLI as a second harness, and a choice of harness under **Settings**.

- A database migration runs by itself when the server starts. It moves the model and effort saved under **Settings** to Claude Code's own keys, since each harness now keeps its own.
- Codex is offered when the server finds `codex` on its `PATH` as it starts, which on NixOS includes the system profile. Log it in once as the user the server runs as with `codex login`, or set `services.joseph.codex.enable = false;` to leave it out. See [Codex](#codex).
- Press **Reset conversation** once the server is back, so that Joseph's instructions list the new harness and its models.

### Updating to the version of 9 December 2026

This version adds progress notes, emoji reactions, filtering the conversation by task, task search, attachments and the elapsed time of tasks. Before and after the update:

- Three database migrations run by themselves when the server starts: `started_at` and `ended_at` on sessions (filled in for older sessions from their logs), `progress` on sessions, and the `attachments` table. Back up the database first if you want a way back.
- Attachments are kept in a new directory, `paths.uploads` (`/var/lib/joseph/uploads` by default, `JOSEPH_UPLOADS_DIR` without NixOS). The service makes it at start. It is not in the vault, so add it to your backups if you want attachments kept, and keep it outside `paths.workspaces`, `paths.scratch` and every repository. Its limits are set through `environment` (see [Attaching files](#attaching-files)).
- `JOSEPH_IDLE_WINDOW` is new and optional: notifications are now held while you use the app on any device.
- Press **Reset conversation** once the server is back. Joseph's agent keeps the instructions it was started with, so only a new conversation learns about reactions, attachments, progress reports and the filter by task. Its tool list is read again when its bridge reconnects, so the new tools appear before that, without the instructions that say how to use them.
- Workers already running keep their old instructions as well, so until they finish nothing tells them when to mark a note as important.
- Agents started before the update keep Claude Code's faster wheel scrolling in the terminal until they are started again (see [The terminal](#the-terminal)).

## Restoring a server

The server makes no backups of its own, so a rebuilt server has what you bring back to it:

| What | Where it is | How it comes back |
| --- | --- | --- |
| The machine and the service's settings | Your host's flake | `nixos-rebuild`, or `nixos-anywhere` on a new machine. |
| Schedules, named workspaces, artefacts, dictation's word lists, memory, widgets | The vault (`paths.vault`) | From the tool you sync or back the vault up with. Restore the directory before starting the service, or while it runs: schedule files are picked up as they arrive. |
| `AGENTS.md` | The config folder (`paths.config`) | From your own copy. Keeping the folder in a git repository with a remote is the simplest. Without the file, the starter policy applies. |
| Files attached to messages | The uploads location (`paths.uploads`) | From a backup of the directory, if you make one. Without it, restored conversations name their attachments and show them as deleted. |
| Sessions, logs (and with them the history of conversations with Joseph), logged-in devices, stashed drafts, the choices under **Settings** | The database (`paths.database`) | From a backup of the file. Without one the server starts empty, and you log in again with `joseph login`. |

Schedules need only the vault. Each file is the whole of its schedule, so they are back as soon as the files are, whether or not the database was restored. If nothing syncs or backs up the vault, the schedules are lost with the machine.
