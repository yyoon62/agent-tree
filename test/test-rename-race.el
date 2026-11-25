;;; test-rename-race.el: A name set by hand is never overwritten by an automatic title. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).

(setq agent-tree-file (agent-tree-test-file)) (when (file-exists-p agent-tree-file) (delete-file agent-tree-file))
(agent-tree-test-load)
(setq agent-tree-llm-enabled nil)
(define-derived-mode agent-shell-mode fundamental-mode "AS")
(defvar fake-sids (make-hash-table :test 'equal))
(defun agent-shell-session-id (&key shell-buffer) (gethash shell-buffer fake-sids))
(defun agent-shell-last-activity-time (&key shell-buffer) (current-time))
(defun agent-shell-buffers () (seq-filter (lambda (b) (with-current-buffer b (derived-mode-p 'agent-shell-mode))) (buffer-list)))
(defun agent-shell-subscribe-to (&rest _) t)
(defun shell-maker-busy () nil)
(defun shell-maker-set-buffer-name (b n) (with-current-buffer b (rename-buffer n t)))
(defun mk (name sid) (let ((b (generate-new-buffer name))) (with-current-buffer b (agent-shell-mode)) (puthash b sid fake-sids) b))
(defun ev (buf e &rest data) (agent-tree--on-event buf (list (cons :event e) (cons :data data))))
(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
(dolist (how '(first-prompt llm-retitle agent-title))
  (let ((b (mk "Claude Agent @ young" (format "s-%s" how))))
    (agent-tree--sync)                                  ; registered with its default name
    (with-current-buffer b (rename-buffer (format "my notes %s" how)))   ; user renames by hand -- NO sync yet
    (pcase how
      ('first-prompt (ev b 'input-submitted :prompt "Fix the login test"))
      ('llm-retitle (agent-tree--llm-apply b (buffer-local-value 'agent-tree--turn b) t '((title . "Login test") (emoji . "🔐") (status . "done") (summary . "x"))))
      ('agent-title (ev b 'session-title-changed :title "Agent picked title")))
    (check (format "%s right after a manual rename leaves the name alone" how)
           (equal (buffer-name b) (format "my notes %s" how)))))
(message "FAILS: %d" fails)
