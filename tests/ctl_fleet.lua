-- ctl_fleet (BMUX-39): a script with no GUI launches, prompts, interrupts,
-- answers and stops a serve's agents with `boggart ctl`, and lists its
-- sessions. Every ctl on one socket is one Fleet command client, kept in a
-- 0600 file, so any number of them never fill the Fleet's 128 clients; a
-- serve restart, a lost or damaged file and two at once all still work.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_realpath(assert(uv.fs_mkdtemp('/tmp/bmux-ctlfleet-XXXXXX'))));local socket=dir..'/control.sock'
local exe=uv.exepath();local home=dir..'/home';local mine=dir..'/mine'
assert(uv.fs_mkdir(home,448));assert(uv.fs_mkdir(mine,448))
-- ctl runs as an outside script would, with a state directory of its own
local prefix='env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN -u BOGGART_TERMINAL_ID HOME='..q(dir)
  ..' BOGGART_HOME='..q(mine)..' BOGGART_SERVE_SOCKET='..q(socket)..' '..q(exe)..' ctl '
local function ctl(args)local r=proc.run(prefix..args..' 2>&1',60);return r.code,r.out end
local function ok(args)local c,out=ctl(args);assert(c==0,'ctl '..args..': '..out);return out end
local function refused(args,text)
  local c,out=ctl(args);assert(c and c~=0,'ctl '..args..' should fail: '..out)
  assert(out:find(text,1,true),'ctl '..args..' says '..text..': '..out)
end
local daemon
local function await(check,label)
  local until_at=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(20)until uv.hrtime()>until_at
  error((label or 'ctl fleet deadline')..': '..daemon:result().out)
end
local function start()
  daemon=proc.start('exec env HOME='..q(home)..' BOGGART_HOME='..q(home..'/.boggart')
    ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),280)
  await(function()return uv.fs_stat(socket)and ctl('sessions')==0 end,'serve answers')
end
local function fleet()
  return json.decode(proc.run('curl -sS --max-time 10 --unix-socket '..q(socket)..' http://localhost/fleet',15).out)
end
local function row(id)for _,r in ipairs(fleet().agents or {})do if r.id==id then return r end end end
local function state_file()
  local found
  local scan=uv.fs_scandir(mine..'/ctl')
  while scan do
    local n=uv.fs_scandir_next(scan);if not n then break end
    assert(not found,'one file for one socket');found=mine..'/ctl/'..n
  end
  return found
