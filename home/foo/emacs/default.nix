{
  pkgs,
  config,
  ...
}:
let
  reloadEmacs = ''
    ${config.programs.emacs.finalPackage}/bin/emacsclient --eval '(progn (load user-init-file nil t) (+reload-config))' >/dev/null 2>&1 || true
  '';
in
{
  imports = [ ./xdg.nix ];

  xdg.configFile = {
    "emacs/init.el" = {
      source = ./init.el;
      onChange = reloadEmacs;
    };
    "emacs/modules" = {
      source = ./modules;
      onChange = reloadEmacs;
    };
    "emacs/site-lisp" = {
      source = ./site-lisp;
      onChange = reloadEmacs;
    };
  };

  programs.emacs = {
    enable = true;
    package = pkgs.emacs-pgtk;
    extraPackages = epkgs: [
      # default
      epkgs.rainbow-delimiters
      # basic mode
      epkgs.yaml-mode
      epkgs.markdown-mode
      # ui
      epkgs.doom-themes
      epkgs.doom-modeline
      epkgs.nerd-icons
      # tools
      epkgs.magit
      epkgs.colorful-mode
      epkgs.indent-bars
      epkgs.ghostel
      epkgs.nerd-icons-dired
      epkgs.dired-subtree
      # completion
      epkgs.corfu
      epkgs.kind-icon
      epkgs.orderless
      epkgs.vertico
      epkgs.vertico-posframe
      epkgs.marginalia
      epkgs.consult
      epkgs.yasnippet
      epkgs.rime
      # org
      epkgs.org-modern
      # lsp
      epkgs.eglot
      epkgs.consult-eglot
      epkgs.apheleia
      # mode
      epkgs.direnv
      epkgs.systemd
      epkgs.nix-mode
      epkgs.go-mode
      epkgs.python
    ];
  };

  services.emacs = {
    enable = true;
    package = config.programs.emacs.finalPackage;
    defaultEditor = true;
  };

  systemd.user.services.emacs.Service.Environment = [
    "GTK_IM_MODULE=gtk-im-context-simple"
    "GTK_THEME=Adwaita:dark"
  ];

  home.packages = with pkgs; [
    # shell
    bash-language-server
    shfmt
    # nix
    nil
    nixd
    nixfmt
    # json
    vscode-langservers-extracted
    prettier
    # systemd
    systemd-lsp
    # golang
    go
    gopls
    # python
    black
    pyright
  ];
}
