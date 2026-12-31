-- Agent teams in bmux: Claude Code's lead opens a pane per teammate by running
-- `tmux`. Here a script stands in for it and sends, over a real serve, the
-- commands Claude Code 2.1.358 was seen to send. The panes are the server's
-- own, the teammates are listed under their lead, and what the lead may not
-- do through its `tmux` is refused.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
-- A pane is kept or closed by how its program ended, though the last of what it
-- wrote has not been read yet, when a terminal's state is still 'alive'.
do
  local function ends(remain,code,signal)
    local s,closed={state='alive',process_exited=false,exit_status=-1,term_signal=0},false
    local entry,tell={id='t1',generation=1,cwd='/'}
    local terminals={status=function()return s end,open=function()return {id='t1',generation=1,state='alive'}end,
      find=function()return entry end,observe=function(_,_,_,f)tell=f end,close=function()closed=true end,forget=function()end}
    local team=require('bmux.teampanes').new{terminals=terminals,rec={name='lead',provider='claude'},entry={cwd='/'},executable='boggart'}
    local pane={id=1,remain=remain};team.panes[1]=pane;assert(team:_run(pane,{'cat'}))
    s.process_exited,s.exit_status,s.term_signal=true,code,signal;tell(entry,'changed')
    for _=1,20 do uv.run('nowait');uv.sleep(1)end
    assert(closed==(team.panes[1]==nil));return closed and'closed'or'kept'
  end
  assert(ends('failed',3,0)=='kept','one that fails stays, to be read')
  assert(ends('failed',-1,9)=='kept','and one that is killed')
  assert(ends('failed',0,0)=='closed'and ends(nil,3,0)=='closed'and ends('on',0,0)=='kept')
end
local dir=dofile('tests/scratch_guard.lua').dir('teampanes');local socket=dir..'/control.sock'
local exe=uv.exepath()
for _,d in ipairs{'home','work','work/run','bin','versions'}do assert(uv.fs_mkdir(dir..'/'..d,448))end
local function file(path,text,mode)
  local f=assert(io.open(path,'w'));f:write(text);f:close();assert(uv.fs_chmod(path,tonumber(mode or '600',8)))
end
local function read(path)local f=io.open(path,'r');if not f then return nil end;local s=f:read('a');f:close();return s end
-- the lead: runs each command the test puts in its folder, as Claude would
file(dir..'/bin/claude',[[#!/bin/sh
cd ]]..q(dir..'/work/run')..[[ || exit 1
env > env.tmp; mv env.tmp env
n=1
while :; do
  while [ ! -e "$n.cmd" ]; do [ -e stop ] && exit 0; sleep 0.05; done
  sh "./$n.cmd" > "$n.out" 2> "$n.err"; echo $? > "$n.tmp"; mv "$n.tmp" "$n.code"
  n=$((n+1))
done
]],'700')
-- a teammate: installed under a version number, as some installs of Claude are
file(dir..'/versions/2.1.358',[[#!/bin/sh
name=x; while [ $# -gt 0 ]; do [ "$1" = --agent-name ] && name=$2; shift; done
cd ]]..q(dir..'/work')..[[ || exit 1
]]..q(exe)..[[ ctl run --teams --provider claude --name "$name-own" -- true 2> "$name.own"
env > "$name.tmp"; mv "$name.tmp" "$name.env"
echo "teammate $name here"
while [ ! -e "$name.end" ]; do sleep 0.05; done
exit "$(cat "$name.end")"
]],'700')
-- the tmux on this machine, for what is not about the team
file(dir..'/bin/tmux','#!/bin/sh\necho "real tmux: $* TMUX=${TMUX-none} token=${BOGGART_TEAM_TOKEN-none}"\n','700')
local function ctl(args)
  local r=proc.run('env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN -u BOGGART_TERMINAL_ID BOGGART_SERVE_SOCKET='
    ..q(socket)..' '..q(exe)..' ctl '..args..' 2>&1',30)
  return r.code,r.out
end
local function ok(args)local c,out=ctl(args);assert(c==0,'ctl '..args..': '..out);return out end
local daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' PATH='..q(dir..'/bin')..':"$PATH"'
  ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),120)
local function await(check,label)
  local until_at=uv.hrtime()+30e9
  repeat uv.run('nowait');local v=check();if v then return v end;uv.sleep(20)until uv.hrtime()>until_at
  error('deadline: '..label..': '..daemon:result().out)
