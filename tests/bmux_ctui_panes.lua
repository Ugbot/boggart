-- BMUX-323 / BMUX-325: the native cTUI's pane verbs.
--   * unit: copy-mode cursor, character and line selection, yanked text
--   * the real cTUI: Ctrl-B y copy mode yanks to the outer terminal's
--     clipboard (OSC 52) and Ctrl-B P pastes the yank; , . $ rename the tab,
--     surface and workspace; o swaps panes; > and < move the divider; X kills
--     the terminal after a yes; & removes a surface after a yes (the last one
--     is refused by the server); D detaches one pane while the other streams
if package.config:sub(1,1)=='\\'then return 0 end
local Copy=require 'bmux.copymode'
-- ---- unit ----
local function row(text)
  local cells={}
  for ch in text:gmatch(utf8.charpattern)do cells[#cells+1]={text=ch,width=1}end
  return {cells=cells}
end
local snap={scrollback={rows={row('first line  '),row('second row  ')}},screen={row('third       '),row('$           ')},
  state={row=2,col=2}}
local st=Copy.start(snap,0,2)
assert(st.line==4 and st.col==2,'starts on the terminal cursor')
Copy.key(st,snap,{type='key',key='up'});assert(st.line==3)
Copy.key(st,snap,{type='key',key='char',char='g'});assert(st.line==1 and st.col==1,'g goes to the top')
Copy.key(st,snap,{type='key',key='char',char='w'}) -- unknown keys do nothing
assert(Copy.text(st,snap)=='first line','no selection: the cursor line, trailing blanks dropped')
Copy.key(st,snap,{type='key',key='char',char='l'});Copy.key(st,snap,{type='key',key='char',char='l'})
Copy.key(st,snap,{type='key',key='char',char='v'})
Copy.key(st,snap,{type='key',key='down'});Copy.key(st,snap,{type='key',key='char',char='$'})
assert(Copy.text(st,snap)=='rst line\nsecond row','character selection from the anchor to the cursor: '..Copy.text(st,snap))
assert(Copy.selected(st,1,3) and not Copy.selected(st,1,2) and Copy.selected(st,2,1),'selected cells')
Copy.key(st,snap,{type='key',key='char',char='V'})
assert(Copy.text(st,snap)=='first line\nsecond row','V switches to whole lines')
Copy.key(st,snap,{type='key',key='char',char='V'});assert(not st.anchor,'V again clears the selection')
Copy.key(st,snap,{type='key',key='char',char='G'});assert(st.line==4)
assert(Copy.offset(st,snap,2)==0,'the cursor on the screen: live')
st.line=1;assert(Copy.offset(st,snap,0)==2,'the cursor in history scrolls back')
assert(Copy.key(st,snap,{type='key',key='char',char='y'})=='yank' and Copy.key(st,snap,{type='key',key='esc'})=='exit')
-- ---- the real cTUI ----
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-panes-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,layout;local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+10e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local function prefix(key)assert(child:write('\2'..key)==#key+1)end
local function surface()local w=layout:view().workspaces[1];for _,s in ipairs(w.surfaces)do if s.id==w.selected_surface_id then return s,w end end end
local clipboard={}
local function drain()for _,e in ipairs(child:events())do if e.type=='clipboard'then clipboard[#clipboard+1]=e.text end end end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket};good(function(cb)layout:start(cb)end)
  command('workspace_create',{title='Panes'})
  local s,w=surface();local pane=s.tree.id
  local one=request('POST','/terminals',{cmd='/bin/sh',args={'-c',"stty -echo; printf 'ALPHA one\\r\\nBETA two\\r\\n'; while IFS= read -r l; do printf 'GOT:%s\\r\\n' \"$l\"; done"},cols=48,rows=20,history=32})
  command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=pane,view={kind='terminal',terminal_id=one.id,generation=one.generation,title='One'}})
  local two=request('POST','/terminals',{cmd='/bin/sh',args={'-c',"printf 'TWO ready\\r\\n'; while IFS= read -r l; do printf 'TWO:%s\\r\\n' \"$l\"; done"},cols=48,rows=20,history=0})
  command('pane_split',{workspace_id=w.id,surface_id=s.id,pane_id=pane,direction='right',
    view={kind='terminal',terminal_id=two.id,generation=two.generation,title='Two'}})
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=100,rows=24,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  child:clipboard_policy(false,true)
  await(function()return screen():find('BETA two',1,true)and screen():find('TWO ready',1,true)end,'both panes attached')
  -- copy mode on pane One: two whole lines to the clipboard
  prefix('h');await(function()return screen():find('> One',1,true)end,'focus One')
  prefix('y');await(function()return screen():find('Copy: move',1,true)end,'copy mode opens')
  child:write('g');child:write('V');child:write('j')
  await(function()return screen():find('Copy: lines selected',1,true)end,'line selection')
  child:write('y')
  await(function()drain();return clipboard[1]~=nil end,'OSC 52 reaches the outer terminal')
  assert(clipboard[1]=='ALPHA one\nBETA two','yanked text: '..tostring(clipboard[1]))
  await(function()return screen():find('Copied 2 lines',1,true)and not screen():find('Copy:',1,true)end,'yank closes copy mode')
  -- the bmux buffer pastes into the pane (needs control)
  prefix('P');await(function()return screen():find('Paste needs input control',1,true)end,'paste without control is refused')
  prefix('c');await(function()return screen():find('[controlling]',1,true)end)
  prefix('P');child:write('\r');await(function()return screen():find('GOT:ALPHA one',1,true)and screen():find('GOT:BETA two',1,true)end,'Ctrl-B P types the yank')
  -- renames go through the server
  prefix(',');await(function()return screen():find('Rename tab',1,true)and screen():find('> One_',1,true)end,'rename prompt with the old title')
  child:write('\127\127\127Alpha\r')
  await(function()local t=surface().tree;return t.a.views[1].title=='Alpha'end,'tab renamed on the server')
  await(function()return screen():find('> Alpha',1,true)end,'renamed tab shown')
  prefix('.');await(function()return screen():find('Rename surface',1,true)end);child:write('X\r')
  await(function()return surface().title=='MainX'end,'surface renamed')
  prefix('$');await(function()return screen():find('Rename workspace',1,true)end);child:write('\27')
  await(function()return not screen():find('Rename workspace',1,true)end,'Escape cancels a rename')
  assert(layout:view().workspaces[1].title=='Panes')
  prefix('$');await(function()return screen():find('Rename workspace',1,true)end);child:write('Z\r')
  await(function()return layout:view().workspaces[1].title=='PanesZ'end,'workspace renamed')
  -- swap and resize
  prefix('o');await(function()local t=surface().tree;return t.a.views[1].title=='Two' and t.b.views[1].title=='Alpha'end,'o swaps the panes')
  prefix('>');await(function()return math.abs(surface().tree.divider-0.55)<1e-9 end,'> moves the divider right')
  prefix('<');prefix('<');await(function()return math.abs(surface().tree.divider-0.45)<1e-9 end,'< moves it left')
  prefix('-');await(function()return screen():find('No stacked split to resize',1,true)end,'no vertical split to resize')
  -- remove a surface: the server keeps the last one
  prefix('&');await(function()return screen():find('Remove surface',1,true)end);child:write('y')
  await(function()return screen():find('workspace must retain one surface',1,true)end,'the last surface is refused')
  -- a refused command refetches the layout; the next one waits for it
  await(function()return screen():find('MainX | live',1,true)end,'layout live again after the refusal')
  prefix('S');await(function()return #layout:view().workspaces[1].surfaces==2 end,'second surface')
  prefix('&');await(function()return screen():find('Remove surface',1,true)end);child:write('y')
  await(function()return #layout:view().workspaces[1].surfaces==1 and surface().title=='MainX'end,'surface removed')
  -- detach one pane; the other keeps streaming
  prefix('l');await(function()return screen():find('> Alpha',1,true)end,'focus Alpha (now on the right)')
  prefix('D');await(function()return screen():find('Detached: the terminal keeps running',1,true)and screen():find('Alpha [detached]',1,true)end,'pane detached')
  assert(not screen():find('GOT:ALPHA',1,true),'a detached pane paints no terminal rows')
  control.terminals.entries[two.id].term:write('STILL LIVE\r')
  await(function()return screen():find('TWO:STILL LIVE',1,true)end,'the other pane keeps streaming')
  control.terminals.entries[one.id].term:write('WHILE AWAY\r')
  prefix('D');await(function()return screen():find('GOT:WHILE AWAY',1,true)end,'reattach shows what ran while detached')
  -- kill: a no keeps the terminal, a yes ends it and drops the tab
  prefix('h');await(function()return screen():find('> Two',1,true)end)
  prefix('X');await(function()return screen():find('Kill terminal',1,true)end);child:write('n')
  await(function()return not screen():find('Kill terminal',1,true)end)
  assert(not request('GET','/terminals/'..two.id).process_exited,'n keeps the terminal')
  prefix('X');await(function()return screen():find('Kill terminal',1,true)end);child:write('y')
  await(function()local t=surface().tree;return t.type=='leaf' and t.views[1].title=='Alpha'end,'the killed pane leaves the layout')
  await(function()local entry=control.terminals.entries[two.id];return not entry or entry.closed end,'the terminal is gone on the server')
  -- every new verb is in the palette by name
  prefix(':');child:write('copy mode');await(function()return screen():find('[y] Copy mode',1,true)end,'palette lists copy mode')
  child:write('\27')
  prefix('q');await(function()return child:process_state().exited and child:process_state().eof end,'clean detach')
  ended=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
control.stop();uv.run('nowait')
os.execute('rm -rf '..q(dir))
assert(ok,why)
assert(ended)
print('bmux_ctui_panes: copy mode and yank, paste buffer, rename, swap, resize, detach one pane, kill, remove surface pass')
return 0
