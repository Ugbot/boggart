-- bmux.threadclient against a real `boggart serve --socket` (BMUX-149,
-- BMUX-158, BTEAM-54, BMUX-198): open a thread, read its diff (untracked file
-- as A), commit with confirmation, refuse a pull request with nothing to
-- propose, open one through a fake gh (argv only, head = the thread branch,
-- base = main), see the PR on the thread and its list row, refuse a thread on
-- a protected branch, and remove a dirty thread only with discard.
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local proc = require 'proc'; local json = require 'json'
local Client = require 'bmux.threadclient'
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write('  FAIL: ', msg, '\n') end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format('%s (got %s, want %s)', msg, tostring(a), tostring(b))) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local p = io.popen(cmd .. ' 2>&1'); local s = p:read('a'); p:close(); return s end
local function write_file(path, s) local f = assert(io.open(path, 'w')); f:write(s); f:close() end
local function read_file(path) local f = io.open(path, 'r'); if not f then return nil end; local s = f:read('a'); f:close(); return s end

local SG = dofile('tests/scratch_guard.lua')('thr')
local dir = SG.root
local socket = dir .. '/sock'
local daemon, client
local function await(check, label)
  local deadline = uv.hrtime() + 60e9   -- an op here is several git and gh processes
  repeat uv.run('nowait'); if check() then return true end; uv.sleep(5) until uv.hrtime() > deadline
  error((label or 'deadline') .. '\n' .. (read_file(dir .. '/serve.log') or ''))
end
local function call(fn)
  local done, why, value, status = false
  fn(function(e, v, s) done, why, value, status = true, e, v, s end)
  await(function() return done end, 'request')
  return why, value, status
end
local function good(fn, label)
  local why, value = call(fn)
  ck(not why, (label or 'request') .. ': ' .. tostring(why and why.message))
  return value
end
local function op_done(id, op)
  local result
  await(function()
    local _, v = call(function(cb) client:op(id, op, cb) end)
    if v and v.op and v.op.state ~= 'running' then result = v.op; return true end
  end, 'op ' .. tostring(op))
  return result
end

