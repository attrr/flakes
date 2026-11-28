{
  common =
    { config, lib, ... }:
    let
      root = config.infra.sing-box;
      cfg = root.egress;
      useEgressDns = cfg.type != "direct" && cfg.dns == "egress";
      egressTags = {
        direct = "direct";
        usque = "warp";
        warp-svc = "warp";
        wireguard = "wireguard";
      };
    in
    {
      imports = [ ./usque.nix ];

      options.infra.sing-box.egress = {
        type = lib.mkOption {
          type = lib.types.enum [
            "direct"
            "usque"
            "warp-svc"
            "wireguard"
          ];
          default = "direct";
          description = "Egress mode for traffic leaving this sing-box instance.";
        };

        dns = lib.mkOption {
          type = lib.types.enum [
            "direct"
            "egress"
          ];
          default = if cfg.type == "wireguard" then "egress" else "direct";
          description = "Whether DNS queries resolve directly from the host or through the configured egress.";
        };

        # internal only
        tag = lib.mkOption {
          type = lib.types.str;
          default = egressTags.${cfg.type};
          readOnly = true;
          internal = true;
        };

        dnsTag = lib.mkOption {
          type = lib.types.str;
          default = if useEgressDns then "doh-egress" else "doh";
          internal = true;
        };

        dohServer = lib.mkOption {
          type = lib.types.str;
          default = "1.1.1.1";
          internal = true;
        };
      };

      config = lib.mkIf root.enable {
        infra.sing-box.settings = {
          dns = {
            servers = lib.mkIf (useEgressDns && cfg.dnsTag == "doh-egress") (
              lib.mkAfter [
                {
                  # Literal Anycast IP avoids bootstrap DNS loops and lands on the PoP
                  # closest to the VPN/egress region.
                  type = "https";
                  server = cfg.dohServer;
                  tag = "doh-egress";
                  detour = cfg.tag;
                }
              ]
            );
            final = lib.mkDefault cfg.dnsTag;
          };
          route.default_domain_resolver = lib.mkDefault cfg.dnsTag;
        };
      };
    };

  nixos = {
    imports = [
      ./warp-svc.nix
      ./wireguard.nix
    ];
  };

  finix =
    { config, lib, ... }:
    let
      root = config.infra.sing-box;
    in
    {
      config = lib.mkIf root.enable {
        assertions = [
          {
            assertion =
              !(builtins.elem root.egress.type [
                "warp-svc"
                "wireguard"
              ]);
            message = "infra.sing-box.egress.type = \"${root.egress.type}\" is only supported on NixOS.";
          }
        ];
      };
    };
}
