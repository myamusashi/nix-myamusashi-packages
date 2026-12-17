{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tinyasr";
    version = "unstable-fcb04d3b";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "dkaraush";
        repo = "tinyasr";
        rev = "fcb04d3b46fde69a6f73461a75567f94d613f0f9";
        hash = "sha256-hdVixkPwWCLQuJZVRfyW9EDwgVAcxtDz7oiiwrKzIko=";
    };

    # package has no dependencies
    cargoVendorDir = "vendor";

    postPatch = ''
        substituteInPlace ./Cargo.toml \
          --replace-fail 'crate-type = ["rlib", "staticlib"]' \
                         'crate-type = ["cdylib"]'
        if grep -q 'int low_cpu' include/tinyasr.h; then
          substituteInPlace include/tinyasr.h \
            --replace-fail '#ifndef TINYASR_H
#define TINYASR_H' \
                           '#ifndef TINYASR_H
#define TINYASR_H
#define TINYASR_API_HAS_LOW_CPU 1'
        else
          substituteInPlace include/tinyasr.h \
            --replace-fail '#ifndef TINYASR_H
#define TINYASR_H' \
                           '#ifndef TINYASR_H
#define TINYASR_H
#define TINYASR_API_HAS_LOW_CPU 0'
        fi
    '';

    postInstall = ''
        install -Dm644 include/tinyasr.h -t "$out/include/tinyasr"
    '';

    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isDarwin [
        fixDarwinDylibNames
    ];

    buildFeatures = [
        "c-api"
    ];

    meta = {
        description = "Tiny Automatic Speech Recognition library";
        homepage = "https://github.com/dkaraush/tinyasr";
        license = lib.licenses.gpl3Plus;
        platforms = ["x86_64-linux"];
    };
})
