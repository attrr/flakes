{ ctx, ... }:
let
  acme = ctx.services.acme-dns;
  local-port = 8080;
  local-url = "http://127.0.0.1:${toString local-port}";
in
{
  # acme-dns for DNS-01
  services.acme-dns = {
    enable = true;
    settings = {
      general = {
        # prepend ns. domain to avoid loop
        listen = "[${acme.address}]:53";
        domain = acme.ns-domain;
        nsname = acme.ns-domain;
        nsadmin = acme.ns-admin;
        records = [
          "${acme.ns-domain}. AAAA ${acme.address}"
          "${acme.ns-domain}. NS ${acme.ns-domain}."
        ];
      };
      api = {
        ip = "127.0.0.1";
        port = local-port;
        tls = "none";
        use_header = true;
        header_name = "X-Forwarded-For";
        disable_registration = false;
      };
    };
  };

  # acme-dns 2.0.2 deadlocks if UDP bind fails before the static IPv6 address completes DAD
  systemd.services.acme-dns = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };

  infra.acme = {
    enable = true;
    # use local url to avoid chicken egg problem
    api = local-url;
    certs."${acme.domain}" = { };
  };

  # useACMEHost orders caddy after the cert and reloads it on renewal
  services.caddy = {
    enable = true;
    virtualHosts."${acme.domain}" = {
      listenAddresses = ctx.tailscale.ips;
      useACMEHost = acme.domain;
      extraConfig = ''
        reverse_proxy 127.0.0.1:${toString local-port}
      '';
    };
  };

  # acme-dns runs with DynamicUser, its state lives under /var/lib/private
  infra.restic.backups.acme-dns = {
    sqliteDb = "/var/lib/private/acme-dns/acme-dns.db";
    sqliteBackupDir = "/var/lib/acme-dns-backup";
  };

  networking.firewall.allowedTCPPorts = [ 53 ];
  networking.firewall.allowedUDPPorts = [ 53 ];
}
