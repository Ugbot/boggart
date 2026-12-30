-- What an MCP server asks the person at the studio: a model call is put to them
-- as an approval, and a form as a card in the transcript. tests/mock_mcp.py asks
-- for real; the answers are read back from what it was sent. The keyboard goes
-- to a question only when it is handed over, since the server picks the moment.
local ok, err = xpcall(function()
  local core = require 'core'; local keymap = require 'core.keymap'
  local json = require 'json'; local perm = require 'perm'
  local host = assert(bog and bog.mcphost, 'the MCP host is loaded in Studio')
  local studio = require 'core.studio'
  local view = studio.open_agent()
  local sched = require 'sched'
  -- the script runs before core.run, so what the pump thread does (core/engine.lua)
  -- is done here: a slice of every actor, then a frame
  local function frame()
    if #sched.actors > 0 then sched.step(false) end
    core.redraw = true; core.frame_start = system.get_time(); core.step()
  end
  local function run_until(what, done)
    local by = system.get_time() + 45
    while not done() do
      assert(system.get_time() < by, 'timed out waiting until ' .. what)
      frame()
    end
  end
  local function hit(label)
    for _, h in ipairs(view.hits) do if h.item and h.item.label == label then return h end end
  end
  local function settle() for _ = 1, 40 do view.scroll.y = view.scroll.to.y; frame() end end
  -- a card taller than the panel is scrolled like the rest of the transcript
  local function find(label)
    if hit(label) then return hit(label) end
    for y = 0, view.content_height, view.size.y / 6 do
      view.scroll.to.y = y; settle()
      if hit(label) then return hit(label) end
    end
  end
  local function click(label)
    local h = assert(find(label), 'nothing to click: ' .. label)
    view:on_mouse_pressed('left', h.x + h.w / 2, h.y + h.h / 2, 1)
    frame()
  end
  -- a key as the window system sends it, with its text when it has some
  local function key(name, text)
    system._test_event{ type = 'keypressed', key = name }
    if text then system._test_event{ type = 'textinput', text = text } end
    system._test_event{ type = 'keyreleased', key = name }
    frame()
  end
  local function type_text(s) for c in s:gmatch('.') do key(c:match('%w') or '2', c) end end
  local function picture(name)
    local dir = os.getenv('BMUX_RENDER_DIR')
    if dir then assert(system.save_screenshot(dir .. '/' .. name .. '.bmp')) end
  end
  local function chord()
    keymap.modkeys.ctrl, keymap.modkeys.shift = true, true
    assert(keymap.on_key_pressed('y'), 'the chord is bound')
    keymap.modkeys.ctrl, keymap.modkeys.shift = nil, nil
    frame()
  end

  local st = perm.state()
  st.mode, st.approve_all = 'smart', false
  local sent
  host.sample_impl = function(body) sent = body; return '4', 'test-model' end
  local function add(name, ...)
    assert(host.add{ name = name, command = 'python3', args = { 'tests/mock_mcp.py', ... } })
  end
  -- call the server's tool as a turn does; `got` is what it heard back
  local serial = 0
  local function call(name)
    local r = { id = 'studio-ask-' .. name .. serial }
    serial = serial + 1
    sched.add(r.id, coroutine.create(function()
      local raw, why = host.conns[name]:call('echo', '{"text":"x"}')
      r.raw = raw or why
      local okd, d = pcall(function() return json.decode(json.decode(raw).content[1].text) end)
      r.got, r.done = okd and d or {}, true
    end))
    return r
  end

  -- ---- a model call ----
  add('sampler', '--ask', 'sampling')
  local r = call('sampler')
  run_until('the approval shows', function() return view.pending and hit('Approve') end)
  assert(view.pending.name == 'mcp_sampling' and view.pending.summary:find('sampler asks for a model turn', 1, true),
    'it says which server asks and for what: ' .. tostring(view.pending.summary))
  assert(not hit('Always allow'), 'a server is not given an always')
  local shown = {}
  for _, e in ipairs(view.entries) do shown[#shown + 1] = e.text or '' end
  shown = table.concat(shown, '\n')
  assert(shown:find('system: Answer briefly.', 1, true) and shown:find('user: What is 2+2?', 1, true),
    'what the model would be sent is in the transcript')
  picture('mcp-sampling')
  assert(#perm.pending_list() == 1, 'it is one of the approvals')
  assert(require('core.titlestatus').current() == 'approval', 'and the title says so')
  -- typing goes to the composer, not to the question
  view:set_input('')
  key('y', 'y'); key('a', 'a')
  assert(view:input_text() == 'ya' and view.pending and view.pending.decision == nil,
    'a y typed as it appears does not approve it')
  view:decide('always')
  assert(view.pending.decision == nil and not st.approve_all, 'nor does an always from elsewhere')
  view:set_input('')
  assert(sent == nil, 'nothing has been spent')
  click('Approve')
  run_until('the call ends', function() return r.done end)
  assert(((r.got.sampling or {}).content or {}).text == '4', 'the answer went back: ' .. tostring(r.raw))
  assert(sent.messages[1].content[1].text == 'What is 2+2?')
  run_until('the bar goes', function() return not view.pending end)
  assert(#perm.pending_list() == 0, 'and is settled')

  -- rejected from the keyboard, once it has it
  sent = nil
  r = call('sampler')
  run_until('it asks again', function() return view.pending end)
  chord()
  assert(view.pending.keys, 'the chord hands the keyboard over')
  key('n', 'n')
  run_until('the call ends', function() return r.done end)
  assert((r.got.sampling.error or {}).code == -1 and sent == nil, 'a no is a refusal: ' .. tostring(r.raw))
  assert(view:input_text() == '', 'and the key was not typed too')

  -- switching to Autonomous with it on screen lets it run, as nobody's yes
  r = call('sampler')
  run_until('it asks again', function() return view.pending end)
  local parked = view.pending
  st.recent = nil -- the same call a few times running would be asked about even so
  view:set_mode('auto')
  assert(parked.decision == 'approve', 'the mode answers it')
  assert(parked.approval and parked.approval.kind == 'policy', 'which is not a person answering')
  run_until('the call ends', function() return r.done end)
  view:set_mode('smart')

  -- ---- a form ----
  add('booker', '--ask', 'form')
  r = call('booker')
  run_until('the form shows', function() return view.server_form end)
  local f = view.server_form
  settle()
  local top = f.card_y
  assert(top and top >= view.position.y and top < view.position.y + view.size.y / 2, 'its first line, which names the server, is on screen')
  assert(f.form.message == 'Book a ?[31mtable?' and f.form.fields[1].label == 'Your? address', 'its text is clean')
  assert(f.values.people == '2' and f.values.quiet == true, 'defaults are filled in')
  key('q', 'q')
  assert(view:input_text() == 'q' and f.values.email == '', 'typing still goes to the composer')
  view:set_input('')
  -- sent as it is, it says what is missing and stays
  click('server:accept')
  assert(view.server_form == f and f.wrong.email and f.wrong.room and not r.done, 'two answers are missing')
  assert(f.form.fields[f.at].key == 'email', 'and the first of them is the one to fill in')
  settle()
  assert(hit('server:field:email'), 'brought into view')
  picture('mcp-form')
  click('server:field:email')
  type_text('ada@example')
  key('backspace'); key('e', 'e'); type_text('.com')
  assert(f.values.email == 'ada@example.com' and view:input_text() == '', 'typed into the field: ' .. f.values.email)
  key('tab')
  assert(f.form.fields[f.at].key == 'extras')
  key('space', ' '); key('right'); key('right'); key('space', ' ')
  key('tab'); type_text('hi there')
  key('tab'); key('backspace'); type_text('9')
  key('return')
  assert(view.server_form == f and f.wrong.people, 'nine is over its maximum')
  key('backspace'); type_text('4')
  key('tab'); key('left')
  key('tab'); key('right'); key('right')
  key('return')
  run_until('the call ends', function() return r.done end)
  local e = r.got.form or {}
  assert(e.action == 'accept', 'accepted: ' .. tostring(r.raw))
  local c = e.content
  assert(c.email == 'ada@example.com' and c.notes == 'hi there' and c.people == 4 and c.quiet == false
    and c.room == 'b' and #c.extras == 2 and c.extras[1] == 'cake' and c.extras[2] == 'band',
    'every kind of answer went back as its type: ' .. tostring(r.raw))
  run_until('the card goes', function() return not view.server_form end)

  -- declining and cancelling are different answers
  r = call('booker')
  run_until('the form shows', function() return view.server_form end)
  click('server:decline')
  run_until('the call ends', function() return r.done end)
  assert(r.got.form.action == 'decline', 'declined: ' .. tostring(r.raw))
  r = call('booker')
  run_until('the form shows', function() return view.server_form end)
  chord(); key('escape')
  run_until('the call ends', function() return r.done end)
  assert(r.got.form.action == 'cancel', 'cancelled: ' .. tostring(r.raw))

  -- ---- with no turn running, and two servers at once ----
  add('later', '--ask-after', 'sampling')
  add('also', '--ask-after', 'elicitation')
  assert(call('later')); assert(call('also'))
  run_until('one of them asks', function() return view.pending or view.server_form end)
  run_until('both wait', function() return #require('core.serverasks').queue == 2 end)
  frame()
  assert((view.pending == nil) ~= (view.server_form == nil), 'one question is on screen at a time')
  -- the end of a turn clears the bar; a server's question comes back
  if view.server_form then click('server:decline') end
  run_until('the model call is asked about', function() return view.pending end)
  local rec = view.pending
  view.pending = nil
  run_until('it is put back', function() return view.pending == rec end)
  -- its server goes: so does the question
  host.drop('later')
  run_until('the question goes', function() return view.pending == nil end)
  assert(#perm.pending_list() == 0, 'nothing is left waiting')
  if #require('core.serverasks').queue > 0 then
    run_until('the other shows', function() return view.server_form end)
    host.drop('also')
    run_until('and goes', function() return not view.server_form end)
  end

  -- a cancelled turn takes its question with it
  r = call('booker')
  run_until('the form shows', function() return view.server_form end)
  sched.kill(r.id)
  run_until('the form goes', function() return not view.server_form end)

  -- where nothing can wait for an answer there is none
  assert(host.elicit('booker', { message = 'now?' }).action == 'decline', 'outside a coroutine: declined')
  print('studio_mcp_asks: model calls and forms asked by an MCP server are shown, answered and withdrawn')
end, debug.traceback)
if not ok then io.stderr:write(tostring(err), '\n'); rawset(_G, 'STUDIO_BOOT_FAILED', true) end
require('core').quit(true)
