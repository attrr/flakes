;;; vterm-popup.el --- Tmux-style vterm switcher popup -*- lexical-binding: t -*-

(require 'cl-lib)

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
