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

function M.label(n)
  if n.origin == 'found' then
    return 'Found: ' .. n.title
  elseif n.origin == 'added' then
    return 'Added: ' .. n.title
  elseif n.origin == 'option' then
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

local function title_group(n)
  if n.origin == 'found' and n.status ~= 'done' then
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
    local nu = model.unread(task)
    if nu > 0 then
      tail[#tail + 1] = { '✉' .. nu, 'unread' }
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
      if row.kind == 'node' and ci == 2 * row.col - 1 then
        g = row.node and task.nodes[row.node].status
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
      local lab = fit(M.label(n), tw) .. ' '
      sp[#sp + 1] = { s = #text, e = #text + #vim.trim(lab), g = title_group(n) }
      text = text .. lab
      local k = n.origin == 'option' and 'opt' or (M.KIND_ABBR[n.kind] or n.kind)
      local kt = fit(k, 7)
      sp[#sp + 1] = { s = #text, e = #text + #k, g = 'dim' }
      text = text .. kt
      local it, ig = info(n, now)
      if it ~= '' then
        sp[#sp + 1] = { s = #text, e = #text + #it, g = ig }
        text = text .. it
      end
      local open, nu = model.marks(n)
      for _, m in ipairs({
        { open, open, 'asked' },
        { nu > 0, '●', 'unread' },
      }) do
        if m[1] then
          text = text .. '  '
          sp[#sp + 1] = { s = #text, e = #text + #m[2], g = m[3] }
          text = text .. m[2]
        end
      end
    elseif row.kind == 'fork' then
      local lab = row.dashed and (row.count .. ' possible paths')
        or 'fork · in parallel'
      sp[#sp + 1] = { s = #text, e = #text + #lab, g = row.dashed and 'option' or 'dim' }
      text = text .. lab
    elseif row.kind == 'join' then
      local lab = row.dashed and 'any path joins' or 'join'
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

local VERB = {
  question = 'asked',
  comment = 'commented',
  concern = 'concern',
  suggest = 'suggested',
}

local function when(at)
  return os.date('%m-%d %H:%M', at)
end

local function folded(note)
  return string.format('    %s %s: %s', VERB[note.type] or note.type,
    os.date('%H:%M', note.at), note.text)
end

-- A node's outcomes (newest first, each with the notes it answered folded
-- to one line) and his notes still open. No answer bodies: the
-- conversation is in the chat.
function M.outcomes(n)
  local out = {}
  local quiet = {}
  for _, note in ipairs(n.notes) do
    if note.handled and not note.outcome and model.NOTE_TYPES[note.type] then
      quiet[#quiet + 1] = note
    end
  end
  if #n.outcomes > 0 or #quiet > 0 then
    out[#out + 1] = 'Outcomes'
    for i = #n.outcomes, 1, -1 do
      local o = n.outcomes[i]
      out[#out + 1] = string.format('  %s %-9s %s', when(o.at), o.kind, o.text)
      for _, note in ipairs(o.notes) do
        out[#out + 1] = folded(note)
      end
    end
    if #quiet > 0 then
      out[#out + 1] = '  handled in chat'
      for _, note in ipairs(quiet) do
        out[#out + 1] = folded(note)
      end
    end
  end
  local open = {}
  for _, note in ipairs(n.notes) do
    if model.open(note) then
      open[#open + 1] = string.format('  %s %-8s %s  [%s]', when(note.at),
        note.type, note.text, note.id)
    end
  end
  if #open > 0 then
    if #out > 0 then
      out[#out + 1] = ''
    end
    out[#out + 1] = 'Open'
    vim.list_extend(out, open)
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
      e.style,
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
  asked = '33',
  unread = '1;95',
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
