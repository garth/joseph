# Evaluation check for what services.joseph puts around the server: the
# harness packages and gh on the PATH of the service and, with
# installHarnesses, of the system; JOSEPH_CLAUDE_COMMAND; the nginx front,
# with its warnings and assertion. Run with
# `nix build .#checks.<system>.module`.
{ nixpkgs, pkgs }:
let
  inherit (nixpkgs) lib;

  # Stand-ins for the harness packages, so that the check builds nothing
  # unfree and downloads nothing.
  fake =
    name:
    pkgs.writeShellScriptBin name "echo ${name}"
    // {
      meta.mainProgram = name;
    };
  claude = fake "claude";
  codex = fake "codex";

  system =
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
    }).config;

  service = extra: (system extra).systemd.services.joseph;
  environment = extra: (service extra).environment;
  onPath = extra: package: builtins.elem package (service extra).path;
  installed = extra: package: builtins.elem package (system extra).environment.systemPackages;
  warnings = extra: (system extra).warnings;
  failing =
    extra: map (a: a.message) (lib.filter (a: !a.assertion) (system extra).assertions);

  withClaude = {
    services.joseph.claude.package = claude;
  };

  tls = {
    services.joseph = {
      host = "joseph.example";
      url = "https://joseph.example";
      nginx.enable = true;
    };
    services.nginx.virtualHosts."joseph.example" = {
      onlySSL = true;
      sslCertificate = "/run/credentials/nginx.service/joseph.crt";
      sslCertificateKey = "/run/credentials/nginx.service/joseph.key";
    };
  };

  location = extra: (system extra).services.nginx.virtualHosts."joseph.example".locations."/";

  failures = lib.filter (c: !c.ok) [
    {
      name = "no Claude Code package unless set";
      ok = !(environment { } ? JOSEPH_CLAUDE_COMMAND);
    }
    {
      name = "claude.package names the command";
      ok = (environment withClaude).JOSEPH_CLAUDE_COMMAND == "${claude}/bin/claude";
    }
    {
      name = "claude.package is on the service's PATH";
      ok = onPath withClaude claude;
    }
    {
      name = "gh is on the service's PATH by default";
      ok = onPath { } pkgs.gh;
    }
    {
      name = "gh.package null leaves gh out";
      ok = !(onPath { services.joseph.gh.package = null; } pkgs.gh);
    }
    {
      name = "the harnesses are installed for logins";
      ok =
        installed withClaude claude
        && installed { services.joseph.codex.package = codex; } codex
        && installed { } pkgs.gh;
    }
    {
      name = "a harness that is turned off is not installed";
      ok =
        !(installed {
          services.joseph.codex = {
            enable = false;
            package = codex;
          };
        } codex);
    }
    {
      name = "installHarnesses false installs nothing";
      ok =
        !(installed (
          lib.recursiveUpdate withClaude { services.joseph.installHarnesses = false; }
        ) claude);
    }
    {
      name = "the editor's terminal gets the harnesses";
      ok = builtins.elem claude
        (system (lib.recursiveUpdate withClaude { services.joseph.editor.enable = true; }))
        .systemd.services.joseph-editor.path;
    }
    {
      name = "no nginx unless asked";
      ok = !(system { }).services.nginx.enable;
    }
    {
      name = "nginx passes everything on to the server, with websockets";
      ok =
        let
          l = location tls;
        in
        l.proxyPass == "http://127.0.0.1:4000" && l.proxyWebsockets && lib.hasInfix "proxy_read_timeout 1h" l.extraConfig;
    }
    {
      name = "nginx reaches a server on every address over loopback";
      ok =
        (location (lib.recursiveUpdate tls { services.joseph.listenAddress = "0.0.0.0"; })).proxyPass
        == "http://127.0.0.1:4000";
    }
    {
      name = "nginx with a certificate and an https url warns of nothing";
      ok = warnings tls == [ ];
    }
    {
      name = "nginx without a certificate warns";
      ok =
        lib.any (lib.hasInfix "has no certificate") (warnings {
          services.joseph = {
            host = "joseph.example";
            url = "https://joseph.example";
            nginx.enable = true;
          };
        });
    }
    {
      name = "nginx without an https url warns";
      ok = lib.any (lib.hasInfix "is not an\nhttps:// address") (
        warnings (lib.recursiveUpdate tls { services.joseph.url = null; })
      );
    }
    {
      name = "nginx for localhost is refused";
      ok = failing { services.joseph.nginx.enable = true; } != [ ];
    }
    {
      name = "plain HTTP on the network warns";
      ok = lib.any (lib.hasInfix "not a loopback") (warnings { services.joseph.listenAddress = "0.0.0.0"; });
    }
    {
      name = "the defaults warn of nothing";
      ok = warnings { } == [ ];
    }
  ];
in
pkgs.runCommand "joseph-module-check" { } (
  if failures != [ ] then
    "echo ${lib.escapeShellArg (lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
  else
    "touch $out"
)
