{
  config,
  lib,
  pkgs,
  ...
}:
{
  systemd.sockets.ssh-agent = {
    description = "SSH agent socket";
    wantedBy = [ "sockets.target" ];
    unitConfig.ConditionPathExistsGlob = "/etc/credstore.encrypted/ssh-agent.*";
    socketConfig = {
      ListenStream = "/run/ssh-agent/agent.sock";
      SocketUser = config.infra.desktop.primaryUser;
      SocketGroup = config.infra.desktop.primaryUser;
      SocketMode = "0600";
    };
  };

  systemd.services.ssh-agent = {
    description = "SSH agent with TPM-sealed keys";
    wantedBy = [ "multi-user.target" ];
    requires = [ "ssh-agent.socket" ];
    after = [ "ssh-agent.socket" ];
    unitConfig.ConditionPathExistsGlob = "/etc/credstore.encrypted/ssh-agent.*";
    serviceConfig = {
      User = config.infra.desktop.primaryUser;
      Group = config.infra.desktop.primaryUser;
      Restart = "on-failure";
      Environment = [ "SSH_AUTH_SOCK=/run/ssh-agent/agent.sock" ];
      ExecStart = "${lib.getExe' pkgs.openssh "ssh-agent"} -D";
      ExecStartPost = "+${
        lib.getExe (
          pkgs.writeShellApplication {
            name = "ssh-agent-load-keys";
            runtimeInputs = [
              pkgs.openssh
              pkgs.systemd
            ];
            text = ''
              shopt -s nullglob
              for key in /etc/credstore.encrypted/ssh-agent.*; do
                systemd-creds decrypt "$key" - | ssh-add -
              done
            '';
          }
        )
      }";
    };
  };

  # hardening
  systemd.services.ssh-agent.serviceConfig = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateNetwork = true;
    NoNewPrivileges = true;
    MemoryDenyWriteExecute = true;
    RestrictNamespaces = true;
    CapabilityBoundingSet = "";
    LockPersonality = true;
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "ssh-agent-keygen";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.openssh
        pkgs.systemd
      ];
      text = ''
        name=''${1:?usage: ssh-agent-keygen <name> [type]}
        type=''${2:-mldsa44-ed25519}
        cred="ssh-agent.$name"
        dst="/etc/credstore.encrypted/$cred"

        [ ! -e "$dst" ] || { echo "already exists: $dst" >&2; exit 1; }

        tmp=$(mktemp -d /dev/shm/ssh-agent-keygen.XXXXXX)
        trap 'rm -rf "$tmp"' EXIT

        extra=()
        [ "$type" = rsa ] && extra=(-b 4096)
        ssh-keygen -q -t "$type" "''${extra[@]}" -N "" -C "$name" -f "$tmp/key"
        install -d -m 0700 /etc/credstore.encrypted
        systemd-creds encrypt --with-key=host+tpm2 --name="$cred" "$tmp/key" "$dst"
        cat "$tmp/key.pub"
      '';
    })
  ];
}
