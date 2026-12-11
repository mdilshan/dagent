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
  peek = true,
  help = true,
  yes = true,
  global = true,
  nvim = true,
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

local function task_of(st, opt, query)
  local q = query or opt.task or os.getenv('ORCH_TASK')
  if q and q ~= '' then
    local t = model.find_task(st, q)
    if not t then
      fail('no task "' .. q .. '" in project ' .. st.project)
    end
    return t
  end
  local t = model.current(st, { session = session_of(opt) })
    or model.current(st)
  if not t then
    fail('no task in project ' .. st.project .. '; run: orch task new "<title>"')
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
    local title = pos[3] or fail('usage: orch task new "<title>"')
    local id = opt.id or log.new_id('t')
    append(project, { t = 'task.new', task = id, title = title }, opt)
    out(id)
  elseif sub == 'done' or sub == 'reopen' then
    local st = load(project)
    local t = task_of(st, opt, pos[3])
    append(project, { t = 'task.' .. sub, task = t.id }, opt)
  elseif sub == 'list' or sub == nil then
    return cmd.tasks(pos, opt)
  else
    fail('usage: orch task new|list|done|reopen')
  end
end

local STRIP = {
  done = '●',
  running = '◉',
  planned = '○',
  waiting = '?',
  found = '!',
  added = '+',
}
local STRIP_ANSI = {
  done = '32',
  running = '34',
  planned = '90',
  waiting = '33',
  found = '33',
  added = '34',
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

function cmd.tasks(_, opt)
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
          local s = t.nodes[nid].status
          local g = STRIP[s]
          if g then
            if color then
              g = '\27[' .. STRIP_ANSI[s] .. 'm' .. g .. '\27[0m'
            end
            strip[#strip + 1] = g
          end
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
}

function cmd.step(pos, opt)
  local sub = pos[2]
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt)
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
  else
    fail('usage: orch step add|start|done|wait|drop|found|added|plan|link')
  end
end

function cmd.option(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt)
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
  local t = task_of(st, opt)
  local did, oid = pos[2], pos[3]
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
    note = log.new_id('d'),
    to = step_of(t, did).session or t.session,
  }, opt)
end

function cmd.note(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt)
  local step, text = pos[2], pos[3]
  if not step or not text then
    fail('usage: orch note <step> "<text>"'
      .. ' [--type comment|concern|suggest|question]')
  end
  local n = step_of(t, step)
  local typ = opt.type or 'comment'
  if not model.NOTE_TYPES[typ] then
    fail('type must be comment, concern, suggest or question')
  end
  local to = opt.to or n.session or t.session
  if typ == 'question' then
    to = opt.to or model.deliver_to(st, t, n)
    if not to then
      io.stderr:write('orch: no session to deliver to\n')
    end
  end
  local id = log.new_id('n')
  append(project, {
    t = 'note',
    note = id,
    task = t.id,
    step = step,
    type = typ,
    text = text,
    about = n.title,
    by = opt.by or 'human',
    session = to or vim.NIL,
  }, {})
  out(id)
end

