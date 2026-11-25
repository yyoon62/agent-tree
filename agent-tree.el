;;; agent-tree.el --- Tree view of agent-shell sessions and their forks -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; `M-x agent-tree' (bound to C-c v t; C-u C-c v t for the other layout, a
;; panel or the whole window) opens the *agent tree* buffer: every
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
;;   n / N        new session (new topic) here / in a directory you pick
;;   F            filter by status / text / directory / recent activity
;;   a            archive / unarchive         s   show / hide archived
;;   f            fork session at point
;;   M-j / M-k    move the session (with its forks) down / up among its siblings
;;   M-h / M-l    promote out of its parent / demote into the sibling above
;;   r  (or P)    replant: move it anywhere, picked from a list
;;   u / U        undo the last move / put it back under the session it was forked from       x   kill buffer / forget ghost
;;   gr / gR      refresh / re-title with the model                    q   quit

;;; Code:

;; `defcustom' ignores a re-load when the variable already has a value, so after
;; `load-file' on a changed file the old defaults would linger.  Remember
;; whether this is a re-load; the end of the file then refreshes them.
(defvar agent-tree--reload nil)
(setq agent-tree--reload (featurep 'agent-tree))
;; `defface' keeps an existing face's stored definition, so forget ours first;
;; each `defface' below then installs (and applies) its current definition.
(when agent-tree--reload
  (mapatoms (lambda (sym)
              (when (and (facep sym)
                         (string-prefix-p "agent-tree-" (symbol-name sym)))
                (put sym 'face-defface-spec nil)))))

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'map)

(defvar agent-shell-context-sources)   ; agent-shell's option; bound dynamically below
(declare-function agent-shell-buffers "agent-shell")
(declare-function agent-shell-session-id "agent-shell")
(declare-function agent-shell-last-activity-time "agent-shell")
(declare-function agent-shell-fork "agent-shell")
(declare-function agent-shell-resume-session "agent-shell")
(declare-function shell-maker-set-buffer-name "shell-maker")
(declare-function agent-shell--display-buffer "agent-shell")
(declare-function evil-define-key* "evil")
(declare-function evil-set-initial-state "evil")

(defgroup agent-tree nil
  "Tree view for agent-shell sessions."
  :group 'tools)

(defcustom agent-tree-buffer-name "*agent tree*"
  "Name of the tree buffer."
  :type 'string)

(defcustom agent-tree-file
  (expand-file-name "agent/tree.eld" user-emacs-directory)
  "File where tree metadata is persisted."
  :type 'file)

(defcustom agent-tree-default-layout 'split
  "How `agent-tree' opens by default: `split' or `full'.
`split' is a panel (see `agent-tree-panel-side').
A prefix argument (C-u C-c v t) uses the other one."
  :type '(choice (const split) (const full)))

(defcustom agent-tree-panel-side 'below
  "Where the tree panel goes in `split' layout.
`above' or `below' make a full-width strip (a horizontal split, stacking
the tree and your session); `left' or `right' make a tall side panel."
  :type '(choice (const above) (const below) (const left) (const right)))

