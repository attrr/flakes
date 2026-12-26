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
  # nix run .#deploy -- [options] <selector>... [-- <deploy-rs args>]
  deploy = {
    type = "app";
    program = lib.getExe deployFleet;
  };

  # nix run .#drifting -- <subcommand>
  drifting = {
    type = "app";
    program = "${driftingPkg}/bin/drifting";
  };

  # nix run .#drop -- <host>...
  drop = {
    type = "app";
    program = "${driftingPkg}/bin/drop";
  };

  # nix run .#gcroots: keep every host's build graph from gc
  gcroots = {
    type = "app";
    program = toString (
      pkgs.writeShellScript "gcroots" ''
        set -e
        roots=''${XDG_STATE_HOME:-$HOME/.local/state}/flakes-gcroots
        rm -rf "$roots"
        mkdir -p "$roots"
        for name in $(nix eval --raw .#nixosConfigurations --apply 'cs: toString (builtins.attrNames cs)'); do
          nix-instantiate --add-root "$roots/$name" --expr \
            "(builtins.getFlake \"$PWD\").nixosConfigurations.\"$name\".config.system.build.toplevel" \
            >/dev/null
          echo "rooted $name"
        done
      ''
    );
  };
}
// lib.optionalAttrs hasCtx {
  # nix run .#vars -- <generate|check|rekey|import|types|ech>
  vars = {
    type = "app";
    program = lib.getExe varsPkg;
  };
}
