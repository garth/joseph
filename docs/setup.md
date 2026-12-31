# Installing and running Joseph

How to install Joseph, start it for the first time, keep it running, back it up and restore it. The other guides:

- [using.md](using.md): logging in, the dashboard, tasks, schedules and everything else you do in the web app.
- [configuration.md](configuration.md): the NixOS options, the environment variables, the delegation policy in `AGENTS.md`, git modes and the addresses of the pages.
- [harnesses.md](harnesses.md): what to know about running tasks in Codex, GitHub Copilot and OpenCode, running them on [local models](harnesses.md#local-models), and where the usage figures come from.
- [android.md](android.md): building and installing the Android app.
- [upgrading.md](upgrading.md): what each update changes and what it needs from you.
- [dictation.md](dictation.md): speech to text in the message box.
- [design-spec.md](design-spec.md): the design. [README.md](README.md) lists every document.

The words these guides use:

- Joseph is the agent you talk to. It does no work itself: it hands each piece of work to a task and reports back.
- The server is the program that runs Joseph and everything else, and the web app is what it shows in your browser. The product as a whole is called Joseph too, as in "install Joseph".
- A task is one piece of work that Joseph has handed out. A worker is the agent that does a task. The settings call workers **Session agents**.
- A session is one agent's conversation, with its log and its terminal. Each task is a session, and so is Joseph's own conversation with you.

## What it needs

On NixOS the flake brings everything the server and its agents run, and the module puts it on their `PATH`:

- tmux (3.7 or later) and git, and jq for the usage panel's Claude figures.
- bubblewrap, in which the server runs its own git commands (see [How the server uses git](#how-the-server-uses-git)). It needs user namespaces, which NixOS allows by default.
- GNU coreutils: `timeout` puts a time limit on git commands and, with `kill`, on the small `sh` helpers that open the files the server reads from the vault and the files areas (on Linux the server never opens such a file itself, so a FIFO put in its place cannot hold it up), `df` tells the clean-up of archived tasks when a disk runs short, and Copilot's catalogue and usage figures need a `dd` that takes `iflag=count_bytes`.
- Claude Code, at the version the flake pins ([Harness versions](#harness-versions)). Workers run as the user the server runs as, with that user's tools, files and logins, so Claude Code is logged in as that user.
- OpenAI's Codex CLI, pinned the same way and offered as the harness `codex` whether or not anyone has logged in to it. Log in with `codex login` before you choose it, or a task in it waits at Codex's sign-in screen; `codex.enable = false` stops offering it. See [Codex](harnesses.md#codex).
- GitHub's CLI, `gh`, which workers open pull requests with.
- Optionally, GitHub Copilot CLI and OpenCode. The flake has a package for each; set `copilot.package` and `opencode.package` to offer them as the harnesses `copilot` and `opencode`. Copilot is signed in with `copilot login` or a `gh` sign-in. OpenCode can sign in to a model provider (`opencode auth login`) but need not: any provider OpenCode supports will do, without one it has only its own free models, which a task has to name, and a model on your own hardware needs no sign-in. See [GitHub Copilot](harnesses.md#github-copilot), [OpenCode](harnesses.md#opencode) and [Local models](harnesses.md#local-models).

You bring:

- A NixOS host whose configuration is a flake.
- A Claude account for Claude Code, a GitHub account that can push to the repositories you give Joseph, and accounts for any other harness you turn on.
- A browser. Notifications, dictation and installing the app need the app to be reached over HTTPS, or from `localhost`. From any other device that means a host name, a certificate and a proxy in front: see [Behind a reverse proxy](#behind-a-reverse-proxy).
- For dictation, which is optional: a GPU with a Vulkan driver, or a CPU that can wait a few seconds longer. See [Dictation](dictation.md#hardware-requirements).

Without the NixOS module (a release or a checkout you run yourself), put bash, tmux 3.7 or later, git, coreutils, jq, `gh` and the harness CLIs on the server's `PATH` yourself, and set `JOSEPH_GIT_JAIL` to the path of `bwrap`. Claude Code must be 2.1.354 or later for Opus 5.6. The server offers `codex`, `copilot` and `opencode` when it finds them on its `PATH` at start.

### What a task can reach

A task's agent runs as the user the server runs as. It can read and write whatever that user can: the server's database, the file that holds its signing key, its socket, the vault and the other tasks' folders. The rules the server enforces (which tools an agent has, who may log in, what Joseph may be told) hold for an agent that keeps to its tools, and for no other. Give Joseph work, and repositories, on that understanding, and run the service as an account that holds only what tasks may have.

Two things narrow the gap without closing it. An agent's environment holds none of the server's own variables, so the key is not in a log because something printed its environment ([What agents get of the environment](configuration.md#what-agents-get-of-the-environment)). And every new login is told to the devices already logged in ([When a new device logs in](using.md#when-a-new-device-logs-in)), so a login you did not make is seen. Running tasks as a user of their own is proposed in [issue #198](https://github.com/garth/joseph/issues/198).

A task that runs in the sandbox is the exception: it sees its own folders and the system's programs, and none of the above. [Running tasks in a sandbox](#running-tasks-in-a-sandbox) says what it has and how to turn it on.

## Install on NixOS

Everything here comes from the flake and the module. Nothing has to be added to the host's configuration by hand beyond the options below, the certificate and the logins.

1. Add the flake as an input of your host's flake and import its module:

   ```nix
   {
     inputs = {
       nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
       joseph.url = "github:garth/joseph";
     };

     outputs = { nixpkgs, joseph, ... }: {
       nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
         system = "x86_64-linux";
         modules = [
           ./configuration.nix
           joseph.nixosModules.default
           ({ pkgs, ... }: {
             services.joseph = {
               enable = true;
               user = "alice";
               group = "users";
               host = "joseph.example";
               url = "https://joseph.example";
               repos.website = "/home/alice/src/website";
               repos.notes = {
                 path = "/home/alice/src/notes";
                 mode = "direct";
               };
               pushContact = "mailto:you@example.com";

               # Optional harnesses beside Claude Code and Codex.
               copilot.package = joseph.packages.${pkgs.stdenv.hostPlatform.system}.github-copilot-cli;
               opencode.package = joseph.packages.${pkgs.stdenv.hostPlatform.system}.opencode;

               # HTTPS in front (see "Behind a reverse proxy").
               nginx.enable = true;
             };

             services.nginx.virtualHosts."joseph.example" = {
               enableACME = true;
               forceSSL = true;
             };
             security.acme = {
               acceptTerms = true;
               defaults.email = "you@example.com";
             };
             networking.firewall.allowedTCPPorts = [ 80 443 ];
           })
         ];
       };
     };
   }
   ```

   Leave out `user` and `group` to run the server as an account of its own, `joseph`, made for it. Agents then have that account's tools and logins, not yours.

2. Clone each repository you list in `repos` as the server's user, at the path you gave, and check that the user can push to it.
3. `nixos-rebuild switch`, then go on to [First run](#first-run).

[NixOS module options](configuration.md#nixos-module-options) lists every option with its default, and [Environment variables](configuration.md#environment-variables) the settings that have no option of their own.

The service's `PATH` also takes in the user's own profile, so agents find what the user has installed. A variable that tasks need, such as `DOCKER_HOST` or a toolchain's, goes in `services.joseph.environment`; the module copies it into the tmux server the agents run in at each start (see [What agents get of the environment](configuration.md#what-agents-get-of-the-environment)).

The server runs its own database migrations when it starts, so an update needs no step of its own for them. The service makes the directories in `paths.*` when it starts, if they are missing. The exception is `paths.config`, which it never makes. That folder is optional: until you put an `AGENTS.md` there, the starter policy applies (see [Delegation policy: AGENTS.md](configuration.md#delegation-policy-agentsmd)).

The module puts a `joseph` command on the system `PATH` for `joseph login`, and, unless `installHarnesses = false`, the harness CLIs and `gh` too, so that the server's user logs in to each with the build the server runs. Where the host installs one of them itself, the host's stays on the system `PATH`.

The licences of Joseph, Claude Code and Copilot are not free ones. The flake allows them for its own packages, so the host needs no `allowUnfreePredicate` for them. If you build Joseph through `overlays.default` instead, or take Claude Code or Copilot from the host's nixpkgs, allow them yourself with `nixpkgs.config.allowUnfreePredicate`.

### Harness versions

Joseph depends on details of each harness that can change from one version to the next, so the flake pins all four, each on its own. An update of the flake's nixpkgs moves none of them, whether nixpkgs' version is older or newer than the pin.

| Harness | Version | Where the pin is |
| --- | --- | --- |
| Claude Code | 2.1.357 (Opus 5.6 needs 2.1.354 or later) | `nix/harnesses/claude-code-manifest.json` |
| Codex | 0.177.0 | `codexVersion` and its hashes in `nix/harnesses/default.nix` |
| GitHub Copilot CLI | 1.0.114 | `copilotVersion` and its hashes in `nix/harnesses/default.nix` |
| OpenCode | 2.4.1 | the commit in the address of the input `nixpkgs-opencode` in `flake.nix` |

The flake's module sets `claude.package` and `codex.package` to its builds. It leaves `copilot.package` and `opencode.package` unset, so set those two as well if you want the pinned versions. A Copilot or OpenCode that comes from the host's own nixpkgs moves when the host's nixpkgs does.

- `nix flake update joseph` brings the pins of the newer Joseph along with it.
- `packages.<system>.claude-code`, `.codex`, `.github-copilot-cli` and `.opencode` are the pinned builds, for those options or for use elsewhere on the host, and `overlays.harnesses` puts all four into a nixpkgs of your own.
- To run another build, set `claude.package`, `codex.package`, `copilot.package` or `opencode.package` yourself. `null` makes the server look for the command on the `PATH`.

`nix build .#checks.x86_64-linux.harnesses` builds the pinned CLIs, checks their versions and checks that a newer nixpkgs would not move them, and `nix build .#checks.x86_64-linux.install` starts a NixOS machine with nothing but the flake's module and checks that the server answers and the CLIs are installed (it needs KVM).

#### Raising an agent's version

Raise one agent at a time, in a checkout of this repository:

1. Read the agent's release notes from the pinned version to the new one. The transcripts, hooks, plugins and screens that Joseph reads are not stable interfaces, so look for changes to those and to the command line. [harnesses.md](architecture/harnesses.md) says what each adapter relies on.
2. Change the pin named in the table above. The comments at the top of `nix/harnesses/default.nix` say how, with the commands that print the new hashes. For OpenCode, put a newer nixpkgs commit in the input's address and run `nix flake lock`. Raise the version in `expected` in `nix/tests/harnesses.nix` as well, or the check in step 4 fails.
3. Check the version, which should have changed for that agent only: `nix eval --raw .#<package>.version`, with `claude-code`, `codex`, `github-copilot-cli` or `opencode` as `<package>`.
4. Run `nix build .#checks.x86_64-linux.harnesses`, then `mix test test/joseph/harness`. For Claude Code, run `nix shell .#claude-code -c mix test test/joseph/harness/claude_code/connector_gate_test.exs` too, which puts the new version first on the `PATH`. Without `nix shell` the test runs the Claude Code the host has installed, or is skipped if there is none.
5. Start a trial server and give the agent a task: one that asks for a permission, asks a question and completes. A trial server runs the agent it finds on the `PATH`, which can be the host's old one, so name the new build in the same shell, after `. dev/isolated-env.sh` (which drops every `JOSEPH_*` variable) and before `mix phx.server`:

   ```sh
   export JOSEPH_CLAUDE_COMMAND=$(nix build --no-link --print-out-paths .#claude-code)/bin/claude
   "$JOSEPH_CLAUDE_COMMAND" --version
   ```

   For the others it is `JOSEPH_CODEX_COMMAND` with `.#codex` and `bin/codex`, `JOSEPH_COPILOT_COMMAND` with `.#github-copilot-cli` and `bin/copilot`, and `JOSEPH_OPENCODE_COMMAND` with `.#opencode` and `bin/opencode`. Leave `JOSEPH_CODEX`, `JOSEPH_COPILOT` or `JOSEPH_OPENCODE` unset for the agent you try, because `0` turns it off.
6. Update the version in the table above, and add a note to [upgrading.md](upgrading.md) if anything changes for the user.

To update everything else, run `nix flake update nixpkgs`, then set the Erlang and Elixir versions in `.github/actions/setup/action.yml` to the ones the new nixpkgs has, and the esbuild and Tailwind versions in `config/config.exs` likewise.

### Behind a reverse proxy

The server speaks plain HTTP on `listenAddress` and `port`. To reach it over HTTPS, put a proxy in front and tell the server the address browsers use. `nginx.enable` sets up nginx for you, as the virtual host `host`:

```nix
{
  services.joseph = {
    host = "joseph.example";
    url = "https://joseph.example";
    nginx.enable = true;
  };

  # The certificate is the host's: from Let's Encrypt,
  services.nginx.virtualHosts."joseph.example" = {
    enableACME = true;
    forceSSL = true;
  };
  # or from your own CA:
  # services.nginx.virtualHosts."joseph.example" = {
  #   onlySSL = true;
  #   sslCertificate = "/path/to/joseph.crt";
  #   sslCertificateKey = "/path/to/joseph.key";
  # };
}
```

The module warns at build time when nginx does not listen for HTTPS on the virtual host (`enableACME` needs `forceSSL` or `addSSL` beside it, and `services.nginx.defaultListen` lines that all say `ssl = false` give it none), when `url` is not an `https://` address, and when the server listens on an address other than loopback with no `https://` address in front. Opening the firewall (443, and 80 for Let's Encrypt) is the host's to do, as is a certificate's renewal and any VPN that the address is reached through.

`nginx.enable` comes to the same as writing this yourself, which you can do instead, for nginx or for another proxy. The timeouts are the location's alone, so other locations on the virtual host keep nginx's own. With both, what your location sets wins, and an `extraConfig` of yours takes the place of the module's whole, so keep the timeouts in it (the module warns when `proxy_read_timeout` is missing):

```nix
{
  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    virtualHosts."joseph.example".locations."/" = {
      proxyPass = "http://127.0.0.1:4000";
      proxyWebsockets = true;
      # A terminal can sit quiet for a long time.
      extraConfig = ''
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
      '';
    };

    # A login link has its token in the address, so it is not logged.
    virtualHosts."joseph.example".locations."/login/link/" = {
      proxyPass = "http://127.0.0.1:4000";
      extraConfig = ''
        access_log off;
        error_log /dev/null;
      '';
    };

    # With the editor on. Its addresses name folders and hold its
    # connections' tokens, so they are not logged either.
    virtualHosts."joseph.example".locations."/vscode/" = {
      proxyPass = "http://127.0.0.1:4000";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        access_log off;
        error_log /dev/null;
      '';
    };
  };
}
```

- A login link works until it is used, for up to five minutes, and its token is in its address. The server does not log requests for one, and a proxy should not either: `nginx.enable` adds the `/login/link/` location above by itself. If you set `locations."/"` up without `nginx.enable`, add that location too, and repeat in it what you set for `/` about who may connect, such as `basicAuth` or `allow` and `deny` lines, because nginx does not carry those from one location to another. The module copies them for you.
- With `forceSSL` nginx answers plain HTTP with a redirect from a server of its own, which has the usual access log. The links that Joseph shows begin with the address in `services.joseph.url`, so keep that an `https` one: a link opened over `http` is logged there, and has crossed the network in the clear.
- `proxyWebsockets` matters: the pages, the terminal, dictation and the editor all use WebSockets, and without it the app falls back to long polling and the terminal and the editor do not work.
- The pages' WebSocket is compressed (permessage-deflate), which makes the first reply of a long conversation about an eighth of its size. nginx needs no setting for it: it hands the browser's offer to the server and passes the frames on as they are. A proxy that takes `Sec-WebSocket-Extensions` out of the request only turns the compression off.
- The location for `/` covers everything else. The editor's pages and its websocket come through the app (see [The editor](#running-the-editor)), and its addresses name the folders you open and hold the tokens its connections come back with. So with the editor on, `nginx.enable` adds a `/vscode/` location that is the one for `/` with both logs off, as for login links. If you set `locations."/"` up without `nginx.enable`, add the `/vscode/` location above yourself. It needs `proxyWebsockets` and the two one-hour timeouts, because the editor's connection is a WebSocket that can sit quiet, both `access_log off;` and `error_log /dev/null;`, and what you set for `/` about who may connect.
- The module's two locations follow the one for `/`. When the server's address there ends in a path, even a lone `/`, they add their own path to it, since nginx would otherwise cut it off. A `return` you set for `/`, as for maintenance, answers for them too. An `extraConfig` of your own on one of them takes the place of the module's, the log settings included, and the build warns when it leaves one of the two out.
- `url` must be the address in the browser's address bar, scheme and all. Login links and the addresses of tasks' files are made from it, the session cookie is `Secure` when it is `https`, and the app's sockets refuse any other origin. If you also reach the app by another address, such as an IP address on a private network, list it in `origins`.
- When a device is logged out, a file on its way to it stops only if the proxy does not buffer responses. The server turns that off in nginx for each file it sends and for each answer of the editor's (`x-accel-buffering`). In another proxy, turn it off yourself.
- Attaching files needs no larger `client_max_body_size` (see [Attaching files](using.md#attaching-files)).
- With a certificate from a private CA, each device has to trust that CA, and the Android app is built with it (see [Building it](android.md#building-it)).

### First run

After the first `nixos-rebuild switch`, as the user the service runs as:

1. Sign in to Claude Code: run `claude` once and follow its login (`sudo -u joseph -i claude` with the default account). Joseph and its tasks use that login.
   The module also makes Claude Code compact at about 200000 tokens (`claude.autoCompactWindow`; see [Compaction of Claude Code sessions](configuration.md#compaction-of-claude-code-sessions)).
   If the account has connectors that change things in other services, decide which of them ask you first (see [Connectors that ask first](configuration.md#connectors-that-ask-first)) and turn on `claude.guardRefusals` with that list.
2. Sign in to GitHub: `gh auth login`. Tasks open pull requests with `gh` and push with that user's credentials, so check that the user can push to each listed repository (see [How a task in a repository ends](configuration.md#how-a-task-in-a-repository-ends)).
3. For the `codex` harness: `codex login` (see [Codex](harnesses.md#codex)). It is installed already; `codex.enable = false` leaves it out.
4. If you want the `copilot` harness: nothing more when `gh auth status` shows you signed in, otherwise `copilot login` (see [GitHub Copilot](harnesses.md#github-copilot)).
5. If you want the `opencode` harness: install it (`services.joseph.opencode.package`, as in the example above, or any install that puts `opencode` on the server's `PATH`), then `opencode auth login` for the provider you want to use. `opencode auth list` shows what it is signed in to (see [OpenCode](harnesses.md#opencode)).
6. Restart the service if you installed or signed in to a harness after it started (`sudo systemctl restart joseph`), since it looks for `codex`, `copilot` and `opencode` when it starts.
7. Check that it is up: `curl -fsS http://127.0.0.1:4000/health` (see [Health check](#health-check)).
8. Optionally, put an `AGENTS.md` in `paths.config`. Without one the starter policy applies (see [Delegation policy: AGENTS.md](configuration.md#delegation-policy-agentsmd)).
9. Log in from a browser: `joseph login` prints a link, a QR code and a short code, and the login page can scan the QR code with the device's camera (see [Log in](using.md#log-in)).
10. In **Settings**, set a password, so that you can log in later without the terminal, and choose the harness, model and effort for Joseph and for tasks.
11. On each device, turn on notifications in **Settings** and install the app (see [Notifications and installing the app](using.md#notifications-and-installing-the-app)).
12. Say something to Joseph. If it does not answer, open **Terminal and log** above the conversation and look at its terminal, which shows any sign-in or trust question the agent is waiting at.

## Run from a checkout

```sh
mix setup
mix phx.server
```

The app is at <http://localhost:4000>. Joseph's agent starts with the server. In development the `joseph` command is `bin/joseph`, so `bin/joseph login` prints the login link. The database is `joseph_dev.db` in the checkout, or the file `JOSEPH_DEV_DATABASE` names; it does not read `DATABASE_PATH`. It does read `PORT`, the locations, `JOSEPH_MCP_SOCKET` and the other `JOSEPH_*` settings under [Environment variables](configuration.md#environment-variables), so on a machine with an installed service, and above all in a shell a task of that service started, which inherits every one of the service's settings, drop them all before you start it: `. dev/isolated-env.sh` unsets every `JOSEPH_*`, `PHX_*` and `RELEASE_*` variable, `PORT`, `DATABASE_PATH` and `SECRET_KEY_BASE`, and sets a database, folders, a socket and a tmux server of the checkout's own in a temporary folder, with `JOSEPH_COORDINATOR=0` so that no second Joseph starts.

## Running the editor

With `services.joseph.editor.enable = true`, a workspace opens in VS Code in the browser. [The editor](using.md#the-editor) in the user guide says how it is used and what its limits are.

The editor is [openvscode-server](https://github.com/gitpod-io/openvscode-server), run as `joseph-editor.service` by the account the server runs as. Its version is the one in the host's nixpkgs, so it changes only when you update that. Telemetry is off. Extensions come from [Open VSX](https://open-vsx.org), not Microsoft's marketplace, which only Microsoft's own builds may use; the ones you install are kept in `editor.dataDir` and run as that account. Your settings, shortcuts, tasks and snippets are in `preferences` in the same folder, for every browser ([Preferences](using.md#preferences)). Settings can hold a token, so only that account can read them. The server never clears `preferences/kept`, where it puts the files that lost to another browser's and those that were deleted. It takes up to 1,000 files and 50 MB. When it is full, the log says `a preference was not saved (kept_full)`, and the file in question stays as it is in its browser until you delete what you no longer need from the folder.

How it is kept private:

- The editor listens on a Unix socket, `/run/joseph-editor/editor.sock`, in a folder only the server's account can enter. It has no TCP port, on loopback or anywhere else, and no login of its own.
- The web app serves it under `/vscode` and passes on only what a logged-in browser asks for. A browser that is not logged in gets the login page, and nothing it sends reaches the editor.
- Nothing another site starts reaches the editor. The browser says where each request began (`Sec-Fetch-Site`), which a page cannot change, and the web app passes on only requests that a page of the app or of the editor started. The editor's own page may also be opened from a bookmark, an address you type, or a link in another program. A link, pop-up, frame or form on another website is refused, and so is a browser too old to send that header (before Safari 16.4, Chrome 76 or Firefox 90). The editor's websockets must also come from the app's own origin exactly, scheme, host and port: `services.joseph.url`, and each of `origins`, which takes the scheme and port of `url` when written without them (`//10.0.0.5`).
- Two of the editor's pages open as a page at all: the editor itself, and the page that hosts its extension worker, which opens only as a frame inside the editor. Everything else the editor has, the other HTML in its package included, is sandboxed and cannot run a script as a page of the app.
- A link names a workspace, never a path: `/code/<workspace id>` or `/code/repo/<name>`. The server looks up the folder and checks it before it sends the browser to `/vscode/?folder=<path>`, and checks the folder again when the editor's page is asked for. A folder opens only when it is a workspace the server knows, or inside one: a listed repository's checkout, a task's worktree, a scratch area, a named workspace, or the private folder of a task with no workspace. It must be in `paths.workspaces`, `paths.scratch` or the vault's `workspaces` folder (a listed checkout may be wherever `repos` puts it), written with no `..`, and with no symbolic link anywhere on the way down. **Open Folder** inside the editor is held to the same rule, and a `.code-workspace` file or an empty window is refused.
- The editor's address takes `folder` and nothing else. VS Code would also read a `payload` there, which can name an extension to load and run, so an address with one is refused.
- A file from a workspace never opens as a page of the app, where a script in it could act as you. The editor's previews run in a separate origin (`vscode-cdn.net`, Microsoft's host for them), so the browser needs the internet for a Markdown preview or an extension's page.
- The editor is sent only the request headers it reads and the one cookie its server reads, `vscode.nls.locale`, which holds the display language. Your session cookie stays with the server, and so do an `Authorization` header, the address of the page you came from, and what a proxy in front of the server said of the request (`Forwarded`, `X-Forwarded-*`, `X-Original-Host`). A request's body is passed on up to 100 MB; the editor moves files over its websocket, which has no such limit. The server logs which folder a browser opened and why a request was refused, never a query string or a header.
- Logging a device out, from its own menu or in the settings, restarts the editor. Its connections are closed at once, and so is every other browser's, and nobody is let back in until the editor has restarted, which takes a second or two; a browser that opens the editor meanwhile gets a page that says so and tries again by itself. The restart ends every terminal open in the editor and whatever runs in it, on every device, so save your files before you log a device out. This is deliberate: the editor keeps a terminal running after its browser has gone, a closed connection does not end it, and the editor cannot say which browser opened which.
- The editor is shut before the device is logged out, and the server keeps that in a file (`/run/joseph/editor-hold`) and in the database, so restarting the server does not open the editor again. It opens only when the server sees another run of `joseph-editor.service`: systemd writes the unit's invocation ID to `/run/joseph-editor-run/id` as root before each start, where the server's account can read it and cannot change it. That step is the unit's only one as root and is given none of `services.joseph.environment`: the editor's own start script, which runs as the server's account, sets those variables for the editor. Keep it so, and set no `systemd.services.joseph-editor.environment` of your own. That account still owns the hold file and the database and can restart the server, so this does not stop someone with a shell as that account from opening the editor again (see below). If the restart never happens (the path unit is stopped, say), `/vscode` answers 503 until you restart the editor yourself: `systemctl restart joseph-editor`.

What it does not do: the restart at a logout ends what a terminal started in the ordinary way, which is everything in the editor's control group. It does not contain someone who had a shell there. A process can leave that group before the restart (`systemd-run --user`, a tmux server of the same account, cron), and one running as the server's account can delete the server's own files. As with a task's terminal, the login is the boundary: log a device out because you no longer use it, and do not count on that to undo what was done from it.

The folder rule is likewise about what the links and the editor's page open. The editor's terminal is a shell as the server's account, and **File > Open File** reads anything that account can. A logged-in browser already has that reach through a task's terminal, so the login is what protects the machine. Do not turn the editor on where a logged-in browser should not have a shell. The same goes for what you open in it: an extension you install runs as that account, and so does whatever a repository's files make the editor run once you trust the folder.

### Without the NixOS module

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

The hold is kept in `JOSEPH_EDITOR_HOLD_FILE`, or `editor-hold` in the runtime location, so it is still there after the server restarts. The database has a mark as well, in case the file cannot be written. Clear them only when you have restarted the editor yourself and the server cannot see that you did: stop the server, delete the file, run `UPDATE devices SET editor_restart_owed = 0` on the database and start the server again.

Name a folder in `JOSEPH_EDITOR_PREFERENCES_DIR` to have the server keep the editor's settings, shortcuts, tasks and snippets for every browser. The folder has to belong to the server's account, which closes it to everyone else, and neither it nor a folder above it may be one that others can write to or a symbolic link of a user's. The log says `the preferences cannot be kept` and why when it is not. Without the variable, each browser has its own.

In development the editor works only at the address the server is configured with, `http://localhost:<PORT>`, since its websockets must come from that origin. `http://127.0.0.1:<PORT>` is another origin and gets no terminal.

## Reading aloud

Joseph's replies can be read aloud in a voice made on the server. It is off until you set:

```nix
services.joseph.speech.enable = true;
```

That adds `joseph-speech.service`, which runs [Piper](https://github.com/OHF-Voice/piper1-gpl) on the CPU and listens on `127.0.0.1:8785`, and points the server at it. The unit has no network but the loopback, no access to the GPU or to your files, and writes nothing of what it reads to a file or the journal. Each device then turns the reading on for itself: see [Reading replies aloud](using.md#reading-replies-aloud).

Without it nothing is read aloud. A device with read-aloud turned on says that no voice is set up on the server, unless its user has let the device's own voice read.

It needs about 1 GB of disk for Piper and its libraries, and for each voice, which is kept loaded, 250 to 600 MB of memory. The longest texts take the most, and it is not given back until the unit restarts; systemd stops the unit at 1 GB with one voice, and 512 MB more for each other voice. On a processor with 8 cores and 16 threads that had other work running, a sentence of 100 characters took a quarter of a second to make with the default 4 threads and half a second with 1, and a short reply was heard within half a second of appearing on the page. It uses no CPU while nothing is read.

The default voice is `northern_english_male`, fetched from Piper's collection with a fixed hash. Others can be added under `speech.voices`, each with its model and configuration file, and then chosen in the web app's settings; `speech.voice` is the one that reads until somebody chooses. The [voice samples](https://rhasspy.github.io/piper-samples/) let you hear them first.

```nix
services.joseph.speech.voices.alba = {
  model = pkgs.fetchurl {
    url = "https://huggingface.co/rhasspy/piper-voices/resolve/6f75de497640247e030d7607ac2a5fe335b6f8e9/en/en_GB/alba/medium/en_GB-alba-medium.onnx";
    hash = "sha256-...";
  };
  config = pkgs.fetchurl {
    url = "https://huggingface.co/rhasspy/piper-voices/resolve/6f75de497640247e030d7607ac2a5fe335b6f8e9/en/en_GB/alba/medium/en_GB-alba-medium.onnx.json";
    hash = "sha256-...";
  };
};
```

Piper and the script that runs it are under the GNU GPL, version 3 or later, and each voice has a licence of its own, in the `MODEL_CARD` beside it. The default voice was made from recordings under CC BY-SA 4.0. Using them on your own server asks nothing of you. If you pass Piper on, the GPL's terms apply, and if you pass the voice on, its makers must be credited and any version you change must carry the same licence. [NOTICE](../NOTICE) has the credits, and the GPL's text is in [nix/speech/COPYING](../nix/speech/COPYING).

Without the NixOS module, run `nix/speech/joseph_speech.py` with a Python that has `piper-tts`, giving it `--voice NAME=/path/to/voice.onnx` for each voice (the `.onnx.json` beside it) and `--port`, and set [`JOSEPH_SPEECH_URL`, `JOSEPH_SPEECH_VOICES` and `JOSEPH_SPEECH_VOICE`](configuration.md#environment-variables).

## Connecting to an MQTT broker

The server can listen to an MQTT broker on the same machine and notify your devices when a message arrives, such as one from NUT when the UPS goes on battery, or start a task ([Tasks from MQTT](using.md#tasks-from-mqtt)). [Notifications from MQTT](using.md#notifications-from-mqtt) covers the subscription files.

1. Give the server a way into the broker that can read the topics it needs and write nothing. The server's agents run as the server's user, so any password the server can read, they can read too, a systemd credential included. The safer way has no password: a Unix socket listener that takes anonymous clients, lets them read only the topics the server needs, and only the server's user may open. With NixOS's Mosquitto:

   ```nix
   services.mosquitto.listeners = [
     # ...the other listeners
     {
       address = "/run/mosquitto/joseph.sock";
       port = 0;
       omitPasswordAuth = true;
       settings.allow_anonymous = true;
       acl = [ "topic read home/storage/alerts/ups" ];
     }
   ];
   # Mosquitto makes the socket mosquitto:mosquitto 0770; let the server's
   # user (garth here) open it too. "-" leaves the broker running if this fails.
   systemd.services.mosquitto.serviceConfig.ExecStartPost = [
     "-+${pkgs.acl}/bin/setfacl -m u:garth:rw /run/mosquitto/joseph.sock"
   ];
   ```

   Only root and the broker can write in `/run/mosquitto`, so nothing else can take the socket's place while the broker is down. Setting the broker's `max_packet_size` (such as `services.mosquitto.settings.max_packet_size = 262144;`) also keeps a large message from reaching the server, which reads each packet whole before it drops one over 64 KB.

2. Tell the server where the broker is and which topics a subscription may use:

   ```nix
   services.joseph.subscriptions = {
     topics = [ "home/storage/alerts/ups" ];
     mqtt.url = "unix:///run/mosquitto/joseph.sock";
   };
   ```

   A broker user with a password works too, on the socket or on a loopback port: set `mqtt.username` and `mqtt.passwordFile` (`mqtt.url = "mqtt://127.0.0.1:1883";` for the port). `passwordFile` is a string. Do not write it as a Nix path (`./mqtt-password`) or point it into the Nix store: anything in the store can be read by every user, and the server refuses both. On a loopback port, while the broker is down, any program on the machine can take the port, and the server would send it the password at its next try.

3. Rebuild. The server starts without the broker and connects when the broker is up. It connects again by itself after the broker restarts, waiting up to a minute between tries. It connects only while at least one subscription is in use.

The connection is plain MQTT 3.1.1 with no TLS, so the server refuses a broker that is not on the same machine. A password is kept out of the server's log.

`subscriptions.maxRate` (12) is the most notifications one subscription may send in an hour, or the most tasks it may ask for, and `subscriptions.totalRate` (30) the most notifications for all of them together. A subscription file can ask for fewer, never more.

A subscription that starts tasks gives whoever can publish to its topics a way to start an agent on this machine, with the message in its brief. Allow such a subscription only topics whose publishers you trust, and give the server's broker user read access to those topics alone.

## Health check

`GET /health` (or `HEAD`) answers `200` with `{"status":"ok"}` when the app is up and its database answers a query, and `503` with `{"status":"unavailable"}` when the database does not. It needs no login and says nothing about you, your sessions or the configuration, so a monitor or a script run after a deploy can call it:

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

## The `joseph` command

| Command | Who runs it | What it does |
| --- | --- | --- |
| `joseph login [address]` | You | Prints a one-time login as a QR code, an address and a short code. |
| `joseph mcp` | Agents | The MCP bridge to the server. |
| `joseph signal <event>` | Agents' hooks | Tells the server a turn has begun or ended. |
| `joseph permission` | Agents' hooks | Passes a permission prompt to the server and waits for the decision. `joseph permission copilot` is Copilot's notification hook: a prompt on Copilot's screen becomes a permission request, which the server answers on the screen. OpenCode's plugin runs it for each question when `opencode.permissions` is `ask`. |
| anything else | You | Goes to the release's own script (`start`, `remote`, `eval`). |

## How the server uses git

The server runs git itself, to make and remove worktrees, to see what a task has left uncommitted and to talk to the remote. Tasks can write to those repositories, so the server's git takes no program from a repository's own configuration: no hooks, no filters, no credential helper, no `core.sshCommand`. Git run by you or by an agent is not affected.

- To reach a remote the server reads only three things from the global configuration of the user it runs as (`git config --global`): credential helpers, with their `username` and `useHttpPath`, and `core.sshCommand`. Other settings for remotes, such as a proxy or a certificate authority, go in `services.joseph.environment` as `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_0`, `GIT_CONFIG_VALUE_0` and so on, which agents get too. Nothing from a repository's own configuration is used for a remote but its URL.
- The server fetches only from remotes on github.com, gitlab.com, codeberg.org and bitbucket.org, and from local paths. A repository whose remote is on another host, your own GitLab for example, needs that host in `services.joseph.gitHosts` (`JOSEPH_GIT_HOSTS` without the module). Without it, a task on the direct lane fails at the fetch, and one on the branch lane starts on a branch cut from what was last fetched, and its brief says why. Name the host as the remote's URL does: for an alias from `~/.ssh/config`, the alias.
- An `ssh`, `git` or `user@host:path` address is fetched from only in a plain form: a user and a host made of letters, digits, `.`, `_` and `-`, an optional port, and a path of those characters with `/`, `~` and `+`. The server gives git the address as it read it, not the repository's text. Anything else, such as an IPv6 address or a `%` escape, is refused; use the host's name or an alias from `~/.ssh/config`.
- A branch-lane task is refused when the server cannot tell which branch is the remote's default, as when it would not fetch and the checkout has no `refs/remotes/<remote>/HEAD`. `git remote set-head <remote> --auto` in the checkout records it.
- Before a fetch the server checks that nothing it would write in the repository's git folder (its objects, the remote's branches and their logs) is a link, and refuses the fetch if something is. A link put there in the instant between that check and the fetch is not caught.
- A fetch by the server updates the remote's branches (`refs/remotes/<remote>/*`) and nothing else, whatever fetch refspec the repository has.
- Git LFS and git-crypt work through filters, and the server's git runs neither. A worktree the server makes for a repository that uses Git LFS has the pointers until someone runs `git lfs pull` in it. For git-crypt it has the encrypted text, and `git-crypt unlock` does not work in such a worktree, so give a repository that uses git-crypt the direct lane, `mode = "direct"` ([Git modes](configuration.md#git-modes)), and unlock its checkout yourself. Until a git command of yours or an agent's refreshes the checkout's index, the server can count files under such a filter as uncommitted and refuse to fast-forward the checkout; `git status` in the checkout clears it. With the sandbox on, the server's fast-forward of a direct-lane checkout then writes the pointers over the Git LFS files it changes, and `git status` calls the checkout clean, so run `git lfs pull` there after each sync. Expect the same of git-crypt's encrypted text, which has not been tried.
- Remotes may use `file`, `git`, `http`, `https` and `ssh`. For another, set `GIT_ALLOW_PROTOCOL` in `services.joseph.environment` to the whole list, separated by colons. A redirect from an `https://` address to an `http://` one is not followed, whatever the list says. A remote whose own address is `http://` is fetched from as usual.
- Commands on local files run in a [bubblewrap](https://github.com/containers/bubblewrap) sandbox. If it cannot start, those commands fail, and so do tasks in a repository. On a host without user namespaces, turn it off with `services.joseph.environment.JOSEPH_GIT_JAIL = ""`. Without it the server logs a warning at start. Git run without the sandbox still uses none of a repository's programs, but a fetch then keeps the settings the server writes for it in a private folder of the temporary folder, where another program running as the same user could change them while git runs.
- A fetch over SSH uses the SSH configuration of the user the server runs as and the system's, includes and host key checks among them. In the sandbox SSH would refuse an included file that belongs to root, so the server gives it a read-only copy at the same path. OpenSSH's own rule still holds: a configuration file that somebody other than its owner can write to is refused.
- To find those files the server runs `ssh -G` before each fetch, outside the sandbox and with five seconds to answer. The commands of any `Match exec` in the SSH configuration therefore run twice for a fetch, the first time outside the sandbox. If they take longer than the five seconds, SSH gets no copies, and a fetch that needs one fails.
- An address that git's settings for the system or the server rewrite to SSH (`url.<base>.insteadOf`) is not covered. The server looks at the address the repository has, so SSH gets no copies for such a fetch, and it fails in the sandbox if the SSH configuration includes a file of root's. Give the remote its SSH address instead.
- When a fetch fails before a task's worktree is made, the task starts from what was last fetched, and `start_task`'s result, the task's brief and the journal say so. The reason is one of five: the server's own SSH setup did not allow it, the remote did not accept the server's sign-in, the remote redirected from HTTPS to plain HTTP, the remote could not be reached or did not answer in time, or a problem the server does not recognise. On the direct lane the task is not started. To see what git says itself, run `git -C <checkout> fetch` as the user the server runs as.
- A remote's host has ten seconds to take the connection, for each of its addresses, and a fetch has a minute in all. A `ConnectTimeout` in the SSH configuration replaces the ten seconds. When the SSH configuration reaches the host through a `ProxyCommand` or a `ProxyJump`, only the minute applies, unless you set a `ConnectTimeout`.
- When the files that join a worktree to its repository do not agree, the server does not run git there. The journal has a line that begins "Git was not run in", which says which file is wrong. A refusal's reason, in a task's brief or what Joseph is told, is in the server's own words and never quotes the repository; the journal has the detail.
- Every git command of the server runs through `sh` with `set -o pipefail`. The NixOS module puts bash on the service's path. Without it, the `sh` on the server's path must have `pipefail` (dash has it from 0.5.12, which Ubuntu 22.04 does not ship), or every git command of the server fails with status 125.

## Running tasks in a sandbox

A task can run in a sandbox made with [bubblewrap](https://github.com/containers/bubblewrap): a view of the machine that holds the task's own folders and the system's programs, as the same user and with no extra privilege. It is off until you turn it on, in two places. It is not ready to be switched on with sign-ins yet, so leave it off for now.

1. On the server: `services.joseph.sandbox.enable = true;`, and a sign-in for each harness whose tasks are to run in it: [Claude Code's](#claude-codes-sign-in), [Codex's](#codexs-sign-in), [Copilot's token](#copilots-token) and [OpenCode's](#opencodes-sign-in). This alone changes no task. A harness with no sign-in set up for the sandbox still works outside it.
2. In the policy: the [`sandbox` section](configuration.md#the-sandbox-for-tasks) of `AGENTS.md` says which tasks run in it, by repository or by kind of workspace. Once the server has a sandbox, `AGENTS.md` has to be there and whole: with the file missing or empty, or its front matter cut short, setting nothing or holding a section the server does not know, no task starts until it is put right, because the starter the server would otherwise fall back on sandboxes nothing. To try it on one repository, write `sandbox: {repos: {<name>: on}}`. To turn it off again, take the entry out or write `off`. Tasks started after the change follow it, and a task that is running stays as it started.

What a sandboxed task has:

- Its workspace, its files area and the files attached to its messages. On a repository the workspace is a repository of the task's own, made for it from the server's checkout, with the remote's branches and tags as the server last saw them. A repository whose remote the server has never reached starts no sandboxed task until it has answered once. The task commits, branches and rebases there as usual. Nothing of the server's checkout is in its view: not its settings or hooks, and not the branches and worktrees of other tasks.
- A home folder and a `/tmp` of its own, kept until the task's files are removed.
- The system's programs: `/nix/store`, `/run/current-system` and the usual paths. A Nix shell works where the Nix daemon does not trust the server's user (see below).
- The network, as outside. The sandbox does not limit what a task connects to.
- A few of your git settings, to read: the name and address for its commits, and plain choices such as `pull.rebase` and `init.defaultBranch`. The server copies those into a file of its own for the task. Your settings files themselves are not there, so an address with a token in it, a credential helper, an alias or an included file stays outside. Your `ignore` and `attributes` in `.config/git` are there to read.
- Your own instructions for its harness, to read. A hook among them runs inside the sandbox.
  - Claude Code: `CLAUDE.md`, `rules`, `skills`, `commands` and `agents` in `~/.claude`.
  - Codex: `AGENTS.md`, `prompts` and your skills in `~/.codex`.
  - Copilot: `copilot-instructions.md`, `instructions`, `agents`, `skills` and `hooks` in `~/.copilot`.
  - OpenCode: `AGENTS.md`, `agents`, `commands` and `skills` in `~/.config/opencode`.
- Not your settings files for any of the four (Claude Code's and Copilot's `settings.json`, Codex's `config.toml`, OpenCode's `opencode.json`): they can hold keys and name MCP servers. The task's model and effort are the ones Joseph chose for it, which the server passes at the start. A provider or an MCP server that only those files define is not there for a sandboxed task. From Claude Code's `settings.json` the server passes on these at each start: your `deny` and `ask` permission rules, the switches that hold Claude Code back (`disableAutoMode`, `useAutoModeDuringPlan`, `disableSkillShellExecution`, `enableAllProjectMcpServers` as `false`, and in `permissions` `disableBypassPermissionsMode`, `denyInsteadOfPrompting`, `blockReadsOutsideWorkingDirectories` and `blockWritesOutsideWorkingDirectories`), your lists that keep MCP servers out (`deniedMcpServers`, `allowedMcpServers` and `disabledMcpjsonServers`), your rules for the `auto` mode (`autoMode`), and your choice about attribution lines (`attribution`, or the older `includeCoAuthoredBy`). Nothing else in that file reaches a sandboxed task, your `allow` rules and `env` included, and your own hooks do not run inside. The task can read what was passed on and cannot change it. If the file is there and those rules cannot be read, the task does not start and says so. A switch that turns off the permission mode the server starts tasks in stops the start too, and the failure names the switch: `disableAutoMode` does that with the default mode, `auto`. So do three settings that hold an agent back and cannot be passed on: `disableAllHooks`, limits for Claude Code's own `sandbox`, and a list that keeps out the MCP server named `joseph`. The server's log names the other keys it left out that may be limits, without their values.
- The sign-in of its own harness, and no other harness's.
- The folders the policy gives it (`sandbox.folders`).
- Its tools for Joseph, through a socket of the server's that serves sandboxed tasks only.

What it does not have: the rest of your home (keys, logins, shell history, other programs' settings), other tasks' folders, other repositories, the vault, the server's database, key and sockets, `/run/secrets` and the like, your session's runtime folder (tmux, D-Bus, systemd), and any process outside it.

So nothing you would not hand to a task belongs in the files it can read. Keep tokens and keys out of your instructions, agents and skills: use a file elsewhere, or a variable of the server's.

**Memory.** Each sandboxed task may hold a quarter of the machine's memory, counted over everything it runs at once, and no swap (`services.joseph.sandbox.memoryMax`, `"25%"` by default; `"8G"` and the like set a size, `null` no limit). When a task goes past it, the system stops the program that holds the most, usually a compiler or a test run, and the rest of the task carries on. The program ends as "Killed", and the agent is told beforehand what that means, so it can run less at once and say so in its report. If the agent itself is stopped, the task fails and its failure names the limit and how to raise it. The limit needs systemd 254 or later; on an older one, set it to `null`, or a task that must be sandboxed does not start.

All the sandboxed tasks together may hold `services.joseph.sandbox.memoryTotal`, `"60%"` of the machine's memory by default, so that the server and the rest of the machine keep the remainder however many tasks run. When the tasks reach it, the system stops the program that holds the most among all of them, which may be another task's than the one that asked for more; every task carries on with what is left of it, and one whose agent was stopped fails and says that it was the total. Run fewer large tasks at once, or raise the total, if that happens. A task may also have 8192 processes and threads at once, which is far more than a build or a test run takes: a program that starts new ones without end is refused more and harms nothing else.

The limits are held by systemd (254 or later) for the server's user, whose own systemd manager has to be running with nobody logged in. The module sees to that (lingering); elsewhere, run `loginctl enable-linger <user>` once. Where no such limit can be set, a task that must be sandboxed does not start and says why.

**Pushing and fetching.** A sandboxed task has no key or login for a remote, so `git push` and `git fetch` do not work inside. It commits, and asks the server to push its branch and open the pull request (`push_branch`), or to bring what is new on the remote (`fetch_remote`). For a push the server first takes the branch as it stands into its own checkout, and pushes that commit: what the task does to its repository afterwards changes nothing that is sent. It pushes the branch the task was given and no other, never with force, never the default branch and with no tags, the way it fetches ([How the server uses git](#how-the-server-uses-git)): to an allowed host, with none of the repository's own settings or hooks. Where it pushes is read in the server's own checkout of the repository, the one `repos` lists, and nothing in the task's folder changes it. A remote that has a separate address for pushes (`pushurl`) is refused, and so is one with a password or a token in its address: take it out with `git remote set-url` and leave the sign-in to git's credential helper. The address has to be an SSH one or `https://`. One that begins with `http://` or `git://` is refused. The pull request is opened with `gh` as the server's user. List a repository under `sandbox.no_push` in the policy and nothing of its sandboxed tasks is pushed.

**Protect the default branch.** The server asks the remote which branch is its default just before a push and refuses to push to that one. If somebody makes the task's branch the default in the moment between, the server does not notice. A branch protection rule or a ruleset on GitHub that refuses direct pushes to the default branch closes that gap, and is worth having for any repository that agents work on.

**Git's own sandbox.** The server works on a sandboxed task's repository only inside the sandbox it runs its own git in (`JOSEPH_GIT_JAIL`, which the NixOS module sets). A server without it starts no sandboxed task on a repository.

**What it costs.** A task's own repository takes longer to make than a worktree and has git storage of its own: for Joseph's repository about a second and 21 MB a task, against a tenth of a second and next to nothing. The storage goes when the task's files are removed. The task's commits reach the server's checkout when the server pushes and when the task's folder is removed, and not before, so a branch that was never pushed is in the checkout only after the task has been archived and cleaned up.

**What is kept.** After a task is archived and its days are over, the server deletes its repository only when it knows that nothing in it would be lost. It keeps one with files that are not committed, with another branch, tag, stash or worktree, with work that no branch leads to (an amended or rebased commit leaves some, and so does a file that was staged and then changed before the commit), with a filled submodule, with a changed setting, a hook or any other file in its git folder that the server does not know the purpose of, or with a branch that the checkout's own branch of that name has parted from. It keeps it as well when it cannot tell, and while a program on the machine still has the folder open. A task that committed its work and left none of these is cleaned up by itself. Files that a `.gitignore` names go with the repository, and so does a repository inside a folder that a `.gitignore` names. Kept ones take disk space until you remove them, with **Remove…** in the [workspaces overlay](using.md#repositories-the-server-kept).

The last commit the server took from each task's branch stays in its checkout of the repository, under `refs/joseph/taken/<the task's folder>/<commit>`, also after the branch and the task's repository are gone. These names cost next to nothing for work that was merged. To see them, and to drop them all once you are sure you need none:

```sh
git -C /path/to/checkout for-each-ref refs/joseph/taken
git -C /path/to/checkout for-each-ref --format='delete %(refname)' refs/joseph/taken |
  git -C /path/to/checkout update-ref --stdin
```

Git then removes commits that nothing else leads to when it next tidies up.

**Nix.** The daemon's socket is in the sandbox only when the daemon itself says it does not trust the user the server runs as (`nix store info --json --store unix:///nix/var/nix/daemon-socket/socket` says `"trusted": false`). If the question fails or is not answered in time, the socket is left out. A trusted user can have the daemon run anything, so for one the socket is left out and Nix does not work inside. Keep the server's user out of `nix.settings.trusted-users`.

**What is not there yet.** A task on the direct lane of a repository does not start when the policy says it must be sandboxed, and says why. So does a task in a harness that has no sign-in for the sandbox, one on a branch that is checked out in the server's checkout, and one on a branch that still has a worktree with unsaved work from a task outside the sandbox. The status line's usage figures, Claude Code's and OpenCode's plugins, Copilot's MCP settings and Codex's history are not inside, and browser tests have not been tried there. Nothing limits a task's use of the processor or the disk.

A task's card and page say **In the sandbox** or **Outside the sandbox**, with the setting that decided.

### Claude Code's sign-in

A sandboxed Claude Code needs a sign-in, and your `~/.claude` is not in its view. There are two ways to give it one.

**A folder for the sign-in** (`services.joseph.claude.loginDir`). Claude Code keeps its sign-in in one file, `.credentials.json`, and renews it by writing that file again. With a folder set, the server tells every Claude Code session it starts to keep the sign-in there, and a sandboxed session gets that folder and nothing else of Claude Code's. The account, the plan's allowance and your claude.ai connectors are the same as outside.

Every Claude Code that runs as the server's user must use the same folder, your own shells included. Two that keep the sign-in in different places each renew their own copy, and the first renewal signs the other out. So:

1. Stop the server and every Claude Code that runs as its user.
2. Make the folder, closed to others, and move the sign-in into it. Move it, do not copy it:

   ```sh
   install -d -m 0700 /var/lib/joseph/claude-login
   mv ~/.claude/.credentials.json /var/lib/joseph/claude-login/
   ```

   The server checks the folder whenever a sandboxed task starts. It has to be a folder of its own and not a link, belong to the server's user, be closed to everyone else (mode 0700) and hold a sign-in in a plain file. The folders above it have to belong to root or the server's user and be closed to writing by anybody else, `/tmp` and the like excepted. It may not be your home, Claude Code's own folder or one of the server's folders, nor be inside one of them, the database's folder excepted. If it fails the check, sandboxed Claude Code tasks do not start, and the server's log says what is wrong.

3. Set `services.joseph.claude.loginDir = "/var/lib/joseph/claude-login";` and, for your own shells, the same value as `CLAUDE_SECURESTORAGE_CONFIG_DIR` (in NixOS, `environment.sessionVariables` or your shell's profile).
4. Rebuild, start the server, and check with `claude auth status` in a new shell.

To go back, stop everything again, move the file back to `~/.claude`, and take out the option and the variable. If a session says it is signed out, run `claude` and `/login` once in a shell that has the variable. Every session then finds the new sign-in in the folder.

The file also holds the sign-ins of connectors you added from Claude Code. Every sandboxed Claude Code task can read and write the folder, so it holds what you would let any such task use. In plain terms:

- A task can read the sign-in, and the sandbox does not limit the network. A task that follows instructions hidden in something it reads could use your account or send the sign-in elsewhere.
- A task can change or remove the file. Every Claude Code session on the server, Joseph's included, is then signed out until you run `/login` once, as above.
- If you think a sign-in was copied, sign that session out on claude.ai as well. A new `/login` on the machine does not end a copy's use.

The token file below keeps your own sign-in out of the tasks' reach, at the cost of the connectors.

**A token file** (`services.joseph.sandbox.claudeTokenFile`), used when there is no folder. `claude setup-token` prints a token that lasts a year. Put it alone in a file only the server's user can read. Nothing else needs to change, and a sandboxed task then has no part in your own sign-in. A session signed in this way does not get the connectors of your claude.ai account.

With neither, a Claude Code task that must be sandboxed does not start.

### Codex's sign-in

A sandboxed Codex has no view of your `~/.codex/auth.json`. It signs in from a folder of its own that holds a second sign-in to the same account, which every sandboxed Codex task shares and renews. Your own sign-in stays where it is, for Codex outside the sandbox and for your shells. The second is a sign-in like one made on another machine.

1. Make the folder, closed to others, as the user the server runs as:

   ```sh
   install -d -m 0700 /var/lib/joseph/codex-login
   ```

2. Sign in to it once. `CODEX_HOME` makes Codex keep this one sign-in there and leaves `~/.codex` alone:

   ```sh
   CODEX_HOME=/var/lib/joseph/codex-login codex login
   ```

   On a machine with no browser, add `--device-auth`. If your Codex keeps sign-ins in the system's keyring, the folder stays empty: add `-c cli_auth_credentials_store=file` after `login`.

3. Look at what is there: `ls -A /var/lib/joseph/codex-login`. Keep `auth.json` and delete anything else Codex left, since every sandboxed Codex task can read the folder.
4. Set `services.joseph.codex.loginDir = "/var/lib/joseph/codex-login";` and rebuild.

Every sandboxed Codex task can read and write that folder. So a task that follows instructions hidden in something it reads could use the account or send the sign-in elsewhere, as with Claude Code's folder, and a task can remove the file, which signs the sandboxed Codex tasks out until you repeat step 2. Removing the file does not end the use of a copy that was taken: if you think one was, end the account's sessions with the provider as well.

The server checks this folder as it checks [Claude Code's](#claude-codes-sign-in), and it may not be Codex's own (`~/.codex`) or the folder of Claude Code's sign-in either. If it fails the check, or has no `auth.json` in it that Codex can sign in with (with ChatGPT, or an API key), a Codex task that must be sandboxed does not start and the server's log says what is wrong.

### Copilot's token

A sandboxed Copilot has no view of your GitHub login: not `gh`'s, and not the accounts Copilot itself keeps in `~/.copilot/config.json`. It signs in with a token you make once, which can ask Copilot and can do nothing else on GitHub.

1. Open <https://github.com/settings/personal-access-tokens/new> (on GitHub: your picture, **Settings**, **Developer settings**, **Personal access tokens**, **Fine-grained tokens**, **Generate new token**).
2. **Token name**: one you will recognise, such as `joseph-sandbox-copilot`. **Expiration**: your choice. When it runs out, sandboxed Copilot tasks stop at the sign-in until you replace the file.
3. **Resource owner**: your own account, not an organisation. The permission below is offered only for a token your own account owns.
4. **Repository access**: **Public repositories**. The token needs no repository of yours.
5. **Permissions**: choose the **Account** tab, click **Add permissions** and tick **Copilot Requests**. Add nothing else, and nothing under **Repositories**.
6. **Generate token**, and copy it. It begins `github_pat_`, and the server takes no other kind: a classic token (`ghp_`), or the one `gh auth token` prints (`gho_`), cannot be limited to Copilot, and a Copilot task that must be sandboxed does not start with one.
7. Put it alone in a file that only the server's user can read, without it passing through your shell's history:

   ```sh
   install -m 0600 /dev/null /var/lib/joseph/copilot-token
   cat > /var/lib/joseph/copilot-token    # paste, Enter, Ctrl-D
   ```

8. Set `services.joseph.sandbox.copilotTokenFile = "/var/lib/joseph/copilot-token";` and rebuild. A secrets manager's file does as well.

The server reads the file at each start, so a new token needs no restart. A sandboxed Copilot task can read its token, and the sandbox does not limit the network, so a task that was led astray could send it elsewhere. Whoever has it can spend your Copilot allowance and nothing more, until you delete the token on the same GitHub page.

The server checks the token's kind and cannot see which permissions it has. A fine-grained token with more permissions works too, and gives every sandboxed Copilot task those permissions, so keep to the one.

Without the file, or with a token of another kind in it, a Copilot task that must be sandboxed does not start and says which.

### OpenCode's sign-in

OpenCode keeps its sign-ins in the database that also holds its conversations, so a sandboxed OpenCode task has a database of its own, and each start imports a sign-in that you exported once.

Two kinds of sign-in can go inside, because a copy of them stays good:

- an API key, for any provider;
- GitHub Copilot's sign-in, which OpenCode keeps as one token that is never renewed. It can use Copilot and read your GitHub profile, and nothing else on GitHub.

The other account sign-ins (ChatGPT, OpenCode's own console, GitLab, xAI, DigitalOcean, Poe, Snowflake) are renewed by replacing a token. A task that renewed its copy would sign your own OpenCode out, and every other task with it, so the server refuses a file that holds one. So do sign-ins that only point at another program's login (Claude Code's, an AWS profile, the Azure CLI), which is not in the sandbox. For those providers, give the sandbox an API key.

1. See what OpenCode is signed in to, as the user the server runs as: `opencode auth list`.
2. Export the sign-in the sandboxed tasks are to use, into a file only that user can read:

   ```sh
   install -m 0600 /dev/null /var/lib/joseph/opencode-auth.json
   opencode auth export <name> > /var/lib/joseph/opencode-auth.json
   ```

   `<name>` is the provider's name or ID as the list shows it, such as `github-copilot`. Without a name every sign-in is exported. To export all of them and keep only the two kinds that can go inside:

   ```sh
   opencode auth export \
     | jq '[.[] | select(.value.type == "key" or (.integrationID == "github-copilot" and .value.expires == 0))]' \
     > /var/lib/joseph/opencode-auth.json
   ```

   Every sandboxed OpenCode task has every sign-in in the file, so leave out what tasks do not need.

3. Set `services.joseph.sandbox.opencodeAuthFile = "/var/lib/joseph/opencode-auth.json";` and rebuild.

The file holds the keys themselves, so treat it as one. A sandboxed OpenCode task can read what was imported, and could send it elsewhere, as above.

After you change a key, export again. A task that is resumed takes what the file holds then, and one that is running keeps what it started with.

The keys also stay in each task's own folder, after the task has ended or failed to start, until the clean-up of the archived task removes that folder. No other task can read them there. Use keys made for this, which you can revoke at the provider without touching anything else.

The models a sandboxed OpenCode task can use are those of the providers in the file. Your `opencode.json` is not in the sandbox, so a provider that only it defines, such as a model you host yourself, is not there. Where OpenCode needs no sign-in at all the file is still needed and says so: an export with nothing in it, `[]`.

Without the file, or with a sign-in in it that is of another kind or that OpenCode could not import, an OpenCode task that must be sandboxed does not start and says why, with the providers at fault. In the last case, export again with the installed OpenCode and leave what it prints as it is.

## Where things are kept

- The database holds sessions, their logs, devices and push subscriptions, stashed drafts, a record of each attached file (the file itself is in the uploads location), what you chose under **Settings** (the harness, model, effort and progress level, how many days archived tasks' files are kept and the memory switch), when the widgets last changed and when you last looked at them, and each schedule's last and next run. Back it up with whatever you use.
- Agents run in a tmux server kept for them. `tmux -L joseph attach` shows them from a terminal (`tmux -L joseph-dev attach` for a server started from a checkout).
- The vault (`paths.vault`) holds what is worth keeping, each kind in a folder of its own. So far that is `workspaces/`, the named workspaces, `artefacts/`, what tasks handed over when they completed, `schedules/`, the schedule files, `coordinator/` and `repos/`, Joseph's memory (see [Memory](using.md#memory)), `widgets/`, the widgets and their arrangement (see [Widgets](using.md#widgets)), `dictation/`, the dictation glossary and what dictation has learned, and `subscriptions/`, the MQTT subscriptions. Sync it or back it up with whatever you use; see [Restoring a server](#restoring-a-server).
- The uploads location (`paths.uploads`) holds the files you attached to messages, one folder for each. Nothing removes them; see [Attaching files](using.md#attaching-files) for how to clear them. It is outside the vault, so back it up separately if you want the attachments kept.
- Claude Code asks before working in a directory it has not seen. The server marks the scratch location, the vault's `workspaces/` folder and each listed repository as trusted in `~/.claude.json`, so workers do not wait at that question. Claude Code asks about the repository a worktree belongs to, so that covers the task worktrees, and the direct lane works in the listed checkout itself.
- Codex is told on its command line that the session's working directory, and nothing else, is trusted, so nothing is written to `~/.codex/config.toml`. In a git worktree that is enough, though Codex's own question would trust the whole repository. Codex keeps its rollouts in `~/.codex/sessions/`.
- Copilot keeps the folders a person trusted in `trustedFolders` in `~/.copilot/config.json` (in `COPILOT_HOME` when that is set). The server adds a task's own working directory there while the task needs it, notes the entry in `joseph-trust.json` beside that file, and takes out only the entries it noted. Copilot keeps each session's log in `~/.copilot/session-state/`.
- OpenCode is given its configuration in its environment, so nothing is written to its settings. It keeps each session in its own database, where `opencode --session <id>` opens it.

## Restarting and updating the service

The unit has `KillMode=process`, so a restart of `joseph.service` stops the server alone. The tmux server and the agents in it keep running, and so does each agent's `joseph mcp` bridge, which connects again when the socket is back. Joseph, and any worker that was open before the restart, carries on in the same conversation. `GET /health` answers again once the server is back (see [Health check](#health-check)).

The agents and the programs they run count towards the memory of `joseph.service`. With `OOMPolicy=continue`, the server stays up when the kernel kills one of them because the machine is out of memory. If the kernel kills the server itself, systemd starts it again.

- A tool call made while the server is down waits for it for up to a minute. After that the agent gets an error that says the call was not made, and it can call again later.
- A call that was in the middle of being handled when the server was killed gets an error that says nobody knows whether it took effect. On an ordinary stop the server finishes and answers such a call first.
- A hook that fires while the server is down (`joseph signal`, `joseph permission`) waits for up to thirty seconds. If the server stays down longer, a turn that ended in that time is not recorded as ended, and the session shows as running until its next message or until the report on a quiet task comes.
- When a new version has other tools, the agent reads the list again after the bridge has connected. Its instructions are still the ones it was started with, so start a new conversation with Joseph after an update that changes them.
- Each time a bridge connects again, the session's log gets a `bridge_reconnected` entry. After a restart, look for it on Joseph's page.
- A session that was started by a version from before the bridge could reconnect loses its tools at the restart that installs this one, because its bridge is the old program. Start a new conversation with Joseph after that one update.

[upgrading.md](upgrading.md) has a dated note for each update that changed behaviour or needs a step from you.

## Restoring a server

The server makes no backups of its own, so a rebuilt server has what you bring back to it:

| What | Where it is | How it comes back |
| --- | --- | --- |
| The machine and the service's settings | Your host's flake | `nixos-rebuild`, or `nixos-anywhere` on a new machine. |
| Schedules, named workspaces, artefacts, dictation's word lists, memory, widgets | The vault (`paths.vault`) | From the tool you sync or back the vault up with. Restore the directory before starting the service, or while it runs: schedule files are picked up as they arrive. |
| `AGENTS.md` | The config folder (`paths.config`) | From your own copy. Keeping the folder in a git repository with a remote is the simplest. Without the file, the starter policy applies. |
| The editor's settings, shortcuts, snippets and extensions | `editor.dataDir` | From a backup of the directory, if you make one. Without it, the settings, shortcuts and snippets come back from a browser that has them when you open the editor there, and you install the extensions again. |
| Files attached to messages | The uploads location (`paths.uploads`) | From a backup of the directory, if you make one. Without it, restored conversations name their attachments and show them as deleted. |
| Sessions, logs (and with them the history of conversations with Joseph), logged-in devices, stashed drafts, the choices under **Settings** | The database (`paths.database`) | From a backup of the file. Without one the server starts empty, and you log in again with `joseph login`. |

Schedules need only the vault. Each file is the whole of its schedule, so they are back as soon as the files are, whether or not the database was restored. If nothing syncs or backs up the vault, the schedules are lost with the machine.
