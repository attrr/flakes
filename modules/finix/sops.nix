{
  config,
  options,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.sops;
  upstream = import "${inputs.sops-nix}/modules/sops/default.nix" {
    inherit
      config
      options
      lib
      pkgs
      ;
  };
  secretList = lib.attrValues cfg.secrets;
  manifest = pkgs.writeText "sops-manifest.json" (
    builtins.toJSON {
      secretsMountPoint = "/run/secrets.d";
      symlinkPath = "/run/secrets";
      sshKeyPaths = cfg.age.sshKeyPaths;
      ageKeyFile = if cfg.age.keyFile != null then "${cfg.age.keyFile}" else "";
      initctlPath = "${config.finit.package}/bin/initctl";
      secrets = map (s: {
        inherit (s)
          name
          key
          path
          format
          mode
          uid
          gid
          restartUnits
          reloadUnits
          ;
        # Interpolate rather than `toString` so Nix copies each secret file into its own
        # store path and keeps the string context in the manifest's closure.
        sopsFile = "${s.sopsFile}";
        owner = if s.owner != null then s.owner else "";
        group = if s.group != null then s.group else "";
      }) secretList;
    }
  );
in
{
  inherit (upstream) options;

  config = lib.mkIf (cfg.secrets != { }) {
    # Run in runlevel S (after finit's bootmisc cleans /run and before runlevel 2 services start)
    # so secrets survive boot even on non-tmpfs /run containers (e.g. OpenVZ).
    finit.tasks.sops-secrets = {
      description = "decrypt sops secrets";
      runlevel = "S";
      command = "${pkgs.sops-install-age}/bin/sops-install-age ${manifest}";
    };

    # On live switches, decrypt immediately and let sops-install-age restart/reload affected services.
    system.activation.scripts.setupSecrets = {
      deps = [
        "specialfs"
        "users"
        "etc"
      ];
      text = ''
        if [ -S /run/finit/socket ]; then
          ${pkgs.sops-install-age}/bin/sops-install-age ${manifest}
        fi
      '';
    };
  };
}
