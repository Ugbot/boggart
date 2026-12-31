-- A browser session's page inside the window (BMUX-48, BMUX-49).
--
-- The page is not drawn here and no browser is linked in. Headless Chrome draws
-- it, the same page an agent on the session drives, and the serve passes its
-- pictures on (lua/browserlive.lua). This view is one of Studio's own: it draws
-- the newest picture like any other image, so menus, dialogs, tabs, splits and
-- zoom work over it as over everything else, and sends the pointer and the keys
-- back. docs/adr/studio-browser-pane.md says why.
--
-- The address, history, find and devtools are bmux.browserpane's, shared with the
-- terminal interface. Ctrl/Cmd chords of Studio reach Studio first, as in a
-- terminal pane; Shift+Escape takes the keyboard back from the page.
local core=require 'core'
local command=require 'core.command'
local common=require 'core.common'
local config=require 'core.config'
local keymap=require 'core.keymap'
local style=require 'core.style'
local widgets=require 'core.widgets'
local View=require 'core.view'
local Input=require 'core.terminalinput'
local Pane=require 'bmux.browserpane'
local json=require 'json';local uv=require 'uv'
local BrowserView=View:extend()

local RETRY_MS=1000    -- before a stream that broke is asked for again
local REFUSED_MS=10000 -- and one the serve refused
local SIZE_MS=80       -- between two sizes while a divider is dragged
-- Every request leaves a record of about 11 KB in the serve's database, so a hand
-- that moves all the time is not a request for every event.
local HOVER_MS=50      -- between two moves of a pointer that holds no button
local STEP_MS=25       -- between two steps of a drag or the wheel
local MAX_WAITING=256  -- events kept while the page is busy
local PASTE,PASTE_MAX=16384,1048576 -- bytes of text in one event, and in all
local BUTTON={left=1,right=2,middle=4}
local MAC=(rawget(_G,'PLATFORM')or''):lower():find('mac',1,true)~=nil

local function clean(s)return (tostring(s or ''):gsub('[%z\1-\31\127]',' '):gsub('\194[\128-\159]',' '))end

function BrowserView:new(opts)
  BrowserView.super.new(self)
  self.session,self.title,self.hub=opts.session,opts.title or 'Browser '..opts.session,opts.hub
  self.events,self.hits,self.held,self.mouse={},{},0,{}
  self.input=Input.new(nil,nil,system.get_clipboard,function(kind,value)return self:typed(kind,value)end)
  self.pane=Pane.new{session=opts.session,url=opts.url,pictures=true,changed=function()core.redraw=true end,
    send=function(action,args,done)self.hub:_send(opts.session,action,args,done)end}
  self.hub:add(self,self.pane)
  self.pane:load() -- shows a page that is open; starts nothing
end
function BrowserView:get_name()return self.title end
function BrowserView:is_text_input()return true end
function BrowserView:try_close(done)
  if not self.closed then
    self.closed=true
    self:unwatch()
    if self.timer then self.timer:close();self.timer=nil end
    if self.image then self.image:close();self.image=nil end
    self.events,self.next,self.job={},nil,nil
    self.hub:drop(self)
  end
  done()
end

-- ---- layout --------------------------------------------------------------------------

function BrowserView:bar_height()return widgets.height(style.font)+style.padding.y*2 end
function BrowserView:foot_height()return style.font:get_height()+style.padding.y end
-- the page's part of the pane, less the devtools below it
function BrowserView:area()
  local top,foot=self:bar_height(),self:foot_height()
  local h=math.max(0,self.size.y-top-foot)
  local tools=self.pane.pictures and self.pane.devtools and math.floor(h/3) or 0
  return self.position.x,self.position.y+top,self.size.x,h-tools,tools
end
-- the size this pane would have the page take, in points
function BrowserView:wanted()
  local _,_,w,h=self:area()
  w,h=math.floor(w/SCALE),math.floor(h/SCALE)
  if w<64 or h<64 then return nil end
  return {width=math.min(w,8192),height=math.min(h,8192),scale=common.clamp(SCALE,0.5,4)}
