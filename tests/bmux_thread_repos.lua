-- bmux_thread_repos: the bmux half of multi-repo threads (BMUX-221) on the
-- Threads home, against a real `boggart serve --socket` and two scratch
-- repositories.
--   * a multi-repo row carries its repository names; b steps through them
--     and back to all, and the diff panel shows the picked repository
--   * commit with a repository picked commits there alone; with all, every
--     repository, and a commit that fails in one is reported per repository
--     with the server's warning
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local proc = require 'proc'; local json = require 'json'
local Client = require 'bmux.threadclient'; local View = require 'bmux.threadview'
local Threads = require 'bmux.tuithreads'
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write('  FAIL: ', msg, '\n') end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format('%s (got %s, want %s)', msg, tostring(a), tostring(b))) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local p = io.popen(cmd .. ' 2>&1'); local s = p:read('a'); p:close(); return s end
local function write_file(path, s) local f = assert(io.open(path, 'w')); f:write(s); f:close() end
local function read_file(path) local f = io.open(path, 'r'); if not f then return nil end; local s = f:read('a'); f:close(); return s end

-- pure: names only for a thread in several repositories, plain names only
eq(View.repo_names(nil), nil, 'no repos: nil')
eq(View.repo_names({ { name = 'app' } }), nil, 'one repository: nil')
eq(table.concat(View.repo_names({ { name = 'app' }, { name = 'lib' }, { name = 'x\27[2J' } }), ','), 'app,lib',
  'names, a hostile one dropped')
ck(View.ship_text('thread:committed', { sha = 'abcdef1234567890', branch = 'b',
  repos = { { name = 'app', sha = 'a' }, { name = 'lib', error = 'hook' } } }):find('app, lib FAILED', 1, true),
  'the ship line names each repository')

local dir = assert(uv.fs_mkdtemp('/tmp/t15-bmux-mr-XXXXXX'))
local socket = dir .. '/sock'
local daemon, ui
local function await(check, label, secs)
  local deadline = uv.hrtime() + (secs or 30) * 1e9
  repeat uv.run('nowait'); if check() then return true end; uv.sleep(5) until uv.hrtime() > deadline
  ck(false, (label or 'deadline') .. '\n' .. (read_file(dir .. '/serve.log') or ''):sub(-2000))
  return false
