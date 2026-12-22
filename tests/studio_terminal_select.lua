-- BMUX-26 in Studio: a terminal pane's mouse selects text (drag, double-click
-- word, triple-click line, Alt rectangle) when the app has not taken the
-- mouse, or with Shift when it has; Cmd-C copies it (soft wraps rejoined);
-- Cmd-F searches the whole history and Cmd-G steps on; Cmd-click opens an
-- OSC 8 link or a plain URL through the OS, refusing file: and the like; and
-- Cmd-=/Cmd--/Cmd-0 zoom the pane's font and refit the PTY. All through the
-- real SDL event path, and none of it is typed into the shell.
local ok,err=xpcall(function()
  local core=require 'core'; local terminal=require 'terminal'; local View=require 'core.terminalview'
  local command=require 'core.command'
  local t <close> =terminal.new(40,6,200); local captured={}
  local view=View{terminal=t,send=function(s) captured[#captured+1]=s; return true end}
  local node=core.root_view:get_active_node(); node:add_view(view); core.set_active_view(view)
  -- steps until the scroll animation lands, so a point maps to the cell drawn there
  local function frame()
    for _=1,60 do core.frame_start=system.get_time(); core.step(); if view.scroll.y==view.scroll.to.y then break end end
  end
  frame(); frame()
  local clip; local saved_set=system.set_clipboard; system.set_clipboard=function(s) clip=s end
  local opened={}; local saved_exec=system.exec; system.exec=function(cmd) opened[#opened+1]=cmd end
  local function feed(s) t:feed(s); view:sync(true); frame() end
  local function sent() return table.concat(captured) end
  -- the window point at the middle of a cell (absolute line, column); a
  -- press in column 1 would land on the split divider's grab margin, so
  -- drags that reach it start from the other end
  local function at(line,col)
    local ox,oy=view:get_content_offset()
    return ox+(col-1)*view.cw+view.cw/2, oy+view:header_height()+(line-1)*view.lh+view.lh/2
  end
  -- key events queue on SDL and land on the next step; mouse events below go
  -- straight to core.on_event, so a held modifier is stepped in first
  local function hold(key,mod) system._test_event{type='keypressed',key=key,modifiers=mod}; frame() end
  local function lift(key) system._test_event{type='keyreleased',key=key}; frame() end
  local function chord(key,shift)
    system._test_event{type='keypressed',key='Left GUI',modifiers=terminal.SUPER}
    if shift then system._test_event{type='keypressed',key='Left Shift',modifiers=terminal.SUPER|terminal.SHIFT} end
    system._test_event{type='keypressed',key=key,modifiers=terminal.SUPER}
    system._test_event{type='keyreleased',key=key,modifiers=terminal.SUPER}
    if shift then system._test_event{type='keyreleased',key='Left Shift'} end
    system._test_event{type='keyreleased',key='Left GUI'}; frame()
  end
  local function drag(l1,c1,l2,c2,clicks)
    local x,y=at(l1,c1); core.on_event('mousepressed','left',x,y,clicks or 1)
    local x2,y2=at(l2,c2); core.on_event('mousemoved',x2,y2,x2-x,y2-y)
    core.on_event('mousereleased','left',x2,y2,clicks or 1); frame()
  end
  local function copied()
    clip=nil; chord('C'); return clip
  end
  local _,rows=t:geometry()
  local function screen(row) local _,_,history=t:geometry(); return history+row end
  feed('\27[2J\27[Hone two three\r\nalpha beta-gamma (delta)\r\n')
  assert(t:input_state().mouse_mode=='none','the shell has not asked for the mouse')

  -- BSTAT-33: the focused pane is what @terminal attaches in the agent composer
  assert(View.last_focused()==view,'the active pane is remembered as focused')
  local tail=view:tail_text(50)
  assert(tail and tail:find('one two three\nalpha beta-gamma (delta)',1,true),'tail_text reads the pane: '..tostring(tail))
  require 'core.agentview'
  local mention=require 'mention'
  local mt,mn=mention.expand('explain @terminal')
  assert(mn[1].ok and mt:find('alpha beta-gamma (delta)',1,true),'@terminal attaches the focused pane: '..tostring(mt))

  -- drag selects; Cmd-C copies; nothing reached the PTY
  drag(screen(1),5,screen(1),7)
  assert(view.selection,'a drag made a selection')
  assert(copied()=='two','drag copied the cells under it: '..tostring(clip))
  drag(screen(1),5,screen(2),5)
  assert(copied()=='two three\nalpha','a two-line drag copies across the newline, trailing blanks trimmed: '..tostring(clip))
  assert(sent()=='','no mouse report or key reached the shell: '..sent())
  -- a plain click clears it, and Cmd-C with nothing selected copies nothing
  local x,y=at(screen(1),3); core.on_event('mousepressed','left',x,y,1); core.on_event('mousereleased','left',x,y,1); frame()
  assert(view.selection==nil,'a click clears the selection')
  assert(copied()==nil,'nothing to copy')

  -- double-click a word: a hyphenated word stays whole, brackets split
  x,y=at(screen(2),9); core.on_event('mousepressed','left',x,y,2); core.on_event('mousereleased','left',x,y,2); frame()
  assert(copied()=='beta-gamma','double-click selects the word: '..tostring(clip))
  x,y=at(screen(2),19); core.on_event('mousepressed','left',x,y,2); core.on_event('mousereleased','left',x,y,2); frame()
  assert(copied()=='delta','brackets end a word: '..tostring(clip))
  -- triple-click a line
  x,y=at(screen(1),3); core.on_event('mousepressed','left',x,y,3); core.on_event('mousereleased','left',x,y,3); frame()
  assert(copied()=='one two three','triple-click selects the line: '..tostring(clip))
  -- Alt-drag is a rectangle
  hold('Left Alt',terminal.ALT); drag(screen(2),3,screen(1),1); lift('Left Alt')
  assert(copied()=='one\nalp','alt-drag copies a block: '..tostring(clip))

  -- a soft-wrapped line copies back as one line
  local cols=t:geometry()
  local long=('x'):rep(cols-5)..'-wrapped-'..('y'):rep(10)
  feed('\r\n'..long..'\r\n')
  local first
  for line=1,view.history_rows+view.rows do
    local r=view:visible_row(line); if r.cells[1].text=='x' then first=line end
  end
  assert(first,'the long line is on the grid')
  drag(first+1,20,first,1)
  assert(copied()==long,'a soft wrap is not a newline: '..tostring(clip))
  -- typing clears it
  system._test_event{type='keypressed',key='A'}; system._test_event{type='keyreleased',key='A'}; frame()
  assert(view.selection==nil,'typing into the shell drops the selection')
  captured={}

  -- an app that takes the mouse gets the click; Shift overrides it
  feed('\27[?1000h')
  assert(t:input_state().mouse_mode~='none','the app now owns the mouse')
  x,y=at(screen(1),2); core.on_event('mousepressed','left',x,y,1); core.on_event('mousereleased','left',x,y,1); frame()
  assert(sent():find('\27[M',1,true),'the click was reported to the app: '..sent():gsub('\27','ESC'))
  assert(view.selection==nil,'and selected nothing')
  captured={}
  hold('Left Shift',terminal.SHIFT); drag(screen(1),3,screen(1),1); lift('Left Shift')
  assert(sent()=='','shift-drag is not reported: '..sent():gsub('\27','ESC'))
  assert(copied()=='one','shift-drag selects under a mouse-owning app: '..tostring(clip))
  feed('\27[?1000l'); captured={}

  -- links: Cmd-click an OSC 8 hyperlink opens its URI, not its text
  feed('\r\n\27]8;;https://example.com/a?b=1\27\\docs\27]8;;\27\\ and https://example.org/p(1)). end\r\n'
    ..'\27]8;;file:///Applications/Calculator.app\27\\calc\27]8;;\27\\\r\n')
  local link_line,file_line
  for line=1,view.history_rows+view.rows do
    local r=view:visible_row(line)
    if r.cells[1].text=='d' and r.cells[2].text=='o' then link_line=line end
    if r.cells[1].text=='c' and r.cells[2].text=='a' then file_line=line end
  end
  assert(link_line and file_line,'the link rows are on the grid')
  local function cmd_click(line,col)
    local px,py=at(line,col)
    hold('Left GUI',terminal.SUPER)
    core.on_event('mousepressed','left',px,py,1); core.on_event('mousereleased','left',px,py,1)
    lift('Left GUI'); frame()
  end
  cmd_click(link_line,2)
  assert(#opened==1 and opened[1]:find('"https://example.com/a?b=1"',1,true),'Cmd-click opened the OSC 8 URI: '..tostring(opened[1]))
  assert(opened[1]:match('^open ') or opened[1]:match('^xdg%-open '),'through the OS opener: '..opened[1])
  cmd_click(link_line,20)
  assert(opened[2] and opened[2]:find('"https://example.org/p(1)"',1,true),'a plain URL opens without the sentence\'s ")." : '..tostring(opened[2]))
  cmd_click(file_line,2)
  assert(#opened==2,'a file: link is refused: '..tostring(opened[3]))
  local p1,p2=at(link_line,2); core.on_event('mousepressed','left',p1,p2,1); core.on_event('mousereleased','left',p1,p2,1); frame()
  assert(#opened==2,'a click without Cmd opens nothing')
  assert(View.open_url('https://a.b/x y')==false and View.open_url('javascript:alert(1)')==false,'unsafe URLs are refused')

  -- search: Cmd-F asks, the newest match is selected and Cmd-G steps older
  local out={}
  for i=1,3 do out[#out+1]='needle-'..i..'\r\n'; for k=1,rows+2 do out[#out+1]='filler '..k..'\r\n' end end
  feed(table.concat(out))
  chord('F')
  assert(core.active_view==core.command_view,'Cmd-F opens the find prompt')
  core.command_view:set_text('NEEDLE'); command.perform('command:submit'); frame()
  assert(core.active_view==view,'focus returns to the pane')
  local function sel_text() return view:selected_text() end
  assert(sel_text()=='needle','the match is selected: '..tostring(sel_text()))
  local function sel_row()
    local r=view:visible_row(view.selection.anchor.line); local parts={}
    for _,c in ipairs(r.cells) do parts[#parts+1]=c.text end; return table.concat(parts)
  end
  assert(sel_row():find('needle-3',1,true),'the newest match first: '..sel_row())
  assert(not view:at_bottom(),'scrolled up into history to show it')
  chord('G'); assert(sel_row():find('needle-2',1,true),'Cmd-G: the next older match')
  chord('G'); assert(sel_row():find('needle-1',1,true),'and the oldest')
  chord('G'); assert(sel_row():find('needle-1',1,true),'nothing older: it stays')
  chord('G',true); assert(sel_row():find('needle-2',1,true),'Cmd-Shift-G steps back newer')
  assert(copied()=='needle','the match copies')
  assert(sent()=='','search typed nothing into the shell: '..sent())

  -- zoom: Cmd-= grows the face a point at a time and refits the PTY
  local cols0,rows0=t:geometry(); local cw0,lh0=view.cw,view.lh
  chord('='); chord('='); frame(); frame()
  assert(view.zoom==2,'Cmd-= twice zooms in two points: '..tostring(view.zoom))
  local cols1,rows1=t:geometry()
  assert(view.cw>cw0 and view.lh>lh0,'the cells are bigger: '..view.cw..'x'..view.lh..' vs '..cw0..'x'..lh0)
  assert(cols1<cols0 and rows1<rows0,'the PTY was refit to them: '..cols1..'x'..rows1..' from '..cols0..'x'..rows0)
  for _=1,4 do chord('-') end; frame(); frame()
  assert(view.zoom==-2 and view.lh<lh0,'Cmd-- zooms out past the default')
  chord('0'); frame(); frame()
  local cols2,rows2=t:geometry()
  assert(view.zoom==0 and view.cw==cw0 and view.lh==lh0 and view.font==require('core.style').code_font,'Cmd-0 resets to the shared face')
  assert(cols2==cols0 and rows2==rows0,'and the original grid: '..cols2..'x'..rows2)
  assert(sent()=='','zoom typed nothing into the shell: '..sent())

  system.set_clipboard=saved_set; system.exec=saved_exec
  print('Studio terminal selection: drag/word/line/rect select, Shift over a mouse app, Cmd-C copy with wraps rejoined, Cmd-F/G search, Cmd-click OSC 8 and plain URLs (file: refused), Cmd-=/-/0 zoom refits the PTY')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
