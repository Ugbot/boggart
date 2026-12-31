-- studio_threads (BSTUD-81): Studio's door to the serve's threads.
--   #5656 Fleet's New thread posts POST /threads and the thread appears in
--         the sidebar's Threads section
--   #5657 the server-mode Resume picker lists GET /threads; Remove on a dirty
--         thread asks before it sends discard=1, and No keeps the work
--   BSTUD-86 the rows follow the serve's thread event feed (SSE), not polling
-- Also: a hostile title is drawn without its control bytes.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_threads')
  F.run(function()
    local core = require 'core'
    local shell = require 'shell'
    local store = require 'core.threadstore'
    local json = require 'json'

    -- #5656: Fleet -> New thread -> title, repository -> POST /threads
    shell.switch('fleet')
    local fleet = require('core.swarmview').ensure()
    local hit = F.await(function()
      for _, r in ipairs(fleet.hits or {}) do if r.item.label == 'New thread' then return r end end
    end, 'Fleet New thread action')
    F.click_rect(hit)
    F.enter('alpha', 'New thread title')
    F.enter(F.repo, 'Repository')
    local row = F.await(function() for _, r in ipairs(store.rows) do if r.title == 'alpha' then return r end end end,
      'the new thread in the store')
    local listed
    for _, t in ipairs(F.ok('GET', '/threads').threads) do if t.id == row.id then listed = t end end
    assert(listed and listed.branch == row.branch and listed.repo, 'POST /threads made the thread the API lists')
    local tv = require('core.threadsview').instance
    assert(tv and tv.selected_id == row.id, 'the new thread is selected in the Threads view')

    -- the sidebar's Threads section shows it
    shell.switch('agent')
    local sidebar = require('core.studio').sidebar
    F.await(function()
      for _, h in ipairs(sidebar.hits or {}) do if h.item.thread == row.id then return true end end
    end, 'thread row in the sidebar')

    -- a hostile title: cleaned before drawing
    local hostile = F.ok('POST', '/threads', { title = 'evil\27]0;pwn\7\27[2Jx', repo = F.repo }).thread
    local hrow = F.await(function() return store.find(hostile.id) end, 'hostile row')
    assert(not hrow.title:find('[%z\1-\31\127]'), 'control bytes are stripped from the title')

    -- #5657 (1): Resume lists the threads (GET /threads) by their sessions
    F.turn(row.id, 'hello')
    local joined = F.ws.session
    local choices
    joined.agents:resume_picker(function(c) choices = c end)
    F.await(function() return choices end, 'resume picker')
    local sid = F.thread(row.id).sid
    local found = false
    for _, c in ipairs(choices) do if c.sid == sid and c.name == 'alpha' then found = true end end
    assert(sid and found, 'the resume picker offers the thread session ' .. tostring(sid) .. ' ' .. json.encode(choices))
    F.key('Escape'); F.tick()

    -- BSTUD-87: the serve ran alpha's turn and holds its owner lease, so the
    -- picker marks it in use and picking it opens no second driver
    local api_row = F.thread(row.id)
    assert(type(api_row.leased) == 'table' and api_row.leased.pid, 'GET /threads says who holds the lease ' .. json.encode(api_row))
    local pick
    for _, c in ipairs(choices) do if c.sid == sid then pick = c end end
    assert(pick.busy and pick.text:find('[in use]', 1, true), 'the leased thread is marked in use ' .. json.encode(pick))
    local launched = false
    local real_launch = joined.agents.launch
    joined.agents.launch = function() launched = true end
    local okr, why = joined.agents:resume_thread(pick)
    joined.agents.launch = real_launch
    assert(not okr and why and not launched, 'resuming a leased thread is refused, nothing is launched')
    -- a free thread still launches
    joined.agents.launch = function() launched = true end
    assert(joined.agents:resume_thread({ sid = sid, name = 'alpha' }) and launched, 'a free pick launches')
    joined.agents.launch = real_launch

    -- #5657 (2): Remove on a dirty thread asks before discard=1
    tv = require('core.threadsview').open(row.id)
    F.tick()
    -- the pointer moves over it: a view's `cursor` is the pointer's shape there
    require('core').root_view:on_mouse_moved(tv.position.x + tv.size.x / 2, tv.position.y + tv.size.y / 2, 1, 1)
    local cwd = F.thread(row.id).cwd
    F.write(cwd .. '/work.txt', 'unsaved work\n')
    local function yes_no(label)
      return F.await(function()
        for _, h in ipairs(tv.hits) do if h.item.label == label then return h end end
      end, 'confirm ' .. label)
    end
    F.click_rect(F.await(function() for _, h in ipairs(tv.hits) do if h.item.label == 'Remove' then return h end end end, 'Remove'))
    assert(tv.confirm and tv.confirm.text:find('Remove thread alpha', 1, true), 'Remove asks first')
    F.click_rect(yes_no('Yes'))
    F.await(function() return tv.confirm and tv.confirm.text:find('uncommitted', 1, true) end, 'dirty asks before discard')
    assert(F.thread(row.id).state ~= 'removed', 'nothing removed before the person says so')
    assert(F.read(cwd .. '/work.txt') == 'unsaved work\n', 'the work is still there')
    F.click_rect(yes_no('No'))
    F.await(function() return tv.message and tv.message.text:find('Kept alpha', 1, true) end, 'No keeps it')
    assert(F.thread(row.id).state ~= 'removed' and F.read(cwd .. '/work.txt'), 'No keeps the thread and its work')
    -- and Yes, Yes removes it with discard=1
    tv:remove(store.find(row.id)); F.click_rect(yes_no('Yes'))
    F.await(function() return tv.confirm and tv.confirm.text:find('uncommitted', 1, true) end, 'asked again')
    F.click_rect(yes_no('Yes'))
    F.await(function() return F.thread(row.id).state == 'removed' end, 'removed after discard')
    assert(F.git(F.repo, 'rev-parse --verify -q refs/boggart/' .. row.id .. '/final') ~= '', 'the final checkpoint keeps the work')

    -- BSWARM-45: a thread whose turn was cut off offers Resume, and no other does
    do
      local function resume_of(r)
        for _, it in ipairs(tv:actions(r)) do if it.label == 'Resume' then return it end end
      end
      local cut = { id = 't_cut', title = 'cut', state = 'idle', wait = { kind = 'interrupted', since = 1 } }
      assert(not resume_of({ id = 't_cut', title = 'cut', state = 'idle' }), 'nothing to resume')
      local real, refresh, asked = store.client, store.refresh, nil
      store.refresh = function() end
      store.client = function() return { resume = function(_, id, cb) asked = id; cb(nil, { continued = false, waiting = 'approval' }) end } end
      local okr, whyr = pcall(function() resume_of(cut).action() end)
      store.client, store.refresh = real, refresh
      assert(okr, whyr)
      assert(asked == 't_cut' and tv.message.text == 'Not continued: approval', 'Resume asks the serve and says its answer')
    end

    -- BSTUD-86: the rows follow the serve's SSE feed, not a 2 s poll. With
    -- polling and the slow resync pushed out of reach, a thread made behind
    -- Studio's back (straight at the API) still shows, because its
    -- thread:created event re-reads the list.
    F.await(function() return store.feed == 'live' end, 'the thread event feed is live')
    local poll, resync = store.POLL, store.RESYNC
    store.POLL, store.RESYNC = 1e9, 1e9
    local live = F.ok('POST', '/threads', { title = 'by event', repo = F.repo }).thread
    F.await(function() return store.find(live.id) end, 'a thread made elsewhere arrives by event', 10)
    store.POLL, store.RESYNC = poll, resync
    print('studio_threads: Fleet New thread -> POST /threads -> sidebar; resume picker from GET /threads; dirty remove asks before discard; rows follow the event feed')
  end)
end)
