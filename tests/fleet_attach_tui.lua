-- tests/fleet_attach_tui.lua -- a TUI started by hand in a server pane joins
-- that server's Fleet as an attached agent (BMUX-162, lua/tui/fleetattach.lua
-- and lua/manualfleet.lua), against control.start in process:
--
--   * a real TUI (tests/fixtures/agent_control_tui.lua: the actual cTUI with a
--     local stand-in model) run in a plain server terminal, with no agent
--     channel, appears in GET /fleet as provider "attached", source
--     "attached", with its pane's terminal, its pid and prompt capability
--   * a Fleet prompt reaches it: the command is accepted by the TUI's bridge
--     and its stand-in model answers on the pane's screen
--   * killed while its pane's shell lives on, it stops syncing and its row
--     leaves on the server's next sweep, not by the sync TTL; a closed pane
--     takes its row with it as well
--   * BOGGART_BMUX_JOIN=0 or `bmux.join off` keeps a TUI out of Fleet
--   * the pane socket refuses a sync without the attachment's lease
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local dir=assert(uv.fs_mkdtemp('/tmp/t15-fleet-attach-XXXXXX'));local socket=dir..'/sock'
local clients={}
local fails=0
local function ck(ok,msg)if not ok then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return ok end
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
-- A deadline only bounds a failure: a passing run returns as soon as check
-- does, so the default is set for a loaded machine (ctest -j8 beside builds).
local function await(check,secs)
  local end_at=uv.hrtime()+(secs or 60)*1e9
  repeat uv.run('nowait');local v=check();if v then return v end;uv.sleep(5)until uv.hrtime()>end_at
  return nil
end
-- The client's own 5 s deadline is for an interactive surface; here the
-- server shares this loop, and on a loaded machine a GET /fleet that took
-- longer came back as a timeout with no page, so the prompt went out with
-- host_id=nil and was refused as an invalid envelope (BTEST-38).
local function client()local c=Native.new{socket=socket,timeout_ms=60000};clients[#clients+1]=c;return c end
local function request(c,method,path,body)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end)
  return status,value or (why and why.response),why