end
local function same(a,b)return a and b and a.width==b.width and a.height==b.height end
local function asked(a,b)return same(a,b)and a.scale==b.scale end
-- raw_keys sends every stroke here first (core.keymap); only while the page has them.
function BrowserView:give_keys(on)
  if on~=nil then self.keys=on end
  self.raw_keys=self.keys==true and self.pane.pictures and self.pane.state~='off'and not self.pane.edit and not self.dialog
end
-- A menu or the command line lies over the page: the pointer is theirs.
local function covered()
  local shell=package.loaded.shell
  return core.active_view==core.command_view or shell and shell.menubar and shell.menubar.open
end
-- Is anybody able to see it? A tab behind another, a pane beside a zoomed one and
-- another workspace are not in the tree or not in front.
function BrowserView:on_screen()
  local node=core.root_view.root_node:get_node_for_view(self)
  return node~=nil and node.active_view==self and self.size.x>0 and self.size.y>0
end

-- ---- the page's pictures ----------------------------------------------------------------

function BrowserView:unwatch()
  local stream=self.stream;self.stream=nil
  if stream then stream:cancel()end
end
function BrowserView:later(ms)
  if self.timer or self.closed then return end
  local t=uv.new_timer();self.timer=t
  t:start(math.max(1,math.ceil(ms)),0,function()
    if self.timer==t then self.timer=nil end
    t:close();self:pump()
  end)
end
function BrowserView:watch()
  if self.stream or self.closed or uv.now()<(self.retry or 0)then return end
  local size=self:wanted();if not size then return end
  self.asked=size
  local stream={};self.stream=stream
  local request=self.hub:request('POST','/browser/'..self.session..'/frames',size,function(why)
    if self.stream~=stream then return end
    self.stream=nil;self.dialog=nil
    local code=why and type(why.response)=='table'and why.response.code
    if code=='not_found'then self.pane:gone()
    elseif why and why.status==404 then
      -- a serve from before there were pictures: its text is still there
      self.pictureless=true;self.pane:show_text(true)
    elseif why and why.status then self.problem=clean(type(why.response)=='table'and why.response.error or why.message)end
    local wait=why and why.status and REFUSED_MS or RETRY_MS
    self.retry=uv.now()+wait;self:later(wait);core.redraw=true
  end,function(event,raw)if event=='message'and self.stream==stream then self:receive(raw)end end)
  function stream:cancel()request:cancel()end
end
function BrowserView:receive(raw)
  if not self:on_screen()then self:unwatch();return end
  local ok,m=pcall(json.decode,raw)
  if not ok or type(m)~='table'then return end
  if type(m.data)=='string'and type(m.width)=='number'and type(m.height)=='number'and m.width>0 and m.height>0 then
    -- one is decoded at a time; of those that come meanwhile the last is enough
    self.next=m;self.problem=nil;self:decode()
  elseif m.dialog~=nil then
    self.dialog=type(m.dialog)=='table'and m.dialog or nil
    if self.dialog then
      self.reply=self.dialog.type=='prompt'and clean(self.dialog.default)or nil
      -- the page takes nothing until it is answered
      self.events={}
    end
  elseif m.problem then self.problem=clean(m.problem)end
  core.redraw=true
end
function BrowserView:decode()
  if self.job or not self.next then return end
  local m=self.next;self.next=nil
  local ok,job=pcall(renderer.image_decode,m.data,true)
  if ok then self.job={work=job,width=m.width,height=m.height,seq=m.seq}else self.problem='The picture cannot be shown'end
end
-- Not from draw(): the picture replaced is freed at once, and the frame being
-- built must not point at it.
function BrowserView:take_picture()
  local job=self.job
  if not job or not job.work:done()then return end
  self.job=nil
  local image=job.work:result()
  if image then
    if self.image then self.image:close()end
    self.image,self.frame=image,{width=job.width,height=job.height,seq=job.seq}
  else self.problem='The picture cannot be shown'end
  core.redraw=true;self:decode()
end

