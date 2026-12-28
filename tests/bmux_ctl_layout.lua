-- BMUX-37 and the BMUX-38 gate (#1453): a script with no GUI builds a serve's
-- layout with `boggart ctl`, launches an agent into a pane, drives and reads
-- its terminal, waits for its prompt and has a hook in it report a notify,
-- all over the serve's private socket. Then the remaining lifecycle verbs:
-- surfaces, rename, focus, zoom, swap, balance, close and their refusals.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-ctllayout-XXXXXX'));local socket=dir..'/control.sock'
local exe=uv.exepath()
assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/work',448))
-- ctl runs as an outside script would: no pane context, the serve named by env.
local function ctl(args)
  local result=proc.run('env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN -u BOGGART_TERMINAL_ID BOGGART_SERVE_SOCKET='
    ..q(socket)..' '..q(exe)..' ctl '..args..' 2>&1',30)
  return result.code,result.out
end
local function ok(args)local c,out=ctl(args);assert(c==0,'ctl '..args..': '..out);return out end
local function tree()return json.decode(ok('tree --json'))end
local function workspace(snap,id)for _,w in ipairs(snap.workspaces)do if w.id==id then return w end end end
local function surface(w,id)for _,s in ipairs(w.surfaces)do if s.id==id then return s end end end
local function leaves(node,out)
  out=out or {}
  if node.type=='leaf'then out[node.id]=node else leaves(node.a,out);leaves(node.b,out)end
  return out
end
local daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
  ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),60)
local function await(check,label)
  local until_at=uv.hrtime()+20e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(20)until uv.hrtime()>until_at
  error((label or 'ctl layout deadline')..': '..daemon:result().out)
