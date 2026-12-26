;;; term-popup.el --- Tmux-style terminal switcher popup -*- lexical-binding: t -*-

(require 'cl-lib)

(defun term-popup--default-name-p (buf)
  "Return non-nil if BUF still has an auto-generated terminal name."
  (string-match-p "\\`\\*\\(?:ghostel\\|vterminal\\)\\(?:<[0-9]+>\\)?\\*\\'" (buffer-name buf)))

(defun term-popup--display-name (buf)
  "Return a clean display label for BUF."
  (let ((name (buffer-name buf)))
    (cond
     ((string-match "\\`\\*\\(?:term\\|vterm\\): \\(.*\\)\\*\\'" name)
      (match-string 1 name))
     ((string-match "\\`\\*\\(?:ghostel\\|vterminal\\)<\\([0-9]+\\)>\\*\\'" name)
      (concat "#" (match-string 1 name)))
     (t name))))

(defun term-popup--buffers ()
  "Return live terminal buffers: named first, sorted naturally within each group."
  (let ((bufs (cl-remove-if-not
               (lambda (b) (memq (buffer-local-value 'major-mode b) '(ghostel-mode vterm-mode)))
               (buffer-list))))
    (sort bufs
          (lambda (a b)
            (let ((na (not (term-popup--default-name-p a)))
                  (nb (not (term-popup--default-name-p b))))
              (if (eq na nb)
                  (string-version-lessp (term-popup--display-name a)
                                        (term-popup--display-name b))
                na))))))

(defun term-popup--next-name ()
  "Return the next `*ghostel<N>*' name above all currently live ones."
  (let ((max-n 0))
    (dolist (b (term-popup--buffers))
      (when (string-match "\\`\\*\\(?:ghostel\\|vterminal\\)<\\([0-9]+\\)>\\*\\'" (buffer-name b))
        (setq max-n (max max-n (string-to-number (match-string 1 (buffer-name b)))))))
    (generate-new-buffer-name (format "*ghostel<%d>*" (1+ max-n)))))

(defun term-popup--target-window ()
  "Return a non-side window for terminal switching, preferring an existing terminal."
  (let ((sel (selected-window)))
    (if (not (window-parameter sel 'window-side))
        sel
      (let ((wins (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                                (window-list nil 'no-minibuf))))
        (or (cl-find-if (lambda (w)
                          (memq (buffer-local-value 'major-mode (window-buffer w))
                                '(ghostel-mode vterm-mode)))
                        wins)
            (car wins)
            sel)))))

;;;###autoload
(defun term-popup-new ()
  "Create and switch to a new ghostel buffer numbered above all existing ones."
  (interactive)
  (require 'ghostel)
  (let ((win (term-popup--target-window)))
    (when (window-live-p win)
      (select-window win)))
  (let ((name (term-popup--next-name)))
    (ghostel-create name
                    '(display-buffer-same-window)
                    `((kind . term) (name . ,name)))))

(defun term-popup--render (popup-buf bufs idx)
  "Render the tmux-style terminal switcher list in POPUP-BUF."
  (with-current-buffer popup-buf
    (erase-buffer)
    (insert (propertize "\n" 'face '(:height 0.5)))
    (insert (propertize " Term" 'face 'bold)
            (propertize "    [n/p] [c]new [r]ren [k]kill [1-9/RET] [q]quit\n"
                        'face 'shadow))
    (insert (propertize (concat " " (make-string 60 ?─) " ") 'face 'shadow) "\n")
    (let ((last (1- (length bufs))))
      (cl-loop for b in bufs
               for i from 0
               for busy = (with-current-buffer b
                            (if (eq major-mode 'ghostel-mode)
                                (ghostel-command-running-p)
                              (when-let* ((proc (get-buffer-process b)))
                                (process-running-child-p proc))))
               for dir = (truncate-string-to-width
                          (abbreviate-file-name (buffer-local-value 'default-directory b))
                          29 nil nil t)
               for named = (not (term-popup--default-name-p b))
               for label = (truncate-string-to-width (term-popup--display-name b) 18 nil nil t)
               for line = (format " %2s  %-18s %-7s %-29s "
                                  (if (< i 9) (number-to-string (1+ i)) " ")
                                  (if (and named (/= i idx))
                                      (propertize label 'face '(:foreground "#88c0d0" :weight bold))
                                    label)
                                  (if busy "[busy]" "[idle]")
                                  dir)
               do (insert (if (= i idx)
                              (propertize line 'face 'highlight)
                            line)
                          (if (< i last) "\n" ""))))
    (insert (propertize "\n" 'face '(:height 0.5)))
    (goto-char (point-min))))

(defun term-popup-switch ()
  "Tmux-style centered popup for switching, previewing, creating, renaming, and killing terminals."
  (interactive)
  (let ((bufs (term-popup--buffers)))
    (if (null bufs)
        (term-popup-new)
      (if (not (require 'posframe nil t))
          (switch-to-buffer (completing-read "Term: " (mapcar #'buffer-name bufs) nil t))
        (let* ((popup-buf (get-buffer-create " *term-popup*"))
               (orig-win (term-popup--target-window))
               (orig-buf (window-buffer orig-win))
               (idx (or (cl-position orig-buf bufs) 0))
               (done nil))
          (when (and (window-live-p orig-win)
                     (not (eq orig-win (selected-window))))
            (select-window orig-win))
          (unwind-protect
              (while (not done)
                (setq bufs (term-popup--buffers))
                (if (null bufs)
                    (setq done t)
                  (setq idx (max 0 (min idx (1- (length bufs)))))
                  (let ((cur (nth idx bufs)))
                    (when (window-live-p orig-win)
                      (set-window-buffer orig-win cur))
                    (term-popup--render popup-buf bufs idx)
                    (posframe-show popup-buf
                                   :poshandler #'posframe-poshandler-frame-center
                                   :background-color (or (bound-and-true-p +popup-background) "#242832")
                                   :border-width 1
                                   :border-color (or (bound-and-true-p +popup-border-color) "#3b4252")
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
                        (term-popup-new)
                        (setq done t))
                       ((eq key ?r)
                        (posframe-hide popup-buf)
                        (let ((new (string-trim (read-string (format "Rename %s to: " (buffer-name cur))))))
                          (unless (string-empty-p new)
                            (with-current-buffer cur
                              (rename-buffer (if (string-prefix-p "*" new)
                                                 new
                                               (format "*term: %s*" new))
                                             t))
                            (setq idx (or (cl-position cur (term-popup--buffers)) 0)))))
                       ((memq key '(?k ?x))
                        (let ((kill-buffer-query-functions nil))
                          (kill-buffer cur)))
                       ((memq key '(?q ?\e ?\C-g escape))
                        (when (and (window-live-p orig-win) (buffer-live-p orig-buf))
                          (set-window-buffer orig-win orig-buf))
                        (setq done t)))))))
            (posframe-hide popup-buf)
            (when (window-live-p orig-win)
              (let ((buf (window-buffer orig-win)))
                (when (eq (buffer-local-value 'major-mode buf) 'ghostel-mode)
                  (when (fboundp 'ghostel--redraw-now)
                    (ghostel--redraw-now buf t))
                  (when (fboundp 'ghostel--anchor-window)
                    (ghostel--anchor-window orig-win nil t)))))))))))

(provide 'term-popup)
