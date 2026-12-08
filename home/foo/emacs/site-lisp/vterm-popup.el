;;; vterm-popup.el --- Tmux-style vterm switcher and workflow helpers -*- lexical-binding: t -*-

(require 'cl-lib)

(defvar-local vterm-popup--parent nil
  "Parent vterm buffer linked to an opened child file buffer.")

(defvar vterm-popup-confirm-save t
  "Whether to prompt before killing a modified child buffer.")

(defun vterm-popup-copy-region ()
  "Copy active region in vterm and exit copy mode if active."
  (interactive)
  (when (region-active-p)
    (kill-ring-save (region-beginning) (region-end))
    (when (bound-and-true-p vterm-copy-mode)
      (vterm-copy-mode -1))
    (deactivate-mark)
    (message "Copied!")))

(defun vterm-popup-copy-mode-exit ()
  "Exit `vterm-copy-mode' and return to terminal input."
  (interactive)
  (vterm-copy-mode -1))

(defun vterm-popup-copy-or-mx ()
  "Copy region if active; otherwise send M-x to vterm."
  (interactive)
  (if (region-active-p)
      (vterm-popup-copy-region)
    (vterm-send-key "M-x")))

(defun vterm-popup-find-file (filename)
  "Open FILENAME from vterm and link it back to the parent vterm buffer."
  (let ((parent (current-buffer)))
    (find-file filename)
    (setq-local vterm-popup--parent parent)
    (message "Linked to terminal: %s" (buffer-name parent))))

(defun vterm-popup-kill-child-buffer ()
  "Kill child buffer created from vterm and return to parent vterm."
  (interactive)
  (let ((parent vterm-popup--parent))
    (kill-buffer (current-buffer))
    (if (buffer-live-p parent)
        (switch-to-buffer parent)
      (message "Parent vterm is gone."))))

(defun vterm-popup-kill-buffer ()
  "Finish server edit, close child buffer back to vterm, or delete window."
  (interactive)
  (if (and (buffer-modified-p)
           vterm-popup-confirm-save
           (not (y-or-n-p (format "Save changes to %s? " (buffer-name)))))
      (message "Canceled. Buffer not killed.")
    (when (buffer-modified-p) (save-buffer))
    (cond
     ((and (boundp 'server-buffer-clients) server-buffer-clients)
      (server-edit)
      (message "Finished."))
     (vterm-popup--parent
      (vterm-popup-kill-child-buffer))
     (t
      (if (> (count-windows) 1)
          (delete-window)
        (bury-buffer))))))

(define-minor-mode vterm-popup-passthrough-mode
  "Send all keys directly to vterm except <f12> (toggle) and C-] (send C-g)."
  :lighter " [RAW]"
  (if vterm-popup-passthrough-mode
      (let ((map (make-sparse-keymap)))
        (vterm--exclude-keys map nil)
        (set-keymap-parent map vterm-mode-map)
        (define-key map (kbd "RET") #'vterm-send-return)
        (define-key map (kbd "TAB") #'vterm-send-tab)
        (define-key map (kbd "DEL") #'vterm-send-backspace)
        (define-key map (kbd "C-]") #'vterm-send-C-g)
        (define-key map (kbd "<f12>") #'vterm-popup-passthrough-mode)
        (use-local-map map))
    (use-local-map vterm-mode-map)))

(defun vterm-popup--buffers ()
  "Return a list of live `vterm-mode' buffers."
  (cl-remove-if-not
   (lambda (b) (eq (buffer-local-value 'major-mode b) 'vterm-mode))
   (buffer-list)))

(defun vterm-popup--render (popup-buf bufs idx)
  "Render the tmux-style vterm switcher list in POPUP-BUF."
  (with-current-buffer popup-buf
    (erase-buffer)
    (insert (propertize "\n" 'face '(:height 0.5)))
    (insert (propertize " VTerm" 'face 'bold)
            (propertize "   [n/p] [c]new [r]ren [k]kill [1-9/RET] [q]quit\n"
                        'face 'shadow))
    (insert (propertize (concat " " (make-string 60 ?─) " ") 'face 'shadow) "\n")
    (let ((last (1- (length bufs))))
      (cl-loop for b in bufs
               for i from 0
               for proc = (get-buffer-process b)
               for busy = (and proc (process-running-child-p proc))
               for dir = (truncate-string-to-width
                          (abbreviate-file-name (buffer-local-value 'default-directory b))
                          29 nil nil t)
               for line = (format " %2s  %-18s %-7s %-29s "
                                  (if (< i 9) (number-to-string (1+ i)) " ")
                                  (truncate-string-to-width (buffer-name b) 18 nil nil t)
                                  (if busy "[busy]" "[idle]")
                                  dir)
               do (insert (if (= i idx)
                              (propertize line 'face 'highlight)
                            line)
                          (if (< i last) "\n" ""))))
    (insert (propertize "\n" 'face '(:height 0.5)))
    (goto-char (point-min))))

(defun vterm-popup-switch ()
  "Tmux-style centered popup for switching, previewing, creating, renaming, and killing vterms."
  (interactive)
  (let ((bufs (vterm-popup--buffers)))
    (if (null bufs)
        (multi-vterm)
      (if (not (require 'posframe nil t))
          (switch-to-buffer (completing-read "VTerm: " (mapcar #'buffer-name bufs) nil t))
        (let* ((popup-buf (get-buffer-create " *vterm-popup*"))
               (orig-win (selected-window))
               (orig-buf (window-buffer orig-win))
               (idx (or (cl-position orig-buf bufs) 0))
               (done nil))
          (unwind-protect
              (while (not done)
                (setq bufs (vterm-popup--buffers))
                (if (null bufs)
                    (setq done t)
                  (setq idx (max 0 (min idx (1- (length bufs)))))
                  (let ((cur (nth idx bufs)))
                    (when (window-live-p orig-win)
                      (set-window-buffer orig-win cur))
                    (vterm-popup--render popup-buf bufs idx)
                    (posframe-show popup-buf
                                   :poshandler #'posframe-poshandler-frame-center
                                   :background-color "#242832"
                                   :border-width 1
                                   :border-color "#3b4252"
                                   :left-fringe 8
                                   :right-fringe 8
                                   :internal-border-width 10
                                   :width 62
                                   :height (+ 3 (length bufs))
                                   :override-parameters '((cursor-type . nil)))
                    (let ((key (read-key)))
                      (cond
                       ((memq key '(?n down ?\C-n))
                        (setq idx (mod (1+ idx) (length bufs))))
                       ((memq key '(?p up ?\C-p))
                        (setq idx (mod (1- idx) (length bufs))))
                       ((and (characterp key) (<= ?1 key) (<= key ?9))
                        (let ((target (- key ?1)))
                          (when (< target (length bufs))
                            (when (window-live-p orig-win)
                              (set-window-buffer orig-win (nth target bufs)))
                            (setq done t))))
                       ((memq key '(?\r ?\n return))
                        (setq done t))
                       ((eq key ?c)
                        (posframe-hide popup-buf)
                        (when (window-live-p orig-win)
                          (select-window orig-win))
                        (multi-vterm)
                        (setq done t))
                       ((eq key ?r)
                        (posframe-hide popup-buf)
                        (let ((new (string-trim (read-string (format "Rename %s to: " (buffer-name cur))))))
                          (unless (string-empty-p new)
                            (with-current-buffer cur
                              (rename-buffer (if (string-prefix-p "*" new)
                                                 new
                                               (format "*vterm: %s*" new))
                                             t)))))
                       ((memq key '(?k ?x))
                        (let ((kill-buffer-query-functions nil))
                          (kill-buffer cur)))
                       ((memq key '(?q ?\e ?\C-g escape))
                        (when (and (window-live-p orig-win) (buffer-live-p orig-buf))
                          (set-window-buffer orig-win orig-buf))
                        (setq done t)))))))
            (posframe-hide popup-buf)))))))

(provide 'vterm-popup)
