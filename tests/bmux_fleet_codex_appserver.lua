-- bmux_fleet_codex_appserver: a structured Codex row driven over
-- `codex app-server` JSON-RPC (BMUX-334, BOGGART_CODEX_PROTOCOL=app-server)
-- answers Codex's approval requests from Fleet. The stand-in CLI
-- (tests/fixtures/foreign/stub.py) speaks the protocol and logs what it
-- receives to $FOREIGN_STUB_LOG; HOME is the test's own.
--   * the row starts one `codex app-server` (no other argv), initializes it
--     and starts a thread with the row's cwd, sandbox and approvalPolicy
--     on-request; the thread id is the row's provider session
--   * a prompt is a turn/start on that thread; its tokens are priced
--   * a command approval and a file-change approval each become the row's
--     request and an inbox item (the edit with its diff); allow from POST
--     /approvals/:id reaches codex as accept, reject from a Fleet approve
--     command as decline, and the turn carries on
--   * interrupt is offered once codex has named the turn, and is
--     turn/interrupt, not a signal: the server stays up
--   * stop, then resume: the same row comes back on thread/resume of its
--     thread, and its spend carries on
if package.config:sub(1,1)=='\\'then return 0 end
assert(os.getenv('BOGGART_CODEX_PROTOCOL')=='app-server','run with BOGGART_CODEX_PROTOCOL=app-server')
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local log=assert(os.getenv('FOREIGN_STUB_LOG'),'FOREIGN_STUB_LOG must be set')
local stubs=assert(uv.fs_realpath('tests/fixtures/foreign'))
local dir=assert(uv.fs_mkdtemp('/tmp/t15-s8-codexas-XXXXXX'));local socket=dir..'/sock'
local work=dir..'/work';assert(uv.fs_mkdir(work,448))
local f=io.open(log,'w');if f then f:close()end
local clients={}
-- The client's own 5 s deadline is for an interactive surface. Here the
-- server shares this loop (and its children this machine): under ctest -j8
-- beside builds a stall past 5 s came back as "control request deadline
-- exceeded" (BTEST-38). Deadlines only bound a failure; a pass is no slower.
local function await(check,label)
  local end_at=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return true end;uv.sleep(5)until uv.hrtime()>end_at
  error((label or 'deadline'))
end
local function client()local c=Native.new{socket=socket,timeout_ms=60000};clients[#clients+1]=c;return c end
local function request(c,method,path,body,wanted)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end,path)
  assert(status==(wanted or 200),path..': HTTP '..tostring(status)..' wanted '..tostring(wanted or 200)..': '..tostring(why and why.message))
  return value,why
