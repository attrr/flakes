{
  os =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.infra.scannerBlocklist;
      ifaces = lib.unique ([ "lo" ] ++ cfg.trustedInterfaces);
      ifaceSet = lib.concatMapStringsSep ", " (i: ''"${i}"'') ifaces;
    in
    {
      options.infra.scannerBlocklist = {
        enable = lib.mkEnableOption "nftables blocklist for known scanner IP ranges";
        trustedInterfaces = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Interfaces skipped by the scanner blocklist (merged with firewall trustedInterfaces and lo).";
        };
        tableContent = lib.mkOption {
          type = lib.types.lines;
          internal = true;
          readOnly = true;
          default = ''
            include "${pkgs.scanner-blocklist-nft}"

            chain input {
              type filter hook input priority filter - 10; policy accept;
              iifname { ${ifaceSet} } return
              ct state established,related return
              ip saddr @scanners-v4 drop
              ip6 saddr @scanners-v6 drop
            }
          '';
        };
      };
    };

  nixos =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.infra.scannerBlocklist;
    in
    {
      config = lib.mkIf (cfg.enable && config.networking.nftables.enable) {
        infra.scannerBlocklist.trustedInterfaces = lib.mkBefore config.networking.firewall.trustedInterfaces;

        # LKL defaults to 64 MiB RAM, which OOM-panics when checking the ~43k-line interval set.
        networking.nftables.preCheckRuleset = ''
          export LKL_HIJACK_BOOT_CMDLINE="mem=256M"
        '';

        networking.nftables.tables.scanner-blocklist = {
          family = "inet";
          content = cfg.tableContent;
        };
      };
    };

  finix =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.infra.scannerBlocklist;
    in
    {
      config = lib.mkIf (cfg.enable && config.services.nftables.enable) {
        infra.scannerBlocklist.trustedInterfaces = lib.mkBefore config.services.nftables.trustedInterfaces;

        services.nftables.tables.scanner-blocklist = {
          family = "inet";
          content = cfg.tableContent;
        };
      };
    };
}
