-- BSTUD-91: find in the chat transcript and turn navigation. Ctrl-F opens a
-- find bar over the transcript, typing searches it, Enter / Shift-Enter step
-- through the matches (wrapping), each match is highlighted and scrolled into
-- view -- including one many turns back -- and Alt-Up / Alt-Down step between
-- the prompts you sent. Driven through the real keymap and real frames.
local ok,err=xpcall(function()
  local core=require 'core'; local keymap=require 'core.keymap'
  local AgentView=require 'core.agentview'
  local view=AgentView();core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local function settle() for _=1,40 do view.scroll.y=view.scroll.to.y; frame() end end
  local function chord(mods,k)
    for _,m in ipairs(mods) do keymap.modkeys[m]=true end
    local claimed=keymap.on_key_pressed(k)
    for _,m in ipairs(mods) do keymap.modkeys[m]=nil end
    return claimed
  end
  -- a key as the window system sends it, with its text when it has some
  local function key(name,text,shift)
    if shift then system._test_event{type='keypressed',key='Left Shift'} end
    system._test_event{type='keypressed',key=name}
    if text then system._test_event{type='textinput',text=text} end
    system._test_event{type='keyreleased',key=name}
    if shift then system._test_event{type='keyreleased',key='Left Shift'} end
    frame()
  end
  local function typed(s) for c in s:gmatch('.') do key(c==' ' and 'Space' or c:upper(),c) end end

  view.entries={}
  -- thirty turns; "Zebra" is in turn 3's answer and in the newest answer
  for t=1,30 do
    view.entries[#view.entries+1]={role='user',text='question number '..t}
    local body={}
    for l=1,6 do body[#body+1]='answer '..t..' line '..l end
    if t==3 then body[4]='the old Zebra crossing is here' end
    if t==30 then body[2]='and a zebra again at the end' end
    view.entries[#view.entries+1]={role='assistant',text=table.concat(body,'\n')}
  end
  frame()
  view.scroll.to.y=math.max(0,view.content_height-view.size.y); settle()
  local bottom=view.scroll.to.y
  assert(bottom>0,'the transcript is longer than the panel')

  -- Ctrl-F through the keymap opens the bar with the field focused
  assert(chord({'ctrl'},'f'),'ctrl+f is claimed on the agent panel')
  assert(view.find and view.find.open and view.find.editing,'the find bar is open and focused')
  local draft=view:input_text()
  typed('zebra')
  assert(view:input_text()==draft,'typing went to the find field, not the composer')
  local ms=view:find_matches()
  assert(#ms==2,'two case-insensitive matches, got '..#ms)
  assert(ms[1].e==6 and ms[2].e==60,'matches are in turn 3 and turn 30')
  -- incremental search started from where the reader is: the newest match
  assert(view.find.i==2,'the first hit is the one on screen, got '..tostring(view.find.i))

  local function on_screen(m)
    local e=view.entries[m.e]
    local y=e.content_y+(m.r-1)*view.find_lh
    return y>=view.scroll.to.y and y+view.find_lh<=view.scroll.to.y+view.find_band
  end
  -- Shift-Enter: back to the match in the old turn, scrolled into view
  key('Return',nil,true)
  settle()
  assert(view.find.i==1,'previous match')
  assert(view.scroll.to.y<bottom/2,'scrolled up to the old turn: '..view.scroll.to.y..' of '..bottom)
  assert(on_screen(ms[1]),'the old match is on screen')
  -- and it is drawn highlighted on the row that holds it
  local seen=false
  for _,r in ipairs(view.rows_drawn) do
    if r.e==ms[1].e and r.r==ms[1].r and r.text:find('Zebra',1,true) then seen=true end
  end
  assert(seen,'the matching row is drawn')
  -- Enter wraps forward through the end and around
  key('Return'); settle()
  assert(view.find.i==2 and on_screen(ms[2]),'next match, at the end')
  key('Return'); settle()
  assert(view.find.i==1,'wraps to the first match')
  -- the arrows step as the bar's own buttons do; the other two do nothing, and
  -- none of them is typed or reaches the draft
  key('Up'); settle(); assert(view.find.i==2,'up: the match before, wrapping')
  key('Down'); settle(); assert(view.find.i==1,'down: the match after')
  key('Left'); key('Right'); key('Tab')
  assert(view.find.query=='zebra' and view.find.i==1 and view.find.editing,'left, right and tab leave the search alone')
  assert(view:input_text()==draft,'and the draft')
  -- Backspace edits the query; no matches says so and moves nothing
  key('Backspace')
  assert(view.find.query=='zebr','backspace drops a character')
  typed('q')
  assert(#view:find_matches()==0,'no matches')
  -- Escape closes the bar; typing goes to the composer again
  key('Escape')
  assert(not view.find.open,'escape closes the bar')
  typed('hi'); assert(view:input_text()==draft..'hi','typing goes to the composer again: '..view:input_text())

  -- g, j, k and space are text in the field, though they are keys of the shell
  -- outside one, and in vim normal mode too
  assert(chord({'ctrl'},'f')); view:find_set_query('')
  typed('a jgk b'); assert(view.find.query=='a jgk b','every letter is text: '..view.find.query)
  view.edit_mode='normal'; typed('jg k')
  assert(view.find.query=='a jgk bjg k','in vim normal mode as well: '..view.find.query)
  view.edit_mode='insert'; key('Escape')

  -- turn navigation: Alt-Up from the end lands on the newest prompt above
  -- the top of the view, then the one before; Alt-Down comes back. (The
  -- newest prompt itself is on screen at the end, below the top.)
  view.scroll.to.y=bottom; settle()
  local function user(t) return view.entries[2*t-1] end
  local k=30
  while user(k).content_y>=bottom-2 do k=k-1 end
  assert(k<30 and k>20,'some prompt is above the top at the end')
  assert(chord({'alt'},'up'),'alt+up is claimed'); settle()
  assert(math.abs(view.scroll.to.y-user(k).content_y)<1,'the newest prompt above: turn '..k)
  assert(chord({'alt'},'up')); settle()
  assert(math.abs(view.scroll.to.y-user(k-1).content_y)<1,'previous prompt')
  assert(chord({'alt'},'up')); settle()
  assert(math.abs(view.scroll.to.y-user(k-2).content_y)<1,'previous prompt again')
  assert(chord({'alt'},'down')); settle()
  assert(math.abs(view.scroll.to.y-user(k-1).content_y)<1,'next prompt')
  -- past the newest prompt, next goes to the end of the transcript
  for _=1,5 do chord({'alt'},'down'); settle() end
  assert(math.abs(view.scroll.to.y-bottom)<1,'next past the last prompt: the end')
  view.scroll.to.y=0; settle()
  assert(not view:jump_user(-1),'nothing before the first prompt')

  print('Studio chat find: Ctrl-F bar, incremental match, Enter/Shift-Enter wrap, old-turn scroll, Alt-Up/Down turns pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
