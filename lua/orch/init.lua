-- orch.nvim: the task graph in a right split, live from the event log.
local log = require('orch.log')
local model = require('orch.model')
local render = require('orch.render')

local uv = vim.uv or vim.loop
local api = vim.api

local M = {}

M.config = {
  -- nil: 45% of the screen, at least 80 columns.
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

local views = {}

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

local HELP = ' j/k step  J/K child/parent  ↵ detail  c/x/s note  a answer'
  .. '  o files  z fold  ⌫ all projects  q close'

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

local function highlight_selection(v)
  local buf = v.buf
  api.nvim_buf_clear_namespace(buf, ns_sel, 0, -1)
  local t = cur_task(v)
  if not t or not v.sel or not t.nodes[v.sel] then
    return
  end
  local n = t.nodes[v.sel]
  local line = v.r.node_line[v.sel]
  if line then
    api.nvim_buf_set_extmark(buf, ns_sel, line - 1, 0, {
      line_hl_group = 'OrchSel',
      priority = 150,
    })
  end
  local function mark_node(id)
    local l = v.r.node_line[id]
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
  for _, e in ipairs(v.r.edges) do
    if e.from == v.sel or e.to == v.sel then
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
      mark_node(e.from == v.sel and e.to or e.from)
    end
  end
  -- Footer: the selected step's summary.
  local foot = { string.rep('─', 60) }
  vim.list_extend(foot, detail_lines(t, n))
  foot[#foot + 1] = string.rep('─', 60)
  foot[#foot + 1] = HELP
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, v.graph_end, -1, false, foot)
  vim.bo[buf].modifiable = false
  for i = 0, #foot - 1 do
    local l = v.graph_end + i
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

local function fold_ranges(v)
  local t = cur_task(v)
  local ranges = {}
  local start, last_node, nodes, done = nil, nil, 0, 0
  local function close()
    if start and last_node and nodes >= 2 and done > 0 then
      ranges[#ranges + 1] = { start, last_node }
    end
    start, last_node, nodes, done = nil, nil, 0, 0
  end
  for l = v.r.first, v.graph_end do
    local r = v.r.rows[l]
    if r and r.node then
      local s = t.nodes[r.node].status
      if s == 'done' or s == 'dropped' then
        start = start or l
        last_node = l
        nodes = nodes + 1
        done = done + (s == 'done' and 1 or 0)
      else
        close()
      end
    elseif not r then
      close()
    end
  end
  close()
  return ranges
end

local function apply_folds(v)
  local win = vim.fn.bufwinid(v.buf)
  if win == -1 then
    return
  end
  api.nvim_win_call(win, function()
    vim.cmd('silent! normal! zE')
    if v.folded then
      for _, rg in ipairs(fold_ranges(v)) do
        vim.cmd(string.format('%d,%dfold', rg[1], rg[2]))
      end
    end
  end)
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
      ' Start one: orch task new "<title>"',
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
local function follow(v, down)
  local t = cur_task(v)
  if not t or not v.sel then
    return
  end
  local n = t.nodes[v.sel]
  local list = {}
  for _, id in ipairs(down and n.children or n.parents) do
    if v.r.node_line[id] then
      list[#list + 1] = id
    end
  end
  if #list == 0 then
    return
  end
  table.sort(list, function(a, b)
    local la, lb = v.r.node_line[a], v.r.node_line[b]
    if down then
      return la < lb
    end
    return la > lb
  end)
  select(v, list[1])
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

function M.detail(v)
  v = v or view_of()
  local t = cur_task(v)
  local n = t and v.sel and t.nodes[v.sel]
  if not n then
    return
  end
  local L = {}
  local function add(k, val)
    if val and val ~= '' then
      L[#L + 1] = string.format('%-9s %s', k, val)
    end
  end
  add('project', v.project .. ' · ' .. (log.root_of(v.project) or '?'))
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
  if #n.notes > 0 then
    L[#L + 1] = ''
    L[#L + 1] = 'notes'
    for _, note in ipairs(n.notes) do
      L[#L + 1] = string.format(
        '  %s %s %s%s',
        os.date('%H:%M', note.at),
        note.type,
        note.text,
        note.delivered and ' (delivered)' or ''
      )
    end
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

local function input(title, cb)
  local buf, win = float({ '' }, { title = title, width = 56, height = 3 })
  vim.bo[buf].buftype = 'nofile'
  local done = false
  local function submit()
    if done then
      return
    end
    done = true
    local text = vim.trim(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), ' '))
    vim.cmd('stopinsert')
    api.nvim_win_close(win, true)
    if text ~= '' then
      cb(text)
    end
  end
  local function cancel()
    done = true
    vim.cmd('stopinsert')
    api.nvim_win_close(win, true)
  end
  vim.keymap.set({ 'i', 'n' }, '<CR>', submit, { buffer = buf })
  vim.keymap.set('n', '<Esc>', cancel, { buffer = buf })
  vim.keymap.set('n', 'q', cancel, { buffer = buf })
  vim.cmd('startinsert')
  return buf, win
end

local TYPE_TITLE = {
  comment = ' comment on ',
  concern = ' concern on ',
  suggest = ' suggest on ',
}

function M.note(v, typ, text)
  v = v or view_of()
  local t = cur_task(v)
  if not t or not v.sel then
    return
  end
  local step = v.sel
  local function save(s)
    log.append(v.project, {
      t = 'note',
      note = log.new_id('n'),
      task = t.id,
      step = step,
      type = typ,
      text = s,
      by = 'human',
      session = t.nodes[step].session or t.session,
    })
    feeds[v.project].changed()
  end
  if text then
    return save(text)
  end
  return input(TYPE_TITLE[typ] .. step .. ' ', save)
end

function M.answer(v, choice)
  v = v or view_of()
  local t = cur_task(v)
  if not t or not v.sel then
    return
  end
  local d = t.nodes[v.sel]
  if d.origin == 'option' then
    d = t.nodes[d.parents[1]]
  end
  local opts = {}
  for _, c in ipairs(d and d.children or {}) do
    local cn = t.nodes[c]
    if cn and cn.status == 'option' then
      opts[#opts + 1] = cn
    end
  end
  if #opts == 0 then
    vim.notify('orch: no open decision on this step', vim.log.levels.WARN)
    return
  end
  local function decide(o)
    if not o then
      return
    end
    log.append(v.project, {
      t = 'decide',
      task = t.id,
      id = d.id,
      option = o.id,
      note = log.new_id('d'),
      to = d.session or t.session,
      by = 'human',
    })
    feeds[v.project].changed()
  end
  if choice then
    return decide(opts[choice])
  end
  vim.ui.select(opts, {
    prompt = d.title,
    format_item = function(o)
      return o.title .. (o.recommended and '  (recommended)' or '')
        .. (o.scope and (' · ' .. o.scope) or '')
    end,
  }, decide)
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
  for l = vim.v.foldstart, vim.v.foldend do
    local r = v and v.r.rows[l]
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
  k('n', 'c', function()
    M.note(v, 'comment')
  end, o)
  k('n', 'x', function()
    M.note(v, 'concern')
  end, o)
  k('n', 's', function()
    M.note(v, 'suggest')
  end, o)
  k('n', 'a', function()
    M.answer(v)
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
  k('n', '<BS>', function()
    M.all()
  end, o)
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
  '',
  ' Lines',
  '  │ ─      a path          ├─┬─╮   fork: steps run in parallel',
  '  ├───╯    join: waits for every path above it',
  '  ┆ ┄      option of a decision, not chosen yet',
  '',
  ' Kind of work',
  '  PLAN  planning, deciding      DOCS  documenting',
  '  CHG   changes existing code   EXT   extends existing code',
  '  NEW   new code or module      TEST  proving it runs',
  '',
  ' Keys',
  '  j/k  step     J/K  follow edge down / up     ↵  details',
  '  c  comment   x  concern   s  suggest   a  answer a decision',
  '  o  open touched files   z  fold done   t/⌫  all tasks',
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
end

api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
  group = api.nvim_create_augroup('orch_resize', { clear = true }),
  callback = function()
    vim.schedule(redraw_visible)
  end,
})

local portfolios = {}

local function graph_window()
  for _, set in ipairs({ views, portfolios }) do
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
    or math.max(80, math.floor(vim.o.columns * 0.45)))
  return win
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

local function setup_win(win)
  local wo = vim.wo[win]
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
}
local GLYPH_HL = {
  done = 'OrchDone',
  running = 'OrchRunning',
  planned = 'OrchPlanned',
  waiting = 'OrchWaiting',
  found = 'OrchFound',
  added = 'OrchAdded',
}
local STRIP_MAX = 16

local function fit(s, w)
  if api.nvim_strwidth(s) > w then
    s = vim.fn.strcharpart(s, 0, w - 1) .. '…'
  end
  return s .. string.rep(' ', w - api.nvim_strwidth(s))
end

local function redraw_portfolios()
  for _, pv in pairs(portfolios) do
    pv.changed()
  end
end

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
  table.sort(tasks, function(a, b)
    local oa, ob = a.t.status == 'open', b.t.status == 'open'
    if oa ~= ob then
      return oa
    end
    return (a.t.updated or 0) > (b.t.updated or 0)
  end)
  return waiting, tasks, running, nwait
end

local ALL_HELP = ' ↵ open  q close  (⌫ in a graph comes back here)'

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
    local line = ' ' .. fit(r.p, 14) .. ' ' .. fit(t.title, 28) .. ' '
    local sp = {}
    local shown = 0
    for _, nid in ipairs(t.order) do
      local st = t.nodes[nid].status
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
    line = line .. string.rep(' ', math.max(1, STRIP_MAX + 2 - shown))
      .. c.done .. '/' .. c.total
      .. (c.running > 0 and ('  ◉' .. c.running) or '')
      .. (c.waiting > 0 and ('  !' .. c.waiting) or '')
      .. (t.status == 'done' and '  done' or '')
    if t.status == 'done' then
      sp = { { s = 0, e = #line, g = 'OrchDim' } }
    end
    add(line, nil, { p = r.p, task = t.id })
    spans[#L] = sp
  end
  if #tasks == 0 then
    add(' No orch tasks yet. Start one: orch task new "<title>"', 'OrchDim')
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
  return pv
end

M.tasks = M.all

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
  elseif a:match('^note') then
    local v = view_of()
    if v then
      return M.note(v, 'comment')
    end
    vim.notify('orch: run :Orch note from the graph', vim.log.levels.WARN)
    return
  end
  return M.open(a ~= '' and a or nil)
end

function M.complete()
  local out = { 'all', 'init', 'uninit', 'doctor' }
  local st = feed(log.project_for(vim.fn.getcwd())).st
  for _, id in ipairs(st.task_order) do
    out[#out + 1] = id
  end
  return out
end

return M
