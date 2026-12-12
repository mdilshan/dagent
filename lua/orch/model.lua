-- Folds the event log into tasks, steps, edges, notes, plan changes and
-- session activity. Unknown event types and unknown fields are ignored.
local M = {}

M.KINDS = { PLAN = 1, DOCS = 1, CHANGE = 1, EXTEND = 1, NEW = 1, TEST = 1 }
M.STATUSES = {
  planned = 1,
  running = 1,
  done = 1,
  waiting = 1,
  dropped = 1,
  found = 1,
  added = 1,
  option = 1,
  reversed = 1,
  reverted = 1,
}
M.NOTE_TYPES = { comment = 1, concern = 1, suggest = 1, question = 1 }
M.OUTCOME_KINDS = { decided = 1, clarified = 1, changed = 1, declined = 1 }

local FIELDS = {
  'title',
  'kind',
  'scope',
  'touches',
  'size',
  'risk',
  'agent',
  'recommended',
}

function M.new(project)
  return {
    project = project,
    tasks = {},
    task_order = {},
    sessions = {},
    notes = {},
    note_order = {},
    outcomes = {},
    bad = 0,
    last_at = 0,
  }
end

local function add_unique(list, v)
  for _, x in ipairs(list) do
    if x == v then
      return false
    end
  end
  list[#list + 1] = v
  return true
end

local function task_get(st, id, at, ev)
  local t = st.tasks[id]
  if not t then
    t = {
      id = id,
      project = st.project,
      title = id,
      status = 'open',
      created = at,
      updated = at,
      nodes = {},
      order = {},
      log = {},
      notes = {},
      outcomes = {},
    }
    st.tasks[id] = t
    st.task_order[#st.task_order + 1] = id
  end
  if ev and ev.session and not t.session then
    t.session = ev.session
  end
  t.updated = math.max(t.updated or 0, at)
  return t
end

local function log_entry(t, at, kind, step, text, reason)
  t.log[#t.log + 1] = {
    at = at,
    kind = kind,
    step = step,
    text = text,
    reason = reason,
  }
end

local function node_get(t, id, at)
  local n = t.nodes[id]
  if not n then
    n = {
      id = id,
      title = id,
      kind = 'CHANGE',
      status = 'planned',
      origin = 'planned',
      parents = {},
      children = {},
      files = {},
      notes = {},
      outcomes = {},
      created = at,
      updated = at,
      seq = #t.order + 1,
    }
    t.nodes[id] = n
    t.order[#t.order + 1] = id
    return n, true
  end
  return n, false
end

local function link(t, from, to, at)
  if from == to then
    return
  end
  local p, pnew = node_get(t, from, at)
  local c, cnew = node_get(t, to, at)
  p.stub = p.stub or pnew or nil
  c.stub = c.stub or cnew or nil
  add_unique(p.children, to)
  add_unique(c.parents, from)
end

local function unlink(t, from, to)
  local p, c = t.nodes[from], t.nodes[to]
  if not p or not c then
    return false
  end
  local hit = false
  for i, x in ipairs(p.children) do
    if x == to then
      table.remove(p.children, i)
      hit = true
      break
    end
  end
  for i, x in ipairs(c.parents) do
    if x == from then
      table.remove(c.parents, i)
      break
    end
  end
  return hit
end

local function options_of(t, id)
  local out = {}
  for _, cid in ipairs(t.nodes[id] and t.nodes[id].children or {}) do
    local c = t.nodes[cid]
    if c and c.origin == 'option' then
      out[#out + 1] = cid
    end
  end
  return out
end

-- A decision's options are alternatives: a plain step after the decision
-- goes after every option, never beside them.
local function attach(t, from, to, at)
  local c = t.nodes[to]
  local opts = options_of(t, from)
  if #opts == 0 or (c and c.origin == 'option') then
    return link(t, from, to, at)
  end
  local d = t.nodes[from]
  d.joins = d.joins or {}
  add_unique(d.joins, to)
  for _, o in ipairs(opts) do
    link(t, o, to, at)
  end
end

-- The steps every option of decision d joins into: those placed after
-- the decision, and those every other option (two or more) leads to.
local function joins(t, d, oid, gid)
  if vim.tbl_contains(d.joins or {}, gid) then
    return true
  end
  local others = 0
  for _, cid in ipairs(d.children) do
    local c = t.nodes[cid]
    if cid ~= oid and c and c.origin == 'option' then
      others = others + 1
      if not vim.tbl_contains(c.children, gid) then
        return false
      end
    end
  end
  return others >= 1
end

local function add_files(n, files)
  if type(files) == 'string' then
    files = vim.split(files, ',', { trimempty = true })
  end
  for _, f in ipairs(files or {}) do
    f = vim.trim(f)
    if f ~= '' then
      add_unique(n.files, f)
    end
  end
end

local function set_status(st, t, n, status, at, ev)
  local prev = n.status
  n.status = status
  n.updated = at
  if status == 'running' and not n.started then
    n.started = at
  end
  if status == 'done' or status == 'dropped' then
    n.finished = at
  end
  if ev.session then
    n.session = ev.session
  end
  if ev.agent then
    n.agent = ev.agent
  end
  add_files(n, ev.files)
  if ev.reason then
    n.reason = ev.reason
  end
  if status == 'dropped' and prev ~= 'dropped' then
    log_entry(t, at, 'dropped', n.id, n.title, ev.reason)
  elseif status == 'found' and prev ~= 'found' then
    log_entry(t, at, 'found', n.id, n.title, ev.reason)
  elseif status == 'added' and prev ~= 'added' then
    log_entry(t, at, 'added', n.id, n.title, ev.reason)
  elseif status == 'reverted' and prev ~= 'reverted' then
    n.reverted = at
    log_entry(t, at, 'reverted', n.id, n.title, ev.reason)
  end
  if ev.session then
    local s = st.sessions[ev.session]
    if s and status == 'running' then
      s.step = { task = t.id, id = n.id }
    end
  end
end

local handlers = {}

handlers['task.new'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  t.title = ev.title or t.title
  t.purpose = ev.purpose or t.purpose
  t.created = math.min(t.created, at)
  if ev.session then
    t.session = ev.session
  end
end

handlers['task.purpose'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  t.purpose = ev.purpose
end

handlers['task.done'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  t.status = 'done'
  t.done_at = at
end

handlers['task.reopen'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  t.status = 'open'
  t.done_at = nil
end

handlers['step.add'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  local n, fresh = node_get(t, ev.id, at)
  if n.stub then
    fresh, n.stub = true, nil
  end
  for _, f in ipairs(FIELDS) do
    if ev[f] ~= nil then
      n[f] = ev[f]
    end
  end
  local after = ev.after
  if type(after) == 'string' then
    after = vim.split(after, ',', { trimempty = true })
  end
  local status = ev.status or n.status or 'planned'
  for _, p in ipairs(after or {}) do
    if status == 'option' then
      link(t, vim.trim(p), n.id, at)
    else
      attach(t, vim.trim(p), n.id, at)
    end
  end
  if fresh and (status == 'found' or status == 'added' or status == 'option')
  then
    n.origin = status
  end
  -- An option stands between its decision and whatever the decision led
  -- to: the decision's plain children become each option's children.
  if fresh and status == 'option' then
    for _, p in ipairs(n.parents) do
      local d = t.nodes[p]
      local keep = {}
      for _, cid in ipairs(d.children) do
        local c = t.nodes[cid]
        if c and c.origin ~= 'option' and cid ~= n.id then
          d.joins = d.joins or {}
          add_unique(d.joins, cid)
          link(t, n.id, cid, at)
          for i, pp in ipairs(c.parents) do
            if pp == p then
              table.remove(c.parents, i)
              break
            end
          end
        else
          keep[#keep + 1] = cid
          if c and c.origin == 'option' and cid ~= n.id then
            for _, gid in ipairs(c.children) do
              if joins(t, d, cid, gid) then
                link(t, n.id, gid, at)
              end
            end
          end
        end
      end
      d.children = keep
    end
  end
  if ev.status or fresh then
    set_status(st, t, n, status, at, ev)
  else
    add_files(n, ev.files)
  end
  -- An option added to a decision already decided is one not chosen; a
  -- reopen offers it again.
  if fresh and status == 'option' then
    for _, p in ipairs(n.parents) do
      local d = t.nodes[p]
      if d and d.answer and d.status == 'done' then
        n.status = 'dropped'
        n.finished = at
        n.reason = 'not chosen'
      end
    end
  end
end

handlers['step.status'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  set_status(st, t, node_get(t, ev.id, at), ev.status, at, ev)
end

handlers['edge.add'] = function(st, ev, at)
  attach(task_get(st, ev.task, at, ev), ev.from, ev.to, at)
end

handlers['edge.remove'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  local d = t.nodes[ev.from]
  if d and d.joins then
    for i, x in ipairs(d.joins) do
      if x == ev.to then
        table.remove(d.joins, i)
        break
      end
    end
  end
  if unlink(t, ev.from, ev.to) then
    return
  end
  for _, o in ipairs(options_of(t, ev.from)) do
    unlink(t, o, ev.to)
  end
end

handlers['decide'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  local d = node_get(t, ev.id, at)
  local chosen
  for _, cid in ipairs(d.children) do
    local c = t.nodes[cid]
    local back = c and (c.status == 'reversed'
      or (c.status == 'dropped' and c.reason == 'not chosen'))
    if back and cid == ev.option then
      c.reason = nil
      c.status = 'option'
    end
    if c and c.status == 'option' then
      if cid == ev.option then
        c.status = 'planned'
        c.chosen = true
        c.updated = at
        chosen = c
      else
        c.status = 'dropped'
        c.finished = at
        c.reason = 'not chosen'
        c.updated = at
      end
    end
  end
  d.status = 'done'
  d.finished = at
  d.answer = ev.option
  d.updated = at
  if d.reopened then
    d.reason = nil
  end
  d.history = d.history or {}
  d.history[#d.history + 1] = {
    at = at,
    kind = 'chosen',
    option = ev.option,
    title = chosen and chosen.title,
    reason = ev.reason,
  }
  if ev.note then
    handlers.note(st, {
      note = ev.note,
      task = t.id,
      step = d.id,
      type = 'decision',
      text = 'decided: '
        .. (chosen and chosen.title or tostring(ev.option))
        .. ' (option ' .. tostring(ev.option) .. ')'
        .. (ev.reason and ('; ' .. ev.reason) or ''),
      by = ev.by,
      session = ev.to,
    }, at)
  end
  log_entry(
    t,
    at,
    'decided',
    d.id,
    chosen and chosen.title or tostring(ev.option),
    ev.reason
  )
end

-- A decided decision goes back to waiting. The chosen option is reversed
-- (it stays drawn, and can be chosen again); the others are options again.
handlers['decision.reopen'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  local d = node_get(t, ev.id, at)
  local was
  for _, cid in ipairs(d.children) do
    local c = t.nodes[cid]
    if c and c.origin == 'option' then
      if c.chosen then
        c.chosen = nil
        c.status = 'reversed'
        c.reason = ev.reason
        c.reversed = at
        c.updated = at
        was = c
      elseif c.status == 'dropped' and c.reason == 'not chosen' then
        c.status = 'option'
        c.reason = nil
        c.finished = nil
        c.updated = at
      end
    end
  end
  d.status = 'waiting'
  d.answer = nil
  d.finished = nil
  d.reopened = at
  d.reason = ev.reason and ('reopened: ' .. ev.reason) or 'reopened'
  d.updated = at
  d.history = d.history or {}
  d.history[#d.history + 1] = {
    at = at,
    kind = 'reopened',
    option = was and was.id,
    title = was and was.title,
    reason = ev.reason,
  }
  log_entry(t, at, 'reopened', d.id, was and was.title or d.title, ev.reason)
end

local function handle(st, ids, at, o)
  if type(ids) == 'string' then
    ids = vim.split(ids, ',', { trimempty = true })
  end
  for _, id in ipairs(ids or {}) do
    local n = st.notes[vim.trim(id)]
    if n and not n.handled then
      n.handled = at
      n.outcome = o
      if o then
        o.notes[#o.notes + 1] = n
      end
    end
  end
end

handlers['outcome'] = function(st, ev, at)
  local t = task_get(st, ev.task, at)
  local o = {
    id = ev.outcome,
    task = t.id,
    step = ev.step,
    kind = ev.kind or 'clarified',
    text = ev.text or '',
    by = ev.by or 'agent',
    at = at,
    notes = {},
  }
  st.outcomes[o.id] = o
  t.outcomes[#t.outcomes + 1] = o
  local n = ev.step and t.nodes[ev.step]
  if n then
    n.outcomes[#n.outcomes + 1] = o
  end
  handle(st, ev['for'], at, o)
end

handlers['note.handled'] = function(st, ev, at)
  handle(st, ev.notes, at)
end

handlers['note'] = function(st, ev, at)
  -- An answer note (the retired orch reply) folds into a clarified outcome
  -- with the note's id, so its note.seen still applies.
  if ev.type == 'answer' then
    local q = ev.reply_to and st.notes[ev.reply_to]
    return handlers.outcome(st, {
      outcome = ev.note,
      task = ev.task,
      step = ev.step or (q and q.step),
      kind = 'clarified',
      text = ev.text,
      by = ev.by,
      ['for'] = ev.reply_to and { ev.reply_to },
    }, at)
  end
  local t = task_get(st, ev.task, at)
  local note = {
    id = ev.note,
    task = t.id,
    step = ev.step,
    type = ev.type or 'comment',
    text = ev.text or '',
    by = ev.by or 'human',
    at = at,
    session = ev.session,
    project = st.project,
    about = ev.about,
  }
  if not note.session then
    local n = ev.step and t.nodes[ev.step]
    note.session = (n and n.session) or t.session
  end
  st.notes[note.id] = note
  st.note_order[#st.note_order + 1] = note.id
  t.notes[#t.notes + 1] = note
  if ev.step and t.nodes[ev.step] then
    table.insert(t.nodes[ev.step].notes, note)
  end
  log_entry(t, at, 'note', ev.step, note.text, note.type)
end

handlers['delivered'] = function(st, ev, at)
  for _, id in ipairs(ev.notes or {}) do
    local n = st.notes[id]
    if n then
      n.delivered = at
      n.delivered_to = ev.session
    end
  end
end

-- Seen marks a note or an outcome: old logs hold seen answer notes, whose
-- ids are now their outcomes' ids.
handlers['note.seen'] = function(st, ev, at)
  for _, id in ipairs(ev.notes or {}) do
    local n = st.notes[id] or st.outcomes[id]
    if n then
      n.seen = at
    end
  end
end

handlers['plan'] = function(st, ev, at)
  local t = task_get(st, ev.task, at, ev)
  log_entry(t, at, ev.kind or 'note', ev.step, ev.text, ev.reason)
end

local EDIT_TOOLS = { Edit = 1, Write = 1, MultiEdit = 1, NotebookEdit = 1 }

local function session_get(st, sid, at)
  local s = st.sessions[sid]
  if not s then
    s = { id = sid, state = 'active', agents = {}, files = {}, started = at }
    st.sessions[sid] = s
  end
  s.last_at = at
  return s
end

handlers['hook'] = function(st, ev, at)
  local e = ev.e
  if type(e) ~= 'table' or type(e.session_id) ~= 'string' then
    return
  end
  local s = session_get(st, e.session_id, at)
  local name = e.hook_event_name
  s.last_event = name
  s.cwd = e.cwd or s.cwd
  if name == 'SessionStart' then
    s.state = 'idle'
    s.source = e.source
  elseif
    name == 'UserPromptSubmit'
    or name == 'PreToolUse'
    or name == 'PostToolUse'
  then
    s.state = 'working'
    s.waiting_msg = nil
    if name == 'PreToolUse' then
      s.tool = e.tool_name
    end
  elseif name == 'Notification' then
    if e.notification_type == 'idle_prompt' then
      s.state = 'idle'
    else
      s.state = 'waiting'
      s.waiting_msg = e.message
    end
  elseif name == 'Stop' then
    s.state = 'idle'
    s.tool = nil
  elseif name == 'SessionEnd' then
    s.state = 'ended'
  elseif name == 'SubagentStart' and e.agent_id then
    s.agents[e.agent_id] = {
      id = e.agent_id,
      type = e.agent_type,
      started = at,
      running = true,
    }
  elseif name == 'SubagentStop' and e.agent_id then
    local a = s.agents[e.agent_id]
      or { id = e.agent_id, type = e.agent_type, started = at }
    a.running = false
    a.finished = at
    s.agents[e.agent_id] = a
  elseif name == 'TaskCreated' or name == 'TaskCompleted' then
    if e.task_id then
      local tid = 'claude-' .. e.session_id:sub(1, 8)
      local t = task_get(st, tid, at)
      if t.title == tid then
        t.title = 'Claude tasks · ' .. e.session_id:sub(1, 8)
      end
      t.session = t.session or e.session_id
      local n = node_get(t, tostring(e.task_id), at)
      n.title = e.task_subject or n.title
      n.scope = e.task_description or n.scope
      n.agent = e.teammate_name or e.agent_type or n.agent
      n.session = e.session_id
      if name == 'TaskCompleted' then
        n.status = 'done'
        n.finished = at
      elseif n.status == 'planned' then
        n.started = n.started or at
      end
    end
  end
  if name == 'PostToolUse' and EDIT_TOOLS[e.tool_name] then
    local fp = type(e.tool_input) == 'table' and e.tool_input.file_path
    if type(fp) == 'string' then
      add_unique(s.files, fp)
      local ref = s.step
      local t = ref and st.tasks[ref.task]
      local n = t and t.nodes[ref.id]
      if n and n.status == 'running' then
        add_unique(n.files, fp)
      end
    end
  end
  if name == 'PostToolUse' or name == 'PreToolUse' then
    s.tool_at = at
  end
end

function M.apply(st, ev)
  local h = handlers[ev.t]
  if not h then
    return
  end
  local at = tonumber(ev.at) or 0
  st.last_at = math.max(st.last_at, at)
  local ok = pcall(h, st, ev, at)
  if not ok then
    st.bad = st.bad + 1
  end
end

function M.fold(project, events, st)
  st = st or M.new(project)
  for _, ev in ipairs(events) do
    M.apply(st, ev)
  end
  return st
end

-- Steps nothing will run: dropped, reversed, and those only they lead to.
local function dead(t)
  local out = {}
  for _, id in ipairs(t.order) do
    local s = t.nodes[id].status
    if s == 'dropped' or s == 'reversed' then
      out[id] = true
    end
  end
  local grew = next(out) ~= nil
  while grew do
    grew = false
    for _, id in ipairs(t.order) do
      local n = t.nodes[id]
      if not out[id] and #n.parents > 0 then
        local all = true
        for _, p in ipairs(n.parents) do
          if t.nodes[p] and not out[p] then
            all = false
            break
          end
        end
        if all then
          out[id] = true
          grew = true
        end
      end
    end
  end
  return out
end

local function settled(n)
  local s = n.status
  if s == 'done' or s == 'found' or s == 'reverted' then
    return true
  end
  return M.chosen(n)
end

-- Whether the task is finished: marked done, or every live step done and
-- every decision decided (parked found steps are known leftovers). Nil if
-- not; else when, the steps done, how long it took, and the live leaves
-- the end node joins.
function M.finished(t)
  local gone = dead(t)
  if t.status ~= 'done' then
    for _, id in ipairs(t.order) do
      if not gone[id] and not settled(t.nodes[id]) then
        return nil
      end
    end
  end
  local at, leaves = t.done_at or 0, {}
  for _, id in ipairs(t.order) do
    local n = t.nodes[id]
    if not t.done_at then
      at = math.max(at, n.updated or 0)
    end
    local kids = 0
    for _, c in ipairs(n.children) do
      if t.nodes[c] then
        kids = kids + 1
      end
    end
    if kids == 0 and not gone[id] and (n.status == 'done'
      or (n.origin == 'option' and n.chosen)) then
      leaves[id] = true
    end
  end
  if at == 0 then
    at = t.updated
  end
  return {
    at = at,
    steps = M.counts(t).done,
    took = math.max(0, at - (t.created or at)),
    leaves = leaves,
  }
end

-- A chosen option is done: choosing it was its work.
function M.chosen(n)
  return n.origin == 'option' and n.chosen == true and n.status == 'planned'
end

-- The status a strip or a count shows: a chosen option reads as done.
function M.shown_status(n)
  return M.chosen(n) and 'done' or n.status
end

-- Steps left out of the total: dropped, not chosen, reversed and what only
-- they lead to, reverted, undecided options, and found steps (leftovers;
-- a found step marked done counts).
function M.counts(t)
  local total, done, running, waiting = 0, 0, 0, 0
  local gone = dead(t)
  for _, id in ipairs(t.order) do
    local s = M.shown_status(t.nodes[id])
    if
      not gone[id]
      and s ~= 'option'
      and s ~= 'found'
      and s ~= 'reverted'
    then
      total = total + 1
      if s == 'done' then
        done = done + 1
      end
    end
    if s == 'running' then
      running = running + 1
    elseif s == 'waiting' then
      waiting = waiting + 1
    end
  end
  return { total = total, done = done, running = running, waiting = waiting }
end

-- An orch task still in progress: not marked done, not finished. A task
-- with no steps yet is open. The Claude task mirror (claude-<sid>) is not
-- an orch task an agent made, so it is never open here.
function M.is_open(t)
  if t.status ~= 'open' or t.id:match('^claude%-') then
    return false
  end
  return #t.order == 0 or M.finished(t) == nil
end

-- The latest open task by activity, or the latest task of any status.
function M.current(st, opts)
  opts = opts or {}
  local best, best_any
  for _, id in ipairs(st.task_order) do
    local t = st.tasks[id]
    if not opts.session or t.session == opts.session then
      if not best_any or t.updated >= best_any.updated then
        best_any = t
      end
      if t.status == 'open' and (not best or t.updated >= best.updated) then
        best = t
      end
    end
  end
  return best or best_any
end

function M.find_task(st, query)
  if not query then
    return nil
  end
  if st.tasks[query] then
    return st.tasks[query]
  end
  local q = query:lower()
  for i = #st.task_order, 1, -1 do
    local t = st.tasks[st.task_order[i]]
    if t.title:lower():find(q, 1, true) then
      return t
    end
  end
end

return M
