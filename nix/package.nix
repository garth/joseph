# The Joseph server as a Mix release, with the `joseph` command that
# agents run.
{
  lib,
  beamPackages,
  coreutils,
  runtimeShell,
  esbuild,
  tailwindcss_4,
}:

let
  pname = "joseph";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../mix.exs
      ../mix.lock
      ../.formatter.exs
      ../config
      ../lib
      ../priv
      ../assets
    ];
  };

  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version;
    hash = "sha256-p4BaT8BgHyW7z2WBh0hiLairCpgrKHjaBqIX92T3c48=";
  };
in
beamPackages.mixRelease {
  inherit
    pname
    version
    src
    mixFodDeps
    ;

  postBuild = ''
    # The Tailwind plugin for icons and the JavaScript of the Phoenix
    # packages are read from deps/ beside mix.exs.
    if [ ! -e deps ]; then ln -s "$MIX_DEPS_PATH" deps; fi

    # Mix would download these two; the build has no network.
    export MIX_ESBUILD_PATH=${lib.getExe esbuild}
    export MIX_TAILWIND_PATH=${lib.getExe tailwindcss_4}

    mix do deps.loadpaths --no-deps-check + tailwind joseph --minify + esbuild joseph --minify + phx.digest --no-deps-check
  '';

  # The `joseph` command that agents run is nix/cli.sh, in front of the
  # release's own script.
  postInstall = ''
    mv $out/bin/joseph $out/bin/joseph-release
    substitute ${./cli.sh} $out/bin/joseph \
      --subst-var-by shell ${runtimeShell} \
      --subst-var-by coreutils ${coreutils} \
      --subst-var-by release $out/bin/joseph-release
    chmod +x $out/bin/joseph
  '';

  meta = {
    description = "One coordinating agent that delegates work to sessions, tracks them and reports back";
    homepage = "https://github.com/garth/joseph";
    license = {
      fullName = "PolyForm Noncommercial License 1.0.0";
      url = "https://polyformproject.org/licenses/noncommercial/1.0.0";
      free = false;
    };
    mainProgram = "joseph";
    platforms = lib.platforms.linux;
  };
}
