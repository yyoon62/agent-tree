;;; test-reload.el: loading the file again refreshes changed option defaults and faces. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).

(agent-tree-test-load)
(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
;; Simulate a running Emacs that still holds the values from an older version.
(setq agent-tree-panel-side 'above agent-tree-title-max 40)
(face-spec-set 'agent-tree-time '((t :inherit font-lock-comment-face)) 'face-defface-spec)
(agent-tree-test-load)                  ; what M-: (load-file ...) does
(check "changed option defaults are refreshed" (and (eq agent-tree-panel-side 'below) (= agent-tree-title-max 24)))
(check "changed face definitions are refreshed" (eq (face-attribute 'agent-tree-time :inherit) 'shadow))
(message "reloading re-reads the modules too:")
(fset 'agent-tree--time-of (lambda (_) 'stale))   ; as if an older module version were loaded
(agent-tree-test-load)
(check "a re-load restores module code that changed" (equal (agent-tree--time-of "no-such-session") 0))
(message "FAILS: %d" fails)
