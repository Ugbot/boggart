-- bmux_workspace_view: the workspace sidebar's one view model (BMUX-43,
-- lua/bmux/workspaceview.lua). From a layout snapshot and what is known of
-- each terminal: the focused pane speaks for its workspace (cwd, branch,
-- dirty, ahead/behind, diff size), ports are the union of every terminal's,
-- a workspace with no terminal has none of these. The vertical sidebar and
-- the horizontal tabs fit every width from 0 to 80 (the tracker_view rule:
-- no line wider than asked), keep the end of a long path, and map a line
-- back to its workspace for a click. A row's pull request is the one of the
-- thread whose worktree holds its focused pane's cwd (GET /threads).
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
local View = require('bmux.workspaceview')

local function leaf(id, views, active) return { id = id, type = 'leaf', views = views, active_view_id = active } end
local function term(id, t) return { id = id, kind = 'terminal', terminal_id = t, generation = 1 } end
local snapshot = {
  v = 1, host_id = 'h', revision = 3, selected_workspace_id = 'workspace-2',
  workspaces = {
    { id = 'workspace-1', title = 'Build 🦊', selected_surface_id = 'surface-1', surfaces = {
      { id = 'surface-1', title = 'Main', focused_pane_id = 'pane-2', tree = {
        id = 'split-1', type = 'hsplit', divider = 0.5,
        a = leaf('pane-1', { term('v1', 'term-a') }, 'v1'),
        b = leaf('pane-2', { term('v2', 'term-b'), term('v3', 'term-c') }, 'v2') } } } },
    { id = 'workspace-2', title = 'Docs\27[31m', selected_surface_id = 'surface-2', surfaces = {
      { id = 'surface-2', title = 'Main', focused_pane_id = 'pane-3', tree = leaf('pane-3', { term('v4', 'term-d') }, 'v4') } } },
    { id = 'workspace-3', title = 'Empty', selected_surface_id = 'surface-3', surfaces = {
      { id = 'surface-3', title = 'Main', focused_pane_id = 'pane-4', tree = leaf('pane-4', {}, nil) } } },
  } }
