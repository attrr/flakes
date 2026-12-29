{
  module.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.infra.pkt-relay;

      mkFecOptions =
        {
          k,
          r,
          minR,
          adaptiveMinR,
        }:
        {
          k = lib.mkOption {
            type = lib.types.ints.between 1 64;
            default = k;
            description = "Source packets per FEC group.";
          };
          r = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = r;
            description = "Repair packets emitted per full K-packet group (ceiling when adaptive is enabled).";
          };
          minR = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = minR;
            description = "Minimum repair packets for small flushed groups.";
          };
          adaptive = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Dynamically adapt full-group repair count to peer loss feedback (capped at r).";
          };
          adaptiveMinR = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = adaptiveMinR;
            description = "Minimum full-group repair packets when adaptive is enabled.";
          };
          flushMs = lib.mkOption {
            type = lib.types.ints.positive;
            default = 4;
            description = "Early group flush timeout in milliseconds.";
          };
          reorderMs = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 15;
            description = "Receiver-side in-order reassembly timeout in milliseconds (0 disables).";
          };
        };

      mkFecArgs = fec: [
        "-fec-k ${toString fec.k}"
        "-fec-r ${toString fec.r}"
        "-fec-min-r ${toString fec.minR}"
        "-fec-adaptive=${lib.boolToString fec.adaptive}"
        "-fec-adaptive-min-r ${toString fec.adaptiveMinR}"
        "-fec-flush-ms ${toString fec.flushMs}"
        "-fec-reorder-ms ${toString fec.reorderMs}"
      ];

      serverModule = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
          };
          mode = lib.mkOption {
            type = lib.types.enum [
              "icmp"
              "udp-fec"
            ];
            description = "Outer transport mode.";
          };
          listen = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Listen address (IPv4/IPv6 IP for icmp, defaults to 0.0.0.0; host:port for udp-fec, defaults to :<port> dual-stack).";
          };
          port = lib.mkOption {
            type = lib.types.nullOr lib.types.port;
            default = null;
            description = "UDP port for udp-fec mode.";
          };
          openFirewall = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Open UDP firewall port in udp-fec mode.";
          };
          upstream = lib.mkOption {
            type = lib.types.str;
            description = "Local UDP upstream address (e.g. [::1]:47735).";
          };
          pskFile = lib.mkOption {
            type = lib.types.either lib.types.path lib.types.str;
            description = "Path to file containing pre-shared key (>= 16 bytes).";
          };
          maxMbps = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 250;
            description = "Max outer TX rate in Mbps (0 disables).";
          };
          pingPassthrough = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "ICMP mode: rate-limited 1x echo reply for unauthenticated <=64B pings.";
          };
          fec = mkFecOptions {
            k = 32;
            r = 88;
            minR = 7;
            adaptiveMinR = 4;
          };
        };
      };

      clientModule = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
          };
          mode = lib.mkOption {
            type = lib.types.enum [
              "icmp"
              "udp-fec"
            ];
            description = "Outer transport mode.";
          };
          listen = lib.mkOption {
            type = lib.types.str;
            description = "Local UDP listen address (e.g. 127.0.0.1:18501).";
          };
          server = lib.mkOption {
            type = lib.types.str;
            description = "Remote server address (IPv4/IPv6 IP for icmp, host:port for udp-fec).";
          };
          pskFile = lib.mkOption {
            type = lib.types.either lib.types.path lib.types.str;
            description = "Path to file containing pre-shared key (>= 16 bytes).";
          };
          maxMbps = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 80;
            description = "Max outer TX rate in Mbps (0 disables).";
          };
          fec = mkFecOptions {
            k = 8;
            r = 8;
            minR = 4;
            adaptiveMinR = 2;
          };
        };
      };

      enabledServers = lib.filterAttrs (_: s: s.enable) cfg.servers;
      enabledClients = lib.filterAttrs (_: c: c.enable) cfg.clients;
      hasAny = enabledServers != { } || enabledClients != { };
      isV6Addr = addr: addr != null && lib.hasInfix ":" addr;
      hasIcmpV4Server = lib.any (s: s.mode == "icmp" && !(isV6Addr s.listen)) (
        lib.attrValues enabledServers
      );
      hasIcmpV6Server = lib.any (s: s.mode == "icmp" && isV6Addr s.listen) (
        lib.attrValues enabledServers
      );

      mkService =
        {
          unitName,
          description,
          mode,
          pskFile,
          args,
          before ? [ ],
        }:
        lib.nameValuePair unitName {
          inherit description before;
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];

          serviceConfig = {
            ExecStart = lib.concatStringsSep " " (
              [
                (lib.getExe cfg.package)
                "-psk-file %d/psk"
              ]
              ++ args
            );
            LoadCredential = "psk:${toString pskFile}";

            DynamicUser = true;
            Restart = "always";
            RestartSec = "3s";
            MemoryMax = "96M";
            Environment = [ "GOMEMLIMIT=64MiB" ];

            AmbientCapabilities = lib.optional (mode == "icmp") "CAP_NET_RAW";
            CapabilityBoundingSet = if mode == "icmp" then "CAP_NET_RAW" else "";

            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectControlGroups = true;
            ProtectClock = true;
            MemoryDenyWriteExecute = true;
            RestrictSUIDSGID = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
            ];
            RestrictNamespaces = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
            UMask = "0077";
          };
        };

      serverServices = lib.mapAttrs' (
        name: s:
        let
          listenAddr =
            if s.listen != null then
              s.listen
            else if s.port != null then
              ":${toString s.port}"
            else
              "";
        in
        mkService {
          unitName = "pkt-relay-server-${name}";
          description = "pkt-relay server (${name}, ${s.mode})";
          inherit (s) mode pskFile;
          args = [
            "-role server"
            "-mode ${s.mode}"
            "-upstream ${lib.escapeShellArg s.upstream}"
            "-max-mbps ${toString s.maxMbps}"
          ]
          ++ lib.optionals (s.mode == "icmp") (
            lib.optional (s.listen != null) "-listen ${lib.escapeShellArg s.listen}"
            ++ [ "-ping-passthrough=${lib.boolToString s.pingPassthrough}" ]
          )
          ++ lib.optionals (s.mode == "udp-fec") (
            [ "-listen ${lib.escapeShellArg listenAddr}" ] ++ mkFecArgs s.fec
          );
        }
      ) enabledServers;

      clientServices = lib.mapAttrs' (
        name: c:
        mkService {
          unitName = "pkt-relay-client-${name}";
          description = "pkt-relay client (${name}, ${c.mode})";
          inherit (c) mode pskFile;
          before = [
            "${if config.infra.sing-box.enable then config.infra.sing-box.serviceName else "sing-box"}.service"
          ];
          args = [
            "-role client"
            "-mode ${c.mode}"
            "-listen ${lib.escapeShellArg c.listen}"
            "-server ${lib.escapeShellArg c.server}"
            "-max-mbps ${toString c.maxMbps}"
          ]
          ++ lib.optionals (c.mode == "udp-fec") (mkFecArgs c.fec);
        }
      ) enabledClients;
    in
    {
      options.infra.pkt-relay = {
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.pkt-relay;
          description = "The pkt-relay package to use.";
        };

        servers = lib.mkOption {
          type = lib.types.attrsOf serverModule;
          default = { };
          description = "pkt-relay server instances.";
        };

        clients = lib.mkOption {
          type = lib.types.attrsOf clientModule;
          default = { };
          description = "pkt-relay client instances.";
        };
      };

      config = lib.mkIf hasAny {
        assertions = lib.concatLists (
          lib.mapAttrsToList (name: s: [
            {
              assertion = s.mode != "udp-fec" || (s.port != null || s.listen != null);
              message = "infra.pkt-relay.servers.${name}: udp-fec mode requires port or listen";
            }
            {
              assertion = !(s.mode == "udp-fec" && s.openFirewall) || s.port != null;
              message = "infra.pkt-relay.servers.${name}: openFirewall requires port to be set";
            }
          ]) enabledServers
        );

        infra.secrets =
          (lib.mapAttrsToList (name: s: {
            path = s.pskFile;
            restartUnits = [ "pkt-relay-server-${name}.service" ];
          }) enabledServers)
          ++ (lib.mapAttrsToList (name: c: {
            path = c.pskFile;
            restartUnits = [ "pkt-relay-client-${name}.service" ];
          }) enabledClients);

        systemd.services = serverServices // clientServices;

        # Suppress kernel ICMP Echo Replies for the active family so pkt-relay owns it cleanly
        # (normal <=64B pings are still answered via pingPassthrough at 5 pps).
        boot.kernel.sysctl =
          lib.optionalAttrs hasIcmpV4Server {
            "net.ipv4.icmp_echo_ignore_all" = lib.mkDefault 1;
          }
          // lib.optionalAttrs hasIcmpV6Server {
            "net.ipv6.icmp.echo_ignore_all" = lib.mkDefault 1;
          };

        networking.firewall = {
          allowPing = lib.mkIf (hasIcmpV4Server || hasIcmpV6Server) (lib.mkDefault true);
          allowedUDPPorts = lib.concatLists (
            lib.mapAttrsToList (
              _: s: lib.optional (s.mode == "udp-fec" && s.openFirewall && s.port != null) s.port
            ) enabledServers
          );
        };
      };
    };

  ctx.nixos =
    { ctx, lib, ... }:
    let
      pr =
        ctx.services.pkt-relay or {
          servers = { };
          clients = { };
        };
      mapFec =
        x:
        lib.optionalAttrs (x ? fec && x.fec != null) {
          fec = {
            k = lib.mkDefault x.fec.k;
            r = lib.mkDefault x.fec.r;
            minR = lib.mkDefault x.fec.min-r;
            flushMs = lib.mkDefault x.fec.flush-ms;
            reorderMs = lib.mkDefault x.fec.reorder-ms;
          }
          // lib.optionalAttrs (x.fec ? adaptive) {
            adaptive = lib.mkDefault x.fec.adaptive;
          }
          // lib.optionalAttrs (x.fec ? adaptive-min-r) {
            adaptiveMinR = lib.mkDefault x.fec.adaptive-min-r;
          };
        };
    in
    {
      infra.pkt-relay = {
        servers = lib.mapAttrs (
          _: s:
          {
            enable = lib.mkDefault true;
            mode = lib.mkDefault s.mode;
            upstream = lib.mkDefault s.upstream;
            pskFile = lib.mkDefault s.psk.path;
            maxMbps = lib.mkDefault s.max-mbps;
            pingPassthrough = lib.mkDefault (s.ping-passthrough or true);
          }
          // lib.optionalAttrs ((s.port or null) != null) { port = lib.mkDefault s.port; }
          // lib.optionalAttrs ((s.listen or null) != null) { listen = lib.mkDefault s.listen; }
          // mapFec s
        ) (pr.servers or { });

        clients = lib.mapAttrs (
          _: c:
          {
            enable = lib.mkDefault true;
            mode = lib.mkDefault c.mode;
            listen = lib.mkDefault c.listen;
            server = lib.mkDefault c.server;
            pskFile = lib.mkDefault c.psk.path;
            maxMbps = lib.mkDefault c.max-mbps;
          }
          // mapFec c
        ) (pr.clients or { });
      };
    };
}
