-- orch.nvim: the task graph in a right split, live from the event log.
local log = require('orch.log')
local model = require('orch.model')
local render = require('orch.render')

local uv = vim.uv or vim.loop
local api = vim.api

local M = {}

M.config = {
  -- nil: 50% of the screen, at least 80 columns.
  width = nil,
  poll_ms = 2000,
  tick_ms = 30000,
  title_width = 30,
}

local ns = api.nvim_create_namespace('orch')
local ns_sel = api.nvim_create_namespace('orch_sel')

local HL = {
  OrchDone = 'DiagnosticOk',
  OrchRunning = 'DiagnosticInfo',
  OrchPlanned = 'Comment',
  OrchWaiting = 'DiagnosticWarn',
  OrchDropped = 'Comment',
  OrchFound = 'DiagnosticWarn',
  OrchAdded = 'DiagnosticInfo',
  OrchOption = 'DiagnosticWarn',
  OrchEdge = 'NonText',
  OrchEdgeOption = 'DiagnosticWarn',
  OrchEdgeFound = 'DiagnosticWarn',
  OrchEdgeAdded = 'DiagnosticInfo',
  OrchTitle = 'Normal',
  OrchTitleHi = 'Title',
  OrchDim = 'Comment',
  OrchBadge = 'IncSearch',
  OrchHeader = 'Title',
  OrchRule = 'NonText',
  OrchSel = 'CursorLine',
  OrchSelEdge = 'Special',
  OrchSelNeighbor = 'Visual',
  OrchPending = 'Comment',
  OrchReversed = 'Comment',
  OrchEnd = 'DiagnosticOk',
}

local function hl_name(g)
  local s = g:gsub('_(%l)', function(c)
    return c:upper()
  end)
  return 'Orch' .. s:sub(1, 1):upper() .. s:sub(2)
end

local function set_highlights()
  for name, link in pairs(HL) do
    api.nvim_set_hl(0, name, { link = link, default = true })
  end
  local c = api.nvim_get_hl(0, { name = 'Comment', link = false })
  api.nvim_set_hl(0, 'OrchReverted', {
    fg = c.fg,
    ctermfg = c.ctermfg,
    strikethrough = true,
    default = true,
  })
end

-- One watched log per project, shared by graph buffers and the status.
local feeds = {}

local function feed(project)
  local f = feeds[project]
  if f then
    return f
  end
  f = {
    project = project,
    path = log.path(project),
    offset = 0,
    st = model.new(project),
    subs = {},
  }
  feeds[project] = f

  function f.pull()
    local evs, off = log.read(f.path, f.offset)
    if off < f.offset then
      f.st = model.new(project)
    end
    f.offset = off
    if #evs > 0 then
      model.fold(project, evs, f.st)
      return true
    end
    return false
  end

  local pending = false
  function f.changed()
    if pending then
      return
    end
    pending = true
    vim.defer_fn(function()
      pending = false
      if f.pull() then
        for _, cb in pairs(f.subs) do
          pcall(cb)
        end
      end
    end, 80)
  end

  function f.watch()
    if f.event then
      f.event:stop()
      f.event = nil
    end
    local target = uv.fs_stat(f.path) and f.path or f.path:match('^(.*)/')
    if not uv.fs_stat(target) then
      target = log.home()
    end
    local ev = uv.new_fs_event()
    if ev and uv.fs_stat(target) then
      local ok = ev:start(target, {}, function()
        vim.schedule(function()
          if target ~= f.path and uv.fs_stat(f.path) then
            f.watch()
          end
          f.changed()
        end)
      end)
      if ok then
        f.event = ev
      end
    end
  end

  f.pull()
  f.watch()
  -- fs_event misses changes on some filesystems (network mounts, some
  -- WSL paths); a stat poll catches those.
  f.poll = uv.new_fs_poll()
  f.poll:start(f.path, M.config.poll_ms, vim.schedule_wrap(f.changed))
  return f
end

local function unsubscribe(project, key)
  local f = feeds[project]
  if f then
    f.subs[key] = nil
  end
end

-- Graph buffers ----------------------------------------------------------

local views, portfolios, stacks = {}, {}, {}
local draw_stack

local function view_of(buf)
  return views[buf or api.nvim_get_current_buf()]
end

local function cur_task(v)
  local st = feeds[v.project].st
  local t = v.task and st.tasks[v.task]
  if not t then
    t = model.current(st)
    v.task = t and t.id
  end
  return t, st
end

