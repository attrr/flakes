{
  pkgs,
  ...
}:
{
  services.sing-box.package = (pkgs.sing-box.override { withNaiveOutbound = false; }).overrideAttrs (
    _finalAttrs: previousAttrs: {
      # system WireGuard unconditionally enables TUN GSO upstream.  yata's TUN
      # driver rejects those vnet-hdr writes with EINVAL, which breaks peer
      # forwarding.  Keep system mode (needed for LAN access), but use normal
      # MTU-sized packets instead.
      postPatch = (previousAttrs.postPatch or "") + ''
        substituteInPlace transport/wireguard/device_system.go \
          --replace-fail 'GSO:            true,' 'GSO:            false,'
      '';
    }
  );
}
