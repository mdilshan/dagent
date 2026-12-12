-- Turns a task's layout into text lines with highlight spans. Shared by
-- `orch show` (ANSI) and the Neovim plugin (extmarks). Byte offsets in
-- spans and edge cells are 0-based, end-exclusive.
local layout = require('orch.layout')
local model = require('orch.model')

local M = {}

M.KIND_ABBR = {
  PLAN = 'PLAN',
  DOCS = 'DOCS',
  CHANGE = 'CHG',
  EXTEND = 'EXT',
  NEW = 'NEW',
  TEST = 'TEST',
}

local function width(s)
  return vim.api.nvim_strwidth(s)
end

local function fit(s, w)
  if width(s) > w then
    local out = ''
    local n = vim.fn.strchars(s)
    for i = 0, n - 1 do
      local ch = vim.fn.strcharpart(s, i, 1)
      if width(out .. ch) > w - 1 then
        break
      end
      out = out .. ch
    end
    s = out .. '…'
  end
  return s .. string.rep(' ', w - width(s))
end

-- s cut to w display cells with an ellipsis, no padding.
function M.clip(s, w)
  s = s:gsub('%s+', ' ')
  if width(s) <= w then
    return s
  end
  return (fit(s, w):gsub('%s+$', ''))
end

function M.ago(secs)
  secs = math.max(0, secs or 0)
  if secs < 60 then
    return secs .. 's'
  elseif secs < 3600 then
    return math.floor(secs / 60) .. 'm'
  elseif secs < 86400 then
    return math.floor(secs / 3600) .. 'h'
  end
  return math.floor(secs / 86400) .. 'd'
end

-- A duration in its two largest units: 1d 3h, 2h 5m, 7m, 40s.
function M.span(secs)
  secs = math.max(0, math.floor(secs or 0))
  local d, h = math.floor(secs / 86400), math.floor(secs % 86400 / 3600)
  local m = math.floor(secs % 3600 / 60)
  if d > 0 then
    return d .. 'd' .. (h > 0 and (' ' .. h .. 'h') or '')
  elseif h > 0 then
    return h .. 'h' .. (m > 0 and (' ' .. m .. 'm') or '')
  elseif m > 0 then
    return m .. 'm'
  end
  return secs .. 's'
end

function M.date(at)
  return os.date('%m-%d %H:%M', at)
end

-- The end node's text: end · done 12-12 14:20 · 12 steps · 1d 3h
function M.end_label(fin)
  return 'end · done ' .. M.date(fin.at) .. ' · ' .. fin.steps
    .. (fin.steps == 1 and ' step' or ' steps') .. ' · ' .. M.span(fin.took)
end

function M.label(n)
  if n.origin == 'found' then
    return 'Found: ' .. n.title
  elseif n.origin == 'added' then
    return 'Added: ' .. n.title
  elseif n.origin == 'option' then
    if n.status == 'reversed' then
      return n.title .. ' ↺'
    end
    return n.title .. (n.recommended and ' ★' or '')
  elseif n.status == 'dropped' then
    return n.title
  end
  return n.id .. ' ' .. n.title
end

local function info(n, now)
  local s = n.status
  if s == 'running' then
    local t = 'running ' .. M.ago(now - (n.started or now))
    if n.agent then
      t = t .. ' · ' .. n.agent
    end
    return t, 'running'
  elseif s == 'waiting' then
    return ' WAITING ', 'badge'
  elseif s == 'dropped' then
    return n.reason == 'not chosen' and 'not chosen' or 'dropped', 'dim'
  elseif s == 'found' then
    return #n.children == 0 and 'parked · ends here' or 'found', 'found'
  elseif s == 'added' then
    return 'added', 'added'
  elseif s == 'option' then
    return n.recommended and 'recommended' or '', 'dim'
  elseif s == 'reversed' or s == 'reverted' then
    return s .. (n.reason and (' · ' .. n.reason) or ''), 'reversed'
  elseif s == 'done' then
    if n.agent then
      return n.agent, 'dim'
    elseif n.started and n.finished then
      return M.ago(n.finished - n.started), 'dim'
    end
    return '', 'dim'
  end
  if n.chosen then
    return 'chosen', 'option'
  end
  return n.agent or '', 'dim'
end

local function title_group(n, gone)
  if n.status == 'reverted' then
    return 'reverted'
  elseif n.status == 'reversed' or gone then
    return 'reversed'
  elseif n.origin == 'found' and n.status ~= 'done' then
    return 'found'
  elseif n.origin == 'added' and n.status ~= 'done' then
    return 'added'
  elseif n.origin == 'option' then
    if n.status == 'dropped' then
      return 'dim'
    end
    return (n.recommended or n.chosen) and 'added' or 'dim'
  elseif n.status == 'running' then
    return 'title_hi'
  elseif n.status == 'done' or n.status == 'waiting' then
    return 'title'
  end
  return 'dim'
end

local EDGE_GROUP = {
  edge = 'edge',
  option = 'edge_option',
  found = 'edge_found',
  added = 'edge_added',
  ['end'] = 'edge',
}

