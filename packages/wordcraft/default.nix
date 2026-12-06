{
    lib,
    stdenv,
    rustPlatform,
    rustc,
    fetchFromGitHub,
    pkg-config,
    patchelf,
    versionCheckHook,
    vulkan-loader,
    libxkbcommon,
    libx11,
    libxcb,
    libxcursor,
    libxi,
    libxrandr,
    wayland,
    dbus,
    aws-lc,
    harfbuzz,
    nix-update-script,
    craft-fonts,
    craft-i18n,
}: let
    runtimeDeps = [
        libxkbcommon
        libx11
        libxcb
        libxcursor
        libxi
        libxrandr
        wayland
        vulkan-loader
        dbus
    ];
in
    rustPlatform.buildRustPackage (finalAttrs: {
        pname = "wordcraft";
        version = "unstable-486d8d88";

        __structuredAttrs = true;
        strictDeps = true;

        env = {
            CRAFT_FONTS_DIR = "${craft-fonts}";
            CRAFT_FONTS_REQUIRED = "1";
            CRAFT_I18N_DIR = "${craft-i18n}";
            CRAFT_I18N_REQUIRED = "1";
        };

        src = fetchFromGitHub {
            owner = "storytold";
            repo = "wordcraft";
            rev = "486d8d886d0181ec70ec013de28e493bed6953b5";
            hash = "sha256-CPp88bxFNCBqf7Alebb8/xij9IKDzfnqEAr2/QCJ+LA=";
        };

        doCheck = false;
        doInstallCheck = false;

        cargoHash = "sha256-DP05i6b+19+C4YKANXM8E0/bimK4rYVcnei3hfReEHc=";

        postPatch = ''
            while IFS= read -r crateName; do
                sed -i "/^''${crateName} = { git = /d" Cargo.toml
                if grep -q "^''${crateName} = { git = " Cargo.toml; then
                    echo "failed to remove ''${crateName} from Cargo.toml" >&2
                    exit 1
                fi
            done < <(awk '/^\[\[patch\.unused\]\]/{f=1; next} f && /^name = "/{gsub(/^name = "|"/, ""); print; f=0}' Cargo.lock)

            # fetchCargoVendor copies only the rust/harfbuzz-subset-sys subdir from storytold/harfbuzz,
            # so ../../src/harfbuzz-subset.cc is missing. Link nixpkgs' harfbuzz-subset instead.
            harfbuzzBuildRs=$(find "$cargoDepsCopy" -path '*/harfbuzz-subset-sys-*/build.rs')
            if [ -z "$harfbuzzBuildRs" ]; then
                echo "failed to find vendored harfbuzz-subset-sys build.rs" >&2
                exit 1
            fi
            while IFS= read -r buildRs; do
                cat > "$buildRs" <<'EOF'
            fn main() {
                println!("cargo:rustc-link-lib=harfbuzz-subset");
                println!("cargo:rustc-link-lib=harfbuzz");
            }
            EOF
            done <<< "$harfbuzzBuildRs"
        '';

        cargoBuildFlags = [
            "--package=wordcraft"
            "--package=wordcraft-cli"
        ];

        cargoTestFlags = [
            "--package=wordcraft-cli"
        ];

        __darwinAllowLocalNetworking = true;

        nativeBuildInputs = [
            pkg-config
            patchelf
        ];

        buildInputs = [
            aws-lc
            harfbuzz
        ];

        postInstall = lib.optionalString stdenv.hostPlatform.isLinux ''
            mkdir -p $out/share/icons
            cp -R assets/app-icon/hicolor $out/share/icons/
            install -Dm644 packaging/linux/ai.storyteller.wordcraft.desktop \
              $out/share/applications/ai.storyteller.wordcraft.desktop
            install -Dm644 packaging/linux/ai.storyteller.wordcraft.mime.xml \
              $out/share/mime/packages/ai.storyteller.wordcraft.xml
        '';

        postFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
            patchelf --add-rpath ${lib.makeLibraryPath runtimeDeps} $out/bin/wordcraft
        '';

        nativeInstallCheckInputs = [versionCheckHook];

        passthru.updateScript = nix-update-script {};

        meta = {
            description = "Word processor with DOCX, ODT and RTF support";
            homepage = "https://github.com/storytold/wordcraft";
            changelog = "https://github.com/storytold/wordcraft/releases/tag/${finalAttrs.src.tag}";
            license = with lib.licenses;
                AND [
                    (OR [
                        mit
                        asl20
                    ])
                    ofl
                    cc0
                    publicDomain
                ];
            maintainers = with lib.maintainers; [sophronesis];
            mainProgram = "wordcraft";
            platforms = rustc.meta.platforms;
        };
    })
