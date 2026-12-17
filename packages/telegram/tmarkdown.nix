{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tmarkdown";
    version = "unstable-1ac33691";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "desktop-app";
        repo = "tmarkdown";
        rev = "1ac3369102ccdcf6bd44395985a44d1bac9839d9";
        hash = "sha256-0Tv0bArjvhXSddtiwRWjDbOs9SYjgVrUYy+eui0wvvA=";
    };

    cargoHash = "sha256-LIsffdHVfhQE+cRHQq/FN8pU7zcnELDgIGAtFGw1dIQ=";

    postPatch = ''
        substituteInPlace ./ffi/Cargo.toml \
          --replace-fail 'crate-type = ["rlib", "staticlib"]' \
                         'crate-type = ["cdylib"]'
    '';

    cargoBuildFlags = [
        "--package=tmarkdown-c"
    ];

    postInstall = ''
        install -Dm644 include/tmarkdown.h -t "$out/include/tmarkdown"
    '';

    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isDarwin [
        fixDarwinDylibNames
    ];

    meta = {
        description = "Markdown parser for Telegram Desktop";
        homepage = "https://github.com/desktop-app/tmarkdown";
        license = lib.licenses.mit;
        platforms = ["x86_64-linux"];
    };
})
