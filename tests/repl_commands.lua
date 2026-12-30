-- tests/repl_commands.lua -- slash lines typed in the line REPL go through
-- bog.handle_command, looked up when the line is entered.
--
-- An extension adds or overrides a command by wrapping bog.handle_command. The
-- REPL called boot.lua's local function instead, so such a command worked in
-- the full-screen TUI and answered "unknown command" in the default front end.
--
-- The real binary runs in a pty with an extension that wraps the dispatcher:
--   * a command only the wrapper knows is answered by it
--   * a core command still reaches core through the wrapper
--   * the wrapper can be replaced while the REPL runs (looked up per line)
--   * {run = prompt} from the wrapper runs a turn (against a stand-in API)
--   * a wrapper that raises is reported and the REPL keeps going
--   * /exit, passed through the wrapper, still leaves with status 0
-- Run: boggart --eval tests/repl_commands.lua
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local terminal = require 'terminal'

local py = io.popen('command -v python3 2>/dev/null')
local python = py:read('l'); py:close()
if not python then print('repl_commands: skipped (needs python3)'); return 0 end

local dir = assert(uv.fs_mkdtemp(sys.tmpdir()..'/repl-commands-XXXXXX'))
sys.mkdir_p(dir .. '/home/.boggart/lua'); sys.mkdir_p(dir .. '/work')
assert(uv.fs_chmod(dir .. '/home/.boggart', 448))
local function write_file(path, s) local f = assert(io.open(path, 'w')); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, 'r'); if not f then return '' end
  local s = f:read('a'); f:close(); return s
end

-- The markers are built at run time, so the echo of a typed line can never be
-- mistaken for the command's answer.
write_file(dir .. '/home/.boggart/lua/replcmd_ext.lua', [[
return function(bog)
  local core = bog.handle_command
  bog.handle_command = function(line)
    if line == "/zprobe" then io.write("ANSWER-", 6 * 7, "\n"); return false end
    if line == "/zrun" then return { run = "prompt from the wrapper" } end
    if line == "/zraise" then error("RAISED-" .. 6 * 7, 0) end
    if line == "/zswap" then
      local before = bog.handle_command
      bog.handle_command = function(l)
        if l == "/zprobe" then io.write("SWAPPED-", 6 * 7, "\n"); return false end
        return before(l)
      end
      io.write("SWAP-DONE-", 6 * 7, "\n")
      return false
    end
    return core(line)
  end
end
]])

local requests = dir .. '/requests.jsonl'
write_file(dir .. '/script.json', '[{"text": "REPLY-FROM-STANDIN"}]')
local srv = assert(io.popen(string.format('%q %q %q 90 %q', python,
  uv.cwd() .. '/tests/fixtures/http/messages_server.py', requests, dir .. '/script.json'), 'r'))
local port = assert(tonumber(srv:read('l')), 'the stand-in API printed its port')

local child
local function screen()
  local out = {}; local _, n = child:geometry()
  for y = 1, n do
    local line = {}
    for _, c in ipairs(child:row(y).cells) do if c.width > 0 then line[#line + 1] = c.text end end
    out[y] = (table.concat(line):gsub('%s+$', ''))
  end
  return table.concat(out, '\n')
end
local function await(check, label)
  local deadline = uv.hrtime() + 20e9
  repeat
    uv.run('nowait'); child:replies(); child:events()
    if check() then return end
    uv.sleep(10)
  until uv.hrtime() > deadline
  error(label .. '\n' .. screen())
end
local function sees(text, label) await(function() return screen():find(text, 1, true) ~= nil end, label) end

-- Type a line once an empty prompt is up: the line editor discards what arrived
-- before it took the terminal, and a line typed during a turn is not a command.
local function enter(line)
  await(function() return screen():match('([^\n]*)\n*$'):match('^boggart>%s*$') ~= nil end,
    'an empty prompt before ' .. line)
  child:write(line .. '\r')
end

local ok, why = xpcall(function()
  child = assert(terminal.open{ cmd = uv.exepath(), args = { '--model', 'claude-test-local' },
    cwd = dir .. '/work', cols = 100, rows = 200, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color',
      'TMPDIR=' .. dir, 'BOGGART_DEFAULT_EXTENSIONS=', 'BOGGART_EXTENSIONS=replcmd_ext',
      'ANTHROPIC_API_KEY=test-key', 'ANTHROPIC_BASE_URL=http://127.0.0.1:' .. port,
      'PATH=' .. (os.getenv('PATH') or '') } })
  sees('/help for commands', 'the line REPL starts')

  enter('/zprobe')
  sees('ANSWER-42', "a command the extension's wrapper adds is answered in the REPL")

  enter('/help')
  sees('Anything else is sent to the agent', 'a core command still answers through the wrapper')

  enter('/zraise')
  sees('error: RAISED-42', 'a wrapper that raises is reported')

  enter('/zrun')
  sees('REPLY-FROM-STANDIN', '{run = prompt} from the wrapper runs a turn')
  assert(read_file(requests):find('prompt from the wrapper', 1, true), "the turn sent the wrapper's prompt")

  enter('/zswap')
  sees('SWAP-DONE-42', 'the wrapper replaces the dispatcher')
  enter('/zprobe')
  sees('SWAPPED-42', 'the next line uses the dispatcher in place now')

  enter('/exit')
  await(function() return child:process_state().exited end, '/exit through the wrapper leaves the REPL')
  local st = child:process_state()
  assert(st.exit_status == 0 and st.term_signal == 0, 'the REPL exits 0, got ' .. tostring(st.exit_status))
end, debug.traceback)
if child then child:close() end
pcall(http.request, { url = 'http://127.0.0.1:' .. port .. '/quit', method = 'GET', timeout = 5 })
srv:close()
os.execute("rm -rf '" .. dir .. "'")
assert(ok, why)
print('repl_commands: slash lines in the line REPL go through bog.handle_command (answer, core, raise, run, swap, exit)')
return 0
