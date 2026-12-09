;;; init-defaults.el -*- lexical-binding: t -*-
;; clean up UI chrome on initial load
(unless (bound-and-true-p +defaults-initialized-p)
  (customize-set-variable 'scroll-bar-mode nil)
  (customize-set-variable 'horizontal-scroll-bar-mode nil)
  (setq inhibit-startup-message t)
  (scroll-bar-mode -1)
  (horizontal-scroll-bar-mode -1)
  (tool-bar-mode -1)
  (tooltip-mode 1)
  (setq tooltip-delay 0.3)
  (set-fringe-mode 10)
  (menu-bar-mode -1))
(defvar +defaults-initialized-p t)
(global-set-key (kbd "M-o") #'other-window)
;; minibuffer
(setq use-short-answers t)
(setq enable-recursive-minibuffers t)
(setq ring-bell-function #'ignore)

;; scrolling
(setq scroll-conservatively 101
      auto-window-vscroll nil)

;; line numbers
(column-number-mode 1)
(unless global-display-line-numbers-mode
  (global-display-line-numbers-mode 1))
(dolist (mode '(ghostel-mode-hook vterm-mode-hook shell-mode-hook eshell-mode-hook))
  (add-hook mode (lambda () (display-line-numbers-mode 0))))

;; parentheses
(show-paren-mode 1)
(use-package paren
  :ensure nil
  :config
  (setq show-paren-delay 0)
  (setq show-paren-style 'parenthesis))

(use-package rainbow-delimiters
  :hook (prog-mode . rainbow-delimiters-mode))

(provide 'init-defaults)
