;;; test-summary-width.el: The summary column fills the window and re-fits when it is resized. -*- lexical-binding: t; -*-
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
(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))
(defun summary-width ()
  "Width of the rendered summary text on the 'alpha' row."
  (with-current-buffer agent-tree-buffer-name
    (goto-char (point-min)) (search-forward "alpha")
    (let* ((bol (line-beginning-position)) (eol (line-end-position)) (last nil) (pos bol))
      (while (< pos eol) (when (get-text-property pos 'display) (setq last pos)) (setq pos (1+ pos)))
      (string-width (buffer-substring (1+ last) eol)))))
(let ((a (mk "alpha" "s-a")))
  (agent-tree--load)
  (agent-tree--sync)
  (agent-tree--put (agent-tree--ensure-uid a) :summary
                   (mapconcat #'identity (make-list 60 "word") " "))   ; 299 chars, longer than any window
  (switch-to-buffer a) (delete-other-windows)
  (when (getenv "WIDE") (set-frame-size (selected-frame) 200 40))
  (agent-tree)
  (let* ((tw (get-buffer-window agent-tree-buffer-name))
         (full (window-max-chars-per-line tw))
         (w1 (summary-width)))
    (message "    frame=%d tree-window=%d summary=%d (old fixed width was 48)" (frame-width) full w1)
    (check "summary fills the space left in the window (within a word)"
           (with-current-buffer agent-tree-buffer-name
             (goto-char (point-min)) (search-forward "alpha")
             (let ((c3 (car (last (let (cols (pos (line-beginning-position)))
                                    (while (< pos (line-end-position))
                                      (let ((d (get-text-property pos 'display)))
                                        (when (and (consp d) (eq (car d) 'space)) (push (plist-get (cdr d) :align-to) cols)))
                                      (setq pos (1+ pos)))
                                    (nreverse cols))))))
               (message "    available=%d" (- full c3 1))
               (>= w1 (- full c3 1 5)))))
    (check "summary fits within the window (no overflow)"
           (with-current-buffer agent-tree-buffer-name
             (goto-char (point-min)) (search-forward "alpha")
             (let ((c3 (car (last (let (cols (pos (line-beginning-position)))
                                    (while (< pos (line-end-position))
                                      (let ((d (get-text-property pos 'display)))
                                        (when (and (consp d) (eq (car d) 'space)) (push (plist-get (cdr d) :align-to) cols)))
                                      (setq pos (1+ pos)))
                                    (nreverse cols))))))
               (<= (+ c3 w1) full))))
    ;; narrow the tree window: split it side by side
    (with-selected-window tw (split-window-right))
    (agent-tree--on-resize tw)
    (accept-process-output nil 0.5)       ; let the debounced refresh run
    (let ((w2 (summary-width)))
      (message "    after narrowing: tree-window=%d summary=%d" (window-max-chars-per-line tw) w2)
      (check "narrower window -> summary re-rendered narrower" (< w2 w1)))))
(message "FAILS: %d" fails)
