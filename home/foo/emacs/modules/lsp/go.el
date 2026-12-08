;;; go.el -*- lexical-binding: t -*-

(use-package go-mode
  :mode "\\.go\\'")

;; register gopls to Eglot
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '(go-mode . ("gopls"))))

(add-hook 'go-mode-hook #'eglot-ensure)

(with-eval-after-load 'apheleia
  (add-to-list 'apheleia-mode-alist '(go-mode . gofmt)))