end
local function read(path)local f=io.open(path,'rb');if not f then return nil end;local s=f:read('a');f:close();return s end
local agent=' --provider boggart --cwd '..q(uv.cwd())..' '
local fixture=' -- '..q(exe)..' --eval '..q(uv.cwd()..'/tests/fixtures/agent_control_tui.lua')
local ok_run,failure=xpcall(function()
  -- the help names every verb the completion offers, the Fleet's among them
  local help=ok('--help')
  local verbs=ok('completion bash'):match("compgen %-W '(health[^']*)'")
  for _,v in ipairs{'launch','prompt','interrupt','approve','stop','remove','sessions'}do
    assert((' '..tostring(verbs)..' '):find(' '..v..' ',1,true),'completion offers '..v)
  end
  for v in verbs:gmatch('%S+')do assert(help:find('%f[%w-]'..v:gsub('%-','%%-')..'%f[^%w-]'),'help lists '..v)end
  for _,bad in ipairs{'prompt','prompt w1','approve w1 approve','approve w1 --pending maybe','approve w1 --pending --request x reject',
    'stop','remove','remove w1 --stopped','interrupt a b','sessions --limit x'}do
    assert(ctl(bad)==2,bad..' is a usage error')
  end

  start()
  assert(ctl('launch --name a b')==2,'one name')
  -- launch prints the agent, and a prompt right after it waits for it
  local w1=json.decode(ok('launch --no-view'..agent..'w1'..fixture))
  assert(w1.agent_id and w1.terminal_id,'launch prints agent_id')
  local r=json.decode(ok('prompt w1 hello'))
  assert(r.accepted==true and r.agent_id==w1.agent_id and r.receipt.command_seq,'prompt prints its receipt')
  ok('wait-for -t '..w1.terminal_id..' --timeout 60000 FIXTURE_ANSWER:hello')
  ok('prompt '..q(w1.agent_id)..' by-id')
  local piped=proc.run('printf from-stdin | '..prefix..'prompt w1 - 2>&1',60);assert(piped.code==0,piped.out)
  ok('wait-for -t '..w1.terminal_id..' --timeout 60000 FIXTURE_ANSWER:from-stdin')

  -- interrupt a turn
  ok('prompt w1 wait');await(function()return row(w1.agent_id).state=='running'end,'the turn runs')
  ok('interrupt w1');await(function()return row(w1.agent_id).state=='idle'end,'the turn ended')

  -- an approval: rejected, the tool never runs; approved, it does
  local file=dir..'/written.txt'
  refused('approve w1 --pending reject','no pending request')
  ok('prompt w1 '..q('write '..file))
  r=json.decode(ok('approve --timeout 60000 w1 --pending reject'))
  assert(r.request and r.request.name=='write','the receipt says what was decided: '..json.encode(r))
  await(function()local x=row(w1.agent_id);return x.state=='idle'and not x.request end,'the turn ended')
  assert(not uv.fs_stat(file),'a rejected write leaves no file')
  ok('prompt w1 '..q('write '..file))
  await(function()return row(w1.agent_id).request end,'asked again')
  refused('approve w1 --request stale approve','approval request changed')
  ok('approve w1 --request '..q(row(w1.agent_id).request.id)..' approve')
  await(function()return read(file)=='fixture'end,'an approved write writes')

  -- errors name what is wrong
  refused('prompt nobody hi','unknown agent nobody');refused('stop nobody','unknown agent nobody')
  local w2=json.decode(ok('launch --no-view'..agent..'--name w1'..fixture))
  refused('interrupt w1','2 agents are named w1')
  ok('stop '..q(w2.agent_id))
  ok('prompt w1 one-left')

  -- one client for all of them, in a private file
  local path=assert(state_file(),'a state file');local st=assert(uv.fs_stat(path))
  assert(st.mode&511==384,'the state file is 0600');assert(uv.fs_stat(mine..'/ctl').mode&511==448,'in a 0700 directory')
  local saved=json.decode(read(path));local first=saved.client_id
  for i=1,200 do
    local c,out=ctl('prompt w1 n'..i);assert(c==0,'prompt '..i..': '..out)
  end
  saved=json.decode(read(path));assert(saved.client_id==first and saved.sequence>200,'200 prompts were one client')

  -- two at once take turns
  local jobs={};for i=1,6 do jobs[i]=proc.start(prefix..'prompt --timeout 60000 w1 p'..i..' 2>&1',90)end
  for i,j in ipairs(jobs)do local x=j:wait();assert(x.code==0,'parallel '..i..': '..x.out)end
  assert(json.decode(read(path)).client_id==first,'still that client')

  -- nor do two scripts with files of their own hide each other's outcome: each
  -- waits for its own command, and only the last one was kept
  local mine2=dir..'/mine2';assert(uv.fs_mkdir(mine2,448));local prefix2=prefix:gsub('BOGGART_HOME=%S+','BOGGART_HOME='..q(mine2))
  jobs={};for i=1,24 do jobs[i]=proc.start((i%2==0 and prefix2 or prefix)..'prompt --timeout 60000 w1 c'..i..' 2>&1',90)end
  for i,j in ipairs(jobs)do local x=j:wait()
    -- the agent may refuse one while another is being typed in; it is told so
    assert(x.code==0 or x.out:find('agent refused the prompt',1,true),'two clients '..i..': '..x.out)
  end

  -- a file that is damaged, or behind the server, starts a new client
  local f=assert(io.open(path,'wb'));f:write('{"client');f:close()
  ok('prompt w1 damaged');local second=json.decode(read(path));assert(second.client_id~=first)
  second.sequence=0;f=assert(io.open(path,'wb'));f:write(json.encode(second));f:close()
  ok('prompt w1 behind');assert(json.decode(read(path)).client_id~=second.client_id)

  -- stop ends it, and its name is no longer an agent to talk to
  ok('stop w1');local gone=row(w1.agent_id)
  assert(not gone or gone.state=='exited'or gone.state=='stopped'or gone.state=='failed','stopped: '..json.encode(gone or {}))
  refused('prompt w1 hello','agent w1 has ended')

  -- sessions
  assert(type(json.decode(ok('sessions --limit 5')).sessions)=='table','sessions lists the stored ones')

  -- a restarted serve is another host: the same file goes on working
  local before=json.decode(read(path))
  daemon:kill('sigterm');daemon:wait();start()
  local w3=json.decode(ok('launch --no-view'..agent..'w3'..fixture))
  ok('prompt w3 after-restart');ok('wait-for -t '..w3.terminal_id..' --timeout 60000 FIXTURE_ANSWER:after-restart')
  assert(json.decode(read(path)).client_id~=before.client_id,'as a new client')
  ok('stop w3')
end,debug.traceback)
if daemon then daemon:kill('sigterm');daemon:wait()end
if not ok_run then io.stderr:write(tostring(failure),'\n');os.exit(1)end
print('ctl_fleet: ok')
os.exit(0)
