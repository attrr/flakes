/*
  Pixel 4 (flame): modules/hardware/google-flame. To (re)flash it as flame,
  with its identity from ctx vars:
  - nix run .\#bootstrap.images.flame     (writes ./flame.img, contains flame's private keys)
  - fastboot flash userdata flame.img
  Reachable over USB (NCM) at 172.16.42.1
*/
{
  ctx,
  self,
  ...
}:
{
  imports = [
    self.modules.nixos.base
    "${self}/modules/hardware/google-flame"
    "${self}/modules/hardware/google-flame/debug.nix"
    ./phosh.nix
  ];

  nixpkgs.allowUnfree = {
    enable = true;
    names = [ "firmware-google-flame" ];
  };

  system.stateVersion = "26.05";

  # a generation's kernel and initrd are 70-80M of the 511M ESP, and a
  # deploy adds one before the oldest goes
  boot.loader.systemd-boot.configurationLimit = 4;

  services.openssh = {
    enable = true;
    ports = ctx.ssh.ports;
    users.foo.authorizedKeys = ctx.ssh.auth-keys;
    lockRootLogin = true;
  };

  # USB gadget, as pmOS sets it up (its VID:PID)
  systemd.services.usb-gadget = {
    description = "USB network gadget";
    wantedBy = [ "multi-user.target" ];
    requires = [ "sys-kernel-config.mount" ];
    after = [ "sys-kernel-config.mount" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      g=/sys/kernel/config/usb_gadget/g1
      # configfs attribute files report st_size=PAGE_SIZE even when empty; check contents instead of -s.
      if [ -n "$(tr -d '[:space:]' < "$g/UDC" 2>/dev/null || true)" ]; then
        exit 0
      fi
      mkdir -p "$g/strings/0x409" "$g/functions/ncm.usb0" "$g/configs/c.1"
      echo 0x18d1 > "$g/idVendor"
      echo 0x4ee3 > "$g/idProduct"
      echo NixOS > "$g/strings/0x409/manufacturer"
      echo flame > "$g/strings/0x409/product"
      ln -sfn "$g/functions/ncm.usb0" "$g/configs/c.1/ncm.usb0"
      udc=$(ls /sys/class/udc 2>/dev/null | head -n1 || true)
      if [ -n "$udc" ]; then
        echo "$udc" > "$g/UDC"
      fi
    '';
  };

  networking.useNetworkd = true;
  systemd.network.networks."10-usb" = {
    matchConfig.Name = "usb0";
    address = [ "172.16.42.1/24" ];
    networkConfig.DHCPServer = true;
    linkConfig.RequiredForOnline = "no";
  };
  networking.firewall.interfaces.usb0.allowedUDPPorts = [ 67 ];
  # NetworkManager comes with phosh; usb0 stays networkd's
  networking.networkmanager.unmanaged = [ "usb0" ];
  security.sudo.wheelNeedsPassword = false;
}
