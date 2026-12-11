-- Headless check of the plugin. Run from the repo root with a log built by
-- scripts/replay-demo.sh:
--   ORCH_PROJECT=orch-demo nvim --headless -u NONE \
--     -c 'set rtp^=.' -c 'runtime plugin/orch.lua' \
--     -c 'luafile tests/nvim_check.lua' > /dev/null
-- Writes the dump to $ORCH_DUMP (default /tmp/orch-nvim-dump.txt).
local out = {}
local function p(s)
  out[#out + 1] = s
end
local api = vim.api

local function feedkeys(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), 'x', false)
end

local function dump(title)
  local v = require('orch').view()
  local buf = v.buf
  p('=== ' .. title .. ' (selected: ' .. tostring(v.sel) .. ', cursor line '
    .. api.nvim_win_get_cursor(0)[1] .. ')')
  for i, l in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local closed = vim.fn.foldclosed(i)
    local mark = (closed ~= -1) and 'z' or ' '
    p(string.format('%3d%s|%s', i, mark, l))
  end
  p('--- selection highlights (line:col-col group "text")')
  local ns = api.nvim_get_namespaces()['orch_sel']
  local marks = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  for _, m in ipairs(marks) do
    local d = m[4]
    local line = api.nvim_buf_get_lines(buf, m[2], m[2] + 1, false)[1] or ''
    if d.line_hl_group then
      p(string.format('  %d: line %s', m[2] + 1, d.line_hl_group))
    elseif d.hl_group ~= 'OrchRule' and d.hl_group ~= 'OrchDim'
      and d.hl_group ~= 'OrchTitle' and d.hl_group ~= 'OrchHeader' then
      p(string.format('  %d:%d-%d %s "%s"', m[2] + 1, m[3], d.end_col,
        d.hl_group, line:sub(m[3] + 1, d.end_col)))
    end
  end
end

vim.o.columns = 140
vim.o.lines = 50
vim.cmd('Orch')
local v = require('orch').view()
assert(v, 'no orch view opened')

-- Graph colour spans on one row, to show they exist.
local ns = api.nvim_get_namespaces()['orch']
local l5 = v.r.node_line['5']
p('--- colour spans on line ' .. l5)
for _, m in ipairs(api.nvim_buf_get_extmarks(v.buf, ns, { l5 - 1, 0 }, { l5 - 1, -1 }, { details = true })) do
  local line = api.nvim_buf_get_lines(v.buf, l5 - 1, l5, false)[1]
  p(string.format('  %d-%d %s "%s"', m[3], m[4].end_col, m[4].hl_group,
    line:sub(m[3] + 1, m[4].end_col)))
end

dump('opened (selection starts on the running step)')
feedkeys('k')
dump('after k: up one step')
feedkeys('kkk')
dump('after kkk')
feedkeys('J')
dump('after J: followed edge down to its child')
feedkeys('K')
dump('after K: back up to parent')

-- Detail float.
v.sel = '5'
local _, dwin = require('orch').detail(v)
local dbuf = api.nvim_win_get_buf(dwin)
p('=== detail float for ' .. v.sel)
for _, l in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
  p('  ' .. l)
end
api.nvim_win_close(dwin, true)

-- The graph is read-only: the old writing keys are gone.
for _, key in ipairs({ 'c', 'x', 's', 'i', 'a' }) do
  local m = vim.fn.maparg(key, 'n', false, true)
  p('--- key ' .. key .. ': ' .. (m.buffer == 1 and 'MAPPED' or 'not mapped'))
end

-- y copies the step's token, Y the task's.
require('orch').view().sel = '5'
vim.fn.setreg('"', '')
feedkeys('y')
local plus = vim.fn.has('clipboard') == 1 and vim.fn.getreg('+') or nil
p('--- y on 5: unnamed "' .. vim.fn.getreg('"') .. '", + "'
  .. tostring(plus) .. '" (clipboard ' .. vim.fn.has('clipboard') .. ')')
feedkeys('Y')
p('--- Y: unnamed "' .. vim.fn.getreg('"') .. '"')

-- A decision written to the log by the agent redraws live; the options
-- and the steps after them stop being dotted.
local t = require('orch').view()
local task = require('orch.model').current(require('orch.model').fold(
  'orch-demo', (require('orch.log').read_project('orch-demo'))))
require('orch.log').append('orch-demo',
  { t = 'decide', task = task.id, id = '7', option = 'o1' })
local ok = vim.wait(5000, function()
  local l = t.r.node_line['o2']
  return l and (api.nvim_buf_get_lines(v.buf, l - 1, l, false)[1] or ''):find('not chosen') ~= nil
end, 50)
p('=== live redraw after a decision written to the log: ' .. tostring(ok))
feedkeys('z')
dump('after the decision and z (fold done steps)')
p('--- statusline: ' .. require('orch').lualine())

-- o on step 5: touched files into the quickfix list, first one opened in
-- the previous window.
local gwin = api.nvim_get_current_win()
require('orch').view().sel = '5'
feedkeys('o')
p('--- o on step 5: quickfix ' .. #vim.fn.getqflist() .. ' items, opened '
  .. vim.fn.fnamemodify(api.nvim_buf_get_name(0), ':~:.')
  .. ' in ' .. (api.nvim_get_current_win() ~= gwin and 'the other window' or 'the graph window'))
for _, it in ipairs(vim.fn.getqflist()) do
  p('  ' .. vim.fn.fnamemodify(vim.fn.bufname(it.bufnr), ':~:.') .. ' | ' .. it.text)
end

local path = os.getenv('ORCH_DUMP') or '/tmp/orch-nvim-dump.txt'
local fh = assert(io.open(path, 'w'))
fh:write(table.concat(out, '\n'), '\n')
fh:close()
vim.cmd('qa!')
