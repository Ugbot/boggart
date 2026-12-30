-- Studio terminal-pane attention (BMUX-42): an OSC 9 from a background pane
-- lights its ring and tab, lands unread in the notification panel, and
-- jump-to-latest-unread focuses it; the pane in front never flags; read and
-- unread toggle from the panel; mark-all-read clears everything; reading a
-- joined server's agent pane tells the server (POST /fleet/seen).
local ok,err=xpcall(function()
  local core=require 'core';local command=require 'core.command';local style=require 'core.style'
  local terminal=require 'terminal';local View=require 'core.terminalview'
  local Attention=require 'core.attention'
  core.window_focused=true
  local function frame()core.frame_start=system.get_time();core.step()end
  local ta <close> =terminal.new(30,5,50);local tb <close> =terminal.new(30,5,50)
  local a=View{terminal=ta,send=function()return true end}
  local b=View{terminal=tb,send=function()return true end}
  local node=core.root_view:get_active_node();node:add_view(a);core.set_active_view(a)
  core.root_view:open_view_in('right',b)
  frame();frame()
  assert(core.active_view==b,'b is in front')

  -- the pane in front rings: nothing is flagged
  tb:feed('\7');b:sync(true);frame()
  assert(Attention.state:unread()==0,'the focused pane never asks for attention')

  -- a background pane posts an OSC 9: ring, tab and an unread panel row
  ta:feed('\27]9;Build done\7');a:sync(true);frame()
  assert(Attention.unread(a)and a:needs_attention(),'background pane is unread')
  assert(not b:needs_attention(),'the other pane is not')
  local dir=assert(os.getenv('BMUX_RENDER_DIR'))
  core.redraw=true;frame()
  local path=dir..'/ring.bmp';assert(system.save_screenshot(path))
  local f=assert(io.open(path,'rb'));local bmp=f:read('a');f:close()
  local start=string.unpack('<I4',bmp,11);local bw,bh=string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23)
  local bits=string.unpack('<I2',bmp,29);local size=bits//8;local stride=((bw*bits+31)//32)*4
  local function px(x,y)
    x,y=math.floor(x),math.floor(y)
    local row=bh>0 and bh-1-y or y;local o=start+row*stride+x*size+1
    local bl,g,r=bmp:byte(o,o+2);return r,g,bl
  end
  local ring=style.attention or style.caret
  local function is_ring(x,y)local r,g,bl=px(x,y);return math.abs(r-ring[1])<8 and math.abs(g-ring[2])<8 and math.abs(bl-ring[3])<8 end
  local mid=a.position.y+a.size.y/2
  assert(is_ring(a.position.x,mid),'ring on the unread pane\'s left edge')
  assert(is_ring(a.position.x+a.size.x-1,mid),'and its right edge')
  assert(not is_ring(b.position.x+b.size.x-1,b.position.y+b.size.y/2),'no ring on the pane in front')

  -- the notification panel lists it, newest first, unread
  local panel=Attention.open_panel()
  local rows=panel:rows()
  assert(#rows==1 and not rows[1].read,'one unread row')
  local name,text=Attention.label(rows[1])
  assert(text=='Build done','panel row text: '..tostring(text)..' ('..tostring(name)..')')
  assert(panel:get_name()=='Notifications (1)',panel:get_name())
  frame()
  -- toggles read and unread from the panel
  panel:toggle(1);assert(rows[1].read and not a:needs_attention(),'toggled read')
  panel:toggle(1);assert(not rows[1].read and a:needs_attention(),'toggled back to unread')

  -- jump to latest unread focuses the pane and marks it read
  assert(command.perform('attention:jump-to-unread'),'jump command runs')
  frame()
  assert(core.active_view==a,'jump focuses the unread pane')
  assert(not a:needs_attention()and Attention.state:unread()==0,'and it is read')
  assert(not command.perform('attention:jump-to-unread')or core.active_view==a,'nothing unread: stays put')

  -- two more from b while a is in front, then mark all read
  tb:feed('\7');b:sync(true);tb:feed('\27]777;notify;Tests;all passed\7');b:sync(true);frame()
  assert(Attention.state:unread(b)==2,'bell and OSC 777 from the background pane: '..Attention.state:unread(b))
  local latest=Attention.state:latest_unread()
  local _,t2=Attention.label(latest);assert(t2=='Tests: all passed','newest first: '..tostring(t2))
  assert(command.perform('attention:mark-all-read'))
  assert(Attention.state:unread()==0 and not b:needs_attention(),'mark all read clears every pane')

  -- an agent pane of a joined server layout: reading it here tells the
  -- server (POST /fleet/seen through the session's Fleet client), so other
  -- clients stop flagging the agent. A fake client records the calls.
  local calls={}
  local fake={mark_seen=function(_,ids)calls[#calls+1]=table.concat(ids,',')end}
  local tc <close> =terminal.new(30,5,50)
  local c=View{terminal=tc,send=function()return true end}
  c.bmux_agent_id='agent-7';c.bmux_layout={agents={client=fake}}
  core.root_view:open_view_in('down',c);frame()
  local function background()
    local node=core.root_view.root_node:get_node_for_view(a);node:set_active_view(a);core.set_active_view(a);frame()
    assert(core.active_view==a,'a in front')
  end
  background()
  tc:feed('\27]9;Agent asks\7');c:sync(true);frame()
  assert(c:needs_attention()and #calls==0,'unread agent pane, server not told yet')
  assert(command.perform('attention:jump-to-unread'));frame()
  assert(core.active_view==c and calls[1]=='agent-7','jumping to an agent pane marks it seen on the server: '..tostring(calls[1]))
  -- read from the panel's toggle
  background();tc:feed('\27]9;Again\7');c:sync(true);frame()
  local p2=Attention.open_panel();local r2=p2:rows()
  assert(not r2[1].read and Attention.state:pane(r2[1])==c,'newest row is the agent pane')
  p2:toggle(1);assert(calls[2]=='agent-7','toggling its last unread row read tells the server')
  p2:toggle(1);assert(#calls==2,'toggling back to unread does not')
  -- mark all read reports every agent pane that had unread, once; plain panes are not reported
  background();tb:feed('\7');b:sync(true);frame()
  assert(command.perform('attention:mark-all-read'))
  assert(#calls==3 and calls[3]=='agent-7','mark all read reports the agent once: '..tostring(calls[3]))
  assert(command.perform('attention:mark-all-read')and #calls==3,'nothing unread: no call')
  -- the server's state is the truth for an agent pane (BMUX-41): read in
  -- another client, its ring goes out here, and nothing is reported back
  background();tc:feed('\27]9;Look\7');c:sync(true)
  local fleet_row={id='agent-7',attention=true,attention_state='unread'}
  local agents={session={pool={v1=c}},client={find=function(_,id)return id=='agent-7'and fleet_row end}}
  local changed=getmetatable(require('core.bmuxagents').new(agents.session)).__index._changed
  changed(agents);frame();assert(c:needs_attention(),'flagged on the server too')
  fleet_row={id='agent-7',attention_state='needs_you'};changed(agents);frame()
  assert(c:needs_attention(),'still asking')
  fleet_row={id='agent-7',attention_state='idle'};changed(agents);frame()
  assert(not c:needs_attention()and #calls==3,'seen elsewhere clears the ring here')
  -- a joined layout is told whether this window is in front, once per change
  local reports={}
  local joined={closed=false,apply=function()end,
    client={status='live',set_focused=function(self,v)if self.last~=v then self.last=v;reports[#reports+1]=v end end}}
  joined.report_focus=require('core.bmuxlayout').report_focus
  local ws=require 'shell.workspaces.bmux';local before=ws.session;ws.session=joined
  core.on_event('focus',false);frame();frame()
  core.on_event('focus',true);frame()
  ws.session=before
  assert(#reports==2 and reports[1]==false and reports[2]==true,'window focus is reported to the layout server: '..#reports)
  print('studio attention: ring, tab, panel read/unread, jump-to-unread, focused never flags, mark-all-read, agent panes reported seen')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
