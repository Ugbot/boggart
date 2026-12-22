-- tests/studio_fleet_attach.lua -- Studio's embedded agent view joins the
-- local bmux server's Fleet (BMUX-162), against control.start in process:
--
--   * an agent view with no pane attaches over the server's own control
--     socket (/fleet/attach, lua/fleetjoin.lua control_door) and appears in
--     GET /fleet as provider "attached", with its pid, no terminal, and
--     prompt capability once its first state arrives, in a snapshot Fleet
--     clients accept
--   * a Fleet prompt is accepted by its bridge (lua/agentviewbridge.lua),
--     lands in the composer queue, and is submitted to the view when it is
--     idle; one sent while a turn runs waits in the queue until it ends
--   * a prompt is refused while the person has a draft; an approval the view
--     is waiting on shows as a request and a Fleet approve decides it; a
--     Fleet interrupt cancels the turn
--   * a sync without the attachment's lease is refused; detach takes the row
--     away at once
--   * BOGGART_BMUX_JOIN=0 or `bmux.join off` keeps it out (fleetjoin.enabled)
--
-- The view is a stand-in with the agent view's surface (input_text, busy,
-- pending, submit, run_slash, cancel, decide): the Studio frame loop is not
-- needed to prove the protocol, and studio/data/core/agentjoin.lua is only
-- the wiring that hands the live view to this same bridge.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local join=require 'fleetjoin';local Bridge=require 'agentviewbridge'
local dir=assert(uv.fs_mkdtemp('/tmp/t15-studio-attach-XXXXXX'));local socket=dir..'/sock'
local fails=0
local function ck(ok,msg)if not ok then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return ok end
local bridge
-- A deadline only bounds a failure: a passing run returns as soon as check
-- does, so the default is set for a loaded machine (ctest -j8 beside builds).
local function await(check,secs)
  local end_at=uv.hrtime()+(secs or 60)*1e9
  repeat
    uv.run('nowait');if bridge then bridge:poll()end
    local v=check();if v then return v end;uv.sleep(5)
  until uv.hrtime()>end_at
  return nil
end
local c
local function request(method,path,body)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end)
  return status,value or (why and why.response),why
