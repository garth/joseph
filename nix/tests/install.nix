# A NixOS machine with nothing but this flake's module and the options a
# new install sets: the server starts and answers /health, the pinned
# harness CLIs and gh are on the system PATH for the service's user to log
# in with, and a restart copies the variables meant for tasks into a tmux
# server that is already running, before the release starts, leaving out
# the server's own and taking away what tasks are not to get. Run with
# `nix build .#checks.<system>.install` (it needs KVM).
{ self, pkgs }:
let
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
in
pkgs.testers.runNixOSTest {
  name = "joseph-install";

  nodes.machine = {
    imports = [ self.nixosModules.default ];

    services.joseph = {
      enable = true;
      environment.TASK_VARIABLE = "for-tasks";
      environment.SERVER_VARIABLE = "for-the-server";
      serverOnlyEnvironment = [ "SERVER_VARIABLE" ];
    };
    systemd.services.joseph.serviceConfig.EnvironmentFile = pkgs.writeText "joseph-env" ''
      FILE_VARIABLE=from-the-file
    '';

    environment.systemPackages = [ pkgs.curl ];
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
