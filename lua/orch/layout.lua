-- Lane layout for a DAG drawn top-down, parents above children, one row
-- per step, in the style of git log --graph and Sapling's renderdag.
--
-- Each lane carries one edge (parent -> child) down the page until the
-- child's row. A node with several children opens a fork row; lanes that
-- reach the same child close with a join row. Lane i is drawn at graph
-- column 2(i-1); the column after it carries horizontal strokes.
--
-- Output rows hold `cells` (one display cell each) and, for every cell,
-- the edges it draws, so a client can highlight one node's edges.
local model = require('orch.model')

local M = {}

-- The id of the end node a finished task's live leaves join into.
M.END = '◆end'

local unpack = unpack or table.unpack

M.GLYPH = {
  done = '✓',
  running = '◉',
  planned = '○',
  waiting = '?',
  dropped = '✗',
  found = '!',
  added = '+',
  option = '○',
  reversed = '↺',
  reverted = '↺',
}

-- A decision still waiting on the human: a step waiting, or one with
-- options not yet chosen between.
function M.undecided(task, id)
  local n = task.nodes[id]
  if not n then
    return false
  end
  if n.status == 'waiting' then
    return true
  end
  for _, c in ipairs(n.children) do
    local cn = task.nodes[c]
    if cn and cn.status == 'option' then
      return true
    end
  end
  return false
end

