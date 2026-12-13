{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tinylid";
    version = "unstable-3aa39d3f";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "dkaraush";
        repo = "tinylid";
        rev = "3aa39d3ffd3fd25c15be35de1fbc8c2646fef238";
        hash = "sha256-qupyAvjyPm8nNuYjn3e++Zv+QmTaJyYWiPzVYASjgwI=";
    };

    cargoHash = "sha256-Uu6hC8oA/a5XL8Vwkbe3irgTAtjz9EVKoO84k+1PpDE=";

    postPatch = ''
        substituteInPlace ./Cargo.toml \
          --replace-fail 'crate-type = ["rlib"]' \
                         'crate-type = ["cdylib"]'
    '';

    postInstall = ''
        install -Dm644 include/tinylid.h -t "$out/include/tinylid"
    '';

    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isDarwin [
        fixDarwinDylibNames
    ];

    buildFeatures = [
        "c-api"
    ];

    meta = {
        description = "Tiny Language Identification library";
        homepage = "https://github.com/dkaraush/tinylid";
        license = lib.licenses.gpl3Plus;
        platforms = ["x86_64-linux"];
    };
})
