-- BSTUD-98: a worker opens in its own pane beside Fleet, shows its live
-- transcript and status, and the pane closes when the worker ends. Both kinds
-- of worker Fleet lists: a sub-agent of this window's scheduler (transcript
-- streamed through lua/swarmfeed.lua) and a worker reported by a Boggart TUI over
-- its control channel (state timeline only; its text stays in that process).
local ok,err=xpcall(function()
  local core=require 'core';local shell=require 'shell'
  local fleetagents=require 'core.fleetagents';local registry=fleetagents.registry
  local feed=require 'swarmfeed';local WorkerView=require 'core.workerview'
  local actions=require 'core.fleetactions'
  local function frame(n)
    for _=1,n or 1 do
      if bog.sched and #bog.sched.actors>0 then bog.sched.step(false)end
      core.redraw=true;core.frame_start=system.get_time();core.step()
    end
  end
  local function leaves()return #core.root_view.root_node:get_leaves()end
  local fleet=require('core.swarmview').ensure();shell.switch('fleet');frame(2)
  local before=leaves()

  -- an internal worker: a real scheduler actor whose output swarmfeed attributes
  local id=900123;local done=false
  feed.touch(id).kind='scout'
  bog.sched.add(id,coroutine.create(function()
    while not done do coroutine.yield()end
  end))
  feed.feed(id,'reading the tree\n> grep\nfound three ')
  frame(2)
  local rec=registry:get(id);assert(rec and rec.sched,'the actor is live in Fleet')
  assert(WorkerView.can_open(rec),'a running worker can have a pane')

  -- the Fleet action opens it; the keyboard stays on Fleet
  fleet.selected=id;core.set_active_view(fleet);frame(2)
  local open_item
  for _,it in ipairs(actions.actor(fleet,rec,bog.sched.by_id[id]))do if it.label=='Open pane' then open_item=it end end
  assert(open_item,'Fleet offers Open pane for a running sub-agent')
  open_item.action();frame(2)
  local pane=WorkerView.open_panes()[id]
  assert(pane,'the worker has its own pane')
  assert(leaves()==before+1,'the pane is a split, not a tab behind Fleet')
  assert(core.active_view==fleet,'Fleet keeps the keyboard')
  assert(WorkerView.open(id)==pane and leaves()==before+1,'opening again focuses the same pane')

  local function text(v)
    local t={};for _,r in ipairs(v:visible_rows(80,30))do t[#t+1]=r.text end;return table.concat(t,'\n')
  end
  local s=text(pane)
  assert(s:find('AGENT 900123',1,true) and s:find('scout',1,true),'header names the worker: '..s)
  assert(s:find('reading the tree',1,true) and s:find('> grep',1,true) and s:find('found three',1,true),'transcript tail incl. partial: '..s)
  assert(pane:get_name():find('%*$'),'tab marks a running worker')
  -- live: new output appears without reopening
  feed.feed(id,'files\n');frame(2)
  assert(text(pane):find('found three files',1,true),'live output reaches the pane')
  if os.getenv('BMUX_RENDER_DIR')then assert(system.save_screenshot(os.getenv('BMUX_RENDER_DIR')..'/worker-pane.bmp'))end

  -- the worker ends: the pane closes itself, Fleet keeps the record
  done=true;frame(3)
  assert(not bog.sched.by_id[id],'actor finished')
  frame(2)
  assert(not WorkerView.open_panes()[id] and pane.closed,'the pane closed when the worker ended')
  assert(leaves()==before,'and gave its space back')
  assert(registry:get(id),'the finished worker is still in Fleet history')
  assert(not WorkerView.can_open(registry:get(id)) and select(2,WorkerView.open(id)),'an ended worker cannot be pinned')

  -- an external worker reported by a TUI: state timeline, closes on retire
  local parent=registry:register{provider='boggart',name='Owning TUI'}
  registry:bind(parent.id,parent.generation,{})
  local w=registry:register{provider='boggart',name='tui worker',parent=parent.id,session_id=77}
  w.worker=true;registry:bind(w.id,w.generation,{evictable_history=true})
  registry:update(w.id,w.generation,{state='running',activity='planning',model='m1'})
  fleet.selected=w.id
  local ext_item
  for _,it in ipairs(actions.external(fleet,w))do if it.label=='Open pane' then ext_item=it end end
  assert(ext_item,'Fleet offers Open pane for a running TUI worker')
  assert(not WorkerView.can_open(parent),'a TUI itself is not a worker pane; it has its own terminal')
  ext_item.action();frame(2)
  local ep=WorkerView.open_panes()[w.id];assert(ep,'external worker pane')
  registry:update(w.id,w.generation,{activity='editing lua/x.lua'});frame(2)
  s=text(ep)
  assert(s:find('tui worker',1,true) and s:find('model: m1',1,true),'header: '..s)
  assert(s:find('[running] planning',1,true) and s:find('[running] editing lua/x.lua',1,true),'timeline: '..s)
  -- a second worker stacks under the first worker pane, not over Fleet
  local w2=registry:register{provider='boggart',name='second',parent=parent.id,session_id=78}
  w2.worker=true;registry:bind(w2.id,w2.generation,{});registry:update(w2.id,w2.generation,{state='running'})
  local p2=assert(WorkerView.open(w2.id));frame()
  assert(leaves()==before+2,'one pane per worker')
  registry:retire(w.id,w.generation,'exited');frame(2)
  assert(not WorkerView.open_panes()[w.id] and WorkerView.open_panes()[w2.id]==p2,'only the ended worker closes')
  registry:retire(w2.id,w2.generation,'stopped');frame(2)
  assert(leaves()==before,'all worker panes gone')
  print('Studio worker panes: open beside Fleet, live transcript/timeline, close when the worker ends pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
