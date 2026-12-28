# Build check for the pinned harness CLIs (nix/harnesses/default.nix): each
# package builds and runs, is the version written down here, and stays the
# same package when nixpkgs has a newer one. Run with
# `nix build .#checks.<system>.harnesses`.
{
  nixpkgs,
  system,
  pkgs,
  harnesses,
}:
let
  inherit (nixpkgs) lib;

  # The version each agent should be. They are written out, not read from the
  # packages, so that a pin that moves by accident fails the check. Raise the
  # version here together with the pin.
  expected = {
    # Opus 5.6 needs 2.1.354 or later.
    claude-code = "2.1.357";
    codex = "0.177.0";
    github-copilot-cli = "1.0.114";
    opencode = "2.4.1";
  };

  names = builtins.attrNames expected;

  wrong = lib.filter (name: pkgs.${name}.version != expected.${name}) names;

  # nixpkgs as it may be one day, with a newer version of every agent.
  later = import nixpkgs {
    inherit system;
    inherit (pkgs) config;
    overlays = [
      (_final: prev: {
        claude-code = prev.claude-code.override {
          manifest = lib.importJSON ../harnesses/claude-code-manifest.json // {
            version = "999.0.0";
          };
        };
        codex = prev.codex.overrideAttrs { version = "999.0.0"; };
        github-copilot-cli = prev.github-copilot-cli.overrideAttrs {
          version = "999.0.0";
          __intentionallyOverridingVersion = true;
        };
        opencode = prev.opencode.overrideAttrs { version = "999.0.0"; };
      })
      harnesses
    ];
  };

  moved = lib.filter (name: later.${name}.drvPath != pkgs.${name}.drvPath) names;
in
assert lib.assertMsg (wrong == [ ]) (
  "not the version nix/tests/harnesses.nix expects: "
  + lib.concatMapStringsSep ", " (
    name: "${name} is ${pkgs.${name}.version}, not ${expected.${name}}"
  ) wrong
);
assert lib.assertMsg (moved == [ ]) "nixpkgs moves ${toString moved}, which should be pinned";
pkgs.runCommand "joseph-harnesses-check" { } ''
  export HOME=$TMPDIR

  # Runs a CLI and compares the first version number it prints, whole and
  # with any suffix such as -alpha.1, with the expected one.
  check() {
    local name=$1 expected=$2 output actual
    output=$("$3" --version)
    printf '%s: %s\n' "$name" "$output"
    actual=$(grep -oEm1 '[0-9]+(\.[0-9]+)+([-+][0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?' <<< "$output" | head -n 1) || true
    if [ "$actual" != "$expected" ]; then
      echo "$name runs version '$actual', not $expected" >&2
      exit 1
    fi
  }

  ${lib.concatMapStrings (name: ''
    check ${
      lib.escapeShellArgs [
        name
        expected.${name}
        (lib.getExe pkgs.${name})
      ]
    }
  '') names}
  touch $out
''
