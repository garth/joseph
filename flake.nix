{
  description = "Joseph: one coordinating agent that delegates work to sessions";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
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
    in
    {
      packages = forAllSystems (
        system:
        let
          # The licence is not a free one, which nixpkgs refuses to build
          # unless told that this package is allowed.
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfreePredicate = pkg: nixpkgs.lib.getName pkg == "joseph";
          };
          joseph = packageFor pkgs;
        in
        {
          inherit joseph;
          default = joseph;
        }
      );

      checks = forAllSystems (system: {
        auto-compact-window = import ./nix/tests/auto-compact-window.nix {
          inherit nixpkgs;
          pkgs = import nixpkgs { inherit system; };
        };
        server-env = import ./nix/tests/server-env.nix {
          inherit nixpkgs;
          pkgs = import nixpkgs { inherit system; };
        };
        subscriptions = import ./nix/tests/subscriptions.nix {
          inherit nixpkgs;
          pkgs = import nixpkgs { inherit system; };
        };
      });

      overlays.default = final: _prev: { joseph = packageFor final; };

      nixosModules.default =
        { pkgs, lib, ... }:
        {
          imports = [ ./nix/module.nix ];
          services.joseph.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.joseph;
        };
      nixosModules.joseph = self.nixosModules.default;
    };
}
