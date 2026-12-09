;;; init-sidebar.el --- Sidebar configuration -*- lexical-binding: t -*-

(use-package nerd-icons-dired
  :defer t)

(use-package dired-subtree
  :defer t
  :custom
  (dired-subtree-use-backgrounds nil)
  :config
  (defun +dired-subtree-refresh (&rest _)
    (when (bound-and-true-p nerd-icons-dired-mode)
      (nerd-icons-dired--refresh))
    (when (bound-and-true-p dired-sidebar-mode)
      (dired-sidebar-refresh-git)))
  (advice-add 'dired-subtree-toggle :after #'+dired-subtree-refresh))

(use-package dired-sidebar
  :ensure nil
  :demand t
  :custom
  (dired-sidebar-width 32)
  :bind
  ("C-c d" . dired-sidebar-toggle)
  :init
  (add-hook 'window-setup-hook #'dired-sidebar-open-in-frame)
  (add-hook 'server-after-make-frame-hook #'dired-sidebar-open-in-frame)
  (add-hook 'window-selection-change-functions #'dired-sidebar-sync)
  (add-hook 'window-selection-change-functions #'dired-sidebar-balance-focus)
  (add-hook 'window-buffer-change-functions #'dired-sidebar-sync)
  (with-eval-after-load 'ghostel
    (advice-add 'ghostel--update-directory :after #'dired-sidebar-sync))
  (with-eval-after-load 'vterm
    (advice-add 'vterm--set-directory :after #'dired-sidebar-sync)))

(provide 'init-sidebar)
