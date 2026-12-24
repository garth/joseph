# Build check for the pinned harness CLIs (nix/harnesses/default.nix):
# each package builds, runs, and is at least the version Joseph needs.
# Claude Code 2.1.354 is the first that knows Opus 5.6. Run with
# `nix build .#checks.<system>.harnesses`.
{ nixpkgs, pkgs }:
let
  inherit (nixpkgs) lib;
  claude = pkgs.claude-code;
  codex = pkgs.codex;
in
assert lib.versionAtLeast claude.version "2.1.354";
pkgs.runCommand "joseph-harnesses-check" { } ''
  export HOME=$TMPDIR
  ${lib.getExe claude} --version | tee claude.txt
  grep -qF ${lib.escapeShellArg claude.version} claude.txt
  ${lib.getExe codex} --version | tee codex.txt
  grep -qF ${lib.escapeShellArg codex.version} codex.txt
  touch $out
''
