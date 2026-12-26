{
  nixpkgs,
  ctx,
}:
system:
let
  lib = nixpkgs.lib;
  pkgs = nixpkgs.legacyPackages.${system};
  hasCtx = builtins.pathExists ../ctx/flake.nix;
  varsPkg = if hasCtx then ctx.packages.${system}.vars else null;
  opsPkg = pkgs.callPackage ./ops { vars = varsPkg; };
in
{
  default = pkgs.mkShellNoCC {
    packages = [
      opsPkg
      pkgs.deploy-rs
      pkgs.sops
      pkgs.age
      pkgs.openssh
    ]
    ++ lib.optional hasCtx varsPkg;
  };
}
