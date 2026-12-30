{
  config,
  ctx,
  lib,
  registry,
  ...
}:
let
  obs = ctx.services.observability;
  relayIps = registry.telemetry.relay.ips;

  vmAddr = "127.0.0.1:8428";
  grafanaPort = 3000;
  scrapeInterval = "60s";
  alertmanager = config.services.prometheus.alertmanager;

  vmApiPaths = [
    "/api/v1/query"
    "/api/v1/query_range"
    "/api/v1/series"
    "/api/v1/labels"
    "/api/v1/label/*"
    "/api/v1/status/*"
    "/api/v1/metadata"
  ];
  vmReadOnlyPaths = [
    "/"
    "/vmui"
    "/vmui/*"
    "/metrics"
    "/health"
  ]
  ++ vmApiPaths
  ++ map (p: "/prometheus${p}") vmApiPaths;

  relabelHostToInstance = [
    {
      source_labels = [ "host" ];
      target_label = "instance";
    }
  ];
in
{
  imports = [
    ./alerting.nix
    ./blackbox.nix
  ];

  services.victoriametrics = {
    enable = true;
    listenAddress = vmAddr;
    retentionPeriod = "90d";
    extraOptions = [
      # Shared host with nix-builder + forgejo; cap VM memory below the 60% default.
      "-memory.allowedPercent=30"
      "-maxLabelsPerTimeseries=40"
      "-search.maxUniqueTimeseries=100000"
    ];
    prometheusConfig = {
      global.scrape_interval = scrapeInterval;
      scrape_configs = [
        {
          job_name = "node";
          static_configs = map (t: {
            targets = [ "${t.address}:${toString t.port}" ];
            labels = {
              inherit (t) host group;
            };
          }) registry.telemetry.pull;
          relabel_configs = relabelHostToInstance;
        }
        {
          job_name = "victoriametrics";
          static_configs = [
            {
              targets = [ vmAddr ];
              labels = {
                host = ctx.metadata.hostname;
                group = ctx.metadata.group;
              };
            }
          ];
          relabel_configs = relabelHostToInstance;
        }
      ];
    };
  };

  infra.secrets =
    map
      (secret: {
        path = secret.path;
        owner = "grafana";
        restartUnits = [ "grafana.service" ];
      })
      [
        obs.grafana.secret-key
        obs.grafana.admin-password
      ];

  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = grafanaPort;
        domain = obs.grafana.domain;
        root_url = "https://${obs.grafana.domain}";
      };
      security = {
        cookie_secure = true;
        disable_gravatar = true;
        secret_key = "$__file{${obs.grafana.secret-key.path}}";
        admin_password = "$__file{${obs.grafana.admin-password.path}}";
      };
      users.allow_sign_up = false;
      analytics.reporting_enabled = false;
    };
    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "VictoriaMetrics";
          type = "prometheus";
          access = "proxy";
          url = "http://${vmAddr}";
          isDefault = true;
          jsonData = {
            timeInterval = scrapeInterval;
            manageAlerts = false;
          };
        }
      ]
      ++ lib.optionals ctx.alerts.enable [
        {
          name = "Alertmanager";
          type = "alertmanager";
          uid = "alertmanager";
          access = "proxy";
          url = "http://${alertmanager.listenAddress}:${toString alertmanager.port}";
          jsonData.implementation = "prometheus";
        }
      ];
    };
  };

  services.caddy = {
    enable = true;
    virtualHosts = {
      ${obs.victoriametrics.domain} = {
        listenAddresses = ctx.tailscale.ips;
        useACMEHost = ctx.metadata.fqdn;
        extraConfig = ''
          # Only the telemetry-relay may write; deny admin/delete/snapshot endpoints on tailnet.
          ${lib.optionalString (relayIps != [ ]) ''
            @relay_write {
              remote_ip ${lib.concatStringsSep " " relayIps}
              method POST
              path /api/v1/write /api/v1/import/prometheus
            }
            handle @relay_write {
              request_body {
                max_size 10MB
              }
              reverse_proxy ${vmAddr}
            }
          ''}

          @readonly {
            ${lib.optionalString (relayIps != [ ]) "not remote_ip ${lib.concatStringsSep " " relayIps}"}
            method GET HEAD POST
            path ${lib.concatStringsSep " " vmReadOnlyPaths}
          }
          handle @readonly {
            encode zstd gzip
            reverse_proxy ${vmAddr}
          }

          handle {
            respond 403
          }
        '';
      };

      ${obs.grafana.domain} = {
        listenAddresses = ctx.tailscale.ips;
        useACMEHost = ctx.metadata.fqdn;
        extraConfig = ''
          encode zstd gzip
          reverse_proxy 127.0.0.1:${toString grafanaPort}
        '';
      };
    };
  };

  infra.restic.backups.grafana.sqliteDb = "${config.services.grafana.dataDir}/data/grafana.db";
}
