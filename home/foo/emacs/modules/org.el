;;; org.el -*- lexical-binding: t -*-

(use-package org
  :ensure nil
  :defer t
  :bind
  (("C-c a" . org-agenda)
   ("C-c c" . org-capture))
  :hook (org-mode . visual-line-mode)
  :custom
  (org-directory "~/Documents")
  (org-agenda-files (list org-directory))
  (org-ellipsis " ▾")
  (org-hide-emphasis-markers t)
  (org-startup-indented t)
  (org-pretty-entities t)
  (org-log-done 'time)
  (org-src-fontify-natively t)
  (org-src-tab-acts-natively t)
  (org-edit-src-content-indentation 0)
  (org-todo-keywords
   '((sequence "TODO(t)" "NEXT(n)" "|" "DONE(d)")
     (sequence "WAIT(w@/!)" "HOLD(h@/!)" "|" "CANCEL(c@/!)")))
  (org-capture-templates
   '(("t" "Todo" entry (file+headline "inbox.org" "Tasks")
      "* TODO %?\n  %U\n")
     ("n" "Note" entry (file+headline "notes.org" "Notes")
      "* %? :note:\n  %U\n")))
  :config
  (make-directory org-directory t)
  (org-babel-do-load-languages
   'org-babel-load-languages
   '((emacs-lisp . t)
     (shell . t)
     (python . t))))

(use-package org-modern
  :if (locate-library "org-modern")
  :hook
  ((org-mode . org-modern-mode)
   (org-agenda-finalize . org-modern-agenda)))
