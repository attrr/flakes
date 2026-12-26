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
  # nix run .#deploy -- [options] <selector>... [-- <deploy-rs args>]
  deploy = {
    type = "app";
    program = "${opsPkg}/bin/deploy-fleet";
  };

  # nix run .#drifting -- <subcommand>
  drifting = {
    type = "app";
    program = "${opsPkg}/bin/drifting";
  };

  # nix run .#drop -- <host>...
  drop = {
    type = "app";
    program = "${opsPkg}/bin/drop";
  };

  # nix run .#gcroots: keep every host's build graph from gc
  gcroots = {
    type = "app";
    program = toString (
      pkgs.writeShellScript "gcroots" ''
        set -euo pipefail
        roots=''${XDG_STATE_HOME:-$HOME/.local/state}/flakes-gcroots
        read -r -a names <<< "$(nix eval --raw .#nixosConfigurations --apply 'cs: toString (builtins.attrNames cs)')"
        mkdir -p "$roots"
        declare -A keep=()
        for name in "''${names[@]}"; do
          keep[$name]=1
          nix-instantiate --add-root "$roots/$name" --argstr flake "$PWD" --argstr name "$name" --expr \
            '{ flake, name }: (builtins.getFlake flake).nixosConfigurations.''${name}.config.system.build.toplevel' \
            >/dev/null
          echo "rooted $name"
        done
        for f in "$roots"/*; do
          [ -L "$f" ] || continue
          base=''${f##*/}
          if [ -z "''${keep[$base]:-}" ]; then
            rm -f "$f"
          fi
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
