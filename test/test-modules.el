;;; test-modules.el: the modules load on their own and compile without warnings. -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).

(defvar fails 0)
(defmacro check (desc form) `(if ,form (message "  ok   %s" ,desc) (cl-incf fails) (message "  FAIL %s" ,desc)))

(defun run-emacs (&rest args)
  "Run a separate `emacs -Q --batch ARGS'; return (EXIT-CODE . OUTPUT)."
  (with-temp-buffer
    (let ((code (apply #'call-process "emacs" nil t nil "-Q" "--batch" args)))
      (cons code (buffer-string)))))

(let* ((main (expand-file-name "agent-tree.el" agent-tree-test-root))
       (modules (directory-files agent-tree-test-root nil "\\`agent-tree.*\\.el\\'")))
  (message "files: %s" (mapconcat #'identity modules " "))
  (message "loading from anywhere:")
  (let ((r (let ((default-directory "/")      ; no -L, not in the repo: the file must find its modules itself
                 (data (make-temp-file "agent-tree-data" nil ".eld")))
             (run-emacs "--eval" (format "(progn (setq agent-tree-file %S) (load %S nil t) (princ (list (featurep 'agent-tree) (featurep 'agent-tree-render) (featurep 'agent-tree-moves) (fboundp 'agent-tree))))" data main)))))
    (check "loading agent-tree.el alone pulls in every module" (and (eq (car r) 0) (string-match-p "(t t t t)" (cdr r)))))
  (message "compiling (in a scratch copy, warnings are errors):")
  (let* ((copy (expand-file-name "compile" agent-tree-test-tmp))
         (default-directory copy))
    (make-directory copy t)
    (dolist (f modules) (copy-file (expand-file-name f agent-tree-test-root) (expand-file-name f copy) t))
    (let ((r (apply #'run-emacs "-L" copy "--eval" "(setq byte-compile-error-on-warn t)" "-f" "batch-byte-compile"
                    (mapcar (lambda (f) (expand-file-name f copy)) modules))))
      (check "every module compiles with no warnings" (eq (car r) 0))
      (unless (eq (car r) 0) (message "%s" (substring (cdr r) 0 (min 800 (length (cdr r))))))))
  (message "layout:")
  (check "each module provides its own feature"
         (cl-every (lambda (f)
                     (with-temp-buffer
                       (insert-file-contents (expand-file-name f agent-tree-test-root))
                       (re-search-forward (format "^(provide '%s)" (file-name-sans-extension f)) nil t)))
                   modules)))
(message "FAILS: %d" fails)
