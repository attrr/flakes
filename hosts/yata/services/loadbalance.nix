{
  config,
  pkgs,
  ctx,
  lib,
  ...
}:
let
  lb = ctx.services.loadbalance;

  normalize = lib.mapAttrs' (name: lib.nameValuePair (builtins.replaceStrings [ "-" ] [ "_" ] name));

  providers = lib.mapAttrsToList (
    name: value:
    {
      type = "http";
      # needs a `direct` entry in http_clients. By tag, not left to
      # route.default_http_client: the fork's providers resolve their client
      # before that one is set up
      http_client = "direct";
    }
    // normalize value
    // {
      url._secret = value.url.path;
      tag = name;
      cache_file = "providers/${name}";
    }
  ) lb.providers;

  providerTags = map (p: p.tag) providers;
  secrets = [ lb.password.path ] ++ lib.mapAttrsToList (_: v: v.url.path) lb.providers;
in
{
  systemd.tmpfiles.rules = [
    "d /var/lib/loadbalance 0750 root root -"
  ];

  containers.loadbalance = {
    autoStart = true;
    ephemeral = true;
    privateNetwork = false;

    bindMounts = {
      "/var/lib/sing-box" = {
        hostPath = "/var/lib/loadbalance";
        isReadOnly = false;
      };
    }
    //
      lib.genAttrs (builtins.filter (path: path != "" && !(lib.hasPrefix builtins.storeDir path)) secrets)
        (path: {
          hostPath = path;
          isReadOnly = true;
        });

    config =
      { ... }:
      {
        services.sing-box = {
          enable = true;
          package = pkgs.loadbalance;
          settings = {
            log = {
              level = "warn";
              timestamp = false;
            };
            dns = {
              servers = [
                {
                  tag = "bootstrap";
                  type = "https";
                  server = "223.5.5.5";
                }
                {
                  tag = "local";
                  type = "https";
                  server = "1.1.1.1";
                  detour = "auto";
                }
              ];
              rules = [
                {
                  rule_set = [ "geosite:cn" ];
                  server = "bootstrap";
                }
                {
                  rule_set = [ "geosite:gfw" ];
                  server = "local";
                }
              ];
              final = "local";
              strategy = "prefer_ipv4";
            };
            inbounds = [
              {
                tag = "in";
                type = "mixed";
                listen = "0.0.0.0";
                listen_port = 2080;
              }
              {
                tag = "select";
                type = "mixed";
                listen = "0.0.0.0";
                listen_port = 2088;
              }
            ];
            http_clients = [ { tag = "direct"; } ];
            inherit providers;
            outbounds = [
              {
                type = "direct";
                tag = "direct";
              }
              {
                type = "selector";
                tag = "select";
                providers = providerTags;
              }
              {
                type = "loadbalance";
                tag = "auto";
                providers = providerTags;
                health_check.interval = "2m";
                pick = {
                  objective = "quick";
                  strategy = "random";
                  max_rtt = "3000ms";
                  min_nodes = 3;
                };
              }
            ];
            route = {
              default_domain_resolver = {
                server = "bootstrap";
                rewrite_ttl = 60;
              };
              default_http_client = "direct";
              rule_set = [
                {
                  type = "local";
                  format = "binary";
                  tag = "geosite:cn";
                  path = "${pkgs.sing-geosite}/share/sing-box/rule-set/geosite-cn.srs";
                }
                {
                  type = "local";
                  format = "binary";
                  tag = "geosite:gfw";
                  path = "${pkgs.sing-geosite}/share/sing-box/rule-set/geosite-geolocation-!cn.srs";
                }
              ];
              rules = [
                { action = "sniff"; }
                {
                  protocol = "dns";
                  action = "hijack-dns";
                }
                {
                  inbound = "in";
                  outbound = "auto";
                }
                {
                  inbound = "select";
                  outbound = "select";
                }
              ];
            };
            experimental = {
              clash_api = {
                external_controller = "127.0.0.1:9090";
                external_ui = "${pkgs.metacubexd}";
                secret._secret = "${lb.password.path}";
              };
              cache_file = {
                enabled = true;
                path = "cache.db";
              };
            };
          };
        };

        systemd.services.sing-box.serviceConfig.ExecStartPre = [
          "${pkgs.coreutils}/bin/mkdir -p /var/lib/sing-box/providers"
        ];
        services.journald.settings.Journal = {
          Storage = "volatile";
          RuntimeMaxUse = "32M";
        };
        system.stateVersion = config.system.stateVersion;
      };
  };
}
