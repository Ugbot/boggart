-- bmux_idle_cpu: the P5 gate's CPU half (BMUX-43). A server with 100 idle
-- terminal panes (ten workspaces of ten splits) and a cTUI showing them with the
-- workspace sidebar open: once both have settled, neither process spends CPU.
-- Idle must mean no work at all: a poll, a redraw timer or a per-pane tick
-- multiplied by 100 is exactly what this catches.
--
-- CPU time is read from the kernel (/proc/<pid>/stat on Linux, ps(1) at 10 ms
-- resolution elsewhere) for the serve daemon and the cTUI over an 8 s window
-- after a settle. "0%" is what top shows for well under half a percent; the
-- assertion allows 0.5% of one core (40 ms in the window), four ticks of the
-- 10 ms clock, so its resolution cannot flake it. Measured on an M-series Mac: the cTUI 0 ms,
-- serve 10 ms (its half-second pane sweep, which now skips panes without
-- I/O); before the discovery sweep skipped idle panes, serve used about 1%.
-- An x86_64 core of 2013 (a Mac Pro) needs 30 to 50 ms for the same sweep and
-- 120 to 140 with the skipping taken out, so there the line is 1%, 80 ms.
-- A busy machine only ever adds to the figure (a virtual machine counts the time
-- its host kept it waiting as its own: 20 to 60 ms in a Linux container on a
-- loaded Mac), so a window over the line is measured again, twice at most. That
-- idle panes are not read at all is bmux_fleet_discover's to say.
-- IDLE_PANES and IDLE_WINDOW override the size and window, for measuring.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-idle-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/server',448))
local N=tonumber(os.getenv('IDLE_PANES') or 100)
local child,admin,layout,daemon;local finished=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label,seconds)
  local deadline=uv.hrtime()+(seconds or 20)*1e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'idle cpu deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and (why.message..' '..require('json').encode(why.response or {})));return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end

-- cpu(pid) -> seconds of user+system CPU the process has used
local TICK=100
local function cpu(pid)
  local f=io.open('/proc/'..pid..'/stat','r')
  if f then
    local line=f:read('a');f:close()
    -- the fields after the parenthesised command name; utime and stime are 12 and 13 of them
    local rest=line:match('%) (.*)$');local fields={}
    for v in rest:gmatch('%S+')do fields[#fields+1]=v end
    return (tonumber(fields[12])+tonumber(fields[13]))/TICK
  end
  local p=assert(io.popen('ps -o time= -p '..pid));local t=p:read('a');p:close()
  local h,m,s=t:match('(%d+):(%d+):([%d%.]+)')
  if not h then m,s=t:match('(%d+):([%d%.]+)');h=0 end
  assert(m and s,'unreadable ps time: '..tostring(t))
  return tonumber(h)*3600+tonumber(m)*60+tonumber(s)
end
-- the cTUI's own pid: the terminal runs it directly, so the pane's process
local function idle_for(seconds)
  local deadline=uv.hrtime()+seconds*1e9
  -- block in the loop rather than spin: this process's CPU does not matter,
  -- but a busy test would steal the core the measured processes need
  repeat uv.run('nowait');uv.sleep(50)until uv.hrtime()>deadline
end

local ok,why=xpcall(function()
  daemon=proc.start('exec env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' '
    ..q(uv.exepath())..' serve --socket '..q(socket),120)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'end)
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket}
  local ready,probing=false,false
  await(function()
    if not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
    return ready
  end)
  good(function(cb)layout:start(cb)end)
  -- N idle panes, a shell blocked in read in each: ten workspaces of ten
  -- split panes (the layout allows 16 workspaces, so not one each)
  local function newest_leaf(tree)
    local best
    local function walk(n)if n.type=='leaf'then if not best or n.id>best.id then best=n end else walk(n.a);walk(n.b)end end
    walk(tree);return best
  end
  local made=0
  for wi=1,N//10 do
    command('workspace_create',{title='W'..wi})
    for pi=1,10 do
      made=made+1
      local v=layout:view();local w=v.workspaces[#v.workspaces];local s=w.surfaces[1]
      local t=request('POST','/terminals',{cmd='/bin/sh',cwd=dir,args={'-c','printf READY'..made..'; IFS= read -r line'},cols=20,rows=6,history=16})
      local view={kind='terminal',terminal_id=t.id,generation=t.generation,title='P'..made}
      if pi==1 then command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view=view})
      else
        command('pane_split',{workspace_id=w.id,surface_id=s.id,pane_id=newest_leaf(s.tree).id,
          direction=pi%2==0 and 'right'or 'down',view=view})
      end
    end
  end
  assert(made==N and #layout:view().workspaces==N//10)
  command('workspace_select',{workspace_id=layout:view().workspaces[1].id})

  child=assert(terminal.open{cmd=uv.exepath(),args={'bmux','--socket',socket},cols=110,rows=40,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('READY1',1,true)end,'the first pane attached')
  assert(child:write('\2b')==2)
  await(function()return screen():find('▸ 1 W1',1,true)and screen():find('2 W2',1,true)end,'the sidebar lists the workspaces')
  local ctui=child:process_state().pid;assert(math.type(ctui)=='integer','the cTUI pid')
  -- settle: the sidebar's first look, its trailing refresh, attach replies
  idle_for(3)
  local window=tonumber(os.getenv('IDLE_WINDOW') or 8)
  local limit=window*(uv.os_uname().machine=='x86_64'and 0.01 or 0.005)+1e-9
  local serve,shown
  for _=1,3 do
    local s0,c0=cpu(daemon.pid),cpu(ctui)
    idle_for(window)
    serve,shown=cpu(daemon.pid)-s0,cpu(ctui)-c0
    io.write(string.format('idle %d panes over %g s: serve %.3f s, cTUI %.3f s CPU\n',N,window,serve,shown))
    if serve<=limit and shown<=limit then break end
  end
  assert(serve<=limit,string.format('serve spends CPU with %d idle panes: %.3f s in %g s',N,serve,window))
  assert(shown<=limit,string.format('the cTUI spends CPU with %d idle panes: %.3f s in %g s',N,shown,window))
  assert(screen():find('▸ 1 W1',1,true),'still showing the sidebar')
  finished=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
if daemon and not daemon.done then assert(uv.kill(daemon.pid,'sigterm'));daemon:wait()end
uv.run('nowait');assert(ok,why);assert(finished)
print('bmux_idle_cpu: '..N..' idle panes, sidebar open, serve and cTUI at 0% CPU')
return 0
