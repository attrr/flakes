{
  boot.loader.grub.enable = false;
  boot.loader.generic-extlinux-compatible.enable = true;
  boot.kernelParams = [ "console=ttyS0,115200n8" ];

  fileSystems."/" = {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
  };

  # no hardware watchdog: with sunxi-wdt at 15s (16s hw) and systemd petting
  # every ~6s the board still reset itself within the hour, twice

  hardware.deviceTree = {
    enable = true;
    name = "allwinner/sun50i-h618-orangepi-zero3.dtb";
  };

  # Single-queue NIC pins hard IRQ to CPU0; steer RX softirqs to CPU1-3 via RPS/RFS
  # and batch NAPI polls to cut end0 hard IRQs and NET_RX softirqs.
  # Match move as well as add: kernel emits add as eth0 before udev renames it to end0.
  boot.kernel.sysctl."net.core.rps_sock_flow_entries" = 32768;
  services.udev.extraRules = ''
    ACTION=="add|move", SUBSYSTEM=="net", KERNEL=="end0", \
      ATTR{queues/rx-0/rps_cpus}="e", \
      ATTR{queues/rx-0/rps_flow_cnt}="32768", \
      ATTR{queues/tx-0/xps_cpus}="f", \
      ATTR{gro_flush_timeout}="100000", \
      ATTR{napi_defer_hard_irqs}="2"
  '';
}
