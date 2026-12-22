-- bmux_workspace_view: the workspace sidebar's one view model (BMUX-43,
-- lua/bmux/workspaceview.lua). From a layout snapshot and what is known of
-- each terminal: the focused pane speaks for its workspace (cwd, branch,
-- dirty, ahead/behind, diff size), ports are the union of every terminal's,
-- a workspace with no terminal has none of these. The vertical sidebar and
-- the horizontal tabs fit every width from 0 to 80 (the tracker_view rule:
-- no line wider than asked), keep the end of a long path, and map a line
-- back to its workspace for a click.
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

local none = View.lines(View.model(nil), 30)
eq(#none, 1, "no snapshot: one hint line")
io.write(string.format("bmux_workspace_view: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
