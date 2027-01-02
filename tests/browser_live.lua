-- BMUX-48/49: the page itself, for a pane that shows it (lua/browserlive.lua): the
-- pictures a viewer gets, what bounds them, and the pointer, wheel and key events
-- it sends back. Against the stand-in browser, which hands out pictures under
-- Chrome's own rules; tests/studio_browser_real.lua goes through this with a real one.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local Live=require 'browserlive'

-- ---- 1. the rules, with a browser and a server made of tables ---------------------
do
  local posted,server={},{open={},owed={},said={}}
  function server:clients(c)return self.open[c]and 1 or 0 end
  function server:backlog(c)return self.owed[c]or 0 end
  function server:close_streams(c)self.open[c]=nil end
  function server:broadcast(_,text,c)self.said[#self.said+1]={c,json.decode(text)};return 1 end
  local b={name='p',post=function(_,method,params)posted[#posted+1]={method=method,params=params};return true end,_moved=function()end}
  local live=Live.of(b)
  local function count(method)local n=0;for _,p in ipairs(posted)do if p.method==method then n=n+1 end end;return n end
  local function view(opts)local c,first,code=live:watch(server,opts or{});if c then server.open[c]=true end;return c,first,code end
  local shot=0
  local function picture()shot=shot+1;live:frame{sessionId=shot,data='AAAA',metadata={deviceWidth=756,deviceHeight=469}}end

  local one=assert(view())
  assert(count('Page.startScreencast')==1 and #server.said==0)
  picture()
  assert(#server.said==1 and server.said[1][1]==one and server.said[1][2].width==756 and server.said[1][2].scale==1)
  assert(count('Page.screencastFrameAck')==1,'a picture that was taken is acknowledged')

  -- behind: nothing is sent and nothing acknowledged; then one picture, the newest
  server.owed[one]=1
  picture();picture()
  assert(#server.said==1 and count('Page.screencastFrameAck')==1,'nothing goes to a viewer that has not taken the last')
  server.owed[one]=0;live:_deliver()
  assert(#server.said==2 and server.said[2][2].seq==live.seq and count('Page.screencastFrameAck')==3)

  -- one that keeps up is not held back by one that does not
  local two=assert(view());live:_deliver();server.said={};server.owed[one]=1
  picture();picture()
  assert(#server.said==2 and server.said[1][1]==two and server.said[2][1]==two and count('Page.screencastFrameAck')==5)

  -- one that takes nothing for STALL_S is let go, and the rest stay
  local was=Live.STALL_S;Live.STALL_S=0;picture();Live.STALL_S=was
  assert(not server.open[one]and server.open[two]and live.casting)

  -- a Chrome without sendLastFrame stops at three: started again when there is room
  server.owed[two]=1;local casts=count('Page.startScreencast')
  picture();picture();picture()
  server.owed[two]=0;live:_deliver()
  assert(count('Page.startScreencast')==casts+1 and count('Page.stopScreencast')==1)

  -- too many viewers are refused; the ones there are not disturbed
  for _=2,Live.MAX_VIEWERS do assert(view())end
  local c,why,code=view();assert(not c and code=='busy'and why:find('viewers',1,true))
  -- the last to leave stops the pictures and what was kept of them
  server.open={};live:_prune()
  assert(next(live.viewers)==nil and not live.casting and live.picture==nil and not live.look and not live.retry)
  picture();assert(live.picture==nil,'a picture that comes late is not kept')

  -- a pane larger than a 4K screen gets fewer pixels per point, not a larger picture
  posted={};assert(live:input({{kind='size',value={width=4000,height=2125,scale=2}}},function(n)assert(n==1)end))
  assert(posted[2].params.width==4000 and posted[2].params.scale==1 and b.size.scale==1)
  posted={};assert(live:input({{kind='size',value={width=4000,height=2125,scale=2}}},function()end))
  assert(#posted==0,'the size it has already is not set again')

  local function plan(kind,value)local p,e=Live._plan({{kind=kind,value=value}},{scale=2});return p and p[1][2],e end
  local k=plan('key',{key='text',action='press',modifiers=0,unshifted=97,base_layout=97,text='a'})
  assert(k.type=='keyDown'and k.text=='a'and k.key=='a'and k.code=='KeyA'and k.windowsVirtualKeyCode==65)
  k=plan('key',{key='text',action='press',modifiers=1,unshifted=0xe9,base_layout=50,text='2'}) -- French AZERTY
  assert(k.key=='2'and k.code=='Digit2'and k.modifiers==8)
  k=plan('key',{key='text',action='press',modifiers=8,unshifted=97,base_layout=97,text='a',command='selectAll'})
  assert(k.type=='rawKeyDown'and not k.text and k.modifiers==4 and k.commands[1]=='selectAll','a shortcut types nothing')
  k=plan('key',{key='text',action='press',modifiers=6,unshifted=113,base_layout=113,text='@'})
  assert(k.type=='keyDown'and k.text=='@'and k.modifiers==0,'AltGr makes a character')
  k=plan('key',{key='text',action='press',modifiers=2,unshifted=51,base_layout=51,text='#'})
  assert(k.type=='keyDown'and k.text=='#'and k.modifiers==0,'so does Option on a Mac')
  k=plan('key',{key='text',action='press',modifiers=2,unshifted=102,base_layout=102,text='f'})
  assert(k.type=='rawKeyDown'and k.modifiers==1,'Alt+F is a shortcut')
  k=plan('key',{key='enter',action='repeat',modifiers=0});assert(k.text=='\r'and k.autoRepeat)
  k=plan('key',{key='left',action='release',modifiers=2});assert(k.type=='keyUp'and k.key=='ArrowLeft'and k.modifiers==1)
  local m=plan('mouse',{action='press',x=10.5,y=20,button='right',modifiers=4})
  assert(m.x==21 and m.y==40 and m.button=='right'and m.clickCount==1 and m.modifiers==2)
  m=plan('mouse',{action='wheel',x=1,y=1,dx=0,dy=-30});assert(m.type=='mouseWheel'and m.deltaY==-30)
  for _,bad in ipairs{{'key',{key='text'}},{'key',{key='nosuch',action='press'}},{'key',{key='text',action='press',text='\xff'}},
    {'key',{key='text',action='press',command='copy'}},{'mouse',{action='press',x=1,y=1}},{'mouse',{action='move',x=0/0,y=1}},
    {'mouse',{action='move',x=1e9,y=1}},{'mouse',{action='press',x=1,y=1,button='left',clicks=9}},{'paste',7},{'paste',('x'):rep(65537)},
    {'size',{width=10,height=10}},{'size',{width=800,height=600,scale=1/0}},{'dialog',{}},{'nosuch',1}}do
    local p,e=plan(bad[1],bad[2]);assert(p==nil and type(e)=='string',json.encode{bad[1]})
  end
  local many={};for i=1,65 do many[i]={kind='paste',value='x'}end
  assert(Live._plan(many)==nil and Live._plan{}==nil and Live._plan('x')==nil)
end

-- ---- 2. a serve, a browser and viewers on its socket -------------------------------
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=dofile('tests/scratch_guard.lua').dir('browser-live');local exe=uv.exepath()
assert(uv.fs_mkdir(dir..'/home',448))
local fake=assert(uv.fs_realpath('tests/fixtures/browser_fake_cdp.lua'))
local chrome=dir..'/fake-chrome'
local f=assert(io.open(chrome,'w'));f:write('#!/bin/sh\nexec '..q(exe)..' --eval '..q(fake)..'\n');f:close()
assert(uv.fs_chmod(chrome,493))
local daemons={}
local function serve(name,env)
  local socket=dir..'/'..name..'.sock'
  local d=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.'..name)..' BOGGART_BROWSER='..q(chrome)
    ..' '..(env or '')..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),240)
  daemons[#daemons+1]=d;return socket,d
end
local function await(check,label)
  local until_at=uv.hrtime()+30e9
  repeat uv.run('nowait');local v=check();if v then return v end;uv.sleep(2)until uv.hrtime()>until_at
  error((label or 'browser live deadline')..': '..daemons[#daemons]:result().out)
end
local Client=require 'terminal.client'
local function connect(socket,token)
  await(function()return uv.fs_stat(socket)end,'the serve socket')
  local client=Client.new{socket=socket,token=token,timeout_ms=30000}
  local c={client=client}
  function c.post(path,body)
    local out
    client:request('POST',path,body or{},function(why,value,status)out={why=why,value=value,status=status}end)
    await(function()return out end,path);return out.value or out.why.response,out.status,out.why
  end
  function c.eval(js)local v,s=c.post('/browser/p/eval',{js=js});assert(s==200,json.encode(v));return v.value end
  function c.input(...)return c.post('/browser/p/input',{events={...}})end
  -- a viewer that keeps up
  function c.watch(body)
    local v={frames={},said={}}
    v.request=client:request('POST','/browser/p/frames',body or{},function(why)v.ended=why or true end,function(_,raw)
      local m=json.decode(raw)
      if m.data then v.frames[#v.frames+1]=m;v.last=m else v.said[#v.said+1]=m end
    end)
    await(function()return v.said[1]or v.ended end,'a stream');return v
  end
  return c
end
-- a viewer that reads only when it is told to
local function slow(socket)
  local v={pipe=uv.new_pipe(false),bytes=0,parts={}}
  v.pipe:connect(socket,function(why)
    assert(not why,why)
    v.pipe:write('POST /browser/p/frames HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}')
    v.connected=true
  end)
  function v.read()v.pipe:read_start(function(_,d)if d then v.bytes=v.bytes+#d;v.parts[#v.parts+1]=d else v.ended=true end end)end
  function v.stop()v.pipe:read_stop()end
  function v.frames()local n=0;for _ in table.concat(v.parts):gmatch('"data":"[%w+/=]*"')do n=n+1 end;return n end
  await(function()return v.connected end,'a slow viewer');return v
end
local function rss(d)local r=proc.run('ps -o rss= -p '..d.pid,10);return tonumber(r.out:match('%d+'))end

local ok,failure=xpcall(function()
  local socket,daemon=serve('new')
  local c=connect(socket)

  -- no such page, and requests that are not requests
  local r,s=c.post('/browser/p/frames');assert(s==404 and r.code=='not_found',json.encode(r))
  r,s=c.input{kind='paste',value='x'};assert(s==404)
  r,s=c.post('/browser/p/open',{url='http://fake/'});assert(s==200)
  r,s=c.post('/browser/p/frames',{width=1,height=1});assert(s==400,json.encode(r))
  r,s=c.post('/browser/p/input');assert(s==400)
  -- one bad event and none of them reaches the page
  c.eval('seen()')
  r,s=c.input({kind='paste',value='x'},{kind='nosuch'});assert(s==400 and r.error:find('unknown event kind',1,true))
  assert(#c.eval('seen()').seen==0)

  -- nobody watches: the page changes and no picture is made
  c.eval('change(50)')
  local seen=c.eval('seen()');assert(seen.casting==false and seen.casts==0 and seen.sent==0)

  -- somebody does: the page as it is, at the size asked for, then what changes
  local a=c.watch{width=800,height=500,scale=2}
  assert(a.said[1].watching=='p')
  await(function()return a.last end,'the first picture')
  assert(a.last.width==800 and a.last.height==500 and a.last.scale==2 and a.last.format=='jpeg')
  assert(require('b64').decode(a.last.data):sub(1,2)=='\xff\xd8','a JPEG')
  seen=c.eval('seen()');local sizes={}
  for _,m in ipairs(seen.seen)do if m.method=='Emulation.setDeviceMetricsOverride'then sizes[#sizes+1]=m.params end end
  assert(#sizes==2 and sizes[1].width==1600 and sizes[1].height==1000 and sizes[2].width==800 and sizes[2].deviceScaleFactor==2 and sizes[2].scale==2)
  local n=#a.frames;c.eval('change(1)')
  await(function()return #a.frames>n end,'a picture of the change')
  assert(a.frames[#a.frames].seq>a.frames[1].seq)
  -- at rest: nothing more is made
  -- (once it has been asked again after its new size)
  await(function()local v=c.eval('seen()');return v.casts==2 and v.waiting==false end)
  local sent,got=c.eval('seen()').sent,#a.frames
  for _=1,20 do c.post('/browser/p/info')end
  assert(c.eval('seen()').sent==sent and #a.frames==got,'a page at rest makes no pictures')

  -- an agent's click still lands where its element is, and says so in points
  r,s=c.post('/browser/p/snapshot');assert(s==200)
  c.eval('seen()');r,s=c.post('/browser/p/click',{ref='e2'});assert(s==200)
  seen=c.eval('seen()').seen;assert(seen[1].params.x==40 and seen[1].params.y==60,json.encode(seen[1]))

  -- hands: in order, in one request
  r,s=c.input({kind='mouse',value={action='move',x=10,y=5}},{kind='mouse',value={action='press',x=10,y=5,button='left',buttons=1}},
    {kind='mouse',value={action='release',x=10,y=5,button='left'}},{kind='mouse',value={action='wheel',x=10,y=5,dx=0,dy=40}},
    {kind='key',value={key='text',action='press',modifiers=0,unshifted=104,base_layout=104,text='h'}},{kind='paste',value='hé\nllo'},
    {kind='compose',value='に'})
  assert(s==200 and r.accepted==7,json.encode(r))
  seen=c.eval('seen()').seen;local order={}
  for i,m in ipairs(seen)do order[i]=m.params.type or m.method end
  assert(table.concat(order,' ')=='mouseMoved mousePressed mouseReleased mouseWheel keyDown Input.insertText Input.imeSetComposition',table.concat(order,' '))
  assert(seen[2].params.x==20 and seen[2].params.y==10 and seen[4].params.deltaY==40 and seen[6].params.text=='hé\nllo')

  -- a second viewer of another size: the page takes it, and both see that page
  local b=c.watch{width=400,height=300,scale=1}
  await(function()return b.last and a.last.width==400 end,'the new size on both')
  assert(b.last.width==400 and a.last.height==300)
  r,s=c.input{kind='size',value={width=800,height=500,scale=2}};assert(s==200)
  await(function()return b.last.width==800 and a.last.width==800 end,'the last to ask sets it')

  -- Nothing on the page moves, so Chrome sends it as it was, fitted into the new
  -- window, and leaves it at that. It is asked again, and the old one is not shown.
  local function real(m)
    local jpeg=require('b64').decode(m.data);local h,w=string.unpack('>I2I2',jpeg,jpeg:find('\xff\xc0',1,true)+5);return w..'x'..h
  end
  await(function()return real(b.last)=='1600x1000'end,'a picture of the new size')
  c.eval('still(3)');n=#b.frames
  r,s=c.input{kind='size',value={width=700,height=500,scale=2}};assert(s==200)
  await(function()return b.last.width==700 end,'the page in its new size')
  for i=n+1,#b.frames do local m=b.frames[i];assert(real(m)==(m.width==700 and'1400x1000'or'1600x1000'),real(m)..' said to be '..m.width)end
  r,s=c.input{kind='size',value={width=800,height=500,scale=2}};assert(s==200)
  await(function()return b.last.width==800 and real(b.last)=='1600x1000'end)
  -- one that never gets there is shown as it is, and asked for no more
  c.eval('still(99)');r,s=c.input{kind='size',value={width=900,height=500,scale=2}};assert(s==200)
  await(function()return b.last.width==900 end,'what there is');assert(real(b.last)=='1600x1000')
  c.eval('still(0)');r,s=c.input{kind='size',value={width=800,height=500,scale=2}};assert(s==200)
  await(function()return b.last.width==800 and a.last.width==800 and real(b.last)=='1600x1000'end)

  -- one viewer goes: the other is not disturbed. Both go: the pictures stop, the size stays
  a.request:cancel();n=#b.frames;c.eval('change(1)')
  await(function()return #b.frames>n end,'the other still sees')
  b.request:cancel()
  await(function()return c.eval('seen()').casting==false end,'the pictures stop with the last viewer')
  c.eval('seen()');c.post('/browser/p/snapshot');c.post('/browser/p/click',{ref='e2'})
  assert(c.eval('seen()').seen[1].params.x==40,'the page keeps its size for an agent')

  -- a viewer that stops reading: Chrome is held back, the serve keeps one picture
  local before=rss(daemon)
  c.eval('fill(2000000)')
  local z=slow(socket)
  await(function()return c.eval('seen()').sent>=1 end,'the first picture for a slow viewer')
  for _=1,30 do c.eval('change(20)')end -- 600 changes, 1.2 GB of pictures if all were made
  seen=c.eval('seen()');assert(seen.sent<=4 and seen.waiting==true,'made '..seen.sent..' pictures')
  local grown=rss(daemon)-before
  -- a sanitizer keeps freed memory back, up to 256 MB of it
  assert(grown<(os.getenv('BOGGART_TEST_SANITIZER') and 320 or 64)*1024,'the serve grew by '..grown..' KiB behind a viewer that reads nothing')
  -- one that keeps up, beside it, sees everything it can take
  local w=c.watch();await(function()return w.last end);n=#w.frames;c.eval('change(1)')
  await(function()return #w.frames>n end,'a viewer beside a stalled one')
  w.request:cancel()
  -- it reads again and has the page as it is now, not the history
  z.read();await(function()return z.frames()>=2 and c.eval('seen()').waiting==false end,'the newest picture')
  assert(z.frames()<=12,'it got '..z.frames()..' pictures')
  z.pipe:close();await(function()return c.eval('seen()').casting==false end,'a viewer that hangs up')

  -- too large: a lower quality first, then it is said that it cannot be shown
  local big=c.watch();await(function()return big.last end)
  c.eval('fill(5000000)')
  await(function()return big.last and #big.last.data>2200000 or big.ended end,'a picture made smaller')
  seen=c.eval('seen()');assert(seen.quality==40 and #big.last.data<=Live.MAX_FRAME,json.encode(seen))
  c.eval('fill(20000000)');await(function()for _,m in ipairs(big.said)do if m.problem then return true end end end,'that it is too large')
  c.eval('fill(0)');n=#big.frames;c.eval('change(1)');await(function()return #big.frames>n end,'and it goes on after')

  -- the page asks something: it is told to viewers, a click it holds up is answered
  -- without waiting for that, and the answer lets the page go on
  c.eval('ask(sure?)')
  await(function()local m=big.said[#big.said];return m.dialog and m.dialog.message=='sure?'end,'the question')
  local late=c.watch();assert(late.said[1].dialog.type=='confirm','a viewer that comes later hears it too')
  local t=uv.hrtime();r,s=c.input{kind='mouse',value={action='press',x=1,y=1,button='left'}}
  assert(s==200 and uv.hrtime()-t<10e9,'an input request does not wait for the dialog')
  r,s=c.input{kind='dialog',value={accept=true}};assert(s==200)
  await(function()return big.said[#big.said].dialog==false end,'that it was answered')

  -- a token that may only read sees and does nothing here, as with snapshot
  -- (a request without one, on this private socket, is its owner's)
  local tokens=require 'servetokens';tokens.set_dir(dir..'/home/.new/serve')
  local reader=connect(socket,(assert(tokens.mint('read','looks'))))
  local _,rs=reader.post('/browser/p/frames');assert(rs==403,'a read-only token watched: '..tostring(rs))
  _,rs=reader.input{kind='paste',value='x'};assert(rs==403,'a read-only token typed: '..tostring(rs))
  -- nor does one that is for something else: a team, a shared session, a pane's
  -- code mode, a pairing code that was not redeemed; a write token does both
  c.eval('seen()')
  for _,scope in ipairs{'team','follow','code','pair'}do
    local secret=assert(scope=='pair'and tokens.pair('write',60)or scope~='pair'and tokens.mint(scope,'other'))
    local other=connect(socket,secret)
    for _,path in ipairs{'frames','input'}do
      local answer,status=other.post('/browser/p/'..path,path=='input'and{events={{kind='paste',value='x'}}}or{})
      assert(status==401 or status==403,'a '..scope..' token reached /'..path..': '..tostring(status)..' '..json.encode(answer))
    end
  end
  assert(#c.eval('seen()').seen==0,'and nothing of it reached the page')
  local writer=connect(socket,(assert(tokens.mint('write','types'))))
  _,rs=writer.input{kind='paste',value='x'};assert(rs==200);writer.watch().request:cancel()

  -- the session ends: every viewer is told
  r,s=c.post('/browser/p/close');assert(s==200)
  await(function()return big.ended and late.ended end,'the streams end')
  -- a browser that dies does the same, and input to it is refused
  c.post('/browser/p/open',{url='http://fake/'});local d=c.watch()
  local pid=proc.run('pgrep -P '..daemon.pid,10).out:match('%d+');uv.kill(tonumber(pid),'sigkill')
  await(function()return d.ended end,'a browser that died')
  r,s=c.input{kind='paste',value='x'};assert(s==404 or s==502)

  -- What a person types may be a password: it reaches the page and stays nowhere
  -- else. Not in the store, the events, the answers or the serve's output, also
  -- when it is refused, by the route or by the browser.
  do
    local quiet,qd=serve('quiet');local k=connect(quiet);local heard={}
    local MARK,SHOWN='zqTypedSecretqz','zqSessionqz'
    local events=k.client:request('GET','/events',nil,function()end,function(_,raw)heard[#heard+1]=raw end)
    local answers={}
    local function types(want,...)
      local v,status=k.input(...);assert(status==want,tostring(status)..' '..json.encode(v));answers[#answers+1]=json.encode(v)
    end
    -- the refused ones first: one that is accepted is the only record of the
    -- next half minute, and one that is refused always has its own
    types(404,{kind='paste',value=MARK})
    k.post('/browser/p/open',{url='http://fake/'})
    k.post('/browser/'..SHOWN..'/info') -- a request's path is kept: what the search has to find
    local viewer=k.watch()
    types(400,{kind='key',value={key='text',action='press',unshifted=122,base_layout=122,command=MARK}})
    types(400,{kind='key',value={key=MARK,action='press'}});types(400,{kind='key',value={key='text',action=MARK,text=MARK}})
    types(400,{kind=MARK,value=MARK});types(400,{kind='paste',value=MARK},{kind='size',value=MARK})
    types(400,{kind='mouse',value={action='press',x=1,y=1,button=MARK}})
    types(200,{kind='key',value={key='text',action='press',unshifted=122,base_layout=122,text=MARK}})
    types(200,{kind='paste',value=MARK});types(200,{kind='compose',value=MARK})
    assert(k.eval('has('..MARK..')')==true,'the page got it')
    k.eval('ask(sure?)');types(200,{kind='dialog',value={accept=true,text=MARK}})
    types(502,{kind='paste',value='REFUSED '..MARK})
    local raw;k.client:request('POST','/browser/p/input',{events=MARK},function(_,_,status)raw=status end)
    await(function()return raw end);assert(raw==400)
    k.post('/browser/p/close')
    await(function()return viewer.ended end,'the viewer to end')
    events:cancel();qd:kill('sigterm');qd:wait()
    for what,text in pairs{answers=table.concat(answers),events=table.concat(heard),output=qd:result().out,
      viewer=json.encode(viewer.said)}do assert(not text:find(MARK,1,true),'typed text is in the '..what..': '..text)end
    local shown,typed=0,{}
    local function look(at)
      local d=assert(uv.fs_scandir(at))
      while true do
        local name,kind=uv.fs_scandir_next(d);if not name then break end
        local path=at..'/'..name
        if kind=='directory'then look(path)elseif kind=='file'then
          local f=assert(io.open(path,'rb'));local text=f:read('a');f:close()
          if text:find(SHOWN,1,true)then shown=shown+1 end
          if text:find(MARK,1,true)then typed[#typed+1]=path end
        end
      end
    end
    look(dir..'/home/.quiet')
    assert(shown>0,'the search finds what the store does keep')
    assert(#typed==0,'typed text was kept in '..table.concat(typed,', '))
    assert(#heard>0,'the events stream said something')
  end

  -- a Chrome from before sendLastFrame: a viewer that was behind still ends up
  -- with the page as it is
  local old=serve('old','FAKE_BROWSER_OLD=1');local o=connect(old)
  o.post('/browser/p/open',{url='http://fake/'});o.eval('fill(2000000)')
  z=slow(old);await(function()return o.eval('seen()').sent>=1 end)
  o.eval('change(50)');seen=o.eval('seen()');assert(seen.sent<=4 and seen.casts==1,json.encode(seen)) -- one taken, three waiting
  z.read();await(function()return o.eval('seen()').casts==2 end,'started again')
  await(function()return z.frames()>=2 end);z.pipe:close()
end,debug.traceback)
for _,d in ipairs(daemons)do d:kill('sigterm')end
for _,d in ipairs(daemons)do d:wait()end
assert(ok,failure)
print('browser_live: ok');os.exit(0,true)
