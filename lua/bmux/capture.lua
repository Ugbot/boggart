-- Native text and trusted owner metadata -> one validated checkpoint document.
local uv=require 'uv';local C=require 'bmux.checkpoint';local Signals=require 'terminal.signals';local M={}
local ended={exited=true,failed=true,stopped=true}
-- Restore prints one status line under the saved text. It is not history:
-- capture drops it, or every restart would save and replay another copy.
M.inactive,M.restarted='[Saved output; process is inactive]','[Restored output; process restarted]'
-- A narrow pane wraps it over rows and trims the space a row ends on.
local status,longest={},0
for _,line in ipairs{M.inactive,M.restarted}do line=line:gsub(' ','');status[line]=true;longest=math.max(longest,#line)end
function M.history(lines)
  local out,i={},1
  while i<=#lines do
    local joined,j,last='',i
    repeat joined=joined..lines[j]:gsub(' ','');if status[joined]then last=j end;j=j+1 until last or j>#lines or #joined>=longest
    if last then i=last+1 else out[#out+1]=lines[i];i=i+1 end
  end
  return out
end
local function clean(s,n)
  if type(s)~='string'or not utf8.len(s)then return '?'end
  s=s:gsub('[%z\1-\31\127]',' '):gsub('\194[\128-\159]',' ')
  if #s>n then s=s:sub(1,(utf8.offset(s,0,n+1)or n+1)-1)end;return s
end
-- The terminal's events are drained once, in lua/terminal/signals.lua; this
-- reads the latest OSC 7 it folded. Draining here as well would steal the
-- titles, bells and notifications other consumers wait for.
function M.metadata(entry)
  if not entry.term or entry.frozen then return end
  -- Keyed on the OSC 7 count, not the URI: a shell can cd away without OSC
  -- (the native lookup moves entry.cwd) and then report the same URI again,
  -- which must still apply.
  local s=Signals.drain(entry);local uri=s.cwd
  if not uri or s.cwds==entry.cwd_seen then return end
  entry.cwd_seen=s.cwds
  local host,path=uri:match('^file://([^/]*)(/.*)$')
  if path and(host==''or host=='localhost'or host==uv.os_gethostname())then
    path=path:gsub('%%(%x%x)',function(hex)return string.char(tonumber(hex,16))end)
    local info=clean(path,4096)==path and uv.fs_stat(path)
    if info and info.type=='directory'then entry.cwd=path end
  end
end
function M.collect(control,cache)
  local doc={v=1,layout=control.layout:snapshot(),terminals={},agents={}}
  local terminals,agents={},{ };local bytes=0;local registry=control.terminals
  local function terminal(id,generation,entry)
    if terminals[id]then return terminals[id]end
    local t={id=id,generation=generation,cwd=uv.cwd(),cols=80,rows=24,history=0,launch='saved',lines={}}
    if entry then
      M.metadata(entry);local p=registry:status(entry)
      if entry.restore_shell and entry.term and not entry.frozen then
        local current=entry.term:working_directory()
        if current and clean(current,4096)==current and uv.fs_realpath(entry.cwd)~=current then entry.cwd=current end
      end
      t.cwd=entry.cwd;t.cols,t.rows,t.history=entry.cols,entry.rows,entry.history;t.program=clean(entry.cmd,4096)
      if entry.restore_shell and not entry.closed and not p.process_exited and not ended[p.state]then t.launch='shell'end
      local lines=cache[id]or {};local available=2*1024*1024-bytes
      if entry.term then lines=M.history(entry.term:plain_tail(256,math.min(65536,available)))end
      -- Retain newest whole lines when the global budget is shared by many panes.
      local from=#lines+1;local size=0
      for i=#lines,1,-1 do if size+#lines[i]>available then break end;size=size+#lines[i];from=i end
      for i=from,#lines do t.lines[#t.lines+1]=lines[i]end;bytes=bytes+size;cache[id]=t.lines
    end
    terminals[id]=t;doc.terminals[#doc.terminals+1]=t;return t
  end
  local function agent(id,rec,s)
    if agents[id]then return agents[id]end
    local a={id=id,generation=rec and rec.generation or 1,provider=clean(rec and rec.provider or 'unknown',128),
      name=clean(rec and(rec.name or rec.kind)or 'Saved agent',256),launch='saved'}
    if rec and type(rec.session_id)=='number'and rec.session_id>0 then a.resume_id=rec.session_id end
    -- the thread it works in (BMUX-142), so a restart keeps the thread:<id> alias
    if rec and type(rec.thread_id)=='string'and rec.thread_id:match('^[%w_-]+$')and #rec.thread_id<=128 then a.thread_id=rec.thread_id end
    -- a structured claude/codex agent (BMUX-335): what an explicit resume
    -- needs, from the live adapter or from the saved recipe a restart left
    local recipe=s and(s.structured and{cwd=s.structured.cwd,mode=s.structured:mode(),session=rec.provider_session or s.structured.session}
      or s.recipe and s.recipe.structured and s.recipe)
    if recipe then
      a.structured=true;a.mode=recipe.mode
      if type(recipe.cwd)=='string'and clean(recipe.cwd,4096)==recipe.cwd and recipe.cwd:sub(1,1)=='/'then a.cwd=recipe.cwd end
      if require('bmux.structured').session_id(recipe.session)then a.provider_session=recipe.session end
      -- what it has spent, so a restarted or resumed row carries it on (BMUX-338)
      if require('agentcontrol').usd(rec and rec.cost_usd)then a.cost_usd=rec.cost_usd end
      -- live at capture: a restart starts it again on its own, as a running
      -- Boggart agent is. One the person stopped (or that ended) waits for
      -- an explicit resume.
      if s.structured and not s.structured.closed and not ended[rec.state]and a.cwd then a.launch='structured'end
    elseif rec and type(rec.cwd)=='string'and clean(rec.cwd,4096)==rec.cwd and rec.cwd:sub(1,1)=='/'then a.cwd=rec.cwd end
    -- the jail it was launched in (BSWARM-36): it starts again in the same one
    if s and s.sandbox_ask then
      a.sandbox={}
      for k,v in pairs(s.sandbox_ask)do
        if type(v)=='table'and v~=require('json').array then a.sandbox[k]={table.unpack(v)}else a.sandbox[k]=v end
      end
    end
    if s and s.entry then
      local entry=s.entry;local t=terminal(entry.id,entry.generation,entry);t.launch='saved'
      a.terminal_id,a.terminal_generation=entry.id,entry.generation
      if s.restore_boggart and a.resume_id and not entry.closed and not entry.frozen and not ended[rec.state]then a.launch='boggart'end
    end
    agents[id]=a;doc.agents[#doc.agents+1]=a;return a
  end
  for _,id in ipairs(registry.order)do local e=registry.entries[id];terminal(id,e.generation,e)end
  for _,id in ipairs(control.fleet.registry.order)do local s=control.fleet.sessions[id];if s then agent(id,s.rec,s)end end
  local function refs(node)
    if node.type=='leaf'then for _,v in ipairs(node.views)do
      if v.kind=='terminal'then terminal(v.terminal_id,v.generation,registry.entries[v.terminal_id])
      elseif v.kind=='agent'then agent(v.agent_id,control.fleet.registry:get(v.agent_id),control.fleet.sessions[v.agent_id])end
    end else refs(node.a);refs(node.b)end
  end
  for _,w in ipairs(doc.layout.workspaces)do for _,s in ipairs(w.surfaces)do refs(s.tree)end end
  for id in pairs(cache)do if not terminals[id]then cache[id]=nil end end
  return C.validate(doc)
end
return M
