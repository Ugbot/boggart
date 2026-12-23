-- BMUX-219, the Studio half of #6262: a paste over 32 KiB in the Studio
-- composer becomes a file attachment chip instead of inline text. Sent, the
-- file is stored 0700 under $BOGGART_HOME/attachments/studio and the prompt
-- carries its path and text; the transcript shows the chip, not 40 KB.
-- BMUX-312: a prompt that stores its paste and is then not sent deletes the
-- file and gets its chip back; sent pastes past STUDIO_KEEP_S are pruned.
local ok,err=xpcall(function()
  local core=require 'core'; local AgentView=require 'core.agentview'
  local view=AgentView();view.entries={};view.edit_mode='insert'
  core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local clip;local saved_clip=system.get_clipboard;system.get_clipboard=function()return clip end
  local function paste(text) clip=text;assert(view:on_key_pressed('ctrl+v'),'ctrl+v handled') end

  -- a small paste stays inline
  paste('short text');assert(view:input_text()=='short text' and #(view.attachments or {})==0,'a small paste is text')
  view:set_input('')
  -- exactly the limit stays inline; one byte more is a chip
  paste(string.rep('a',32768));assert(#view:input_text()==32768 and #(view.attachments or {})==0,'32 KiB exactly is inline')
  view:set_input('')
  local big=string.rep('line of a pasted log\n',2000) -- 42000 bytes
  paste(big)
  assert(view:input_text()=='','the composer stays empty')
  assert(#view.attachments==1 and view.attachments[1].name=='paste-1.txt','one chip')
  local chips=view:attachment_items()
  assert(#chips==1 and chips[1].label:find('paste-1.txt 42 KiB',1,true),'the chip names the paste and its size: '..chips[1].label)
  assert(view:composer_items()[1].attachment==1,'chips lead the composer controls')
  frame()
  local drawn=false
  for _,h in ipairs(view.hits or {})do if h.item and h.item.attachment==1 then drawn=true end end
  assert(drawn,'the chip is drawn in the composer and clickable')
  -- clicking the chip removes it
  chips[1].action();assert(#view.attachments==0,'x removes the chip')
  paste(big);assert(#view.attachments==1 and view.attachments[1].name=='paste-2.txt')
  -- over 1 MiB is refused, not attached
  paste(string.rep('x',1024*1024+1));assert(#view.attachments==1,'over the attachment limit: refused')

  -- send with no text: the prompt carries the file
  local sent,shown
  view.submit=function(_,text,s)sent,shown=text,s;return true end
  view:set_input('');view:send()
  assert(sent,'sent with only an attachment')
  assert(shown:find('See the attached paste.',1,true)==1 and shown:find('[attached: paste-2.txt (42 KiB)]',1,true),'the transcript shows the chip: '..shown)
  assert(#shown<200,'not the 42 KB')
  local path=sent:match('at (/[^\n]-attachments/studio/[^\n:]+):')
  assert(path,'the prompt names the stored path: '..sent:sub(1,300))
  local f=assert(io.open(path,'rb'));local data=f:read('a');f:close()
  assert(data==big,'the stored file is the paste')
  assert(sent:find('<attachment name="paste-2.txt">',1,true),'and its text is inline for the model')
  local dir=path:match('^(.*)/[^/]+$')
  local p=io.popen("stat -c '%a' '"..dir.."' 2>/dev/null || stat -f '%Lp' '"..dir.."'");local mode=p:read('l');p:close()
  assert(mode=='700','the attachments directory is 0700: '..tostring(mode))
  assert(#view.attachments==0,'the chips clear once sent')
  -- typed text and a chip together
  paste(big);view:set_input('please summarise');view:send()
  assert(shown:find('please summarise',1,true)==1 and sent:find('please summarise',1,true)==1,'typed text leads the prompt')

  -- not sent (the harness refused): the stored file is deleted, the chip returns
  local refused_path
  view.submit=function(_,text)refused_path=text:match('at (/[^\n]-attachments/studio/[^\n:]+):');return false end
  paste(big);view:set_input('');view:send()
  assert(refused_path,'the refused prompt had stored its paste')
  assert(io.open(refused_path,'rb')==nil,'an unsent prompt leaves no attachment file behind')
  assert(#view.attachments==1 and view.attachments[1].data==big,'and the chip is back in the composer')
  view.attachments={}

  -- prune: a sent paste older than STUDIO_KEEP_S goes, a fresh one and a file
  -- the store did not name stay
  local now=os.time()
  local old=dir..'/'..(now-AgentView.STUDIO_KEEP_S-10)..'-1-paste-9.txt'
  local foreign=dir..'/notes.txt'
  for _,fp in ipairs{old,foreign}do local w=assert(io.open(fp,'wb'));w:write('x');w:close()end
  local n=AgentView.prune_pastes(now)
  assert(n>=1,'prune removed something: '..tostring(n))
  assert(io.open(old,'rb')==nil,'a paste past its keep time is removed')
  local keep=io.open(path,'rb');assert(keep,'a fresh paste is kept');keep:close()
  local fo=io.open(foreign,'rb');assert(fo,'a file the store did not name is never touched');fo:close()
  os.remove(foreign)
  system.get_clipboard=saved_clip
  print('Studio paste attach: over 32 KiB is a chip, removable, stored 0700 and sent with its path and text')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
