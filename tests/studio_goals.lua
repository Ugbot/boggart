-- studio_goals: Studio's Goals tab over a real `boggart serve` (BSWARM-15).
-- A goal with two workers is stored before the serve starts. The tab opens
-- it and moves the goal's shared selection by a typed key, by a key routed
-- through the keymap and by a click; each lands on the serve (GET
-- /goals/:id/nav), and a move made by another surface (a POST naming bmux)
-- shows up in the tab without any input there.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_goals', {
    script = { { text = 'ok' } },
    before_serve = function(F)
      local out = F.eval([[
bog.store.open()
local G, K = require("goal"), require("threadkids")
local agent = 3000
local function spawn(name)
  local kid = K.prepare{ task = name .. " task", name = name }
  agent = agent + 1
  K.started(kid, { id = agent })
  K.finished(agent, "ok")
end
G.run{ task = "ship the release", persist = true, max_turns = 2, session = { id = 7 },
  runner = function(_, sink) spawn("builder"); spawn("tester"); sink("done " .. G.SENTINEL) end }
io.write("SEEDED ", #require("goalstore").list(), "\n")]])
      assert(out:find('SEEDED 1', 1, true), 'seeded a goal: ' .. out)
    end,
  })
  F.run(function()
    local core = require 'core'
    local GV = require 'core.goalsview'
    local goals = F.ok('GET', '/goals').goals
    assert(#goals == 1, 'the serve lists the stored goal')
    local gid = goals[1].id
    local function shared() return F.ok('GET', '/goals/' .. gid .. '/nav').nav end
    local rows = shared().rows
    assert(#rows == 5 and rows[2].kind == 'worker' and rows[3].kind == 'evidence', 'goal, two workers and their evidence')

    local v = GV.open(gid)
    F.await(function() return v.pane.nav and v.pane.nav.selected == 'goal' end, 'the tab shows the goal')

    -- a typed key
    v:on_text_input('j')
    F.await(function() return shared().selected == rows[2].key end, 'j moves the shared selection to the first worker')
    -- a key routed through the keymap (lite sends Down to a command)
    core.set_active_view(v)
    F.key('down')
    F.await(function() return shared().selected == rows[3].key end, 'Down moves it to that worker\'s evidence')
    F.await(function() return v.pane.nav.selected == rows[3].key end, 'and the tab marks it')

    -- a click on the last worker's row, at the place the tab drew it
    F.await(function() return #v.row_hits == 5 end, 'the tab drew five rows')
    local hit
    for _, h in ipairs(v.row_hits) do if h.index == 4 then hit = h end end
    F.click_rect({ x = v.position.x + 20, y = hit.y, w = 1, h = hit.h })
    F.await(function() return shared().selected == rows[4].key end, 'a click selects the row under it')

    -- another surface moves it; the tab follows without input
    F.ok('POST', '/goals/' .. gid .. '/nav', { op = 'move', delta = 1, surface = 'bmux' })
    F.await(function() return v.pane.nav and v.pane.nav.selected == rows[5].key end, 'a move made in bmux shows in the tab', 15)
    assert(shared().surface == 'bmux', 'the shared state says which surface moved it')

    -- nothing needs input: jump says so rather than moving
    v:on_text_input('a')
    F.await(function() return v.pane.error and v.pane.error:find('needs input', 1, true) end, 'jump with nothing to answer is refused')
    assert(shared().selected == rows[5].key, 'and the selection stays')
  end)
end)
