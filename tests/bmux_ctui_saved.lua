-- bmux_ctui_saved: the saved-tools pane and publishing through the inbox
-- (BBONE-180). A real `boggart serve` with two private tools, one of which has
-- an earlier revision, and the real `boggart bmux` in a terminal: Ctrl-B L
-- lists private and shared tools, Enter shows the revisions and what each
-- changed, P asks to publish and writes nothing, I goes to the ask in the one
-- approval inbox, and only an allow there puts the source in the shared folder.
-- Over HTTP: a stale revision, a second ask for one tool, a tool that changed
-- while its ask waited and a refusal all publish nothing.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc';local json=require 'json'
local Client=require 'bmux.threadclient';local tools=require 'tools';local util=require 'util'
local dir=dofile('tests/scratch_guard.lua').dir('ctui-saved');local socket=dir..'/sock'
local home=dir..'/server/.boggart';local shared=dir..'/shared';local gdir=home..'/lua/tools'
assert(uv.fs_mkdir(dir..'/server',448));sys.mkdir_p(gdir)
local child,daemon,client
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
-- a serve that would let every gated call through still asks for a publish
local env='env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(home)..' BOGGART_SHARED_TOOLS='..q(shared)..' BOGGART_HEADLESS_POLICY=allow '
local function source(name,body,about)
  return tools.render_tool_file(name,about or 'says hello',{type='object',properties={who={type='string',default='bob'}}},body)
end
local function put(name,text)assert(util.write_file(gdir..'/'..name..'.lua',text));return tools.revision_of(text)end
put('greet',source('greet','return "hello "..tostring(args.who)'))
require('toolrevisions').archive(gdir,'greet')
local greet=put('greet',source('greet','local who = tostring(args.who)\nreturn "good day "..who'))
local other=put('other',source('other','return "other"','says \27[31mother'))
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>deadline
  error((label or 'deadline')..'\n'..screen())
