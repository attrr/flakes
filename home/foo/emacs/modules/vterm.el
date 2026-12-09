;;; vterm.el -*- lexical-binding: t; -*-

(defun +vterm-edit-window (&optional target-frame)
  "Return a non-side, non-vterm window in TARGET-FRAME, splitting above vterm if needed."
  (let* ((frame (or target-frame
                    (when-let* ((w (get-buffer-window (current-buffer) t)))
                      (window-frame w))
                    (seq-find #'display-graphic-p (frame-list))
                    (selected-frame)))
         (wins (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                             (window-list frame 'no-minibuf)))
         (edit-win (cl-find-if (lambda (w)
                                 (not (eq (buffer-local-value 'major-mode (window-buffer w))
                                          'vterm-mode)))
                               wins)))
    (or edit-win
        (when-let* ((vwin (car wins)))
          (split-window vwin nil 'above)))))

(defun +vterm-focus ()
  "Select a visible vterm window in the current frame if present."
  (when-let* ((vwin (cl-find-if
                     (lambda (w)
                       (and (not (window-parameter w 'window-side))
                            (eq (buffer-local-value 'major-mode (window-buffer w))
                                'vterm-mode)))
                     (window-list (selected-frame) 'no-minibuf))))
    (select-window vwin)))

(defun +vterm-copy-region ()
  "Copy active region in vterm and exit copy mode if active."
  (interactive)
  (when (region-active-p)
    (kill-ring-save (region-beginning) (region-end))
    (when (bound-and-true-p vterm-copy-mode)
      (vterm-copy-mode -1))
    (deactivate-mark)
    (message "Copied!")))

(defun +vterm-copy-mode-exit ()
  "Exit `vterm-copy-mode' and return to terminal input."
  (interactive)
  (vterm-copy-mode -1))

(defun +vterm-copy-or-mx ()
  "Copy region if active; otherwise send M-x to vterm."
  (interactive)
  (if (region-active-p)
      (+vterm-copy-region)
    (vterm-send-key "M-x")))

(defun +vterm-find-file (filename &optional host)
  "Open FILENAME (or `/ssh:HOST:FILENAME' when HOST is remote) in an edit window."
  (let* ((target (if (and host
                          (not (string-empty-p host))
                          (not (string= host (system-name))))
                     (format "/ssh:%s:%s" host filename)
                   (expand-file-name filename default-directory)))
         (win (+vterm-edit-window))
         (buf (find-file-noselect target)))
    (when (window-live-p win)
      (set-window-buffer win buf)
      (select-window win))))

(defvar +vterm-passthrough-mode-map
  (let ((map (make-sparse-keymap)))
    (with-eval-after-load 'vterm
      (vterm--exclude-keys map nil)
      (set-keymap-parent map vterm-mode-map)
      (define-key map (kbd "RET") #'vterm-send-return)
      (define-key map (kbd "TAB") #'vterm-send-tab)
      (define-key map (kbd "DEL") #'vterm-send-backspace)
      (define-key map (kbd "C-SPC") (lambda () (interactive) (vterm-send-key " " nil nil t)))
      (define-key map (kbd "C-]") #'vterm-send-C-g)
      (define-key map (kbd "<f12>") #'+vterm-passthrough-mode))
    map)
  "Keymap for `+vterm-passthrough-mode'.")

(define-minor-mode +vterm-passthrough-mode
  "Send all keys directly to vterm except <f12> (toggle) and C-] (send C-g)."
  :lighter " [RAW]")

(add-to-list 'emulation-mode-map-alists
             `((+vterm-passthrough-mode . ,+vterm-passthrough-mode-map)))

(add-hook 'server-done-hook #'+vterm-focus)

(use-package eat
  :config
  (eat-eshell-mode +1))

(use-package vterm-popup
  :ensure nil
  :demand t)

(use-package vterm
  :custom
  (vterm-max-scrollback 20000)
  (vterm-timer-delay 0.01)
  (vterm-kill-buffer-on-exit t)
  (vterm-clear-scrollback-when-clearing t)
  (vterm-enable-manipulate-selection-data-by-osc52 t)
  :hook
  (vterm-mode . goto-address-mode)
  :bind
  (:map vterm-mode-map
        ("C-`" . vterm-popup-switch)
        ("C-'" . vterm-popup-switch)
        ("M-o" . other-window)
        ("M-w" . +vterm-copy-or-mx)
        ("C-S-c" . +vterm-copy-region)
        ("C-S-v" . vterm-yank)
        ("C-S-t" . vterm-popup-new)
        ("<f12>" . +vterm-passthrough-mode))
  (:map vterm-copy-mode-map
        ("q" . +vterm-copy-mode-exit)
        ("<escape>" . +vterm-copy-mode-exit))
  :config
  ;; GNOME Console palette
  (let ((colors '(("black"   "#241f31" "#5e5c64")
                  ("red"     "#c01c28" "#ed333b")
                  ("green"   "#2ec27e" "#57e389")
                  ("yellow"  "#f5c211" "#f8e45c")
                  ("blue"    "#1e78e4" "#51a1ff")
                  ("magenta" "#9841bb" "#c061cb")
                  ("cyan"    "#0ab9dc" "#4fd2fd")
                  ("white"   "#c0bfbc" "#f6f5f4"))))
    (dolist (c colors)
      (let ((name (car c))
            (normal (nth 1 c))
            (bright (nth 2 c)))
        (set-face-attribute (intern (concat "vterm-color-" name)) nil
                            :foreground normal :background normal)
        (set-face-attribute (intern (concat "vterm-color-bright-" name)) nil
                            :foreground bright :background bright))))
  (add-to-list 'vterm-eval-cmds '("+vterm-find-file" +vterm-find-file)))

(use-package vterm-popup
  :ensure nil
  :demand t
  :bind
  ("C-`" . vterm-popup-switch)
  ("C-'" . vterm-popup-switch)
  ("C-c t" . vterm-popup-switch))
