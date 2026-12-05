{ config, lib, ... }:
let
  cfg = config.infra.sing-box.vless;
in
{
  options.infra.sing-box.vless = {
    enable = lib.mkEnableOption "vless inbound";
    tag = lib.mkOption {
      type = lib.types.str;
      default = "vls";
      description = "vless inbound tag";
    };

    listen = lib.mkOption {
      type = lib.types.str;
      default = "::";
      description = "address vless listens on";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 443;
      description = "port vless listened to";
    };
    serverName = lib.mkOption {
      type = lib.types.str;
      default = "nodejs.org";
      description = "vless target server name";
    };

    uuidPath = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        path to the file containing the VLESS UUID.
        generate via: `sing-box generate uuid`
      '';
    };
    privateKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        path to the file containing the REALITY private key (base64 string).
        generate a keypair via: `sing-box generate reality-keypair`
      '';
    };
    shortIdPath = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        path to the file containing the REALITY short ID.
        generate an 8-byte hex string via: `sing-box generate rand --hex 8`
      '';
    };
    brutal = {
      enable = lib.mkEnableOption "TCP Brutal congestion control for vless inbound";
      upMbps = lib.mkOption {
        type = lib.types.int;
        default = 100;
        description = "Upload bandwidth limit in Mbps.";
      };
      downMbps = lib.mkOption {
        type = lib.types.int;
        default = 100;
        description = "Download bandwidth limit in Mbps.";
      };
    };
  };

  config = lib.mkIf (config.infra.sing-box.enable && cfg.enable) {
    assertions = [
      {
        assertion = cfg.enable -> (cfg.uuidPath != "" && cfg.privateKey != "" && cfg.shortIdPath != "");
        message = "Error: vless is enabled, but a required field (uuidPath, privateKey, or shortIdPath) is missing";
      }
    ];

    infra.sing-box = {
      secrets = [
        cfg.privateKey
        cfg.shortIdPath
        cfg.uuidPath
      ];
      tcpPorts = [ cfg.port ];
      inbounds = [ cfg.tag ];
    };
    infra.sing-box.settings.inbounds = [
      {
        type = "vless";
        tag = cfg.tag;
        listen = cfg.listen;
        listen_port = cfg.port;
        tcp_fast_open = true;
        multiplex = lib.mkIf cfg.brutal.enable {
          enabled = true;
          brutal = {
            enabled = true;
            up_mbps = cfg.brutal.upMbps;
            down_mbps = cfg.brutal.downMbps;
          };
        };
        users = [
          {
            uuid._secret = cfg.uuidPath;
            flow = "xtls-rprx-vision";
          }
        ];
        tls = {
          enabled = true;
          server_name = cfg.serverName;
          reality = {
            enabled = true;
            handshake = {
              server = cfg.serverName;
              server_port = 443;
            };
            private_key._secret = cfg.privateKey;
            short_id = [
              { _secret = cfg.shortIdPath; }
            ];
          };
        };
      }
    ];
  };
}
