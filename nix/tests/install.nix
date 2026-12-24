# A NixOS machine with nothing but this flake's module and the options a
# new install sets: the server starts and answers /health, the pinned
# harness CLIs and gh are on the system PATH for the service's user to log
# in with, and a restart copies the variables meant for tasks into a tmux
# server that is already running, leaving out the server's own. Run with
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

    with subtest("a restart copies the variables for tasks into tmux"):
        as_joseph(f"{tmux} new-session -d -s probe sleep 600")
        as_joseph(f"{tmux} set-environment -g TASK_VARIABLE stale")
        machine.succeed("systemctl restart joseph.service")
        machine.wait_for_unit("joseph.service")
        output = as_joseph(f"{tmux} show-environment -g").splitlines()
        for line in ["TASK_VARIABLE=for-tasks", "FILE_VARIABLE=from-the-file", "CLAUDE_CODE_AUTO_COMPACT_WINDOW=233000"]:
            assert line in output, output
        own = ("JOSEPH_", "RELEASE_", "SECRET_KEY_BASE", "SERVER_VARIABLE", "STATE_DIRECTORY", "INVOCATION_ID", "MAINPID", "SYSTEMD_EXEC_PID")
        assert not [line for line in output if line.startswith(own)], output
  '';
}
