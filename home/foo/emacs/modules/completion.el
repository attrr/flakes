;;; init-completion.el --- Corfu, Vertico, Orderless -*- lexical-binding: t -*-
(use-package corfu
  :custom
  (corfu-cycle t)
  (corfu-auto t)
  (corfu-auto-delay 0.1)
  (corfu-quit-no-match 'separator)
  :init
  (global-corfu-mode)
  :config
  (setq corfu-preselect 'prompt)
  (setq corfu-cycle t)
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

(use-package vertico-posframe
  :if (locate-library "vertico-posframe")
  :after vertico
  :custom
  (vertico-posframe-border-width 1)
  (vertico-posframe-min-height 2)
  (vertico-posframe-min-width 68)
  (vertico-posframe-parameters
   '((left-fringe . 12)
     (right-fringe . 12)
     (internal-border-width . 10)))
  :config
  (set-face-attribute 'vertico-posframe nil :background "#242832")
  (set-face-attribute 'vertico-posframe-border nil :background "#3b4252")
  (vertico-posframe-mode 1))

(use-package savehist
  :ensure nil
  :init (savehist-mode))

(use-package marginalia
  :init (marginalia-mode))

(use-package consult
  :bind (("C-x b" . consult-buffer)
         ("M-s l" . consult-line)
         ("M-s r" . consult-ripgrep))
  :config
  (add-to-list 'consult-buffer-filter "\\*vterminal.*\\*"))

(use-package rime
  :if (locate-library "rime")
  :custom
  (default-input-method "rime")
  (rime-user-data-dir (expand-file-name "rime/" xdg-data-dir))
  (rime-show-candidate 'posframe)
  (rime-posframe-properties
   (list :background-color "#242832"
         :internal-border-width 6))
  (rime-disable-predicates
   '(rime-predicate-prog-in-code-p
     (lambda () (derived-mode-p 'vterm-mode 'dired-mode)))))

(provide 'init-completion)
