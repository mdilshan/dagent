-- One-command setup: Claude Code hooks, the tmux status block, the CLI on
-- PATH. Shared by :Orch init|uninit|doctor and orch init|uninit|doctor.
-- Every change is computed first (plan), shown, then written (apply).
local log = require('orch.log')

local M = {}

local uv = vim.uv or vim.loop

local function realpath(p)
  return p and uv.fs_realpath(p) or nil
end

local ROOT = realpath(
  vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
)
local EVENT = ROOT .. '/hooks/orch-event.sh'
local MENTION = ROOT .. '/hooks/orch-mention.sh'
-- Retired: init removes its old entries.
local INBOX = ROOT .. '/hooks/orch-inbox.sh'
local BIN = ROOT .. '/bin/orch'
M.root, M.bin = ROOT, BIN

local OURS = { [EVENT] = true, [MENTION] = true, [INBOX] = true }
local RETIRED = { [INBOX] = true }
local TIMEOUT = { [EVENT] = 5, [MENTION] = 10 }
local HOOKS = {
  { 'SessionStart', { EVENT } },
  { 'UserPromptSubmit', { EVENT, MENTION } },
  { 'PreToolUse', { EVENT } },
  { 'PostToolUse', { EVENT } },
  { 'SubagentStart', { EVENT } },
  { 'SubagentStop', { EVENT } },
  { 'TaskCreated', { EVENT } },
  { 'TaskCompleted', { EVENT } },
  { 'Notification', { EVENT } },
  { 'Stop', { EVENT } },
}

local function home()
  return os.getenv('HOME') or ''
end

