-- tests/bmux_fleet_sections.lua -- the Fleet section registry (BMUX-340).
--
-- An extension that wants its own block in the cTUI Fleet pane used to wrap
-- bmux.tuifleet.new and patch the modal it returned. This suite registers a
-- fake section through tuifleet.add_section and checks, against a modal with
-- no server behind it, that the pane draws it, routes its key and its row
-- clicks, contains a section that raises, keeps it across a new modal (what a
-- reconnect makes) and drops it on remove_section.
--
-- Run from the source root: boggart --eval tests/bmux_fleet_sections.lua
local Fleet=require 'bmux.tuifleet'
local passed,failed=0,0
local function ok(cond,name)
  if cond then passed=passed+1 else failed=failed+1;io.write('FAIL: ',name,'\n')end
end

-- a canvas that keeps what was written, line by line
local function canvas(w,h)
  local tc={lines={}}
  function tc.clear()for y=0,h-1 do tc.lines[y]=string.rep(' ',w)end end
  function tc.puts(x,y,text)
    local line=tc.lines[y]or string.rep(' ',w)
    tc.lines[y]=(line:sub(1,x)..text..line:sub(x+#text+1)):sub(1,w)
  end
  function tc.find(pat)for y=0,h-1 do if (tc.lines[y]or''):find(pat,1,true)then return y end end end
  return tc
end
local function draw(ui)local tc=canvas(80,24);ui:draw(tc,80,24);return tc end

ok(type(Fleet.add_section)=='function','tuifleet.add_section exists')
if type(Fleet.add_section)~='function'then
  io.write(passed,' passed, ',failed,' failed\n');os.exit(1)
end

local app={opts={},dirty=false}
local ui=Fleet.new(app);ui:open('fleet')

local keyed,clicked
Fleet.add_section{name='fake',order=5,title='Fake work',key='T',label='Fake tasks',
  rows=function(ctx)
    ok(ctx.ui==ui and ctx.app==app,'rows gets the modal and the app')
    return {'queued: 3',{text='running: build',color='8ce99a',run=function(c)clicked=c end}}
  end,
  on_key=function(ctx)keyed=ctx end}

local tc=draw(ui)
local ty=tc.find('Fake work (T)')
ok(ty~=nil,'the section title is drawn')
ok(tc.find('queued: 3')==(ty or 0)+1,'a string row is drawn under its title')
local ry=tc.find('running: build')
ok(ry==(ty or 0)+2,'a table row is drawn too')
ok(tc.find('No agents. Press n to launch one.')~=nil,'the empty agent list still says so')
ok(tc.find('T Fake tasks')~=nil,'the section key is listed with the actions')

ui:input{type='key',char='T'}
ok(keyed and keyed.ui==ui,'the section key runs on_key with the modal')

ui:input{type='mouse',button=0,mx=3,my=ry or -1}
ok(clicked and clicked.ui==ui,'a click on a row with run runs it')

-- order puts a lower-ordered section first
Fleet.add_section{name='early',order=-1,rows=function()return {'first'}end}
tc=draw(ui)
ok((tc.find('early')or 99)<(tc.find('Fake work')or 0),'sections are drawn in order')
local names=Fleet.sections()
ok(names[1]=='early'and names[2]=='fake','sections() lists names in order')

-- a raising section is one line, and the pane still draws
Fleet.add_section{name='broken',order=9,rows=function()error('boom')end}
tc=draw(ui)
ok(tc.find('section failed:')~=nil,'a raising section shows one failure line')
ok(tc.find('Fake work')~=nil,'the other sections still draw')
Fleet.remove_section('broken')

-- keys are validated
ok(not pcall(Fleet.add_section,{name='bad',rows=function()end,key='n',on_key=function()end}),
  'a built-in key is refused')
ok(not pcall(Fleet.add_section,{name='dup',rows=function()end,key='T',on_key=function()end}),
  'a key another section holds is refused')
ok(not pcall(Fleet.add_section,{name='nokey',rows=function()end,key='Z'}),'a key without on_key is refused')
ok(not pcall(Fleet.add_section,{rows=function()end}),'a section needs a name')
ok(pcall(Fleet.add_section,{name='fake',order=5,title='Fake work',key='T',on_key=function(ctx)keyed=ctx end,
  rows=function()return {'queued: 3'}end}),'re-adding a name replaces it, key and all')

-- the registry outlives a modal: a reconnect makes a new one
ui:close()
local app2={opts={},dirty=false};local ui2=Fleet.new(app2);ui2:open('fleet')
ok(draw(ui2).find('Fake work')~=nil,'a new modal draws the registered section')
app2.dirty=false;Fleet.invalidate()
ok(app2.dirty==true,'invalidate marks an open modal dirty')
app.dirty=false;Fleet.invalidate()
ok(app.dirty==false,'a closed modal is not touched')

ok(Fleet.remove_section('fake')==true,'remove_section reports a removal')
Fleet.remove_section('early')
tc=draw(ui2)
ok(tc.find('Fake work')==nil and tc.find('T Fake tasks')==nil,'a removed section is gone')
ok(#Fleet.sections()==0,'the registry is empty again')
-- a jailed agent's row says which jail, an open one's does not (BSWARM-36)
local function fleet_row(id,name,sandbox)
  return {remote_id=id,short_id=id,name=name,state='idle',provider='boggart',capabilities={},sandbox=sandbox}
end
ui2.source={rows={fleet_row('R1','held',{mode='read-only',network='deny'}),fleet_row('R2','open',{mode='off',network='allow'})},close=function()end}
tc=draw(ui2)
ok(tc.find('held | idle | jail read-only, network deny')~=nil,'the row shows the jail and its network')
ok(tc.lines[tc.find('open | idle')or 0]:find('jail',1,true)==nil,'an agent outside the jail shows none')
ui2:close()

io.write(passed,' passed, ',failed,' failed\n')
if failed>0 then os.exit(1)end
