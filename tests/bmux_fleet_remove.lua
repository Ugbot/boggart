-- bmux_fleet_remove: ended agents leave Fleet for good. A route, `boggart ctl
-- remove` and two keys in the cTUI's Fleet take their rows, panes and
-- terminals away; a running agent is always kept; and the saved session does
-- not bring a removed row back when the server starts again.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json';local terminal=require 'terminal'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_realpath(assert(uv.fs_mkdtemp('/tmp/bmux-remove-XXXXXX'))));local socket=dir..'/sock'
local exe=uv.exepath();for _,d in ipairs{'/home','/mine'}do assert(uv.fs_mkdir(dir..d,448))end
local clean='env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN -u BOGGART_TERMINAL_ID HOME='..q(dir)
local prefix=clean..' BOGGART_HOME='..q(dir..'/mine')..' BOGGART_SERVE_SOCKET='..q(socket)..' '..q(exe)..' ctl '
local daemon,child
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local until_at=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(20)until uv.hrtime()>until_at
  error(label..'\n'..screen()..'\n'..daemon:result().out)
end
local function ctl(args)local r=proc.run(prefix..args..' 2>&1',60);return r.code,r.out end
local function ok(args)local c,out=ctl(args);assert(c==0,'ctl '..args..': '..out);return out end
local function http(method,path,body)
  local r=proc.run('curl -sS --max-time 20 -w "\n%{http_code}" -X '..method..' --unix-socket '..q(socket)
    ..(body and ' -d '..q(json.encode(body))or '')..' http://localhost'..path,30)
  local text,status=r.out:match('^(.*)\n(%d+)%s*$')
  return tonumber(status),assert(json.decode(text or r.out))
end
local function row(id)
  local _,fleet=http('GET','/fleet')
  for _,r in ipairs(fleet.agents or {})do if r.id==id then return r end end
end
local function start()
  daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
    ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),280)
  await(function()return uv.fs_stat(socket)and ctl('sessions')==0 end,'serve answers')
end
local function stop()if daemon and not daemon.done then daemon:kill('sigterm');assert(daemon:wait().code==0,daemon:result().out)end end
local function launch(name)
  local r=json.decode(ok('launch --provider custom --name '..name.." -- /bin/sh -c 'echo ready; IFS= read -r line'"))
  assert(r.agent_id and r.terminal_id,'launched '..name);return r
