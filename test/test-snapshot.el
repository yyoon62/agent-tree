;;; test-snapshot.el: agent-tree-snapshot.py reads a host's Claude sessions correctly. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).
;;
;; Builds a fake HOME (live "claude" processes are real `sleep' processes so the
;; liveness check is real), runs the script against it and checks the JSON.

(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))

(defvar script (expand-file-name "agent-tree-snapshot.py" agent-tree-test-root))
(defvar home (expand-file-name "snap-home" agent-tree-test-tmp))
(defvar now (float-time))

(defun write-json-lines (file entries)
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (dolist (e entries) (insert (json-serialize e) "\n"))))

(defun msg (role text) (list :type role :cwd "/srv/app" :message (list :role role :content text)))
(defun asst (text) (list :type "assistant" :message (list :role "assistant" :content (vector (list :type "text" :text text)))))
(defun touch-age (file seconds-ago)
  (set-file-times file (time-subtract (current-time) seconds-ago)))

(defun run-snapshot (&rest args)
  "Run the script with HOME=`home'; return the parsed JSON (alist) or the raw output."
  (let ((process-environment (append (list (concat "HOME=" home)
                                           (concat "ASK_HUMAN_STATE_DIR=" home "/.ask-human/sessions")
                                           "TMUX_TMPDIR=/nonexistent")
                                     process-environment)))
    (with-temp-buffer
      (let ((code (apply #'call-process "python3" nil t nil script args)))
        (goto-char (point-min))
        (if (eq code 0)
            (json-parse-string (buffer-string) :object-type 'alist :array-type 'list
                               :null-object nil :false-object nil)
          (buffer-string))))))
(defun by-sid (data sid)
  (seq-find (lambda (s) (equal (alist-get 'sid s) sid)) (alist-get 'sessions data)))

(unless (executable-find "python3") (message "(snapshot test not run: no python3)") (message "FAILS: 0") (kill-emacs 0))

;; ---- fixture -----------------------------------------------------------------
(let* ((live-claude (start-process "fake-claude" nil "sleep" "300"))
       (live-server (start-process "fake-mcp" nil "sleep" "300"))
       (cpid (process-id live-claude)) (spid (process-id live-server))
       (sid-live "11111111-0000-0000-0000-000000000001")
       (sid-fork "22222222-0000-0000-0000-000000000002")
       (sid-ai   "33333333-0000-0000-0000-000000000003")
       (sid-old  "44444444-0000-0000-0000-000000000004")
       (sid-big  "55555555-0000-0000-0000-000000000005")
       (sid-dead "66666666-0000-0000-0000-000000000006")
       (sid-groot "88888888-0000-0000-0000-000000000008")
       (proj (expand-file-name ".claude/projects/-srv-app" home)))
  (make-directory (expand-file-name ".claude/sessions" home) t)
  (make-directory (expand-file-name ".ask-human/sessions" home) t)
  ;; one live Claude process, plus a leftover file for a process that is gone, plus a .key file
  (write-region (json-serialize (list :pid cpid :sessionId sid-live :cwd "/srv/app" :status "busy" :name "Fix the login bug"
                                      :startedAt (* 1000 (- now 600)) :updatedAt (* 1000 now) :entrypoint "cli"))
                nil (expand-file-name (format ".claude/sessions/%d.json" cpid) home))
  (write-region (json-serialize (list :pid 99999999 :sessionId sid-dead :cwd "/srv/app" :status "idle" :name "Ghost"))
                nil (expand-file-name ".claude/sessions/99999999.json" home))
  (write-region "SECRET-KEY-MATERIAL-DO-NOT-READ" nil (expand-file-name (format ".claude/sessions/%d.abcdef.key" cpid) home))
  ;; transcripts
  (write-json-lines (expand-file-name (concat sid-live ".jsonl") proj)
                    (list (msg "user" "fix the login bug")
                          (asst "Found it. Patch auth.py or add a flag? Which do you prefer?")
                          (list :type "user" :message (list :role "user" :content (vector (list :type "tool_result" :tool_use_id "x" :content "NOISE-TOOL-OUTPUT"))))))
  (write-json-lines (expand-file-name (concat sid-fork ".jsonl") proj)
                    (list (list :type "user" :cwd "/srv/app" :forkedFrom (list :sessionId sid-live :messageUuid "m")
                                :message (list :role "user" :content "try the flag approach"))
                          (asst "Added the flag. Tests pass.")
                          (list :type "ai-title" :aiTitle "Flag work (ai)")
                          (list :type "custom-title" :customTitle "Flag approach")))
  (write-json-lines (expand-file-name (concat sid-ai ".jsonl") proj)
                    (list (msg "user" "refactor the parser") (asst "Done.") (list :type "ai-title" :aiTitle "Parser refactor")))
  (write-json-lines (expand-file-name (concat sid-old ".jsonl") proj) (list (msg "user" "ancient") (asst "old")))
  (touch-age (expand-file-name (concat sid-old ".jsonl") proj) (* 10 86400))
  ;; a big transcript: first prompt in the head, the ending only in the tail, a custom title near the end
  (let ((entries (list (msg "user" "HEAD-PROMPT build the thing"))))
    (dotimes (i 3000) (push (if (cl-evenp i) (msg "user" (make-string 400 ?x)) (asst (make-string 400 ?y))) entries))
    (push (asst "LAST_MARKER final state: migration done, rollback plan?") entries)
    (push (list :type "custom-title" :customTitle "Big migration") entries)
    (write-json-lines (expand-file-name (concat sid-big ".jsonl") proj) (nreverse entries)))
  ;; ask-human: Discord mode, waiting; the MCP server's parents include the live claude pid
  (write-region (json-serialize (list :pid spid :ancestors (vector cpid 1) :thread "ask-human · test" :waiting t :updated now))
                nil (expand-file-name (format ".ask-human/sessions/%d.json" spid) home))
  ;; groot: a closed session waiting on you, an old one it is running a turn of, an
  ;; idle one (no Discord info), and the live ask-human session also handed to it
  (write-json-lines (expand-file-name (concat sid-groot ".jsonl") proj) (list (msg "user" "groot job") (asst "working on it")))
  (touch-age (expand-file-name (concat sid-groot ".jsonl") proj) (* 10 86400))
  (make-directory (expand-file-name ".ask-human/groot" home) t)
  (write-region (json-serialize
                 (list (intern (concat ":" sid-ai)) (list :thread "parser thread" :thread_id "1" :state "waiting" :updated now :handoff :false)
                       (intern (concat ":" sid-groot)) (list :thread "groot job" :thread_id "2" :state "working" :updated now :handoff :false)
                       (intern (concat ":" sid-fork)) (list :thread "fork thread" :thread_id "3" :state "idle" :updated now :handoff :false)
                       (intern (concat ":" sid-live)) (list :thread "groot name" :thread_id "4" :state "idle" :updated now :handoff t)))
                nil (expand-file-name ".ask-human/groot/status.json" home))

  (message "reading a host's sessions:")
  (let* ((data (run-snapshot "--days" "1"))
         (live (and (listp data) (by-sid data sid-live))))
    (check "the script runs and prints one JSON object" (and (listp data) (equal (alist-get 'version data) 1)))
    (check "host name and time are reported" (and (alist-get 'host data) (numberp (alist-get 'time data))))
    (check "a live process is alive, with its busy status and pid" (and live (alist-get 'alive live) (equal (alist-get 'status live) "busy") (= (alist-get 'pid live) cpid)))
    (check "title comes from the live process's name" (and (equal (alist-get 'title live) "Fix the login bug") (equal (alist-get 'title_source live) "name")))
    (check "cwd and first/last text are read from the transcript" (and (equal (alist-get 'cwd live) "/srv/app") (equal (alist-get 'first_prompt live) "fix the login bug") (string-match-p "Which do you prefer" (alist-get 'last_text live))))
    (check "tool output is not mistaken for a message" (not (string-match-p "NOISE-TOOL-OUTPUT" (json-serialize (list :t (or (alist-get 'last_text live) ""))))))
    (message "Discord join:")
    (check "the Discord thread is attached to the right session through the parent pids" (equal (alist-get 'thread (alist-get 'discord live)) "ask-human · test"))
    (check "and its waiting flag" (eq (alist-get 'waiting (alist-get 'discord live)) t))
    (check "other sessions have no Discord info" (null (alist-get 'discord (by-sid data sid-fork))))
    (message "groot:")
    (let ((ai (alist-get 'discord (by-sid data sid-ai))))
      (check "a closed session groot replied in is on Discord, via groot, waiting on you"
             (and ai (eq (alist-get 'groot ai) t) (eq (alist-get 'waiting ai) t) (equal (alist-get 'thread ai) "parser thread"))))
    (let ((g (by-sid data sid-groot)))
      (check "a session groot is running a turn of is listed even when older than --days" g)
      (check "and marked working, not waiting" (and g (eq (alist-get 'working (alist-get 'discord g)) t) (not (alist-get 'waiting (alist-get 'discord g))))))
    (let ((d (alist-get 'discord live)))
      (check "a handed-off live session keeps ask-human's thread and waiting flag, and is marked groot"
             (and (equal (alist-get 'thread d) "ask-human · test") (eq (alist-get 'waiting d) t) (eq (alist-get 'groot d) t))))
    (message "closed sessions, titles and lineage:")
    (let ((fork (by-sid data sid-fork)))
      (check "a transcript with no live process is listed as not alive" (and fork (not (alist-get 'alive fork))))
      (check "its fork parent is read from the transcript" (equal (alist-get 'fork_parent fork) sid-live))
      (check "a custom title beats an ai title" (and (equal (alist-get 'title fork) "Flag approach") (equal (alist-get 'title_source fork) "custom"))))
    (check "an ai title is used when nothing better exists" (let ((a (by-sid data sid-ai))) (and (equal (alist-get 'title a) "Parser refactor") (equal (alist-get 'title_source a) "ai"))))
    (check "a transcript older than --days is left out" (null (by-sid data sid-old)))
    (check "a session file whose process is gone is ignored (no Ghost row)" (null (by-sid data sid-dead)))
    (check "the .key file is never read or echoed" (not (string-match-p "SECRET-KEY-MATERIAL" (json-serialize (list :all (format "%S" data))))))
    (message "big transcripts:")
    (let ((big (by-sid data sid-big)))
      (check "the head still gives the first prompt" (and big (string-match-p "HEAD-PROMPT" (or (alist-get 'first_prompt big) ""))))
      (check "the tail gives the last message" (string-match-p "LAST_MARKER" (or (alist-get 'last_text big) "")))
      (check "a title placed late in the file is found" (equal (alist-get 'title big) "Big migration")))
    (check "last_text is capped (the output stays small)" (cl-every (lambda (s) (<= (length (or (alist-get 'last_text s) "")) 1001)) (alist-get 'sessions data)))
    (check "sessions are newest first" (let ((acts (mapcar (lambda (s) (alist-get 'activity s)) (alist-get 'sessions data)))) (equal acts (sort (copy-sequence acts) #'>))))
    (message "options and edge cases:")
    (check "--max limits how many closed sessions are described" (<= (length (alist-get 'sessions (run-snapshot "--days" "1" "--max" "2"))) 3))
    (check "a longer --days brings the old transcript back" (by-sid (run-snapshot "--days" "30") sid-old)))
  (let ((empty (expand-file-name "empty-home" agent-tree-test-tmp)))
    (make-directory empty t)
    (let ((home empty))
      (let ((data (run-snapshot)))
        (check "an empty home (no ~/.claude at all) is fine: no sessions, no crash" (and (listp data) (null (alist-get 'sessions data)))))))
  (check "running it does not modify anything it reads" (file-exists-p (expand-file-name (format ".claude/sessions/%d.json" cpid) home)))
  (delete-process live-claude) (delete-process live-server))

;; ---- tmux (only where tmux exists) ---------------------------------------------
(if (not (executable-find "tmux"))
    (message "(tmux part not run: tmux is not installed here)")
  (let* ((tdir (expand-file-name "tmux" agent-tree-test-tmp))
         (process-environment (cons (concat "TMUX_TMPDIR=" tdir) process-environment))
         (h2 (expand-file-name "tmux-home" agent-tree-test-tmp))
         (sid "77777777-0000-0000-0000-000000000007"))
    (make-directory tdir t) (make-directory (expand-file-name ".claude/sessions" h2) t)
    (make-directory (expand-file-name ".claude/projects/-srv" h2) t)
    (call-process "tmux" nil nil nil "new-session" "-d" "-s" "work" "sh -c 'sleep 300 & wait'")
    (sleep-for 1)
    (let* ((pane-pid (string-to-number (with-temp-buffer (call-process "tmux" nil t nil "list-panes" "-a" "-F" "#{pane_pid}") (buffer-string))))
           (child (string-to-number (with-temp-buffer (call-process "pgrep" nil t nil "-P" (number-to-string pane-pid) "sleep") (car (split-string (buffer-string)))))))
      (write-region (json-serialize (list :pid child :sessionId sid :cwd "/srv" :status "idle" :name "In tmux")) nil
                    (expand-file-name (format ".claude/sessions/%d.json" child) h2))
      (write-json-lines (expand-file-name (concat sid ".jsonl") (expand-file-name ".claude/projects/-srv" h2)) (list (msg "user" "hi") (asst "hello")))
      (let* ((home h2) (data (run-snapshot)) (s (by-sid data sid)))
        (check "a live session inside tmux reports its tmux session, window and pane"
               (and s (equal (alist-get 'session (alist-get 'tmux s)) "work") (alist-get 'pane (alist-get 'tmux s))))
        (check "and the snapshot says a tmux server exists" (eq (alist-get 'tmux data) t))))
    (call-process "tmux" nil nil nil "kill-server")))

;; ---- what else the snapshot says, and what it never does -------------------------------------
(message "home, and no Emacs:")
(let* ((h3 (expand-file-name "emacs-home" agent-tree-test-tmp))
       (marker (expand-file-name "emacsclient-was-called" agent-tree-test-tmp))
       (fake-ec (expand-file-name "emacsclient" agent-tree-test-tmp)))
  (make-directory (expand-file-name ".claude/projects" h3) t)
  (let* ((home h3) (data (run-snapshot)))
    (check "the snapshot reports the host's home directory (for \"~\" in new sessions)"
           (equal (alist-get 'home data) h3)))
  (write-region (format "#!/bin/sh\ntouch %s\n" marker) nil fake-ec)
  (set-file-modes fake-ec #o755)
  (let* ((home h3) (process-environment (cons (concat "PATH=" agent-tree-test-tmp ":" (getenv "PATH")) process-environment)))
    (run-snapshot)
    (check "no Emacs is ever contacted (not even an emacsclient on PATH)" (not (file-exists-p marker)))))

;; ---- OpenCode's SQLite database -------------------------------------------------
;; A fake database with the columns the script reads, in OpenCode 2.x's layout.
(message "OpenCode sessions:")
(let* ((h4 (expand-file-name "oc-home" agent-tree-test-tmp))
       (db (expand-file-name ".local/share/opencode/opencode.db" h4))
       (ms (lambda (secs-ago) (truncate (* 1000 (- now secs-ago))))))
  (make-directory (file-name-directory db) t)
  (make-directory (expand-file-name ".claude/projects" h4) t)
  (let ((sql (concat
              "CREATE TABLE session_v2 (id text PRIMARY KEY, project_id text, parent_id text,"
              " fork_session_id text, directory text, title text, time_created integer,"
              " time_updated integer, time_busy integer, time_idle integer, time_archived integer);"
              "CREATE TABLE session_message (id text PRIMARY KEY, session_id text, type text,"
              " seq integer, data text);"
              "CREATE TABLE session_part (message_id text, session_id text, ordinal integer,"
              " type text, data text);"
              ;; idle, with a fork; busy; a subagent child; archived; old; never used
              (format "INSERT INTO session_v2 VALUES ('ses_a','p',NULL,NULL,'/srv/app','Fix parser',%d,%d,%d,%d,NULL);"
                      (funcall ms 600) (funcall ms 60) (funcall ms 120) (funcall ms 60))
              (format "INSERT INTO session_v2 VALUES ('ses_b','p',NULL,'ses_a','/srv/app','Try other fix',%d,%d,%d,%d,NULL);"
                      (funcall ms 300) (funcall ms 10) (funcall ms 10) (funcall ms 200))
              (format "INSERT INTO session_v2 VALUES ('ses_child','p','ses_a',NULL,'/srv/app','subagent',%d,%d,NULL,NULL,NULL);"
                      (funcall ms 100) (funcall ms 50))
              (format "INSERT INTO session_v2 VALUES ('ses_arch','p',NULL,NULL,'/srv','Archived',%d,%d,NULL,NULL,%d);"
                      (funcall ms 100) (funcall ms 50) (funcall ms 40))
              (format "INSERT INTO session_v2 VALUES ('ses_old','p',NULL,NULL,'/srv','Old',%d,%d,NULL,NULL,NULL);"
                      (funcall ms (* 30 86400)) (funcall ms (* 30 86400)))
              (format "INSERT INTO session_v2 VALUES ('ses_empty','p',NULL,NULL,'/srv',NULL,%d,%d,NULL,NULL,NULL);"
                      (funcall ms 100) (funcall ms 100))
              "INSERT INTO session_message VALUES ('m1','ses_a','user',1,'{\"text\":\"The parser drops comments\"}');"
              "INSERT INTO session_message VALUES ('m2','ses_a','assistant',2,'{\"finish\":\"stop\"}');"
              "INSERT INTO session_message VALUES ('m3','ses_a','user',3,'{\"text\":\"now add a test\"}');"
              "INSERT INTO session_message VALUES ('m4','ses_a','assistant',4,'{\"finish\":\"stop\"}');"
              "INSERT INTO session_part VALUES ('m4','ses_a',0,'reasoning','{\"type\":\"reasoning\",\"text\":\"thinking\"}');"
              "INSERT INTO session_part VALUES ('m4','ses_a',1,'text','{\"type\":\"text\",\"text\":\"Added test_comments. Should I also cover nested ones?\"}');")))
    (call-process "python3" nil nil nil "-c"
                  "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit()"
                  db sql))
  (let* ((home h4) (data (run-snapshot "--days" "3"))
         (a (by-sid data "ses_a")) (b (by-sid data "ses_b")))
    (check "an OpenCode session is listed, tagged with its agent"
           (and a (equal (alist-get 'agent a) "opencode")))
    (check "title, directory and prompts come from the database"
           (and (equal (alist-get 'title a) "Fix parser") (equal (alist-get 'cwd a) "/srv/app")
                (equal (alist-get 'first_prompt a) "The parser drops comments")
                (equal (alist-get 'last_prompt a) "now add a test")))
    (check "the last text is the assistant's text, not its reasoning"
           (equal (alist-get 'last_text a) "Added test_comments. Should I also cover nested ones?"))
    (check "an idle session is not alive" (not (alist-get 'alive a)))
    (check "a session busy since it was last idle is alive and busy"
           (and b (alist-get 'alive b) (equal (alist-get 'status b) "busy")))
    (check "a fork knows its parent" (equal (alist-get 'fork_parent b) "ses_a"))
    (check "subagent, archived, old and never-used sessions are left out"
           (not (or (by-sid data "ses_child") (by-sid data "ses_arch")
                    (by-sid data "ses_old") (by-sid data "ses_empty"))))))
(message "no OpenCode installed:")
(let* ((home (expand-file-name "emacs-home" agent-tree-test-tmp)) (data (run-snapshot)))
  (check "the snapshot still works without an OpenCode database" (and (listp data) (assq 'sessions data))))

(message "FAILS: %d" fails)
