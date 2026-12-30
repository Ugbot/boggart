-- Take ended agents out of Fleet for good: their rows, the panes that showed
-- them and the terminals they ran in, so a saved session does not bring them
-- back at its next start. Their conversations and threads stay stored.
-- A process that is still running is never removed, whatever was asked.
local json=require 'json'
local M={};local ended={exited=true,failed=true,stopped=true}
M.STOPPING='agent is still stopping'
-- Whether a row offers it: the server's own agents only, once they have ended.
-- An attached agent leaves by itself, and a source's rows are the source's.
function M.offered(registry,rec)
  return registry.agents[rec.id]==rec and ended[rec.state]==true and not rec.attached
end
-- why this row has to stay, or nil
local function refusal(host,rec)
  if not rec then return 'unknown Fleet agent'end
  if host.registry.agents[rec.id]~=rec then return 'agent is not owned by this server'end
  if rec.attached then return 'an attached agent leaves Fleet when its program does'end
  if not ended[rec.state]then
    return rec.state=='unreachable'and 'the state of its process is unknown'or 'agent is running'
  end
  local s=host.sessions[rec.id]
  if not s or s.rec~=rec then return nil end
  -- a stopped structured agent has up to two seconds to go before it is killed
  if s.structured and s.structured.handle then return M.STOPPING end
  local entry=s.entry
  if entry and entry.term and not entry.frozen and not host.terminals:status(entry).process_exited then return M.STOPPING end
end
-- Close every layout view of these agents or their terminals. A view left
-- behind would name an agent the next checkpoint has to write down again.
local function close_views(layout,agents,terminals)
  local function shows(tree)
    if tree.type~='leaf'then
      local pane,view=shows(tree.a);if pane then return pane,view end
      return shows(tree.b)
    end
    for _,v in ipairs(tree.views)do
      if v.kind=='agent'and agents[v.agent_id]or v.kind=='terminal'and terminals[v.terminal_id]then return tree.id,v.id end
    end
  end
  local last
  while true do
    local snapshot=layout:snapshot();local command
    for _,w in ipairs(snapshot.workspaces)do for _,s in ipairs(w.surfaces)do
      local pane,view=shows(s.tree)
      if pane and not command then command={op='view_close',host_id=snapshot.host_id,revision=snapshot.revision,
        workspace_id=w.id,surface_id=s.id,pane_id=pane,view_id=view}end
    end end
    if not command then return true end
    if command.view_id==last then return nil,{status=409,message='a pane of the agent does not close'}end
    last=command.view_id
    local ok,why=layout:command(command);if not ok then return nil,why end
  end
end
-- remove(host, layout, ids|nil) -> {removed={ids}, kept={{agent_id,error}}}, or
-- nil and a reason with nothing changed. No ids: every agent that has ended.
-- An agent's finished workers go with it.
function M.remove(host,layout,ids)
  local registry=host.registry;local gone,order,kept={},{},{}
  local function take(rec)
    if gone[rec.id]then return end
    gone[rec.id]=rec;order[#order+1]=rec.id
    for _,id in ipairs(registry.order)do
      local child=registry.agents[id];if child.parent==rec.id and not refusal(host,child)then take(child)end
    end
  end
  if not ids then
    ids={}
    for _,id in ipairs(registry.order)do if M.offered(registry,registry.agents[id])then ids[#ids+1]=id end end
  end
  for _,id in ipairs(ids)do if not gone[id]then
    local rec=registry:get(id);local why=refusal(host,rec)
    if why then kept[#kept+1]={agent_id=id,error=why}else take(rec)end
  end end
  local terminals,entries={},{}
  for id in pairs(gone)do
    local s=host.sessions[id]
    if s and s.rec==gone[id]and s.entry then terminals[s.entry.id]=true;entries[#entries+1]=s.entry end
  end
  if #order>0 and layout then
    local ok,why=close_views(layout,gone,terminals);if not ok then return nil,why end
  end
  for _,id in ipairs(order)do
    gone[id].removed=true;registry:remove(id,gone[id].generation)
  end
  host:_prune()
  for _,entry in ipairs(entries)do host.terminals:forget(entry)end
  return {removed=#order>0 and order or json.array,kept=#kept>0 and kept or json.array}
end
return M
