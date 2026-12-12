-- The orch CLI. Every command either appends events to the project's log
-- or reads and folds it. Run as: nvim -l bin/orch.lua <args>
local log = require('orch.log')
local model = require('orch.model')
local render = require('orch.render')

local M = {}

local BOOL = {
  recommended = true,
  color = true,
  ['no-color'] = true,
  all = true,
  hook = true,
  tmux = true,
  json = true,
  help = true,
  yes = true,
  global = true,
  nvim = true,
  reopen = true,
  open = true,
}

local function parse(argv)
  local pos, opt = {}, {}
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local k, v = a:match('^%-%-([%w%-]+)=(.*)$')
    if k then
      opt[k] = v
    elseif a:match('^%-%-[%w%-]+$') then
      k = a:sub(3)
      if BOOL[k] then
        opt[k] = true
      else
        i = i + 1
        opt[k] = argv[i]
        if opt[k] == nil then
          error('--' .. k .. ' needs a value', 0)
        end
      end
    else
      pos[#pos + 1] = a
    end
    i = i + 1
  end
  return pos, opt
end

local function out(s)
  io.stdout:write(s, '\n')
end

local PURPOSE_USAGE = 'usage: orch task new "<title>" --purpose "<1-2'
  .. ' sentences: the goal, what is in scope, what is out>"'

local function fail(msg)
  error(msg, 0)
end

local function project_of(opt)
  return opt.project or log.project_for(opt.cwd)
end

local function session_of(opt)
  local s = opt.session or os.getenv('ORCH_SESSION')
  if s == '' then
    return nil
  end
  return s
end

local function load(project)
  local evs = log.read_project(project)
  return model.fold(project, evs)
end

-- strict: with no task named and more than one open task in this session,
-- fail rather than pick the latest; a step would land in the wrong graph.
local function task_of(st, opt, query, strict)
  local q = query or opt.task or os.getenv('ORCH_TASK')
  if q and q ~= '' then
    local t = model.find_task(st, q)
    if not t then
      fail('no task "' .. q .. '" in project ' .. st.project)
    end
    return t
  end
  local sid = session_of(opt)
  if strict and sid then
    local mine = {}
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      if t.session == sid and model.is_open(t) then
        mine[#mine + 1] = t
      end
    end
    if #mine > 1 then
      local L = {}
      for _, t in ipairs(mine) do
        L[#L + 1] = '  ' .. t.id .. ' "' .. t.title .. '"'
      end
      fail('this session has ' .. #mine .. ' open tasks; pass --task <id>:\n'
        .. table.concat(L, '\n'))
    end
    if #mine == 1 then
      return mine[1]
    end
  end
  local t = model.current(st, { session = sid })
    or model.current(st)
  if not t then
    fail('no task in project ' .. st.project .. '; '
      .. PURPOSE_USAGE)
  end
  return t
end

local function step_of(t, id)
  local n = t.nodes[id]
  if not n then
    fail('no step "' .. id .. '" in task ' .. t.id)
  end
  return n
end

local function append(project, ev, opt)
  ev.session = ev.session or session_of(opt)
  ev.by = ev.by or opt.by
  return log.append(project, ev)
end

local function check_kind(k)
  if not k then
    return nil
  end
  k = k:upper()
  local alias = { CHG = 'CHANGE', EXT = 'EXTEND' }
  k = alias[k] or k
  if not model.KINDS[k] then
    fail('kind must be one of PLAN DOCS CHANGE EXTEND NEW TEST')
  end
  return k
end

local function split_list(s)
  if not s then
    return nil
  end
  local t = {}
  for p in s:gmatch('[^,%s]+') do
    t[#t + 1] = p
  end
  return t
end

local function step_fields(opt)
  return {
    kind = check_kind(opt.kind),
    scope = opt.scope,
    touches = opt.touches,
    size = opt.size,
    risk = opt.risk,
    agent = opt.agent,
    files = split_list(opt.files),
    recommended = opt.recommended or nil,
  }
end

local cmd = {}

function cmd.task(pos, opt)
  local sub = pos[2]
  local project = project_of(opt)
  if sub == 'new' then
    local title = pos[3]
    if not title or not opt.purpose or not opt.purpose:find('%S') then
      fail(PURPOSE_USAGE)
    end
    local id = opt.id or log.new_id('t')
    append(project, { t = 'task.new', task = id, title = title,
      purpose = opt.purpose }, opt)
    out(id)
  elseif sub == 'purpose' then
    local text = pos[4]
    if not pos[3] or not text or not text:find('%S') then
      fail('usage: orch task purpose <id> "<goal; in scope; out of scope>"')
    end
    local t = task_of(load(project), opt, pos[3])
    append(project, { t = 'task.purpose', task = t.id, purpose = text }, opt)
  elseif sub == 'done' or sub == 'reopen' then
    local st = load(project)
    local t = task_of(st, opt, pos[3])
    append(project, { t = 'task.' .. sub, task = t.id }, opt)
  elseif sub == 'list' or sub == nil then
    return cmd.tasks(pos, opt)
  else
    fail('usage: orch task new|purpose|list|done|reopen')
  end
end

local STRIP = {
  done = '●',
  running = '◉',
  planned = '○',
  waiting = '?',
  found = '!',
  added = '+',
  reverted = '↺',
}
local STRIP_ANSI = {
  done = '32',
  running = '34',
  planned = '90',
  waiting = '33',
  found = '33',
  added = '34',
  reverted = '90',
  ['end'] = '32',
}

local function color_on(opt)
  if opt['no-color'] then
    return false
  end
  if opt.color then
    return true
  end
  local uv = vim.uv or vim.loop
  return uv.guess_handle(1) == 'tty'
end

local OPEN_MAX = 10

local function steps_in(t, status)
  local L = {}
  for _, id in ipairs(t.order) do
    if t.nodes[id].status == status then
      L[#L + 1] = id .. ' "' .. t.nodes[id].title .. '"'
    end
  end
  return table.concat(L, ', ')
end

-- Every open task, in any project, bound to the session or in the
-- project; most recent first. Printed at SessionStart after the protocol.
function M.open_block(project, sid)
  local found = {}
  for _, p in ipairs(log.projects()) do
    local st = load(p)
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      local mine = sid ~= nil and t.session == sid
      if model.is_open(t) and (mine or p == project) then
        found[#found + 1] = { p = p, t = t, mine = mine }
      end
    end
  end
  table.sort(found, function(a, b)
    return a.t.updated > b.t.updated
  end)
  local L = { 'Open orch tasks:' }
  local now = os.time()
  for i, f in ipairs(found) do
    if i > OPEN_MAX then
      L[#L + 1] = '  … ' .. (#found - OPEN_MAX) .. ' more'
      break
    end
    local t, c = f.t, model.counts(f.t)
    local parts = {
      string.format('  %s %s "%s" %d/%d', t.id, f.p, t.title, c.done,
        c.total),
    }
    local run, wait = steps_in(t, 'running'), steps_in(t, 'waiting')
    local act = {}
    if run ~= '' then
      act[#act + 1] = 'running: ' .. run
    end
    if wait ~= '' then
      act[#act + 1] = 'waiting on you: ' .. wait
    end
    if #act > 0 then
      parts[#parts + 1] = table.concat(act, ' | ')
    end
    parts[#parts + 1] = 'last activity ' .. render.ago(now - t.updated)
      .. ' ago' .. (f.mine and ' (this session)' or '')
    L[#L + 1] = table.concat(parts, ' · ')
    if t.purpose and t.purpose ~= '' then
      L[#L + 1] = '      ' .. render.clip(t.purpose, 160)
    end
  end
  if #found == 0 then
    L[#L + 1] = '  none'
  end
  L[#L + 1] = 'Judge each new request against these purposes: it fits one'
    .. ' → --task <id>; none → orch task new … --purpose; a side request'
    .. ' (server, lookup) → no task.'
  return L
end

function cmd.tasks(_, opt)
  if opt.open then
    local p = opt.project or log.project_for(opt.cwd)
    out(table.concat(M.open_block(p, session_of(opt)), '\n'))
    return
  end
  local projects = opt.project and { opt.project } or log.projects()
  local color = color_on(opt)
  out(string.format('%-16s %-10s %-30s %s', 'PROJECT', 'ID', 'TASK', 'STRIP'))
  for _, p in ipairs(projects) do
    local st = load(p)
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      if opt.all or t.status == 'open' then
        local strip = {}
        for _, nid in ipairs(t.order) do
          local s = model.shown_status(t.nodes[nid])
          local g = STRIP[s]
          if g then
            if color then
              g = '\27[' .. STRIP_ANSI[s] .. 'm' .. g .. '\27[0m'
            end
            strip[#strip + 1] = g
          end
        end
        if model.finished(t) then
          strip[#strip + 1] = color
            and ('\27[' .. STRIP_ANSI['end'] .. 'm◆\27[0m') or '◆'
        end
        local title = t.title
        if vim.api.nvim_strwidth(title) > 30 then
          title = vim.fn.strcharpart(title, 0, 29) .. '…'
        end
        title = title .. string.rep(' ', 30 - vim.api.nvim_strwidth(title))
        out(string.format(
          '%-16s %-10s %s %s%s',
          p,
          t.id,
          title,
          table.concat(strip),
          t.status == 'done' and ' done' or ''
        ))
      end
    end
  end
end

local VERB = {
  start = 'running',
  done = 'done',
  wait = 'waiting',
  drop = 'dropped',
  found = 'found',
  added = 'added',
  plan = 'planned',
  revert = 'reverted',
}

function cmd.step(pos, opt)
  local sub = pos[2]
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, nil, true)
  if sub == 'add' then
    local id = pos[3]
    local title = pos[4]
    if not id or not title then
      fail('usage: orch step add <id> "<title>" --kind K --after a,b ...')
    end
    local status = opt.status or 'planned'
    if not model.STATUSES[status] then
      fail('unknown status ' .. status)
    end
    local after = split_list(opt.after)
    for _, p in ipairs(after or {}) do
      step_of(t, p)
    end
    local ev = step_fields(opt)
    ev.t = 'step.add'
    ev.task = t.id
    ev.id = id
    ev.title = title
    ev.status = status
    ev.after = after
    ev.reason = opt.reason
    ev.kind = ev.kind or (t.nodes[id] and nil) or 'CHANGE'
    append(project, ev, opt)
    out(t.id .. '/' .. id)
  elseif sub == 'revert' then
    local id = pos[3]
    if not id or not opt.reason then
      fail('usage: orch step revert <id> --reason "why"')
    end
    local n = step_of(t, id)
    if n.status ~= 'done' and n.status ~= 'running' then
      fail(id .. ' is ' .. n.status .. '; only a done or running step'
        .. ' is reverted')
    end
    append(project, {
      t = 'step.status',
      task = t.id,
      id = id,
      status = 'reverted',
      reason = opt.reason,
    }, opt)
  elseif VERB[sub] then
    local id = pos[3] or fail('usage: orch step ' .. sub .. ' <id>')
    step_of(t, id)
    append(project, {
      t = 'step.status',
      task = t.id,
      id = id,
      status = VERB[sub],
      reason = opt.reason,
      agent = opt.agent,
      files = split_list(opt.files),
    }, opt)
  elseif sub == 'link' then
    local from, to = pos[3], pos[4]
    if not from or not to then
      fail('usage: orch step link <from> <to>')
    end
    step_of(t, from)
    step_of(t, to)
    append(project, { t = 'edge.add', task = t.id, from = from, to = to }, opt)
  elseif sub == 'unlink' then
    local from, to = pos[3], pos[4]
    if not from or not to then
      fail('usage: orch step unlink <from> <to>')
    end
    local f = step_of(t, from)
    step_of(t, to)
    local linked = vim.tbl_contains(f.children, to)
    for _, c in ipairs(f.children) do
      local cn = t.nodes[c]
      if cn and cn.origin == 'option'
        and vim.tbl_contains(cn.children, to) then
        linked = true
      end
    end
    if not linked then
      fail('no edge ' .. from .. ' -> ' .. to)
    end
    append(project, { t = 'edge.remove', task = t.id, from = from, to = to },
      opt)
  else
    fail('usage: orch step add|start|done|wait|drop|found|added|plan|revert'
      .. '|link|unlink')
  end
end

function cmd.option(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, nil, true)
  local did = pos[2]
  local title = pos[3]
  if not did or not title then
    fail('usage: orch option <decision-id> "<title>" [--id ID] [--recommended]')
  end
  local d = step_of(t, did)
  local id = opt.id
  if not id then
    local n = 1
    for _, c in ipairs(d.children) do
      if t.nodes[c] and t.nodes[c].origin == 'option' then
        n = n + 1
      end
    end
    id = did .. '.' .. n
  end
  local ev = step_fields(opt)
  ev.t = 'step.add'
  ev.task = t.id
  ev.id = id
  ev.title = title
  ev.status = 'option'
  ev.after = { did }
  ev.kind = ev.kind or 'PLAN'
  append(project, ev, opt)
  out(t.id .. '/' .. id)
end

function cmd.decide(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, nil, true)
  local did, oid = pos[2], pos[3]
  if opt.reopen then
    if not did or oid or not opt.reason then
      fail('usage: orch decide <decision-id> --reopen --reason "why"')
    end
    local d = step_of(t, did)
    local chosen = d.answer and t.nodes[d.answer]
    if not chosen or not chosen.chosen then
      fail(did .. ' is not decided; nothing to reopen')
    end
    append(project, {
      t = 'decision.reopen',
      task = t.id,
      id = did,
      reason = opt.reason,
    }, opt)
    return
  end
  if not did or not oid then
    fail('usage: orch decide <decision-id> <option-id>')
  end
  local o = step_of(t, oid)
  if o.origin ~= 'option' or not vim.tbl_contains(o.parents, did) then
    fail(oid .. ' is not an option of ' .. did)
  end
  append(project, {
    t = 'decide',
    task = t.id,
    id = did,
    option = oid,
    reason = opt.reason,
  }, opt)
end

local OUTCOME_USAGE = 'usage: orch outcome <step> "<one line>"'
  .. ' [--kind changed|decided]'

function cmd.outcome(pos, opt)
  local step, text = pos[2], pos[3]
  if not step or not text then
    fail(OUTCOME_USAGE)
  end
  local kind = opt.kind or 'changed'
  if kind ~= 'changed' and kind ~= 'decided' then
    fail('kind must be changed or decided')
  end
  local project = project_of(opt)
  local t = task_of(load(project), opt, nil, true)
  step_of(t, step)
  local oid = log.new_id('o')
  append(project, {
    t = 'outcome',
    outcome = oid,
    task = t.id,
    step = step,
    kind = kind,
    text = text,
    by = opt.by or 'agent',
  }, opt)
  out(oid)
end

function cmd.log(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt)
  local kind, text = pos[2], pos[3]
  if not kind or not text then
    fail('usage: orch log split|decided|added|dropped|found "<text>"')
  end
  append(project, {
    t = 'plan',
    task = t.id,
    kind = kind,
    text = text,
    step = opt.step,
    reason = opt.reason,
  }, opt)
end

-- Retired: the graph no longer carries notes. Kept so an old hook entry
-- that still calls it exits quietly.
function cmd.inbox(_, opt)
  if opt.hook then
    io.stdin:read('*a')
  end
end

local function wrap_tmux(s, colour)
  return '#[fg=' .. colour .. ']' .. s .. '#[default]'
end

function cmd.status(_, opt)
  local projects
  if opt.all then
    projects = log.projects()
  else
    projects = { project_of(opt) }
  end
  local running, waiting = 0, 0
  local cur
  for _, p in ipairs(projects) do
    local st = load(p)
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      if t.status == 'open' then
        local c = model.counts(t)
        running = running + c.running
        waiting = waiting + c.waiting
      end
    end
    for _, s in pairs(st.sessions) do
      if s.state == 'waiting' then
        waiting = waiting + 1
      end
    end
    local t = model.current(st)
    if t and (not cur or t.updated > cur.updated) then
      cur = t
    end
  end
  local parts = {}
  local frac = ''
  if cur then
    local c = model.counts(cur)
    frac = c.done .. '/' .. c.total
  end
  if opt.tmux then
    parts[#parts + 1] = wrap_tmux('◉' .. running, running > 0 and 'blue' or 'colour244')
    parts[#parts + 1] = wrap_tmux('!' .. waiting, waiting > 0 and 'yellow' or 'colour244')
    if frac ~= '' then
      parts[#parts + 1] = wrap_tmux(frac, 'colour250')
    end
  else
    parts = { '◉' .. running, '!' .. waiting }
    if frac ~= '' then
      parts[#parts + 1] = frac
    end
  end
  out(table.concat(parts, ' '))
end

local going_back

function cmd.show(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, pos[2])
  local r = render.render(t, { title_width = tonumber(opt.width) })
  for _, l in ipairs(render.ansi(r, color_on(opt))) do
    out(l)
  end
  local back = going_back(t)
  if #back > 0 then
    out('')
    for _, l in ipairs(back) do
      out('  ' .. l)
    end
  end
  local sess = {}
  for _, s in pairs(st.sessions) do
    if s.state ~= 'ended' then
      for _, a in pairs(s.agents) do
        if a.running then
          sess[#sess + 1] = string.format(
            '  ◉ %s (%s) since %s',
            a.type or 'agent',
            a.id:sub(1, 8),
            render.ago(os.time() - (a.started or os.time()))
          )
        end
      end
      if s.state == 'waiting' then
        sess[#sess + 1] = '  ! session ' .. s.id:sub(1, 8) .. ' waiting: '
          .. (s.waiting_msg or '')
      end
    end
  end
  if #sess > 0 then
    out('')
    for _, l in ipairs(sess) do
      out(l)
    end
  end
end

function cmd.json(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, pos[2])
  local r = render.render(t)
  out(vim.json.encode({
    task = { id = t.id, title = t.title, project = project },
    lines = r.lines,
    node_line = r.node_line,
    edges = r.edges,
  }))
end

-- Mentions: @orch:<task>[/<step>] tokens the plugin copies (y / Y). ----

local function find_task_any(id, opt)
  local first = project_of(opt)
  local projects = { first }
  for _, p in ipairs(log.projects()) do
    if p ~= first then
      projects[#projects + 1] = p
    end
  end
  for _, p in ipairs(projects) do
    local st = load(p)
    if st.tasks[id] then
      return p, st, st.tasks[id]
    end
  end
end

local function brief(t, id)
  local n = t.nodes[id]
  if not n then
    return id
  end
  local s = n.status
  if n.origin == 'option' then
    s = n.chosen and 'chosen'
      or (n.status == 'dropped' and 'not chosen')
      or (n.status == 'reversed' and 'reversed')
      or 'option'
  end
  return string.format('%s "%s" (%s)', id, n.title, s)
end

local function briefs(t, ids)
  local parts = {}
  for _, id in ipairs(ids) do
    parts[#parts + 1] = brief(t, id)
  end
  return #parts > 0 and table.concat(parts, '; ') or 'none'
end

local function root_path(t, id)
  local chain, seen = {}, {}
  local cur = id
  while cur and t.nodes[cur] and not seen[cur] do
    seen[cur] = true
    table.insert(chain, 1, cur .. ' ' .. t.nodes[cur].title)
    cur = t.nodes[cur].parents[1]
  end
  return table.concat(chain, ' > ')
end

local function ctx_step(project, t, n)
  local layout = require('orch.layout')
  local L = {}
  local function add(k, v)
    if v and v ~= '' then
      L[#L + 1] = '  ' .. k .. ': ' .. v
    end
  end
  L[1] = string.format('@orch:%s/%s: step %s "%s" in task %s "%s"'
    .. ' (project %s)', t.id, n.id, n.id, n.title, t.id, t.title, project)
  add('kind', n.origin == 'option' and 'option of ' .. (n.parents[1] or '?')
    or n.kind)
  add('status', n.status .. (n.reason and (' (' .. n.reason .. ')') or ''))
  add('scope', n.scope)
  add('touches', n.touches)
  add('size', n.size)
  add('risk', n.risk)
  add('agent', n.agent)
  add('files', table.concat(n.files, ', '))
  add('parents', briefs(t, n.parents))
  add('children', briefs(t, n.children))
  local d = layout.pending(t)[n.id]
  if d then
    add('waits on', 'undecided decision ' .. brief(t, d))
  end
  local opts = {}
  for _, c in ipairs(n.children) do
    local cn = t.nodes[c]
    if cn and cn.origin == 'option' then
      opts[#opts + 1] = brief(t, c) .. (cn.recommended and ' recommended' or '')
        .. (cn.scope and (': ' .. cn.scope) or '')
    end
  end
  if #opts > 0 then
    add('decision', layout.undecided(t, n.id) and 'waiting on the human'
      or ('decided: ' .. tostring(n.answer)))
    for i, o in ipairs(opts) do
      add('option ' .. i, o)
    end
  end
  local hist = render.history(n)
  if #hist > 0 then
    L[#L + 1] = '  history:'
    for _, h in ipairs(hist) do
      L[#L + 1] = '    ' .. h
    end
  end
  local gone = layout.reversed(t)[n.id]
  if gone and gone ~= n.id then
    add('reversed', 'only reached through reversed option ' .. brief(t, gone))
  end
  for i = #n.outcomes, 1, -1 do
    local o = n.outcomes[i]
    add('outcome', os.date('%m-%d %H:%M', o.at) .. ' ' .. o.kind .. ': '
      .. o.text)
  end
  add('path', root_path(t, n.id))
  return L
end

-- The task's reopened decisions and reverted steps, oldest first.
function going_back(t)
  local L = {}
  for _, e in ipairs(t.log) do
    if e.kind == 'reopened' then
      L[#L + 1] = string.format('↺ %s %s reopened, "%s" reversed%s',
        os.date('%m-%d %H:%M', e.at), e.step, e.text or '',
        e.reason and (': ' .. e.reason) or '')
    elseif e.kind == 'reverted' then
      L[#L + 1] = string.format('↺ %s %s "%s" reverted%s',
        os.date('%m-%d %H:%M', e.at), e.step, e.text or '',
        e.reason and (': ' .. e.reason) or '')
    end
  end
  return L
end

local function ctx_task(project, t)
  local c = model.counts(t)
  local fin = model.finished(t)
  local L = {
    string.format('@orch:%s: task %s "%s" (project %s, %s, %d/%d done%s)',
      t.id, t.id, t.title, project, t.status, c.done, c.total,
      fin and (', finished ' .. render.date(fin.at)) or ''),
  }
  if t.purpose and t.purpose ~= '' then
    L[#L + 1] = '  purpose: ' .. t.purpose
  end
  local r = render.render(t, { header = false })
  for _, l in ipairs(render.ansi(r, false)) do
    L[#L + 1] = '  ' .. l
  end
  for _, id in ipairs(t.order) do
    local n = t.nodes[id]
    if n.status == 'waiting' or n.status == 'running' then
      L[#L + 1] = '  ' .. n.status .. ': ' .. brief(t, id)
        .. (n.agent and (' · ' .. n.agent) or '')
        .. (n.reason and (' · ' .. n.reason) or '')
    end
  end
  for _, l in ipairs(going_back(t)) do
    L[#L + 1] = '  ' .. l
  end
  return L
end

-- The context lines of one reference "<task>[/<step>]", and whether it
-- was found.
function M.ctx(ref, opt)
  ref = ref:gsub('^@orch:', '')
  local tid, sid = ref:match('^([^/]+)/(.+)$')
  tid = tid or ref
  local project, _, t = find_task_any(tid, opt or {})
  if not t then
    return { '@orch:' .. ref .. ' not found' }, false
  end
  if not sid then
    return ctx_task(project, t), true
  end
  local n = t.nodes[sid]
  if not n then
    return { '@orch:' .. ref .. ' not found' }, false
  end
  return ctx_step(project, t, n), true
end

function cmd.ctx(pos, opt)
  local ref = pos[2] or fail('usage: orch ctx <task>[/<step>]')
  local lines, found = M.ctx(ref, opt)
  out(table.concat(lines, '\n'))
  return found and 0 or 1
end

-- The @orch: tokens in a text, in order, once each. Only the exact shape
-- the plugin copies; a trailing full stop or dash is punctuation.
function M.mentions(text)
  local refs, seen = {}, {}
  local init = 1
  while true do
    local s, e, ref = text:find('@orch:([%w_%.%-]+/?[%w_%.%-]*)', init)
    if not s then
      break
    end
    init = e + 1
    local before = s > 1 and text:sub(s - 1, s - 1) or ''
    ref = ref:gsub('[%.%-/]+$', '')
    if not before:match('[%w_]') and ref ~= '' and not seen[ref] then
      seen[ref] = true
      refs[#refs + 1] = ref
    end
  end
  return refs
end

local MENTION_NOTE = 'The human is referring to these orch graph nodes;'
  .. ' answer in the chat. Change the graph only when you both agree a'
  .. ' change to the plan.'

-- UserPromptSubmit hook (--hook, payload on stdin) or a text argument:
-- the context of every node the prompt mentions.
function cmd.mention(pos, opt)
  local text, event = pos[2], 'UserPromptSubmit'
  if opt.hook then
    local ok, e = pcall(vim.json.decode, io.stdin:read('*a') or '')
    if not ok or type(e) ~= 'table' or type(e.prompt) ~= 'string' then
      return
    end
    text = e.prompt
    event = e.hook_event_name or event
    if not opt.project and not opt.cwd and type(e.cwd) == 'string' then
      opt.cwd = e.cwd
    end
  end
  local refs = M.mentions(text or '')
  if #refs == 0 then
    return
  end
  local L = { MENTION_NOTE }
  for _, ref in ipairs(refs) do
    L[#L + 1] = ''
    vim.list_extend(L, (M.ctx(ref, opt)))
  end
  local body = table.concat(L, '\n')
  if opt.hook then
    out(vim.json.encode({
      hookSpecificOutput = {
        hookEventName = event,
        additionalContext = body,
      },
    }))
  else
    out(body)
  end
end

function cmd.path(_, opt)
  out(log.path(project_of(opt)))
end

for _, mode in ipairs({ 'init', 'uninit', 'doctor' }) do
  cmd[mode] = function(pos, opt)
    return require('orch.install').cli(mode, vim.list_slice(pos, 2), {
      global = opt.global,
      yes = opt.yes,
      nvim = opt.nvim,
      dir = opt.cwd,
    })
  end
end

local HELP = [[
orch: a live task graph for agent work (log: $ORCH_HOME or ~/.local/state/orch)

  orch task new "<title>" --purpose "<goal; in; out>" [--project P] [--id ID]
        prints the task id; the purpose is required
  orch task purpose <id> "<text>"                   set or change it
  orch task list [--all] | orch tasks               tasks across projects
  orch tasks --open        open tasks of this session and project, latest first
  orch task done|reopen [task]
  orch step add <id> "<title>" --kind PLAN|DOCS|CHANGE|EXTEND|NEW|TEST
        [--scope ".."] [--touches ".."] [--size S] [--risk "low: why"]
        [--after a,b] [--status planned|found|added|...] [--files f1,f2]
  orch step start|done|wait|drop|found|added|plan <id> [--reason ".."]
        [--agent NAME] [--files f1,f2]
  orch step link|unlink <from> <to>   after a decision: after its options
  orch option <decision-id> "<title>" [--id ID] [--recommended] [--scope ..]
  orch decide <decision-id> <option-id> [--reason ..]
  orch decide <decision-id> --reopen --reason "why"  back to waiting
  orch step revert <id> --reason "why"         its work was backed out
  orch outcome <step> "<one line>" [--kind changed|decided]  a plan change
  orch log split|decided|added|dropped|found "<text>" [--step ID] [--reason]
  orch ctx <task>[/<step>]                          a node's context
  orch mention "<text>" | --hook                    context of @orch: tokens
  orch status [--all] [--cwd DIR] [--tmux]
  orch show [task] [--no-color|--color]
  orch json [task] | orch path
  orch init [claude-code] [tmux] [path] [global] [--yes] [--nvim]
        hooks, tmux status block, orch on PATH; shows the plan first
  orch uninit [claude-code] [tmux] [path] [global] [--yes]
  orch doctor                                       checks each part

Common: --project P (default: $ORCH_PROJECT, else the git root's name),
--task T (default: $ORCH_TASK, else the latest open task; step, option,
decide and outcome refuse to guess when the session has several open),
--session S (default: $ORCH_SESSION).]]

function M.main(argv)
  local rc = 0
  local ok, err = pcall(function()
    local pos, opt = parse(argv)
    local name = pos[1]
    if not name or name == 'help' or opt.help then
      out(HELP)
      return
    end
    local f = cmd[name]
    if not f then
      fail('unknown command ' .. name .. '; try orch help')
    end
    rc = f(pos, opt) or 0
  end)
  if not ok then
    io.stderr:write('orch: ', tostring(err), '\n')
    return 1
  end
  return rc
end

return M
