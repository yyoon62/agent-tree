;;; test-host-daemon.el: end to end against a real Emacs daemon standing in for the always-on host. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).
;;
;; A separate `emacs --fg-daemon' plays the Raspberry Pi: it loads agent-tree,
;; and its agent-shell is stubbed (two "running" sessions; sends are recorded).
;; This Emacs plays the Mac.  `ssh' is a script that runs the remote command
;; through a real `sh -c', so quoting meets a real shell; emacsclient really
;; talks to the daemon.  Covers: the snapshot asking the host's Emacs, rows,
;; i (instruct), t (new task), I (interrupt), RET, and error messages.

(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
(defun wait-for (pred &optional secs)
  (let ((t0 (float-time)))
    (while (and (not (funcall pred)) (< (- (float-time) t0) (or secs 15)))
      (accept-process-output nil 0.05))
    (funcall pred)))

(unless (and (executable-find "emacsclient") (executable-find "python3"))
  (message "(daemon test not run: needs emacsclient and python3)") (message "FAILS: 0") (kill-emacs 0))

(defvar server (format "at-host-test-%d" (emacs-pid)))
(defvar ec (format "emacsclient -s %s" server))
(defvar tmp agent-tree-test-tmp)

;; ---- the "Pi": a real daemon with agent-tree and stubbed agent-shell ---------------------
(defvar daemon-init (expand-file-name "daemon-init.el" tmp))
(with-temp-file daemon-init
  (insert (format "(setq agent-tree-file %S)\n" (expand-file-name "pi-tree.eld" tmp))
          (format "(load %S nil t)\n" (expand-file-name "agent-tree.el" agent-tree-test-root))
          "(setq agent-tree-llm-enabled nil agent-tree-discord-dir \"/nonexistent\")
(define-derived-mode agent-shell-mode fundamental-mode \"AS\")
(defvar fake-sids (make-hash-table :test 'equal))
(defvar-local fake-busy nil)
(defvar fake-inserted nil) (defvar fake-queued nil) (defvar fake-interrupted nil) (defvar fake-started nil)
(defun agent-shell-session-id (&key shell-buffer) (gethash shell-buffer fake-sids))
(defun agent-shell-last-activity-time (&key shell-buffer) (ignore shell-buffer) (current-time))
(defun agent-shell-buffers () (seq-filter (lambda (b) (with-current-buffer b (derived-mode-p 'agent-shell-mode))) (buffer-list)))
(defun agent-shell-subscribe-to (&rest _) t)
(defun shell-maker-busy () fake-busy)
(defun shell-maker-set-buffer-name (b n) (with-current-buffer b (rename-buffer n t)))
(defun agent-shell-insert (&rest args) (push args fake-inserted))
(defun agent-shell-prompt-queue (p) (push p fake-queued))
(defun agent-shell-interrupt (&optional force) (push (list force (agent-shell-session-id :shell-buffer (current-buffer))) fake-interrupted))
(defun agent-shell--auto-preferred-config () nil)
(defun agent-shell-anthropic-make-claude-code-config () '((:identifier . claude-code)))
(defun agent-shell--start (&rest args)
  (let ((b (generate-new-buffer \"Claude Agent @ pi\")))
    (with-current-buffer b (agent-shell-mode))
    (puthash b (format \"cccccccc-0000-0000-0000-%012d\" (length fake-started)) fake-sids)
    (push (list args default-directory) fake-started) b))
(defun fake-mk (title sid status busy)
  (let ((b (generate-new-buffer (concat \"agent: \" title))))
    (with-current-buffer b (agent-shell-mode) (setq default-directory \"/tmp/\" fake-busy busy))
    (puthash b sid fake-sids)
    (agent-tree--sync)
    (let ((u (agent-tree--ensure-uid b)))
      (agent-tree--put u :title title) (agent-tree--put u :title-source 'user) (agent-tree--put u :title-fixed t)
      (agent-tree--put u :summary (concat \"summary of \" title)))
    (with-current-buffer b (setq agent-tree--status status))))
(fake-mk \"Billing migration\" \"aaaaaaaa-0000-0000-0000-00000000000a\" 'needs-input nil)
(fake-mk \"Nightly build\" \"bbbbbbbb-0000-0000-0000-00000000000b\" 'working t)
"))
(defvar daemon (start-process "pi-daemon" " *pi-daemon*" "emacs" "-Q" (concat "--fg-daemon=" server) "-l" daemon-init))
(defun on-pi (form)
  "Evaluate FORM (a string) in the daemon; return what it prints."
  (string-trim (with-temp-buffer (call-process "emacsclient" nil t nil "-s" server "-e" form) (buffer-string))))
(check "the stand-in host's Emacs daemon is up" (wait-for (lambda () (equal (on-pi "(featurep 'agent-tree-host)") "t")) 20))

;; ---- the "Mac" ------------------------------------------------------------------------------
(setq agent-tree-file (agent-tree-test-file))
(agent-tree-test-load)
(setq agent-tree-llm-enabled nil agent-tree-discord-dir "/nonexistent-discord"
      agent-tree-remote-hosts '(("pi" :ssh "pi")) agent-tree-remote-interval 3600
      agent-tree-remote-emacsclient ec)
(define-derived-mode agent-shell-mode fundamental-mode "AS")
(defun agent-shell-buffers () nil)
(defvar fake-home (expand-file-name "pi-home" tmp))
(make-directory fake-home t)
(defvar ssh (expand-file-name "ssh-sh" tmp))
(write-region (concat "#!/bin/sh\n"
                      "# A stand-in for ssh: the LAST argument is the remote command, run by a real shell.\n"
                      "for last; do :; done\n"
                      "case \"$last\" in\n"
                      "  *python3*|-) ;;\n"
                      "esac\n"
                      "while [ \"$1\" != python3 ] && [ $# -gt 1 ]; do shift; done\n"
                      "if [ \"$1\" = python3 ]; then\n"
                      (format "  exec env HOME=%s sh -c \"$*\"\n" fake-home)
                      "fi\n"
                      "exec sh -c \"$last\"\n")
              nil ssh)
(set-file-modes ssh #o755)
(setq agent-tree-remote-ssh-program ssh)
(defun fetch () (agent-tree--remote-fetch "pi")
  (wait-for (lambda () (null (plist-get (gethash "pi" agent-tree--remote-state) :process)))))
(defun tree-text () (with-current-buffer agent-tree-buffer-name (buffer-substring-no-properties (point-min) (point-max))))
(defun row (title) (car (seq-filter (lambda (l) (string-match-p (regexp-quote title) l)) (split-string (tree-text) "\n"))))
(defun uid-of (title) (car (seq-find (lambda (e) (equal (plist-get (cdr e) :title) title))
                                     (let (l) (maphash (lambda (k v) (push (cons k v) l)) agent-tree--meta) l))))
(defun at (title) (with-current-buffer agent-tree-buffer-name (agent-tree--goto-uid (uid-of title))))
(defvar last-message nil)
(advice-add 'message :before (lambda (fmt &rest args) (when fmt (setq last-message (apply #'format-message fmt args)))) '((name . capture)))
(defun send-compose (text)
  "Write TEXT into the compose buffer and press C-c C-c."
  (with-current-buffer "*agent-tree compose*" (insert text) (agent-tree-compose-send)))

(unwind-protect
    (progn
      (message "the snapshot asks the host's Emacs:")
      (switch-to-buffer (get-buffer-create "*scratch*")) (agent-tree)
      (fetch) (with-current-buffer agent-tree-buffer-name (agent-tree-refresh))
      (check "host is up" (plist-get (gethash "pi" agent-tree--remote-state) :ok))
      (check "both sessions running in the host's Emacs are listed" (and (row "Billing migration") (row "Nightly build")))
      (check "...marked as hosted there (so they can take instructions)" (agent-tree--get (uid-of "Billing migration") :remote-hosted))
      (check "status comes from the host's agent-tree (needs input, working)"
             (and (string-match-p "●" (row "Billing migration")) (string-match-p "◐" (row "Nightly build"))))
      (check "...and its summary" (string-match-p "summary of Billing migration" (row "Billing migration")))

      (message "i: send an instruction:")
      (let ((text "deploy it, then say \"done\" in $HOME `ls`; rm -rf nothing ünïcode 🚀\nsecond line"))
        (at "Billing migration")
        (with-current-buffer agent-tree-buffer-name (agent-tree-instruct))
        (check "i opens a compose buffer" (get-buffer "*agent-tree compose*"))
        (send-compose text)
        (wait-for (lambda () (string-match-p "Sent to" (or last-message ""))))
        (check "the host reports it sent" (string-match-p "Sent to \"Billing migration\" on pi" last-message))
        (check "the text reached the right session in the host's Emacs, byte-for-byte (through ssh's shell and the Lisp reader)"
               (equal (on-pi "(base64-encode-string (encode-coding-string (plist-get (car fake-inserted) :text) 'utf-8) t)")
                      (prin1-to-string (base64-encode-string (encode-coding-string text 'utf-8) t)))))
      (setq last-message nil)
      (at "Nightly build")
      (with-current-buffer agent-tree-buffer-name (agent-tree-instruct))
      (send-compose "after that, run the smoke tests")
      (wait-for (lambda () (string-match-p "Sent to" (or last-message ""))))
      (check "a busy session queues it, and you are told so" (string-match-p "queued: runs after its current turn" last-message))
      (check "...it is in the host's prompt queue" (equal (on-pi "(car fake-queued)") "\"after that, run the smoke tests\""))

      (message "t: start a new task on the host:")
      (setq last-message nil)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "/tmp")))
        (with-current-buffer agent-tree-buffer-name (agent-tree-new-task)))
      (send-compose "Kick off: migrate the billing DB")
      (wait-for (lambda () (string-match-p "Started on" (or last-message ""))))
      (check "the host started a session" (equal (on-pi "(length fake-started)") "1"))
      (check "...in that directory, as a new session (no picker)" (equal (on-pi "(list (cadr (car fake-started)) (plist-get (car (car fake-started)) :session-strategy))") "(\"/tmp/\" new)"))
      (check "...and gave it the task" (equal (on-pi "(plist-get (car fake-inserted) :text)") "\"Kick off: migrate the billing DB\""))
      (fetch) (with-current-buffer agent-tree-buffer-name (agent-tree-refresh))
      (check "the new session shows up in the tree at the next check" (= 3 (cl-count-if (lambda (v) (equal (plist-get v :host) "pi")) (hash-table-values agent-tree--meta))))

      (message "I: stop a turn:")
      (setq last-message nil)
      (at "Nightly build")
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (with-current-buffer agent-tree-buffer-name (agent-tree-interrupt)))
      (wait-for (lambda () (string-match-p "Stopped" (or last-message ""))))
      (check "the host stopped that session's turn, without asking there" (equal (on-pi "(car fake-interrupted)") "(t \"bbbbbbbb-0000-0000-0000-00000000000b\")"))

      (message "RET: into the session's agent-shell, in the host's Emacs:")
      (let (cmd)
        (setq agent-tree-remote-terminal-function (lambda (_name command) (setq cmd command) (generate-new-buffer "*term*")))
        (select-window (get-buffer-window agent-tree-buffer-name)) (at "Billing migration")
        (with-current-buffer agent-tree-buffer-name (agent-tree-open))
        (check "RET runs emacsclient -t on the host, showing that session"
               (string-match-p "emacsclient -s at-host-test-[0-9]+ -t -e .*agent-tree-host-show.*aaaaaaaa-0000" (car (last cmd))))
        (check "that call really finds and shows the session in the host's Emacs"
               (equal (on-pi "(progn (agent-tree-host-show \"aaaaaaaa-0000-0000-0000-00000000000a\") (buffer-name (current-buffer)))") "\"agent: Billing migration\"")))

      (message "failures read well:")
      (let ((reply nil) (agent-tree-remote-emacsclient "emacsclient -s no-such-server-here"))
        (agent-tree--remote-call "pi" '(:op "ping") (lambda (r) (setq reply r)))
        (wait-for (lambda () reply))
        (check "host Emacs not running -> says so" (string-match-p "the Emacs on pi isn't running" (alist-get 'error reply))))
      (check "agent-tree not loaded there -> says so"
             (string-match-p "agent-tree isn't loaded in pi's Emacs"
                             (agent-tree--remote-call-error "pi" "*ERROR*: Symbol’s function definition is void: agent-tree-host-call" 1)))
      (let ((reply nil))
        (agent-tree--remote-call "pi" '(:op "send" :sid "nope" :text "x") (lambda (r) (setq reply r)))
        (wait-for (lambda () reply))
        (check "an error from the host comes back as its message" (string-match-p "No live session nope" (alist-get 'error reply)))))
  (ignore-errors (call-process "emacsclient" nil nil nil "-s" server "-e" "(kill-emacs)"))
  (ignore-errors (delete-process daemon)))

(message "FAILS: %d" fails)
