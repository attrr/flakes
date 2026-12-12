{
  projectRootFile = "flake.nix";

  settings.global.excludes = [
    "ctx/**"
    "pkgs/tgu/**"
    "*.patch"
  ];

  programs = {
    nixfmt.enable = true;
    rustfmt.enable = true;
    gofmt.enable = true;
    ruff-format.enable = true;
    shfmt = {
      enable = true;
      indent_size = 2;
    };
  };
}
