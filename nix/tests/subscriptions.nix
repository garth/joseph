# Evaluation check for services.joseph.subscriptions: the topics, the
# rate ceilings and the broker reach the service's environment, the
# password file becomes a credential and never a variable, a password
# file in the Nix store is refused, as are a login in the URL, a password
# file without a user and a topic with a comma or space in it, and nothing
# is set when they are unset.
# Run with `nix build .#checks.<system>.subscriptions`.
{ nixpkgs, pkgs }:
let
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

  evaluate = extra: (system extra).systemd.services.joseph;

  # The messages of the assertions that fail.
  failing =
    extra: map (a: a.message) (nixpkgs.lib.filter (a: !a.assertion) (system extra).assertions);

  withPassword = passwordFile: {
    services.joseph.subscriptions.mqtt = {
      url = "unix:///run/mosquitto/joseph.sock";
      username = "joseph";
      inherit passwordFile;
    };
  };

  set = {
    services.joseph.subscriptions = {
      topics = [
        "home/storage/alerts/ups"
        "home/+/alerts/#"
      ];
      mqtt = {
        url = "mqtt://127.0.0.1:1883";
        username = "joseph";
        passwordFile = "/run/secrets/mqtt-joseph-password";
      };
    };
  };

  unset = evaluate { };
  given = evaluate set;

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "unset sets nothing";
      ok =
        !(unset.environment ? JOSEPH_MQTT_URL)
        && !(unset.environment ? JOSEPH_SUBSCRIPTION_TOPICS)
        && (unset.serviceConfig.LoadCredential or [ ]) == [ ];
    }
    {
      name = "topics are joined with commas";
      ok = given.environment.JOSEPH_SUBSCRIPTION_TOPICS == "home/storage/alerts/ups,home/+/alerts/#";
    }
    {
      name = "the broker is passed on";
      ok =
        given.environment.JOSEPH_MQTT_URL == "mqtt://127.0.0.1:1883"
        && given.environment.JOSEPH_MQTT_USERNAME == "joseph"
        && given.environment.JOSEPH_MQTT_CLIENT_ID == "joseph";
    }
    {
      name = "the rate ceilings are passed on";
      ok =
        given.environment.JOSEPH_SUBSCRIPTION_MAX_RATE == "12"
        && given.environment.JOSEPH_SUBSCRIPTION_TOTAL_RATE == "30";
    }
    {
      name = "a password file in the Nix store is refused";
      ok =
        failing (withPassword "${builtins.storeDir}/abc-mqtt-password") != [ ]
        && failing (withPassword "/run/secrets/mqtt-joseph-password") == [ ];
    }
    {
      name = "a Nix path for the password file is refused";
      ok =
        !(builtins.tryEval (evaluate (withPassword ./subscriptions.nix)).serviceConfig.LoadCredential)
        .success;
    }
    {
      name = "a login in the URL is refused";
      ok =
        failing { services.joseph.subscriptions.mqtt.url = "mqtt://joseph:secret@127.0.0.1:1883"; } != [ ]
        && failing { services.joseph.subscriptions.mqtt.url = "mqtt://127.0.0.1:1883"; } == [ ];
    }
    {
      name = "a password file needs a user";
      ok =
        failing {
          services.joseph.subscriptions.mqtt = {
            url = "unix:///run/mosquitto/joseph.sock";
            passwordFile = "/run/secrets/mqtt-joseph-password";
          };
        } != [ ];
    }
    {
      name = "a topic with a comma or space, or an empty one, is refused";
      ok =
        failing { services.joseph.subscriptions.topics = [ "home/a,home/b" ]; } != [ ]
        && failing { services.joseph.subscriptions.topics = [ "home/a b" ]; } != [ ]
        && failing { services.joseph.subscriptions.topics = [ "" ]; } != [ ]
        && failing { services.joseph.subscriptions.topics = [ "home/+/alerts/#" ]; } == [ ];
    }
    {
      name = "the password file is a credential";
      ok =
        given.serviceConfig.LoadCredential == [ "mqtt-password:/run/secrets/mqtt-joseph-password" ]
        && !(given.environment ? JOSEPH_MQTT_PASSWORD_FILE);
    }
  ];
in
pkgs.runCommand "joseph-subscriptions-check" { } (
  if failures == [ ] then
    "touch $out"
  else
    "echo ${
      nixpkgs.lib.escapeShellArg (nixpkgs.lib.concatMapStringsSep ", " (c: c.name) failures)
    } >&2; exit 1"
)
