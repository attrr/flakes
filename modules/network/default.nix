{
  includes = [
    ./static.nix
    ./dhcp.nix
    ./ndp-keepalive.nix
  ];

  module =
    { lib, ... }:
    let
      stackType = lib.types.submodule {
        options = {
          addresses = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "CIDR addresses, e.g. \"192.0.2.1/24\".";
          };
          gateway = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
          };
        };
      };
    in
    {
      options.infra.network = {
        topology = lib.mkOption {
          type = lib.types.nullOr (
            lib.types.enum [
              "static"
              "dhcp"
            ]
          );
          default = null;
        };
        interface = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        ipv4 = lib.mkOption {
          type = stackType;
          default = { };
        };
        ipv6 = lib.mkOption {
          type = stackType;
          default = { };
        };
      };
    };

  ctx =
    { ctx, lib, ... }:
    {
      infra.network = {
        interface = lib.mkIf (ctx.network.interface != null) (lib.mkDefault ctx.network.interface);
        ipv4 = {
          addresses = lib.mkDefault ctx.network.ipv4.cidr;
          gateway = lib.mkDefault ctx.network.ipv4.gateway;
        };
        ipv6 = lib.mkIf (!ctx.network.ipv6.tunnel.enable) {
          addresses = lib.mkDefault ctx.network.ipv6.cidr;
          gateway = lib.mkDefault ctx.network.ipv6.gateway;
        };
      };
    };
}
