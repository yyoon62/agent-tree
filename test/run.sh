#!/bin/sh
# Run every test in a headless Emacs.  Exit status is non-zero if any fails.
#   test/run.sh            all tests
#   test/run.sh filter     only tests whose name contains "filter"
# Needs `emacs` on PATH.  test-no-tree-context needs agent-shell installed
# (set AGENT_SHELL_BUILD to the directory holding agent-shell/, acp/, shell-maker/)
# and is skipped otherwise.
cd "$(dirname "$0")/.." || exit 2
AGENT_TREE_TMP=$(mktemp -d); export AGENT_TREE_TMP
trap 'rm -rf "$AGENT_TREE_TMP"' EXIT
status=0; ran=0
for t in test/test-*${1:+*$1*}.el; do
  [ -e "$t" ] || { echo "no tests match"; exit 2; }
  out=$(cd "$AGENT_TREE_TMP" && emacs -Q --batch -l "$OLDPWD/test/helper.el" -l "$OLDPWD/$t" 2>&1)
  fails=$(printf '%s\n' "$out" | grep -E '^FAILS: [0-9]+' | tail -1 | sed 's/FAILS: //')
  ran=$((ran + 1))
  if [ "$fails" = "0" ]; then
    note=""; printf '%s' "$out" | grep -q '^SKIPPED' && note="  (skipped: agent-shell not found)"
    echo "ok    $t$note"
  else
    echo "FAIL  $t (${fails:-no result})"
    printf '%s\n' "$out" | grep -E 'FAIL|rror' | head -8
    status=1
  fi
done
echo "$ran test files, $([ $status = 0 ] && echo all passed || echo FAILURES)"
exit $status
