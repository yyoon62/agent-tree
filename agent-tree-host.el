;;; agent-tree-host.el --- Headless control of this machine's sessions, for a remote agent-tree -*- lexical-binding: t; -*-

;; This file is part of agent-tree (see agent-tree.el).

;;; Code:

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

(declare-function agent-shell-insert "agent-shell")
(declare-function agent-shell-prompt-queue "agent-shell-prompt-queue")
(declare-function agent-shell-interrupt "agent-shell")
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell--auto-preferred-config "agent-shell")
(declare-function agent-shell-anthropic-make-claude-code-config "agent-shell-anthropic")
(declare-function shell-maker-busy "shell-maker")
(defvar agent-shell-context-sources)
(defvar agent-tree--live)

;;;; Host API ------------------------------------------------------------------
;;
;; Runs on the machine that hosts the sessions: the always-on box (a Raspberry
;; Pi), inside its Emacs daemon, where agent-shell sessions keep running no
;; matter what happens to the machine you are sitting at.  agent-tree on that
;; other machine reaches it over ssh with
;;
;;   emacsclient -e '(agent-tree-host-call "BASE64-JSON-REQUEST")'
;;
;; and reads back BASE64-JSON.  Base64 keeps quoting out of the picture: an
;; instruction can hold quotes, $, backticks, newlines or emoji and still
;; arrive intact through ssh, the remote shell and the Lisp reader.
;;
;; Nothing here may prompt: a prompt inside a daemon would hang the caller.
;;
;; Requests (JSON objects, field "op"):
;;   ping                          -> version, whether agent-shell is loaded
;;   export                        -> every live session: id, title, status,
;;                                    summary, activity, parent, ...
;;   send {sid, text}              -> run TEXT in that session now, or queue it
;;                                    behind the current turn if it is busy
;;   new {dir, text?, resume?}     -> start a session in DIR (resuming session
;;                                    id RESUME if given) and send TEXT
;;   interrupt {sid}               -> stop that session's current turn
;; Every reply has "ok"; a failed one also has "error".

(defconst agent-tree-host-version 1
  "Version of the request/reply format of `agent-tree-host-call'.")

