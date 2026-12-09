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

;; tramp
(setq remote-file-name-inhibit-locks t
      remote-file-name-inhibit-auto-save-visited t
      remote-file-name-inhibit-cache nil
      tramp-use-scp-direct-remote-copying t
      tramp-verbose 1
      tramp-completion-reread-directory-timeout nil)
(with-eval-after-load 'tramp
  (setq vc-ignore-dir-regexp
        (format "\\(%s\\)\\|\\(%s\\)"
                vc-ignore-dir-regexp tramp-file-name-regexp)))

;; manpage
(setq Man-notify-method 'pushy)
(setq Man-display-manpage-function 'display-buffer-same-window)
(with-eval-after-load 'man
  (define-key Man-mode-map (kbd "n") 'Man-next-section)
  (define-key Man-mode-map (kbd "p") 'Man-previous-section)
  (define-key Man-mode-map (kbd "m") 'Man-goto-section)
  (define-key Man-mode-map (kbd "u") 'Man-goto-section))


(provide 'init-basic)
