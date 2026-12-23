# The Joseph server as a Mix release, with the `joseph` command that
# agents run.
{
  lib,
  beamPackages,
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
    hash = "sha256-/LKEiXVOOI7sJSYR4Qa+yDG7mx7Rpwl0zFAdKGi7UbU=";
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

  # `joseph mcp`, `joseph signal` and `joseph permission` are what agents
  # and their hooks run, and `joseph login` makes a login link. Anything
  # else goes to the release's own script (start, remote, eval and so on).
  postInstall = ''
    mv $out/bin/joseph $out/bin/joseph-release

    cat > $out/bin/joseph <<EOF
    #!/bin/sh
    case "\''${1-}" in
      mcp | signal | permission | login | phone)
        export JOSEPH_CLI_COMMAND="\$1" JOSEPH_CLI_ARG="\''${2-}"
        export RELEASE_DISTRIBUTION=none RELEASE_COOKIE=none
        export RELEASE_TMP="\''${TMPDIR:-/tmp}"
        exec $out/bin/joseph-release eval 'Joseph.CLI.main()'
        ;;
      *)
        exec $out/bin/joseph-release "\$@"
        ;;
    esac
    EOF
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
