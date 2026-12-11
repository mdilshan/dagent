-- The event log: one JSONL file per project, append-only.
local M = {}

local uv = vim.uv or vim.loop

function M.home()
  local h = os.getenv('ORCH_HOME')
  if h and h ~= '' then
    return h
  end
  local state = os.getenv('XDG_STATE_HOME')
  if not state or state == '' then
    state = (os.getenv('HOME') or '') .. '/.local/state'
  end
  return state .. '/orch'
end

local function basename(p)
  p = p:gsub('/+$', '')
  return p:match('([^/]+)$') or p
end

-- Walks up from dir to the first directory holding .git; same rule as
-- hooks/orch-event.sh so the hook and the CLI agree on the project.
function M.repo_root(dir)
  dir = (dir or uv.cwd()):gsub('/+$', '')
  local d = dir
  while d ~= '' do
    if uv.fs_stat(d .. '/.git') then
      return d
    end
    d = d:match('^(.*)/[^/]*$') or ''
  end
  return dir
end

-- The directory each project name stands for, as written in
-- <home>/<project>/root by the first writer of that log.
function M.root_of(project)
  local f = io.open(M.home() .. '/' .. project .. '/root', 'rb')
  if not f then
    return nil
  end
  local s = f:read('*a')
  f:close()
  return (s:gsub('%s+$', ''))
end

M.roots = {}

-- The git root's basename; a second clone with the same basename gets
-- the basename and the first 6 hex of sha256(root). The hook does the
-- same in sh, so both land in one log.
function M.project_for(dir)
  local env = os.getenv('ORCH_PROJECT')
  if env and env ~= '' then
    return env
  end
  if not dir then
    local cpd = os.getenv('CLAUDE_PROJECT_DIR')
    if cpd and cpd ~= '' then
      dir = cpd
    end
  end
  local root = M.repo_root(dir)
  root = uv.fs_realpath(root) or root
  local name = basename(root)
  local claimed = M.root_of(name)
  if claimed and claimed ~= root then
    name = name .. '-' .. vim.fn.sha256(root):sub(1, 6)
  end
  M.roots[name] = root
  return name
end

function M.path(project)
  return M.home() .. '/' .. project .. '/events.jsonl'
end

function M.projects()
  local out = {}
  local h = M.home()
  local fs = uv.fs_scandir(h)
  if not fs then
    return out
  end
  while true do
    local name, typ = uv.fs_scandir_next(fs)
    if not name then
      break
    end
    if typ == 'directory' and uv.fs_stat(M.path(name)) then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

local function mkdir_p(dir)
  local acc = ''
  for part in dir:gmatch('[^/]+') do
    acc = acc .. '/' .. part
    if not uv.fs_stat(acc) then
      uv.fs_mkdir(acc, 448)
    end
  end
end

function M.now()
  return os.time()
end

function M.iso(t)
  return os.date('!%Y-%m-%dT%H:%M:%SZ', t)
end

-- Appends one event as a single write(2) on an O_APPEND descriptor, so
-- lines from concurrent writers never interleave.
function M.append(project, ev)
  local t = M.now()
  ev.v = ev.v or 1
  ev.at = ev.at or t
  ev.ts = ev.ts or M.iso(ev.at)
  local path = M.path(project)
  local dir = path:match('^(.*)/')
  mkdir_p(dir)
  if M.roots[project] and not uv.fs_stat(dir .. '/root') then
    local f = io.open(dir .. '/root', 'wb')
    if f then
      f:write(M.roots[project])
      f:close()
    end
  end
  local line = vim.json.encode(ev) .. '\n'
  local fd = assert(uv.fs_open(path, 'a', 420))
  assert(uv.fs_write(fd, line, -1))
  uv.fs_close(fd)
  return ev
end

-- Reads complete lines from offset; returns events, the offset after the
-- last complete line, and the count of lines that failed to decode.
-- keep(line), when given, skips lines before decoding them.
function M.read(path, offset, keep)
  offset = offset or 0
  local fd = uv.fs_open(path, 'r', 420)
  if not fd then
    return {}, offset, 0
  end
  local st = uv.fs_fstat(fd)
  local size = st and st.size or 0
  if size < offset then
    offset = 0
  end
  local data = ''
  if size > offset then
    data = uv.fs_read(fd, size - offset, offset) or ''
  end
  uv.fs_close(fd)
  local evs, bad = {}, 0
  local consumed = 0
  local pos = 1
  while true do
    local nl = data:find('\n', pos, true)
    if not nl then
      break
    end
    local line = data:sub(pos, nl - 1)
    consumed = nl
    pos = nl + 1
    if line:find('%S') and (not keep or keep(line)) then
      local ok, ev = pcall(vim.json.decode, line, {
        luanil = { object = true, array = true },
      })
      if ok and type(ev) == 'table' then
        evs[#evs + 1] = ev
      else
        bad = bad + 1
      end
    end
  end
  return evs, offset + consumed, bad
end

function M.read_project(project)
  return M.read(M.path(project), 0)
end

function M.new_id(prefix)
  local t = uv.hrtime()
  local chars = '0123456789abcdefghijklmnopqrstuvwxyz'
  local n = os.time() * 1000 + math.floor(t / 1e6) % 1000
  local s = ''
  while n > 0 do
    local r = n % 36
    s = chars:sub(r + 1, r + 1) .. s
    n = math.floor(n / 36)
  end
  math.randomseed(t % 2147483647)
  local r = math.random(0, 1295)
  s = s:sub(-6) .. chars:sub(r % 36 + 1, r % 36 + 1)
    .. chars:sub(math.floor(r / 36) + 1, math.floor(r / 36) + 1)
  return (prefix or '') .. s
end

return M