function BrowserView:update()
  BrowserView.super.update(self)
  if self.closed then return end
  self:take_picture()
  local pane=self.pane
  -- a page that waits for an answer to its question answers nobody else
  if not self.dialog then pane:look()end
  if pane.edit~=self.editing then
    self.editing=pane.edit
    self.fresh=pane.edit~=nil and pane.edit.kind=='address' -- typing replaces it
  end
  local seen=self:on_screen()
  local page=pane.pictures and (pane.state=='ready'or pane.state=='loading'and pane.title~=nil)
  if seen and page then
    self:watch()
    local size=self:wanted()
    if self.stream and size and not asked(size,self.asked)and self.held==0 then
      local now=uv.now()
      if now>=(self.sized or 0)+SIZE_MS then self.sized=now;self.asked=size;self:say('size',size)
      else self:later(self.sized+SIZE_MS-now)end
    end
  else self:let_go();self:unwatch()end
  if pane.state=='off'then
    self.keys,self.held=false,0
    if self.image then self.image:close();self.image,self.frame=nil,nil end
  end
  self:give_keys()
end

-- ---- hands on the page ---------------------------------------------------------------------

-- Events wait here while a request is on its way, so there is one at a time and a
-- busy page is not run over: moves become the last one, wheel steps add up.
function BrowserView:say(kind,value)
  local last=self.events[#self.events]
  local v=last and last.kind==kind and last.value
  if v and kind=='mouse'and v.action==value.action and v.modifiers==value.modifiers then
    if value.action=='move'and v.buttons==value.buttons then v.x,v.y=value.x,value.y;return self:pump()end
    if value.action=='wheel'then
      v.x,v.y,v.dx,v.dy=value.x,value.y,common.clamp(v.dx+value.dx,-20000,20000),common.clamp(v.dy+value.dy,-20000,20000)
      return self:pump()
    end
  elseif v and (kind=='size'or kind=='compose')then last.value=value;return self:pump()end
  if #self.events>=MAX_WAITING then self.problem='The page is not answering';core.redraw=true;return end
  self.events[#self.events+1]={kind=kind,value=value}
  self:pump()
end
function BrowserView:pump()
  if self.sending or self.closed then return end
  -- what waits for the events before it (a copy, after the key that selected)
  while self.events[1]and self.events[1].kind=='call'do table.remove(self.events,1).value()end
  local first=self.events[1];if not first then return end
  local v=first.value
  if #self.events==1 and first.kind=='mouse'and (v.action=='move'or v.action=='wheel')then
    local due=(self.sent or 0)+(v.action=='move'and v.buttons==0 and HOVER_MS or STEP_MS)-uv.now()
    if due>0 then self:later(due);return end
  end
  local batch,bytes={},0
  while #batch<64 and self.events[1]and self.events[1].kind~='call'do
    local value=self.events[1].value
    bytes=bytes+(type(value)=='string'and #value or type(value.text)=='string'and #value.text or 0)
    if bytes>65536 and #batch>0 then break end
    batch[#batch+1]=table.remove(self.events,1)
  end
  self.sending,self.sent=true,uv.now()
  self.hub:request('POST','/browser/'..self.session..'/input',{events=batch},function(why)
    self.sending=false
    if self.closed then return end
    if why then
      local r=type(why.response)=='table'and why.response or {}
      if r.code=='not_found'then self.events={};self.pane:gone()
      else self.problem=clean(r.error or why.message)end
      core.redraw=true
    end
    self:pump()
  end)
end
-- The page has one size, and whoever uses it last sets it. Never with a button
-- down: a page laid out anew under a click would take it somewhere else.
function BrowserView:claim()
  if self.held==0 and self.frame and self.asked and not same(self.frame,self.asked)then self.asked=nil end
end
function BrowserView:paste(text)
  text=text:gsub('\r\n?','\n')
  if not utf8.len(text)then return end
  if #text>PASTE_MAX then self.problem='Too much to paste into a page: 1 MB at most';core.redraw=true;return end
  local at=1
  while at<=#text do
    local stop=at+PASTE<=#text and utf8.offset(text,0,at+PASTE)or #text+1
    self:say('paste',text:sub(at,stop-1));at=stop
  end
end
-- from core.terminalinput: keys with the text they made, and pasted text
function BrowserView:typed(kind,value)
  if kind=='paste'then self:paste(value)
  elseif kind=='key'and not value.composing then
    local text=value.text
    -- text with no key of its own (an input method, dictation, an emoji panel)
    if value.key=='text'and text and (utf8.len(text)or 0)>1
      or value.key=='text'and (value.unshifted or 0)==0 and (value.base_layout or 0)==0 then
      if text and text~=''and value.action~='release'then self:paste(text)end
    else
      self:say('key',{key=value.key,action=value.action,modifiers=(value.modifiers or 0)&15,text=text,
        unshifted=value.unshifted,base_layout=value.base_layout,command=value.command})
    end
  else return false end
  self:claim();return true
end

-- A button that is down when the page goes out of sight comes up again there.
function BrowserView:let_go()
  for _,button in ipairs{'left','right','middle'}do
    if self.held&BUTTON[button]~=0 then self:on_mouse_released(button,self.mouse.x or 0,self.mouse.y or 0)end
  end
end

-- What an editing shortcut means on this machine, for a browser that is not told
-- by any system (see COMMANDS in lua/browserlive.lua).
local EDITING=MAC and {['cmd+a']='selectAll',['cmd+z']='undo',['cmd+shift+z']='redo',
  ['cmd+left']='moveToBeginningOfLine',['cmd+right']='moveToEndOfLine',
  ['cmd+up']='moveToBeginningOfDocument',['cmd+down']='moveToEndOfDocument',
  ['cmd+shift+left']='moveToBeginningOfLineAndModifySelection',['cmd+shift+right']='moveToEndOfLineAndModifySelection',
  ['cmd+shift+up']='moveToBeginningOfDocumentAndModifySelection',['cmd+shift+down']='moveToEndOfDocumentAndModifySelection',
  ['cmd+backspace']='deleteToBeginningOfLine',['ctrl+a']='moveToBeginningOfLine',['ctrl+e']='moveToEndOfLine',['ctrl+k']='deleteToEndOfLine'}
  or {['ctrl+a']='selectAll',['ctrl+z']='undo',['ctrl+y']='redo',['ctrl+shift+z']='redo'}
-- Off macOS a browser's own chords are Ctrl ones, which a pane that takes raw keys
-- would send to the page; they are taken here first.
local CHORDS=MAC and {['cmd+x']='browser:cut'}or {['ctrl+l']='browser:address',['ctrl+r']='browser:reload',['f5']='browser:reload',
  ['alt+left']='browser:back',['alt+right']='browser:forward',['ctrl+f']='browser:find',['ctrl+g']='browser:find-next',
  ['ctrl+shift+g']='browser:find-previous',['ctrl+c']='browser:copy',['ctrl+x']='browser:cut',['ctrl+shift+i']='browser:devtools'}

function BrowserView:answer(accept)
  if not self.dialog then return end
  local text=self.dialog.type=='prompt'and accept and self.reply or nil
  if text and #text>PASTE then self.problem='Too long an answer: 16 KB at most';core.redraw=true;return end
  self.dialog,self.reply=nil,nil
  self:say('dialog',{accept=accept,text=text});core.redraw=true
end
function BrowserView:leave_page()
  if self.keys then self.input:focus(false)end
  self:give_keys(false);core.redraw=true
end
local function shorter(text)return (text:gsub('[%z\1-\127\194-\244][\128-\191]*$',''))end
local EDIT_KEYS={['return']='enter',['keypad enter']='enter',escape='esc',backspace='backspace'}
function BrowserView:on_key_pressed(stroke,event)
  local pane=self.pane
  if stroke:find('ctrl+alt+',1,true)then return false end
  local pasting=stroke=='cmd+v'or stroke=='ctrl+v'or stroke=='ctrl+shift+v'
  core.redraw=true
  if self.dialog then
    if stroke=='return'or stroke=='keypad enter'then self:answer(true)
    elseif stroke=='escape'then self:answer(false)
    elseif stroke=='backspace'and self.reply then self.reply=shorter(self.reply)
    elseif pasting and self.reply then self.reply=self.reply..clean(system.get_clipboard()or'')
    else return false end
    return true
  end
  if pane.edit then
    if pasting then self:on_text_input(system.get_clipboard()or'')
    elseif stroke=='cmd+a'or stroke=='ctrl+a'then self.fresh=true
    elseif stroke=='ctrl+u'or stroke=='cmd+backspace'or stroke=='backspace'and self.fresh then pane.edit.text='';self.fresh=false
    elseif EDIT_KEYS[stroke]then self.fresh=false;pane:input{type='key',key=EDIT_KEYS[stroke]}
    else return false end
    return true
  end
  if CHORDS[stroke]and command.perform(CHORDS[stroke])then return true,true end
  if self.raw_keys then
    if stroke=='shift+escape'then self:leave_page();return true,true end
    if stroke=='ctrl+v'and not MAC then self.input:flush();self:paste(system.get_clipboard()or'');return true,true end
    if EDITING[stroke]then
      local with={};for k,v in pairs(event or {})do with[k]=v end
      if event then with.command=EDITING[stroke];event=with end
    end
    return self.input:key_pressed(stroke,event)
  end
  if pasting or stroke:find('cmd+',1,true)then return false end
  if stroke=='return'or stroke=='keypad enter'then
    if pane.state=='ready'and pane.pictures then self:give_keys(true)else pane:input{type='key',key='enter'}end
    return true
  end
  local KEYS={tab='tab',['shift+tab']='tab',up='up',down='down',pageup='pageup',pagedown='pagedown'}
  if not pane.pictures and KEYS[stroke]then
    pane:input{type='key',key=KEYS[stroke],shift=stroke:find('shift+',1,true)~=nil};return true
  end
  return false
end
function BrowserView:on_key_released(_,event)if self.keys then self.input:key_released(event)end end
function BrowserView:flush_input()if self.keys then self.input:flush()end end
-- single keys of the pane, where the page's text is not shown
local PLAIN={o=true,b=true,f=true,r=true,u=true,d=true,n=true,N=true,['/']=true}
function BrowserView:on_text_input(text)
  local pane=self.pane;core.redraw=true
  if self.dialog then if self.reply then self.reply=self.reply..clean(text)end;return end
  if pane.edit then
    if self.fresh then pane.edit.text='';self.fresh=false end
    pane:input{type='paste',text=text};return
  end
  if self.raw_keys then self.input:text_input(text);return end
  for _,code in utf8.codes(utf8.len(text)and text or'')do
    local c=utf8.char(code)
    if not pane.pictures or PLAIN[c]then pane:input{type='key',key='char',char=c}end
    if pane.edit then break end
  end
end
function BrowserView:on_text_editing(text)
  if not self.raw_keys then return end
  self.input:text_editing(text);self:say('compose',text)
end
function BrowserView:on_window_focus(focused)if not focused then self.input:focus(false)end end
function BrowserView:on_focus_lost()self.input:focus(false)end

-- ---- the pointer --------------------------------------------------------------------------------

-- a place in the window -> the same place on the page, in points
function BrowserView:point(x,y)
  local r,f=self.shown,self.frame
  if not r or not f then return end
  local px,py=(x-r.x)/r.w*f.width,(y-r.y)/r.h*f.height
  return common.clamp(px,-8192,8192),common.clamp(py,-8192,8192),x>=r.x and y>=r.y and x<r.x+r.w and y<r.y+r.h
end
local function mods()return (keymap.input_modifiers or 0)&15 end

function BrowserView:act(item)
  local pane=self.pane
  if item.act=='address'then pane:open_address()
  elseif item.act=='open'then pane:input{type='key',key='enter'}
  elseif item.act=='text'then self:leave_page();pane:show_text(pane.pictures)
  elseif item.act=='tools'then pane:toggle_devtools()
  elseif item.act=='yes'then self:answer(true)
  elseif item.act=='no'then self:answer(false)
  else pane.error=nil;pane:step(item.act)end
  core.redraw=true
end
function BrowserView:on_mouse_pressed(button,x,y,clicks)
  local pane=self.pane
  local item=widgets.hit(self.hits,x,y)
  if item then if button=='left'and not item.dim then self:act(item)end;return true end
  if button=='x1'then pane:step('back');return true elseif button=='x2'then pane:step('forward');return true end
  if pane.edit then pane.edit=nil;core.redraw=true end
  if self.text_rows and button=='left'and y>=self.text_rows.y then
    pane:click(0,math.floor((y-self.text_rows.y)/self.text_rows.h)+1);return true
  end
  local px,py,inside=self:point(x,y)
  local bit=BUTTON[button]
  if not inside or not bit or self.dialog or not pane.pictures then return false end
  self.problem=nil;self:give_keys(true)
  self.held=self.held|bit
  self:say('mouse',{action='press',x=px,y=py,button=button,buttons=self.held,clicks=common.clamp(clicks or 1,1,3),modifiers=mods()})
  core.redraw=true;return true
end
function BrowserView:on_mouse_released(button,x,y)
  local bit=BUTTON[button]
  if not bit or self.held&bit==0 then return end
  self.held=self.held&~bit
  local px,py=self:point(x,y)
  if px then self:say('mouse',{action='release',x=px,y=py,button=button,buttons=self.held,clicks=1,modifiers=mods()})end
  self:claim()
end
function BrowserView:on_mouse_moved(x,y)
  if self.mouse.x~=x or self.mouse.y~=y then
    local was,now=widgets.hit(self.hits,self.mouse.x or -1,self.mouse.y or -1),widgets.hit(self.hits,x,y)
    self.mouse={x=x,y=y};if was~=now then core.redraw=true end
  end
  if self.dialog or not self.pane.pictures or self.held==0 and covered()then return end
  local px,py,inside=self:point(x,y)
  if not px then return end
  if not inside and self.held==0 then
    -- once, so that nothing on the page stays lit after the pointer has left
    if self.over then self.over=false;self:say('mouse',{action='move',x=-1,y=-1,button='none',buttons=0,modifiers=0})end
    return
  end
  self.over=true
  local held=self.held
  self:say('mouse',{action='move',x=px,y=py,buttons=held,modifiers=mods(),
    button=held&1~=0 and'left'or held&2~=0 and'right'or held&4~=0 and'middle'or'none'})
end
function BrowserView:on_mouse_wheel(amount,x,y,horizontal)
  local pane=self.pane
  if covered()then return end
  if not pane.pictures then pane:wheel(amount>0 and -math.ceil(amount*3)or math.ceil(-amount*3));return end
  local px,py,inside=self:point(x or self.mouse.x or 0,y or self.mouse.y or 0)
  if not inside or self.dialog then return end
  local step=config.mouse_wheel_scroll/SCALE
  self:say('mouse',{action='wheel',x=px,y=py,dx=(horizontal or 0)*step,dy=-amount*step,modifiers=mods()})
end

-- ---- drawing -----------------------------------------------------------------------------------------

function BrowserView:draw_bar()
  local pane,font=self.pane,style.font
  local x,y,w=self.position.x+style.padding.x,self.position.y+style.padding.y,self.size.x-style.padding.x*2
  local right={{label=pane.pictures and 'Text'or 'Page',act='text',dim=not pane.pictures and self.pictureless},
    {label=pane.devtools=='network'and 'Network'or 'Console',act='tools',active=pane.devtools~=nil}}
  local rw=0;for _,item in ipairs(right)do rw=rw+widgets.width(font,item.label)+style.padding.x*widgets.GAP end
  self.hits=widgets.row(font,{{label='<',act='back',dim=not pane.can_back},{label='>',act='forward',dim=not pane.can_forward},
    {label='Reload',act='reload',dim=pane.state=='off'}},x,y,self.mouse,x+w)
  local last=self.hits[#self.hits]
  local ax=last and last.x+last.w+style.padding.x*widgets.GAP or x
  local aw=x+w-rw-ax
  if aw>style.padding.x*4 then
    local h=widgets.height(font)
    local edit=pane.edit and pane.edit.kind=='address'and pane.edit
    renderer.draw_rect(ax,y,aw,h,style.background2)
    local pad=style.padding.x*widgets.PAD_X
    core.push_clip_rect(ax+pad,y,aw-pad*2,h)
    if edit then
      local tw=font:get_width(edit.text)
      local tx=ax+pad+math.min(0,aw-pad*2-tw-style.caret_width) -- the end being typed stays in view
      if self.fresh then renderer.draw_rect(tx,y+style.padding.y*.4,tw,h-style.padding.y*.8,style.selection)end
      common.draw_text(font,style.accent,edit.text,'left',tx,y,tw,h)
      if core.active_view==self then renderer.draw_rect(tx+tw,y+style.padding.y*.6,style.caret_width,h-style.padding.y*1.2,style.caret)end
    else
      local busy=pane.state=='loading'and 'Loading  'or ''
      common.draw_text(font,style.dim,busy,'left',ax+pad,y,aw,h)
      local bx=ax+pad+font:get_width(busy)
      common.draw_text(font,pane.url and style.text or style.dim,pane.url or pane.home or 'Type an address','left',bx,y,aw,h)
    end
    core.pop_clip_rect()
    self.hits[#self.hits+1]={x=ax,y=y,w=aw,h=h,item={act='address'}}
    for _,hit in ipairs(widgets.row(font,right,ax+aw+style.padding.x*widgets.GAP,y,self.mouse))do self.hits[#self.hits+1]=hit end
  end
end
function BrowserView:draw_foot(y,h)
  local pane=self.pane;local edit=pane.edit
  local color,text=style.dim
  if edit and edit.kind~='address'then color,text=style.accent,(edit.kind=='find'and 'Find: 'or 'Fill: ')..edit.text..'_'
  elseif edit then text='Enter opens   Escape cancels'
  elseif pane.error or self.problem then color,text=style.error,pane.error or self.problem
  elseif self.raw_keys then text='The page has the keyboard   Shift+Escape gives it back'
  elseif not pane.pictures then text='o address   Tab, Enter controls   / find   d devtools   s presses Enter in the page'
  elseif pane.state=='ready'then text='Enter or a click types into the page   o address   / find   d devtools'
  else text=''end
  common.draw_text(style.font,color,text,'left',self.position.x+style.padding.x,y,self.size.x-style.padding.x*2,h)
end
function BrowserView:draw_note(x,y,first,second,act)
  common.draw_text(style.font,style.text,first,'left',x+style.padding.x,y+style.padding.y,self.size.x,style.font:get_height())
  if second then
    local hits=widgets.row(style.font,{{label=second,act=act}},x+style.padding.x,y+style.padding.y*2+style.font:get_height(),self.mouse)
    for _,hit in ipairs(hits)do self.hits[#self.hits+1]=hit end
  end
end
local KIND={control='link',note='text',log='dim',bar='dim',selected='accent',match='accent'}
function BrowserView:draw_text(x,y,w,h)
  local font=style.code_font;local cw,lh=font:get_width('M'),math.ceil(font:get_height()*1.2)
  local rows=math.floor((h-style.padding.y)/lh)
  if rows<1 then return end
  local lines=self.pane:lines(math.max(1,math.floor((w-style.padding.x*2)/cw)),rows+2)
  self.text_rows={y=y+style.padding.y,h=lh}
  -- the first and the last are the bar and the hint, drawn above and below
  for i=2,#lines-1 do
    local line=lines[i];local ly=y+style.padding.y+(i-2)*lh
    if line.kind=='selected'or line.kind=='match'then renderer.draw_rect(x,ly,w,lh,line.kind=='selected'and style.selection or style.line_highlight)end
    common.draw_text(font,style[KIND[line.kind]or'text'],line.text,'left',x+style.padding.x,ly,w,lh)
  end
end
function BrowserView:draw_tools(x,y,w,h)
  local font=style.code_font;local lh=math.ceil(font:get_height()*1.2)
  renderer.draw_rect(x,y,w,h,style.background2);renderer.draw_rect(x,y,w,style.divider_size,style.divider)
  local log=self.pane.log;local rows=math.floor((h-style.padding.y)/lh)
  core.push_clip_rect(x,y,w,h)
  local from=log and math.max(0,#log-rows)or 0
  for i=1,rows do
    local line=log and log[from+i]or i==1 and not log and 'Reading...'
    if line then common.draw_text(font,style.text,line,'left',x+style.padding.x,y+style.padding.y*.5+(i-1)*lh,w,lh)end
  end
  core.pop_clip_rect()
end
function BrowserView:draw_dialog(x,y,w)
  local d,font=self.dialog,style.font;local lh=font:get_height()
  local h=lh+widgets.height(font)+style.padding.y*3+(self.reply and lh+style.padding.y or 0)
  renderer.draw_rect(x,y,w,h,style.background2);renderer.draw_rect(x,y+h,w,style.divider_size,style.divider)
  local ty=y+style.padding.y
  common.draw_text(font,style.accent,'The page asks: '..clean(d.message),'left',x+style.padding.x,ty,w-style.padding.x*2,lh);ty=ty+lh+style.padding.y
  if self.reply then common.draw_text(font,style.text,self.reply..'_','left',x+style.padding.x,ty,w-style.padding.x*2,lh);ty=ty+lh+style.padding.y end
  local leave=d.type=='beforeunload'
  local items={{label=leave and 'Leave'or 'OK',act='yes'}}
  if d.type~='alert'then items[2]={label=leave and 'Stay'or 'Cancel',act='no'}end
  for _,hit in ipairs(widgets.row(font,items,x+style.padding.x,ty,self.mouse))do self.hits[#self.hits+1]=hit end
end
function BrowserView:draw()
  self:draw_background(style.background)
  local pane=self.pane;local x,y,w,h,tools=self:area()
  self.text_rows=nil
  core.push_clip_rect(self.position.x,self.position.y,self.size.x,self.size.y)
  self:draw_bar()
  renderer.draw_rect(x,y-style.divider_size,w,style.divider_size,self.raw_keys and style.caret or style.divider)
  core.push_clip_rect(x,y,w,h)
  self.shown=nil
  if pane.state=='off'then
    self:draw_note(x,y,'Browser session '..self.session..' is not running.',pane.home and 'Open '..pane.home or 'Type an address','open')
  elseif not pane.pictures then self:draw_text(x,y,w,h)
  elseif pane.state=='failed'then self:draw_note(x,y,'The page did not open.','Try again','open')
  elseif self.image and self.frame then
    -- Its own size where it fits, so a pixel of the page is one of the screen;
    -- a page another viewer made larger than this pane is shown smaller.
    local f=self.frame;local iw,ih=f.width*SCALE,f.height*SCALE
    local fit=math.min(1,w/iw,h/ih)
    self.shown={x=math.floor(x),y=math.floor(y),w=math.floor(iw*fit+.5),h=math.floor(ih*fit+.5)}
    renderer.draw_image(self.image,self.shown.x,self.shown.y,self.shown.w,self.shown.h)
  elseif not self:wanted()then self:draw_note(x,y,'Too small for a page')end
  if self.dialog then self:draw_dialog(x,y,w)end
  core.pop_clip_rect()
  if tools>0 then self:draw_tools(x,y+h,w,tools)end
  self:draw_foot(y+h+tools,self:foot_height())
  core.pop_clip_rect()
end

-- ---- commands ------------------------------------------------------------------------------------------

local function here()local v=core.active_view;return v and v.is and v:is(BrowserView)and v or nil end
local SELECTED=[[(() => { const e = document.activeElement;
  if (e && typeof e.value === 'string' && e.type !== 'password' && e.selectionStart != null) return e.value.slice(e.selectionStart, e.selectionEnd);
  return String(getSelection()); })()]]
function BrowserView:copy(cut)
  self.input:flush()
  self:say('call',function()
    self.pane.send('eval',{js=SELECTED},function(why,r)
      if self.closed or why or type(r.value)~='string'or r.value==''then return end
      system.set_clipboard(r.value)
      if cut then for _,action in ipairs{'press','release'}do self:say('key',{key='delete',action=action,modifiers=0})end end
    end)
  end)
end
command.add(function()return here()~=nil end,{
  ['browser:address']=function()here().pane:open_address();core.redraw=true end,
  ['browser:back']=function()here().pane:step('back')end,
  ['browser:forward']=function()here().pane:step('forward')end,
  ['browser:reload']=function()here().pane:step('reload')end,
  ['browser:find']=function()here().pane.edit={kind='find',text=''};core.redraw=true end,
  ['browser:find-next']=function()here().pane:find(1)end,
  ['browser:find-previous']=function()here().pane:find(-1)end,
  ['browser:devtools']=function()here().pane:toggle_devtools()end,
  ['browser:text']=function()here():act{act='text'}end,
})
command.add(function()local v=here();return v~=nil and v.raw_keys==true end,{
  ['browser:leave-page']=function()here():leave_page()end,
  ['browser:copy']=function()here():copy()end,
  ['browser:cut']=function()here():copy(true)end,
})
keymap.add{['cmd+l']='browser:address',['cmd+r']='browser:reload',['cmd+[']='browser:back',['cmd+]']='browser:forward',
  ['cmd+f']='browser:find',['cmd+g']='browser:find-next',['cmd+shift+g']='browser:find-previous',
  ['cmd+alt+i']='browser:devtools',['cmd+c']='browser:copy'}
return BrowserView