end
local function has(text)return screen():find(text,1,true)~=nil end
local function write(text)assert(child:write(text)==#text)end
local function send(method,path,body)
  local done,why,value=false,nil,nil
  client:request(method,path,body,function(e,v)done,why,value=true,e,v end)
  await(function()return done end,method..' '..path);return value,why
end
local function get(path)local v,why=send('GET',path);assert(not why,why and tostring(why.message));return v end
local function saved()return get('/tools/saved')end
local function names(list)local o={};for _,t in ipairs(list)do o[#o+1]=t.scope..':'..t.name end;return table.concat(o,' ')end
local function review(name)for _,r in ipairs(saved().reviews)do if r.name==name then return r end end end
local function status_of(why)return why and why.status end
local ok,why=xpcall(function()
  daemon=proc.start('cd '..q(dir..'/server')..' && exec '..env..q(uv.exepath())..' serve --socket '..q(socket),240)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end,'serve socket')
  client=Client.new{socket=socket}
  local s=saved()
  assert(names(s.private)=='global:greet global:other'and #s.shared==0 and #s.reviews==0,names(s.private))
  assert(s.private[1].revision==greet and s.private[1].in_use==true and not s.private[2].description:find('\27',1,true))
  local one=get('/tools/saved/global/greet')
  assert(#one.revisions==2 and one.revisions[1].id==greet and one.revisions[1].current==true and one.sample_args.who=='bob')
  local d=get('/tools/saved/global/greet/diff')
  assert(d.to==greet and d.from==one.revisions[2].id and d.added>0 and d.removed>0,json.encode(d))
  d=get('/tools/saved/global/greet/diff?to='..one.revisions[2].id);assert(d.from==json.null and d.removed==0,'the first revision has nothing before it')
  for _,bad in ipairs{'/tools/saved/global/nope','/tools/saved/etc/greet','/tools/saved/global/..%2fgreet','/tools/saved/global/greet/diff?to=ffff','/tools/saved/shared/greet'}do
    local _,e=send('GET',bad);assert(status_of(e)==404,bad..' '..tostring(status_of(e)))
  end

  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=130,rows=30,history=32,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return has('Bmux |')and has('live')end,'bmux up')
  write('\2L');await(function()return has('Bmux | Saved tools')and has('Private:')and has('greet')and has('other')end,'Ctrl-B L lists the private tools')
  write('\r');await(function()return has('Saved tools | global greet')and has('+ ')and has('good day')and has('live')end,'Enter shows the revisions and the diff')
  write('j');await(function()return has('the first revision, ')and has('hello ')and not has('good day')end,'the older revision')
  write('q');await(function()return has('Private:')end,'back to the list')
  write('P');await(function()return has('Publish greet')and has('"who"')end,'P asks for a test run\'s arguments')
  write('\r');await(function()return has('waits in the inbox: I opens it')and has('[waits in the inbox]')end,'the publish waits')
  assert(sys.stat(shared..'/greet.lua')==nil,'nothing is shared yet')
  local items=get('/approvals').approvals
  assert(#items==1 and items[1].tool=='publish_tool'and items[1].args.name=='greet'and #items[1].diff.hunk>0,json.encode(items))
  assert(review('greet').id==items[1].id)
  local _,again=send('POST','/tools/saved/global/greet/publish',{expected_revision=greet})
  assert(status_of(again)==409,'one ask per tool')
  write('I');await(function()return has('Bmux | Inbox | 1 pending')and screen():find('>%[serve%] publish_tool')end,'I opens the inbox on the ask')
  write('a');await(function()return review('greet').state=='published'end,'allowed in the inbox')
  s=saved();assert(names(s.shared)=='shared:greet'and names(s.private)=='global:other'and s.shared[1].revision==greet,names(s.shared))
  assert(util.read_file(shared..'/greet.lua'):find('good day',1,true),'the source that was read is what is shared')
  write('q');await(function()return has('Bmux | Threads')or has('j/k select')end,'out of the inbox')
  write('q\2L');await(function()return has('Shared:')and has('shared   greet')end,'the pane lists it as shared')

  -- what publishes nothing
  local _,e=send('POST','/tools/saved/global/other/publish',{expected_revision='000000000000'})
  assert(status_of(e)==409,'not the live revision')
  _,e=send('POST','/tools/saved/global/other/publish',{});assert(status_of(e)==400)
  _,e=send('POST','/tools/saved/shared/greet/publish',{expected_revision=greet});assert(status_of(e)==400)
  _,e=send('POST','/tools/saved/global/other/publish',{expected_revision=other,cases={{args='x'}}});assert(status_of(e)==400)
  local r=assert(send('POST','/tools/saved/global/other/publish',{expected_revision=other,cases={{args={}}}})).review
  await(function()return #get('/approvals').approvals==1 end,'asked')
  send('POST','/approvals/'..r.id:gsub(':','%%3A'),{decision='deny',reason='no'})
  await(function()return review('other').state=='refused'end,'refused')
  assert(sys.stat(shared..'/other.lua')==nil and sys.stat(gdir..'/other.lua')=='file','a refusal leaves it private')
  r=assert(send('POST','/tools/saved/global/other/publish',{expected_revision=other,cases={{args={}}}})).review
  await(function()return #get('/approvals').approvals==1 end,'asked again')
  put('other',source('other','return "something else"'))
  send('POST','/approvals/'..r.id:gsub(':','%%3A'),{decision='allow'})
  await(function()return review('other').state=='refused'end,'changed while it waited')
  assert(review('other').result:find('revision conflict',1,true)and sys.stat(shared..'/other.lua')==nil,review('other').result)
  -- many publishes one after another: the oldest finished ones are forgotten,
  -- the one that waits is not
  local rev=saved().private[1].revision
  for n=1,18 do
    r=assert(send('POST','/tools/saved/global/other/publish',{expected_revision=rev})).review
    await(function()return #get('/approvals').approvals==1 end,'publish '..n)
    send('POST','/approvals/'..r.id:gsub(':','%%3A'),{decision='deny'})
    await(function()return review('other').state=='refused'end,'refused '..n)
  end
  assert(#saved().reviews<=16)
  -- a serve that stops does not wait for an answer
  assert(send('POST','/tools/saved/global/other/publish',{expected_revision=rev}))
  await(function()return #get('/approvals').approvals==1 end,'one more waits')
  uv.kill(daemon.pid,'sigterm');await(function()return daemon:poll()~='running'end,'the serve stops with a publish waiting')
end,debug.traceback)
if child then child:close()end
if client then client:close()end
if daemon and not daemon.done then
  uv.kill(daemon.pid,'sigterm')
  if not ok then uv.sleep(200);uv.kill(daemon.pid,'sigterm')end
  daemon:wait()
end
uv.run('nowait');sys.rmtree(dir)
assert(ok,why)
print('bmux_ctui_saved: private and shared tools, their revisions and diffs; publishing waits in the inbox and an allow there is what shares it')
return 0
