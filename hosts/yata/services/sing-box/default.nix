{
  lib,
  ...
}:
{
  imports = [
    ./main.nix
    ./outbounds.nix
    ./logic.nix
  ];

  options.yata.sing-box.tags = lib.mkOption {
    description = "outbound tags per groups";
    internal = true;
    type = lib.types.submodule {
      freeformType = lib.types.attrsOf (lib.types.listOf lib.types.str);
      options = {
        shadowsocks = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
        hysteria2 = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
        vless = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };
    };
  };

  config = {
    services.sing-box.enable = true;

    systemd.services.sing-box = {
      after = [ "wireguard-wg0.service" ];
      wants = [ "wireguard-wg0.service" ];
    };
  };
}
