-- BSTUD-89: images in the Studio chat.
--   * renderer.image_from_bytes decodes in memory and shrinks to a box;
--   * an image on the clipboard (no text) pasted into the composer attaches
--     as an image, shown as a thumbnail card that can be removed; text on the
--     clipboard still wins;
--   * a png dropped on the chat attaches; a text file dropped attaches as text;
--   * sent, the prompt names the stored image by marker, which the wire turns
--     into an Anthropic image block, and the user turn shows the thumbnail;
--   * a generate_image result and a `read` of a png render as thumbnails, live
--     and when a stored transcript is repainted.
local ok,err=xpcall(function()
  local core=require 'core'; local AgentView=require 'core.agentview'
  local chatimages=require 'core.chatimages'
  local view=AgentView();view.entries={};view.edit_mode='insert'
  core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  frame()

  -- a real PNG, so the decode path is the one a screenshot takes
  local crc_t={}
  for i=0,255 do local c=i for _=1,8 do c=(c&1)~=0 and (0xEDB88320~(c>>1)) or (c>>1) end crc_t[i]=c end
  local function crc32(s) local c=0xFFFFFFFF for i=1,#s do c=crc_t[(c~s:byte(i))&0xFF]~(c>>8) end return c~0xFFFFFFFF end
  local function adler(s) local a,b=1,0 for i=1,#s do a=(a+s:byte(i))%65521 b=(b+a)%65521 end return (b<<16)|a end
  local function chunk(t,d) return string.pack('>I4',#d)..t..d..string.pack('>I4',crc32(t..d)) end
  local function png(w,h)
    local rows={}
    for y=0,h-1 do local r={'\0'} for x=0,w-1 do r[#r+1]=string.char(x*255//w,y*255//h,128) end rows[#rows+1]=table.concat(r) end
    local raw=table.concat(rows);local z={'\120\1'};local i=1
    while i<=#raw do local part=raw:sub(i,i+65534);i=i+#part
      z[#z+1]=string.char(i>#raw and 1 or 0)..string.pack('<I2<I2',#part,(~#part)&0xFFFF)..part end
    z[#z+1]=string.pack('>I4',adler(raw))
    return '\137PNG\r\n\26\n'..chunk('IHDR',string.pack('>I4>I4BBBBB',w,h,8,2,0,0,0))
      ..chunk('IDAT',table.concat(z))..chunk('IEND','')
  end
  local shot=png(400,100)

  -- decode in memory, shrunk to the box, never enlarged
  local img,ow,oh=renderer.image_from_bytes(shot,200,200)
  assert(img and ow==400 and oh==100,'decoded with its own size')
  local tw,th=img:size();assert(tw==200 and th==50,'shrunk to fit: '..tw..'x'..th)
  local small=renderer.image_from_bytes(png(10,10),200,200);assert(select(1,small:size())==10,'never enlarged')
  assert(renderer.image_from_bytes('not an image')==nil,'garbage does not decode')

  -- paste: an image and no text attaches the image
  local clip_text,clip_img=nil,nil
  local saved_get,saved_img=system.get_clipboard,system.get_clipboard_image
  system.get_clipboard=function()return clip_text end
  system.get_clipboard_image=function() if clip_img then return clip_img,'image/png' end end
  clip_text,clip_img='',shot
  assert(view:on_key_pressed('ctrl+v'),'ctrl+v handled')
  assert(#(view.attachments or {})==1,'the image is attached')
  local a=view.attachments[1]
  assert(a.media_type=='image/png' and a.name=='image-1.png' and a.data==shot,'as an image: '..tostring(a.name))
  assert(view:input_text()=='','nothing typed into the composer')
  -- text on the clipboard wins over a rendering of it
  clip_text='the words';view:on_key_pressed('ctrl+v')
  assert(view:input_text()=='the words' and #view.attachments==1,'text wins when both are offered')
  view:set_input('')
  -- not an image (a mime type is only a claim): nothing attached
  clip_text,clip_img='','GIF? no'
  view:on_key_pressed('ctrl+v');assert(#view.attachments==1,'bytes that are no image are refused')
  clip_img=nil

  frame()
  local card=view.preview_cards and view.preview_cards[1]
  assert(card and card.kind=='image' and card.attachment==1,'the composer previews the image as a thumbnail card')

  -- drop: a png on the chat attaches as an image, a text file as text
  local dir=os.getenv('BOGGART_HOME')..'/drop';sys.mkdir_p(dir)
  local f=assert(io.open(dir..'/shot.png','wb'));f:write(png(64,64));f:close()
  f=assert(io.open(dir..'/notes.md','wb'));f:write('# notes\nfirst line\nsecond line\n');f:close()
  local mx,my=view.position.x+view.size.x/2,view.position.y+view.size.y/3
  core.on_event('filedropped',dir..'/shot.png',mx,my)
  assert(#view.attachments==2 and view.attachments[2].name=='shot.png' and view.attachments[2].media_type=='image/png','a dropped png attaches')
  core.on_event('filedropped',dir..'/notes.md',mx,my)
  assert(#view.attachments==3 and view.attachments[3].name=='notes.md' and not view.attachments[3].media_type,'a dropped text file attaches as text')
  frame()
  assert(#view.preview_cards==3 and view.preview_cards[2].kind=='image' and view.preview_cards[3].kind=='text','each attachment has a preview card')
  -- the card's x removes it before send
  local removed=false
  for _,h in ipairs(view.hits)do if h.item and h.item.attachment==3 and h.item.label=='remove notes.md' then h.item.action();removed=true;break end end
  assert(removed and #view.attachments==2,'the x on a card removes it')

  -- send: the prompt carries the images as markers -> image blocks on the wire
  -- the turn itself never reaches a model: run_on answers in place
  local sent
  local saved_run=bog.api.run_on
  bog.api.run_on=function(_,_,on_chunk)on_chunk('Got it.');return true end
  local real_submit=view.submit
  view.submit=function(v,text,shown)sent=text;return real_submit(v,text,shown)end
  view:set_input('what is on screen?');view:send()
  local user
  for _,e in ipairs(view.entries)do if e.role=='user' then user=e end end
  assert(user and user.text:find('what is on screen?',1,true)==1,'the user turn')
  assert(not user.text:find('sha256',1,true),'the transcript shows no hex marker')
  assert(user.images and #user.images==2,'the user turn carries both images')
  assert(#view.attachments==0,'the cards clear once sent')
  assert(sent,'the prompt was submitted')
  local blocks=require('images').resolve(sent)
  assert(type(blocks)=='table','the prompt resolves to content blocks')
  local nimg=0;for _,b in ipairs(blocks)do if b.type=='image' then nimg=nimg+1;assert(b.source.media_type=='image/png') end end
  assert(nimg==2,'two image blocks on the user message: '..nimg)
  -- the thumbnails are drawn under the user turn
  local ui;for i,e in ipairs(view.entries)do if e==user then ui=i end end
  view.scroll.to.y=0;view.scroll.y=0;frame()
  local drawn=0;for _,d in ipairs(view.images_drawn)do if d.e==ui then drawn=drawn+1;assert(d.w<=AgentView.THUMB_W*SCALE and d.w>0) end end
  assert(drawn==2,'both thumbnails drawn in the transcript: '..drawn)

  -- generate_image: the saved file previews under the tool line
  local gen=dir..'/cat-1.png';f=assert(io.open(gen,'wb'));f:write(png(120,80));f:close()
  view.entries={}
  local t=view:push('tool','generate_image: a cat',{tool_name='generate_image'})
  t.output='Saved '..gen..' (comfyui, sdxl)';t.tool_ok=true
  local other=view:push('tool','bash: ls',{tool_name='bash'})
  other.output='wrote '..gen
  frame()
  local got={};for _,d in ipairs(view.images_drawn)do got[d.e]=(got[d.e] or 0)+1 end
  assert(got[1]==1,'the generated image is previewed')
  assert(got[2]==nil,'a path in another tool\'s output is left as text')

  -- repaint of a stored transcript: an image block, read's marker, generate_image
  local I=require('images');local sha,mt=I.put(png(32,32))
  view:repaint({
    {role='user',content={{type='text',text='see this'},I.block(png(16,16),'image/png')}},
    {role='assistant',content={{type='tool_use',id='t1',name='read',input={path='x.png'}},
      {type='tool_use',id='t2',name='generate_image',input={prompt='cat'}}}},
    {role='user',content={{type='tool_result',tool_use_id='t1',content={{type='text',text=I.marker(sha,mt,100)}}},
      {type='tool_result',tool_use_id='t2',content='Saved '..gen..' (openai, gpt-image-1)'}}},
  })
  local with={}
  for _,e in ipairs(view.entries)do if #view:entry_images(e)>0 then with[#with+1]=e end end
  assert(#with==3,'three entries carry pictures after repaint: '..#with)
  view.scroll.to.y=0;view.scroll.y=0;frame()
  assert(#view.images_drawn==3,'all three drawn: '..#view.images_drawn)
  -- the marker shows as a label, not 64 hex digits
  local texts=table.concat(view:entry_row_texts(with[2],80),'\n')
  assert(texts:find('[image: image/png',1,true) and not texts:find(sha,1,true),'marker shown as a label: '..texts)

  system.get_clipboard,system.get_clipboard_image=saved_get,saved_img
  bog.api.run_on=saved_run
  print('Studio chat images: paste, drop, preview cards, image blocks on send, thumbnails live and on repaint')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
