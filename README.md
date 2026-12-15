# orch

> [!WARNING]
> **Early stage.** orch currently works only with
> [Claude Code](https://claude.com/claude-code): its hooks read Claude
> Code's events. It is built for my own workflow and changes often, to
> fit what I need; commands, the log format and the views may change
> without notice or a migration path. Other agents (Codex, OpenCode,
> …) can drive the CLI by hand, but have no hook adapter yet.

A live task graph for Claude Code work, in the terminal and in Neovim.
A task is a DAG of steps (PLAN, DOCS, CHANGE, EXTEND, NEW, TEST) drawn
one line per step with git/jj-style lanes: forks `├─┬─╮`, joins `├───╯`,
dead ends `✗` `!`, and a decision's options as dotted `┄ ┆` branches.
Everything below a decision still waiting on you is dotted and dimmed;
once you decide, the chosen path turns solid and the others are struck.
Going back keeps the history: a reopened decision's old choice and the
steps only it led to stay drawn, dimmed and marked `↺` with the reason,
and a step whose work was backed out is `↺` reverted.
Once a task is finished (marked done, or every step done, dropped or
reverted and every decision decided), its live leaves (the end of the
chosen path and every done step with nothing after it) join into one
last row, `◆ end · done 12-12 14:20 · 12 steps · 1d 3h`. A parked found
step still ends where it is: a known leftover, left in view. The task
list shows `◆` at the end of a finished task's strip, and `orch ctx`
says `finished <time>`.
The graph is read-only: you talk to the agent in the chat, and `y` on a
node copies a token (`@orch:<task>/<step>`) that brings the node's
context into the chat with it.

```
orch-demo ▸ Knowledge: one sort pipeline               5/10  ◉1  !1
───────────────────────────────────────────────────────────
 ✓       1 Read the code                PLAN   0s
 │
 ✓       2 Design doc                   DOCS   0s
 ├─┬─╮   fork · in parallel
 ✓ │ │   3a Imports feed the source     NEW    agent A
 │ ✗ │   auto-sync every 15 min         EXT    dropped
 │   ✓   3b Never auto-sync             CHG    agent B
 ├───╯   join
 ✓       4 One sort pipeline            EXT    0s
 ├─┬─╮   fork · in parallel
 ◉ │ │   5 One sources screen           CHG    running 1s · agent A
 │ ! │   Found: price list bug          CHG    parked · ends here
 │   +   Added: one Sort button         CHG    added
 ├───╯   join
 ○       6 Prove on :5100               TEST
 │
 ?       7 Your call: live data         PLAN    WAITING
 ├┄┬┄╮   3 possible paths
 ○ ┆ ┆   Sync per source ★              opt    recommended
 ┆ ○ ┆   Convert all at release         opt
 ┆ ┆ ○   Freeze until synced            opt
 ├┄┴┄╯   any path joins
 ○       8 Report to you                DOCS
```

## Views

Captured from the Neovim plugin, running on the demo session
(`scripts/replay-demo.sh`).

**The graph beside your code** (`:Orch`). The agent's plan as it works:
parallel steps, a dropped idea, a bug found on the way, and a decision
waiting on you with its options. The box under the graph explains the
step under the cursor.

![The orch graph in a Neovim split beside a Go file](docs/images/nvim-graph.svg)

**Every task of every project** (`:Orch all`). What is waiting on you
first, then one line per task with its steps as a strip.

![All projects and tasks in one list](docs/images/nvim-all.svg)

**Several graphs at once** (`:Orch stack`). Every open task, each with
its graph; `z` folds the done steps.

![Two task graphs stacked in one window](docs/images/nvim-stack.svg)

**A decision taken back.** The hosted option was chosen, then reopened
when it proved wrong; it stays in view, marked `↺` with the reason, and
the work continues on the static index.

![A reopened decision with its reversed option](docs/images/nvim-decision.svg)

There is no daemon. Everything is one append-only JSONL log per project:

    ${ORCH_HOME:-${XDG_STATE_HOME:-~/.local/state}/orch}/<project>/events.jsonl

- **Hooks** (POSIX sh) append Claude Code's hook events to it.
- **Agents** append plan events with the `orch` CLI (see AGENTS.md).
- **You** read it; you steer in the chat.
- Everything that shows the graph folds the log in Lua. Nothing is lost
  while Neovim is closed.

Every line is one `write(2)` on an `O_APPEND` descriptor, so concurrent
writers do not interleave (Linux, local filesystem; the hook keeps lines
at or below 64 KiB, the CLI's are small).

The project is the name of the git root of the working directory
(`$ORCH_PROJECT` overrides it). The first writer records the root's path
in `<project>/root`; another clone with the same name gets the name plus
6 hex of the sha256 of its path (`myapp-3f9a1c`), so two clones are
two projects and never share a log.

## Requirements

- Neovim 0.10+ (tested on 0.11.2). The CLI runs as `nvim -l`.
- sh, date, tr, sed, wc, cat for the hook; `jq` is optional (with it,
  hook lines keep only the fields orch uses; without it, a payload over
  64 KiB is reduced to its ids).
- No Neovim plugin dependencies.

## Install

1. **Add the plugin to lazy.nvim** (one line, first time only; `orch
   init --nvim` prints it with this repo's path):

   ```lua
   { dir = '~/projects/orch', name = 'orch.nvim', cmd = 'Orch', opts = {} },
   ```

2. **In your project, run `:Orch init`.**

It shows a plan (each file, the lines it adds) and asks `[y] apply  [n]
cancel`. Then:

| Part | Writes |
| --- | --- |
| claude-code | orch's hooks (`orch-event.sh`, `orch-mention.sh`) merged into `<git root>/.claude/settings.local.json` (`global`: `~/.claude/settings.json`). Existing keys and hooks stay, in their order; an identical command is never added twice; the old file is kept as `.bak`. Says so if `.gitignore` does not ignore the file. Removes the entries of the retired `orch-inbox.sh` an older init added. |
| tmux | a `# >>> orch >>>` … `# <<< orch <<<` block at the end of `~/.tmux.conf` (or `$XDG_CONFIG_HOME/tmux/tmux.conf`): status-interval 5, your current status-right with the orch counts (`--all`, every project) appended, prefix-g popup with `orch show`. Re-running replaces only the block. Sourced at once when run inside tmux. |
| path | `~/.local/bin/orch` linked to `bin/orch`, unless an orch is already there. |

- `:Orch init claude-code tmux path global` picks parts; no args means
  the first three, per project.
- `:Orch uninit [parts]` removes exactly orch's hook entries (by command
  path). With no parts it removes this project's hooks, and the tmux
  block only if no other known project (or the global settings) still
  has orch hooks; the plan says which. `tmux` and `path` named remove
  the block and the link regardless.
  When nothing else changed, the file is put back byte for byte.
- `:Orch doctor` checks each part and prints ✓/✗ with the fix.
- The same from a shell: `orch init|uninit|doctor [parts] [--yes]`.
- By hand instead: see the appendix at the end.

## Use

### Neovim

- `:Orch [task]`: the graph in a right split (current project, latest
  open task, or the task id / title given). Updates live: the log is
  watched with `vim.uv` fs_event, with a 2 s stat poll as a fallback.
- `:Orch all`: the portfolio, from any Neovim in any project. Every
  task of every project, one line each with its step strip (●◉?○),
  done/total and running/waiting counts; what is waiting on you
  (sessions and decision steps) on top; the footer shows the full path
  of the project under the cursor. Live: each project's log is watched,
  and the state dir too, so a new project shows up without a restart.
  `↵` opens that task's graph in the same split, `⌫` there comes back.
  (`:Orch tasks` is the same.)
  `m` marks a task (`*`); `S` stacks the marked ones.
- `:Orch stack` (`S` in all tasks or a graph): every open task of every
  project in one window, or only the marked ones, each as its header
  line and its graph, waiting first, then running, then by last
  activity. `j`/`k` walk the steps of every graph, and the step keys act
  on the task the step belongs to. `z` folds the done steps of the
  graph under the cursor, each graph on its own; `za` / `↵` on a header
  folds that whole graph, `zM` / `zR` all of them. Live from every
  project's log.
- Each orch window keeps a history, like a browser: `⌫` / `<C-o>` back
  (to all tasks when there is nothing behind), `⇥` / `<C-i>` forward.
  The winbar shows the trail: `all ▸ myapp ▸ Setup sort…`.

| Key | Does |
| --- | --- |
| `j` / `k` | next / previous step; the row, its edges' cells and the steps they connect are highlighted |
| `J` / `K` | follow an edge down to a child / up to a parent |
| `↵` | detail float: kind, status, scope, touches, size, risk, files, from, joins into, outcomes (newest first), plan changes. On a decision or one of its options: the decision card, the question (input, what happened, why, why a decision) and every path it can take, each with what it changes, size and risk; the recommended one starred, the chosen one marked |
| `y` / `Y` | copy `@orch:<task>/<step>` (`Y`: `@orch:<task>`) to the clipboard and the unnamed register, to paste in the chat |
| `o` | the step's files into the quickfix list, the first opened in the previous window |
| `z` | fold / unfold runs of done steps (stack: of the graph under the cursor) |
| `za` / `↵` on a header, `zM` / `zR` | stack: fold one graph, fold / unfold all |
| `⌫` / `<C-o>` | back; all tasks when there is nothing behind |
| `⇥` / `<C-i>` | forward |
| `t` | all projects (`:Orch all`) |
| `S` | stack: every open task, or the marked ones |
| `m` | all tasks: mark / unmark a task for the stack |
| `?` | legend and keys |
| `r` / `q` | redraw / close |

The graph is read-only. To talk about a step, press `y` on it and paste
the token in the chat (see Mentioning a node).

Highlight groups (`OrchDone`, `OrchRunning`, `OrchWaiting`, `OrchEnd`,
`OrchEdge`, `OrchSelEdge`, …) link to diagnostic and standard groups by
default.

### Terminal

```sh
orch show            # the graph, coloured when stdout is a terminal
orch tasks           # PROJECT  ID  TASK  STRIP, open tasks
orch status          # ◉2 !1 5/8  (--all: every project, as tmux shows)
orch ctx tj2ywnoor/fees   # one node's context (what a mention brings)
orch outcome 3 "Changed: split" --kind changed   # (agents) a plan change
orch step unlink 4 6 # (agents) take a wrong edge out
orch decide 7 --reopen --reason "why"   # (agents) back to waiting, ↺
orch step revert 8 --reason "why"       # (agents) its work backed out, ↺
orch json            # lines, node -> line, edge cells (for other clients)
orch help
```

### Mentioning a node in the chat

`y` on a step copies `@orch:<task>/<step>` (`Y`: `@orch:<task>`). Paste
it into your Claude Code prompt. `hooks/orch-mention.sh` runs on
UserPromptSubmit; when the prompt holds one or more of these tokens it
runs `orch ctx` for each and hands the result to the session as
`additionalContext`: the step's kind, status, scope, touches, size,
risk, agent, files, parents and children, whether it waits on an
undecided decision, a decision's options, outcomes, and the path from
the root. A task token brings the graph and its waiting and running
steps. A token that matches nothing says `@orch:… not found`. Prompts
without a token cost nothing (the script checks before starting orch).

The agent answers in the chat and changes the graph only when you both
agree a change to the plan.

## The log

One JSON object per line. Common fields: `v` (1), `t` (type), `at`
(unix seconds), `ts` (ISO UTC). Types:

| `t` | fields |
| --- | --- |
| `task.new` | task, title, session |
| `task.done`, `task.reopen` | task |
| `step.add` | task, id, title, kind, status, after[], scope, touches, size, risk, agent, files[], recommended, reason, session |
| `step.status` | task, id, status, reason, agent, files[], session |
| `edge.add` | task, from, to (from a decision with options: after each option) |
| `edge.remove` | task, from, to (same rule) |
| `decide` | task, id (decision), option, reason |
| `decision.reopen` | task, id (decision), reason: the chosen option becomes `reversed`, the decision waits again |
| `outcome` | outcome (id), task, step, kind (changed, decided; old logs also clarified, declined), text, by |
| `note`, `note.handled`, `note.seen`, `delivered` | retired; old lines still load (an old `type: answer` note folds as a clarified outcome) |
| `plan` | task, kind (split, decided, …), text, step, reason |
| `hook` | e: the Claude Code hook payload (slimmed when jq is present) |

Statuses: planned, running, done, waiting (on you), dropped, found,
added, option, reversed (an option chosen, then reopened), reverted (a
step whose work was backed out, `step.status` with a reason). Glyphs:
`✓ ◉ ○ ? ✗ ! +`, `↺` for reversed and reverted, and `◆` for the end of
a finished task (drawn, never stored).
Counts (done/total, in the header, the task lists, tmux and lualine): a
chosen option counts as done; dropped, not-chosen, reversed and reverted
steps, the steps only they lead to, undecided options and found steps
(leftovers) are left out, so a finished task reads N/N.
Unknown types and fields are ignored, so old logs keep
loading as the format grows. A later web view or portfolio board can
read the same files; `orch json` shows the shape a client gets.

## Development

```sh
nvim -l tests/run.lua                 # layout golden files
UPDATE=1 nvim -l tests/run.lua        # rewrite them after a deliberate change
ORCH_HOME=/tmp/orch-demo sh scripts/replay-demo.sh   # synthetic session
ORCH_HOME=/tmp/orch-demo ORCH_PROJECT=orch-demo nvim --headless -u NONE \
  -c 'set rtp^=.' -c 'runtime plugin/orch.lua' \
  -c 'luafile tests/nvim_check.lua'   # plugin check, dump in /tmp/orch-nvim-dump.txt
```

Layout: `lua/orch/layout.lua` (lanes, pure Lua), `render.lua` (lines,
highlight spans, edge cells), `model.lua` (fold), `log.lua` (paths,
append, read), `cli.lua`, `init.lua` (plugin).

## Appendix: manual install


What `:Orch init` writes, if you would rather do it by hand.

1. **The CLI on PATH**

   ```sh
   ln -s ~/projects/orch/bin/orch ~/.local/bin/orch
   orch help
   ```

2. **Claude Code hooks.** Add to `~/.claude/settings.json` (every
   project) or to one project's `.claude/settings.local.json`. Paths are
   absolute: replace `/path/to/orch` with where you cloned it (`orch init`
   writes them for you).

   ```json
   {
     "hooks": {
       "SessionStart": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "UserPromptSubmit": [
         { "hooks": [
           { "type": "command", "timeout": 5,
             "command": "/path/to/orch/hooks/orch-event.sh" },
           { "type": "command", "timeout": 10,
             "command": "/path/to/orch/hooks/orch-mention.sh" } ] }
       ],
       "PreToolUse": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "PostToolUse": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "SubagentStart": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "SubagentStop": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "TaskCreated": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "TaskCompleted": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "Notification": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ],
       "Stop": [
         { "hooks": [ { "type": "command", "timeout": 5,
           "command": "/path/to/orch/hooks/orch-event.sh" } ] }
       ]
     }
   }
   ```

   No `matcher` means every tool, agent type and notification type. If
   your settings already have entries for these events, add the hook
   objects to them rather than replacing them.

   What each hook does:

   | Event | orch reads it as |
   | --- | --- |
   | SessionStart | session started; exports `ORCH_SESSION`, `ORCH_PROJECT` through `CLAUDE_ENV_FILE` for the agent's Bash calls |
   | UserPromptSubmit, PreToolUse, PostToolUse | session working; Edit/Write/MultiEdit/NotebookEdit file paths go to the session's running step |
   | SubagentStart / SubagentStop | a sub-agent running now / finished |
   | Notification | session waiting on you (an `idle_prompt` counts as idle) |
   | Stop | session idle |
   | TaskCreated / TaskCompleted | steps in a "Claude tasks" task for the session |

   `orch-mention.sh` on UserPromptSubmit hands the session the context
   of any `@orch:` node the prompt mentions, as `additionalContext`.

   Set `ORCH_DISABLE=1` in the environment to switch the hooks off.

3. **The protocol reaches agents by itself.** On SessionStart the event
   hook prints AGENTS.md, which Claude Code adds to the session's
   context, so no CLAUDE.md line is needed. Set `ORCH_NO_PROTOCOL=1` to
   record events without asking agents to report steps.

4. **tmux status line** (counts: running steps, waiting steps and
   sessions, done/total of the current task):

   ```tmux
   set -g status-interval 5
   set -g status-right '#(~/projects/orch/bin/orch status --tmux --all --cwd "#{pane_current_path}") %H:%M'
   ```

   `--all` sums every project instead of the pane's. Optional graph popup:

   ```tmux
   bind g display-popup -E -w 90% -h 85% -d '#{pane_current_path}' "nvim -c 'Orch' -c only"
   ```

5. **Neovim (lazy.nvim)**

   ```lua
   {
     dir = '~/projects/orch',
     name = 'orch.nvim',
     cmd = 'Orch',
     opts = { width = 64 },
   }
   ```

   lualine:

   ```lua
   sections = {
     lualine_x = { function() return require('orch').lualine() end },
   }
   ```

## Terms

orch is for local use with your own Claude Code subscription. It reads
the hook events Claude Code hands to local hook commands and the files
it writes itself; it never calls an API, never holds or reads
credentials or tokens, and sends nothing off the machine.

## Licence

MIT, see [LICENSE](LICENSE).
