-- tests/bmux_agent_team.lua -- agent-teams mode end to end (BMUX-57): a Boggart
-- TUI on screen spawns a swarm; Fleet lists each worker under its parent (Fleet
-- id and thread id; within 2 s with BOGGART_PERF_BOUNDS=1), the cTUI opens one split per live worker
-- without a key press, each split shows the end of its worker's transcript,
-- and Ctrl-B x on a worker's split cancels that worker.
-- The server, the TUI, its scheduler and the cTUI are real; only the model is
-- the deterministic fixture (tests/fixtures/agent_control_tui.lua).
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local Native=require 'terminal.client';local Fleet=require 'bmux.fleetclient';local Layout=require 'bmux.client'
local dir=dofile('tests/scratch_guard.lua').dir('agent-team');local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/server',448))
local child,admin,fleet,layout,daemon;local finished=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label,seconds)
  -- bounds a failure only; 10 s, then 30 s, ran out on a loaded machine (BTEST-40)
  local deadline=uv.hrtime()+(seconds or 120)*1e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'agent team deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function write(text)assert(child:write(text)==#text)end
local function prefix(key)write('\2'..key)end
local function leaves()
  local v=layout:view();local surface
  for _,w in ipairs(v.workspaces)do if w.id==v.selected_workspace_id then
    for _,s in ipairs(w.surfaces)do if s.id==w.selected_surface_id then surface=s end end
  end end
  local out={}
  local function walk(n)if n.type=='leaf'then out[#out+1]=n else walk(n.a);walk(n.b)end end
  if surface then walk(surface.tree)end
  return out,surface
end
local function bound(leaf,agent)for _,view in ipairs(leaf.views)do if view.agent_id==agent then return true end end end

local ok,why=xpcall(function()
  daemon=proc.start('exec env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' '
    ..q(uv.exepath())..' serve --socket '..q(socket),90)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'end)
  -- The clients' 5 s deadline is for an interactive surface; on a loaded
  -- machine a request past it failed the suite with nothing wrong (BTEST-40).
  admin=Native.new{socket=socket,timeout_ms=60000};fleet=Fleet.new{socket=socket,timeout_ms=60000};layout=Layout.new{socket=socket,timeout_ms=60000}
  local ready,probing=false,false
  await(function()
    if not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
    return ready
  end)
  good(function(cb)fleet:start(cb)end);good(function(cb)layout:start(cb)end)

  local result=good(function(cb)fleet:launch({provider='boggart',name='Lead',cmd=uv.exepath(),
    args={'--eval',uv.cwd()..'/tests/fixtures/agent_control_tui.lua'},cols=120,rows=40,history=128},cb)end)
  local id=result.agent_id
  await(function()return fleet:find(id)and fleet:find(id).capabilities.prompt end,'the lead TUI accepts prompts')

  -- the cTUI shows the lead: one workspace, one pane bound to it
  child=assert(terminal.open{cmd=uv.exepath(),args={'bmux','--socket',socket},cols=120,rows=36,history=32,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('Bmux |',1,true)and screen():find('live',1,true)end)
  if not layout:view().workspaces[1]then good(function(cb)layout:command('workspace_create',{title='Team'},cb)end)end
  await(function()local l=leaves();return #l>=1 end,'a pane to show the lead in')
  local l,surface=leaves()
  good(function(cb)layout:command('view_add',{workspace_id=layout:view().selected_workspace_id,surface_id=surface.id,
    pane_id=l[1].id,view={kind='agent',agent_id=id,title='Lead'}},cb)end)
  await(function()return screen():find('Lead',1,true)end,'the lead is on screen')

  -- the swarm: four workers, two of which keep running (the fixture's 'workers')
  local lead=fleet:find(id)
  good(function(cb)fleet:command(id,lead.generation,'prompt',{text='workers',input_revision=lead.input_revision},cb)end)
  local t0=uv.hrtime();local team
  await(function()
    team={}
    for _,r in ipairs(fleet:view().agents)do
      if r.parent==id and r.worker_incarnation~=nil and r.capabilities.stop then team[#team+1]=r end
    end
    return #team==2
  end,'two live workers listed under the lead')
  -- The 2 s listing target is a wall-clock bound across three processes; on a
  -- loaded machine (ctest -j8 beside an outside VM) it failed with nothing
  -- wrong (BTEST-40). It is checked when asked for, as mining_jobs does; the
  -- wait above still fails a roster that never arrives.
  local listed=(uv.hrtime()-t0)/1e9
  if os.getenv('BOGGART_PERF_BOUNDS')=='1' then assert(listed<=2,('workers listed within 2 s (%.2f s)'):format(listed))end
  print(('agent team: workers listed in %.2f s'):format(listed))
  local thread=fleet:find(id).thread_id
  assert(type(thread)=='string','the lead has a thread id')
  for _,r in ipairs(team)do
    assert(r.parent_id==thread,'a worker row names its parent thread: '..tostring(r.parent_id)..' vs '..thread)
  end

  -- spawning opened the team: one split per live worker, focus kept on the lead.
  -- The two workers that end at once have one too when they were still alive as
  -- the splits were opened (a slow machine), and it stays, to be read.
  local function splits(of)
    local n=0;for _,leaf in ipairs(leaves())do if bound(leaf,of)then n=n+1 end end;return n
  end
  await(function()
    local ls,s=leaves()
    if #ls<3 or not bound(ls[1],id)or s.focused_pane_id~=ls[1].id then return false end
    for i=2,#ls do
      local r;for _,view in ipairs(ls[i].views)do r=view.agent_id and fleet:find(view.agent_id)end
      if not r or r.parent~=id then return false end
    end
    return splits(team[1].id)==1 and splits(team[2].id)==1
  end,'the swarm opened as worker splits beside the lead')
  await(function()
    local s=screen();local a=s:find('[worker | running]',1,true)
    return a and s:find('[worker | running]',a+1,true)
  end,'each worker split shows its state')
  -- the held worker streams its transcript tail into its row and its pane
  local held
  await(function()
    for _,w in ipairs(team)do local r=fleet:find(w.id)
      if r and r.tail and r.tail[#r.tail]=='[tool] read'then held=r end end
    return held~=nil
  end,'a worker row carries its transcript tail')
  assert(held.tail[1]=='> fixture worker hold'and held.tail[2]=='FIXTURE_TAIL reading'and held.tail[3]=='FIXTURE_TAIL step 2',
    table.concat(held.tail,' | '))
  await(function()local s=screen();return s:find('FIXTURE_TAIL step 2',1,true)and s:find('[tool] read',1,true)end,
    'the team pane shows the tail')

  -- Ctrl-B x on a worker split: confirm, the worker is cancelled, the split goes
  local target
  for _=1,#leaves()do
    local _,s=leaves();local from=s.focused_pane_id
    prefix('n')
    await(function()
      local ls,now=leaves();if now.focused_pane_id==from then return false end
      for _,leaf in ipairs(ls)do if leaf.id==now.focused_pane_id then
        for _,w in ipairs(team)do if bound(leaf,w.id)then target=w end end
      end end
      return true
    end,'focus moves to the next split')
    if target then break end
  end
  assert(target,'a running worker has the focus');local before=#leaves()
  prefix('x')
  await(function()return screen():find('cancel worker',1,true)end,'closing a worker split asks first')
  write('y')
  await(function()return fleet:find(target.id).state=='stopped'end,'closing the split cancelled its worker')
  await(function()return #leaves()==before-1 and splits(target.id)==0 end,'and removed the split')
  for _,w in ipairs(team)do
    if w.id~=target.id then assert(fleet:find(w.id).capabilities.stop,'the other worker keeps running')end
  end
  -- a closed team pane is not reopened by the next roster change
  uv.sleep(300);for _=1,50 do uv.run('nowait')end
  assert(#leaves()==before-1 and splits(target.id)==0,'the cancelled worker stays closed')
  finished=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if fleet then fleet:close()end
if admin then admin:close()end
if daemon and not daemon.done then assert(uv.kill(daemon.pid,'sigterm'));daemon:wait()end
uv.run('nowait');assert(ok,why);assert(finished)
print('agent team: swarm rows under the parent, splits on spawn, closing a split cancels its worker')
return 0
