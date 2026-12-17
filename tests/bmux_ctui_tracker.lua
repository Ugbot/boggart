-- bmux_ctui_tracker: the cTUI tracker pane (BMUX-166 #5875), a real `boggart
-- serve` on a private socket with a seeded tracker store and the real `boggart
-- bmux` in a terminal: Ctrl-B K lists the project, Enter lists both tickets,
-- Enter on one shows its criteria, o shows every status, q backs out.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local dir=assert(uv.fs_mkdtemp('/tmp/t15-ctui-trk-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/server',448))
local child,daemon
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local env='env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' '
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'cTUI tracker deadline')..'\n'..screen())
end
local function has(text)return screen():find(text,1,true)~=nil end
local function write(text)assert(child:write(text)==#text)end
local ok,why=xpcall(function()
  -- seed the serve's store before it starts
  local seed=dir..'/seed.lua'
  local f=assert(io.open(seed,'w'))
  f:write([[
    if not bog.db then bog.store.open() end
    local tc = require("tracker_core")
    local function T(a) local r = tc.native(a); assert(not tostring(r):find("^Error"), r); return r end
    T{ noun = "project", action = "create", key = "T", name = "Test" }
    T{ noun = "task", action = "create", project = "T", title = "Fix the login flow" }
    T{ noun = "criteria", action = "add", key = "T-1", text = "clicking login opens the form" }
    T{ noun = "task", action = "create", project = "T", title = "Second ticket" }
    T{ noun = "task", action = "create", project = "T", title = "Closed one" }
    T{ noun = "status", key = "T-3", status = "done" }
    print("seeded")
  ]]);f:close()
  local p=io.popen(env..q(uv.exepath())..' --eval '..q(seed)..' 2>&1');local out=p:read('a');p:close()
  assert(out:find('seeded',1,true),'tracker seeded: '..out)
  daemon=proc.start('exec '..env..q(uv.exepath())..' serve --socket '..q(socket),90)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end,'serve socket')
  local command=q(uv.exepath())..' bmux --socket '..q(socket)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',command},cols=110,rows=30,history=32,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return has('Bmux |')and has('live')end,'bmux up')
  write('\2K');await(function()return has('Bmux | Tracker | Projects')and has('next T-4')end,'Ctrl-B K lists the project')
  write('\r');await(function()return has('Bmux | Tracker | T | open')and has('T-1')and has('T-2')end,'both open tickets listed')
  assert(has('Fix the login flow')and has('Second ticket')and not has('Closed one'),'open tickets only')
  write('o');await(function()return has('T | all')and has('Closed one')end,'o shows every status')
  write('\r');await(function()return has('Bmux | Tracker | T-1')and has('clicking login opens the form')end,'Enter shows the criteria')
  assert(has('Acceptance criteria (1)'))
  assert(not has('issue #'),'no issue line for a ticket without one')
  write('q');await(function()return has('Bmux | Tracker | T | all')end,'q back to the tickets')
  write('q');write('q');await(function()return not has('Bmux | Tracker')end,'q closes the pane')
  write('\2q');await(function()local s=child:process_state();return s.exited and s.eof end,'detach')
end,debug.traceback)
if child then child:close()end
if daemon and not daemon.done then uv.kill(daemon.pid,'sigterm');daemon:wait()end
uv.run('nowait')
os.execute('rm -rf '..q(dir))
assert(ok,why)
print('ok  bmux_ctui_tracker')
return 0
