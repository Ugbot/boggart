-- Studio dictation (BVOICE-8, BVOICE-9): speech is an additive insert at the
-- caret, held as a tracked span that each partial rewrites in place. The user
-- may keep typing anywhere while it streams; their text must never be
-- overwritten, and later partials must land in the span wherever it has moved.
-- The recogniser is faked so the suite needs no model or microphone.
local ok,err=xpcall(function()
  local AgentView=require('core.agentview');local modes=require('vimmode')
  local original=modes.enabled;modes.enabled=function()return false end
  local saved_voice=rawget(_G,'voice')
  local listening,emit=false,nil
  local final_text=''
  rawset(_G,'voice',{
    built=function()return true end, available=function()return true end,
    model_path=function()return 'fake.bin' end,
    listening=function()return listening end,
    start=function(opts)listening=true;emit=opts.on_event;return true end,
    stop=function()listening=false;return final_text end,
  })
  local view=AgentView();view.entries={};view.edit_mode='insert'
  local function typed(s)for c in s:gmatch('.')do view:on_text_input(c)end end
  local function key(k)assert(view:on_key_pressed(k),k)end
  local function start(text,cy,cx)
    view:set_input(text);view.cy,view.cx=cy,cx;view.sel_anchor=nil
    view:voice_toggle();assert(listening,'dictation started')
  end
  local function input()return view:input_text()end

  -- insert at the caret, partials replace only their own span
  start('Hi  there',1,4)
  emit('partial',' hello');assert(input()=='Hi hello there',input())
  emit('partial',' hello world');assert(input()=='Hi hello world there',input())
  assert(view.cx==15,'the caret rides the end of the span')

  -- typing before the span shifts it
  view.cx=1;typed('Oh ')
  emit('partial',' hello world again')
  assert(input()=='Oh Hi hello world again there',input())
  assert(view.cy==1 and view.cx==4,'the caret stays where the user typed')

  -- typing after the span stays put
  key('end');typed('!')
  emit('partial',' hello world again friend')
  assert(input()=='Oh Hi hello world again friend there!',input())
  assert(view.cx==#input()+1,'the caret stays after the user text')

  -- a newline typed before the span moves it to the next line
  key('home');key('shift+return')
  assert(view.cy==2,'shift+return opened a line')
  emit('partial',' hello world again friend now')
  assert(input()=='\nOh Hi hello world again friend now there!',input())

  final_text=' hello world again friend now';view:voice_stop_apply()
  assert(input()=='\nOh Hi hello world again friend now there!',input())

  -- typing an identical character right before the span is still "before"
  start('x',1,1)
  emit('partial','hi');assert(input()=='hix',input())
  view.cx=1;typed('h')
  emit('partial','hi you');assert(input()=='hhi youx',input())

  -- the final transcript lands in the same span and ends dictation
  emit('final','hi you all');assert(input()=='hhi you allx',input())
  assert(view.voice==nil,'final closes the span')
  emit=nil;listening=false

  -- an edit inside the span: the touched words are the user's, and only new
  -- speech is added after them
  start('',1,1)
  emit('partial',' the quick brown');assert(input()=='the quick brown',input())
  view.cx=5;key('delete');key('delete');key('delete');key('delete');key('delete');typed('slow')
  assert(input()=='the slow brown',input())
  emit('partial',' the quick brown fox jumps')
  assert(input()=='the slow brown fox jumps',input())
  final_text=' the quick brown fox jumps over'
  view:voice_stop_apply()
  assert(input()=='the slow brown fox jumps over',input())
  assert(view.voice==nil and not listening,'stop applies the final and closes the mic')

  -- dictated text goes out through the same send path as typing
  start('ask: ',1,6)
  emit('partial',' what is two plus two')
  local sent
  view.submit=function(_,text)sent=text end
  view:send()
  assert(sent=='ask: what is two plus two',tostring(sent))
  assert(not listening and view.voice==nil,'sending closes the mic')
  assert(input()=='','the composer is cleared like a typed send')

  rawset(_G,'voice',saved_voice);modes.enabled=original
  print('Studio dictation: caret insert, partials in place, typing before/after/inside, newline, final, send')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
