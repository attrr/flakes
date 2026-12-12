;;; init-lsp.el --- LSP support with Eglot -*- lexical-binding: t -*-

;; Snippet support (used by eglot for LSP snippet completions)
(use-package yasnippet
  :config (yas-global-mode 1))

(use-package eglot
  :ensure nil ;; Built-in in Emacs 29+
  :bind (:map eglot-mode-map
              ("C-c r" . eglot-rename)
              ("C-c a" . eglot-code-actions))
  :custom
  (eglot-sync-connect nil)
  :config
  (defun +eglot-ensure-guard-a (orig-fn &rest args)
    "Skip automatic `eglot-ensure' on remote TRAMP buffers or outside a project."
    (when (and (not (file-remote-p default-directory))
               (project-current))
      (apply orig-fn args)))
  (advice-add 'eglot-ensure :around #'+eglot-ensure-guard-a))

;; Consult integration for LSP (Better UI for finding symbols)
(use-package consult-eglot
  :after (eglot consult)
  :bind (:map eglot-mode-map
              ("M-s s" . consult-eglot-symbols)))

(use-package apheleia
  :bind ("C-c f" . apheleia-format-buffer))

;; prevent accidental byte-compilation when aiming for C-c f (apheleia)
(with-eval-after-load 'elisp-mode
  (define-key emacs-lisp-mode-map (kbd "C-c C-f") nil)
  (define-key lisp-interaction-mode-map (kbd "C-c C-f") nil))

(dolist (lang '("nix" "go" "python" "config" "systemd" "ssh-config" "shell"))
  (load (expand-file-name (format "modules/lsp/%s.el" lang) user-emacs-directory) nil t))
