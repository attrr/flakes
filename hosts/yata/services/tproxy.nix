{
  config,
  ctx,
  lib,
  ...
}:
let
  cfg = config.yata.tproxy;
  wg = ctx.services.wireguard;

  split = lib.partition (lib.hasInfix ":") wg.subnets;
  subnet4 = split.wrong;
  subnet6 = split.right;
in
{
  options.yata.tproxy = {
    enable = lib.mkEnableOption "kernel WireGuard to TPROXY forwarding";
    port = lib.mkOption {
      type = lib.types.port;
      default = 7895;
    };
    mark = lib.mkOption {
      type = lib.types.int;
      default = 1;
    };
    table = lib.mkOption {
      type = lib.types.int;
      default = 100;
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelModules = [ "nft_tproxy" ];

    networking.wireguard.interfaces.wg0 = {
      ips = wg.addresses;
      listenPort = 51820;
      mtu = 1420;
      privateKeyFile = wg.private-key.path;
      peers = map (peer: {
        allowedIPs = peer.addresses;
        publicKey = peer.public-key;
        presharedKeyFile = peer.pre-shared-key.path;
      }) wg.peers;
    };

    networking.firewall = {
      trustedInterfaces = [ "wg0" ];
      allowedUDPPorts = [ 51820 ];
    };

    systemd.network.networks."05-tproxy-lo" = {
      matchConfig.Name = "lo";
      routingPolicyRules = [
        {
          # Must precede Tailscale's table 52 rule (priority 5270) so marked TPROXY packets reach lo
          Priority = 100;
          FirewallMark = cfg.mark;
          Table = cfg.table;
          Family = "both";
        }
      ];
      routes = [
        {
          Destination = "0.0.0.0/0";
          Type = "local";
          Table = cfg.table;
        }
        {
          Destination = "::/0";
          Type = "local";
          Table = cfg.table;
        }
      ];
    };

    networking.nftables.tables.wg-tproxy = {
      family = "inet";
      content = ''
        # Skip conntrack for inner wg0 traffic (avoids duplicate CT entries alongside proxy egress).
        chain raw_prerouting {
          type filter hook prerouting priority raw; policy accept;
          iifname "wg0" notrack
        }

        chain raw_output {
          type filter hook output priority raw; policy accept;
          oifname "wg0" notrack
        }

        chain prerouting {
          # Run after nixos-fw rpfilter (mangle + 10) so fwmark doesn't trip fib saddr.mark
          type filter hook prerouting priority mangle + 20; policy accept;
          iifname != "wg0" return
          fib daddr type local return
          ${lib.optionalString (subnet4 != [ ]) "ip daddr { ${lib.concatStringsSep ", " subnet4} } return"}
          ${lib.optionalString (subnet6 != [ ]) "ip6 daddr { ${lib.concatStringsSep ", " subnet6} } return"}
          meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to :${toString cfg.port} meta mark set ${toString cfg.mark} accept
          meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to :${toString cfg.port} meta mark set ${toString cfg.mark} accept
        }

        # Fail-closed: never forward non-TCP/UDP or unmatched wg0 traffic out end0
        chain forward {
          type filter hook forward priority filter; policy accept;
          iifname "wg0" oifname "wg0" accept
          iifname "wg0" drop
        }
      '';
    };
  };
}
