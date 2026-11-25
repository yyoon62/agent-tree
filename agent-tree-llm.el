;;; agent-tree-llm.el --- Model calls for titles, status, emoji and summaries -*- lexical-binding: t; -*-

;; This file is part of agent-tree (see agent-tree.el).

;;; Code:

(require 'agent-tree-core)
(require 'agent-tree-status)
(require 'agent-tree-titles)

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

(provide 'agent-tree-llm)
;;; agent-tree-llm.el ends here
