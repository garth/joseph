# Evaluation check for services.joseph.claude.autoCompactWindow: the default
# reaches the service's environment, null leaves it out, and a value in
# `environment` wins. Run with `nix build .#checks.<system>.auto-compact-window`.
{ nixpkgs, pkgs }:
let
  evaluate =
    extra:
    (nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = pkgs.hello;
          };
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "25.05";
        }
        extra
      ];
    }).config.systemd.services.joseph.environment;

  window = extra: (evaluate extra).CLAUDE_CODE_AUTO_COMPACT_WINDOW or null;

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "default is 233000";
      ok = window { } == "233000";
    }
    {
      name = "null sets nothing";
      ok = window { services.joseph.claude.autoCompactWindow = null; } == null;
    }
    {
      name = "the option's value is passed on";
      ok = window { services.joseph.claude.autoCompactWindow = 300000; } == "300000";
    }
    {
      name = "environment wins";
      ok =
        window { services.joseph.environment.CLAUDE_CODE_AUTO_COMPACT_WINDOW = "150000"; } == "150000";
    }
  ];
in
pkgs.runCommand "joseph-auto-compact-window-check" { } (
  if failures == [ ] then
    "touch $out"
  else
    "echo ${nixpkgs.lib.escapeShellArg (nixpkgs.lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
)
