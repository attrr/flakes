;;; init-ui.el --- Theme and Fonts -*- lexical-binding: t -*-
;; theme
(setq initial-frame-alist
      '((width . 160)
        (height . 40)
        (vertical-scroll-bars . nil)
        (horizontal-scroll-bars . nil)))
(setq default-frame-alist
      '((width . 160)
        (height . 40)
        (vertical-scroll-bars . nil)
        (horizontal-scroll-bars . nil)))
(defun +ui-tty-clear-bg ()
  (unless (display-graphic-p (selected-frame))
    (set-face-background 'default "unspecified-bg" (selected-frame))))

(use-package doom-themes
  :demand t
  :config
  (setq doom-themes-enable-bold t
        doom-themes-enable-italic t)
  (unless (bound-and-true-p +ui-initialized-p)
    (require 'warnings)
    (let ((warning-suppress-types (cons '(files) warning-suppress-types))
          (warning-suppress-log-types (cons '(files) warning-suppress-log-types)))
      (load-theme 'doom-nord-aurora t)))
  (doom-themes-org-config)
  (with-eval-after-load 'paren
    (set-face-attribute 'show-paren-match nil
                        :background 'unspecified
                        :foreground "#eceff4"
                        :weight 'extra-bold))
  (set-face-attribute 'help-key-binding nil :box nil :inherit 'default)
  (unless (bound-and-true-p +ui-initialized-p)
    (set-face-attribute 'default nil :background "#1c1c1f")))

(add-hook 'window-setup-hook #'+ui-tty-clear-bg)

;; popup palette
(defvar +popup-background "#242832")
(defvar +popup-border-color "#3b4252")

;; mode-line
(use-package doom-modeline
  :init
  (unless (bound-and-true-p doom-modeline-mode)
    (doom-modeline-mode 1))
  :config
  (remove-hook 'find-file-hook #'doom-modeline-update-buffer-file-name))

;; font
(defun +setup-fonts (&optional frame)
  (let ((f (or frame (selected-frame)))
        (font-name "Adwaita Mono")
        (cjk-font-name "Maple Mono NF CN"))
    (when (display-graphic-p f)
      (set-face-attribute 'default f :font font-name :height 110)
      (dolist (charset '(kana han symbol cjk-misc bopomofo))
        (set-fontset-font t charset (font-spec :family cjk-font-name) f))
      (set-fontset-font t '(#x2500 . #x259F) (font-spec :family "Symbols Nerd Font Mono") f))))

(unless (bound-and-true-p +ui-initialized-p)
  (+setup-fonts))
(add-hook 'after-make-frame-functions #'+setup-fonts)
(defvar +ui-initialized-p t)

;; icons support (requires nerd-icons font on system)
(use-package nerd-icons)

;; display "lambda" as "λ" in Emacs Lisp
(global-prettify-symbols-mode 1)

(defun +elisp-prettify-lambda ()
  (push '("lambda" . ?λ) prettify-symbols-alist))

(add-hook 'emacs-lisp-mode-hook #'+elisp-prettify-lambda)
