-- BMUX-27 in Studio: cmd+up / cmd+down jump a terminal pane between the
-- prompts its shell marked with OSC 133, read from the C grid's row marks,
-- through the real SDL key path (the chord never reaches the shell).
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
  print('Studio terminal prompts: cmd+up/down jump by OSC 133 row marks, never typed into the shell, kept through reflow')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
