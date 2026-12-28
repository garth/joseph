# The coding agents (the harness CLIs) at the versions Joseph is tested with,
# as an overlay. Each has a pin of its own, so an update of the flake's
# nixpkgs changes none of them, whether nixpkgs' version is older or newer,
# and each is raised alone. docs/setup.md ("Raising an agent's version") says
# how to check a new version. nix/tests/harnesses.nix has the version each
# should be, so raise it there too. After a change here, or to the flake's
# nixpkgs, run `nix build .#checks.x86_64-linux.harnesses`.
#
# - claude-code: nixpkgs' package with the release manifest swapped, which
#   holds the version and the checksum of each platform's binary. Opus 5.6
#   (the `opus` alias) needs 2.1.354 or later. To raise it, find the newest
#   version with
#     curl -fsSL https://downloads.claude.ai/claude-code-releases/latest
#   and replace the manifest with
#     curl -fsSL https://downloads.claude.ai/claude-code-releases/<version>/manifest.zst.json \
#       -o nix/harnesses/claude-code-manifest.json
#
# - codex: OpenAI's own release package, as released (codex-package.json,
#   bin/, codex-path/rg, codex-resources/bwrap and voice). Every binary in
#   it is statically linked except the voice helper, which Joseph does not
#   use. To raise it, change `codexVersion` and set each hash to what this
#   prints:
#     nix store prefetch-file --json \
#       https://github.com/openai/codex/releases/download/rust-v<version>/codex-package-<target>.tar.gz
#
# - github-copilot-cli: nixpkgs' package with GitHub's release archive
#   swapped. It runs on Node.js 24, which this version was packaged with,
#   whichever Node.js is nixpkgs' default. To raise it, change
#   `copilotVersion` and set each hash to what this prints, with x64 and
#   arm64 as <arch>:
#     nix store prefetch-file --json \
#       https://github.com/github/copilot-cli/releases/download/v<version>/github-copilot-<version>-linux-<arch>.tgz
#
# - opencode: nixpkgs' package from a nixpkgs of its own, the flake's input
#   `nixpkgs-opencode`. It is built from source, and nixpkgs changes how from
#   one version to the next, so a swapped version would not build; taken
#   whole, it comes from the binary cache. To raise it, put a newer commit of
#   nixos-unstable in that input's address in flake.nix and run
#   `nix flake lock`. These give the channel's newest commit, and the
#   version at a commit:
#     git ls-remote https://github.com/NixOS/nixpkgs refs/heads/nixos-unstable
#     nix eval --raw github:NixOS/nixpkgs/<commit>#opencode.version
{ nixpkgs-opencode }:
final: prev:
let
  inherit (prev) lib;
  inherit (prev.stdenv.hostPlatform) system;

  claudeManifest = lib.importJSON ./claude-code-manifest.json;

  codexVersion = "0.177.0";
  codexTargets = {
    x86_64-linux = {
      target = "x86_64-unknown-linux-musl";
      hash = "sha256-e/jiT840rEYbS0/rmQMIMe0IPuOcOjJvqt9Xt17vrhQ=";
    };
    aarch64-linux = {
      target = "aarch64-unknown-linux-musl";
      hash = "sha256-RwFXgABD1h7bf0EaAGFDrAlQyLw8riIE5yffjltl3u0=";
    };
  };
  codexTarget = codexTargets.${system} or null;

  copilotVersion = "1.0.114";
  copilotSources = {
    x86_64-linux = {
      arch = "x64";
      hash = "sha256-6Wh1FfbbI8BeVAP74ff1KD36WPdyQLthrJNb7TnzFyc=";
    };
    aarch64-linux = {
      arch = "arm64";
      hash = "sha256-bsIYbHvNPaNHWIxm6+ypIblWi4BLssnISWRHCewzU2w=";
    };
  };
  copilotSource = copilotSources.${system} or null;

  codexRelease = final.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "codex";
    version = codexVersion;

    src = final.fetchurl {
      url = "https://github.com/openai/codex/releases/download/rust-v${finalAttrs.version}/codex-package-${codexTarget.target}.tar.gz";
      inherit (codexTarget) hash;
    };

    sourceRoot = ".";

    # Codex checks its packaged files against what is running, so leave
    # them byte for byte as released.
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;
    dontPatchELF = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -a bin codex-path codex-resources codex-package.json $out/
      runHook postInstall
    '';

    meta = {
      description = "Lightweight coding agent that runs in your terminal";
      homepage = "https://github.com/openai/codex";
      license = lib.licenses.asl20;
      mainProgram = "codex";
      platforms = builtins.attrNames codexTargets;
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  });
in
{
  # The names are set whatever the system or the versions: which packages an
  # overlay defines cannot depend on nixpkgs' own, which are built with the
  # final package set. On a system Joseph does not run on, a package without
  # a pin for it is nixpkgs' own.
  claude-code = prev.claude-code.override { manifest = claudeManifest; };

  codex = if codexTarget != null then codexRelease else prev.codex;

  github-copilot-cli =
    if copilotSource != null then
      (prev.github-copilot-cli.override { nodejs = final.nodejs_24; }).overrideAttrs {
        version = copilotVersion;
        src = final.fetchurl {
          url = "https://github.com/github/copilot-cli/releases/download/v${copilotVersion}/github-copilot-${copilotVersion}-linux-${copilotSource.arch}.tgz";
          inherit (copilotSource) hash;
        };
      }
    else
      prev.github-copilot-cli;

  opencode = (nixpkgs-opencode.legacyPackages.${system} or prev).opencode;
}
