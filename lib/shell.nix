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
  deployFleet = pkgs.callPackage ./deploy { };
  driftingPkg = pkgs.callPackage ./drifting { vars = varsPkg; };
in
{
  default = pkgs.mkShellNoCC {
    packages = [
      deployFleet
      driftingPkg
      pkgs.deploy-rs
      pkgs.sops
      pkgs.age
      pkgs.openssh
    ]
    ++ lib.optional hasCtx varsPkg;
  };
}