end
local launched={}
local ok_run,failure=xpcall(function()
  await(function()return uv.fs_stat(socket)end,'daemon socket')
  await(function()return ctl('tree')==0 end,'serve answers')

  -- An empty host: pane verbs say what to do instead of guessing.
  local c,out=ctl('new-split right');assert(c==1 and out:find('new-workspace',1,true),out)

  -- #1453 1/6: create a workspace; its id is the only stdout.
  local ws=ok('new-workspace --title gate'):match('^(%S+)\n$');assert(ws,'workspace id')
  local snap=tree();assert(snap.selected_workspace_id==ws)
  local w=workspace(snap,ws);assert(w.title=='gate'and #w.surfaces==1)
  local sf=w.selected_surface_id;local first=surface(w,sf).focused_pane_id

  -- #1453 2/6: split it; the new pane's id is printed.
  local right=tonumber(ok('new-split right'):match('^(%d+)\n$'));assert(right and right~=first,'new pane id')
  snap=tree();local panes=leaves(surface(workspace(snap,ws),sf).tree)
  assert(panes[first]and panes[right],'both panes in the tree')

  -- #1453 3/6: launch an agent into the new pane: a Fleet runtime with a
  -- terminal, shown there as an agent view.
  c,out=ctl('launch -p '..right..' --name gate-agent --cwd '..q(dir..'/work')..' --cols 100 --rows 30 -- /bin/sh')
  assert(c==0,out)
  local receipt=json.decode(out)
  assert(receipt.agent_id and receipt.terminal_id and receipt.pane_id==right and receipt.workspace_id==ws and receipt.surface_id==sf,out)
  launched[#launched+1]=receipt.terminal_id
  local leaf=leaves(surface(workspace(tree(),ws),sf).tree)[right]
  assert(#leaf.views==1 and leaf.views[1].kind=='agent'and leaf.views[1].agent_id==receipt.agent_id,'agent view in the pane')
  assert(ok('tree'):find('agent:'..receipt.agent_id,1,true),'tree text lists the view')
  local T=' -t '..receipt.terminal_id..' '

  -- #1453 4/6 and 5/6: send input, wait for its prompt, read the screen. The
  -- shell marks its prompt with OSC 133;A, as shell integration does.
  ok('send-text'..T..q("PS1=\"$(printf '\\033]133;A\\007')$ \"\n"))
  ok('wait-for'..T..'--timeout 5000 --prompt --since 0')
  ok('send-text'..T..q('echo gate-$((6*7))\n'))
  ok('wait-for'..T..'--timeout 5000 gate-42')
  assert(ok('read-screen'..T):find('\ngate%-42\n'),'read-screen shows the output')

  -- #1453 6/6: a hook inside the agent's pane reports a notify; the Fleet
  -- shows it as attention on that agent.
  local hook=assert(io.open(dir..'/work/hook.json','w'))
  hook:write(json.encode{hook_event_name='Stop',session_id='gate-session'});hook:close()
  ok('send-text'..T..q('export B='..q(exe)..'\n'))
  ok('send-text'..T..q([["$B" ctl run --provider claude --name gate-hook -- sh -c '"$B" ctl notify --provider claude < hook.json; echo NOTIFIED=$?; sleep 4'
]]))
  -- notify exits 0 whatever happens (a hook must never fail its agent), so
  -- the Fleet row below is the proof; on a timeout the screen says why.
  if ctl('wait-for'..T..'--timeout 10000 NOTIFIED=0')~=0 then error('hook did not run: '..select(2,ctl('read-screen'..T)))end
  local fleet
  await(function()
    local r=proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' http://localhost/fleet',8)
    local good,page=pcall(json.decode,r.out);if not good then return false end
    for _,row in ipairs(page.agents or {})do if row.name=='gate-hook'and row.attention==true then fleet=row;return true end end
  end,'notify reached the Fleet')
  assert(fleet.provider=='claude',json.encode(fleet))
  ok('wait-for'..T..'--timeout 10000 --prompt')

  -- Surfaces: create (prints its id, becomes selected), rename, select.
  local sf2=ok('new-surface --title second'):match('^(%S+)\n$');assert(sf2 and sf2~=sf)
  w=workspace(tree(),ws);assert(w.selected_surface_id==sf2 and surface(w,sf2).title=='second')
  ok('rename-surface renamed');assert(surface(workspace(tree(),ws),sf2).title=='renamed')
  ok('select-surface -s '..sf);assert(workspace(tree(),ws).selected_surface_id==sf)

  -- launch --split puts the agent in a new pane beside the scoped one.
  c,out=ctl('launch -s '..sf2..' --split down --name second-agent -- /bin/sh');assert(c==0,out)
  local second=json.decode(out);launched[#launched+1]=second.terminal_id
  assert(second.surface_id==sf2 and second.pane_id,out)
  assert(leaves(surface(workspace(tree(),ws),sf2).tree)[second.pane_id].views[1].agent_id==second.agent_id)

  -- attach shows an existing terminal in a pane; new-split --terminal splits with it.
  ok('attach -s '..sf..' -p '..first..' --terminal '..receipt.terminal_id)
  leaf=leaves(surface(workspace(tree(),ws),sf).tree)[first]
  assert(leaf.views[1].kind=='terminal'and leaf.views[1].terminal_id==receipt.terminal_id,'terminal view attached')
  local view_id=leaf.views[1].id
  ok('rename-view -s '..sf..' -p '..first..' --view '..view_id..' logs')
  assert(leaves(surface(workspace(tree(),ws),sf).tree)[first].views[1].title=='logs')
  local third=tonumber(ok('new-split -s '..sf..' -p '..first..' --terminal '..receipt.terminal_id..' up'):match('^(%d+)\n$'))
  assert(leaves(surface(workspace(tree(),ws),sf).tree)[third].views[1].terminal_id==receipt.terminal_id)

  -- a browser session beside them: named, not started (BMUX-49)
  local web=tonumber(ok('new-split -s '..sf..' -p '..third..' --browser docs --url http://localhost:3000/ right'):match('^(%d+)\n$'))
  leaf=leaves(surface(workspace(tree(),ws),sf).tree)[web]
  assert(leaf.views[1].kind=='browser'and leaf.views[1].session=='docs'and leaf.views[1].url=='http://localhost:3000/')
  assert(ok('tree'):find('browser:docs',1,true)and ok('browser list'):find('"sessions":[]',1,true))
  c,out=ctl('attach --browser docs --url javascript:x');assert(c==1 and out:find('invalid layout view',1,true),out)
  c,out=ctl('attach --url http://localhost/');assert(c==2,out)
  ok('close-view -s '..sf..' -p '..web)

  -- focus, zoom, swap, balance.
  ok('focus-pane -s '..sf..' -p '..first);assert(surface(workspace(tree(),ws),sf).focused_pane_id==first)
  ok('zoom-pane -s '..sf);assert(surface(workspace(tree(),ws),sf).zoomed_pane_id==first)
  ok('zoom-pane -s '..sf);assert(surface(workspace(tree(),ws),sf).zoomed_pane_id==json.null)
  ok('swap-pane -s '..sf..' -p '..first..' '..right)
  assert(leaves(surface(workspace(tree(),ws),sf).tree)[first].views[1].agent_id==receipt.agent_id,'swap exchanged contents')
  ok('balance -s '..sf)

  -- move-view takes the tab on show, or a named one, to another pane; the
  -- pane it empties collapses. resize-split takes the split id `tree` prints.
  local spare=tonumber(ok('new-split -s '..sf..' -p '..right..' --browser mover down'):match('^(%d+)\n$'))
  ok('move-view -s '..sf..' -p '..spare..' --index 1 '..third)
  local after=leaves(surface(workspace(tree(),ws),sf).tree)
  assert(not after[spare]and #after[third].views==2 and after[third].views[1].session=='mover','the tab moved to the front')
  ok('close-view -s '..sf..' -p '..third..' --view '..after[third].views[1].id)
  local split=surface(workspace(tree(),ws),sf).tree
  ok('resize-split -s '..sf..' '..split.id..' 0.65')
  assert(surface(workspace(tree(),ws),sf).tree.divider==.65,'the split has the new ratio')
  c,out=ctl('resize-split -s '..sf..' '..split.id..' 1.5');assert(c==2,out)
  c,out=ctl('resize-split -s '..sf..' '..split.id);assert(c==2,out)
  c,out=ctl('move-view -s '..sf..' -p '..third..' 9999');assert(c==1 and out:find('unknown destination pane',1,true),out)

  -- close-view drops a reference, never the process it shows.
  ok('close-view -s '..sf..' -p '..third)
  assert(not leaves(surface(workspace(tree(),ws),sf).tree)[third],'the emptied pane collapsed')
  ok('read-screen'..T)

  -- Inside a server pane the scope left out is the caller's own pane, not
  -- what is selected. The gate agent's shell is shown in `first` as an agent
  -- view and nowhere else; the selection is moved to sf2.
  ok('close-view -s '..sf..' -p '..right);ok('select-surface -s '..sf2)
  ok('send-text'..T..q('"$B" ctl rename-surface mine; "$B" ctl new-split --browser beside right; echo SCOPE=$?\n'))
  ok('wait-for'..T..'--timeout 30000 SCOPE=0')
  w=workspace(tree(),ws)
  assert(w.selected_surface_id==sf2 and surface(w,sf2).title=='renamed'and surface(w,sf).title=='mine','the surface it runs in, not the selected one')
  local pair=surface(w,sf).tree
  assert(pair.a.id==first and pair.b.views[1].session=='beside','a split beside its own pane')

  -- Workspaces: rename, a second one, select, close.
  ok('rename-workspace -w '..ws..' renamed-gate');assert(workspace(tree(),ws).title=='renamed-gate')
  local ws2=ok('new-workspace'):match('^(%S+)\n$');assert(tree().selected_workspace_id==ws2)
  -- A surface named alone is found in whichever workspace holds it: from a
  -- pane of another workspace, and from outside with another selected.
  local far=workspace(tree(),ws2).selected_surface_id
  ok('send-text'..T..q('"$B" ctl rename-surface -s '..far..' far; echo FAR=$?\n'))
  ok('wait-for'..T..'--timeout 30000 FAR=0')
  assert(surface(workspace(tree(),ws2),far).title=='far','-s alone names a surface of another workspace')
  ok('rename-surface -s '..sf..' near');assert(surface(workspace(tree(),ws),sf).title=='near')
  c,out=ctl('rename-surface -w '..ws2..' -s '..sf..' x');assert(c==1 and out:find('no surface '..sf,1,true),out)
  ok('select-workspace -w '..ws);assert(tree().selected_workspace_id==ws)
  ok('close-surface -w '..ws..' -s '..sf2);assert(not surface(workspace(tree(),ws),sf2))
  ok('close-workspace -w '..ws2);assert(not workspace(tree(),ws2))

  -- Refusals: unknown ids, bad directions, a missing pane before a launch
  -- starts anything, and usage errors exit 2.
  c,out=ctl('select-workspace -w nope');assert(c==1 and out:find('no workspace nope',1,true),out)
  c,out=ctl('focus-pane -p 9999');assert(c==1 and out:find('no pane 9999',1,true),out)
  c,out=ctl('launch -p 9999 -- /bin/sh');assert(c==1 and out:find('no pane 9999',1,true),out)
  c,out=ctl('new-split sideways');assert(c==2,out)
  c,out=ctl('select-workspace');assert(c==2,out)
  c,out=ctl('attach --terminal bad/id');assert(c==1 and out:find('invalid terminal',1,true),out)
  c,out=ctl('completion bash');assert(c==0 and out:find('new-workspace',1,true)and out:find('launch)',1,true),'completion knows the verbs')
end,debug.traceback)
for _,id in ipairs(launched)do
  proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' -X POST --data '..q('{"generation":1}')..' '..q('http://localhost/terminals/'..id..'/close'),8)
end
if not ok_run then daemon:kill('sigkill');daemon:wait();error(failure)end
assert(uv.kill(daemon.pid,'sigterm'));local result=daemon:wait();assert(result.code==0,result.out)
os.remove(dir..'/work/hook.json')
print('bmux_ctl_layout: layout verbs, launch into a pane and the no-GUI gate pass')
return 0