end
local function get(path)
  local r=proc.run('curl -s --max-time 10 --unix-socket '..q(socket)..' http://localhost'..path,20);assert(r.code==0,r.out);return json.decode(r.out)
end
local function agents()local out={};for _,a in ipairs(get('/fleet').agents)do out[a.name]=a;out[a.id]=a end;return out end
local function tree()
  local s=get('/layout');local leaves={}
  local function walk(n,parent)
    if n.type=='leaf'then leaves[#leaves+1]={id=n.id,views=n.views,parent=parent}else walk(n.a,n);walk(n.b,n)end
  end
  local surface=s.workspaces[1].surfaces[1];walk(surface.tree)
  return leaves,surface
end
local function titled(leaves,title)
  for _,l in ipairs(leaves)do for _,v in ipairs(l.views)do if v.title==title then return l,v end end end
end
local done,failure=xpcall(function()
  await(function()return uv.fs_stat(socket)end,'the serve')
  await(function()return ctl('tree')==0 end,'the serve answers')
  ok('new-workspace --title team')
  local receipt=json.decode(ok('launch -p 1 --name shell --cwd '..q(dir..'/work')..' -- /bin/sh'))
  ok('send-text -t '..receipt.terminal_id..' '..q(q(exe)..' ctl run --teams --provider claude --name lead -- '..q(dir..'/bin/claude')..'\n'))
  await(function()return uv.fs_stat(dir..'/work/run/env')end,'the lead starts')

  -- The lead believes it is inside tmux, and is not told where approvals are answered.
  local env='\n'..read(dir..'/work/run/env')
  local pane_socket=env:match('\nTMUX=([^,\n]+),%d+,0\n')
  assert(pane_socket,'TMUX names the pane socket: '..env:match('\nTMUX=[^\n]*'))
  assert(env:find('\nTMUX_PANE=%%0\n')and env:find('\nCLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1\n',1,true),env)
  local function told(e)return e:find('\nBOGGART_SERVE_SOCKET=.')or e:find('\nBOGGART_SERVE_URL=.')end
  assert(not told(env),'the lead has no serve address')

  local n=0
  -- run a command in the lead: exit code, output, errors
  local function lead(command)
    n=n+1;local at=dir..'/work/run/'..n
    file(at..'.tmp0',command..'\n');assert(uv.fs_rename(at..'.tmp0',at..'.cmd'))
    local code=tonumber(await(function()return read(at..'.code')end,command))
    return code,read(at..'.out'),read(at..'.err')
  end
  local T='tmux -S '..q(pane_socket)..' '
  local function team(args)local c,out,why=lead(T..args);assert(c==0,args..': '..tostring(out)..tostring(why));return (out:gsub('\n$',''))end
  local function refused(args,why)local c,out,err=lead(T..args);assert(c~=0 and err:find(why,1,true),args..': '..c..' '..out..err)end

  -- What it asks before the first teammate.
  local c,out=lead('tmux show -gv focus-events');assert(c==0 and out=='on\n',out)
  c,out=lead("tmux display-message -p '#{client_control_mode}'");assert(c==0 and out=='0\n',out)
  c,out=lead("tmux display-message -p -t %0 '#{session_name}:#{window_id}.#{pane_id}'");assert(out=='boggart:@0.%0\n',out)
  assert(team("display-message -t %0 -p '#{window_id}'")=='@0')
  assert(team("list-panes -t @0 -F '#{pane_id}'")=='%0')

  -- The first teammate: a pane beside the lead's, 70 parts to its 30, that
  -- shows once there is something to run in it.
  assert(#tree()==1)
  assert(team("split-window -d -t %0 -h -l 70% -P -F '#{pane_id}' -- cat")=='%1')
  assert(#tree()==1,'nothing to show yet')
  for _,o in ipairs{"window-style 'bg=default,fg=blue'","pane-border-style 'fg=blue'"}do team('set-option -p -t %1 '..o)end
  team('select-pane -t %1 -T alice')
  team('set-option -w -t @0 pane-border-status top')
  team('set-option -p -t %1 remain-on-exit failed')
  local function start(pane,name)
    team('respawn-pane -k -t %'..pane..' -- '..q('cd '..q(dir..'/work')..' && env CLAUDECODE=1 '..q(dir..'/versions/2.1.358')
      ..' --agent-id '..name..'@session-1 --agent-name '..name..' --team-name session-1'))
    await(function()return read(dir..'/work/'..name..'.env')end,name..' starts')
  end
  start(1,'alice')
  local leaves,surface=tree();assert(#leaves==2,'a pane for alice')
  local leaf,view=titled(leaves,'alice');assert(leaf and view.kind=='terminal')
  assert(leaf.parent.type=='hsplit'and leaf.parent.b.id==leaf.id and math.abs(leaf.parent.divider-0.3)<0.001,json.encode(leaf.parent.divider))
  assert(surface.focused_pane_id~=leaf.id,'the person stays where they were')
  await(function()return ok('read-screen -t '..view.terminal_id):find('teammate alice here',1,true)end,'alice on screen')
  -- it is in Fleet, under its lead
  local rows=await(function()local a=agents();return a.alice and a.alice.pid and a end,'alice in Fleet')
  assert(rows.alice.parent==rows.lead.id and rows.alice.provider=='claude'and rows.alice.terminal_id==view.terminal_id,json.encode(rows.alice))
  assert(rows.alice.capabilities.stop==true and not rows.lead.capabilities.stop,'a person can stop a teammate')
  local mate='\n'..read(dir..'/work/alice.env')
  assert(read(dir..'/work/alice.own'):find('a teammate has no team of its own',1,true),'nor a team')
  assert(not told(mate)and not mate:find('BOGGART_TEAM_')and mate:find('\nBOGGART_AGENT_ID=external'),'what a teammate is told')

  -- Two more go below the first, and are made even.
  assert(team("split-window -d -t %1 -v -P -F '#{pane_id}' -- cat")=='%2')
  team('select-pane -t %2 -T bob');team('set-option -p -t %2 remain-on-exit failed');start(2,'bob')
  assert(team("split-window -d -t %2 -v -P -F '#{pane_id}' -- cat")=='%3')
  team('select-pane -t %3 -T carol');start(3,'carol')
  team('select-layout -t @0 main-vertical');team('resize-pane -t %0 -x 30%')
  leaves,surface=tree();assert(#leaves==4)
  local root=surface.tree;assert(root.type=='hsplit'and math.abs(root.divider-0.3)<0.001)
  local function height(node,share,all)
    if node.type=='leaf'then all[#all+1]=share;return all end
    assert(node.type=='vsplit');height(node.a,share*node.divider,all);return height(node.b,share*(1-node.divider),all)
  end
  for _,h in ipairs(height(root.b,1,{}))do assert(math.abs(h-1/3)<0.001,'teammates are even: '..h)end
  assert(team("list-panes -t @0 -F '#{pane_id} #{pane_title}'")=='%0 lead\n%1 alice\n%2 bob\n%3 carol')

  -- A teammate that ends well takes its pane with it; one that fails stays, to be read.
  file(dir..'/work/carol.end','0')
  await(function()return #tree()==3 end,"carol's pane goes")
  file(dir..'/work/bob.end','3')
  await(function()return agents().bob.state=='failed'end,'bob failed')
  assert(agents().bob.exit_status==3 and titled(tree(),'bob'),"bob's pane stays")
  team('kill-pane -t %2');assert(#tree()==2 and not titled(tree(),'bob'))

  -- A person stops one from Fleet, the lead another.
  assert(ctl('stop alice')==0)
  await(function()return #tree()==1 end,"alice's pane goes")
  assert(agents().alice.state=='stopped',json.encode(agents().alice))
  assert(team("split-window -d -t %0 -h -P -F '#{pane_id}' -- "..q('exec '..q(dir..'/versions/2.1.358')..' --agent-id dave@session-1 --agent-name dave'))=='%4')
  await(function()local d=agents().dave;return d and d.pid end,'dave in Fleet')
  assert(titled(tree(),'dave')==nil and #tree()==2)
  team('kill-pane -t %4');assert(#tree()==1 and agents().dave.state=='stopped')

  -- It has no way to type, so no way to answer a question a person is asked,
  -- and no pane but its own team's.
  refused("send-keys -t %0 1 Enter","no command 'send-keys'")
  refused('kill-pane -t %0',"never the lead's");refused('kill-pane -a',"never the lead's")
  refused("respawn-pane -k -t %0 -- 'true'","the lead's own pane")
  refused('kill-pane -t %9',"can't find pane: %9");refused('split-window -Q','unknown option')
  c,out=lead('env -u BOGGART_TEAM_TOKEN '..T..'list-panes');assert(c~=0)
  c,out=lead('env BOGGART_TEAM_TOKEN=x '..T..'list-panes');assert(c~=0)
  -- what an agent it starts is given: neither the team nor its tmux
  c,out=lead(q(exe)..' ctl run --name other -- env');assert(c==0 and not out:find('BOGGART_TEAM_')and not out:find('\nTMUX'),out)
  -- a program in a sandbox opens none: it would run outside of it
  if require('jail').backend()then
    local command="tmux -S "..q(pane_socket).." split-window -- 'touch "..dir.."/work/escaped'"
    -- this test's own home is in a temp folder, which a sandbox may usually write to
    local prof=json.encode{write_roots={dir..'/work'},tmp=false,network='deny',sockets={pane_socket}}
    local err;c,out,err=lead(q(exe)..' jail --profile '..q(prof)..' -- /bin/sh -c '..q(command))
    assert(c~=0 and(out..err):find('sandbox',1,true),c..out..err)
    assert(not uv.fs_stat(dir..'/work/escaped')and #tree()==1)
  end

  -- What is about a tmux the agent runs for itself goes to that one, as itself.
  for _,args in ipairs{'new-session -d -s app','send-keys -t app q','capture-pane -t app -p','-L other kill-server','kill-session -t app'}do
    c,out=lead('tmux '..args);assert(c==0 and out=='real tmux: '..args..' TMUX=none token=none\n',args..': '..out)
  end

  -- A team is as big as it may be, and ends with its lead.
  for _=1,require('bmux.teampanes').MAX do team('split-window -d -- cat')end
  refused('split-window -d -- cat','no space for new pane')
  file(dir..'/work/run/stop','')
  await(function()return agents().lead.state=='exited'end,'the lead ends')
  local body=json.encode{pane=env:match('\nBOGGART_PANE_ID=([^\n]+)'),pane_token=env:match('\nBOGGART_PANE_TOKEN=([^\n]+)'),
    team_token=env:match('\nBOGGART_TEAM_TOKEN=([^\n]+)'),argv={'split-window'}}
  file(dir..'/body.json',body)
  local r=proc.run('curl -s --max-time 10 -H "Content-Type: application/json" --data-binary @'..q(dir..'/body.json')
    ..' --unix-socket '..q(pane_socket)..' http://localhost/bmux/team/tmux',20)
  assert(r.out:find("lead has ended",1,true),r.out)

  -- Fleet can start a lead itself: one row, with the same team.
  assert(uv.fs_unlink(dir..'/work/run/stop'));for i=1,n do uv.fs_unlink(dir..'/work/run/'..i..'.cmd')end
  uv.fs_unlink(dir..'/work/run/env');n=0
  for i=1,200 do uv.fs_unlink(dir..'/work/run/'..i..'.code')end
  ok('launch --split down --teams --provider claude --name second --cwd '..q(dir..'/work')..' -- '..q(dir..'/bin/claude'))
  env='\n'..await(function()return read(dir..'/work/run/env')end,'the launched lead starts')
  pane_socket=env:match('\nTMUX=([^,\n]+),%d+,0\n');T='tmux -S '..q(pane_socket)..' '
  uv.fs_unlink(dir..'/work/alice.env');uv.fs_unlink(dir..'/work/alice.end')
  local before=#tree()
  assert(team("split-window -d -t %0 -h -l 70% -P -F '#{pane_id}' -- cat")=='%1');team('select-pane -t %1 -T alice');start(1,'alice')
  assert(#tree()==before+1)
  await(function()for _,a in pairs(agents())do if a.name=='alice'and a.state~='stopped'and a.parent==agents().second.id then return true end end end,'under the launched lead')
  c,out=ctl('launch --no-view --teams --provider codex --name no -- true');assert(c==1 and out:find('claude agent',1,true),out)
end,debug.traceback)
file(dir..'/work/run/stop','');file(dir..'/work/alice.end','0')
if not done then daemon:kill('sigkill');daemon:wait();error(failure)end
assert(uv.kill(daemon.pid,'sigterm'));local result=daemon:wait();assert(result.code==0,result.out)
print 'BMUX agent team panes OK'
