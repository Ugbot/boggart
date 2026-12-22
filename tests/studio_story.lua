-- studio_story: the Story tab (story model M6, BSTORY-7). Opened from the
-- Project menu's command, it draws the same views /story prints -- the bible,
-- a character as of a story time, the timeline, scenes and beats, findings and
-- proposals -- for a real book. A name in the bible is a click that opens the
-- character, and the time control replays the world as of that story time.
local ok, err = xpcall(function()
  local core = require 'core'
  local command = require 'core.command'
  local registry = require 'shell.registry'
  local SV = require 'core.storyview'
  local sc = require 'story.core'

  local base = os.getenv('HOME') .. '/studio-story-' .. tostring(os.time())
  local B, i = base, 0
  while sys.stat(B) do i = i + 1; B = base .. '-' .. i end
  sys.mkdir_p(B .. '/.boggart')
  local f = assert(io.open(B .. '/.boggart/story.json', 'w')); f:write('{"title":"Studio Story"}'); f:close()
  local function A(a) a.book = B; a._author = true; return sc.call(a) end
  A{ noun = 'entity', action = 'add', kind = 'character', name = 'Vera Lind', aliases = 'Vera' }
  A{ noun = 'entity', action = 'add', kind = 'character', name = 'Moth' }
  A{ noun = 'entity', action = 'add', kind = 'item', name = 'Brass Key' }
  A{ noun = 'event', action = 'add', t = 1, summary = 'Vera pockets the key', deltas = 'vera-lind acquires brass-key' }
  A{ noun = 'event', action = 'add', t = 3, summary = 'Moth snatches it', deltas = 'moth acquires brass-key' }
  A{ noun = 'scene', action = 'add', chapter = 1, title = 'The Red Door', pov = 'vera', t = 4 }
  A{ noun = 'beat', action = 'add', scene = 'S1', text = 'Vera finds the door.' }

  -- reachable from a menu
  local found = false
  for _, rows in pairs(registry.tree) do
    if type(rows) == 'table' then
      for _, r in ipairs(rows) do if type(r) == 'table' and r[2] == 'story:open' then found = true end end
    end
  end
  assert(found, 'the Story tab is in a menu')
  assert(command.map['story:open'], 'story:open is a command')

  local function frame() core.redraw = true; core.frame_start = system.get_time(); core.step() end
  local function text(v) return table.concat(v.lines, '\n') end
  local v = SV.open(B, 'bible')
  frame()
  assert(core.active_view == v, 'the tab is active')
  assert(v:get_name() == 'Story · Studio Story', 'named for the book: ' .. v:get_name())
  assert(text(v):find('Characters  2', 1, true), 'the bible: ' .. text(v))
  assert(text(v):find('held by moth', 1, true), 'state now')

  -- a name is a click that opens the character
  local row
  for _, h in ipairs(v.hits) do if h.entity == 'vera-lind' then row = h end end
  assert(row, 'Vera\'s row is drawn as a click target')
  v:on_mouse_pressed('left', math.floor(row.x + row.w / 2), math.floor(row.y + row.h / 2), 1); frame()
  assert(v.view_name == 'char' and v.char == 'vera-lind', 'the click opens the character')
  assert(text(v):find('holds brass-key', 1, true), 'she took the key at t=1: ' .. text(v))
  v:set_time(0.5); frame()
  assert(text(v):find('as of t=0.5', 1, true) and not text(v):find('holds brass-key', 1, true),
    'before t=1 she holds nothing: ' .. text(v))
  assert(not text(v):find('E1', 1, true), 'and her history stops at t=0.5')

  -- every tab draws its view
  -- (books lists the projects' books: this scratch book belongs to none)
  local want = { books = 'No books yet', chapters = '0 chapters', timeline = 't=1', scenes = 'B1 [beat] Vera finds the door.',
                 findings = 'two-holders:E2', proposals = '0 pending' }
  for _, t in ipairs(SV.TABS) do
    v:set_view(t[1]); frame()
    if want[t[1]] then assert(text(v):find(want[t[1]], 1, true), t[1] .. ': ' .. text(v)) end
  end
  v:cycle(1); frame()
  assert(v.view_name == 'books', 'the tabs wrap around')

  -- opening again reuses the tab
  assert(SV.open() == v, 'one Story tab')
  print('Studio story: bible, character as of t, timeline, scenes, findings and proposals pass')
end, debug.traceback)
if not ok then io.stderr:write(tostring(err), '\n'); rawset(_G, 'STUDIO_BOOT_FAILED', true) end
require('core').quit(true)