local function tilde(p)
  local h = home()
  if h ~= '' and p:sub(1, #h + 1) == h .. '/' then
    return '~' .. p:sub(#h + 1)
  end
  return p
end

local function read_file(p)
  local f = io.open(p, 'rb')
  if not f then
    return nil
  end
  local s = f:read('*a')
  f:close()
  return s
end

-- Writes through a symlink to its target (dotfile managers link these),
-- via a temp file and rename, keeping the old file's mode.
local function write_file(p, s)
  p = realpath(p) or p
  vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p')
  local tmp = p .. '.orch-tmp'
  local f = assert(io.open(tmp, 'wb'))
  f:write(s)
  f:close()
  local st = uv.fs_stat(p)
  if st then
    uv.fs_chmod(tmp, st.mode % 4096)
  end
  assert(uv.fs_rename(tmp, p))
end

-- Ordered JSON: vim.json loses key order, and a settings file rewritten
-- in a different order is a diff of every line.

local Obj = {}
Obj.__index = Obj
local function obj()
  return setmetatable({ keys = {}, vals = {} }, Obj)
end
function Obj:get(k)
  return self.vals[k]
end
function Obj:set(k, v)
  if self.vals[k] == nil then
    self.keys[#self.keys + 1] = k
  end
  self.vals[k] = v
end
function Obj:del(k)
  self.vals[k] = nil
  for i, x in ipairs(self.keys) do
    if x == k then
      table.remove(self.keys, i)
      return
    end
  end
end

local ARR, NUM = {}, {}
local NULL = setmetatable({}, { __name = 'null' })
local function arr()
  return setmetatable({}, ARR)
end
local function num(raw)
  return setmetatable({ raw = raw }, NUM)
end
local function is(v, mt)
  return type(v) == 'table' and getmetatable(v) == mt
end

-- Returns the value and a map from each string to the token it was
-- written as, so an untouched "\/" or "é" is written back as it was.
local function decode(text)
  local raw = {}
  local i = 1
  local function err(msg)
    error(('JSON: %s at byte %d'):format(msg, i), 0)
  end
  local function ws()
    i = text:find('[^ \t\r\n]', i) or #text + 1
  end
  local function str()
    local j = i + 1
    while true do
      local k = text:find('["\\]', j)
      if not k then
        err('unterminated string')
      end
      if text:sub(k, k) == '"' then
        local tok = text:sub(i, k)
        i = k + 1
        local ok, s = pcall(vim.json.decode, tok)
        if not ok then
          err('bad string')
        end
        raw[s] = raw[s] or tok
        return s
      end
      j = k + 2
    end
  end
  local value
  local function seq(close, item)
    i = i + 1
    ws()
    if text:sub(i, i) == close then
      i = i + 1
      return
    end
    while true do
      item()
      ws()
      local c = text:sub(i, i)
      i = i + 1
      if c == close then
        return
      end
      if c ~= ',' then
        err("expected ',' or '" .. close .. "'")
      end
    end
  end
  function value()
    ws()
    local c = text:sub(i, i)
    if c == '{' then
      local o = obj()
      seq('}', function()
        ws()
        if text:sub(i, i) ~= '"' then
          err('expected a key')
        end
        local k = str()
        ws()
        if text:sub(i, i) ~= ':' then
          err("expected ':'")
        end
        i = i + 1
        o:set(k, value())
      end)
      return o
    elseif c == '[' then
      local a = arr()
      seq(']', function()
        a[#a + 1] = value()
      end)
      return a
    elseif c == '"' then
      return str()
    end
    local tok = text:match('^-?%d+%.?%d*[eE]?[-+]?%d*', i)
    if tok then
      i = i + #tok
      return num(tok)
    end
    for w, v in pairs({ ['true'] = true, ['false'] = false, null = NULL }) do
      if text:sub(i, i + #w - 1) == w then
        i = i + #w
        return v
      end
    end
    err('unexpected character')
  end
  local v = value()
  ws()
  if i <= #text then
    err('trailing data')
  end
  return v, raw
end

local ESC = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}
local function qstr(s, raw)
  if raw and raw[s] then
    return raw[s]
  end
  local e = s:gsub('[%c"\\]', function(ch)
    return ESC[ch] or ('\\u%04x'):format(ch:byte())
  end)
  return '"' .. e .. '"'
end

-- Two-space indentation, one value per line: the shape Claude Code and
-- JSON.stringify(v, null, 2) write.
local function encode(v, raw, ind)
  ind = ind or ''
  local inner = ind .. '  '
  local parts = {}
  if is(v, Obj) then
    if #v.keys == 0 then
      return '{}'
    end
    for _, k in ipairs(v.keys) do
      parts[#parts + 1] = inner .. qstr(k, raw) .. ': '
        .. encode(v.vals[k], raw, inner)
    end
    return '{\n' .. table.concat(parts, ',\n') .. '\n' .. ind .. '}'
  elseif is(v, ARR) then
    if #v == 0 then
      return '[]'
    end
    for _, x in ipairs(v) do
      parts[#parts + 1] = inner .. encode(x, raw, inner)
    end
    return '[\n' .. table.concat(parts, ',\n') .. '\n' .. ind .. ']'
  elseif is(v, NUM) then
    return v.raw
  elseif v == NULL then
    return 'null'
  elseif type(v) == 'boolean' then
    return tostring(v)
  elseif type(v) == 'string' then
    return qstr(v, raw)
  end
  error('cannot encode ' .. type(v))
end

-- Claude Code settings

local function short(cmd)
  return cmd:match('([^/]+)$')
end

local function has_cmd(list, c)
  if not is(list, ARR) then
    return false
  end
  for _, g in ipairs(list) do
    local hs = is(g, Obj) and g:get('hooks')
    if is(hs, ARR) then
      for _, e in ipairs(hs) do
        if is(e, Obj) and e:get('command') == c then
          return true
        end
      end
    end
  end
  return false
end

local function merge(root, said)
  local hooks = root:get('hooks')
  if hooks == nil then
    hooks = obj()
    root:set('hooks', hooks)
  elseif not is(hooks, Obj) then
    error('"hooks" is not an object', 0)
  end
  local n = 0
  for _, h in ipairs(HOOKS) do
    local ev, list = h[1], hooks:get(h[1])
    if list ~= nil and not is(list, ARR) then
      error('"hooks.' .. ev .. '" is not an array', 0)
    end
    local entries = arr()
    for _, c in ipairs(h[2]) do
      if not has_cmd(list, c) then
        local e = obj()
        e:set('type', 'command')
        e:set('command', c)
        e:set('timeout', num(tostring(TIMEOUT[c])))
        entries[#entries + 1] = e
      end
    end
    if #entries > 0 then
      if list == nil then
        list = arr()
        hooks:set(ev, list)
      end
      local g = obj()
      g:set('hooks', entries)
      list[#list + 1] = g
      local names = {}
      for _, e in ipairs(entries) do
        names[#names + 1] = short(e:get('command'))
      end
      said[#said + 1] = ('+ %-17s %s'):format(ev, table.concat(names, ', '))
      n = n + #entries
    end
  end
  return n
end

-- Removes exactly the entries whose command is one of `which` (default:
-- every orch script); a group, event or "hooks" left empty by that removal
-- goes with it.
local function strip(root, said, which)
  which = which or OURS
  local hooks = root:get('hooks')
  if not is(hooks, Obj) then
    return 0
  end
  local n = 0
  for _, ev in ipairs(vim.list_slice(hooks.keys)) do
    local list = hooks:get(ev)
    if is(list, ARR) then
      local names = {}
      for gi = #list, 1, -1 do
        local hs = is(list[gi], Obj) and list[gi]:get('hooks')
        if is(hs, ARR) and #hs > 0 then
          for hi = #hs, 1, -1 do
            local c = is(hs[hi], Obj) and hs[hi]:get('command')
            if which[c] then
              table.remove(hs, hi)
              table.insert(names, 1, short(c))
            end
          end
          if #hs == 0 and #names > 0 then
            table.remove(list, gi)
          end
        end
      end
      if #names > 0 then
        n = n + #names
        said[#said + 1] = ('- %-17s %s'):format(ev, table.concat(names, ', '))
        if #list == 0 then
          hooks:del(ev)
        end
      end
    end
  end
  if n > 0 and #hooks.keys == 0 then
    root:del('hooks')
  end
  return n
end

local function settings_path(o)
  if o.global then
    return home() .. '/.claude/settings.json'
  end
  return o.root .. '/.claude/settings.local.json'
end

local function load_settings(path)
  local old = read_file(path)
  if not old or not old:match('%S') then
    return old, obj(), {}
  end
  local ok, root, raw = pcall(decode, old)
  if not ok then
    error(tilde(path) .. ': ' .. root, 0)
  end
  if not is(root, Obj) then
    error(tilde(path) .. ': not a JSON object', 0)
  end
  return old, root, raw
end

local function count_ours(path)
  local ok, _, root = pcall(load_settings, path)
  if not ok then
    return nil, root
  end
  local hooks, have, want = root:get('hooks'), 0, 0
  for _, h in ipairs(HOOKS) do
    for _, c in ipairs(h[2]) do
      want = want + 1
      if is(hooks, Obj) and has_cmd(hooks:get(h[1]), c) then
        have = have + 1
      end
    end
  end
  return have, want
end

local function has_retired(path)
  local ok, _, root = pcall(load_settings, path)
  local hooks = ok and root:get('hooks')
  if not is(hooks, Obj) then
    return false
  end
  for _, ev in ipairs(hooks.keys) do
    for c in pairs(RETIRED) do
      if has_cmd(hooks:get(ev), c) then
        return true
      end
    end
  end
  return false
end

local function settings_action(o, mode)
  local path = settings_path(o)
  local old, root, raw = load_settings(path)
  local said = {}
  local a = {
    part = 'claude-code',
    path = path,
    title = tilde(path) .. (old and '' or '  (new file)'),
    preview = said,
    notes = {},
  }
  local gone, n = 0, 0
  if mode == 'init' then
    gone = strip(root, said, RETIRED)
    n = merge(root, said)
  else
    n = strip(root, said)
  end
  if n + gone == 0 then
    a.unchanged = mode == 'init' and 'orch hooks already there'
      or 'no orch hooks there'
    return a
  end
  local new = encode(root, raw) .. '\n'
  if old and not old:find('\n$') then
    new = new:sub(1, -2)
  end
  if mode == 'uninit' then
    local bak = read_file(path .. '.bak')
    local okb, b = pcall(decode, bak or '')
    if okb and encode(b) == encode(root) then
      new = bak
    elseif #root.keys == 0 and not bak then
      new = false
    end
  end
  a.new, a.old = new, old
  local verb = mode == 'init' and 'added' or 'removed'
  a.done = ('%s %d orch hook%s%s in %s'):format(
    verb, n, n == 1 and '' or 's',
    gone > 0 and (', removed ' .. gone .. ' retired') or '', tilde(path))
  if not o.global and mode == 'init' and o.git then
    local gi = o.root .. '/.gitignore'
    if uv.fs_stat(gi) then
      vim.fn.system({ 'git', '-C', o.root, 'check-ignore', '-q',
        '.claude/settings.local.json' })
      if vim.v.shell_error ~= 0 then
        a.notes[#a.notes + 1] = '.gitignore does not ignore '
          .. '.claude/settings.local.json (it holds paths on this machine)'
      end
    end
  end
  return a
end

-- tmux

local BEGIN, END = '# >>> orch >>>', '# <<< orch <<<'
local SUFFIX = ' #(' .. BIN
  .. ' status --tmux --all --cwd "#{pane_current_path}")'

local function exists(p)
  return uv.fs_stat(p) ~= nil
end

function M.tmux_conf()
  local dot = home() .. '/.tmux.conf'
  if exists(dot) then
    return dot
  end
  local x = os.getenv('XDG_CONFIG_HOME')
  if not x or x == '' then
    x = home() .. '/.config'
  end
  if exists(x .. '/tmux/tmux.conf') then
    return x .. '/tmux/tmux.conf'
  end
  return dot
end

-- before, block, after; block is nil when the markers are not there.
local function split_block(text)
  local s = 1
  while true do
    s = text:find(BEGIN, s, true)
    if not s or s == 1 or text:sub(s - 1, s - 1) == '\n' then
      break
    end
    s = s + 1
  end
  local e = s and text:find(END, s, true)
  if not e then
    return text
  end
  local eol = text:find('\n', e, true) or #text
  return text:sub(1, s - 1), text:sub(s, eol), text:sub(eol + 1)
end

local function tmux_q(v)
  if not v:find("'", 1, true) then
    return "'" .. v .. "'"
  end
  return '"' .. v:gsub('[\\"$]', '\\%0') .. '"'
end

local function tmux_unq(v)
  local q = v:sub(1, 1)
  if q == "'" and v:sub(-1) == "'" then
    return v:sub(2, -2)
  elseif q == '"' and v:sub(-1) == '"' then
    return (v:sub(2, -2):gsub('\\(.)', '%1'))
  end
  return v
end

local function tmux_live(name)
  if vim.fn.executable('tmux') == 0 then
    return nil
  end
  local v = vim.fn.system({ 'tmux', 'show', '-gv', name })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return (v:gsub('\n$', ''))
end

local function block_value(block, name)
  for line in (block or ''):gmatch('[^\n]+') do
    local v = line:match('^set %-g ' .. name:gsub('%-', '%%-') .. ' (.*)$')
    if v then
      return tmux_unq(v)
    end
  end
end

local function without_orch(v)
  local s = v:find(SUFFIX, 1, true)
  if s then
    return v:sub(1, s - 1) .. v:sub(s + #SUFFIX)
  end
  return v
end

-- The last plain `set -g status-right` outside the block, for when no
-- tmux server can be asked.
local function conf_status_right(text)
  local v
  for line in text:gmatch('[^\n]+') do
    local s = line:match(
      '^%s*set%-?o?p?t?i?o?n?%s+%-g%s+status%-right%s+(.-)%s*$')
    if s then
      v = tmux_unq(s)
    end
  end
  return v
end

local function popup_bound(text)
  for line in text:gmatch('[^\n]+') do
    if line:match('^%s*bind[%w-]*%s') and (' ' .. line .. ' '):find('%sg%s')
    then
      return true
    end
  end
  return false
end

local function tmux_action(mode)
  local path = M.tmux_conf()
  local old = read_file(path)
  local before, block, after = split_block(old or '')
  local a = { part = 'tmux', path = path, notes = {}, preview = {} }
  a.title = tilde(path) .. (old and '' or '  (new file)')
  local new
  if mode == 'init' then
    local base, from = block_value(block, 'status-right'), 'kept'
    if base then
      base = without_orch(base)
    else
      base = tmux_live('status-right')
      from = 'your current status-right'
      if base then
        base = without_orch(base)
      else
        base = conf_status_right(before .. (after or ''))
        from = 'tmux not running: read from ' .. tilde(path)
      end
      if not base then
        base, from = '%H:%M', 'tmux not running: fallback'
      end
    end
    local len = tonumber(block_value(block, 'status-right-length')
      or tmux_live('status-right-length')) or 40
    local outside = before .. (after or '')
    local bind = "bind g display-popup -E -w 90% -h 85% -d "
      .. "'#{pane_current_path}' \"" .. BIN .. ' show --color | less -R"'
    if popup_bound(outside) then
      bind = '# ' .. bind .. '  (prefix-g is bound above)'
    end
    local lines = {
      BEGIN,
      '# Managed by orch init; orch uninit removes it.',
      'set -g status-interval 5',
      'set -g status-right-length ' .. math.max(len, 80),
      'set -g status-right ' .. tmux_q(base .. SUFFIX),
      bind,
      END,
    }
    local text = table.concat(lines, '\n') .. '\n'
    if block then
      new = before .. text .. after
    else
      local sep = (old and old ~= '' and not old:find('\n$')) and '\n' or ''
      new = (old or '') .. sep .. text
    end
    if new ~= old then
      for _, l in ipairs(lines) do
        a.preview[#a.preview + 1] = '+ ' .. l
      end
      a.notes[#a.notes + 1] = 'status-right before orch: ' .. base
        .. '  (' .. from .. ')'
      a.done = (block and 'replaced' or 'added') .. ' the orch block in '
        .. tilde(path)
      if os.getenv('TMUX') and os.getenv('TMUX') ~= '' then
        a.after = function()
          vim.fn.system({ 'tmux', 'source-file', path })
          return vim.v.shell_error == 0 and 'tmux: sourced ' .. tilde(path)
            or 'tmux: source-file failed; run: tmux source-file '
              .. tilde(path)
        end
      else
        a.notes[#a.notes + 1] = 'not inside tmux: it loads on next start'
          .. ' (or: tmux source-file ' .. tilde(path) .. ')'
      end
    end
  elseif block then
    new = before .. after
    local bak = read_file(path .. '.bak')
    if bak and (bak == new or bak .. '\n' == new) then
      new = bak
    elseif new == '' and not bak then
      new = false
    end
    a.preview[1] = '- the block between ' .. BEGIN .. ' and ' .. END
    a.done = 'removed the orch block from ' .. tilde(path)
    a.notes[#a.notes + 1] = 'a running tmux keeps the orch status until it'
      .. ' restarts or status-right is set again'
  end
  if new == nil or new == old then
    a.unchanged = mode == 'init' and 'orch block already up to date'
      or 'no orch block'
    return a
  end
  a.new, a.old = new, old
  return a
end

-- The CLI on PATH

local function on_path(dir)
  for p in (os.getenv('PATH') or ''):gmatch('[^:]+') do
    if (realpath(p) or p) == (realpath(dir) or dir) then
      return true
    end
  end
  return false
end

local function path_action(mode)
  local dir = home() .. '/.local/bin'
  local link = dir .. '/orch'
  local st = uv.fs_lstat(link)
  local mine = st and realpath(link) == BIN
  local a = { part = 'path', path = link, notes = {}, preview = {} }
  a.title = tilde(link) .. ' -> ' .. tilde(BIN)
  if mode == 'uninit' then
    if not (st and st.type == 'link' and mine) then
      a.unchanged = 'no orch link there'
      return a
    end
    a.preview[1] = '- symlink ' .. tilde(link)
    a.done = 'removed ' .. tilde(link)
    a.apply = function()
      assert(uv.fs_unlink(link))
    end
    return a
  end
  if not on_path(dir) then
    a.notes[#a.notes + 1] = tilde(dir) .. ' is not on PATH; add to your '
      .. 'shell rc: export PATH="$HOME/.local/bin:$PATH"'
  end
  if mine then
    a.unchanged = 'already links here'
    return a
  elseif st then
    a.unchanged = tilde(link) .. ' exists and is not this orch; left alone'
    return a
  end
  local other = vim.fn.exepath('orch')
  if other ~= '' and realpath(other) == BIN then
    a.unchanged = 'orch is on PATH already at ' .. tilde(other)
    return a
  end
  a.preview[1] = '+ symlink ' .. tilde(link) .. ' -> ' .. tilde(BIN)
  a.done = 'linked ' .. tilde(link)
  a.apply = function()
    vim.fn.mkdir(dir, 'p')
    assert(uv.fs_symlink(BIN, link))
  end
  return a
end

-- Options and plan

local PART = {
  ['claude-code'] = 'claude-code',
  claude = 'claude-code',
  hooks = 'claude-code',
  tmux = 'tmux',
  path = 'path',
}
local ORDER = { 'claude-code', 'tmux', 'path' }

-- words: the part names; flags: { global, yes, dir }.
function M.options(mode, words, flags)
  local o = { parts = {}, global = flags.global, yes = flags.yes }
  for _, w in ipairs(words) do
    if w == 'global' or w == '--global' then
      o.global = true
    elseif w == '--yes' or w == '-y' then
      o.yes = true
    elseif PART[w] then
      o.parts[PART[w]] = true
    else
      error('unknown part "' .. w .. '"; parts: claude-code tmux path'
        .. ' global', 0)
    end
  end
  if next(o.parts) == nil then
    o.parts = { ['claude-code'] = true }
    if mode == 'init' then
      o.parts.tmux, o.parts.path = true, true
    else
      o.tmux_if_last = true
    end
  end
  local dir = flags.dir or uv.cwd()
  o.root = log.repo_root(dir)
  o.git = exists(o.root .. '/.git')
  return o
end

-- The settings files, other than the one this uninit edits, that still
-- hold orch hooks: every project root the logs recorded, and the global.
local function others_with_hooks(o)
  local mine = realpath(settings_path(o)) or settings_path(o)
  local files = { home() .. '/.claude/settings.json' }
  for _, p in ipairs(log.projects()) do
    local r = log.root_of(p)
    if r then
      files[#files + 1] = r .. '/.claude/settings.local.json'
    end
  end
  local out, seen = {}, {}
  for _, f in ipairs(files) do
    local rf = realpath(f) or f
    if rf ~= mine and not seen[rf] then
      seen[rf] = true
      local have = count_ours(f)
      if have and have > 0 then
        out[#out + 1] = tilde(f)
      end
    end
  end
  return out
end

-- Plain uninit takes the machine-wide tmux block only with the last
-- project's hooks; naming tmux takes it regardless.
local function tmux_if_last(o)
  local others = others_with_hooks(o)
  if #others == 0 then
    local a = tmux_action('uninit')
    table.insert(a.notes, 1, 'removed: no other project has orch hooks')
    return a
  end
  return {
    part = 'tmux',
    title = tilde(M.tmux_conf()),
    preview = {},
    notes = { 'still used by: ' .. table.concat(others, ', ') },
    unchanged = 'kept: other projects still have orch hooks'
      .. ' (orch uninit tmux removes it anyway)',
  }
end

function M.plan(mode, o)
  local plan = { mode = mode, o = o }
  local make = {
    ['claude-code'] = function()
      return settings_action(o, mode)
    end,
    tmux = function()
      return tmux_action(mode)
    end,
    path = function()
      return path_action(mode)
    end,
  }
  for _, p in ipairs(ORDER) do
    if o.parts[p] then
      plan[#plan + 1] = make[p]()
    end
  end
  if o.tmux_if_last then
    plan[#plan + 1] = tmux_if_last(o)
  end
  return plan
end

local function changes(plan)
  local n = 0
  for _, a in ipairs(plan) do
    if not a.unchanged then
      n = n + 1
    end
  end
  return n
end
M.changes = changes

function M.plan_lines(plan)
  local L = {}
  local where = plan.o.global and 'global' or tilde(plan.o.root)
  L[1] = ('orch %s  (project: %s%s)'):format(plan.mode, where,
    (plan.o.global or plan.o.git) and '' or ', not a git repo')
  for _, a in ipairs(plan) do
    L[#L + 1] = ''
    L[#L + 1] = ('%-12s %s'):format(a.part, a.title)
    if a.unchanged then
      L[#L + 1] = '  no change: ' .. a.unchanged
    else
      local max = 14
      for i, l in ipairs(a.preview) do
        if i > max then
          L[#L + 1] = ('  … %d more'):format(#a.preview - max)
          break
        end
        L[#L + 1] = '  ' .. l
      end
      if a.new == false then
        L[#L + 1] = '  (left empty: the file is deleted)'
      elseif a.old and a.new and a.part ~= 'path' then
        L[#L + 1] = '  backup: ' .. tilde(a.path) .. '.bak'
      end
    end
    for _, n in ipairs(a.notes) do
      L[#L + 1] = '  note: ' .. n
    end
  end
  return L
end

function M.apply(plan)
  local L = {}
  for _, a in ipairs(plan) do
    if not a.unchanged then
      if a.apply then
        a.apply()
      else
        if a.old then
          write_file(a.path .. '.bak', a.old)
        end
        if a.new == false then
          assert(uv.fs_unlink(realpath(a.path) or a.path))
        else
          write_file(a.path, a.new)
        end
      end
      L[#L + 1] = '✓ ' .. a.part .. ': ' .. a.done
      if a.after then
        L[#L + 1] = '  ' .. a.after()
      end
    end
  end
  if plan.mode == 'init' then
    L[#L + 1] = 'undo: :Orch uninit (or orch uninit'
      .. (plan.o.global and ' global' or '') .. '); .bak files keep the'
      .. ' previous content'
  else
    L[#L + 1] = 'the .bak files are kept'
  end
  return L
end

-- Doctor

function M.doctor(o)
  local R = {}
  local function check(ok, what, fix)
    R[#R + 1] = { ok = ok, what = what, fix = fix }
  end
  local where = {}
  for _, p in ipairs({
    o.root .. '/.claude/settings.local.json',
    home() .. '/.claude/settings.json',
  }) do
    local have, want = count_ours(p)
    if have == nil then
      check(false, tilde(p) .. ': ' .. tostring(want), 'fix the JSON')
    elseif has_retired(p) then
      check(false, 'retired inbox hook in ' .. tilde(p), 'orch init'
        .. ' claude-code' .. (p:find('settings.json$') and ' global' or ''))
    end
    if have and have > 0 then
      where[#where + 1] = ('%s (%d/%d)'):format(tilde(p), have, want)
      if have < want then
        check(false, 'hooks partly in ' .. tilde(p), 'orch init claude-code'
          .. (p:find('settings.json$') and ' global' or ''))
      end
    end
  end
  check(#where > 0, 'Claude Code hooks: '
    .. (#where > 0 and table.concat(where, ', ') or 'none for this project'),
    'orch init claude-code')
  for _, s in ipairs({ EVENT, MENTION }) do
    check(uv.fs_access(s, 'X') == true, 'hook script ' .. tilde(s),
      'chmod +x ' .. tilde(s))
  end
  local conf = M.tmux_conf()
  local _, block = split_block(read_file(conf) or '')
  check(block ~= nil, 'tmux block in ' .. tilde(conf), 'orch init tmux')
  local live = tmux_live('status-right')
  if live == nil then
    R[#R + 1] = { skip = true, what = 'tmux not running: sourced not checked' }
  else
    check(live:find(SUFFIX, 1, true) ~= nil, 'tmux status-right has orch',
      block and ('tmux source-file ' .. tilde(conf)) or 'orch init tmux')
  end
  local exe = vim.fn.exepath('orch')
  if exe == '' then
    check(false, 'orch on PATH', 'orch init path')
  else
    check(realpath(exe) == BIN, 'orch on PATH: ' .. tilde(exe),
      'that orch is not ' .. tilde(BIN) .. '; remove it, then orch init path')
  end
  local dir = log.home()
  local d = dir
  while not exists(d) and d:find('/') do
    d = d:match('^(.*)/[^/]*$')
  end
  check(vim.fn.filewritable(d) == 2, 'log dir writable: ' .. tilde(dir),
    'chmod u+w ' .. tilde(d))
  if vim.fn.executable('jq') == 1 then
    check(true, 'jq (optional)')
  else
    R[#R + 1] = { skip = true, what = 'jq not found (optional): big hook'
      .. ' payloads are cut to their ids' }
  end
  return R
end

function M.doctor_lines(R)
  local L, bad = {}, 0
  for _, r in ipairs(R) do
    if r.skip then
      L[#L + 1] = '- ' .. r.what
    elseif r.ok then
      L[#L + 1] = '✓ ' .. r.what
    else
      bad = bad + 1
      L[#L + 1] = '✗ ' .. r.what .. '   fix: ' .. r.fix
    end
  end
  return L, bad
end

function M.lazy_spec()
  return ("{ dir = '%s', name = 'orch.nvim', cmd = 'Orch', opts = {} },")
    :format(tilde(ROOT))
end

-- Front ends

local function cli_out(lines)
  io.stdout:write(table.concat(lines, '\n'), '\n')
end

function M.cli(mode, words, flags)
  if mode == 'init' and flags.nvim then
    cli_out({
      'Neovim, first install only: add this to your lazy.nvim specs,'
        .. ' restart, then :Orch init does the rest.',
      '',
      '  ' .. M.lazy_spec(),
    })
    return 0
  end
  local o = M.options(mode, words, flags)
  if mode == 'doctor' then
    local L, bad = M.doctor_lines(M.doctor(o))
    cli_out(L)
    return bad == 0 and 0 or 1
  end
  local plan = M.plan(mode, o)
  cli_out(M.plan_lines(plan))
  if changes(plan) == 0 then
    cli_out({ '', 'nothing to do' })
    return 0
  end
  if not o.yes then
    io.stdout:write('\n[y] apply  [n] cancel: ')
    io.stdout:flush()
    local ans = io.stdin:read('*l')
    if not ans or not ans:match('^%s*[yY]') then
      cli_out({ 'cancelled; nothing written' })
      return 1
    end
  end
  cli_out({ '' })
  cli_out(M.apply(plan))
  return 0
end

local function show_float(lines, title)
  local api = vim.api
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local w = 20
  for _, l in ipairs(lines) do
    w = math.max(w, api.nvim_strwidth(l))
  end
  w = math.min(w + 2, vim.o.columns - 4)
  local h = math.min(#lines, vim.o.lines - 6)
  local win = api.nvim_open_win(buf, false, {
    relative = 'editor',
    row = math.max(0, math.floor((vim.o.lines - h) / 2) - 2),
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = h,
    style = 'minimal',
    border = 'rounded',
    title = title,
    title_pos = 'left',
  })
  return win, buf
end

local function buffer_dir()
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= '' and vim.bo.buftype == '' then
    local d = vim.fn.fnamemodify(name, ':p:h')
    if exists(d) then
      return d
    end
  end
  return vim.fn.getcwd()
end

-- :Orch init|uninit|doctor [parts]
function M.nvim(mode, args)
  local words = vim.split(vim.trim(args or ''), '%s+', { trimempty = true })
  local ok, err = pcall(function()
    local o = M.options(mode, words, { dir = buffer_dir() })
    if mode == 'doctor' then
      local L, bad = M.doctor_lines(M.doctor(o))
      vim.notify(table.concat(L, '\n'),
        bad == 0 and vim.log.levels.INFO or vim.log.levels.WARN)
      return
    end
    local plan = M.plan(mode, o)
    local L = M.plan_lines(plan)
    if changes(plan) == 0 then
      L[#L + 1] = ''
      L[#L + 1] = 'nothing to do'
      vim.notify(table.concat(L, '\n'))
      return
    end
    if not o.yes then
      local win, buf = show_float(L, ' orch ' .. mode .. ' ')
      vim.cmd.redraw()
      local choice = vim.fn.confirm('orch ' .. mode .. ': write these?',
        '&yes, apply\n&no, cancel', 2)
      pcall(vim.api.nvim_win_close, win, true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      if choice ~= 1 then
        vim.notify('orch ' .. mode .. ': cancelled; nothing written')
        return
      end
    end
    vim.notify(table.concat(M.apply(plan), '\n'))
  end)
  if not ok then
    vim.notify('orch ' .. mode .. ': ' .. tostring(err), vim.log.levels.ERROR)
  end
end

M._json = { decode = decode, encode = encode }

return M
