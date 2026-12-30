-- Existing native authentication and control capability dispatch guard each route.
local json=require 'json';local M={}
local function response(value,why,status)
  return value and (status or 200)or why.status,json.encode(value or {error=why.message,receipt=why.receipt}),{content_type='application/json'}
end
function M.install(control)
  local function route(method,path,fn,description)
    control.route(method,path,function(req,...)
      if not control.fleet then return response(nil,{status=503,message='Fleet host unavailable'})end
      if req.query and req.query~=''then return response(nil,{status=400,message='Fleet query parameters unsupported'})end
      return fn(control.fleet,req,...)
    end,description)
  end
  route('GET','/fleet',function(host)
    local body,why=host:encoded();if not body then return response(nil,why)end
    return 200,body,{content_type='application/json'}
  end,'read copied server Fleet metadata and actual runtime capabilities')
  route('GET','/fleet/stream',function(host)
    local body,why=host:encoded();if not body then return response(nil,why)end
    return 'stream',host.channel,body
  end,'observe server Fleet snapshots on a dedicated native channel')
  route('GET','/fleet/agents/([^/]+)/request',function(host,req,id)
    id=id:gsub('%%(%x%x)',function(h)return string.char(tonumber(h,16))end)
    return response(host:request(id))
  end,'the approval a Fleet agent is waiting on, in full: {agent_id, generation, request={id, name, summary, diff?, input_preview?}}')
  for _,name in ipairs{'launch','commands'}do
    route('POST','/fleet/'..name,function(host,req)
      local text=req.body or ''
      if #text>65536 or not text:match('^%s*{')then return response(nil,{status=400,message='bounded Fleet command object required'})end
      local parsed,body=pcall(json.decode,text)
      if not parsed then return response(nil,{status=400,message='invalid Fleet command JSON'})end
      return response(host:submit(name,body,name=='commands'and require('approvals').decider(req)or nil))
    end,name=='launch'and 'launch a single server-owned native agent with literal argv' or 'route a sequence-checked action to the exact live agent runtime')
  end
  -- Mark agents read (BMUX-42): what a client sends when the person has seen
  -- an agent somewhere the server cannot observe (a Studio panel, a phone),
  -- or asks to mark everything read. Idempotent, so it is not sequence-checked:
  -- an agent already read, gone or unknown is simply not in the answer.
  route('POST','/fleet/seen',function(host,req)
    local text=req.body or ''
    if #text>65536 or not text:match('^%s*{')then return response(nil,{status=400,message='bounded Fleet seen object required'})end
    local parsed,body=pcall(json.decode,text)
    if not parsed or type(body)~='table'then return response(nil,{status=400,message='invalid Fleet seen JSON'})end
    local ids=body.agent_ids
    if body.all==true then
      if ids~=nil then return response(nil,{status=400,message='seen takes agent_ids or all, not both'})end
      ids={};for i,id in ipairs(host.registry.order)do ids[i]=id end
      for id in pairs(host.registry.source_turns)do if type(id)=='string'and #id<=256 then ids[#ids+1]=id end end
    elseif type(ids)~='table'or #ids==0 or #ids>1024 then
      return response(nil,{status=400,message='seen needs agent_ids (1..1024) or all=true'})
    end
    local seen={}
    for _,id in ipairs(ids)do
      if type(id)~='string'or #id>256 then return response(nil,{status=400,message='agent_ids are strings'})end
    end
    for _,id in ipairs(ids)do if host.registry:seen(id)then seen[#seen+1]=id end end
    return response({seen=#seen>0 and seen or json.array})
  end,'mark Fleet agents read: {agent_ids=[...]} or {all=true} -> {seen=[ids that were unread]}')
  -- Take ended agents out of the roster and out of the saved session
  -- (lua/bmux/fleetremove.lua). Asking twice is harmless, so it is not
  -- sequence-checked; the check that nothing runs is made here, at the time.
  route('POST','/fleet/remove',function(host,req)
    local text=req.body or ''
    if #text>65536 or not text:match('^%s*{')then return response(nil,{status=400,message='bounded Fleet remove object required'})end
    local parsed,body=pcall(json.decode,text)
    if not parsed or type(body)~='table'then return response(nil,{status=400,message='invalid Fleet remove JSON'})end
    local ids=body.agent_ids
    if body.stopped==true then
      if ids~=nil then return response(nil,{status=400,message='remove takes agent_ids or stopped, not both'})end
    elseif type(ids)~='table'or #ids==0 or #ids>1024 then
      return response(nil,{status=400,message='remove needs agent_ids (1..1024) or stopped=true'})
    end
    for _,id in ipairs(ids or {})do
      if type(id)~='string'or #id>256 then return response(nil,{status=400,message='agent_ids are strings'})end
    end
    local journal=control.journal
    if journal and journal.recovering then return response(nil,{status=409,message='Layout edits are paused during checkpoint recovery'})end
    local result,why=require('bmux.fleetremove').remove(host,control.layout,ids)
    -- saved at once: a server that dies now must not bring the rows back
    if result and journal and not journal:flush()then
      result.unsaved=tostring(journal.error or 'the session is not being saved'):sub(1,512)
    end
    return response(result,why)
  end,'remove ended Fleet agents, their panes and their saved rows: {agent_ids=[...]} or {stopped=true} -> {removed=[ids], kept=[{agent_id, error}], unsaved?}; a running agent is always kept')
  -- An agent running in a process of its own with no pane here (Studio's
  -- embedded agent view, BMUX-162) joins this Fleet as an attached agent:
  -- the pane socket's attach/sync/detach (lua/manualfleet.lua), keyed by its
  -- lease. A scoped serve token may not add agents to the roster.
  local DIRECT={{'attach','attach'},{'attach/sync','sync'},{'attach/detach','detach'}}
  for _,pair in ipairs(DIRECT)do
    local name,verb=pair[1],pair[2]
    control.route('POST','/fleet/'..name,function(req)
      local panes=control.panes
      if not panes or not panes.service then return response(nil,{status=503,message='Fleet attachments unavailable'})end
      if req.scope~=nil then return response(nil,{status=403,message='a scoped token cannot attach an agent'})end
      if req.query and req.query~=''then return response(nil,{status=400,message='Fleet query parameters unsupported'})end
      if #(req.body or '')>4*65536+4096 then return response(nil,{status=413,message='attachment sync too large'})end
      return panes.service:handle_direct(req,verb)
    end,name=='attach'and 'join this Fleet as an attached agent with no pane: {name, cwd?, pid?} -> 201 {agent_id, generation, lease}'
      or name=='attach/sync'and 'an attached agent\'s agent-control frames in and out, and its heartbeat: {agent_id, lease, seq?, frames} -> {frames}; a repeat of the last seq gets that answer again'
      or 'an attached agent leaves the roster: {agent_id, lease}')
  end
  -- Fleet diff, commit, push and pr (BMUX-158, lua/fleetops.lua): run by the
  -- server against the agent's own cwd, off the loop; the op is polled. A
  -- scoped serve token (BMUX-217) may diff but never commit, push or open a PR.
  route('POST','/fleet/ops',function(host,req)
    local text=req.body or ''
    if #text>65536 or not text:match('^%s*{')then return response(nil,{status=400,message='bounded Fleet action object required'})end
    local parsed,body=pcall(json.decode,text)
    if not parsed then return response(nil,{status=400,message='invalid Fleet action JSON'})end
    local op,status,message=require('fleetops').start(host.registry,body,{scoped=req.scope~=nil})
    if not op then return response(nil,{status=status,message=message})end
    host:_changed()
    return response({accepted=true,op=require('fleetops').view(op)},nil,202)
  end,'diff, commit, push or open a pull request in a Fleet agent\'s working directory: {agent_id, generation, action=diff|commit|push|pr, message?, title?, remote?, mode?, confirm?} -> 202 {op}')
  route('GET','/fleet/ops/([%w_]+)',function(host,req,id)
    local op=require('fleetops').get(id)
    if not op then return response(nil,{status=404,message='unknown Fleet operation'})end
    return response({op=require('fleetops').view(op)})
  end,'a Fleet diff, commit, push or pr operation: its state and result')
end
return M
