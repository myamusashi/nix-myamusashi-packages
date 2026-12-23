{inputs, ...}: let
    inherit (inputs.nixpkgs) lib;

    inherit
        (inputs)
        neovim-nightly-overlay
        omp
        serein
        qmlformat-rs
        loaf-fm
        hyprland
        ;

    discoverPackages = {
        callPackage,
        directory,
        exclude ? [
            "ladybird"
        ],
    }: let
        entries = builtins.readDir directory;

        isPackageDirectory = name: type:
            type
            == "directory"
            && builtins.pathExists (directory + "/${name}/default.nix")
            && !(builtins.elem name exclude);
    in
        builtins.mapAttrs
        (name: _: callPackage (directory + "/${name}") {})
        (lib.filterAttrs isPackageDirectory entries);
in {
    perSystem = {
        pkgs,
        system,
        ...
    }: let
        pkgsWithNeovim = pkgs.extend neovim-nightly-overlay.overlays.default;

        ompPkgs = omp.packages.${system}.default;
        sereinPkgs = serein.packages.${system}.default;
        qmlformatRsPkgs = qmlformat-rs.packages.${system}.default;
        loafFmPkgs = loaf-fm.packages.${system}.default;
        hyprlandPkgs = hyprland.packages.${system}.default.overrideAttrs (previous: {
            patches =
                (previous.patches or [])
                ++ [
                    ./partial-damage-and-session-lock-fixes.patch
                ];
        });
    in {
        formatter = pkgs.alejandra;

        packages =
            (discoverPackages {
                inherit (pkgs) callPackage;
                directory = ../packages;
            })
            // {
                inherit (pkgsWithNeovim) neovim;
                inherit (pkgs) zapfast yapfast;
            }
            // {
                omp = ompPkgs;
                serein = sereinPkgs;
                qmlformat-rs = qmlformatRsPkgs;
                loaf-fm = loafFmPkgs;
                hyprland = hyprlandPkgs;
            };
    };
}
