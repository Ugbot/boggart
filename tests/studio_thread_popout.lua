-- BSTUD-100: pop a thread out into its own OS window. Under the dummy video
-- driver, so the second window is a real SDL window with a real surface:
--   * a pop-out presents its own frames (read back from its window surface)
--     and does not disturb the main window's damage cache
--   * threads:pop-out opens the shown thread in a window pinned to it; the
--     main view says where it went; both follow the same store
--   * the pop-out's events reach its view, not the main window's
--   * closing the window returns the thread to the main Threads view
--   * the main window closing quits even with a pop-out still open
local ok,err=xpcall(function()
  local core=require 'core'; local command=require 'core.command'
  local style=require 'core.style'
  local popout=require 'core.popout'
  local store=require 'core.threadstore'
  local ThreadsView=require 'core.threadsview'
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local function rgb(c) return table.concat({c[1],c[2],c[3]},',') end

  -- the C surface: a window of its own, drawn through the main renderer
  local probe=system._test_present_probe
  local function main_frame(c)
    local w,h=renderer.get_size()
    renderer.begin_frame(); renderer.set_clip_rect(0,0,w,h); renderer.draw_rect(0,0,w,h,c); renderer.end_frame()
  end
  for _=1,3 do main_frame{1,2,3,255} end
  probe(4,4)
  main_frame{20,40,60,255}
  assert(probe().serial==1)
  local wid=assert(system.open_window('probe'))
  assert(renderer.select_window(wid))
  local pw,ph=renderer.get_size()
  assert(pw>0 and ph>0)
  renderer.begin_frame(); renderer.set_clip_rect(0,0,pw,ph); renderer.draw_rect(0,0,pw,ph,{200,30,90,255}); renderer.end_frame()
  assert(renderer.select_window(0))
  local r,g,b=system._test_window_pixel(wid,pw-3,ph-3)
  assert(r==200 and g==30 and b==90,'the pop-out presented its frame: '..r..','..g..','..b)
  -- the main window drew the same scene: nothing to present, even though
  -- another window's frame ran in between
  main_frame{20,40,60,255}
  assert(probe().serial==1,'a pop-out frame must not dirty the main window')
  assert(probe().valid and rgb(probe().rgba)=='20,40,60','main keeps its own pixels')
  probe(false)
  assert(system.close_window(wid))
  assert(not system.close_window(wid),'closed once')
  assert(not renderer.select_window(wid),'a closed window cannot be drawn to')

  -- the thread, popped out
  local function row(id,title) return {id=id,title=title or id,glyph=' '} end
  store.rows={row('t1'),row('t2','Fix the parser'),row('t3')}
  local main=ThreadsView.open(); frame()
  main:select('t2'); frame()
  assert(main:hit_for(function(it) return it.label=='Pop out' end),'Pop out is offered')
  command.perform('threads:pop-out')
  local pwid=ThreadsView.popouts.t2
  assert(pwid and popout.owns(pwid) and popout.count()==1,'the thread has a window')
  frame()
  local pv=popout.windows[pwid].view
  assert(pv.pinned=='t2' and pv.selected_id=='t2')
  assert(core.active_view==main,'the main window keeps its active view')
  local w,h=pv.size.x,pv.size.y
  assert(w>0 and h>0,'the pop-out view is sized to its window')
  r,g,b=system._test_window_pixel(pwid,w-2,h-2)
  assert(rgb{r,g,b}==rgb(style.background),'the pop-out drew the thread view: '..rgb{r,g,b})
  assert(popout.windows[pwid].title:find('Fix the parser',1,true),'titled after the thread')
  -- the main view now says where the thread is, and offers the way back
  frame()
  assert(main:hit_for(function(it) return it.label=='Bring back' end),'Bring back offered')
  assert(not main:hit_for(function(it) return it.label=='Prompt' end),'controls are in the window')
  -- popping out again raises the same window rather than opening another
  assert(ThreadsView.pop_out('t2')==pwid and popout.count()==1)

  -- live: both views follow the same store
  store.rows={row('t1'),row('t2','Fix the lexer'),row('t3')}
  frame()
  assert(popout.windows[pwid].title:find('Fix the lexer',1,true),'renamed in the pop-out: '..popout.windows[pwid].title)
  -- pinned: another thread cannot be shown in it
  pv:select('t1'); assert(pv.selected_id=='t2')

  -- the pop-out's own events reach its view
  main.mouse=nil
  system._test_event{type='mousemoved',window=pwid,x=11,y=13}
  frame()
  assert(pv.mouse and pv.mouse.x==11 and pv.mouse.y==13,'motion reached the pop-out view')
  assert(main.mouse==nil,'and not the main view')
  assert(core.active_view==main,'active view restored after a pop-out event')

  -- closing it: the thread is back in the main view
  main:select('t1'); local other=require('core.agentview')(); core.root_view:get_primary_node():add_view(other); core.set_active_view(other)
  system._test_event{type='close',window=pwid}
  frame()
  assert(popout.count()==0 and ThreadsView.popouts.t2==nil,'the window is gone')
  assert(not system.raise_window(pwid),'and so is the OS window')
  assert(core.active_view==main and main.selected_id=='t2','the thread is back in the main window')
  assert(store.listeners[pv]==nil,'the closed view no longer listens')
  frame()
  assert(main:hit_for(function(it) return it.label=='Pop out' end),'and can go out again')

  -- Bring back does the same as the close button
  ThreadsView.pop_out('t2'); frame()
  assert(popout.count()==1)
  ThreadsView.bring_back('t2'); frame()
  assert(popout.count()==0 and main.selected_id=='t2')

  -- the place and size a thread window was left at is where the next opens
  popout.places.thread=nil
  ThreadsView.pop_out('t2'); frame()
  local gw=ThreadsView.popouts.t2
  local gx,gy,gwid,ght=system.window_geometry(gw)
  assert(gx and gwid>0 and ght>0,'a pop-out reports its geometry')
  -- move and resize it the way a person would, through SDL
  system._test_place_window(gw,40,50,500,300)
  ThreadsView.bring_back('t2'); frame()
  local saved=popout.places.thread
  assert(saved and saved[1]==40 and saved[2]==50 and saved[3]==500 and saved[4]==300,
    'closing remembers the place: '..table.concat(saved or {},','))
  if bog and bog.store and bog.store.kv_get then
    assert(bog.store.kv_get('studio.popout.thread')=='40,50,500,300','and keeps it across restarts')
    popout.places.thread=nil  -- as after a restart: read back from the store
  end
  ThreadsView.pop_out('t2'); frame()
  local x2,y2,w2,h2=system.window_geometry(ThreadsView.popouts.t2)
  assert(x2==40 and y2==50 and w2==500 and h2==300,'reopened where it was left: '..table.concat({x2,y2,w2,h2},','))
  ThreadsView.bring_back('t2'); frame()
  -- a place on no display (a monitor since unplugged) is not used
  popout.places.thread={-30000,-30000,500,300}
  ThreadsView.pop_out('t2'); frame()
  local x3,y3,w3=system.window_geometry(ThreadsView.popouts.t2)
  assert(x3>-30000 and y3>-30000,'an off-screen place falls back to the default: '..x3..','..y3)
  assert(w3==500,'but the size is kept')
  ThreadsView.bring_back('t2'); frame()

  -- the main window's close button quits, pop-out or not
  ThreadsView.pop_out('t3'); frame()
  local quit=core.quit; local asked=0
  core.quit=function() asked=asked+1 end
  system._test_event{type='close'}
  frame()
  core.quit=quit
  assert(asked==1,'closing the main window quits while a pop-out is open')
  ThreadsView.bring_back('t3'); frame()

  print('Studio thread pop-out: own window and frames, pinned live view, routed events, close returns, main close quits passed')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
