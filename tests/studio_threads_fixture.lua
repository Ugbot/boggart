-- studio_threads_fixture.lua -- shared setup for the Studio thread suites
-- (studio_threads, studio_review, studio_timeline, studio_thread_from_ticket).
-- Runs inside boggart-studio (BOGGART_STUDIO_SCRIPT), on a core thread:
--
--   * a private HOME/BOGGART_HOME (0700) under a short /tmp/t15-s9-* path
--   * a scratch repository with a bare origin, a fake gh on BOGGART_GH
--   * the stand-in Messages API (tests/fixtures/http/messages_server.py)
--   * `boggart serve --socket` (the same server a bmux layout joins), joined
--     by Studio as its configured bmux server
--
--   local F = dofile('tests/studio_threads_fixture.lua')('studio_threads')
--   F.run(function() ... end)   -- stops everything it started, then quits
--
-- F.request(method, path, body) talks to the serve directly (the test's own
-- view of the API); the UI under test goes through core.threadstore.
local application = require 'core'
local json = require 'json'

return function(name, opts)
  opts = opts or {}
  local F = { name = name }
  local core = require 'core'
  local uv = require 'uv'
  local proc = require 'proc'
  local Native = require 'terminal.client'
  local config = require 'core.config'
  local launcher = require 'core.agentlauncher'

  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  F.q = q
  function F.sh(cmd) local p = io.popen(cmd .. ' 2>&1'); local s = p:read('a'); p:close(); return s end
  function F.git(dir, args) return (F.sh('git -C ' .. q(dir) .. ' ' .. args):gsub('%s+$', '')) end
  function F.write(path, s) local f = assert(io.open(path, 'w')); f:write(s); f:close() end
  function F.read(path) local f = io.open(path, 'r'); if not f then return nil end; local s = f:read('a'); f:close(); return s end
  function F.tick() core.redraw = true; coroutine.yield(0) end
  function F.await(check, label, seconds)
    local until_at = system.get_time() + (seconds or 30)
    repeat F.tick(); local v = check(); if v then return v end until system.get_time() > until_at
    error((label or 'deadline') .. '; serve log: ' .. tostring(F.read(F.root .. '/serve.log') or ''):sub(-1500))
  end
  function F.key(k, mods)
    system._test_event { type = 'keypressed', key = k, modifiers = mods or 0 }
    system._test_event { type = 'keyreleased', key = k, modifiers = mods or 0 }
  end
  function F.click_rect(r)
    local x, y = math.floor(r.x + r.w / 2), math.floor(r.y + r.h / 2)
    system._test_event { type = 'mousepressed', button = 1, x = x, y = y }
    system._test_event { type = 'mousereleased', button = 1, x = x, y = y }
    F.tick()
  end
  -- type into the command view and submit
  function F.enter(text, label)
    F.await(function() return core.active_view == core.command_view and (not label or core.command_view.label:find(label, 1, true)) end,
      'command view ' .. tostring(label))
    core.command_view:set_text(text); F.key('Return'); F.tick()
  end

  -- the serve, the test's own channel
  function F.request(method, path, body)
    local done, why, value, status = false
    F.admin:request(method, path, body, function(e, v, s) done, why, value, status = true, e, v, s end)
    F.await(function() return done end, method .. ' ' .. path)
    return why, value, status
  end
  function F.ok(method, path, body)
    local why, value = F.request(method, path, body)
    assert(not why, method .. ' ' .. path .. ': ' .. tostring(why and (why.message or why.code)))
    return value
  end
  function F.thread(id) return F.ok('GET', '/threads/' .. id).thread end
  -- a prompt as the agent's turn; every parked approval is approved until the
  -- thread is idle again
  function F.turn(id, text)
    F.ok('POST', '/threads/' .. id .. '/prompt', { text = text, approvals = 'park' })
    F.await(function()
      local t = F.thread(id)
      if t.active_turn == json.null or t.active_turn == nil then return true end
      local ap = F.ok('GET', '/threads/' .. id .. '/approvals').approvals
      if ap and ap[1] then F.request('POST', '/threads/' .. id .. '/approvals/' .. ap[1].request_id:gsub(':', '%%3A'), { decision = 'approve' }) end
    end, 'turn ' .. text, 60)
  end

  function F.setup()
    math.randomseed(os.time() + math.floor(os.clock() * 1e6))
    F.root = string.format('/tmp/t15-s9-%s-%d', name:gsub('^studio_', ''), math.random(1, 1e8))
    local root = F.root
    os.execute(string.format('mkdir -p %s/home/.boggart %s/gh && chmod 700 %s %s/home %s/home/.boggart',
      q(root), q(root), q(root), q(root), q(root)))
    F.home, F.bhome, F.D = root .. '/home', root .. '/home/.boggart', root .. '/gh'
    F.cwd = core.project_dir
    -- the repository and its bare origin
    F.origin, F.repo = root .. '/origin.git', root .. '/repo'
    F.sh('git init -q --bare -b main ' .. q(F.origin))
    F.sh('git init -q -b main ' .. q(F.repo))
    F.G = 'git -C ' .. q(F.repo) .. ' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
    F.write(F.repo .. '/a.txt', 'one\ntwo\nthree\n')
    -- the suites commit in worktrees too, and a CI machine has no identity
    F.sh(F.G .. 'config user.name t'); F.sh(F.G .. 'config user.email t@example.invalid')
    F.sh(F.G .. 'add -A'); F.sh(F.G .. 'commit -q -m init')
    F.sh(F.G .. 'remote add origin ' .. q(F.origin)); F.sh(F.G .. 'push -q -u origin main')
    F.sh(F.G .. 'remote set-head origin main')
    F.env = string.format('env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_URL -u BOGGART_SERVE_SOCKET HOME=%s BOGGART_HOME=%s '
      .. 'GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t '
      .. 'GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key '
      .. 'BOGGART_GH=%s FAKEGH_DIR=%s', q(F.home), q(F.bhome), q(F.cwd .. '/tests/fixtures/fake_gh.sh'), q(F.D))
  end

  -- run a Lua snippet with the serve's BOGGART_HOME (seed the tracker)
  function F.eval(code)
    local path = F.root .. '/eval.lua'
    F.write(path, code)
    return F.sh(string.format('cd %s && %s %s --eval %s </dev/null', q(F.root), F.env, q(launcher.boggart_command()), q(path)))
  end

  function F.start_model(script)
    F.reqlog = F.root .. '/requests.jsonl'
    F.write(F.root .. '/script.json', json.encode(script or { { text = 'ok' } }))
    F.srv = io.popen(string.format('python3 %s %s 170 %s', q(F.cwd .. '/tests/fixtures/http/messages_server.py'),
      q(F.reqlog), q(F.root .. '/script.json')), 'r')
    F.mport = tonumber(F.srv:read('l'))
    assert(F.mport, 'stand-in model started')
    F.env = F.env .. ' ANTHROPIC_BASE_URL=http://127.0.0.1:' .. F.mport
  end

  function F.start_serve()
    F.socket = F.root .. '/s.sock'
    F.daemon = proc.start('cd ' .. q(F.root) .. ' && exec ' .. F.env .. ' ' .. q(launcher.boggart_command())
      .. ' serve --socket ' .. q(F.socket) .. ' --model claude-test-local >>' .. q(F.root .. '/serve.log') .. ' 2>&1', 170)
    -- the serve binds, then makes the socket owner-only; the client refuses one
    -- it can still see as group/world-accessible, so wait for both
    F.await(function() local i = uv.fs_lstat(F.socket); return i and i.type == 'socket' and i.mode & 63 == 0 end, 'serve socket')
    -- 30 s: the deadline bounds a hang. POST /threads makes a worktree, and
    -- the 5 s default ran out on a loaded machine (deadline exceeded).
    F.admin = Native.new { socket = F.socket, timeout_ms = 30000 }
    local ready, probing = false, false
    F.await(function()
      if not ready and not probing then
        probing = true
        F.admin:request('GET', '/health', nil, function(e, v) probing = false; ready = not e and v and v.ok end)
      end
      return ready
    end, 'serve health')
  end

  -- Studio joins the serve as its configured bmux server
  function F.join()
    local shell = require 'shell'
    local ws = require 'shell.workspaces.bmux'
    F.old_config = config.bmux_server
    config.bmux_server = { socket = F.socket }
    shell.switch('edit'); shell.switch('bmux')
    F.await(function() return ws.session and ws.session.client and ws.session.client.status == 'live' end, 'joined bmux server')
    F.ws = ws
    return ws.session
  end

  function F.stop()
    local ws = package.loaded['shell.workspaces.bmux']
    if F.old_config ~= nil then config.bmux_server = F.old_config end
    local tv = package.loaded['core.threadsview']
    if ws and ws.session then pcall(function() ws.session:disconnect() end) end
    if F.admin then pcall(function() F.admin:close() end); F.admin = nil end
    if F.daemon and not F.daemon.done then
      pcall(uv.kill, F.daemon.pid, 'sigterm')
      local until_at = system.get_time() + 8
      while not F.daemon.done and system.get_time() < until_at do pcall(function() F.daemon:poll() end); coroutine.yield(0.05) end
      if not F.daemon.done then pcall(function() F.daemon:kill('sigkill'); F.daemon:wait() end) end
    end
    if F.mport then os.execute(string.format('curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1', F.mport)) end
    if F.srv then pcall(function() F.srv:close() end); F.srv = nil end
    local _ = tv
  end

  function F.run(body)
    local ok, why = xpcall(function()
      core.project_dir = system.absolute_path('.')
      F.setup()
      if opts.before_serve then opts.before_serve(F) end
      F.start_model(opts.script)
      F.start_serve()
      F.join()
      body(F)
    end, debug.traceback)
    F.stop()
    if ok then
      os.execute('rm -rf ' .. q(F.root))
      print('ok  ' .. name)
    else
      io.stderr:write(tostring(why), '\n(logs in ', tostring(F.root), ')\n')
      rawset(_G, 'STUDIO_BOOT_FAILED', true)
    end
    application.quit(true)
  end
  return F
end
