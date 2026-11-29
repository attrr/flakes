{
  nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.infra.network.ndpKeepalive;
    in
    {
      options.infra.network.ndpKeepalive = {
        enable = lib.mkEnableOption "periodic IPv6 NDP keepalive to refresh upstream router neighbor entries";
        interval = lib.mkOption {
          type = lib.types.str;
          default = "5min";
          description = "How often to refresh upstream NDP entries (systemd time span).";
        };
      };

      config = lib.mkIf cfg.enable {
        systemd.services.ipv6-ndp-keepalive = {
          description = "Refresh upstream IPv6 NDP entries for global addresses";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          path = [
            pkgs.iproute2
            pkgs.jq
            pkgs.ndisc6
          ];
          serviceConfig = {
            Type = "oneshot";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            CapabilityBoundingSet = [ "CAP_NET_RAW" ];
          };
          script = ''
            set -euo pipefail

            route=$(ip -6 -j route show default | jq -r '.[0] // empty | "\(.dev // "")\t\(.gateway // "")"')
            [ -n "$route" ] || exit 0
            IFS=$'\t' read -r iface gw <<< "$route"
            [ -n "$iface" ] && [ -n "$gw" ] || exit 0

            for src in $(ip -6 -j addr show dev "$iface" scope global -tentative | jq -r '.[].addr_info[].local // empty'); do
              ndisc6 -1 -s "$src" "$gw" "$iface" >/dev/null 2>&1 || true
            done
          '';
        };

        systemd.timers.ipv6-ndp-keepalive = {
          description = "Periodic IPv6 NDP keepalive";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30s";
            OnUnitActiveSec = cfg.interval;
            RandomizedDelaySec = "15s";
          };
        };
      };
    };
}