end
local function key(ch) ui:input({ type = 'key', key = 'char', char = ch }) end
local function special(k) ui:input({ type = 'key', key = k }) end
local function paste(s) ui:input({ type = 'paste', text = s }) end
local function diff_text(id)
  local d = ui.diffs[id]; local out = {}
  for _, l in ipairs(d and d.lines or {}) do out[#out + 1] = l.text end
  return table.concat(out, '\n')
end

local ok, err = xpcall(function()
  local function repo(name)
    local origin, path = dir .. '/' .. name .. '.git', dir .. '/' .. name
    sh('git init -q --bare -b main ' .. q(origin))
    sh('git init -q -b main ' .. q(path))
    local G = 'git -C ' .. q(path) .. ' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
    write_file(path .. '/a.txt', 'one\n'); sh(G .. 'add -A'); sh(G .. 'commit -q -m init')
    sh(G .. 'remote add origin ' .. q(origin)); sh(G .. 'push -q -u origin main'); sh(G .. 'remote set-head origin main')
    return path, G
  end
  local A = repo('app')
  local B, GB = repo('lib')
  assert(uv.fs_mkdir(dir .. '/home', 448))
  daemon = proc.start('exec env HOME=' .. q(dir .. '/home') .. ' BOGGART_HOME=' .. q(dir .. '/home/.boggart')
    .. ' ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:9'
    .. ' GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid'
    .. ' GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid ' .. q(uv.exepath())
    .. ' serve --socket ' .. q(socket) .. ' --model claude-test-local > ' .. q(dir .. '/serve.log') .. ' 2>&1', 120)
  await(function() local i = uv.fs_lstat(socket); return i and i.type == 'socket' end, 'socket')

  local client = Client.new { socket = socket }
  -- The socket file appears at bind, before the serve listens: on a loaded
  -- machine a request in that gap is refused. Wait for one to be answered.
  local up, asked = false, false
  await(function()
    if not asked then
      asked = true
      client:list(function(e) asked = false; up = e == nil or e.kind ~= 'transport' end)
    end
    return up
  end, 'the serve answers')
  local created
  client:create({ repo = A, repos = { B }, title = 'two', base = 'main' }, function(e, v) created = v or { error = e } end)
  await(function() return created end, 'create')
  local th = created and created.thread or {}
  local tid = th.id
  ck(tid and type(th.repos) == 'table' and #th.repos == 2, 'a thread in two repositories [' .. json.encode(created or {}) .. ']')
  local acwd, bcwd = th.cwd, th.repos and th.repos[2] and th.repos[2].cwd
  write_file(acwd .. '/a1.txt', 'app change\n')
  write_file(bcwd .. '/b1.txt', 'lib change\n')

  ui = Threads.new({ opts = { socket = socket }, dirty = false })
  ui:open()

  -- n: the New thread form posts title, repository, base, branch and model
  -- (BMUX-149); a line it cannot read posts nothing and keeps the form open
  key('n'); paste('demo'); special('enter')
  ui.editor.input:_set(A); special('enter')
  paste('main nonsense'); special('enter')
  ck(ui.editor and ui.editor.title:find('base', 1, true) and tostring(ui.message):find('nonsense', 1, true),
    'an unknown word is named and the form stays [' .. tostring(ui.message) .. ']')
  ui.editor.input:_set('main branch=fix/demo model=claude-test-local'); special('enter')
  local function demo() for _, t in ipairs(ui.threads) do if t.title == 'demo' then return t end end end
  -- the list may show it before the reply arrives, and the reply selects it
  if await(function() return demo() and ui.selected_id == demo().id end, 'the new thread is listed and selected') then
    eq(demo().branch, 'fix/demo', 'on the branch asked for'); eq(demo().base, 'main', 'from the base asked for')
    eq(demo().model, 'claude-test-local', 'with the model asked for')
  end
  local function row() for _, r in ipairs(ui.rows) do if r.id == tid then return r end end end
  await(function() ui:refresh(); return row() end, 'the row is listed')
  ui.selected_id = tid
  eq(row().repos and table.concat(row().repos, ','), 'app,lib', 'the row names both repositories')
  local labels = {}
  for _, a in ipairs(ui:actions(row())) do labels[#labels + 1] = a.key .. ' ' .. a.text end
  ck(table.concat(labels, '|'):find('b Repo: all', 1, true), 'the actions offer the repository switcher [' .. table.concat(labels, '|') .. ']')

  key('d')
  await(function() return diff_text(tid):find('a1.txt', 1, true) end, 'the diff shows app by default')
  ck(not diff_text(tid):find('b1.txt', 1, true), '... not lib')
  key('b')
  eq(ui.repo_pick[tid], 'app', 'b picks the first repository')
  key('b')
  eq(ui.repo_pick[tid], 'lib', 'b again picks lib')
  ck(ui.message and ui.message:find('Repository lib', 1, true), 'and says so [' .. tostring(ui.message) .. ']')
  await(function() return diff_text(tid):find('b1.txt', 1, true) end, 'the diff shows lib')
  ck(not diff_text(tid):find('a1.txt', 1, true), '... not app')

  -- commit in lib alone
  key('c')
  ck(ui.editor and ui.editor.title:find('in lib', 1, true), 'the commit names the repository [' .. tostring(ui.editor and ui.editor.title) .. ']')
  paste('lib only'); special('enter')
  ck(ui.confirm and ui.confirm.text:find('in lib', 1, true), 'the confirmation names it too')
  key('y')
  await(function() return sh('git -C ' .. q(bcwd) .. ' log -1 --format=%s'):find('lib only', 1, true) end, 'lib has the commit')
  ck(sh('git -C ' .. q(acwd) .. ' log -1 --format=%s'):find('init', 1, true), 'app does not')
  -- The commit lands in git before the op ends. Until thread:committed
  -- arrives the thread is still busy, so a second commit started now is
  -- refused, and on a loaded machine the late event then overwrites that
  -- refusal in the message line.
  await(function() return ui.message and ui.message:find('Committed', 1, true) end, 'the lib commit is reported')

  -- back to all; a commit that fails in lib is reported per repository
  key('b')
  eq(ui.repo_pick[tid], nil, 'b past the last repository is all again')
  local hooks = dir .. '/hooks'; assert(uv.fs_mkdir(hooks, 448))
  write_file(hooks .. '/pre-commit', '#!/bin/sh\necho refused by hook >&2\nexit 1\n'); sh('chmod +x ' .. q(hooks .. '/pre-commit'))
  sh(GB .. 'config core.hooksPath ' .. q(hooks))
  write_file(bcwd .. '/b2.txt', 'more\n')
  key('c')
  ck(ui.editor and ui.editor.title:find('in every repository', 1, true), 'all: every repository')
  paste('both'); special('enter'); key('y')
  await(function() return ui.message and ui.message:find('NOT committed in lib', 1, true) end, 'the partial commit is reported')
  ck(ui.message and ui.message:find('app, lib FAILED', 1, true), 'per repository [' .. tostring(ui.message) .. ']')
  ck(sh('git -C ' .. q(acwd) .. ' log -1 --format=%s'):find('both', 1, true), 'app has the commit')
  client:close()
end, debug.traceback)
if not ok then fails = fails + 1; io.write('  FAIL: error: ', tostring(err), '\n') end
if ui then pcall(ui.close, ui) end
if daemon and not daemon.done then uv.kill(daemon.pid, 'sigterm'); daemon:wait() end
uv.run('nowait')
if fails == 0 then os.execute('rm -rf ' .. q(dir)); print('ok  bmux_thread_repos'); return 0 end
io.write('FAIL bmux_thread_repos: ', fails, ' check(s) failed (logs in ', dir, ')\n')
os.exit(1)
