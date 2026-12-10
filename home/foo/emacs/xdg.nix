{
  lib,
  pkgs,
  ...
}:
let
  mkWrapper =
    name: mode:
    pkgs.writeShellScriptBin name ''
      exec ${pkgs.python3}/bin/python3 ${./launch.py} ${mode} "$@"
    '';

  editMimeTypes = [
    "text/plain"
    "text/markdown"
    "text/x-markdown"
    "text/x-nix"
    "text/x-python"
    "text/x-shellscript"
    "application/x-shellscript"
    "application/json"
    "application/x-yaml"
    "text/yaml"
    "text/x-c"
    "text/x-c++"
    "text/x-csrc"
    "text/x-chdr"
    "text/x-c++src"
    "text/x-c++hdr"
    "text/x-go"
    "text/x-java"
    "text/x-makefile"
    "text/css"
    "text/javascript"
    "application/javascript"
    "application/xml"
    "text/xml"
  ];
in
{
  home.packages = [
    (mkWrapper "emacs-term" "term")
    (mkWrapper "emacs-edit" "edit")
  ];

  xdg.desktopEntries = {
    emacs-term = {
      name = "Emacs Terminal";
      genericName = "Terminal";
      comment = "Run Emacs terminal as a standalone terminal";
      exec = "emacs-term %F";
      icon = "org.gnome.Ptyxis";
      terminal = false;
      categories = [
        "System"
        "TerminalEmulator"
      ];
      settings.StartupWMClass = "Emacs";
    };

    emacs-edit = {
      name = "Emacs";
      genericName = "Text Editor";
      comment = "Edit text files in Emacs";
      exec = "emacs-edit %U";
      icon = "emacs";
      terminal = false;
      categories = [
        "Development"
        "TextEditor"
      ];
      mimeType = editMimeTypes;
      settings.StartupWMClass = "Emacs";
    };
  };

  xdg.mimeApps.defaultApplications = lib.genAttrs editMimeTypes (_: [ "emacs-edit.desktop" ]);

  xdg.configFile = {
    "xdg-terminals.list" = {
      text = "emacs-term.desktop\n";
      force = true;
    };
    "GNOME-xdg-terminals.list" = {
      text = "emacs-term.desktop\n";
      force = true;
    };
  };

  dconf = {
    settings = {
      "org/gnome/desktop/default-applications/terminal" = {
        exec = "emacs-term";
        exec-arg = "-e";
      };
      "com/github/stunkymonkey/nautilus-open-any-terminal".custom-local-command = "emacs-term %s";
    };
    customKeybindings = {
      emacs-term = {
        name = "Emacs Terminal";
        command = "emacs-term";
        binding = "<Control><Alt>t";
      };
      emacs-term-super = {
        name = "Emacs Terminal (Super+Return)";
        command = "emacs-term";
        binding = "<Super>Return";
      };
    };
  };
}
