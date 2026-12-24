# The harness CLIs at the versions Joseph needs, as an overlay. nixpkgs
# lags behind both: on 23 December 2026 nixos-unstable had Claude Code
# 2.1.332 and Codex 0.172.0. Each package here is used only while nixpkgs'
# own is older than the pin, so a nixpkgs that has caught up wins.
#
# - claude-code: nixpkgs' package with the release manifest swapped, which
#   holds the version and the checksum of each platform's binary. Opus 5.6
#   (the `opus` alias) needs 2.1.354 or later. To update, find the newest
#   version with
#     curl -fsSL https://downloads.claude.ai/claude-code-releases/latest
#   and replace the manifest with
#     curl -fsSL https://downloads.claude.ai/claude-code-releases/<version>/manifest.zst.json \
#       -o nix/harnesses/claude-code-manifest.json
#
# - codex: OpenAI's own release package, as released (codex-package.json,
#   bin/, codex-path/rg, codex-resources/bwrap and voice). Every binary in
#   it is statically linked except the voice helper, which Joseph does not
#   use. To update, change `version` and set each hash to what this prints:
#     nix store prefetch-file --json \
#       https://github.com/openai/codex/releases/download/rust-v<version>/codex-package-<target>.tar.gz
final: prev:
let
  inherit (prev) lib;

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
  codexTarget = codexTargets.${prev.stdenv.hostPlatform.system} or null;

  older = package: version: !(prev ? ${package}) || lib.versionOlder prev.${package}.version version;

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
  # The names are set whatever the versions: which packages an overlay
  # defines cannot depend on nixpkgs' own, which are built with the final
  # package set.
  claude-code =
    if older "claude-code" claudeManifest.version then
      prev.claude-code.override { manifest = claudeManifest; }
    else
      prev.claude-code;

  codex =
    if codexTarget != null && older "codex" codexVersion then codexRelease else prev.codex;
}
