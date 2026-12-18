-- studio_thread_asks: the Asks tab of the Studio Threads view (BMUX-206). A
-- thread's parked approvals and its child threads' come from the one inbox
-- (GET /approvals) narrowed to the thread; a child's is labelled with the
-- child's name; Allow and Deny answer through POST /approvals/:id; "Always"
-- is not offered. The inbox is stubbed on top of the real client, so the test
-- needs no turn to park: the rest runs against a real `boggart serve`.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_thread_asks', { script = { { text = 'ok' } } })
  F.run(function()
    local store = require 'core.threadstore'
    local TVmod = require 'core.threadsview'
    local parent = F.ok('POST', '/threads', { title = 'parent', repo = F.repo }).thread
    local other = F.ok('POST', '/threads', { title = 'other', repo = F.repo }).thread

    local decided = {}
    local inbox = {
      { id = 'ap:own1', thread_id = parent.id, tool = 'write', summary = 'own.txt' },
      { id = 'ap:kid1', thread_id = parent.id, child_thread_id = 't_kid', agent = 'alpha', tool = 'bash',
        summary = 'make \27[31mtest' },
      { id = 'ap:other', thread_id = other.id, tool = 'write', summary = 'elsewhere.txt' },
    }
    -- the store keeps one client and drops answers from any other, so the
    -- inbox is stubbed on that client itself
    local c = assert(store.client(), 'a client for the serve')
    local real_inbox, real_decide = c.inbox, c.decide_inbox
    c.inbox = function(_, cb) cb(nil, { approvals = inbox }) end
    c.decide_inbox = function(_, id, decision, cb)
      decided[#decided + 1] = id .. '=' .. decision
      for i, it in ipairs(inbox) do if it.id == id then table.remove(inbox, i); break end end
      cb(nil, { ok = true })
    end

    local tv = TVmod.open(parent.id)
    tv:select(parent.id)
    local function hits(label)
      local out = {}
      for _, h in ipairs(tv.hits) do if h.item.label == label then out[#out + 1] = h end end
      return out
    end
    local function hit_like(prefix)
      return F.await(function()
        for _, h in ipairs(tv.hits) do if tostring(h.item.label):sub(1, #prefix) == prefix then return h end end
      end, 'action ' .. prefix)
    end
    F.click_rect(hit_like('Asks'))
    F.await(function() return #hits('Allow') == 2 end, 'two asks for the parent (its own and its child\'s)')
    assert(#hits('Deny') == 2, 'each ask has Deny')
    assert(#hits('Always') == 0, '"Always" is not offered in Studio')
    local a = tv.asks[parent.id]
    local whos = {}
    for _, it in ipairs(a.items) do whos[#whos + 1] = TVmod.ask_who(it) end
    assert(whos[1] == 'this thread' and whos[2] == 'child alpha', 'labelled by whose ask it is: ' .. table.concat(whos, ', '))
    for _, it in ipairs(a.items) do assert(it.thread_id == parent.id, 'only this thread\'s asks') end
    F.await(function() for _, h in ipairs(tv.hits) do if h.item.label == 'Asks (2)' then return true end end end, 'the tab counts them')

    -- Deny the child's ask, then Allow the thread's own
    local kid_deny
    for _, h in ipairs(hits('Deny')) do if h.item.ask == 'ap:kid1' then kid_deny = h end end
    F.click_rect(kid_deny)
    F.await(function() return tv.message and tv.message.text:find('Denied bash for child alpha', 1, true) end, 'deny reported')
    F.await(function() return #hits('Allow') == 1 end, 'one ask left')
    F.click_rect(hits('Allow')[1])
    F.await(function() return tv.message and tv.message.text:find('Allowed write for this thread', 1, true) end, 'allow reported')
    assert(decided[1] == 'ap:kid1=deny' and decided[2] == 'ap:own1=allow', 'decisions sent: ' .. table.concat(decided, ' '))
    F.await(function() return #hits('Allow') == 0 end, 'nothing left')
    c.inbox, c.decide_inbox = real_inbox, real_decide
    print('studio_thread_asks: own and child asks listed and labelled, Allow/Deny answer them, no Always')
  end)
end)
