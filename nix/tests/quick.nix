# Checks for services.joseph.dictation.quick, the locked phone's quick
# lane. The settings reach the server only when the lane is turned on,
# the API key is passed as the path of a file and never as its contents,
# and the module refuses Anthropic's answers without a key file and a
# place that is half given. Run with `nix build .#checks.<system>.quick`.
{ nixpkgs, pkgs }:
let
  system =
    extra:
    nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = pkgs.hello;
            dictation.enable = true;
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
    };

  evaluate = extra: (system extra).config;
  environment = config: config.systemd.services.joseph.environment;
  refused = config: nixpkgs.lib.any (a: !a.assertion) config.assertions;

  off = evaluate { };
  local = evaluate { services.joseph.dictation.quick.enable = true; };
  full = evaluate {
    services.joseph.dictation.quick = {
      enable = true;
      answers = "anthropic";
      keyFile = "/run/secrets/quick-key";
      place = {
        name = "Leeds";
        latitude = 53.8;
        longitude = -1.55;
      };
    };
  };
  noKey = evaluate {
    services.joseph.dictation.quick = {
      enable = true;
      answers = "anthropic";
    };
  };
  halfPlace = evaluate {
    services.joseph.dictation.quick = {
      enable = true;
      place.name = "Leeds";
    };
  };
  without = evaluate {
    services.joseph.dictation.enable = nixpkgs.lib.mkForce false;
    services.joseph.dictation.quick.enable = true;
  };

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "off by default: no settings";
      ok =
        nixpkgs.lib.all (name: !(nixpkgs.lib.hasPrefix "JOSEPH_QUICK" name)) (
          builtins.attrNames (environment off)
        )
        && !(refused off);
    }
    {
      name = "turned on, the answers are local and there is no key and no place";
      ok =
        (environment local).JOSEPH_QUICK == "1"
        && (environment local).JOSEPH_QUICK_ANSWERS == "local"
        && !(environment local ? JOSEPH_QUICK_KEY_FILE)
        && !(environment local ? JOSEPH_QUICK_PLACE)
        && !(environment local ? JOSEPH_QUICK_LATITUDE)
        && !(refused local);
    }
    {
      name = "the key goes as the path of its file, and the place as given";
      ok =
        (environment full).JOSEPH_QUICK_ANSWERS == "anthropic"
        && (environment full).JOSEPH_QUICK_MODEL == "claude-haiku-5-5"
        && (environment full).JOSEPH_QUICK_KEY_FILE == "/run/secrets/quick-key"
        && (environment full).JOSEPH_QUICK_PLACE == "Leeds"
        && nixpkgs.lib.hasPrefix "53.8" (environment full).JOSEPH_QUICK_LATITUDE
        && nixpkgs.lib.hasPrefix "-1.55" (environment full).JOSEPH_QUICK_LONGITUDE
        && !(refused full);
    }
    {
      name = "Anthropic's answers without a key file are refused";
      ok = refused noKey;
    }
    {
      name = "a place with a name and no coordinates is refused";
      ok = refused halfPlace;
    }
    {
      name = "without dictation there are no settings";
      ok = !(environment without ? JOSEPH_QUICK);
    }
  ];
in
pkgs.runCommand "joseph-quick-check" { } ''
  ${
    if failures == [ ] then
      ""
    else
      "echo ${
        nixpkgs.lib.escapeShellArg (nixpkgs.lib.concatMapStringsSep ", " (c: c.name) failures)
      } >&2; exit 1"
  }
  touch $out
''
