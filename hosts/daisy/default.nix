{
  ctx,
  registry,
  ...
}:
{
  imports = [
    ./forgejo.nix
    ./observability
  ];

  infra.acme = {
    enable = true;
    api = registry.acme-dns.url;
    certs."${ctx.metadata.fqdn}".extraDomainNames = [
      "*.${ctx.metadata.fqdn}"
    ];
  };

  nix = {
    sshServe = {
      enable = true;
      protocol = "ssh-ng";
      trusted = true;
      keys = ctx.services.nix-builder.authorized-keys;
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
      persistent = true;
      randomizedDelaySec = "1h";
    };
    settings = {
      min-free = 5 * 1024 * 1024 * 1024;
      max-free = 15 * 1024 * 1024 * 1024;
    };
    daemonCPUSchedPolicy = "idle";
    daemonIOSchedClass = "idle";
  };

  services.openssh.settings.AllowUsers = [ "nix-ssh" ];
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "8G";
    MemoryMax = "9G";
  };
}
