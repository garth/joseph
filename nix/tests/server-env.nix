# Evaluation check for what the editor's unit and the server's unit are
# given of services.joseph.environment and serverOnlyEnvironment: the
# editor gets the operator's variables less the server's own, and the
# server is told the names that are its alone. Run with
# `nix build .#checks.<system>.server-env`.
{ nixpkgs, pkgs }:
let
  system =
    (nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = pkgs.hello;
            editor.enable = true;
            editor.package = pkgs.hello;
            environment = {
              DOCKER_HOST = "unix:///made/up.sock";
              JOSEPH_DEFAULT_TIME_ZONE = "Europe/London";
              PHX_MADE_UP = "1";
              RELEASE_MADE_UP = "1";
              SECRET_KEY_BASE = "made-up";
              PORT = "4999";
              SERVICE_API_TOKEN = "made-up";
            };
            serverOnlyEnvironment = [ "SERVICE_API_TOKEN" ];
          };
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "25.05";
        }
      ];
    }).config.systemd.services;

  editor = system.joseph-editor.environment;
  server = system.joseph.environment;

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "the editor gets the operator's other variables";
      ok = (editor.DOCKER_HOST or null) == "unix:///made/up.sock";
    }
    {
      name = "the editor gets none of the server's own";
      ok =
        !nixpkgs.lib.any (name: editor ? ${name}) [
          "JOSEPH_DEFAULT_TIME_ZONE"
          "PHX_MADE_UP"
          "RELEASE_MADE_UP"
          "SECRET_KEY_BASE"
          "PORT"
          "SERVICE_API_TOKEN"
        ];
    }
    {
      name = "the server is told which names are its alone";
      ok = (server.JOSEPH_SERVER_ONLY_ENV or null) == "SERVICE_API_TOKEN";
    }
    {
      name = "the server still gets them";
      ok = (server.SERVICE_API_TOKEN or null) == "made-up";
    }
  ];
in
pkgs.runCommand "joseph-server-env-check" { } (
  if failures == [ ] then
    "touch $out"
  else
    "echo ${nixpkgs.lib.escapeShellArg (nixpkgs.lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
)
