;;; init-tools.el -*- lexical-binding: t -*-
(use-package magit
  :bind ("C-x g" . magit-status))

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
