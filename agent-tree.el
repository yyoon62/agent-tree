;;; agent-tree.el --- Tree view of agent-shell sessions and their forks -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Young Yoon
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; `M-x agent-tree' (with C-u, the other layout: a panel or the whole
;; window) opens the *agent tree* buffer: every
;; agent-shell session, nested under the session it was forked from.
;;
;; Parent/child links are recorded by advising `agent-shell--start', so any
;; fork made with `agent-shell-fork' (or `f' in the tree) is tracked.  Metadata
;; (parent, title, emoji, last activity) is persisted to `agent-tree-file', so
;; the tree survives killed buffers and Emacs restarts.  Sessions whose buffer
;; is gone are shown dimmed ("ghosts"); RET on one resumes it.
;;
;; Keys (vim style):
;;   j / k        next / previous line        gg / G   first / last
;;   h            collapse node, or go to parent
;;   l            expand node, or go to first child
;;   TAB / za     toggle fold at point        zo / zc  open / close
;;   zO / zC      open / close recursively
;;   zM / zR      fold all / unfold all
;;   z1 .. z9     show the tree down to depth N (z1 = roots only)
;;   RET          open the session at point (beside a panel tree, over a full one)
;;   o / O        open it in the other pane / here (replacing the tree)
;;   R            rename session              E   change emoji
;;   n / N        new session (new topic) here / in a directory (and agent) you pick
;;   F            filter by status / text / directory / agent / recent activity
;;   i / I        send an instruction (queued if busy) / stop its current turn
;;   t            new session whose agent runs on a remote host (e.g. the Pi)
;;   a            archive / unarchive         s   show / hide archived
;;   f            fork session at point
;;   M-j / M-k    move the session (with its forks) down / up among its siblings
;;   M-h / M-l    promote out of its parent / demote into the sibling above
;;   r  (or P)    replant: move it anywhere, picked from a list
;;   u / U        undo the last move / put it back under the session it was forked from       x   kill buffer / forget ghost
;;   gr / gR      refresh / re-title with the model                    q   quit

;; No global key is bound; add one yourself, e.g.
;;   (keymap-global-set "C-c v t" #'agent-tree)
;;
;; Optional (both off by default): `agent-tree-llm-enabled' for model titles
;; and summaries, `agent-tree-discord-enabled' for ask-human Discord badges.

;;; Code:

;; `defcustom' ignores a re-load when the variable already has a value, so after
;; `load-file' on a changed file the old defaults would linger.  Remember
;; whether this is a re-load; the end of the file then refreshes them.
(defvar agent-tree--reload nil)
(setq agent-tree--reload (featurep 'agent-tree))
;; Options still at their old default.  Only these get re-evaluated at the end,
;; so a value you set yourself (e.g. `setopt' in your init) survives a re-load.
;; Must be worked out now, before the re-load replaces the old defaults.
(defvar agent-tree--at-default nil)
(setq agent-tree--at-default
      (when agent-tree--reload
        (let (syms)
          (mapatoms
           (lambda (sym)
             (when (and (string-prefix-p "agent-tree-" (symbol-name sym))
                        (not (string-prefix-p "agent-tree--" (symbol-name sym)))
                        (get sym 'standard-value)
                        (boundp sym)
                        (condition-case nil
                            (equal (symbol-value sym)
                                   (eval (car (get sym 'standard-value)) t))
                          (error nil)))
               (push sym syms))))
          syms)))
;; `defface' keeps an existing face's stored definition, so forget ours first;
;; each `defface' below then installs (and applies) its current definition.
(when agent-tree--reload
  (mapatoms (lambda (sym)
              (when (and (facep sym)
                         (string-prefix-p "agent-tree-" (symbol-name sym)))
                (put sym 'face-defface-spec nil)))))

;; The code lives in the agent-tree-*.el files next to this one.
(defconst agent-tree--dir (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding agent-tree's source files.")
(add-to-list 'load-path agent-tree--dir)

;; A re-load (e.g. `load-file' on this file) must re-read the modules too,
;; otherwise edits to them would not show up.
(when agent-tree--reload
  (dolist (module '(agent-tree-core agent-tree-status agent-tree-titles agent-tree-llm agent-tree-events agent-tree-discord agent-tree-remote agent-tree-render agent-tree-commands agent-tree-moves))
    (load (expand-file-name (format "%s.el" module) agent-tree--dir) nil t)))

(require 'agent-tree-core)
(require 'agent-tree-status)
(require 'agent-tree-titles)
(require 'agent-tree-llm)
(require 'agent-tree-events)
(require 'agent-tree-discord)
(require 'agent-tree-remote)
(require 'agent-tree-render)
(require 'agent-tree-commands)
(require 'agent-tree-moves)

(declare-function evil-define-key* "evil")
(declare-function evil-set-initial-state "evil")
(defvar agent-shell-context-sources)

;;;; Mode ---------------------------------------------------------------------

(defvar agent-tree-mode-map (make-sparse-keymap))

(require 'transient)

(transient-define-prefix agent-tree-help ()
  "Keys available in the agent tree."
  [["Open"
    ("RET" "open" agent-tree-open)
    ("o" "other pane" agent-tree-open-other)
    ("O" "here" agent-tree-open-here)
    ("n" "new" agent-tree-new)
    ("N" "new in directory" agent-tree-new-in-directory)
    ("f" "fork" agent-tree-fork)]
   ["Organize"
    ("R" "rename" agent-tree-rename)
    ("E" "set emoji" agent-tree-set-emoji)
    ("a" "archive" agent-tree-archive)
    ("s" "show archived" agent-tree-toggle-show-archived)
    ("F" "filter" agent-tree-filter)
    ("J" "jump to session" agent-tree-jump)
    ("x" "kill" agent-tree-kill)]
   ["Move"
    ("M-j" "down" agent-tree-move-down)
    ("M-k" "up" agent-tree-move-up)
    ("M-h" "out of parent" agent-tree-promote)
    ("M-l" "into parent" agent-tree-demote)
    ("r" "replant" agent-tree-replant)
    ("u" "undo move" agent-tree-undo-move)
    ("U" "restore fork parent" agent-tree-restore-lineage)]]
  [["Fold"
    ("TAB" "toggle" agent-tree-toggle-fold)
    ("zR" "unfold all" agent-tree-unfold-all)
    ("zM" "fold all" agent-tree-fold-all)
    ("z1" "show depth 1 (z1-z9)" (lambda () (interactive) (agent-tree-show-depth 1)))]
   ["Session"
    ("i" "send instruction" agent-tree-instruct)
    ("I" "stop its turn" agent-tree-interrupt)
    ("t" "new task on remote host" agent-tree-new-task)]
   ["Tree"
    ("gr" "refresh" agent-tree-refresh-now)
    ("gR" "re-title" agent-tree-reclassify)
    ("q" "quit" quit-window)]])

(defconst agent-tree--bindings
  '(("RET" . agent-tree-open)
    ("o" . agent-tree-open-other)
    ("O" . agent-tree-open-here)
    ("TAB" . agent-tree-toggle-fold)
    ("<tab>" . agent-tree-toggle-fold)
    ("za" . agent-tree-toggle-fold)
    ("zo" . agent-tree-open-fold)
    ("zc" . agent-tree-close-fold)
    ("zO" . agent-tree-open-fold-rec)
    ("zC" . agent-tree-close-fold-rec)
    ("zR" . agent-tree-unfold-all)
    ("zM" . agent-tree-fold-all)
    ("h" . agent-tree-collapse-or-parent)
    ("l" . agent-tree-expand-or-child)
    ("R" . agent-tree-rename)
    ("E" . agent-tree-set-emoji)
    ("f" . agent-tree-fork)
    ("n" . agent-tree-new)
    ("N" . agent-tree-new-in-directory)
    ("F" . agent-tree-filter)
    ("J" . agent-tree-jump)
    ("i" . agent-tree-instruct)
    ("I" . agent-tree-interrupt)
    ("t" . agent-tree-new-task)
    ("M-j" . agent-tree-move-down)
    ("M-<down>" . agent-tree-move-down)
    ("M-k" . agent-tree-move-up)
    ("M-<up>" . agent-tree-move-up)
    ("M-h" . agent-tree-promote)
    ("M-<left>" . agent-tree-promote)
    ("M-l" . agent-tree-demote)
    ("M-<right>" . agent-tree-demote)
    ("r" . agent-tree-replant)
    ("u" . agent-tree-undo-move)
    ("U" . agent-tree-restore-lineage)
    ("a" . agent-tree-archive)
    ("s" . agent-tree-toggle-show-archived)
    ("P" . agent-tree-replant)
    ("x" . agent-tree-kill)
    ("gr" . agent-tree-refresh-now)
    ("gR" . agent-tree-reclassify)
    ("?" . agent-tree-help)
    ("q" . quit-window)))

(dotimes (i 9)
  (let ((n (1+ i)))
    (push (cons (format "z%d" n)
                (lambda () (interactive) (agent-tree-show-depth n)))
          agent-tree--bindings)))

(define-derived-mode agent-tree-mode special-mode "AgentTree"
  "Major mode for the agent-shell session tree."
  (setq-local truncate-lines t)
  (setq-local cursor-type 'box)
  ;; agent-shell's DWIM commands (e.g. C-c a) paste "context" from the current
  ;; buffer into the session: the region, else the current LINE.  In the tree
  ;; that would paste a tree row into the session you open, so opt out.
  (setq-local agent-shell-context-sources nil)
  (add-hook 'window-size-change-functions #'agent-tree--on-resize nil t)
  (hl-line-mode 1))

(dolist (b agent-tree--bindings)
  (define-key agent-tree-mode-map (kbd (car b)) (cdr b))
  (define-key agent-tree-mode-map (kbd "j") #'next-line)
  (define-key agent-tree-mode-map (kbd "k") #'previous-line))

(with-eval-after-load 'evil
  (evil-set-initial-state 'agent-tree-mode 'normal)
  (dolist (b agent-tree--bindings)
    (evil-define-key* 'normal agent-tree-mode-map (kbd (car b)) (cdr b))))

;;;###autoload
(defun agent-tree (&optional other-layout)
  "Open the *agent tree* buffer.
Uses `agent-tree-default-layout'; with a prefix argument OTHER-LAYOUT, uses
the other one: a panel (`split') or the whole window (`full')."
  (interactive "P")
  (let* ((layout (if other-layout
                     (if (eq agent-tree-default-layout 'split) 'full 'split)
                   agent-tree-default-layout))
         (origin (and (derived-mode-p 'agent-shell-mode)
                      (agent-tree--ensure-uid (current-buffer))))
         (buf (get-buffer-create agent-tree-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'agent-tree-mode) (agent-tree-mode))
      (setq agent-tree--origin-uid origin))
    (let ((win (get-buffer-window buf)))
      (cond
       (win                             ; already visible: just go there
        (select-window win)
        (when (eq layout 'full)
          (delete-other-windows win)
          (set-window-parameter win 'agent-tree-panel nil)))
       ((eq layout 'full)
        (setq win (select-window (display-buffer buf '(display-buffer-same-window))))
        (set-window-parameter win 'agent-tree-panel nil))
       (t
        (setq win (select-window (display-buffer buf (agent-tree--panel-action))))
        (set-window-parameter win 'agent-tree-panel t))))
    ;; Draw once the window exists, so the summary can use its full width.
    (with-current-buffer buf (agent-tree-refresh))
    (agent-tree--remote-ensure-timer)
    (agent-tree--remote-poll t)))


;; On a re-load, re-evaluate the default of every option still at its old
;; default (customize-saved values are still honoured).  `defcustom' ignores a re-load, so a changed default
;; would never show.  (Faces are handled at the top of the file.)
(when agent-tree--reload
  (mapatoms
   (lambda (sym)
     (when (and (memq sym agent-tree--at-default) (get sym 'standard-value))
       (custom-reevaluate-setting sym)))))

(agent-tree--remote-ensure-timer)

(provide 'agent-tree)
;;; agent-tree.el ends here