-- Every step downstream of an undecided decision, mapped to the first
-- such decision above it (in task order).
function M.pending(task)
  local out = {}
  for _, id in ipairs(task.order) do
    if M.undecided(task, id) then
      local queue = { id }
      while #queue > 0 do
        local cur = table.remove(queue, 1)
        for _, c in ipairs(task.nodes[cur].children) do
          if task.nodes[c] and not out[c] and c ~= id then
            out[c] = id
            queue[#queue + 1] = c
          end
        end
      end
    end
  end
  return out
end

-- The reversed options and the steps only they lead to: a path taken and
-- then gone back from. Steps every option joins into are not in it.
function M.reversed(task)
  local out = {}
  for _, id in ipairs(task.order) do
    if task.nodes[id].status == 'reversed' then
      out[id] = id
    end
  end
  local grew = next(out) ~= nil
  while grew do
    grew = false
    for _, id in ipairs(task.order) do
      local n = task.nodes[id]
      if not out[id] and #n.parents > 0 then
        local from
        for _, p in ipairs(n.parents) do
          if not out[p] then
            from = nil
            break
          end
          from = from or out[p]
        end
        if from then
          out[id] = from
          grew = true
        end
      end
    end
  end
  return out
end

local function off_path(n, gone)
  return (n.origin == 'option' and not n.chosen) or gone[n.id] ~= nil
end

local function edge_style(nodes, from, to, gone)
  if to == M.END then
    return 'end'
  end
  local f, t = nodes[from], nodes[to]
  if off_path(f, gone) or off_path(t, gone) then
    return 'option'
  end
  if t.origin == 'found' then
    return 'found'
  end
  if t.origin == 'added' or f.origin == 'added' then
    return 'added'
  end
  return 'edge'
end

-- Decisions with options go after their siblings, so an option fork opens
-- at the edge with no sibling lane to cross. Other steps, options among
-- them, keep their order: moving a leaf first would push the trunk right.
local function rank(nodes, id)
  if nodes[id].origin == 'option' then
    return 0
  end
  for _, c in ipairs(nodes[id].children) do
    if nodes[c] and nodes[c].origin == 'option' then
      return 1
    end
  end
  return 0
end

-- Order: Kahn's algorithm. Among ready nodes, options go first, so a
-- decision's options sit right under it even when sibling steps became
-- ready earlier. Then the one that became ready on the earliest row, then
-- by rank, then creation order. This finishes the branches of a fork
-- before continuing below it.
local function order(task)
  local nodes = task.nodes
  local indeg, ready, out = {}, {}, {}
  local function entry(id, row)
    local n = nodes[id]
    return {
      id = id,
      row = row,
      opt = n.origin == 'option',
      rank = rank(nodes, id),
      seq = n.seq,
    }
  end
  for _, id in ipairs(task.order) do
    local n = 0
    for _, p in ipairs(nodes[id].parents) do
      if nodes[p] then
        n = n + 1
      end
    end
    indeg[id] = n
    if n == 0 then
      ready[#ready + 1] = entry(id, 0)
    end
  end
  local done = {}
  local function before(r, b)
    if r.opt ~= b.opt then
      return r.opt
    end
    if r.row ~= b.row then
      return r.row < b.row
    end
    if r.rank ~= b.rank then
      return r.rank < b.rank
    end
    return r.seq < b.seq
  end
  local function pop()
    local bi
    for i, r in ipairs(ready) do
      if not bi or before(r, ready[bi]) then
        bi = i
      end
    end
    return bi and table.remove(ready, bi)
  end
  while true do
    local r = pop()
    if not r then
      break
    end
    out[#out + 1] = r.id
    done[r.id] = true
    for _, c in ipairs(nodes[r.id].children) do
      if nodes[c] then
        indeg[c] = indeg[c] - 1
        if indeg[c] == 0 then
          ready[#ready + 1] = entry(c, #out)
        end
      end
    end
  end
  -- A cycle leaves nodes unplaced; draw them last as roots.
  for _, id in ipairs(task.order) do
    if not done[id] then
      out[#out + 1] = id
    end
  end
  return out
end

function M.layout(task)
  local nodes = task.nodes
  local pending = M.pending(task)
  local gone = M.reversed(task)
  local placed = {}
  local lanes = {}
  local rows = {}
  local edges = {}
  local edge_of = {}
  local width = 0
  local fin = model.finished(task)

  local function get_edge(from, to)
    local key = from .. '\0' .. to
    local e = edge_of[key]
    if not e then
      e = {
        from = from,
        to = to,
        style = edge_style(nodes, from, to, gone),
        cells = {},
      }
      e.dashed = e.style == 'option' or pending[to] ~= nil
      edge_of[key] = e
      edges[#edges + 1] = e
    end
    return e
  end

  local function trim()
    while #lanes > 0 and lanes[#lanes] == false do
      lanes[#lanes] = nil
    end
  end

  local function vert(e)
    return e.dashed and '┆' or '│'
  end

  -- Starts a row of 2*n cells, each { ch, edges }.
  local function new_row(kind, n)
    local cells = {}
    for i = 1, 2 * n do
      cells[i] = { ch = ' ', edges = {} }
    end
    return { kind = kind, cells = cells }
  end

  local function put(row, col, ch, ...)
    local c = row.cells[col]
    c.ch = ch
    for _, e in ipairs({ ... }) do
      c.edges[#c.edges + 1] = e
    end
  end

  local function draw_verticals(row, skip)
    for i, e in ipairs(lanes) do
      if e and not skip[i] then
        put(row, 2 * i - 1, vert(e), e)
      end
    end
  end

  local function finish(row)
    local last = 0
    for i, c in ipairs(row.cells) do
      if c.ch ~= ' ' then
        last = i
      end
    end
    for i = #row.cells, last + 1, -1 do
      row.cells[i] = nil
    end
    width = math.max(width, #row.cells)
    rows[#rows + 1] = row
    for col, c in ipairs(row.cells) do
      for _, e in ipairs(c.edges) do
        e.cells[#e.cells + 1] = { row = #rows, col = col }
      end
    end
    return row
  end

  local prev_kind, prev_id
  -- Closes the lanes that reach id (a join row when several do) and
  -- returns its column.
  local function arrive(id)
    local incoming = {}
    for i, e in ipairs(lanes) do
      if e and e.to == id then
        incoming[#incoming + 1] = i
      end
    end

    local col
    if #incoming == 0 then
      for i, e in ipairs(lanes) do
        if e == false then
          col = i
          break
        end
      end
      col = col or #lanes + 1
      lanes[col] = false
    elseif #incoming == 1 then
      col = incoming[1]
      local active = 0
      for _, e in ipairs(lanes) do
        if e and e.to ~= M.END then
          active = active + 1
        end
      end
      if prev_kind == 'node' and active == 1
        and lanes[col].from == prev_id then
        local row = new_row('pad', #lanes)
        draw_verticals(row, {})
        finish(row)
      end
    else
      col = incoming[1]
      local last = incoming[#incoming]
      local merging = {}
      for k = 2, #incoming do
        merging[incoming[k]] = lanes[incoming[k]]
      end
      local row = new_row('join', #lanes)
      row.dashed = true
      for _, i in ipairs(incoming) do
        if not lanes[i].dashed then
          row.dashed = false
        end
      end
      for i, e in ipairs(lanes) do
        if i < col or i > last then
          if e then
            put(row, 2 * i - 1, vert(e), e)
          end
        elseif i == col then
          local all = { e }
          for _, m in pairs(merging) do
            all[#all + 1] = m
          end
          put(row, 2 * i - 1, '├', unpack(all))
        elseif merging[i] then
          put(row, 2 * i - 1, i == last and '╯' or '┴', e)
        elseif e then
          put(row, 2 * i - 1, '┼', e)
        else
          put(row, 2 * i - 1, '─')
        end
        if i >= col and i < last then
          local pass = {}
          local dashed = false
          for j, m in pairs(merging) do
            if j > i then
              pass[#pass + 1] = m
              dashed = dashed or m.dashed
            end
          end
          put(row, 2 * i, dashed and '┄' or '─', unpack(pass))
          if row.cells[2 * i - 1].ch == '─' then
            row.cells[2 * i - 1].ch = dashed and '┄' or '─'
            for _, p in ipairs(pass) do
              table.insert(row.cells[2 * i - 1].edges, p)
            end
          end
        end
      end
      row.edges_in = {}
      for _, i in ipairs(incoming) do
        row.edges_in[#row.edges_in + 1] = lanes[i]
      end
      row.target = id
      row.options = id ~= M.END
      for _, e in ipairs(row.edges_in) do
        if nodes[e.from].origin ~= 'option' then
          row.options = false
        end
      end
      finish(row)
      for i in pairs(merging) do
        lanes[i] = false
      end
      trim()
    end
    return col
  end

  for _, id in ipairs(order(task)) do
    local n = nodes[id]
    local col = arrive(id)

    -- Node row.
    local row = new_row('node', math.max(#lanes, col))
    row.node = id
    put(row, 2 * col - 1, M.GLYPH[n.status] or '○')
    draw_verticals(row, { [col] = true })
    finish(row)
    row.col = col
    placed[id] = #rows
    lanes[col] = false

    -- Children.
    local kids = {}
    for _, c in ipairs(n.children) do
      if nodes[c] and not placed[c] then
        kids[#kids + 1] = c
      end
    end
    -- Lanes left to right in the order the kids are drawn.
    local at = {}
    for i, c in ipairs(kids) do
      at[c] = i
    end
    table.sort(kids, function(a, b)
      local ra, rb = rank(nodes, a), rank(nodes, b)
      if ra ~= rb then
        return ra < rb
      end
      return at[a] < at[b]
    end)
    if fin and fin.leaves[id] then
      kids = { M.END }
    end
    if #kids == 1 then
      lanes[col] = get_edge(id, kids[1])
    elseif #kids > 1 then
      lanes[col] = get_edge(id, kids[1])
      local slots = { col }
      for k = 2, #kids do
        local s
        for i = col + 1, #lanes do
          if lanes[i] == false then
            s = i
            break
          end
        end
        s = s or #lanes + 1
        lanes[s] = get_edge(id, kids[k])
        slots[#slots + 1] = s
      end
      local fork_at = {}
      local maxs = col
      for k = 2, #slots do
        fork_at[slots[k]] = lanes[slots[k]]
        maxs = math.max(maxs, slots[k])
      end
      local frow = new_row('fork', #lanes)
      frow.dashed = true
      for k = 1, #slots do
        if not lanes[slots[k]].dashed then
          frow.dashed = false
        end
      end
      frow.parent = id
      frow.count = #kids
      frow.options = true
      for _, c in ipairs(kids) do
        if nodes[c].origin ~= 'option' then
          frow.options = false
        end
      end
      frow.undecided = M.undecided(task, id)
      frow.reversed = 0
      for _, c in ipairs(kids) do
        if nodes[c].status == 'reversed' then
          frow.reversed = frow.reversed + 1
        end
      end
      for i, e in ipairs(lanes) do
        if i < col or i > maxs then
          if e then
            put(frow, 2 * i - 1, vert(e), e)
          end
        elseif i == col then
          local all = { e }
          for _, f in pairs(fork_at) do
            all[#all + 1] = f
          end
          put(frow, 2 * i - 1, '├', unpack(all))
        elseif fork_at[i] then
          put(frow, 2 * i - 1, i == maxs and '╮' or '┬', e)
        elseif e then
          put(frow, 2 * i - 1, '┼', e)
        else
          put(frow, 2 * i - 1, '─')
        end
        if i >= col and i < maxs then
          local pass = {}
          local dashed = false
          for j, f in pairs(fork_at) do
            if j > i then
              pass[#pass + 1] = f
              dashed = dashed or f.dashed
            end
          end
          put(frow, 2 * i, dashed and '┄' or '─', unpack(pass))
          if frow.cells[2 * i - 1].ch == '─' then
            frow.cells[2 * i - 1].ch = dashed and '┄' or '─'
            for _, p in ipairs(pass) do
              table.insert(frow.cells[2 * i - 1].edges, p)
            end
          end
        end
      end
      finish(frow)
    end
    trim()
    prev_kind, prev_id = 'node', id
    if rows[#rows].kind ~= 'node' then
      prev_kind = rows[#rows].kind
    end
  end

  local end_row
  if fin then
    local col = arrive(M.END)
    local row = new_row('end', math.max(#lanes, col))
    put(row, 2 * col - 1, '◆')
    draw_verticals(row, { [col] = true })
    finish(row)
    row.col = col
    row.finish = fin
    end_row = #rows
  end

  -- Deterministic edge cell order for clients and golden files.
  for _, e in ipairs(edges) do
    table.sort(e.cells, function(a, b)
      return a.row < b.row or (a.row == b.row and a.col < b.col)
    end)
  end

  return {
    rows = rows,
    edges = edges,
    width = width,
    node_row = placed,
    pending = pending,
    reversed = gone,
    end_row = end_row,
  }
end

-- The graph cells of a row as a string.
function M.graph_text(row)
  local parts = {}
  for i, c in ipairs(row.cells) do
    parts[i] = c.ch
  end
  return table.concat(parts)
end

return M
