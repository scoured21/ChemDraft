{
  description = "ChemDraft — Linux development shell, desktop build, and checks";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      # Keep flake-built Linux binaries visibly distinct from an official stable build. The exact
      # source revision is more useful here than a branch name: `nix build` may run from a copy
      # without a branch at all.
      buildLabel =
        if self ? dirtyShortRev then
          self.dirtyShortRev
        else
          self.shortRev or "unknown";
      perSystem =
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ (import rust-overlay) ];
          };
          inherit (pkgs) lib;

          # rust-toolchain.toml is the single source of truth for the compiler, matching CI and
          # the macOS/Windows builds.
          rust = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

          rustPlatform = pkgs.makeRustPlatform {
            cargo = rust;
            rustc = rust;
          };

          # Tauri 2's Linux runtime and the native libraries linked by tauri, wry, resvg's
          # system-fonts feature, and the dialog plugin.
          nativeLibraries = with pkgs; [
            alsa-lib
            at-spi2-atk
            cairo
            dbus
            fontconfig
            freetype
            gdk-pixbuf
            glib
            gtk3
            harfbuzz
            libGL
            libsoup_3
            openssl
            pango
            webkitgtk_4_1
            # The OPSIN jlink runtime carries its own JVM but links these system libraries. They
            # must be in buildInputs so autoPatchelfHook can resolve and record them; otherwise
            # the packaged JRE fails the fixup with "could not satisfy dependency".
            cups
            file
            lcms2
            libxinerama
            libxrandr
            stdenv.cc.cc.lib
            zlib
          ];

          runtimeLibraries = with pkgs; [
            gsettings-desktop-schemas
            hicolor-icon-theme
            shared-mime-info
          ];

          nativeBuildTools = with pkgs; [
            gobject-introspection
            jdk21
            nodejs_24
            pkg-config
            pnpm_10
            pnpmConfigHook
            rust
            wrapGAppsHook3
          ];

          version = (lib.importJSON ./apps/desktop/src-tauri/tauri.conf.json).version;
          pname = "chemdraft";

          # Shared by the package and by the checks. The hash is tied to the committed lockfile, so
          # a dependency change updates it in one place.
          pnpmDeps = pkgs.fetchPnpmDeps {
            inherit pname version;
            src = ./.;
            pnpm = pkgs.pnpm_10;
            fetcherVersion = 5;
            hash = "sha256-3JYk6EpfdqdA8QEvatkupBikWJrZP9fkO2cEBm6xOR8=";
          };

          # The checks mirror the Linux half of the CI gauntlet in AGENTS.md §14. They deliberately
          # run in the Nix sandbox, with the same pinned Rust toolchain and the same offline pnpm
          # store as the package, so `nix flake check` and CI cannot disagree about tool versions.
          mkPnpmCheck =
            name: buildCommand: extraInputs: installPhase: extraEnv:
            pkgs.stdenvNoCC.mkDerivation (
              {
                pname = "chemdraft-check-${name}";
                inherit version;
                src = ./.;

                nativeBuildInputs = [
                  pkgs.nodejs_24
                  pkgs.pnpm_10
                  pkgs.pnpmConfigHook
                ] ++ extraInputs;

                inherit pnpmDeps;
                inherit installPhase;

                NODE_OPTIONS = "--max-old-space-size=6144";
                CI = "1";
                npm_config_manage_package_manager_versions = "false";
                pnpm_config_manage_package_manager_versions = "false";
                COREPACK_ENABLE_PROJECT_SPEC = "0";

                # pnpm writes its user config under $HOME. The sandbox's /homeless-shelter is not
                # writable, and package.json pins pnpm@10.12.1, so give it a writable home first.
                #
                # The daemon forces TMPDIR=/build, overriding the derivation attribute, so it must
                # be re-exported here. The checkout lives under /build, and some tests reject an
                # output directory inside the checkout's parent; /tmp is writable and outside it.
                preConfigure = ''
                  export TMPDIR="/tmp/chemdraft-check-${name}"
                  mkdir -p "$TMPDIR"
                  export HOME="$TMPDIR/home"
                  export PNPM_HOME="$TMPDIR/pnpm-home"
                  mkdir -p "$HOME" "$PNPM_HOME"
                '';

                buildPhase = buildCommand;
                dontFixup = true;
              }
              // extraEnv
            );

          # The Rust checks need the Vite output because tauri-build validates `frontendDist` while
          # compiling build.rs. Build it once and share the store path instead of rebuilding it for
          # clippy and again for cargo test.
          webDist = mkPnpmCheck "web-dist" ''
            pnpm --filter @chemdraft/desktop build:web
          '' [ ] ''
            mkdir -p "$out"
            cp -r apps/desktop/dist/. "$out/"
          '' { };

          rustFmt = pkgs.stdenvNoCC.mkDerivation {
            pname = "chemdraft-check-rust-fmt";
            inherit version;
            src = ./.;
            nativeBuildInputs = [ rust ];
            buildPhase = ''
              cargo fmt --check --manifest-path apps/desktop/src-tauri/Cargo.toml
            '';
            installPhase = "touch $out";
            dontFixup = true;
          };

          mkRustCheck =
            name: buildPhase:
            rustPlatform.buildRustPackage {
              pname = "chemdraft-check-${name}";
              inherit version;
              src = ./.;
              cargoRoot = "apps/desktop/src-tauri";
              buildAndTestSubdir = "apps/desktop/src-tauri";
              cargoLock.lockFile = ./apps/desktop/src-tauri/Cargo.lock;

              nativeBuildInputs = with pkgs; [
                git
                gobject-introspection
                jdk21
                pkg-config
              ];
              buildInputs = nativeLibraries ++ runtimeLibraries;

              # tauri-build reads ../dist, which is gitignored. The web check owns that build.
              postPatch = ''
                mkdir -p apps/desktop/dist
                cp -r ${webDist}/. apps/desktop/dist/
              '';

              doCheck = false;
              auditable = false;
              # `nix flake check` runs this beside clippy and Vitest. Cargo otherwise starts one
              # rustc per core in both Rust checks at once, starving the timing-sensitive tests.
              CARGO_BUILD_JOBS = "4";
              buildPhase = buildPhase;
              installPhase = "touch $out";
              dontFixup = true;
            };

          checks = {
            types = mkPnpmCheck "types" "pnpm lint" [ ] "touch $out" { };

            # `nix flake check` builds every check at once, so the test process competes with
            # clippy and the Rust test suite for the same cores. Cap Vitest's workers and retry a
            # failed test: the RDKit layout has a hard 2 s deadline, and a retry only reruns the
            # test that lost that race, never a passing one.
            tests = mkPnpmCheck "tests" "pnpm vitest run --maxWorkers=4 --retry=2" [
              pkgs.bash
              pkgs.git
            ] "touch $out" {
              # Resvg loads system fonts through fontdb's fontconfig parser. The sandbox has no
              # /usr/share/fonts, so point it at a generated config with DejaVu installed.
              FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
            };

            web-build = webDist;

            rust-fmt = rustFmt;

            rust-clippy = mkRustCheck "rust-clippy" ''
              runHook preBuild
              export CARGO_TARGET_DIR="$(pwd)/target"
              pushd apps/desktop/src-tauri
              cargo clippy --all-targets --offline -- -D warnings
              popd
              runHook postBuild
            '';

            rust-test = mkRustCheck "rust-test" ''
              runHook preBuild
              export CARGO_TARGET_DIR="$(pwd)/target"
              pushd apps/desktop/src-tauri
              # Local tools and the naming engine are macOS/Windows-only: on Linux they report
              # themselves unsupported and their tests assert the supported platform behaviour.
              # CI runs the full Rust suite on macOS and Windows; this check runs the rest here.
              cargo test --locked --offline -- --skip external_tools --skip naming_engine --test-threads=4
              popd
              runHook postBuild
            '';
          };
        in
        {
          inherit checks;

          packages = {
            default = self.packages.${system}.chemdraft;

            chemdraft = rustPlatform.buildRustPackage {
              inherit pname version;
              src = ./.;

              # The Rust crate lives below the pnpm workspace root. `cargoRoot` tells the Cargo
              # setup hook where the lockfile is; `buildAndTestSubdir` makes `cargo build` run
              # inside the crate while keeping the target directory at the workspace root.
              cargoRoot = "apps/desktop/src-tauri";
              buildAndTestSubdir = "apps/desktop/src-tauri";
              cargoLock.lockFile = ./apps/desktop/src-tauri/Cargo.lock;

              # pnpmConfigHook installs the workspace from this store path. Without it the hook
              # aborts in configurePhase: "'pnpmDeps' must be set when using pnpmConfigHook."
              inherit pnpmDeps;

              # pnpm reads its user configuration from $HOME. Nix builds use the non-writable
              # /homeless-shelter, and package.json declares pnpm@10.12.1, so without a real HOME
              # pnpm tries to download that exact version and fails. Give it a writable home and
              # disable pnpm's package-manager self-management before pnpmConfigHook runs.
              npm_config_manage_package_manager_versions = "false";
              pnpm_config_manage_package_manager_versions = "false";
              COREPACK_ENABLE_PROJECT_SPEC = "0";
              # The production bundle is large; Node's default heap (about 2 GB here) OOMs.
              NODE_OPTIONS = "--max-old-space-size=6144";

              preConfigure = ''
                export HOME="$TMPDIR/home"
                export PNPM_HOME="$TMPDIR/pnpm-home"
                mkdir -p "$HOME" "$PNPM_HOME"
              '';

              # The UI is embedded by tauri-build, so it must exist before Cargo runs. Never use
              # `tauri build` here: its bundler wants dpkg/AppImage tooling and we install a plain
              # Nix store tree below instead.
              #
              # `tauri build` passes `--features tauri/custom-protocol` to Cargo; building the crate
              # directly skips that. Without the feature tauri-build marks the app as a dev build,
              # embeds `devUrl` instead of `dist/`, and the window opens on
              # http://127.0.0.1:5173 with "connection refused". Keep this flag in step with the CLI.
              cargoBuildFlags = [
                "--features"
                "tauri/custom-protocol"
              ];
              #
              # OPSIN (name → structure) runs on the trimmed jlink runtime that the repo builds per
              # host rather than committing. Building it here keeps that feature live in the Nix
              # package; without it the capability reports itself unavailable.
              preBuild = ''
                export HOME="$TMPDIR/home"
                export PNPM_HOME="$TMPDIR/pnpm-home"
                pnpm --filter @chemdraft/desktop build:web
                node scripts/build-opsin-runtime.mjs
              '';

              JAVA_HOME = "${pkgs.jdk21.home}";
              CHEMDRAFT_WORKTREE_LABEL = "chemdraft-nix [${buildLabel}]";

              nativeBuildInputs = nativeBuildTools ++ [ pkgs.autoPatchelfHook ];
              buildInputs = nativeLibraries ++ runtimeLibraries;

              doCheck = false;
              auditable = false;

              # Tauri on Linux resolves its resource directory at `${exe_dir}/../lib/<productName>`
              # (here $out/bin/../lib/ChemDraft). Keep that name in sync with `productName` in
              # tauri.conf.json.
              postInstall = ''
                mkdir -p "$out/lib/ChemDraft"
                # The Rust resource lookups are relative to the bundle root and include the
                # `resources/` segment (for example resources/opsin/opsin-cli-2.9.0.jar), matching
                # what tauri-bundler produces. Copy the directory, not its contents.
                cp -r apps/desktop/src-tauri/resources "$out/lib/ChemDraft/"

                install -Dm644 apps/desktop/src-tauri/icons/128x128.png \
                  "$out/share/icons/hicolor/128x128/apps/chemdraft.png"

                install -Dm644 /dev/stdin "$out/share/applications/chemdraft.desktop" <<'EOF'
                [Desktop Entry]
                Type=Application
                Name=ChemDraft
                Comment=Lightweight chemical drawing application
                Exec=chemdraft %f
                Icon=chemdraft
                Terminal=false
                Categories=Science;Chemistry;
                MimeType=chemical/x-cdxml;
                EOF
              '';

              meta = {
                description = "Lightweight chemical drawing application";
                homepage = "https://chemdraft.ai";
                license = lib.licenses.asl20;
                mainProgram = "chemdraft";
                platforms = lib.platforms.linux;
              };
            };
          };

          devShells.default = pkgs.mkShell {
            packages =
              nativeBuildTools
              ++ nativeLibraries
              ++ runtimeLibraries
              ++ (with pkgs; [
                # The shellHook derives the worktree label from the checkout.
                git
                # Optional Engine 3D sidecar builds.
                cmake
                ninja
              ]);

            shellHook = ''
              # Keep the worktree label visible in the title and build stamp. scripts/dev.mjs
              # overrides this with the same value for `pnpm dev`.
              if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
                export CHEMDRAFT_WORKTREE_LABEL="$(basename "$(git rev-parse --show-toplevel)") [$(git rev-parse --abbrev-ref HEAD)]"
              fi

              echo "ChemDraft Linux dev shell"
              echo "  pnpm install                 install workspace dependencies"
              echo "  pnpm dev                     build and launch the Tauri app"
              echo "  pnpm --filter @chemdraft/desktop build:web   build only the web UI"
              echo "  nix build .#chemdraft        build the packaged Linux binary"
              echo
              echo "The Linux desktop target is not officially released"
              echo "(see AGENTS.md and PLAN.md). Clipboard, screen capture,"
              echo "and the 3D sidecar need Linux implementations or a local sidecar build."
            '';
          };
        };
    in
    {
      packages = forAllSystems (system: (perSystem system).packages);
      devShells = forAllSystems (system: (perSystem system).devShells);
      checks = forAllSystems (system: (perSystem system).checks);
      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${(perSystem system).packages.chemdraft}/bin/chemdraft";
        };
      });
    };
}
