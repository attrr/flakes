{
  pkgs,
  ...
}:
{
  home.sessionVariables.ELECTRON_OZONE_PLATFORM_HINT = "auto";
  programs.vscode = {
    enable = true;
    profiles.default.extensions = with pkgs.vscode-extensions; [
      jnoortheen.nix-ide
      enkia.tokyo-night
      ms-python.python
      ms-python.black-formatter
      ms-pyright.pyright
      redhat.vscode-yaml
      golang.go
      mkhl.direnv
      mattn.lisp
      ziglang.vscode-zig
    ];
    profiles.default = {
      userSettings = {
        # update
        "update.mode" = "none";
        "extensions.autoUpdate" = "off";
        # theme
        "workbench.colorTheme" = "Tokyo Night Light";
        # pranthese
        "editor.bracketPairColorization.enabled" = true;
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
