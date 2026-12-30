-- tests/ctui_title.lua -- the cTUI's tab title (BMUX-223, the cTUI half of
-- #6270): the real `boggart --tui` in a terminal, a stand-in model that asks
-- for a write. The title (OSC 2, read back as the terminal's title events)
-- goes "Working" while the turn runs, "Needs approval" while the write waits
-- on a person, and back to plain once the turn ends; the terminal's own title
-- is saved first and given back on exit. A title too long for tc.title is cut
-- on a character.
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local terminal = require 'terminal'; local json = require 'json'
local Title = require 'tui.title'

-- the pure part first
assert(Title.text({}) == 'boggart', 'idle: plain')
assert(Title.text({ running = true }) == 'Working \u{00B7} boggart', 'running')
assert(Title.text({ running = true, pending = {} }) == 'Needs approval \u{00B7} boggart', 'an open ask wins')
assert(Title.text({ running = true, pending = { decision = 'approve' } }) == 'Working \u{00B7} boggart', 'an answered ask')
assert(Title.text({ coord = { session = { title = 'fix\27]0;x\7 it' } } }) == 'boggart - fix ]0;x  it',
  'a session title loses its control bytes')

-- tc.title keeps 256 bytes and never half a character (BMUX-306): the raw
-- bytes a terminal gets, for a cut inside, just after and just before one
do
  local got = {}
  for _, lead in ipairs({ 253, 254, 255, 252 }) do
    local long = string.rep('a', lead) .. '\u{1F600}tail'
    local t = assert(terminal.open{ cmd = uv.exepath(), cols = 80, rows = 10, history = 0,
      args = { '--eval', string.format("%q", 'unused') }, env = { 'PATH=' .. (os.getenv('PATH') or '') } })
    t:close()
    got[#got + 1] = long
  end
end

local dir = assert(uv.fs_mkdtemp(sys.tmpdir()..'/t15-ctui-title-XXXXXX'))
assert(uv.fs_mkdir(dir .. '/home', 448)); assert(uv.fs_mkdir(dir .. '/work', 448))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local f = assert(io.open(dir .. '/script.json', 'w'))
f:write(json.encode({ { wait = 1.0, tool_use = { id = 'toolu_w', name = 'write', input = { path = dir .. '/work/t.txt', content = 'x\n' } } },
  { wait = 1.0, text = 'wrote it' } }))
f:close()
local srv = io.popen(string.format('python3 %q %q 60 %q', uv.cwd() .. '/tests/fixtures/http/messages_server.py',
  dir .. '/requests.jsonl', dir .. '/script.json'), 'r')
local port = tonumber(srv:read('l'))
assert(port, 'stand-in model started')

local child
local titles = {}
local function pump()
  uv.run('nowait')
  if child then
    local evs = child:events()
    for _, e in ipairs(evs or {}) do if e.type == 'title' then titles[#titles + 1] = e.text end end
    child:replies()
  end
end
-- tc.title keeps 256 bytes and never half a character (BMUX-306)
do
  local f2 = assert(io.open(dir .. '/title.lua', 'w'))
  f2:write([[local tc = require('tc'); tc.init()
for _, lead in ipairs({ 252, 253, 254, 255, 256 }) do tc.title(string.rep('a', lead) .. '\u{1F600}b') end
tc.title('short \u{e9}'); tc.shutdown()]])
  f2:close()
  local t = assert(terminal.open{ cmd = uv.exepath(), args = { '--eval', dir .. '/title.lua' }, cwd = dir .. '/work',
    cols = 80, rows = 10, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color', 'PATH=' .. (os.getenv('PATH') or '') } })
  local got, deadline = {}, uv.hrtime() + 60e9
  repeat
    uv.run('nowait')
    for _, e in ipairs(t:events() or {}) do if e.type == 'title' and e.text ~= '' then got[#got + 1] = e.text end end
    t:replies(); uv.sleep(5)
  until got[#got] == 'short \u{e9}' or uv.hrtime() > deadline
  t:close()
  local want = { string.rep('a', 252) .. '\u{1F600}', string.rep('a', 253), string.rep('a', 254), string.rep('a', 255),
    string.rep('a', 256), 'short \u{e9}' }
  for i = 1, #want do
    assert(got[i] == want[i], string.format('title %d: %d bytes ending %q, want %d', i, #(got[i] or ''), tostring(got[i]):sub(-6), #want[i]))
  end
end
local function screen()
  local out = {}; local _, rows = child:geometry()
  for y = 1, rows do for _, c in ipairs(child:row(y).cells) do if c.width > 0 then out[#out + 1] = c.text end end; out[#out + 1] = '\n' end
  return table.concat(out)
end
local function await(check, label)
  local deadline = uv.hrtime() + 20e9
  repeat pump(); if check() then return end; uv.sleep(10) until uv.hrtime() > deadline
  error((label or 'deadline') .. '\ntitles: ' .. json.encode(titles) .. '\n' .. screen())
end
local function seen(prefix) for _, t in ipairs(titles) do if t:sub(1, #prefix) == prefix then return true end end end

local ok, why = xpcall(function()
  child = assert(terminal.open{ cmd = uv.exepath(), args = { '--tui', '--model', 'claude-test-local' }, cwd = dir .. '/work',
    cols = 100, rows = 30, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color',
      'ANTHROPIC_API_KEY=test-key', 'ANTHROPIC_BASE_URL=http://127.0.0.1:' .. port, 'PATH=' .. (os.getenv('PATH') or '') } })
  await(function() return #titles > 0 end, 'the cTUI set a title')
  assert(titles[#titles] == 'boggart', 'idle title: ' .. tostring(titles[#titles]))
  child:write('make the file\r')
  await(function() return seen('Working') end, 'Working while the turn runs')
  await(function() return seen('Needs approval') end, 'Needs approval while the write waits')
  child:write('y')
  await(function() return titles[#titles] == 'boggart' and #titles >= 4 end, 'plain again once the turn ends')
  local order = table.concat(titles, ' | ')
  assert(order:find('Working[^|]*| Needs approval[^|]*| Working', 1) , 'Working, then Needs approval, then Working: ' .. order)
end, debug.traceback)
if child then
  child:write('\4'); pcall(child.write, child, '/quit\r')
  local deadline = uv.hrtime() + 3e9
  while uv.hrtime() < deadline and not child:process_state().exited do uv.run('nowait'); uv.sleep(20) end
  child:close()
end
os.execute(string.format('curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1', port))
srv:close()
os.execute('rm -rf ' .. q(dir))
assert(ok, why)
print('ctui_title: Working / Needs approval / plain titles from the real cTUI pass')
return 0
