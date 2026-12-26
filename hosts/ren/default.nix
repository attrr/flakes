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

  # acme-dns runs with DynamicUser, its state lives under /var/lib/private
  infra.restic.backups.acme-dns = {
    sqliteDb = "/var/lib/private/acme-dns/acme-dns.db";
    sqliteBackupDir = "/var/lib/acme-dns-backup";
  };
}