(defcustom agent-tree-panel-size 0.4
  "Size of the panel as a fraction of the frame (height for `above'/`below',
width for `left'/`right')."
  :type 'number)

(defcustom agent-tree-display-action nil
  "Display action for the tree panel, overriding the side and size above.
Leave nil to use `agent-tree-panel-side' and `agent-tree-panel-size'."
  :type 'sexp)

(defun agent-tree--panel-action ()
  (or agent-tree-display-action
      `((display-buffer-reuse-window display-buffer-in-direction)
        (direction . ,agent-tree-panel-side)
        (window . root)
        ,(if (memq agent-tree-panel-side '(above below))
             `(window-height . ,agent-tree-panel-size)
           `(window-width . ,agent-tree-panel-size)))))

(defcustom agent-tree-emoji-rules
  '(("\\b\\(bug\\|fix\\|error\\|crash\\|debug\\|issue\\)" . "🐛")
    ("\\b\\(test\\|spec\\|coverage\\)" . "🧪")
    ("\\b\\(refactor\\|cleanup\\|clean up\\|simplif\\)" . "🧹")
    ("\\b\\(docs?\\b\\|documentation\\|readme\\|write-?up\\|blog\\|essay\\)" . "📝")
    ("\\b\\(review\\|pr\\|pull request\\|diff\\)\\b" . "🔍")
    ("\\b\\(perf\\|speed\\|slow\\|optimi[sz]e\\|latency\\)" . "⚡")
    ("\\b\\(deploy\\|release\\|ci\\|build\\|docker\\|k8s\\|infra\\)" . "🚀")
    ("\\b\\(design\\|ui\\|ux\\|css\\|frontend\\|layout\\)" . "🎨")
    ("\\b\\(api\\|server\\|backend\\|http\\|rest\\|grpc\\)" . "🔌")
    ("\\b\\(db\\|database\\|sql\\|postgres\\|sqlite\\|schema\\|migration\\)" . "🗄️")
    ("\\b\\(security\\|auth\\|oauth\\|secret\\|token\\)" . "🔒")
    ("\\b\\(emacs\\|elisp\\|vim\\|evil\\|org\\)" . "🧬")
    ("\\b\\(python\\|\\.py\\)" . "🐍")
    ("\\b\\(rust\\|cargo\\)" . "🦀")
    ("\\b\\(go\\|golang\\)\\b" . "🐹")
    ("\\b\\(js\\|ts\\|typescript\\|javascript\\|node\\|react\\)\\b" . "🟨")
    ("\\b\\(research\\|explore\\|investigate\\|idea\\|brainstorm\\|plan\\)" . "🔭")
    ("\\b\\(data\\|chart\\|plot\\|analysis\\|csv\\)" . "📊")
    ("\\b\\(ml\\|model\\|train\\|llm\\|prompt\\|agent\\)" . "🤖")
    ("\\b\\(config\\|setup\\|install\\|env\\)" . "🔧")
    ("\\b\\(fork\\|branch\\|experiment\\|alt\\)" . "🌿"))
  "Alist of (REGEXP . EMOJI) tried in order against a session's title."
  :type '(alist :key-type regexp :value-type string))

(defcustom agent-tree-fallback-emojis
  '("🌱" "🌊" "🔥" "🌙" "⭐" "🍀" "🧭" "🪐" "🦊" "🐙" "🍉" "🧩" "🎯" "🛠️" "📚" "🧠")
  "Emojis picked by title hash when no rule in `agent-tree-emoji-rules' matches."
  :type '(repeat string))

(defcustom agent-tree-emoji-function nil
  "Optional function (TITLE CWD) -> emoji string or nil.
Consulted before `agent-tree-emoji-rules'.  Use it to plug in an LLM."
  :type '(choice (const nil) function))

(defface agent-tree-ghost '((t :inherit shadow :slant italic))
  "Face for sessions whose buffer no longer exists.")
(defface agent-tree-time '((t :inherit shadow))
  "Face for the age column and the help line (dim, neutral).")
(defface agent-tree-summary '((t :inherit default))
  "Face for the summary column (normal, readable text).")
(defface agent-tree-archived '((t :inherit shadow :slant italic))
  "Face for archived sessions, when they are shown.")
(defface agent-tree-context '((t :inherit shadow))
  "Face for a session shown only because a session below it matches the filter.")
(defface agent-tree-filter '((t :inherit font-lock-keyword-face))
  "Face for the line describing the active filter.")

(defvar agent-tree-show-archived nil
  "Non-nil shows archived sessions in the tree (toggle with `s').")
(defface agent-tree-current '((t :inherit success :weight bold))
  "Face for the marker of the session you came from.")
(defface agent-tree-fold-marker '((t :inherit font-lock-keyword-face))
  "Face for fold markers.")

(defface agent-tree-status-working '((t :inherit font-lock-function-name-face))
  "Status: the agent is working.")
(defface agent-tree-status-needs-input '((t :inherit warning :weight bold))
  "Status: the agent is waiting for you.")
(defface agent-tree-status-done '((t :inherit success))
  "Status: the agent finished its turn.")
(defface agent-tree-status-error '((t :inherit error))
  "Status: the last request failed.")
(defface agent-tree-status-idle '((t :inherit shadow))
  "Status: nothing has happened yet.")

(defcustom agent-tree-buffer-format "agent: %s"
  "Format for session buffer names; %s is the session title.
Keeping a common prefix groups sessions together in `C-x b' completion."
  :type 'string)

(defcustom agent-tree-title-max 24
  "Maximum length of an auto-generated title.
Kept short so it fits the title column."
  :type 'integer)

(defcustom agent-tree-title-column-max 44
  "Widest the title column (tree indent, markers, emoji and title) may grow."
  :type 'integer)

(defcustom agent-tree-snippet-width 48
  "Target length of the summaries the model writes.
The summary column itself fills the rest of the window."
  :type 'integer)

(defcustom agent-tree-default-name-regexp
  "\\`.* Agent @ [^ ]*\\(<[0-9]+>\\)?\\'"
  "Matches the buffer names agent-shell picks on its own.
A buffer whose name does not match this (nor carries the
`agent-tree-buffer-format' prefix) is treated as named by you, and is never
renamed or retitled automatically."
  :type 'regexp)

(defcustom agent-tree-title-function nil
  "Optional function (PROMPT BUFFER) -> title string or nil.
Used to name a session from its first prompt; when nil or when it returns
nil, the first line of the prompt is used."
  :type '(choice (const nil) function))

(defcustom agent-tree-llm-enabled t
  "When non-nil, a small Claude model titles and classifies sessions.
After each finished turn the first prompt, last prompt and the tail of the
agent's last message are sent to the Anthropic API (see
`agent-tree-classify.py').  Needs ANTHROPIC_API_KEY in Emacs' environment;
without it the keyword/regexp heuristics are used."
  :type 'boolean)

(defcustom agent-tree-llm-model "claude-haiku-5-5"
  "Model used for titling and classification."
  :type 'string)

(defcustom agent-tree-llm-python "python3"
  "Python executable used to run the classifier script."
  :type 'string)

(defcustom agent-tree-llm-script
  (expand-file-name "agent-tree-classify.py"
                    (file-name-directory
                     (or load-file-name buffer-file-name
                         (expand-file-name "config/" user-emacs-directory))))
  "Path to the classifier script."
  :type 'file)

(defcustom agent-tree-needs-input-regexp
  "\\b\\(let me know\\|which \\(one\\|option\\|approach\\)\\|do you want\\|would you like\\|should i\\|want me to\\|please confirm\\|your call\\)"
  "Regexp that, matched near the end of a finished turn, means \"needs input\".
A turn whose last message ends in a question mark also counts."
  :type 'regexp)

;;;; Data store ---------------------------------------------------------------
;; META: hash uid -> plist (:parent UID :title STR :emoji STR :emoji-fixed BOOL
;;                          :session-id STR :created TIME :activity TIME :cwd STR)

(defvar agent-tree--meta (make-hash-table :test 'equal))
(defvar agent-tree--loaded nil)
(defvar-local agent-tree--uid nil "Node id of this agent-shell buffer.")

(defun agent-tree--new-uid ()
  (format "%x%x" (floor (float-time)) (random #xffff)))

(defun agent-tree--load ()
  (unless agent-tree--loaded
    (setq agent-tree--loaded t)
    (when (file-readable-p agent-tree-file)
      (condition-case err
          (with-temp-buffer
            (insert-file-contents agent-tree-file)
            (dolist (entry (read (current-buffer)))
              (puthash (car entry) (cdr entry) agent-tree--meta))
            ;; Saved before lineage was tracked separately: until now the
            ;; parent could only have come from the fork, so it is the lineage.
            (maphash (lambda (uid v)
                       (unless (plist-get v :lineage-known)
                         (let ((v (plist-put (copy-sequence v) :lineage-known t)))
                           (when (plist-get v :parent)
                             (setq v (plist-put v :fork-parent (plist-get v :parent))))
                           (puthash uid v agent-tree--meta))))
                     agent-tree--meta))
        (error (message "agent-tree: couldn't read %s: %s"
                        agent-tree-file (error-message-string err)))))))

(defun agent-tree--save ()
  (when agent-tree--loaded
    (make-directory (file-name-directory agent-tree-file) t)
    (let (entries)
      (maphash (lambda (k v) (push (cons k v) entries)) agent-tree--meta)
      (with-temp-file agent-tree-file
        (let ((print-length nil) (print-level nil))
          (prin1 entries (current-buffer)))))))

(defun agent-tree--get (uid prop) (plist-get (gethash uid agent-tree--meta) prop))
(defun agent-tree--put (uid prop val)
  (puthash uid (plist-put (gethash uid agent-tree--meta) prop val) agent-tree--meta))

(defun agent-tree--shell-buffers ()
  (when (fboundp 'agent-shell-buffers)
    (seq-filter #'buffer-live-p (agent-shell-buffers))))

(defun agent-tree--session-id (buf)
  (ignore-errors (agent-shell-session-id :shell-buffer buf)))

(defun agent-tree--find-uid-by-session (session-id)
  (when session-id
    (let (found)
      (maphash (lambda (k v)
                 (when (equal (plist-get v :session-id) session-id) (setq found k)))
               agent-tree--meta)
      found)))

(defun agent-tree--ensure-uid (buf)
  "Return the node uid for shell buffer BUF, registering it if needed."
  (agent-tree--load)
  (or (buffer-local-value 'agent-tree--uid buf)
      (let* ((sid (agent-tree--session-id buf))
             (uid (or (agent-tree--find-uid-by-session sid)
                      (agent-tree--new-uid))))
        (with-current-buffer buf (setq agent-tree--uid uid))
        (unless (gethash uid agent-tree--meta)
          (puthash uid (list :created (current-time) :lineage-known t) agent-tree--meta))
        uid)))

(defun agent-tree--cwd (buf)
  (with-current-buffer buf (abbreviate-file-name default-directory)))

(defun agent-tree--emoji-for (uid)
  "Emoji for UID, from its title and first prompt."
  (agent-tree--pick-emoji
   (string-join (delq nil (list (agent-tree--get uid :title)
                                (agent-tree--get uid :first-prompt)))
                " ")
   (or (agent-tree--get uid :cwd) "")))

(defun agent-tree--pick-emoji (title cwd)
  (or (and agent-tree-emoji-function
           (funcall agent-tree-emoji-function title cwd))
      (let ((case-fold-search t))
        (cdr (seq-find (lambda (r) (string-match-p (car r) title))
                       agent-tree-emoji-rules)))
      (nth (mod (sxhash-equal (car (split-string title " " t))) (length agent-tree-fallback-emojis))
           agent-tree-fallback-emojis)))

(defcustom agent-tree-claude-projects-dir "~/.claude/projects"
  "Where Claude Code stores session transcripts (*/SESSION-ID.jsonl).
These record `forkedFrom', which links forks even if they were made before
tracking was active."
  :type 'directory)

(defun agent-tree--claude-parent-session (session-id)
  "Return (FOUND . PARENT-SESSION-ID) from Claude's transcript for SESSION-ID.
FOUND is nil when no transcript exists."
  (when-let* ((file (car (file-expand-wildcards
                          (expand-file-name (format "*/%s.jsonl" session-id)
                                            agent-tree-claude-projects-dir)))))
    (with-temp-buffer
      (insert-file-contents file nil 0 65536)
      (cons t (when (re-search-forward
                     "\"forkedFrom\"[ \t]*:[ \t]*{[ \t]*\"sessionId\"[ \t]*:[ \t]*\"\\([^\"]+\\)\"" nil t)
                (match-string 1))))))

(defun agent-tree--entry-text (entry)
  "Return (ROLE . TEXT) for a transcript ENTRY holding plain chat text, else nil."
  (let* ((type (alist-get 'type entry))
         (msg (alist-get 'message entry))
         (content (alist-get 'content msg)))
    (when (and (member type '("user" "assistant")) msg (not (eq (alist-get 'isMeta entry) t)))
      (let ((text
             (cond ((stringp content) content)
                   ((or (vectorp content) (listp content))
                    (let ((blocks (append content nil)))
                      (unless (seq-some (lambda (b) (equal (alist-get 'type b) "tool_result")) blocks)
                        (mapconcat (lambda (b) (if (equal (alist-get 'type b) "text")
                                                   (or (alist-get 'text b) "") ""))
                                   blocks "\n\n")))))))
        (when (and (stringp text)
                   (not (string-empty-p (string-trim text)))
                   (not (string-match-p "\\`\\s-*<\\(system-reminder\\|command-\\|local-command\\)" text)))
          (cons (if (equal type "user") 'user 'ai) text))))))

(defun agent-tree--claude-last-message (session-id)
  "Return (ROLE . TEXT) of the last chat message in Claude's transcript, or nil."
  (when-let* ((file (car (file-expand-wildcards
                          (expand-file-name (format "*/%s.jsonl" session-id)
                                            agent-tree-claude-projects-dir)))))
    (let* ((size (file-attribute-size (file-attributes file)))
           (start (max 0 (- size 262144))))
      (with-temp-buffer
        (insert-file-contents file nil start size)
        (let ((lines (split-string (buffer-string) "\n" t)))
          (when (> start 0) (pop lines))  ; first line may be cut in half
          (cl-loop for line in (reverse lines)
                   for entry = (ignore-errors (json-parse-string line :object-type 'alist))
                   for hit = (and entry (agent-tree--entry-text entry))
                   when hit return hit))))))

(defun agent-tree--backfill-snippet (uid)
  "Fill UID's snippet from Claude's transcript if it has none yet."
  (let ((sid (agent-tree--get uid :session-id)))
    (when (and sid (not (agent-tree--get uid :snippet))
               (not (agent-tree--get uid :snippet-checked)))
      (agent-tree--put uid :snippet-checked t)
      (when-let* ((hit (agent-tree--claude-last-message sid)))
        (let ((flat (if (eq (car hit) 'ai)
                        (agent-tree--snippet-from-tail (cdr hit))
                      (agent-tree--flatten (cdr hit)))))
          (unless (string-empty-p flat)
            (agent-tree--put uid :snippet (truncate-string-to-width flat 200))))))))

(defun agent-tree--infer-parent (uid)
  "Learn UID's true fork parent from Claude's transcript.
Records it as :fork-parent (the lineage, never moved), and also as :parent
(where the tree shows it) if the session hasn't been placed yet."
  (let ((sid (agent-tree--get uid :session-id)))
    (when (and sid (not (agent-tree--get uid :parent-checked)))
      (pcase (agent-tree--claude-parent-session sid)
        (`(t . ,psid)
         (agent-tree--put uid :parent-checked t)
         (when-let* ((puid (and psid (agent-tree--find-uid-by-session psid))))
           (agent-tree--put uid :fork-parent puid)
           (unless (agent-tree--get uid :parent)
             (agent-tree--put uid :parent puid))))))))

(declare-function shell-maker-busy "shell-maker")
(declare-function agent-shell-subscribe-to "agent-shell")

;;;; Status -------------------------------------------------------------------

(defvar-local agent-tree--status nil "One of working, needs-input, done, error, idle.")
(defvar-local agent-tree--tail "" "Tail of the agent's latest message text.")
(defvar-local agent-tree--subscribed nil)
(defvar-local agent-tree--last-prompt "" "Most recent prompt sent from this buffer.")
(defvar-local agent-tree--turn 0 "Turns started in this buffer this Emacs session.")
(defvar-local agent-tree--llm-busy nil "Non-nil while a classifier call is in flight.")
(defvar agent-tree--llm-last-error nil)
(defvar agent-tree--refresh-timer nil)

(defconst agent-tree--status-info
  '((working "working" agent-tree-status-working)
    (needs-input "needs input" agent-tree-status-needs-input)
    (done "done" agent-tree-status-done)
    (error "error" agent-tree-status-error)
    (idle "idle" agent-tree-status-idle)
    (closed "closed" agent-tree-ghost)))

(defcustom agent-tree-status-symbols
  '((needs-input . "●") (working . "◐") (done . "✓")
    (error . "✗") (idle . "○") (closed . "·"))
  "One single-width symbol per status, colored with the status face.
Shown in the status column and the legend.  `closed' is a session whose
buffer is gone."
  :type '(alist :key-type symbol :value-type string))

(defun agent-tree--refresh-soon ()
  "Refresh the tree shortly, if it is visible."
  (unless agent-tree--refresh-timer
    (setq agent-tree--refresh-timer
          (run-with-timer
           0.3 nil
           (lambda ()
             (setq agent-tree--refresh-timer nil)
             (when-let* ((buf (get-buffer agent-tree-buffer-name))
                         (win (get-buffer-window buf t))
                         ((not (active-minibuffer-window))))
               (with-selected-window win (agent-tree-refresh))))))))

(defun agent-tree--set-status (buf status)
  (unless (eq (buffer-local-value 'agent-tree--status buf) status)
    (with-current-buffer buf (setq agent-tree--status status))
    (agent-tree--refresh-soon)))

(defun agent-tree--classify-tail (tail)
  "Return `needs-input' or `done' for a finished turn ending in TAIL."
  (let* ((s (string-trim tail))
         (recent (substring s (max 0 (- (length s) 240))))
         (case-fold-search t))
    (if (or (string-match-p "[?？][*_\"'`) ]*\\'" s)
            (string-match-p agent-tree-needs-input-regexp recent))
        'needs-input
      'done)))

;;;; Titles -------------------------------------------------------------------

(defun agent-tree--shorten (s max)
  "Shorten S to at most MAX columns, preferring a word boundary."
  (let ((s (string-trim s)))
    (if (<= (string-width s) max)
        s
      (let* ((cut (truncate-string-to-width s (max 1 (1- max))))
             (sp (string-match-p " [^ ]*\\'" cut)))
        (concat (string-trim-right
                 (if (and sp (> sp (/ max 2))) (substring cut 0 sp) cut)
                 "[ ,.:;-]+")
                "…")))))

(defun agent-tree--flatten (s)
  "Collapse S to one plain line (no markdown noise)."
  (string-trim
   (replace-regexp-in-string
    "[ \t\n\r]+" " "
    (replace-regexp-in-string "[*`#>|]+" "" (or s "")))))

(defun agent-tree--snippet-from-tail (tail)
  "One-line summary of the end of an agent message TAIL."
  (let* ((paras (split-string (string-trim tail) "\n[ \t]*\n" t))
         (last (car (last paras)))
         (prev (car (last (butlast paras)))))
    (agent-tree--flatten
     (if (and last prev (< (length last) 30)) (concat prev " " last) last))))

(defun agent-tree--default-name-p (name)
  (string-match-p agent-tree-default-name-regexp name))

(defun agent-tree--format-prefix ()
  (car (split-string agent-tree-buffer-format "%s")))

(defun agent-tree--auto-name-p (name)
  "Non-nil if NAME looks like one we or agent-shell chose, not you."
  (or (agent-tree--default-name-p name)
      (let ((pre (agent-tree--format-prefix)))
        (and (not (string-empty-p pre)) (string-prefix-p pre name)))))

(defun agent-tree--base-name (name)
  (replace-regexp-in-string "<[0-9]+>\\'" "" name))

(defun agent-tree--strip-name (name)
  "Title part of buffer NAME (drop our prefix and any <N> suffix)."
  (let ((pre (car (split-string agent-tree-buffer-format "%s"))))
    (replace-regexp-in-string "<[0-9]+>\\'" "" (string-remove-prefix pre name))))

(defun agent-tree--title-from-prompt (prompt buf)
  (or (and agent-tree-title-function
           (ignore-errors (funcall agent-tree-title-function prompt buf)))
      (let* ((line (car (seq-remove #'string-empty-p
                                    (mapcar #'string-trim (split-string prompt "\n")))))
             (line (replace-regexp-in-string "[ \t]+" " " (or line "")))
             (line (replace-regexp-in-string "\\`[@/#]+" "" line)))
        (unless (string-empty-p line)
          (agent-tree--shorten line agent-tree-title-max)))))

(defconst agent-tree--title-ranks
  '((user . 4) (agent . 3) (llm . 2) (heuristic . 1) (placeholder . 0))
  "Who set a title; a higher rank is never overwritten by a lower one.")

(defun agent-tree--title-rank (source)
  (or (alist-get source agent-tree--title-ranks) -1))

(defun agent-tree--title-source (uid)
  "Who set UID's title: `user', `agent', `llm', `heuristic', `placeholder', or nil.
Entries saved before sources were tracked are inferred from their flags."
  (or (agent-tree--get uid :title-source)
      (cond ((agent-tree--get uid :title-fixed) 'user)
            ((agent-tree--get uid :llm-titled) 'llm))))

(defun agent-tree--title-allowed-p (buf uid source &optional force)
  "Non-nil if a title from SOURCE may replace UID's current one.
A title from a higher-ranked source is never replaced by a lower one, and
one from the same source isn't replaced again (so the model names a session
once), except that the agent may revise its own title.  FORCE (`gR') beats
everything except a name you chose.  First notices a rename you made by
hand that the tree hasn't synced yet."
  (when (buffer-live-p buf) (agent-tree--sync-title buf uid))
  (let ((current (agent-tree--title-source uid)))
    (cond ((eq current 'user) nil)
          (force t)
          ((and (eq source 'agent) (eq current 'agent)) t)
          (t (> (agent-tree--title-rank source) (agent-tree--title-rank current))))))

(defun agent-tree--apply-title (buf uid title &optional source)
  "Make TITLE the title of node UID and name its live buffer BUF after it.
SOURCE says who chose it (see `agent-tree--title-ranks'); t means `user'.
A name you chose is used verbatim for the buffer and never changed
automatically; any other gets `agent-tree-buffer-format'."
  (let ((source (if (eq source t) 'user source)))
    (agent-tree--put uid :title title)
    (agent-tree--put uid :title-source source)
    (when (eq source 'user) (agent-tree--put uid :title-fixed t))
    (when (buffer-live-p buf)
      (shell-maker-set-buffer-name
       buf (if (eq source 'user) title (format agent-tree-buffer-format title)))
      (agent-tree--put uid :buffer-name (buffer-name buf)))
    (unless (or (agent-tree--get uid :emoji-fixed) (agent-tree--get uid :llm-emoji))
      (agent-tree--put uid :emoji (agent-tree--emoji-for uid)))))

(defun agent-tree--note-prompt (buf prompt)
  "Record the first PROMPT sent in BUF and use it to title the session."
  (when (and (stringp prompt) (not (string-empty-p (string-trim prompt))))
    (let ((uid (agent-tree--ensure-uid buf)))
      (unless (agent-tree--get uid :first-prompt)
        (agent-tree--put uid :first-prompt
                         (truncate-string-to-width (string-trim prompt) 200))
        (when (agent-tree--title-allowed-p buf uid 'heuristic)
          (when-let* ((title (agent-tree--title-from-prompt prompt buf)))
            (agent-tree--apply-title buf uid title 'heuristic)))
        (agent-tree--save)
        (agent-tree--refresh-soon)))))

(defun agent-tree--note-agent-title (buf title)
  "The agent supplied TITLE for BUF's session: it beats Haiku and the heuristic."
  (let ((uid (agent-tree--ensure-uid buf)))
    (when (and (stringp title) (not (string-empty-p title))
               (agent-tree--title-allowed-p buf uid 'agent))
      (agent-tree--apply-title buf uid (agent-tree--shorten title agent-tree-title-max)
                               'agent)
      (agent-tree--save)
      (agent-tree--refresh-soon))))

(defun agent-tree--sync-title (buf uid)
  "Keep node UID's title and BUF's name consistent, in both directions.
A name that is neither agent-shell's default nor ours was chosen by you:
it is kept verbatim and never retitled."
  (let* ((name (buffer-name buf))
         (known (agent-tree--get uid :buffer-name))
         (title (agent-tree--get uid :title))
         (fixed (agent-tree--get uid :title-fixed)))
    (cond
     ;; A resumed session came back with agent-shell's default name: put the
     ;; remembered name back.
     ((and known title (not (equal name known))
           (agent-tree--default-name-p name)
           (not (agent-tree--default-name-p title)))
      (agent-tree--apply-title buf uid title (agent-tree--title-source uid)))
     ;; Name looks user-chosen: pin it, verbatim.
     ((and (not (agent-tree--auto-name-p name))
           (or (not fixed) (not (equal (agent-tree--base-name name) title))))
      (agent-tree--put uid :title (agent-tree--base-name name))
      (agent-tree--put uid :title-fixed t)
      (agent-tree--put uid :title-source 'user)
      (agent-tree--put uid :buffer-name name))
     ;; Renamed by hand to something that looks automatic.
     ((and known (not (equal name known)))
      (agent-tree--put uid :title (agent-tree--strip-name name))
      (agent-tree--put uid :title-fixed t)
      (agent-tree--put uid :title-source 'user)
      (agent-tree--put uid :buffer-name name))
     ;; First sight.
     ((null known)
      (unless title (agent-tree--put uid :title (agent-tree--strip-name name)))
      (agent-tree--put uid :buffer-name name)))))

;;;; LLM classification -------------------------------------------------------

(defun agent-tree--llm-warn (msg)
  "Message MSG unless it repeats the previous warning."
  (unless (equal msg agent-tree--llm-last-error)
    (setq agent-tree--llm-last-error msg)
    (message "agent-tree: %s" msg)))

(defun agent-tree--valid-emoji-p (e)
  (and (stringp e) (<= 1 (length e) 8) (string-match-p "[^[:ascii:]]" e)))

(defun agent-tree--llm-apply (buf turn retitle result)
  "Apply classifier RESULT (alist) to BUF.  TURN guards against stale status.
RETITLE is nil, t (the model may name the session) or `force'."
  (when (buffer-live-p buf)
    (let* ((uid (agent-tree--ensure-uid buf))
           (title (string-trim (or (alist-get 'title result) "")))
           (emoji (alist-get 'emoji result))
           (status (alist-get 'status result)))
      (when (and retitle (not (string-empty-p title))
                 (agent-tree--title-allowed-p buf uid 'llm (eq retitle 'force)))
        (agent-tree--apply-title buf uid (agent-tree--shorten title agent-tree-title-max)
                                 'llm))
      (when (and (not (agent-tree--get uid :emoji-fixed))
                 (agent-tree--valid-emoji-p emoji))
        (agent-tree--put uid :emoji emoji)
        (agent-tree--put uid :llm-emoji t))
      ;; Status and summary describe this turn; drop them if a newer one began.
      (when (and (= turn (buffer-local-value 'agent-tree--turn buf))
                 (memq (buffer-local-value 'agent-tree--status buf) '(done needs-input)))
        (let ((summary (agent-tree--flatten (alist-get 'summary result))))
          (unless (string-empty-p summary)
            (agent-tree--put uid :summary summary)))
        (agent-tree--set-status buf (if (equal status "needs_input") 'needs-input 'done)))
      (agent-tree--save)
      (agent-tree--refresh-soon))))

(defun agent-tree--llm-done (buf turn retitle output)
  (when (buffer-live-p buf)
    (with-current-buffer buf (setq agent-tree--llm-busy nil)))
  (let ((result (and (string-match "{[^z-a]*}" output)
                     (ignore-errors
                       (json-parse-string (match-string 0 output)
                                          :object-type 'alist)))))
    (cond ((null result)
           (agent-tree--llm-warn (format "classifier gave no result: %s"
                                         (truncate-string-to-width (string-trim output) 120))))
          ((alist-get 'error result)
           (agent-tree--llm-warn (format "classifier failed: %s" (alist-get 'error result))))
          (t (setq agent-tree--llm-last-error nil)
             (agent-tree--llm-apply buf turn retitle result)))))

(defun agent-tree--llm-classify (buf &optional force)
  "Ask the model to title and classify BUF after its latest turn.
The model names a session once; FORCE (`gR') lets it rename one again."
  (when (and agent-tree-llm-enabled (buffer-live-p buf)
             (not (buffer-local-value 'agent-tree--llm-busy buf)))
    (cond
     ((not (getenv "ANTHROPIC_API_KEY"))
      (agent-tree--llm-warn "ANTHROPIC_API_KEY not set in Emacs; using heuristics"))
     ((not (file-readable-p agent-tree-llm-script))
      (agent-tree--llm-warn (format "classifier script missing: %s" agent-tree-llm-script)))
     (t
      (let* ((uid (agent-tree--ensure-uid buf))
             (turn (buffer-local-value 'agent-tree--turn buf))
             (retitle (cond ((not (agent-tree--title-allowed-p buf uid 'llm force)) nil)
                            (force 'force)
                            (t t)))
             (request (json-serialize
                       (list :first_prompt (or (agent-tree--get uid :first-prompt) "")
                             :last_prompt (buffer-local-value 'agent-tree--last-prompt buf)
                             :agent_tail (buffer-local-value 'agent-tree--tail buf)
                             :current_title (or (agent-tree--get uid :title) :null)
                             :keep_title (if retitle :false t)
                             ;; The model overshoots by ~a dozen characters, so aim below the column.
                             :summary_max_chars (max 20 (- agent-tree-snippet-width 12)))))
             (out (generate-new-buffer " *agent-tree-llm*" t))
             (process-environment
              (cons (concat "AGENT_TREE_MODEL=" agent-tree-llm-model) process-environment)))
        (condition-case err
            (let ((proc (make-process
                         :name "agent-tree-llm" :buffer out :noquery t
                         :connection-type 'pipe :coding 'utf-8
                         :command (list agent-tree-llm-python agent-tree-llm-script)
                         :sentinel
                         (lambda (p _event)
                           (when (memq (process-status p) '(exit signal))
                             (let ((output (with-current-buffer out (buffer-string))))
                               (kill-buffer out)
                               (agent-tree--llm-done buf turn retitle output)))))))
              (with-current-buffer buf (setq agent-tree--llm-busy t))
              (process-send-string proc request)
              (process-send-eof proc))
          (error (kill-buffer out)
                 (agent-tree--llm-warn (error-message-string err)))))))))

;;;; Events -------------------------------------------------------------------

(defun agent-tree--on-event (buf ev)
  (when (buffer-live-p buf)
    (let ((data (map-elt ev :data)))
      (pcase (map-elt ev :event)
        ('input-submitted
         (with-current-buffer buf
           (setq agent-tree--tail ""
                 agent-tree--last-prompt (or (map-elt data :prompt) "")
                 agent-tree--turn (1+ agent-tree--turn)))
         (let ((uid (agent-tree--ensure-uid buf)))
           (agent-tree--put uid :turns (1+ (or (agent-tree--get uid :turns) 0)))
           ;; Talking to an archived session again brings it back.
           (agent-tree--put uid :archived nil)
           ;; While the agent works, show what you asked; the model's summary
           ;; replaces it once the turn is done.
           (agent-tree--put uid :summary nil)
           (let ((flat (agent-tree--flatten (map-elt data :prompt))))
             (unless (string-empty-p flat)
               (agent-tree--put uid :snippet (truncate-string-to-width flat 200)))))
         (agent-tree--set-status buf 'working)
         (agent-tree--note-prompt buf (map-elt data :prompt)))
        ('permission-request (agent-tree--set-status buf 'needs-input))
        ('permission-response (agent-tree--set-status buf 'working))
        ('agent-message-chunk
         (let ((chunk (map-elt data :text-chunk)))
           (when (stringp chunk)
             (with-current-buffer buf
               (let ((s (concat agent-tree--tail chunk)))
                 (setq agent-tree--tail (substring s (max 0 (- (length s) 600)))))))))
        ('turn-complete
         (agent-tree--set-status
          buf (agent-tree--classify-tail (buffer-local-value 'agent-tree--tail buf)))
         (let ((snip (agent-tree--snippet-from-tail
                      (buffer-local-value 'agent-tree--tail buf))))
           (unless (string-empty-p snip)
             (let ((uid (agent-tree--ensure-uid buf)))
               (agent-tree--put uid :summary nil)
               (agent-tree--put uid :snippet (truncate-string-to-width snip 200)))
             (agent-tree--refresh-soon)))
         (agent-tree--llm-classify buf))
        ('error (agent-tree--set-status buf 'error))
        ('session-title-changed (agent-tree--note-agent-title buf (map-elt data :title)))
        ('clean-up (agent-tree--set-status buf nil))))))

(defun agent-tree--subscribe (buf)
  "Subscribe to agent-shell events in BUF (once)."
  (unless (buffer-local-value 'agent-tree--subscribed buf)
    (when (ignore-errors
            (agent-shell-subscribe-to
             :shell-buffer buf
             :on-event (lambda (ev) (agent-tree--on-event buf ev))))
      (with-current-buffer buf (setq agent-tree--subscribed t)))))

(defun agent-tree--on-mode-hook () (agent-tree--subscribe (current-buffer)))
(add-hook 'agent-shell-mode-hook #'agent-tree--on-mode-hook)

;;;; Sync ---------------------------------------------------------------------

(defun agent-tree--sync ()
  "Sync live buffers into the store.  Return alist uid -> buffer."
  (agent-tree--load)
  (let (live)
    (dolist (buf (agent-tree--shell-buffers))
      (let ((uid (agent-tree--ensure-uid buf)))
        ;; A buffer registered before its session id was known may turn out
        ;; to be a resumed session we already track: fold it into that node.
        (when-let* ((sid (agent-tree--session-id buf))
                    (old (agent-tree--find-uid-by-session sid))
                    ((not (equal old uid)))
                    ((null (agent-tree--get uid :session-id))))
          (remhash uid agent-tree--meta)
          (with-current-buffer buf (setq agent-tree--uid old))
          (setq uid old))
        (push (cons uid buf) live)
        (agent-tree--subscribe buf)
        (unless (buffer-local-value 'agent-tree--status buf)
          (with-current-buffer buf
            (setq agent-tree--status
                  (if (ignore-errors (shell-maker-busy)) 'working 'idle))))
        (when-let* ((sid (agent-tree--session-id buf)))
          (agent-tree--put uid :session-id sid))
        (agent-tree--infer-parent uid)
        (agent-tree--backfill-snippet uid)
        (agent-tree--sync-title buf uid)
        (agent-tree--put uid :cwd (agent-tree--cwd buf))
        (when-let* ((time (ignore-errors
                            (agent-shell-last-activity-time :shell-buffer buf))))
          (agent-tree--put uid :activity time))
        (unless (or (agent-tree--get uid :emoji-fixed) (agent-tree--get uid :llm-emoji))
          (agent-tree--put uid :emoji (agent-tree--emoji-for uid)))))
    (agent-tree--save)
    live))

;;;; Recording forks ----------------------------------------------------------

(defvar agent-tree--last-started nil
  "Buffer of the session most recently started through `agent-shell--start'.")

(defun agent-tree--record-fork (orig-fn &rest args)
  "Around advice for `agent-shell--start': remember who forked whom.
Also ties a resumed session's new buffer to its existing node."
  (let* ((fork-sid (plist-get args :fork-session-id))
         (resume-uid (progn (agent-tree--load)
                            (agent-tree--find-uid-by-session
                             (plist-get args :session-id))))
         (parent-buf (and fork-sid
                          (seq-find (lambda (b)
                                      (equal (agent-tree--session-id b) fork-sid))
                                    (agent-tree--shell-buffers))))
         (parent-uid (and parent-buf (agent-tree--ensure-uid parent-buf)))
         (new-buf (apply orig-fn args)))
    (when (buffer-live-p new-buf) (setq agent-tree--last-started new-buf))
    (when (and resume-uid (buffer-live-p new-buf))
      (with-current-buffer new-buf (setq agent-tree--uid resume-uid)))
    (when (and parent-uid (buffer-live-p new-buf))
      (let ((uid (agent-tree--ensure-uid new-buf)))
        (agent-tree--put uid :parent parent-uid)
        (agent-tree--put uid :fork-parent parent-uid)
        (agent-tree--put uid :buffer-name (buffer-name new-buf))
        (agent-tree--apply-title
         new-buf uid
         (agent-tree--shorten
          (format "fork: %s" (or (agent-tree--get parent-uid :title) "session"))
          agent-tree-title-max)
         'placeholder)
        (agent-tree--save)))
    new-buf))

(with-eval-after-load 'agent-shell
  (advice-add 'agent-shell--start :around #'agent-tree--record-fork))
(when (fboundp 'agent-shell--start)
  (advice-add 'agent-shell--start :around #'agent-tree--record-fork))

(add-hook 'kill-emacs-hook #'agent-tree--save)

;;;; Tree building ------------------------------------------------------------

(defun agent-tree--time-of (uid)
  (or (agent-tree--get uid :activity) (agent-tree--get uid :created) 0))

(defun agent-tree--effective-parent (uid)
  "UID's parent as the tree shows it (nil for a top-level session)."
  (let ((p (agent-tree--get uid :parent)))
    (and p (not (equal p uid)) (gethash p agent-tree--meta) p)))

(defun agent-tree--sort-siblings (uids rootp)
  "Order the sibling sessions UIDS.
Sessions you have moved carry a :rank and keep that manual order.  The rest
fall back to the automatic order: new top-level sessions go first (newest
activity first), new children go last (oldest first)."
  (let* ((rank (lambda (u) (agent-tree--get u :rank)))
         (ranked (sort (seq-filter rank uids)
                       (lambda (a b) (< (funcall rank a) (funcall rank b)))))
         (loose (seq-remove rank uids))
         (loose (if rootp
                    (sort loose (lambda (a b) (time-less-p (agent-tree--time-of b)
                                                           (agent-tree--time-of a))))
                  (sort loose (lambda (a b) (time-less-p (or (agent-tree--get a :created) 0)
                                                         (or (agent-tree--get b :created) 0)))))))
    (if rootp (append loose ranked) (append ranked loose))))

(defun agent-tree--children-table ()
  "Return (ROOTS . CHILDREN-HASH) with uids in display order."
  (let ((children (make-hash-table :test 'equal)) roots)
    (maphash (lambda (uid _v)
               (if-let* ((p (agent-tree--effective-parent uid)))
                   (push uid (gethash p children))
                 (push uid roots)))
             agent-tree--meta)
    (maphash (lambda (k v) (puthash k (agent-tree--sort-siblings v nil) children))
             children)
    (cons (agent-tree--sort-siblings roots t) children)))

;;;; Discord mode (ask-human) ------------------------------------------------
;;
;; The ask-human MCP server (~/code/ask-human) writes one JSON file per agent
;; session while that session is in Discord mode, listing its parent PIDs.  A
;; session's agent-shell process is one of those parents, which is how a file
;; is matched to its row.  Files appear/disappear as mode changes, and a file
;; watch refreshes the tree.

(require 'filenotify)
(defvar agent-shell--state)   ; agent-shell's buffer-local state
(defvar agent-tree--live)     ; defined under Rendering

(defcustom agent-tree-discord-dir "~/.ask-human/sessions"
  "Directory where ask-human writes a status file per session in Discord mode."
  :type 'directory)

(defcustom agent-tree-discord-colors '((on . "#5865F2") (waiting . "#F0A020"))
  "Logo colors: blurple when a session is in Discord mode, orange when it is
waiting for your reply."
  :type '(alist :key-type symbol :value-type string))

(defcustom agent-tree-discord-symbols '((on . "D") (waiting . "D"))
  "Text stand-ins for the Discord logo, used on terminals that can't show images."
  :type '(alist :key-type symbol :value-type string))

(defconst agent-tree--discord-svg-path
  "M20.317 4.3698a19.7913 19.7913 0 00-4.8851-1.5152.0741.0741 0 00-.0785.0371c-.211.3753-.4447.8648-.608 1.2495-1.8447-.2762-3.68-.2762-5.4868 0-.1636-.3933-.4058-.8742-.6177-1.2495a.077.077 0 00-.0785-.037 19.7363 19.7363 0 00-4.8852 1.515.0699.0699 0 00-.0321.0277C.5334 9.0458-.319 13.5799.0992 18.0578a.0824.0824 0 00.0312.0561c2.0528 1.5076 4.0413 2.4228 5.9929 3.0294a.0777.0777 0 00.0842-.0276c.4616-.6304.8731-1.2952 1.226-1.9942a.076.076 0 00-.0416-.1057c-.6528-.2476-1.2743-.5495-1.8722-.8923a.077.077 0 01-.0076-.1277c.1258-.0943.2517-.1923.3718-.2914a.0743.0743 0 01.0776-.0105c3.9278 1.7933 8.18 1.7933 12.0614 0a.0739.0739 0 01.0785.0095c.1202.099.246.1981.3728.2924a.077.077 0 01-.0066.1276 12.2986 12.2986 0 01-1.873.8914.0766.0766 0 00-.0407.1067c.3604.698.7719 1.3628 1.225 1.9932a.076.076 0 00.0842.0286c1.961-.6067 3.9495-1.5219 6.0023-3.0294a.077.077 0 00.0313-.0552c.5004-5.177-.8382-9.6739-3.5485-13.6604a.061.061 0 00-.0312-.0286zM8.02 15.3312c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9555-2.4189 2.157-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.9555 2.4189-2.1569 2.4189zm7.9748 0c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9554-2.4189 2.1569-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.946 2.4189-2.1568 2.4189Z"
  "The Discord logo outline (24x24 viewBox).")

(defun agent-tree--discord-icon (kind)
  "The Discord logo for KIND (`on' or `waiting'), as a string to insert.
An inline SVG on graphical displays, else the text stand-in."
  (let ((color (alist-get kind agent-tree-discord-colors))
        (text (alist-get kind agent-tree-discord-symbols)))
    (if (and (display-graphic-p) (image-type-available-p 'svg))
        (propertize
         text 'display
         (create-image
          (format "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\"><path fill=\"%s\" d=\"%s\"/></svg>"
                  color agent-tree--discord-svg-path)
          'svg t :height (frame-char-height) :ascent 'center))
      (propertize text 'face `(:foreground ,color :weight bold)))))

(defvar agent-tree--discord-sessions nil
  "Live Discord-mode sessions (plists from ask-human), read at each refresh.")
(defvar agent-tree--discord-watch nil)

(defun agent-tree--read-discord-sessions ()
  "Status plists of live ask-human servers in Discord mode."
  (let ((dir (expand-file-name agent-tree-discord-dir)))
    (when (file-directory-p dir)
      (delq nil
            (mapcar (lambda (f)
                      (ignore-errors
                        (let ((s (json-parse-string
                                  (with-temp-buffer (insert-file-contents f) (buffer-string))
                                  :object-type 'plist :array-type 'list
                                  :null-object nil :false-object nil)))
                          (and (process-attributes (plist-get s :pid)) s))))
                    (directory-files dir t "\\.json\\'"))))))

(defun agent-tree--buffer-pid (buf)
  "PID of BUF's agent process (the ACP adapter agent-shell started)."
  (ignore-errors
    (let* ((client (map-elt (buffer-local-value 'agent-shell--state buf) :client))
           (proc (map-elt client :process)))
      (and (processp proc) (process-id proc)))))

(defun agent-tree--discord-session (buf)
  "ask-human status plist for BUF if it is in Discord mode, else nil."
  (when-let* ((buf)
              (pid (agent-tree--buffer-pid buf)))
    (seq-find (lambda (s) (memq pid (plist-get s :ancestors)))
              agent-tree--discord-sessions)))

(defun agent-tree--discord-badge (buf)
  "Badge string (with trailing space) for BUF's Discord mode, or \"\"."
  (if-let* ((s (agent-tree--discord-session buf)))
      (let ((waiting (plist-get s :waiting)))
        (propertize (concat (agent-tree--discord-icon (if waiting 'waiting 'on)) " ")
                    'help-echo (format "Discord mode on%s · thread: %s"
                                       (if waiting ", waiting for your reply" "")
                                       (or (plist-get s :thread) "(none yet)"))))
    ""))

(defun agent-tree--discord-legend ()
  "Legend fragment counting sessions in Discord mode, or \"\"."
  (let* ((live (seq-keep (lambda (e) (agent-tree--discord-session (cdr e))) agent-tree--live))
         (waiting (seq-count (lambda (s) (plist-get s :waiting)) live)))
    (if (null live)
        ""
      (concat "   " (agent-tree--discord-icon 'on)
              (format " on Discord %d" (length live))
              (if (> waiting 0)
                  (concat "  " (agent-tree--discord-icon 'waiting)
                          (format " waiting on you %d" waiting))
                "")))))

(defun agent-tree--discord-watch-start ()
  "Refresh the tree whenever a session enters/leaves Discord mode."
  (when agent-tree--discord-watch
    (ignore-errors (file-notify-rm-watch agent-tree--discord-watch)))
  (let ((dir (expand-file-name agent-tree-discord-dir)))
    (ignore-errors (make-directory dir t))
    (setq agent-tree--discord-watch
          (ignore-errors
            (file-notify-add-watch dir '(change)
                                   (lambda (_ev) (agent-tree--refresh-soon)))))))

(agent-tree--discord-watch-start)

;;;; Rendering ----------------------------------------------------------------

(defvar-local agent-tree--collapsed (make-hash-table :test 'equal))
(defvar-local agent-tree--live nil)
(defvar-local agent-tree--origin-uid nil)
(defvar-local agent-tree--rendered-width nil "Window width the tree was last drawn for.")
(defvar-local agent-tree--filter nil
  "Active filter criteria, a plist, or nil when not filtering.
Keys: :status (list of status symbols), :text, :dir, :within (SECONDS . LABEL).
All criteria must match (AND).")
(defvar-local agent-tree--filter-visible nil
  "While filtering: hash of the uids that match or have a matching descendant.")
(defvar-local agent-tree--filter-counts nil
  "While filtering: (MATCHED . TOTAL) among the sessions not hidden as archived.")

(defun agent-tree--on-resize (win)
  "Re-render when WIN, showing the tree, changes width."
  (when (and (window-live-p win)
             (not (equal (window-max-chars-per-line win)
                         (buffer-local-value 'agent-tree--rendered-width
                                             (window-buffer win)))))
    (agent-tree--refresh-soon)))

(defconst agent-tree--status-width 2)   ; one symbol plus a gap
(defconst agent-tree--time-width 5)     ; "now", "12m", "3h", "5d", "2w" plus a gap

(defface agent-tree-header '((t :inherit shadow :weight bold))
  "Face for the column header row.")

(defun agent-tree--format-time (time)
  "Short age of TIME, e.g. \"now\", \"12m\", \"3h\", \"5d\", \"2w\".
The full timestamp is shown when you hover over it."
  (if (or (null time) (eq time 0))
      ""
    (let* ((secs (float-time (time-subtract (current-time) time)))
           (age (cond ((< secs 60) "now")
                      ((< secs 3600) (format "%dm" (/ secs 60)))
                      ((< secs 86400) (format "%dh" (/ secs 3600)))
                      ((< secs 604800) (format "%dd" (/ secs 86400)))
                      (t (format "%dw" (/ secs 604800))))))
      (propertize age 'help-echo (format-time-string "%Y-%m-%d %H:%M" time)))))

(defun agent-tree--hidden-p (uid)
  "Non-nil if UID is archived and archived sessions are hidden."
  (and (not agent-tree-show-archived) (agent-tree--get uid :archived)))

(defconst agent-tree--filter-spans
  '(("1 hour" . 3600) ("1 day" . 86400) ("3 days" . 259200)
    ("1 week" . 604800) ("1 month" . 2592000))
  "Choices for the \"active within\" criterion.")

(defun agent-tree--status-of (uid)
  "Status symbol of UID: its live status, or `closed' without a buffer."
  (let ((buf (cdr (assoc uid agent-tree--live))))
    (if buf (or (buffer-local-value 'agent-tree--status buf) 'idle) 'closed)))

(defun agent-tree--search-text (uid)
  "The text a text filter is matched against."
  (string-join (delq nil (list (agent-tree--get uid :title)
                               (agent-tree--get uid :summary)
                               (agent-tree--get uid :snippet)
                               (agent-tree--get uid :first-prompt)
                               (agent-tree--get uid :cwd)))
               "\n"))

(defun agent-tree--matches-filter-p (uid)
  "Non-nil if UID satisfies every criterion of the active filter."
  (let ((f agent-tree--filter))
    (and (or (null (plist-get f :status))
             (memq (agent-tree--status-of uid) (plist-get f :status)))
         (or (null (plist-get f :text))
             (let ((case-fold-search t)
                   (text (agent-tree--search-text uid)))
               (cl-every (lambda (w) (string-match-p (regexp-quote w) text))
                         (split-string (plist-get f :text) nil t))))
         (or (null (plist-get f :dir))
             (equal (plist-get f :dir) (agent-tree--get uid :cwd)))
         (or (null (plist-get f :within))
             (when-let* ((a (agent-tree--get uid :activity)))
               (< (float-time (time-subtract (current-time) a))
                  (car (plist-get f :within))))))))

(defun agent-tree--visible-p (uid)
  "Non-nil if UID passes the filter (or there is none)."
  (or (null agent-tree--filter)
      (gethash uid agent-tree--filter-visible)))

(defun agent-tree--compute-filter (roots children)
  "Work out which sessions the filter shows: matches plus their ancestors."
  (if (null agent-tree--filter)
      (setq agent-tree--filter-visible nil agent-tree--filter-counts nil)
    (let ((vis (make-hash-table :test 'equal)) (matched 0) (total 0))
      (cl-labels ((visit (uid)
                    ;; Return non-nil if UID or something under it is shown.
                    (unless (agent-tree--hidden-p uid)
                      (cl-incf total)
                      (let ((self (agent-tree--matches-filter-p uid)) (below nil))
                        (when self (cl-incf matched))
                        (dolist (k (gethash uid children))
                          (when (visit k) (setq below t)))
                        (when (or self below) (puthash uid t vis) t)))))
        (dolist (r roots) (visit r)))
      (setq agent-tree--filter-visible vis
            agent-tree--filter-counts (cons matched total)))))

(defun agent-tree--filter-line ()
  "One line describing the active filter and how much of the tree it shows."
  (let* ((f agent-tree--filter)
         (parts (delq nil
                      (list (when (plist-get f :status)
                              (format "status: %s"
                                      (mapconcat (lambda (st) (cadr (assq st agent-tree--status-info)))
                                                 (plist-get f :status) ", ")))
                            (when (plist-get f :text) (format "text: %s" (plist-get f :text)))
                            (when (plist-get f :dir)
                              (format "dir: %s" (abbreviate-file-name (plist-get f :dir))))
                            (when (plist-get f :within)
                              (format "active within %s" (cdr (plist-get f :within))))))))
    (format "Filter: %s   showing %d of %d  (F to change, F c to clear)"
            (string-join parts " · ")
            (car agent-tree--filter-counts) (cdr agent-tree--filter-counts))))

(defun agent-tree--collect (uid depth children)
  "Return visible rows (UID DEPTH KIDS) for UID's subtree, in order.
A hidden (archived) session hides its whole subtree, and while filtering
only matches and their ancestors are included."
  (unless (or (agent-tree--hidden-p uid) (not (agent-tree--visible-p uid)))
    (let ((kids (cl-remove-if (lambda (k) (or (agent-tree--hidden-p k)
                                              (not (agent-tree--visible-p k))))
                              (gethash uid children))))
      (cons (list uid depth kids)
            ;; Folding is ignored while filtering, so matches are never hidden.
            (unless (and (gethash uid agent-tree--collapsed) (not agent-tree--filter))
              (cl-loop for k in kids
                       append (agent-tree--collect k (1+ depth) children)))))))

(defun agent-tree--row-parts (row children)
  "Return (PREFIX TITLE SUFFIX STATUS-INFO SFACE BUF) for ROW."
  (pcase-let* ((`(,uid ,depth ,kids) row)
               (buf (cdr (assoc uid agent-tree--live)))
               (collapsed (and (not agent-tree--filter)
                               (gethash uid agent-tree--collapsed)))
               (status (and buf (buffer-local-value 'agent-tree--status buf)))
               (info (and status (alist-get status agent-tree--status-info)))
               (sface (if info (cadr info) 'agent-tree-ghost))
               (prefix (concat (make-string (* 2 depth) ?\s)
                               (propertize (cond ((null kids) "•") (collapsed "▸") (t "▾"))
                                           'face 'agent-tree-fold-marker)
                               " " (or (agent-tree--get uid :emoji) "•") " "
                               (agent-tree--discord-badge buf)
                               (if (equal uid agent-tree--origin-uid)
                                   (concat (propertize "◀" 'face 'agent-tree-current) " ")
                                 "")
                               (if (agent-tree--get uid :archived)
                                   (propertize "⊘ " 'face 'agent-tree-archived)
                                 "")))
               (forked-from (let ((fp (agent-tree--get uid :fork-parent)))
                              (and fp (gethash fp agent-tree--meta)
                                   (not (equal fp (agent-tree--effective-parent uid)))
                                   fp)))
               (suffix (concat
                        (if (and kids collapsed)
                            (propertize (format " [+%d]" (agent-tree--count kids children))
                                        'face 'agent-tree-fold-marker)
                          "")
                        (if forked-from
                            (propertize (format " ↳ %s"
                                                (agent-tree--shorten
                                                 (or (agent-tree--get forked-from :title) "?") 16))
                                        'face 'agent-tree-context
                                        'help-echo (format "Forked from \"%s\" (U puts it back there)"
                                                           (agent-tree--get forked-from :title)))
                          ""))))
    (list prefix (or (agent-tree--get uid :title) "(untitled)") suffix info sface buf)))

(defun agent-tree--col (n)
  (propertize " " 'display `(space :align-to ,n)))

(defun agent-tree--insert-row (row parts c1 c2 c3 sw)
  "Insert ROW with columns at C1, C2, C3 and a summary SW columns wide."
  (pcase-let* ((`(,uid ,depth ,_kids) row)
               (`(,prefix ,title ,suffix ,_info ,sface ,buf) parts)
               (room (max 6 (- c1 2 (string-width prefix) (string-width suffix))))
               (shown (truncate-string-to-width title room nil nil "…"))
               (status (and buf (buffer-local-value 'agent-tree--status buf)))
               (status-key (if buf (or status 'idle) 'closed))
               (snippet (let ((sn (or (agent-tree--get uid :summary)
                                      (agent-tree--get uid :snippet))))
                          ;; Snippets saved by older versions carried a prefix.
                          (and sn (replace-regexp-in-string "\\`\\(ai\\|you\\): " "" sn))))
               (start (point)))
    (insert prefix
            (cond ((and agent-tree--filter (not (agent-tree--matches-filter-p uid)))
                   (propertize shown 'face 'agent-tree-context))
                  ((agent-tree--get uid :archived) (propertize shown 'face 'agent-tree-archived))
                  ((not buf) (propertize shown 'face 'agent-tree-ghost))
                  ((memq status '(needs-input error)) (propertize shown 'face sface))
                  (t shown))
            suffix
            (agent-tree--col c1)
            (propertize (or (alist-get status-key agent-tree-status-symbols) " ")
                        'face (nth 2 (assq status-key agent-tree--status-info))
                        'help-echo (cadr (assq status-key agent-tree--status-info)))
            (agent-tree--col c2)
            (propertize (agent-tree--format-time (agent-tree--get uid :activity))
                        'face 'agent-tree-time)
            (agent-tree--col c3)
            (if snippet
                (propertize (agent-tree--shorten snippet sw) 'face 'agent-tree-summary)
              "")
            "\n")
    (add-text-properties start (point) (list 'agent-tree-uid uid 'agent-tree-depth depth))))

(defun agent-tree--count (kids children)
  (cl-loop for k in kids
           unless (agent-tree--hidden-p k)
           sum (1+ (agent-tree--count (gethash k children) children))))

(defun agent-tree--uid-at-point () (get-text-property (line-beginning-position) 'agent-tree-uid))

(defun agent-tree--goto-uid (uid)
  "Move to UID's row, or to the first row if it isn't shown."
  (goto-char (or (and uid (text-property-any (point-min) (point-max) 'agent-tree-uid uid))
                 (next-single-property-change (point-min) 'agent-tree-uid)
                 (point-min)))
  (beginning-of-line)
  (back-to-indentation))

(defun agent-tree--legend ()
  "One line explaining the status symbols, with counts where non-zero."
  (let ((counts (make-hash-table)))
    (dolist (e agent-tree--live)
      (cl-incf (gethash (or (buffer-local-value 'agent-tree--status (cdr e)) 'idle)
                        counts 0)))
    (puthash 'closed (- (hash-table-count agent-tree--meta) (length agent-tree--live)) counts)
    (concat
     (mapconcat
     (lambda (st)
       (let* ((n (gethash st counts 0))
              (info (assq st agent-tree--status-info)))
         (concat (propertize (alist-get st agent-tree-status-symbols) 'face (nth 2 info))
                 " "
                 (propertize (concat (cadr info) (if (> n 0) (format " %d" n) ""))
                             'face (if (> n 0) (nth 2 info) 'shadow)))))
     '(needs-input working done error idle closed)
     "  ")
    (agent-tree--discord-legend)
    (let ((n (cl-count-if (lambda (v) (plist-get v :archived))
                          (hash-table-values agent-tree--meta))))
      (if (> n 0)
          (propertize (format "   ⊘ %d archived%s" n
                              (if agent-tree-show-archived " (shown)" " (hidden, s)"))
                      'face 'agent-tree-archived)
        "")))))

(defun agent-tree-refresh ()
  "Re-render the tree."
  (interactive)
  (let ((here (agent-tree--uid-at-point))
        (inhibit-read-only t))
    (setq agent-tree--live (agent-tree--sync))
    (setq agent-tree--discord-sessions (agent-tree--read-discord-sessions))
    (pcase-let* ((`(,roots . ,children) (agent-tree--children-table)))
      (agent-tree--compute-filter roots children)
      (erase-buffer)
      (insert (propertize "Agent sessions" 'face 'bold) "  " (agent-tree--legend) "\n"
              (propertize (concat "RET open · o other pane · O here · n new · N new in directory · f fork · F filter\n"
                                  "R rename · a archive · s show archived · TAB fold · z1-9 depth"
                                  " · gr refresh · gR re-title · q quit\n"
                                  "M-j/M-k move down/up · M-h/M-l out of/into parent · r replant · u undo move · U restore fork parent\n")
                          'face 'agent-tree-time))
      (when agent-tree--filter
        (insert (propertize (agent-tree--filter-line) 'face 'agent-tree-filter) "\n"))
      (insert "\n")
      (if (null roots)
          (insert (propertize "  (no sessions yet — start one with C-c a)\n" 'face 'shadow))
        (let* ((rows (or (cl-loop for r in roots append (agent-tree--collect r 0 children))
                         (progn
                           (insert (propertize
                                    (if agent-tree--filter
                                        "  (no session matches this filter; F c clears it)\n"
                                      "  (every session is archived; s shows them)\n")
                                    'face 'shadow))
                           nil)))
               (parts (mapcar (lambda (row) (agent-tree--row-parts row children)) rows))
               (wanted (or (cl-loop for p in parts
                                    maximize (+ (string-width (nth 0 p)) (string-width (nth 1 p))
                                                (string-width (nth 2 p))))
                           0))
               (c1 (+ 2 (max 28 (min wanted agent-tree-title-column-max))))
               (c2 (+ c1 agent-tree--status-width))
               (c3 (+ c2 agent-tree--time-width))
               (win (get-buffer-window (current-buffer) t))
               (width (if win (window-max-chars-per-line win) (frame-width)))
               ;; Summary fills the rest of the line (one column spare for
               ;; the truncation glyph), but never shrinks to nothing.
               (sw (max 12 (- width c3 1))))
          (setq agent-tree--rendered-width width)
          (when rows
            (insert (propertize "SESSION" 'face 'agent-tree-header)
                    (agent-tree--col c1) ""
                    (agent-tree--col c2) (propertize "AGE" 'face 'agent-tree-header)
                    (agent-tree--col c3) (propertize "SUMMARY" 'face 'agent-tree-header)
                    "\n")
            (cl-mapc (lambda (row part) (agent-tree--insert-row row part c1 c2 c3 sw))
                     rows parts)))))
    (agent-tree--goto-uid (or here agent-tree--origin-uid))))

;;;; Commands -----------------------------------------------------------------

(defun agent-tree--require-uid ()
  (or (agent-tree--uid-at-point) (user-error "No session on this line")))

(defun agent-tree--has-children-p (uid)
  (pcase-let ((`(,_ . ,children) (agent-tree--children-table)))
    (gethash uid children)))

(defun agent-tree--set-collapsed (uid state)
  (if state (puthash uid t agent-tree--collapsed) (remhash uid agent-tree--collapsed))
  (agent-tree-refresh))

(defun agent-tree--other-window ()
  "Select and return a window other than the tree's, splitting if needed.
agent-shell displays a session in the selected window, which would
otherwise be the tree itself."
  (let ((win (or (get-mru-window nil nil t)
                 ;; New pane goes on the side opposite the panel.
                 (split-window nil nil (pcase agent-tree-panel-side
                                         ('below 'above)
                                         ('above 'below)
                                         ('left 'right)
                                         (_ 'left))))))
    (select-window win)
    win))

(defun agent-tree--prepare-window (where)
  "Select the window a session should be shown in.
WHERE is `other' (beside the tree, splitting if needed), `here' (replace
the tree) or nil: beside when the tree is a side panel, else replace it."
  (when (derived-mode-p 'agent-tree-mode)
    (when (or (eq where 'other)
              (and (null where)
                   (window-parameter (selected-window) 'agent-tree-panel)))
      (agent-tree--other-window))))

(defun agent-tree-open (&optional where)
  "Open the session at point (resume it if its buffer is gone).
From a panel the session opens in the other pane; from a full-window tree
it replaces the tree.  WHERE overrides this: `other' or `here'."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (buf (cdr (assoc uid agent-tree--live))))
    (cond
     ((buffer-live-p buf)
      (agent-tree--prepare-window where)
      (if (fboundp 'agent-shell--display-buffer)
          (agent-shell--display-buffer buf)
        (pop-to-buffer-same-window buf)))
     ((agent-tree--get uid :session-id)
      (let ((sid (agent-tree--get uid :session-id)))
        (when (y-or-n-p (format "Buffer is gone; resume session %s? " sid))
          (agent-tree--prepare-window where)
          ;; Claude keeps sessions per project directory, so resume from the
          ;; session's own directory.  The `agent-shell--start' advice ties
          ;; the new buffer to this node.
          (let* ((cwd (agent-tree--get uid :cwd))
                 (default-directory (if (and cwd (file-directory-p cwd))
                                        (file-name-as-directory (expand-file-name cwd))
                                      default-directory)))
            (agent-shell-resume-session sid)))))
     (t (user-error "Session has no id; cannot resume")))))

(defun agent-tree-open-other ()
  "Open the session at point in the other window (a new pane if needed)."
  (interactive)
  (agent-tree-open 'other))

(defun agent-tree-open-here ()
  "Open the session at point in this window, replacing the tree."
  (interactive)
  (agent-tree-open 'here))

(defun agent-tree-toggle-fold ()
  "Toggle folding of the node at point."
  (interactive)
  (let ((uid (agent-tree--require-uid)))
    (when (agent-tree--has-children-p uid)
      (agent-tree--set-collapsed uid (not (gethash uid agent-tree--collapsed))))))

(defun agent-tree-open-fold ()
  "Expand the node at point."
  (interactive)
  (agent-tree--set-collapsed (agent-tree--require-uid) nil))

(defun agent-tree-close-fold ()
  "Collapse the node at point."
  (interactive)
  (let ((uid (agent-tree--require-uid)))
    (when (agent-tree--has-children-p uid)
      (agent-tree--set-collapsed uid t))))

(defun agent-tree--descendants (uid children)
  (cl-loop for k in (gethash uid children)
           append (cons k (agent-tree--descendants k children))))

(defun agent-tree-open-fold-rec ()
  "Expand node at point and all its descendants."
  (interactive)
  (let ((uid (agent-tree--require-uid)))
    (pcase-let ((`(,_ . ,children) (agent-tree--children-table)))
      (dolist (d (cons uid (agent-tree--descendants uid children)))
        (remhash d agent-tree--collapsed)))
    (agent-tree-refresh)))

(defun agent-tree-close-fold-rec ()
  "Collapse node at point and all its descendants."
  (interactive)
  (let ((uid (agent-tree--require-uid)))
    (pcase-let ((`(,_ . ,children) (agent-tree--children-table)))
      (dolist (d (cons uid (agent-tree--descendants uid children)))
        (when (gethash d children) (puthash d t agent-tree--collapsed))))
    (agent-tree-refresh)))

(defun agent-tree-show-depth (n)
  "Show the tree down to depth N (1 = roots only)."
  (interactive "p")
  (clrhash agent-tree--collapsed)
  (pcase-let* ((`(,roots . ,children) (agent-tree--children-table)))
    (cl-labels ((walk (uid depth)
                  (when (gethash uid children)
                    (when (>= depth (1- n)) (puthash uid t agent-tree--collapsed))
                    (dolist (k (gethash uid children)) (walk k (1+ depth))))))
      (dolist (r roots) (walk r 0))))
  (agent-tree-refresh))

(defun agent-tree-unfold-all ()
  "Expand every node."
  (interactive)
  (clrhash agent-tree--collapsed)
  (agent-tree-refresh))

(defun agent-tree-fold-all ()
  "Collapse everything to the roots."
  (interactive)
  (agent-tree-show-depth 1))

(defun agent-tree--parent-uid (uid) (agent-tree--get uid :parent))

(defun agent-tree-collapse-or-parent ()
  "Vim `h': collapse the node, or go to its parent if already collapsed/leaf."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (has-kids (agent-tree--has-children-p uid)))
    (if (and has-kids (not (gethash uid agent-tree--collapsed)))
        (agent-tree--set-collapsed uid t)
      (let ((p (agent-tree--parent-uid uid)))
        (if (and p (gethash p agent-tree--meta))
            (agent-tree--goto-uid p)
          (message "Already at a root"))))))

(defun agent-tree-expand-or-child ()
  "Vim `l': expand the node, or move to its first child if expanded."
  (interactive)
  (let ((uid (agent-tree--require-uid)))
    (cond ((not (agent-tree--has-children-p uid)) (agent-tree-open))
          ((gethash uid agent-tree--collapsed) (agent-tree--set-collapsed uid nil))
          (t (forward-line 1) (back-to-indentation)))))

(defun agent-tree-rename ()
  "Rename the session at point."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (buf (cdr (assoc uid agent-tree--live)))
         (old (or (agent-tree--get uid :title) ""))
         (new (string-trim (read-string "Rename session: " old))))
    (when (string-empty-p new) (user-error "Name shouldn't be empty"))
    (agent-tree--apply-title buf uid new t)
    (agent-tree--save)
    (agent-tree-refresh)))

(defun agent-tree-set-emoji ()
  "Pick an emoji for the session at point (empty input restores auto)."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (e (string-trim (read-string "Emoji (empty = auto): "))))
    (if (string-empty-p e)
        (agent-tree--put uid :emoji-fixed nil)
      (agent-tree--put uid :emoji e)
      (agent-tree--put uid :emoji-fixed t))
    (agent-tree--save)
    (agent-tree-refresh)))

(defun agent-tree-fork ()
  "Fork the session at point, then show the new session."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (buf (cdr (assoc uid agent-tree--live))))
    (unless (buffer-live-p buf) (user-error "Session buffer is gone; open it first"))
    (agent-tree--prepare-window nil)
    (with-current-buffer buf (agent-shell-fork))
    (run-with-timer 0.5 nil
                    (lambda (tb) (when (buffer-live-p tb)
                                   (with-current-buffer tb (agent-tree-refresh))))
                    (current-buffer))))

(declare-function agent-shell-new-shell "agent-shell")

(defun agent-tree--start-session (dir)
  "Start a brand-new agent-shell session in DIR and return its buffer.
It opens where RET would open one.  Call from the tree."
  (let ((tree (current-buffer)))
    (setq agent-tree--last-started nil)
    (agent-tree--prepare-window nil)
    (let ((default-directory (file-name-as-directory (expand-file-name dir)))
          (agent-shell-context-sources nil))  ; never paste tree text into it
      (agent-shell-new-shell))
    (run-with-timer 0.5 nil
                    (lambda (tb) (when (buffer-live-p tb)
                                   (with-current-buffer tb (agent-tree-refresh))))
                    tree)
    agent-tree--last-started))

(defun agent-tree-new (&optional ask-dir)
  "Start a brand-new agent-shell session: a new topic, not a fork.
It starts in the directory of the session at point (or this buffer's
directory).  With a prefix argument ASK-DIR, prompt for the directory.
The session opens where RET would open one."
  (interactive "P")
  (let* ((uid (agent-tree--uid-at-point))
         (cwd (and uid (agent-tree--get uid :cwd)))
         (dir (cond (ask-dir (read-directory-name "Start new session in: "))
                    ((and cwd (file-directory-p cwd)) cwd)
                    (t default-directory))))
    (agent-tree--start-session dir)))

;;;; Moving nodes -------------------------------------------------------------
;; Org-style structure editing.  A session's :parent is where the tree shows
;; it and is yours to change; :fork-parent is the true lineage (read from
;; Claude, or recorded when you fork) and is never touched by a move.

(defvar agent-tree--move-history nil
  "Snapshots of every session's (UID PARENT RANK), newest first, for undo.")

(defun agent-tree--push-history ()
  (let (snap)
    (maphash (lambda (u v) (push (list u (plist-get v :parent) (plist-get v :rank)) snap))
             agent-tree--meta)
    (push snap agent-tree--move-history)
    (when (> (length agent-tree--move-history) 50)
      (setq agent-tree--move-history (seq-take agent-tree--move-history 50)))))

(defun agent-tree-undo-move ()
  "Undo the last move."
  (interactive)
  (unless agent-tree--move-history (user-error "Nothing to undo"))
  (let ((here (agent-tree--uid-at-point)))
    (dolist (e (pop agent-tree--move-history))
      (when (gethash (car e) agent-tree--meta)
        (agent-tree--put (car e) :parent (nth 1 e))
        (agent-tree--put (car e) :rank (nth 2 e))))
    (agent-tree--save)
    (agent-tree-refresh)
    (agent-tree--goto-uid here)
    (message "Undid the last move")))

(defun agent-tree--siblings (uid)
  "UID's siblings, itself included, in display order (ignoring filter/archive)."
  (pcase-let ((`(,roots . ,children) (agent-tree--children-table)))
    (if-let* ((p (agent-tree--effective-parent uid)))
        (gethash p children)
      roots)))

(defun agent-tree--children-of (uid)
  (gethash uid (cdr (agent-tree--children-table))))

(defun agent-tree--set-order (uids)
  "Make UIDS' order manual, first to last."
  (let ((i 0))
    (dolist (u uids) (agent-tree--put u :rank (float (cl-incf i))))))

(defun agent-tree--reveal (uid)
  "Unfold UID and everything above it so it can be seen."
  (let ((u uid))
    (while u (remhash u agent-tree--collapsed)
           (setq u (agent-tree--effective-parent u)))))

(defun agent-tree--shown-sibling (uid dir)
  "The nearest sibling of UID in direction DIR (1 down, -1 up) that is on screen."
  (let* ((sibs (agent-tree--siblings uid))
         (i (cl-position uid sibs :test #'equal)))
    (cl-loop for j = (+ i dir) then (+ j dir)
             while (and (>= j 0) (< j (length sibs)))
             for s = (nth j sibs)
             when (and (not (agent-tree--hidden-p s)) (agent-tree--visible-p s))
             return s)))

(defun agent-tree--finish-move (uid message)
  (agent-tree--save)
  (agent-tree-refresh)
  (agent-tree--goto-uid uid)
  (message "%s" message))

(defun agent-tree--move-sibling (dir)
  (let* ((uid (agent-tree--require-uid))
         (other (agent-tree--shown-sibling uid dir)))
    (unless other (user-error "Already %s" (if (> dir 0) "last" "first")))
    (agent-tree--push-history)
    (let* ((sibs (remove uid (agent-tree--siblings uid)))
           (at (+ (cl-position other sibs :test #'equal) (if (> dir 0) 1 0))))
      (agent-tree--set-order (append (seq-take sibs at) (list uid) (nthcdr at sibs))))
    (agent-tree--finish-move uid (format "Moved %s %s" (agent-tree--get uid :title)
                                         (if (> dir 0) "down" "up")))))

(defun agent-tree-move-down ()
  "Move the session at point (with its forks) below its next sibling."
  (interactive)
  (agent-tree--move-sibling 1))

(defun agent-tree-move-up ()
  "Move the session at point (with its forks) above its previous sibling."
  (interactive)
  (agent-tree--move-sibling -1))

(defun agent-tree-promote ()
  "Take the session at point out of its parent, placing it right after it."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (parent (agent-tree--effective-parent uid)))
    (unless parent (user-error "Already at the top level"))
    (agent-tree--push-history)
    (let* ((grand (agent-tree--effective-parent parent))
           (row (agent-tree--siblings parent))
           (at (1+ (cl-position parent row :test #'equal))))
      (agent-tree--put uid :parent grand)
      (agent-tree--set-order (append (seq-take row at) (list uid) (nthcdr at row))))
    (agent-tree--finish-move
     uid (format "Moved %s out of %s" (agent-tree--get uid :title)
                 (agent-tree--get parent :title)))))

(defun agent-tree-demote ()
  "Make the session at point the last child of the sibling above it."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (target (agent-tree--shown-sibling uid -1)))
    (unless target (user-error "No sibling above to move under"))
    (agent-tree--push-history)
    (let ((kids (remove uid (agent-tree--children-of target))))
      (agent-tree--put uid :parent target)
      (agent-tree--set-order (append kids (list uid)))
      (agent-tree--reveal target))
    (agent-tree--finish-move
     uid (format "Moved %s into %s" (agent-tree--get uid :title)
                 (agent-tree--get target :title)))))

(defun agent-tree--path-label (uid)
  "UID's title preceded by its parents, e.g. \"Login flow › Login tests\"."
  (let (parts (u uid))
    (while u
      (push (or (agent-tree--get u :title) "(untitled)") parts)
      (setq u (agent-tree--effective-parent u)))
    (string-join parts " › ")))

(defun agent-tree--replant-choices (banned)
  "Alist of (LABEL . UID) for places a session may go, `:top' for the top level."
  (let (acc (seen (make-hash-table :test 'equal)))
    (maphash (lambda (u _v)
               (unless (or (member u banned) (agent-tree--hidden-p u))
                 (let* ((label (agent-tree--path-label u))
                        (n (cl-incf (gethash label seen 0))))
                   (push (cons (if (> n 1) (format "%s #%d" label n) label) u) acc))))
             agent-tree--meta)
    (cons (cons "(top level)" :top)
          (sort acc (lambda (a b) (string< (car a) (car b)))))))

(defun agent-tree-replant ()
  "Move the session at point (with its forks) anywhere in the tree.
Pick the session to put it under, or the top level.  It becomes that
session's last child; reorder it afterwards with M-j / M-k."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (banned (cons uid (agent-tree--descendants
                            uid (cdr (agent-tree--children-table)))))
         (choices (agent-tree--replant-choices banned))
         (pick (completing-read
                (format "Replant \"%s\" under: " (agent-tree--get uid :title))
                (mapcar #'car choices) nil t))
         (dest (cdr (assoc pick choices))))
    (agent-tree--push-history)
    (if (eq dest :top)
        (let ((roots (remove uid (car (agent-tree--children-table)))))
          (agent-tree--put uid :parent nil)
          (agent-tree--set-order (cons uid roots)))
      (let ((kids (remove uid (agent-tree--children-of dest))))
        (agent-tree--put uid :parent dest)
        (agent-tree--set-order (append kids (list uid)))
        (agent-tree--reveal dest)))
    (agent-tree--finish-move
     uid (format "Replanted %s %s" (agent-tree--get uid :title)
                 (if (eq dest :top) "at the top level"
                   (format "under %s" (agent-tree--get dest :title)))))))

(defun agent-tree-restore-lineage ()
  "Put the session at point back under the session it was forked from."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (fork (let ((fp (agent-tree--get uid :fork-parent)))
                 (and fp (gethash fp agent-tree--meta) fp))))
    (unless (or fork (agent-tree--effective-parent uid))
      (user-error "It was never moved: it isn't a fork and is at the top level"))
    (when (equal fork (agent-tree--effective-parent uid))
      (user-error "Already under the session it was forked from"))
    (agent-tree--push-history)
    (agent-tree--put uid :parent fork)
    (agent-tree--put uid :rank nil)
    (when fork (agent-tree--reveal fork))
    (agent-tree--finish-move
     uid (if fork (format "Put %s back under %s" (agent-tree--get uid :title)
                          (agent-tree--get fork :title))
           (format "Put %s back at the top level" (agent-tree--get uid :title))))))

(defun agent-tree-new-in-directory ()
  "Start a brand-new session, asking which directory to start it in."
  (interactive)
  (agent-tree-new t))

(defun agent-tree-reclassify ()
  "Ask the model to re-title and re-classify the session at point."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (buf (cdr (assoc uid agent-tree--live))))
    (unless (buffer-live-p buf) (user-error "Session buffer is gone"))
    (unless agent-tree-llm-enabled (user-error "`agent-tree-llm-enabled' is nil"))
    (when (and (string-empty-p (buffer-local-value 'agent-tree--tail buf))
               (not (agent-tree--get uid :first-prompt)))
      (user-error "Nothing to classify yet: no prompt seen in this session"))
    (agent-tree--llm-classify buf t)
    (message "agent-tree: asking %s…" agent-tree-llm-model)))

(defun agent-tree-archive ()
  "Archive the session at point, or unarchive it if it is archived.
Archiving only hides it (and the forks under it) from the tree; the
buffer stays open.  Sending a new prompt in it unarchives it."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (archived (agent-tree--get uid :archived))
         ;; Where to land afterwards if this row disappears.
         (next (save-excursion
                 (or (and (zerop (forward-line 1)) (agent-tree--uid-at-point))
                     (progn (forward-line -2) (agent-tree--uid-at-point))))))
    (agent-tree--put uid :archived (not archived))
    (agent-tree--save)
    (agent-tree-refresh)
    (if archived
        (message "Unarchived %s" (agent-tree--get uid :title))
      (let ((forks (agent-tree--count (gethash uid (cdr (agent-tree--children-table)))
                                      (cdr (agent-tree--children-table)))))
        (message "Archived %s%s%s" (agent-tree--get uid :title)
                 (if (> forks 0) (format " (and %d fork%s under it)" forks
                                         (if (= forks 1) "" "s"))
                   "")
                 (if agent-tree-show-archived "" "; s shows archived")))
      (unless agent-tree-show-archived
        (agent-tree--goto-uid next)))))

(defun agent-tree-toggle-show-archived ()
  "Show or hide archived sessions."
  (interactive)
  (setq agent-tree-show-archived (not agent-tree-show-archived))
  (agent-tree-refresh)
  (message (if agent-tree-show-archived "Showing archived sessions"
             "Hiding archived sessions")))

(defun agent-tree--filter-put (key value)
  "Set filter criterion KEY to VALUE (nil removes it) and redraw."
  (let ((plist (plist-put (copy-sequence agent-tree--filter) key value)) new)
    (cl-loop for (k v) on plist by #'cddr
             when v do (setq new (append new (list k v))))
    (setq agent-tree--filter new)
    (agent-tree-refresh)
    (message (if new "%s" "Filter cleared") (and new (agent-tree--filter-line)))))

(defun agent-tree-filter ()
  "Filter the tree by status, text, directory or recent activity.
Criteria combine (all must match).  A matching session stays under its
parents, which are dimmed if they don't match themselves, and folding is
ignored so no match is hidden.  Choose a criterion again to change it; an
empty answer removes just that one, and `c' clears them all."
  (interactive)
  (pcase (car (read-multiple-choice
               "Filter by"
               '((?s "status") (?t "text") (?d "directory") (?a "active within")
                 (?c "clear all"))))
    (?s (let* ((labels (mapcar #'cadr agent-tree--status-info))
               (current (mapcar (lambda (st) (cadr (assq st agent-tree--status-info)))
                                (plist-get agent-tree--filter :status)))
               (picked (completing-read-multiple
                        "Status (comma-separated; empty removes): " labels nil t
                        (string-join current ","))))
          (agent-tree--filter-put
           :status (delq nil (mapcar (lambda (l)
                                       (car (seq-find (lambda (e) (equal (cadr e) l))
                                                      agent-tree--status-info)))
                                     picked)))))
    (?t (agent-tree--filter-put
         :text (let ((text (string-trim
                            (read-string "Text (all words must match; empty removes): "
                                         (plist-get agent-tree--filter :text)))))
                 (and (not (string-empty-p text)) text))))
    (?d (agent-tree--filter-put
         :dir (let ((dir (completing-read
                          "Directory (empty removes): "
                          (delete-dups
                           (delq nil (mapcar (lambda (v) (plist-get v :cwd))
                                             (hash-table-values agent-tree--meta))))
                          nil nil (plist-get agent-tree--filter :dir))))
                (and (not (string-empty-p dir)) dir))))
    (?a (agent-tree--filter-put
         :within (let ((choice (completing-read
                                "Active within (empty removes): "
                                (mapcar #'car agent-tree--filter-spans) nil t)))
                   (and (not (string-empty-p choice))
                        (cons (cdr (assoc choice agent-tree--filter-spans)) choice)))))
    (?c (setq agent-tree--filter nil)
        (agent-tree-refresh)
        (message "Filter cleared"))))

(defun agent-tree-kill ()
  "Kill the session buffer at point, or forget a ghost entry."
  (interactive)
  (let* ((uid (agent-tree--require-uid))
         (buf (cdr (assoc uid agent-tree--live))))
    (cond
     ((buffer-live-p buf)
      (when (y-or-n-p (format "Kill %s? " (buffer-name buf)))
        (kill-buffer buf)))
     ((y-or-n-p "Forget this dead session? ")
      (remhash uid agent-tree--meta)
      (agent-tree--save)))
    (agent-tree-refresh)))

;;;; Mode ---------------------------------------------------------------------

(defvar agent-tree-mode-map (make-sparse-keymap))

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
    ("gr" . agent-tree-refresh)
    ("gR" . agent-tree-reclassify)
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
    (with-current-buffer buf (agent-tree-refresh))))

(global-set-key (kbd "C-c v t") #'agent-tree)

;; On a re-load, re-evaluate every option's default (customize-saved values
;; are still honoured).  `defcustom' ignores a re-load, so a changed default
;; would never show.  (Faces are handled at the top of the file.)
(when agent-tree--reload
  (mapatoms
   (lambda (sym)
     (when (and (string-prefix-p "agent-tree-" (symbol-name sym))
                (not (string-prefix-p "agent-tree--" (symbol-name sym))))
       (when (get sym 'standard-value)
         (custom-reevaluate-setting sym))))))

(provide 'agent-tree)
;;; agent-tree.el ends here