-- The project holding a note: the current one first, then every other.
local function find_note(id, opt)
  local first = project_of(opt)
  local projects = { first }
  for _, p in ipairs(log.projects()) do
    if p ~= first then
      projects[#projects + 1] = p
    end
  end
  for _, p in ipairs(projects) do
    local st = load(p)
    if st.notes[id] then
      return p, st, st.notes[id]
    end
  end
  fail('no note ' .. id)
end

local OUTCOME_USAGE = 'usage: orch outcome <step> "<one line>"'
  .. ' [--for <note-id>[,<id>]] [--kind decided|clarified|changed|declined]'

function cmd.outcome(pos, opt)
  local step, text = pos[2], pos[3]
  if not step or not text then
    fail(OUTCOME_USAGE)
  end
  local kind = opt.kind or 'clarified'
  if not model.OUTCOME_KINDS[kind] then
    fail('kind must be decided, clarified, changed or declined')
  end
  local ids = split_list(opt['for'])
  local project, st, t
  if ids then
    local note
    project, st, note = find_note(ids[1], opt)
    t = st.tasks[note.task]
    for _, id in ipairs(ids) do
      if not st.notes[id] then
        fail('no note ' .. id .. ' in project ' .. project)
      end
    end
  else
    project = project_of(opt)
    st = load(project)
    t = task_of(st, opt)
  end
  step_of(t, step)
  local oid = log.new_id('o')
  append(project, {
    t = 'outcome',
    outcome = oid,
    task = t.id,
    step = step,
    kind = kind,
    text = text,
    ['for'] = ids,
    by = opt.by or 'agent',
  }, opt)
  out(oid)
end

function cmd.handled(pos, opt)
  local ids = vim.list_slice(pos, 2)
  if #ids == 0 then
    fail('usage: orch handled <note-id> [<note-id> ...]')
  end
  local project, st = find_note(ids[1], opt)
  for _, id in ipairs(ids) do
    if not st.notes[id] then
      fail('no note ' .. id .. ' in project ' .. project)
    end
  end
  append(project, { t = 'note.handled', notes = ids }, opt)
end

-- Retired: kept so old instructions still work. Records the text as a
-- clarified outcome for the note's step.
function cmd.reply(pos, opt)
  local id, text = pos[2], pos[3]
  if not id or not text then
    fail('usage: orch outcome <step> "<one line>" --for <note-id>')
  end
  local _, _, q = find_note(id, opt)
  io.stderr:write('orch: reply is retired; answer in the chat and use: orch'
    .. ' outcome <step> "<one line>" --for <id> (recorded as clarified)\n')
  opt['for'] = id
  opt.kind = 'clarified'
  opt.task = q.task
  return cmd.outcome({ 'outcome', q.step, text }, opt)
end

function cmd.thread(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt)
  local step = pos[2] or fail('usage: orch thread <step>')
  local n = step_of(t, step)
  out(n.id .. ' · ' .. n.title)
  local lines = render.outcomes(n)
  if #lines == 0 then
    out('  no outcomes or open notes')
  end
  for _, l in ipairs(lines) do
    out(l)
  end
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

local function inbox_text(notes)
  local lines = {
    'Notes from the human on your orch task graph'
      .. ' (orch show for the graph):',
  }
  for _, n in ipairs(notes) do
    local where = n.step and (' on step ' .. n.step) or ''
    lines[#lines + 1] = string.format('- %s%s%s, %s: %s', n.id, where,
      n.about and (' "' .. n.about .. '"') or '', n.type, n.text)
  end
  lines[#lines + 1] = 'Answer each in the chat, quoting it first.'
    .. ' Then mark it with orch handled <id>. Touch the graph only if the'
    .. ' answer changes the plan (add, drop, rescope, re-link, decide):'
    .. ' change the steps and record orch outcome <step> "<one line>"'
    .. ' --for <id> --kind changed|decided.'
  return table.concat(lines, '\n')
end

-- What the human sees in the chat: their own note, so the conversation
-- shows what was asked before the answer.
local function inbox_echo(notes)
  local lines = {}
  for _, n in ipairs(notes) do
    lines[#lines + 1] = string.format('orch · you on %s%s (%s): %s',
      n.step or 'the task', n.about and (' "' .. n.about .. '"') or '',
      n.type, n.text)
  end
  return table.concat(lines, '\n')
end

function cmd.inbox(pos, opt)
  local sid = pos[2]
  local event = 'UserPromptSubmit'
  if opt.hook then
    local raw = io.stdin:read('*a') or ''
    local ok, e = pcall(vim.json.decode, raw)
    if not ok or type(e) ~= 'table' then
      return
    end
    -- Subagents share their parent's session id. Notes are for the
    -- conversation the human talks to, so a subagent's tool calls must
    -- not take them.
    if type(e.agent_id) == 'string' and e.agent_id ~= '' then
      return
    end
    sid = sid or e.session_id
    event = e.hook_event_name or event
    if not opt.project and not opt.cwd and e.cwd and not os.getenv(
      'CLAUDE_PROJECT_DIR'
    ) then
      opt.cwd = e.cwd
    end
  end
  sid = sid or session_of(opt)
  if not sid then
    fail('usage: orch inbox <session>')
  end
  -- One session can work in several projects, so its notes are looked
  -- for in every project's log unless one is named.
  local projects = opt.project and { opt.project } or log.projects()
  local notes = {}
  for _, project in ipairs(projects) do
    -- Runs on every prompt and tool call: decode only the lines that can
    -- carry or deliver a note. Notes hold their target session from the
    -- moment they are written, so the rest of the log is not needed.
    local evs = log.read(log.path(project), 0, function(line)
      return line:find('"t":"note"', 1, true)
        or line:find('"t":"decide"', 1, true)
        or line:find('"t":"delivered"', 1, true)
    end)
    local st = model.fold(project, evs)
    local mine = {}
    for _, id in ipairs(st.note_order) do
      local n = st.notes[id]
      if not n.delivered and n.session == sid and n.by ~= 'agent' then
        mine[#mine + 1] = n
        notes[#notes + 1] = n
      end
    end
    if #mine > 0 and not opt.peek then
      local ids = {}
      for _, n in ipairs(mine) do
        ids[#ids + 1] = n.id
      end
      log.append(project, { t = 'delivered', notes = ids, session = sid })
    end
  end
  if #notes == 0 then
    return
  end
  local text = inbox_text(notes)
  if opt.hook then
    out(vim.json.encode({
      systemMessage = inbox_echo(notes),
      hookSpecificOutput = {
        hookEventName = event,
        additionalContext = text,
      },
    }))
  else
    out(text)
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
  local running, waiting, unread = 0, 0, 0
  local cur
  for _, p in ipairs(projects) do
    local st = load(p)
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      if t.status == 'open' then
        local c = model.counts(t)
        running = running + c.running
        waiting = waiting + c.waiting
        unread = unread + model.unread(t)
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
    if unread > 0 then
      parts[#parts + 1] = wrap_tmux('✉' .. unread, 'magenta')
    end
  else
    parts = { '◉' .. running, '!' .. waiting }
    if frac ~= '' then
      parts[#parts + 1] = frac
    end
    if unread > 0 then
      parts[#parts + 1] = '✉' .. unread
    end
  end
  out(table.concat(parts, ' '))
end

function cmd.show(pos, opt)
  local project = project_of(opt)
  local st = load(project)
  local t = task_of(st, opt, pos[2])
  local r = render.render(t, { title_width = tonumber(opt.width) })
  for _, l in ipairs(render.ansi(r, color_on(opt))) do
    out(l)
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

  orch task new "<title>" [--project P] [--id ID]   prints the task id
  orch task list [--all] | orch tasks               tasks across projects
  orch task done|reopen [task]
  orch step add <id> "<title>" --kind PLAN|DOCS|CHANGE|EXTEND|NEW|TEST
        [--scope ".."] [--touches ".."] [--size S] [--risk "low: why"]
        [--after a,b] [--status planned|found|added|...] [--files f1,f2]
  orch step start|done|wait|drop|found|added|plan <id> [--reason ".."]
        [--agent NAME] [--files f1,f2]
  orch step link <from> <to>
  orch option <decision-id> "<title>" [--id ID] [--recommended] [--scope ..]
  orch decide <decision-id> <option-id> [--reason ..]
  orch note <step> "<text>" [--type comment|concern|suggest|question]
        [--to SESSION]
  orch outcome <step> "<one line>" [--for <note-id>]
        [--kind decided|clarified|changed|declined]  a note's result
  orch handled <note-id> [..]                       handled in chat only
  orch thread <step>                                outcomes and open notes
  orch log split|decided|added|dropped|found "<text>" [--step ID] [--reason]
  orch inbox [<session>] [--hook] [--peek]
  orch status [--all] [--cwd DIR] [--tmux]
  orch show [task] [--no-color|--color]
  orch json [task] | orch path
  orch init [claude-code] [tmux] [path] [global] [--yes] [--nvim]
        hooks, tmux status block, orch on PATH; shows the plan first
  orch uninit [claude-code] [tmux] [path] [global] [--yes]
  orch doctor                                       checks each part

Common: --project P (default: $ORCH_PROJECT, else the git root's name),
--task T (default: $ORCH_TASK, else the latest open task),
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
