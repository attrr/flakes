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

;; performance
(setq gc-cons-threshold (* 32 1024 1024)
      gc-cons-percentage 0.2
      read-process-output-max (* 1024 1024)
      inhibit-compacting-font-caches t
      redisplay-skip-fontification-on-input t
      fast-but-imprecise-scrolling t
      bidi-inhibit-bpa t)
(setq-default bidi-display-reordering 'left-to-right
              bidi-paragraph-direction 'left-to-right)
(global-so-long-mode 1)

;; scrolling
(setq scroll-conservatively 101
      auto-window-vscroll nil)
(when (fboundp 'pixel-scroll-precision-mode)
  (pixel-scroll-precision-mode 1))
(add-hook 'ghostel-mode-hook (lambda () (setq-local pixel-scroll-precision-mode nil)))

;; files & session state
(setq auto-revert-verbose nil)
(global-auto-revert-mode 1)
(setq recentf-max-saved-items 200)
(recentf-mode 1)
(save-place-mode 1)
(winner-mode 1)

;; line numbers
(column-number-mode 1)
(unless global-display-line-numbers-mode
  (global-display-line-numbers-mode 1))
(dolist (mode '(ghostel-mode-hook vterm-mode-hook shell-mode-hook eshell-mode-hook image-mode-hook))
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
