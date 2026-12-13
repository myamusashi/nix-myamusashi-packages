{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tmath";
    version = "unstable-07d31874";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "desktop-app";
        repo = "tmath";
        rev = "07d318749f99f6fb876d94191fb816595eb32eb3";
        hash = "sha256-Ce1x3Xhawp0h5wSi3GDwrxDMD7jMCIXygvD5XwFSOKs=";
    };

    cargoHash = "sha256-8+DWTIpvEOOSc84Bue2Mk2uG1uQYaJGethGobQoeDLY=";

    postPatch = ''
        substituteInPlace ./ffi/Cargo.toml \
          --replace-fail 'crate-type = ["rlib", "staticlib"]' \
                         'crate-type = ["cdylib"]'
    '';

    cargoBuildFlags = [
        "--package=tmath-c"
    ];

    postInstall = ''
        install -Dm644 include/tmath.h -t "$out/include/tmath"
        cp -R ./replay/. "$out/include/tmath"
    '';

    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isDarwin [
        fixDarwinDylibNames
    ];

    meta = {
        description = "Math formula layout library for Telegram Desktop";
        homepage = "https://github.com/desktop-app/tmath";
        license = lib.licenses.mit;
        platforms = ["x86_64-linux"];
    };
})
