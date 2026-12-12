{
  config,
  lib,
  pkgs,
  ...
}:
let
  wrapperRoot = "/var/lib/wrappers";

  # Directories searched after `/run/wrappers/bin` for login shells and sudo.
  systemPath = [
    "/run/current-system/sw/bin"
    "/run/current-system/sw/sbin"
    "/bin"
    "/sbin"
  ];
in
{
  config = {
    # Use busybox as both `coreutils` and POSIX `/bin/sh` (`passthru.meta.mainProgram` avoids rebuilding busybox).
    programs.coreutils.package = lib.mkDefault pkgs.busybox;
    programs.sh.package = lib.mkDefault (
      pkgs.busybox
      // {
        meta = pkgs.busybox.meta // {
          mainProgram = "ash";
        };
      }
    );

    programs.bash.enable = lib.mkDefault true;

    environment.etc.services.enable = lib.mkDefault false;
    environment.etc.protocols.enable = lib.mkDefault false;
    i18n.glibcLocales = lib.mkDefault null;
    i18n.supportedLocales = lib.mkDefault [ ];

    services.cron = {
      enable = lib.mkDefault true;
      settings = {
        MAILTO = lib.mkDefault "";
        RANDOM_DELAY = lib.mkDefault 1;
      };
    };

    services.sysklogd = {
      enable = lib.mkDefault true;
      extraConfig = lib.mkDefault ''
        rotate_size  200k
        rotate_count 1
      '';
    };

    # Place physical SUID wrappers under `/var/lib/wrappers/bin` (on `/`, avoiding `/run`'s `nosuid`
    # mount in Podman/Docker) and symlink `/run/wrappers -> /var/lib/wrappers` so `pam_unix.so`'s
    # compiled-in `/run/wrappers/bin/unix_chkpwd` resolves onto `/` where SUID works.
    security.wrapperDir = "${wrapperRoot}/bin";
    finit.tmpfiles.rules = [
      "d ${wrapperRoot} 0755 - -"
      "L+ /run/wrappers - - - - ${wrapperRoot}"
      "d /tmp 1777 - -"
    ];
    environment.variables.PATH = [ "/run/wrappers/bin" ] ++ systemPath;

    programs.sudo.enable = lib.mkDefault true;
    # `secure_path` pins sudo's PATH (incl. `/run/wrappers/bin`) when the caller has a bare one, e.g.
    # non-login `ssh host cmd` as used by deploy.
    environment.etc.sudoers.text = lib.mkAfter ''
      Defaults secure_path="${lib.concatStringsSep ":" ([ "/run/wrappers/bin" ] ++ systemPath)}"
    '';

    # Lightweight ops/debugging utilities (mostly reusing libs already in closure).
    environment.systemPackages = map lib.getBin [
      pkgs.lsof
      pkgs.netcat-openbsd
      pkgs.openssl
      pkgs.procps
    ];

    # Reuse upstream finix's nix.conf + gcroots wiring with nix-shim (no daemon or nixbld users).
    services.nix-daemon = {
      enable = lib.mkDefault true;
      package = lib.mkDefault pkgs.nix-shim;
      nrBuildUsers = lib.mkDefault 0;
    };
    finit.services.nix-daemon.enable = lib.mkDefault false;

    # Safe even before rebooting a `--boot` deploy because nix-shim preserves `/run/{current,booted}-system`
    # and `--min-age 600` avoids racing with an in-flight `deploy-rs` between `nix copy` and `activate-rs`.
    services.nix-collect-garbage = {
      enable = lib.mkDefault true;
      package = lib.mkDefault config.services.nix-daemon.package;
      interval = lib.mkDefault "daily";
      extraArgs = lib.mkDefault [
        "-d"
        "--min-age"
        "600"
      ];
    };
  };
}
