{
  config,
  ctx,
  lib,
  pkgs,
  ...
}:
let
  forgejo = ctx.services.forgejo;
  forgejoCfg = config.services.forgejo;
  localUrl = "http://127.0.0.1:${toString forgejo.port}";
  publicUrl = "https://${forgejo.domain}";
  runners = [
    "nix"
    "podman"
  ];
  runnerToken = name: ctx.vars."forgejo-runner-${name}".token;
  runnerUuid =
    name:
    let
      p = ctx.vars."forgejo-runner-${name}".uuid;
    in
    if p != null then lib.trim (builtins.readFile p) else "";
in
{
  infra.containers.enable = true;

  services.forgejo = {
    enable = true;
    package = pkgs.forgejo;
    database.type = "sqlite3";
    lfs.enable = true;
    settings = {
      server = {
        DOMAIN = forgejo.domain;
        ROOT_URL = "${publicUrl}/";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = forgejo.port;
        START_SSH_SERVER = true;
        SSH_USER = "git";
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_LISTEN_PORT = forgejo.ssh-port;
        SSH_PORT = forgejo.ssh-port;
      };
      service.DISABLE_REGISTRATION = true;
      session.COOKIE_SECURE = true;
      actions = {
        ENABLED = true;
        DEFAULT_ACTIONS_URL = "github";
      };
    };
  };

  infra.acme.certs.${forgejo.domain} = { };

  services.caddy = {
    enable = true;
    virtualHosts.${forgejo.domain} = {
      listenAddresses = ctx.tailscale.ips;
      useACMEHost = forgejo.domain;
      extraConfig = ''
        reverse_proxy 127.0.0.1:${toString forgejo.port}
      '';
    };
  };

  networking.firewall.interfaces.tailscale0 = lib.mkIf config.services.tailscale.enable {
    allowedTCPPorts = [ forgejo.ssh-port ];
  };

  virtualisation.podman.dockerSocket.enable = true;

  infra.secrets = map (r: {
    path = (runnerToken r).path;
    owner = forgejoCfg.user;
    restartUnits = [
      "forgejo-runner-register.service"
      "forgejo-runner-${r}.service"
    ];
  }) runners;

  systemd.services.forgejo-runner-register = {
    description = "Register Forgejo Actions runners declaratively";
    after = [ "forgejo.service" ];
    requires = [ "forgejo.service" ];
    before = map (r: "forgejo-runner-${r}.service") runners;
    wantedBy = [ "multi-user.target" ];
    environment = {
      GITEA_WORK_DIR = forgejoCfg.stateDir;
      GITEA_CUSTOM = forgejoCfg.customDir;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = forgejoCfg.user;
      Group = forgejoCfg.group;
    };
    script = ''
      set -euo pipefail
      ready=0
      for _ in $(seq 1 30); do
        if ${lib.getExe pkgs.curl} -fsS ${lib.escapeShellArg "${localUrl}/api/healthz"} >/dev/null 2>&1; then
          ready=1
          break
        fi
        sleep 1
      done
      [ "$ready" -eq 1 ]

      ${lib.concatMapStringsSep "\n" (r: ''
        ${lib.getExe forgejoCfg.package} forgejo-cli \
          --work-path ${lib.escapeShellArg forgejoCfg.stateDir} \
          --config ${lib.escapeShellArg "${forgejoCfg.customDir}/conf/app.ini"} \
          actions register \
          --name ${lib.escapeShellArg "${ctx.metadata.hostname}-${r}"} \
          --keep-labels \
          --secret-file ${lib.escapeShellArg (runnerToken r).path} \
          >/dev/null
      '') runners}
    '';
  };

  services.forgejo-runner = {
    package = pkgs.forgejo-runner;
    instances = {
      nix = {
        enable = true;
        settings = {
          runner.labels = [ "nix:host" ];
          server.connections.default = {
            url = publicUrl;
            uuid = runnerUuid "nix";
          };
        };
        secrets.server.connections.default.token_url = (runnerToken "nix").path;
        hostPackages = with pkgs; [
          bash
          config.nix.package
          coreutils
          curl
          gawk
          git
          gitleaks
          gnused
          jq
          nodejs
          python3
          wget
        ];
      };

      podman = {
        enable = true;
        settings = {
          container.network = "host";
          runner.labels = [
            "ubuntu-latest:docker://code.forgejo.org/oci/node:22-bookworm"
            "debian-latest:docker://code.forgejo.org/oci/node:22-bookworm"
          ];
          server.connections.default = {
            url = publicUrl;
            uuid = runnerUuid "podman";
          };
        };
        secrets.server.connections.default.token_url = (runnerToken "podman").path;
      };
    };
  };

  users.users.forgejo-runner = {
    isSystemUser = true;
    group = "forgejo-runner";
  };
  users.groups.forgejo-runner = { };

  nix.settings.allowed-users = [ "forgejo-runner" ];

  systemd.services.forgejo-runner-nix = {
    after = [ "forgejo-runner-register.service" ];
    wants = [ "forgejo-runner-register.service" ];
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "forgejo-runner";
      Group = "forgejo-runner";
      TimeoutStartSec = "30s";
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryHigh = "5G";
      MemoryMax = "6G";
    };
  };

  systemd.services.forgejo-runner-podman = {
    after = [ "forgejo-runner-register.service" ];
    wants = [ "forgejo-runner-register.service" ];
    serviceConfig = {
      TimeoutStartSec = "30s";
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

  infra.restic.backups.forgejo =
    let
      dbBackup = "/var/lib/forgejo-db-backup";
    in
    {
      paths = [
        dbBackup
        forgejoCfg.stateDir
      ];
      exclude = [
        "${forgejoCfg.stateDir}/data/forgejo.db*"
        "${forgejoCfg.stateDir}/data/tmp"
        "${forgejoCfg.stateDir}/data/indexers"
        "${forgejoCfg.stateDir}/data/queues"
        "${forgejoCfg.stateDir}/data/actions_log"
        "${forgejoCfg.stateDir}/data/actions_artifacts"
        "${forgejoCfg.stateDir}/data/repo-archive"
        "${forgejoCfg.stateDir}/dump"
        "${forgejoCfg.stateDir}/log"
      ];
      backupPrepareCommand = ''
        rm -rf ${dbBackup}
        mkdir -p ${dbBackup}
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 10000" \
          ${lib.escapeShellArg "${forgejoCfg.stateDir}/data/forgejo.db"} \
          ".backup '${dbBackup}/forgejo.db'"
      '';
      backupCleanupCommand = ''
        rm -rf ${dbBackup}
      '';
    };
}
