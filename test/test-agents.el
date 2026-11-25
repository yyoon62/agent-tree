;;; test-agents.el: sessions remember their agent (Claude, OpenCode) and are resumed with it. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).
;;
;; agent-shell is faked.  Its agent choice is modeled on the real one: new
;; shells and resumes use `agent-shell-preferred-agent-config' when it is
;; (auto . ID), which is what agent-tree binds to pick the agent.

(setq agent-tree-file (agent-tree-test-file))
(agent-tree-test-load)
(setq agent-tree-llm-enabled nil agent-tree-discord-dir "/nonexistent-discord"
      agent-tree-claude-projects-dir (expand-file-name "no-claude" agent-tree-test-tmp))

(define-derived-mode agent-shell-mode fundamental-mode "AS")
(defvar-local agent-shell--state nil)
(defvar agent-shell-preferred-agent-config nil)
(defvar fake-sids (make-hash-table :test 'equal))
(defun agent-shell-session-id (&key shell-buffer) (gethash shell-buffer fake-sids))
(defun agent-shell-last-activity-time (&key shell-buffer) (current-time))
(defun agent-shell-buffers () (seq-filter (lambda (b) (with-current-buffer b (derived-mode-p 'agent-shell-mode))) (buffer-list)))
(defun agent-shell-subscribe-to (&rest _) t)
(defun shell-maker-busy () nil)
(defun shell-maker-set-buffer-name (b n) (with-current-buffer b (rename-buffer n t)))
(defun agent-shell--display-buffer (b) (select-window (display-buffer b '(display-buffer-same-window))))

(defun config-for (id) (list (cons :identifier id) (cons :client-maker (lambda (_b) 'client))))
(defun chosen-agent ()
  "The agent the real agent-shell would start now: the auto-preferred one, else claude-code."
  (pcase agent-shell-preferred-agent-config
    (`(auto . ,id) id)
    ((and id (pred symbolp) (guard id)) id)
    (_ 'claude-code)))
(defun agent-shell--auto-preferred-config ()
  (pcase agent-shell-preferred-agent-config (`(auto . ,id) (config-for id))))

(defvar started nil "Calls to the fake `agent-shell--start' (plists, newest first).")
(defun mk (name sid agent &optional dir)
  (let ((b (generate-new-buffer name)))
    (with-current-buffer b
      (agent-shell-mode)
      (setq default-directory (or dir "/tmp/"))
      (setq agent-shell--state (list (cons :agent-config (config-for agent)))))
    (puthash b sid fake-sids)
    b))
(defun agent-shell--start (&rest args)
  (push args started)
  (mk "Agent @ test" (or (plist-get args :session-id) (format "s-%d" (random 100000)))
      (map-elt (plist-get args :config) :identifier)
      (plist-get args :cwd)))
(advice-add 'agent-shell--start :around #'agent-tree--record-fork)
(defun agent-shell-new-shell ()
  (agent-shell--display-buffer (agent-shell--start :config (config-for (chosen-agent)) :new-session t)))
(defun agent-shell-resume-session (sid)
  (agent-shell--start :config (config-for (chosen-agent)) :session-id sid :new-session t))

(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
(defun row-of (title)
  (with-current-buffer agent-tree-buffer-name
    (goto-char (point-min))
    (let (f) (while (and (not f) (not (eobp)))
               (if (equal (agent-tree--get (agent-tree--uid-at-point) :title) title)
                   (setq f (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
                 (forward-line 1)))
         f)))
(defun goto-title (title)
  (set-buffer agent-tree-buffer-name)
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (agent-tree--get (agent-tree--uid-at-point) :title) title)))
    (forward-line 1)))
(defun set-title (buf title)
  "Session BUF's uid, after checking the tree titled it TITLE (from its name)."
  (let ((uid (agent-tree--ensure-uid buf)))
    (unless (equal (agent-tree--get uid :title) title) (error "Title is %S" (agent-tree--get uid :title)))
    uid))

(message "recording the agent:")
(let* ((c (mk "Claude work" "s-claude" 'claude-code))   ; a buffer's name becomes its title
       (o (mk "OpenCode work" "ses_oc1" 'opencode)))
  (switch-to-buffer c) (delete-other-windows)
  (agent-tree--sync)
  (let ((cu (set-title c "Claude work")) (ou (set-title o "OpenCode work")))
    (check "a Claude buffer is recorded as claude-code" (eq (agent-tree--get cu :agent) 'claude-code))
    (check "an OpenCode buffer is recorded as opencode" (eq (agent-tree--get ou :agent) 'opencode))
    (agent-tree)
    (check "OpenCode row carries the oc tag" (string-match-p " oc OpenCode work" (or (row-of "OpenCode work") "")))
    (check "Claude row has no agent tag" (not (string-match-p " oc " (or (row-of "Claude work") ""))))

    (message "filter by agent:")
    (with-current-buffer agent-tree-buffer-name
      (agent-tree--filter-put :agent '(opencode))
      (check "filter keeps the OpenCode session" (row-of "OpenCode work"))
      (check "filter drops the Claude session" (not (row-of "Claude work")))
      (check "filter line names the agent" (string-match-p "agent: opencode" (agent-tree--filter-line)))
      (agent-tree--filter-put :agent nil))

    (message "fork keeps the agent:")
    (let ((f (with-current-buffer o (agent-shell--start :config (config-for 'opencode)
                                                        :fork-session-id "ses_oc1" :new-session t))))
      (agent-tree--sync)
      (let ((fu (agent-tree--ensure-uid f)))
        (check "fork recorded as opencode" (eq (agent-tree--get fu :agent) 'opencode))
        (check "fork nested under its OpenCode parent" (equal (agent-tree--get fu :parent) ou))))

    (message "resume uses the session's own agent:")
    (let ((kill-buffer-query-functions nil)) (kill-buffer o))
    (setq agent-shell-preferred-agent-config '(auto . claude-code))  ; the user's default is Claude
    (agent-tree-refresh)
    (goto-title "OpenCode work")
    (setq started nil)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))) (agent-tree-open))
    (check "resumed with opencode, not the preferred Claude"
           (eq (map-elt (plist-get (car started) :config) :identifier) 'opencode))
    (check "resumed the right session" (equal (plist-get (car started) :session-id) "ses_oc1"))
    (check "the preferred agent is left as it was" (equal agent-shell-preferred-agent-config '(auto . claude-code)))
    (agent-tree--sync)
    (check "resumed buffer tied to the old node"
           (equal (agent-tree--find-uid-by-session "ses_oc1") ou))
    (setq agent-shell-preferred-agent-config nil)

    (message "sessions saved before agents were tracked count as Claude:")
    (let ((old (agent-tree--new-uid)))
      (puthash old (list :title "Old one" :session-id "s-old" :lineage-known t) agent-tree--meta)
      (check "legacy node is claude-code" (eq (agent-tree--agent-of old) 'claude-code)))

    (message "Claude transcripts are not read for other agents:")
    (let ((read nil))
      (cl-letf (((symbol-function 'agent-tree--claude-parent-session) (lambda (_) (setq read t) nil))
                ((symbol-function 'agent-tree--claude-last-message) (lambda (_) (setq read t) nil)))
        (let ((x (agent-tree--new-uid)))
          (puthash x (list :session-id "ses_x" :agent 'opencode :lineage-known t) agent-tree--meta)
          (agent-tree--infer-parent x) (agent-tree--backfill-snippet x)
          (check "no transcript lookup for an OpenCode session" (not read))
          (agent-tree--put x :agent 'claude-code)
          (agent-tree--infer-parent x)
          (check "Claude sessions still read theirs" read))))))

(message "new sessions:")
(setq agent-tree-agents '(opencode claude-code))
(switch-to-buffer agent-tree-buffer-name)
(agent-tree-refresh)
(goto-title "Claude work")
(setq started nil)
(call-interactively #'agent-tree-new)
(check "n starts the first agent in agent-tree-agents"
       (eq (map-elt (plist-get (car started) :config) :identifier) 'opencode))
(switch-to-buffer agent-tree-buffer-name)
(let ((asked nil))
  (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) "/var/"))
            ((symbol-function 'completing-read)
             (lambda (prompt coll &rest _) (setq asked (cons prompt coll)) "claude-code")))
    (setq started nil)
    (call-interactively #'agent-tree-new-in-directory))
  (check "N asks which agent, offering the configured ones"
         (equal (cdr asked) '("opencode" "claude-code")))
  (check "N starts the agent you picked"
         (eq (map-elt (plist-get (car started) :config) :identifier) 'claude-code)))
(setq agent-tree-agents '(opencode))
(switch-to-buffer agent-tree-buffer-name)
(let ((asked nil))
  (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) "/var/"))
            ((symbol-function 'completing-read) (lambda (&rest _) (setq asked t) "claude-code")))
    (setq started nil)
    (call-interactively #'agent-tree-new-in-directory))
  (check "with one agent configured, N doesn't ask" (not asked))
  (check "... and uses it" (eq (map-elt (plist-get (car started) :config) :identifier) 'opencode)))
(setq agent-tree-agents nil)
(switch-to-buffer agent-tree-buffer-name)
(setq started nil)
(call-interactively #'agent-tree-new)
(check "with agent-tree-agents nil, agent-shell decides (here: its default)"
       (eq (map-elt (plist-get (car started) :config) :identifier) 'claude-code))

(message "FAILS: %d" fails)
