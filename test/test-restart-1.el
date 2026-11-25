;;; test-restart-1.el: first run: create sessions, then "quit Emacs" (saves). -*- lexical-binding: t; -*-
;; Run through test/run.sh (it loads test/helper.el first).


(load (expand-file-name "restart-common.el" (file-name-directory (or load-file-name buffer-file-name))) nil t)
(defun agent-shell--start (&rest args) (mk "Claude Agent @ young" (format "s-%d" (random 100000))))
(advice-add 'agent-shell--start :around #'agent-tree--record-fork)
(let* ((w (mk "Wedding planning" "s-wed"))                 ; user-named
       (a (mk "Claude Agent @ young<2>" "s-auth")))
  (make-directory (expand-file-name "rs-proj" agent-tree-test-tmp) t) (with-current-buffer a (setq default-directory (file-name-as-directory (expand-file-name "rs-proj" agent-tree-test-tmp))))      ; default name -> auto title
  (agent-tree--sync)
  (ev a 'input-submitted :prompt "Fix the failing login test")
  (ev a 'agent-message-chunk :text-chunk "Which approach do you prefer?") (ev a 'turn-complete)
  (let ((f (with-current-buffer a (agent-shell--start :fork-session-id "s-auth"))))
    (puthash f "s-fork" fake-sids)
    (ev f 'input-submitted :prompt "write regression tests"))
  (let ((old (mk "Claude Agent @ young<5>" "s-old")))
    (ev old 'input-submitted :prompt "old experiment")
    (agent-tree--sync)
    (agent-tree--put (agent-tree--ensure-uid old) :archived t))
  (agent-tree)
  (message "SESSION 1 (before quitting Emacs):\n%s" (with-current-buffer agent-tree-buffer-name (buffer-string))))
(run-hooks 'kill-emacs-hook)   ; what quitting Emacs does

(message "FAILS: 0")
