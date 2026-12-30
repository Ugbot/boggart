if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local json=require 'json'
local Native=require 'terminal.client';local Fleet=require 'bmux.fleetclient';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-ctui-fleet-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,fleet,layout,probe,daemon,observed_id;local stopped=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  -- bounds a hang: each wait ends on its condition (10 s ran out under load)
  local deadline=uv.hrtime()+30e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'cTUI Fleet deadline')..'\n'..screen()..'\n'..
    (observed_id and require('json').encode(fleet:find(observed_id))or ''))
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and (why.message..' '..require('json').encode(why.response or {})));return result
end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local function write(text)assert(child:write(text)==#text)end
local function prefix(key)write('\2'..key)end
local function esc()write('\27')end
local function paste(text)write('\27[200~'..text..'\27[201~')end
local function open_fleet()
  prefix('f');await(function()return screen():find('Bmux | Fleet | live',1,true)end)
end
-- Down moves one row, and the next Down is sent only once the screen shows
-- the selection has moved. Pressing on a 50 ms clock overshot under load: a
-- press still in flight when the target row appeared moved the cursor past
-- it, and the next key acted on the wrong runtime.
-- the screen without the rows' attention marks (needs you, unread, failed)
local function unmarked()
  local s='\n'..screen()
  for _,mark in ipairs{'! ','• ','x '}do s=s:gsub('\n([> ] )'..mark..'(R%d)','\n%1%2')end
  return s
end
local function selected_row()return unmarked():match('\n> (R%d+) ')end
local function select_agent(id)
  local pressed_at
  await(function()
    local marker
    for i,r in ipairs(fleet:view().agents)do if r.id==id then marker='> R'..i..' '..r.name..' |';break end end
    if marker and unmarked():find(marker,1,true)then return true end
    local now=selected_row()
    if now and now~=pressed_at then pressed_at=now;write('\27[B')end
  end,'select Fleet runtime '..id)
end
local function start()
  local command='before=$(stty -g); '..q(uv.exepath())..' bmux --socket '..q(socket)
    ..'; status=$?; after=$(stty -g); [ "$before" = "$after" ] || exit 91; exit "$status"'
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',command},cols=110,rows=32,history=32,
    -- t opens the team here; bmux_agent_team covers opening it on spawn
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart','BOGGART_BMUX_AUTO_TEAM=0'}})
  await(function()return screen():find('Bmux |',1,true)and screen():find('live',1,true)end)
end
-- A prompt editor closes when the tui gets the command's reply. The next Esc
-- closes the editor if it is still open, or Fleet if it is not, so a test must
-- see it closed before sending one. The draw lags the state, never leads it,
-- so a closed editor on screen means it is closed (BMUX-28 paces draws).
local function editor_closed()
  await(function()local s=screen();return s:find('Bmux | Fleet',1,true)and not s:find('Prompt ',1,true)end,
    'prompt editor closes on its reply')
end
local function prompt(text)
  open_fleet();await(function()return screen():find('p Send prompt',1,true)end)
  write('p');await(function()return screen():find('Prompt ',1,true)end)
  paste(text);write('\r');editor_closed()
end
local function detach()
  prefix('q');await(function()local p=child:process_state();return p.exited and p.eof end)
  assert(child:process_state().exit_status==0,'clean exit restores exact termios')
  child:close();child=nil
end
local ok,why=xpcall(function()
  -- Keep the model fixture's persisted manual-approval setting in a fresh
  -- daemon home, independent of this test runner and repeated CTest runs.
  assert(uv.fs_mkdir(dir..'/server',448))
  daemon=proc.start('exec env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' '
    ..q(uv.exepath())..' serve --socket '..q(socket),90)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end)
  admin=Native.new{socket=socket,timeout_ms=30000};fleet=Fleet.new{socket=socket,timeout_ms=30000}
  layout=Layout.new{socket=socket,timeout_ms=30000}
  local ready,probing=false,false
  await(function()
    if not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
    return ready
  end)
  good(function(cb)fleet:start(cb)end);good(function(cb)layout:start(cb)end)
  start();prefix('a');await(function()return screen():find('New server agent | live',1,true)and screen():find('Boggart TUI',1,true)end)
  write('\r')
  local launched
  await(function()for _,r in ipairs(fleet:view().agents)do if r.provider=='boggart'and r.capabilities.prompt then launched=r;return true end end end,'default Boggart profile launches actual TUI')
  local first_id=launched.id
  await(function()return screen():find('[read-only]',1,true)end)
  open_fleet();write('x');await(function()return screen():find('? (y confirms',1,true)end)
  write('y');await(function()return fleet:find(first_id).state=='stopped'end)
  esc();await(function()return not screen():find('Bmux | Fleet',1,true)end)

  -- This second actual TUI uses only the deterministic model fixture; server,
  -- channel, session, terminal and native CLI inputs remain real.
  local result=good(function(cb)fleet:launch({provider='boggart',name='Fixture 🦊',cmd=uv.exepath(),
    args={'--eval',uv.cwd()..'/tests/fixtures/agent_control_tui.lua'},cols=300,rows=80,history=128},cb)end)
  local id=result.agent_id;observed_id=id
  await(function()return fleet:find(id)and fleet:find(id).capabilities.prompt end)
  local attached,attach_error,wide=false
  admin:attach(result.terminal_id,result.terminal_generation,{tail=256,stream=false},function(e,s)
    attached=true;attach_error=e;wide=s
  end)
  await(function()return attached end)
  assert(not attach_error,attach_error and attach_error.message)
  local wv=wide:view();assert(wv.cols==300 and wv.cols*(wv.rows+#wv.scrollback.rows)<=32768,'a full tail narrows to the cell bound')
  local detached=false;wide:detach(function()detached=true end);await(function()return detached end)
  local pid,sid=fleet:find(id).pid,fleet:find(id).session_id
  open_fleet();write('\27[B');await(function()return screen():find('> R2 Fixture 🦊',1,true)end)
  write('\r');await(function()return screen():find('Fixture 🦊 [read-only]',1,true)end)
  prefix('c');await(function()return screen():find('Fixture 🦊 [controlling]',1,true)end)
  assert(request('GET','/terminals').total==2)
  prompt('A👩‍💻')
  await(function()return fleet:find(id).state=='idle'and fleet:find(id).control_result and fleet:find(id).control_result.accepted end)
  esc();await(function()return screen():find('FIXTURE_ANSWER:A👩‍💻',1,true)end,'structured prompt reaches native agent view')
  open_fleet();write('p');await(function()return screen():find('Prompt Fixture',1,true)end)
  paste('é👩‍💻🇬🇧');write('\27[D')
  await(function()return screen():find('> é👩‍💻🇬🇧',1,true)end,'caret preserves the complete flag under it')
  write('\27[C\127\r');editor_closed()
  await(function()return fleet:find(id).state=='idle'and fleet:find(id).control_result and fleet:find(id).control_result.id~='none'end)
  esc();await(function()return screen():find('FIXTURE_ANSWER:é👩‍💻',1,true)end,'backspace removes one complete flag grapheme')
  prefix('c');await(function()return screen():find('[controlling]',1,true)end)
  write('human draft');await(function()return fleet:find(id).draft_bytes==11 end)
  prompt('must not overwrite')
  await(function()return screen():find('human input',1,true)or screen():find('draft',1,true)end)
  assert(fleet:find(id).draft_bytes==11)
  paste('MODAL_MUST_NOT_TYPE\r');esc()
  await(function()return screen():find('[controlling]',1,true)end)
  assert(fleet:find(id).draft_bytes==11,'Fleet and editor paste never reaches controlled terminal')
  write('\21');await(function()return fleet:find(id).draft_bytes==0 end)
  prompt('approval');await(function()return fleet:find(id).request and screen():find('a Approve',1,true)end)
  write('r');await(function()return fleet:find(id).state=='idle'and not fleet:find(id).request end)
  esc();await(function()return screen():find('FIXTURE_REJECTED',1,true)end)
  prompt('approval');await(function()return fleet:find(id).request and screen():find('a Approve',1,true)end)
  write('a');await(function()return fleet:find(id).state=='idle'and not fleet:find(id).request end)
  esc();await(function()return screen():find('FIXTURE_APPROVED',1,true)end)
  -- what is asked is on screen, not only 'B.txt +1 -0' (BMUX-157)
  prompt('approval write')
  await(function()local r=fleet:find(id).request;return r and r.diff and r.diff.hunk[1][2]=='hello from mock agent'end,'/fleet carries the hunk')
  await(function()return screen():find('+ hello from mock agent',1,true)and screen():find('v View request',1,true)end,'Fleet draws the hunk')
  write('v');await(function()return screen():find('Bmux | Fleet request',1,true)and screen():find('+ hello from mock agent',1,true)end,'v reads it in full')
  write('q');await(function()return screen():find('a Approve',1,true)end)
  write('r');await(function()return fleet:find(id).state=='idle'and not fleet:find(id).request end)
  esc();await(function()return screen():find('FIXTURE_NOT-WRITTEN',1,true)end)
  prompt('wait');await(function()return fleet:find(id).state=='running'and screen():find('i Interrupt',1,true)end)
  write('i');await(function()return fleet:find(id).state=='idle'end);esc()
  await(function()return screen():find('[controlling]',1,true)end)
  prompt('workers')
  local worker
  await(function()for _,r in ipairs(fleet:view().agents)do if r.parent==id and r.capabilities.stop then worker=r;return true end end end)
  -- Worker focus must reveal the original parent terminal, not create a TUI.
  await(function()return screen():find('R3 coder | running',1,true)end,'terminal observer has worker roster')
  -- Agent-teams mode (BMUX-57): t on the parent splits its pane so each live
  -- worker gets a read-only pane beside it; focus stays on the parent.
  local team
  await(function()
    team={};local all=0
    for _,r in ipairs(fleet:view().agents)do if r.parent==id then all=all+1;if r.capabilities.stop then team[#team+1]=r end end end
    return all>=5 and #team==2
  end,'two live workers beside three finished ones')
  select_agent(id);await(function()return screen():find('t Open team (2)',1,true)end,'Fleet offers the team')
  write('t')
  local function team_leaves()
    local v=layout:view();local surface
    for _,w in ipairs(v.workspaces)do if w.id==v.selected_workspace_id then
      for _,s in ipairs(w.surfaces)do if s.id==w.selected_surface_id then surface=s;surface.workspace_id=w.id end end
    end end
    local leaves={}
    local function walk(n)if n.type=='leaf'then leaves[#leaves+1]=n else walk(n.a);walk(n.b)end end
    walk(surface.tree);return leaves,surface
  end
  local function bound(leaf,agent)for _,view in ipairs(leaf.views)do if view.agent_id==agent then return true end end end
  await(function()
    local leaves,surface=team_leaves()
    return #leaves==3 and bound(leaves[1],id)and bound(leaves[2],team[1].id)and bound(leaves[3],team[2].id)
      and surface.focused_pane_id==leaves[1].id
  end,'open team: three leaves bound to the parent and its two workers, parent focused')
  await(function()
    local s=screen();local a=s:find('[worker | running]',1,true)
    return a and s:find('[worker | running]',a+1,true)and s:find('worker of Fixture',1,true)and s:find('Team: 2 workers',1,true)
  end,'each worker pane shows its roster row read-only')
  -- A second t finds the team already shown and adds nothing.
  open_fleet();select_agent(id);write('t')
  await(function()return screen():find('Team: 2 workers',1,true)and not screen():find('Bmux | Fleet',1,true)end)
  assert(#team_leaves()==3,'reopening the team reuses its panes')
  do
    local leaves,surface=team_leaves()
    for i=3,2,-1 do
      good(function(cb)layout:command('view_close',{workspace_id=surface.workspace_id,surface_id=surface.id,pane_id=leaves[i].id},cb)end)
    end
    await(function()return #team_leaves()==1 end,'closing the team panes returns the single parent pane')
  end
  open_fleet()
  select_agent(worker.id);await(function()return screen():find('x Cancel worker',1,true)end)
  write('\r');await(function()return screen():find('Fixture 🦊 [controlling]',1,true)end)
  assert(request('GET','/terminals').total==2)
  open_fleet();write('x');await(function()return screen():find('Cancel worker',1,true)and screen():find('y confirms',1,true)end)
  write('y');await(function()return fleet:find(worker.id).state=='stopped'end)
  local second_worker
  for _,r in ipairs(fleet:view().agents)do if r.parent==id and r.id~=worker.id and r.capabilities.stop then second_worker=r;break end end
  assert(second_worker);select_agent(second_worker.id);write('x')
  await(function()return screen():find('y confirms',1,true)end);write('y')
  await(function()return fleet:find(second_worker.id).state=='stopped'and fleet:find(id).state=='idle'end)
  esc();await(function()return not screen():find('Bmux | Fleet',1,true)end)

  -- Exercise literal argv launcher and process-only capability display.
  prefix('a');await(function()return screen():find('New server agent',1,true)end)
  write('\27[<0;3;6M\27[<0;3;6m') -- actual mouse chooses Custom
  await(function()return screen():find('Server agent command',1,true)end)
  paste('/bin/sh -c "printf FOREIGN; IFS= read -r line"');write('\r')
  await(function()return screen():find('FOREIGN',1,true)and screen():find('[read-only]',1,true)end)
  local foreign
  await(function()for _,r in ipairs(fleet:view().agents)do if r.provider=='custom'then foreign=r;return true end end end)
  open_fleet()
  -- Select newest row with Up from the retained worker selection.
  select_agent(foreign.id)
  assert(not screen():find('p Send prompt',1,true),'foreign executable has no inferred semantic controls')
  child:resize(26,12);await(function()return screen():find('Fleet',1,true)and screen():find('x Stop',1,true)end,'narrow Fleet keeps actions available')
  write('x');await(function()return screen():find('y confirms',1,true)end);write('y')
  await(function()return fleet:find(foreign.id).state=='stopped'end)
  esc();child:resize(110,32);await(function()return not screen():find('Bmux | Fleet',1,true)end)

  -- Reopen after removing a reference and rejoin after every native reader closes.
  local count=request('GET','/terminals').total
  open_fleet();select_agent(id);write('\r')
  await(function()return screen():find('Fixture 🦊 [read-only]',1,true)end)
  prefix('x')
  await(function()
    for _,view in pairs(layout.refs)do if view.kind=='agent'and view.agent_id==id then return false end end
    return true
  end,'closing the parent reference removes its view')
  assert(uv.kill(pid,0))
  open_fleet();write('\r')
  await(function()return screen():find('Fixture 🦊 [read-only]',1,true)end,'Fleet reopens the same runtime')
  assert(request('GET','/terminals').total==count)
  detach()
  assert(uv.kill(pid,0)and fleet:find(id).session_id==sid)
  start();open_fleet();select_agent(id)
  write('\r');await(function()return screen():find('Fixture 🦊 [read-only]',1,true)end)
  assert(request('GET','/terminals').total==count and request('GET','/terminals/'..result.terminal_id).pid==pid)
  detach()

  -- A runtime launched headless (POST /fleet/launch) onto a host with no
  -- workspace: Fleet Focus must create the workspace and show it, not crash.
  local ids={};for _,w in ipairs(layout:view().workspaces)do ids[#ids+1]=w.id end
  for _,wid in ipairs(ids)do good(function(cb)layout:command('workspace_remove',{workspace_id=wid},cb)end)end
  assert(#layout:view().workspaces==0)
  local headless=good(function(cb)fleet:launch({provider='custom',name='Headless',cmd='/bin/sh',
    args={'-c','printf HEADLESS; IFS= read -r line'},cols=80,rows=24,history=128},cb)end)
  start();open_fleet();select_agent(headless.agent_id);write('\r')
  await(function()
    if child:process_state().exited then error('cTUI exited on Fleet Focus with no workspace\n'..screen())end
    return screen():find('HEADLESS',1,true)and screen():find('Headless [read-only]',1,true)
  end,'Fleet Focus on an empty host creates a workspace and shows the runtime')
  detach()

  -- An OSC 9 from a background pane (BMUX-42): the server flags it, Fleet
  -- marks its row, ! selects the first agent needing you, Ctrl-B A brings its
  -- pane forward, and having it in front of you marks it read.
  local ringer=good(function(cb)fleet:launch({provider='custom',name='Ringer',cmd='/bin/sh',
    args={'-c',"printf '\\033]9;build finished\\007RINGER'; IFS= read -r line"},cols=80,rows=24,history=128},cb)end)
  await(function()local r=fleet:find(ringer.agent_id);return r and r.attention end,'OSC 9 from a background pane needs you')
  start();open_fleet()
  local ring_marker
  for i,r in ipairs(fleet:view().agents)do if r.id==ringer.agent_id then ring_marker='! R'..i..' Ringer |'end end
  await(function()return screen():find(ring_marker,1,true)and screen():find('! Next needing you',1,true)end,'Fleet marks the unread row')
  assert(not screen():find('> '..ring_marker,1,true),'the ringing row starts unselected')
  write('!');await(function()return screen():find('> '..ring_marker,1,true)end,'! selects the agent that needs you')
  assert(fleet:find(ringer.agent_id).attention,'selecting is not reading')
  esc();await(function()return not screen():find('Bmux | Fleet',1,true)end)
  prefix('A');await(function()return screen():find('RINGER',1,true)and screen():find('Ringer [read-only]',1,true)end,'Ctrl-B A shows the pane')
  await(function()return not fleet:find(ringer.agent_id).attention end,'the pane in front of you is read')
  open_fleet();write('!');await(function()return screen():find('No agent needs you',1,true)end)
  esc();detach()

  -- a row that needs you comes first, whatever its place in the roster; an
  -- unread one is marked, and m marks it read (BMUX-41)
  local asker=good(function(cb)fleet:launch({provider='boggart',name='Asker',cmd=uv.exepath(),
    args={'--eval',uv.cwd()..'/tests/fixtures/agent_control_tui.lua'},cols=80,rows=24,history=0},cb)end).agent_id
  await(function()local r=fleet:find(asker);return r and r.capabilities.prompt end)
  start();open_fleet()
  local function first_row()return screen():match('live[^\n]*\n([^\n]*)')or ''end
  assert(not first_row():find('Asker',1,true),'the newest agent starts at the end')
  good(function(cb)fleet:command(asker,1,'prompt',{text='approval'},cb)end)
  await(function()return first_row():find('! R%d+ Asker | waiting_for_approval')end,'the agent that needs you is first')
  good(function(cb)fleet:command(asker,1,'approve',{request_id=fleet:find(asker).request.id,decision='reject'},cb)end)
  await(function()return fleet:find(asker).attention_state=='unread'and screen():find('• R%d+ Asker | idle')and not first_row():find('Asker',1,true)end,
    'its turn over, it is unread in its own place')
  select_agent(asker);write('m')
  await(function()return fleet:find(asker).attention_state=='idle'and not screen():find('• R%d+ Asker')end,'m marks it read')
  esc();detach()

  -- Fleet diff and commit run by the server in the agent's cwd (BMUX-158):
  -- d opens a diff view of the agent's uncommitted work, c commits it with
  -- a Boggart-Agent trailer after the person confirms; no model is asked.
  local repo=dir..'/repo'
  local function sh(cmd)local p=io.popen(cmd..' 2>&1');local out=p:read('a');p:close();return out end
  local G='git -C '..q(repo)..' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
  sh('git init -q -b main '..q(repo));sh(G..'config user.name t');sh(G..'config user.email t@example.invalid')
  local f=assert(io.open(repo..'/a.txt','w'));f:write('one\n');f:close()
  sh(G..'add -A');sh(G..'commit -q -m init')
  f=assert(io.open(repo..'/c.txt','w'));f:write('C\n');f:close()
  f=assert(io.open(repo..'/a.txt','a'));f:write('two\n');f:close()
  local worker_agent=good(function(cb)fleet:launch({provider='custom',name='Gitwork',cmd='/bin/sh',
    args={'-c','IFS= read -r line'},cwd=repo,cols=80,rows=24,history=0},cb)end)
  start();open_fleet();select_agent(worker_agent.agent_id)
  await(function()return screen():find('d Diff',1,true)and screen():find('c Commit',1,true)end,'Fleet offers diff and commit')
  await(function()return screen():find('Gitwork | alive | ⎇ main ● 2 +1 -0',1,true)end,'the row shows branch, dirty files and diff size')
  write('d');await(function()return screen():find('Bmux | Fleet diff',1,true)and screen():find('A c.txt',1,true)end,'d opens a diff view')
  write('q');await(function()return screen():find('Bmux | Fleet | live',1,true)end)
  write('c');await(function()return screen():find('Commit message for Gitwork',1,true)end)
  paste('feat: C');write('\r');await(function()return screen():find('y confirms',1,true)end)
  write('y');await(function()return screen():find('Committed ',1,true)end,'the commit is reported')
  assert(sh(G..'log -1 --format=%s'):match('^feat: C'),'the agent cwd has the commit')
  assert(sh(G..'log -1 --format=%B'):find('Boggart-Agent: '..worker_agent.agent_id,1,true),'with Boggart-Agent')
  esc();await(function()return not screen():find('Bmux | Fleet',1,true)end)
  detach()

  -- Saved modal actions and prompt composers reject replacement state locally.
  probe=require('bmux.tui').new{socket=socket};probe:start();probe:arrange(80,24)
  await(function()return probe.fleet.client and probe.fleet.client.live end);probe:arrange(80,24)
  local ui=probe.fleet;local row=ui.source:find(id)
  local saved
  for _,item in ipairs(ui:actions(row))do if item.key=='p'then saved=item.run end end
  assert(saved);saved();assert(ui.editor)
  row.session_id=sid+1;local seq=ui.client.sequence
  ui.editor.submit('stale conversation')
  assert(ui.client.sequence==seq and ui.message:find('conversation changed',1,true))
  row.session_id=sid
  await(function()return fleet:find(id).state=='idle'end)
  good(function(cb)fleet:command(id,row.generation,'prompt',{text='approval'},cb)end)
  await(function()return row.request end)
  local first_request=row.request.id;local approve
  await(function()local r=fleet:find(id);return r.request and r.request.id==first_request and r.capabilities.approve end)
  for _,item in ipairs(ui:actions(row))do if item.key=='a'then approve=item.run end end
  assert(approve)
  good(function(cb)fleet:command(id,row.generation,'approve',{request_id=first_request,decision='reject'},cb)end)
  await(function()return fleet:find(id).state=='idle'end)
  good(function(cb)fleet:command(id,row.generation,'prompt',{text='approval'},cb)end)
  await(function()return row.request and row.request.id~=first_request end)
  seq=ui.client.sequence;approve()
  assert(ui.client.sequence==seq and ui.message=='Approval request expired','saved approval cannot transfer to a new request')
  -- `row` is the probe's record; `fleet` is another client and hears of the
  -- request on its own stream, later on a loaded machine
  await(function()local r=fleet:find(id);return r.request and r.request.id==row.request.id and r.capabilities.approve end)
  good(function(cb)fleet:command(id,row.generation,'approve',{request_id=row.request.id,decision='approve'},cb)end)
  await(function()return fleet:find(id).state=='idle'end)
  -- Resume (BSTUD-84): the launcher lists the threads' sessions; one in use is
  -- refused, a free one launches with its session and directory, and the last
  -- entry still takes a typed id.
  do
    local real=ui.client.transport.request;local launched
    ui.client.transport.request=function(self,method,path,body,cb,stream)
      if path=='/threads'then
        cb(nil,{threads={
          {id='t_a',title='first',branch='boggart/first',state='idle',sid='41',cwd='/w/first',leased=json.null,active_turn=json.null},
          {id='t_b',title='driven',branch='boggart/driven',state='idle',sid='42',cwd='/w/driven',leased={pid=7}},
          {id='t_c',title='no session yet',branch='boggart/none',state='idle'},
          {id='t_d',title='third',branch='boggart/third',state='idle',sid='43',cwd='/w/third',active_turn={state='running'}}}},200);return {done=true}
      elseif path=='/fleet/launch'then
        launched=json.decode(body);cb({kind='http',message='fixture refuses'},{error='fixture refuses'},400);return {done=true}
      end
      return real(self,method,path,body,cb,stream)
    end
    local function press(k)ui:input{type='key',key=k}end
    local function drawn()
      local out={};ui:draw({clear=function()end,puts=function(_,_,s)out[#out+1]=s end},100,20);return table.concat(out,'\n')
    end
    ui:open('launch');press('down');press('enter')
    local text=drawn()
    assert(text:find('Resume a Boggart session',1,true)and text:find('> first  boggart/first  idle',1,true),text)
    assert(text:find('driven  boggart/driven  idle  [in use]',1,true)and text:find('third  boggart/third  idle  [in use]',1,true),text)
    assert(not text:find('no session yet',1,true)and text:find('Type a session ID',1,true)and #ui.resume==4,text)
    press('down');press('enter')
    assert(not launched and ui.message:find('pid 7 holds it',1,true),'a driven session is not resumed: '..tostring(ui.message))
    press('up');press('enter')
    assert(launched and launched.provider=='boggart'and launched.resume_id=='41'and launched.cwd=='/w/first'and launched.name=='first',json.encode(launched or {})..tostring(ui.message))
    ui.index=4;press('enter');assert(ui.editor and ui.editor.title=='Server Boggart session ID','a typed id stays')
    ui.editor=nil;ui.client.transport.request=real
  end
  -- Lose one real launch acknowledgement, then activate the launcher's actual
  -- Retry key. The shared client must retain identical bytes and one process.
  local original=ui.client.transport.request;local sent={};local lost=false
  ui.client.transport.request=function(self,method,path,body,cb,stream)
    if path=='/fleet/launch'then
      sent[#sent+1]=body
      return original(self,method,path,body,function(e,v,status)
        if not e and not lost then lost=true;cb({kind='timeout',message='fixture lost launch acknowledgement'})else cb(e,v,status)end
      end,stream)
    end
    return original(self,method,path,body,cb,stream)
  end
  ui:open('launch');ui:launch{provider='custom',name='Retry fixture',cmd='/bin/sh',args={'-c','IFS= read -r line'}}
  await(function()return ui.client.uncertain and ui.client.pending end)
  local retained=request('GET','/terminals').total
  ui:input{type='key',key='char',char='u'}
  await(function()return not ui.client.pending and not probe.client.busy end)
  assert(#sent==2 and sent[1]==sent[2]and request('GET','/terminals').total==retained)
  probe:close();probe=nil

  -- Threads stopped on something, after a restart (BSWARM-45): a second
  -- server starts on a store another one left behind. One turn was cut off by
  -- a crash (its row still says running), one waits on an approval, one on CI.
  local home=dir..'/restarted';assert(uv.fs_mkdir(home,448));assert(uv.fs_mkdir(home..'/work',448))
  local seed=assert(io.open(home..'/seed.lua','w'))
  seed:write(([[
    local store,TS,json=bog.store,require 'threadstore',require 'json'
    local function thread(title,state,messages)
      local sid=store.sess_create(title,'fixture');store.sess_save(sid,title,'fixture',messages)
      return assert(TS.create{title=title,state=state,cwd=%q,session_id=sid}).id
    end
    local said={{role='user',content='go'}}
    local cut=thread('Cut off','running',{said[1],{role='assistant',content={{type='tool_use',id='u1',name='bash',input={command='true'}}}}})
    local asks=thread('Asks','idle',said);local ci=thread('On CI','idle',said)
    local A=require 'approvals';local input={path=%q,content='approved from the Fleet\n'}
    store.kv_set('approval:perm:old.1',json.encode{v=1,request_id='perm:old.1',tool='write',input=input,
      input_hash=A.input_hash('write',input),thread_id=asks,created=os.time()-120,deadline=os.time()+3600,state='pending'})
    require('waitpoint').create{kind='ci',thread_id=ci}
    io.write('IDS ',cut,' ',asks,' ',ci,'\n')]]):format(home..'/work',home..'/work/ok.txt'))
  seed:close()
  -- nothing listens on port 1: a turn this starts fails at once and calls no model
  local env='env HOME='..q(home)..' BOGGART_HOME='..q(home..'/.boggart')..' ANTHROPIC_API_KEY=fixture ANTHROPIC_BASE_URL=http://127.0.0.1:1 '
  local pipe=io.popen('cd '..q(home)..' && '..env..q(uv.exepath())..' --eval '..q(home..'/seed.lua')..' 2>&1');local said=pipe:read('a');pipe:close()
  local cut,asks,ci=said:match('IDS (%S+) (%S+) (%S+)');assert(cut,said)
  layout:close();fleet:close();admin:close()
  assert(uv.kill(daemon.pid,'sigterm'));assert(daemon:wait().code==0,'clean daemon shutdown')
  socket=dir..'/sock2';daemon=proc.start('exec '..env..q(uv.exepath())..' serve --socket '..q(socket),90)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'end)
  admin=Native.new{socket=socket,timeout_ms=30000};fleet=Fleet.new{socket=socket,timeout_ms=30000}
  layout=Layout.new{socket=socket,timeout_ms=30000}
  ready,probing=false,false
  await(function()
    if not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
    return ready
  end)
  good(function(cb)fleet:start(cb)end);good(function(cb)layout:start(cb)end)
  local function on(tid)for _,r in ipairs(fleet:view().agents)do if r.thread_id==tid and r.source=='thread'then return r end end end
  await(function()return on(cut)and on(asks)and on(ci)end,'every stopped thread has a row')
  assert(on(cut).state=='interrupted'and on(cut).wait.kind=='interrupted'and on(cut).wait.reason=='crash',json.encode(on(cut)))
  assert(on(asks).wait.kind=='approval'and on(ci).wait.kind=='ci'and on(ci).state=='waiting')
  for _,r in ipairs(fleet:view().agents)do assert(r.state~='running','a reaped thread is not shown running: '..json.encode(r))end
  for _,t in ipairs(request('GET','/threads').threads)do assert(t.state~='running','nor in the thread list')end
  start();open_fleet()
  await(function()
    local s=screen()
    return s:find('Cut off | interrupted %(crash%) %d+[smh]')and s:find('Asks | waits on approval [23]m')and s:find('On CI | waits on ci %d+[sm]')
  end,'each says what it waits on and for how long')
  assert(not screen():find('| running',1,true))
  -- approving from the row runs the parked call once, and the ask is gone
  select_agent(on(asks).id);await(function()return screen():find('a Approve',1,true)end)
  write('a')
  await(function()local r=on(asks);return not(r and r.request)and uv.fs_stat(home..'/work/ok.txt')end,'approving from Fleet resolves the ask')
  assert(#request('GET','/approvals').approvals==0)
  -- resuming is POST /threads/:id/resume: the turn is queued again. The serve
  -- runs one turn at a time and refuses while the approved call's turn goes on.
  -- So a refusal says why, and pressing it again once that turn is over works.
  select_agent(on(cut).id);await(function()return screen():find('e Resume',1,true)end)
  local again=0
  await(function()
    if request('GET','/threads/'..cut).thread.interrupted==json.null and not on(cut)then return true end
    if uv.hrtime()>=again and screen():find('e Resume',1,true)then again=uv.hrtime()+1e9;write('e')end
  end,'resuming from Fleet continues the turn')
  local log=json.encode(request('GET','/threads/'..cut..'/events/log'))
  assert(log:find('"resumed":true',1,true),log)
  esc();detach()
  stopped=true
end,debug.traceback)
if probe then probe:close()end
if child then child:close()end
if layout then layout:close()end
if fleet then fleet:close()end
if admin then admin:close()end
if daemon and not daemon.done then
  assert(uv.kill(daemon.pid,ok and 'sigterm'or 'sigkill'));local exit=daemon:wait()
  if ok then assert(exit.code==0,'clean daemon shutdown')end
end
uv.run('nowait');assert(ok,why);assert(stopped)
print('native cTUI Fleet: actual launch, agent views, emoji composer, controls/workers, foreign Stop, modal isolation and same-runtime rejoin pass')
return 0
