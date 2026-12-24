;;; term.el -*- lexical-binding: t; -*-

(defun +term--buffer-p (buf)
  "Return non-nil if BUF is a terminal buffer."
  (memq (buffer-local-value 'major-mode buf) '(ghostel-mode vterm-mode)))

(defun +term-edit-window (&optional target-frame)
  "Return a non-side, non-terminal window in TARGET-FRAME, splitting above if needed."
  (let* ((frame (or target-frame
                    (when-let* ((w (get-buffer-window (current-buffer) t)))
                      (window-frame w))
                    (if (fboundp '+graphic-frame)
                        (+graphic-frame)
                      (seq-find (lambda (f)
                                  (and (display-graphic-p f)
                                       (not (frame-parent f))))
                                (frame-list)))
                    (selected-frame)))
         (wins (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                             (window-list frame 'no-minibuf)))
         (edit-win (cl-find-if (lambda (w)
                                 (not (+term--buffer-p (window-buffer w))))
                               wins)))
    (or edit-win
        (when-let* ((vwin (car wins)))
          (split-window vwin nil 'above)))))

(defun +term-focus ()
  "Select a visible terminal window in the current frame if present."
  (when-let* ((vwin (cl-find-if
                     (lambda (w)
                       (and (not (window-parameter w 'window-side))
                            (+term--buffer-p (window-buffer w))))
                     (window-list (selected-frame) 'no-minibuf))))
    (select-window vwin)))

(defun +term-copy-region ()
  "Copy active region in terminal and exit copy mode if active."
  (interactive)
  (when (region-active-p)
    (kill-ring-save (region-beginning) (region-end))
    (cond
     ((memq (bound-and-true-p ghostel--input-mode) '(copy emacs))
      (ghostel-readonly-exit))
     ((bound-and-true-p vterm-copy-mode)
      (vterm-copy-mode -1)))
    (deactivate-mark)
    (message "Copied!")))

(defun +term-find-file (filename &optional host)
  "Open FILENAME (or `/ssh:HOST:FILENAME' when HOST is remote) in an edit window."
  (let* ((target (if (and host
                          (not (string-empty-p host))
                          (not (string= host (system-name))))
                     (format "/ssh:%s:%s" host filename)
                   (expand-file-name filename default-directory)))
         (win (+term-edit-window))
         (buf (find-file-noselect target)))
    (when (window-live-p win)
      (set-window-buffer win buf)
      (select-window win))))

(defun +term-man (topic)
  "Open man page TOPIC in the edit window above the terminal."
  (let ((win (+term-edit-window)))
    (when (window-live-p win)
      (select-window win))
    (man topic)))

(defun +term-toggle-char-mode ()
  "Toggle between `ghostel-char-mode' and `ghostel-semi-char-mode'."
  (interactive)
  (if (eq ghostel--input-mode 'char)
      (ghostel-semi-char-mode)
    (ghostel-char-mode)))

(defun +term-open (&optional dir command &rest args)
  "Open or focus a terminal in a graphic frame, optionally in DIR or running COMMAND ARGS."
  (require 'ghostel)
  (let* ((f (or (and (fboundp '+graphic-frame) (+graphic-frame))
                (seq-find (lambda (fr)
                            (and (display-graphic-p fr)
                                 (not (frame-parent fr))))
                          (frame-list))
                (selected-frame)))
         (vwin (cl-find-if
                (lambda (w)
                  (and (not (window-parameter w 'window-side))
                       (+term--buffer-p (window-buffer w))))
                (window-list f 'no-minibuf)))
         (win (or vwin
                  (cl-find-if (lambda (w) (not (window-parameter w 'window-side)))
                              (window-list f 'no-minibuf))
                  (frame-selected-window f)))
         (target-dir (and dir (not (string-empty-p dir))
                          (let ((d (if (string-prefix-p "file://" dir)
                                       (url-unhex-string (substring dir 7))
                                     dir)))
                            (file-name-as-directory (expand-file-name d))))))
    (when (display-graphic-p f)
      (select-frame f)
      (select-frame-set-input-focus f))
    (when (window-live-p win)
      (select-window win))
    (cond
     ((and command (not (string-empty-p command)))
      (let* ((default-directory (or target-dir default-directory))
             (buf (generate-new-buffer (term-popup--next-name))))
        (switch-to-buffer buf)
        (ghostel-exec buf command args)))
     (target-dir
      (let ((default-directory target-dir))
        (term-popup-new)))
     (vwin nil)
     ((car (term-popup--buffers))
      (switch-to-buffer (car (term-popup--buffers))))
     (t
      (term-popup-new)))))

(add-hook 'server-done-hook #'+term-focus)

(use-package ghostel
  :custom
  (ghostel-ssh-install-terminfo t)
  (ghostel-enable-osc52 t)
  (ghostel-kill-buffer-on-exit t)
  (ghostel-timer-delay 0.016)
  (ghostel-max-scrollback (* 1024 1024))
  (ghostel-mouse-drag-input-mode 'emacs)
  :hook
  (ghostel-mode . goto-address-mode)
  (ghostel-mode . ghostel-ime-mode)
  :bind
  (:map ghostel-mode-map
        ("<S-down-mouse-1>" . mouse-drag-region)
        ("<S-drag-mouse-1>" . mouse-set-region)
        ("<S-mouse-1>" . mouse-set-point)
        ("C-S-c" . +term-copy-region)
        ("C-S-v" . ghostel-yank)
        ("C-S-t" . term-popup-new))
  (:map ghostel-semi-char-mode-map
        ("M-o" . other-window)
        ("C-'" . term-popup-switch)
        ("C-`" . term-popup-switch)
        ("<f12>" . +term-toggle-char-mode))
  (:map ghostel-char-mode-map
        ("<S-down-mouse-1>" . mouse-drag-region)
        ("<S-drag-mouse-1>" . mouse-set-region)
        ("<S-mouse-1>" . mouse-set-point)
        ("C-'" . term-popup-switch)
        ("C-`" . term-popup-switch)
        ("C-S-c" . +term-copy-region)
        ("C-S-v" . ghostel-yank)
        ("<f12>" . +term-toggle-char-mode))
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
        (set-face-attribute (intern (concat "ghostel-color-" name)) nil
                            :foreground normal :background normal :inherit 'unspecified)
        (set-face-attribute (intern (concat "ghostel-color-bright-" name)) nil
                            :foreground bright :background bright :inherit 'unspecified))))
  (ghostel-sync-theme)
  (add-to-list 'ghostel-eval-cmds '("+term-find-file" +term-find-file))
  (add-to-list 'ghostel-eval-cmds '("+term-man" +term-man))
  (advice-add 'ghostel--open-link :around #'+ghostel-open-link-above)
  (add-hook 'window-selection-change-functions #'+ghostel-schedule-focus-restore))

(defvar +ghostel--focus-restore-win nil
  "Ghostel window pending input-mode restore after the current command.")

(defun +ghostel--run-focus-restore ()
  "Restore `semi-char' and anchor cursor to prompt when focusing a ghostel window.
Leaves `char' mode, `copy' mode, and active selections untouched."
  (remove-hook 'post-command-hook #'+ghostel--run-focus-restore)
  (let ((win +ghostel--focus-restore-win))
    (setq +ghostel--focus-restore-win nil)
    (when (and (window-live-p win)
               (eq win (selected-window)))
      (with-current-buffer (window-buffer win)
        (when (and (derived-mode-p 'ghostel-mode)
                   (eq ghostel--input-mode 'emacs)
                   (not (use-region-p)))
          (ghostel-semi-char-mode)
          (when (fboundp 'ghostel--anchor-window)
            (ghostel--anchor-window win nil t)))))))

(defun +ghostel-schedule-focus-restore (&rest _)
  "Defer `+ghostel--run-focus-restore' until the current command finishes."
  (let ((win (selected-window)))
    (when (and (window-live-p win)
               (eq (buffer-local-value 'major-mode (window-buffer win)) 'ghostel-mode))
      (setq +ghostel--focus-restore-win win)
      (add-hook 'post-command-hook #'+ghostel--run-focus-restore))))

(defun +ghostel-open-link-above (orig-fn url)
  "Open file links clicked in ghostel via `+term-edit-window' (above terminal)."
  (cl-letf (((symbol-function 'find-file-other-window)
             (lambda (file &optional wildcards)
               (let ((win (+term-edit-window))
                     (buf (find-file-noselect file nil nil wildcards)))
                 (when (window-live-p win)
                   (set-window-buffer win buf)
                   (select-window win))
                 buf))))
    (funcall orig-fn url)))

(use-package term-popup
  :ensure nil
  :demand t
  :bind
  ("C-`" . term-popup-switch)
  ("C-'" . term-popup-switch)
  ("C-c t" . term-popup-switch))
