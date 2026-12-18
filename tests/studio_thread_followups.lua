-- studio_thread_followups: the Studio halves of child threads (BMUX-206) and
-- queued / steered follow-ups (BMUX-196) in the Threads view, against a real
-- `boggart serve --socket` and the stand-in model (a slow first turn).
--   * a child thread (parent_thread, meta.child) is listed right under its
--     parent at depth 1 with its name; Cancel on the parent stops the turn
--   * while a turn runs, Queue follow-up and Steer send POST .../prompt
--     {delivery}; the Queue tab lists the thread's one queue (the server's),
--     and Edit (PATCH), Remove (DELETE) and Send now act on an item
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_thread_followups',
    { script = { { wait = 25, text = 'slow first done' }, { text = 'ok' }, { text = 'ok' }, { text = 'ok' } } })
  F.run(function()
    local store = require 'core.threadstore'
    local json = require 'json'
    local TVmod = require 'core.threadsview'

    local parent = F.ok('POST', '/threads', { title = 'parent', repo = F.repo }).thread
    -- a child of the parent, as a spawn from its turn records it
    local kid = F.ok('POST', '/threads/attach', { cwd = F.repo, title = 'kid task' }).thread
    local out = F.eval(string.format([[
      local TS = require("threadstore"); local r = TS.get(%q)
      local meta = type(r.meta) == "table" and r.meta or {}
      meta.child = { name = "alpha", agent = "worker" }
      assert(TS.set(r.id, { parent_thread = %q, meta = meta }))
      print("child ok")]], kid.id, parent.id))
    assert(tostring(out):find('child ok', 1, true), 'the child row is recorded: ' .. tostring(out))
    local other = F.ok('POST', '/threads', { title = 'other', repo = F.repo }).thread

    local tv = TVmod.open(parent.id)
    -- BMUX-206: the child under its parent
    F.await(function()
      store.refresh(); local r = store.find(kid.id); return r and r.depth == 1
    end, 'the child is listed (children=1) at depth 1')
    local order = {}
    F.await(function()
      order = {}
      for _, h in ipairs(tv.hits) do if h.item.thread then order[#order + 1] = h.item end end
      return #order >= 3
    end, 'thread rows drawn')
    local pi, ki
    for i, it in ipairs(order) do if it.thread == parent.id then pi = i elseif it.thread == kid.id then ki = i end end
    local ids = {}
    for _, it in ipairs(order) do ids[#ids + 1] = tostring(it.thread) .. '/' .. tostring(it.depth) end
    assert(pi and ki == pi + 1, 'the child is drawn right under its parent: ' .. table.concat(ids, ' ')
      .. ' parent ' .. parent.id .. ' kid ' .. kid.id)
    assert(order[ki].depth == 1 and order[ki].parent == parent.id, 'drawn as a child of the parent')
    local TV = require 'bmux.threadview'
    assert(TV.row_text(store.find(kid.id), 60):find('alpha: kid task', 1, true), 'with its name')
    assert(other.id, 'another top-level thread')

    local function hit(label)
      return F.await(function()
        for _, h in ipairs(tv.hits) do if h.item.label == label then return h end end
      end, 'action ' .. label)
    end
    local function hit_like(prefix)
      return F.await(function()
        for _, h in ipairs(tv.hits) do if tostring(h.item.label):sub(1, #prefix) == prefix then return h end end
      end, 'action ' .. prefix)
    end
    local function queue() return F.ok('GET', '/threads/' .. parent.id .. '/queue').items or {} end

    -- an idle thread offers Prompt; the prompt starts the slow turn
    tv:select(parent.id)
    F.click_rect(hit('Prompt'))
    F.enter('first', 'Prompt parent')
    F.await(function() return tv.message and tv.message.text:find('Turn started in parent', 1, true) end, 'turn started')
    F.await(function() store.refresh(); local r = store.find(parent.id); return r and r.turn == 'running' end, 'the turn runs', 30)

    -- BMUX-196: queue two follow-ups while it runs
    F.click_rect(hit('Queue follow-up'))
    F.enter('second', 'Queue a follow-up for parent')
    F.await(function() return tv.message and tv.message.text:find('Queued for the next turn of parent', 1, true) end, 'second queued')
    F.click_rect(hit('Queue follow-up'))
    F.enter('third', 'Queue a follow-up')
    F.await(function() return #queue() == 2 end, 'two follow-ups on the server')

    -- the Queue tab lists them, oldest first
    F.click_rect(hit_like('Queue ('))
    F.await(function() local q = tv.queues[parent.id]; return q and q.items and #q.items == 2 end, 'the Queue tab lists two')
    assert(tv.queues[parent.id].items[1].text == 'second', 'oldest first')
    -- Edit (PATCH .../queue/:id)
    F.click_rect(hit('Edit'))
    F.enter('second edited', 'Edit the queued follow-up')
    F.await(function() local q = queue(); return q[1] and q[1].text == 'second edited' end, 'the edit reached the server')
    F.await(function() local q = tv.queues[parent.id]; return q.items[1] and q.items[1].text == 'second edited' end, 'and the view')
    -- Remove the second item (DELETE)
    F.await(function()
      local n = 0
      for _, h in ipairs(tv.hits) do if h.item.label == 'Remove' and h.item.queued then n = n + 1 end end
      return n == 2
    end, 'two Remove buttons')
    local removes = {}
    for _, h in ipairs(tv.hits) do if h.item.label == 'Remove' and h.item.queued then removes[#removes + 1] = h end end
    F.click_rect(removes[2])
    F.await(function() local q = queue(); return #q == 1 and q[1].text == 'second edited' end, 'third removed on the server')
    -- Steer folds into the running turn (not queued)
    F.click_rect(hit('Steer'))
    F.enter('steer me', 'Steer the running turn of parent')
    F.await(function() return tv.message and tv.message.text:find('Steered into the running turn of parent', 1, true) end, 'steered')
    assert(#queue() == 1, 'a steer is not queued')
    -- Send now steers the queued item into the running turn
    F.click_rect(hit('Send now'))
    F.await(function() return #queue() == 0 end, 'send now took it off the queue')
    F.await(function() return tv.message and tv.message.text:find('Steered into the running turn', 1, true) end, 'send now steered it')

    -- BMUX-206: Cancel stops the turn
    F.click_rect(hit('Cancel'))
    F.await(function() return tv.message and tv.message.text:find('Cancelled the turn in parent', 1, true) end, 'cancel reported')
    F.await(function() local t = F.thread(parent.id); return t.active_turn == json.null or t.active_turn == nil end, 'the turn ended', 30)
    print('studio_thread_followups: child under parent; prompt, queue, steer, Queue tab edit/remove/send now; cancel')
  end)
end)
