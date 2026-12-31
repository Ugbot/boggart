-- BMUX-48/49: a browser session's page in a Studio pane (core/browserview.lua),
-- through a real `boggart serve` and a stand-in browser: the picture is drawn in
-- the pane and nowhere else, a new size is asked for, menus lie over it, the
-- pointer and the keys reach the page while it has them and Studio when not.
local application=require 'core'
if package.config:sub(1,1)=='\\'then application.quit(true);return end
application.add_thread(function()
  local core=require 'core';local uv=require 'uv';local proc=require 'proc';local json=require 'json'
  local command=require 'core.command';local Client=require 'terminal.client';local terminal=require 'terminal'
  local shell=require 'shell';local View=require 'core.browserview'
  local dir=dofile('tests/scratch_guard.lua').dir('studio-browser')
  local daemon,session
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local function tick()core.redraw=true;coroutine.yield(0)end
  local function await(check,label)
    local until_at=system.get_time()+45
    repeat tick();local v=check();if v then return v end until system.get_time()>until_at
    error('Studio browser deadline: '..(label or '?')..'; serve: '..(daemon and daemon:result().out or ''))
  end
  local function key(name,mods)
    system._test_event{type='keypressed',key=name,modifiers=mods or 0};system._test_event{type='keyreleased',key=name,modifiers=mods or 0}
  end
  local CMD=(rawget(_G,'PLATFORM')or''):lower():find('mac',1,true)and terminal.SUPER or terminal.CTRL
  -- the modifier goes down first, as on a keyboard: core.keymap follows it
  local function chord(name,mods,down)
    system._test_event{type='keypressed',key=down,modifiers=mods};key(name,mods)
    system._test_event{type='keyreleased',key=down,modifiers=0}
  end
  local function cmd(name)chord(name,CMD,CMD==terminal.SUPER and'Left GUI'or'Left Ctrl')end
  local function typed(name,text)
    system._test_event{type='keypressed',key=name};system._test_event{type='textinput',text=text};system._test_event{type='keyreleased',key=name}
  end
  local function mouse(kind,x,y,extra)
    local e={type=kind,button=1,x=math.floor(x),y=math.floor(y)};for k,v in pairs(extra or{})do e[k]=v end;system._test_event(e)
  end
  local function click(x,y)mouse('mousepressed',x,y);mouse('mousereleased',x,y)end
  local shots=0
  local function pixel()
    shots=shots+1;local path=dir..'/shot-'..shots..'.bmp';assert(system.save_screenshot(path))
    local f=assert(io.open(path,'rb'));local bmp=f:read('a');f:close()
    local start,bw,bh,bits=string.unpack('<I4',bmp,11),string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23),string.unpack('<I2',bmp,29)
    local size=bits//8;local stride=((bw*bits+31)//32)*4
    return function(x,y)
      x,y=math.floor(x),math.floor(y);local row=bh>0 and bh-1-y or y
      local b,g,r=bmp:byte(start+row*stride+x*size+1,start+row*stride+x*size+3)
      return r>180 and g<90 and b<90 and'red'or b>180 and r<90 and g<90 and'blue'or'other'
    end
  end
  local ok,err=xpcall(function()
    -- ---- the picture decoder ----
    local jpeg=dofile('tests/fixtures/jpeg.lua')(40,24,'red')
    local function decode(data,b64)local job=renderer.image_decode(data,b64);await(function()return job:done()end,'a decoded picture');return job:result()end
    local image=assert(decode(require('b64').encode(jpeg),true));local w,h=image:size();assert(w==40 and h==24)
    image:close();image=assert(decode(jpeg))
    image:close();image:close();assert(image:size()==nil,'a closed picture is gone')
    assert(not pcall(renderer.image_decode,'',true))
    for _,bad in ipairs{'not base64 !!','AAAA'}do local img,why=decode(bad,true);assert(img==nil and type(why)=='string')end

    -- ---- a serve, its page and a layout that shows it ----
    assert(uv.fs_mkdir(dir..'/home',448));local socket,chrome=dir..'/sock',dir..'/fakechrome'
    local exe=require('core.agentlauncher').boggart_command()
    local f=assert(io.open(chrome,'w'))
    f:write('#!/bin/sh\nexec '..q(exe)..' --eval '..q(uv.cwd()..'/tests/fixtures/browser_fake_cdp.lua')..'\n');f:close()
    assert(uv.fs_chmod(chrome,493))
    daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' BOGGART_BROWSER='..q(chrome)
      ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),240)
    await(function()local i=uv.fs_lstat(socket);return i and i.mode&63==0 end,'the socket')
    local admin=Client.new{socket=socket,timeout_ms=30000}
    local function request(method,path,body)
      local out;admin:request(method,path,body,function(why,v,status)out={why=why,v=v,status=status}end)
      await(function()return out end,path);assert(not out.why,out.why and out.why.message);return out.v
    end
    local function eval(js)return request('POST','/browser/docs/eval',{js=js}).value end
    -- what the page was sent, until `check` is content with all of it
    local function sent(check,label)
      local all={};local waiting
      return await(function()
        if not waiting then waiting=true
          admin:request('POST','/browser/docs/eval',{js='seen()'},function(_,v)
            waiting=nil;for _,m in ipairs(v and v.value.seen or{})do all[#all+1]=m end
          end)
        end
        return check(all)
      end,label)
    end
    local function find(all,method,test)for _,m in ipairs(all)do if m.method==method and(not test or test(m.params))then return m.params end end end
    local function edit(op,args)
      local layout=request('GET','/layout');local c={op=op,host_id=layout.host_id,revision=layout.revision}
      for k,v in pairs(args or{})do c[k]=v end;return request('POST','/layout/commands',c)
    end
    local layout=edit('workspace_create',{title='Web'});local ws,s=layout.workspaces[1],layout.workspaces[1].surfaces[1]
    local at={workspace_id=ws.id,surface_id=s.id,pane_id=s.tree.id}
    local function where(t)for k,v in pairs(at)do if t[k]==nil then t[k]=v end end;return t end
    edit('view_add',where{view={kind='browser',session='docs',url='http://fake/',title='Docs'}})
    local why;require('core.bmuxlayout').join(socket,nil,function(e,v)why=e;session=v end)
    await(function()return session or why end,'the layout');assert(not why)
    local view=await(function()for _,v in pairs(session.pool)do if v:is(View)then return v end end end,'a browser view')
    assert(view:get_name()=='Docs')

    -- ---- not running: it says so and starts nothing; Enter opens it ----
    await(function()return view.pane.state=='off'end,'a session that does not run')
    assert(not view.stream and #request('GET','/browser').sessions==0 and core.active_view==view)
    key('Return')
    await(function()return view.image end,'a picture')
    assert(view.pane.state=='ready'and view.pane.url=='http://fake/')

    -- ---- the picture fills the pane, in its own pixels, and nothing else ----
    local want=view:wanted()
    await(function()return view.frame.width==want.width and view.frame.height==want.height end,'the size of the pane')
    local r=view.shown
    assert(math.abs(r.w-want.width*SCALE)<=1 and math.abs(r.h-want.height*SCALE)<=1)
    tick();local px=pixel();local first=px(r.x+r.w/2,r.y+r.h/2);assert(first=='red'or first=='blue',first)
    assert(px(r.x+3,r.y+3)==first and px(r.x+r.w-3,r.y+r.h-3)==first)
    assert(px(r.x+r.w/2,r.y-6)=='other'and px(r.x+r.w/2,r.y+r.h+6)=='other','the bar and the line below are Studio\'s')
    -- a change on the page is drawn; a page at rest is left alone
    local was=view.frame.seq;eval('change(1)')
    await(function()return view.frame.seq>was end,'the change')
    tick();local now=pixel()(r.x+r.w/2,r.y+r.h/2);assert(now=='red'or now=='blue')
    local calm=eval('seen()').casts -- asked again for a while after its new size
    await(function()
      local t=system.get_time();while system.get_time()<t+.5 do tick()end
      was=calm;calm=eval('seen()').casts;return calm==was
    end,'a page that has settled')
    was=view.frame.seq;local made=eval('seen()').sent
    for _=1,60 do tick()end
    assert(view.frame.seq==was and eval('seen()').sent==made,'a page at rest makes no pictures')

    -- ---- a menu lies over it, and the pointer is the menu's ----
    local bar=shell.menubar;bar:open_menu(bar.menus[1]);tick();tick()
    local mx,my=r.x+20,r.y+20
    local over=pixel()
    local covered=0;for y=r.y,r.y+r.h-1,8 do for x=r.x,r.x+r.w-1,8 do if over(x,y)=='other'then covered=covered+1 end end end
    assert(covered>20 and over(r.x+r.w-3,r.y+r.h-3)~='other','the menu is drawn over the page, the rest still shows: '..covered)
    eval('seen()');mouse('mousemoved',r.x+r.w-30,r.y+r.h-30);mouse('mousewheel',r.x+r.w-30,r.y+r.h-30,{amount=-1})
    for _=1,30 do tick()end
    assert(not find(eval('seen()').seen,'Input.dispatchMouseEvent'),'nothing reaches the page under a menu')
    if bar.open then key('Escape');tick()end;bar.open=nil;tick()

    -- ---- the pointer: points of the page, wherever the pane is ----
    mx,my=r.x+math.floor(100*SCALE),r.y+math.floor(50*SCALE)
    click(mx,my)
    local all
    sent(function(a)all=a;return find(a,'Input.dispatchMouseEvent',function(p)return p.type=='mouseReleased'end)end,'a click')
    local press=find(all,'Input.dispatchMouseEvent',function(p)return p.type=='mousePressed'end)
    local scale=want.scale
    assert(math.abs(press.x-100*scale)<=scale and math.abs(press.y-50*scale)<=scale and press.button=='left',json.encode(press))
    assert(view.raw_keys,'a click gives the page the keyboard')
    mouse('mousewheel',mx,my,{amount=-1})
    sent(function(a)return find(a,'Input.dispatchMouseEvent',function(p)return p.type=='mouseWheel'and p.deltaY>0 end)end,'the wheel')

    -- ---- the keys ----
    typed('H','h')
    local k=sent(function(a)return find(a,'Input.dispatchKeyEvent',function(p)return p.type=='keyDown'end)end,'a key')
    assert(k.text=='h'and k.code=='KeyH')
    cmd('A')
    k=sent(function(a)return find(a,'Input.dispatchKeyEvent',function(p)return p.commands end)end,'select all')
    assert(k.commands[1]=='selectAll'and not k.text)
    system.set_clipboard('from\r\nStudio é');cmd('V')
    k=sent(function(a)return find(a,'Input.insertText')end,'pasted text');assert(k.text=='from\nStudio é',k.text)
    system.set_clipboard('');cmd('C')
    await(function()return system.get_clipboard()=='chosen text'end,'the page\'s selection on the clipboard')
    system._test_event{type='textediting',text='に'}
    sent(function(a)return find(a,'Input.imeSetComposition',function(p)return p.text=='に'end)end,'a composition')
    system._test_event{type='textediting',text=''};system._test_event{type='textinput',text='日本'}
    k=sent(function(a)return find(a,'Input.insertText')end,'composed text');assert(k.text=='日本')
    -- Escape is the page's; Shift+Escape is not, and after it letters are Studio's
    key('Escape');sent(function(a)return find(a,'Input.dispatchKeyEvent',function(p)return p.key=='Escape'end)end,'Escape')
    eval('seen()');chord('Escape',terminal.SHIFT,'Left Shift');tick();assert(not view.raw_keys and core.active_view==view)
    typed('H','h');for _=1,20 do tick()end
    assert(not find(eval('seen()').seen,'Input.dispatchKeyEvent',function(p)return p.text or p.key=='Escape'end),'the page is not typed into')
    -- Studio's own chord works while the page has the keyboard
    key('Return');tick();assert(view.raw_keys)
    cmd('L');tick();assert(view.pane.edit and view.pane.edit.kind=='address'and not view.raw_keys)
    typed('F','fake.localhost/two')
    tick();assert(view.pane.edit.text=='fake.localhost/two','typing replaces the address');key('Return')
    await(function()return view.pane.state=='ready'and view.pane.url=='http://fake.localhost/two'end,'the new address')
    -- off macOS back is Alt+Left (docs/browser.md)
    if CMD==terminal.SUPER then cmd('[')else chord('Left',terminal.ALT,'Left Alt')end
    await(function()return view.pane.url=='http://fake/'end,'back')
    cmd('F');tick();typed('H','here');key('Return');for _=1,10 do tick()end
    assert(not view.pane.error,view.pane.error);cmd('F');tick();typed('H','nowhere');key('Return')
    await(function()return view.pane.error and view.pane.error:find('Not found',1,true)end,'what is not there')
    view.pane.error=nil

    -- ---- devtools take a part of the pane, and the page is asked to fit ----
    assert(view.raw_keys,'the page that had the keyboard has it again after the address and the search')
    chord('Escape',terminal.SHIFT,'Left Shift')
    typed('D','d');await(function()return view.pane.devtools and view.pane.log end,'the console')
    local less=view:wanted();assert(less.height<want.height)
    await(function()return view.frame.height==less.height end,'a page laid out for the room left')
    typed('D','d');await(function()return view.pane.devtools=='network'end,'the network list')
    typed('D','d');await(function()return not view.pane.devtools end,'no devtools')
    await(function()return view.frame.height==want.height end,'the whole pane again')

    -- ---- the pane is made narrower ----
    eval('seen()')
    edit('pane_split',where{direction='right',view={kind='browser',session='other'}})
    await(function()return session.applied_revision==session.client:view().revision and view.size.x*SCALE>0 and view:wanted().width<want.width end,'a split')
    local half=view:wanted()
    await(function()return view.frame.width==half.width and view.frame.height==half.height end,'the new size')
    tick();r=view.shown;px=pixel()
    assert(px(r.x+r.w-4,r.y+20)~='other'and px(r.x+r.w+12*SCALE,r.y+20)=='other','it ends where the pane ends')

    -- ---- the page asks something ----
    eval('ask(leave?)');await(function()return view.dialog end,'the question')
    tick();assert(not view.raw_keys);local yes
    await(function()for _,hit in ipairs(view.hits)do if hit.item.act=='no'then yes=hit;return true end end end)
    click(yes.x+yes.w/2,yes.y+yes.h/2)
    k=sent(function(a)return find(a,'Page.handleJavaScriptDialog')end,'the answer');assert(k.accept==false)
    await(function()return not view.dialog end)

    -- ---- text instead of the picture, and back ----
    view:act{act='text'};await(function()return #view.pane.items>0 and not view.stream end,'the page as text')
    tick();assert(view.text_rows and not view.shown)
    await(function()return eval('seen()').casting==false end,'no pictures for a text view')
    view:act{act='text'};await(function()return view.stream and view.shown end,'the picture again')

    -- ---- nobody sees it: no pictures are made; seen again, it is up to date ----
    shell.switch('edit');await(function()return eval('seen()').casting==false end,'a hidden pane stops the pictures')
    eval('change(3)');was=view.frame.seq;shell.switch('bmux')
    await(function()return view.stream and view.frame.seq~=was end,'the page as it is now')

    -- ---- the browser goes away and comes back ----
    request('POST','/browser/docs/close');await(function()return view.pane.state=='off'and not view.image and not view.stream end,'a session that ended')
    request('POST','/browser/docs/open',{url='http://fake/'});await(function()return view.image and view.stream end,'and is there again')
    -- its tab is closed: the connection goes, the browser stays for whoever else uses it
    local id=view.bmux_view_id
    local content=session:content();session:command('view_close',{pane_id=content:get_node_for_view(view).remote_id,view_id=id})
    await(function()return not session.pool[id]and view.closed end,'a closed tab')
    await(function()return eval('seen()').casting==false end);assert(#request('GET','/browser').sessions==1)

    -- ---- opened from Studio ----
    assert(command.perform('bmux:new-browser'));core.command_view:set_text('fake.localhost/new');key('Return')
    local new=await(function()for _,v in pairs(session.pool)do if v:is(View)and v.image and v~=view then return v end end end,'a page opened here')
    assert(new.pane.url=='http://fake.localhost/new'and new.session:find('^web%-%d+$'))
    request('POST','/browser/'..new.session..'/close')
    if session then session:disconnect()end
    assert(new.closed and not new.stream and not new.timer,'nothing stays behind')
    admin:close()
  end,debug.traceback)
  if daemon then daemon:kill('sigterm');daemon:wait(20000)end
  if not ok then io.stderr:write('FAIL '..tostring(err)..'\n');os.exit(1)end
  print('studio_browser_pane: ok');os.exit(0,true)
end)
