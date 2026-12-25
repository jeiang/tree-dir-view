{
  description = "tree-dir-view: see what fills this Mac and clean it, in Zig on nanoui";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      lib = nixpkgs.lib;
      # searchfs, clones and the Trash are macOS's; nixpkgs-unstable dropped x86_64-darwin.
      systems = [ "aarch64-darwin" ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # build.zig.zon holds the one version number.
      version = builtins.head (
        builtins.match ".*\\.version = \"([^\"]+)\".*" (builtins.readFile ./build.zig.zon)
      );
      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./build.zig
          ./build.zig.zon
          ./src
          ./macos
          ./tools
          ./LICENSE
        ];
      };
    in
    {
      packages = forSystems (
        pkgs:
        let
          zig = pkgs.zig_0_17;
          # The Zig package tree: nanoui and its lazy dependencies, fetched once.
          # Update the hash when build.zig.zon changes its dependencies.
          deps = pkgs.stdenvNoCC.mkDerivation {
            pname = "tree-dir-view-zig-deps";
            inherit version src;
            nativeBuildInputs = [ zig ];
            dontConfigure = true;
            dontFixup = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              zig build --fetch=all
            '';
            installPhase = "cp -r zig-pkg $out";
            outputHashMode = "recursive";
            outputHashAlgo = "sha256";
            outputHash = "sha256-2Hq7xvK6oUmeM+JPqdG14c/QeUdsRiWDHzuJ/RUb0VQ=";
          };
          tree-dir-view = pkgs.stdenvNoCC.mkDerivation {
            pname = "tree-dir-view";
            inherit version src;
            nativeBuildInputs = [
              zig
              pkgs.removeReferencesTo
              pkgs.cctools
              pkgs.darwin.autoSignDarwinBinariesHook
            ];
            dontConfigure = true;
            dontInstall = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              cp -r ${deps} zig-pkg
              chmod -R u+w zig-pkg
              # The build has no xcrun. Zig reads NIX_CFLAGS_COMPILE as its native search
              # paths and takes the SDK's libraries from --search-prefix.
              sdk=${pkgs.apple-sdk.sdkroot}
              export NIX_CFLAGS_COMPILE="-isystem $sdk/usr/include -iframework $sdk/System/Library/Frameworks"
              zig build app -Doptimize=ReleaseSafe --prefix "$out/Applications" --search-prefix "$sdk/usr"
              # Debug info names Zig's std directory, and the search prefix became an rpath;
              # neither is needed at run time. autoSignDarwinBinariesHook signs it again.
              exe="$out/Applications/tree-dir-view.app/Contents/MacOS/tree-dir-view"
              remove-references-to -t ${zig} "$exe"
              install_name_tool -delete_rpath "$sdk/usr/lib" "$exe" || true
            '';
            meta = {
              description = "Shows what fills the disk of a Mac and cleans it";
              homepage = "https://github.com/jeiang/tree-dir-view";
              license = lib.licenses.mit;
              platforms = systems;
            };
          };
        in
        {
          inherit tree-dir-view;
          default = tree-dir-view;
        }
      );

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
