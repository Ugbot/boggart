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

  -- a notice (audio lost, BVOICE-5) is shown to the user, never typed into
  -- the composer; voice.stop()'s loss count is not repeated after it
  local real_stop=voice.stop
  local lost
  voice.stop=function()listening=false;return final_text,lost end
  start('',1,1)
  emit('partial',' one two')
  local n0=#view.entries
  emit('notice','voice: transcription fell behind; 2.0 s of audio was not transcribed')
  assert(input()=='one two',input())
  assert(#view.entries==n0+1 and view.entries[#view.entries].text:find('fell behind',1,true),'notice shown')
  final_text=' one two three';lost=2.0
  view:voice_stop_apply()
  assert(input()=='one two three',input())
  assert(#view.entries==n0+1,'the loss is not reported twice')
  -- a loss known only at stop is reported then
  view:set_input('')
  start('',1,1)
  final_text=' four';lost=1.5
  view:voice_stop_apply()
  assert(view.entries[#view.entries].text:find('1.5 s',1,true),'loss reported at stop')
  voice.stop=real_stop;lost=nil;view:set_input('')

  -- push-to-talk (BVOICE-10): with /voice ptt on, holding space dictates at
  -- the caret and the key-up applies the final, through the real keymap path
  local core=require('core');local keymap=require('core.keymap')
  local saved_active=core.active_view;core.active_view=view
  local starts=0
  local real_start=voice.start
  voice.start=function(opts)starts=starts+1;return real_start(opts)end
  view:set_input('say  now');view.cy,view.cx=1,5;view.sel_anchor=nil
  keymap.on_key_pressed('space')
  assert(not listening,'ptt off: space is just a key')
  view:voice_command('ptt');assert(view.ptt,'ptt on')
  local handled,suppress=keymap.on_key_pressed('space')
  assert(handled and suppress~=false,'space is claimed so its text event is dropped')
  assert(listening and view.ptt_rec,'holding space opens the mic')
  emit('partial',' hello')
  assert(keymap.on_key_pressed('space'),'key repeat is swallowed')
  assert(starts==1,'key repeat does not restart capture')
  assert(input()=='say hello now',input())
  final_text=' hello there'
  keymap.on_key_released('space')
  assert(not listening and view.voice==nil and not view.ptt_rec,'releasing space closes the mic')
  assert(input()=='say hello there now',input())
  -- a release lost to another window still closes the mic
  keymap.on_key_pressed('space');assert(listening,'held again')
  view:on_window_focus(false)
  assert(not listening and not view.ptt_rec,'losing focus counts as release')
  view:voice_command('ptt');assert(not view.ptt,'ptt off again')
  voice.start=real_start;core.active_view=saved_active

  -- /voice download (BVOICE-11) runs a background job and keeps one line of
  -- progress current; the outcome replaces it. The fetch itself is tested in
  -- tests/voice_download.lua, so here the job is scripted.
  local saved_dl=package.loaded['voice_download']
  local have_model=false
  local real_available=voice.available
  voice.available=function()return have_model end
  local script,started
  package.loaded['voice_download']={start=function(opts)
    started=opts.path
    local job={path=opts.path,bytes=0,total=100}
    function job:step()
      local nxt=table.remove(script,1)
      if nxt=='done' then have_model=true end
      if type(nxt)=='number' then self.bytes=nxt;return 'running' end
      if nxt=='done' then return 'done' end
      return 'error',nxt
    end
    function job:progress()return self.bytes..'%'end
    function job:cancel()script={'cancelled'}end
    return job
  end}
  local function last()return view.entries[#view.entries]end
  script={10,60,'done'}
  view:voice_command('download')
  assert(started=='fake.bin','the model goes to voice.model_path()')
  local line=last();local n=#view.entries
  assert(line.text:find('downloading',1,true),line.text)
  assert(view:voice_download_tick() and line.text:find('10%',1,true),line.text)
  view:voice_command('download')
  assert(last().text:find('already downloading',1,true),'a second download is refused while one runs')
  assert(view:voice_download_tick() and line.text:find('60%',1,true),line.text)
  assert(view:voice_download_tick()==false,'the job ends')
  assert(line.text:find('model ready',1,true) and line.role=='system',line.text)
  assert(view.voice_dl==nil,'the job is released')
  assert(voice.available(),'voice is available with no restart')
  view:voice_command('download')
  assert(last().text:find('already at',1,true),'nothing to fetch once the model is there')
  -- a failure is reported in the same line, as an error
  have_model=false;script={5,'download failed: HTTP 404'}
  view:voice_command('download');line=last()
  assert(view:voice_download_tick());assert(view:voice_download_tick()==false)
  assert(line.role=='error' and line.text:find('404',1,true),line.text)
  -- cancel
  script={5,5,5}
  view:voice_command('download');line=last()
  view:voice_command('download cancel')
  assert(view:voice_download_tick()==false and line.text:find('cancelled',1,true),line.text)
  assert(#view.entries>=n,'entries kept')
  package.loaded['voice_download']=saved_dl;voice.available=real_available

  rawset(_G,'voice',saved_voice);modes.enabled=original
  print('Studio dictation: caret insert, partials in place, typing before/after/inside, newline, final, send, push-to-talk, download')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
