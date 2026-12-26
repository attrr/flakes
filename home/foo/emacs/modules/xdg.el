;;; init-xdg.el --- Manual XDG directory management -*- lexical-binding: t -*-
(defun +xdg-env (var fallback)
  (let ((val (getenv var)))
    (if (and val (not (string-empty-p val))) val fallback)))

(defvar xdg-data-dir (expand-file-name "emacs/" (+xdg-env "XDG_DATA_HOME" "~/.local/share")))
(defvar xdg-state-dir (expand-file-name "emacs/" (+xdg-env "XDG_STATE_HOME" "~/.local/state")))
(defvar xdg-cache-dir (expand-file-name "emacs/" (+xdg-env "XDG_CACHE_HOME" "~/.cache")))

;; create XDG directories if missing
(dolist (dir (list xdg-data-dir xdg-state-dir xdg-cache-dir))
  (unless (file-exists-p dir)
    (make-directory dir t)))

;; backups and auto-saves
(defun setq-ensure (key value ensure-dir)
  (when (and ensure-dir (not (file-exists-p ensure-dir)))
    (make-directory ensure-dir t))
  (set key value))

(let* ((backup-dir (expand-file-name "backups/" xdg-cache-dir))
       (auto-save-dir (expand-file-name "auto-save/" xdg-cache-dir))
       (as-list-dir        (expand-file-name "auto-save-list/" xdg-cache-dir))
       (as-list-prefix (expand-file-name ".saves-" as-list-dir)))
  (setq-ensure 'backup-directory-alist `(("." . ,backup-dir)) backup-dir)
  (setq-ensure 'auto-save-file-name-transforms `((".*" ,auto-save-dir t)) auto-save-dir)
  (setq-ensure 'auto-save-list-file-prefix as-list-prefix as-list-dir)
  (setq tramp-backup-directory-alist backup-directory-alist)
  (setq tramp-auto-save-directory auto-save-dir))

;; desktop save mode
(setq desktop-dirname (expand-file-name "desktop/" xdg-state-dir)
      desktop-base-file-name "emacs.desktop"
      desktop-base-lock-name "emacs.desktop.lock")

;; native compilation cache
(when (boundp 'native-comp-eln-load-path)
  (startup-redirect-eln-cache (expand-file-name "eln-cache/" xdg-cache-dir)))

;; persistent state (history, logs, session info)
(setq recentf-save-file (expand-file-name "recentf" xdg-state-dir)
      save-place-file (expand-file-name "places" xdg-state-dir)
      savehist-file (expand-file-name "history" xdg-state-dir)
      project-list-file (expand-file-name "projects" xdg-state-dir)
      svg-lib-icons-dir (expand-file-name "svg-lib/" xdg-state-dir)
      ielm-history-file-name (expand-file-name "ielm-history" xdg-state-dir))

;; persistent data
(setq package-user-dir (expand-file-name "elpa" xdg-data-dir)
      bookmark-default-file (expand-file-name "bookmarks" xdg-data-dir)
      custom-file (expand-file-name "custom.el" xdg-data-dir))

;; URL and EWW cache
(setq url-configuration-directory (expand-file-name "url/" xdg-data-dir)
      url-cache-directory (expand-file-name "url/cache/" xdg-cache-dir))

(let ((snippets-dir (expand-file-name "snippets" xdg-data-dir)))
  (make-directory snippets-dir t)
  (setq yas-snippet-dirs (list snippets-dir)))

(provide 'init-xdg)
