;;; helper.el --- shared setup for the agent-tree test scripts -*- lexical-binding: t; -*-
;;
;; run.sh loads this first (emacs -Q --batch -l test/helper.el -l test/test-X.el).
;; Everything a test writes goes under `agent-tree-test-tmp', never to your real
;; ~/.emacs.d/agent/tree.eld.

(defvar agent-tree-test-root
  (file-name-directory (directory-file-name (file-name-directory load-file-name)))
  "The repository root.")

(defvar agent-tree-test-tmp
  (or (getenv "AGENT_TREE_TMP") (make-temp-file "agent-tree-test" t))
  "Scratch directory for this run.")

(add-to-list 'load-path agent-tree-test-root)

(defun agent-tree-test-load ()
  "Load the code under test from this repository (never from ~/.emacs.d)."
  (load (expand-file-name "agent-tree.el" agent-tree-test-root) nil t))

(defun agent-tree-test-file ()
  "A fresh path for agent-tree's saved data."
  (let ((f (make-temp-file "tree-" nil ".eld" nil)))
    (delete-file f)
    (expand-file-name (file-name-nondirectory f) agent-tree-test-tmp)))