(defun agent-tree-host--decode (b64)
  "The request (an alist) encoded in B64."
  (json-parse-string (decode-coding-string (base64-decode-string b64) 'utf-8)
                     :object-type 'alist :array-type 'list
                     :null-object nil :false-object nil))

(defun agent-tree-host--encode (reply)
  "REPLY (a plist ready for `json-serialize') as base64 text."
  (let ((json (json-serialize reply)))
    (base64-encode-string (if (multibyte-string-p json) (encode-coding-string json 'utf-8) json)
                          t)))

(defun agent-tree-host--buffer (sid)
  "The live agent-shell buffer running session SID, or nil."
  (and (stringp sid)
       (seq-find (lambda (b) (equal (agent-tree--session-id b) sid))
                 (agent-tree--shell-buffers))))

(defun agent-tree-host--session (uid buf)
  "What the remote tree needs to know about session UID (live in BUF)."
  (let* ((parent (agent-tree--effective-parent uid))
         (fork (agent-tree--get uid :fork-parent))
         (activity (agent-tree--get uid :activity))
         (summary (or (agent-tree--get uid :summary) (agent-tree--get uid :snippet))))
    (list :sid (or (agent-tree--session-id buf) :null)
          :buffer (buffer-name buf)
          :title (or (agent-tree--get uid :title) :null)
          :title_source (let ((s (agent-tree--title-source uid))) (if s (symbol-name s) :null))
          :emoji (or (agent-tree--get uid :emoji) :null)
          :status (symbol-name (agent-tree--status-of uid))
          :busy (if (ignore-errors (with-current-buffer buf (shell-maker-busy))) t :false)
          :summary (or summary :null)
          :activity (if activity (float-time activity) :null)
          :cwd (with-current-buffer buf (expand-file-name default-directory))
          :parent_sid (or (and parent (agent-tree--get parent :session-id)) :null)
          :fork_parent_sid (or (and fork (agent-tree--get fork :session-id)) :null)
          :archived (if (agent-tree--get uid :archived) t :false))))

(defun agent-tree-host--export ()
  "Every session that is live in this Emacs."
  (setq agent-tree--live (agent-tree--sync))
  (vconcat (delq nil (mapcar (lambda (e) (and (buffer-live-p (cdr e))
                                              (agent-tree-host--session (car e) (cdr e))))
                             agent-tree--live))))

(defun agent-tree-host-send-to-buffer (buf text)
  "Send TEXT to the session in BUF without displaying it.
If the agent is in the middle of a turn, TEXT is queued and runs when the
turn ends (agent-shell's own prompt queue), so nothing is interrupted.
Return `sent' or `queued'."
  (when (string-empty-p (string-trim (or text "")))
    (error "Nothing to send"))
  (with-current-buffer buf
    (if (shell-maker-busy)
        (progn (agent-shell-prompt-queue text) 'queued)
      (agent-shell-insert :text text :submit t :no-focus t :shell-buffer buf)
      'sent)))

(defun agent-tree-host--new (dir text resume)
  "Start a session in DIR (resuming RESUME, a session id, if given); send TEXT.
Return the new buffer."
  (let ((dir (file-name-as-directory (expand-file-name (or dir "~")))))
    (unless (file-directory-p dir)
      (error "No such directory on %s: %s" (system-name) dir))
    (let* ((default-directory dir)
           (agent-shell-context-sources nil)
           (config (or (agent-shell--auto-preferred-config)
                       (and (fboundp 'agent-shell-anthropic-make-claude-code-config)
                            (agent-shell-anthropic-make-claude-code-config))
                       (error "No agent configured in this Emacs")))
           ;; A new task must ask for a new session explicitly: the default
           ;; strategy offers a session picker, which would hang a daemon.
           (buf (if resume
                    (agent-shell--start :config config :session-id resume
                                        :new-session t :no-focus t)
                  (agent-shell--start :config config :session-strategy 'new
                                      :new-session t :no-focus t))))
      (when (and text (not (string-empty-p (string-trim text))))
        (agent-shell-insert :text text :submit t :no-focus t :shell-buffer buf))
      buf)))

(defun agent-tree-host--dispatch (req)
  "Handle request REQ (an alist); return a reply plist."
  (let ((op (alist-get 'op req))
        (sid (alist-get 'sid req)))
    (pcase op
      ("ping"
       (list :ok t :version agent-tree-host-version :host (system-name)
             :agent_shell (if (featurep 'agent-shell) t :false)
             :sessions (length (agent-tree--shell-buffers))))
      ("export"
       (list :ok t :version agent-tree-host-version :host (system-name)
             :time (float-time) :sessions (agent-tree-host--export)))
      ("send"
       (let ((buf (or (agent-tree-host--buffer sid)
                      (error "No live session %s in this Emacs" sid))))
         (list :ok t :result (symbol-name (agent-tree-host-send-to-buffer
                                           buf (alist-get 'text req))))))
      ("new"
       (let ((buf (agent-tree-host--new (alist-get 'dir req) (alist-get 'text req)
                                        (alist-get 'resume req))))
         (list :ok t :buffer (buffer-name buf))))
      ("interrupt"
       (let ((buf (or (agent-tree-host--buffer sid)
                      (error "No live session %s in this Emacs" sid))))
         (with-current-buffer buf (agent-shell-interrupt t))
         (list :ok t)))
      (_ (error "Unknown request %S" op)))))

(defun agent-tree-host-show (sid)
  "Show session SID's agent-shell buffer in the selected frame.
The remote agent-tree runs `emacsclient -t -e (agent-tree-host-show SID)', so
this lands you in that session's real agent-shell, inside this Emacs."
  (switch-to-buffer (or (agent-tree-host--buffer sid)
                        (error "No live session %s in this Emacs" sid)))
  nil)

;;;###autoload
(defun agent-tree-host-call (b64)
  "Handle one request from a remote agent-tree.  B64 and the result are
base64-encoded JSON (see the commentary above).  Never signals: a failure
comes back as {\"ok\": false, \"error\": ...}."
  (agent-tree-host--encode
   (condition-case err
       (agent-tree-host--dispatch (agent-tree-host--decode b64))
     (error (list :ok :false :error (error-message-string err))))))

(provide 'agent-tree-host)
;;; agent-tree-host.el ends here
