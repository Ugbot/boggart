-- Talk mode (BVOICE-15): the ordinary chat, spoken. Off until it is clicked on;
-- an utterance goes into the composer at the caret and out the way Enter sends
-- it; the reply is read aloud; a key, a click, typing or speaking stops the
-- reading at once; the reply heard through the loudspeaker is not the person
-- speaking; what was typed waits for Enter; and in a book what was agreed is
-- put forward as proposals. The microphone is a stand-in that behaves as
-- src/lvoice.c does, the loudspeaker a silent process, and no model is asked.
local application=require 'core'
if package.config:sub(1,1)=='\\' then application.quit(true);return end
application.add_thread(function()
local ok,err=xpcall(function()
  local core=require 'core';local studio=require 'core.studio';local command=require 'core.command'
  local Talk,spk,proc,util=require 'core.talk',require 'speak',require 'proc',require 'util'
  local modes=require 'vimmode';modes.enabled=function()return false end
  local function frame(n)for _=1,n or 3 do core.redraw=true;coroutine.yield(0)end end
  local function await(check,label)
    local deadline=system.get_time()+45
    repeat frame(1);local got=check();if got then return got end until system.get_time()>deadline
    error(type(label)=='function'and label()or label)
  end
  local function has(s,w)assert(tostring(s):find(w,1,true),w..' in:\n'..tostring(s))end
  core.window_focused=true

  -- ---- the stand-ins ------------------------------------------------------------------
  local mic={open=false,listening=false,starts=0}
  rawset(_G,'voice',{built=function()return true end,available=function()return true end,
    model_path=function()return'fake.bin'end,listening=function()return mic.listening end,
    start=function(o)
      assert(not mic.open,'a microphone that is still open is not opened again')
      if mic.fail then return nil,mic.fail end
      mic.open,mic.listening,mic.starts,mic.opts,mic.heard=true,true,mic.starts+1,o,''
      return true
    end,
    stop=function()
      if not mic.open then return nil end
      mic.open,mic.listening=false,false;return mic.heard
    end})
  local function hear(text)assert(mic.listening,'the microphone is open');mic.heard=' '..text;mic.opts.on_event('partial',mic.heard)end
  -- the recogniser ends an utterance by itself: listening() is false by then,
  -- and the microphone is open until it is closed
  local function pause()mic.listening=false;mic.opts.on_event('final',mic.heard)end
  local clock=1000;Talk.now=function()return clock end
  local function say(text)hear(text:match('^%S+'));hear(text);clock=clock+3;pause()end

  -- a chunk of speech lasts until the test ends it; nothing is heard
  local dir=os.tmpname()..'_studio_talk';sys.mkdir_p(dir)
  local spoken={}
  spk.has_key=function()return false end
  spk.say_command=function(text)
    spoken[#spoken+1]=text
    return'/bin/sh',{'-c','n=0; while [ ! -e "$0" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n+1)); done',dir..'/'..#spoken}
  end
  local function played()util.write_file(dir..'/'..#spoken,'x')end
  assert(not spk.settings().enabled,'read aloud is off for this project')

  -- the model: answers with `reply`, and waits while `hold`
  local asked,reply,hold={},'Very well.',false
  bog.api.run_on=function(_,text,on_chunk)
    asked[#asked+1]=text
    on_chunk(reply)
    while hold do proc.sleep(0.02)end
    return true
  end

  local view=studio.open_agent();view:set_mode('smart');view.entries={};frame()
  local function input()return view:input_text()end
  local function pill(label)for _,h in ipairs(view.hits)do if h.item and tostring(h.item.label):find(label,1,true)then return h end end end
  local function click(h)
    core.on_event('mousepressed','left',h.x+h.w/2,h.y+h.h/2,1);core.on_event('mousereleased','left',h.x+h.w/2,h.y+h.h/2,1)
  end
  local function idle()return not view.busy end
  local function said()local o={};for _,e in ipairs(view.entries)do o[#o+1]=e.role..': '..tostring(e.text)end;return table.concat(o,'\n')end

  -- ---- off until somebody turns it on ---------------------------------------------------
  frame(10);assert(not core.talking and mic.starts==0,'off, and the microphone closed')
  local off=await(function()return pill('Talk')end,'the composer offers it');assert(not off.item.label:find('Talk:',1,true))
  click(off);frame()
  assert(core.talking and mic.open and mic.starts==1,'one click opens the microphone')
  assert(mic.opts.silence_ms==1200 and mic.opts.source=='mic','which ends an utterance at a pause, and is a microphone')
  has(said(),'Talk is on.');has(said(),'waits for Enter')
  await(function()return pill('Talk: listening')end,'the pill says so')
  assert(not pill('Dictate')and not pill('Read aloud'),'one pill for both')

  -- ---- a finished utterance is sent, and the reply is read ------------------------------------
  reply='The lighthouse keeper has a daughter, so should it be the lighthouse, or the harbour?'
  hear('where does');assert(input()=='where does',input())
  hear('where does it start');assert(input()=='where does it start'and #asked==0,'nothing is sent while somebody speaks')
  clock=clock+3;pause()
  await(function()return #asked==1 end,'the pause sends it');assert(asked[1]=='where does it start',asked[1])
  has(said(),'user: where does it start');assert(input()=='','the composer is empty again')
  await(function()return #spoken==1 end,'the reply is read aloud')
  assert(not spk.settings().enabled,'without changing the Read aloud setting')
  await(function()return idle()and mic.open and mic.listening end,'and the microphone is open again')
  await(function()return pill('Talk: reading')and pill('Stop reading')end,'the pill says it is reading')

  -- ---- the reply, heard back through the loudspeaker, is not a person ----------------------------
  local starts=mic.starts
  hear('The lighthouse keeper');hear('The light house keeper has a dotter')
  assert(input()==''and spk.speaking(),'it is not typed, and does not stop the reading')
  pause();frame()
  await(function()return mic.starts==starts+1 end,'the microphone opens again after it')
  assert(#asked==1 and input()==''and spk.speaking(),'nothing was sent')
  starts=mic.starts;mic.listening=false   -- a cough: it ends with no words at all
  await(function()return mic.starts==starts+1 and mic.listening end,'and after a cough')

  -- ---- speaking stops the reading at once ---------------------------------------------------------
  hear('so should it be the lighthouse or');assert(spk.speaking(),'still the reading')
  hear('so should it be the lighthouse no, the harbour, in winter')
  assert(not spk.speaking(),'stopped the moment somebody speaks')
  assert(input()=='no, the harbour, in winter','only their words are typed: '..input())
  reply='Winter it is.'
  clock=clock+3;pause();await(function()return #asked==2 end,'and sent');assert(asked[2]=='no, the harbour, in winter',asked[2])
  await(function()return #spoken==2 and idle()and mic.listening end,'the next reply is read')

  -- the last words of the reading arrive after it has ended
  played();await(function()return not spk.speaking()end,'the reading ends by itself')
  hear('Winter it is');clock=clock+1.3;pause();frame()
  await(function()return mic.listening end,'listening');assert(#asked==2 and input()=='','they are not an answer: '..input())
  -- and an answer in the reply's own words is one
  clock=clock+10;reply='Good.'
  say('winter it is');await(function()return #asked==3 end,'an answer in the same words is sent');assert(asked[3]=='winter it is')

  -- ---- a key, a click and typing stop it ---------------------------------------------------------------
  local function reading(n)await(function()return #spoken==n and spk.speaking()and idle()and mic.listening end,'reading '..n)end
  reading(3)
  core.on_event('keypressed','left shift');core.on_event('keyreleased','left shift');assert(spk.speaking(),'shift alone is not a key')
  core.on_event('keypressed','f8');assert(not spk.speaking(),'a key stops the reading');core.on_event('keyreleased','f8')
  frame();assert(core.talking and mic.listening,'and nothing else')
  clock=clock+10;reply='Yes, and the ice?';say('is there snow on the ground');reading(4)
  core.on_event('mousepressed','left',core.root_view.size.x-3,core.root_view.size.y-3,1);core.on_event('mousereleased','left',core.root_view.size.x-3,core.root_view.size.y-3,1)
  assert(not spk.speaking(),'a click anywhere stops it');core.set_active_view(view)
  clock=clock+10;say('tell me about the ice');reading(5)
  -- a click on another reply's Read aloud is that, not a stop
  local other;await(function()for _,h in ipairs(view.hits)do if h.item and h.item.label=='reply-read'then other=h;return true end end end,'a reply has its button')
  click(other);assert(spk.speaking(),'the clicked reply is read');spk.stop()
  clock=clock+10;say('and the boats');reading(#spoken<7 and 7 or #spoken)

  -- ---- what is typed waits for Enter ------------------------------------------------------------------------
  local n=#asked
  core.set_active_view(view);core.on_event('textinput','A');assert(not spk.speaking(),'typing stops the reading')
  assert(input()=='A','and is typed')
  for c in (' note:'):gmatch('.')do core.on_event('textinput',c)end
  clock=clock+10;hear('the boats are');assert(input()=='A note: the boats are','speech goes in at the caret: '..input())
  core.on_event('textinput','!');hear('the boats are red');assert(input()=='A note: the boats are red!','around what is typed: '..input())
  clock=clock+3;pause();frame(10)
  assert(#asked==n and input()=='A note: the boats are red!','it is not sent by itself')
  await(function()return pill('Talk: Enter sends')end,'and the pill says what will')
  core.on_event('keypressed','return');core.on_event('keyreleased','return')
  await(function()return #asked==n+1 end,'Enter sends it');assert(asked[n+1]=='A note: the boats are red!',asked[n+1])
  await(function()return idle()and spk.speaking()and mic.listening end,'read as well');spk.stop()

  -- ---- said while the model is writing: sent when it has finished -----------------------------------------------
  hold=true;clock=clock+10;say('what colour is the lamp');await(function()return #asked==n+2 end,'sent')
  await(function()return mic.listening and pill('Talk: ')end,'listening');spk.stop()
  -- a spoken yes is not an approval
  view.pending={name='bash',input={command='ls'},summary='ls'};clock=clock+10;say('yes');frame(10)
  assert(view.pending and not view.pending.decision and #asked==n+2 and input()=='yes','it only waits in the composer')
  view.pending=nil;view:set_input('')
  clock=clock+10;say('and who lit it');frame(10)
  assert(#asked==n+2 and input()=='and who lit it','it waits, in sight: '..input())
  say('the first time');assert(input()=='and who lit it the first time','with what is added to it: '..input())
  hold=false;await(function()return #asked==n+3 end,'and goes when the reply is written')
  assert(asked[n+3]=='and who lit it the first time',asked[n+3])
  await(idle,'done');spk.stop()

  -- somebody already speaking is not spoken over
  await(function()return mic.listening end,'listening');n=#asked;hold=true
  clock=clock+10;say('go on');await(function()return #asked==n+1 end,'sent')
  hold=false;await(idle,'done');await(function()return mic.listening end,'listening')
  spk.stop();hear('one more thing');local token=spk.stream_begin();spk.stream_feed(token,'I was about to say something. ')
  await(function()return not spk.speaking()end,'the reading gives way');assert(input()=='one more thing',input())
  view:set_input('');mic.heard='';mic.listening=false;await(function()return mic.listening end,'listening')

  -- ---- a sentence is never a command, nor an answer to something not yet asked --------------------------------------
  n=#asked;clock=clock+10;say('/clear');frame(10)
  assert(#asked==n and input()=='/clear','not run: '..input());has(said(),'it would run as a command')
  view:set_input('');clock=clock+10;say('!ls');frame(10);assert(#asked==n and input()=='!ls','nor this');view:set_input('')
  local question=assert(require('choose').build{prompt='Delete it?',options={{label='yes'},{label='no'}}})
  hold=true;clock=clock+10;say('go on then');await(function()return #asked==n+1 end,'sent')
  await(function()return mic.listening end,'listening');clock=clock+10;spk.stop();say('make it rain')
  bog.choice=question;frame(10)
  assert(not question.decision and input()=='make it rain','said before the question, so no answer to it')
  view:set_input('');clock=clock+10;say('no');await(function()return question.decision end,'said after it, it is one');assert(question.decision.text=='no')
  bog.choice=nil;local log=core.talking.log
  await(function()return log[#log].text=='no'and log[#log].by_hand and log[#log-1].reply=='Delete it?'end,'and is part of what was said')
  hold=false;await(idle,'done');spk.stop()

  -- ---- the microphone is closed while the window is not in front ---------------------------------------------------------
  core.window_focused=false;await(function()return not mic.open end,'closed');frame(10);assert(not mic.open,'and stays closed')
  await(function()return pill('Talk: paused')end,'the pill says so')
  core.window_focused=true;await(function()return mic.listening end,'open again')

  -- ---- off again --------------------------------------------------------------------------------------------------------------
  hear('half a');click(assert(pill('Talk')));frame(10)
  assert(not core.talking and not view.talk and not mic.open,'one click closes the microphone')
  assert(input()=='half a','what was half said stays: '..input());view:set_input('')
  has(said(),'Talk is off.');assert(not said():find('Reading the talk',1,true),'this project is not a book')
  starts=mic.starts;frame(20);assert(mic.starts==starts and pill('Dictate'),'and it stays closed')
  view:voice_command('keep');has(said(),'is not a book')
  -- it is closed too when the recogniser had just ended by itself, or this broke
  command.perform('agent:talk-toggle');assert(mic.open);mic.listening=false;command.perform('agent:talk-toggle')
  assert(not mic.open and not view.voice,'ended between two sentences')
  local tick=Talk.tick;command.perform('agent:talk-toggle');assert(mic.open)
  Talk.tick=function()error('broken')end;await(function()return not core.talking end,'an error ends it');Talk.tick=tick
  assert(not mic.open and not view.talk,'with the microphone closed');has(said(),'ran into an error')
  -- dictation closes the microphone after a recogniser that ends by itself, too
  view:voice_toggle();assert(mic.open);say('dictated');assert(not mic.open and input()=='dictated','closed: '..input());frame(10)
  assert(input()=='dictated','and dictation still sends nothing');view:set_input('')
  assert(not spk.speaking()and not spk.settings().enabled)
  mic.fail='no microphone available (or permission denied)';command.perform('agent:talk-toggle');frame()
  assert(not core.talking,'no microphone, no talk');has(said(),'Talk is off: no microphone available');mic.fail=nil
  -- /new ends it: the next chat is another conversation
  view:voice_command('talk');assert(core.talking and mic.open);bog.new_session()
  if bog.ensure_session then bog.ensure_session()end
  await(function()return not core.talking and not mic.open end,'another chat ends it')

  -- ---- in a book, what was agreed is put forward ------------------------------------------------------------------------------------
  local B=dir..'/lamp-'..os.time()..'-'..math.random(1e9);sys.mkdir_p(B..'/.boggart');util.write_file(B..'/.boggart/story.json','{"title":"The Lamp"}')
  local sb=require 'story.book';local resolve=sb.resolve
  sb.resolve=function(spec)return resolve((spec==nil or spec=='')and B or spec)end   -- the open project is this book
  local sd,prompt=require 'story.draft',nil
  sd.model_impl=function(_,user)prompt=user
    return'{"kind":"fact","body":"The lamp is green.","quote":"the lamp is green"}\n{"kind":"fact","body":"The lamp is haunted.","quote":"perhaps it is haunted"}\n{"kind":"fact","body":"The lamp is blue.","quote":"the lamp is blue"}','end_turn'end
  view.entries={};command.perform('agent:talk-toggle');frame();has(said(),'put forward for the book')
  reply='Green it is, perhaps it is haunted?';clock=clock+10;say('I have decided the lamp is green')
  await(function()return #spoken>0 and spk.speaking()and idle()end,'read')
  view:submit('the lamp is blue');await(idle,'a prompt from elsewhere')
  view:send_prompt('an automation says so');await(idle,'and an automation');n=#asked
  command.perform('agent:talk-toggle');assert(not spk.speaking(),'ending the talk ends the reading')
  await(function()return said():find('Put forward from this talk',1,true)end,said)
  has(prompt,'Author: I have decided the lamp is green');has(prompt,'Boggart: Green it is')
  has(prompt,'Other: the lamp is blue');has(prompt,'Other: an automation says so')
  has(said(),'fact: The lamp is green.');assert(not said():find('lamp is haunted.',1,true)and not said():find('fact: The lamp is blue',1,true),'only what the author said')
  assert(#asked==n,'the chat was not asked')
  local sm=require 'story.model';local name=sb.resolve().name
  assert(#sm.q("SELECT id FROM st_proposal WHERE book = ? AND status = 'pending'",{name})==1,'one proposal')
  assert(#sm.q("SELECT id FROM st_fact WHERE book = ?",{name})==0,'and nothing in canon')
  view:voice_command('keep');has(said(),'nothing has been said since')
  print('Studio talk: sent at a pause, read aloud, stopped by key, click, typing and speech, its own voice, typed text, commands, focus, a book pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
pcall(function()require('speak').stop()end)
require('core').quit(true)
end)
