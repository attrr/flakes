;;; org.el -*- lexical-binding: t -*-

(use-package org
  :ensure nil
  :defer t
  :custom
  (org-ellipsis " ▾")
  (org-hide-emphasis-markers t)
  (org-log-done 'time)
  (org-todo-keywords
   '((sequence "TODO(t)" "NEXT(n)" "|" "DONE(d)")
     (sequence "WAIT(w@/!)" "HOLD(h@/!)" "|" "CANCEL(c@/!)")))
  :config
  (set-face-attribute 'org-level-1 nil :height 1.2 :weight 'bold)
  (set-face-attribute 'org-level-2 nil :height 1.1 :weight 'bold))

(use-package org-bullets
  :after org
  :hook (org-mode . org-bullets-mode))

(add-hook 'org-mode-hook 'visual-line-mode)