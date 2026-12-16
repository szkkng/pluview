{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    zig = {
      url = "github:silversquirl/zig-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      zig,
      ...
    }:
    let
      forAllSystems =
        f: builtins.mapAttrs (system: pkgs: f pkgs zig.packages.${system}.nightly) nixpkgs.legacyPackages;
    in
    {
      devShells = forAllSystems (
        pkgs: zig: {
          default = pkgs.mkShellNoCC {
            packages = [
              zig
              zig.zls
            ];

            buildInputs = pkgs.lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.apple-sdk;

            # Zig skips macOS SDK search paths when NIX_CFLAGS_COMPILE is set.
            shellHook = pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
              unset NIX_CFLAGS_COMPILE
            '';
          };
        }
      );
    };
}
