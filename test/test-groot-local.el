;;; test-groot-local.el: local sessions pick up groot's state (Discord badge, waiting). -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).

(setq agent-tree-file (agent-tree-test-file)) (when (file-exists-p agent-tree-file) (delete-file agent-tree-file))
(agent-tree-test-load)
(setq agent-tree-llm-enabled nil)

(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))

(let* ((dir (expand-file-name "ask-human/sessions" agent-tree-test-tmp))
       (gdir (expand-file-name "ask-human/groot" agent-tree-test-tmp))
       (buf (get-buffer-create "fake shell"))
       (pids '((buf . 4242))))
  (make-directory dir t) (make-directory gdir t)
  (setq agent-tree-discord-dir dir)
  (with-temp-file (expand-file-name "status.json" gdir)
    (insert (json-serialize
             (list :sid-wait (list :thread "groot thread" :state "waiting" :handoff :false)
                   :sid-idle (list :thread "idle thread" :state "idle" :handoff :false)
                   :sid-handed (list :thread "handed" :state "idle" :handoff t)))))
  (cl-letf* ((sid nil)
             ((symbol-function 'agent-tree--buffer-pid) (lambda (_b) (alist-get 'buf pids)))
             ((symbol-function 'agent-tree--session-id) (lambda (_b) sid)))
    (setq agent-tree--discord-sessions nil
          agent-tree--groot-status (agent-tree--read-groot-status))
    (message "groot status, local sessions:")
    (check "groot's status file is read" (hash-table-p agent-tree--groot-status))
    (setq sid "sid-wait")
    (let ((s (agent-tree--discord-session buf)))
      (check "a session groot replied in is on Discord and waiting, though not in Discord mode"
             (and s (plist-get s :waiting) (plist-get s :groot) (equal (plist-get s :thread) "groot thread"))))
    (check "its badge says via groot" (string-match-p "via groot" (or (get-text-property 0 'help-echo (agent-tree--discord-badge buf)) "")))
    (setq sid "sid-idle")
    (check "an idle groot session not in Discord mode has no badge" (null (agent-tree--discord-session buf)))
    (setq sid "sid-handed"
          agent-tree--discord-sessions (list (list :pid 1 :ancestors (list 4242) :thread "ask-human · x" :waiting nil)))
    (let ((s (agent-tree--discord-session buf)))
      (check "a handed-off session in Discord mode keeps ask-human's thread, marked groot, not waiting"
             (and s (equal (plist-get s :thread) "ask-human · x") (plist-get s :groot) (not (plist-get s :waiting)))))
    (setq sid "unknown")
    (let ((s (agent-tree--discord-session buf)))
      (check "a Discord-mode session groot doesn't know is unchanged" (and s (not (plist-get s :groot)))))
    (setq agent-tree--discord-sessions nil sid nil)
    (check "no session id and no Discord mode: no badge" (null (agent-tree--discord-session buf)))))

(message "FAILS: %d" fails)
