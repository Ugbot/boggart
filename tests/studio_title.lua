-- BMUX-223, the Studio half of #6270: the window title is prefixed "Needs
-- approval" while a turn or a thread waits on a person and "Working" while
-- one runs, through the real frame (core/init.lua sets it on redraw). The
-- serve-thread path runs live in studio_timeline.
local ok,err=xpcall(function()
  local core=require 'core'; local TS=require 'core.titlestatus'
  -- the pure part
  assert(TS.state({},{})==nil,'idle')
  assert(TS.state({{busy=true}},{})=='working','a busy panel')
  assert(TS.state({{busy=true,pending={name='write'}}},{})=='approval','an open ask wins')
  assert(TS.state({{busy=true,pending={name='write',decision='approve'}}},{})=='working','an answered ask')
  assert(TS.state({},{{turn='running'}})=='working','a running thread')
  assert(TS.state({},{{turn='running'},{pending=2}})=='approval','a thread with parked approvals')
  assert(TS.state({},{{questions=1}})=='approval','a thread asking a question')
  assert(TS.title('x - boggart','approval')=='Needs approval \u{00B7} x - boggart')
  assert(TS.title('x - boggart',nil)=='x - boggart')
  -- through frames
  local AgentView=require 'core.agentview'
  local view=AgentView();core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local function title() return core.window_title or '' end
  frame()
  assert(not title():find('Working',1,true) and not title():find('Needs approval',1,true),'plain at rest: '..title())
  view.busy=true; frame()
  assert(title():sub(1,#'Working \u{00B7} ')=='Working \u{00B7} ','Working while a turn runs: '..title())
  view.pending={name='write',input={path='x.txt'}}; frame()
  assert(title():sub(1,#'Needs approval \u{00B7} ')=='Needs approval \u{00B7} ','Needs approval while an ask waits: '..title())
  view.pending.decision='approve'; frame()
  assert(title():find('^Working'),'answered: back to Working')
  view.pending=nil; view.busy=false; frame()
  assert(not title():find('Working',1,true),'plain once the turn ends')
  -- thread rows count only while Studio is joined to a serve
  local store=require 'core.threadstore'
  local saved_rows,saved_client=store.rows,store._client
  store.rows={{id='t_a',title='a',glyph=' ',pending=1}}; frame()
  assert(not title():find('Needs approval',1,true),'stale rows of no joined serve do not count')
  store._client={list=function()end,close=function()end}; frame() -- a client that never answers: the rows stay
  assert(title():find('^Needs approval'),'a joined thread waiting on a person: '..title())
  store.rows={{id='t_a',title='a',glyph=' ',turn='running',pending=0}}; frame()
  assert(title():find('^Working'),'a joined thread running')
  store.rows,store._client,store.loading=saved_rows,saved_client,false; frame()
  assert(not title():find('Working',1,true),'plain again')
  print('Studio title: Working / Needs approval / plain from agent panels and joined threads pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
