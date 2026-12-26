;;; dired-sidebar.el --- Dual-mode dired sidebar for terminals and projects -*- lexical-binding: t -*-

(require 'cl-lib)
(require 'dired)
(require 'project)

(defgroup dired-sidebar nil
  "Dual-mode dired sidebar."
  :group 'dired)

(defcustom dired-sidebar-width 32
  "Width of the sidebar window in columns."
  :type 'integer)

(defvar dired-sidebar--buffer nil)
(defvar dired-sidebar--mode nil)
(defvar dired-sidebar--term-buffer nil)
(defvar dired-sidebar--last-dir nil)

(defun dired-sidebar--window-alist ()
  "Return display-buffer alist for the sidebar side window."
  `((side . left)
    (slot . 0)
    (window-width . ,dired-sidebar-width)
    (window-parameters . ((no-delete-other-windows . t)))))

(defun dired-sidebar--window (&optional frame)
  "Return the sidebar window in FRAME if visible."
  (when (buffer-live-p dired-sidebar--buffer)
    (get-buffer-window dired-sidebar--buffer (or frame (selected-frame)))))

(defun dired-sidebar--term-buffer-p (buf)
  "Return non-nil if BUF is a terminal buffer."
  (memq (buffer-local-value 'major-mode buf) '(ghostel-mode vterm-mode)))

(defun dired-sidebar--main-window ()
  "Return a non-side window in the current frame for opening files."
  (let* ((wins (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                             (window-list (selected-frame) 'no-minibuf)))
         (edit-win (cl-find-if (lambda (w)
                                 (not (dired-sidebar--term-buffer-p (window-buffer w))))
                               wins)))
    (or edit-win
        (when-let* ((vwin (car wins)))
          (split-window vwin nil 'above)))))

(defun dired-sidebar--term-cd (dir)
  "Silently `cd DIR' in the linked terminal buffer when the shell is idle."
  (when (buffer-live-p dired-sidebar--term-buffer)
    (let* ((is-ghostel (eq (buffer-local-value 'major-mode dired-sidebar--term-buffer)
                           'ghostel-mode))
           (idle (with-current-buffer dired-sidebar--term-buffer
                   (if is-ghostel
                       (and (bound-and-true-p ghostel--pid)
                            (not (ghostel-command-running-p)))
                     (when-let* ((proc (get-buffer-process (current-buffer))))
                       (not (process-running-child-p proc))))))
           (pid (with-current-buffer dired-sidebar--term-buffer
                  (if is-ghostel
                      ghostel--pid
                    (when-let* ((proc (get-buffer-process (current-buffer))))
                      (process-id proc))))))
      (when (and idle pid)
        (let* ((target (expand-file-name dir))
               (runtime-dir (or (getenv "XDG_RUNTIME_DIR") "/tmp"))
               (cd-file (expand-file-name (format "term-cd-%d" pid) runtime-dir)))
          (with-temp-file cd-file
            (insert target))
          (with-current-buffer dired-sidebar--term-buffer
            (if is-ghostel
                (ghostel-send-string "\x18\x16")
              (process-send-string (get-buffer-process (current-buffer)) "\x18\x16"))))))))

(defun dired-sidebar--show-dir (dir)
  "Display DIR in the left sidebar window."
  (let* ((target (file-name-as-directory (expand-file-name dir)))
         (old-buf dired-sidebar--buffer)
         (dired-free-space nil)
         (buf (dired-noselect target)))
    (with-current-buffer buf
      (dired-sidebar-mode 1))
    (setq dired-sidebar--buffer buf
          dired-sidebar--last-dir (file-truename target))
    (display-buffer-in-side-window buf (dired-sidebar--window-alist))
    (when-let* ((win (dired-sidebar--window)))
      (set-window-dedicated-p win t)
      (with-selected-window win
        (goto-char (point-min))
        (forward-line 1)
        (dired-move-to-filename)
        (set-window-start win (point-min))))
    (when (and (buffer-live-p old-buf)
               (not (eq old-buf buf))
               (not (get-buffer-window old-buf t)))
      (kill-buffer old-buf))
    buf))

(defun dired-sidebar--open-file (file)
  "Open FILE in the main window without disturbing the sidebar or terminal."
  (let ((win (dired-sidebar--main-window)))
    (when (window-live-p win)
      (select-window win))
    (find-file file)))

(defun dired-sidebar--focus-term ()
  "Return window focus to the linked terminal window if visible."
  (when-let* ((vwin (and (buffer-live-p dired-sidebar--term-buffer)
                         (get-buffer-window dired-sidebar--term-buffer (selected-frame)))))
    (select-window vwin)))

(defun dired-sidebar--header-path-at-point ()
  "If point is on a dired directory header line, return the clicked path prefix."
  (save-excursion
    (let ((pos (point))
          (bol (line-beginning-position))
          (eol (line-end-position)))
      (goto-char bol)
      (when (re-search-forward "^ *\\(/[^\n:]*\\):" eol t)
        (let ((start (match-beginning 1))
              (end (match-end 1)))
          (when (and (>= pos start) (<= pos end))
            (goto-char pos)
            (let ((seg-end (if (search-forward "/" end t)
                               (1- (point))
                             end)))
              (if (<= seg-end start)
                  "/"
                (buffer-substring-no-properties start seg-end)))))))))

(defun dired-sidebar-activate ()
  "Activate item at point: header breadcrumb, cd/toggle for dirs, open for files."
  (interactive)
  (if-let* ((file (dired-get-filename nil t)))
      (let ((name (file-name-nondirectory file)))
        (cond
         ((string= name "..")
          (dired-sidebar-up))
         ((string= name ".")
          (revert-buffer))
         ((file-directory-p file)
          (if (eq dired-sidebar--mode 'term)
              (progn
                (dired-sidebar--term-cd file)
                (dired-sidebar--show-dir file)
                (dired-sidebar--focus-term))
            (require 'dired-subtree)
            (dired-subtree-toggle)))
         (t
          (dired-sidebar--open-file file))))
    (when-let* ((dir (dired-sidebar--header-path-at-point))
                ((file-directory-p dir)))
      (when (eq dired-sidebar--mode 'term)
        (dired-sidebar--term-cd dir))
      (dired-sidebar--show-dir dir)
      (when (eq dired-sidebar--mode 'term)
        (dired-sidebar--focus-term)))))

(defun dired-sidebar-click (event)
  "Single-click: activate item at EVENT."
  (interactive "e")
  (mouse-set-point event)
  (dired-sidebar-activate))

(defun dired-sidebar-expand-click (event)
  "Right-click: expand/collapse directory inline without cd."
  (interactive "e")
  (mouse-set-point event)
  (when-let* ((file (dired-get-filename nil t))
              ((not (member (file-name-nondirectory file) '("." ".."))))
              ((file-directory-p file)))
    (require 'dired-subtree)
    (dired-subtree-toggle)))

(defun dired-sidebar-up ()
  "Go to parent directory in the sidebar (and cd in terminal mode)."
  (interactive)
  (let ((parent (file-name-directory (directory-file-name default-directory))))
    (when parent
      (when (eq dired-sidebar--mode 'term)
        (dired-sidebar--term-cd parent))
      (dired-sidebar--show-dir parent)
      (when (eq dired-sidebar--mode 'term)
        (dired-sidebar--focus-term)))))

(defvar dired-sidebar-mode-map (make-sparse-keymap)
  "Keymap for `dired-sidebar-mode'.")

(define-key dired-sidebar-mode-map (kbd "RET") #'dired-sidebar-activate)
(define-key dired-sidebar-mode-map (kbd "TAB") #'dired-subtree-toggle)
(define-key dired-sidebar-mode-map (kbd "^") #'dired-sidebar-up)
(define-key dired-sidebar-mode-map (kbd "DEL") #'dired-sidebar-up)
(define-key dired-sidebar-mode-map [mouse-1] #'dired-sidebar-click)
(define-key dired-sidebar-mode-map [mouse-2] #'dired-sidebar-click)
(define-key dired-sidebar-mode-map [mouse-3] #'dired-sidebar-expand-click)
(define-key dired-sidebar-mode-map [follow-link] nil)

(defun dired-sidebar--git-root ()
  "Return the git repository root for `default-directory', or nil."
  (when (executable-find "git")
    (locate-dominating-file default-directory ".git")))

(defun dired-sidebar--collect-entries ()
  "Collect (ABS-PATH BEG END) for all visible entries in the sidebar."
  (let (entries)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((file (dired-get-filename nil t))
                    (name (file-name-nondirectory (directory-file-name file)))
                    ((not (member name '("." ".."))))
                    (beg (save-excursion (dired-move-to-filename))))
          (push (list (directory-file-name (expand-file-name file))
                      beg
                      (line-end-position))
                entries))
        (forward-line 1)))
    (nreverse entries)))

(defvar-local dired-sidebar--git-proc nil
  "Active async `git status` process for this sidebar buffer.")

(defun dired-sidebar--parse-git-status (output)
  "Parse `git status --porcelain=v1 --ignored=matching -z` OUTPUT into a hash table."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (rec (split-string output "\0" t))
      (when (> (length rec) 3)
        (let* ((xy (substring rec 0 2))
               (path (directory-file-name (substring rec 3)))
               (kind (cond
                      ((string= xy "!!") 'ignored)
                      ((string= xy "??") 'untracked)
                      (t 'modified))))
          (puthash path kind table)
          (unless (eq kind 'ignored)
            ;; propagate active status up to visible parent directories
            (let ((parent (file-name-directory path)))
              (while (and parent (not (string-empty-p parent)))
                (let ((dir (directory-file-name parent)))
                  (unless (eq (gethash dir table) 'modified)
                    (puthash dir kind table))
                  (setq parent (file-name-directory dir)))))))))
    table))

(defun dired-sidebar--apply-git-overlays (buf root-exp table)
  "Apply git status overlays to sidebar buffer BUF using status TABLE."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when dired-sidebar-mode
        (remove-overlays (point-min) (point-max) 'dired-sidebar-git t)
        (dolist (entry (dired-sidebar--collect-entries))
          (let* ((rel (directory-file-name (file-relative-name (car entry) root-exp)))
                 (beg (nth 1 entry))
                 (end (nth 2 entry))
                 (status (or (gethash rel table)
                             ;; check if any ancestor directory is ignored
                             (let ((p (file-name-directory rel))
                                   (found nil))
                               (while (and p (not found) (not (string-empty-p p)))
                                 (let ((d (directory-file-name p)))
                                   (if (eq (gethash d table) 'ignored)
                                       (setq found 'ignored)
                                     (setq p (file-name-directory d)))))
                               found)))
                 (face (pcase status
                         ('ignored 'shadow)
                         ('untracked 'success)
                         ('modified 'warning))))
            (when face
              (let ((ov (make-overlay beg end)))
                (overlay-put ov 'face face)
                (overlay-put ov 'priority 10)
                (overlay-put ov 'dired-sidebar-git t)))))))))

(defun dired-sidebar--stop-git-proc ()
  "Stop any running async `git status` process in the current sidebar buffer."
  (when (process-live-p dired-sidebar--git-proc)
    (delete-process dired-sidebar--git-proc))
  (setq dired-sidebar--git-proc nil))

(defun dired-sidebar-refresh-git (&rest _)
  "Asynchronously highlight git-ignored, untracked, and modified entries in the sidebar."
  (when dired-sidebar-mode
    (dired-sidebar--stop-git-proc)
    (if-let* (((not (file-remote-p default-directory)))
              (root (dired-sidebar--git-root))
              (root-exp (file-name-as-directory (expand-file-name root))))
        (let* ((buf (current-buffer))
               (out-buf (generate-new-buffer " *dired-sidebar-git*"))
               (default-directory root-exp)
               (proc (make-process
                      :name "dired-sidebar-git"
                      :buffer out-buf
                      :command '("git" "status" "--porcelain=v1" "--ignored=matching"
                                 "-z" "--untracked-files=normal" "--no-renames")
                      :coding 'utf-8-unix
                      :connection-type 'pipe
                      :noquery t
                      :sentinel
                      (lambda (p _event)
                        (when (memq (process-status p) '(exit signal))
                          (let ((ok (and (eq (process-status p) 'exit)
                                         (zerop (process-exit-status p))))
                                (raw (when (buffer-live-p out-buf)
                                       (with-current-buffer out-buf (buffer-string)))))
                            (when (buffer-live-p out-buf)
                              (kill-buffer out-buf))
                            (when (and (buffer-live-p buf)
                                       (eq p (buffer-local-value 'dired-sidebar--git-proc buf)))
                              (with-current-buffer buf
                                (setq dired-sidebar--git-proc nil)
                                (if (and ok raw)
                                    (dired-sidebar--apply-git-overlays
                                     buf root-exp (dired-sidebar--parse-git-status raw))
                                  (remove-overlays (point-min) (point-max) 'dired-sidebar-git t))))))))))
          (setq dired-sidebar--git-proc proc))
      (remove-overlays (point-min) (point-max) 'dired-sidebar-git t))))

(defun dired-sidebar--shorten-header (&rest _)
  "Abbreviate long header path segments in fish/zsh style using overlays."
  (when dired-sidebar-mode
    (remove-overlays (point-min) (point-max) 'dired-sidebar-header t)
    (save-excursion
      (goto-char (point-min))
      (when (re-search-forward "^ *\\(/[^\n:]*\\):" (line-end-position) t)
        (let* ((start (match-beginning 1))
               (end (match-end 1))
               (full (buffer-substring-no-properties start end))
               (max-w (max 20 (- dired-sidebar-width 3)))
               (home (directory-file-name (expand-file-name "~"))))
          ;; abbreviate $HOME prefix to ~
          (when (and (string-prefix-p home full)
                     (or (= (length full) (length home))
                         (eq (aref full (length home)) ?/)))
            (let ((ov (make-overlay start (+ start (length home)))))
              (overlay-put ov 'display "~")
              (overlay-put ov 'dired-sidebar-header t)))
          ;; shorten intermediate segments left-to-right if still wider than max-w
          (let* ((disp (abbreviate-file-name full))
                 (cur-w (length disp)))
            (when (> cur-w max-w)
              (let ((pos (if (string-prefix-p home full)
                             (+ start (length home) 1)
                           (1+ start)))
                    (seg-positions nil))
                (while (< pos end)
                  (let ((slash (save-excursion
                                 (goto-char pos)
                                 (when (search-forward "/" end t)
                                   (1- (point))))))
                    (when slash
                      (push (cons pos slash) seg-positions)
                      (setq pos (1+ slash)))
                    (unless slash
                      (setq pos end))))
                ;; keep the last 2 segments full (except when only 1 parent exists)
                (let ((candidates (nreverse (cdr seg-positions))))
                  (dolist (seg candidates)
                    (when (> cur-w max-w)
                      (let* ((s (car seg))
                             (e (cdr seg))
                             (len (- e s))
                             (keep (if (eq (char-after s) ?.) 2 1)))
                        (when (> len keep)
                          (let ((ov (make-overlay s e)))
                            (overlay-put ov 'display
                                         (buffer-substring-no-properties s (+ s keep)))
                            (overlay-put ov 'dired-sidebar-header t))
                          (setq cur-w (- cur-w (- len keep))))))))))))))))

(with-eval-after-load 'doom-modeline
  (doom-modeline-def-segment dired-sidebar-status
                             "Compact mode and directory indicator for `dired-sidebar'."
                             (let* ((is-term (eq dired-sidebar--mode 'term))
                                    (face (if is-term 'doom-modeline-info 'doom-modeline-project-dir))
                                    (icon (if (fboundp 'nerd-icons-octicon)
                                              (nerd-icons-octicon
                                               (if is-term "nf-oct-terminal" "nf-oct-file_directory")
                                               :face face
                                               :v-adjust -0.05)
                                            ""))
                                    (label (propertize (if is-term "TERM" "PROJ") 'face face))
                                    (dir (propertize (file-name-nondirectory
                                                      (directory-file-name default-directory))
                                                     'face 'doom-modeline-buffer-file)))
                               (concat (doom-modeline-spc) icon (doom-modeline-spc)
                                       label " · " dir)))

  (doom-modeline-def-modeline 'dired-sidebar
                              '(bar dired-sidebar-status)
                              '()))

(defun dired-sidebar--indent-guide (depth)
  "Return a continuous vertical indent-guide prefix for subtree DEPTH."
  (let ((unit (if (display-graphic-p)
                  (let* ((w (max 4 (frame-char-width)))
                         (bytes (/ (+ w 7) 8))
                         (data (make-string bytes 0))
                         (fg "#3b4252"))
                    (aset data 0 #x04)
                    (concat (propertize " " 'face `(:foreground ,fg :stipple (,w 1 ,data)))
                            " "))
                (propertize "│ " 'face 'shadow))))
    (apply #'concat (make-list depth unit))))

(defun dired-sidebar--refresh-arrows (&rest _)
  "Replace expanded directory icons with an open-folder icon."
  (when (and dired-sidebar-mode (fboundp 'nerd-icons-octicon))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((file (dired-get-filename nil t))
                    (name (file-name-nondirectory (directory-file-name file)))
                    ((not (member name '("." ".."))))
                    ((file-directory-p file))
                    ((fboundp 'dired-subtree--is-expanded-p))
                    ((dired-subtree--is-expanded-p))
                    (ov (cl-find-if (lambda (o) (overlay-get o 'nerd-icons-dired-overlay))
                                    (overlays-in (line-beginning-position) (line-end-position)))))
          (let* ((orig (overlay-get ov 'after-string))
                 (glyph (and (stringp orig) (> (length orig) 0)
                             (substring-no-properties orig 0 1))))
            (when (equal glyph "")
              (let* ((orig-face (get-text-property 0 'face orig))
                     (inherit (or (and (listp orig-face) (plist-get orig-face :inherit))
                                  'nerd-icons-dired-dir-face))
                     (icon (concat (nerd-icons-octicon
                                    "nf-oct-file_directory_open_fill"
                                    :face inherit)
                                   "\t")))
                (overlay-put ov 'after-string (propertize icon 'display icon))))))
        (forward-line 1)))))

(with-eval-after-load 'nerd-icons-dired
  (advice-add 'nerd-icons-dired--refresh :after #'dired-sidebar--refresh-arrows))

(defvar-local dired-sidebar--face-cookies nil)

(defun dired-sidebar--apply-visuals ()
  "Apply a subtle grayer background tint to separate the sidebar."
  (mapc #'face-remap-remove-relative dired-sidebar--face-cookies)
  (setq dired-sidebar--face-cookies nil)
  (when (display-graphic-p)
    (let ((tint "#202228"))
      (push (face-remap-add-relative 'default :background tint)
            dired-sidebar--face-cookies)
      (push (face-remap-add-relative 'fringe :background tint)
            dired-sidebar--face-cookies))))

(define-minor-mode dired-sidebar-mode
  "Minor mode for the dual-mode dired sidebar."
  :lighter " [Side]"
  :keymap dired-sidebar-mode-map
  (if (not dired-sidebar-mode)
      (progn
        (dired-sidebar--stop-git-proc)
        (remove-hook 'kill-buffer-hook #'dired-sidebar--stop-git-proc t)
        (remove-hook 'dired-after-readin-hook #'dired-sidebar-refresh-git t)
        (remove-hook 'dired-after-readin-hook #'dired-sidebar--shorten-header t)
        (remove-hook 'dired-after-readin-hook #'dired-sidebar--refresh-arrows t)
        (remove-hook 'dired-subtree-after-insert-hook #'dired-sidebar-refresh-git t)
        (remove-hook 'dired-subtree-after-remove-hook #'dired-sidebar-refresh-git t)
        (remove-hook 'dired-subtree-after-insert-hook #'dired-sidebar--refresh-arrows t)
        (remove-hook 'dired-subtree-after-remove-hook #'dired-sidebar--refresh-arrows t)
        (remove-overlays (point-min) (point-max) 'dired-sidebar-git t)
        (mapc #'face-remap-remove-relative dired-sidebar--face-cookies)
        (setq dired-sidebar--face-cookies nil))
    (setq-local dired-free-space nil)
    (setq-local cursor-type nil)
    (setq-local cursor-in-non-selected-windows nil)
    (setq-local hl-line-sticky-flag nil)
    (setq-local dired-subtree-line-prefix #'dired-sidebar--indent-guide)
    (if (fboundp 'doom-modeline-set-modeline)
        (doom-modeline-set-modeline 'dired-sidebar)
      (setq-local mode-line-format
                  '(" "
                    (:eval (if (eq dired-sidebar--mode 'term) "TERM" "PROJ"))
                    " · "
                    (:eval (file-name-nondirectory
                            (directory-file-name default-directory))))))
    (setq-local mouse-1-click-follows-link nil)
    (dired-sidebar--apply-visuals)
    (hl-line-mode 1)
    (dired-hide-details-mode 1)
    (display-line-numbers-mode 0)
    (when (fboundp 'nerd-icons-dired-mode)
      (nerd-icons-dired-mode 1))
    (add-hook 'kill-buffer-hook #'dired-sidebar--stop-git-proc nil t)
    (add-hook 'dired-after-readin-hook #'dired-sidebar-refresh-git nil t)
    (add-hook 'dired-after-readin-hook #'dired-sidebar--shorten-header nil t)
    (add-hook 'dired-after-readin-hook #'dired-sidebar--refresh-arrows 90 t)
    (add-hook 'dired-subtree-after-insert-hook #'dired-sidebar-refresh-git nil t)
    (add-hook 'dired-subtree-after-remove-hook #'dired-sidebar-refresh-git nil t)
    (add-hook 'dired-subtree-after-insert-hook #'dired-sidebar--refresh-arrows 90 t)
    (add-hook 'dired-subtree-after-remove-hook #'dired-sidebar--refresh-arrows 90 t)
    (dired-sidebar-refresh-git)
    (dired-sidebar--shorten-header)
    (dired-sidebar--refresh-arrows)))

(defun dired-sidebar-sync (&rest _)
  "Sync sidebar mode and directory with the active main window."
  (with-demoted-errors "dired-sidebar-sync: %S"
    (when (and (display-graphic-p)
               (dired-sidebar--window)
               (not (eq (selected-window) (dired-sidebar--window)))
               (not (minibufferp))
               (not (file-remote-p default-directory)))
      (let* ((is-term (dired-sidebar--term-buffer-p (current-buffer)))
             (new-mode (if is-term 'term 'project))
             (target-dir
              (if is-term
                  (expand-file-name default-directory)
                (or (when-let* ((proj (project-current nil)))
                      (expand-file-name (project-root proj)))
                    (expand-file-name default-directory))))
             (true-dir (file-truename (file-name-as-directory target-dir))))
        (when is-term
          (setq dired-sidebar--term-buffer (current-buffer)))
        (cond
         ;; Already showing this exact directory: only update mode/modeline
         ;; instead of rebuilding the dired buffer and running git synchronously.
         ((equal dired-sidebar--last-dir true-dir)
          (unless (eq dired-sidebar--mode new-mode)
            (setq dired-sidebar--mode new-mode)
            (when (buffer-live-p dired-sidebar--buffer)
              (with-current-buffer dired-sidebar--buffer
                (force-mode-line-update)))))
         (t
          (setq dired-sidebar--mode new-mode)
          (dired-sidebar--show-dir target-dir)))
        (when (and (eq new-mode 'project)
                   buffer-file-name
                   (dired-sidebar--window))
          (let ((file buffer-file-name))
            (with-selected-window (dired-sidebar--window)
              (ignore-errors (dired-goto-file file)))))))))

(defun dired-sidebar-toggle ()
  "Toggle the dual-mode sidebar."
  (interactive)
  (if-let* ((win (dired-sidebar--window)))
      (delete-window win)
    (let ((is-term (dired-sidebar--term-buffer-p (current-buffer))))
      (setq dired-sidebar--mode (if is-term 'term 'project))
      (when is-term
        (setq dired-sidebar--term-buffer (current-buffer)))
      (dired-sidebar--show-dir
       (if is-term
           default-directory
         (or (when-let* ((proj (project-current nil)))
               (project-root proj))
             default-directory))))))

(defvar dired-sidebar--balance-pending nil
  "Window pending focus rebalance after the current command finishes.")

(defun dired-sidebar--balance-focus-run ()
  "Run the deferred focus rebalance after the current command finishes."
  (remove-hook 'post-command-hook #'dired-sidebar--balance-focus-run)
  (let ((sel dired-sidebar--balance-pending))
    (setq dired-sidebar--balance-pending nil)
    (with-demoted-errors "dired-sidebar-balance-focus: %S"
      (when (and (display-graphic-p)
                 (not (minibufferp))
                 (window-live-p sel)
                 (eq sel (selected-window))
                 (not (eq sel (dired-sidebar--window))))
        (let ((wins (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                                  (window-list (window-frame sel) 'no-minibuf))))
          (when (and (= (length wins) 2)
                     (memq sel wins))
            (let* ((other (car (remq sel wins)))
                   (sel-term (dired-sidebar--term-buffer-p (window-buffer sel)))
                   (other-term (dired-sidebar--term-buffer-p (window-buffer other))))
              (when (and (not (eq sel-term other-term))
                         (= (window-left-column sel) (window-left-column other)))
                (let* ((total (+ (window-total-height sel) (window-total-height other)))
                       (min-other (max 7 window-min-height))
                       (target (min (- total min-other) (max 10 (round (* total 0.72)))))
                       (delta (- target (window-total-height sel))))
                  (when (and (> (abs delta) 2)
                             (window-resizable-p sel delta))
                    (window-resize sel delta)))))))))))

(defun dired-sidebar-balance-focus (&rest _)
  "Expand the focused window between vertically stacked editor and terminal.
Defer to `post-command-hook' during mouse commands so a refocusing click does
not resize between `<down-mouse-1>' and `<mouse-1>'."
  (setq dired-sidebar--balance-pending (selected-window))
  (if (and this-command
           (symbolp this-command)
           (string-match-p "mouse" (symbol-name this-command)))
      (add-hook 'post-command-hook #'dired-sidebar--balance-focus-run)
    (dired-sidebar--balance-focus-run)))

(defun dired-sidebar-open-in-frame ()
  "Open sidebar in new GUI frames while keeping focus on main window."
  (with-demoted-errors "dired-sidebar-open-in-frame: %S"
    (when (and (display-graphic-p)
               (not (minibufferp)))
      (let ((win (selected-window)))
        (unless (dired-sidebar--window)
          (dired-sidebar-toggle))
        (when (window-live-p win)
          (select-window win))))))

(when (buffer-live-p dired-sidebar--buffer)
  (with-current-buffer dired-sidebar--buffer
    (dired-sidebar-mode 1)
    (force-mode-line-update t)))

(provide 'dired-sidebar)
