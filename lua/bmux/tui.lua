-- Native terminal front end. The server alone owns layouts and PTYs.
local uv=require 'uv'
local Layout=require 'bmux.client'
local Remote=require 'terminal.remote'
local Canvas=require 'bmux.canvas'
local Pacer=require 'terminal.pacer'
local terminal=require 'terminal'
local M={};local App={};App.__index=App
-- A refused connect names its status and the server's reason: a bare "control
-- request refused" left a 403 from serve indistinguishable from a dead socket.
local function describe(why)
  local reason=type(why.response)=='table'and type(why.response.error)=='string'and why.response.error:sub(1,160)
  if not why.status then return why.message end
  return why.message..' ('..why.status..(reason and ': '..reason or '')..')'
end
function M.new(opts)
  local self=setmetatable({opts=opts,remotes={},scroll={},detached={},inputs={},input_bytes=0,dirty=true,status='connecting'},App)
  self.client=Layout.new{socket=opts.socket,token=opts.token,on_change=function(c)
    self.status=c.status;self.dirty=true
    if c.status=='disconnected' or c.uncertain then self.inputs={};self.input_bytes=0;self.prefix=false end
    if c.error then self.message=describe(c.error)end
    if self.host and c.host_id~=self.host then self:_rejoined()end;self.host=c.host_id
    if c.status=='live'and self.fleet then self.fleet:start(c.host_id)end
  end}
  self.fleet=require('bmux.tuifleet').new(self)
  self.sessions=require('bmux.tuisessions').new(self)
  self.threads=require('bmux.tuithreads').new(self)
  self.tracker=require('bmux.tuitracker').new(self)
  self.goals=require('bmux.tuigoals').new(self)
  self.follow=require('bmux.tuifollow').new(self)
  self.runs=require('bmux.tuiruns').new(self)
  self.trace=require('bmux.tuitrace').new(self)
  self.saved=require('bmux.tuisaved').new(self)
  self.workspaces=require('bmux.tuiworkspaces').new(self)
  self.browsers=require('bmux.tuibrowser').new(self)
  self.sidebar=opts.sidebar==true
  self.tabs=opts.tabs==true
  -- editable keybindings (BMUX-53): BOGGART_HOME/bmux/keys.json
  self:reload_keys(false)
  return self
end
local Palette=require 'bmux.palette'
-- Re-read the keys file and the keybindings overlay (docs/keybindings.md)
-- when either changed (or always, `force`). A file that
-- does not parse keeps the bindings in use; problems are shown, not fatal.
function App:reload_keys(force)
  local map,problems,stamp=Palette.load_all(self.opts.keys_path,self.keymap,self.opts.keyfile_path)
  if not force and self.keymap and stamp==self.key_stamp then return end
  self.keymap,self.key_stamp=map,stamp
  if #problems>0 then self.message='Keybindings: '..table.concat(problems,'; ')
  elseif force then self.message='Config reloaded' end
  self.dirty=true
end
-- Ctrl-B A: straight to the next agent that needs you (BMUX-42). Fleet opens
-- on it; its pane comes forward when it has one.
function App:act_attention_next()
  self.fleet:open('fleet');self.fleet:jump_attention(true)
end
function App:run_action(id)
  if id=='reload_config' then self:reload_keys(true);return end
  if self['act_'..id]then self.message=nil;self['act_'..id](self);return end
  local a=Palette.BY_ID[id]
  if a and a.key then self:_default_action(a.key)end
end
-- Ctrl-B : (or : in Threads): every action by name, filtered as typed
function App:open_palette(title,items)
  self.palette=Palette.new(title,items,function()self.palette=nil;self.dirty=true end);self.dirty=true
