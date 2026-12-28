{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tmath";
    version = "unstable-7ef4346c";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "desktop-app";
        repo = "tmath";
        rev = "7ef4346cdf0fb7b07356a24e6cbf0531f67f726b";
        hash = "sha256-39tec6GgC/xjpT+T74RPZD9nTewO2zlJSYvica1yzEE=";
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
