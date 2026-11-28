{
  config,
  lib,
  ...
}:
let
  cfg = config.infra.sing-box;
  isWarp = builtins.elem cfg.egress.type [
    "usque"
    "warp-svc"
  ];
in
{
  config = lib.mkIf cfg.enable {
    infra.sing-box.settings.route = {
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
  };
}
