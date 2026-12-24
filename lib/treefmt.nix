{ pkgs, ... }:
let
  elispFmt = pkgs.writeShellScriptBin "elisp-fmt" ''
    set -euo pipefail
    for file in "$@"; do
      ${pkgs.emacs-nox}/bin/emacs \
        --batch \
        --eval "(require 'use-package)" \
        --eval "(setq make-backup-files nil create-lockfiles nil)" \
        --visit "$file" \
        --eval "(progn (emacs-lisp-mode) (setq indent-tabs-mode nil) (untabify (point-min) (point-max)) (delete-trailing-whitespace) (indent-region (point-min) (point-max)) (when (buffer-modified-p) (save-buffer)))"
    done
  '';
in
{
  projectRootFile = "flake.nix";

  settings = {
    global.excludes = [
      "ctx/**"
      "pkgs/tgu/**"
      "*.patch"
    ];
    formatter.elisp = {
      command = "${elispFmt}/bin/elisp-fmt";
      includes = [ "*.el" ];
    };
  };

  programs = {
    nixfmt.enable = true;
    rustfmt.enable = true;
    gofmt.enable = true;
    ruff-format.enable = true;
    prettier.enable = true;
    taplo.enable = true;
    shfmt = {
      enable = true;
      indent_size = 2;
    };
  };
}