end
local function lines()
  local out={};local fh=io.open(log,'r');if not fh then return out end
  for l in fh:lines()do local ok,v=pcall(json.decode,l);if ok then out[#out+1]=v end end
  fh:close();return out
end
local function rpcs(method)
  local out={};for _,l in ipairs(lines())do if l.rpc==method then out[#out+1]=l end end;return out
end
local function approvals()
  local out={};for _,l in ipairs(lines())do if l.approval~=nil or l.error~=nil and l.method then out[#out+1]=l end end;return out
end
local function find(id)
  for _,r in ipairs(control.fleet:snapshot().agents)do if r.id==id then return r end end
end
local function near(a,b)return type(a)=='number'and math.abs(a-b)<1e-9 end
local seq=0
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  local c=client();local page=request(c,'GET','/fleet');local host=page.host_id
  local function command(rec,action,extra,wanted)
    seq=seq+1
    local b={host_id=host,client_id='cx',command_seq=seq,agent_id=rec.id,generation=rec.generation,action=action}
    for k,v in pairs(extra or {})do b[k]=v end
    return request(c,'POST','/fleet/commands',b,wanted)
  end
  seq=seq+1
  local L=request(c,'POST','/fleet/launch',{host_id=host,client_id='cx',command_seq=seq,provider='codex',structured=true,
    cwd=work,mode='edit',cmd=stubs..'/codex'})
  local id=L.agent_id
  await(function()local r=find(id);return r and r.provider_session and r.capabilities.prompt end,'the thread starts')
  local row=find(id)
  assert(row.provider_session:match('^thread%-%d+$'),'the thread id is the session: '..tostring(row.provider_session))
  assert(row.capabilities.approve==false and row.capabilities.interrupt==false,'nothing to approve or interrupt yet')
  local started=lines()[1]
  assert(started.tool=='codex'and #started.argv==1 and started.argv[1]=='app-server','one app-server, no other argv: '..json.encode(started.argv))
  assert(#rpcs('initialize')==1 and rpcs('initialize')[1].params.clientInfo.name=='boggart','initialize names the client')
  local ts=rpcs('thread/start')[1]
  assert(ts and ts.params.cwd==work and ts.params.sandbox=='workspace-write'and ts.params.approvalPolicy=='on-request',
    'thread/start carries cwd, sandbox, on-request: '..json.encode(ts and ts.params))

  -- a plain turn, priced
  command(row,'prompt',{text='hello app-server',input_revision=row.input_revision})
  await(function()local r=find(id);return r and r.input_revision==1 and r.state=='idle'and r.capabilities.prompt end,'turn one ends')
  local turn=rpcs('turn/start')[1]
  assert(turn.params.threadId==row.provider_session and turn.params.input[1].text=='hello app-server','turn/start on the thread')
  local pin,pout=bog.api.price_known(nil)
  local per=(30*pin+9*pout)/1e6
  assert(near(find(id).cost_usd,per),'one turn priced: '..tostring(find(id).cost_usd))

  -- a command approval, allowed from the inbox
  row=find(id)
  command(row,'prompt',{text='ASKCMD make test',input_revision=row.input_revision})
  await(function()local r=find(id);return r and type(r.request)=='table'and r.capabilities.approve end,'the command ask reaches the row')
  row=find(id)
  assert(row.state=='waiting_for_approval'and row.request.name=='command'and row.request.summary=='make test',
    'the ask names the command: '..json.encode(row.request))
  local inbox=request(c,'GET','/approvals').approvals
  assert(#inbox==1 and inbox[1].agent_id==id,'one inbox item: '..json.encode(inbox))
  request(c,'POST','/approvals/'..inbox[1].id:gsub(':','%%3A'),{decision='allow'})
  await(function()return #approvals()==1 end,'the allow reaches codex')
  local a1=approvals()[1]
  assert(a1.method=='item/commandExecution/requestApproval'and a1.approval.decision=='accept','allow -> accept: '..json.encode(a1))
  await(function()local r=find(id);return r and r.state=='idle'and not r.request and r.capabilities.prompt end,'the turn carries on and ends')

  -- a file-change approval with its diff, rejected from Fleet
  row=find(id)
  command(row,'prompt',{text='ASKEDIT a.txt',input_revision=row.input_revision})
  await(function()local r=find(id);return r and type(r.request)=='table'and r.capabilities.approve end,'the edit ask reaches the row')
  row=find(id)
  assert(row.request.name=='Edit'and row.request.summary=='a.txt','the ask names the file: '..json.encode(row.request))
  inbox=request(c,'GET','/approvals').approvals
  local d=inbox[1].diff
  assert(d and d.path=='a.txt'and d.added==1 and d.removed==1,'the item carries the diff: '..json.encode(d))
  assert(d.hunk[1][1]=='-'and d.hunk[1][2]=='two'and d.hunk[2][1]=='+'and d.hunk[2][2]=='TWO','diff rows: '..json.encode(d.hunk))
  command(row,'approve',{request_id='nope',decision='approve'},409)
  command(row,'approve',{request_id=row.request.id,decision='reject'})
  await(function()return #approvals()==2 end,'the reject reaches codex')
  assert(approvals()[2].approval.decision=='decline','reject -> decline: '..json.encode(approvals()[2]))
  await(function()local r=find(id);return r and r.state=='idle'and not r.request and r.capabilities.prompt end,'the second turn ends')
  assert(#request(c,'GET','/approvals').approvals==0,'the inbox is empty')

  -- interrupt is turn/interrupt; the server stays up
  row=find(id)
  command(row,'prompt',{text='SLOW LATEID one',input_revision=row.input_revision})
  -- before codex names the turn there is nothing turn/interrupt can name, so
  -- it is not offered; it once was, and then refused with a 409
  await(function()for _,l in ipairs(lines())do if l.prompt=='SLOW LATEID one'then return true end end end,'codex has the prompt')
  row=find(id)
  assert(row.state=='running'and row.capabilities.interrupt==false and row.capabilities.prompt==false,
    'no interrupt before the turn has an id: '..json.encode(row.capabilities))
  local go=assert(io.open(work..'/lateid.go','w'));go:close()
  await(function()local r=find(id);return r and r.capabilities.interrupt end,'interrupt offered while a turn runs')
  command(find(id),'interrupt')
  await(function()return #rpcs('turn/interrupt')==1 end,'turn/interrupt reaches codex')
  local ti=rpcs('turn/interrupt')[1].params
  assert(ti.threadId==row.provider_session and ti.turnId=='turn-4','interrupt names the turn: '..json.encode(ti))
  await(function()local r=find(id);return r and r.state=='idle'and r.capabilities.prompt end,'the interrupted turn ends')
  for _,l in ipairs(lines())do assert(l.signal==nil,'no signal was sent')end
  local spent=find(id).cost_usd
  assert(near(spent,3*per),'three priced turns: '..tostring(spent))

  -- stop, then resume on the same thread
  local session=find(id).provider_session
  command(find(id),'stop')
  await(function()local r=find(id);return r and r.state=='stopped'and r.capabilities.resume end,'stop ends the row, resumable')
  command(find(id),'resume')
  await(function()local r=find(id);return r and r.capabilities.prompt and r.state=='idle'end,'the row resumes')
  local tr=rpcs('thread/resume')[1]
  assert(tr and tr.params.threadId==session and tr.params.sandbox=='workspace-write','thread/resume of its thread: '..json.encode(tr and tr.params))
  assert(find(id).provider_session==session,'same session after resume')
  row=find(id)
  command(row,'prompt',{text='after resume',input_revision=row.input_revision})
  await(function()for _,l in ipairs(lines())do if l.prompt=='after resume'then return true end end end,'the prompt reaches the resumed thread')
  await(function()local r=find(id);return r and r.state=='idle'and near(r.cost_usd,4*per)end,
    'the resumed spend carries on, not the thread total: '..tostring(find(id).cost_usd))
  command(find(id),'stop')

  for _,l in ipairs(lines())do for _,arg in ipairs(l.argv or {})do
    assert(not arg:find('dangerously',1,true)and not arg:find('danger-full-access',1,true),'no bypass flag: '..arg)
  end end
  for _,l in ipairs(rpcs('thread/start'))do assert(l.params.sandbox~='danger-full-access'and l.params.approvalPolicy~='never','no bypass policy')end
end,debug.traceback)
for _,cl in ipairs(clients)do pcall(cl.close,cl)end
pcall(control.stop);uv.run('nowait')
local deadline=uv.hrtime()+5e9
repeat uv.run('nowait');uv.sleep(20)
  local alive=false
  for _,l in ipairs(lines())do if l.pid and l.argv and os.execute('kill -0 '..math.tointeger(l.pid)..' 2>/dev/null')==true then alive=true end end
until not alive or uv.hrtime()>deadline
for _,l in ipairs(lines())do
  if l.pid and l.argv and os.execute('kill -0 '..math.tointeger(l.pid)..' 2>/dev/null')==true then
    io.stderr:write('stub ',math.tointeger(l.pid),' outlived the test\n');os.execute('kill -9 -'..math.tointeger(l.pid)..' 2>/dev/null');ok=false
  end
end
if not ok then io.stderr:write(tostring(why),'\n');os.exit(1)end
print('bmux_fleet_codex_appserver ok')
