{
  description = "Joseph: one coordinating agent that delegates work to sessions";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  # Where OpenCode comes from, and nothing else (nix/harnesses/default.nix):
  # a commit of nixos-unstable with the version Joseph is tested with. The
  # commit is in the address so that `nix flake update` leaves it alone.
  inputs.nixpkgs-opencode.url = "github:NixOS/nixpkgs/c555305170f8bdcc9d420912c04cdf3d6d61d08c";

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-opencode,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      packageFor =
        pkgs:
        let
          beam = pkgs.beam.packages.erlang_29;
        in
        pkgs.callPackage ./nix/package.nix {
          beamPackages = beam.overrideScope (_final: prev: { elixir = prev.elixir_1_20; });
        };

      # The licences that are not free ones, which nixpkgs refuses to build
      # unless told that these packages are allowed: Joseph's own, Claude
      # Code's and GitHub Copilot CLI's. This allows them in the flake's
      # own package set only, not in a host that imports it.
      unfree = [
        "joseph"
        "claude-code"
        "github-copilot-cli"
      ];

      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs.lib.getName pkg) unfree;
          overlays = [ self.overlays.harnesses ];
        };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          joseph = packageFor pkgs;
        in
        {
          inherit joseph;
          default = joseph;
          # The harness CLIs, each at its own pin
          # (nix/harnesses/default.nix), for services.joseph.<harness>.package.
          inherit (pkgs)
            claude-code
            codex
            github-copilot-cli
            opencode
            ;
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          auto-compact-window = import ./nix/tests/auto-compact-window.nix { inherit nixpkgs pkgs; };
          server-env = import ./nix/tests/server-env.nix { inherit nixpkgs pkgs; };
          subscriptions = import ./nix/tests/subscriptions.nix { inherit nixpkgs pkgs; };
          module = import ./nix/tests/module.nix { inherit nixpkgs pkgs; };
          harnesses = import ./nix/tests/harnesses.nix {
            inherit nixpkgs system;
            pkgs = pkgsFor system;
            harnesses = self.overlays.harnesses;
          };
          voice = import ./nix/tests/voice.nix { inherit nixpkgs pkgs; };
          speech = import ./nix/tests/speech.nix { inherit nixpkgs pkgs; };
          quick = import ./nix/tests/quick.nix { inherit nixpkgs pkgs; };
          # A machine with nothing but this flake's module, started and
          # asked for its health (nix/tests/install.nix).
          install = import ./nix/tests/install.nix {
            inherit self;
            pkgs = import nixpkgs { inherit system; };
          };
        }
      );

      # `default` adds the `joseph` package. `harnesses` sets `claude-code`,
      # `codex`, `github-copilot-cli` and `opencode` to the versions Joseph
      # is tested with, for a host that wants the same builds on its own PATH.
      overlays.default = final: _prev: { joseph = packageFor final; };
      overlays.harnesses = import ./nix/harnesses { inherit nixpkgs-opencode; };

      nixosModules.default =
        { pkgs, lib, ... }:
        let
          packages = self.packages.${pkgs.stdenv.hostPlatform.system};
        in
        {
          imports = [ ./nix/module.nix ];
          services.joseph.package = lib.mkDefault packages.joseph;
          # The harness CLIs at the versions Joseph is tested with. Copilot and
          # OpenCode are left to the host: packages.<system>.github-copilot-cli
          # and .opencode are there to set them to.
          services.joseph.claude.package = lib.mkDefault packages.claude-code;
          services.joseph.codex.package = lib.mkDefault packages.codex;
        };
      nixosModules.joseph = self.nixosModules.default;
    };
}
