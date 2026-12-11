#!/bin/sh
# Claude Code command hook for UserPromptSubmit and PostToolUse: hands the
# session any notes left for it on the orch graph, as additionalContext,
# and marks them delivered. Prints nothing when there are none.
[ -n "$ORCH_DISABLE" ] && exit 0
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case $link in
    /*) self=$link ;;
    *) self=$(dirname "$self")/$link ;;
  esac
done
here=$(cd "$(dirname "$self")" && pwd -P)
"$here/../bin/orch" inbox --hook 2>/dev/null
exit 0
