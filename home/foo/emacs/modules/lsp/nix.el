;;; nix.el -*- lexical-binding: t -*-

(use-package nix-mode
  :mode "\\.nix\\'")

;; register nixd to Eglot
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '(nix-mode . ("nixd"))))

(add-hook 'nix-mode-hook #'eglot-ensure)

(with-eval-after-load 'apheleia
  (setf (alist-get 'nixfmt apheleia-formatters) '("nixfmt"))
  (add-to-list 'apheleia-mode-alist '(nix-mode . nixfmt)))