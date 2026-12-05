{ config, lib, ... }:
let
  cfg = config.infra.sing-box.shadowsocks;
in
{
  options.infra.sing-box.shadowsocks = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "enable shadowsocks inbound";
    };
    tag = lib.mkOption {
      type = lib.types.str;
      default = "ss";
      description = "shadowsocks inbound tag";
    };

    listen = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = "address shadowsocks listens on";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 1089;
      description = "port shadowsocks listened to, ipv4 only";
    };
    passwordPath = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Path to the file containing the Shadowsocks password.";
    };
    brutal = {
      enable = lib.mkEnableOption "TCP Brutal congestion control for shadowsocks inbound";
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
        assertion = cfg.enable -> (cfg.passwordPath != "");
        message = "Error: shadowsocks is enable, but passwordPath is missing";
      }
    ];

    infra.sing-box = {
      secrets = [ cfg.passwordPath ];
      tcpPorts = [ cfg.port ];
      udpPorts = [ cfg.port ];
      inbounds = [ cfg.tag ];
    };
    infra.sing-box.settings.inbounds = [
      {
        type = "shadowsocks";
        tag = cfg.tag;
        method = "2022-blake3-aes-128-gcm";
        password._secret = cfg.passwordPath;
        listen = cfg.listen;
        listen_port = cfg.port;
        multiplex = {
          enabled = true;
          brutal = lib.mkIf cfg.brutal.enable {
            enabled = true;
            up_mbps = cfg.brutal.upMbps;
            down_mbps = cfg.brutal.downMbps;
          };
        };
      }
    ];
  };
}
