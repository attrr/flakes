;;; init-completion.el --- Corfu, Vertico, Orderless -*- lexical-binding: t -*-
(use-package corfu
  :custom
  (corfu-cycle t)
  (corfu-auto t)
  (corfu-auto-delay 0.1)
  (corfu-quit-no-match 'separator)
  (corfu-left-margin-width 1.0)
  (corfu-right-margin-width 1.0)
  :init
  (global-corfu-mode)
  :config
  (setq corfu-preselect 'prompt)
  (setq corfu-cycle t)
  (set-face-attribute 'corfu-default nil :background +popup-background)
  (set-face-attribute 'corfu-border nil :background +popup-border-color)
  :bind
  (:map corfu-map
        ("TAB" . corfu-next)
        ([tab] . corfu-next)
        ("S-TAB" . corfu-previous)
        ([backtab] . corfu-previous))
  )

(use-package kind-icon
  :after corfu
  :custom
  (kind-icon-default-style '(:padding 0 :stroke 0 :margin 0 :radius 0 :height 1.0 :scale 1.0))
  :config
  (add-to-list 'corfu-margin-formatters #'kind-icon-margin-formatter))

(use-package orderless
  :custom
  (completion-styles '(orderless basic))
  (completion-category-defaults nil)
  (completion-category-overrides '((file (styles partial-completion)))))

(use-package vertico
  :init (vertico-mode)
  :config
  (setq vertico-preselect 'prompt))

(defun +vertico-posframe-size (buffer)
  "Compute fixed-width posframe size for BUFFER with symmetric vertical padding."
  (let* ((count (buffer-local-value 'vertico-count buffer))
         (total (or (buffer-local-value 'vertico--total buffer) 0))
         (cands (min count total)))
    (list :height (+ 2 cands)
          :width 88)))

(defvar-local +vertico-posframe--pad-ov nil)

(defun +vertico-posframe-prepare-padding (buffer &rest _)
  "Prepare top padding overlay and hide truncation arrows for BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq-local fringe-indicator-alist '((truncation nil nil)))
      (when (overlayp +vertico-posframe--pad-ov)
        (delete-overlay +vertico-posframe--pad-ov))
      (setq +vertico-posframe--pad-ov (make-overlay (point-min) (point-min)))
      (overlay-put +vertico-posframe--pad-ov 'window 'none)
      (overlay-put +vertico-posframe--pad-ov
                   'before-string (propertize "\n" 'face '(:height 0.5))))))

(defun +vertico-posframe-attach-padding (buffer &rest _)
  "Restrict top padding overlay on BUFFER to its posframe window only."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((ov +vertico-posframe--pad-ov)
                  ((overlayp ov))
                  (frame (buffer-local-value 'posframe--frame buffer))
                  ((frame-live-p frame)))
        (overlay-put ov 'window (frame-root-window frame))))))

(use-package vertico-posframe
  :if (locate-library "vertico-posframe")
  :after vertico
  :demand t
  :custom
  (vertico-posframe-border-width 1)
  (vertico-posframe-min-width 68)
  (vertico-posframe-size-function #'+vertico-posframe-size)
  (vertico-posframe-parameters
   '((left-fringe . 12)
     (right-fringe . 12)))
  :config
  (set-face-attribute 'vertico-posframe nil :background +popup-background)
  (set-face-attribute 'vertico-posframe-border nil :background +popup-border-color)
  (advice-add 'vertico-posframe--show :before #'+vertico-posframe-prepare-padding)
  (advice-add 'vertico-posframe--show :after #'+vertico-posframe-attach-padding)
  (vertico-posframe-mode 1))

(use-package savehist
  :ensure nil
  :init (savehist-mode))

(use-package marginalia
  :custom
  (marginalia-align 'center)
  (marginalia-field-width 42)
  :init (marginalia-mode))

(use-package consult
  :bind (("C-x b" . consult-buffer)
         ("M-s l" . consult-line)
         ("M-s r" . consult-ripgrep))
  :config
  (add-to-list 'consult-buffer-filter "\\*ghostel.*\\*")
  (add-to-list 'consult-buffer-filter "\\*vterminal.*\\*"))

(use-package rime
  :if (locate-library "rime")
  :init
  (run-with-idle-timer
   3 nil
   (lambda ()
     (let ((inhibit-message t))
       (when (require 'rime nil t)
         ;; Avoid triggering an interactive yes-or-no-p prompt in daemon mode.
         (when (and (not rime--lib-loaded)
                    (file-exists-p rime-user-data-dir))
           (rime--load-dynamic-module))))))
  :custom
  (default-input-method "rime")
  (rime-share-data-dir (expand-file-name "rime-data/" xdg-data-dir))
  (rime-user-data-dir (expand-file-name "rime/" xdg-data-dir))
  (rime-show-candidate 'posframe)
  (rime-posframe-properties
   (list :background-color +popup-background
         :border-width 1
         :border-color +popup-border-color
         :left-fringe 8
         :right-fringe 8))
  (rime-disable-predicates
   '(rime-predicate-prog-in-code-p
     (lambda () (derived-mode-p 'dired-mode)))))

(provide 'init-completion)
