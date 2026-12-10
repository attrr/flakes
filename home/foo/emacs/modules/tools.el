;;; init-tools.el -*- lexical-binding: t -*-
(use-package git-commit
  :if (locate-library "git-commit")
  :demand t
  :config
  (global-git-commit-mode 1))

(use-package magit
  :bind ("C-x g" . magit-status)
  :custom
  (magit-display-buffer-function #'magit-display-buffer-same-window-except-diff-v1)
  (magit-save-repository-buffers 'dontask)
  (git-commit-summary-max-length 72)
  (magit-tramp-pipe-stty-settings 'pty)
  (magit-branch-direct-configure nil)
  :config
  (add-hook 'magit-mode-hook
            (lambda ()
              (when (file-remote-p default-directory)
                (setq-local magit-refresh-status-buffer nil))))
  (defun +magit-refresh-sidebar ()
    (when (and (boundp 'dired-sidebar--buffer)
               (buffer-live-p dired-sidebar--buffer)
               (fboundp 'dired-sidebar-refresh-git))
      (with-current-buffer dired-sidebar--buffer
        (dired-sidebar-refresh-git))))
  (add-hook 'magit-post-refresh-hook #'+magit-refresh-sidebar))

(use-package ediff
  :ensure nil
  :custom
  (ediff-window-setup-function #'ediff-setup-windows-plain)
  (ediff-split-window-function #'split-window-horizontally))

;; colorful mode
(use-package colorful-mode
  ;; :diminish
  ;; :ensure t ; Optional
  :custom
  (colorful-use-prefix t)
  (colorful-only-strings 'only-prog)
  (css-fontify-colors nil)
  :config
  (global-colorful-mode t)
  (add-to-list 'global-colorful-modes 'helpful-mode))

;; indent guides
(use-package indent-bars
  :hook (prog-mode . indent-bars-mode))

(provide 'init-tools)
