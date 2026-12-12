# Working with orch: the protocol for agents

A human supervises your work as a graph. Keep it true. Every call below
is one short Bash command; `orch` is on PATH (or use the repo's
`bin/orch`). Your session id and project are already exported
(`ORCH_SESSION`, `ORCH_PROJECT`) by the SessionStart hook.

## Before work

1. Create the task, with its purpose (required): the goal in 1-2
   sentences, written as scope in and scope out.

   ```sh
   orch task new "Knowledge: one sort pipeline" \
     --purpose "One sort for typed text, answers and imports. Out: auto-sync."
   ```

   It prints the id. `orch task purpose <id> "<text>"` changes it.

   Later calls go to the latest open task of your session, so you need
   not repeat the id. With several tasks open, pass `--task <id>`.

   Work continuing an open task (listed at start; `orch tasks --open`) uses
   its `--task <id>`. Side requests (start a server, a lookup) get no task.

2. Add every step you plan, in order, with what it is and what it risks:

   ```sh
   orch step add 1 "Read the code" --kind PLAN --size small --risk none \
     --scope "Map how imports reach the sort today." \
     --touches "knowledge sort, plugin imports"
   orch step add 2 "Design doc" --kind DOCS --after 1 --size small \
     --risk none --scope "One pipeline, no auto-sync." --touches docs/98
   orch step add 3a "Imports feed the source" --kind NEW --after 2 ...
   orch step add 3b "Never auto-sync" --kind CHANGE --after 2 ...
   orch step add 4 "One sort pipeline" --kind EXTEND --after 3a,3b ...
   ```

   - `--kind`: PLAN, DOCS, CHANGE (edits existing code), EXTEND (adds to
     an existing part), NEW (a new part), TEST.
   - `--scope`: one or two sentences, what the step does.
   - `--touches`: the areas (or files) it changes.
   - `--size`: small, medium, large (or a time: "1 day").
   - `--risk`: `level: reason`, e.g. `"medium: relies on the AI citing
     sources"`.
   - `--after`: the steps it waits for. Several parents = a join; several
     steps after one parent = a fork (parallel work).

## While working

- `orch step start <id> [--agent "agent A"]` when you begin a step;
  `orch step done <id> [--files a.go,b.go]` when it is finished. Files
  you edit while a step is running are recorded by the hooks; `--files`
  adds any the hooks could not see.
- Only one step should be running per session at a time, unless you
  really run sub-agents in parallel (then pass `--agent`).

## When the plan changes, say so, with a reason

- Dropped a planned step: `orch step drop <id> --reason "why"`.
- Found a problem on the way: `orch step add f1 "price list bug"
  --after <where found> --status found --reason "existed before"`.
  Leave it parked (no children) unless you will fix it in this task.
- Added a step mid-task: `orch step add a1 "one Sort button" --after 4
  --status added --reason "from your feedback"`, then
  `orch step link a1 6` to join it into the step it feeds.
- Split a step: add the parts, drop the original if it was in the
  graph, and record it: `orch log split "3 into 3a + 3b" --step 3a`.

## Decisions are the human's

Every time you put options to the human in the chat, they go on a graph
first, even when no task is open: open one (with its purpose) and add
the decision as a waiting step. A choice asked only in the chat is lost
on the next compaction.

When the next step depends on a choice you should not make, put it to
the human as options and wait:

```sh
orch step wait 7 --reason "knowledge already live, no review"
orch option 7 "Sync per source" --id o1 --recommended --size "1 day" \
  --risk low --scope "Each old source gets Sync."
orch option 7 "Convert all at release" --id o2 --risk medium ...
orch option 7 "Freeze until synced" --id o3 --risk "medium: staleness"
```

Steps planned after the decision, before or after its options, become
the steps every option joins into: a plain step added `--after 7` (or
linked with `orch step link 7 x`) goes after all of 7's options, never
beside them. A wrong edge comes out with `orch step unlink <from> <to>`.
Until the human decides, everything below the decision is drawn dotted.
Do not continue that branch until they answer, in the chat; then record
it with `orch decide 7 o1`.

## Going back

When an accepted path proves wrong while you implement it, do not
silently drop steps and add new ones. Go back on the record:

```sh
orch decide 7 --reopen --reason "two replicas: memory cache goes stale"
orch step revert 8 --reason "removed cache.go"   # each backed-out step
```

The reopened decision is a decision point again: its old choice shows
as reversed (↺) and everything below it is dotted. Stop that branch, put
it to the human in the chat, and wait. Record their answer as usual with
`orch decide 7 o2` (an earlier choice can be chosen again; new options
can be added with `orch option`). Steps you did not revert stay as they
are.

## Talking about the graph

The graph is read-only for the human; the chat is the conversation. When
they mention a node, their prompt holds a token like `@orch:tj2ywnoor/fees`
and the node's context arrives with it (`orch ctx tj2ywnoor/fees` prints
the same). Answer in the chat.

Change the graph only when you both agree a change to the plan: a step
added, dropped, rescoped or re-linked, a new path, or a decision. Then
change the steps and record the change as one short fact on the step:

```sh
orch outcome 3 "Changed: split into 3a + 3b, run in parallel" \
  --kind changed                       # changed|decided
```

A clarification is not an outcome: it stays in the chat.

## Do not

- invent progress: mark `done` only what is done;
- delete or rewrite the log file; it is append-only and shared.
