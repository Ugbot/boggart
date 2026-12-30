-- bmux_ctui_runs: the cTUI Runs view (BBONE-174) over GET /runs. A real
-- `boggart serve` on a private socket, code-mode programs started over
-- POST /mcp/code, and the real `boggart bmux` in a terminal: Ctrl-B R lists
-- the runs with who asked, how long and against what budget, and what for;
-- a run started while the view is open appears by itself; Enter shows one with
-- the head of its program and its output so far, control bytes stripped, which
-- grows by itself; x asks and then stops it; o leaves only the running ones.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local Client=require 'bmux.threadclient'
do -- x on a run whose detail has not arrived yet asks; it does not say "ended"
  local asked
  local ui=require('bmux.tuiruns').new({opts={},confirm=function(_,text)asked=text end})
  ui.mode='runs';ui.client={run=function()end}
  ui:open_run('run-1');ui:input({type='key',key='char',char='x'})
  assert(asked and asked:find('run-1',1,true),'x before the run is read: '..tostring(ui.message))
end
local dir=dofile('tests/scratch_guard.lua').dir('ctui-runs');local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/server',448))
local child,daemon,client
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local env='env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' BOGGART_PRINCIPAL=agent:runner '
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>deadline
  error((label or 'cTUI runs deadline')..'\n'..screen())
end
local function has(text)return screen():find(text,1,true)~=nil end
local function write(text)assert(child:write(text)==#text)end
local function request(method,path,body)
  local done,why,value=false,nil,nil
  client:request(method,path,body,function(e,v)done,why,value=true,e,v end)
  await(function()return done end,method..' '..path)
  assert(not why,why and tostring(why.message));return value
end
local seq=0
local function exec(program,intent,args)
  seq=seq+1;args=args or {};args.program,args.intent,args.wait_ms=program,intent,args.wait_ms or 0
  local v=request('POST','/mcp/code',{jsonrpc='2.0',id=seq,method='tools/call',params={name='exec',arguments=args}})
  return assert(v.result and v.result.structuredContent)
end
local spin="local i=0; while true do i=i+1; tools.search('q'..i) end"
local ok,why=xpcall(function()
  daemon=proc.start('cd '..q(dir..'/server')..' && exec '..env..q(uv.exepath())..' serve --socket '..q(socket),240)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end,'serve socket')
  client=Client.new{socket=socket}
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=130,rows=30,history=32,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return has('Bmux |')and has('live')end,'bmux up')
  write('\2R');await(function()return has('Bmux | Runs')and has('No code-mode runs')end,'Ctrl-B R with nothing run')
  local first=exec("print('sum follows'); return 40 + 2",'add two numbers',{wait_ms=30000})
  assert(first.status=='done')
  await(function()return has('add two numbers')and has('done')and has('agent:runner')end,'a finished run appears by itself, with its status and caller')
  -- one that goes on, and says something each time a file appears
  local mark=dir..'/server/go'
  -- (each look is a new pattern: the same call over and over is refused)
  local live=exec("print('first \\27[31mline')\nlocal n=0; while #sys.glob('g[o'..n..']') == 0 do n=n+1 end\nprint('second line')\n"..spin,
    'watch the tide',{goal='know the sea',run_timeout_ms=200000})
  await(function()return has('watch the tide')and has('running')and has('/200s')end,'the live run with its budget')
  write('k\r') -- the selection stayed on the first run; the new one is above it
  await(function()return has('Runs | '..live.run_id)and has('first ?[31mline')end,'Enter shows the output so far')
  assert(has('caller  agent:runner')and has('goal    know the sea')and has("print('first "),'who, why and the head of the program: '..screen())
  assert(not has('second line\n')and not screen():find('\n%s*second line'),'not printed yet')
  local f=assert(io.open(mark,'w'));f:close()
  await(function()return screen():find('\n%s*second line')~=nil end,'the output grows by itself')
  -- Y: the calls its program made, nested, and one with its values (BBONE-181)
  write('q');await(function()return has('Bmux | Runs | all')end,'back to the list')
  local reader=exec("return tools.call('read', {path='go'})",'read a file',{wait_ms=30000})
  await(function()return has('read a file')end,'the reading run is listed')
  write('k');write('Y')
  await(function()return has('Bmux | Trace | task '..reader.task_id)and has('  lua  agent:runner')and has('    read  agent:runner')end,'Y shows what the task called')
  write('\r');await(function()return has('Trace | ')and has('Arguments')and has('caller  agent:runner')end,'Enter shows one call')
  write('q');await(function()return has('q close')end,'q: the calls');write('q')
  await(function()return has('Bmux | Runs | all')end,'q again: the runs it was opened from')
  write('j\r');await(function()return has('Runs | '..live.run_id)end,'the live run again')
  -- cancel asks first
  write('x');await(function()return has('Cancel run '..live.run_id)end,'x asks')
  write('n');await(function()return not has('Cancel run '..live.run_id)end,'n keeps it')
  assert(request('GET','/runs/'..live.run_id).run.status=='running','still running')
  write('x');await(function()return has('Cancel run '..live.run_id)end,'x asks again')
  write('y');await(function()return has('status  cancelled')and has('cancelled by agent:runner')end,'y stops it')
  assert(request('GET','/runs/'..live.run_id).run.status=='cancelled','stopped on the server')
  assert(screen():find('\n%s*second line'),'what it had printed stays')
  write('q');await(function()return has('Bmux | Runs | all')and has('add two numbers')and has('cancelled')end,'q back to the list')
  write('o');await(function()return has('Bmux | Runs | running')and has('No running code-mode runs')end,'o shows only the running ones')
  local second=exec(spin,'still going')
  await(function()return has('still going')and not has('add two numbers')end,'a running one appears there')
  write('x');await(function()return has('Cancel run '..second.run_id)end,'x in the list');write('y')
  await(function()return has('No running code-mode runs')end,'and it is gone')
  write('q');await(function()return not has('Bmux | Runs')end,'q closes the view')
  write('\2q');await(function()local s=child:process_state();return s.exited and s.eof end,'detach')
end,debug.traceback)
if child then child:close()end
if client then client:close()end
if daemon and not daemon.done then
  uv.kill(daemon.pid,'sigterm')
  -- a failed case leaves its run going, and the serve would see it out: the
  -- second signal ends it at once
  if not ok then uv.sleep(200);uv.kill(daemon.pid,'sigterm')end
  daemon:wait()
end
uv.run('nowait')
os.execute('rm -rf '..q(dir))
assert(ok,why)
print('ok  bmux_ctui_runs')
return 0
