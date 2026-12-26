{
  ctx,
  registry,
  ...
}:
let
  wg = ctx.services.wireguard;
in
{
  # get hostname wildcard certs
  infra.acme = {
    enable = true;
    api = registry.acme-dns.url;
    certs."${ctx.metadata.fqdn}" = {
      domain = ctx.metadata.fqdn;
      extraDomainNames = [
        "*.${ctx.metadata.fqdn}"
      ];
      extraLegoFlags = [
        "--dns.resolvers=${wg.ipv4}:53"
      ];
    };
  };

  services.caddy =
    let
      # the *.fqdn cert; useACMEHost orders caddy after it and reloads it on renewal
      useACMEHost = ctx.metadata.fqdn;
      # external_ui is served from /nix/store (mtime = 1970-01-01 00:00:01), so
      # Go's http.FileServer emits a bogus Last-Modified that triggers multi-year
      # heuristic caching and false 304 Not Modified across metacubexd upgrades.
      mkProxy = upstream: {
        inherit useACMEHost;
        extraConfig = ''
          reverse_proxy ${upstream} {
            header_up -If-Modified-Since
            header_down -Last-Modified
          }
        '';
      };
    in
    {
      enable = true;
      # Disable HTTP/3 so caddy doesn't bind wildcard UDP *:443 and break TPROXY QUIC replies
      globalConfig = ''
        servers {
          protocols h1 h2
        }
      '';
      virtualHosts."loadbalance.${ctx.metadata.fqdn}" = mkProxy "127.0.0.1:9090";
      virtualHosts."sing-box.${ctx.metadata.fqdn}" = mkProxy "127.0.0.1:9091";
    };
}
