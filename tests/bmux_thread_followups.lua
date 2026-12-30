-- bmux_thread_followups: the bmux halves of child threads (BMUX-206) and
-- follow-ups (BMUX-196), on the Threads home (lua/bmux/tuithreads.lua) driven
-- through its own input against a real `boggart serve --socket` and the
-- stand-in Messages API.
--
--   * the sidebar nests a child thread under its parent with its name, and a
--     child's ask in the inbox reads "child <name> of <parent>"
--   * while a turn runs, p opens a follow-up composer in queue mode; Tab
--     switches to steer and back; Enter queues it (GET /threads/:id/queue)
--   * Q lists the queue: e edits the selected follow-up, x removes it, S sends
--     one now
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

-- ---- pure: nesting and the inbox label ----------------------------------------
local rows = View.rows({
  { id = 't_aaa', title = 'parent', state = 'idle' },
  { id = 't_ccc', title = 'other', state = 'idle' },
  { id = 't_bbb', title = 'kid task', state = 'running', parent_thread = 't_aaa', child = { name = 'alpha' } },
  { id = 't_ddd', title = 'orphan', state = 'idle', parent_thread = 't_zzz', child = { name = 'lost' } },
  { id = 't_eee', title = 'queued', state = 'idle', queued = 2 },
})
eq(rows[1].id, 't_aaa', 'the parent first')
eq(rows[2].id, 't_bbb', 'its child right under it')
eq(rows[2].depth, 1, 'at depth 1')
eq(rows[3].id, 't_ccc', 'then the next top-level thread')
eq(rows[4].id, 't_ddd', 'a child whose parent is not listed stays at the top level')
eq(rows[4].depth, 0, 'at depth 0')
local text = View.row_text(rows[2], 40)
ck(text:find('\u{2514}', 1, true) and text:find('alpha: kid task', 1, true), 'the child row shows its name [' .. text .. ']')
ck(table.concat(rows[5].badges, ' '):find('q2', 1, true), 'a queued badge [' .. table.concat(rows[5].badges, ' ') .. ']')

local dir = assert(uv.fs_mkdtemp('/tmp/t15-bmux-fu-XXXXXX'))
local socket = dir .. '/sock'
local daemon, model, ui, mport
local function await(check, label, secs)
  local deadline = uv.hrtime() + (secs or 30) * 1e9
  repeat uv.run('nowait'); if check() then return true end; uv.sleep(5) until uv.hrtime() > deadline
  ck(false, (label or 'deadline') .. '\n' .. (read_file(dir .. '/serve.log') or ''):sub(-2000))
  return false
end
local function key(ch) ui:input({ type = 'key', key = 'char', char = ch }) end
local function special(k) ui:input({ type = 'key', key = k }) end
local function paste(s) ui:input({ type = 'paste', text = s }) end
local tc = { clear = function() end, puts = function() end, flush = function() end }

