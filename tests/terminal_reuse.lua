-- tests/terminal_reuse.lua -- closing a terminal never harms the next one.
-- macOS takes a terminal from everybody when the program that leads its session
-- exits, and finds it by number. A terminal closed while its program was alive
-- gave the number back too early: the next one opened could be refused with
-- "bad file descriptor", or its opening never returned.
if package.config:sub(1, 1) == '\\' then return end
local terminal, uv = require 'terminal', require 'uv'
local dir = dofile('tests/scratch_guard.lua').dir('reuse')
local mac = uv.os_uname().sysname == 'Darwin'

local function open(script) return assert(terminal.open{ cmd = '/bin/sh', args = { '-c', script }, cols = 40, rows = 4 }) end
local function ready(t)
  local till = uv.hrtime() + 30e9
  while t:process_state().bytes_read == 0 do
    assert(uv.hrtime() < till, 'the program never started'); uv.run('nowait'); uv.sleep(2)
  end
end
-- every handle of a closed terminal goes once its program has gone
local function settle(what)
  local deadline = uv.new_timer()
  deadline:start(30000, 0, function() error(what .. ': still running') end)
  deadline:unref(); uv.run(); deadline:stop(); deadline:close(); uv.run('nowait')
end

-- 1. The terminal is the program's own until it has ended: what it says when it
-- is told to go still has somewhere to go.
if mac then
  local said = dir .. '/reuse-said'
  local all, till = '', uv.hrtime() + 120e9
  -- It has a quarter of a second to speak before it is killed. On a busy
  -- machine it may not have run at all by then, which says nothing: ask again.
  while all == '' do
    assert(uv.hrtime() < till, 'the program was never given time to say goodbye')
    local t = open(([[trap 'if echo bye; then echo kept >&3; else echo lost >&3; fi; exit' HUP; exec 3>'%s'; printf READY; while :; do sleep 0.02; done]]):format(said))
    ready(t); t:close(); settle('a program that says goodbye')
    local f = assert(io.open(said)); all = f:read('a'); f:close(); os.remove(said)
  end
  assert(all == 'kept\n', 'the terminal went before its program did: ' .. all)
end

-- 2. One that says a great deal on its way out does not hold anything up.
do
  local t = open([[trap 'head -c 400000 /dev/zero | tr "\0" x; exit' HUP; printf READY; while :; do sleep 0.02; done]])
  ready(t); local start = uv.hrtime(); t:close()
  assert(uv.hrtime() - start < 500e6, 'closing waited for the program'); settle('a program with a lot to say')
end

-- 3. Nor does one that will not go, or that has let go of its terminal.
for _, script in ipairs{ [[trap '' HUP; printf READY; while :; do sleep 0.02; done]],
  [[trap '' HUP; printf READY; exec <&- >&- 2>&-; while :; do sleep 0.02; done]] } do
  local t = open(script); ready(t); t:close(); settle(script)
end

-- 4. Terminals closed and opened back to back all start, and none ends by
-- itself. One in ten cannot start at all, which must not cost the next one.
for i = 1, 200 do
  local t, why = terminal.open{ cmd = '/bin/cat', cols = 40, rows = 4 }
  assert(t, ('terminal %d: %s'):format(i, tostring(why)))
  uv.run('nowait'); local s = t:process_state()
  assert(not s.eof and not s.exited and not s.error, ('terminal %d ended by itself'):format(i))
  t:close()
  if i % 10 == 0 then assert(terminal.open{ cmd = '/bin/cat', cwd = '/no/such/folder' } == nil) end
end
settle('two hundred terminals')
print('terminal_reuse: a closed terminal is kept until its program has ended')
