-- BMUX-330: inline images reach attached (remote) panes. The attachment
-- frame carries placements, kitty placeholder runs and image metadata; the
-- pixels go once per frame/version within a byte budget, the server runs
-- kitty animations on its clock, and the replica exposes the same calls a
-- local terminal does (terminal.remote), so the Studio pane draws both alike.
if package.config:sub(1,1)=='\\'then return end
local uv=require 'uv';local json=require 'json';local b64=require 'b64'
local Replica=require 'terminal.replica';local Remote=require 'terminal.remote'
local clock=100
local registry=require('terminal.registry').new{attachments={clock=function()return clock end}}
local host=registry.attachments
local rec=assert(registry:open{cmd='/bin/sh',args={'-c','stty -echo; printf READY; cat >/dev/null'},cols=20,rows=4,history=8})
local entry=registry.entries[rec.id];local term=entry.term
local function await(check)
  local deadline=uv.hrtime()+5e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('terminal attach images deadline')
end
await(function()
  for y=1,4 do local text={}for _,c in ipairs(term:row(y).cells)do text[#text+1]=c.text end
    if table.concat(text):find('READY',1,true)then return true end end
end)
term:feed('\27[2J\27[H')
term:cell_size(10,20)
local ESC,ST='\27','\27\\'
local function kitty(control,payload)return ESC..'_G'..control..(payload and (';'..payload) or '')..ST end
local function rgba(...)local t={}for _,p in ipairs{...}do t[#t+1]=string.char(table.unpack(p))end return table.concat(t)end
local RED,GREEN,BLUE={255,0,0,255},{0,255,0,255},{0,0,255,255}

local first=json.decode(assert(host:attach(entry,{generation=1,tail=4})))
local replica=Replica.new(rec.id,1);assert(replica:apply(first))
assert(first.images==nil and replica.view.images==nil,'a pane without images sends none')
local cursor=first.cursor
local function update()
  local raw=assert(host:updates(entry,{generation=1,attachment_id=first.attachment_id,attachment_token=first.attachment_token,after=cursor}))
  local frame=json.decode(raw);local changed,why=replica:apply(frame);assert(changed~=nil,why and why.message)
  cursor=frame.cursor;return frame,replica.view
end
local remote=setmetatable({},{__index=function(_,k)return function(_,...)return Remote[k]({snapshot=replica.view},...)end end})

-- a placed image: metadata and pixels arrive, then only metadata
term:feed('\r\n'..kitty('a=T,f=32,s=2,v=1,i=1,q=2',b64.encode(rgba(RED,BLUE))))
local frame=update()
assert(frame.images and #frame.images.data==1,'the pixels are sent with the first frame that names them')
local local_list=term:images();local list=remote:images()
assert(#list==1 and list[1].serial==local_list[1].serial and list[1].row==local_list[1].row and list[1].col==local_list[1].col,'placements match the server')
assert(list[1].display_width==2 and list[1].cell_width==10 and list[1].format=='rgba','placement metadata crosses the wire')
assert(remote:image_data(list[1].serial)==rgba(RED,BLUE),'the pixels are the server\'s')
term:feed('more')
frame=update()
assert(frame.images and #frame.images.data==0 and remote:image_data(list[1].serial)==rgba(RED,BLUE),'pixels the reader holds are not sent again')
assert(update().kind=='unchanged','nothing new, nothing sent')

-- an animation: the server advances it on its clock, each frame's pixels once a version
term:feed(kitty('a=f,i=1,f=32,s=2,v=1,q=2',b64.encode(rgba(GREEN,GREEN))))
term:feed(kitty('a=a,i=1,s=3,q=2'))
frame=update()
assert(frame.images.images[1].frames==2 and remote:images()[1].frame==1,'two frames, the first shown')
assert(entry.animation_due==clock*1000+40,'the server schedules the next frame')
clock=100.05;frame=update()
assert(remote:images()[1].frame==2 and remote:image_data(list[1].serial)==rgba(GREEN,GREEN),'the second frame arrives')
assert(#frame.images.data==1,'with its pixels')
clock=100.1;frame=update()
assert(remote:images()[1].frame==1 and #frame.images.data==0 and remote:image_data(list[1].serial)==rgba(RED,BLUE),'a loop reuses frames the reader holds')
term:feed(kitty('a=a,i=1,s=1,q=2'));update()

-- placeholders: runs, and the image named only by them, reach the reader
term:feed(kitty('a=t,f=32,s=1,v=1,i=42,q=2',b64.encode(rgba(BLUE))))
term:feed(kitty('a=p,U=1,i=42,c=2,r=1,q=2'))
term:feed('\r\n'..ESC..'[38;5;42m'..utf8.char(0x10EEEE)..utf8.char(0x0305)..utf8.char(0x0305)..utf8.char(0x10EEEE)..ESC..'[m')
frame=update()
local runs=remote:placeholders(-10,10);local here=term:placeholders(-10,10)
assert(#runs==1 and #here==1 and runs[1].row==here[1].row and runs[1].columns==2 and runs[1].grid_columns==2,'placeholder runs match the server')
local meta=remote:image(runs[1].serial)
assert(meta and meta.width==1 and remote:image_data(runs[1].serial)==rgba(BLUE),'a placeholder\'s image and pixels arrive')
assert(#remote:placeholders(1,1)==0,'placeholders() filters by row')

-- pixels larger than what a frame has room for wait for one that has
local big=('\1\2\3\255'):rep(64*64)
host.max_frame=#json.encode(frame)+65536+1000
term:feed(kitty('a=T,f=32,s=64,v=64,i=7,q=2',b64.encode(big)))
frame=update()
local serial=remote:images()[#remote:images()].serial
assert(remote:image(serial) and remote:image_data(serial)==nil,'metadata first, pixels held back')
host.max_frame=4*1024*1024
frame=update()
assert(frame.kind~='unchanged' and remote:image_data(serial)==big,'held-back pixels follow without new output')

-- deleting everything clears the reader's images
for _,id in ipairs{1,7,42}do term:feed(kitty('a=d,d=I,q=2,i='..id))end
frame=update()
assert(frame.images==nil and replica.view.images==nil and #remote:images()==0,'no images, none held')

-- the replica refuses malformed image data
local bad=Replica.new(rec.id,1)
local forged=json.decode(assert(host:attach(entry,{generation=1,tail=4})))
forged.images={placements={},placeholders={},images={{serial=1,id=0,format='rgba',width=2,height=1,frame=1,frames=1,version=0}},
  data={{serial=1,frame=1,version=0,base64=b64.encode('short')}}}
local ok,why=bad:apply(forged)
assert(ok==nil and why.message:find('does not match',1,true),'pixels must match the size: '..tostring(why and why.message))

registry:close(rec.id,1)
io.write('terminal attach images: ok\n')