local HOME = '/home/u'
local meta = {
  ['term-a'] = { cwd = '/home/u/src/app', ports = { 5173, 3000 }, git = { branch = 'main', dirty = false, files = 0 } },
  ['term-b'] = { cwd = '/home/u/src/app/web', ports = { 3000 },
                 git = { branch = 't/x', dirty = true, files = 2, ahead = 1, behind = 0, added = 12, removed = 3 } },
  ['term-c'] = { cwd = '/tmp', ports = { 8080 } },
  ['term-d'] = { cwd = '/home/u/a/very/long/path/to/the/docs-checkout', ports = {},
                 git = { detached = true, head = '0123456789abcdef', dirty = false, files = 0 } },
}
local model = View.model(snapshot, function(id) return meta[id] end)
eq(#model.rows, 3, "a row per workspace")
eq(model.selected, 2, "the selected workspace")
local a, b, c = model.rows[1], model.rows[2], model.rows[3]
eq(a.cwd, '/home/u/src/app/web', "the focused pane speaks for the workspace")
eq(a.branch, 't/x', "its branch"); ok(a.dirty, "dirty"); eq(a.files, 2, "files")
eq(a.ahead, 1, "ahead"); eq(a.added, 12, "added"); eq(a.removed, 3, "removed")
eq(table.concat(a.ports, ','), '3000,5173,8080', "ports: every terminal's, once each, sorted")
eq(a.panes, 2, "panes"); eq(a.terminals, 3, "terminals")
eq(b.branch, '01234567', "a detached head shows its short sha"); ok(b.detached, "detached")
ok(not b.title:find('\27', 1, true), "control bytes never reach the sidebar")
ok(c.cwd == nil and c.branch == nil and #c.ports == 0, "a workspace without terminals has no metadata")

local lines = View.lines(model, 40, { home = HOME })
local text = {}
for _, l in ipairs(lines) do text[#text + 1] = l.text end
local all = table.concat(text, '\n')
ok(all:find('  1 Build 🦊', 1, true), "the title line")
ok(all:find('▸ 2 Docs', 1, true), "the selected workspace is marked by a glyph")
ok(all:find('⎇ t/x ● 2 ↑1 +12 -3', 1, true), "branch, dirty count, ahead and diff size, as words and glyphs")
ok(all:find('~/src/app/web', 1, true), "home is shown as ~")
ok(all:find('⇄ :3000 :5173 :8080', 1, true), "ports")
ok(all:find('(detached)', 1, true), "detached is said, not coloured")
eq(View.row_at(lines, 1), 1, "line 1 belongs to workspace 1")
local docs_line
for i, l in ipairs(lines) do if l.kind == 'title' and l.row == 2 then docs_line = i end end
eq(View.row_at(lines, docs_line), 2, "a title line maps back to its workspace")

-- the end of a long path survives a narrow sidebar
local narrow = View.lines(model, 20, { home = HOME })
local tail
for _, l in ipairs(narrow) do if l.kind == 'cwd' and l.row == 2 then tail = l.text end end
ok(tail and tail:find('checkout', 1, true) and tail:find('…', 1, true), "a long path keeps its end: " .. tostring(tail))

-- width invariance: nothing wider than asked, at any width
local worst = 0
for w = 0, 80 do
  for _, l in ipairs(View.lines(model, w, { home = HOME })) do
    local lw = View.display_width(l.text)
    if lw > w then worst = math.max(worst, lw - w); io.write("  too wide at ", w, ": ", l.text, "\n") end
  end
  local t = View.tabs(model, w)
  if View.display_width(t) > w then worst = math.max(worst, View.display_width(t) - w); io.write("  tabs too wide at ", w, "\n") end
end
eq(worst, 0, "every line fits every width 0..80")

local tabs = View.tabs(model, 200)
ok(tabs:find('▸2 Docs', 1, true) and tabs:find(' 1 Build 🦊 ⎇t/x●', 1, true), "tabs: number, title, branch, dirty: " .. tabs)
ok(View.tabs(model, 12):find('▸2', 1, true), "a narrow tab bar keeps the selected tab")

-- agents (Fleet records): an agent view counts as the terminal it runs in,
-- the workspace says how many agents need you and the last notification
-- (one that needs you wins over one already seen), the tabs say it too, and
-- a tab maps back to its workspace for a click
local agents = {
  ['agent-1'] = { id = 'agent-1', terminal_id = 'term-e', attention = false,
                  notification = { title = 'Lint', body = 'clean' } },
  ['agent-2'] = { id = 'agent-2', terminal_id = 'term-f', attention = true,
                  notification = { title = 'Build done\27[2J', body = '' } },
}
meta['term-e'] = { cwd = '/home/u/agents/one', ports = { 9000 }, git = { branch = 'agent/one', dirty = false, files = 0 } }
local with_agents = {
  v = 1, host_id = 'h', revision = 4, selected_workspace_id = 'workspace-4',
  workspaces = {
    snapshot.workspaces[2],
    { id = 'workspace-4', title = 'Agents', selected_surface_id = 'surface-4', surfaces = {
      { id = 'surface-4', title = 'Main', focused_pane_id = 'pane-5', tree = {
        id = 'split-2', type = 'vsplit', divider = 0.5,
        a = leaf('pane-5', { { id = 'v5', kind = 'agent', agent_id = 'agent-1' } }, 'v5'),
        b = leaf('pane-6', { { id = 'v6', kind = 'agent', agent_id = 'agent-2' },
                             { id = 'v7', kind = 'agent', agent_id = 'gone' } }, 'v6') } } } },
  } }
local am = View.model(with_agents, function(id) return meta[id] end, function(id) return agents[id] end)
local ar = am.rows[2]
eq(ar.cwd, '/home/u/agents/one', "the focused agent pane speaks for the workspace through its terminal")
eq(ar.branch, 'agent/one', "and its branch")
eq(table.concat(ar.ports, ','), '9000', "an agent terminal's ports count")
eq(ar.terminals, 2, "two agents with terminals, the unknown one has none")
eq(ar.attention, 1, "one agent needs you")
eq(ar.note, 'Build done?[2J', "the note of the agent that needs you wins, control bytes cleaned")
eq(am.rows[1].attention, 0, "no agents, no attention")
ok(am.rows[1].note == nil, "no agents, no note")
local al = View.lines(am, 60, { home = HOME })
local seen_note
for _, l in ipairs(al) do if l.kind == 'note' then seen_note = l end end
ok(seen_note and seen_note.text == '   ! 1 needs you: Build done?[2J' and seen_note.row == 2,
  "the attention line, glyph and number: " .. tostring(seen_note and seen_note.text))
agents['agent-2'].attention = false
local quiet = View.model(with_agents, function(id) return meta[id] end, function(id) return agents[id] end).rows[2]
eq(quiet.attention, 0, "seen: nobody needs you")
eq(View.note_text(quiet), '✉ Lint: clean', "the last notification is still shown, as a note")
agents['agent-2'].attention = true
local tline, spans = View.tabs(am, 200)
ok(tline:find('▸2 Agents ⎇agent/one !1', 1, true), "the tab says how many need you: " .. tline)
eq(#spans, 2, "a span per tab")
eq(View.tab_at(spans, 0), 1, "the first cell is the first tab")
eq(View.tab_at(spans, spans[2].from + 1), 2, "a cell inside the second tab")
eq(View.tab_at(spans, spans[1].to), nil, "the gap between tabs belongs to none")
for w = 0, 40 do
  local t, sp = View.tabs(am, w)
  for _, s in ipairs(sp) do ok(s.to <= View.display_width(t), "spans stay inside the line at width " .. w) end
  for _, l in ipairs(View.lines(am, w, { home = HOME })) do
    ok(View.display_width(l.text) <= w, "agent lines fit width " .. w)
  end
end

-- the pull request (BMUX-43): a pane's PR is that of the thread whose
-- worktree holds its cwd, the deepest when worktrees nest, and only while
-- the checkout is still on the thread's branch
local TV = require('bmux.threadview')
local threads = TV.rows({
  { id = 't_aaaa', title = 'App', cwd = '/home/u/src/app', branch = 't/x',
    pr = { number = 7, state = 'open', checks = { state = 'failure', failed = 2 } } },
  { id = 't_bbbb', title = 'Nested', cwd = '/home/u/src/app/web/', branch = 't/x',
    pr = { number = 9, state = 'open', checks = { state = 'success', passed = 3 } } },
  { id = 't_cccc', title = 'No PR', cwd = '/home/u/src/other', branch = 'main' },
  { id = 't_dddd', title = 'Merged', cwd = '/home/u/src/done', branch = 'd',
    prs = { { number = 4, url = 'https://example.invalid/pr/4', state = 'merged' } } },
})
eq((View.thread_pr(threads, '/home/u/src/app/web/x', 't/x') or {}).number, 9, "the deepest worktree holding the cwd")
eq((View.thread_pr(threads, '/home/u/src/app', 't/x') or {}).number, 7, "the worktree itself")
eq(View.thread_pr(threads, '/home/u/src/app', 'main'), nil, "a checkout switched off the thread's branch is not its PR")
eq((View.thread_pr(threads, '/home/u/src/app', nil) or {}).number, 7, "branch not read yet: the worktree decides")
eq(View.thread_pr(threads, '/home/u/src/application', 't/x'), nil, "a sibling directory with a shared prefix is not inside")
eq(View.thread_pr(threads, '/home/u/src/other', 'main'), nil, "a thread without a PR gives none")
eq((View.thread_pr(threads, '/home/u/src/done', 'd') or {}).number, 4, "the PR link the thread keeps")
eq(View.thread_pr(nil, '/home/u/src/app', 't/x'), nil, "no threads, no PR")
meta['term-b'].pr = View.thread_pr(threads, meta['term-b'].cwd, meta['term-b'].git.branch)
meta['term-d'].pr = View.thread_pr(threads, '/home/u/src/done', 'd')
local pm = View.model(snapshot, function(id) return meta[id] end)
eq(pm.rows[1].pr.number, 9, "the row carries its focused pane's PR")
eq(View.pr_text(pm.rows[1]), 'PR #9 ok', "checks passing, said in words")
eq(View.pr_text(pm.rows[2]), 'PR #4 merged', "a merged PR says so")
eq(View.pr_text(pm.rows[3]), nil, "no PR, no line")
local prl
for _, l in ipairs(View.lines(pm, 40, { home = HOME })) do if l.kind == 'pr' and l.row == 1 then prl = l.text end end
eq(prl, '   PR #9 ok', "the PR line sits under the branch")
for w = 0, 40 do
  for _, l in ipairs(View.lines(pm, w, { home = HOME })) do ok(View.display_width(l.text) <= w, "PR lines fit width " .. w) end
end
meta['term-b'].pr = { number = 7, state = 'open', checks = { state = 'failure', failed = 2 } }
eq(View.pr_text(View.model(snapshot, function(id) return meta[id] end).rows[1]), 'PR #7 x2', "failing checks: x and how many")

-- the metadata source (bmux.tuiworkspaces) reads GET /threads in the same
-- look as the terminal list and gives each terminal its thread's PR
do
  local Meta = require('bmux.tuiworkspaces')
  local asked = {}
  local transport = { request = function(_, method, path, _, cb)
    asked[#asked + 1] = method .. ' ' .. path
    if path:find('^/terminals') then
      cb(nil, { terminals = { { id = 'term-x', state = 'exited', cwd = '/nonexistent/wt/sub' } } })
    elseif path:find('^/threads') then
      cb(nil, { threads = { { id = 't_eeee', title = 'W', cwd = '/nonexistent/wt', branch = 'w',
        pr = { number = 12, state = 'open', checks = { state = 'pending', pending = 1 } } } } })
    end
  end }
  local app = { client = { transport = transport, status = 'live', revision = 1, view = function()
    return { selected_workspace_id = 'w1', workspaces = { { id = 'w1', title = 'W', selected_surface_id = 's1', surfaces = {
      { id = 's1', focused_pane_id = 'p1', tree = leaf('p1', { term('v1', 'term-x') }, 'v1') } } } } }
  end } }
  local src = Meta.new(app, { poll_ms = 0 })
  src:tick()
  ok(asked[2] == 'GET /threads?view=active', "the threads are read with the terminals: " .. table.concat(asked, ', '))
  local row = src:model().rows[1]
  eq(row.pr and row.pr.number, 12, "the terminal's thread PR reaches the row")
  eq(View.pr_text(row), 'PR #12 ..', "pending checks")
  src:suspend()
  eq(src.threads, nil, "suspended, the threads are dropped with the rest")
  -- closed between a look's end and the draw it asked for, then opened again:
  -- the first draw looks at once, for nothing else may ever draw
  local before = #asked
  src:tick()
  eq(#asked, before + 2, "reopened, the sidebar looks at its first draw")
  eq(src:model().rows[1].pr and src:model().rows[1].pr.number, 12, "...and has its rows back")
  src:tick()
  eq(#asked, before + 2, "the draw a look asked for does not look again")
  src:close()
  -- a look that fails is tried again, though nothing draws in between
  local fails, tries = 1, 0
  local flaky = { client = { status = 'live', revision = 1, view = app.client.view, transport = {
    request = function(self, method, path, body, cb)
      if path:find('^/terminals') then
        tries = tries + 1
        if fails > 0 then fails = fails - 1; cb({ message = 'deadline' }); return end
      end
      transport.request(self, method, path, body, cb)
    end } } }
  local uv = require('uv')
  local retry = Meta.new(flaky, { poll_ms = 0, retry_ms = 5 })
  retry:tick()
  eq(tries, 1, "the first look fails")
  flaky.dirty = false
  local deadline = uv.hrtime() + 30e9
  repeat uv.run('nowait'); if flaky.dirty then flaky.dirty = false; retry:tick() end; uv.sleep(1)
  until tries > 1 or uv.hrtime() > deadline
  eq(tries, 2, "a failed look is tried again")
  eq(retry:model().rows[1].pr and retry:model().rows[1].pr.number, 12, "the retry fills the row")
  retry:close()
end

local none = View.lines(View.model(nil), 30)
eq(#none, 1, "no snapshot: one hint line")
io.write(string.format("bmux_workspace_view: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
