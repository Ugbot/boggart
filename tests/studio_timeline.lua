-- studio_timeline (BSTUD-85 #5879): a thread's per-turn checkpoints in
-- Studio. Three turns give three entries; Diff shows what a turn changed;
-- Restore to turn 1 (asked first) leaves the worktree equal to checkpoint 1
-- and the transcript ending at turn 1.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
local function write(path, content) return { tool_use = { id = 'toolu_' .. content, name = 'write', input = { path = path, content = content .. '\n' } } } end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_timeline', { script = {
    write('t.txt', 'one'), { text = 'did one' },
    write('t.txt', 'two'), { text = 'did two' },
    write('t.txt', 'three'), { text = 'did three' },
  } })
  F.run(function()
    local json = require 'json'
    local t = F.ok('POST', '/threads', { title = 'tl', repo = F.repo }).thread
    -- BMUX-223 #6270 (Studio half): the window title says Needs approval while
    -- the thread's write waits on a person, and is plain once the turn ends
    local core = require 'core'
    require('core.threadsview').open(t.id)
    local function title() return core.window_title or '' end
    F.ok('POST', '/threads/' .. t.id .. '/prompt', { text = 'turn one', approvals = 'park' })
    F.await(function() return title():find('^Needs approval') end, '#6270: Needs approval in the window title: ' .. title(), 30)
    local ap = F.await(function() local a = F.ok('GET', '/threads/' .. t.id .. '/approvals').approvals; return a and a[1] end, 'the parked ask')
    F.request('POST', '/threads/' .. t.id .. '/approvals/' .. ap.request_id:gsub(':', '%%3A'), { decision = 'approve' })
    F.await(function() local x = F.thread(t.id); return x.active_turn == nil or x.active_turn == json.null end, 'turn one ends', 60)
    F.await(function() return not title():find('^Needs approval') and not title():find('^Working') end, 'a plain title once the turn ends: ' .. title(), 30)
    F.turn(t.id, 'turn two'); F.turn(t.id, 'turn three')
    assert(F.read(t.cwd .. '/t.txt') == 'three\n', 'three turns ran')

    local tv = require('core.threadsview').open(t.id)
    -- BSTUD-86: record what the view sends, so "nothing before Yes" is checked
    -- on the wire; the revert op is an async 202 the worktree shows only later
    local sent = {}
    local client = assert(require('core.threadstore').client(), 'joined')
    local request = client.request
    client.request = function(self, method, path, ...)
      sent[#sent + 1] = method .. ' ' .. tostring(path)
      return request(self, method, path, ...)
    end
    local function posted(what)
      for _, r in ipairs(sent) do if r:find('^POST ') and r:find(what, 1, true) then return r end end
    end
    local function hit(pred, label)
      return F.await(function() for _, h in ipairs(tv.hits) do if pred(h.item) then return h end end end, label)
    end
    F.click_rect(hit(function(i) return i.label == 'Timeline' end, 'Timeline tab'))
    local entries = F.await(function() local e = tv:timeline(t.id); return #e == 3 and e end, '3 entries')
    assert(entries[1].n == 1 and entries[3].n == 3, '#5879: 3 turns -> 3 entries')

    -- the diff of turn 2
    F.click_rect(hit(function(i) return i.label == 'Diff' and i.turn == 2 end, 'Diff turn 2'))
    F.await(function() return tv.turn_view and tv.turn_view.d.lines end, 'turn diff')
    local txt = {}
    for _, l in ipairs(tv.turn_view.d.lines) do txt[#txt + 1] = l.text end
    txt = table.concat(txt, '\n')
    assert(txt:find('-one', 1, true) and txt:find('+two', 1, true) and txt:find('turn 2', 1, true), 'turn 2 diff: ' .. txt)

    -- Restore to turn 1, asked first
    F.click_rect(hit(function(i) return i.label == 'Restore' and i.turn == 1 end, 'Restore turn 1'))
    assert(tv.confirm and tv.confirm.text:find('to turn 1', 1, true), 'Restore asks first')
    assert(F.read(t.cwd .. '/t.txt') == 'three\n', 'nothing restored before Yes')
    assert(not posted('/revert'), 'no revert sent before Yes')
    F.click_rect(hit(function(i) return i.label == 'Yes' end, 'Yes'))
    F.await(function() return posted('/revert') end, 'Yes sends the revert')
    F.await(function() return F.read(t.cwd .. '/t.txt') == 'one\n' end, 'worktree restored', 60)
    -- the worktree equals checkpoint 1
    local ref = 'refs/boggart/' .. t.id .. '/turn-1'
    F.await(function() local x = F.thread(t.id); return not x.op or x.op == json.null end, 'revert op finished', 60)
    assert(F.git(t.cwd, 'show ' .. ref .. ':t.txt') == 'one', 'checkpoint 1 holds one')
    -- every file of checkpoint 1 is in the worktree with its content, and
    -- the worktree has no file the checkpoint lacks
    local want = {}
    for path in (F.git(t.cwd, 'ls-tree -r --name-only ' .. ref) .. '\n'):gmatch('(.-)\n') do
      if path ~= '' then
        want[path] = true
        assert(F.read(t.cwd .. '/' .. path) == F.sh('git -C ' .. F.q(t.cwd) .. ' cat-file -p ' .. ref .. ':' .. path),
          'worktree ' .. path .. ' equals checkpoint 1')
      end
    end
    for path in (F.git(t.cwd, 'ls-files -co --exclude-standard') .. '\n'):gmatch('(.-)\n') do
      assert(path == '' or want[path], 'worktree file ' .. path .. ' is in checkpoint 1')
    end
    -- the transcript ends at turn 1
    local h = F.ok('GET', '/threads/' .. t.id .. '/history?limit=200')
    local users = {}
    for _, it in ipairs(h.items or {}) do if it.kind == 'user' then users[#users + 1] = it.text end end
    assert(users[#users] == 'turn one' and not table.concat(users, '|'):find('turn two', 1, true),
      'the transcript ends at turn 1: ' .. table.concat(users, '|'))
    F.await(function() local e = tv:timeline(t.id); return #e == 1 end, 'the timeline now has one entry')
    print('studio_timeline: 3 turns -> 3 entries, turn diff, restore to turn 1 (worktree and transcript)')
  end)
end)
