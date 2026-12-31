# Evaluation check for what services.joseph puts around the server: the
# harness packages, bash and gh on the PATH of the service and, with
# installHarnesses, of the system; JOSEPH_CLAUDE_COMMAND; the nginx front,
# with its warnings and assertion, whose configuration `nginx -t` reads;
# and the unit's OOMPolicy.
# Run with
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
  hostCodex = pkgs.writeShellScriptBin "codex" "echo from the host";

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

  # The part of the system PATH where the host's Codex meets the module's,
  # joined as NixOS joins it. Of two packages with one priority the first
  # wins, so the host's goes last here.
  bothCodexes = pkgs.buildEnv {
    name = "joseph-both-codexes";
    ignoreCollisions = true;
    paths =
      lib.filter (p: p == codex || p == hostCodex)
        (system {
          services.joseph.codex.package = codex;
          environment.systemPackages = lib.mkAfter [ hostCodex ];
        }).environment.systemPackages;
  };

  service = extra: (system extra).systemd.services.joseph;
  environment = extra: (service extra).environment;
  onPath = extra: package: builtins.elem package (service extra).path;
  installed = extra: package: builtins.elem package (system extra).environment.systemPackages;
  warnings = extra: (system extra).warnings;
  failing = extra: map (a: a.message) (lib.filter (a: !a.assertion) (system extra).assertions);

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

  vhost = extra: (system extra).services.nginx.virtualHosts."joseph.example";
  location = extra: (vhost extra).locations."/";
  loginLinks = extra: (vhost extra).locations."/login/link/";

  # Whether the module warns that nginx has no HTTPS, with these options on
  # its virtual host.
  warnsOfHttp =
    options:
    lib.any (lib.hasInfix "does not listen for HTTPS") (warnings {
      services.joseph = {
        host = "joseph.example";
        url = "https://joseph.example";
        nginx.enable = true;
      };
      services.nginx.virtualHosts."joseph.example" = options;
    });

  # What docs/setup.md told a host to write before nginx.enable.
  documentedLocation = {
    services.nginx = {
      enable = true;
      recommendedProxySettings = true;
      recommendedTlsSettings = true;
      virtualHosts."joseph.example".locations."/" = {
        proxyPass = "http://127.0.0.1:4000";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };
    };
  };

  certificate = pkgs.runCommand "joseph-test-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=joseph.example \
      -keyout $out/key -out $out/crt
  '';

  # The whole of nginx's configuration for a system, with a certificate and
  # ports that a build can use.
  nginxConf =
    extra:
    (system {
      imports = [
        tls
        extra
      ];
      services.nginx = {
        enableReload = true;
        defaultSSLListenPort = 8443;
        virtualHosts."joseph.example" = {
          sslCertificate = lib.mkForce "${certificate}/crt";
          sslCertificateKey = lib.mkForce "${certificate}/key";
        };
      };
    }).environment.etc."nginx/nginx.conf".source;

  # A host's own API location beside the app's, which is to keep nginx's
  # own timeouts.
  apiLocation = {
    services.nginx.virtualHosts."joseph.example".locations."/api/".proxyPass = "http://127.0.0.1:9000";
  };

  # A host that set the timeouts on the virtual host, as one that followed
  # an earlier version of this module might.
  hostTimeouts = {
    services.nginx.virtualHosts."joseph.example".extraConfig = ''
      proxy_read_timeout 1h;
      proxy_send_timeout 1h;
    '';
  };

  nginxConfs = {
    "nginx.enable alone" = nginxConf { };
    "nginx.enable with the editor" = nginxConf { services.joseph.editor.enable = true; };
    "nginx.enable with the server on ::" = nginxConf { services.joseph.listenAddress = "::"; };
    "nginx.enable with the location the guide used to give" = nginxConf documentedLocation;
    "nginx.enable with the timeouts on the virtual host" = nginxConf hostTimeouts;
    "nginx.enable with a location of the host's own beside it" = nginxConf apiLocation;
    "nginx.enable with a path in the server's address" = nginxConf {
      services.joseph.editor.enable = true;
      services.nginx.virtualHosts."joseph.example".locations."/".proxyPass = "http://127.0.0.1:4000/";
    };
    "nginx.enable with an answer of the host's own" = nginxConf {
      services.joseph.editor.enable = true;
      services.nginx.virtualHosts."joseph.example".locations."/".return = "503";
    };
  };

  failures = lib.filter (c: !c.ok) [
    {
      name = "no Claude Code package unless set";
      ok = !(environment { } ? JOSEPH_CLAUDE_COMMAND);
    }
    {
      name = "the server's git has its sandbox";
      ok = (environment { }).JOSEPH_GIT_JAIL == "${pkgs.bubblewrap}/bin/bwrap";
    }
    {
      name = "environment can turn the sandbox off";
      ok = (environment { services.joseph.environment.JOSEPH_GIT_JAIL = ""; }).JOSEPH_GIT_JAIL == "";
    }
    {
      name = "no task sandbox unless turned on";
      ok =
        !(environment { } ? JOSEPH_TASK_SANDBOX)
        && !(environment { } ? JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE)
        && !(environment { } ? JOSEPH_SANDBOX_COPILOT_TOKEN_FILE)
        && !(environment { } ? JOSEPH_SANDBOX_OPENCODE_AUTH_FILE)
        && !(environment { } ? JOSEPH_SANDBOX_MEMORY_MAX)
        && !(environment { } ? JOSEPH_SANDBOX_SCOPE)
        && !(environment { } ? JOSEPH_CODEX_LOGIN_DIR)
        && (system { }).users.users.joseph.linger != true
        && !((system { }).systemd.user.slices ? joseph-tasks);
    }
    {
      # Turning the sandbox off leaves the homes of earlier tasks, which
      # the server can remove only where it is told they are.
      name = "the homes' folder is named with the sandbox off too";
      ok =
        (environment { }).JOSEPH_SANDBOXES_DIR or null == "/var/lib/joseph/sandboxes"
        &&
          (environment { services.joseph.paths.sandboxes = "/srv/homes"; }).JOSEPH_SANDBOXES_DIR or null
          == "/srv/homes";
    }
    {
      name = "sandbox.enable names bubblewrap and the homes' folder";
      ok =
        let
          env = environment { services.joseph.sandbox.enable = true; };
        in
        env.JOSEPH_TASK_SANDBOX == "${pkgs.bubblewrap}/bin/bwrap"
        && env.JOSEPH_SANDBOXES_DIR == "/var/lib/joseph/sandboxes"
        && !(env ? JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE)
        && !(env ? JOSEPH_SANDBOX_COPILOT_TOKEN_FILE)
        && !(env ? JOSEPH_SANDBOX_OPENCODE_AUTH_FILE)
        && !(env ? JOSEPH_CLAUDE_LOGIN_DIR)
        && !(env ? JOSEPH_CODEX_LOGIN_DIR);
    }
    {
      name = "a sandbox has a memory limit, held by the user's systemd manager";
      ok =
        let
          on = system { services.joseph.sandbox.enable = true; };
          env = on.systemd.services.joseph.environment;
        in
        env.JOSEPH_SANDBOX_MEMORY_MAX == "25%"
        && env.JOSEPH_SANDBOX_SCOPE == "${on.systemd.package}/bin/systemd-run"
        && on.users.users.joseph.linger
        # All the tasks together have a limit too, on the slice they share.
        && on.systemd.user.slices.joseph-tasks.sliceConfig.MemoryMax == "60%";
    }
    {
      name = "the limit on all the sandboxed tasks can be set, and turned off";
      ok =
        let
          slices =
            total:
            (system {
              services.joseph.sandbox = {
                enable = true;
                memoryTotal = total;
              };
            }).systemd.user.slices;
        in
        (slices "24G").joseph-tasks.sliceConfig.MemoryMax == "24G" && !((slices null) ? joseph-tasks);
    }
    {
      name = "the memory limit can be set, and turned off";
      ok =
        let
          sized = environment {
            services.joseph.sandbox = {
              enable = true;
              memoryMax = "8G";
            };
          };
          off = system {
            services.joseph.sandbox = {
              enable = true;
              memoryMax = null;
            };
          };
        in
        sized.JOSEPH_SANDBOX_MEMORY_MAX == "8G"
        && !(off.systemd.services.joseph.environment ? JOSEPH_SANDBOX_MEMORY_MAX)
        && !(off.systemd.services.joseph.environment ? JOSEPH_SANDBOX_SCOPE)
        && off.users.users.joseph.linger != true
        && !(off.systemd.user.slices ? joseph-tasks);
    }
    {
      name = "the sandbox's settings reach the server";
      ok =
        let
          env = environment {
            services.joseph.sandbox = {
              enable = true;
              claudeTokenFile = "/run/keys/claude-token";
              copilotTokenFile = "/run/keys/copilot-token";
              opencodeAuthFile = "/run/keys/opencode-auth";
            };
            services.joseph.claude.loginDir = "/var/lib/joseph/claude-login";
            services.joseph.codex.loginDir = "/var/lib/joseph/codex-login";
          };
        in
        env.JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE == "/run/keys/claude-token"
        && env.JOSEPH_SANDBOX_COPILOT_TOKEN_FILE == "/run/keys/copilot-token"
        && env.JOSEPH_SANDBOX_OPENCODE_AUTH_FILE == "/run/keys/opencode-auth"
        && env.JOSEPH_CLAUDE_LOGIN_DIR == "/var/lib/joseph/claude-login"
        && env.JOSEPH_CODEX_LOGIN_DIR == "/var/lib/joseph/codex-login";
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
      name = "claude.guardRefusals loads Claude Code's guard, and nothing is written without it";
      ok =
        let
          file = extra: (system extra).environment.etc."claude-code/managed-settings.d/50-joseph.json" or null;
        in
        file { } == null
        &&
          builtins.fromJSON (file { services.joseph.claude.guardRefusals = true; }).text == {
            prependPlugins = [ "sec-default@builtin" ];
          };
    }
    {
      name = "bash is on the service's PATH";
      ok = onPath { } pkgs.bashInteractive;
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
        !(installed (lib.recursiveUpdate withClaude { services.joseph.installHarnesses = false; }) claude);
    }
    {
      # Its first command runs as root, and systemd hands a unit's
      # variables to each of its commands.
      name = "variables a host gives the editor's unit itself are warned of";
      ok =
        warnings { services.joseph.editor.enable = true; } == [ ]
        && warnings {
          services.joseph.editor.enable = true;
          services.joseph.environment.FOR_THE_TERMINAL = "made-up";
        } == [ ]
        && lib.any (lib.hasInfix "joseph-editor is given variables") (warnings {
          services.joseph.editor.enable = true;
          systemd.services.joseph-editor.environment.FOR_THE_UNIT = "made-up";
        })
        && lib.any (lib.hasInfix "an EnvironmentFile") (warnings {
          services.joseph.editor.enable = true;
          systemd.services.joseph-editor.serviceConfig.EnvironmentFile = "/made/up";
        });
    }
    {
      # A unit's variables can be written in its serviceConfig too, where
      # they are not among `environment`.
      name = "variables in the editor unit's serviceConfig are warned of";
      ok =
        lib.any (lib.hasInfix "Environment in its serviceConfig") (warnings {
          services.joseph.editor.enable = true;
          systemd.services.joseph-editor.serviceConfig.Environment = "FOR_THE_UNIT=made-up";
        })
        && lib.any (lib.hasInfix "Environment in its serviceConfig") (warnings {
          services.joseph.editor.enable = true;
          systemd.services.joseph-editor.serviceConfig.Environment = [
            ""
            "FOR_THE_UNIT=made-up"
          ];
        })
        && warnings {
          services.joseph.editor.enable = true;
          systemd.services.joseph-editor.serviceConfig.Environment = "";
        } == [ ];
    }
    {
      # What systemd gives every unit reaches the editor's first command,
      # and a variable the loader reads is read before that command can
      # clear it. Other variables for every unit are cleared, and the
      # editor being off leaves nothing to warn of.
      name = "a loader variable for every unit is warned of with the editor on";
      ok =
        let
          loader = {
            systemd.globalEnvironment.LD_MADE_UP = "made-up";
          };
          warned = lib.any (lib.hasInfix "systemd.globalEnvironment sets LD_MADE_UP");
        in
        warned (warnings (loader // { services.joseph.editor.enable = true; }))
        && !warned (warnings loader)
        && warnings {
          services.joseph.editor.enable = true;
          systemd.globalEnvironment.FOR_EVERY_UNIT = "made-up";
        } == [ ];
    }
    {
      # systemd fills a specifier in for the server's unit. The editor is
      # given its variables by its script, which cannot.
      name = "a specifier in a variable the editor is given is warned of, and %% is a percent sign";
      ok =
        let
          warned = lib.any (lib.hasInfix "sets MADE_UP_SOCKET\nwith a systemd specifier");
          value = MADE_UP_SOCKET: {
            services.joseph.editor.enable = true;
            services.joseph.environment = { inherit MADE_UP_SOCKET; };
          };
          script = (system (value "100%% of /made/up")).systemd.services.joseph-editor.script;
        in
        warned (warnings (value "unix://%t/made-up.sock"))
        && warned (warnings (value "%%%h/made-up"))
        && warnings (value "100%% of /made/up") == [ ]
        && !warned (
          warnings {
            services.joseph.environment.MADE_UP_SOCKET = "unix://%t/made-up.sock";
          }
        )
        && lib.hasInfix "MADE_UP_SOCKET=100% of /made/up" script
        && !lib.hasInfix "100%%" script;
    }
    {
      name = "the editor's terminal gets the harnesses";
      ok =
        builtins.elem claude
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
        l.proxyPass == "http://127.0.0.1:4000"
        && l.proxyWebsockets
        && lib.hasInfix "proxy_read_timeout 1h" l.extraConfig;
    }
    {
      # The address holds the login token. A host's changes to the app's
      # location hold for the login links too.
      name = "nginx logs no login link, and passes it on as it does the rest";
      ok =
        let
          l = loginLinks tls;
          changed = loginLinks (
            lib.recursiveUpdate tls {
              services.nginx.virtualHosts."joseph.example".locations."/" = {
                proxyPass = "http://127.0.0.1:4001";
                basicAuthFile = "/run/credentials/nginx.service/users";
                extraConfig = ''
                  allow 10.0.0.0/8; deny all;
                  error_log /var/log/nginx/app.log warn;
                  proxy_read_timeout 2h; error_log syslog:server=unix:/dev/log;
                '';
              };
            }
          );
        in
        l.proxyPass == "http://127.0.0.1:4000"
        && l.proxyWebsockets
        && lib.hasInfix "access_log off;" l.extraConfig
        && lib.hasInfix "error_log /dev/null;" l.extraConfig
        && changed.proxyPass == "http://127.0.0.1:4001"
        && changed.basicAuthFile == "/run/credentials/nginx.service/users"
        && lib.hasInfix "deny all;" changed.extraConfig
        && lib.hasInfix "proxy_read_timeout 2h;" changed.extraConfig
        && lib.hasInfix "error_log /dev/null;" changed.extraConfig
        && !lib.hasInfix "app.log" changed.extraConfig
        && !lib.hasInfix "syslog" changed.extraConfig
        && lib.hasInfix "access_log off;" changed.extraConfig;
    }
    {
      # The editor's addresses hold folder paths and its connections' tokens.
      name = "nginx logs no address of the editor, and has no location for one that is off";
      ok =
        let
          on = (vhost (lib.recursiveUpdate tls { services.joseph.editor.enable = true; })).locations;
        in
        on."/vscode/" == on."/login/link/"
        && on."/vscode/".proxyWebsockets
        && lib.hasInfix "proxy_read_timeout 1h" on."/vscode/".extraConfig
        && !((vhost tls).locations ? "/vscode/");
    }
    {
      # With a path in the server's address, were it only a `/` at the
      # end, nginx puts that path in place of the location's.
      name = "nginx passes the editor and the login links on under their own paths";
      ok =
        let
          at =
            proxyPass:
            let
              locations =
                (vhost (
                  lib.recursiveUpdate tls {
                    services.joseph.editor.enable = true;
                    services.nginx.virtualHosts."joseph.example".locations."/" = { inherit proxyPass; };
                  }
                )).locations;
            in
            [
              locations."/vscode/".proxyPass
              locations."/login/link/".proxyPass
            ];
          same = proxyPass: at proxyPass == [
            proxyPass
            proxyPass
          ];
        in
        same "http://127.0.0.1:4001"
        && same "http://[::1]:4001"
        && same "http://unix:/run/made-up/server.sock"
        && same "http://$made_up_upstream/"
        && at "http://127.0.0.1:4001/" == [
          "http://127.0.0.1:4001/vscode/"
          "http://127.0.0.1:4001/login/link/"
        ]
        && at "http://made-up-upstream/app/" == [
          "http://made-up-upstream/app/vscode/"
          "http://made-up-upstream/app/login/link/"
        ]
        && at "http://unix:/run/made-up/server.sock:/" == [
          "http://unix:/run/made-up/server.sock:/vscode/"
          "http://unix:/run/made-up/server.sock:/login/link/"
        ];
    }
    {
      # A host that answers for the app itself, as during maintenance,
      # answers for the editor and the login links too.
      name = "nginx's answer of its own for the app is its answer for the editor";
      ok =
        let
          locations =
            (vhost (
              lib.recursiveUpdate tls {
                services.joseph.editor.enable = true;
                services.nginx.virtualHosts."joseph.example".locations."/".return = "503";
              }
            )).locations;
        in
        locations."/vscode/".return == "503"
        && locations."/login/link/".return == "503"
        && (loginLinks tls).return == null;
    }
    {
      # A host's own extraConfig for one of these locations takes the
      # place of the module's, the two log settings included.
      name = "a host's own settings for the editor's location that log its addresses warn";
      ok =
        let
          own =
            path: extraConfig:
            warnings (
              lib.recursiveUpdate tls {
                services.joseph.editor.enable = true;
                services.nginx.virtualHosts."joseph.example".locations.${path} = { inherit extraConfig; };
              }
            );
          warned = path: lib.any (lib.hasInfix "extraConfig for\n${path} on");
        in
        warned "/vscode/" (own "/vscode/" "proxy_read_timeout 90m;")
        && warned "/vscode/" (own "/vscode/" "proxy_read_timeout 90m; access_log off;")
        && warned "/login/link/" (own "/login/link/" "proxy_read_timeout 90m;")
        && own "/vscode/" "proxy_read_timeout 90m; access_log off; error_log /dev/null;" == [ ]
        && own "/" "proxy_read_timeout 90m;" == [ ];
    }
    {
      # Only the setting goes, and nothing is taken for it that is not one.
      name = "nginx's login link location loses no setting but error_log";
      ok =
        let
          links =
            extraConfig:
            (loginLinks (
              lib.recursiveUpdate tls {
                services.nginx.virtualHosts."joseph.example".locations."/" = { inherit extraConfig; };
              }
            )).extraConfig;
          keeps = kept: extraConfig: lib.all (setting: lib.hasInfix setting (links extraConfig)) kept;
          drops = gone: extraConfig: !lib.hasInfix gone (links extraConfig);
        in
        keeps [ "deny all;" "allow 192.0.2.4;" ] "# no error_log here\ndeny all;\nallow 192.0.2.4;\n"
        && keeps [ "deny all;" ] "allow 192.0.2.4; # was: allow all; error_log /x\ndeny all;\n"
        && keeps [ "auth_basic \"x\";" ] "# error_log /var/log/x\nauth_basic \"x\";\n"
        && keeps [ "\"a; error_log b;\"" "deny all;" ] "add_header X-A \"a; error_log b;\";\ndeny all;\n"
        && keeps [ "/a#b;" "\${uri};" "deny all;" ] "set $a /a#b; set $b \${uri};\nerror_log /x;\ndeny all;\n"
        && keeps [ "deny all;" ] "deny all;error_log /gone;"
        && drops "/gone" "deny all;error_log /gone;"
        && keeps [ "deny all;" ] "error_log \"/gone;away\" warn;\ndeny all;\n"
        && drops "away" "error_log \"/gone;away\" warn;\ndeny all;\n"
        && drops "/gone" "error_log\n  /gone\n  warn;\ndeny all;\n";
    }
    {
      # A host's other locations on the virtual host keep their own.
      name = "nginx's timeouts are the app's location's, not the virtual host's";
      ok =
        # The build below checks the host's location in nginx.conf itself.
        !lib.hasInfix "proxy_read_timeout" (vhost tls).extraConfig;
    }
    {
      name = "a location of the host's own without a read timeout warns";
      ok = lib.any (lib.hasInfix "sets no proxy_read_timeout") (
        warnings (
          lib.recursiveUpdate tls {
            services.nginx.virtualHosts."joseph.example".locations."/".extraConfig = "client_max_body_size 50m;";
          }
        )
      );
    }
    {
      name = "the location the guide used to give and a host's own timeouts warn of nothing";
      ok =
        warnings (lib.recursiveUpdate tls documentedLocation) == [ ]
        && warnings (lib.recursiveUpdate tls hostTimeouts) == [ ]
        && warnings (
          lib.recursiveUpdate tls {
            services.nginx = {
              proxyTimeout = "1h";
              virtualHosts."joseph.example".locations."/".extraConfig = "client_max_body_size 50m;";
            };
          }
        ) == [ ];
    }
    {
      name = "nginx reaches a server on every address over loopback";
      ok =
        (location (lib.recursiveUpdate tls { services.joseph.listenAddress = "0.0.0.0"; })).proxyPass
        == "http://127.0.0.1:4000";
    }
    {
      name = "nginx reaches a server on every IPv6 address over IPv6";
      ok =
        (location (lib.recursiveUpdate tls { services.joseph.listenAddress = "::"; })).proxyPass
        == "http://[::1]:4000";
    }
    {
      name = "nginx with a certificate and an https url warns of nothing";
      ok = warnings tls == [ ];
    }
    {
      name = "nginx with nothing for HTTPS warns";
      ok = warnsOfHttp { };
    }
    {
      name = "nginx with an ACME certificate it does not use warns";
      ok = warnsOfHttp { enableACME = true; } && warnsOfHttp { useACMEHost = "example"; };
    }
    {
      name = "nginx with listeners for plain HTTP alone warns";
      ok = warnsOfHttp {
        onlySSL = true;
        sslCertificate = "/crt";
        sslCertificateKey = "/key";
        listen = [
          {
            addr = "0.0.0.0";
            port = 80;
          }
        ];
      };
    }
    {
      # services.nginx.defaultListen applies to every virtual host without
      # listen entries of its own, and NixOS adds no HTTPS for a line of it
      # that says ssl = false.
      name = "nginx whose default listeners are all plain HTTP warns";
      ok = lib.any (lib.hasInfix "does not listen for HTTPS") (warnings {
        services.joseph = {
          host = "joseph.example";
          url = "https://joseph.example";
          nginx.enable = true;
        };
        services.nginx.defaultListen = [
          {
            addr = "127.0.0.1";
            port = 8080;
            ssl = false;
          }
        ];
        services.nginx.virtualHosts."joseph.example" = {
          addSSL = true;
          sslCertificate = "/crt";
          sslCertificateKey = "/key";
        };
      });
    }
    {
      name = "nginx whose default listeners leave HTTPS to it does not warn";
      ok = !lib.any (lib.hasInfix "does not listen for HTTPS") (warnings {
        services.joseph = {
          host = "joseph.example";
          url = "https://joseph.example";
          nginx.enable = true;
        };
        services.nginx.defaultListen = [
          { addr = "127.0.0.1"; }
          {
            addr = "127.0.0.1";
            port = 8080;
            ssl = false;
          }
        ];
        services.nginx.virtualHosts."joseph.example" = {
          addSSL = true;
          sslCertificate = "/crt";
          sslCertificateKey = "/key";
        };
      });
    }
    {
      name = "nginx with an ACME certificate and forceSSL or addSSL does not warn";
      ok =
        !(warnsOfHttp {
          enableACME = true;
          forceSSL = true;
        })
        && !(warnsOfHttp {
          enableACME = true;
          addSSL = true;
        });
    }
    {
      name = "nginx without an https url warns";
      ok = lib.any (lib.hasInfix "is not an\nhttps:// address") (
        warnings (lib.recursiveUpdate tls { services.joseph.url = null; })
      );
    }
    {
      # As /etc/nixos had it before the module copied the variables itself.
      name = "a host's own script that copies the environment into tmux is refused";
      ok =
        failing {
          systemd.services.joseph.serviceConfig.ExecStartPost = [
            (pkgs.writeShellScript "joseph-tmux-environment" "tmux -L joseph set-environment -g A b")
          ];
        } != [ ]
        && failing {
          systemd.services.joseph.serviceConfig.ExecStartPost = "${pkgs.tmux}/bin/tmux -L joseph set-environment -g A b";
        } != [ ];
    }
    {
      name = "another ExecStartPost is left alone";
      ok = failing { systemd.services.joseph.serviceConfig.ExecStartPost = [ "${pkgs.coreutils}/bin/true" ]; } == [ ];
    }
    {
      # systemd's default, `stop`, takes the server down when the kernel
      # kills a process of any agent.
      name = "an agent's process that runs out of memory leaves the server up";
      ok = (service { }).serviceConfig.OOMPolicy or "stop" == "continue";
    }
    {
      name = "the module's own unit passes its assertions";
      ok = failing { } == [ ];
    }
    {
      name = "nginx for localhost is refused";
      ok = failing { services.joseph.nginx.enable = true; } != [ ];
    }
    {
      name = "plain HTTP on the network warns";
      ok = lib.any (lib.hasInfix "not a loopback") (warnings {
        services.joseph.listenAddress = "0.0.0.0";
      });
    }
    {
      name = "the defaults warn of nothing";
      ok = warnings { } == [ ];
    }
  ];
in
pkgs.runCommand "joseph-module-check" { nativeBuildInputs = [ pkgs.nginx ]; } (
  if failures != [ ] then
    "echo ${lib.escapeShellArg (lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
  else
    ''
      # nginx reads each configuration as it would at its start, with its
      # own files in the build's folder.
      accepts() {
        sed -e "s|/run/nginx/|$TMPDIR/|" \
          -e "s|^\s*http {|&\nclient_body_temp_path $TMPDIR/a; proxy_temp_path $TMPDIR/b; fastcgi_temp_path $TMPDIR/c; uwsgi_temp_path $TMPDIR/d; scgi_temp_path $TMPDIR/e; access_log off;|" \
          "$2" > nginx.conf
        nginx -t -e stderr -p "$TMPDIR" -c "$TMPDIR/nginx.conf" 2> result || {
          cat result >&2
          echo "nginx does not accept $1" >&2
          exit 1
        }
      }
      ${lib.concatStrings (
        lib.mapAttrsToList (name: conf: "accepts ${lib.escapeShellArg name} ${conf}\n") nginxConfs
      )}

      # The host's own location keeps nginx's timeouts: the server block,
      # less the app's location, sets none, and the app's location sets an
      # hour.
      conf=${nginxConf apiLocation}
      sed -n '/^\s*server {/,$p' "$conf" > server
      grep -q 'location /api/ {' server || { echo "nginx.conf has no location of the host's own" >&2; exit 1; }
      if sed -e '/^\s*location \/ {/,/}/d' -e '/^\s*location \/login\/link\/ {/,/}/d' server | grep -q _timeout; then
        echo "a location of the host's own is given the app's timeouts" >&2
        exit 1
      fi
      sed -n '/^\s*location \/ {/,/}/p' server | grep -q 'proxy_read_timeout 1h' || { echo "the app's location has no hour-long timeout" >&2; exit 1; }
      sed -n '/^\s*location \/login\/link\/ {/,/}/p' server > links
      for line in 'proxy_pass http://127.0.0.1:4000;' 'access_log off;' 'error_log /dev/null;'; do
        grep -qF "$line" links || { echo "the login links' location has no $line" >&2; exit 1; }
      done

      # The folder of the sandboxes' homes is made at the start only with
      # the sandbox on.
      if grep -qF /var/lib/joseph/sandboxes ${(service { }).serviceConfig.ExecStart}; then
        echo "the start makes the sandboxes' folder with the sandbox off" >&2
        exit 1
      fi
      grep -q "mkdir -p -m 0700 .*/var/lib/joseph/sandboxes" ${
        (service { services.joseph.sandbox.enable = true; }).serviceConfig.ExecStart
      } || {
        echo "the start does not make the sandboxes' folder with the sandbox on" >&2
        exit 1
      }

      [ "$(${bothCodexes}/bin/codex)" = "from the host" ] || {
        echo "the module's Codex takes the place of the host's" >&2
        exit 1
      }
      touch $out
    ''
)