local ok, err = xpcall(function()
  -- the inbox label for a child's ask
  ui = Threads.new({ opts = { socket = socket }, dirty = false })
  ui.inbox = { { id = 'a1', source = 'serve', tool = 'write', summary = 'x', thread_id = 't_aaa',
    child_thread_id = 't_bbb', agent = 'alpha' } }
  ui.inbox_open = true
  local painted = {}
  ui:draw_inbox({ clear = function() end, puts = function(_, _, s) painted[#painted + 1] = s end }, 120, 20)
  -- what the call is: its arguments, server account, project and run (BBONE-171)
  local function paint(item, w)
    ui.inbox, painted = { item }, {}
    ui:draw_inbox({ clear = function() end, puts = function(_, _, s) painted[#painted + 1] = s end }, w or 120, 30)
    local all = table.concat(painted, '\n')
    painted = {}
    return all
  end
  local all = paint({ id = 'a2', source = 'serve', tool = 'mcp__acct__send', summary = 's', credential = 'acct (stdio acct)',
    scope = 'atlas', run_id = 'run-7', program = 'local a = 1\nreturn send(a)', args = { to = 'bob', note = 'one\27[2Jtwo' } })
  for _, want in ipairs({ 'as: acct (stdio acct)', 'project: atlas', 'run: run-7', 'to: bob', 'return send(a)' }) do
    ck(all:find(want, 1, true), 'the inbox shows ' .. want .. ' [' .. all .. ']')
  end
  ck(not all:find('\27', 1, true), '...with no control byte')
  all = paint({ id = 'a3', source = 'serve', tool = 'bash', summary = 's',
    args = { command = ('x'):rep(100) .. ' END' } }, 60)
  ck(all:find('END', 1, true), 'a long argument wraps rather than being cut at the edge')
  all = paint({ id = 'a4', source = 'serve', tool = 'write', summary = 's', args = { path = 'p.txt', content = 'WHOLE' },
    diff = { path = 'p.txt', hunk = { { '+', 'line' } } } })
  ck(all:find('+ line', 1, true) and not all:find('WHOLE', 1, true), 'a write shows its hunk, not its content again')
  ui.inbox = { { id = 'a1', source = 'serve', tool = 'write', summary = 'x', thread_id = 't_aaa',
    child_thread_id = 't_bbb', agent = 'alpha' } }
  ui:draw_inbox({ clear = function() end, puts = function(_, _, s) painted[#painted + 1] = s end }, 120, 20)
  ck(table.concat(painted, '\n'):find('child alpha of t_aaa', 1, true), 'the inbox labels a child ask [' .. table.concat(painted, ' | ') .. ']')
  ui.rows = rows
  special('enter')
  eq(ui.selected_id, 't_bbb', 'Enter on a child ask opens the child thread')

  -- a lasting answer takes two presses; Tab between them moves the rule
  local sent = {}
  ui.client = { decide_inbox = function(_, id, decision, cb, scope)
    sent[#sent + 1] = table.concat({ id, decision, tostring(scope) }, ' ')
  end }
  ui.inbox = { { id = 'a1', source = 'serve', tool = 'write', summary = 'x', thread_id = 't_aaa',
    decisions = { 'allow', 'deny', 'always', 'block' }, scopes = { 'thread', 'project', 'global' } },
    { id = 'a2', source = 'fleet', tool = 'write', decisions = { 'allow', 'deny' } } }
  ui.inbox_index, ui.inbox_open = 1, true
  key('B')
  ck(ui.message == 'Press B again to block every write call, in this thread (Tab: elsewhere)', 'B says what a second B does [' .. tostring(ui.message) .. ']')
  key('B'); eq(sent[1], 'a1 block thread', 'B B blocks in the thread')
  key('B'); special('tab'); special('tab')
  ck(tostring(ui.message):find('everywhere', 1, true), 'Tab moves the rule [' .. tostring(ui.message) .. ']')
  key('B'); eq(sent[2], 'a1 block global', 'and the next B sends that scope')
  key('A'); special('tab'); key('A'); eq(sent[3], 'a1 always project', 'the same for A')
  key('A'); key('B'); eq(#sent, 3, 'A then B only arms B')
  key('j'); key('k'); key('B'); eq(#sent, 3, 'moving away disarms')
  key('j'); key('B'); key('B'); eq(#sent, 3, 'an ask that takes no block is not sent one')
  ck(tostring(ui.message):find('This approval takes: allow, deny', 1, true), 'and the screen says what it takes [' .. tostring(ui.message) .. ']')

  -- cleaning up the thread the server is bound to: refused, then forced by a typed yes
  local cleaned = {}
  ui = Threads.new({ opts = { socket = socket }, dirty = false })
  ui.refresh = function() end
  ui.client = { cleanup = function(_, id, cb, force)
    cleaned[#cleaned + 1] = id .. ' ' .. tostring(force)
    if force then cb(nil, { op = { id = 'op_1' } }) else cb({ code = 'bound', message = 'bound' }) end
  end }
  ui:cleanup({ id = 't_aaa', title = 'parent' }); key('y')
  eq(cleaned[1], 't_aaa nil', 'X then y asks for the cleanup')
  ck(ui.editor and ui.editor.title:find('type yes', 1, true), 'a bound thread takes a yes of its own [' .. tostring(ui.message) .. ']')
  if ui.editor then paste('no'); special('enter'); eq(#cleaned, 1, 'anything but yes keeps it') end
  ui:cleanup({ id = 't_aaa', title = 'parent' }); key('y')
  if ui.editor then paste('yes'); special('enter') end
  eq(cleaned[3], 't_aaa true', 'yes sends force')
  ck(tostring(ui.message):find('Clean up started', 1, true), 'and it starts [' .. tostring(ui.message) .. ']')
  ui = nil

  -- a repo and the stand-in model: the first turn runs until the test has
  -- queued, edited and sent its follow-ups. A fixed wait (it was 6 s) let a
  -- loaded machine finish the turn mid-test, and the queue drained into it.
  local repo = dir .. '/repo'
  sh('git init -q -b main ' .. q(repo))
  local G = 'git -C ' .. q(repo) .. ' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
  write_file(repo .. '/a.txt', 'one\n'); sh(G .. 'add -A'); sh(G .. 'commit -q -m init')
  write_file(dir .. '/script.json', json.encode({ { wait_file = dir .. '/release', text = 'first done' }, { text = 'ok' }, { text = 'ok' },
    { text = 'ok' } }))
  model = io.popen(string.format('python3 %s %s 120 %s', q(uv.cwd() .. '/tests/fixtures/http/messages_server.py'),
    q(dir .. '/requests.jsonl'), q(dir .. '/script.json')), 'r')
  mport = tonumber(model:read('l'))
  assert(mport, 'stand-in model started')
  assert(uv.fs_mkdir(dir .. '/home', 448))
  daemon = proc.start('exec env HOME=' .. q(dir .. '/home') .. ' BOGGART_HOME=' .. q(dir .. '/home/.boggart')
    .. ' ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:' .. mport
    .. ' GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid'
    .. ' GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid ' .. q(uv.exepath())
    .. ' serve --socket ' .. q(socket) .. ' --model claude-test-local > ' .. q(dir .. '/serve.log') .. ' 2>&1', 120)
  await(function() local i = uv.fs_lstat(socket); return i and i.type == 'socket' and i.mode & 63 == 0 end, 'socket')

  local client = Client.new { socket = socket }
  local created
  client:create({ repo = repo, title = 'fu' }, function(e, v) created = v or { error = e } end)
  await(function() return created end, 'create')
  local tid = created and created.thread and created.thread.id
  ck(tid, 'thread created [' .. json.encode(created or {}) .. ']')
  local sent
  client:prompt(tid, 'first', function(e, v) sent = { e = e, v = v } end, 'headless')
  await(function() return sent end, 'first prompt')
  ck(sent and not sent.e, 'first prompt accepted')

  ui = Threads.new({ opts = { socket = socket }, dirty = false })
  ui:open()
  local function row() for _, r in ipairs(ui.rows) do if r.id == tid then return r end end end
  await(function() ui:refresh(); return row() and row().turn == 'running' end, 'the turn runs', 20)
  ui.selected_id = tid

  -- the tool rules screen (BBONE-177), against the same server
  local shown = {}
  local screen = { clear = function() shown = {} end, puts = function(_, _, s) shown[#shown + 1] = s end, flush = function() end }
  local function sees(text) ui:draw(screen, 120, 30); return table.concat(shown, '\n'):find(text, 1, true) ~= nil end
  local function rules_settled() return ui.rules and not ui.rules.busy end
  key('A')
  await(function() return rules_settled() and ui.rules.loaded end, 'the rules load')
  ck(sees('No rules: every tool follows the mode.'), 'an empty table says so')
  key('n'); paste('block mcp:github/delete_*'); special('enter')
  await(rules_settled, 'a new block')
  ck(sees('block  mcp:github/delete_* (global)'), 'a new rule is listed [' .. table.concat(shown, ' | ') .. ']')
  key('n'); paste('ask bash in web'); special('enter')
  await(rules_settled, 'a project rule')
  ck(sees('ask    */bash (web)'), 'a rule can name a project [' .. table.concat(shown, ' | ') .. ']')
  key('n'); paste('maybe bash'); special('enter')
  ck(sees('verdict must be allow, ask or block'), 'a bad verdict is refused before it is sent')
  key('n'); paste('block'); special('enter')
  ck(sees('A rule reads:'), 'half a rule says how one reads')
  key('k'); key('a')
  ck(ui.confirm and sees('without asking? (y confirms'), 'allow is confirmed')
  key('n'); ck(not ui.confirm and ui.rules.list[1].verdict == 'block', 'n leaves the rule as it was')
  key('a'); key('y'); await(rules_settled, 'allow')
  ck(sees('allow  mcp:github/delete_* (global)'), 'y allows it')
  local table_now
  client:tool_rules(function(e, v) table_now = v or { error = e } end)
  await(function() return table_now end, 'the stored table')
  eq(#(table_now.entries or {}), 2, 'the server holds both rules')
  eq(table_now.entries and table_now.entries[1].verdict, 'allow', 'with the changed verdict')
  key('x'); await(rules_settled, 'clear'); key('x'); await(rules_settled, 'clear')
  ck(sees('No rules: every tool follows the mode.'), 'x clears each')
  key('q'); eq(ui.rules, nil, 'q goes back to Threads')

  key('p')
  ck(ui.editor and ui.editor.delivery == 'queue', 'p during a turn opens a follow-up in queue mode')
  ck(ui.editor and ui.editor.title:find('Prompt fu', 1, true), 'the composer names the thread')
  special('tab'); eq(ui.editor and ui.editor.delivery, 'steer', 'Tab switches to steer')
  special('tab'); eq(ui.editor and ui.editor.delivery, 'queue', 'and back to queue')
  ui:draw(tc, 100, 30)
  paste('second'); special('enter')
  await(function() return ui.message and ui.message:find('Queued for the next turn', 1, true) end, 'second queued')
  key('p'); paste('third'); special('enter')
  await(function() return ui.message and ui.message:find('Queued', 1, true) and ui.message:find('fu', 1, true) end, 'third queued')
  local listed
  client:queue(tid, function(e, v) listed = v or { items = {} } end)
  await(function() return listed end, 'GET queue')
  eq(#(listed and listed.items or {}), 2, 'two follow-ups queued')

  await(function() ui:refresh(); return row() and row().queued == 2 end, 'the row counts two queued')
  key('Q')
  await(function() return ui.queue and not ui.queue.loading and #ui.queue.items == 2 end, 'Q lists the queue')
  ui:draw(tc, 100, 30)
  eq(ui.queue and ui.queue.items[1].text, 'second', 'oldest first')
  -- e edits the selected follow-up in place (PATCH .../queue/:id)
  key('e')
  ck(ui.editor and ui.editor.input.line == 'second', 'e opens the editor on the follow-up text')
  paste(' edited'); special('enter')
  await(function() return ui.message == 'Edited the queued follow-up' and ui.queue and not ui.queue.loading
    and ui.queue.items[1] and ui.queue.items[1].text == 'second edited' end, 'e edits the queued text')
  local relisted
  client:queue(tid, function(e2, v) relisted = v or { items = {} } end)
  await(function() return relisted end, 'GET queue after the edit')
  eq(relisted and relisted.items[1] and relisted.items[1].text, 'second edited', 'the server holds the edited text')
  key('x')
  await(function() return ui.queue and not ui.queue.loading and #ui.queue.items == 1 end, 'x removes one')
  eq(ui.queue and ui.queue.items[1] and ui.queue.items[1].text, 'third', 'the other stays')
  key('S')
  await(function() return ui.queue and not ui.queue.loading and #ui.queue.items == 0 end, 'S sends it now')
  ck(ui.message and (ui.message:find('Steered', 1, true) or ui.message:find('Sent as the next turn', 1, true)),
    'send now reported [' .. tostring(ui.message) .. ']')
  key('q'); ck(ui.queue == nil, 'q leaves the queue')
  write_file(dir .. '/release', '')
  client:close()
end, debug.traceback)
if not ok then fails = fails + 1; io.write('  FAIL: error: ', tostring(err), '\n') end
if ui then pcall(ui.close, ui) end
pcall(write_file, dir .. '/release', '')
if daemon and not daemon.done then uv.kill(daemon.pid, 'sigterm'); daemon:wait() end
if model then
  if mport then sh('curl -s --max-time 5 http://127.0.0.1:' .. mport .. '/quit >/dev/null 2>&1') end
  model:close()
end
uv.run('nowait')
if fails == 0 then os.execute('rm -rf ' .. q(dir)); print('ok  bmux_thread_followups'); return 0 end
io.write('FAIL bmux_thread_followups: ', fails, ' check(s) failed (logs in ', dir, ')\n')
os.exit(1)