local ok, err = xpcall(function()
  -- repository with a bare origin whose HEAD is main
  local origin, repo = dir .. '/origin.git', dir .. '/repo'
  sh('git init -q --bare -b main ' .. q(origin))
  sh('git init -q -b main ' .. q(repo))
  local G = 'git -C ' .. q(repo) .. ' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
  write_file(repo .. '/a.txt', 'one\n')
  sh(G .. 'add -A'); sh(G .. 'commit -q -m init')
  sh(G .. 'remote add origin ' .. q(origin)); sh(G .. 'push -q -u origin main'); sh(G .. 'remote set-head origin main')
  -- a fake gh: records the argv of the call that opens the PR (the serve may be
  -- looking a PR up at the same moment), prints a PR URL
  local ghlog = dir .. '/gh.log'
  write_file(dir .. '/gh', '#!/bin/sh\n[ "$2" = create ] && for a in "$@"; do printf "%s\\n" "$a"; done > ' .. q(ghlog)
    .. '\necho "Creating pull request"\necho "https://github.com/o/r/pull/7"\n')
  sh('chmod 755 ' .. q(dir .. '/gh'))
  assert(uv.fs_mkdir(dir .. '/home', 448))
  daemon = proc.start('exec env HOME=' .. q(dir .. '/home') .. ' BOGGART_HOME=' .. q(dir .. '/home/.boggart')
    .. ' BOGGART_GH=' .. q(dir .. '/gh') .. ' GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid'
    .. ' GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid ' .. q(uv.exepath()) .. ' serve --socket ' .. q(socket)
    .. ' > ' .. q(dir .. '/serve.log') .. ' 2>&1', 120)
  -- serve binds the socket, then makes it private; the client refuses one
  -- that is not private yet, so wait for the mode too
  await(function() local i = uv.fs_lstat(socket); return i and i.type == 'socket' and i.mode & 63 == 0 end, 'socket')
  client = Client.new { socket = socket }

  -- events arrive on the feed
  local events = {}
  client:watch { on_event = function(e) events[#events + 1] = e end }

  local created = good(function(cb) client:create({ repo = repo, title = 'demo' }, cb) end, 'create')
  local t = created.thread
  ck(t and Client.valid_id(t.id), 'thread id')
  ck(t.branch:find('^boggart/demo%-'), 'branch boggart/demo-*: ' .. tostring(t.branch))
  eq(t.diff.files, 0, 'a fresh thread has a zero diff at once')
  eq(#t.prs, 0, 'no PR yet')

  -- an untracked file shows in the diff as A
  write_file(t.cwd .. '/new.txt', 'x\ny\n')
  local d = good(function(cb) client:diff(t.id, cb) end, 'diff')
  eq(#d.files, 1, 'one file in the diff'); eq(d.files[1].status, 'A', 'untracked file is A')
  ck(d.patch:find('+y', 1, true), 'patch carries the hunk')

  -- nothing to propose before a commit
  local why = call(function(cb) client:pr(t.id, {}, cb) end)
  ck(why and why.code == 'conflict' and why.message:find('nothing to propose', 1, true),
    'PR with no commits refused: ' .. tostring(why and why.message))

  -- commit (confirmed by the surface), then the PR
  local c = good(function(cb) client:commit(t.id, 'feat: C', cb) end, 'commit')
  local cop = op_done(t.id, c.op.id)
  eq(cop.state, 'done', 'commit op done'); eq(cop.result.message, 'feat: C', 'commit message')
  local body = sh('git -C ' .. q(t.cwd) .. ' log -1 --format=%B')
  ck(body:find('Boggart-Thread: ' .. t.id, 1, true), 'commit carries the thread trailer')

  local p = good(function(cb) client:pr(t.id, { title = 'My title' }, cb) end, 'pr')
  local pop = op_done(t.id, p.op.id)
  eq(pop.state, 'done', 'pr op done: ' .. tostring(pop.error))
  eq(pop.result and pop.result.url, 'https://github.com/o/r/pull/7', 'PR url')
  eq(pop.result and pop.result.number, 7, 'PR number')
  local argv = read_file(ghlog) or ''
  local want = 'pr\ncreate\n--head\n' .. t.branch .. '\n--base\nmain\n--title\nMy title\n--body\n'
  ck(argv:sub(1, #want) == want,
    'gh argv: head is the thread branch, base main, title passed: ' .. argv)
  ck(argv:find('Boggart-Thread: ' .. t.id, 1, true), 'PR body names the thread')
  ck(sh('git -C ' .. q(origin) .. ' rev-parse --verify -q refs/heads/' .. t.branch):match('^%x+'), 'branch reached origin')
  eq(sh('git -C ' .. q(origin) .. ' rev-parse main'), sh(G .. 'rev-parse main'), 'origin main untouched')
  local got = good(function(cb) client:get(t.id, cb) end, 'get')
  eq(got.thread.prs[1] and got.thread.prs[1].url, 'https://github.com/o/r/pull/7', 'PR stored on the thread')
  local list = good(function(cb) client:list(cb) end, 'list')
  local row
  for _, r in ipairs(list.threads) do if r.id == t.id then row = r end end
  eq(row and row.prs[1] and row.prs[1].number, 7, 'list row carries the PR number')
  local rows = require('bmux.threadview').rows(list.threads)
  ck(table.concat(rows[1].badges, ' '):find('#7', 1, true), 'sidebar badge #7')
  -- the Threads home's / filter is the route's ?q= (BMUX-210 #6244)
  local hit = good(function(cb) client:list(cb, 'all', '#7') end, 'list q=#7')
  eq(#hit.threads == 1 and hit.threads[1].id, t.id, 'the filter finds the thread by its PR number')
  hit = good(function(cb) client:list(cb, 'all', 'no such words at all') end, 'list q=none')
  eq(#hit.threads, 0, 'a filter nothing matches lists nothing')
  await(function() for _, e in ipairs(events) do if e.event == 'thread:pr_opened' and e.thread_id == t.id then return true end end end,
    'thread:pr_opened on the feed')

  -- a thread on a protected branch never opens a PR (nor commits)
  local m = good(function(cb) client:create({ repo = repo, title = 'on master', branch = 'master' }, cb) end, 'create master')
  write_file(m.thread.cwd .. '/b.txt', 'b\n')
  why = call(function(cb) client:pr(m.thread.id, {}, cb) end)
  ck(why and why.code == 'forbidden', 'PR from master refused: ' .. tostring(why and why.message))
  why = call(function(cb) client:commit(m.thread.id, 'x', cb) end)
  ck(why and why.code == 'forbidden', 'commit onto master refused')

  -- remove: dirty refused, discard honoured
  why = call(function(cb) client:remove(m.thread.id, false, cb) end)
  eq(why and why.code, 'dirty', 'remove on a dirty thread refused')
  local removed = good(function(cb) client:remove(m.thread.id, true, cb) end, 'remove discard')
  eq(removed.thread.state, 'removed', 'removed with discard')

  -- approvals: an unknown request id is a 404, ids with ':' travel encoded
  why = call(function(cb) client:decide(t.id, 'perm:999', 'approve', cb) end)
  eq(why and why.status, 404, 'unknown ask is 404')
end, debug.traceback)
if client then client:close() end
if daemon then daemon:kill(); daemon:wait() end
uv.run('nowait')
for _, left in ipairs(SG.finish()) do ck(false, left) end
if not ok then io.write('bmux_threads_client: ', tostring(err), '\n'); os.exit(1) end
if fails > 0 then io.write('bmux_threads_client: ', fails, ' failure(s)\n'); os.exit(1) end
io.write('bmux_threads_client: ok\n')
