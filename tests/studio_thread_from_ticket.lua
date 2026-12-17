-- studio_thread_from_ticket (BMUX-167 #5877, the Studio half): From ticket
-- lists the tracker's open tickets (GET /tracker/tasks), and starting T-1
-- sends the same POST /threads {task_key, repo, run} the bmux cTUI picker
-- sends, so both give the same row; the first prompt carries the title and
-- each criterion.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_thread_from_ticket', {
    script = { { text = 'on it' } },
    before_serve = function(F)
      local out = F.eval([[
        if not bog.db then bog.store.open() end
        local tc = require("tracker_core")
        local function T(a) local r = tc.native(a); assert(not tostring(r):find("^Error"), r); return r end
        T{ noun = "project", action = "create", key = "T", name = "Test" }
        T{ noun = "task", action = "create", project = "T", title = "Fix the login flow",
           description = "The login button does nothing on Safari." }
        T{ noun = "criteria", action = "add", key = "T-1", text = "clicking login opens the form" }
        T{ noun = "criteria", action = "add", key = "T-1", text = "a test covers the Safari path" }
        T{ noun = "task", action = "create", project = "T", title = "Second ticket" }
        print("seeded")
      ]])
      assert(out:find('seeded', 1, true), 'tracker seeded: ' .. out)
    end,
  })
  F.run(function()
    local store = require 'core.threadstore'
    local TVmod = require 'core.threadsview'
    local tv = TVmod.open()
    -- what Studio sends is what the cTUI sends (lua/bmux/tuithreads.lua)
    local sent
    local client = store.client()
    local create = client.create
    client.create = function(self, fields, cb) sent = fields; return create(self, fields, cb) end

    local hit = F.await(function() for _, h in ipairs(tv.hits) do if h.item.label == 'From ticket' then return h end end end, 'From ticket')
    F.click_rect(hit)
    F.enter('T-1  Fix the login flow', 'Thread from ticket')
    F.enter('Open and send the ticket as the first prompt', 'Thread for T-1')
    F.enter(F.repo, 'Repository for T-1')
    local row = F.await(function() for _, r in ipairs(store.rows) do if r.task_key == 'T-1' then return r end end end, 'T-1 row')
    client.create = create
    assert(sent and sent.task_key == 'T-1' and sent.repo == F.repo and sent.run == true, 'the cTUI body')
    local t = F.thread(row.id)
    assert(t.task_key == 'T-1' and t.branch == 't-1-fix-the-login-flow' and t.title == 'Fix the login flow',
      '#5877: the row: ' .. require('json').encode(t))
    -- the same body as the cTUI picker sends gives the same kind of row
    local c2 = F.ok('POST', '/threads', TVmod.ticket_fields('T-2', F.repo, false)).thread
    assert(c2.task_key == 'T-2' and c2.branch == 't-2-second-ticket' and c2.title == 'Second ticket', 'the cTUI-shaped row')
    -- the first prompt reached the model with the title and every criterion
    F.await(function()
      local s = F.read(F.reqlog) or ''
      return s:find('Fix the login flow', 1, true) and s:find('clicking login opens the form', 1, true)
        and s:find('a test covers the Safari path', 1, true)
    end, 'the first prompt carries the ticket', 60)
    print('studio_thread_from_ticket: ticket picker -> POST /threads {task_key, repo, run}; first prompt has title and criteria')
  end)
end)
