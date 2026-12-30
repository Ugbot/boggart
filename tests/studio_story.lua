-- studio_story: the Story tab (story model M6, BSTORY-7). Opened from the
-- Project menu's command, it draws the same views /story prints -- the bible,
-- a character as of a story time, the timeline, scenes and beats, findings and
-- proposals -- for a real book. A name in the bible is a click that opens the
-- character, and the time control replays the world as of that story time (or
-- a scene, or the end of a chapter). A scene opens its context inspector, and
-- each pending proposal is accepted or rejected with a click.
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

  -- a scene is a click that opens its context: what the drafter would see
  v:set_view('scenes'); frame()
  local srow
  for _, h in ipairs(v.hits) do if h.scene == 'S1' then srow = h end end
  assert(srow, 'the scene row is drawn as a click target')
  v:on_mouse_pressed('left', math.floor(srow.x + 2), math.floor(srow.y + srow.h / 2), 1); frame()
  assert(v.view_name == 'context' and v.scene == 'S1', 'the click opens the scene context')
  assert(text(v):find('context for S1  The Red Door', 1, true), 'the context view: ' .. text(v))
  assert(text(v):find('Tier 1  always', 1, true), 'tier by tier')

  -- the time control takes a chapter or a scene
  v:set_view('bible'); v:set_time('ch1'); frame()
  assert(text(v):find('as of the end of chapter 1 (t=4)', 1, true), 'ch1 is the end of chapter 1: ' .. text(v))
  v:set_time('S1'); frame()
  assert(text(v):find('as of S1 (t=4)', 1, true), 'S1 is the scene time')
  v:set_time(nil); frame()

  -- proposals are decided inline: accept and reject on each row
  sc.tool.run{ book = B, noun = 'entity', action = 'add', kind = 'character', name = 'Irina' }
  sc.tool.run{ book = B, noun = 'entity', action = 'add', kind = 'character', name = 'Osk' }
  v:set_view('proposals'); frame()
  assert(text(v):find('2 pending', 1, true), 'two proposals: ' .. text(v))
  local function button(id, accept)
    for _, h in ipairs(v.hits) do if h.proposal == id and h.accept == accept then return h end end
  end
  local acc = button('Q1', true)
  assert(acc and button('Q1', false) and button('Q2', true), 'each pending row has accept and reject')
  v:on_mouse_pressed('left', math.floor(acc.x + acc.w / 2), math.floor(acc.y + acc.h / 2), 1); frame()
  assert(text(v):find('» Q1: accepted', 1, true), 'the click accepts it, and says so: ' .. text(v))
  assert(text(v):find('1 pending', 1, true), 'one left')
  local rej = button('Q2', false)
  v:on_mouse_pressed('left', math.floor(rej.x + rej.w / 2), math.floor(rej.y + rej.h / 2), 1); frame()
  assert(text(v):find('» Q2: rejected', 1, true), 'the other is rejected: ' .. text(v))
  local sm = require 'story.model'
  local st = sm.q("SELECT id, status FROM st_proposal WHERE book = ? ORDER BY id", { require('story.book').resolve(B).name })
  assert(st[1].status == 'accepted' and st[2].status == 'rejected', 'decided in the model')
  v:set_view('bible'); frame()
  assert(text(v):find('Irina', 1, true) and not text(v):find('Osk', 1, true), 'the accepted one is canon: ' .. text(v))

  -- span edits are reviewed in the Edits tab: a diff per edit, apply and discard on each pending one
  sys.mkdir_p(B .. '/chapters')
  local cf = assert(io.open(B .. '/chapters/01.md', 'w'))
  cf:write('# One\n\nThe corridor smelled of rust.\n\nNobody spoke.\n'); cf:close()
  sc.tool.run{ book = B, noun = 'draft', action = 'redo', path = 'chapters/01.md', span = 'A2', text = 'Nobody said a word.' }
  sc.tool.run{ book = B, noun = 'draft', action = 'redo', path = 'chapters/01.md', span = 'A1', text = 'It smelled of rain.' }
  v:set_view('edits'); frame()
  assert(text(v):find('2 pending', 1, true), 'two pending edits: ' .. text(v))
  assert(text(v):find('+ Nobody said a word.', 1, true), 'each with its diff')
  local function ebutton(id, apply)
    for _, h in ipairs(v.hits) do if h.edit == id and h.apply == apply then return h end end
  end
  local ap = ebutton('ED1', true)
  assert(ap and ebutton('ED1', false) and ebutton('ED2', true), 'each pending edit has apply and discard')
  v:on_mouse_pressed('left', math.floor(ap.x + ap.w / 2), math.floor(ap.y + ap.h / 2), 1); frame()
  assert(text(v):find('» ED1 (redo): applied to chapters/01.md', 1, true), 'the click applies it, and says so: ' .. text(v))
  local cr = assert(io.open(B .. '/chapters/01.md')); local body = cr:read('a'); cr:close()
  assert(body:find('Nobody said a word.', 1, true) and not body:find('Nobody spoke.', 1, true), 'the manuscript changed: ' .. body)
  local dc = ebutton('ED2', false)
  v:on_mouse_pressed('left', math.floor(dc.x + dc.w / 2), math.floor(dc.y + dc.h / 2), 1); frame()
  assert(text(v):find('» ED2: discarded', 1, true), 'the other is discarded: ' .. text(v))
  assert(text(v):find('0 pending', 1, true) and not ebutton('ED2', true), 'nothing left to decide')

  -- the Play view: a planned scene, a character, choices and an answer, through
  -- the story play actions; what changed is put forward, not written
  local sp = require 'story.play'
  local json = require 'json'
  local replies, packets = {}, {}
  sp.model_impl = function(_, user) packets[#packets + 1] = user; return table.remove(replies, 1) or '{}', 'end_turn' end
  -- a turn waits on a model, so the view runs it on a studio thread: here, when the test says
  local real_thread, thread = core.add_thread, nil
  core.add_thread = function(f, ...)
    if not debug.getinfo(f, 'S').source:find('storyplay', 1, true) then return real_thread(f, ...) end
    thread = f; return 1
  end
  local function act(id) for _, h in ipairs(v.hits) do if h.play == id then return h end end end
  local function press(id)
    local h = act(id); assert(h, 'a ' .. id .. ' row: ' .. text(v))
    v:on_mouse_pressed('left', math.floor(h.x + 4), math.floor(h.y + h.h / 2), 1)
  end
  A{ noun = 'scene', action = 'add', chapter = 1, title = 'The Stair', pov = 'vera', cast = 'moth', t = 5 }
  v:set_view('play'); frame()
  assert(text(v):find('Play a scene: you take one character', 1, true), text(v))
  press('start')
  assert(core.active_view == core.command_view, 'it asks which scene')
  core.command_view:set_text('S2'); core.command_view:submit()
  core.command_view:set_text('Vera Lind'); core.command_view:submit()
  frame()
  assert(text(v):find('The scene is opening', 1, true) and not act('start'), 'it says so while the model answers: ' .. text(v))
  replies[1] = json.encode{ narration = 'The stair creaks.\27[2J', lines = { { speaker = 'Moth', text = 'Give me a minute.' } },
    choices = { 'Wait for him', 'Take the key back' }, changes = {} }
  thread(); thread = nil; frame()
  assert(v.play == 'P1', 'the session is open: ' .. text(v))
  for _, w in ipairs{ 'P1 S2 The Stair, you are Vera Lind', 'The stair creaks.', 'Moth: "Give me a minute."', 'On stage',
      'Vera Lind (you)', 'Moth, holds Brass Key', 'What do you do?', '1. Wait for him', '2. Take the key back', 'Say or do something else' } do
    assert(text(v):find(w, 1, true), w .. ' in: ' .. text(v))
  end
  assert(not text(v):find('\27', 1, true) and not text(v):find('Choices:', 1, true), 'clean, and the menu once: ' .. text(v))
  press('choice 2'); frame()
  assert(thread and text(v):find('The others are answering', 1, true) and not act('choice 1'), 'one move at a time')
  replies[1] = json.encode{ narration = 'She has it.', choices = {}, changes = { 'moth loses brass-key', 'vera acquires brass-key' } }
  thread(); thread = nil; frame()
  assert(packets[2]:find('does: Take the key back', 1, true), 'the choice was played')
  assert(text(v):find('> Vera Lind: Take the key back', 1, true) and text(v):find('Vera Lind (you), holds Brass Key', 1, true),
    'the exchange and the stage follow: ' .. text(v))
  v:on_key_pressed('return'); assert(core.active_view == core.command_view, 'enter asks for words of one\'s own')
  core.command_view:set_text('I lock the door.'); core.command_view:submit()
  sp.model_impl = function() error('no route to the model') end
  thread(); thread = nil; frame()
  assert(text(v):find('! ', 1, true) and text(v):gsub('%s+', ' '):find('no route to the model', 1, true) and act('answer'), 'a failed turn says why, and can be tried again: ' .. text(v))
  press('answer'); assert(core.command_view:get_text() == 'I lock the door.', 'with the words still there: ' .. core.command_view:get_text())
  core.command_view:exit(false); frame()
  press('end'); thread(); thread = nil; frame()
  assert(text(v):find('The scene has ended.', 1, true) and not act('answer'), text(v))
  local function canon() return #sm.q("SELECT id FROM st_event WHERE book = ?", { require('story.book').resolve(B).name }) end
  local events = canon()
  press('propose'); thread(); thread = nil; frame()
  assert(text(v):find('was put forward as Q', 1, true) and not act('propose'), 'once: ' .. text(v))
  assert(canon() == events, 'and nothing is written into the book')
  v:on_key_pressed('escape'); frame()
  assert(not v.play and act('open P1') and text(v):find('put forward', 1, true), 'back to the sessions: ' .. text(v))
  -- a scene that opens after the person has gone elsewhere does not pull them back
  sp.model_impl = function() return '{"narration":"Rain."}', 'end_turn' end
  press('start'); core.command_view:set_text('S2'); core.command_view:submit()
  core.command_view:set_text('Moth'); core.command_view:submit(); frame()
  press('open P1'); frame(); assert(v.play == 'P1', 'one opens again')
  thread(); thread = nil; frame()
  assert(v.play == 'P1', 'and stays open')
  v:on_key_pressed('escape'); frame()
  assert(act('open P2') and text(v):find('as Moth, 1 turn, open', 1, true), 'the other is in the list: ' .. text(v))
  -- every tab is on screen in a narrow window, none under another
  local size = { x = v.size.x, y = v.size.y }
  v.size.x = 600; v:draw()
  local seen = {}
  for _, h in ipairs(v.hits) do if h.tab then
    assert(h.x >= v.position.x and h.x + h.w <= v.position.x + v.size.x, 'the ' .. h.tab .. ' tab is cut off')
    for _, o in ipairs(seen) do
      assert(h.x >= o.x + o.w or o.x >= h.x + h.w or h.y >= o.y + o.h or o.y >= h.y + h.h, h.tab .. ' and ' .. o.tab .. ' overlap')
    end
    seen[#seen + 1] = h
  end end
  assert(#seen > #SV.TABS, 'all of them: ' .. #seen)
  v.size.x = size.x; frame()
  core.add_thread = real_thread

  -- opening again reuses the tab
  assert(SV.open() == v, 'one Story tab')
  print('Studio story: bible, character as of t, timeline, scenes, context, findings, proposals and edits decided inline pass')
end, debug.traceback)
if not ok then io.stderr:write(tostring(err), '\n'); rawset(_G, 'STUDIO_BOOT_FAILED', true) end
require('core').quit(true)
