{
  ctx,
  ...
}:
{
  nix.sshServe = {
    enable = true;
    protocol = "ssh-ng";
    trusted = true;
    keys = ctx.services.nix-builder.authorized-keys;
  };

  services.openssh.settings.AllowUsers = [ "nix-ssh" ];

  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "8G";
    MemoryMax = "9G";
  };
}