function M.render(task, opts)
  opts = opts or {}
  local now = opts.now or os.time()
  local tw = opts.title_width or 30
  local lay = layout.layout(task)
  local gw = math.max(lay.width + 3, 4)
  -- Fill the window: the title column takes what the graph lanes, the
  -- kind column and the status column leave.
  -- Never wider than the longest label needs, so the kind and status
  -- columns stay next to the words they describe.
  if opts.fill_width then
    local longest = 0
    for id, n in pairs(task.nodes or {}) do
      longest = math.max(longest,
        width(tostring(id) .. ' ' .. tostring(n.title or '')))
    end
    tw = math.max(tw, math.min(longest + 2,
      opts.fill_width - 1 - gw - 8 - 26))
  end
  local lines, spans, rows = {}, {}, {}
  local node_line = {}

  local function push(text, sp)
    lines[#lines + 1] = text
    spans[#lines] = sp or {}
    return #lines
  end

  if opts.header ~= false then
    local c = model.counts(task)
    local left = (task.project or '') .. ' ▸ ' .. task.title
    local right = string.format('%d/%d', c.done, c.total)
    local tail = {}
    if c.running > 0 then
      tail[#tail + 1] = { '◉' .. c.running, 'running' }
    end
    if c.waiting > 0 then
      tail[#tail + 1] = { '!' .. c.waiting, 'waiting' }
    end
    local total = 1 + gw + tw + 8 + 12
    local text = left
    local pad = math.max(2, total - width(left) - #right)
    text = text .. string.rep(' ', pad) .. right
    local sp = {
      { s = 0, e = #(task.project or '') + 4, g = 'dim' },
      { s = #(task.project or '') + 4, e = #left, g = 'header' },
      { s = #text - #right, e = #text, g = 'dim' },
    }
    for _, t in ipairs(tail) do
      text = text .. '  '
      sp[#sp + 1] = { s = #text, e = #text + #t[1], g = t[2] }
      text = text .. t[1]
    end
    push(text, sp)
    if task.purpose and task.purpose ~= '' then
      local pl = ' ' .. M.clip(task.purpose, total - 1)
      push(pl, { { s = 0, e = #pl, g = 'dim' } })
    end
    push(string.rep('─', total), { { s = 0, e = #string.rep('─', total), g = 'rule' } })
  end
  local first = #lines

  local cell_byte = {}
  for ri, row in ipairs(lay.rows) do
    local text = ' '
    local sp = {}
    local offs = {}
    for ci, c in ipairs(row.cells) do
      offs[ci] = #text
      local g
      if row.kind == 'end' and ci == 2 * row.col - 1 then
        g = 'end'
      elseif row.kind == 'node' and ci == 2 * row.col - 1 then
        g = lay.pending[row.node] and 'pending'
          or (lay.reversed[row.node] and 'reversed')
          or task.nodes[row.node].status
      elseif c.edges[1] then
        g = EDGE_GROUP[c.edges[1].style]
      else
        g = 'edge'
      end
      text = text .. c.ch
      if c.ch ~= ' ' then
        local last = sp[#sp]
        if last and last.g == g and last.e == offs[ci] then
          last.e = #text
        else
          sp[#sp + 1] = { s = offs[ci], e = #text, g = g }
        end
      end
    end
    cell_byte[ri] = offs
    local cells_w = #row.cells
    text = text .. string.rep(' ', gw - cells_w)
    local r = { kind = row.kind }
    if row.kind == 'node' then
      local n = task.nodes[row.node]
      r.node = n.id
      local pend = lay.pending[n.id] ~= nil
      local lab = fit(M.label(n), tw) .. ' '
      sp[#sp + 1] = { s = #text, e = #text + #vim.trim(lab),
        g = pend and 'pending' or title_group(n, lay.reversed[n.id]) }
      text = text .. lab
      local k = n.origin == 'option' and 'opt' or (M.KIND_ABBR[n.kind] or n.kind)
      local kt = fit(k, 7)
      sp[#sp + 1] = { s = #text, e = #text + #k,
        g = pend and 'pending' or 'dim' }
      text = text .. kt
      local it, ig = info(n, now)
      if it ~= '' then
        sp[#sp + 1] = { s = #text, e = #text + #it,
          g = pend and 'pending' or ig }
        text = text .. it
      end
    elseif row.kind == 'fork' then
      local lab = 'fork · in parallel'
      if row.options then
        lab = row.undecided and (row.count .. ' possible paths')
          or ('1 of ' .. row.count .. ' chosen')
      end
      if row.reversed and row.reversed > 0 then
        lab = lab .. ' · ' .. row.reversed .. ' reversed'
      end
      sp[#sp + 1] = { s = #text, e = #text + #lab,
        g = row.options and row.undecided and 'option' or 'dim' }
      text = text .. lab
    elseif row.kind == 'end' then
      local lab = M.end_label(row.finish)
      sp[#sp + 1] = { s = #text, e = #text + #lab, g = 'end' }
      text = text .. lab
    elseif row.kind == 'join' then
      local lab = 'join'
      if row.options then
        lab = lay.pending[row.target] and 'any path joins'
          or 'the chosen path continues'
      end
      sp[#sp + 1] = { s = #text, e = #text + #lab, g = 'dim' }
      text = text .. lab
    end
    text = text:gsub('%s+$', '')
    local li = push(text, sp)
    rows[li] = r
    if r.node then
      node_line[r.node] = li
    end
  end

  local edges = {}
  for _, e in ipairs(lay.edges) do
    local out = {
      from = e.from,
      to = e.to,
      style = e.style,
      dashed = e.dashed,
      cells = {},
    }
    for _, c in ipairs(e.cells) do
      local s = cell_byte[c.row][c.col]
      local ch = lay.rows[c.row].cells[c.col].ch
      out.cells[#out.cells + 1] = {
        line = first + c.row,
        s = s,
        e = s + #ch,
      }
    end
    edges[#edges + 1] = out
  end

  return {
    lines = lines,
    spans = spans,
    rows = rows,
    node_line = node_line,
    edges = edges,
    first = first + 1,
  }
end

-- A node's outcomes, newest first: read-only history.
function M.outcomes(n)
  local out = {}
  if #n.outcomes > 0 then
    out[1] = 'Outcomes'
    for i = #n.outcomes, 1, -1 do
      local o = n.outcomes[i]
      out[#out + 1] = string.format('  %s %-9s %s',
        os.date('%m-%d %H:%M', o.at), o.kind, o.text)
    end
  end
  return out
end

-- Going back: a decision's choices and reopenings, a reversed option, a
-- reverted step. Oldest first.
function M.history(n)
  local out = {}
  local function at(x)
    return os.date('%m-%d %H:%M', x)
  end
  for _, h in ipairs(n.history or {}) do
    local what = (h.option or '?')
      .. (h.title and (' "' .. h.title .. '"') or '')
    if h.kind == 'chosen' then
      out[#out + 1] = at(h.at) .. ' chosen ' .. what
        .. (h.reason and (': ' .. h.reason) or '')
    else
      out[#out + 1] = at(h.at) .. ' reopened'
        .. (h.option and (', ' .. what .. ' reversed') or '')
        .. (h.reason and (': ' .. h.reason) or '')
    end
  end
  if #out == 0 and n.status == 'reversed' and n.reversed then
    out[1] = at(n.reversed) .. ' reversed'
      .. (n.reason and (': ' .. n.reason) or '')
  elseif n.reversed and not n.history then
    out[#out + 1] = at(n.reversed) .. ' reversed (chosen again later)'
  end
  if n.status == 'reverted' and n.reverted then
    out[#out + 1] = at(n.reverted) .. ' reverted'
      .. (n.reason and (': ' .. n.reason) or '')
  end
  return out
end

-- Graph-only lines and the edge cell map, for golden files.
function M.layout_dump(task)
  local lay = layout.layout(task)
  local out = {}
  for i, row in ipairs(lay.rows) do
    local tag = row.kind
    if row.node then
      tag = tag .. ' ' .. row.node
        .. (lay.pending[row.node] and ' (pending)' or '')
        .. (lay.reversed[row.node] and ' (reversed)' or '')
    end
    local g = layout.graph_text(row)
    g = g .. string.rep(' ', math.max(0, 9 - width(g)))
    out[#out + 1] = string.format('%2d %s %s', i, g, tag)
  end
  out[#out + 1] = ''
  for _, e in ipairs(lay.edges) do
    local cells = {}
    for _, c in ipairs(e.cells) do
      cells[#cells + 1] = c.row .. ':' .. c.col
    end
    out[#out + 1] = string.format(
      '%s -> %s [%s] %s',
      e.from,
      e.to,
      e.style .. (e.dashed and e.style ~= 'option' and ' dotted' or ''),
      table.concat(cells, ' ')
    )
  end
  return out
end

M.ANSI = {
  done = '32',
  running = '1;34',
  planned = '90',
  waiting = '1;33',
  dropped = '90',
  found = '33',
  added = '34',
  option = '33',
  edge = '90',
  edge_option = '33',
  edge_found = '33',
  edge_added = '34',
  title = '37',
  title_hi = '1;97',
  dim = '90',
  badge = '1;30;43',
  header = '1;97',
  rule = '90',
  pending = '2;90',
  reversed = '2;90',
  reverted = '2;9;90',
  ['end'] = '1;32',
}

function M.ansi(r, color)
  local out = {}
  for i, line in ipairs(r.lines) do
    if not color then
      out[i] = line
    else
      local sp = vim.deepcopy(r.spans[i] or {})
      table.sort(sp, function(a, b)
        return a.s < b.s
      end)
      local buf, pos = {}, 0
      for _, s in ipairs(sp) do
        if s.s >= pos and s.e <= #line then
          buf[#buf + 1] = line:sub(pos + 1, s.s)
          buf[#buf + 1] = '\27[' .. (M.ANSI[s.g] or '0') .. 'm'
            .. line:sub(s.s + 1, s.e) .. '\27[0m'
          pos = s.e
        end
      end
      buf[#buf + 1] = line:sub(pos + 1)
      out[i] = table.concat(buf)
    end
  end
  return out
end

return M
