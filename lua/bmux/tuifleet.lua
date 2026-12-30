-- Fleet modal for native Bmux. All execution policy stays in fleetclient.
local Fleet=require 'bmux.fleetclient';local Source=require 'bmux.fleetsource'
local Input=require 'tui.input';local Views=require 'bmux.agentviews'
local WorkspaceView=require 'bmux.workspaceview'
local M={};local UI={};UI.__index=UI
local ended={exited=true,failed=true,stopped=true}
local profiles={{text='Boggart TUI',provider='boggart',name='Boggart TUI'},
  {text='Resume Boggart TUI',resume=true},{text='Codex',provider='codex',cmd='codex',name='Codex'},
  {text='Claude Code',provider='claude',cmd='claude',name='Claude Code'},
  {text='Custom agent command',custom=true}}
-- text from a repository or the server (a path, a patch line, a branch): no control bytes
local View=require 'bmux.threadview'
local clean=View.clean_text
local function label(tc,x,y,text,width,selected)
  if width>0 then tc.puts(x,y,sys.cell_take(text,width),selected and '93ddfa'or 'e1e1e6',nil,selected and {bold=true}or nil)end
end
-- Fleet sections (BMUX-340): extra blocks of rows drawn under the agent list,
-- registered by extensions so they need not wrap M.new. The registry is the
-- module's, not a modal's, because bmux.tui makes a new modal on every
-- reconnect and a section must survive that.
local sections={};local open_uis=setmetatable({},{__mode='k'})
-- keys the modal already answers in Fleet mode; a section taking one would
-- either never fire or shadow a built-in action
local reserved={j=1,k=1,q=1,y=1,u=1,['!']=1,n=1,R=1,t=1,Enter=1,p=1,i=1,a=1,r=1,x=1,X=1,o=1,e=1,d=1,c=1,P=1,Y=1,v=1,m=1}
local function ordered()
  local out={};for _,s in pairs(sections)do out[#out+1]=s end
  table.sort(out,function(a,b)if a.order~=b.order then return a.order<b.order end;return a.name<b.name end)
  return out
end
-- add_section{name, rows=fn(ctx), order=0, title=name, key=char, label=text,
-- on_key=fn(ctx)}. rows returns a list of strings or {text,color,run} and is
-- called on every draw, so it must be cheap and must not block. ctx is
-- {ui, app, client, row (the selected agent row or nil), note=fn(text)}.
-- A name already registered is replaced.
function M.add_section(spec)
  assert(type(spec)=='table','add_section: spec table required')
  assert(type(spec.name)=='string'and spec.name~='','add_section: name required')
  assert(type(spec.rows)=='function','add_section: rows must be a function')
  assert(spec.order==nil or type(spec.order)=='number','add_section: order must be a number')
  if spec.key~=nil then
    assert(type(spec.key)=='string'and #spec.key==1,'add_section: key must be one character')
    assert(not reserved[spec.key],'add_section: key '..spec.key..' is a built-in Fleet key')
    assert(type(spec.on_key)=='function','add_section: on_key required with key')
    for name,s in pairs(sections)do
      assert(name==spec.name or s.key~=spec.key,'add_section: key '..spec.key..' already taken by '..name)
    end
  end
  sections[spec.name]={name=spec.name,order=spec.order or 0,title=spec.title or spec.name,rows=spec.rows,
    key=spec.key,label=spec.label or spec.title or spec.name,on_key=spec.on_key}
  M.invalidate()
end
function M.remove_section(name)
  local had=sections[name]~=nil;sections[name]=nil
  if had then M.invalidate()end;return had
end
function M.sections()
  local out={};for i,s in ipairs(ordered())do out[i]=s.name end;return out
end
-- Sections whose data changed outside a fleet event call this to get redrawn.
function M.invalidate()
  for ui in pairs(open_uis)do if not ui.closed then ui.app.dirty=true end end
end
-- lines of an approval's hunk drawn under the agent list
M.ASK_ROWS=10
function M.new(app)local ui=setmetatable({app=app,index=1},UI);open_uis[ui]=true;return ui end
function UI:section_ctx(row)
  return {ui=self,app=self.app,client=self.client,row=row,note=function(text)self:note(text)end}
end
-- Each section's lines (title first), with a raising section reduced to one
-- line naming it, so one broken extension cannot take the Fleet pane down.
function UI:section_lines(row)
  local out={}
  for _,s in ipairs(ordered())do
    local ok,rows=pcall(s.rows,self:section_ctx(row))
    out[#out+1]={text=s.title..(s.key and ' ('..s.key..')'or ''),color='93ddfa',bold=true}
    if not ok then out[#out+1]={text='  section failed: '..tostring(rows),color='ff8787'}
    elseif type(rows)=='table'then
      for _,r in ipairs(rows)do
        if type(r)=='string'then out[#out+1]={text='  '..r}
        elseif type(r)=='table'then out[#out+1]={text='  '..tostring(r.text or ''),color=r.color,run=r.run}end
      end
    end
  end
  return out
end
function UI:note(text)self.message=text;self.app.message=text;self.app.dirty=true end
function UI:failure(why)
  self:note(why.message..(self.client.pending and '; Escape closes editor, u retries the exact command'or ''))
end
function UI:start(host)
  if self.client or self.closed then return end
  local opts=self.app.opts
  self.client=Fleet.new{socket=opts.socket,token=opts.token,host_id=host,on_change=function()
    if self.source then self.source:update()end;self.app.dirty=true
    self:auto_team()
  end}
  self.source=Source.new(require('fleet').default,self.client,function(id,gen)return self:focus(id,gen)end)
  self.client:start()
end
function UI:resolve(id)
  local r=self.client and self.client:find(id)
  -- A worker's terminal is its parent's; a worker view draws its own panel
  -- (UI:worker) instead of a second copy of the parent's screen.
  if r and r.terminal_id and r.worker_incarnation==nil then return r.terminal_id,r.terminal_generation,r.generation end
end
-- What a team pane shows for a worker: its roster row and its parent's name.
function UI:worker(id)
  local r=self.client and self.client:find(id)
  if not r or r.worker_incarnation==nil then return end
  local parent=r.parent~=nil and self.client:find(r.parent)
  return r,parent and parent.name
end
-- The agent team of a row: the Boggart TUI that owns it (the row itself or a
-- worker's parent) and that TUI's live workers, in roster order.
function UI:team(row)
  local wire=row and self.client and self.client:find(row.remote_id)
  if wire and wire.worker_incarnation~=nil then wire=wire.parent~=nil and self.client:find(wire.parent)end
  if not wire or not wire.terminal_id then return end
  local children={}
  for _,r in ipairs(self.client:view().agents)do
    if r.parent==wire.id and r.worker_incarnation~=nil and not ended[r.state]then children[#children+1]=r end
  end
  return wire,children
end
function UI:refresh()
  if not self.client then return end
  if self.client.watch then self.client:refresh()else self.client:start()end
end
function UI:open(mode)
  self.mode=mode or 'fleet';self.editor=nil;self.confirm=nil;self.message=nil
  self.app.prefix=false;self.app.help=false;self.app.dirty=true
  if self.mode=='launch'then self.index=1 end
end
-- what a row asks of you, from the server's attention state (BMUX-41); an older
-- server sends only the flag
local function needs_you(row)return row.attention_state=='needs_you'or row.attention==true end
local MARK={error='x ',unread='• '}
-- the rows in roster order, those that need you first
function UI:rows()
  local first,rest={},{}
  for _,row in ipairs(self.source and self.source.rows or {})do
    if row.attention_state=='needs_you'then first[#first+1]=row else rest[#rest+1]=row end
  end
  for _,row in ipairs(rest)do first[#first+1]=row end
  return first
end
function UI:selected()
  local rows=self:rows()
  for i,row in ipairs(rows)do if row.remote_id==self.selected_id then self.index=i;return row end end
  self.index=math.max(1,math.min(self.index,#rows));local row=rows[self.index]
  self.selected_id=row and row.remote_id;return row
end
function UI:focus(id,generation,done)
  local app=self.app;local r=self.client and self.client:find(id)
  if not r or r.generation~=generation or not r.terminal_id or app.client.status~='live'or app.client.busy then
    self:note('Agent presentation unavailable; refresh the layout');return nil,self.message
  end
  -- Focusing a worker with no pane yet shows its parent's terminal: the
  -- worker's own view is a metadata panel, not where its output lives.
  local shown=r;if r.worker_incarnation~=nil and r.parent~=nil and self.client:find(r.parent)then shown=self.client:find(r.parent)end
  local snapshot=app.client:view()
  local w,s,pane,view=Views.find(snapshot,r,self.client);local ops={}
  if pane then
    if snapshot.selected_workspace_id~=w.id then ops[#ops+1]={'workspace_select',{workspace_id=w.id}}end
    if w.selected_surface_id~=s.id then ops[#ops+1]={'surface_select',{workspace_id=w.id,surface_id=s.id}}end
    ops[#ops+1]={'pane_focus',{workspace_id=w.id,surface_id=s.id,pane_id=pane,view_id=view}}
  else
    -- An empty host reports selected_workspace_id as json.null, which is truthy;
    -- test the arranged scene instead, as launch does, so a runtime launched
    -- headless (POST /fleet/launch) gets a workspace rather than a nil pane.
    local scene=app.scene
    if not scene or not scene.surface then
      app:command('workspace_create',{title='Bmux'},function(why)
        if why then self:note(why.message)else app:arrange(app.width,app.height);self:focus(id,generation,done)end
      end);return true
    end
    if not scene.focused then self:note('No pane to show the agent; refresh the layout');return nil,self.message end
    ops[1]={'view_add',app:where{pane_id=scene.focused.remote_id,view={kind='agent',agent_id=shown.id,title=shown.name}}}
  end
  local function send(i)
    if self.closed then return end
    local current=self.client:find(id)
    if not current or current.generation~=generation then self:note('Agent runtime expired');return end
    local op=ops[i];if not op then self.mode=nil;if done then done()end;return end
    app:command(op[1],op[2],function(why)if why then self:note(why.message)else send(i+1)end end)
  end
  send(1);return true
end
-- Agent-teams mode (BMUX-57): split the parent TUI's pane so each live worker
-- gets a pane of its own beside it, then give focus back to the parent. One
-- layout command per step, each planned from the snapshot the last one
-- returned, so a concurrent layout change is planned around, never undone.
-- opts.auto (auto_team): the parent's pane must already be on screen, and
-- focus goes back to opts.restore, the pane the user was in, with Fleet left
-- as it was, because nobody asked for this layout change.
function UI:open_team(row,opts)
  opts=opts or {}
  local app=self.app
  local parent,children=self:team(row)
  if not parent then if not opts.auto then self:note('No Boggart TUI owns this row')end;return end
  if #children==0 then if not opts.auto then self:note('No live workers to show')end;return end
  local id,generation=parent.id,parent.generation;local focused=false;local steps=0
  local function settle()self.team_busy=nil end
  self.team_busy=true
  local function step()
    if self.closed then return settle()end
    local current=self.client:find(id)
    if not current or current.generation~=generation then settle();self:note('Agent runtime expired');return end
    steps=steps+1
    if steps>#children+3 then settle();self:note('Team layout did not settle; refresh the layout');return end
    local snapshot=app.client:view()
    local w,s,pane=Views.find(snapshot,current,self.client)
    if not pane or snapshot.selected_workspace_id~=w.id or w.selected_surface_id~=s.id then
      if focused or opts.auto then
        settle();if not opts.auto then self:note('Agent presentation unavailable; refresh the layout')end;return
      end
      focused=true;self:focus(id,generation,step);return
    end
    local _,children_now=self:team(row);local anchor,direction=pane,'right'
    for _,child in ipairs(children_now or {})do
      local at=Views.exact(s.tree,child.id)
      if at then anchor,direction=at,'down'
      else
        app:command('pane_split',{workspace_id=w.id,surface_id=s.id,pane_id=anchor,direction=direction,
          view={kind='agent',agent_id=child.id,title=child.name}},function(why)
          if why then settle();self:note(why.message)else step()end
        end);return
      end
    end
    local back=pane
    if opts.restore and Views.has_leaf(s.tree,opts.restore)then back=opts.restore end
    app:command('pane_focus',{workspace_id=w.id,surface_id=s.id,pane_id=back},function(why)
      settle()
      if why then self:note(why.message);return end
      if not opts.auto then self.mode=nil end
      self:note('Team: '..#(children_now or {})..' workers beside '..current.name)
    end)
  end
  step()
end
-- Open a team when a swarm spawns (BMUX-57): a live worker this cTUI has not
-- seen before, whose Boggart TUI is on screen in the selected surface, gets
-- its pane without anyone pressing t. Each worker is offered once: a team
-- pane the user closed without cancelling the worker stays closed. Off with
-- BOGGART_BMUX_AUTO_TEAM=0.
function UI:auto_team()
  if self.closed or not self.client or not self.client.live then return end
  if os.getenv('BOGGART_BMUX_AUTO_TEAM')=='0' then return end
  local app=self.app
  if app.closed or not app.client or app.client.status~='live' or app.client.busy then return end
  self.team_seen=self.team_seen or {}
  local fresh
  for _,r in ipairs(self.client:view().agents)do
    if r.worker_incarnation~=nil and not ended[r.state] and r.parent~=nil and not self.team_seen[r.id]then
      fresh=fresh or {};fresh[#fresh+1]=r
    end
  end
  if not fresh or self.team_busy then return end
  local snapshot=app.client:view()
  for _,r in ipairs(fresh)do
    local parent=self.client:find(r.parent)
    local w,s
    if parent and parent.terminal_id then w,s=Views.find(snapshot,parent,self.client)end
    if w and snapshot.selected_workspace_id==w.id and w.selected_surface_id==s.id then
      for _,other in ipairs(fresh)do if other.parent==r.parent then self.team_seen[other.id]=true end end
      self:open_team({remote_id=parent.id},{auto=true,restore=s.focused_pane_id})
      return
    elseif not parent or w then
      -- parent gone or shown elsewhere: offering later would surprise
      self.team_seen[r.id]=true
    end
  end
end
-- cancel_worker(agent_id, done): Ctrl-B x on a team pane (BMUX-57). The pane
-- is the worker's only presentation, so closing it ends the worker, the same
-- stop Fleet x sends. done(why) after the server answered.
function UI:worker_cancellable(agent_id)
  local r=self.client and self.client:find(agent_id)
  if r and r.worker_incarnation~=nil and not ended[r.state] and r.capabilities and r.capabilities.stop then return r end
end
function UI:cancel_worker(agent_id,done)
  local r=self:worker_cancellable(agent_id)
  if not r then done(nil);return end
  self.client:command(r.id,r.generation,'stop',nil,function(why)
    if self.closed then return end
    done(why)
  end)
end
function UI:_placed(result,target)
  self.pending_launch=nil
  target.view={kind='agent',agent_id=result.agent_id}
  self.app:command('view_add',target,function(why)
    if why then self:note('Agent retained on server; use Fleet Focus: '..result.agent_id)
    else self.mode=nil end
  end)
end
function UI:launch(profile)
  local app=self.app
  if not self.client or not self.client:can_command()or app.client.status~='live'or app.client.busy or app.creating then
    self:note('Launch unavailable; refresh or explicitly retry the pending command');return
  end
  if not app.scene.surface then
    app:command('workspace_create',{title='Bmux'},function(why)
      if why then self:note(why.message)else app:arrange(app.width,app.height);self:launch(profile)end
    end);return
  end
  local target=app:where{pane_id=app.scene.focused.remote_id};self.pending_launch=target
  self.client:launch({provider=profile.provider,name=profile.name,cmd=profile.cmd,args=profile.args,
    resume_id=profile.resume_id,cwd=profile.cwd,cols=80,rows=24,history=2000},function(why,result)
    if self.closed then return end
    if why then
      if not self.client.pending then self.pending_launch=nil end
      self:failure(why)
    else self.editor=nil;self:_placed(result,target)end
  end)
end
function UI:retry()
  if not self.client then self:note('Fleet is connecting');return end
  local target=self.pending_launch
  self.client:retry(function(why,result)
    if self.closed then return end
    if why then self:failure(why)
    elseif target then self.editor=nil;self:_placed(result,target)
    else self.editor=nil;self:note('Pending agent command acknowledged')end
  end)
end
function UI:edit(title,submit)
  self.editor={title=title,input=Input.new{completion=false},submit=submit};self.confirm=nil
end
-- Resume lists the sessions the server's threads name (GET
-- /threads, BSTUD-84); a typed id stays, for a session no thread has.
-- A thread somebody already drives is marked: a second TUI on its session
-- would interleave turns in one transcript.
function UI:resume_list()
  self.mode='resume';self.index=1;self.resume=nil;self.app.dirty=true
  local mine={};self.resume_ask=mine
  self.client.transport:request('GET','/threads',nil,function(why,value)
    if self.closed or self.resume_ask~=mine then return end
    if why then self:note('Threads: '..tostring(why.message or why.kind))end
    local rows={}
    local function plain(s)return (tostring(s or ''):gsub('[%z\1-\31\127]',' '))end
    for _,t in ipairs(not why and type(value)=='table'and type(value.threads)=='table'and value.threads or {})do
      local sid=(type(t.sid)=='string'or type(t.sid)=='number')and tostring(t.sid):match('^[%w_%-]+$')
      if sid and #sid<=128 then
        local turn=type(t.active_turn)=='table'and t.active_turn.state
        rows[#rows+1]={sid=sid,name=plain(t.title),cwd=type(t.cwd)=='string'and t.cwd or nil,
          busy=turn and 'its turn is '..plain(turn)or type(t.leased)=='table'and t.leased.pid and 'pid '..plain(t.leased.pid)..' holds it'or nil,
          text=plain(t.title)..'  '..plain(t.branch)..'  '..plain(t.state)}
        if rows[#rows].busy then rows[#rows].text=rows[#rows].text..'  [in use]'end
      end
    end
    rows[#rows+1]={text='Type a session ID',typed=true}
    self.resume=rows;self.app.dirty=true
  end)
end
function UI:resume_pick(pick)
  if not pick then return end
  if pick.typed then
    self:edit('Server Boggart session ID',function(text)
      self:launch{provider='boggart',name='Boggart TUI',resume_id=text}
    end)
  elseif pick.busy then self:note('Resume '..pick.name..': '..pick.busy..'; open it in Threads (Ctrl-B T)')
  else
    local name=pick.name~=''and sys.cell_take(pick.name,60)or 'Boggart TUI'
    self:launch{provider='boggart',name=name,resume_id=pick.sid,cwd=pick.cwd}
  end
end
-- the rows of the two pick lists: the launcher's profiles, the sessions
function UI:choices()
  if self.mode=='launch'then return profiles,function(p)self:choose(p)end end
  if self.mode=='resume'then return self.resume or {},function(p)self:resume_pick(p)end end
end
function UI:choose(profile)
  if profile.resume then self:resume_list()
  elseif profile.custom then self:edit('Server agent command (quoted arguments)',function(text)
    local ok,argv=pcall(require('agentargv').parse,text)
    if not ok then self:note(tostring(argv));return end
    local args={};for i=2,#argv do args[#args+1]=argv[i]end
    self:launch{provider='custom',cmd=argv[1],args=args,name=argv[1]:match('([^/\\]+)$')or 'Custom agent'}
  end)
  else self:launch(profile)end
end
function UI:send(row,action,payload)
  local request=self.client:command(row.remote_id,row.generation,action,payload,function(why)
    if self.closed then return end
    if why then self:failure(why)
    else self.editor=nil;self.confirm=nil;self:note('Agent command accepted')end
  end)
  return request
end
-- The next row that needs you (a bell, an OSC notification, a provider's
-- Stop or approval ask: BMUX-42), after the selection and wrapping, so
-- pressing the key again walks every one of them.
function UI:next_attention()
  local rows=self:rows();local count=#rows
  local from=0
  for i,row in ipairs(rows)do if row.remote_id==self.selected_id then from=i end end
  for step=1,count do
    local i=(from-1+step)%count+1
    if needs_you(rows[i])then return i,rows[i]end
  end
end
-- select it; with focus, also show its pane, which marks it read on the
-- server (lua/bmux/attention.lua)
function UI:jump_attention(focus)
  local i,row=self:next_attention()
  if not row then self:note('No agent needs you');return end
  self.index=i;self.selected_id=row.remote_id;self.app.dirty=true
  if focus and row.capabilities.focus then self:focus(row.remote_id,row.generation)end
  return row
end
-- remove ended rows for good: ids, or nil for every one the server lists
function UI:remove(ids,text)
  self.confirm={text=text..' (y confirms, Escape cancels)',run=function()
    self.confirm=nil
    self.client:remove(ids,function(why,result)
      if self.closed then return end
      if why then self:note('Remove failed: '..why.message);return end
      local kept=result.kept[1]
      self:note('Removed '..#result.removed..(#result.removed==1 and ' agent'or ' agents')
        ..(kept and '; '..#result.kept..' kept: '..tostring(kept.error)or '')
        ..(result.unsaved and '; not saved: '..tostring(result.unsaved)or ''))
    end)
  end}
end
function UI:actions(row)
  local out={{key='n',text='New agent',run=function()self:open('launch')end},
    {key='R',text='Refresh',run=function()self:refresh()end}}
  if self:next_attention()then
    out[#out+1]={key='!',text='Next needing you',run=function()self:jump_attention(false)end}
  end
  if self.client and self.client.pending and not self.client.busy then
    out[#out+1]={key='u',text='Retry pending',run=function()self:retry()end}
  end
  for _,s in ipairs(ordered())do
    if s.key then
      out[#out+1]={key=s.key,text=s.label,run=function()
        local ok,why=pcall(s.on_key,self:section_ctx(row))
        if not ok then self:note(s.name..' failed: '..tostring(why))end
      end}
    end
  end
  local over=0;for _,r in ipairs(self:rows())do if r.capabilities.remove then over=over+1 end end
  if over>0 then
    out[#out+1]={key='X',text='Remove all stopped ('..over..')',run=function()
      self:remove(nil,'Remove every stopped agent and its pane?')
    end}
  end
  if not row then return out end
  local _,team=self:team(row)
  if team and #team>0 and self.client.live then
    out[#out+1]={key='t',text='Open team ('..#team..')',run=function()self:open_team(row)end}
  end
  if row.thread_id or row.session_id then
    out[#out+1]={key='Y',text='Trace',run=function()
      self.app.trace:open('agent '..row.name,row.thread_id and{thread=row.thread_id}or{session=row.session_id})
    end}
  end
  local id,generation=row.remote_id,row.generation
  local function valid()
    local current=self.source:find(id)
    if current~=row or current.generation~=generation then self:note('Agent action expired');return false end
    return true
  end
  for _,entry in ipairs{{'focus','Enter','Focus pane'},{'prompt','p','Send prompt'},
    {'interrupt','i','Interrupt'},{'approve','a','Approve'},{'approve','r','Reject'},{'stop','x',row.worker and 'Cancel worker'or 'Stop'},
    {'resume','e','Resume'}}do
    local action,key,text=table.unpack(entry);local request=row.request and row.request.id
    if row.capabilities[action]and(action~='approve'or request)then
      out[#out+1]={key=key,text=text,run=function()
        if not valid()then return end
        if action=='focus'then self:focus(id,generation)
        elseif action=='prompt'then
          local revision,session=row.input_revision,row.session_id
          self:edit('Prompt '..row.name,function(value)
            if not valid()or row.session_id~=session then self:note('Agent conversation changed; reopen the prompt');return end
            self:send(row,'prompt',{text=value,input_revision=revision})
          end)
        elseif action=='approve'then
          if not row.request or row.request.id~=request then self:note('Approval request expired');return end
          self:send(row,'approve',{request_id=request,decision=key=='r'and 'reject'or 'approve'})
        elseif action=='stop'then self.confirm={text=text..' '..row.name..'? (y confirms, Escape cancels)',run=function()
          if valid()then self:send(row,'stop')end
        end}
        else self:send(row,action)end
      end}
    end
  end
  if self.client and self.client.live and (row.attention or row.attention_state=='unread'or row.attention_state=='error')then
    out[#out+1]={key='m',text='Mark read',run=function()
      if valid()then self.client:mark_seen({id},function(why)if why then self:note('Mark read: '..clean(tostring(why.message)))end end)end
    end}
  end
  if row.request then out[#out+1]={key='v',text='View request',run=function()if valid()and row.request then self:view_request(row)end end}end
  if row.capabilities.remove then
    out[#out+1]={key='x',text='Remove',run=function()
      if valid()then self:remove({id},'Remove '..row.name..' and its pane?')end
    end}
  end
  -- diff, commit, push and pull request in the agent's own cwd, run by the server
  -- (BMUX-158): only for the server's own agents (not a roster row from the
  -- serve session, the scheduler or another host)
  if row.cwd and (row.source==nil or row.source=='fleet')then
    out[#out+1]={key='d',text='Diff',run=function()if valid()then self:git_diff(row)end end}
    out[#out+1]={key='c',text='Commit',run=function()if valid()then self:git_commit(row)end end}
    out[#out+1]={key='P',text='Push',run=function()if valid()then self:git_push(row)end end}
    out[#out+1]={key='o',text='Open PR',run=function()if valid()then self:git_pr(row)end end}
  end
  return out
end
-- A wrapped terminal reports only that its process is alive, mid-turn or not,
-- so the server's busy check cannot refuse for it: the person is told instead,
-- on a line of its own, so the question and its keys are never pushed off.
local function maybe_busy(row)
  return row.state=='alive'and clean(row.name)..' does not report its turns and may be working now'or nil
end
local function op_problem(why)
  return (why and why.message or 'request failed')..(why and why.code and (' ('..why.code..')')or '')
end
-- The change or command an approval asks about (BMUX-157), as lines to paint.
local function request_lines(request)
  local out={};local d=request.diff
  if d then
    out[1]={text=clean((d.path or request.name or '')..(d.target and d.target~=d.path and ' -> '..d.target or ''))
      ..'  +'..tostring(d.added)..' -'..tostring(d.removed),color='ffd43b'}
    for _,row in ipairs(d.hunk)do
      out[#out+1]={text=row[1]..' '..clean((row[2]:gsub('\t','  '))),color=row[1]=='+'and '8ce99a'or row[1]=='-'and 'ff8787'or 'c8c8d0'}
    end
    if d.truncated then out[#out+1]={text='... cut short: this is not the whole change',color='ffd43b'}end
  elseif request.input_preview then
    for line in (request.input_preview..'\n'):gmatch('(.-)\n')do out[#out+1]={text='$ '..clean((line:gsub('\t','  '))),color='c8c8d0'}end
  end
  return out
end
-- lines folded at the screen's width: a long line's end is part of what is
-- being approved
local function fold(lines,w)
  local out={}
  for _,l in ipairs(lines)do
    for _,part in ipairs(require('swarmfeed').wrap(l.text,w))do out[#out+1]={text=part,color=l.color}end
  end
  return out
end
-- v: the whole request, read from the server; a row carries only a preview
function UI:view_request(row)
  local id=row.request.id
  self.client:request_detail(row.remote_id,row.generation,function(why,request)
    if self.closed or self.mode~='fleet'then return end
    if why then self:note('Request: '..clean(tostring(why.message)));return end
    if request.id~=id then self:note('Approval request changed; view it again');return end
    local lines=request_lines(request)
    if #lines==0 then lines[1]={text=clean(tostring(request.summary or '')),color='c8c8d0'}end
    self.diff={heading='Fleet request',title=clean(row.name..' asks to run '..tostring(request.name)),lines=lines,whole=lines,top=1}
    self.mode='diff';self.message=nil;self.app.message=nil;self.app.dirty=true
  end)
end
function UI:git_diff(row)
  self:note('Diff of '..row.name..'...')
  self.client:git_op(row.remote_id,row.generation,'diff',{mode='uncommitted'},function(why,op)
    if self.closed then return end
    if why then self:note('Diff failed: '..op_problem(why));return end
    local r=op.result or {};local lines={}
    for _,f in ipairs(type(r.files)=='table'and r.files or {})do
      lines[#lines+1]={text=clean(tostring(f.status or 'M')..' '..tostring(f.path or '?'))..'  +'..tostring(f.added or 0)..' -'..tostring(f.removed or 0),color='ffd43b'}
    end
    if #lines==0 then lines[1]={text='No uncommitted changes in '..tostring(row.cwd),color='6b6b72'}end
    lines[#lines+1]={text='',color='e1e1e6'}
    for line in (type(r.patch)=='string'and r.patch or ''):gmatch('([^\n]*)\n?')do
      if #lines>5000 then break end
      local c=line:sub(1,1)
      lines[#lines+1]={text=clean(line),color=line:sub(1,2)=='@@'and '74c0fc'or c=='+'and '8ce99a'or c=='-'and 'ff8787'or 'c8c8d0'}
    end
    self.diff={title=clean(row.name..' | '..tostring(r.branch or '?'))..' | uncommitted',lines=lines,top=1}
    self.mode='diff';self.message=nil;self.app.message=nil;self.app.dirty=true
  end)
end
function UI:git_commit(row)
  self:edit('Commit message for '..row.name..' ('..tostring(row.cwd)..')',function(message)
    if not message:find('%S')then self:note('A commit needs a message');return end
    self.editor=nil
    self.confirm={warn=maybe_busy(row),text='Commit every change in '..tostring(row.cwd)..'? (y confirms, Escape cancels)',run=function()
      self.confirm=nil;self:note('Committing...')
      self.client:git_op(row.remote_id,row.generation,'commit',{message=message,confirm=true},function(why,op)
        if self.closed then return end
        if why then self:note('Commit refused: '..op_problem(why));return end
        local r=op.result or {}
        self:note('Committed '..tostring(r.sha or ''):sub(1,8)..' on '..tostring(r.branch or '?')..' ('..#(r.files or {})..' files)')
      end)
    end}
  end)
end
function UI:git_push(row)
  self.confirm={warn=maybe_busy(row),text='Push '..clean(row.name)..'\'s branch from '..tostring(row.cwd)..' to origin? (y confirms, Escape cancels)',run=function()
    self.confirm=nil;self:note('Pushing...')
    self.client:git_op(row.remote_id,row.generation,'push',{confirm=true},function(why,op)
      if self.closed then return end
      if why then self:note('Push refused: '..op_problem(why));return end
      local r=op.result or {}
      self:note('Pushed '..tostring(r.branch or '?')..' to '..tostring(r.remote or 'origin'))
    end)
  end}
end
function UI:git_pr(row)
  self:edit('Pull request title for '..row.name..' (empty: from its commits)',function(title)
    self.editor=nil
    self.confirm={text='Push '..row.name..'\'s branch and open a pull request? (y confirms, Escape cancels)',run=function()
      self.confirm=nil;self:note('Opening a pull request...')
      self.client:git_op(row.remote_id,row.generation,'pr',{title=title:find('%S')and title or nil,confirm=true},function(why,op)
        if self.closed then return end
        if why then self:note('Pull request refused: '..op_problem(why));return end
        local r=op.result or {}
        self:note((r.existing and 'Updated 'or 'Opened ')..tostring(r.url or '?'))
      end)
    end}
  end)
end
function UI:diff_input(e)
  local d=self.diff;if not d then self.mode='fleet';return end
  local page=math.max(1,(self.height or 24)-3)
  if e.key=='esc'or e.char=='q'then self.diff=nil;self.mode='fleet';return end
  if e.key=='up'or e.char=='k'then d.top=math.max(1,d.top-1)
  elseif e.key=='down'or e.char=='j'then d.top=math.min(math.max(1,#d.lines-page+1),d.top+1)
  elseif e.key=='pageup'then d.top=math.max(1,d.top-page)
  elseif e.key=='pagedown'or e.char==' 'then d.top=math.min(math.max(1,#d.lines-page+1),d.top+page)end
end
function UI:input(e)
  if e.type=='resize'then return end
  if self.editor then
    if e.type=='key'and(e.key=='esc'or e.key=='ctrl'and e.char=='c')then self.editor=nil;return end
    if e.type~='key'and e.type~='paste'then return end
    if e.type=='key'and e.key=='enter'and not(e.shift or e.alt or e.ctrl)then
      if not self.client or not self.client:can_command()then self:note('Agent command pending; use Escape then u to retry');return end
      self.editor.submit(self.editor.input.line);return
    end
    local box=self.editor.input
    if #(e.text or e.char or '')+#box.line>16384 then self:note('Input exceeds 16384 bytes');return end
    if e.key=='tab'or e.key=='ctrl'and(e.char=='g'or e.char=='r')then return end
    local previous,cursor=box.line,box.cursor
    if e.type=='paste'then box:paste(e.text)else box:key(e)end
    if #box.line>16384 then box:_set(previous);box.cursor=cursor;self:note('Input exceeds 16384 bytes')end
    return
  end
  if self.mode=='diff'and not self.confirm then
    if e.type=='key'then self:diff_input(e)end;return
  end
  if e.type=='key'and(e.key=='esc'or e.char=='q')then
    if self.confirm then self.confirm=nil else self.mode=nil end;return
  end
  if self.confirm then
    if e.type=='key'and e.char=='y'then self.confirm.run()end;return
  end
  if e.type=='mouse'then
    if e.button&64~=0 then self:move(e.button&1==0 and -1 or 1);return end
    if e.button&3~=0 then return end
    for _,hit in ipairs(self.hits or {})do
      if e.mx>=hit.x and e.mx<hit.x+hit.w and e.my==hit.y then hit.run();return end
    end;return
  end
  if e.type~='key'then return end
  if e.key=='up'or e.char=='k'then self:move(-1);return end
  if e.key=='down'or e.char=='j'then self:move(1);return end
  if e.char=='u'and self.client and self.client.pending then self:retry();return end
  local list,pick=self:choices()
  if list then
    if e.key=='enter'then pick(list[self.index])end
  elseif e.char=='!'then self:jump_attention(false)
  else
    for _,item in ipairs(self:actions(self:selected()))do
      if item.key==(e.key=='enter'and 'Enter'or e.char)then item.run();return end
    end
  end
end
function UI:move(delta)
  local list=self:choices()
  local count=#(list or self:rows())
  self.index=count>0 and (self.index-1+delta)%count+1 or 1
  if list then return end
  local row=self:rows()[self.index];self.selected_id=row and row.remote_id
end
-- an age on screen (BSWARM-45) is drawn again while the list is open; nothing
-- else would wake a quiet terminal
M.TICK_MS=10000
function UI:tick()
  if not self.ticker then self.ticker=require('uv').new_timer()end
  if self.ticker:is_active()then return end
  self.ticker:start(M.TICK_MS,0,function()if not self.closed and self.mode then self.app.dirty=true end end)
end
function UI:draw(tc,w,h)
  self.hits={};tc.clear()
  if w<1 or h<1 then return end
  label(tc,0,0,' Bmux | '..(self.mode=='launch'and 'New server agent'or self.mode=='resume'and 'Resume a Boggart session'or self.mode=='diff'and (self.diff and self.diff.heading or 'Fleet diff')or 'Fleet')..' | '..(self.client and self.client.status or 'connecting'),w,true)
  if h<4 then label(tc,0,h-1,'Escape closes',w);return end
  label(tc,0,h-1,self.confirm and self.confirm.text or self.message
    or self.client and self.client.pending and 'u Retry pending command | Escape close'
    or 'Up/Down select | Enter focus | n new | Escape close',w,true)
  if self.editor then
    label(tc,0,1,self.editor.title,w,true)
    local lines,cy,cx=self.editor.input:visual(w)
    local from=math.max(1,cy-(h-5));local y=2
    for i=from,math.min(#lines,from+h-5)do
      local text={};for _,run in ipairs(lines[i])do text[#text+1]=run.text end
      local body=table.concat(text);label(tc,0,y,body,w)
      if i==cy and cx<w then
        local tail=body:sub(#sys.cell_take(body,cx)+1)
        local cluster=tail:sub(1,require('grapheme').next(tail,1)-1)
        tc.puts(cx,y,cluster~=''and cluster or ' ',nil,nil,{reverse=true})
      end
      y=y+1
    end
    if h>4 then label(tc,0,h-2,'Enter sends | Ctrl-J newline | Escape cancels',w)end;return
  end
  if self.mode=='diff'and self.diff then
    self.height=h
    local d=self.diff
    if d.whole and d.width~=w then d.lines=fold(d.whole,w);d.width=w;d.top=math.max(1,math.min(d.top,#d.lines))end
    label(tc,0,1,self.diff.title,w,true)
    local y=2
    for i=self.diff.top,#self.diff.lines do
      if y>=h-1 then break end
      local l=self.diff.lines[i]
      if w>0 then tc.puts(0,y,sys.cell_take(l.text,w),l.color)end
      y=y+1
    end
    label(tc,0,h-1,string.rep(' ',w),w)
    label(tc,0,h-1,self.message or ('j/k scroll | Space page | q back | '..self.diff.top..'/'..#self.diff.lines),w,true)
    return
  end
  local list,pick=self:choices()
  if list then
    if self.mode=='resume'and not self.resume then label(tc,0,1,'Reading the threads...',w)end
    local capacity=h-3;local first=math.max(1,self.index-capacity+1)
    for i=first,math.min(#list,first+capacity-1)do
      local y=i-first+1;local index=i
      label(tc,0,y,(i==self.index and '> 'or '  ')..list[i].text,w,i==self.index)
      self.hits[#self.hits+1]={x=0,y=y,w=w,run=function()self.index=index;pick(list[index])end}
    end;return
  end
  local row=self:selected();local actions=self:actions(row);local action_rows={};local x,y=0,0
  for _,item in ipairs(actions)do
    local text=item.key..' '..item.text..'  ';local width=math.min(w,sys.cell_width(text))
    if x+width>w then x=0;y=y+1 end
    action_rows[#action_rows+1]={x=x,y=y,text=text,width=width,run=item.run};x=x+width
  end
  local action_count=y+1;local capacity=math.max(1,h-5-action_count)
  -- Sections share the list area with the agents: the agents keep at least
  -- half of it (one line when empty), the sections take what is left.
  local extra=self:section_lines(row)
  -- first the hunk the selected row asks to make: what Approve would allow
  local ask=row and row.request and fold(request_lines(row.request),w)or {}
  local shown=math.min(#ask,M.ASK_ROWS)
  for i=1,shown do table.insert(extra,i,ask[i])end
  local agent_lines=math.max(1,#self:rows())
  local room=math.min(#extra,math.max(0,capacity-math.min(agent_lines,math.max(1,math.ceil(capacity/2)))))
  shown=math.min(shown,room)
  if shown>0 and shown<#ask then extra[shown]={text='... '..(#ask-shown+1)..' more lines: v shows them',color='ffd43b'}end
  capacity=capacity-room
  local sy=1+math.min(agent_lines,capacity)
  for i=1,room do
    local l=extra[i];local yy=sy+i-1
    if w>0 then tc.puts(0,yy,sys.cell_take(l.text,w),l.color or 'e1e1e6',nil,l.bold and {bold=true}or nil)end
    if l.run then
      local run=l.run
      self.hits[#self.hits+1]={x=0,y=yy,w=w,run=function()
        local ok,why=pcall(run,self:section_ctx(row))
        if not ok then self:note('section failed: '..tostring(why))end
      end}
    end
  end
  local first=math.max(1,self.index-capacity+1)
  local rows=self:rows()
  for _,rec in ipairs(rows)do if rec.wait then self:tick();break end end
  for i=first,math.min(#rows,first+capacity-1)do
    local rec=rows[i];local row_y=i-first+1;local index=i
    -- '!' marks a row that needs you, '•' one with something unread, 'x' a
    -- failed one; the pane's OSC title follows
    label(tc,0,row_y,(rec==row and '> 'or '  ')..(needs_you(rec)and '! 'or MARK[rec.attention_state]or '')..rec.short_id..' '..rec.name..' | '..(View.wait_text(rec.wait)or rec.state)
      ..(type(rec.cost_usd)=='number'and string.format(' | ~$%.2f',rec.cost_usd)or '')
      ..(type(rec.sandbox)=='table'and rec.sandbox.mode~='off'and ' | jail '..rec.sandbox.mode..', network '..tostring(rec.sandbox.network)or '')
      ..(rec.git and rec.git.branch and ' | '..WorkspaceView.git_text(rec.git)or '')
      ..(rec.title and rec.title~=''and ' | '..rec.title or ''),w,rec==row)
    self.hits[#self.hits+1]={x=0,y=row_y,w=w,run=function()self.index=index;self.selected_id=rec.remote_id end}
  end
  if not row then label(tc,0,1,'No agents. Press n to launch one.',w)end
  local bottom=math.max(2,h-3-action_count)
  if row then
    local note=row.attention and row.notification and (row.notification.title or row.notification.body)
    label(tc,0,bottom-1,(row.request and row.request.summary or note or row.activity or '')..' | '..row.provider,w)
    local result=row.control_result
    label(tc,0,h-2,self.confirm and self.confirm.warn or row.error or result and not result.accepted and result.error or ('PID '..tostring(row.pid or '?')..' | session '..tostring(row.session_id or '?')),w)
  end
  for _,item in ipairs(action_rows)do
    local yy=bottom+item.y
    if yy<h-2 then
      label(tc,item.x,yy,item.text,item.width,true)
      self.hits[#self.hits+1]={x=item.x,y=yy,w=item.width,run=item.run}
    end
  end
end
function UI:close()
  if self.closed then return end;self.closed=true
  open_uis[self]=nil
  if self.ticker then self.ticker:stop();self.ticker:close();self.ticker=nil end
  if self.source then self.source:close()end
  if self.client then self.client:close()end
end
return M