end
function App:palette_open()
  self:reload_keys(false)
  local message=self.message
  local items={}
  for _,a in ipairs(Palette.ACTIONS)do
    local id=a.id
    items[#items+1]={label=a.text..'  ('..id..')',key=Palette.key_of(self.keymap,id),run=function()self:run_action(id)end}
  end
  self:open_palette('Command palette',items);self.message=message
end
-- A restarted server is a new host: its terminals, agents and sessions share
-- nothing with the old one, so every client pinned to the old host is dropped.
function App:_rejoined()
  for _,remote in pairs(self.remotes)do remote:close()end;self.remotes={};self.scroll={};self.scene=nil
  self.fleet:close();self.fleet=require('bmux.tuifleet').new(self)
  self.sessions:close();self.sessions=require('bmux.tuisessions').new(self)
  local open=self.threads.mode;self.threads:close();self.threads=require('bmux.tuithreads').new(self)
  if open then self.threads:open()end
  self.tracker:close();self.tracker=require('bmux.tuitracker').new(self)
  self.goals:close();self.goals=require('bmux.tuigoals').new(self)
  self.runs:close();self.runs=require('bmux.tuiruns').new(self)
  self.trace:close();self.trace=require('bmux.tuitrace').new(self)
  self.saved:close();self.saved=require('bmux.tuisaved').new(self)
  self.browsers:close();self.browsers=require('bmux.tuibrowser').new(self)
end
function App:start()self.client:start(function(why)
  if why then self.message=describe(why)else
    self.fleet:start(self.client.host_id)
    -- `boggart bmux bmux://inbox/<id>`: the item, once there is a server to ask
    local link=self.opts.link;self.opts.link=nil
    if link then self.threads:open_ask(link.id)end
  end;self.dirty=true
end)end
-- Columns the workspace sidebar takes, its rule included (BMUX-43): a third
-- of the screen up to 32, none when closed or too narrow to leave panes room.
function App:sidebar_width(w)
  if not self.sidebar or w<40 then return 0 end
  return math.min(32,w//3)
end
function App:act_sidebar()
  self.sidebar=not self.sidebar;self.scene=nil
  if not self.sidebar and not self.tabs then self.workspaces:suspend()end
  if self.width then self:arrange(self.width,self.height)end
end
-- The horizontal variant (BMUX-43): the same view model as one line of tabs
-- in the title row, so the panes keep every column.
function App:act_tabs()
  self.tabs=not self.tabs
  if not self.sidebar and not self.tabs then self.workspaces:suspend()end
end
function App:arrange(w,h)
  local left=self:sidebar_width(w)
  if not self.scene or self.layout_revision~=self.client.revision or w~=self.width or h~=self.height or left~=self.scene.left then
    self.scene=Canvas.layout(self.client:view(),w,h,left)
    self.layout_revision,self.width,self.height=self.client.revision,w,h
  end
  self.browsers:sync(self.scene.leaves,self.client.refs or {})
  local wanted={};local count=0
  -- Focus gets the first attachment slot when observing a very large surface.
  local panes={};for _,p in ipairs(self.scene.leaves)do
    if p.node.remote_id==self.scene.surface.focused_pane_id then table.insert(panes,1,p)else panes[#panes+1]=p end
  end
  for _,p in ipairs(panes)do
    local v=p.view
    local id,generation,runtime
    if v and v.kind=='terminal'then id,generation=v.terminal_id,v.generation
    elseif v and v.kind=='agent'then id,generation,runtime=self.fleet:resolve(v.agent_id)end
    -- a pane detached on its own (BMUX-325) keeps its layout slot, not its stream
    if v and self.detached[v.id]then id=nil end
    if id and p.w>0 and p.h>1 and count<32 then
      count=count+1;wanted[v.id]=true
      local binding=id..':'..generation..':'..(runtime or 0)
      if self.remotes[v.id]and self.remotes[v.id].bmux_binding~=binding then
        self.remotes[v.id]:close();self.remotes[v.id]=nil;self.scroll[v.id]=nil
      end
      if not self.remotes[v.id]then
        self.remotes[v.id]=Remote.new({socket=self.opts.socket,token=self.opts.token,id=id,generation=generation,tail=256},function()self.dirty=true end)
        self.remotes[v.id].bmux_binding=binding
      end
      local remote=self.remotes[v.id]
      if remote:can_control()then
        remote:resize(math.max(1,p.w),math.max(1,p.h-1))
        local focused=p.node.remote_id==self.scene.surface.focused_pane_id
        if remote.ctui_focused~=focused then remote.ctui_focused=focused;remote:event('focus',focused)end
      else remote.ctui_focused=nil end
    end
  end
  for id,remote in pairs(self.remotes)do if not wanted[id]then remote:close();self.remotes[id]=nil;self.scroll[id]=nil end end
end
function App:active()
  local s=self.scene;local v=s and s.focused and s.focused.active_view
  return v and self.remotes[v.id],v
end
function App:command(op,args,done)
  if self.closed then return end
  return self.client:command(op,args,function(why,snapshot)
    if why then self.inputs={};self.input_bytes=0;self.prefix=false end
    -- the server's reason, not only "control request refused" (BMUX-323)
    self.message=why and describe(why) or nil;self.dirty=true
    if done then done(why,snapshot)end
  end)
end
function App:where(extra)
  local s=self.scene
  if not s or not s.surface then return end
  local out={workspace_id=s.workspace.id,surface_id=s.surface.id}
  for k,v in pairs(extra or {})do out[k]=v end
  return out
end
function App:focus(pane,view)
  if pane then self:command('pane_focus',self:where{pane_id=pane.remote_id,view_id=view and view.id})end
end
function App:cycle(collection,selected)
  for i,item in ipairs(collection)do if item.id==selected then return collection[i%#collection+1]end end
end
function App:new_terminal(direction)
  if self.creating or self.client.status~='live' or self.client.busy then return end
  if not self.scene.surface then
    self:command('workspace_create',{title='Workspace'},function(why)
      if not why then self:arrange(self.scene.width,self.scene.height);self:new_terminal(direction)end
    end);return
  end
  self.creating=true
  local target=self:where{pane_id=self.scene.focused.remote_id}
  self.client.transport:request('POST','/terminals',{cols=80,rows=24,history=2000},function(why,record)
    self.creating=false;if self.closed then return end
    if why then self.message=why.message;self.dirty=true;return end
    target.view={kind='terminal',terminal_id=record.id,generation=record.generation}
    if direction then target.direction=direction end
    self:command(direction and 'pane_split'or 'view_add',target,function(error)
      if error then self.message='Terminal retained: '..record.id..' (attach explicitly after refresh). '..error.message end
    end)
  end)
end
-- Focus the pane that shows server terminal `record` ({id, generation}), or
-- split the focused pane to show it (BMUX-203: a thread's terminal). The
-- current surface is searched; a terminal shown elsewhere gets a view here.
function App:show_terminal(record,done)
  done=done or function()end
  if self.closed then return end
  if self.client.status~='live' then done({message='server not connected'});return end
  local scene=self.scene
  if scene and scene.root then
    for _,leaf in ipairs(scene.root:get_leaves())do
      for _,item in ipairs(leaf.views or {})do
        if item.kind=='terminal' and item.terminal_id==record.id then self:focus(leaf,item);done();return end
      end
    end
  end
  if not scene or not scene.surface then
    self:command('workspace_create',{title='Workspace'},function(why)
      if why then done(why);return end
      self:arrange(self.width or 80,self.height or 24);self:show_terminal(record,done)
    end);return
  end
  local target=self:where{pane_id=scene.focused.remote_id}
  target.view={kind='terminal',terminal_id=record.id,generation=record.generation}
  -- an empty pane takes the view; otherwise the terminal opens beside the focus
  local empty=#(scene.focused.views or {})==0
  if not empty then target.direction='right'end
  self:command(empty and 'view_add' or 'pane_split',target,function(why)done(why)end)
end
-- a Ctrl-B key: through the keybindings to an action (BMUX-53)
function App:action(key)
  if key==':'then self.message=nil;self:palette_open();return end
  local id=self.keymap and self.keymap[key]
  if id==nil then self.message=nil;return end
  self:run_action(id)
end
function App:_default_action(key)
  self.message=nil
  local scene=self.scene;local pane=scene and scene.focused;local remote,v=self:active()
  if key=='q'then self.done=true;return end
  if key=='?'then self.help=not self.help;return end
  if key=='e'then self.sessions:open();return end
  if key=='T'then self.threads:open();return end
  if key=='K'then self.tracker:open();return end
  if key=='G'then self.goals:open();return end
  if key=='F'then self.follow:open();return end
  if key=='R'then self.runs:open();return end
  if key=='Y'then self.trace:open('every call',{});return end
  if key=='L'then self.saved:open();return end
  if key=='/'then self:find_start();return end
  if key=='{'or key=='}'then self:prompt_jump(key=='{'and -1 or 1);return end
  if key=='f'or key=='a'then self.fleet:open(key=='a'and 'launch'or 'fleet');return end
  if key=='r'then
    if self.client.watch then self.client:refresh()else self.client:rejoin()end
    if self.client.host_id then self.fleet:start(self.client.host_id)end;self.fleet:refresh()
    for _,r in pairs(self.remotes)do r:reconnect()end;return
  end
  if key=='t'or key=='%'or key=='"'then self:new_terminal(key=='%' and 'right'or key=='"' and 'down'or nil);return end
  if key=='W'then self:command('workspace_create',{title='Workspace'});return end
  if not pane then return end
  if key=='c'or key=='!'then if remote then remote:control(key=='!')end
  elseif key=='C'then
    -- clear the pane's scrollback on the server (BMUX-27); needs control
    if remote and remote.clear_history then
      remote:clear_history(function(why)
        self.message=why and why.message or 'Scrollback cleared';self.scroll[v.id]=0;self.dirty=true
      end)
    end
  elseif key=='v'then if remote then remote:view_only()end
  elseif key=='u'then if remote then remote:retry()end
  elseif key=='z'then self:command('pane_zoom',self:where{pane_id=pane.remote_id})
  elseif key=='='then self:command('balance',self:where())
  elseif key=='x'and v and v.kind=='agent'and self.fleet:worker_cancellable(v.agent_id)then
    -- a team pane (BMUX-57) is its worker's only presentation: closing it
    -- cancels the worker, after a confirm, as Fleet x does
    local where=self:where{pane_id=pane.remote_id,view_id=v.id}
    self:confirm('Close team pane and cancel worker '..Palette.clean(v.title or v.agent_id)..'?',function()
      self.fleet:cancel_worker(v.agent_id,function(why)
        if why then self.message='Cancel failed: '..tostring(why.message);self.dirty=true;return end
        self:command('view_close',where)
      end)
    end)
  elseif key=='x'and v then self:command('view_close',self:where{pane_id=pane.remote_id,view_id=v.id})
  elseif key=='n'or key=='p'then
    local leaves=(scene.root.zoomed or scene.root):get_leaves()
    for i,leaf in ipairs(leaves)do if leaf.remote_id==pane.remote_id then self:focus(leaves[(i-1+(key=='n'and 1 or -1))%#leaves+1]);break end end
  elseif key=='['or key==']'then
    for i,item in ipairs(pane.views)do if item==pane.active_view then self:focus(pane,pane.views[(i-1+(key==']'and 1 or -1))%#pane.views+1]);break end end
  elseif ({h='left',j='down',k='up',l='right'})[key]then
    self:focus(pane:get_node_in_direction(scene.root.zoomed or scene.root,({h='left',j='down',k='up',l='right'})[key]))
  elseif key=='w'then
    local next=self:cycle(self.client:view().workspaces,scene.workspace.id)
    if next then self:command('workspace_select',{workspace_id=next.id})end
  elseif key=='s'then
    local next=self:cycle(scene.workspace.surfaces,scene.surface.id)
    if next then self:command('surface_select',{workspace_id=scene.workspace.id,surface_id=next.id})end
  elseif key=='S'then self:command('surface_create',{workspace_id=scene.workspace.id,title='Surface'})
  end
end
local aliases={esc='escape',pageup='page_up',pagedown='page_down'}
function M.key(event)
  local mods=(event.shift and terminal.SHIFT or 0)|(event.alt and terminal.ALT or 0)|(event.ctrl and terminal.CTRL or 0)
  if event.key=='char'or event.key=='ctrl'then
    local ch=event.char;local scalar=utf8.codepoint(ch)
    if event.key=='ctrl'then mods=mods|terminal.CTRL end
    return {key='text',action='press',modifiers=mods,unshifted=scalar,base_layout=scalar,
      text=event.key=='char' and ch or '',option_as_alt='all'}
  end
  return {key=aliases[event.key]or event.key,action='press',modifiers=mods,option_as_alt='all'}
end
-- Find in the focused pane's history (BMUX-27): Ctrl-B / opens a one-line
-- prompt; Enter searches the replicated scrollback and screen (newest first),
-- n steps to older matches, N to newer, / edits, Escape ends. Keys go to the
-- finder, never to the application, until it ends. Pure lookups are in
-- bmux.scrollfind; nothing here asks the server.
local Find=require 'bmux.scrollfind'
function App:find_start()
  local remote,v=self:active()
  if not remote or not remote.snapshot then self.message='Find needs an attached terminal pane';return end
  self.finder={view=v.id,text=self.finder_last or '',editing=true}
end
-- A match older than the attached tail is found on the server (BMUX-27): the
-- client holds only the tail, so it is shown in the find line with its line
-- number instead of scrolled to. n keeps going older on the server; N comes
-- back towards the tail.
function App:find_remote(remote,from,direction,fallback)
  local f=self.finder;local ask={}
  f.asking=ask
  remote:find_history(f.text,from,direction,function(why,result)
    -- a later edit or a closed finder drops this answer
    if self.finder~=f or f.asking~=ask then return end
    f.asking=nil;self.dirty=true
    local hit=not why and type(result)=='table' and type(result.matches)=='table' and result.matches[1]
    local first=remote.snapshot and remote.snapshot.scrollback.first or 1
    if hit and type(hit.line)=='number' and hit.line<first then
      f.match=nil;f.remote={line=hit.line,total=result.total,text=Find.clean(hit.text)}
    else
      if why then self.message='Find past the tail failed: '..tostring(why.message)end
      fallback()
    end
  end)
end
function App:find_step(direction)
  local f=self.finder;local remote=self.remotes[f.view]
  if not remote or not remote.snapshot then self.finder=nil;return end
  if f.asking then return end
  if f.remote then f.remote.note=nil end
  local first=remote.snapshot.scrollback.first or 1
  local function scroll_to(match)
    local rows=1
    for _,p in ipairs(self.scene and self.scene.leaves or {})do if p.view and p.view.id==f.view then rows=math.max(1,p.h-1)end end
    self.scroll[f.view]=Find.offset_for(remote.snapshot,match.line,rows)
  end
  if f.remote then
    -- stepping from a match past the tail
    local at=f.remote.line
    if direction==-1 then
      -- nothing older on the server: wrap to the newest attached match, or
      -- keep this one when there is none
      self:find_remote(remote,at,-1,function()
        local m=Find.search(remote.snapshot,f.text,nil,-1)
        if m then f.remote=nil;f.match=m;scroll_to(m)else f.remote.note='no older match'end
      end)
    else
      self:find_remote(remote,at,1,function()
        f.remote=nil;f.match=Find.search(remote.snapshot,f.text,0,1);if f.match then scroll_to(f.match)end
      end)
    end
    return
  end
  -- step from where the match is NOW (BMUX-289): rows move as output arrives
  local from=f.match and Find.revalidate(remote.snapshot,f.match);f.lost=nil
  local match=Find.search(remote.snapshot,f.text,from and from.line,direction)
  -- going up past the oldest attached row: the server holds older history
  local wrapped=match and from and match.line>=from.line
  if direction==-1 and first>1 and (match==nil or wrapped) and remote.find_history then
    self:find_remote(remote,first,-1,function()f.remote=nil;f.match=match;if match then scroll_to(match)end end)
    return
  end
  f.match=match
  if match then
    local rows=1
    for _,p in ipairs(self.scene and self.scene.leaves or {})do if p.view and p.view.id==f.view then rows=math.max(1,p.h-1)end end
    self.scroll[f.view]=Find.offset_for(remote.snapshot,match.line,rows)
  end
end
-- Jump between shell prompts (BMUX-27): Ctrl-B { to the previous prompt, }
-- to the next, by the OSC 133 marks the server keeps on its grid rows and
-- sends with each replicated row. Steps from the last prompt jumped to while
-- its row is still where it was, else from the top of the pane. Older than
-- the attached tail the server's history is asked, and that prompt is shown
-- with its line number, like find; { and } then keep stepping on the server
-- until } comes back into the tail. Down past the newest prompt goes live.
function App:prompt_jump(direction)
  local remote,v=self:active()
  if not remote or not remote.snapshot then self.message='Prompt jumps need an attached terminal pane';return end
  if self.prompt_ask then return end
  local snap=remote.snapshot;local id=v.id
  self.prompt_at=self.prompt_at or {};self.prompt_remote=self.prompt_remote or {}
  local rows=1
  for _,p in ipairs(self.scene and self.scene.leaves or {})do if p.view and p.view.id==id then rows=math.max(1,p.h-1)end end
  local first=snap.scrollback and snap.scrollback.first or 1
  local function show(m)
    self.prompt_at[id]=m;self.prompt_remote[id]=nil
    self.scroll[id]=Find.offset_for(snap,m.line,rows);self.message='Prompt: '..Find.clean(m.shown)
  end
  local function live()
    self.prompt_at[id]=nil;self.prompt_remote[id]=nil;self.scroll[id]=0;self.message='Back to the live screen'
  end
  -- ask(from, dir, otherwise): a prompt on the server older than the tail
  local function ask(from,dir,otherwise)
    if not remote.find_prompt then otherwise();return end
    local token={};self.prompt_ask=token
    remote:find_prompt(from,dir,function(why,result)
      if self.prompt_ask~=token then return end
      self.prompt_ask=nil;self.dirty=true
      local hit=not why and type(result)=='table' and type(result.matches)=='table' and result.matches[1]
      local now=remote.snapshot and remote.snapshot.scrollback and remote.snapshot.scrollback.first or first
      if hit and type(hit.line)=='number' and hit.line<now then
        self.prompt_at[id]=nil;self.prompt_remote[id]={line=hit.line}
        self.message='Prompt at line '..math.tointeger(hit.line)..'/'..tostring(math.tointeger(result.total) or '?')
          ..' (before the attached tail): '..Find.clean(hit.text)
      elseif why then self.message='Prompt search failed: '..Find.clean(why.message)
      else otherwise()end
    end)
  end
  local rp=self.prompt_remote[id]
  if rp then
    if direction==-1 then ask(rp.line,-1,function()self.message='No older prompt'end)
    else
      ask(rp.line,1,function()
        local m=remote.snapshot and Find.prompt(remote.snapshot,nil,1)
        if m then snap=remote.snapshot;show(m)else live()end
      end)
    end
    return
  end
  local at=self.prompt_at[id]
  if at then at=Find.revalidate(snap,at)end
  -- on the live screen there is nothing newer to scroll to
  if direction==1 and not at and (self.scroll[id]or 0)==0 then live();return end
  local from=at and at.line or Find.top_line(snap,self.scroll[id]or 0)
  local m=Find.prompt(snap,from,direction)
  if m then show(m);return end
  if direction==1 then live();return end
  local quiet=at or (self.scroll[id]or 0)>0
  if first>1 then ask(first,-1,function()self.message='No older prompt'end);return end
  self.message='No older prompt'..(quiet and '' or ' (the shell marks prompts with OSC 133)')
end
function App:find_input(e)
  local f=self.finder
  if e.type~='key'then return end
  if f.editing then
    if e.key=='esc'then self.finder=nil
    elseif e.key=='enter'then
      if f.text==''then self.finder=nil;return end
      f.editing=false;f.match=nil;f.remote=nil;self.finder_last=f.text;self:find_step(-1)
    elseif e.key=='backspace'then f.text=f.text:gsub('[%z\1-\127\194-\244][\128-\191]*$','')
    elseif e.key=='char'and e.char and #f.text+#e.char<=200 and not e.char:find('[%z\1-\31\127]')then f.text=f.text..e.char end
    return
  end
  if e.key=='esc'or e.char=='q'then self.finder=nil
  elseif e.char=='n'then self:find_step(-1)
  elseif e.char=='N'then self:find_step(1)
  elseif e.char=='/'then f.editing=true;f.remote=nil;f.match=nil;f.asking=nil end
end
function App:_input(e)
  self.dirty=true
  if self.palette and self.palette.mode then self.palette:input(e);return end
  if self.copy then self:copy_input(e);return end
  if self.trace.mode then self.trace:input(e);return end
  if self.sessions.mode then self.sessions:input(e);return end
  if self.threads.mode then self.threads:input(e);return end
  if self.tracker.mode then self.tracker:input(e);return end
  if self.goals.mode then self.goals:input(e);return end
  if self.follow.mode then self.follow:input(e);return end
  if self.runs.mode then self.runs:input(e);return end
  if self.saved.mode then self.saved:input(e);return end
  if self.fleet.mode then self.fleet:input(e);return end
  if self.finder then self:find_input(e);return end
  local remote,v=self:active();local web=self.browsers:of(v)
  if self.help and e.type~='key'then return end
  if e.type=='resize'then return end
  if e.type=='key'then
    local prefix=e.key=='ctrl' and e.char=='b'
    if self.prefix then
      self.prefix=false
      if not prefix then self:action(e.char or e.key);return end
    elseif prefix then self.prefix=true;return end
    if self.help then if e.key=='esc'then self.help=false end;return end
    -- a page takes keys at once: there is no lease to hold on a browser
    if web then self.message=nil;web:input(e);return end
    if (e.key=='pageup'or e.key=='pagedown')and remote and remote.snapshot then
      self.scroll[v.id]=math.max(0,math.min(#remote.snapshot.scrollback.rows,(self.scroll[v.id]or 0)+(e.key=='pageup' and 10 or -10)));return
    end
    if remote and remote:can_control()then self.scroll[v.id]=0;remote:event('key',M.key(e))
    else self.message='Read-only. Ctrl-B c takes control; Ctrl-B ! explicitly takes over.'end
  elseif e.type=='paste'and web then web:input(e)
  elseif e.type=='paste'and remote then
    if not remote:event('paste',e.text)then self.message='Paste needs input control: Ctrl-B c' end
  elseif e.type=='mouse'then
    local left=self.scene.left or 0
    if e.my==0 and self.tab_spans then
      local row=e.button&3==0 and e.button&64==0 and require('bmux.workspaceview').tab_at(self.tab_spans,e.mx)
      local ws=row and self.client:view()and self.client:view().workspaces[row]
      if ws then self:command('workspace_select',{workspace_id=ws.id})end
      return
    end
    if left>0 and e.mx<left then
      local row=e.button&3==0 and e.button&64==0 and require('bmux.workspaceview').row_at(self.side_lines or {},e.my)
      local ws=row and self.client:view()and self.client:view().workspaces[row]
      if ws then self:command('workspace_select',{workspace_id=ws.id})end
      return
    end
    for _,p in ipairs(self.scene.leaves)do
      if e.mx>=p.x and e.mx<p.x+p.w and e.my>=p.y and e.my<p.y+p.h then
        if p.node.remote_id~=self.scene.surface.focused_pane_id then self:focus(p.node);return end
        local button=e.button&3;local wheel=e.button&64~=0
        if web then
          if wheel then web:wheel(button==0 and -3 or 3)
          elseif button==0 and e.button&32==0 and e.my>p.y then web:click(e.mx-p.x,e.my-p.y-1)end
          return
        end
        if remote and e.my>p.y and remote:can_control()and remote:input_state().mouse_mode~='none' then
          remote:event('mouse',{action=button==3 and not wheel and 'release'or 'press',button=wheel and (button==0 and 4 or 5)or (button==3 and 1 or button+1),
            x=e.mx-p.x,y=e.my-p.y-1,cell_width=1,cell_height=1,modifiers=0,any_button_pressed=button~=3 and not wheel})
        elseif wheel and remote and remote.snapshot then
          self.scroll[v.id]=math.max(0,math.min(#remote.snapshot.scrollback.rows,(self.scroll[v.id]or 0)+(button==0 and 3 or -3)))
        end
        return
      end
    end
  end
end
function App:input(e)
  if e.type=='resize'then self:arrange(e.w,e.h);self.dirty=true;return end
  -- the outer window's focus, never input for a pane or a full queue (BMUX-42)
  if e.type=='focus'then self.client:set_focused(e.focused);return end
  local bytes=#(e.text or '')+#(e.char or '')+32
  if #self.inputs>=128 or self.input_bytes+bytes>1024*1024 then
    self.message='Pending input queue is full';self.dirty=true;return
  end
  self.inputs[#self.inputs+1]={event=e,bytes=bytes};self.input_bytes=self.input_bytes+bytes
  self:pump_input()
end
function App:pump_input()
  while not self.closed and not self.done and not self.client.busy and not self.creating and #self.inputs>0 do
    if self.width then self:arrange(self.width,self.height)end
    local next=self.inputs[1].event
    if self.prefix and next.type=='key' and ({c=true,['!']=true,v=true,u=true})[next.char]then
      local remote=self:active()
      if remote and (remote.busy or remote:status()=='attaching' or remote:status()=='connecting')then return end
    end
    local item=table.remove(self.inputs,1);self.input_bytes=self.input_bytes-item.bytes
    self:_input(item.event)
  end
end
function App:draw(canvas)
  local w,h=canvas.size();self:arrange(w,h)
  -- the highlight follows its row as output moves it, or goes (BMUX-289)
  local f=self.finder;local fr=f and f.match and self.remotes[f.view]
  if fr and fr.snapshot then f.match=Find.revalidate(fr.snapshot,f.match);f.lost=f.match==nil end
  -- the outcome of the last action wins over a pane's older, sticky error:
  -- every action clears self.message, so the pane error shows again after
  local remote=self:active();local message=remote and remote.error and remote.error.message
  local sidebar,tabs
  local WV=require('bmux.workspaceview')
  if (self.scene.left or 0)>1 or self.tabs then self.workspaces:tick()end
  if (self.scene.left or 0)>1 then
    self.side_lines=WV.lines(self.workspaces:model(),self.scene.left-1)
    sidebar={lines=self.side_lines}
  end
  self.tab_spans=nil
  if self.tabs then
    -- a leading space, as the title has; spans shift by it for the click
    tabs,self.tab_spans=WV.tabs(self.workspaces:model(),math.max(0,w-1))
    for _,sp in ipairs(self.tab_spans)do sp.from,sp.to=sp.from+1,sp.to+1 end
    tabs=' '..tabs
  end
  Canvas.draw(canvas,self.scene,self.remotes,{sidebar=sidebar,tabs=tabs,status=self.status,message=self.message or message,prefix=self.prefix,
    help=self.help,scroll=self.scroll,find=self.finder,copy=self.copy,detached=self.detached,browser=function(v)return self.browsers:of(v)end,worker=function(id)return self.fleet:worker(id)end,overlay=self.palette and self.palette.mode and self.palette or self.trace.mode and self.trace or self.sessions.mode and self.sessions or self.threads.mode and self.threads or self.tracker.mode and self.tracker or self.goals.mode and self.goals or self.follow.mode and self.follow or self.runs.mode and self.runs or self.saved.mode and self.saved or self.fleet.mode and self.fleet or nil})
  self.dirty=false
end
-- ---- pane and session actions by name (BMUX-323, BMUX-325) --------------------
-- Each is an act_<id> for an action id in bmux.palette, reached from its key
-- or the palette. Rename and remove go through the server's layout commands;
-- the server keeps the last surface of a workspace and validates every title.
local Copy=require 'bmux.copymode'
function App:ask(title,initial,submit)
  self.palette=Palette.prompt(title,initial,submit,function()self.palette=nil;self.dirty=true end);self.dirty=true
end
function App:confirm(question,yes)
  self.palette=Palette.confirm(question,yes,function()self.palette=nil;self.dirty=true end);self.dirty=true
end
function App:act_rename_tab()
  local s=self.scene;local pane=s and s.focused;local v=pane and pane.active_view
  if not v then self.message='No tab to rename';return end
  self:ask('Rename tab',v.title or '',function(title)
    self:command('view_rename',self:where{pane_id=pane.remote_id,view_id=v.id,title=title})
  end)
end
function App:act_rename_surface()
  local s=self.scene;if not s or not s.surface then self.message='No surface to rename';return end
  local w,surface=s.workspace.id,s.surface.id
  self:ask('Rename surface',s.surface.title or '',function(title)
    self:command('surface_rename',{workspace_id=w,surface_id=surface,title=title})
  end)
end
function App:act_rename_workspace()
  local s=self.scene;if not s or not s.workspace then self.message='No workspace to rename';return end
  local w=s.workspace.id
  self:ask('Rename workspace',s.workspace.title or '',function(title)
    self:command('workspace_rename',{workspace_id=w,title=title})
  end)
end
function App:act_remove_surface()
  local s=self.scene;if not s or not s.surface then self.message='No surface to remove';return end
  local w,surface=s.workspace.id,s.surface.id
  -- terminals keep running: removing a surface drops layout, not processes
  self:confirm('Remove surface "'..Palette.clean(s.surface.title)..'"? (its terminals keep running)',function()
    self:command('surface_remove',{workspace_id=w,surface_id=surface})
  end)
end
function App:act_remove_workspace()
  local s=self.scene;if not s or not s.workspace then self.message='No workspace to remove';return end
  local w=s.workspace.id
  self:confirm('Remove workspace "'..Palette.clean(s.workspace.title)..'"? (its terminals keep running)',function()
    self:command('workspace_remove',{workspace_id=w})
  end)
end
function App:swap(step)
  local s=self.scene;local pane=s and s.focused;if not pane then return end
  local leaves=(s.root.zoomed or s.root):get_leaves()
  if #leaves<2 then self.message='Swap needs two panes';return end
  for i,leaf in ipairs(leaves)do if leaf.remote_id==pane.remote_id then
    local target=leaves[(i-1+step)%#leaves+1]
    -- the server moves the focus with the content
    self:command('pane_swap',self:where{pane_id=pane.remote_id,target_pane_id=target.remote_id});return
  end end
end
function App:act_swap_next()self:swap(1)end
function App:act_swap_prev()self:swap(-1)end
-- Move the nearest divider on the focused pane's axis by a twentieth.
function App:resize(axis,delta)
  local s=self.scene;local node=s and s.focused;if not node then return end
  local root=s.root;local kind=axis=='x' and 'hsplit' or 'vsplit'
  local parent=node:get_parent_node(root)
  while parent and parent.type~=kind do parent=parent:get_parent_node(root)end
  if not parent then self.message='No '..(axis=='x' and 'side-by-side' or 'stacked')..' split to resize';return end
  local ratio=math.max(0.05,math.min(0.95,(parent.divider or 0.5)+delta))
  self:command('split_resize',self:where{split_id=parent.remote_id,ratio=ratio})
end
function App:act_resize_left()self:resize('x',-0.05)end
function App:act_resize_right()self:resize('x',0.05)end
function App:act_resize_up()self:resize('y',-0.05)end
function App:act_resize_down()self:resize('y',0.05)end
-- Kill the focused terminal: its process ends on the server, then the tab
-- reference goes. Ctrl-B x only drops the reference.
function App:act_kill_pane()
  local s=self.scene;local pane=s and s.focused;local v=pane and pane.active_view
  local where=v and self:where{pane_id=pane.remote_id,view_id=v.id}
  if v and v.kind=='browser'then
    self:confirm('Stop browser session '..Palette.clean(v.session)..'? (its page closes for everyone on it)',function()
      self.browsers:stop(v,function(why)
        -- one that is not running is as stopped as it gets
        if why and why.code~='not_found'then self.message='Stop failed: '..tostring(why.message);self.dirty=true;return end
        self:command('view_close',where)
      end)
    end)
    return
  end
  if not v or v.kind~='terminal'then self.message='Kill needs a terminal or browser pane';return end
  self:confirm('Kill terminal '..Palette.clean(v.title or v.terminal_id)..'? (its process ends)',function()
    self.client.transport:request('POST','/terminals/'..v.terminal_id..'/close',{generation=v.generation},function(why)
      if self.closed then return end
      if why then self.message='Kill failed: '..tostring(why.message);self.dirty=true;return end
      self:command('view_close',where,function(error)
        if not error then self.message='Killed '..v.terminal_id end
      end)
    end)
  end)
end
-- Ctrl-B U: a browser pane beside this one (BMUX-49)
function App:act_browser()
  if self.client.status~='live'then self.message='server not connected';return end
  self:ask('Open a browser pane: an address, or @name for a running session','',function(text)self.browsers:open(text)end)
end
-- Per-pane detach (BMUX-325): stop streaming the focused pane while the rest
-- keep theirs; the terminal keeps running on the server. Again reattaches.
function App:act_detach_pane()
  local _,v=self:active()
  if not v then local s=self.scene;v=s and s.focused and s.focused.active_view end
  if not v then self.message='No pane to detach';return end
  if v.kind=='browser'then self.message='A browser pane has no stream to detach';return end
  if self.detached[v.id]then self.detached[v.id]=nil;self.message='Pane reattached'
  else self.detached[v.id]=true;self.message='Pane detached (Ctrl-B D reattaches)'end
  if self.width then self:arrange(self.width,self.height)end
end
-- Copy mode (BMUX-323): see bmux.copymode for the keys.
function App:act_copy_mode()
  local remote,v=self:active()
  if not remote or not remote.snapshot then self.message='Copy mode needs an attached terminal pane';return end
  local rows=1
  for _,p in ipairs(self.scene and self.scene.leaves or {})do if p.view and p.view.id==v.id then rows=math.max(1,p.h-1)end end
  self.copy={view=v.id,state=Copy.start(remote.snapshot,self.scroll[v.id]or 0,rows)}
end
function App:yank(text)
  self.buffer=text
  local ok=tc.clipboard and tc.clipboard(require('b64').encode(text))
  local lines=select(2,text:gsub('\n',''))+1
  self.message='Copied '..lines..' line'..(lines==1 and '' or 's')..(ok and '' or ' (to the bmux buffer; Ctrl-B P pastes)')
end
function App:copy_input(e)
  local c=self.copy;local remote=self.remotes[c.view]
  if not remote or not remote.snapshot then self.copy=nil;return end
  if e.type~='key'then return end
  local r=Copy.key(c.state,remote.snapshot,e)
  if r=='yank'then self:yank(Copy.text(c.state,remote.snapshot));self.copy=nil;self.scroll[c.view]=0;return end
  if r=='exit'then self.copy=nil;self.scroll[c.view]=0;return end
  self.scroll[c.view]=Copy.offset(c.state,remote.snapshot,self.scroll[c.view]or 0)
end
function App:act_paste_buffer()
  local remote=self:active()
  if not self.buffer then self.message='Nothing yanked yet: Ctrl-B y';return end
  if not remote or not remote:event('paste',self.buffer)then self.message='Paste needs input control: Ctrl-B c'end
end
function App:close()
  if self.closed then return end;self.closed=true
  self.fleet:close()
  self.sessions:close()
  self.threads:close()
  self.tracker:close()
  self.goals:close()
  self.follow:close()
  self.runs:close()
  self.trace:close()
  self.saved:close()
  self.workspaces:close()
  self.browsers:close()
  for _,remote in pairs(self.remotes)do remote:close()end;self.remotes={};self.client:close()
end
function M.run(opts)
  if not opts.socket or opts.socket==''then io.stderr:write('usage: boggart bmux [bmux://inbox/<id>] --socket <private-server-socket> [--token <token>]\n');return 1 end
  if not tc.init()then tc.shutdown();io.stderr:write('Bmux needs an interactive terminal\n');return 1 end
  if not tc.attach()then tc.shutdown();io.stderr:write('Bmux needs an interactive terminal\n');return 1 end
  local app,signal,frames
  local ok,why=xpcall(function()
    app=M.new(opts)
    signal=uv.new_signal();signal:start('sigwinch',function()tc.request_resize();app.dirty=true end)
    tc.mouse(true);tc.focus(true);app:start()
    -- A flooded pane marks the app dirty on every frame the server sends;
    -- drawing each one would spend the loop painting frames the eye never
    -- sees. Draws are paced (BMUX-28); the pacer only flags a draw as due so
    -- it always runs here, after input has been drained, never inside a
    -- libuv callback where a draw error would be swallowed.
    frames=Pacer.new({fps=opts.fps},function()app.frame_due=true end)
    while not app.done do
      local e=tc.poll(0)
      while e.type~='none' do app:input(e);if app.done then break end;e=tc.poll(0)end
      app:pump_input()
      if app.dirty then frames:request()end
      if app.frame_due then app.frame_due=false;if app.dirty then app:draw(tc)end end
      if not app.done then uv.run('once')end
    end
  end,debug.traceback)
  if frames then frames:close()end
  if app then app:close()end
  if signal then signal:stop();signal:close()end
  tc.shutdown();uv.run('nowait')
  if not ok then io.stderr:write(tostring(why),'\n');return 1 end
  return 0
end
return M
