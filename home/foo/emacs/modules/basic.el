;;; init-basic.el -*- lexical-binding: t -*-
(use-package yaml-mode
  :mode ("\\.yml\\'" "\\.yaml\\'")
  :hook (yaml-mode . (lambda ()
                       (setq-local indent-tabs-mode nil)
                       (setq-local tab-width 2)
                       (setq-local yaml-indent-offset 2))))

(use-package markdown-mode
  :mode (("README\\.md\\'" . gfm-mode)
         ("\\.md\\'" . markdown-mode)
         ("\\.markdown\\'" . markdown-mode))
  :custom
  (markdown-fontify-code-blocks-natively t)
  :hook ((markdown-mode gfm-mode) . visual-line-mode))

(add-hook 'server-after-make-frame-hook
          (lambda ()
            (let ((display (frame-parameter nil 'display)))
              (when display
                (setenv "DISPLAY" display)
                (setenv "TERM" "xterm-256color")))))


(defun +server-display-window (buffer)
  "Display server BUFFER in an edit window without replacing terminal or sidebar."
  (let ((win (if (fboundp '+term-edit-window)
                 (+term-edit-window)
               (selected-window))))
    (when (window-live-p win)
      (set-window-buffer win buffer)
      (select-window win))
    win))

(setq server-window #'+server-display-window)

(defun +graphic-frame ()
  "Return a top-level graphic frame, ignoring posframe/child frames."
  (seq-find (lambda (f)
              (and (display-graphic-p f)
                   (not (frame-parent f))))
            (frame-list)))

(defun +open-files (&optional files)
  "Focus a graphic frame and open FILES in its edit window."
  (let* ((f (or (+graphic-frame) (selected-frame)))
         (win (if (fboundp '+term-edit-window)
                  (+term-edit-window f)
                (frame-selected-window f))))
    (when (display-graphic-p f)
      (select-frame f)
      (select-frame-set-input-focus f))
    (when (window-live-p win)
      (select-window win)))
  (dolist (file files)
    (let ((path (if (string-prefix-p "file://" file)
                    (url-unhex-string (substring file 7))
                  file)))
      (find-file path))))

;; tramp
(setq remote-file-name-inhibit-locks t
      remote-file-name-inhibit-auto-save-visited t
      remote-file-name-inhibit-cache nil
      tramp-use-scp-direct-remote-copying t
      tramp-copy-size-limit (* 1024 1024)
      tramp-verbose 1
      tramp-completion-reread-directory-timeout nil)

(connection-local-set-profile-variables
 'remote-direct-async-process
 '((tramp-direct-async-process . t)))

(connection-local-set-profiles
 '(:application tramp :protocol "scp")
 'remote-direct-async-process)

(connection-local-set-profiles
 '(:application tramp :protocol "ssh")
 'remote-direct-async-process)

(with-eval-after-load 'tramp
  (setq vc-ignore-dir-regexp
        (format "\\(%s\\)\\|\\(%s\\)"
                vc-ignore-dir-regexp tramp-file-name-regexp))
  (with-eval-after-load 'compile
    (remove-hook 'compilation-mode-hook
                 #'tramp-compile-disable-ssh-controlmaster-options)))

(defvar +tramp--project-current-cache nil)
(defvar +tramp--magit-toplevel-cache nil)
(defvar +tramp--vc-git-root-cache nil)

(defun +tramp-clear-remote-cache ()
  "Clear cached remote project and VCS root lookups."
  (interactive)
  (setq +tramp--project-current-cache nil
        +tramp--magit-toplevel-cache nil
        +tramp--vc-git-root-cache nil)
  (message "Cleared TRAMP remote caches"))

(defun +tramp-memoize-remote (key cache orig-fn &rest args)
  "Memoize ORIG-FN result in CACHE when KEY is a remote path."
  (if (and key (file-remote-p key))
      (if-let* ((current (assoc key (symbol-value cache))))
          (cdr current)
        (let ((current (apply orig-fn args)))
          (set cache (cons (cons key current) (symbol-value cache)))
          current))
    (apply orig-fn args)))

(defun +tramp-memoize-project-current (orig &optional prompt directory)
  (+tramp-memoize-remote (or directory
                             project-current-directory-override
                             default-directory)
                         '+tramp--project-current-cache orig prompt directory))

(advice-add 'project-current :around #'+tramp-memoize-project-current)

(defun +tramp-memoize-magit-toplevel (orig &optional directory)
  (+tramp-memoize-remote (or directory default-directory)
                         '+tramp--magit-toplevel-cache orig directory))

(advice-add 'magit-toplevel :around #'+tramp-memoize-magit-toplevel)

(defun +tramp-memoize-vc-git-root (orig file)
  (let ((value (+tramp-memoize-remote (file-name-directory file)
                                      '+tramp--vc-git-root-cache orig file)))
    ;; vc-git-root can transiently return nil even inside a git repo
    (when (and +tramp--vc-git-root-cache
               (null (cdar +tramp--vc-git-root-cache)))
      (setq +tramp--vc-git-root-cache (cdr +tramp--vc-git-root-cache)))
    value))

(advice-add 'vc-git-root :around #'+tramp-memoize-vc-git-root)

;; manpage
(setq Man-notify-method 'pushy)
(setq Man-display-manpage-function 'display-buffer-same-window)
(defun +man-apply-osc ()
  "Render groff OSC 8 hyperlinks using built-in `ansi-osc'."
  (require 'ansi-osc)
  (let ((inhibit-read-only t))
    (ansi-osc-apply-on-region (point-min) (point-max))))
(with-eval-after-load 'man
  (add-hook 'Man-cooked-hook #'+man-apply-osc)
  (define-key Man-mode-map (kbd "n") 'Man-next-section)
  (define-key Man-mode-map (kbd "p") 'Man-previous-section)
  (define-key Man-mode-map (kbd "m") 'Man-goto-section)
  (define-key Man-mode-map (kbd "u") 'Man-goto-section))


;; image viewer
(setq image-auto-resize 'fit-window)
(defun +image-open-external ()
  "Open the current image file with the system default viewer."
  (interactive)
  (when buffer-file-name
    (start-process "xdg-open" nil "xdg-open" (expand-file-name buffer-file-name))))
(with-eval-after-load 'image-mode
  (define-key image-mode-map (kbd "e") #'+image-open-external))

(provide 'init-basic)
