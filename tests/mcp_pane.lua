-- mcp_pane: an MCP client in a server pane uses the serve's code mode
-- (BBONE-176). A real `boggart serve` launches a stand-in for Claude Code; the
-- stand-in starts the MCP server its --mcp-config names, as the real one would.
--   * the launch arguments name a program and no secret, for claude and codex,
--     and nothing is added to literal arguments, another program or a sandbox
--   * a program runs on the serve, in the directory the client was started in,
--     is listed by GET /runs, and its gated call waits in the approval inbox
--   * a pane's token is of scope "code": POST /mcp/code and nothing else; each
--     client has its own; the store keeps a hash in a 0600 file and the secret
--     is in no file under the home
--   * it ends when its client leaves, when it is revoked and when its pane
--     closes, and the runs it started end with it; a dead or wrong token on a
--     unix socket is a 401, not the owner
--   * with the Claude Code plugin as well, whose launcher starts the same server,
--     a client lists the tools once: the plugin's lists none beside the pane's own
--     entry, and all of them where there is no such entry
--   * over TCP the same, and outside a pane --pane changes nothing
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json';local util=require 'util'
local transport=require 'terminal.transport';local Agents=require 'bmux.agents'
local exe=uv.exepath()
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local PLAN={'mcp','--code-mode','--pane'}

