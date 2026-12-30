-- bmux_trace: the trace view (BBONE-181), lua/bmux/tuitrace.lua, over a
-- stand-in client: calls as a tree with their status and time, filters by
-- tool, caller and failure, older pages, one call with its arguments and
-- result, control bytes stripped; and Y, which opens it on the selected row of
-- Threads, the inbox, Fleet and Runs. bmux_ctui_runs drives it for real, and
-- thread_tool_output the route.
local Trace = require 'bmux.tuitrace'
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write('FAIL: ', name, '\n') end
end
local lines
local tc = { clear = function() lines = {} end, puts = function(_, y, text) lines[y] = (lines[y] or '') .. text end }
local app = { opts = {}, dirty = false }
function app:ask(title, initial, submit) self.asked = { title = title, initial = initial, submit = submit } end
local ui = Trace.new(app)
app.trace = ui
local asked = {}
local page = { calls = {
  { invocation_id = 'c1', depth = 0, name = 'lua', call_path = 'lua', caller = 'agent:a', status = 'succeeded', duration_ms = 1500, args_bytes = 10, result_bytes = 2 },
  { invocation_id = 'c2', depth = 1, name = 'bash\27[31m', call_path = 'lua/bash', caller = 'agent:a', status = 'failed', error_code = 'permission_error', duration_ms = 3, args_bytes = 4, result_bytes = 0 },
}, next = '5:1' }
ui.client = { close = function() end,
  trace = function(_, query, cb) asked[#asked + 1] = query; cb(nil, page) end,
  trace_call = function(_, id, cb)
    cb(nil, { call = { invocation_id = id, name = 'bash', call_path = 'lua/bash', caller = 'agent:a', status = 'failed',
      error_code = 'permission_error', duration_ms = 3, args = { command = 'printf \27]0;x\7' }, result = 'one\n' .. ('w'):rep(150) .. 'END' } })
  end }
local function key(c) ui:input(#c == 1 and { type = 'key', key = 'char', char = c } or { type = 'key', key = c }) end
local function shown() ui:draw(tc, 100, 24); local all = {}; for y = 0, 23 do all[#all + 1] = lines[y] or '' end; return table.concat(all, '\n') end

ui:open('thread t1', { thread = 't1' })
local s = shown()
ok(ui.mode and asked[1].thread == 't1' and s:find('Bmux | Trace | thread t1', 1, true), 'opens on what it was given')
ok(s:find('lua', 1, true) and s:find('1.5s', 1, true) and s:find('\n[> ]failed[^\n]*  bash%?%[31m'), 'the tree, with status and time, clean: ' .. s)
ok(s:find('permission_error', 1, true), 'a failure says why')
do -- a slow server: the view asks again once it has been answered, not before
  local client, held = ui.client, {}
  ui.client = { trace = function(_, _, cb) held[#held + 1] = cb end }
  ui:poll(); ui:poll(); ui:poll()
  ok(#held == 1, 'one question at a time: ' .. #held)
  held[1](nil, page); ui:poll()
  ok(#held == 2, 'and the next after the answer')
  held[2](nil, page); ui.client = client
end
key('f'); ok(asked[#asked].status == 'failed' and asked[#asked].thread == 't1' and shown():find('failed only', 1, true), 'f: failures only, still this thread')
key('/'); app.asked.submit('bash'); ok(asked[#asked].name == 'bash' and asked[#asked].status == 'failed', '/: one tool')
key('c'); app.asked.submit('agent:a'); ok(asked[#asked].caller == 'agent:a', 'c: one caller')
key('u'); ok(not asked[#asked].name and not asked[#asked].caller and not asked[#asked].status and asked[#asked].thread == 't1', 'u: no filters')
key('o'); ok(asked[#asked].before == '5:1' and shown():find('older', 1, true), 'o: the older page')
key('R'); ok(asked[#asked].before == nil, 'R: the newest again')
key('j'); key('enter'); s = shown()
ok(s:find('Trace | bash', 1, true) and s:find('command', 1, true) and s:find('END', 1, true), 'one call; a long line is wrapped, not cut: ' .. s)
ok(not s:gsub('\n', ''):find('[%z\1-\31\127]'), 'no control byte is painted')
key('q'); ok(ui.mode and shown():find('thread t1', 1, true), 'q: back to the list')
key('q'); ok(not ui.mode, 'q: closed')

-- the ways in
local function opened(name, title, want)
  local got = ui.mode and asked[#asked] or {}
  local same = true
  for k, v in pairs(want) do if got[k] ~= v then same = false end end
  ok(ui.mode and same and shown():find(title, 1, true), name)
  if ui.mode then key('q') end
end
local Y = { type = 'key', key = 'char', char = 'Y' }
local threads = require('bmux.tuithreads').new(app)
threads.rows = { { id = 't9', title = 'nine', pending = 0, queued = 0, terminals = {} } }; threads.selected_id = 't9'
threads.client = { close = function() end }
threads.mode = 'threads'; threads:input(Y); opened('Threads: the thread', 'thread t9', { thread = 't9' })
threads.inbox_open = true
threads.inbox = { { id = 'a1', source = 'serve', tool = 'bash', thread_id = 't9' }, { id = 'a2', source = 'serve', tool = 'bash', thread_id = 't9', child_thread_id = 't10' },
  { id = 'a3', source = 'fleet', tool = 'bash', session = 44 }, { id = 'a4', source = 'fleet', tool = 'bash' } }
threads.inbox_index = 1; threads:input(Y); opened('Inbox: its thread', 'thread t9', { thread = 't9' })
threads.inbox_index = 2; threads:input(Y); opened("Inbox: a child's own thread", 'thread t10', { thread = 't10' })
threads.inbox_index = 3; threads:input(Y); opened('Inbox: its session', 'session 44', { session = 44 })
threads.inbox_index = 4; threads:input(Y); ok(not ui.mode and tostring(threads.message):find('no trace', 1, true), 'Inbox: an ask from neither')
local Fleet = require 'bmux.tuifleet'
local fleet = Fleet.new(app); fleet:open('fleet')
local row = { id = 'r', remote_id = 'r1', generation = 1, name = 'w', cwd = '/w', state = 'idle', capabilities = {}, short_id = 'R1', provider = 'boggart', session_id = 45 }
fleet.selected = function() return row end
fleet:input(Y); opened('Fleet: the session', 'agent w', { session = 45 })
row.thread_id = 't9'; fleet:input(Y); opened('Fleet: the thread it works in', 'agent w', { thread = 't9' })
row.thread_id, row.session_id = nil, nil; fleet:input(Y); ok(not ui.mode, 'Fleet: an agent with neither has no trace')
ok(not pcall(Fleet.add_section, { name = 'x', key = 'Y', rows = function() return {} end, on_key = function() end }), 'Y is a built-in Fleet key')
ui:close()
print(('bmux_trace: %d passed, %d failed'):format(passed, failed))
return failed == 0 and 0 or 1
