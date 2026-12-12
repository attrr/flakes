{ config, lib, ... }:
{
  options.boot.isContainer = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Whether this finix system runs inside a container (no kernel, initrd, or host mounts).";
  };

  config = lib.mkIf config.boot.isContainer {
    boot.kernel.enable = lib.mkDefault false;
    boot.initrd.enable = lib.mkDefault false;
    boot.bootspec.enable = lib.mkDefault false;
    boot.kernel.sysctl = lib.mkForce { };
    boot.supportedFilesystems.fuse.enable = lib.mkDefault false;

    programs.modprobe.enable = lib.mkDefault false;
    hardware.console.enable = lib.mkDefault false;

    # Avoid writing `/run/wrappers` tmpfs (from `security/wrappers`) into `/etc/fstab`,
    # which would collide with container SUID wrapper symlinks and fail without CAP_SYS_ADMIN.
    fileSystems = lib.mkForce { };

    # Satisfy finit's non-empty ttys assertion without spawning a getty in containers.
    finit.ttys.console = lib.mkDefault {
      enable = false;
      device = "@console";
    };
    finit.tasks.remount-nix-store.enable = lib.mkDefault false;
    finit.tasks.ctrl-alt-del.enable = lib.mkDefault false;
    finit.tasks.sysctl.enable = lib.mkDefault false;
  };
}