-- ---- what a launch adds --------------------------------------------------------
do
  local a=Agents.argv({provider='claude',cmd='claude'},nil,'/opt/b/boggart')
  assert(#a==2 and a[1]=='--mcp-config')
  local s=json.decode(a[2]).mcpServers['boggart-code']
  assert(s.command=='/opt/b/boggart'and table.concat(s.args,' ')==table.concat(PLAN,' ')and s.env==nil)
  a=table.concat(Agents.argv({provider='codex',cmd='/usr/local/bin/codex'},nil,'/opt/b/boggart'),'\n')
  assert(a:find('mcp_servers.boggart-code.command="/opt/b/boggart"',1,true)and a:find('env_vars=["BOGGART_SOCKET",',1,true),a)
  local none={{provider='claude',cmd='/bin/sh'},{provider='custom',cmd='claude'},{provider='claude',cmd='claude',sandbox={}}}
  for _,b in ipairs(none)do assert(#Agents.argv(b,nil,'/opt/b/boggart')==0)end
  assert(#Agents.argv({provider='claude',cmd='claude'},nil,'/opt/b/studio')==0,'only a boggart can be named')
  assert(Agents.argv({provider='claude',cmd='claude',args={'-p'}},nil,'/opt/b/boggart')[1]=='-p','literal arguments win')
end
-- a pane in the OS jail gets no token
do
  local host=require('bmux.codetokens').new{jailed=function()return true end}
  local got,status=host:grant({id='t',cwd='/'});assert(got==nil and status==403)
end

local dir=assert(uv.fs_realpath(dofile('tests/scratch_guard.lua').dir('mcp-pane')))
local daemon,cleanup=nil,{}
local function await(check,label)
  local deadline=uv.hrtime()+60e9
  repeat uv.run('nowait');local v=check();if v then return v end;uv.sleep(10)until uv.hrtime()>deadline
  error('deadline: '..label)
end
local function call(to,method,path,body,token)
  local done,why,raw,status=false,nil,nil,nil
  transport.request({socket=to.socket,tcp=to.tcp,token=token or to.token,method=method,path=path,
    body=body and json.encode(body),timeout_ms=45000},function(w,b,s)done,why,raw,status=true,w,b,s end)
  await(function()return done end,method..' '..path)
  local ok,v=pcall(json.decode,raw or'')
  return status,ok and v or raw,why
end
local function rpc(id,name,args)return {jsonrpc='2.0',id=id,method='tools/call',params={name=name,arguments=args}}end

local function start(name,tcp)
  local s={home=dir..'/'..name..'/.boggart',work=dir..'/'..name..'/work',root=dir..'/'..name}
  assert(uv.fs_mkdir(s.root,448));assert(uv.fs_mkdir(s.home,448));assert(uv.fs_mkdir(s.work,448));assert(uv.fs_mkdir(s.root..'/elsewhere',448))
  assert(util.write_file(s.work..'/here.txt','the pane\'s file\n'))
  local listen=tcp and'--port 0'or'--socket '..q(s.root..'/sock')
  daemon=proc.start('cd '..q(s.root..'/elsewhere')..' && exec env -u BOGGART_HEADLESS_POLICY -u BOGGART_SERVE_TOKEN HOME='..q(s.root)
    ..' BOGGART_HOME='..q(s.home)..' '..q(exe)..' serve '..listen,240)
  if tcp then
    local port=await(function()
      for _,n in ipairs(sys.stat(s.home..'/serve')=='dir'and sys.listdir(s.home..'/serve')or{})do
        local p=n:match('^(%d+)%.token$');if p and (util.read_file(s.home..'/serve/'..n)or''):find('\n')then return p end
      end
    end,'serve on a port')
    s.to={tcp={host='127.0.0.1',port=math.tointeger(tonumber(port))},token=util.read_file(s.home..'/serve/'..port..'.token'):match('%S+')}
  else
    await(function()local i=uv.fs_lstat(s.root..'/sock');return i and i.type=='socket'and i.mode&63==0 end,'serve socket')
    s.to={socket=s.root..'/sock'}
  end
  s.seq=0
  return s
end
local function finish(s)
  uv.kill(daemon.pid,'sigterm');daemon:wait();daemon=nil
end
local function tokens(s)
  local out={}
  for _,r in ipairs((json.decode(util.read_file(s.home..'/serve/tokens.json')or'{"tokens":[]}')or{}).tokens or{})do
    if r.scope=='code'then out[#out+1]=r end
  end
  return out
end

-- a stand-in client in a new pane: it writes down its arguments and its
-- environment, then starts the MCP server it was told to, on a pipe we hold
local serial=0
local function agent(s)
  serial=serial+1
  local base=s.root..'/a'..serial;local c={base=base,n=0}
  assert(uv.fs_mkdir(base,448))
  assert(util.write_file(base..'/claude','#!/bin/sh\nprintf "%s\\n" "$@" > '..q(base..'/argv')..'\nenv > '..q(base..'/env')
    ..'\nwhile [ ! -e '..q(base..'/go')..' ]; do sleep 0.05; done\n. '..q(base..'/go')..'\nexec sleep 600\n'))
  assert(uv.fs_chmod(base..'/claude',448))
  assert(proc.run('mkfifo '..q(base..'/in'),20).code==0)
  local _,fleet=call(s.to,'GET','/fleet');s.seq=s.seq+1
  local status,r=call(s.to,'POST','/fleet/launch',{host_id=fleet.host_id,client_id='t',command_seq=s.seq,provider='claude',cmd=base..'/claude',cwd=s.work})
  assert(status==200,json.encode(r));c.terminal,c.generation=r.terminal_id,r.terminal_generation
  c.argv=await(function()return sys.stat(base..'/env')=='file'and util.read_file(base..'/argv')end,'the client started')
  await(function()return (util.read_file(base..'/env')or''):find('BOGGART_PANE_TOKEN=%x')and (util.read_file(base..'/env')or''):find('BOGGART_SERVE_[SU]')end,'its pane')
  c.env={};for k,v in util.read_file(base..'/env'):gmatch('([%w_]+)=([^\n]*)')do c.env[k]=v end
  local server=json.decode(c.argv:match('^%-%-mcp%-config\n(.*)\n$')).mcpServers['boggart-code']
  assert(server.command==exe and table.concat(server.args,' ')==table.concat(PLAN,' '))
  local words={q(server.command)};for _,a in ipairs(server.args)do words[#words+1]=q(a)end
  c.fd=assert(uv.fs_open(base..'/in','r+',0))
  assert(util.write_file(base..'/go.tmp','cat '..q(base..'/in')..' | '..table.concat(words,' ')..' > '..q(base..'/out')..' 2> '..q(base..'/err')..'\n'))
  assert(os.rename(base..'/go.tmp',base..'/go'))
  function c:send(m)assert(uv.fs_write(self.fd,json.encode(m)..'\n'))end
  function c:answer(id)
    return await(function()
      for line in (util.read_file(base..'/out')or''):gmatch('([^\n]+)\n')do local m=json.decode(line);if m.id==id then return m end end
    end,'an answer to '..id..'; stderr: '..(util.read_file(base..'/err')or''))
  end
  function c:tool(name,args)
    self.n=self.n+1;self:send(rpc(self.n,name,args));local m=self:answer(self.n)
    return m.result and m.result.structuredContent,m
  end
  function c:hello()
    self.n=self.n+1
    self:send{jsonrpc='2.0',id=self.n,method='initialize',params={protocolVersion='2025-06-18',capabilities={}}}
    self:send{jsonrpc='2.0',method='notifications/initialized'}
    self:send{jsonrpc='2.0',id=self.n+1,method='tools/list',params={}}
    assert(self:answer(self.n).result.serverInfo);self.n=self.n+1
    local names={};for _,t in ipairs(self:answer(self.n).result.tools)do names[#names+1]=t.name end;table.sort(names)
    assert(table.concat(names,',')=='cancel,end_task,exec,show_required_actions,wait',table.concat(names,','))
  end
  function c:leave()if self.fd then uv.fs_close(self.fd);self.fd=nil end end
  return c
end
-- the pane socket, as the client in that pane reaches it
local function pane_call(c,path,body)
  body.pane=body.pane or c.env.BOGGART_PANE_ID;body.pane_token=body.pane_token or c.env.BOGGART_PANE_TOKEN
  return call({socket=c.env.BOGGART_SOCKET},'POST',path,body)
end
local SPIN='while true do json.encode({1}) end'
-- the tools the plugin's launcher lists to a client launched with `args`, and to
-- one that client starts in its pane
local function plugin_tools(s,args)
  serial=serial+1
  local base=s.root..'/p'..serial;assert(uv.fs_mkdir(base,448))
  assert(util.write_file(base..'/lines',json.encode{jsonrpc='2.0',id=1,method='initialize',params={protocolVersion='2025-06-18',capabilities={}}}..'\n'
    ..json.encode{jsonrpc='2.0',id=2,method='tools/list',params={}}..'\n'))
  local run='cat '..q(base..'/lines')..' | BOGGART_BIN='..q(exe)..' /bin/sh '..q(uv.cwd()..'/editors/claude-code/bin/boggart-mcp')..' --code-mode > '
  assert(util.write_file(base..'/claude','#!/bin/sh\n'..run..q(base..'/own')..'\n/bin/sh -c '..q(run..q(base..'/nested')..'; :')..'\n: > '..q(base..'/done')..'\nexec sleep 600\n'))
  assert(uv.fs_chmod(base..'/claude',448))
  local _,fleet=call(s.to,'GET','/fleet');s.seq=s.seq+1
  local status,r=call(s.to,'POST','/fleet/launch',{host_id=fleet.host_id,client_id='t',command_seq=s.seq,provider='claude',cmd=base..'/claude',cwd=s.work,args=args})
  assert(status==200,json.encode(r))
  await(function()return sys.stat(base..'/done')=='file'end,'both servers answered')
  local function count(name)
    for line in util.read_file(base..'/'..name):gmatch('[^\n]+')do local m=json.decode(line);if m.id==2 then return #m.result.tools end end
  end
  return count('own'),count('nested')
end

local ok,why=xpcall(function()
  local s=start('one')
  assert(#tokens(s)==0)
  local a=agent(s);assert(#tokens(s)==0,'a pane has no token until a client asks')
  a:hello()
  local list=tokens(s);assert(#list==1 and list[1].hash and list[1].pane==a.terminal,json.encode(list))
  assert(uv.fs_stat(s.home..'/serve/tokens.json').mode&511==384,'the store is 0600')
  -- where it runs, and whose it is
  local run=a:tool('exec',{program="return tools.call('read',{path='here.txt'})",intent='read a file',wait_ms=30000})
  assert(run.status=='done'and run.output:find("the pane's file",1,true),json.encode(run))
  local _,runs=call(s.to,'GET','/runs');assert(#runs.runs==1 and runs.runs[1].run_id==run.run_id and runs.runs[1].caller_token==list[1].id)
  run=a:tool('exec',{program="return sys.read('here.txt') .. table.concat(sys.listdir('.'), ',') .. tools.call('list',{}) .. sys.cwd()",intent='primitives',wait_ms=30000})
  assert(run.status=='done'and run.output:find("the pane's file\nhere.txt",1,true)and run.output:sub(-#s.work)==s.work,json.encode(run))
  run=a:tool('exec',{program="return tools.call('write',{path='made.txt',content='hi'})",intent='write a file',wait_ms=30000})
  assert(run.status=='running'and #run.approvals==1,json.encode(run))
  local _,inbox=call(s.to,'GET','/approvals');assert(#inbox.approvals==1 and inbox.approvals[1].id==run.approvals[1].id)
  call(s.to,'POST','/approvals/'..run.approvals[1].id:gsub(':','%%3A'),{decision='allow'})
  run=a:tool('wait',{run_id=run.run_id,wait_ms=30000});assert(run.status=='done',json.encode(run))
  assert(util.read_file(s.work..'/made.txt')=='hi','in the pane\'s directory')
  -- a write outside it says so
  run=a:tool('exec',{program="return tools.call('read',{path='../elsewhere'})",intent='look elsewhere',wait_ms=30000})
  assert(run.status=='running'and #run.approvals==1,'reading outside the pane\'s directory asks: '..json.encode(run))
  a:tool('cancel',{run_id=run.run_id})

  -- what the token can do. This asks the way the client did, to see one.
  local status,mine=pane_call(a,'/bmux/code-token',{cwd=s.work})
  assert(status==200 and #mine.token>=32 and #tokens(s)==2 and mine.id~=list[1].id,'each client has its own')
  assert(call(s.to,'POST','/mcp/code',{jsonrpc='2.0',id=1,method='tools/list'},mine.token)==200)
  for _,r in ipairs{{'GET','/runs'},{'GET','/threads'},{'GET','/approvals'},{'POST','/approvals/x',{decision='allow'}},{'POST','/mcp',{}},{'POST','/terminals',{}},{'POST','/cancel',{}}}do
    assert(call(s.to,r[1],r[2],r[3],mine.token)==403,r[2]..' is not a pane token\'s')
  end
  assert(call(s.to,'GET','/runs',nil,'0123456789abcdef')==401,'a wrong token on a socket is not the owner')
  assert(call(s.to,'GET','/runs')==200,'and the owner needs none')
  assert(pane_call(a,'/bmux/code-token',{pane_token='wrong'})==403)
  assert(pane_call(a,'/bmux/code-token',{cwd='relative'})==400)
  local found=proc.run('find '..q(s.root)..' -type f -exec grep -lF '..q(mine.token)..' {} +',60)
  assert(found.out=='','the secret is in a file: '..found.out)
  local listed=proc.run('env HOME='..q(s.root)..' BOGGART_HOME='..q(s.home)..' '..q(exe)..' serve tokens list --json',60)
  assert(listed.out:find(mine.id,1,true)and not listed.out:find(mine.token,1,true))
  -- a client that leaves
  assert(select(2,pane_call(a,'/bmux/code-token/end',{id='tok_0'})).ended==false)
  assert(select(2,pane_call(a,'/bmux/code-token/end',{id=mine.id})).ended==true)
  assert(call(s.to,'POST','/mcp/code',{jsonrpc='2.0',id=1,method='tools/list'},mine.token)==401)
  a:send(rpc(900,'exec',{program=SPIN,intent='left going',wait_ms=0}));local spin=a:answer(900).result.structuredContent
  assert(spin.status=='running');a:leave()
  await(function()return #tokens(s)==0 end,'the client left, and its token went')
  local function stopped(id)
    return await(function()local _,r=call(s.to,'GET','/runs/'..id);return r.run.status~='running'and r.run end,'its run ends')
  end
  assert(stopped(spin.run_id).status=='cancelled')

  -- a pane that closes under its client, and a person who revokes
  local b=agent(s);b:hello()
  local d=agent(s);d:hello();assert(#tokens(s)==2)
  spin=b:tool('exec',{program=SPIN,intent='still going',wait_ms=0})
  uv.kill(await(function()
    local _,f=call(s.to,'GET','/fleet');for _,r in ipairs(f.agents)do if r.terminal_id==b.terminal then return r.pid end end
  end,'its pid'),'sigkill')
  await(function()return #tokens(s)==1 end,'the pane closed, and its token went')
  assert(stopped(spin.run_id).status=='cancelled')
  assert(proc.run('env HOME='..q(s.root)..' BOGGART_HOME='..q(s.home)..' '..q(exe)..' serve tokens rm '..tokens(s)[1].id,60).code==0)
  local _,refused=d:tool('exec',{program='return 1',intent='after it was revoked'})
  assert(refused.error and refused.error.message:find('revoked',1,true),json.encode(refused))
  b:leave();d:leave()

  -- the plugin beside the pane's own entry, and without it
  local own,nested=plugin_tools(s)
  assert(own==0,'the plugin lists the tools a second time: '..tostring(own))
  assert(nested==5,'a client started in the pane by hand has only the plugin: '..tostring(nested))
  own=plugin_tools(s,{'-p'});assert(own==5,'and so has one launched with arguments of its own: '..tostring(own))
  await(function()return #tokens(s)==0 end,'their tokens went')
  finish(s)
  assert(#tokens(s)==0,'none is left when the serve has ended')

  local t=start('two',true);local e=agent(t);e:hello()
  run=e:tool('exec',{program='return 6*7',intent='over a port',wait_ms=30000});assert(run.status=='done'and run.output:find('42',1,true))
  assert(not util.read_file(e.base..'/env'):find(t.to.token,1,true),'the serve\'s own token is not in the pane')
  -- a serve that is killed leaves its token in the store; nothing takes it
  uv.kill(daemon.pid,'sigkill');daemon:wait();daemon=nil;e:leave()
  local left=tokens(t);assert(#left==1)
  require('servetokens').set_dir(t.home..'/serve')
  local secret=assert(require('servetokens').mint('code','x',{serve='another serve'}))
  assert(require('servetokens').verify(secret)==nil,'a token of another serve process is not accepted')
  secret=assert(require('servetokens').mint('code','x',{serve=require('perm').process_tag()}))
  assert(select(2,require('servetokens').verify(secret))=='code')

  -- outside a pane
  assert(util.write_file(dir..'/lines',json.encode{jsonrpc='2.0',id=1,method='initialize',params={protocolVersion='2025-06-18'}}..'\n'
    ..json.encode(rpc(2,'exec',{program='return 6*7',intent='here',wait_ms=30000}))..'\n'))
  local out=proc.run('env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN HOME='..q(dir)..' BOGGART_HOME='..q(dir..'/h')
    ..' '..q(exe)..' mcp --code-mode --pane < '..q(dir..'/lines'),60)
  assert(out.code==0 and out.out:find('42',1,true),out.out)
  assert(proc.run(q(exe)..' mcp --pane < /dev/null',60).code==2,'--pane needs --code-mode')
  assert(proc.run(q(exe)..' mcp --code-mode --spare < /dev/null',60).code==2,'--spare needs --pane')
end,debug.traceback)
if daemon then uv.kill(daemon.pid,'sigterm');uv.sleep(200);pcall(uv.kill,daemon.pid,'sigterm');daemon:wait()end
uv.run('nowait');sys.rmtree(dir)
assert(ok,why)
print('mcp_pane: a client in a server pane runs programs on the serve, with a token of its own that ends with it')
return 0
