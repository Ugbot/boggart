-- BMUX-49: the browser pane, the part that does not depend on what renders a
-- page. The layout keeps a browser view (a named session and its page), the
-- pane model drives the browser verbs from an address bar, and the real cTUI
-- opens, navigates and stops one through the serve's /browser routes against
-- a stand-in browser (tests/fixtures/browser_fake_cdp.lua). No window opens.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json'
local Address=require 'bmux.browseraddress';local Pane=require 'bmux.browserpane'
local Layout=require 'bmux.layout';local Snapshot=require 'bmux.snapshot';local Checkpoint=require 'bmux.checkpoint'

-- ---- addresses ----
for typed,url in pairs{['localhost:5173/a']='http://localhost:5173/a',['127.0.0.1:80']='http://127.0.0.1:80',
  ['[::1]:3000']='http://[::1]:3000',['app.localhost']='http://app.localhost',[' example.com/x?q=1 ']='https://example.com/x?q=1',
  ['http://example.com']='http://example.com',['about:blank']='about:blank'}do
  local got,why=Address.parse(typed);assert(got==url,typed..' -> '..tostring(got or why))
end
for _,typed in ipairs{'','two words','javascript:alert(1)','file:///etc/passwd','data:text/html,x','https://me:pw@example.com/',
  'https://example.com\\@evil.test/ x','http://'..('a'):rep(2100)}do
  local got,why=Address.parse(typed);assert(got==nil and type(why)=='string','refused: '..typed)
end

-- ---- the layout ----
local host=Layout.new{resolve=function(view)return view.kind=='browser'end}
local function command(op,fields)
  local c={host_id=host.host_id,revision=host.revision,op=op};for k,v in pairs(fields or {})do c[k]=v end
  return host:command(c)
end
local w=assert(command('workspace_create',{title='Web'})).workspaces[1];local s=w.surfaces[1]
local function add(view)return command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view=view})end
assert(add{kind='browser',session='docs',url='https://example.com/',title='Docs'})
for _,bad in ipairs{{kind='browser'},{kind='browser',session='a/b'},{kind='browser',session='docs',url='javascript:x'},
  {kind='browser',session='docs',terminal_id='t'},{kind='browser',session='docs',agent_id='a'},{kind='agent',agent_id='a',session='docs'}}do
  local value,why=add(bad);assert(not value and why.status==400,json.encode(bad))
end
local wire=json.decode(json.encode(host:snapshot()))
local valid=assert(Snapshot.validate(wire));local view=valid.workspaces[1].surfaces[1].tree.views[1]
assert(view.kind=='browser'and view.session=='docs'and view.url=='https://example.com/'and view.title=='Docs')
wire.workspaces[1].surfaces[1].tree.views[1].url='file:///etc/passwd';assert(not Snapshot.validate(wire))
-- it survives a saved session with no runtime of its own
local text=assert(Checkpoint.encode{v=1,layout=host:snapshot(),terminals={},agents={}})
local doc=assert(Checkpoint.decode(text))
local again=assert(Layout.restore(doc.layout,{resolve=function()return true end,
  remap=function(v)return {kind=v.kind,session=v.session,url=v.url}end}))
view=again:snapshot().workspaces[1].surfaces[1].tree.views[1]
assert(view.kind=='browser'and view.session=='docs'and view.url=='https://example.com/'and view.title=='Docs')

