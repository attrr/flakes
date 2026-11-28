{
  config,
  helpers,
  lib,
  ...
}:
let
  root = config.infra.sing-box;
  cfg = root.egress.wireguard;
  peer = cfg.peer;
  active = root.enable && root.egress.type == "wireguard";
  useVpnDns = root.egress.dns == "egress" && cfg.dns != null;
  unitName = "50-${cfg.interface}";

  firstAddr =
    pred:
    let
      matches = builtins.filter pred cfg.addresses;
    in
    if matches == [ ] then null else (helpers.network.parseCidr (builtins.head matches)).address;

  families = [
    {
      address = firstAddr helpers.network.isIPv4;
      hostPrefix = 32;
      defaultRoute = "0.0.0.0/0";
      bindAttr = "inet4_bind_address";
      dnsStrategy = "ipv4_only";
      dohServer = "1.1.1.1";
    }
    {
      address = firstAddr helpers.network.isIPv6;
      hostPrefix = 128;
      defaultRoute = "::/0";
      bindAttr = "inet6_bind_address";
      dnsStrategy = "ipv6_only";
      dohServer = "2606:4700:4700::1111";
    }
  ];

  enabledFamilies = builtins.filter (f: f.address != null) families;
  missingFamilies = builtins.filter (f: f.address == null) families;
  keyPaths = [
    cfg.privateKeyPath
  ]
  ++ lib.optional (peer.presharedKeyPath != null) peer.presharedKeyPath;
in
{
  options.infra.sing-box.egress.wireguard = {
    interface = lib.mkOption {
      type = lib.types.str;
      default = "wg-out";
      description = "Kernel WireGuard interface name managed by systemd-networkd.";
    };

    table = lib.mkOption {
      type = lib.types.int;
      default = 51820;
      description = "Dedicated policy-routing table for WireGuard egress (never modifies main).";
    };

    addresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Local WireGuard interface CIDRs.";
    };

    mtu = lib.mkOption {
      type = lib.types.int;
      default = 1420;
    };

    privateKeyPath = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Host path to the WireGuard private key (read by systemd-networkd, never mounted into sing-box).";
    };

    peer = {
      publicKey = lib.mkOption {
        type = lib.types.str;
        default = "";
      };

      presharedKeyPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
      };

      endpoint = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Remote WireGuard peer endpoint (host:port or [ipv6]:port).";
      };

      persistentKeepalive = lib.mkOption {
        type = lib.types.int;
        default = 25;
      };
    };

    dns = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional VPN-side DNS server IP (UDP/53 via the tunnel when egress.dns == \"egress\").";
    };
  };

  config = lib.mkIf active {
    assertions = [
      {
        assertion = config.networking.useNetworkd;
        message = "infra.sing-box.egress.wireguard requires networking.useNetworkd = true.";
      }
      {
        assertion = !config.networking.firewall.enable || config.networking.nftables.enable;
        message = "infra.sing-box.egress.wireguard requires networking.nftables.enable when the firewall is enabled.";
      }
      {
        assertion = cfg.addresses != [ ];
        message = "infra.sing-box.egress.wireguard.addresses must not be empty.";
      }
      {
        assertion = cfg.privateKeyPath != "" && peer.publicKey != "" && peer.endpoint != "";
        message = "infra.sing-box.egress.wireguard requires privateKeyPath, peer.publicKey, and peer.endpoint.";
      }
    ];

    # Keys stay on the host for systemd-networkd and are excluded from
    # infra.sing-box.secrets so containers.sing-box never mounts them.
    infra.secrets = map (path: {
      inherit path;
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    }) keyPaths;

    systemd.network = {
      netdevs.${unitName} = {
        netdevConfig = {
          Name = cfg.interface;
          Kind = "wireguard";
          MTUBytes = toString cfg.mtu;
        };
        wireguardConfig = {
          PrivateKeyFile = cfg.privateKeyPath;
          RouteTable = "off";
        };
        wireguardPeers = [
          (
            {
              PublicKey = peer.publicKey;
              Endpoint = peer.endpoint;
              AllowedIPs = map (f: f.defaultRoute) enabledFamilies;
              PersistentKeepalive = peer.persistentKeepalive;
            }
            // lib.optionalAttrs (peer.presharedKeyPath != null) {
              PresharedKeyFile = peer.presharedKeyPath;
            }
          )
        ];
      };

      networks.${unitName} = {
        matchConfig.Name = cfg.interface;
        address = cfg.addresses;
        linkConfig.RequiredForOnline = "no";
        networkConfig.ConfigureWithoutCarrier = true;
        routes = map (f: {
          Destination = f.defaultRoute;
          Table = cfg.table;
        }) enabledFamilies;
        routingPolicyRules = map (f: {
          From = "${f.address}/${toString f.hostPrefix}";
          Table = cfg.table;
          Priority = 1000;
        }) enabledFamilies;
      };
    };

    # Return packets arrive via wg-out while `main` routes remote IPs out the
    # physical NIC; exempt the authenticated WireGuard link so strict rpfilter
    # stays intact on other interfaces and IPv4-over-WG works on IPv6-only hosts.
    networking.firewall.extraReversePathFilterRules = ''
      iifname "${cfg.interface}" accept
    '';

    systemd.services.${root.serviceName}.after = [ "systemd-networkd.service" ];

    infra.sing-box = {
      egress = {
        dnsTag = lib.mkIf useVpnDns "vpn-dns";
        dohServer = lib.mkIf (enabledFamilies != [ ]) (builtins.head enabledFamilies).dohServer;
      };

      settings = {
        outbounds = lib.mkAfter [
          (
            {
              type = "direct";
              tag = "wireguard";
            }
            // builtins.listToAttrs (map (f: lib.nameValuePair f.bindAttr f.address) enabledFamilies)
          )
        ];

        dns = {
          servers = lib.mkIf useVpnDns (
            lib.mkAfter [
              {
                type = "udp";
                server = cfg.dns;
                tag = "vpn-dns";
                detour = "wireguard";
              }
            ]
          );
          strategy =
            lib.mkIf (builtins.length enabledFamilies == 1)
              (builtins.head enabledFamilies).dnsStrategy;
        };

        # On single-stack tunnels, reject literal IPs of the missing family
        # after host `direct` rules so they cannot bypass bind_address via main.
        route.rules = lib.mkAfter (
          map (f: {
            ip_cidr = [ f.defaultRoute ];
            action = "reject";
          }) missingFamilies
        );
      };
    };
  };
}
