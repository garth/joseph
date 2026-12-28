# Build check for the pinned harness CLIs (nix/harnesses/default.nix): each
# package builds and runs, is the version it says it is, and stays the same
# package when nixpkgs has a newer one. Claude Code 2.1.354 is the first that
# knows Opus 5.6. Run with `nix build .#checks.<system>.harnesses`.
{
  nixpkgs,
  system,
  pkgs,
  harnesses,
}:
let
  inherit (nixpkgs) lib;

  names = [
    "claude-code"
    "codex"
    "github-copilot-cli"
    "opencode"
  ];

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
assert lib.versionAtLeast pkgs.claude-code.version "2.1.354";
assert lib.assertMsg (moved == [ ]) "nixpkgs moves ${toString moved}, which should be pinned";
pkgs.runCommand "joseph-harnesses-check" { } ''
  export HOME=$TMPDIR
  ${lib.concatMapStrings (
    name:
    let
      package = pkgs.${name};
    in
    ''
      echo ${name}
      ${lib.getExe package} --version | tee version.txt
      grep -qF ${lib.escapeShellArg package.version} version.txt
    ''
  ) names}
  touch $out
''