-- ---- the pane model, answers in the test's hands ----
local asked={}
local pane=Pane.new{session='docs',url='https://example.com/',refs='p',
  send=function(action,args,callback)asked[#asked+1]={action=action,args=args,callback=callback}end}
local function answer(action,result,why)
  local a=table.remove(asked,1);assert(a and a.action==action,'wanted '..action..', got '..tostring(a and a.action))
  a.callback(why,result);return a.args
end
local function key(k)pane:input(#k==1 and {type='key',key='char',char=k}or {type='key',key=k})end
local function shown(width,height)
  local out={};for _,l in ipairs(pane:lines(width or 60,height or 16))do
    assert(sys.width(l.text)<=(width or 60),'a line fits its pane');out[#out+1]=l.text
  end
  assert(#out<=(height or 16));return table.concat(out,'\n')
end
local function has(needle,what)local t=shown();assert(t:find(needle,1,true),(what or '')..' wanted '..needle..' in:\n'..t)end
pane:load();answer('info',nil,{message='no browser session docs',code='not_found'})
assert(pane:status()=='not running'and #asked==0,'looking at a pane starts nothing')
has('Enter opens https://example.com/')
key('enter');assert(answer('navigate',{}).url=='https://example.com/')
local TREE='page: https://example.com/\ntitle: T\n- RootWebArea "T" [ref=p1]\n  - text: "Hello [ref=p9]"\n'
  ..'  - link "More [ref=p7] \\"x\\"" [ref=p2]\n  - textbox "Name" [ref=p3]: "Ada"\n  - heading "End\\u001b[31m" [level=2] [ref=p4]'
local page_revision
local function page(back,forward)
  answer('info',{can_back=back,can_forward=forward})
  assert(answer('snapshot',{url='https://example.com/',title='T',snapshot=TREE,revision=page_revision}).refs=='p','the pane numbers its own refs')
end
page(true,false)
has('[<] > [R] https://example.com/');has('Hello [ref=p9]');has('textbox "Name": "Ada"')
assert(not shown():find('\27',1,true),'page text cannot reach the terminal as an escape')
-- controls: Tab walks them; the ref is the element's, not one its name claims
key('tab');key('enter');assert(answer('click',{}).ref=='p2');page(true,false)
key('tab');key('enter');has('Fill: _');key('A');key('b');key('enter')
local filled=answer('fill',{});assert(filled.ref=='p3'and filled.text=='Ab');page(true,false)
assert(pane.items[pane.selected].ref=='p3','the control just used stays selected')
-- a newer action drops the answers of the one it replaced
key('r');local old=table.remove(asked,1);assert(old.action=='reload');key('b')
old.callback({message='too late'});assert(not pane.error)
answer('back',{});page(false,true);has(' < [>][R]')
key('b');has('Nothing to go back to');assert(#asked==0)
-- find
key('/');for c in ('END'):gmatch('.')do key(c)end;key('enter')
assert(pane.match==5,'find is case-insensitive');key('/');key('z');key('enter');has('Not found: z')
-- devtools: console, network, closed
key('d');answer('console',{text='[log] hi'});has('-- console --');has('[log] hi')
key('d');answer('network',{text='GET 200 https://example.com/'});has('-- network --');has('GET 200')
key('d');assert(#asked==0 and not shown():find('-- network --',1,true))
-- a failed load keeps the page and says why; a bad address stays to be fixed
key('o');pane:input{type='key',key='ctrl',char='u'};pane:input{type='paste',text='nowhere.test\n'};key('enter')
assert(answer('navigate',nil,{message='navigate: ERR_NAME_NOT_RESOLVED',code='browser'}).url=='https://nowhere.test')
has('ERR_NAME_NOT_RESOLVED');has('Hello')
key('o');pane:input{type='key',key='ctrl',char='u'};pane:input{type='paste',text='a b'};key('enter')
assert(#asked==0);has('a b_');key('esc')
-- the mouse: the bar's buttons, and a control's own row
pane:click(4,0);answer('forward',{});page(true,true)
shown();local row;for y,i in pairs(pane.shown)do if pane.items[i].ref=='p2'then row=y end end
assert(row);pane:click(3,row);assert(answer('click',{}).ref=='p2');page(true,true)
for _,size in ipairs{{0,0},{1,1},{1,9},{3,2},{12,5},{200,60}}do shown(size[1],size[2])end
-- somebody else changes the page: read again when it is next drawn, not before
local function item(ref)for i,v in ipairs(pane.items)do if v.ref==ref then return i end end end
page_revision=7
key('u');page(true,true);pane:moved(7);shown();assert(#asked==0,'its own read already showed that change')
pane.selected=item('p2');pane:moved(8);assert(#asked==0,'nothing is asked for a pane nobody sees')
has('Hello');assert(pane:status()=='browser'and #asked==1,'what is shown stays while it is read again')
shown();assert(#asked==1,'and it is read once')
answer('info',{can_back=true,can_forward=true})
local other=TREE:gsub('ref=p([1-4])%]','ref=px%1]'):gsub('"Ada"','"Eve"'):gsub('Hello','Bye')
local late=table.remove(asked,1);assert(late.action=='snapshot'and late.args.refs=='px'and late.args.follow==true,'other letters than the ones on screen')
pane:activate(pane.selected);assert(answer('click',{}).ref=='p2','a click meanwhile means what is shown')
late.callback(nil,{url='https://example.com/',title='T',snapshot=other,revision=8});assert(not shown():find('Eve',1,true),'and the read it overtook is dropped')
page_revision=8;page(true,true);pane.selected=item('p3')
key('enter');has('Fill: _');pane:moved(9);shown();assert(#asked==0,'nothing moves under a field being filled')
key('esc');shown();answer('info',{can_back=true,can_forward=true});answer('snapshot',{url='https://example.com/',title='T',snapshot=other,revision=9})
has('textbox "Name": "Eve"');has('Bye');assert(pane.items[pane.selected].ref=='px3','the same field stays selected, whatever it says now')
pane:moved(10);shown();answer('info',{});assert(answer('snapshot',{url='https://example.com/',title='T',revision=10,
  snapshot='page: x\ntitle: T\n- RootWebArea "T" [ref=p1]\n  - text: "New"\n  - link "Else" [ref=p2]\n  - button "Name" [ref=p3]'}).refs=='p')
assert(pane.selected==nil,'another control in its place is not selected')
pane:moved(11);shown();answer('info',nil,{message='slow',code='browser'});shown()
assert(not pane.error and #asked==0,'a read nobody asked for fails without a word, and not again and again')
pane:gone();has('is not running');shown();assert(#asked==0)
pane:moved(12);shown();page_revision=12;page(false,false);has('textbox "Name": "Ada"')
pane:close()

-- ---- the real cTUI over the serve's routes ----
local terminal=require 'terminal';local proc=require 'proc'
local Client=require 'terminal.client';local LayoutClient=require 'bmux.client'
local dir=dofile('tests/scratch_guard.lua').dir('browser');local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local function q(t)return "'"..t:gsub("'","'\\''").."'"end
local chrome=dir..'/fake-chrome';local f=assert(io.open(chrome,'w'))
f:write('#!/bin/sh\nexec '..q(uv.exepath())..' --eval '..q(assert(uv.fs_realpath('tests/fixtures/browser_fake_cdp.lua')))..'\n');f:close()
assert(uv.fs_chmod(chrome,493))
local child,daemon,admin,layout
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+60e9 -- a hang bound, not an expectation
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen()..'\n'..(daemon and daemon:result().out or ''))
end
local function see(needle,label)await(function()return screen():find(needle,1,true)end,label or 'waiting for '..needle)end
local function good(fn)
  local done,why,result=false;fn(function(e,v)done=true;why=e;result=v end)
  await(function()return done end);assert(not why,why and why.message);return result
end
local function prefix(k)assert(child:write('\2'..k)==#k+1)end
local function views()
  local out={};local function walk(n)if n.type=='leaf'then for _,v in ipairs(n.views)do out[#out+1]=v end else walk(n.a);walk(n.b)end end
  for _,ws in ipairs(layout:view().workspaces)do for _,sf in ipairs(ws.surfaces)do walk(sf.tree)end end;return out
end
local ok,why=xpcall(function()
  daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
    ..' BOGGART_BROWSER='..q(chrome)..' SHELL=/bin/sh '..q(uv.exepath())..' serve --socket '..q(socket),280)
  await(function()
    if not uv.fs_stat(socket)then return false end
    local up,client=pcall(Client.new,{socket=socket});if not up then return false end
    local answered,failed=false;client:request('GET','/layout',nil,function(e)answered=true;failed=e end)
    await(function()return answered end);client:close();return not failed
  end,'the serve answers')
  admin=Client.new{socket=socket,timeout_ms=60000};layout=LayoutClient.new{socket=socket};good(function(cb)layout:start(cb)end)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=110,rows=30,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  see('| live')
  -- an empty host gets its workspace, the pane and the page
  prefix('U');see('Open a browser pane');child:write('fake:1/a\r')
  see('heading "At https://fake:1/a"');see('[R] https://fake:1/a')
  local v=views();assert(#v==1 and v[1].kind=='browser'and v[1].session=='web-1'and v[1].url=='https://fake:1/a',json.encode(v))
  -- a terminal splits beside it, and the pane comes back into focus
  prefix('%');await(function()return #views()==2 end,'a terminal beside the page')
  prefix('h');see('> Web web-1')
  -- an agent's refs on the same session outlive every read the pane makes
  local run=function(action,args)return good(function(cb)admin:request('POST','/browser/web-1/'..action,args,cb)end)end
  assert(run('snapshot').text:find('button "Go" [ref=e2]',1,true))
  child:write('o');see('Ctrl-U clears');child:write('\21http://fake/b\r');see('heading "At http://fake/b"')
  assert(run('snapshot',{interactive=true}).text:find('button "Go" [ref=e1]',1,true))
  child:write('b');see('heading "At https://fake:1/a"');see(' < [>][R]')
  child:write('f');see('heading "At http://fake/b"')
  assert(run('snapshot',{interactive=true}).text:find('button "Go" [ref=e1]',1,true))
  child:write('\t\r');child:write('d');see('[log] click at 20 30','the pane clicked and its console shows it')
  run('click',{ref='e1'})
  child:write('dd');child:write('\t\r');see('Fill: _');child:write('Ada\r');see('textbox "Name": "Ada"')
  -- what somebody else does to the page shows without a key: an agent's fill,
  -- its going elsewhere, a page that changes itself, its end and its return
  local field=run('snapshot',{interactive=true}).text:match('textbox "Name" %[ref=(e%d+)%]');assert(field)
  run('fill',{ref=field,text='Grace'});see('textbox "Name": "Grace"','the agent\'s fill')
  run('navigate',{url='http://fake/c'});see('heading "At http://fake/c"','the agent\'s page')
  run('eval',{js='later'});see('heading "Changed by itself"','the page\'s own change')
  run('close');see('web-1 is not running','the browser ended')
  run('open',{url='http://fake/d'});see('heading "At http://fake/d"','and came back')
  -- X stops the browser, not only its tab
  prefix('X');see('Stop browser session web-1');child:write('y')
  await(function()return #views()==1 end,'its tab is gone')
  assert(#good(function(cb)admin:request('GET','/browser',nil,cb)end).sessions==0,'and so is the session')
  prefix('q');await(function()return child:process_state().exited and child:process_state().eof end,'clean detach')
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
if daemon then daemon:kill('sigkill');daemon:wait()end
pcall(sys.rmtree,dir)
assert(ok,why)
print('bmux_browser_pane: addresses, layout kind, checkpoint, pane model and the cTUI pane pass')
return 0
