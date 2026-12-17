-- BMUX-53: the bmux command palette, editable keybindings and live reload.
--   * unit: the action list, subsequence filtering, keys.json validation
--     (unknown action, reserved key, not one character, "none" unbinds, a
--     moved action leaves its old key), a file that does not parse keeps the
--     previous bindings
--   * the real cTUI: Ctrl-B : lists actions, typing filters, Enter runs the
--     action as its key would (help), Escape runs nothing; a keys.json binding
--     (g -> help) works and the default key for a moved action does not; an
--     edited keys file is picked up by Reload config without a restart; a bad
--     entry is named in the message; : inside Threads lists Threads actions
if package.config:sub(1,1)=='\\'then return 0 end
local P=require 'bmux.palette';local json=require 'json'
-- ---- unit ----
local ids={};for _,a in ipairs(P.ACTIONS)do assert(not ids[a.id],'unique ids');ids[a.id]=true end
for _,id in ipairs{'threads','fleet','find','clear_history','zoom','help','detach','reload_config'}do assert(ids[id],'action '..id)end
local d=P.defaults();assert(d.T=='threads' and d['?']=='help' and d[':']==nil,'defaults')
assert(P.match('Zoom the focused pane','zfp') and not P.match('Zoom','qq'),'subsequence match')
local items={{label='Zoom the focused pane'},{label='Balance the panes'},{label='Next pane'}}
local f=P.filter(items,'pane');assert(#f==3,'all mention pane')
f=P.filter(items,'bal');assert(#f==1 and f[1].label=='Balance the panes','filter narrows')
assert(#P.filter(items,'')==3,'empty query keeps all')
local m,problems=P.apply(d,{g='help',x='none'})
assert(m.g=='help' and m['?']==nil and m.x==nil and #problems==0,'rebind (the action moves to g), unbind with none')
m,problems=P.apply(d,{g='threads'})
assert(m.g=='threads' and m.T==nil,'a moved action leaves its old key')
m,problems=P.apply(d,{[':']='help',gg='help',k='launch_missiles',['\1']='help'})
assert(#problems==4,'four refusals: '..json.encode(problems))
local all=table.concat(problems,'\n')
assert(all:find('reserved',1,true)and all:find('launch_missiles',1,true)and all:find('one printable character',1,true),all)
assert(not all:find('\1',1,true),'a control byte in a key is not echoed')
assert(m.k=='focus_up' and m[':']==nil,'refused entries keep the defaults')
local dir=assert(require('uv').fs_mkdtemp('/tmp/t15-pal-XXXXXX'))
local function write(path,text)local h=assert(io.open(path,'w'));h:write(text);h:close()end
local kp=dir..'/keys.json'
m,problems=P.load(kp);assert(m.T=='threads' and #problems==0,'no file: defaults')
write(kp,'{"g":"help"}');m,problems=P.load(kp);assert(m.g=='help','loaded')
write(kp,'{"g": nope');local m2,p2=P.load(kp,m);assert(m2==m and p2[1]:find('does not parse',1,true),'a broken file keeps the previous bindings')
-- ---- the real cTUI ----
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local socket=dir..'/sock';local home=dir..'/home'
assert(uv.fs_mkdir(home,448));assert(uv.fs_mkdir(home..'/.boggart',448));assert(uv.fs_mkdir(home..'/.boggart/bmux',448))
local keys=home..'/.boggart/bmux/keys.json'
write(keys,json.encode({g='help',['?']='none',z='no_such_action'}))
local child,admin,layout;local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function prefix(key)assert(child:write('\2'..key)==#key+1)end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket};good(function(cb)layout:start(cb)end)
  good(function(cb)layout:command('workspace_create',{title='Pal'},cb)end)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=100,rows=24,history=0,
    env={'HOME='..home,'BOGGART_HOME='..home..'/.boggart'}})
  await(function()return screen():find('Bmux | Pal',1,true)end,'bmux attached')
  await(function()return screen():find('unknown action "no_such_action"',1,true)end,'a bad entry is named at start')
  -- the binding from keys.json
  prefix('g');await(function()return screen():find('Bmux commands (Ctrl-B first)',1,true)end,'g opens help (rebound)')
  child:write('\27');await(function()return not screen():find('Bmux commands (Ctrl-B first)',1,true)end,'help closed')
  prefix('?');uv.sleep(150);uv.run('nowait')
  assert(not screen():find('Bmux commands (Ctrl-B first)',1,true),'? was unbound by "none"')
  -- the palette: filter, Escape runs nothing
  prefix(':');await(function()return screen():find('Command palette',1,true)and screen():find('Zoom the focused pane',1,true)end,'palette lists actions')
  child:write('balan')
  await(function()return screen():find(': balan_',1,true)and screen():find('Balance the panes',1,true)and not screen():find('Zoom the focused pane',1,true)end,'typing filters')
  child:write('\27');await(function()return not screen():find('Command palette',1,true)end,'Escape closes')
  -- Enter runs the action as its key would
  prefix(':');await(function()return screen():find('Command palette',1,true)end)
  child:write('help');await(function()return screen():find('[g] Help',1,true)end,'the palette shows the bound key')
  child:write('\r');await(function()return screen():find('Bmux commands (Ctrl-B first)',1,true)end,'Enter ran help')
  child:write('\27');await(function()return not screen():find('Bmux commands (Ctrl-B first)',1,true)end)
  -- live reload: bind G to threads, reload from the palette
  write(keys,json.encode({G='threads'}))
  prefix(':');await(function()return screen():find('Command palette',1,true)end)
  child:write('reload');await(function()return screen():find('Reload config',1,true)end)
  child:write('\r');await(function()return screen():find('Config reloaded',1,true)end,'reloaded without a restart')
  prefix('G');await(function()return screen():find('Bmux | Threads',1,true)end,'G opens Threads after the reload')
  -- : inside Threads: the Threads actions
  child:write(':');await(function()return screen():find('Threads actions',1,true)and screen():find('New thread',1,true)end,': in Threads lists its actions')
  child:write('\27');await(function()return not screen():find('Threads actions',1,true)and screen():find('Bmux | Threads',1,true)end,'back to Threads')
  child:write('q');await(function()return not screen():find('Bmux | Threads',1,true)end)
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
print('bmux_palette: actions, filter, keys.json validation and rebinding, live reload, Threads palette pass')
return 0
