-- BMUX-27 in the real Bmux cTUI: find past the attached tail and clear
-- scrollback. A server terminal prints 600 numbered lines into a 2000-row
-- history; the cTUI attaches with its 256-row tail.
--   * Ctrl-B / row-010 Enter: the match is older than the tail, so the find
--     line names it with its line number (asked of the server)
--   * n then goes older on the server; a needle inside the tail is still found
--     and scrolled to locally
--   * Ctrl-B C (with control) clears the scrollback on the server
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-hist-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,layout;local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local function prefix(key)assert(child:write('\2'..key)==#key+1)end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket};good(function(cb)layout:start(cb)end)
  command('workspace_create',{title='History'})
  local w=layout:view().workspaces[1];local s=w.surfaces[1];local pane=s.tree.id
  local script=[[i=1; while [ $i -le 600 ]; do printf 'row-%03d\r\n' $i; i=$((i+1)); done; stty -echo; while IFS= read -r line; do :; done]]
  local record=request('POST','/terminals',{cmd='/bin/sh',args={'-c',script},cols=80,rows=10,history=2000})
  command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=pane,view={kind='terminal',terminal_id=record.id,generation=record.generation,title='Rows'}})
  await(function()local _,_,h=control.terminals.entries[record.id].term:geometry();return h and h>=590 end,'history filled')
  local command_line=q(uv.exepath())..' bmux --socket '..q(socket)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',command_line},cols=100,rows=16,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('row-600',1,true)end,'the cTUI shows the live screen')
  -- find past the tail
  prefix('/');await(function()return screen():find('Find: _',1,true)end,'find prompt')
  child:write('ROW-010\r')
  await(function()return screen():find('line 10/',1,true)and screen():find('(before the attached tail): row-010',1,true)end,
    'a match older than the attached tail is found on the server')
  child:write('n')
  await(function()return screen():find('(before the attached tail): row-010  (no older match)',1,true)end,
    'n: nothing older on the server and none in the tail keeps the match and says so')
  child:write('/')
  await(function()return screen():find('Find: ROW-010_',1,true)end,'edit')
  for _=1,7 do child:write('\127')end
  child:write('row-590\r')
  await(function()return screen():find('row-590',1,true)and not screen():find('before the attached tail',1,true)end,
    'a match inside the tail is found locally and scrolled to')
  child:write('\27');await(function()return not screen():find('Find:',1,true)end,'find ends')
  -- clear: refused read-only, done with control
  prefix('C');await(function()return screen():find('needs input control',1,true)end,'clear needs control')
  prefix('c');await(function()return screen():find('[controlling]',1,true)end,'control taken')
  prefix('C');await(function()return screen():find('Scrollback cleared',1,true)end,'clear acknowledged')
  local _,_,h=control.terminals.entries[record.id].term:geometry()
  assert(h==0,'the server dropped the history: '..tostring(h))
  prefix('q');await(function()return child:process_state().exited and child:process_state().eof end,'clean detach')
  ended=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
control.stop();uv.run('nowait')
assert(ok,why)
assert(ended)
print('bmux_ctui_history: find past the attached tail on the server, local find in the tail, clear scrollback with control pass')
return 0
