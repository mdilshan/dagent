#!/bin/sh
# Claude Code command hook for UserPromptSubmit: when the prompt mentions
# orch graph nodes (@orch:<task>[/<step>], copied with y / Y in Neovim),
# hands their context to the session as additionalContext. Prints nothing
# otherwise. Always exits 0.
[ -n "$ORCH_DISABLE" ] && exit 0
payload=$(cat)
case $payload in
  *@orch:*) ;;
  *) exit 0 ;;
esac
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case $link in
    /*) self=$link ;;
    *) self=$(dirname "$self")/$link ;;
  esac
done
here=$(cd "$(dirname "$self")" && pwd -P)
printf '%s' "$payload" | "$here/../bin/orch" mention --hook 2>/dev/null
exit 0