local function node_lines(v)
  local out = {}
  for line, r in pairs(v.r.rows) do
    if r.node then
      out[#out + 1] = line
    end
  end
  table.sort(out)
  return out
end

local function visible(v, line)
  local win = vim.fn.bufwinid(v.buf)
  if win == -1 then
    return true
  end
  return api.nvim_win_call(win, function()
    return vim.fn.foldclosed(line) == -1
  end)
end

local function detail_lines(t, n)
  local out = {}
  if not n then
    return out
  end
  local risk = n.risk or 'none'
  local lev = risk:match('^(%w+)') or risk
  out[#out + 1] = string.format(
    ' %s · %s  %s · %s · risk %s',
    n.id,
    n.title,
    n.kind or '',
    n.size or '?',
    lev
  )
  if n.scope then
    out[#out + 1] = ' ' .. n.scope
  end
  local from = table.concat(n.parents, ', ')
  local into = {}
  for _, c in ipairs(n.children) do
    local cn = t.nodes[c]
    local with = {}
    for _, p in ipairs(cn and cn.parents or {}) do
      if p ~= n.id then
        with[#with + 1] = render.label(t.nodes[p])
      end
    end
    into[#into + 1] = c
      .. (#with > 0 and (' with ' .. table.concat(with, ', ')) or '')
  end
  out[#out + 1] = ' from '
    .. (from ~= '' and from or 'start')
    .. (#into > 0 and (' · joins into ' .. table.concat(into, '; ')) or '')
  return out
end

local HELP = ' j/k step  J/K child/parent  ↵ detail  y/Y mention'
  .. '  o files  z fold  S stack  ⌫ back  ⇥ fwd  ? keys'

local function apply_spans(buf, spans, base)
  for i, sp in pairs(spans) do
    for _, s in ipairs(sp) do
      pcall(api.nvim_buf_set_extmark, buf, ns, base + i - 1, s.s, {
        end_col = s.e,
        hl_group = hl_name(s.g),
        priority = 100,
      })
    end
  end
end

-- r holds node_line and edges in buffer lines: a single graph's render,
-- or one task's share of the stack.
local function mark_selection(buf, sel, r)
  local line = r.node_line[sel]
  if line then
    api.nvim_buf_set_extmark(buf, ns_sel, line - 1, 0, {
      line_hl_group = 'OrchSel',
      priority = 150,
    })
  end
  local function mark_node(id)
    local l = r.node_line[id]
    if l then
      local text = api.nvim_buf_get_lines(buf, l - 1, l, false)[1] or ''
      api.nvim_buf_set_extmark(buf, ns_sel, l - 1, 0, {
        end_col = #text,
        hl_group = 'OrchSelNeighbor',
        priority = 120,
      })
    end
  end
  local seen = {}
  for _, e in ipairs(r.edges) do
    if e.from == sel or e.to == sel then
      for _, c in ipairs(e.cells) do
        local key = c.line .. ':' .. c.s
        if seen[key] then
          goto continue
        end
        seen[key] = true
        api.nvim_buf_set_extmark(buf, ns_sel, c.line - 1, c.s, {
          end_col = c.e,
          hl_group = 'OrchSelEdge',
          priority = 200,
        })
        ::continue::
      end
      mark_node(e.from == sel and e.to or e.from)
    end
  end
end

-- Footer below the graph: the selection's summary, then the keys.
local function write_footer(buf, start, body, help)
  local foot = { string.rep('─', 60) }
  vim.list_extend(foot, body)
  foot[#foot + 1] = string.rep('─', 60)
  foot[#foot + 1] = help
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, start, -1, false, foot)
  vim.bo[buf].modifiable = false
  for i = 0, #foot - 1 do
    local l = start + i
    local txt = foot[i + 1]
    local g = (i == 0 or i == #foot - 2) and 'OrchRule'
      or (i == 1 and 'OrchHeader' or 'OrchDim')
    if i >= 2 and i < #foot - 2 then
      g = 'OrchTitle'
    end
    api.nvim_buf_set_extmark(buf, ns_sel, l, 0, {
      end_col = #txt,
      hl_group = g,
      priority = 100,
    })
  end
end

local function highlight_selection(v)
  api.nvim_buf_clear_namespace(v.buf, ns_sel, 0, -1)
  local t = cur_task(v)
  if not t or not v.sel or not t.nodes[v.sel] then
    return
  end
  mark_selection(v.buf, v.sel, v.r)
  write_footer(v.buf, v.graph_end, detail_lines(t, t.nodes[v.sel]), HELP)
end

-- Runs of done steps in a rendered graph r of task t, as line ranges.
local function done_runs(t, r, last)
  local ranges = {}
  local start, last_node, nodes, done = nil, nil, 0, 0
  local function close()
    if start and last_node and nodes >= 2 and done > 0 then
      ranges[#ranges + 1] = { start, last_node }
    end
    start, last_node, nodes, done = nil, nil, 0, 0
  end
  for l = r.first, last do
    local row = r.rows[l]
    if row and row.node then
      local s = t.nodes[row.node].status
      if s == 'done' or s == 'dropped' then
        start = start or l
        last_node = l
        nodes = nodes + 1
        done = done + (s == 'done' and 1 or 0)
      else
        close()
      end
    elseif not row then
      close()
    end
  end
  close()
  return ranges
end

-- Replaces the window's folds with ranges, each { first, last }.
local function set_folds(buf, ranges)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    return
  end
  api.nvim_win_call(win, function()
    vim.cmd('silent! normal! zE')
    for _, rg in ipairs(ranges) do
      vim.cmd(string.format('%d,%dfold', rg[1], rg[2]))
    end
  end)
end

local function apply_folds(v)
  local t = cur_task(v)
  set_folds(v.buf, (v.folded and t) and done_runs(t, v.r, v.graph_end) or {})
end

local function place_cursor(v)
  local win = vim.fn.bufwinid(v.buf)
  local line = v.sel and v.r.node_line[v.sel]
  if win ~= -1 and line then
    pcall(api.nvim_win_set_cursor, win, { line, 1 })
  end
end

local function draw(v)
  if not api.nvim_buf_is_valid(v.buf) then
    return
  end
  local t = cur_task(v)
  local lines, spans
  if not t then
    v.r = { lines = {}, rows = {}, node_line = {}, edges = {}, first = 1 }
    lines = {
      ' No orch task in project ' .. v.project .. '.',
      ' Start one: orch task new "<title>" --purpose "<goal; in; out>"',
    }
    spans = {}
  else
    local win = vim.fn.bufwinid(v.buf)
    v.r = render.render(t, {
      now = os.time(),
      title_width = M.config.title_width,
      fill_width = win ~= -1 and api.nvim_win_get_width(win) or nil,
    })
    lines = v.r.lines
    spans = v.r.spans
  end
  v.graph_end = #lines
  if t and (not v.sel or not t.nodes[v.sel]) then
    for _, id in ipairs(t.order) do
      local s = t.nodes[id].status
      if s == 'running' or s == 'waiting' then
        v.sel = id
        break
      end
    end
    v.sel = v.sel or t.order[1]
  end
  vim.bo[v.buf].modifiable = true
  api.nvim_buf_set_lines(v.buf, 0, -1, false, lines)
  vim.bo[v.buf].modifiable = false
  api.nvim_buf_clear_namespace(v.buf, ns, 0, -1)
  apply_spans(v.buf, spans, 0)
  highlight_selection(v)
  apply_folds(v)
  place_cursor(v)
end

local function select(v, id)
  v.sel = id
  highlight_selection(v)
  place_cursor(v)
end

local function move(v, dir)
  local lines = node_lines(v)
  local cur = v.sel and v.r.node_line[v.sel] or 0
  local pick
  if dir > 0 then
    for _, l in ipairs(lines) do
      if l > cur and visible(v, l) then
        pick = l
        break
      end
    end
  else
    for i = #lines, 1, -1 do
      if lines[i] < cur and visible(v, lines[i]) then
        pick = lines[i]
        break
      end
    end
  end
  if pick then
    select(v, v.r.rows[pick].node)
  end
end

-- J follows an edge down to a child, K up to a parent; with several,
-- the nearest one on screen.
local function follow_pick(t, sel, node_line, down)
  local n = t.nodes[sel]
  local list = {}
  for _, id in ipairs(down and n.children or n.parents) do
    if node_line[id] then
      list[#list + 1] = id
    end
  end
  table.sort(list, function(a, b)
    local la, lb = node_line[a], node_line[b]
    if down then
      return la < lb
    end
    return la > lb
  end)
  return list[1]
end

local function follow(v, down)
  local t = cur_task(v)
  if not t or not v.sel then
    return
  end
  local id = follow_pick(t, v.sel, v.r.node_line, down)
  if id then
    select(v, id)
  end
end

local function float(lines, opts)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local w = opts.width or 0
  for _, l in ipairs(lines) do
    w = math.max(w, api.nvim_strwidth(l))
  end
  w = math.min(w + 2, vim.o.columns - 4)
  local h = math.min(math.max(#lines, opts.height or 1), vim.o.lines - 4)
  local win = api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.floor((vim.o.lines - h) / 2) - 1,
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = h,
    style = 'minimal',
    border = 'rounded',
    title = opts.title,
    title_pos = 'left',
  })
  vim.wo[win].wrap = true
  return buf, win
end

-- wrap breaks text into lines of at most w columns, each led by pre.
local function wrap(text, w, pre)
  local out, line = {}, ''
  for word in tostring(text):gmatch('%S+') do
    if line ~= '' and api.nvim_strwidth(line .. ' ' .. word) > w then
      out[#out + 1] = pre .. line
      line = word
    else
      line = line == '' and word or (line .. ' ' .. word)
    end
  end
  if line ~= '' then
    out[#out + 1] = pre .. line
  end
  return out
end

-- The parts a decision's scope is written in (INPUT / WHAT HAPPENED /
-- WHY / WHY A DECISION), in order; nil when it is not written so.
local PARTS = { 'INPUT', 'WHAT HAPPENED', 'WHY A DECISION', 'WHY' }
local function scope_parts(s)
  local found = {}
  for _, p in ipairs(PARTS) do
    local from = 1
    while true do
      local a, b = s:find(p .. ':', from, true)
      if not a then
        break
      end
      local taken = false
      for _, f in ipairs(found) do
        if a >= f.a and a <= f.b then
          taken = true
        end
      end
      if not taken then
        found[#found + 1] = { name = p, a = a, b = b }
        break
      end
      from = b + 1
    end
  end
  if #found == 0 then
    return nil
  end
  table.sort(found, function(x, y)
    return x.a < y.a
  end)
  local out = {}
  for i, f in ipairs(found) do
    local stop = found[i + 1] and found[i + 1].a - 1 or #s
    out[#out + 1] = { f.name, vim.trim(s:sub(f.b + 1, stop)) }
  end
  return out
end

local function options_of(t, d)
  local out = {}
  for _, cid in ipairs(d.children) do
    local c = t.nodes[cid]
    if c and c.origin == 'option' then
      out[#out + 1] = c
    end
  end
  return out
end

-- decision is the card for a decision: what it is about, then every
-- path it can take, each with what it changes and costs. at marks the
-- option the cursor was on.
function M.decision(t, d, at)
  local opts = options_of(t, d)
  local W = math.min(vim.o.columns - 10, 78)
  local L, hl = {}, {}
  local function mark(group, s, e)
    hl[#hl + 1] = { #L - 1, s or 0, e or -1, group }
  end
  local answered = d.answer ~= nil
  L[#L + 1] = (answered and 'Decided: ' or 'Decide: ') .. d.title
  mark('OrchHeader')
  if d.reason and not answered then
    L[#L + 1] = 'blocked on: ' .. d.reason
    mark('OrchDim')
  end
  L[#L + 1] = ''
  local parts = d.scope and scope_parts(d.scope)
  if parts then
    for _, p in ipairs(parts) do
      L[#L + 1] = p[1]:lower()
      mark('OrchDim')
      vim.list_extend(L, wrap(p[2], W - 2, '  '))
    end
  elseif d.scope then
    vim.list_extend(L, wrap(d.scope, W, ''))
  end
  for i, o in ipairs(opts) do
    L[#L + 1] = ''
    local state = ''
    if o.chosen then
      state = '  ✓ chosen'
    elseif o.status == 'reversed' then
      state = '  ↺ reversed'
    elseif o.reason == 'not chosen' then
      state = '  not chosen'
    end
    local head = string.format('%s %d  %s%s%s',
      o.id == at and '▶' or ' ', i, o.title,
      o.recommended and '  ★ recommended' or '', state)
    L[#L + 1] = head
    mark((o.chosen or (o.recommended and not answered)) and 'OrchDone'
      or (o.reason == 'not chosen' or o.status == 'reversed')
        and 'OrchDim' or 'OrchTitleHi')
    if o.scope then
      vim.list_extend(L, wrap(o.scope, W - 5, '     '))
    end
    local cost = {}
    if o.size then
      cost[#cost + 1] = 'size ' .. o.size
    end
    if o.risk then
      cost[#cost + 1] = 'risk ' .. o.risk
    end
    if #cost > 0 then
      for _, l in ipairs(wrap(table.concat(cost, ' · '), W - 5, '     ')) do
        L[#L + 1] = l
        mark('OrchDim')
      end
    end
    local next = {}
    for _, cid in ipairs(o.children) do
      local c = t.nodes[cid]
      if c and not vim.tbl_contains(d.joins or {}, cid) then
        next[#next + 1] = c.title
      end
    end
    if #next > 0 then
      for _, l in ipairs(wrap('then: ' .. table.concat(next, ', '),
        W - 5, '     ')) do
        L[#L + 1] = l
        mark('OrchDim')
      end
    end
  end
  if #opts == 0 then
    L[#L + 1] = ''
    L[#L + 1] = 'No options yet.'
    mark('OrchWaiting')
  end
  L[#L + 1] = ''
  L[#L + 1] = answered and 'q close'
    or 'answer in the chat · y copies this decision · q close'
  mark('OrchDim')
  local buf, win = float(L, { title = ' ' .. d.id .. ' ', width = W })
  for _, h in ipairs(hl) do
    pcall(api.nvim_buf_add_highlight, buf, ns, h[4], h[1], h[2], h[3])
  end
  vim.bo[buf].modifiable = false
  vim.wo[win].wrap = false
  for _, k in ipairs({ 'q', '<Esc>', '<CR>' }) do
    vim.keymap.set('n', k, function()
      api.nvim_win_close(win, true)
    end, { buffer = buf, nowait = true })
  end
  vim.keymap.set('n', 'y', function()
    local tok = '@orch:' .. t.id .. '/' .. d.id
    vim.fn.setreg('"', tok)
    if vim.fn.has('clipboard') == 1 then
      pcall(vim.fn.setreg, '+', tok)
    end
    api.nvim_echo({ { 'copied ' .. tok } }, false, {})
  end, { buffer = buf, nowait = true })
  return buf, win
end

function M.detail(v)
  v = v or view_of()
  local t = cur_task(v)
  local n = t and v.sel and t.nodes[v.sel]
  if not n then
    return
  end
  if #options_of(t, n) > 0 then
    return M.decision(t, n)
  end
  if n.origin == 'option' then
    for _, pid in ipairs(n.parents) do
      local d = t.nodes[pid]
      if d and #options_of(t, d) > 0 then
        return M.decision(t, d, n.id)
      end
    end
  end
  local L = {}
  local function add(k, val)
    if val and val ~= '' then
      L[#L + 1] = string.format('%-9s %s', k, val)
    end
  end
  add('project', v.project .. ' · ' .. (log.root_of(v.project) or '?'))
  add('task', t.id .. ' · ' .. t.title)
  add('purpose', t.purpose)
  add('step', n.id .. ' · ' .. n.title)
  add('kind', n.kind)
  add('status', n.status .. (n.reason and (' (' .. n.reason .. ')') or ''))
  add('scope', n.scope)
  add('touches', n.touches)
  add('size', n.size)
  add('risk', n.risk)
  add('agent', n.agent)
  add('session', n.session and n.session:sub(1, 8))
  add('files', table.concat(n.files, ', '))
  add('from', #n.parents > 0 and table.concat(n.parents, ', ') or 'start')
  local into = detail_lines(t, n)[n.scope and 3 or 2] or ''
  into = into:match('joins into (.*)$')
  add('joins', into)
  local function ts(x)
    return x and os.date('%H:%M', x) or nil
  end
  add('started', ts(n.started))
  add('finished', ts(n.finished))
  local hist = render.history(n)
  if #hist > 0 then
    L[#L + 1] = ''
    L[#L + 1] = 'history'
    for _, h in ipairs(hist) do
      L[#L + 1] = '  ' .. h
    end
  end
  local oc = render.outcomes(n)
  if #oc > 0 then
    L[#L + 1] = ''
    vim.list_extend(L, oc)
  end
  local log_lines = {}
  for _, e in ipairs(t.log) do
    if e.step == n.id and e.kind ~= 'note' then
      log_lines[#log_lines + 1] = string.format(
        '  %s %s %s%s',
        os.date('%H:%M', e.at),
        e.kind,
        e.text or '',
        e.reason and (' · ' .. e.reason) or ''
      )
    end
  end
  if #log_lines > 0 then
    L[#L + 1] = ''
    L[#L + 1] = 'plan changes'
    vim.list_extend(L, log_lines)
  end
  local buf, win = float(L, { title = ' ' .. n.id .. ' ', width = 50 })
  vim.bo[buf].modifiable = false
  for _, k in ipairs({ 'q', '<Esc>', '<CR>' }) do
    vim.keymap.set('n', k, function()
      api.nvim_win_close(win, true)
    end, { buffer = buf, nowait = true })
  end
  return buf, win
end

-- y: the step's reference token, Y (whole): the task's, for the chat.
function M.mention(v, whole)
  v = v or view_of()
  local t = v and cur_task(v)
  if not t then
    return
  end
  local tok = '@orch:' .. t.id
  if not whole and v.sel then
    tok = tok .. '/' .. v.sel
  end
  vim.fn.setreg('"', tok)
  if vim.fn.has('clipboard') == 1 then
    pcall(vim.fn.setreg, '+', tok)
  end
  api.nvim_echo({ { 'copied ' .. tok .. ' — paste it in the chat' } },
    false, {})
  return tok
end

function M.open_files(v)
  v = v or view_of()
  local t = cur_task(v)
  local n = t and v.sel and t.nodes[v.sel]
  if not n or #n.files == 0 then
    vim.notify('orch: no files recorded for this step', vim.log.levels.INFO)
    return
  end
  local root = log.repo_root(vim.fn.getcwd())
  local items = {}
  for _, f in ipairs(n.files) do
    local p = f:sub(1, 1) == '/' and f or (root .. '/' .. f)
    items[#items + 1] = { filename = p, lnum = 1, text = n.id .. ' ' .. n.title }
  end
  vim.fn.setqflist({}, ' ', { title = 'orch ' .. n.id, items = items })
  vim.cmd('wincmd p')
  if vim.fn.bufwinid(v.buf) == api.nvim_get_current_win() then
    vim.cmd('leftabove vsplit')
  end
  vim.cmd('cfirst')
end

function M.toggle_fold(v)
  v = v or view_of()
  v.folded = not v.folded
  apply_folds(v)
  if v.sel and not visible(v, v.r.node_line[v.sel] or 1) then
    move(v, 1)
  end
end

function M.foldtext()
  local n = 0
  local v = view_of()
  local sv = stacks[api.nvim_get_current_buf()]
  local rows = v and v.r.rows or (sv and sv.rows) or {}
  for l = vim.v.foldstart, vim.v.foldend do
    local r = rows[l]
    if r and r.node then
      n = n + 1
    end
  end
  return ' ✓ ' .. n .. ' done steps'
end

local function map_graph(v)
  local o = { buffer = v.buf, nowait = true, silent = true }
  local k = vim.keymap.set
  k('n', 'j', function()
    move(v, 1)
  end, o)
  k('n', 'k', function()
    move(v, -1)
  end, o)
  k('n', 'J', function()
    follow(v, true)
  end, o)
  k('n', 'K', function()
    follow(v, false)
  end, o)
  k('n', '<CR>', function()
    M.detail(v)
  end, o)
  k('n', 'y', function()
    M.mention(v)
  end, o)
  k('n', 'Y', function()
    M.mention(v, true)
  end, o)
  k('n', 'o', function()
    M.open_files(v)
  end, o)
  k('n', 'z', function()
    M.toggle_fold(v)
  end, o)
  k('n', 't', function()
    M.all()
  end, o)
  k('n', 'S', function()
    M.stack()
  end, o)
  M.map_history(v.buf)
  k('n', 'r', function()
    feeds[v.project].changed()
    draw(v)
  end, o)
  k('n', '?', function()
    M.legend()
  end, o)
  k('n', 'q', '<cmd>close<cr>', o)
end

local LEGEND = {
  ' Steps',
  '  ✓  done            ◉  running now     ?  waiting on you',
  '  ○  planned         ✗  dropped / not chosen',
  '  !  found on the way           +  added mid-task',
  '  ↺  went back: a reversed choice, or a step whose work was reverted',
  '     (drawn dimmed with the reason; the path stays to show we were there)',
  '  ◆  end: the task is finished; its last steps join here',
  '     (a parked ! found step still ends where it is: a known leftover)',
  '  The graph is read-only: talk about a step in the chat (y, then paste).',
  '',
  ' Lines',
  '  │ ─      a path          ├─┬─╮   fork: steps run in parallel',
  '  ├───╯    join: waits for every path above it',
  '  ┆ ┄      dotted: waits on a decision of yours, or a path not taken',
  '           (the steps under an undecided decision are dimmed)',
  '',
  ' Kind of work',
  '  PLAN  planning, deciding      DOCS  documenting',
  '  CHG   changes existing code   EXT   extends existing code',
  '  NEW   new code or module      TEST  proving it runs',
  '',
  ' Keys',
  '  j/k  step     J/K  follow edge down / up     ↵  details',
  '  y  copy @orch:<task>/<step> to paste in the chat   Y  the task',
  '  ↵  details: scope, risk, files, outcomes, plan changes',
  '     on a decision: the question and every path, to choose',
  '  o  open touched files   z  fold done   t  all tasks',
  '  ⌫/^o  back (all tasks when none)   ⇥/^i  forward',
  '  S  stack: every open task, or those marked with m in all tasks',
  '  stack: z  fold done in that graph   za/↵ on a header fold it',
  '         zM/zR fold / unfold all',
  '  r  reload    ?  this help    q  close',
}

function M.legend()
  local buf, win = float(LEGEND, { title = ' orch: what you see ' })
  vim.wo[win].wrap = false
  for _, key in ipairs({ 'q', '?', '<Esc>' }) do
    vim.keymap.set('n', key, function()
      pcall(api.nvim_win_close, win, true)
    end, { buffer = buf, nowait = true, silent = true })
  end
end

local function redraw_visible()
  for _, v in pairs(views) do
    if vim.fn.bufwinid(v.buf) ~= -1 then
      pcall(draw, v)
    end
  end
  for _, sv in pairs(stacks) do
    if vim.fn.bufwinid(sv.buf) ~= -1 then
      pcall(draw_stack, sv)
    end
  end
end

api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
  group = api.nvim_create_augroup('orch_resize', { clear = true }),
  callback = function()
    vim.schedule(redraw_visible)
  end,
})

local function is_orch(buf)
  return views[buf] or portfolios[buf] or stacks[buf]
end

-- What a window had before orch set its options, put back when it shows
-- a buffer that is not orch's. Taken before orch's buffer enters it.
local saved_opts = {}
local WIN_OPTS = {
  'wrap', 'number', 'relativenumber', 'signcolumn', 'cursorline',
  'foldcolumn', 'foldmethod', 'foldenable', 'foldtext', 'winfixwidth',
  'list', 'winbar',
}

local function own(win)
  if saved_opts[win] then
    return win
  end
  saved_opts[win] = {}
  for _, k in ipairs(WIN_OPTS) do
    saved_opts[win][k] =
      api.nvim_get_option_value(k, { scope = 'local', win = win })
  end
  return win
end

-- The orch window to draw in: the current one if it shows orch, else
-- the first that does, else a new right split.
local function graph_window()
  local cur = api.nvim_get_current_win()
  if is_orch(api.nvim_win_get_buf(cur)) then
    return cur
  end
  for _, set in ipairs({ views, portfolios, stacks }) do
    for buf in pairs(set) do
      local win = vim.fn.bufwinid(buf)
      if win ~= -1 then
        return win
      end
    end
  end
  vim.cmd('botright vsplit')
  local win = api.nvim_get_current_win()
  api.nvim_win_set_width(win, M.config.width
    or math.max(80, math.floor(vim.o.columns * 0.5)))
  return own(win)
end

local function scratch(name)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'orch'
  pcall(api.nvim_buf_set_name, buf, name)
  return buf
end

-- Run after the switch: BufWinEnter does not fire for a buffer already
-- shown in another window, and the new buffer's own window options are
-- applied after BufWinLeave.
local function restore_wins()
  for win, old in pairs(saved_opts) do
    if not api.nvim_win_is_valid(win) then
      saved_opts[win] = nil
    elseif vim.bo[api.nvim_win_get_buf(win)].filetype ~= 'orch' then
      for k, val in pairs(old) do
        api.nvim_set_option_value(k, val, { scope = 'local', win = win })
      end
      saved_opts[win] = nil
    end
  end
end

local function setup_win(win)
  local wo = vim.wo[win]
  api.nvim_create_autocmd('BufWinLeave', {
    buffer = api.nvim_win_get_buf(win),
    once = true,
    callback = function()
      vim.schedule(restore_wins)
    end,
  })
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.cursorline = false
  wo.foldcolumn = '0'
  wo.foldmethod = 'manual'
  wo.foldenable = true
  wo.foldtext = 'v:lua.require("orch").foldtext()'
  wo.winfixwidth = true
  wo.list = false
end

-- History: per window, like a browser tab ------------------------------

local hist = {}
local navigating = false

local function entry_of(buf)
  local v = views[buf]
  if v then
    return { kind = 'graph', project = v.project, task = v.task, sel = v.sel }
  elseif stacks[buf] then
    return { kind = 'stack' }
  elseif portfolios[buf] then
    return { kind = 'all' }
  end
end

local function same(a, b)
  return a and b and a.kind == b.kind and a.project == b.project
    and a.task == b.task
end

local function trunc(s, w)
  if api.nvim_strwidth(s) > w then
    return vim.fn.strcharpart(s, 0, w - 1) .. '…'
  end
  return s
end

local function crumb(e)
  if e.kind ~= 'graph' then
    return e.kind
  end
  local f = feeds[e.project]
  local t = f and e.task and f.st.tasks[e.task]
  return e.project .. ' ▸ ' .. trunc(t and t.title or 'current', 24)
end

local function set_winbar(win)
  local h = hist[win]
  if not h or not api.nvim_win_is_valid(win) then
    return
  end
  local from = math.max(1, h.pos - 3)
  local parts = from > 1 and { '%#OrchDim#…' } or {}
  for i = from, h.pos do
    local s = crumb(h.list[i]):gsub('%%', '%%%%')
    parts[#parts + 1] = (i == h.pos and '%#OrchHeader#' or '%#OrchDim#') .. s
  end
  local fwd = #h.list - h.pos
  -- winbar is global-local: set only this window's.
  api.nvim_set_option_value('winbar', ' '
    .. table.concat(parts, '%#OrchDim# ▸ ')
    .. (fwd > 0 and ('%#OrchDim#   ⇥' .. fwd) or ''),
    { scope = 'local', win = win })
end

-- Keeps what the view being left had (selection, folds) in its entry.
local function remember(win)
  local h = hist[win]
  local e = h and h.list[h.pos]
  local buf = api.nvim_win_get_buf(win)
  if not same(e, entry_of(buf)) then
    return
  end
  if views[buf] then
    e.sel = views[buf].sel
  elseif stacks[buf] then
    local sv = stacks[buf]
    e.sel, e.collapsed, e.done_folded = sv.sel, sv.collapsed, sv.done_folded
  end
end

local function record(win, buf)
  local e = entry_of(buf)
  local h = hist[win] or { list = {}, pos = 0 }
  hist[win] = h
  if not navigating then
    if same(h.list[h.pos], e) then
      h.list[h.pos] = e
    else
      for i = #h.list, h.pos + 1, -1 do
        h.list[i] = nil
      end
      h.list[#h.list + 1] = e
      h.pos = #h.list
    end
  end
  set_winbar(win)
end

local function navigate(fn)
  navigating = true
  local ok, err = pcall(fn)
  navigating = false
  if not ok then
    error(err)
  end
end

local function go(d)
  local win = api.nvim_get_current_win()
  local h = hist[win]
  local e = h and h.list[h.pos + d]
  if not e then
    return false
  end
  remember(win)
  h.pos = h.pos + d
  navigate(function()
    if e.kind == 'all' then
      M.all()
    elseif e.kind == 'stack' then
      M.stack(e)
    else
      M.open(e.task, e.project, e.sel)
    end
  end)
  return true
end

-- Back; with nothing behind, all tasks, put before the current view so
-- forward returns to it.
function M.back()
  if go(-1) then
    return
  end
  local win = api.nvim_get_current_win()
  local h = hist[win]
  if h and h.list[h.pos] and h.list[h.pos].kind == 'all' then
    return
  end
  remember(win)
  navigate(M.all)
  h = hist[win]
  table.insert(h.list, 1, { kind = 'all' })
  h.pos = 1
  set_winbar(win)
end

function M.forward()
  go(1)
end

function M.map_history(buf)
  local o = { buffer = buf, nowait = true, silent = true }
  for _, key in ipairs({ '<BS>', '<C-o>' }) do
    vim.keymap.set('n', key, M.back, o)
  end
  for _, key in ipairs({ '<Tab>', '<C-i>' }) do
    vim.keymap.set('n', key, M.forward, o)
  end
end

api.nvim_create_autocmd('WinClosed', {
  group = api.nvim_create_augroup('orch_hist', { clear = true }),
  callback = function(a)
    hist[tonumber(a.match)] = nil
    saved_opts[tonumber(a.match)] = nil
  end,
})

function M.open(query, project, sel)
  set_highlights()
  project = project or log.project_for(vim.fn.getcwd())
  local f = feed(project)
  local task
  if query and query ~= '' then
    local t = model.find_task(f.st, query)
    if not t then
      for _, p in ipairs(log.projects()) do
        t = model.find_task(feed(p).st, query)
        if t then
          project, f = p, feeds[p]
          break
        end
      end
    end
    if not t then
      vim.notify('orch: no task ' .. query, vim.log.levels.ERROR)
      return
    end
    task = t.id
  end
  local win = graph_window()
  remember(win)
  local buf = scratch('orch://' .. project .. '/' .. (task or 'current'))
  api.nvim_win_set_buf(win, buf)
  setup_win(win)
  local v = { buf = buf, project = project, task = task, sel = sel }
  views[buf] = v
  map_graph(v)
  local key = 'view' .. buf
  f.subs[key] = function()
    draw(v)
  end
  local tick = uv.new_timer()
  tick:start(M.config.tick_ms, M.config.tick_ms, vim.schedule_wrap(function()
    draw(v)
  end))
  api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      unsubscribe(project, key)
      tick:stop()
      tick:close()
      views[buf] = nil
    end,
  })
  draw(v)
  record(win, buf)
  return v
end

-- Portfolio: every project's tasks, live --------------------------------

local GLYPH = {
  done = '●',
  running = '◉',
  planned = '○',
  waiting = '?',
  found = '!',
  added = '+',
  reverted = '↺',
}
local GLYPH_HL = {
  done = 'OrchDone',
  running = 'OrchRunning',
  planned = 'OrchPlanned',
  waiting = 'OrchWaiting',
  found = 'OrchFound',
  added = 'OrchAdded',
  reverted = 'OrchReversed',
}
local STRIP_MAX = 16

local function fit(s, w)
  if api.nvim_strwidth(s) > w then
    s = vim.fn.strcharpart(s, 0, w - 1) .. '…'
  end
  return s .. string.rep(' ', w - api.nvim_strwidth(s))
end

local function redraw_portfolios()
  for _, set in ipairs({ portfolios, stacks }) do
    for _, x in pairs(set) do
      x.changed()
    end
  end
end

-- Tasks marked with m in the portfolio, as project .. '\t' .. task.
local marks = {}

-- Watches the state dir for new projects; each project's own feed
-- watches its log. The timer is the fallback where fs_event is blind.
local hub

local function start_hub()
  if hub then
    return
  end
  hub = { known = {} }
  local function rescan()
    local new = false
    for _, p in ipairs(log.projects()) do
      if not hub.known[p] then
        hub.known[p] = true
        new = true
        feed(p).subs.portfolio = redraw_portfolios
      end
    end
    if new then
      redraw_portfolios()
    end
  end
  local function watch_home()
    if hub.event or not uv.fs_stat(log.home()) then
      return
    end
    local ev = uv.new_fs_event()
    if ev and ev:start(log.home(), {}, vim.schedule_wrap(function()
      vim.defer_fn(rescan, 100)
    end)) then
      hub.event = ev
    end
  end
  watch_home()
  hub.timer = uv.new_timer()
  hub.timer:start(M.config.poll_ms, M.config.poll_ms,
    vim.schedule_wrap(function()
      watch_home()
      rescan()
    end))
  rescan()
end

local function portfolio_rows()
  local waiting, tasks = {}, {}
  local running, nwait = 0, 0
  for _, p in ipairs(log.projects()) do
    local st = feed(p).st
    for sid, ss in pairs(st.sessions) do
      if ss.state == 'waiting' then
        nwait = nwait + 1
        local t = model.current(st, { session = sid })
        waiting[#waiting + 1] = {
          p = p,
          at = ss.last_at or 0,
          text = 'session ' .. sid:sub(1, 8) .. ': '
            .. (ss.waiting_msg or 'waiting'),
          task = t and t.id,
        }
      end
    end
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      local c = model.counts(t)
      if t.status == 'open' then
        running = running + c.running
        nwait = nwait + c.waiting
        for _, nid in ipairs(t.order) do
          local n = t.nodes[nid]
          if n.status == 'waiting' then
            waiting[#waiting + 1] = {
              p = p,
              at = n.updated or t.updated,
              text = nid .. ' ' .. n.title .. '  (' .. t.title .. ')',
              task = t.id,
              step = nid,
            }
          end
        end
      end
      tasks[#tasks + 1] = { p = p, t = t, c = c }
    end
  end
  table.sort(waiting, function(a, b)
    return a.at > b.at
  end)
  -- A finished task (every step through) sits with the done ones, as
  -- one marked done does.
  local function live(t)
    return t.status == 'open'
      and (#t.order == 0 or not model.finished(t))
  end
  table.sort(tasks, function(a, b)
    local oa, ob = live(a.t), live(b.t)
    if oa ~= ob then
      return oa
    end
    return (a.t.updated or 0) > (b.t.updated or 0)
  end)
  return waiting, tasks, running, nwait
end

local ALL_HELP = ' ↵ open  m mark  S stack marked (or all open)'
  .. '  ⌫ back  ⇥ fwd  ? keys  q close'

local function draw_portfolio(pv)
  if not api.nvim_buf_is_valid(pv.buf) then
    return
  end
  local waiting, tasks, running, nwait = portfolio_rows()
  local L, spans, go = {}, {}, {}
  local function add(text, g, target)
    L[#L + 1] = text
    if g then
      spans[#L] = { { s = 0, e = #text, g = g } }
    end
    go[#L] = target
  end
  add(string.format(' orch · all projects   ◉%d !%d', running, nwait),
    'OrchHeader')
  if #waiting > 0 then
    add('')
    add(' waiting on you', 'OrchWaiting')
    for _, w in ipairs(waiting) do
      add(' ! ' .. fit(w.p, 14) .. ' ' .. w.text, nil,
        { p = w.p, task = w.task, step = w.step })
      spans[#L] = { { s = 1, e = 2, g = 'OrchWaiting' } }
    end
  end
  add('')
  add(string.format(' %-14s %s %s', 'PROJECT', fit('TASK', 28), 'STEPS'),
    'OrchDim')
  for _, r in ipairs(tasks) do
    local t, c = r.t, r.c
    local line = (marks[r.p .. '\t' .. t.id] and '*' or ' ')
      .. fit(r.p, 14) .. ' ' .. fit(t.title, 28) .. ' '
    local sp = {}
    local shown = 0
    for _, nid in ipairs(t.order) do
      local st = model.shown_status(t.nodes[nid])
      if GLYPH[st] then
        shown = shown + 1
        if shown > STRIP_MAX then
          line = line .. '…'
          break
        end
        sp[#sp + 1] = { s = #line, e = #line + #GLYPH[st], g = GLYPH_HL[st] }
        line = line .. GLYPH[st]
      end
    end
    local fin = not model.is_open(t) and model.finished(t)
    if fin then
      sp[#sp + 1] = { s = #line, e = #line + #'◆', g = 'OrchEnd' }
      line = line .. '◆'
      shown = shown + 1
    end
    line = line .. string.rep(' ', math.max(1, STRIP_MAX + 2 - shown))
      .. c.done .. '/' .. c.total
      .. (c.running > 0 and ('  ◉' .. c.running) or '')
      .. (c.waiting > 0 and ('  !' .. c.waiting) or '')
      .. (fin and '  done' or '')
    if fin then
      sp = { { s = 0, e = #line, g = 'OrchDim' } }
    end
    add(line, nil, { p = r.p, task = t.id })
    spans[#L] = sp
  end
  if #tasks == 0 then
    add(' No orch tasks yet. Start one: orch task new "<title>"'
      .. ' --purpose "<goal; in; out>"', 'OrchDim')
  end
  pv.body_end = #L
  add(string.rep('─', 60), 'OrchRule')
  add('', 'OrchDim')
  add(ALL_HELP, 'OrchDim')
  local cur = pv.go and pv.go[api.nvim_win_get_cursor(
    vim.fn.bufwinid(pv.buf) ~= -1 and vim.fn.bufwinid(pv.buf) or 0)[1]]
  pv.go = go
  vim.bo[pv.buf].modifiable = true
  api.nvim_buf_set_lines(pv.buf, 0, -1, false, L)
  vim.bo[pv.buf].modifiable = false
  api.nvim_buf_clear_namespace(pv.buf, ns, 0, -1)
  for i, sp in pairs(spans) do
    for _, x in ipairs(sp) do
      if x.e > x.s then
        api.nvim_buf_set_extmark(pv.buf, ns, i - 1, x.s, {
          end_col = x.e,
          hl_group = x.g,
          priority = 100,
        })
      end
    end
  end
  local win = vim.fn.bufwinid(pv.buf)
  if win ~= -1 then
    local line
    for i, g in pairs(go) do
      if cur and g.p == cur.p and g.task == cur.task and g.step == cur.step
      then
        line = i
        break
      end
    end
    if not line then
      for i = 1, #L do
        if go[i] then
          line = i
          break
        end
      end
    end
    if line then
      pcall(api.nvim_win_set_cursor, win, { line, 1 })
    end
  end
  pv.hover()
end

-- :Orch all (and :Orch tasks): the portfolio in the graph split.
function M.all()
  set_highlights()
  start_hub()
  local win = graph_window()
  remember(win)
  local buf = scratch('orch://all')
  api.nvim_win_set_buf(win, buf)
  setup_win(win)
  local pv = { buf = buf }
  portfolios[buf] = pv
  local pending = false
  function pv.changed()
    if pending then
      return
    end
    pending = true
    vim.defer_fn(function()
      pending = false
      draw_portfolio(pv)
    end, 50)
  end
  -- The footer names the full path of the project under the cursor.
  function pv.hover()
    local w = vim.fn.bufwinid(buf)
    if w == -1 or not pv.body_end then
      return
    end
    local g = pv.go[api.nvim_win_get_cursor(w)[1]]
    local text = ''
    if g then
      text = ' ' .. g.p .. ' · ' .. (log.root_of(g.p) or 'path not recorded')
    end
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, pv.body_end + 1, pv.body_end + 2, false,
      { text })
    vim.bo[buf].modifiable = false
  end
  local o = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set('n', '<CR>', function()
    local g = pv.go[api.nvim_win_get_cursor(0)[1]]
    if g then
      M.open(g.task, g.p, g.step)
    end
  end, o)
  vim.keymap.set('n', 'q', '<cmd>close<cr>', o)
  vim.keymap.set('n', 'r', function()
    draw_portfolio(pv)
  end, o)
  vim.keymap.set('n', 'm', function()
    local g = pv.go[api.nvim_win_get_cursor(0)[1]]
    if g and g.task then
      local key = g.p .. '\t' .. g.task
      marks[key] = not marks[key] or nil
      draw_portfolio(pv)
    end
  end, o)
  vim.keymap.set('n', 'S', function()
    M.stack()
  end, o)
  vim.keymap.set('n', '?', function()
    M.legend()
  end, o)
  M.map_history(buf)
  api.nvim_create_autocmd('CursorMoved', {
    buffer = buf,
    callback = function()
      pv.hover()
    end,
  })
  api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      portfolios[buf] = nil
    end,
  })
  draw_portfolio(pv)
  record(win, buf)
  return pv
end

M.tasks = M.all

-- Stack: several graphs in one window ----------------------------------

local STACK_HELP = ' j/k step  z done  za/↵ fold  zM/zR all  J/K edge'
  .. '  ↵ detail'
  .. '  y/Y mention  o files  ⌫ back  ? keys'

-- The marked tasks, else every open one: waiting first, then running,
-- then by last activity.
local function stack_items()
  local items = {}
  local any = next(marks) ~= nil
  for _, p in ipairs(log.projects()) do
    local st = feed(p).st
    for _, id in ipairs(st.task_order) do
      local t = st.tasks[id]
      local key = p .. '\t' .. id
      if (any and marks[key]) or (not any and t.status == 'open') then
        items[#items + 1] = { p = p, t = t, c = model.counts(t), key = key }
      end
    end
  end
  local function rank(it)
    return it.c.waiting > 0 and 0 or (it.c.running > 0 and 1 or 2)
  end
  table.sort(items, function(a, b)
    if rank(a) ~= rank(b) then
      return rank(a) < rank(b)
    end
    return (a.t.updated or 0) > (b.t.updated or 0)
  end)
  return items
end

-- The buffer line of a selection { key, node }: the node's, else its
-- task's header.
local function stack_line(sv, sel)
  for _, it in ipairs(sel and sv.items or {}) do
    if it.key == sel.key then
      return sel.node and it.node_line[sel.node] or it.h
    end
  end
end

local function stack_mark(sv)
  api.nvim_buf_clear_namespace(sv.buf, ns_sel, 0, -1)
  local l = stack_line(sv, sv.sel)
  if not l then
    return
  end
  local row = sv.rows[l]
  local it = sv.items[row.item]
  local body
  if row.node then
    mark_selection(sv.buf, row.node, it)
    body = detail_lines(it.t, it.t.nodes[row.node])
  else
    api.nvim_buf_set_extmark(sv.buf, ns_sel, l - 1, 0, {
      line_hl_group = 'OrchSel',
      priority = 150,
    })
    body = {
      ' ' .. it.p .. ' · ' .. (log.root_of(it.p) or 'path not recorded'),
      ' task ' .. it.t.id .. (sv.collapsed[it.key] and ' · folded' or ''),
    }
    if it.t.purpose then
      body[#body + 1] = ' ' .. it.t.purpose
    end
  end
  write_footer(sv.buf, sv.graph_end, body, STACK_HELP)
end

local function stack_select(sv, l)
  local row = sv.rows[l]
  sv.sel = { key = sv.items[row.item].key, node = row.node }
  stack_mark(sv)
  local win = vim.fn.bufwinid(sv.buf)
  if win ~= -1 then
    pcall(api.nvim_win_set_cursor, win, { l, 1 })
  end
end

local stack_apply_folds

function draw_stack(sv)
  if not api.nvim_buf_is_valid(sv.buf) then
    return
  end
  local win = vim.fn.bufwinid(sv.buf)
  local fw = win ~= -1 and api.nvim_win_get_width(win) or nil
  local L, spans, rows = {}, {}, {}
  sv.items = stack_items()
  for i, it in ipairs(sv.items) do
    if i > 1 then
      L[#L + 1] = ''
    end
    local r = render.render(it.t, {
      now = os.time(),
      title_width = M.config.title_width,
      fill_width = fw,
    })
    it.r = r
    -- The header, with a fold mark; the rule under it is dropped.
    local mk = sv.collapsed[it.key] and '▸ ' or '▾ '
    it.h = #L + 1
    L[it.h] = mk .. r.lines[1]
    spans[it.h] = { { s = 0, e = #mk, g = 'dim' } }
    for _, s in ipairs(r.spans[1]) do
      table.insert(spans[it.h], { s = s.s + #mk, e = s.e + #mk, g = s.g })
    end
    rows[it.h] = { item = i }
    it.node_line, it.edges = {}, {}
    if not sv.collapsed[it.key] then
      local off = it.h - r.first + 1
      it.off = off
      for l = r.first, #r.lines do
        L[off + l] = r.lines[l]
        spans[off + l] = r.spans[l]
        local row = r.rows[l]
        if row and row.node then
          rows[off + l] = { item = i, node = row.node }
          it.node_line[row.node] = off + l
        end
      end
      for _, e in ipairs(r.edges) do
        local cells = {}
        for _, c in ipairs(e.cells) do
          cells[#cells + 1] = { line = c.line + off, s = c.s, e = c.e }
        end
        it.edges[#it.edges + 1] = { from = e.from, to = e.to, cells = cells }
      end
    end
  end
  if #sv.items == 0 then
    L[1] = ' No open orch tasks.'
  end
  sv.rows, sv.graph_end = rows, #L
  if not stack_line(sv, sv.sel) and sv.items[1] then
    local it = sv.items[1]
    sv.sel = { key = it.key }
    for _, id in ipairs(it.t.order) do
      local s = it.t.nodes[id].status
      if (s == 'running' or s == 'waiting') and it.node_line[id] then
        sv.sel.node = id
        break
      end
    end
  end
  vim.bo[sv.buf].modifiable = true
  api.nvim_buf_set_lines(sv.buf, 0, -1, false, L)
  vim.bo[sv.buf].modifiable = false
  api.nvim_buf_clear_namespace(sv.buf, ns, 0, -1)
  apply_spans(sv.buf, spans, 0)
  stack_apply_folds(sv)
end

-- The nearest row to the selection that no fold hides, downward first.
local function stack_reveal(sv)
  local at = stack_line(sv, sv.sel)
  if not at then
    return
  end
  for _, dir in ipairs({ 1, -1 }) do
    local l = at
    while l >= 1 and l <= sv.graph_end do
      if sv.rows[l] and visible(sv, l) then
        return stack_select(sv, l)
      end
      l = l + dir
    end
  end
end

-- Each item's done runs, folded where z turned it on.
function stack_apply_folds(sv)
  local ranges = {}
  for _, it in ipairs(sv.items) do
    if sv.done_folded[it.key] and it.off then
      for _, rg in ipairs(done_runs(it.t, it.r, #it.r.lines)) do
        ranges[#ranges + 1] = { rg[1] + it.off, rg[2] + it.off }
      end
    end
  end
  set_folds(sv.buf, ranges)
  stack_reveal(sv)
end

local function stack_move(sv, dir)
  local l = (stack_line(sv, sv.sel) or 0) + dir
  while l >= 1 and l <= sv.graph_end do
    if sv.rows[l] and visible(sv, l) then
      return stack_select(sv, l)
    end
    l = l + dir
  end
end

local function stack_done_fold(sv)
  if sv.sel then
    local key = sv.sel.key
    sv.done_folded[key] = not sv.done_folded[key] or nil
    stack_apply_folds(sv)
  end
end

-- A view of the node under the cursor, for the single-graph actions.
local function stack_target(sv)
  local l = stack_line(sv, sv.sel)
  local row = l and sv.rows[l]
  if not row or not row.node then
    return
  end
  local it = sv.items[row.item]
  return { buf = sv.buf, project = it.p, task = it.t.id, sel = row.node }, it
end

local function stack_fold(sv, all, closed)
  if all then
    for _, it in ipairs(sv.items) do
      sv.collapsed[it.key] = closed or nil
    end
    if closed and sv.sel then
      sv.sel.node = nil
    end
  elseif sv.sel then
    local key = sv.sel.key
    sv.collapsed[key] = not sv.collapsed[key] or nil
    sv.sel = { key = key }
  end
  draw_stack(sv)
end

local function map_stack(sv)
  local o = { buffer = sv.buf, nowait = true, silent = true }
  local function k(lhs, fn)
    vim.keymap.set('n', lhs, fn, o)
  end
  local function on_node(fn)
    return function()
      local v, it = stack_target(sv)
      if v then
        fn(v, it)
      end
    end
  end
  k('j', function()
    stack_move(sv, 1)
  end)
  k('k', function()
    stack_move(sv, -1)
  end)
  for lhs, down in pairs({ J = true, K = false }) do
    k(lhs, on_node(function(v, it)
      local id = follow_pick(it.t, v.sel, it.node_line, down)
      if id then
        stack_select(sv, it.node_line[id])
      end
    end))
  end
  k('<CR>', function()
    local v = stack_target(sv)
    if v then
      M.detail(v)
    else
      stack_fold(sv)
    end
  end)
  -- Without nowait: z alone waits 'timeoutlen' for za / zM / zR, so
  -- those stay exact; a nowait z would fire first and shadow them.
  local zo = { buffer = sv.buf, silent = true }
  vim.keymap.set('n', 'z', function()
    stack_done_fold(sv)
  end, zo)
  vim.keymap.set('n', 'za', function()
    stack_fold(sv)
  end, zo)
  vim.keymap.set('n', 'zM', function()
    stack_fold(sv, true, true)
  end, zo)
  vim.keymap.set('n', 'zR', function()
    stack_fold(sv, true, false)
  end, zo)
  k('y', on_node(function(v)
    M.mention(v)
  end))
  k('Y', function()
    local l = stack_line(sv, sv.sel)
    local it = l and sv.items[sv.rows[l].item]
    if it then
      M.mention({ project = it.p, task = it.t.id }, true)
    end
  end)
  k('o', on_node(function(v)
    M.open_files(v)
  end))
  k('t', M.all)
  k('r', function()
    draw_stack(sv)
  end)
  k('?', M.legend)
  k('q', '<cmd>close<cr>')
  M.map_history(sv.buf)
end

-- :Orch stack. e: a history entry, to restore its folds and selection.
function M.stack(e)
  set_highlights()
  start_hub()
  local win = graph_window()
  remember(win)
  local buf = scratch('orch://stack')
  api.nvim_win_set_buf(win, buf)
  setup_win(win)
  local sv = {
    buf = buf,
    collapsed = e and e.collapsed or {},
    done_folded = e and e.done_folded or {},
    sel = e and e.sel,
  }
  stacks[buf] = sv
  local pending = false
  function sv.changed()
    if pending then
      return
    end
    pending = true
    vim.defer_fn(function()
      pending = false
      draw_stack(sv)
    end, 50)
  end
  map_stack(sv)
  local tick = uv.new_timer()
  tick:start(M.config.tick_ms, M.config.tick_ms,
    vim.schedule_wrap(function()
      draw_stack(sv)
    end))
  api.nvim_create_autocmd('CursorMoved', {
    buffer = buf,
    callback = function()
      local l = api.nvim_win_get_cursor(0)[1]
      if sv.rows and sv.rows[l] and l ~= stack_line(sv, sv.sel) then
        sv.sel = { key = sv.items[sv.rows[l].item].key, node = sv.rows[l].node }
        stack_mark(sv)
      end
    end,
  })
  api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      tick:stop()
      tick:close()
      stacks[buf] = nil
    end,
  })
  draw_stack(sv)
  record(win, buf)
  return sv
end

function M.stack_view(buf)
  return stacks[buf or api.nvim_get_current_buf()]
end

-- Statusline -------------------------------------------------------------

local status_cache = {}

function M.status(project)
  project = project or log.project_for(vim.fn.getcwd())
  local c = status_cache[project]
  if c then
    return c
  end
  local f = feed(project)
  local function compute()
    local running, waiting = 0, 0
    for _, id in ipairs(f.st.task_order) do
      local t = f.st.tasks[id]
      if t.status == 'open' then
        local k = model.counts(t)
        running = running + k.running
        waiting = waiting + k.waiting
      end
    end
    for _, s in pairs(f.st.sessions) do
      if s.state == 'waiting' then
        waiting = waiting + 1
      end
    end
    local t = model.current(f.st)
    if not t then
      return ''
    end
    local k = model.counts(t)
    return string.format('◉%d !%d %d/%d', running, waiting, k.done, k.total)
  end
  status_cache[project] = compute()
  f.subs['status'] = function()
    status_cache[project] = compute()
  end
  return status_cache[project]
end

-- For lualine: sections = { lualine_x = { require('orch').lualine } }
function M.lualine()
  return M.status()
end

function M.view(buf)
  return view_of(buf)
end

function M.setup(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
  set_highlights()
end

function M.command(args)
  local a = vim.trim(args or '')
  local word, rest = a:match('^(%S+)%s*(.*)$')
  if word == 'init' or word == 'uninit' or word == 'doctor' then
    return require('orch.install').nvim(word, rest)
  end
  if a == 'all' or a == 'tasks' then
    return M.all()
  elseif a == 'stack' then
    return M.stack()
  end
  return M.open(a ~= '' and a or nil)
end

function M.complete()
  local out = { 'all', 'stack', 'init', 'uninit', 'doctor' }
  local st = feed(log.project_for(vim.fn.getcwd())).st
  for _, id in ipairs(st.task_order) do
    out[#out + 1] = id
  end
  return out
end

return M
