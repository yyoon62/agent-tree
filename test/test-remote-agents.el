;;; test-remote-agents.el: remote sessions remember their agent; RET and t start the right one. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).
;;
;; The snapshot is applied directly (test-remote covers the ssh side); the
;; host is marked as just synced.  agent-shell is faked: its preferred config
;; follows `agent-shell-preferred-agent-config' like the real one.

(setq agent-tree-file (agent-tree-test-file))
(agent-tree-test-load)
(setq agent-tree-llm-enabled nil agent-tree-discord-dir "/nonexistent-discord"
      agent-tree-remote-hosts '(("pi" :ssh "pi")) agent-tree-remote-interval 3600
      agent-tree-remote-mirror-dir (expand-file-name "mirror/" agent-tree-test-tmp)
      agent-tree-remote-ssh-program "/nonexistent-ssh")

(advice-add 'agent-tree--remote-fetch :override #'ignore)   ; no ssh here; test-remote covers it
(define-derived-mode agent-shell-mode fundamental-mode "AS")
(defvar agent-shell-preferred-agent-config nil)
(defvar fake-sids (make-hash-table :test 'equal))
(defun agent-shell-session-id (&key shell-buffer) (gethash shell-buffer fake-sids))
(defun agent-shell-last-activity-time (&key shell-buffer) (current-time))
(defun agent-shell-buffers () (seq-filter (lambda (b) (with-current-buffer b (derived-mode-p 'agent-shell-mode))) (buffer-list)))
(defun agent-shell-subscribe-to (&rest _) t)
(defun shell-maker-busy () nil)
(defun shell-maker-set-buffer-name (b n) (with-current-buffer b (rename-buffer n t)))
(defun agent-shell--auto-preferred-config ()
  (let ((id (pcase agent-shell-preferred-agent-config (`(auto . ,id) id) (_ 'claude-code))))
    (list (cons :identifier id) (cons :client-maker (lambda (_b) 'client)))))
(defvar started nil "Calls to the fake `agent-shell--start' (plists, newest first).")
(defun agent-shell--start (&rest args)
  (push args started)
  (let ((b (let ((default-directory (plist-get args :cwd))) (generate-new-buffer "Agent @ pi"))))
    (with-current-buffer b (agent-shell-mode))
    b))
(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
(defun started-agent () (map-elt (plist-get (car started) :config) :identifier))

(defvar now (float-time))
(defun sess (sid agent title alive)
  `((sid . ,sid) ,@(and agent `((agent . ,agent))) (cwd . "/home/pi/app") (title . ,title)
    (alive . ,alive) (status . nil) (activity . ,now) (started . ,(- now 60))
    (first_prompt . "hello") (last_prompt . "go") (last_text . "Done.")
    (fork_parent . nil) (tmux . nil) (discord . nil)))

(agent-tree--remote-set "pi" :ok t :time (float-time) :attempt (float-time) :home "/home/pi")
(agent-tree--remote-apply
 "pi" `((home . "/home/pi")
        (sessions . (,(sess "c-1" "claude-code" "Claude on pi" nil)
                     ,(sess "ses_oc9" "opencode" "OpenCode on pi" nil)
                     ,(sess "c-old" nil "Old snapshot format" nil)))))
(agent-tree--remote-set "pi" :ok t :time (float-time))

(message "snapshot -> agent:")
(check "claude-code session recorded" (eq (agent-tree--get "pi:c-1" :agent) 'claude-code))
(check "opencode session recorded" (eq (agent-tree--get "pi:ses_oc9" :agent) 'opencode))
(check "a session from an older snapshot script counts as Claude"
       (eq (agent-tree--get "pi:c-old" :agent) 'claude-code))

(switch-to-buffer (get-buffer-create "*scratch*")) (delete-other-windows)
(agent-tree)
(defun row (title)
  (car (seq-filter (lambda (l) (string-match-p (regexp-quote title) l))
                   (split-string (with-current-buffer agent-tree-buffer-name
                                   (buffer-substring-no-properties (point-min) (point-max)))
                                 "\n"))))
(check "remote OpenCode row has both the host and agent tags"
       (string-match-p "pi oc OpenCode on pi" (or (row "OpenCode on pi") "")))

(message "RET resumes with the session's agent:")
(setq agent-shell-preferred-agent-config '(auto . claude-code))
(with-current-buffer agent-tree-buffer-name
  (agent-tree--goto-uid "pi:ses_oc9")
  (setq started nil)
  (agent-tree-open))
(check "an OpenCode session is resumed with opencode" (eq (started-agent) 'opencode))
(check "... by its id" (equal (plist-get (car started) :session-id) "ses_oc9"))
(check "... and runs on the host (wrapped config)" (map-elt (plist-get (car started) :config) :agent-tree-remote))
(with-current-buffer agent-tree-buffer-name
  (agent-tree-refresh)
  (agent-tree--goto-uid "pi:c-1")
  (setq started nil)
  (agent-tree-open))
(check "a Claude session is resumed with claude-code" (eq (started-agent) 'claude-code))
(setq agent-shell-preferred-agent-config nil)

(message "t asks for the agent:")
(setq agent-tree-agents '(claude-code opencode))
(let (asked)
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "~/proj"))
            ((symbol-function 'completing-read)
             (lambda (prompt coll &rest _) (setq asked (cons prompt coll)) "opencode")))
    (with-current-buffer agent-tree-buffer-name
      (agent-tree--goto-uid "pi:c-1")
      (setq started nil)
      (agent-tree-new-task)))
  (check "t asks which agent to run on the host" (and asked (string-match-p "pi" (car asked))))
  (check "t starts the agent you picked" (eq (started-agent) 'opencode))
  (check "t starts a new session (no id)" (null (plist-get (car started) :session-id))))

(message "the agent's PATH on the host includes OpenCode's install dir:")
(check "~/.opencode/bin on the remote PATH"
       (seq-some (lambda (e) (string-match-p "\\.opencode/bin" e)) agent-tree-remote-agent-env))

(message "FAILS: %d" fails)