end
local function attached()
  local s,page=request('GET','/fleet')
  local out={}
  if s==200 and type(page)=='table' then
    for _,r in ipairs(page.agents or {})do if r.provider=='attached'then out[#out+1]=r end end
  end
  return out,page
end

-- the agent view's surface, as studio/data/core/agentview.lua offers it
local view={busy=false,pending=nil,draft='',submitted={},slashes={},cancelled=0,decided={}}
function view:input_text()return self.draft end
function view:model()return 'stand-in-model'end
function view:submit(t)self.submitted[#self.submitted+1]=t;self.busy=true;return true end
function view:run_slash(t)self.slashes[#self.slashes+1]=t end
function view:cancel()self.cancelled=self.cancelled+1;self.busy=false end
function view:decide(d)self.decided[#self.decided+1]=d;if self.pending then self.pending.decision=d end end

bog.session=bog.session or {}
bog.session.id=bog.session.id or 41;bog.session.model=bog.session.model or 'stand-in-model'

local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  ck(control.panes,'the server has its pane service')
  -- The client's own 5 s deadline is for an interactive surface; here the
  -- server shares this loop, and on a loaded machine a GET /fleet that took
  -- longer came back as a timeout with no page, so every command went out
  -- with host_id=nil and was refused as an invalid envelope (BTEST-38).
  c=Native.new{socket=socket,timeout_ms=60000}
  ck(await(function()local _,page=attached();return page and page.host_id end),'GET /fleet answers with its host_id')

  -- ---- the view attaches with no pane ----
  local door=join.control_door{socket=socket}
  -- A sync the server took whose answer never came back (the client timed
  -- out on a loaded machine): armed below, the next answer that carries
  -- frames is swallowed and the channel sees a timeout instead.
  local drop_next
  local real_post=door.post
  door.post=function(path,body,cb)
    return real_post(path,body,function(why,status,dec)
      if drop_next and path==door.paths.sync and not why and dec and type(dec.frames)=='table' and #dec.frames>0 then
        drop_next=false;return cb({kind='timeout',message='control request deadline exceeded'},nil,nil)
      end
      return cb(why,status,dec)
    end)
  end
  local ch,cwhy
  join.connect(door,{name='Studio: test',cwd=uv.cwd()},function(got,w)ch,cwhy=got,w end,{sync_ms=50})
  await(function()return ch or cwhy end)
  if not ck(ch,'the attach is accepted ('..json.encode(cwhy or {})..')')then return end
  bridge=Bridge.new(view,ch)
  local row=await(function()
    local r=attached()[1]
    return r and r.state=='idle' and r.capabilities and r.capabilities.prompt and r
  end)
  if not ck(row,'the view appears in Fleet as an attached agent with prompt capability')then return end
  ck(row.source=='attached','its source is attached ('..tostring(row.source)..')')
  ck(row.terminal_id==nil,'it names no terminal: it runs in no pane')
  ck(row.pid==uv.os_getpid(),'it carries Studio\'s pid')
  ck(row.name=='Studio: test','its name ('..tostring(row.name)..')')
  ck(not row.capabilities.stop,'the server cannot stop the process')
  -- a Fleet client (Studio's, the cTUI's) accepts the row: a capability with
  -- no terminal needs the structured mark, or the whole snapshot is refused
  local _,snap=attached()
  local valid,vwhy=require('bmux.fleetsnapshot').validate(snap)
  ck(valid and row.structured==true,'Fleet clients accept the snapshot ('..json.encode(vwhy or {})..')')

  local seq=0
  local function command(action,extra)
    seq=seq+1
    -- the host_id comes from the same page as the row, never a stale read
    local rows,page=attached();local r=rows[1]
    if not r then return {refused='no attached row'}end
    local body={host_id=page.host_id,client_id='sfa',command_seq=seq,agent_id=r.id,generation=r.generation,action=action,
      input_revision=action=='prompt' and r.input_revision or nil}
    for k,v in pairs(extra or {})do body[k]=v end
    local s,sent=request('POST','/fleet/commands',body)
    if s~=200 or type(sent)~='table' or not sent.accepted then return {refused=s,body=sent} end
    local result=await(function()
      local x=attached()[1]
      return x and x.control_result and x.control_result.id==sent.command_id and x.control_result
    end)
    return result
  end

  -- ---- a Fleet prompt reaches the composer queue, then the view ----
  local res=command('prompt',{text='hello studio'})
  ck(res and res.accepted,'the bridge accepts the prompt ('..json.encode(res or {})..')')
  ck(await(function()return view.submitted[1]=='hello studio'end),'the queued prompt is submitted to the idle view')
  ck(await(function()local r=attached()[1];return r and r.state=='running'end),'the row shows the turn running')

  -- while the turn runs, a second prompt waits in the queue
  res=command('prompt',{text='after that'})
  ck(res and res.accepted,'a prompt during a turn is accepted ('..json.encode(res or {})..')')
  uv.sleep(100);await(function()return false end,0.2)
  ck(#view.submitted==1 and bridge.queue[1]=='after that','it waits in the composer queue while the view is busy')
  view.busy=false
  ck(await(function()return view.submitted[2]=='after that'end),'and goes in once the turn ends')
  view.busy=false

  -- an allowed git verb runs as a command, not as model text
  res=command('prompt',{text='/status'})
  ck(res and res.accepted and await(function()return view.slashes[1]=='/status'end),'/status runs through the view\'s command handler')

  -- ---- a lost sync answer: the server was slow, not gone (BTEST-38) ----
  -- The prompt's frame was in the answer that was lost; the sync goes again
  -- under its number and the server answers it with the same frames. Before,
  -- one timeout closed the channel and the view left Fleet for good.
  drop_next=true
  res=command('prompt',{text='through a lost answer'})
  ck(drop_next==false,'the answer carrying the prompt was lost')
  ck(res and res.accepted,'a prompt whose sync answer was lost still lands ('..json.encode(res or {})..')')
  ck(await(function()return view.submitted[3]=='through a lost answer'end),'and is submitted to the view')
  ck(not ch:state().closed,'the channel stays open')
  local entry=control.panes.service.entries[ch.agent_id]
  ck(entry and await(function()return entry.channel.received==ch:state().sent_frames end,5),
    'no frame the view sent was taken twice ('..tostring(entry and entry.channel.received)..' of '..tostring(ch:state().sent_frames)..')')
  view.busy=false

  -- ---- the person's draft wins ----
  view.draft='typing'
  ck(await(function()local r=attached()[1];return r and r.draft_bytes==6 end),'the draft shows')
  res=command('prompt',{text='must not land'})
  ck(res and not res.accepted,'a prompt is refused while there is a draft ('..json.encode(res or {})..')')
  view.draft=''
  await(function()local r=attached()[1];return r and r.draft_bytes==0 end)

  -- ---- an approval ----
  view.busy=true;view.pending={name='bash',summary='rm -rf build'}
  local req=await(function()local r=attached()[1];return r and r.state=='waiting_for_approval' and r.request end)
  ck(req and req.name=='bash','the waiting approval shows as a request ('..json.encode(req or {})..')')
  res=req and command('approve',{request_id=req.id,decision='approve'})
  ck(res and res.accepted and view.decided[1]=='approve','a Fleet approve decides it ('..json.encode(res or {})..')')
  view.pending=nil

  -- ---- an interrupt ----
  ck(await(function()local r=attached()[1];return r and r.capabilities.interrupt end),'interrupt is offered during a turn')
  res=command('interrupt')
  ck(res and res.accepted and view.cancelled==1,'a Fleet interrupt cancels the turn ('..json.encode(res or {})..')')

  -- ---- lease ----
  local s=request('POST','/fleet/attach/sync',{agent_id=attached()[1].id,lease='wrong',frames={}})
  ck(s==403,'a sync with the wrong lease is refused ('..tostring(s)..')')

  -- ---- detach ----
  local t0=uv.hrtime()
  bridge:close(false);bridge=nil
  ck(await(function()return #attached()==0 end,3),'detach takes the row away')
  ck((uv.hrtime()-t0)/1e9<=2.0,string.format('within 2 s (%.2f s)',(uv.hrtime()-t0)/1e9))

  -- ---- an attach answered after the wait still joins (BTEST-38) ----
  -- connect_wait bounds how long an agent blocks its start; on a loaded
  -- machine the server answered later than that and the agent never joined.
  -- the attach answer is held back until connect_wait has given up
  local held
  local slow={paths=door.paths,post=function(path,body,cb)
    return real_post(path,body,function(...)
      if path==door.paths.attach and held==false then held=table.pack(cb,...);return end
      return cb(...)
    end)
  end}
  held=false
  local late
  local got=join.connect_wait(slow,{name='Studio: late'},{sync_ms=50,late=function(lc)late=lc end},0.2)
  ck(got==nil,'connect_wait stops waiting at its deadline')
  ck(await(function()return held end,10),'the server answered the attach')
  if held then held[1](table.unpack(held,2,held.n))end
  ck(await(function()return late end,10),'the answer that comes later still hands over a channel')
  ck(await(function()for _,r in ipairs(attached())do if r.name=='Studio: late' then return true end end end,10),
    'and that agent is in Fleet')
  if late then late:close(false)end
  ck(await(function()return #attached()==0 end,10),'it leaves when it closes')

  -- ---- opting out ----
  uv.os_setenv('BOGGART_BMUX_JOIN','0')
  ck(not join.enabled(),'BOGGART_BMUX_JOIN=0 keeps the view out')
  uv.os_unsetenv('BOGGART_BMUX_JOIN')
  ck(join.enabled(),'joined by default')
end,debug.traceback)

if c then c:close()end
pcall(control.stop);uv.run('nowait')
if not ok then io.write('  ERROR: ',tostring(why),'\n');fails=fails+1 end
if fails>0 then io.write('FAIL studio_fleet_attach: ',fails,' check(s) failed (',dir,')\n');os.exit(1)end
os.execute("rm -rf '"..dir.."'")
print('studio_fleet_attach: the embedded agent view joins Fleet, takes prompts into its queue, approvals and interrupts, and leaves')
return 0
