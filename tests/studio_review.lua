-- studio_review (BSTUD-82, the Studio halves of BMUX-160 and BMUX-211):
-- Studio reviews a thread's git diff, read on the server for any agent in
-- the thread's own worktree.
--   #5752 an untracked file an agent left shows as A
--   #5754 a new Threads view shows the same diff (nothing lives in Studio)
--   BMUX-211 #6246 a comment on the clicked diff line reaches the agent
--   BMUX-160 Discard on a hunk keeps the other hunk; Discard on a file drops it
--   #5753 Commit 'feat: x' shows the plan first; Yes commits with the
--         thread's trailer; Push and Open PR go through the serve
--   BSTUD-86 no POST reaches the serve before Yes (recorded, not inferred
--         from git); the plan names only what is uncommitted, not files an
--         earlier commit took; the cursor does not survive onto another hunk
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_review')
  F.run(function()
    local core = require 'core'
    local store = require 'core.threadstore'
    local TVmod = require 'core.threadsview'

    -- a 20-line file on main, so two far-apart edits make two hunks
    local big, big1 = {}, {}
    for i = 1, 20 do big[i] = 'line ' .. i; big1[i] = big[i] end
    big1[2], big1[19] = 'X2', 'X19'
    F.write(F.repo .. '/big.txt', table.concat(big, '\n') .. '\n')
    F.sh(F.G .. 'add -A'); F.sh(F.G .. 'commit -q -m big'); F.sh(F.G .. 'push -q origin main')

    local t = F.ok('POST', '/threads', { title = 'rev', repo = F.repo }).thread
    -- what some agent did in the thread's worktree: nothing staged, one new file
    F.write(t.cwd .. '/new.txt', 'brand new\n')
    F.write(t.cwd .. '/big.txt', table.concat(big1, '\n') .. '\n')

    local tv = TVmod.open(t.id)
    -- every request the view sends, so "nothing before Yes" is checked on the
    -- wire: the commit and discard ops are async 202s, and git alone cannot
    -- show a request that was sent but has not run yet
    local sent = {}
    local client = assert(store.client(), 'joined')
    local request = client.request
    client.request = function(self, method, path, ...)
      sent[#sent + 1] = method .. ' ' .. tostring(path):gsub('%?.*', '')
      return request(self, method, path, ...)
    end
    local function posted(what)
      for _, r in ipairs(sent) do if r:find('^POST ') and r:find(what, 1, true) then return r end end
    end
    local function loaded(view)
      return F.await(function()
        local d = view.diffs[t.id]
        return d and d.lines and not d.loading and d.data and d
      end, 'diff loaded')
    end
    local d = loaded(tv)
    local status = {}
    for _, f in ipairs(d.data.files) do status[f.path] = f.status end
    assert(status['new.txt'] == 'A', '#5752: the untracked file is A')
    assert(status['big.txt'] == 'M', 'big.txt is M')
    local function text(lines) local o = {}; for _, l in ipairs(lines) do o[#o + 1] = l.text end; return table.concat(o, '\n') end
    local before = text(d.lines)
    assert(before:find('A new.txt', 1, true), 'the file list shows A new.txt')

    -- #5754: a new view (Studio keeps nothing) shows the same diff
    local fresh = TVmod()
    fresh:select(t.id)
    assert(text(loaded(fresh).lines) == before, '#5754: a recreated view shows the same diff')

    local function hit(pred, label)
      return F.await(function() for _, h in ipairs(tv.hits) do if pred(h.item) then return h end end end, label)
    end
    local function button(label) F.click_rect(hit(function(i) return i.label == label end, label)) end
    local function ops_idle(label)
      F.await(function()
        for _, r in pairs(tv.ops) do if r.state == 'running' then return false end end
        return true
      end, label)
    end
    local function line_index(pat, nth)
      local n = 0
      for i, l in ipairs(tv.diffs[t.id].lines) do
        if l.text:find(pat) then n = n + 1; if n == (nth or 1) then return i end end
      end
      error('no diff line ' .. pat)
    end
    local function click_line(i)
      local h = hit(function(it) return it.line == i end, 'diff line ' .. i)
      -- scroll the line into view the way the wheel would, then click it
      local bottom = tv.position.y + tv.size.y
      if h.y + h.h > bottom or h.y < tv.position.y then
        local dy = h.y - (tv.position.y + tv.size.y / 2)
        tv.scroll.to.y = math.max(0, tv.scroll.y + dy); tv.scroll.y = tv.scroll.to.y
        for _ = 1, 3 do F.tick() end
        h = hit(function(it) return it.line == i end, 'diff line ' .. i)
      end
      F.click_rect(h)
      assert(tv.diff_at[t.id] == i, 'the click put the cursor on line ' .. i .. string.format(' hit %.0f,%.0f %.0fx%.0f view %.0f,%.0f %.0fx%.0f active %s',
        h.x, h.y, h.w, h.h, tv.position.x, tv.position.y, tv.size.x, tv.size.y, tostring(core.active_view and core.active_view:get_name())))
    end

    -- BMUX-211: comment on the clicked line, then send it to the agent
    click_line(line_index('^%+X2$'))
    button('Comment')
    F.enter('rename this', 'Comment on big.txt:2')
    F.await(function() return tv.pending_comments == 1 end, 'comment stored')
    local cs = F.ok('GET', '/threads/' .. t.id .. '/comments').comments
    assert(cs[1] and cs[1].path == 'big.txt' and cs[1].line == 2 and cs[1].side == 'new' and cs[1].text == 'rename this',
      '#6246: the comment anchors to big.txt:2 (new side)')
    button('Send comments')
    F.await(function() return (F.read(F.reqlog) or ''):find('big.txt:2', 1, true) end, 'the agent got the anchored comment')
    F.await(function() local x = F.thread(t.id); return x.active_turn == nil or x.active_turn == require('json').null end, 'turn idle', 60)

    -- BMUX-160: the second hunk of big.txt back to the base; the first stays
    F.await(function() local dd = tv.diffs[t.id]; return dd and not dd.loading and dd.lines end, 'diff')
    tv:load_diff(t.id); loaded(tv)
    click_line(line_index('^@@ ', 2))
    button('Discard')
    assert(tv.confirm and tv.confirm.text:find('hunk 2 of big.txt', 1, true), 'Discard asks first')
    assert(not posted('/reject'), 'no discard sent before Yes')
    button('Yes')
    F.await(function() return (F.read(t.cwd .. '/big.txt') or ''):find('line 19\n', 1, true) end, 'hunk 2 discarded')
    assert((F.read(t.cwd .. '/big.txt') or ''):find('X2\n', 1, true), 'hunk 1 kept')
    -- the cursor sat on hunk 2, which is gone: it must not land on whatever
    -- line now has that index (a second Discard would act on it unasked)
    F.await(function() local dd = tv.diffs[t.id]; return dd and not dd.loading and not text(dd.lines):find('X19', 1, true) end, 'diff without hunk 2')
    assert(tv.diff_at[t.id] == nil, 'the discarded hunk\'s cursor is dropped, not moved to line '
      .. tostring(tv.diff_at[t.id]) .. ' (' .. tostring(tv.diff_at[t.id] and tv.diffs[t.id].lines[tv.diff_at[t.id]].text) .. ')')
    -- edited between Discard and Yes: the hunk that was shown is not there any
    -- more, so nothing is discarded (BMUX-298)
    local was = F.read(t.cwd .. '/big.txt')
    click_line(line_index('^@@ '))
    button('Discard')
    local edited = was:gsub('line 3\n', 'agent 3\n', 1)
    assert(edited ~= was)
    F.write(t.cwd .. '/big.txt', edited)
    button('Yes')
    F.await(function() return tv.message and tv.message.bad and tv.message.text:find('not the one that was shown', 1, true) end,
      'the discard is refused')
    assert(F.read(t.cwd .. '/big.txt') == edited, 'nothing was discarded')
    F.write(t.cwd .. '/big.txt', was)
    tv:load_diff(t.id); loaded(tv)

    -- the whole new file
    F.await(function() local dd = tv.diffs[t.id]; return dd and not dd.loading and text(dd.lines):find('== new.txt', 1, true) end, 'diff reloaded')
    click_line(line_index('^== new%.txt$'))
    button('Discard'); button('Yes')
    F.await(function() return F.read(t.cwd .. '/new.txt') == nil end, 'new.txt discarded')
    assert(F.git(t.cwd, 'rev-parse --verify -q refs/boggart/' .. t.id .. '/pre-reject-1') ~= '', 'a pre-reject ref keeps it')

    -- #5753: Commit shows the plan, Yes commits
    F.await(function() local dd = tv.diffs[t.id]; return dd and not dd.loading and not text(dd.lines):find('new.txt', 1, true) end, 'diff without new.txt')
    -- an earlier commit on the branch: the review (the branch diff) still
    -- lists its file, but a commit now would not take it
    F.write(t.cwd .. '/early.txt', 'committed already\n')
    F.git(t.cwd, 'add early.txt'); F.git(t.cwd, 'commit -q -m early')
    tv:load_diff(t.id)
    F.await(function() local dd = tv.diffs[t.id]; return dd and not dd.loading and text(dd.lines):find('early.txt', 1, true) end, 'the review lists early.txt')
    button('Commit')
    F.enter('feat: x', 'Commit message')
    F.await(function() return tv.confirm end, 'plan dialog')
    assert(tv.confirm.text:find('Commit "feat: x"', 1, true) and tv.confirm.text:find('M big.txt', 1, true),
      '#5753: the plan names the message and the files: ' .. tv.confirm.text)
    assert(not tv.confirm.text:find('early.txt', 1, true),
      'the plan names only uncommitted files, not one an earlier commit took: ' .. tv.confirm.text)
    assert(not posted('/commit'), 'no commit sent before Yes')
    assert(F.git(t.cwd, 'log -1 --format=%s') ~= 'feat: x', 'nothing committed before Yes')
    button('Yes')
    F.await(function() return F.git(t.cwd, 'log -1 --format=%s') == 'feat: x' end, 'committed')
    -- the commit lands in git before its op is marked done; the serve answers
    -- 409 busy to the next op on this thread until then
    ops_idle('commit op finished')
    assert(F.git(t.cwd, 'log -1 --format=%B'):find('Boggart-Thread: ' .. t.id, 1, true), 'the commit carries the thread trailer')

    button('Push'); button('Yes')
    F.await(function() return F.git(F.origin, 'rev-parse --verify -q refs/heads/' .. t.branch) ~= '' end, 'pushed')
    ops_idle('push op finished')
    button('Open PR')
    F.enter('Studio PR', 'Pull request title')
    button('Yes')
    F.await(function() return (F.read(F.D .. '/calls.log') or ''):find('pr create', 1, true) end, 'gh pr create ran')
    F.await(function() local r = store.find(t.id); return r and r.pr and r.pr.number end, 'the row knows its PR')
    if os.getenv('BMUX_RENDER_DIR') then
      tv.scroll.to.y, tv.scroll.y = 0, 0; tv:load_diff(t.id); loaded(tv); F.tick(); F.tick()
      assert(system.save_screenshot(os.getenv('BMUX_RENDER_DIR') .. '/studio-threads-review.bmp'))
    end
    print('studio_review: A for an untracked file, same diff on a new view, line comment sent, hunk/file discard, commit plan, push, PR')
  end)
end)
