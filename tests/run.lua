-- Golden-file tests for the layout and the rendered lines.
--   nvim -l tests/run.lua           compare
--   UPDATE=1 nvim -l tests/run.lua  rewrite the golden files
local root = vim.fn.fnamemodify(arg[0] or 'tests/run.lua', ':p:h:h')
vim.opt.rtp:prepend(root)

local log = require('orch.log')
local model = require('orch.model')
local render = require('orch.render')

-- End node dates in UTC, so the golden files do not depend on the zone.
render.date = function(at)
  return os.date('!%m-%d %H:%M', at)
end

local update = os.getenv('UPDATE') == '1'
local failed, passed = 0, 0

local function produce(path)
  local evs = log.read(path)
  local st = model.fold('fixture', evs)
  local out = {}
  for _, id in ipairs(st.task_order) do
    local t = st.tasks[id]
    out[#out + 1] = '== task ' .. id .. ' =='
    vim.list_extend(out, render.layout_dump(t))
    out[#out + 1] = ''
    local r = render.render(t, { now = st.last_at + 300 })
    vim.list_extend(out, render.ansi(r, false))
    out[#out + 1] = ''
  end
  return table.concat(out, '\n')
end

local fixtures = vim.fn.glob(root .. '/tests/fixtures/*.jsonl', false, true)
table.sort(fixtures)
for _, f in ipairs(fixtures) do
  local name = vim.fn.fnamemodify(f, ':t:r')
  local golden = root .. '/tests/golden/' .. name .. '.txt'
  local got = produce(f)
  -- Twice, to prove the layout is deterministic.
  if produce(f) ~= got then
    failed = failed + 1
    print('FAIL ' .. name .. ': output differs between two runs')
  elseif update then
    local fh = assert(io.open(golden, 'w'))
    fh:write(got)
    fh:close()
    print('wrote ' .. golden)
  else
    local fh = io.open(golden, 'r')
    local want = fh and fh:read('*a')
    if fh then
      fh:close()
    end
    if want == got then
      passed = passed + 1
      print('ok   ' .. name)
    else
      failed = failed + 1
      print('FAIL ' .. name)
      local tmp = vim.fn.tempname()
      local w = assert(io.open(tmp, 'w'))
      w:write(got)
      w:close()
      print(vim.fn.system({ 'diff', '-u', golden, tmp }))
    end
  end
end

print(string.format('%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
