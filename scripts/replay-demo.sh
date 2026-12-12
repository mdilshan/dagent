#!/bin/sh
# Replays a synthetic Claude Code session that builds the concept's
# example task: realistic hook JSON through hooks/orch-event.sh, plus the
# orch CLI calls an agent makes. Writes to $ORCH_HOME (default
# ~/.local/state/orch) under project $ORCH_PROJECT (default orch-demo).
set -eu
here=$(cd "$(dirname "$0")/.." && pwd -P)
orch="$here/bin/orch"
hook="$here/hooks/orch-event.sh"
export ORCH_PROJECT="${ORCH_PROJECT:-orch-demo}"
sid="5e55a7d0-demo-4c1e-9b7a-$(date +%s)"
cwd=$PWD

ev() { # ev <HookEvent> [extra json fields]
  extra=${2:-}
  printf '{\n  "session_id": "%s",\n  "transcript_path": "/tmp/t.jsonl",\n  "cwd": "%s",\n  "permission_mode": "default",\n  "hook_event_name": "%s"%s\n}\n' \
    "$sid" "$cwd" "$1" "$extra" | "$hook"
}
bash_call() { # what the agent's Bash tool does: hooks around an orch call
  ev PreToolUse ", \"tool_name\": \"Bash\", \"tool_use_id\": \"tu$$\", \"tool_input\": {\"command\": \"orch $1\"}"
  shift
  "$orch" "$@"
  ev PostToolUse ", \"tool_name\": \"Bash\", \"tool_use_id\": \"tu$$\", \"tool_input\": {\"command\": \"orch\"}, \"tool_response\": {\"stdout\": \"\"}"
}
edit() { # edit <file> [agent_id agent_type]
  a=""
  [ $# -ge 3 ] && a=", \"agent_id\": \"$2\", \"agent_type\": \"$3\""
  ev PostToolUse ", \"tool_name\": \"Edit\", \"tool_use_id\": \"e$$\", \"tool_input\": {\"file_path\": \"$cwd/$1\", \"old_string\": \"a\", \"new_string\": \"b\"}, \"tool_response\": {\"filePath\": \"$cwd/$1\"}$a"
}

envf=$(mktemp)
CLAUDE_ENV_FILE=$envf ev SessionStart ', "source": "startup", "model": "claude-opus-5-5"'
. "$envf"
rm -f "$envf"
ev UserPromptSubmit ', "prompt": "Knowledge: one sort pipeline for typed text, answers and imports"'

purpose="One sort pipeline for typed text, answers and imports."
purpose="$purpose Out: auto-sync and new sources."
task=$("$orch" task new "Knowledge: one sort pipeline" --purpose "$purpose")
export ORCH_TASK="$task"
s() { "$orch" step "$@"; }

s add 1 "Read the code" --kind PLAN --size small --risk none \
  --scope "Map how pasted text, imports and setup proposals flow today." \
  --touches "knowledge sort, plugin imports, setup steps"
s add 2 "Design doc" --kind DOCS --after 1 --size small --risk none \
  --scope "One pipeline for all knowledge, no auto-sync." --touches docs/98
s add 3a "Imports feed the source" --kind NEW --after 2 --size medium \
  --risk "low: new path, old rows untouched" \
  --scope "Store what a sheet or file yields as text in the knowledge source." \
  --touches "knowledge source table, plugin hand-off"
s add d1 "auto-sync every 15 min" --kind EXTEND --after 2 --size small \
  --scope "Re-read knowledge tabs on a timer."
s add 3b "Never auto-sync" --kind CHANGE --after 2 --size small --risk low \
  --scope "Knowledge tabs are never re-read on a timer; the owner presses Sync."
s add 4 "One sort pipeline" --kind EXTEND --after 3a,3b --size medium \
  --risk "medium: change detection relies on the AI citing its sources" \
  --scope "The sort reads typed text, answers and imports together."
s add 5 "One sources screen" --kind CHANGE --after 4 --size small --risk low \
  --scope "Text, answers and imports in one list, one menu to add." \
  --touches "setup step 2"
s add 6 "Prove on :5100" --kind TEST --after 5 --size small --risk none
s add 7 "Your call: live data" --kind PLAN --after 6 --size decision \
  --risk "high: agents could lose answers"
s add 8 "Report to you" --kind DOCS --after 7 --size small

bash_call "step start 1" step start 1
bash_call "step done 1" step done 1
s start 2
edit docs/98-knowledge-pipeline.md
s done 2
"$orch" log split "step 3 split into 3a + 3b, in parallel" --step 3a

ev SubagentStart ', "agent_id": "agA", "agent_type": "general-purpose"'
s start 3a --agent "agent A"
edit internal/service/knowledge_source.go agA general-purpose
ev SubagentStart ', "agent_id": "agB", "agent_type": "general-purpose"'
s start 3b --agent "agent B"
edit internal/plugin/sweep.go agB general-purpose
s drop d1 --reason "knowledge is unstructured; re-reading costs AI every time"
s done 3a
ev SubagentStop ', "agent_id": "agA", "agent_type": "general-purpose", "stop_hook_active": false, "agent_transcript_path": "/tmp/a.jsonl", "last_assistant_message": "done"'
s done 3b
ev SubagentStop ', "agent_id": "agB", "agent_type": "general-purpose", "stop_hook_active": false, "agent_transcript_path": "/tmp/b.jsonl", "last_assistant_message": "done"'

s start 4
edit internal/service/knowledge_sort.go
s done 4

ev SubagentStart ', "agent_id": "agA2", "agent_type": "general-purpose"'
s start 5 --agent "agent A"
edit internal/handler/sources.go agA2 general-purpose
edit web/templates/sources.templ agA2 general-purpose

s add f1 "price list bug" --kind CHANGE --after 4 --status found \
  --reason "existed before this task" --size small \
  --risk "medium: existed before this task" \
  --scope "The booking price-list reader saves over the owner's setup text."
s add a1 "one Sort button" --kind CHANGE --after 4 --status added \
  --reason "from your feedback" --size small --risk none \
  --scope "One Sort on the input screen, not one per source."
s link a1 6

s wait 7 --reason "knowledge already live, no review"
"$orch" option 7 "Sync per source" --id o1 --recommended --size "1 day" \
  --risk low --scope "Each old source gets Sync; old rows go once approved."
"$orch" option 7 "Convert all at release" --id o2 --size small \
  --risk medium --scope "One AI run per agent at release; parts go live unreviewed."
"$orch" option 7 "Freeze until synced" --id o3 --size small \
  --risk "medium: silent staleness" --scope "Stop the old auto-refresh now."

ev Notification ', "message": "Claude needs your permission to use Bash", "title": "Permission needed", "notification_type": "permission_prompt"'

echo "session=$ORCH_SESSION project=$ORCH_PROJECT task=$task"
