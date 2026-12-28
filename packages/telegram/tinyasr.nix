{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tinyasr";
    version = "unstable-8bdecc4d";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "dkaraush";
        repo = "tinyasr";
        rev = "8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0";
        hash = "sha256-Xvtxs6E6Mr7SUgXK6OTF7v79AoYAkhxRzUV04GpuLUA=";
    };

    # package has no dependencies
    cargoVendorDir = "vendor";

    postPatch = ''
        substituteInPlace ./Cargo.toml \
          --replace-fail 'crate-type = ["rlib", "staticlib"]' \
                         'crate-type = ["cdylib"]'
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
