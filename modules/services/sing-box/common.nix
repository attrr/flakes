{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.infra.sing-box;
  jsonFormat = pkgs.formats.json { };
  isWarp = builtins.elem cfg.egress.type [
    "usque"
    "warp-svc"
  ];
in
{
  imports = [
    ./inbounds/shadowsocks.nix
    ./inbounds/hysteria2.nix
    ./inbounds/vless.nix
  ];

  options.infra.sing-box = {
    enable = lib.mkEnableOption "enable sing-box server setup";
    uid = lib.mkOption {
      type = lib.types.int;
      default = 992;
      description = "UID for the sing-box system user (must match inside the container).";
    };
    gid = lib.mkOption {
      type = lib.types.int;
      default = 992;
      description = "GID for the sing-box system group (must match inside the container).";
    };
    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = jsonFormat.type;
      };
      default = { };
    };

    # internal only
    inbounds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      internal = true;
    };
    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.either lib.types.path lib.types.str);
      default = [ ];
      internal = true;
    };
    tcpPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      internal = true;
    };
    udpPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      internal = true;
    };
    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "sing-box";
      internal = true;
    };
  };

  config = lib.mkIf cfg.enable {
    infra.secrets = map (path: {
      inherit path;
      owner = "sing-box";
      restartUnits = [ "${cfg.serviceName}.service" ];
    }) cfg.secrets;

    assertions = [
      {
        assertion = cfg.shadowsocks.enable || cfg.hysteria2.enable || cfg.vless.enable;
        message = "Error: at least one inbound (shadowsocks, hysteria2, or vless) must be enabled";
      }
    ];

    boot.kernel.sysctl = {
      "net.ipv4.ip_local_port_range" = lib.mkDefault "1024 65535";
      # enable tcp socket reuse
      "net.ipv4.tcp_timestamps" = lib.mkDefault 1;
      "net.ipv4.tcp_tw_reuse" = lib.mkDefault 1;
      # increase tcp conn limit
      "net.ipv4.tcp_max_syn_backlog" = lib.mkDefault 4096;
      # quicken tcp conn recycle
      "net.netfilter.nf_conntrack_max" = lib.mkDefault 1048576;
      "net.netfilter.nf_conntrack_tcp_timeout_established" = lib.mkDefault 86400;
      "net.netfilter.nf_conntrack_udp_timeout_stream" = lib.mkDefault 60;
      "net.netfilter.nf_conntrack_tcp_timeout_time_wait" = lib.mkDefault 60;
      "net.netfilter.nf_conntrack_tcp_timeout_fin_wait" = lib.mkDefault 60;
      "net.ipv4.tcp_fin_timeout" = lib.mkDefault 30;
      "net.ipv4.tcp_keepalive_time" = lib.mkDefault 1800;
      # for quic-go and high-BDP TCP
      "net.core.rmem_max" = lib.mkDefault 16777216;
      "net.core.wmem_max" = lib.mkDefault 16777216;
      "net.ipv4.tcp_rmem" = lib.mkDefault "4096 131072 16777216";
      "net.ipv4.tcp_wmem" = lib.mkDefault "4096 16384 16777216";
    };

    # default settings
    infra.sing-box.settings = {
      dns = {
        servers = [
          {
            type = "local";
            tag = "local";
          }
          {
            type = "https";
            server = "cloudflare-dns.com";
            domain_resolver = "local";
            tag = "doh";
            detour = "direct";
          }
        ];
        strategy = lib.mkDefault "prefer_ipv6";
      };
      outbounds = [
        {
          type = "direct";
          tag = "direct";
          domain_resolver = "doh";
        }
      ];
      route = {
        rules = lib.mkBefore (
          [
            {
              inbound = cfg.inbounds;
              action = "sniff";
              timeout = "1s";
            }
            {
              protocol = [ "bittorrent" ];
              action = "reject";
            }
            {
              ip_is_private = true;
              action = "reject";
            }
            {
              port = [
                # unencrypted mail
                25
                # smb/netbios
                135
                137
                138
                139
                445
              ];
              action = "reject";
            }
          ]
          ++ lib.optional isWarp {
            # These services are unreachable through WARP on some routes.
            domain_suffix = [
              "archive.org"
              "lit.link"
            ];
            outbound = "direct";
          }
        );
        final = cfg.egress.tag;
      };
      log.level = lib.mkDefault "error";
    };
  };
}
