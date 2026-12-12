{
  config,
  finix,
  inputs,
  lib,
  pkgs,
  ...
}:
{
  options.infra.finix.legacyInotify = lib.mkEnableOption "strip IN_MASK_CREATE from finit for kernels older than Linux 4.18 (e.g. OpenVZ 7 / 3.10)";

  imports = [
    finix.nixosModules.default
    finix.nixosModules.bash
    finix.nixosModules.sudo
    finix.nixosModules.ifupdown-ng
    finix.nixosModules.openssh
    finix.nixosModules.cron
    finix.nixosModules.nftables
    finix.nixosModules.nix-collect-garbage
    finix.nixosModules.nix-daemon
    finix.nixosModules.sysklogd
    "${inputs.nixpkgs}/nixos/modules/misc/nixpkgs.nix"
    "${inputs.nixpkgs}/nixos/modules/programs/htop.nix"
  ];

  disabledModules = [
    # Conflicts with nixpkgs' `misc/nixpkgs.nix` (both declare `nixpkgs.pkgs`).
    "${finix}/modules/nixpkgs"
    "${inputs.nixpkgs}/nixos/modules/misc/assertions.nix"
  ];

  config = lib.mkMerge [
    {
      finit.package = lib.mkIf config.infra.finix.legacyInotify (
        lib.mkDefault (
          pkgs.finit.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/iwatch.h \
                --replace-fail ' | IN_MASK_CREATE' ""
            '';
          })
        )
      );
      # Ensure `/run/secrets` and `/run/wrappers` exist before runlevel 2 services start.
      finit.tasks.tmpfiles-setup.runlevel = "S";
    }
    (lib.mkIf config.programs.ifupdown-ng.enable {
      finit.tmpfiles.rules = [ "d /run/network 0755 - -" ];
    })
  ];
}
