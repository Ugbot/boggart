-- The panes of an agent team (BMUX-57). Claude Code's lead opens a pane for
-- each teammate by running `tmux`. In a server pane that was started with
-- `--teams`, `tmux` is `boggart ctl tmux` (src/bctl_team.c), which posts its
-- arguments here over the pane socket, and the panes are this server's own:
-- terminals in the layout, with a Fleet row under the lead's.
--
-- A team is one window, @0. The lead's pane is %0, and the only other panes it
-- can name are those it opened. Nothing here types into a pane: the prompts on
-- the lead's and a teammate's screen are for a person. A pane an agent opened
-- is not given the serve's address either, over which approvals are answered.
local uv=require 'uv'
local M={};local Team={};Team.__index=Team
M.MAX=16              -- panes one team may have open, the lead's aside
M.SESSION='boggart'
local function say(out)return {code=0,out=out or '',err=''}end
local function no(why)return {code=1,out='',err=why}end

-- The options each command takes, as getopt spells them. An option that is not
-- here is refused: it could mean anything.
local OPTIONS={['display-message']='aINpvc:d:F:t:',['show-options']='AgHpqsvwt:',['set-option']='aFgopqsuUwt:',
  ['split-window']='bdfhIvPZc:e:F:l:p:t:',['respawn-pane']='kc:e:t:',['kill-pane']='at:',['list-panes']='asf:F:t:',
  ['select-pane']='DdeLlMmRUZP:T:t:',['select-layout']='Enopt:',['resize-pane']='DLMRTUZt:x:y:'}
local ALIAS={display='display-message',show='show-options',set='set-option',splitw='split-window',respawnp='respawn-pane',
  killp='kill-pane',lsp='list-panes',selectp='select-pane',selectl='select-layout',resizep='resize-pane'}
-- options(spec, argv, i) -> {letter=value|true}, the arguments after them
local function options(spec,argv,i)
  local out={}
  while argv[i]and argv[i]:sub(1,1)=='-'and #argv[i]>1 do
    local word=argv[i];i=i+1
    if word=='--'then break end
    local at=2
    while at<=#word do
      local letter=word:sub(at,at);local found=letter~=':'and spec:find(letter,1,true)
      if not found then return nil,'unknown option -- '..letter end
      if spec:sub(found+1,found+1)==':'then
        local value=word:sub(at+1);if value==''then value=argv[i];i=i+1 end
        if value==nil then return nil,'option requires an argument -- '..letter end
        out[letter]=value;break
      end
      out[letter]=true;at=at+1
    end
  end
  return out,{table.unpack(argv,i)}
end
local function percent(s)
  local n=type(s)=='string'and tonumber(s:match('^(%d+)%%$'));return n and n>=1 and n<=99 and n/100 or nil
end
local function title_of(s)
  s=tostring(s or ''):gsub('[%z\1-\31\127]',' ');return utf8.len(s)and #s>0 and #s<=256 and s or nil
end

-- new{terminals=, layout=fn, service=, entry=, rec=, alive=fn, launched=fn, token=, executable=} -> team
-- entry is the lead's terminal and rec its Fleet row; alive says whether the
-- lead still runs, and with it whether its token opens anything; launched is
-- the Fleet id of the launch that opened the terminal, if one did, as which a
-- pane may show it.
function M.new(opts)
  local self=setmetatable({terminals=opts.terminals,layout=opts.layout,service=opts.service,rec=opts.rec,alive=opts.alive,launched=opts.launched,
    token=opts.token,executable=opts.executable or uv.exepath(),serial=0,panes={}},Team)
  self.lead={id=0,entry=opts.entry,title=opts.rec.name}
  self.panes[0]=self.lead
  return self
