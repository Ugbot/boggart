-- BMUX-48/49 with an installed Chrome, headless, at two pixels a point: a page's
-- own layout, pixels and answers seen through a Studio pane. The same path against
-- a stand-in browser, with everything a pane does, is tests/studio_browser_pane.lua;
-- how fast it goes is tools/browserbench.lua. Skipped where there is no Chrome,
-- or one that cannot run because nobody is logged in to the machine.
local application=require 'core'
if package.config:sub(1,1)=='\\'then application.quit(true);return end
if not require('browser').find()then print('studio_browser_real: skipped (no Chrome here)');os.exit(77)end
application.add_thread(function()
  local core=require 'core';local uv=require 'uv';local proc=require 'proc';local json=require 'json'
  local Client=require 'terminal.client';local terminal=require 'terminal';local View=require 'core.browserview'
  local dir=dofile('tests/scratch_guard.lua').dir('studio-chrome');local daemon,session
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local function await(check,label)
    local until_at=system.get_time()+60
    repeat core.redraw=true;coroutine.yield(.005);local v=check();if v then return v end until system.get_time()>until_at
    error('real browser deadline: '..(label or '?')..'; serve: '..(daemon and daemon:result().out or ''))
  end
  local function key(name,mods)
    system._test_event{type='keypressed',key=name,modifiers=mods or 0};system._test_event{type='keyreleased',key=name,modifiers=mods or 0}
  end
  local MAC=(rawget(_G,'PLATFORM')or''):lower():find('mac',1,true)
  local CMD,DOWN=MAC and terminal.SUPER or terminal.CTRL,MAC and'Left GUI'or'Left Ctrl'
  local function cmd(name)
    system._test_event{type='keypressed',key=DOWN,modifiers=CMD};key(name,CMD);system._test_event{type='keyreleased',key=DOWN,modifiers=0}
  end
  local function typed(name,text)
    system._test_event{type='keypressed',key=name};system._test_event{type='textinput',text=text};system._test_event{type='keyreleased',key=name}
  end
  local shots=0
  local function pixel(x,y)
    shots=shots+1;local path=dir..'/shot-'..shots..'.bmp';assert(system.save_screenshot(path))
    local f=assert(io.open(path,'rb'));local bmp=f:read('a');f:close()
    local start,bw,bh,bits=string.unpack('<I4',bmp,11),string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23),string.unpack('<I2',bmp,29)
    x,y=math.floor(x),math.floor(y)
    local at=start+(bh>0 and bh-1-y or y)*(((bw*bits+31)//32)*4)+x*(bits//8)+1
    local b,g,r=bmp:byte(at,at+2)
    return r>180 and g<70 and b<70 and'red'or b>180 and r<70 and g<70 and'blue'or g>120 and r<70 and b<70 and'green'or r>200 and g>200 and b>200 and'white'or'other'
  end
  local ok,err=xpcall(function()
    system.set_window_size(1600,1400)
    local f=assert(io.open(dir..'/page.html','w'))
    f:write([[<!doctype html><title>Real page</title><style>body{margin:0;height:4000px;background:#fff}
#a{position:absolute;left:40px;top:30px;width:60px;height:40px;background:#e00000}
#t{position:absolute;left:40px;top:90px;width:300px}</style><div id=a></div><input id=t value="old text">
<script>a.onmousedown=e=>{a.style.background='#0000e0';window.at=[e.offsetX,e.offsetY]};
t.oninput=()=>{a.style.background=t.value=='new'?'#00a000':'#e00000'}</script>]]);f:close()
    assert(uv.fs_mkdir(dir..'/home',448));local socket=dir..'/sock'
    daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' SHELL=/bin/sh '
      ..q(require('core.agentlauncher').boggart_command())..' serve --socket '..q(socket),300)
    await(function()local i=uv.fs_lstat(socket);return i and i.mode&63==0 end,'the socket')
    local admin=Client.new{socket=socket,timeout_ms=60000}
    local function request(method,path,body)
      local out;admin:request(method,path,body,function(why,v)out={why,v}end)
      await(function()return out end,path);assert(not out[1],out[1]and out[1].message..' '..json.encode(out[1].response or{}));return out[2]
    end
    local function eval(js)return request('POST','/browser/real/eval',{js=js}).value end
    request('POST','/browser/real/open',{url='file://'..dir..'/page.html'})
    local function edit(op,args)
      local l=request('GET','/layout');local c={op=op,host_id=l.host_id,revision=l.revision}
      for k,v in pairs(args or{})do c[k]=v end;return request('POST','/layout/commands',c)
    end
    local w=edit('workspace_create',{title='Real'}).workspaces[1];local s=w.surfaces[1]
    edit('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view={kind='browser',session='real',title='Real'}})
    require('core.bmuxlayout').join(socket,nil,function(why,v)assert(not why,why and why.message);session=v end)
    local view=await(function()for _,v in pairs(session and session.pool or{})do if v:is(View)and v.shown then return v end end end,'the pane')
    local function fits()local a,b=view:wanted(),view.frame;return b and a.width==b.width and a.height==b.height end
    await(fits,'the size of the pane')

    -- the page is laid out for the pane and drawn in the screen's own pixels
    local size=view:wanted();local at=eval('[innerWidth,innerHeight,devicePixelRatio]')
    assert(at[1]==size.width and at[2]==size.height and at[3]==SCALE,json.encode(at)..' for '..json.encode(size))
    local iw,ih=view.image:size();assert(math.abs(iw-size.width*SCALE)<=1 and math.abs(ih-size.height*SCALE)<=1,iw..'x'..ih)
    local r=view.shown;local function on(x,y)return r.x+x*SCALE,r.y+y*SCALE end
    -- its edges are where the page puts them, to the pixel
    await(function()return pixel(on(70,50))=='red'end,'the box')
    assert(pixel(on(42,32))=='red'and pixel(on(97,67))=='red'and pixel(on(37,50))=='white'and pixel(on(103,50))=='white')
    assert(view.pane.title=='Real page')

    -- a click lands on the point under the pointer, and what it did is drawn
    local x,y=on(70,50);x,y=math.floor(x),math.floor(y)
    system._test_event{type='mousepressed',button=1,x=x,y=y};system._test_event{type='mousereleased',button=1,x=x,y=y}
    await(function()return pixel(on(70,50))=='blue'end,'the click')
    local hit=eval('window.at');assert(math.abs(hit[1]-30)<=1 and math.abs(hit[2]-20)<=1,json.encode(hit))

    -- the keyboard: a click in the field, all of it selected, typed over
    x,y=on(60,100);x,y=math.floor(x),math.floor(y)
    system._test_event{type='mousepressed',button=1,x=x,y=y};system._test_event{type='mousereleased',button=1,x=x,y=y}
    await(function()return eval('document.activeElement.id')=='t'end,'the field has the keyboard')
    cmd('A');cmd('C');await(function()return system.get_clipboard()=='old text'end,'the field\'s text on the clipboard')
    typed('N','n');typed('E','e');typed('W','w')
    await(function()return pixel(on(70,50))=='green'end,'what was typed: '..tostring(eval('t.value')))
    cmd('A');system.set_clipboard('from Studio é');cmd('V')
    await(function()return eval('t.value')=='from Studio é'end,'what was pasted')
    key('Left');key('Backspace');await(function()return eval('t.value')=='from Studioé'end,'the arrow and backspace')

    -- the wheel scrolls the page and the box goes out of the picture
    local wx,wy=on(200,200)
    system._test_event{type='mousewheel',x=math.floor(wx),y=math.floor(wy),amount=-3}
    await(function()return eval('scrollY')>100 end,'the wheel');await(function()return pixel(on(70,50))=='white'end,'the page scrolled')

    -- the window is made smaller: the page is laid out again for it
    local ww,wh=renderer.get_size();system.set_window_size(math.floor(ww*.7),math.floor(wh*.8))
    await(function()return view:wanted().width<size.width and fits()end,'the new size')
    assert(eval('innerWidth')==view:wanted().width and eval('devicePixelRatio')==SCALE)

    -- the page asks: it is answered from the pane, and the page goes on
    eval('setTimeout(()=>{document.title=confirm("Really?")?"yes":"no"},0)&&1')
    await(function()return view.dialog and view.dialog.message=='Really?'end,'the question');key('Return')
    await(function()return not view.dialog and eval('document.title')=='yes'end,'the answer')
    request('POST','/browser/real/close');session:disconnect();admin:close()
  end,debug.traceback)
  if daemon then daemon:kill('sigterm');daemon:wait(20000)end
  -- Chrome stops itself on a Mac nobody is logged in to (lua/browser.lua, _exited)
  if not ok and tostring(err):find('nobody is logged in',1,true)then print('studio_browser_real: skipped: '..tostring(err):match('[^\n]*'));os.exit(77)end
  if not ok then io.stderr:write('FAIL '..tostring(err)..'\n');os.exit(1)end
  print('studio_browser_real: ok');os.exit(0,true)
end)
