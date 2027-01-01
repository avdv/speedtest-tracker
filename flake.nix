{
  description = "Speedtest Tracker — Rust development shell";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-utils = {
      inputs.systems.follows = "systems";
      url = "github:numtide/flake-utils";
    };
    fenix = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:nix-community/fenix";
    };
    git-hooks = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:cachix/git-hooks.nix";
    };
    systems.url = "github:nix-systems/default";
    treefmt-nix = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:numtide/treefmt-nix";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      fenix,
      git-hooks,
      treefmt-nix,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        fx = fenix.packages.${system};

        lib = pkgs.lib;
        rustDefault = fx.stable.toolchain;

        # nixpkgs' cargoSetupHook (used by git-hooks.nix when cargoDeps is set) enables
        # cargoUseSystemLibs, which sets LIBSQLITE3_SYS_USE_PKG_CONFIG=1. libsqlite3-sys
        # then links against the system sqlite3 instead of building the bundled copy, so
        # the pre-commit check derivation needs pkg-config and sqlite3 in its inputs.
        rustNativeDeps = [
          pkgs.pkg-config
          pkgs.sqlite
        ];

        hostTriple = pkgs.stdenv.hostPlatform.config;

        # Collect fenix targets (keys) as a list
        fenixTargets = builtins.attrNames fx.targets;

        treefmtConfig = (treefmt-nix.lib.evalModule (pkgs // { inherit fx; }) ./treefmt.nix).config;

        supportedTargets = builtins.filter (t: lib.elem t fenixTargets) [
          # FreeBSD (x86_64 only)
          "x86_64-unknown-freebsd"
          # Linux (i386, x86_64, arm32, arm32hf, and arm64)
          "aarch64-unknown-linux-gnu"
          "aarch64-unknown-linux-musl"
          "arm-unknown-linux-gnueabi"
          "arm-unknown-linux-gnueabihf"
          "arm-unknown-linux-musleabi"
          "arm-unknown-linux-musleabihf"
          "armv7-unknown-linux-gnueabi"
          "armv7-unknown-linux-gnueabihf"
          "armv7-unknown-linux-musleabi"
          "armv7-unknown-linux-musleabihf"
          "x86_64-unknown-linux-gnu"
          "x86_64-unknown-linux-musl"
          # Mac (arm64, x86_64)
          "aarch64-apple-darwin"
          "x86_64-apple-darwin"
          # Windows (x86_64 only)
          "x86_64-pc-windows-gnu"
        ];

        # Convert fenix rust target triple -> zig target triple
        toZigTarget =
          triple:
          let
            parts = lib.strings.splitString "-" triple;
            arch = builtins.elemAt parts 0;
            vendor = builtins.elemAt parts 1;
            remaining = lib.lists.drop (if vendor == "unknown" then 2 else 1) parts;
            archFixed = if arch == "armv7" then "arm" else arch;
          in
          "${archFixed}-${lib.strings.join "-" remaining}";

        # Helper to make zig wrapper scripts that inject -target when needed
        makeZigWrappers =
          target:
          pkgs.runCommand "zig-wrappers-${target}" { } ''
            mkdir -p $out/bin
            cat > $out/bin/zig-target <<'EOF'
            #!${pkgs.stdenv.shell}
            args=(-target ${toZigTarget target})
            skip_next=false
            for arg in "$@"; do
              if $skip_next; then
                skip_next=false
              elif [ "$arg" = "-target" ]; then
                skip_next=true
              elif [ "''${arg#--target=}" != "$arg" ]; then
                : # drop --target=*
              elif [ "$arg" = '-Wl,--fix-cortex-a53-843419' ]; then
                : # drop unsupported linker arg
              else
                args+=("$arg")
              fi
            done
            exec ${pkgs.zig}/bin/zig "$CMD" "''${args[@]}"
            EOF

            cat > $out/bin/zig-cc <<EOF
            #!${pkgs.stdenv.shell}
            CMD=cc source $out/bin/zig-target
            EOF
            chmod +x $out/bin/zig-cc

            cat > $out/bin/zig-cxx <<EOF
            #!${pkgs.stdenv.shell}
            CMD=c++ source $out/bin/zig-target
            EOF

            cat > $out/bin/zig-ar <<'EOF'
            #!${pkgs.stdenv.shell}
            exec ${pkgs.zig}/bin/zig ar "$@"
            EOF
            chmod +x $out/bin/zig-ar
          '';

        # Build cross shells for every fenix target except hostTripleFixed
        crossShells =
          builtins.map
            (
              target:
              let
                # try to find matching rust std in fx.targets.<target>.stable.rust-std or fx.stable.targets.<target>.rust-std
                targetAttrs = builtins.getAttr target fx.targets;
                rustStd =
                  if targetAttrs != null && targetAttrs.stable != null && targetAttrs.stable.rust-std != null then
                    targetAttrs.stable.rust-std
                  else
                    # safe lookup: fx.targets may directly hold rust-std attr
                    builtins.getAttrOr null ("rust-std") targetAttrs;
                # combine rustc/cargo/clippy plus rust std if available
                rustPkgs =
                  if rustStd != null then
                    fx.combine [
                      fx.stable.rustc
                      fx.stable.cargo
                      fx.stable.clippy
                      rustStd
                    ]
                  else
                    fx.combine [
                      fx.stable.rustc
                      fx.stable.cargo
                      fx.stable.clippy
                    ];
                zigWrappers = makeZigWrappers target;

                freebsdLibs =
                  pkgs.runCommand "freebsd-libs" { }
                    # cross building for FreeBSD fails with "unable to find dynamic system library"
                    # since these are requested on the command line, but are not actually needed
                    ''
                      mkdir -p $out
                      export ZIG_GLOBAL_CACHE_DIR=$PWD/zcache
                      mkdir "$ZIG_GLOBAL_CACHE_DIR"
                      ${zigWrappers}/bin/zig-cc -shared -fPIC -o $out/libempty.so -xc - < /dev/null
                      for lib in memstat devstat kvm procstat; do
                          ln -s "$out/libempty.so" "$out/lib$lib.so"
                      done
                    '';
              in
              {
                "cross-${target}" = pkgs.mkShellNoCC {
                  name = "cross-${target}";
                  packages = [
                    rustPkgs
                    pkgs.tailwindcss_4
                    pkgs.zig
                  ];

                  env =
                    let
                      # sanitize env var name from target triple for cargo variable
                      cargoVar = "CARGO_TARGET_${builtins.replaceStrings [ "-" ] [ "_" ] (lib.toUpper target)}_LINKER";
                      ccVar = "CC_${builtins.replaceStrings [ "-" ] [ "_" ] target}";
                      cxxVar = "CXX_${builtins.replaceStrings [ "-" ] [ "_" ] target}";
                      arVar = "AR_${builtins.replaceStrings [ "-" ] [ "_" ] target}";
                      rustflagsVar = "CARGO_TARGET_${
                        builtins.replaceStrings [ "-" ] [ "_" ] (lib.toUpper target)
                      }_RUSTFLAGS";
                    in
                    {
                      "CARGO_BUILD_TARGET" = target;
                      # point to our wrappers
                      "${cargoVar}" = "${zigWrappers}/bin/zig-cc";
                      "${ccVar}" = "${zigWrappers}/bin/zig-cc";
                      "${cxxVar}" = "${zigWrappers}/bin/zig-cxx";
                      "${arVar}" = "${zigWrappers}/bin/zig-ar";
                    }
                    // lib.optionalAttrs (lib.strings.hasInfix "musl" target) {
                      # add --target flag to rustflags
                      # prevent rust from linking its own crt if using musl-like targets
                      "${rustflagsVar}" = "-C link-self-contained=no";
                    }
                    // lib.optionalAttrs (lib.strings.hasInfix "freebsd" target) {
                      "${rustflagsVar}" = "-C link-arg=-L${freebsdLibs}";
                    };

                  shellHook = ''
                    echo "Cross-compilation shell for target: ${target} (via zig cc)"
                  '';
                };
              }
            )
            (
              builtins.filter (
                t: t != hostTriple && (builtins.length (lib.strings.split "-" t) > 4)
              ) supportedTargets
            );

        inherit (self.checks.${system}.pre-commit-check) shellHook enabledPackages;

        defaultShell = pkgs.mkShell {
          inherit shellHook;
          buildInputs = enabledPackages;
          packages = [
            rustDefault
            pkgs.tailwindcss_4
          ];
        };

      in
      {
        checks = {
          pre-commit-check = git-hooks.lib.${system}.run {
            src = ./.;
            settings = {
              rust.check.cargoDeps = pkgs.rustPlatform.importCargoLock {
                lockFile = ./Cargo.lock;
              };
              rust.cargoManifestPath = "./Cargo.toml";
            };
            hooks = {
              actionlint.enable = true;
              clippy = {
                enable = true;
                extraPackages = rustNativeDeps;
                settings = {
                  allFeatures = true;
                  denyWarnings = true;
                  extraArgs = "--all-targets";
                };
                packageOverrides = {
                  inherit (fx.stable) cargo clippy;
                };
              };
              treefmt = {
                enable = true;
                packageOverrides.treefmt = treefmtConfig.build.wrapper;
              };
            };
            package = pkgs.prek;
          };
        };

        # expose all cross shells as attributes under devShells
        devShells = builtins.foldl' (acc: x: acc // x) {
          default = defaultShell;
        } crossShells;

        formatter = treefmtConfig.build.wrapper;
      }
    );
}
