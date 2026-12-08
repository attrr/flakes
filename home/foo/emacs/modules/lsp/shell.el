;;; shell.el -*- lexical-binding: t -*-

;; Eglot supports bash-language-server for sh-mode out of the box
(add-hook 'sh-mode-hook 'eglot-ensure)
(add-hook 'bash-ts-mode-hook 'eglot-ensure)

;; apheleia comes with shfmt predefined in apheleia-formatters
(with-eval-after-load 'apheleia
  (add-to-list 'apheleia-mode-alist '(sh-mode . shfmt))
  (add-to-list 'apheleia-mode-alist '(bash-ts-mode . shfmt)))

(defun +sh-mode-settings ()
  (setq-local indent-tabs-mode nil)
  (setq-local sh-basic-offset 2)
  (setq-local bash-ts-mode-indent-offset 2)
  (setq-local sh-indent-after-continuation 'always))
(add-hook 'sh-mode-hook #'+sh-mode-settings)
(add-hook 'bash-ts-mode-hook #'+sh-mode-settings)
