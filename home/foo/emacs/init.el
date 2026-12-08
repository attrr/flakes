;;; init.el -*- lexical-binding: t -*-

(add-to-list 'load-path (expand-file-name "site-lisp" user-emacs-directory))
(setq custom-file (expand-file-name "custom.el" user-emacs-directory))

(defun +load-module (name)
  "Load config module NAME from `modules/'."
  (load (expand-file-name (format "modules/%s.el" name) user-emacs-directory) nil t))

(+load-module "xdg")

;; package manager bootstrap (only used outside Nix)
(require 'package)
(setq package-archives '(("GNU ELPA" . "https://elpa.gnu.org/packages/")
                         ("MELPA" . "https://melpa.org/packages/")
                         ("nongnu" . "https://elpa.nongnu.org/nongnu/"))
      package-archive-priorities '(("GNU ELPA" . 20)
                                   ("MELPA" . 15)
                                   ("nongnu" . 0)))
(package-initialize)

(unless (package-installed-p 'use-package)
  (package-refresh-contents)
  (package-install 'use-package))

(require 'use-package)
(defconst nix-is-activate
  (and (getenv "NIX_PROFILES")
       (file-exists-p "/nix")))
(setq use-package-always-ensure (not nix-is-activate))

(defconst +config-modules
  '("defaults"
    "basic"
    "ui"
    "completion"
    "vterm"
    "sidebar"
    "tools"
    "org"
    "lsp")
  "Ordered list of config modules loaded from `modules/'.")

(dolist (mod +config-modules)
  (+load-module mod))

(defun +reload-config ()
  "Reload Emacs site packages and config modules without restarting the daemon."
  (interactive)
  (when (called-interactively-p 'any)
    (load user-init-file nil t))
  (dolist (pkg '(dired-sidebar vterm-popup))
    (when (featurep pkg)
      (load (symbol-name pkg) nil t)))
  (dolist (mod +config-modules)
    (+load-module mod))
  (message "Emacs config reloaded"))
