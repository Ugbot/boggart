-- BMUX-27 in Studio: cmd+up / cmd+down jump a terminal pane between the
-- prompts its shell marked with OSC 133, read from the C grid's row marks,
-- through the real SDL key path (the chord never reaches the shell). A remote
-- pane steps past its attached tail on the server, as bmux does.
local ok,err=xpcall(function()
  local core=require 'core'; local terminal=require 'terminal'; local View=require 'core.terminalview'
  local t <close> =terminal.new(40,6,200); local captured={}
  local view=View{terminal=t,send=function(s) captured[#captured+1]=s; return true end}
  local node=core.root_view:get_active_node(); node:add_view(view); core.set_active_view(view)
  local function frame() core.frame_start=system.get_time(); core.step() end
  frame(); frame()
  local cols,rows=t:geometry()
  -- three marked prompts, each followed by output, then the live prompt
  local out={}
  for i=1,3 do
    out[#out+1]='\27]133;A\a$ cmd-'..i..'\r\n\27]133;C\a'
    for k=1,rows+4 do out[#out+1]='out-'..i..'-'..k..'\r\n' end
  end
  out[#out+1]='\27]133;A\a$ '
  t:feed(table.concat(out)); view:sync(true); frame()
  local _,_,history=t:geometry()
  assert(history>0,'output scrolled into history')
  local marks=t:prompts(nil,1,10).lines
  assert(#marks==4,'four prompt rows on the grid: '..#marks)
  local function top() return math.floor(view.scroll.to.y/view.lh+0.5)+1 end
  local function text(line)
    local r=view:visible_row(line);local parts={}
    for _,c in ipairs(r.cells)do parts[#parts+1]=c.text end
    return table.concat(parts)
  end
  local function chord(key)
    system._test_event{type='keypressed',key='Left GUI',modifiers=terminal.SUPER}
    system._test_event{type='keypressed',key=key,modifiers=terminal.SUPER}
    system._test_event{type='keyreleased',key=key,modifiers=terminal.SUPER}
    system._test_event{type='keyreleased',key='Left GUI'}
    frame()
  end
  assert(view:at_bottom(),'starts live')
  chord('Up')
  assert(text(top()):find('$ cmd-3',1,true),'cmd+up: the newest prompt above the screen is on the top line: '..text(top()))
  chord('Up')
  assert(text(top()):find('$ cmd-2',1,true),'again: the one before')
  chord('Up'); assert(text(top()):find('$ cmd-1',1,true),'and the oldest')
  chord('Up'); assert(text(top()):find('$ cmd-1',1,true),'nothing older: it stays')
  chord('Down'); assert(text(top()):find('$ cmd-2',1,true),'cmd+down: the next prompt')
  chord('Down'); chord('Down'); chord('Down')
  assert(view:at_bottom(),'down past the newest prompt goes live')
  assert(#captured==0,'the chord never reached the shell: '..table.concat(captured))
  -- a reflowing resize keeps each mark on its prompt's first row
  t:resize(9,rows); view:sync(true)
  for _,line in ipairs(t:prompts(nil,1,10).lines)do assert(text(line):sub(1,1)=='$','a mark stays on its prompt after reflow')end
  -- a remote pane: older than the attached tail the server is asked (GET
  -- /terminals/:id/find?mark=prompt), and up/down keep stepping there until
  -- down comes back into the tail, then live (as bmux does)
  local server_prompts={10,40,70,105,120}   -- absolute history lines; the tail starts at 101
  local tail_prompts={5,20}                 -- the same 105 and 120, numbered within the tail
  local asked={}
  local rt={snapshot={scrollback={first=101}}}
  function rt:prompts(from,direction,limit)
    local lines={};local at=from or (direction<0 and 1000 or 0)
    if direction<0 then for i=#tail_prompts,1,-1 do if tail_prompts[i]<at then lines[1]=tail_prompts[i];break end end
    else for i=1,#tail_prompts do if tail_prompts[i]>at then lines[1]=tail_prompts[i];break end end end
    return {total=60,lines=lines}
  end
  function rt:find_prompt(from,direction,done)
    asked[#asked+1]=from..(direction==1 and 'v' or '^')
    local hit
    if direction<0 then for i=#server_prompts,1,-1 do if server_prompts[i]<from then hit=server_prompts[i];break end end
    else for i=1,#server_prompts do if server_prompts[i]>from then hit=server_prompts[i];break end end end
    done(nil,{total=200,matches=hit and {{line=hit,text='$ old-'..hit..'\27]0;x\7'}} or {}})
  end
  local fake=setmetatable({terminal=rt,state={},lh=10,scroll={to={y=0}},size={y=100},
    get_scrollable_size=function()return 1000 end,
    scroll_to_bottom=function(self)self.scroll.to.y=900;self.live=true end},{__index=View})
  local function said() return tostring(fake.prompt_message) end
  View.jump_prompt(fake,-1)
  assert(asked[1]=='101^','up from the top of the tail asks the server from the tail: '..table.concat(asked,' '))
  assert(said():find('line 70/200',1,true) and said():find('$ old-70',1,true),'the prompt before the tail is shown: '..said())
  assert(not said():find('\27',1,true),'its text loses control bytes')
  View.jump_prompt(fake,-1); assert(said():find('line 40/',1,true),'up again steps on the server: '..said())
  View.jump_prompt(fake,-1); assert(said():find('line 10/',1,true),'and again')
  View.jump_prompt(fake,-1); assert(said()=='No older prompt','nothing older: '..said())
  View.jump_prompt(fake,1); assert(said():find('line 40/',1,true),'down steps newer on the server: '..said())
  View.jump_prompt(fake,1); assert(said():find('line 70/',1,true),'and newer')
  View.jump_prompt(fake,1)
  assert(fake.prompt_remote==nil and fake.prompt_line==5 and fake.scroll.to.y==40,
    'down past the server\'s prompts comes back into the tail at its oldest prompt')
  View.jump_prompt(fake,1); assert(fake.prompt_line==20,'then the next one in the tail')
  View.jump_prompt(fake,1); assert(fake.live,'and down past the newest goes live')
  assert(table.concat(asked,' ')=='101^ 70^ 40^ 10^ 10v 40v 70v','the server was asked from where it stood: '..table.concat(asked,' '))
  print('Studio terminal prompts: cmd+up/down jump by OSC 133 row marks, never typed into the shell, kept through reflow; a remote pane steps past its attached tail on the server')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