end
local function attached(c)
  local s,page=request(c,'GET','/fleet')
  local out={}
  if s==200 and type(page)=='table' then
    for _,r in ipairs(page.agents or {})do if r.provider=='attached'then out[#out+1]=r end end
  end
  return out,page
end
local function close(c,t)return request(c,'POST','/terminals/'..t.id..'/close',{generation=t.generation})end
local function screen(c,tid)
  local s,v=request(c,'GET','/terminals/'..tid..'/screen')
  if s~=200 or type(v)~='table' then return '' end
  local out={}
  for _,row in ipairs(type(v.screen)=='table' and v.screen or {})do
    for _,cell in ipairs(row.cells or {})do if (cell.width or 1)>0 then out[#out+1]=cell.text or ''end end
    out[#out+1]='\n'
  end
  return table.concat(out)
end

local fixture=uv.cwd()..'/tests/fixtures/agent_control_tui.lua'
-- The departures below must come from the pane closing or the pid's death,
-- not from the sync TTL backstop. A 2 s wall bound stood in for that and
-- failed when a loaded machine stretched the sweep (BTEST-40); with the TTL
-- far past every wait here, a row that leaves at all left for the right reason.
require('manualfleet').ATTACH_TTL=3600
local home=dir..'/home';assert(uv.fs_mkdir(home,448))
local base_env={'HOME='..home,'BOGGART_HOME='..home..'/.boggart','TERM=xterm-256color'}
local function env(extra)local e={};for _,v in ipairs(base_env)do e[#e+1]=v end;for _,v in ipairs(extra or {})do e[#e+1]=v end;return e end

local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  ck(control.panes,'the server has a pane socket')
  local c=client()
  ck(await(function()local _,page=attached(c);return page and page.host_id end),'GET /fleet answers with its host_id')

  -- ---- a hand-started TUI joins ----
  local s,t=request(c,'POST','/terminals',{cmd=uv.exepath(),args={'--eval',fixture},cwd=uv.cwd(),env=env(),cols=100,rows=30})
  ck(s==201,'open a plain terminal running the TUI ('..tostring(s)..')')
  local row=await(function()
    local rows=attached(c);local r=rows[1]
    return r and r.state=='idle' and r.capabilities and r.capabilities.prompt and r
  end,20)
  if not ck(row,'the TUI appears in Fleet as an attached agent with prompt capability')then return end
  ck(row.source=='attached','its source is attached ('..tostring(row.source)..')')
  ck(row.terminal_id==t.id,'it names its pane\'s terminal')
  ck(math.tointeger(row.pid) and row.pid>0,'it carries its pid')
  ck(not row.capabilities.stop,'the server cannot stop a process it does not own')

  -- ---- a Fleet prompt reaches its composer ----
  local _,page=attached(c)
  local cs,sent=request(c,'POST','/fleet/commands',{host_id=page and page.host_id,client_id='fa',command_seq=1,agent_id=row.id,
    generation=row.generation,action='prompt',text='hello attached',input_revision=row.input_revision})
  ck(cs==200 and type(sent)=='table' and sent.accepted,'the prompt is accepted ('..tostring(cs)..' '..json.encode(sent or {})..')')
  local result=await(function()
    local r=attached(c)[1]
    return r and r.control_result and sent and r.control_result.id==sent.command_id and r.control_result
  end,10)
  ck(result and result.accepted,'the TUI\'s bridge accepted it ('..json.encode(result or {})..')')
  ck(await(function()return screen(c,t.id):find('FIXTURE_ANSWER:hello attached',1,true)end,15),
    'the TUI ran it: its model answered on the pane ['..screen(c,t.id):gsub('%s+',' '):sub(1,400)..']')
  ck(await(function()local r=attached(c)[1];return r and r.state=='idle'end,10),'it is idle again')

  -- ---- a sync without the lease is refused ----
  local panes=control.panes
  local pane_id,pane_tok
  for id,p in pairs(panes.service.panes)do if p.terminal and p.terminal.id==t.id then pane_id,pane_tok=id,p.token end end
  local code=panes.service:handle{authenticated=true,remote='unix',method='POST',path='/bmux/agents/sync',
    body=json.encode{pane=pane_id,pane_token=pane_tok,agent_id=row.id,lease='wrong',frames={}}}
  ck(code==403,'a sync with the wrong lease is refused ('..tostring(code)..')')

  -- ---- a closed pane takes its row ----
  local t0=uv.hrtime()
  close(c,t)
  ck(await(function()return #attached(c)==0 end,60),'the row leaves when its pane closes')
  print(string.format('fleet_attach_tui: closed pane row left in %.2f s',(uv.hrtime()-t0)/1e9))

  -- ---- killed under a living shell: the sync stops, the row leaves ----
  s,t=request(c,'POST','/terminals',{cmd='/bin/sh',args={'-c',q(uv.exepath())..' --eval '..q(fixture)..'; sleep 60'},
    cwd=uv.cwd(),env=env(),cols=100,rows=30})
  ck(s==201,'open a shell pane running the TUI')
  row=await(function()local r=attached(c)[1];return r and r.state=='idle' and r end,20)
  if ck(row and row.pid,'the second TUI joins')then
    t0=uv.hrtime()
    uv.kill(row.pid,'sigkill')
    ck(await(function()return #attached(c)==0 end,60),'the row of a killed TUI leaves')
    print(string.format('fleet_attach_tui: killed TUI row left in %.2f s',(uv.hrtime()-t0)/1e9))
  end
  close(c,t)

  -- ---- opting out ----
  s,t=request(c,'POST','/terminals',{cmd=uv.exepath(),args={'--eval',fixture},cwd=uv.cwd(),
    env=env{'BOGGART_BMUX_JOIN=0'},cols=100,rows=30})
  ck(s==201,'open a TUI with BOGGART_BMUX_JOIN=0')
  ck(await(function()return screen(c,t.id):find('%S')end,15),'it started')
  uv.sleep(1500)
  ck(#attached(c)==0,'BOGGART_BMUX_JOIN=0 keeps it out of Fleet')
  close(c,t)

  local cfg=io.popen('env HOME='..q(home)..' BOGGART_HOME='..q(home..'/.boggart')..' '..q(uv.exepath())
    ..' config set bmux.join off 2>&1');local cout=cfg:read('a');cfg:close()
  s,t=request(c,'POST','/terminals',{cmd=uv.exepath(),args={'--eval',fixture},cwd=uv.cwd(),env=env(),cols=100,rows=30})
  ck(s==201,'open a TUI with bmux.join off')
  ck(await(function()return screen(c,t.id):find('%S')end,15),'it started')
  uv.sleep(1500)
  ck(#attached(c)==0,'bmux.join off keeps it out of Fleet ['..cout:gsub('%s+',' ')..']')
  close(c,t)
end,debug.traceback)

for _,c in ipairs(clients)do c:close()end
pcall(control.stop);uv.run('nowait')
if not ok then io.write('  ERROR: ',tostring(why),'\n');fails=fails+1 end
if fails>0 then io.write('FAIL fleet_attach_tui: ',fails,' check(s) failed (',dir,')\n');os.exit(1)end
os.execute('rm -rf '..q(dir))
print('fleet_attach_tui: an attached TUI joins Fleet, takes a prompt, leaves on exit, and stays out when asked')
return 0