end
function Team:_order()
  local out={};for i=0,self.serial do if self.panes[i]then out[#out+1]=self.panes[i]end end;return out
end
-- %N, or the lead's when no pane is named
function Team:_pane(target)
  if target==nil or target=='@0'or target:match(':@?0$')then return self.lead end
  local id=target:match('%%(%d+)$');local pane=id and self.panes[tonumber(id)]
  if not pane then return nil,"can't find pane: "..target end
  return pane
end
function Team:_expand(format,pane)
  local order,index=self:_order(),0
  for i,p in ipairs(order)do if p==pane then index=i-1 end end
  local entry=pane.entry;local status=entry and self.terminals:status(entry)or {}
  local values={session_name=M.SESSION,session_id='$0',window_id='@0',window_index=0,window_name='team',window_panes=#order,
    window_bigger=0,pane_id='%'..pane.id,pane_index=index,pane_title=pane.title or '',pane_active=pane==self.lead and 1 or 0,
    pane_dead=status.process_exited and 1 or 0,pane_pid=status.pid or '',pane_width=status.cols or 80,pane_height=status.rows or 24,
    pane_top=0,pane_left=0,pane_current_path=status.cwd or '',client_control_mode=0,status='off',['status-position']='bottom',
    ['focus-events']=1,['allow-passthrough']=0}
  return (format:gsub('#{([^{}]*)}',function(name)return tostring(values[name]or '')end))
end

-- Where a pane is shown: its workspace, surface, leaf and view in a snapshot.
-- The lead may be shown as its terminal or as an agent that runs in it.
local function shown(snapshot,entry,agents)
  local function find(node)
    if node.type~='leaf'then
      local leaf,view=find(node.a);if leaf then return leaf,view end
      return find(node.b)
    end
    for _,v in ipairs(node.views)do
      if v.kind=='terminal'and v.terminal_id==entry.id and v.generation==entry.generation
        or v.kind=='agent'and agents and(v.agent_id==agents[1]or v.agent_id==agents[2])then return node,v end
    end
  end
  for _,w in ipairs(snapshot.workspaces)do for _,s in ipairs(w.surfaces)do
    local leaf,view=find(s.tree)
    if leaf then return {workspace_id=w.id,surface_id=s.id,tree=s.tree,leaf=leaf,view=view}end
  end end
end
function Team:_where(pane)
  local layout=self.layout and self.layout();if not layout or not pane.entry then return nil end
  local snapshot=layout:snapshot()
  return shown(snapshot,pane.entry,pane==self.lead and{self.rec.id,self.launched()or nil}or nil),layout
end
function Team:_edit(layout,at,command)
  local now=layout:snapshot()
  command.host_id,command.revision=now.host_id,now.revision
  command.workspace_id,command.surface_id=at.workspace_id,at.surface_id
  return layout:command(command)
end
-- A pane that is on show nowhere, because its lead is not, still runs and is
-- still listed in Fleet, from where it can be opened.
function Team:_show(pane)
  local at,layout=self:_where(pane.from);if not at then at,layout=self:_where(self.lead)end
  if not at then return false end
  local ratio=pane.share
  if ratio and(pane.direction=='right'or pane.direction=='down')then ratio=1-ratio end
  return self:_edit(layout,at,{op='pane_split',pane_id=at.leaf.id,direction=pane.direction,ratio=ratio,focus=false,
    view={kind='terminal',terminal_id=pane.entry.id,generation=pane.entry.generation,title=pane.title}})~=nil
end

-- The command of a teammate: Claude Code starts one by its own path, which for
-- some installs ends in a version number, so its options are what say it.
local function teammate(argv,provider)
  if #argv~=1 then return nil end
  local command=argv[1]
  if (' '..command):find('%s%-%-agent%-id[%s=]')then return command:match('%-%-agent%-name[%s=]+([%w_.-]+)')or provider end
  local first=command:match("^'?([^%s']+)");first=first and first:match('([^/]+)$')
  return first==provider and provider or nil
end
function Team:_run(pane,argv,cwd)
  local cmd,args
  if #argv==1 then cmd,args='/bin/sh',{'-c',argv[1]}
  elseif #argv>1 then cmd,args=argv[1],{table.unpack(argv,2)}end
  local name=teammate(argv,self.rec.provider)
  if name then
    table.insert(args,1,cmd);cmd=self.executable
    for i,word in ipairs{'ctl','run','--best-effort','--provider',self.rec.provider,'--name',pane.title or name,'--'}do table.insert(args,i,word)end
  end
  if not cwd or cwd:sub(1,1)~='/'or(uv.fs_stat(cwd)or{}).type~='directory'then cwd=self.lead.entry.cwd end
  local lead=self.terminals:status(self.lead.entry)
  local status,why=self.terminals:open({cmd=cmd,args=args,cwd=cwd,cols=lead.cols,rows=lead.rows},
    {control=false,pane={team=self,member=pane}})
  if not status then return nil,why.message end
  if status.state=='failed'then
    local entry=self.terminals:find(status.id);if entry then self.terminals:forget(entry)end
    return nil,status.error or 'the program did not start'
  end
  pane.entry=assert(self.terminals:find(status.id,status.generation))
  -- never from inside the terminal's own callback: this may close it
  self.terminals:observe(pane.entry,'team',function(entry,event)
    if event=='released'then if self.panes[pane.id]==pane and pane.entry==entry then self.panes[pane.id]=nil end;return end
    if pane.ending or not self.terminals:status(entry).process_exited then return end
    pane.ending=true
    local timer=uv.new_timer()
    timer:start(0,0,function()timer:close();self:_ended(pane,entry)end)
  end)
  return true
end
-- As tmux does: a pane goes with its program, unless it was told to stay.
function Team:_ended(pane,entry)
  if self.panes[pane.id]~=pane or pane.entry~=entry or entry.closed then return end
  -- by how the program ended: its state is not 'failed' until the last of what
  -- it wrote has been read, which may be after this
  local s=self.terminals:status(entry)
  if pane.remain=='on'or pane.remain=='failed'and(s.error or s.exit_status~=0 or(s.term_signal or 0)~=0)then return end
  self:_close(pane)
end
function Team:_close(pane,why)
  local entry=pane.entry
  if self.panes[pane.id]==pane then self.panes[pane.id]=nil end
  if not entry then return end
  local at,layout=self:_where(pane)
  if at then self:_edit(layout,at,{op='view_close',pane_id=at.leaf.id,view_id=at.view.id})end
  if why then self.service:stopped(entry,why)end
  if not entry.closed then self.terminals:close(entry.id,entry.generation)end
  self.terminals:forget(entry)
end
-- Fleet's Stop on a teammate's row
function Team:stop(pane)
  if self.panes[pane.id]~=pane then return nil,'the pane is closed'end
  self:_close(pane,'stopped from Fleet');return true
end

local verbs={}
verbs['display-message']=function(self,o,args)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  return say(o.p and self:_expand(o.F or args[1]or '',pane)..'\n'or '')
end
verbs['show-options']=function(_,o,args)
  local values={['default-shell']=os.getenv('SHELL')or '/bin/sh',['focus-events']='on',['allow-passthrough']='off'}
  local v=values[args[1]or ''];if not v then return say()end
  return say((o.v and v or args[1]..' '..v)..'\n')
end
-- Borders and colours are the client's. One option changes what a pane does.
verbs['set-option']=function(self,o,args)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  if args[1]=='remain-on-exit'and pane~=self.lead then pane.remain=not o.u and args[2]or nil end
  return say()
end
verbs['list-panes']=function(self,o)
  local out={}
  for _,pane in ipairs(self:_order())do out[#out+1]=self:_expand(o.F or '#{pane_index}: [#{pane_width}x#{pane_height}] #{pane_id}',pane)..'\n'end
  return say(table.concat(out))
end
verbs['split-window']=function(self,o,args,cwd)
  local from,why=self:_pane(o.t);if not from then return no(why)end
  if #self:_order()>M.MAX then return no('no space for new pane: a team has at most '..M.MAX)end
  self.serial=self.serial+1
  local pane={id=self.serial,from=from,share=percent(o.l)or percent(o.p and o.p..'%'),
    direction=o.h and(o.b and 'left'or 'right')or(o.b and 'up'or 'down')}
  self.panes[pane.id]=pane
  -- `cat` holds a pane open until respawn-pane says what runs in it. There is
  -- nothing to show until then.
  if not(#args==1 and args[1]=='cat')then
    local ok,failed=self:_run(pane,args,o.c or cwd)
    if not ok then self.panes[pane.id]=nil;return no(failed)end
    self:_show(pane)
  end
  return say(o.P and self:_expand(o.F or '#{session_name}:#{window_index}.#{pane_index}',pane)..'\n'or '')
end
verbs['respawn-pane']=function(self,o,args,cwd)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  if pane==self.lead then return no("the lead's own pane is not respawned")end
  if #args==0 then return no('respawn-pane needs the command to run')end
  local before=pane.entry
  if before and not o.k and not self.terminals:status(before).process_exited then return no('pane %'..pane.id..' still active')end
  if before then
    -- the new program takes the old one's place in the layout
    local fresh={id=pane.id,from=self.lead,direction='right',title=pane.title,remain=pane.remain}
    local ok,failed=self:_run(fresh,args,o.c or cwd);if not ok then return no(failed)end
    self.panes[pane.id]=fresh
    local at,layout=self:_where(pane)
    if at then
      self:_edit(layout,at,{op='view_add',pane_id=at.leaf.id,focus=false,
        view={kind='terminal',terminal_id=fresh.entry.id,generation=fresh.entry.generation,title=fresh.title}})
    end
    self:_close(pane,'its team started it again');return say()
  end
  local ok,failed=self:_run(pane,args,o.c or cwd);if not ok then return no(failed)end
  self:_show(pane);return say()
end
verbs['select-pane']=function(self,o)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  -- the person chooses what has the focus; only a title is taken
  if o.T and pane~=self.lead then
    pane.title=title_of(o.T)
    local at,layout=self:_where(pane)
    if at and pane.title then self:_edit(layout,at,{op='view_rename',pane_id=at.leaf.id,view_id=at.view.id,title=pane.title})end
  end
  return say()
end
verbs['kill-pane']=function(self,o)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  if o.a or pane==self.lead then return no("a team closes its teammates' panes one at a time, never the lead's")end
  self:_close(pane,'stopped by its team');return say()
end
-- main-vertical: the lead on its side, its teammates equal on the other
verbs['select-layout']=function(self)
  local at,layout=self:_where(self.lead);if not at then return say()end
  local mine={}
  for _,pane in ipairs(self:_order())do if pane~=self.lead and pane.entry then mine[pane.entry.id]=true end end
  local resize={}
  local function walk(node)
    if node.type=='leaf'then
      local all=#node.views>0
      for _,v in ipairs(node.views)do if not(v.kind=='terminal'and mine[v.terminal_id])then all=false end end
      return 1,all
    end
    local a,all_a=walk(node.a);local b,all_b=walk(node.b)
    if all_a and all_b then resize[#resize+1]={split_id=node.id,ratio=a/(a+b),was=node.divider}end
    return a+b,all_a and all_b
  end
  walk(at.tree)
  for _,r in ipairs(resize)do
    if math.abs(r.ratio-r.was)>0.005 then self:_edit(layout,at,{op='split_resize',split_id=r.split_id,ratio=r.ratio})end
  end
  return say()
end
verbs['resize-pane']=function(self,o)
  local pane,why=self:_pane(o.t);if not pane then return no(why)end
  local at,layout=self:_where(pane)
  for kind,share in pairs{hsplit=percent(o.x),vsplit=percent(o.y)}do
    local split,first
    local function walk(node)
      if node.type=='leaf'then return node.id==at.leaf.id end
      local a=walk(node.a);local b=not a and walk(node.b)
      if (a or b)and not split and node.type==kind then split,first=node,a end
      return a or b
    end
    if at then walk(at.tree)end
    if split then
      local ratio=first and share or 1-share
      if math.abs(ratio-split.divider)>0.005 then self:_edit(layout,at,{op='split_resize',split_id=split.id,ratio=ratio})end
    end
  end
  return say()
end

-- run(argv, cwd) -> {code, out, err}, what the command prints and exits with
function Team:run(argv,cwd)
  local name=argv[1];name=ALIAS[name]or name
  local verb=name and verbs[name]
  if not verb then return no("a team's panes have no command '"..tostring(name):sub(1,64).."'")end
  local o,args=options(OPTIONS[name],argv,2);if not o then return no(name..': '..args)end
  local result=verb(self,o,args,cwd)
  if result.err~=''then result.err=name..': '..result.err end
  return result
end
-- handle(body, sandboxed) -> status, answer: one request from the lead's `tmux`
function Team:handle(body,sandboxed)
  if type(body.team_token)~='string'or #body.team_token>128 or not serve.verify_token(self.token,body.team_token)then
    return 403,{error='this program does not lead the team'}
  end
  if sandboxed then return 403,{error='a sandboxed program opens no panes: they would be outside its sandbox'}end
  if not self.alive()then return 403,{error="the team's lead has ended"}end
  local argv=body.argv
  if type(argv)~='table'or #argv<1 or #argv>64 then return 400,{error='invalid tmux arguments'}end
  for i=1,#argv do if type(argv[i])~='string'or #argv[i]>16384 or argv[i]:find('\0',1,true)then return 400,{error='invalid tmux arguments'}end end
  return 200,self:run(argv,type(body.cwd)=='string'and body.cwd or nil)
end
return M
