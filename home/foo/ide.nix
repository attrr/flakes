{
  pkgs,
  ...
}:
{
  home.sessionVariables.ELECTRON_OZONE_PLATFORM_HINT = "auto";
  programs.vscode = {
    enable = true;
    profiles.default.extensions =
      (with pkgs.vscode-extensions; [
        jnoortheen.nix-ide
        enkia.tokyo-night
        miguelsolorio.fluent-icons
        ms-python.python
        ms-python.black-formatter
        ms-pyright.pyright
        redhat.vscode-yaml
        golang.go
        mkhl.direnv
        mattn.lisp
        ziglang.vscode-zig
      ])
      ++ [
        (pkgs.vscode-utils.extensionFromVscodeMarketplace {
          name = "symbols";
          publisher = "miguelsolorio";
          version = "0.0.21";
          hash = "sha256-WYLoZeCJXCzQH+d+rBsv0PGulASNAqjMEuLcIpL29nE=";
        })
      ];
    profiles.default = {
      userSettings = {
        # update
        "update.mode" = "none";
        "extensions.autoUpdate" = "off";
        "extensions.ignoreRecommendations" = true;
        "telemetry.telemetryLevel" = "off";
        # theme & ui
        "workbench.colorTheme" = "Tokyo Night Light";
        "workbench.iconTheme" = "symbols";
        "workbench.productIconTheme" = "fluent-icons";
        "workbench.startupEditor" = "none";
        "workbench.list.smoothScrolling" = true;
        "editor.smoothScrolling" = true;
        "editor.cursorSmoothCaretAnimation" = "on";
        # git
        "git.autofetch" = true;
        "git.pruneOnFetch" = true;
        "git.confirmSync" = false;
        # watcher
        "files.watcherExclude" = {
          "**/.direnv/**" = true;
          "**/result/**" = true;
          "**/result-*/**" = true;
        };
        # pranthese
        "editor.guides.bracketPairs" = "active";
        "diffEditor.ignoreTrimWhitespace" = false;
        # nix
        "nix.enableLanguageServer" = true;
        "nix.serverPath" = "nixd";
        "nix.formatterPath" = "nixfmt";
        # python
        "python.analysis.typeCheckingMode" = "standard";
        "redhat.telemetry.enabled" = false;
      };
    };
  };

  home.packages = with pkgs; [
    android-studio
    nixfmt
    nixd
    prettier
    black
    zig
    zls
  ];

  nixpkgs.allowUnfree.packages = with pkgs; [
    android-studio
    vscode
    vscode-extensions.ms-python.vscode-pylance
  ];
}
