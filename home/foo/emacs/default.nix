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
      epkgs.valign
      # tools
      epkgs.magit
      epkgs.colorful-mode
      epkgs.indent-bars
      epkgs.vterm
      epkgs.eat
      epkgs.multi-vterm
      epkgs.nerd-icons-dired
      epkgs.dired-subtree
      # comeplete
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
      epkgs.org-bullets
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

  xdg.desktopEntries = {
    emacs-vterm = {
      name = "Emacs VTerm";
      genericName = "Terminal";
      comment = "Run Emacs vterm as a standalone terminal";
      # reuse existing GUI frame and vterm buffer when available
      exec = "${pkgs.writeShellScript "emacs-vterm-launch" ''
        ec="${config.programs.emacs.finalPackage}/bin/emacsclient"
        if "$ec" --eval '(let ((f (seq-find (lambda (x) (display-graphic-p x)) (frame-list)))) (if f (progn (select-frame-set-input-focus f) t) nil))' 2>/dev/null | grep -qx t; then
          exit 0
        fi
        exec "$ec" -c -a "" --eval '(if-let* ((b (car (vterm-popup--buffers)))) (switch-to-buffer b) (multi-vterm))'
      ''}";
      icon = "utilities-terminal";
      terminal = false;
      categories = [
        "System"
        "TerminalEmulator"
      ];
      settings = {
        StartupWMClass = "Emacs";
      };
    };
  };
}
