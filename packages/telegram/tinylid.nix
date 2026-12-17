{
    lib,
    stdenv,
    rustPlatform,
    fetchFromGitHub,
    fixDarwinDylibNames,
}:
rustPlatform.buildRustPackage (finalAttrs: {
    pname = "tinylid";
    version = "unstable-6bdf9bba";

    __structuredAttrs = true;

    src = fetchFromGitHub {
        owner = "dkaraush";
        repo = "tinylid";
        rev = "6bdf9bba1dd010e9a92527b9240c331d1da194b7";
        hash = "sha256-lCh02zYoMeRE1WYs1M7qvuEOFaH6uXeGT/licWHpo7o=";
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
