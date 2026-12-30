-- studio_bmux_resume (BSTUD-84): Resume Boggart TUI on a joined server offers
-- the server's sessions, as the legacy launcher does. Three threads with a
-- session each give a chooser with three of them; picking one launches a
-- Boggart TUI with that session's resume_id in its directory.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_bmux_resume', {
    -- a session starts with a thread's first turn. These were made by a
    -- process that has gone, so nobody holds them
    before_serve = function(F)
      local said = F.eval(string.format([[
        local T = require('threadops')
        for _, title in ipairs({ 'one', 'two', 'three' }) do
          assert(T.bind(assert(T.open({ repo = %q, title = title })).id))
        end
        assert(T.unbind()); print('seeded')]], F.repo))
      assert(said:find('seeded', 1, true), 'three threads with sessions: ' .. said)
    end })
  F.run(function()
    local json = require 'json'
    local modal = require 'shell.modal'
    local want = {}
    for _, t in ipairs(F.ok('GET', '/threads').threads) do
      assert(type(t.sid) == 'string' and t.sid ~= '', 'the thread has a session ' .. json.encode(t))
      want[t.title] = t
    end
    local agents = F.ws.session.agents

    -- the chooser as it was opened, and the launch as the server would get it
    local shown, on_pick
    local real_chooser = modal.chooser
    modal.chooser = function(title, choices, pick) shown, on_pick = { title = title, choices = choices }, pick end
    local launched
    F.await(function() return agents.client and agents.client:can_command() end, 'the server takes agent commands')
    local real_launch = agents.client.launch
    agents.client.launch = function(_, opts) launched = opts end

    -- New server agent -> Resume Boggart TUI
    agents:choose()
    local resume
    for _, c in ipairs(shown.choices) do if c.text == 'Resume Boggart TUI' then resume = c end end
    assert(resume, 'the new agent chooser offers Resume')
    shown = nil
    on_pick(resume)
    F.await(function() return shown end, 'the resume chooser')
    assert(shown.title == 'Resume thread', shown.title)
    local sessions, typed = {}, 0
    for _, c in ipairs(shown.choices) do if c.sid then sessions[#sessions + 1] = c elseif c.typed then typed = typed + 1 end end
    assert(#sessions == 3 and typed == 1, 'three sessions and a typed id ' .. json.encode(shown.choices))
    for _, c in ipairs(sessions) do
      local t = want[c.name]
      assert(t and c.sid == tostring(t.sid) and not c.busy, 'each is a thread\'s own free session ' .. json.encode(c))
    end

    -- pick the second one
    local two
    for _, c in ipairs(sessions) do if c.name == 'two' then two = c end end
    on_pick(two)
    F.await(function() return launched end, 'the launch')
    assert(launched.provider == 'boggart' and launched.resume_id == tostring(want.two.sid), json.encode(launched))
    assert(launched.cwd == want.two.cwd, 'in the thread\'s worktree ' .. tostring(launched.cwd))
    F.ws.session.launching = false
    modal.chooser, agents.client.launch = real_chooser, real_launch
  end)
end)
