-- inbox_link: bmux://inbox/<id>, the link in an inbox notice (BBONE-179).
--   * which links are followed and which are refused
--   * a real parked ask's notice names a link that `boggart bmux` accepts: it
--     opens the inbox on that ask, not on the first one, and answers nothing
--   * a link to an ask that is gone selects nothing, so the next key cannot
--     answer another one; the selection follows its ask when the list changes
--   * a question's link opens the thread that asks
local Link=require 'inboxlink';local Notifier=require 'notifier'
for _,id in ipairs{'perm:a1b2c3-4','fleet:0123456789abcdef','q:a1b2c3-1'}do
  local url=Link.url(id);assert(url=='bmux://inbox/'..id,tostring(url))
  assert(Link.parse(url).id==id and Link.parse((url:gsub(':(%w+%-?%w*)$','%%3A%1'))).id==id,'both ways: '..id)
end
assert(Link.url()=='bmux://inbox'and Link.parse('bmux://inbox').id==nil and Link.parse('BMUX://inbox/').id==nil)
for _,bad in ipairs{'','http://inbox/perm:1','bmux://fleet/x','bmux://inbox?approve=perm:1','bmux://inbox/perm:1?decision=allow',
  'bmux://inbox/perm:1/allow','bmux://inbox/perm:1#allow','bmux://inbox/../approvals','bmux://inbox/%2e%2e','bmux://inbox/a b',
  'bmux://inbox/a\27[2J','bmux://inbox/a\nb','bmux://inbox/-x','bmux://inboxes/x','bmux://inbox/'..('a'):rep(129),('x'):rep(5000)}do
  assert(Link.parse(bad)==nil,'refused: '..bad:sub(1,60))
end
assert(Link.parse(nil)==nil and Link.parse{}==nil and Link.url('a/b')==nil and Link.url('a\27b')==nil)
-- the text a sink shows ends with the link; a notice with none is as it was
assert(Notifier.body_of{body='b',link='bmux://inbox/x'}=='b\nbmux://inbox/x'and Notifier.body_of{body='b'}=='b')
-- an agent's own ask: the id its inbox item has
local rec={id='a-1',generation=2,request={id='r1',summary='s'}}
assert(Notifier.message(rec).link=='bmux://inbox/'..require('approvals').fleet_id(rec))
assert(Notifier.message{id='a-1',request={id='r1'},source='thread'}.link==nil and Notifier.message{id='a'}.link==nil)
if package.config:sub(1,1)=='\\'then return 0 end

local uv=require 'uv';local control=require 'control';local perm=require 'perm';local terminal=require 'terminal'
local approvals=require 'approvals'
local dir=dofile('tests/scratch_guard.lua').dir('inbox-link');local socket=dir..'/sock'
local app,child;local got={}
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error(label..'\n'..screen())
end
local function ask(command)
  local a=perm.request('bash',{command=command});a.serve_job=1;return perm.track(a)
end
local ok,why=xpcall(function()
  assert(control.start{socket=socket,notify_sink=function(n)got[#got+1]=n end,notify_inbox_after=0.2})
  local first=ask('make first')
  local second=ask('make second')
  await(function()return #got>0 end,'a notice')
  assert(got[1].count==2 and got[1].link=='bmux://inbox','several asks: the inbox itself')
  local third=ask('make third')
  await(function()return #got>1 end,'a second notice')
  assert(got[2].link=='bmux://inbox/'..third,'one ask: its own link: '..tostring(got[2].link))

  -- the terminal client, in this process
  app=require('bmux.tui').new{socket=socket,link=Link.parse(Link.url(second))};app:start()
  local ui=app.threads
  await(function()return ui.inbox_open and #ui.inbox==3 end,'the link opens the inbox')
  local function at()return (ui.inbox[ui.inbox_index]or{}).id end
  assert(at()==second,'on the ask it names, not the first')
  approvals.decide(first,'deny');ui:load_inbox()
  await(function()return #ui.inbox==2 end,'the list changed')
  assert(at()==second,'the selection stays on its ask')
  ui:open_ask('perm:gone-1')
  await(function()return ui.message and ui.message:find('no longer waits',1,true)end,'a dead link says so')
  assert(at()==nil,'and selects nothing')
  ui:input{type='key',key='char',char='a'}
  assert(ui.message=='No pending approval'and perm.pending[second]and perm.pending[third],'so a key answers nothing')
  ui:load_inbox();await(function()return not ui.inbox_loading end,'reloaded')
  assert(at()==nil,'a refresh does not select one either')
  ui:input{type='key',key='char',char='j'};assert(at()==second,'a key does')
  -- a question lives on its thread
  ui.client.open_questions=function(_,cb)cb(nil,{questions={{id='q:x-1',thread_id='t_asks'}}})end
  ui:open_ask('q:x-1');assert(ui.selected_id=='t_asks'and not ui.message:find('no longer',1,true))
  app:close();app=nil

  -- the command a person types, with the link before or after the options
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux '..q(Link.url(third))..' --socket '..q(socket)},
    cols=120,rows=24,history=8,env=env})
  await(function()return screen():find('Bmux | Inbox | 2 pending',1,true)and screen():find('>%[serve%][^\n]*make third')end,
    'boggart bmux <link> opens on the ask')
  assert(perm.pending[second].decision==nil and perm.pending[third].decision==nil,'nothing was answered')
  child:close();child=nil
  local r=sys.exec('env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' '..q(uv.exepath())
    ..' bmux --socket '..q(socket)..' '..q('bmux://inbox/x?decision=allow')..' 2>&1',60)
  assert(r.code==2 and r.out:find('names no inbox item',1,true),'a link with more in it is refused: '..tostring(r.code)..' '..tostring(r.out))
  assert(perm.pending[second]and perm.pending[third])
  approvals.decide(second,'deny');approvals.decide(third,'deny')
end,debug.traceback)
if app then app:close()end
if child then pcall(child.close,child)end
control.stop();uv.run('nowait');sys.rmtree(dir)
assert(ok,why)
print('inbox_link: a notice links to its ask; following the link shows it and answers nothing')
return 0
