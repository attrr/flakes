{
  lib,
  pkgs,
  ...
}:
let
  rimeSync = pkgs.writers.writePython3Bin "rime-sync" {
    libraries = [ pkgs.python3Packages.pyyaml ];
    flakeIgnore = [ "E501" ];
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [
        pkgs.librime
        pkgs.systemd
      ])
    ];
  } (builtins.readFile ./rime-sync.py);
in
{
  home.activation.rimeSyncDir = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    if [[ ! -v DRY_RUN ]]; then
      ${rimeSync}/bin/rime-sync --init-only
    fi
  '';

  home.packages = [
    rimeSync
  ];

  systemd.user.services.rime-sync = {
    Unit.Description = "Sync Rime user dictionaries between fcitx5 and Emacs";
    Service = {
      Type = "oneshot";
      ExecStart = "${rimeSync}/bin/rime-sync";
    };
  };

  systemd.user.timers.rime-sync = {
    Unit.Description = "Daily Rime user dictionary sync";
    Timer = {
      OnCalendar = "daily";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
