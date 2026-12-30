-- tests/ctui_signals.lua -- the real `boggart --tui` under a terminal takes its
-- signals on the event loop (lua/tui.lua, BSWARM-90): a resize while it sleeps
-- repaints at the new width at once, and SIGTERM leaves through the normal
-- exit (session saved, terminal given back, exit status 143) rather than
-- killing the process. Keys arrive through a uv_tty on the loop. Then `--background` lowers the process priority and
-- /perf's report says so.
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local terminal = require 'terminal'

local dir = assert(uv.fs_mkdtemp(sys.tmpdir()..'/ctui-signals-XXXXXX'))
assert(uv.fs_mkdir(dir .. '/home', 448)); assert(uv.fs_mkdir(dir .. '/work', 448))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local child
local function rows()
  local out = {}; local _, n = child:geometry()
  for y = 1, n do
    local line = {}
    for _, c in ipairs(child:row(y).cells) do if c.width > 0 then line[#line + 1] = c.text end end
    out[y] = (table.concat(line):gsub('%s+$', ''))
  end
  return out
end
local function screen() return table.concat(rows(), '\n') end
local function status_row()
  for _, r in ipairs(rows()) do if r:find('ctx ', 1, true) and r:find(' agents', 1, true) then return r end end
end
local function await(check, label)
  local deadline = uv.hrtime() + 20e9
  repeat
    uv.run('nowait'); child:replies(); child:events()
    if check() then return end
    uv.sleep(10)
  until uv.hrtime() > deadline
  error((label or 'deadline') .. '\n' .. screen())
end

local ok, why = xpcall(function()
  child = assert(terminal.open{ cmd = uv.exepath(), args = { '--tui', '--model', 'claude-test-local' }, cwd = dir .. '/work',
    cols = 60, rows = 30, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color',
      'ANTHROPIC_API_KEY=test-key', 'ANTHROPIC_BASE_URL=http://127.0.0.1:9', 'PATH=' .. (os.getenv('PATH') or '') } })
  await(function() return status_row() ~= nil end, 'the cTUI paints its status line')
  -- let it settle into its idle sleep, then resize: only the SIGWINCH can wake it
  local d = uv.hrtime() + 1e9
  while uv.hrtime() < d do uv.run('nowait'); child:replies(); child:events(); uv.sleep(10) end
  local narrow = status_row()
  child:resize(160, 30)
  await(function() local r = status_row(); return r and #r > #narrow end,
    'a resize while idle repaints the status line at the new width (was: ' .. narrow .. ')')

  -- the keyboard reaches it through a uv_tty on the loop: typed text arrives,
  -- and /perf names the handle
  child:write('/perf\r')
  await(function() return screen():find('terminal input: uv_tty', 1, true) end,
    'typed /perf runs and reports the keyboard on a uv_tty')

  local pid = child:process_state().pid
  uv.kill(pid, 'sigterm')
  await(function() return child:process_state().exited end, 'SIGTERM ends the cTUI')
  local st = child:process_state()
  assert(st.term_signal == 0, 'SIGTERM no longer kills the process outright (signal ' .. tostring(st.term_signal) .. ')')
  assert(st.exit_status == 143, 'the exit status is 128+SIGTERM, got ' .. tostring(st.exit_status))
  await(function() return screen():find('resume this session', 1, true) end, 'the session is saved on the way out')
end, debug.traceback)
if child then child:close() end

-- background priority: --background lowers the nice value and /perf reports it
local probe = dir .. '/prio.lua'
local f = assert(io.open(probe, 'w'))
f:write([[
require("looplag").start()
local uv = require("uv")
io.write("nice=", tostring(uv.os_getpriority(0)), "\n")
io.write(require("looplag").report(), "\n")
]])
f:close()
local env = 'HOME=' .. q(dir .. '/home') .. ' BOGGART_HOME=' .. q(dir .. '/home/.boggart')
local p = io.popen(env .. ' ' .. q(uv.exepath()) .. ' --background --eval ' .. q(probe) .. ' 2>&1')
local out = p:read('a'); p:close()
local p2 = io.popen(env .. ' BOGGART_LOW_PRIORITY=1 ' .. q(uv.exepath()) .. ' --eval ' .. q(probe) .. ' 2>&1')
local out2 = p2:read('a'); p2:close()
-- BOGGART_BACKGROUND is the terminal's colours (lua/termtheme.lua), nothing else
local p3 = io.popen(env .. ' BOGGART_BACKGROUND=dark ' .. q(uv.exepath()) .. ' --eval ' .. q(probe) .. ' 2>&1')
local out3 = p3:read('a'); p3:close()
os.execute('rm -rf ' .. q(dir))
assert(ok, why)
local nice = tonumber(out:match('nice=(%-?%d+)'))
assert(nice and nice >= 10, '--background runs at nice >= 10:\n' .. out)
assert(out:find('process priority: background', 1, true), '/perf names background mode:\n' .. out)
assert(tonumber(out2:match('nice=(%-?%d+)') or '') and out2:find('process priority: background', 1, true),
  'BOGGART_LOW_PRIORITY=1 does the same:\n' .. out2)
assert(out3:find('process priority: normal', 1, true), 'without it /perf says normal, whatever the theme:\n' .. out3)
print('ctui_signals: resize wakes the idle cTUI, SIGTERM exits cleanly with 143, --background lowers priority')
return 0
