# A NixOS machine with nothing but this flake's module and the options a
# new install sets: the server starts and answers /health, the pinned
# harness CLIs and gh are on the system PATH for the service's user to log
# in with. Run with
# `nix build .#checks.<system>.install` (it needs KVM).
{ self, pkgs }:
let
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
in
pkgs.testers.runNixOSTest {
  name = "joseph-install";

  nodes.machine = {
    imports = [ self.nixosModules.default ];

    services.joseph.enable = true;

    environment.systemPackages = [ pkgs.curl ];
    virtualisation.memorySize = 2048;
  };

  testScript = ''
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
  '';
}
