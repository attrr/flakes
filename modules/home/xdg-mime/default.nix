{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.xdg.mimeApps;
in
{
  options.xdg.mimeApps.mutable = lib.mkEnableOption "merging xdg.mimeApps into a writable mimeapps.list instead of symlinking";

  config = lib.mkIf (cfg.enable && cfg.mutable) {
    xdg.configFile."mimeapps.list".enable = lib.mkForce false;
    xdg.dataFile."applications/mimeapps.list".enable = lib.mkForce false;

    home.activation.mergeMimeApps = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      target=${lib.escapeShellArg "${config.xdg.configHome}/mimeapps.list"}
      run mkdir -p "$(dirname "$target")"
      if [ -L "$target" ]; then
        if [ -z "''${DRY_RUN:-}" ]; then
          src="$(readlink -f "$target" || true)"
          rm -f "$target"
          if [ -n "$src" ] && [ -f "$src" ]; then
            install -m644 "$src" "$target"
          fi
        fi
      fi
      if [ -z "''${DRY_RUN:-}" ]; then
        [ -e "$target" ] || install -m644 /dev/null "$target"
        ${pkgs.crudini}/bin/crudini --merge --ini-options=nospace "$target" < ${
          config.xdg.configFile."mimeapps.list".source
        }
      fi
    '';
  };
}
