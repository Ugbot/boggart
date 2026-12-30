-- The first minutes in Studio (BSTUD-90, -92, -93, -94, -95), through the real
-- views in a fresh HOME:
--   * Welcome picks a provider preset from the catalog, stores the key in that
--     provider's slot, writes the preset's endpoint and wire when it tests,
--     runs the test through bog.api.run_on, and then offers runnable next steps
--   * Welcome points at the Library with a button that opens it
--   * a provider error is one line, its raw body behind a "details" toggle
--   * one new-chat button while the rail shows it; the rail says Automations
--   * the keyboard-hints line is three keys, the rest behind F1
local ok, err = xpcall(function()
  local core = require 'core'
  local AgentView = require 'core.agentview'
  local W = require 'core.welcomeview'
  local function frame() core.redraw = true; core.frame_start = system.get_time(); core.step() end
  local function hit(hits, id)
    for _, h in ipairs(hits or {}) do
      local it = h.item
      if it and (it.id == id or it.label == id) then return h end
    end
  end

  -- ---- first run ---------------------------------------------------------
  -- The test HOME survives between runs, so put it back to "never set up"
  -- first. Guarded: this clears every stored credential, which is only ever
  -- acceptable in a HOME the test harness made.
  assert((os.getenv('HOME') or ''):find('testhome', 1, true), 'runs only under the ctest HOME')
  auth.clear(); bog.api.forget_auth(); bog.store.kv_del('studio.welcome.seen')
  if not (os.getenv('ANTHROPIC_API_KEY') or os.getenv('ANTHROPIC_BASE_URL')) then
    assert(W.needs_setup(), 'no provider and never dismissed: Welcome has to open')
  end

  -- ---- the keyboard-hints line (BSTUD-95) ---------------------------------
  local parts = 0
  for _ in (AgentView.KEY_HINT .. ' \u{00B7} '):gmatch('(.-) \u{00B7} ') do parts = parts + 1 end
  assert(parts <= 3, 'at most three hints, got ' .. parts .. ': ' .. AgentView.KEY_HINT)
  assert(AgentView.KEY_HINT:find('F1', 1, true), 'the hints name the key for the rest')
  local f1 = require('core.keymap').map['f1'] or {}
  local bound = false
  for _, c in ipairs(f1) do bound = bound or c == 'help:shortcuts' end
  assert(bound, 'F1 opens the shortcuts cheatsheet')
  local view = AgentView(); core.root_view:get_active_node():add_view(view); core.set_active_view(view)
  local shown = false
  for _, e in ipairs(view.entries) do shown = shown or e.text == AgentView.KEY_HINT end
  assert(shown, 'the panel opens with the short hints line')

  -- ---- one new-chat entry point; the rail says Automations (BSTUD-94) ------
  local studio = core.studio
  local saved_sidebar, saved_legacy = studio.sidebar, studio.legacy
  local function labels()
    local out = {}
    for _, it in ipairs(view:toolbar_items()) do out[it.label] = it.command end
    return out
  end
  studio.legacy = nil
  studio.sidebar = { visible = true }
  assert(labels()['New chat'] == nil, 'with the rail showing, its "+ New" is the one new-chat button')
  studio.sidebar = { visible = false }
  assert(labels()['New chat'] == 'agent:new-session', 'rail hidden: the toolbar keeps New chat')
  studio.sidebar, studio.legacy = saved_sidebar, saved_legacy
  local rail = studio.sidebar
  assert(rail and rail.draw, 'the shell has its rail')
  local was = rail.visible
  rail.visible = true; frame()
  assert(rail.hits and #rail.hits > 0, 'the rail drew its buttons')
  assert(not hit(rail.hits, 'Prompts'), 'the rail no longer says Prompts')
  local a = hit(rail.hits, 'Automations')
  assert(a and a.item.command == 'agent:run-recipe', 'the rail button says Automations')
  rail.visible = was
  local legacy_labels = {}
  studio.legacy = true
  for _, it in ipairs(view:toolbar_items()) do legacy_labels[it.label] = true end
  studio.legacy = saved_legacy
  assert(legacy_labels['Automations'] and not legacy_labels['Prompts'], 'the legacy strip says Automations too')

  -- ---- a provider error: one line, details behind a toggle (BSTUD-92) -----
  local raw = '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"},"request_id":"req_0fixture"}'
  local kind, msg, opts = bog.api.classify_status(401, raw)
  local perr = select(2, pcall(bog.api.fail, kind, msg, opts))
  local e = view:push_error(perr)
  assert(e.text == 'API key rejected (HTTP 401).', 'the headline is the plain words: ' .. tostring(e.text))
  assert(e.collapsed and e.details:find('req_0fixture', 1, true), 'the raw body is kept, folded')
  local function laid_out()
    local t = {}
    for _, r in ipairs(view:layout(e, 200)) do
      for _, tok in ipairs(r) do if type(tok) == 'table' and type(tok[2]) == 'string' then t[#t + 1] = tok[2] end end
    end
    return table.concat(t, '\n')
  end
  assert(not laid_out():find('req_0fixture', 1, true), 'folded: no request id on screen')
  assert(laid_out():find('details', 1, true), 'folded: a details toggle is on screen')
  frame()
  local tog = hit(view.hits, 'toggle-details')
  assert(tog, 'the details row is clickable')
  tog.item.action()
  assert(laid_out():find('req_0fixture', 1, true) and laid_out():find('invalid x-api-key', 1, true),
    'opened: the raw body is there to read and copy')

  -- ---- Welcome: a provider preset, its key, a test call, next steps (BSTUD-90)
  local wv = W.open()
  frame()
  local lib = hit(wv.hits, W.LIBRARY_LABEL)
  assert(lib, 'Welcome points at the Library (BSTUD-93)')
  local saved_open_library, opened = studio.open_library, nil
  studio.open_library = function(section) opened = section or 'library' end
  lib.item.action()
  studio.open_library = saved_open_library
  assert(opened, 'the Library button opens the Library')

  local names = {}
  for _, p in ipairs(W.providers()) do names[p.name] = p end
  assert(names.anthropic and names.openai, 'the presets come from the model catalog')
  assert(not names['local'] and not names.typesafe, 'local servers and non-chat rows are not key presets')
  wv:choose('api'); frame()
  local pick = hit(wv.hits, names.openai.label)
  assert(pick, 'the provider row offers OpenAI')
  pick.item.action(); frame()
  assert(wv.provider == 'openai', 'OpenAI picked')
  assert(wv:fields()[1].label == 'OpenAI API key', 'the key field is for the picked provider')
  assert(auth.base_url() == nil, 'picking a preset writes nothing yet')
  wv:edit(1); wv.field:input('sk-fixture-openai-0123456789'); wv:commit()
  if not os.getenv('OPENAI_API_KEY') then
    assert(wv.notice and not wv.notice.bad, 'key stored: ' .. tostring(wv.notice and wv.notice.text))
  end
  assert(auth.has_key('openai'), 'the key went into the OpenAI slot')

  local saved_run, asked = bog.api.run_on, nil
  bog.api.run_on = function(sess, text, on_text, o)
    asked = { endpoint = bog.api.endpoint(), model = sess.model, tools = o.tools() }
    on_text('OK')
  end
  wv:test()
  for _ = 1, 50 do if not wv.job then break end; wv:tick() end
  bog.api.run_on = saved_run
  assert(asked and asked.endpoint:find('api.openai.com', 1, true), 'the test call went to the preset: ' .. tostring(asked and asked.endpoint))
  assert(#asked.tools == 0, 'the test call is a bare turn')
  assert(wv.result and wv.result.good, 'the test passed: ' .. tostring(wv.result and wv.result.headline))
  assert(auth.base_url() == 'https://api.openai.com' and auth.wire() == 'openai', 'the preset was written when tested')
  assert(wv:ready(), 'ready once the test passes')
  frame()
  for _, st in ipairs(W.NEXT_STEPS) do assert(hit(wv.hits, st.label), 'next step offered: ' .. st.label) end

  local agent, sent = AgentView(), nil
  core.root_view:get_active_node():add_view(agent)
  agent.send_prompt = function(_, t) sent = t end
  local saved_open_agent = studio.open_agent
  studio.open_agent = function() return agent end
  hit(wv.hits, W.NEXT_STEPS[1].label).item.action()
  studio.open_agent = saved_open_agent
  assert(sent == W.NEXT_STEPS[1].prompt, 'one click sends the suggestion')
  assert(not W.needs_setup(), 'configured and seen: Welcome does not come back')

  -- Back to Anthropic: the endpoint this screen wrote for OpenAI is cleared.
  local wv2 = W.open()
  assert(wv2.route == 'api' and wv2.provider == 'openai', 'reopened on the stored preset')
  wv2:choose_provider('anthropic'); wv2:apply()
  assert(auth.base_url() == nil, 'the preset endpoint is cleared on the way back to Anthropic')
  assert(auth.wire() == 'anthropic', 'and the wire with it')

  -- A narrow view: a provider name longer than the column is elided, never
  -- drawn past the edge, where it could be neither read nor clicked.
  local wide = wv2.size.x
  wv2.size.x = 280
  renderer.begin_frame(); wv2:draw(); renderer.end_frame()
  assert(#wv2.hits > 5, 'the provider row drew')
  for _, h in ipairs(wv2.hits) do
    assert(h.x + h.w <= wv2.position.x + wv2.size.x + 1, 'narrow: "' .. tostring(h.item.id) .. '" runs outside the view')
  end
  wv2.size.x = wide

  -- The first message closes Welcome and leaves the chat on screen, not the tab
  -- that was next to Welcome.
  local leaf, beside, chat = core.root_view:get_primary_node(), AgentView(), AgentView()
  leaf:add_view(beside); leaf:add_view(chat)
  local idx = leaf:get_view_idx(W.open())
  assert(leaf.views[idx + 1] == beside, 'another tab comes next')
  bog.api.run_on = function() end   -- the turn itself never runs here
  assert(chat:submit('hello'), 'the first message is sent')
  local root = core.root_view.root_node
  assert(not root:get_node_for_view(W.instance), 'Welcome is closed')
  assert(root:get_node_for_view(chat).active_view == chat and core.active_view == chat, 'the chat is in front')

  print('studio_onboarding: provider preset wizard, test call, next steps, Library pointer, error details, one new-chat button, short hints pass')
end, debug.traceback)
if not ok then io.stderr:write(tostring(err), '\n'); rawset(_G, 'STUDIO_BOOT_FAILED', true) end
require('core').quit(true)