end
local function ended(a)ok('stop '..q(a.agent_id));assert(row(a.agent_id).state=='stopped')end
local function shown(id)local _,layout=http('GET','/layout');return json.encode(layout):find(id,1,true)~=nil end
local function has_terminal(id)local _,t=http('GET','/terminals');return json.encode(t):find(id,1,true)~=nil end
local passed,failure=xpcall(function()
  start()
  ok('new-workspace --title Work')
  local a,b,c,d,live=launch('a'),launch('b'),launch('twin'),launch('twin'),launch('live')
  -- a running agent is never removed, by any way of asking
  local code,out=ctl('remove live');assert(code==1 and out:find('agent live is running; stop it first',1,true),out)
  code,out=ctl('remove '..q(live.agent_id));assert(code==1 and out:find('agent is running',1,true),out)
  local status,got=http('POST','/fleet/remove',{agent_ids={live.agent_id,'external:nobody:1'}})
  assert(status==200 and #got.removed==0 and #got.kept==2 and got.kept[1].error=='agent is running'
    and got.kept[2].error=='unknown Fleet agent',json.encode(got))
  assert(not row(live.agent_id).capabilities.remove,'a running row does not offer it')
  for _,bad in ipairs{{},{stopped=false},{agent_ids=json.array},{agent_ids={7}},{agent_ids={'x'},stopped=true}}do
    assert(http('POST','/fleet/remove',bad)==400,'refused: '..json.encode(bad))
  end

  -- one of them: its row, its pane and its terminal go; the others stay
  ended(a);assert(row(a.agent_id).capabilities.remove,'an ended row offers it')
  assert(shown(a.agent_id)and has_terminal(a.terminal_id),'it still has its pane and its terminal')
  got=json.decode(ok('remove a'));assert(#got.removed==1 and got.removed[1]==a.agent_id,json.encode(got))
  assert(not row(a.agent_id)and not shown(a.agent_id)and not has_terminal(a.terminal_id),'nothing of it is left')
  assert(row(b.agent_id).state=='alive'and shown(b.agent_id))
  code,out=ctl('remove a');assert(code==1 and out:find('unknown agent a',1,true),out)
  -- a name two ended agents share is not a choice ctl makes
  ended(c);ended(d)
  code,out=ctl('remove twin');assert(code==1 and out:find('2 stopped agents are named twin',1,true),out)
  got=json.decode(ok('remove '..q(c.agent_id)));assert(got.removed[1]==c.agent_id and row(d.agent_id))

  -- a server that dies right after the answer does not bring it back
  daemon:kill('sigkill');daemon:wait();start()
  assert(not row(a.agent_id)and not row(c.agent_id),'a removed row stays removed after a restart')
  assert(not has_terminal(a.terminal_id))
  -- a literal command is never started again, so all that is left has ended
  assert(row(b.agent_id).state=='stopped'and row(d.agent_id).state=='stopped'and row(live.agent_id).state=='stopped')

  -- all of them, beside a running one
  local fresh=launch('fresh')
  assert(tonumber(fresh.agent_id:match('%d+$'))>tonumber(live.agent_id:match('%d+$')),'an id is not used twice')
  local pid=row(fresh.agent_id).pid
  got=json.decode(ok('remove --stopped'));assert(#got.removed==3 and #got.kept==0,json.encode(got))
  assert(row(fresh.agent_id).pid==pid and shown(fresh.agent_id),'the running one is untouched')
  for _,x in ipairs{b,d,live}do assert(not row(x.agent_id)and not shown(x.agent_id))end
  got=json.decode(ok('remove --stopped'));assert(#got.removed==0,'nothing left to remove is not an error')
  stop();start()
  for _,x in ipairs{a,b,c,d,live}do assert(not row(x.agent_id),'gone after the restart')end
  assert(row(fresh.agent_id).state=='stopped');ok('remove fresh')

  -- the cTUI's Fleet: x removes the selected ended row, X all of them, each
  -- after a y; x on a running row still means Stop
  local one,two,three=launch('one'),launch('two'),launch('three');ended(one);ended(two)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c','exec '..q(exe)..' bmux --socket '..q(socket)},cols=110,rows=30,history=8,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  local function key(k)assert(child:write(k))end
  local function sees(text,label)await(function()return screen():find(text,1,true)end,label or text)end
  sees('Bmux |');await(function()return screen():find('live',1,true)end,'the cTUI is attached')
  key('\2f');sees('Bmux | Fleet | live');sees('X Remove all stopped (2)')
  await(function()return screen():find('> R1 one | stopped',1,true)end,'the first row is selected')
  sees('x Remove');key('x');sees('Remove one and its pane? (y confirms')
  assert(row(one.agent_id),'nothing before the y');key('y');sees('Removed 1 agent')
  await(function()return not row(one.agent_id)end,'the row is gone')
  sees('X Remove all stopped (1)')
  key('X');sees('Remove every stopped agent and its pane?');key('y')
  await(function()return not row(two.agent_id)end,'the other stopped one is gone')
  assert(row(three.agent_id).state=='alive','the running one stays')
  await(function()return screen():find('> R1 three | alive',1,true)and not screen():find('Remove all',1,true)end,'only the running one is listed')
  sees('x Stop')
end,debug.traceback)
if child then child:close()end
if daemon and not daemon.done then daemon:kill('sigterm');daemon:wait()end
if not passed then io.stderr:write(tostring(failure),'\n');os.exit(1)end
print('bmux_fleet_remove: ok')
os.exit(0)
