-- esctest (George Nachman, Thomas E. Dickey) run against the native core on a
-- PTY. Opt-in: tools/conformance/fetch.sh DIR, then BOGGART_CONFORMANCE_DIR=DIR.
--
-- esctest's ideal is xterm, and the core follows Ghostty, so some tests fail
-- by design and others ask for controls nobody here implements. The record
-- lists them; the suite fails when a test joins or leaves it.
--   fail NAME    fails
--   silent NAME  waits for an answer that never comes, so it is not run
-- BOGGART_CONFORMANCE_UPDATE=1 runs everything and rewrites the record.
if package.config:sub(1, 1) == '\\' then print 'conformance_esctest: skipped (no PTY host)'; os.exit(77) end
local host = dofile 'tools/conformance/host.lua'
local dir, why = host.checkout 'esctest'
if not dir then print('conformance_esctest: skipped (' .. why .. ')'); os.exit(77) end
local RECORD = 'tests/fixtures/esctest-known.txt'
local update = os.getenv 'BOGGART_CONFORMANCE_UPDATE' == '1'

local known, silent = {}, {}
if not update then
  for line in io.lines(RECORD) do
    local kind, name = line:match '^(%l+) (%S+)$'
    if kind then known[name] = kind end
    if kind == 'silent' then silent[#silent + 1] = name:gsub('%.', '\\.') end
  end
end

local log = os.tmpname()
local args = {
  dir .. '/esctest/esctest.py', '--expected-terminal=xterm', '--max-vt-level=4', '--no-print-logs',
  -- xterm 411 is the last version whose CR rule at the margins is Ghostty's,
  -- and it has the reverse wrap and checksum Ghostty copied.
  '--xterm-version=411',
  -- How long a test waits for one answer. A run that records pays this for
  -- every silent test; the others only ever reach it when an answer is lost.
  '--timeout=' .. (update and 10 or 120),
  '--logfile=' .. log,
}
if #silent > 0 then args[#args + 1] = '--include=^(?!(' .. table.concat(silent, '|') .. ')$)' end
local r = host.run { cmd = '/usr/bin/env', args = { 'python3', table.unpack(args) }, rows = 25,
  env = { 'PATH=' .. (os.getenv 'PATH' or '/usr/bin:/bin'), 'TERM=xterm', 'PYTHONDONTWRITEBYTECODE=1' },
  limit_ms = 3600000 }
local f = assert(io.open(log, 'rb'))
local text = f:read 'a'
f:close(); os.remove(log)
assert(text:find '%*%*%* %d+ tests? passed', 'esctest did not finish (exit '
  .. tostring(r.state.exit_status) .. '):\n' .. table.concat(r.lines, '\n') .. '\n' .. text:sub(-2000))

local result, passed, total = {}, 0, 0
local at, after, name = text:find 'Run test: (%S+)\n'
while at do
  local s, e, following = text:find('Run test: (%S+)\n', after + 1)
  local body = text:sub(after + 1, (s or #text + 1) - 1)
  total = total + 1
  if body:find('Timeout waiting to read', 1, true) then result[name] = 'silent'
  elseif body:find('*** TEST ' .. name .. ' FAILED', 1, true) then result[name] = 'fail'
  else result[name] = 'ok'; passed = passed + 1 end
  at, after, name = s, e, following
end
assert(passed > 0, 'no esctest result in its log')

local names = {}
for name, kind in pairs(result) do if kind ~= 'ok' then names[#names + 1] = name end end
table.sort(names)
if update then
  local out = { '# esctest at its pin (tools/conformance/pins.txt) against the native core.',
    '# Written by BOGGART_CONFORMANCE_UPDATE=1; see tests/conformance_esctest.lua.' }
  for _, name in ipairs(names) do out[#out + 1] = result[name] .. ' ' .. name end
  local w = assert(io.open(RECORD, 'wb'))
  w:write(table.concat(out, '\n'), '\n'); w:close()
  print(('conformance_esctest: %d of %d pass or are expected; recorded %d in %s'):format(passed, total, #names, RECORD))
  return
end
local problems = {}
for _, name in ipairs(names) do
  if known[name] ~= result[name] then
    local s = text:find('*** TEST ' .. name .. ' FAILED', 1, true)
    local e = s and text:find('Run test: ', s, true)
    problems[#problems + 1] = name .. ': now ' .. result[name] .. '\n' .. (s and text:sub(s, (e or #text) - 1):sub(-600) or '')
  end
end
for name, kind in pairs(known) do
  if kind == 'fail' and not result[name] then problems[#problems + 1] = name .. ': recorded, but esctest did not run it'
  elseif kind == 'fail' and result[name] == 'ok' then problems[#problems + 1] = name .. ': now passes, drop it from ' .. RECORD end
end
if #problems > 0 then error('esctest differs from its record:\n' .. table.concat(problems, '\n'), 0) end
print(('conformance_esctest: %d of %d pass or are expected, %d fail as recorded, %d silent not run')
  :format(passed, total, #names, #silent))
