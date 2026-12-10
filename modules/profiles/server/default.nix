{
  includes = [ ../base ];

  module.os =
    { pkgs, ... }:
    {
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "ff" ''
          [ -n "''${1-}" ] || exit 1
          if [ -d "$1" ]; then
            f=$(CDPATH= cd -- "$1" && pwd -P) || exit 1
          else
            dir=$(CDPATH= cd -- "$(dirname -- "$1")" 2>/dev/null && pwd -P) || exit 1
            f="''${dir%/}/$(basename -- "$1")"
          fi
          printf '\033]52;e;+term-find-file "%s" "%s"\033\\' "$f" "''${USER:-$(id -un)}@$(hostname -s)"
        '')
      ];
    };

  module.nixos =
    {
      config,
      lib,
      modulesPath,
      pkgs,
      ...
    }:
    {
      imports = [
        (modulesPath + "/profiles/minimal.nix")
        (modulesPath + "/profiles/headless.nix")
        ./lowend.nix
      ];

      boot.kernel.sysctl = lib.mkIf (!config.boot.isContainer) {
        # BBR pacing on unshaped VPS links performs better with fq than cake
        "net.core.default_qdisc" = lib.mkOverride 900 "fq";
      };

      services.journald.settings.Journal = lib.mkDefault {
        Storage = "persistent";
        SystemMaxUse = "100M";
        SystemMaxFileSize = "10M";
        MaxRetentionSec = "2week";
      };
      zramSwap = {
        enable = lib.mkDefault true;
        algorithm = "zstd";
      };

      system.disableInstallerTools = lib.mkDefault true;
      fonts.fontconfig.enable = lib.mkDefault false;
      i18n.supportedLocales = lib.mkDefault [
        "C.UTF-8/UTF-8"
        "en_US.UTF-8/UTF-8"
      ];

      nixpkgs.flake = {
        setFlakeRegistry = lib.mkDefault false;
        setNixPath = lib.mkDefault false;
      };
      nix.gc = {
        automatic = lib.mkDefault true;
        dates = lib.mkDefault "weekly";
        options = lib.mkDefault "--delete-older-than 14d";
        persistent = lib.mkDefault true;
        randomizedDelaySec = lib.mkDefault "1h";
      };
      nix.settings = {
        auto-optimise-store = lib.mkDefault true;
        min-free = lib.mkDefault (512 * 1024 * 1024);
        max-free = lib.mkDefault (1024 * 1024 * 1024);
      };

      environment.systemPackages = with pkgs; [
        tmux
        dig
        nethogs
        iftop
      ];
    };

  ctx = {
    os =
      { ctx, lib, ... }:
      {
        services.openssh = {
          enable = lib.mkDefault true;
          ports = lib.mkDefault ctx.ssh.ports;
          users.sysadm.authorizedKeys = lib.mkDefault ctx.ssh.auth-keys;
          lockRootLogin = lib.mkDefault true;
        };

        # wheel means ssh-key-only admin accounts (deploy-rs sudoes through
        # them), services never are
        security.sudo.wheelNeedsPassword = false;
      };

    nixos =
      { ctx, lib, ... }:
      {
        infra.server.lowend = lib.mkIf (
          ctx.metadata.specs.memory != null && ctx.metadata.specs.memory <= 1024
        ) (lib.mkDefault true);
      };
  };
}
