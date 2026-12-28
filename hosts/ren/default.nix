{ ctx, ... }:
{
  imports = [
    ./acme-dns.nix
    ./ntfy.nix
  ];

  # for services under ren's own name, like ntfy
  infra.acme.certs."${ctx.metadata.fqdn}" = {
    domain = ctx.metadata.fqdn;
    extraDomainNames = [
      "*.${ctx.metadata.fqdn}"
    ];
  };
}
