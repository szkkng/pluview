{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    zig = {
      url = "github:silversquirl/zig-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    let
      system = "aarch64-darwin";
      pkgs = inputs.nixpkgs.legacyPackages.${system};
      zig = inputs.zig.packages.${system}.nightly;

      # zig-flake's fetchDeps copies .tar.gz archives from Zig 0.18's global cache.
      # Use --pkg-dir to unpack dependencies into $out as required by --system.
      # https://github.com/silversquirl/zig-flake/issues/6
      zigDeps =
        pkgs.runCommand "pluview-zig-deps"
          {
            nativeBuildInputs = [ zig ];
            outputHashMode = "recursive";
            outputHash = "sha256-F7ud6ScVoVjvoEgkYcpH9s4gIxHmIYyk+K7uETe1TOM=";
          }
          ''
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            cp ${./build.zig.zon} build.zig.zon
            touch build.zig
            zig build --fetch --pkg-dir "$out"
          '';

      # Zig skips macOS SDK search paths when NIX_CFLAGS_COMPILE is set.
      useMacOSSDK = "unset NIX_CFLAGS_COMPILE";
    in
    {
      packages.${system}.default = zig.makePackage {
        pname = "pluview";
        version = "0.1.0-dev";
        src = ./.;
        inherit zigDeps;
        buildInputs = [ pkgs.apple-sdk ];
        preBuild = useMacOSSDK;
        zigReleaseMode = "safe";
        doCheck = true;
        meta.mainProgram = "pluview";
      };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [
          zig
          zig.zls
        ];
        buildInputs = [ pkgs.apple-sdk ];
        shellHook = useMacOSSDK;
      };
    };
}
