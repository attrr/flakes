{
  config,
  lib,
  ...
}:
let
  root = config.infra.sing-box;
  cfg = root.egress.usque;
  socksAddr = "127.0.0.1";
  socksPort = cfg.port;
in
{
  options.infra.sing-box.egress.usque = {
    port = lib.mkOption {
      type = lib.types.port;
      default = 1080;
      description = "Local SOCKS5 port usque listens on (consumed by sing-box as egress).";
    };

    ipv6 = lib.mkEnableOption "use IPv6 for MASQUE connection";

    http2 = lib.mkEnableOption "use HTTP/2 over TCP+TLS instead of HTTP/3 over QUIC";
  };

  config = lib.mkIf (root.enable && root.egress.type == "usque") {
    infra.sing-box.settings.outbounds = lib.mkAfter [
      {
        type = "socks";
        tag = "warp";
        server = socksAddr;
        server_port = socksPort;
        version = "5";
      }
    ];

    services.usque = {
      enable = true;
      inherit (cfg) port ipv6 http2;
    };
  };
}
