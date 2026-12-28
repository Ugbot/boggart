-- Trusted local startup recipes. Imported documents must be demoted beforehand.
local uv=require 'uv';local Layout=require 'bmux.layout';local Server=require 'bmux.server';local Capture=require 'bmux.capture'
local M={}
local function directory(path)local info=uv.fs_stat(path);return info and info.type=='directory'end
local function seed(entry,saved)
  if #saved.lines>0 then entry.term:feed(table.concat(saved.lines,'\r\n')..'\r\n')end
  entry.term:feed((entry.frozen and Capture.inactive or Capture.restarted)..'\r\n')
end
function M.apply(control,doc)
  local terminals,agents,owned={},{},{};local registry,fleet=control.terminals,control.fleet
  if #registry.order>0 or next(fleet.sessions)then return nil,{kind='restore',message='Runtime restoration requires an empty server owner'}end
  for _,a in ipairs(doc.agents)do if a.terminal_id then owned[a.terminal_id]=a end end
  local saved={};for _,t in ipairs(doc.terminals)do saved[t.id]=t end
  local function preview(t,why,existing)
    local record,error=registry:preview(t,why,existing);assert(record,error and error.message)
    local entry=assert(registry:find(record.id,record.generation))
    seed(entry,t);return entry
  end
  local ok,result=pcall(function()
    for _,t in ipairs(doc.terminals)do if not owned[t.id]then
      local entry
      if t.launch=='shell'and directory(t.cwd)then
        local r,why=registry:open{cwd=t.cwd,cols=t.cols,rows=t.rows,history=t.history}
        assert(r,why and why.message);entry=registry:find(r.id,r.generation)
        if not entry.term then entry=preview(t,entry.error,entry)
        else seed(entry,t)end
      else entry=preview(t,t.launch=='shell'and 'Saved directory is unavailable'or nil)end
      terminals[t.id]=entry
    end end
    for _,a in ipairs(doc.agents)do
      local t=a.terminal_id and saved[a.terminal_id];local entry,rec
      -- the agent keeps its id at the next generation (BMUX-143): a client's
      -- old generation is stale, its id still names this agent
      local identity={id=tostring(a.id),generation=a.generation+1}
      a.identity=identity
      if a.launch=='boggart'and t and directory(t.cwd)and bog.store.thread_load(a.resume_id)then
        local thread=a.thread_id and require('threadstore').get(a.thread_id)
        local r,why=fleet:_launch{provider='boggart',name=a.name,resume_id=a.resume_id,cwd=t.cwd,cols=t.cols,rows=t.rows,history=t.history,
          thread_id=thread and thread.state~='removed'and a.thread_id or nil,sandbox=a.sandbox,identity=identity}
        if not r then entry=preview(t,why.message);rec=fleet:saved(a,entry,why.message)
        else
          local s=fleet.sessions[r.agent_id];entry,rec=s.entry,s.rec
          if not entry.term then
            entry=preview(t,entry.error,entry);s.restore_boggart=false
            fleet.registry:update(rec.id,rec.generation,{state='stopped',activity='saved agent; restart failed',error=entry.error})
          else seed(entry,t)end
        end
      else
        local why=a.launch=='boggart'and 'Saved session or directory is unavailable'or nil
        -- a structured claude/codex agent that was live (BMUX-335): its
        -- provider CLI resumes the session under the same id with no click.
        -- If that cannot start, the row comes back stopped and resumable.
        if a.launch=='structured'then
          local r,e
          if directory(a.cwd)then
            r,e=fleet:_launch_structured{provider=a.provider,name=a.name,cwd=a.cwd,mode=a.mode,session=a.provider_session,identity=identity,
              cost_usd=a.cost_usd}
          end
          if r then rec=fleet.registry:get(r.agent_id)
          else why='saved agent; restart failed: '..tostring(e and e.message or 'directory is unavailable')end
        end
        if t then entry=preview(t,why)end
        if not rec then rec=fleet:saved(a,entry,why)end
      end
      agents[a.id]=rec;if t then terminals[t.id]=entry end
    end
    local opts=Server.options(registry,control.server)
    opts.remap=function(v)
      if v.kind=='terminal'then local t=assert(terminals[v.terminal_id]);return {kind='terminal',terminal_id=t.id,generation=t.generation}end
      -- nothing to bind: the page opens again when someone asks for it
      if v.kind=='browser'then return {kind='browser',session=v.session,url=v.url}end
      return {kind='agent',agent_id=assert(agents[v.agent_id]).id}
    end
    local host,why=Layout.restore(doc.layout,opts);assert(host,why and why.message)
    fleet:rebind(host.host_id);control.layout=host
    return {terminals=terminals,agents=agents}
  end)
  if ok then return result end
  -- Startup is not yet published. Retire every new owner if reconstruction fails.
  for _,id in ipairs(registry.order)do local entry=registry.entries[id];if not entry.closed then registry:release(entry)end end
  for _,s in pairs(fleet.sessions)do fleet.registry:retire(s.rec.id,s.rec.generation,'failed','Session restore failed')end
  return nil,{kind='restore',message=('Bmux runtime restore failed: '..tostring(result)):sub(1,512)}
end
return M
