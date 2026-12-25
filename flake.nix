{
  description = "tree-dir-view: see what fills this Mac and clean it, in Zig on nanoui";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      # searchfs, clones and the Trash are macOS's; nixpkgs-unstable dropped x86_64-darwin.
      forSystems =
        f: nixpkgs.lib.genAttrs [ "aarch64-darwin" ] (system: f nixpkgs.legacyPackages.${system});
    in
    {
      formatter = forSystems (pkgs: pkgs.nixfmt);

      devShells = forSystems (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [
            pkgs.zig_0_17
            # Editor language servers. zls follows Zig's minor version.
            pkgs.zls_0_17
            pkgs.nixd
          ];
          # Zig reads NIX_CFLAGS_COMPILE as a sign to search Nix paths only,
          # and then finds no macOS SDK frameworks.
          shellHook = "unset NIX_CFLAGS_COMPILE NIX_LDFLAGS";
        };
      });
    };
}
