;;; init-vterm.el --- Terminal configuration -*- lexical-binding: t; -*-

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
  :hook
  (vterm-mode . goto-address-mode)
  :bind
  ("<f4>" . vterm-popup-kill-buffer)
  (:map vterm-mode-map
	("M-w" . vterm-popup-copy-or-mx)
	("C-S-c" . vterm-popup-copy-region)
	("C-S-v" . vterm-yank)
	("C-S-t" . multi-vterm)
	("<f12>" . vterm-popup-passthrough-mode))
  (:map vterm-copy-mode-map
	("q" . vterm-popup-copy-mode-exit)
	("<escape>" . vterm-popup-copy-mode-exit))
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
  (add-to-list 'vterm-eval-cmds '("vterm-popup-find-file" vterm-popup-find-file)))

(use-package multi-vterm
  :bind
  ("C-`" . vterm-popup-switch)
  ("C-'" . vterm-popup-switch)
  ("C-c t" . vterm-popup-switch)
  (:map vterm-mode-map
	("C-`" . vterm-popup-switch)
	("C-'" . vterm-popup-switch)
	("M-o" . other-window)))

(provide 'init-vterm)
