-- studio_tracker_mcp.lua -- the studio's Tracker tab under the `mcp` backend
-- (BPROJ-17): with tests/mock_tracker_mcp.py as the tracker server, the tab
-- draws the server's tickets (what's next, the board, the selected card), says
-- whose they are and that the view only reads, and its Refresh button re-reads
-- the server. Before the row source the tab drew the native store under a
-- "this view shows the native store" warning, whatever the backend.
local ok, err = xpcall(function()
  local core = require 'core'
  local TV = require 'core.trackerview'
  local tc = require 'tracker_core'
  local json = require 'json'
  local H = assert(bog and bog.mcphost, 'the MCP host is loaded in Studio')
  if not bog.repo then bog.store.open() end
  tc.ensure_schema()
  -- a native ticket, so "not the native store" means something
  tc.native{ noun = 'project', action = 'create', key = 'NAT', name = 'Native' }
  tc.native{ noun = 'task', action = 'create', project = 'NAT', title = 'native ticket' }

  local trace = os.tmpname() .. '_studio_trk.jsonl'
  local names, why = H.add{ name = 'trk', command = 'python3', args = { 'tests/mock_tracker_mcp.py', '--trace', trace } }
  assert(names and #names == 9, 'the mock tracker connects: ' .. tostring(why))
  assert(tc.set_backend('mcp', 'trk') == 'mcp', 'backend mcp trk')
  require('tracker_source').refresh()
  local function calls()
    local n, f = 0, io.open(trace, 'r')
    if f then for _ in f:lines() do n = n + 1 end; f:close() end
    return n
  end

  local view = TV.open('MOCK')
  local function frame() core.redraw = true; core.frame_start = system.get_time(); core.step() end
  frame()
  assert(view.remote == true, 'the tab knows the tracker is remote')
  assert(view.error == nil, 'no error: ' .. tostring(view.error))
  local keys = {}
  for _, p in ipairs(view.projects or {}) do keys[#keys + 1] = p.key end
  assert(table.concat(keys, ' ') == 'MOCK SIDE', 'the server\'s projects, not the native store\'s: ' .. table.concat(keys, ' '))
  local seen = {}
  for _, s in ipairs(view.model and view.model.sections or {}) do
    for _, r in ipairs(s.rows) do seen[r.key] = s.title end
  end
  assert(seen['MOCK-2'] == 'In progress' and seen['MOCK-3'] == 'Blocked' and seen['MOCK-5'] == 'Ready',
    'what\'s next groups the server\'s rows: ' .. json.encode(seen))
  assert(view.model.next == 'MOCK-6', 'the next key from the server')

  view:select('MOCK-2'); frame()
  assert(view.card and view.card.key == 'MOCK-2' and #view.card.criteria == 2 and view.card.criteria_pass == 1,
    'the card carries the server\'s criteria')
  assert(view.card.children[1] and view.card.children[1].key == 'MOCK-4', 'and its children')

  view:toggle_board(); frame()
  local col = {}
  for _, c in ipairs(view.board and view.board.columns or {}) do for _, r in ipairs(c.rows) do col[r.key] = c.status end end
  assert(col['MOCK-4'] == 'done' and col['MOCK-2'] == 'in_progress', 'the board puts the server\'s tickets in columns')

  -- the toolbar names the server, says the view only reads, and offers
  -- Refresh; clicking it re-reads the server at once
  local common = require 'core.common'
  local drawn, real = {}, common.draw_text
  common.draw_text = function(font, color, text, align, x, y, w, h)
    drawn[#drawn + 1] = { text = tostring(text), x = x, y = y }
    return real(font, color, text, align, x, y, w, h)
  end
  frame()
  common.draw_text = real
  local label, button
  for _, d in ipairs(drawn) do
    if d.text == 'mcp trk (read-only view)' then label = d end
    if d.text == 'Refresh' then button = d end
  end
  assert(label, 'the toolbar says whose tickets these are and that the view only reads')
  assert(button, 'the toolbar offers Refresh')
  local before = calls()
  frame()
  assert(calls() == before, 'a repaint inside the TTL does not go back to the server')
  assert(view:on_mouse_pressed('left', button.x + 1, button.y + 1, 1), 'the Refresh button takes the click')
  frame()
  assert(calls() > before, 'Refresh reads the server again')

  -- back on native, the tab draws the native store
  tc.set_backend('native')
  view:refresh(true); frame()
  assert(view.remote == false, 'native again')
  keys = {}
  for _, p in ipairs(view.projects or {}) do keys[#keys + 1] = p.key end
  assert(table.concat(keys, ' ') == 'NAT', 'the native projects: ' .. table.concat(keys, ' '))
  H.drop('trk')
  os.remove(trace)
  print('Studio tracker tab: the mcp server\'s tickets, read-only, refreshed on demand')
end, debug.traceback)
if not ok then io.stderr:write(tostring(err), '\n'); rawset(_G, 'STUDIO_BOOT_FAILED', true) end
require('core').quit(true)
