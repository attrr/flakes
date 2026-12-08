;;; python.el -*- lexical-binding: t -*-

(use-package python
  :ensure nil
  :mode ("\\.py\\'" . python-mode))

(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '(python-base-mode . ("pyright-langserver" "--stdio"))))

(add-hook 'python-mode-hook #'eglot-ensure)

(with-eval-after-load 'apheleia
  (add-to-list 'apheleia-mode-alist '(python-mode . black)))
