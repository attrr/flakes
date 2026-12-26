# option modules, inert until enabled; opinionated config lives in ./profiles
{
  common = [
    ./services/htop
    ./services/secrets
    ./services/unfree
  ];

  os = [
    ./network
    ./services/nano-exporter
    ./services/scanner-blocklist
    ./services/sing-box
    ./services/ssh
    ./services/telemetry
    ./services/tunnelbroker
    ./services/usque
  ];

  nixos = [
    ./disko
    ./services/acme
    ./services/alerts
    ./services/caddy
    ./services/containers
    ./services/knot
    ./services/nix
    ./services/openbao
    ./services/pkt-relay
    ./services/pooper-scooper
    ./services/quadlet
    ./services/restic
    ./services/serial
    ./services/tailscale
    ./services/tgu
  ];

  finix = [
    ./finix/base.nix
    ./finix/compat.nix
    ./finix/container.nix
    ./finix/services/openssh.nix
    ./finix/services/sing-box.nix
    ./finix/services/sops.nix
  ];

  homeManager = [
    ./home/dconf
    ./home/ssh
    ./home/xdg-mime
  ];
}
