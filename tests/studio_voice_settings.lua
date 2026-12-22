-- Studio voice and read-aloud settings (BVOICE-12, BVOICE-13, BVOICE-4):
-- the Settings screen shows dictation status and the microphone, language
-- and read-aloud fields, a change there reaches the next dictation with no
-- restart, the reply is read aloud while it streams, and the Tools menu has
-- a Read aloud row that shows and flips the setting. The audio stack and the
-- speaker are faked, so the suite needs no model, microphone or sound.
local ok,err=xpcall(function()
  local SettingsView=require('core.settingsview')
  local AgentView=require('core.agentview')
  local registry=require('shell.registry')
  local modes=require('vimmode')
  local original=modes.enabled;modes.enabled=function()return false end
  local saved_voice=rawget(_G,'voice')
  local opened
  rawset(_G,'voice',{
    built=function()return true end, available=function()return true end,
    model_path=function()return 'fake.bin' end,
    listening=function()return opened~=nil end,
    devices=function()return {{name='Built-in Mic',default=true},{name='Loopback Audio',default=false}} end,
    _pick_device=saved_voice._pick_device,
    start=function(opts)opened=opts;return true end,
    stop=function()opened=nil;return '' end,
  })
  if bog.store and bog.store.kv_set then bog.store.kv_set('voice:prefs','') end

  -- the screen lists the voice fields after the connection ones
  local sv=SettingsView()
  local function field(key)
    for i,f in ipairs(sv:fields())do if f.key==key then return f,i end end
  end
  local st=field('voice_status')
  assert(st and st.value=='ready' and st.readonly,'dictation status is on the screen')
  local _,si=field('voice_status')
  sv:edit(si);assert(sv.focus==nil,'a status line cannot be edited')
  local dev,di=field('voice_device')
  assert(dev and dev.value=='system default','the microphone field shows the default')

  -- typing into the microphone field stores the device, and the next
  -- dictation opens it with no restart
  sv:edit(di);sv.field:input('loop');sv:commit()
  assert(sv.notice and not sv.notice.bad and sv.notice.text:find('Loopback Audio',1,true),
    'saved: '..tostring(sv.notice and sv.notice.text))
  assert(field('voice_device').value=='Loopback Audio','the field shows the choice')
  local view=AgentView();view.entries={};view.edit_mode='insert'
  view:voice_toggle()
  assert(opened and opened.device=='Loopback Audio','dictation opened the chosen microphone')
  view:voice_stop_apply()
  -- an unknown device is refused on the screen, with the reason
  sv:edit(di);sv.field:input('nonesuch');sv:commit()
  assert(sv.notice and sv.notice.bad and sv.notice.text:find('no input device',1,true),
    'refused: '..tostring(sv.notice and sv.notice.text))
  -- /voice devices in the studio
  view:voice_command('devices')
  assert(view.entries[#view.entries].text:find('Loopback Audio',1,true),'/voice devices lists inputs')

  -- read-aloud fields: speed persists and is what the next reading uses
  local spk=require('speak')
  local rate,ri=field('speak_rate')
  assert(rate,'a read-aloud speed field')
  sv:edit(ri);sv.field:input('1.25');sv:commit()
  assert(spk.rate(spk.settings())==1.25,'speed saved: '..tostring(spk.settings().rate))
  local on,oi=field('speak_enabled')
  assert(on and on.value=='off','read aloud starts off')

  -- the Tools menu row shows the setting and flips it
  local row
  for _,r in ipairs(registry.tree.Tools)do if r[2]=='agent:speak-toggle' then row=r end end
  assert(row and row.state and row.state()==false,'a Read aloud row in Tools, showing off')
  require('core.command').perform('agent:speak-toggle')
  assert(row.state()==true and spk.settings().enabled,'the row turns read aloud on')

  -- a streaming reply is read while it streams, keyed by its message
  spk.set('engine','say')
  local said={}
  local h=bog.events.on('speak:chunk',function(_,e)said[#said+1]=e.text end)
  local real_say=spk.say_command
  spk.say_command=function()return nil,'no speaker in tests' end
  view.read_token=spk.stream_begin()
  view:stream('The first sentence. And ')
  assert(said[1]=='The first sentence.','spoken while streaming: '..tostring(said[1]))
  local entry=view.entries[#view.entries]
  assert(spk.speaking()==entry,'the reply being read is the streaming message')
  view:stream('the rest.')
  view:auto_read()
  assert(said[2]=='And the rest.','the rest is read when the turn ends: '..tostring(said[2]))
  assert(view.read_token==nil,'the reading is closed')
  bog.events.off(h);spk.say_command=real_say;spk.stop()
  require('core.command').perform('agent:speak-toggle')
  assert(row.state()==false,'and off again')

  if bog.store and bog.store.kv_set then bog.store.kv_set('voice:prefs','') end
  rawset(_G,'voice',saved_voice);modes.enabled=original
  print('Studio voice settings: status, microphone, speed, menu row, streaming read aloud')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
