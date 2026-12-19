let
  mkTableContent =
    {
      lib,
      pkgs,
      trustedInterfaces,
    }:
    let
      ifaces = lib.unique ([ "lo" ] ++ trustedInterfaces);
      ifaceSet = lib.concatMapStringsSep ", " (i: ''"${i}"'') ifaces;
    in
    ''
      include "${pkgs.scanner-blocklist-nft}"

      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname { ${ifaceSet} } return
        ct state established,related return
        ip saddr @scanners-v4 drop
        ip6 saddr @scanners-v6 drop
      }
    '';
in
{
  os =
    { lib, ... }:
    {
      options.infra.scannerBlocklist = {
        enable = lib.mkEnableOption "nftables blocklist for known scanner IP ranges";
        trustedInterfaces = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Additional interfaces skipped by the scanner blocklist (merged with firewall trustedInterfaces and lo).";
        };
      };
    };

  nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.infra.scannerBlocklist;
    in
    {
      config = lib.mkIf (cfg.enable && config.networking.nftables.enable) {
        # LKL defaults to 64 MiB RAM, which OOM-panics when checking the ~43k-line interval set.
        networking.nftables.preCheckRuleset = ''
          export LKL_HIJACK_BOOT_CMDLINE="mem=256M"
        '';

        networking.nftables.tables.scanner-blocklist = {
          family = "inet";
          content = mkTableContent {
            inherit lib pkgs;
            trustedInterfaces = config.networking.firewall.trustedInterfaces ++ cfg.trustedInterfaces;
          };
        };
      };
    };

  finix =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.infra.scannerBlocklist;
    in
    {
      config = lib.mkIf (cfg.enable && config.services.nftables.enable) {
        services.nftables.tables.scanner-blocklist = {
          family = "inet";
          content = mkTableContent {
            inherit lib pkgs;
            trustedInterfaces = config.services.nftables.trustedInterfaces ++ cfg.trustedInterfaces;
          };
        };
      };
    };
}
