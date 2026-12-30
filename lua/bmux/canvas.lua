-- Terminal-cell presentation of the same validated tree used by Studio.
local Snapshot=require 'bmux.snapshot'
local Tree=require 'bmux.tree'
local terminal=require 'terminal'
local Copy=require 'bmux.copymode'
local M={};local Class=Tree.class{divider=1}
local palette={'000000','cd0000','00cd00','cdcd00','0000ee','cd00cd','00cdcd','e5e5e5',
  '7f7f7f','ff0000','00ff00','ffff00','5c5cff','ff00ff','00ffff','ffffff'}
local cube={0,95,135,175,215,255}
local attrs={}
for n=0,63 do attrs[n]={bold=n&1~=0,dim=n&2~=0,underline=n&4~=0,reverse=n&8~=0,italic=n&16~=0,strike=n&32~=0}end
local function color(value)
  if value==0 then return nil end
  if value&terminal.COLOR_RGB~=0 then return string.format('%06x',value&0xffffff) end
  local n=value&255
  if n<16 then return palette[n+1]end
  if n>=232 then local v=8+(n-232)*10;return string.format('%02x%02x%02x',v,v,v)end
  n=n-16;return string.format('%02x%02x%02x',cube[n//36+1],cube[n//6%6+1],cube[n%6+1])
end
-- left: columns kept free on the left for the workspace sidebar (BMUX-43)
function M.layout(snapshot,w,h,left)
  left=math.max(0,math.min(left or 0,w-1))
  local scene={width=w,height=h,leaves={},nodes={},narrow=false,left=left}
  local pw=w-left
  if not snapshot then return scene end
  for _,workspace in ipairs(snapshot.workspaces)do
    if workspace.id==snapshot.selected_workspace_id then
      scene.workspace=workspace
      for _,s in ipairs(workspace.surfaces)do if s.id==workspace.selected_surface_id then scene.surface=s end end
    end
  end
  if not scene.surface then return scene end
  scene.root,scene.selected,scene.nodes=Snapshot.project(snapshot.host_id,scene.surface,Class,function(v)return v end)
  if scene.root.zoomed then
    scene.root.zoomed.position={x=left,y=1};scene.root.zoomed.size={x=pw,y=math.max(0,h-3)};scene.root.zoomed:update_layout()
  end
  scene.root.position={x=left,y=1};scene.root.size={x=pw,y=math.max(0,h-3)};scene.root:update_layout()
  local leaves=scene.root:get_leaves()
  for _,leaf in ipairs(leaves)do if leaf.size.x<20 or leaf.size.y<4 then scene.narrow=true end end
  scene.focused=scene.nodes[scene.surface.focused_pane_id]
  if scene.narrow then
    leaves={scene.focused}
    -- Narrow presentation never mutates canonical node geometry/navigation.
  end
  for _,leaf in ipairs(leaves)do
    local x,y,c,r=leaf.position.x,leaf.position.y,leaf.size.x,leaf.size.y
    if scene.narrow then x,y,c,r=left,1,pw,math.max(0,h-3)end
    scene.leaves[#scene.leaves+1]={node=leaf,view=leaf.active_view,x=x,y=y,w=c,h=r}
  end
  return scene
end
local function label(tc,x,y,text,width,fg,bg,attr)
  if width<=0 then return end
  tc.puts(x,y,sys.cell_take(text,width),fg,bg,attrs[attr or 0])
end
local web_style={bar={'93ddfa'},edit={'ffd43b'},text={'e1e1e6'},control={'74c0fc'},selected={'ffffff','2a3b4c'},
  match={'ffd43b','202028'},log={'c8c8d0'},note={'6b6b72'},error={'ff8787'},hint={'6b6b72'}}
local function cell(tc,x,y,c,width,cursor,reverse,mark,selected)
  local style=c.style;local attr=0
  if style.attrs&terminal.BOLD~=0 then attr=attr|1 end
  if style.attrs&terminal.FAINT~=0 then attr=attr|2 end
  if style.attrs&terminal.UNDERLINE_MASK~=0 then attr=attr|4 end
  if style.attrs&terminal.ITALIC~=0 then attr=attr|16 end
  if style.attrs&terminal.STRIKE~=0 then attr=attr|32 end
  if (style.attrs&terminal.INVERSE~=0)~=reverse then attr=attr|8 end
  if cursor then attr=attr~8 end
  if mark then attr=(attr~8)|4 end -- a find match (BMUX-27): reversed and underlined
  if selected then attr=attr~8 end -- a copy-mode selection (BMUX-323)
  if c.width==2 and width<2 then tc.set(x,y,32,color(style.fg),color(style.bg),attrs[attr]);return end
  if style.attrs&terminal.INVISIBLE~=0 then
    for i=0,c.width-1 do tc.set(x+i,y,32,color(style.fg),color(style.bg),attrs[attr])end
  else tc.cluster(x,y,c.text~='' and c.text or ' ',c.width,color(style.fg),color(style.bg),attrs[attr])end
end
function M.draw(tc,scene,remotes,state)
  if state.overlay then state.overlay:draw(tc,scene.width,scene.height);tc.flush();return end
  tc.clear()
  local w,h=scene.width,scene.height
  if w<1 or h<1 then tc.flush();return end
  local title=' Bmux | '..(scene.workspace and scene.workspace.title..' / '..scene.surface.title or 'No workspace')
  title=title..' | '..state.status..(scene.narrow and ' | focused pane' or '')
  -- horizontal workspace tabs (BMUX-43, Ctrl-B B) take the title row: the
  -- tabs already name the workspace, and the status stays after them
  if state.tabs then title=state.tabs..' | '..state.status end
  label(tc,0,0,title,w,'93ddfa',nil,1)
  -- the workspace sidebar (BMUX-43): bmux.workspaceview's lines, a rule after
  local side=state.sidebar
  if side and scene.left and scene.left>1 then
    local sw=scene.left-1
    for i=1,math.max(0,h-3)do
      local l=side.lines[i]
      if l then
        local fg=l.kind=='title'and(l.selected and '93ddfa'or 'e1e1e6')or l.kind=='git'and '7fb77e'or l.kind=='ports'and 'ffd43b'or l.kind=='note'and 'ff8787'or '6b6b72'
        label(tc,0,i,l.text,sw,fg,l.selected and '202028'or nil,l.kind=='title'and l.selected and 1 or 0)
      end
      tc.puts(sw,i,'│','3a3a44',nil,attrs[0])
    end
  end
  for _,p in ipairs(scene.leaves)do
    if p.w>0 and p.h>0 then
      local v=p.view;local remote=v and remotes[v.id];local focused=p.node.remote_id==scene.surface.focused_pane_id
      local detached=v and state.detached and state.detached[v.id]
      local worker,owner
      if v and v.kind=='agent'and not remote and state.worker then worker,owner=state.worker(v.agent_id)end
      local web=v and v.kind=='browser'and state.browser and state.browser(v)
      local status=web and web:status()or detached and 'detached' or remote and remote:status()or worker and 'worker | '..worker.state
        or v and v.kind=='agent' and 'agent adapter unavailable' or 'empty'
      label(tc,p.x,p.y,(focused and '> 'or '  ')..(v and (v.title or v.terminal_id or v.session or tostring(v.agent_id))or 'New terminal: Ctrl-B t')
        ..' ['..status..'] '..#p.node.views..' tabs',p.w,focused and '7fb77e'or '6b6b72',nil,1)
      local snapshot=remote and remote.snapshot
      if web then
        -- the pane (bmux.browserpane) decides every line; this only colours them
        for i,line in ipairs(web:lines(p.w,p.h-1))do
          local style=web_style[line.kind]
          label(tc,p.x,p.y+i,line.text,p.w,style[1],style[2])
        end
      elseif snapshot then
        local offset=state.scroll[v.id]or 0;local history=snapshot.scrollback.rows;local count=#history
        local found=state.find and state.find.view==v.id and state.find.match
        local copy=state.copy and state.copy.view==v.id and state.copy.state
        offset=math.min(offset,count)
        for y=1,math.min(p.h-1,snapshot.rows)do
          local index=count+y-offset
          local row=index<=count and history[index]or snapshot.screen[index-count]
          if row then for x=1,math.min(p.w,snapshot.cols)do
            local c=row.cells[x]
            if c and c.width>0 then
              local cursor=focused and offset==0 and snapshot.state.row==y and snapshot.state.col>=x
                and snapshot.state.col<x+c.width and snapshot.state.modes&4~=0
              local mark=found and found.line==index and x>=found.first and x<=found.last
                or copy and copy.line==index and copy.col==x
              local selected=copy and Copy.selected(copy,index,x)
              cell(tc,p.x+x-1,p.y+y,c,p.w-x+1,cursor and not copy,snapshot.state.modes&512~=0,mark,selected)
            end
          end end
        end
      elseif p.h>1 and worker then
        -- A team pane (BMUX-57): a worker has no terminal of its own, so the
        -- pane shows what the roster knows about it, read-only.
        local lines={{(worker.attention and '! 'or '')..worker.name..' | '..worker.state,'e1e1e6'},
          {worker.activity~=''and worker.activity or 'idle','93ddfa'},
          {'model '..(worker.model or '?')..(owner and ' | worker of '..owner or ''),'6b6b72'}}
        if worker.request then lines[#lines+1]={'Asks: '..(worker.request.summary or worker.request.name or 'approval'),'ffd43b'}end
        if worker.error then lines[#lines+1]={worker.error,'ff8787'}end
        -- the end of its transcript (BMUX-57), newest last, above the hint
        local tail=worker.tail or {}
        local room=math.max(0,p.h-1-#lines-1)
        for i=math.max(1,#tail-room+1),#tail do lines[#lines+1]={tail[i],'c8c8d0'}end
        lines[#lines+1]={'Read-only. Ctrl-B f: Enter shows the parent, x cancels the worker','6b6b72'}
        for i,line in ipairs(lines)do if i<p.h then label(tc,p.x,p.y+i,line[1],p.w,line[2])end end
      elseif p.h>1 and detached then label(tc,p.x,p.y+1,'Detached: the terminal keeps running. Ctrl-B D reattaches',p.w,'6b6b72')
      elseif p.h>1 then label(tc,p.x,p.y+1,remote and 'Attaching...'or v and 'Observation unavailable' or 'Ctrl-B t creates a server terminal',p.w,'6b6b72')end
    end
  end
  if h>1 then label(tc,0,h-2,state.message or '',w,'ffa94d')end
  if h>2 and state.copy then
    local c=state.copy.state
    label(tc,0,h-1,'Copy: '..(c.anchor and (c.mode=='line' and 'lines' or 'characters')..' selected' or 'move')
      ..'  hjkl/arrows move  v/V select  y or Enter yank  Escape done',w,'ffd43b')
  elseif h>2 and state.find then
    local f=state.find
    label(tc,0,h-1,f.editing and ('Find: '..f.text..'_  (Enter search, Escape cancel)')
      or f.asking and ('Find: '..f.text..'  (searching the server history...)')
      or f.remote and ('Find: '..f.text..'  line '..f.remote.line..'/'..f.remote.total..' (before the attached tail): '..f.remote.text..(f.remote.note and '  ('..f.remote.note..')' or ''))
      or ('Find: '..f.text..(f.match and '' or f.lost and '  (the match left the history)' or '  (not found)')..'  n older  N newer  / edit  Escape done'),w,'ffd43b')
  elseif h>2 then label(tc,0,h-1,state.prefix and 'Ctrl-B: : palette  T threads  f Fleet  a agent  e sessions  t terminal  % / " split  n/p pane  c control  ! takeover  z zoom  q detach  ? help'
    or 'Ctrl-B commands | T threads | f Fleet | a agent | e sessions | c control | t terminal | ? help | q detach',w,'6b6b72')end
  if state.help then
    local lines={'Bmux commands (Ctrl-B first)',
      'T Threads: sidebar, turn, diff, approve, commit/push/pull request',
      'f Fleet: focus/prompt/interrupt/approval/Stop/diff/commit/push, t open team   a new server agent',
      'K Tracker: projects, tickets, a ticket with its criteria (read-only)',
      'G Goals: workers, input needed (a), back to review evidence (b); selection shared with Studio and /goal nav',
      'R Runs: code-mode programs on this server, live and finished: caller, budget, output, x cancels',
      'Y Trace: recorded tool calls as a tree (Y in Threads, inbox, Fleet, Runs: the selected row\'s calls)',
      'L Saved tools: private and shared, revisions and their diff, P asks to publish (answered in the inbox)',
      'e Sessions: status, export/import checkpoint files, inspect saved sessions',
      'U browser pane: o address, b/f/r back forward reload, Tab/Enter controls, / find, d devtools',
      't new terminal   % split right   " split down   x close tab reference',
      'n/p next/previous pane   h/j/k/l directional focus   [/] previous/next tab',
      'z zoom   = balance   w/s next workspace/surface   W/S create workspace/surface',
      'b workspace sidebar: each workspace\'s branch, dirty files, ahead/behind, path, listening ports; click selects',
      'c take control   ! explicit takeover   v read-only   r refresh/reconnect',
      'u retry uncertain terminal command   PageUp/PageDown local history',
      '/ find in the pane\'s history (older than the tail: on the server): Enter, n older, N newer, / edit, Escape',
      '{/} previous/next shell prompt (OSC 133 marks; older than the tail: on the server)',
      'C clear the pane\'s scrollback (needs control)',
      'y copy mode: hjkl move, v/V select, y yank (clipboard + bmux buffer)   P paste the yank',
      ', rename tab   . rename surface   $ rename workspace   & remove surface',
      'o/O swap with next/previous pane   < > - + move the divider   X kill the terminal or browser',
      'D detach this pane only (others keep streaming); D again reattaches',
      ': command palette: every action by name   keys.json in BOGGART_HOME/bmux rebinds keys',
      'q detach (server terminals keep running)   Ctrl-B Ctrl-B sends Ctrl-B',
      'Mouse click focuses pane; wheel reports to controlled app or scrolls history.',
      'Press Escape or Ctrl-B ? to close help'}
    for i,line in ipairs(lines)do if i<h-2 then
      label(tc,0,i,string.rep(' ',w),w,nil,'202028')
      label(tc,0,i,line,w,'e1e1e6','202028')
    end end
  end
  tc.flush()
end
return M
