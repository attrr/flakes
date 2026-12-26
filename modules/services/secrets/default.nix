{
  common =
    { lib, ... }:
    {
      options.infra = {
        secrets = lib.mkOption {
          type = lib.types.listOf (
            lib.types.submodule {
              options = {
                name = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Logical sops secret name (preferred for cross-class and Home Manager secrets).";
                };
                path = lib.mkOption {
                  type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
                  default = null;
                  description = "On OS: `/run/secrets/<name>` shorthand when `name` is null; on HM: optional symlink path override.";
                };
                mode = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Optional secret file mode (e.g. \"0400\").";
                };
                owner = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "OS-only secret file owner.";
                };
                group = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "OS-only secret file group.";
                };
                reloadUnits = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "OS-only systemd units to reload on secret change.";
                };
                restartUnits = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "OS-only systemd units to restart on secret change.";
                };
              };
            }
          );
          default = [ ];
        };

        secretPaths = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          description = "Resolved runtime paths of active sops secrets, keyed by logical secret name.";
        };
      };
    };

  os =
    {
      config,
      lib,
      options,
      ...
    }:
    let
      prefix = "/run/secrets/";
      resolveName =
        e:
        if e.name != null then
          e.name
        else if e.path != null && lib.hasPrefix prefix (toString e.path) then
          lib.removePrefix prefix (toString e.path)
        else
          null;
      entries = builtins.filter (e: resolveName e != null) config.infra.secrets;
    in
    {
      config = lib.optionalAttrs (options ? sops) {
        assertions = [
          {
            assertion =
              config.sops.secrets == { }
              || (config.sops.age.sshKeyPaths == [ ] && config.sops.gnupg.sshKeyPaths == [ ]);
            message = "sops.age.sshKeyPaths and sops.gnupg.sshKeyPaths must be empty (use an explicit age keyFile).";
          }
        ];

        sops.secrets = lib.mkMerge (
          map (e: {
            ${resolveName e} =
              lib.optionalAttrs (e.mode != null) { mode = lib.mkDefault e.mode; }
              // lib.optionalAttrs (e.owner != null) { owner = lib.mkDefault e.owner; }
              // lib.optionalAttrs (e.group != null) { group = lib.mkDefault e.group; }
              // lib.optionalAttrs (e.reloadUnits != [ ]) { inherit (e) reloadUnits; }
              // lib.optionalAttrs (e.restartUnits != [ ]) { inherit (e) restartUnits; };
          }) entries
        );

        infra.secretPaths = lib.mapAttrs (_: s: s.path) config.sops.secrets;
      };
    };

  homeManager =
    {
      config,
      lib,
      options,
      ...
    }:
    let
      entries = builtins.filter (e: e.name != null) config.infra.secrets;
    in
    {
      options.secrets.enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether to decrypt user-scoped sops secrets on this machine.";
      };

      config = lib.optionalAttrs (options ? sops) (
        lib.mkIf config.secrets.enable {
          assertions = [
            {
              assertion =
                config.sops.secrets == { }
                || (config.sops.age.sshKeyPaths == [ ] && config.sops.gnupg.sshKeyPaths == [ ]);
              message = "sops.age.sshKeyPaths and sops.gnupg.sshKeyPaths must be empty (use an explicit age keyFile).";
            }
          ];

          sops.secrets = lib.mkMerge (
            map (e: {
              ${e.name} =
                lib.optionalAttrs (e.mode != null) { mode = lib.mkDefault e.mode; }
                // lib.optionalAttrs (e.path != null) { path = lib.mkDefault (toString e.path); };
            }) entries
          );

          infra.secretPaths = lib.mapAttrs (_: s: s.path) config.sops.secrets;
        }
      );
    };
}
