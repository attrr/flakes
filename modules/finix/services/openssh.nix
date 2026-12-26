{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.openssh;
  usersWithKeys = lib.filterAttrs (_: u: u.openssh.authorizedKeys.keys != [ ]) config.users.users;
in
{
  options = {
    services.openssh = {
      ports = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ 22 ];
      };
      hostKeys = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [
          {
            path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
            type = "mldsa44-ed25519";
          }
        ];
      };
    };

    users.users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options.openssh.authorizedKeys.keys = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
            };
            config.password = lib.mkIf (config.openssh.authorizedKeys.keys != [ ]) (lib.mkDefault "!");
          }
        )
      );
    };
  };

  config = lib.mkIf cfg.enable {
    providers.firewall.allowedTCPPorts = lib.mkIf (
      config.providers.firewall.backend != "none"
    ) cfg.ports;

    services.openssh.settings = {
      Port = cfg.ports;
      AuthorizedKeysFile = [ "/etc/ssh/authorized_keys.d/%u" ];
      UsePAM = true;
      HostKey = lib.mkForce (map (k: k.path) cfg.hostKeys);
    };

    finit.tasks.ssh-keygen.command = lib.mkForce (
      pkgs.writeShellScript "ssh-keygen.sh" (
        lib.concatMapStringsSep "\n" (k: ''
          ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg (dirOf k.path)}
          if ! [ -s ${lib.escapeShellArg k.path} ]; then
            ${pkgs.coreutils}/bin/rm -f ${lib.escapeShellArg k.path} ${lib.escapeShellArg "${k.path}.pub"}
            ${cfg.package}/bin/ssh-keygen -t ${lib.escapeShellArg k.type} -f ${lib.escapeShellArg k.path} -N ""
          fi
        '') cfg.hostKeys
      )
    );

    environment.etc = lib.mapAttrs' (
      name: u:
      lib.nameValuePair "ssh/authorized_keys.d/${name}" {
        mode = "0444";
        text = lib.concatStringsSep "\n" u.openssh.authorizedKeys.keys + "\n";
      }
    ) usersWithKeys;
  };
}
