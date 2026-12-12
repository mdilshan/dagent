#!/bin/sh
# Claude Code command hook: appends the hook event (stdin JSON) as one
# line to the project's orch log. Needs only sh, date, tr, wc, cat, sed;
# uses jq when present to keep the line small.
#
# Writes to stdout only on SessionStart, where Claude Code adds it to the
# session's context: the agent protocol (AGENTS.md), so no project needs
# a CLAUDE.md line for it, then the open tasks (orch tasks --open).
# ORCH_NO_PROTOCOL=1 turns that off. Every other
# event prints nothing. Always exits 0.

[ -n "$ORCH_DISABLE" ] && exit 0

home=${ORCH_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/orch}
tmp="${TMPDIR:-/tmp}/orch-hook.$$"
trap 'rm -f "$tmp" "$tmp.l"' EXIT INT TERM

# JSON never holds a raw newline inside a string, so removing them makes
# a pretty-printed payload one line without changing its meaning.
tr -d '\n\r' > "$tmp" || exit 0
[ -s "$tmp" ] || exit 0

field() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$tmp" |
    head -n 1
}

project=$ORCH_PROJECT
if [ -z "$project" ]; then
  dir=${CLAUDE_PROJECT_DIR:-$PWD}
  d=$dir
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    [ -e "$d/.git" ] && break
    d=$(dirname "$d")
  done
  [ -e "$d/.git" ] || d=$dir
  d=$(cd "$d" 2>/dev/null && pwd -P) || d=$dir
  project=$(basename "$d")
  # Same rule as log.project_for: a second clone with the same basename
  # gets the first 6 hex of sha256 of its root.
  if [ -f "$home/$project/root" ] && [ "$(cat "$home/$project/root")" != "$d" ]
  then
    h=$( { printf %s "$d" | sha256sum 2>/dev/null ||
      printf %s "$d" | shasum -a 256; } | cut -c1-6)
    project="$project-$h"
  fi
  claim=$d
fi

# A session started in one repo may edit another (one Claude session
# managing several clones). An event whose file path lies inside another
# known project's root is filed under that project; the longest root wins.
fp=""
if command -v jq >/dev/null 2>&1; then
  fp=$(jq -r '.tool_input.file_path // .tool_input.notebook_path //
    .tool_input.path // empty' "$tmp" 2>/dev/null)
else
  fp=$(field file_path)
fi
if [ -n "$fp" ]; then
  case $fp in /*) ;; *) fp="$(field cwd)/$fp" ;; esac
  best=""
  for r in "$home"/*/root; do
    [ -f "$r" ] || continue
    root=$(cat "$r")
    case $fp in
      "$root"/*)
        if [ ${#root} -gt ${#best} ]; then
          best=$root
          routed=$(basename "$(dirname "$r")")
        fi ;;
    esac
  done
  if [ -n "$best" ] && [ "$routed" != "$project" ]; then
    project=$routed
    claim=""
  fi
fi

if command -v jq >/dev/null 2>&1; then
  payload=$(jq -c '
    def cut: if type == "string" then .[0:300] else . end;
    def clean: with_entries(select(.value != null));
    {session_id, hook_event_name, cwd, agent_id, agent_type, tool_name,
     tool_use_id, notification_type, message, title, source, model,
     task_id, task_subject, task_description, teammate_name,
     stop_hook_active,
     prompt: (.prompt | cut),
     tool_input: (if (.tool_input | type) == "object" then
       (.tool_input | {file_path, notebook_path, path, pattern,
        description, subagent_type, command: (.command | cut)} | clean)
       else null end)} | clean' "$tmp" 2>/dev/null)
fi

if [ -z "$payload" ]; then
  size=$(wc -c < "$tmp")
  if [ "$size" -le 65536 ]; then
    payload=$(cat "$tmp")
  else
    payload="{\"slim\":\"too large without jq\""
    for k in session_id hook_event_name cwd agent_id agent_type tool_name \
      tool_use_id notification_type; do
      v=$(field "$k")
      [ -n "$v" ] && payload="$payload,\"$k\":\"$v\""
    done
    payload="$payload}"
  fi
fi

if [ "$(field hook_event_name)" = "SessionStart" ] && [ -n "$CLAUDE_ENV_FILE" ]
then
  sid=$(field session_id)
  if [ -n "$sid" ]; then
    {
      echo "export ORCH_SESSION='$sid'"
      echo "export ORCH_PROJECT='$project'"
    } >> "$CLAUDE_ENV_FILE"
  fi
fi

mkdir -p "$home/$project" || exit 0
if [ -n "$claim" ] && [ ! -f "$home/$project/root" ]; then
  printf %s "$claim" > "$home/$project/root"
fi
now=$(date -u +%s)
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
# One write(2) of the whole line on an O_APPEND file keeps concurrent
# hooks from interleaving; cat writes up to 128 KiB in a single call.
printf '{"v":1,"t":"hook","at":%s,"ts":"%s","e":%s}\n' \
  "$now" "$ts" "$payload" > "$tmp.l"
cat "$tmp.l" >> "$home/$project/events.jsonl"

if [ "$(field hook_event_name)" = "SessionStart" ] && [ -z "$ORCH_NO_PROTOCOL" ]
then
  repo=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
  if [ -n "$repo" ] && [ -f "$repo/AGENTS.md" ]; then
    echo "orch is recording this session (project: $project)."
    echo "Keep its task graph true by following this protocol:"
    echo
    cat "$repo/AGENTS.md"
    # Which tasks are open, so after a compact or resume the agent can tell
    # whether new work continues one of them.
    if command -v nvim >/dev/null 2>&1; then
      echo
      "$repo/bin/orch" tasks --open --project "$project" \
        --session "$(field session_id)" 2>/dev/null
    fi
  fi
fi
exit 0
