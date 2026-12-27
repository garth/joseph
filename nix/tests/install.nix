# A NixOS machine with nothing but this flake's module and the options a
# new install sets: the server starts and answers /health, the pinned
# harness CLIs and gh are on the system PATH for the service's user to log
# in with, and a restart copies the variables meant for tasks into a tmux
# server that is already running, before the release starts, leaving out
# the server's own and taking away what tasks are not to get. The server's
# git also fetches over SSH in its sandbox, from an sshd on the machine,
# with the SSH configuration NixOS writes by default. The editor's unit
# starts with a stand-in for the editor, which gets the variables meant
# for tasks from the unit's start script while the unit holds none. Run with
# `nix build .#checks.<system>.install` (it needs KVM).
{ self, pkgs }:
let
  inherit (pkgs) lib;
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};

  # A stand-in for the editor: it writes down what it was given and stays.
  editor = pkgs.writeShellScriptBin "openvscode-server" ''
    ${pkgs.coreutils}/bin/env > /var/lib/joseph/editor/seen.new
    ${pkgs.coreutils}/bin/mv /var/lib/joseph/editor/seen.new /var/lib/joseph/editor/seen
    exec ${pkgs.coreutils}/bin/sleep infinity
  '';
in
pkgs.testers.runNixOSTest {
  name = "joseph-install";

  nodes.machine =
    { config, ... }:
    {
      imports = [ self.nixosModules.default ];

      services.joseph = {
        enable = true;
        environment.TASK_VARIABLE = "for-tasks";
        environment.SERVER_VARIABLE = "for-the-server";
        serverOnlyEnvironment = [ "SERVER_VARIABLE" ];
        gitHosts = [ "localhost" ];
        editor.enable = true;
        editor.package = editor;
      };
      systemd.services.joseph.serviceConfig.EnvironmentFile = pkgs.writeText "joseph-env" ''
        FILE_VARIABLE=from-the-file
      '';

      # Fetches as the server does, with its environment and as its user.
      systemd.services.server-fetch = {
        inherit (config.systemd.services.joseph) path;
        environment = removeAttrs config.systemd.services.joseph.environment [ "PATH" ] // {
          RELEASE_TMP = "/tmp/server-fetch";
          RELEASE_COOKIE = "none";
          SECRET_KEY_BASE = lib.strings.replicate 64 "0";
        };
        serviceConfig = {
          Type = "oneshot";
          User = config.services.joseph.user;
          ExecStart = pkgs.writeShellScript "server-fetch" ''
            # As the server's own start script has it.
            export PATH="$PATH:/run/wrappers/bin:/run/current-system/sw/bin"
            exec ${config.services.joseph.package}/bin/joseph-release eval \
              ':ok = Joseph.Workspaces.Git.fetch_or_refused("/var/lib/joseph/clone", "origin")'
          '';
        };
      };

      services.openssh.enable = true;
      # More included files than one digit can number, beside NixOS's own.
      programs.ssh.extraConfig = lib.concatMapStrings (
        n: "Include ${pkgs.writeText "ssh-extra-${toString n}.conf" "# ${toString n}\n"}\n"
      ) (lib.range 1 8);
      users.users.remote.isNormalUser = true;

      environment.systemPackages = [
        pkgs.curl
        pkgs.git
      ];
      virtualisation.memorySize = 2048;
    };

  testScript = ''
    tmux = "${pkgs.tmux}/bin/tmux -L joseph"

    def as_joseph(command):
        return machine.succeed(f"su -l joseph -c '{command}'")

    machine.wait_for_unit("joseph.service")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:4000/health | grep -q ok", timeout=180)

    with subtest("the harnesses and gh are on the PATH for logins"):
        assert "${packages.claude-code.version}" in as_joseph("claude --version")
        assert "${packages.codex.version}" in as_joseph("codex --version")
        as_joseph("gh --version")

    with subtest("the server runs the flake's Claude Code"):
        environment = machine.succeed("systemctl show joseph.service -p Environment")
        assert "JOSEPH_CLAUDE_COMMAND=${packages.claude-code}/bin/claude" in environment, environment

    with subtest("the sandbox for the server's git works for the service's user"):
        jail = "${pkgs.bubblewrap}/bin/bwrap"
        assert f"JOSEPH_GIT_JAIL={jail}" in environment, environment
        as_joseph(f"{jail} --unshare-all --clearenv --dev /dev --ro-bind /nix/store /nix/store -- ${pkgs.git}/bin/git --version")

    with subtest("the server's git fetches over SSH with NixOS's own SSH configuration"):
        machine.wait_for_unit("sshd.service")
        # The file that SSH refused in the sandbox is there, and is root's.
        read = as_joseph("ssh -G -v localhost 2>&1").splitlines()
        proxy = [line.strip().split()[-1] for line in read if "Reading configuration data" in line and "systemd-ssh-proxy.conf" in line]
        assert proxy, read
        assert machine.succeed(f"stat -L -c %U {proxy[0]}").strip() == "root"

        as_joseph('mkdir -m 700 .ssh && ssh-keygen -q -t ed25519 -N "" -f .ssh/id_ed25519')
        machine.succeed(
            "install -d -m 700 -o remote ~remote/.ssh",
            "install -m 600 -o remote ~joseph/.ssh/id_ed25519.pub ~remote/.ssh/authorized_keys",
            "su -l remote -c 'git config --global user.name T && git config --global user.email t@example.invalid'",
            "su -l remote -c 'git init -q -b main work && git -C work commit -q --allow-empty -m first'",
        )

        machine.succeed("(echo -n 'localhost '; cat /etc/ssh/ssh_host_ed25519_key.pub) | install -m 600 -o joseph /dev/stdin ~joseph/.ssh/known_hosts")
        as_joseph("git clone -q remote@localhost:work clone")
        machine.succeed("su -l remote -c 'git -C work commit -q --allow-empty -m second'")
        status, _ = machine.execute("systemctl start server-fetch.service")
        assert status == 0, machine.succeed("journalctl -u server-fetch.service")
        assert as_joseph("git -C clone log -1 --format=%s origin/main").strip() == "second"

        # A host key nobody vouched for is still refused.
        as_joseph("rm .ssh/known_hosts")
        machine.fail("systemctl start server-fetch.service")
        assert "SSH setup did not allow it" in machine.succeed("journalctl -u server-fetch.service")

    with subtest("the editor gets the variables for tasks, and its unit holds none of them"):
        machine.wait_for_unit("joseph-editor.service")
        machine.wait_for_file("/var/lib/joseph/editor/seen")
        seen = machine.succeed("cat /var/lib/joseph/editor/seen").splitlines()
        assert "TASK_VARIABLE=for-tasks" in seen, seen
        assert not [line for line in seen if line.startswith(("SERVER_VARIABLE=", "JOSEPH_", "SECRET_KEY_BASE="))], seen
        # systemd hands a unit's variables to each of its commands, and
        # the unit's first one runs as root.
        names = {pair.split("=")[0] for pair in machine.succeed("systemctl show joseph-editor.service -p Environment --value").split()}
        assert names <= {"PATH", "LOCALE_ARCHIVE", "TZDIR"}, names
        assert machine.succeed("systemctl show joseph-editor.service -p EnvironmentFiles -p PassEnvironment --value").strip() == ""
        # That command wrote this run's ID where the server's user cannot.
        run = machine.succeed("systemctl show joseph-editor.service -p InvocationID --value").strip()
        assert run and machine.succeed("cat /run/joseph-editor-run/id").strip() == run
        assert machine.succeed("stat -c '%U %a' /run/joseph-editor-run /run/joseph-editor-run/id").split() == ["root", "755", "root", "644"]
        machine.fail("su -l joseph -c 'touch /run/joseph-editor-run/id'")

    with subtest("a restart copies the variables for tasks into tmux"):
        as_joseph(f"{tmux} new-session -d -s probe sleep 600")
        as_joseph(f"{tmux} set-environment -g TASK_VARIABLE stale")
        as_joseph(f"{tmux} set-environment -g OLD_HOST_VARIABLE copied-by-a-script-of-the-host")
        machine.succeed("systemctl restart joseph.service")
        # The start script copies the variables before it starts the
        # release, so they are there once the release answers.
        machine.wait_until_succeeds("curl -fsS http://127.0.0.1:4000/health | grep -q ok", timeout=180)
        output = as_joseph(f"{tmux} show-environment -g").splitlines()
        for line in ["TASK_VARIABLE=for-tasks", "FILE_VARIABLE=from-the-file", "CLAUDE_CODE_AUTO_COMPACT_WINDOW=233000"]:
            assert line in output, output
        own = ("JOSEPH_", "RELEASE_", "SECRET_KEY_BASE", "SERVER_VARIABLE", "STATE_DIRECTORY", "INVOCATION_ID", "MAINPID", "SYSTEMD_EXEC_PID")
        assert not [line for line in output if line.startswith(own)], output
        assert not [line for line in output if line.startswith("OLD_HOST_VARIABLE")], output
        # The start script did the copy, before the release, with the
        # release's own reading of the EnvironmentFile; nothing does it after.
        post = machine.succeed("systemctl show joseph.service -p ExecStartPost --value").strip()
        assert post == "", post
  '';
}
