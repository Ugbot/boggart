-- Copy a complete bounded Fleet publication before changing presentation.
local json=require 'json';local States=require('fleet').ATTENTION;local Ask=require 'askdiff';local M={};local MAX=9007199254740991
local function need(ok,why)if not ok then error(why,0)end end
local function int(n,min)return type(n)=='number'and n%1==0 and n>=(min or 1)and n<=MAX end
local function object(t)need(type(t)=='table'and getmetatable(t)==nil,'plain object required');return t end
local function text(s,n,empty)
  need(type(s)=='string'and #s<=n and (empty or #s>0)and not s:find('[%z\1-\31\127]')and utf8.len(s)~=nil,'invalid Fleet text');return s
end
local function identity(v)if type(v)=='number'then need(int(v),'invalid Fleet identity');return v end;return text(v,256)end
local function host(v)text(v,128);need(v:match('^[%w_-]+$'),'invalid host identity');return v end
local function array(t)
  if t==json.array then return {}end
  object(t);need(#t<=1024,'Fleet record limit exceeded');local count=0
  for k in pairs(t)do need(int(k)and k<=#t,'invalid Fleet array index');count=count+1 end
  need(count==#t,'sparse Fleet array');return t
end
local caps={'stop','prompt','interrupt','approve'}
local function record(r)
  object(r);need(int(r.generation),'invalid runtime generation')
  local out={id=identity(r.id),generation=r.generation,provider=text(r.provider,128),name=text(r.name,256),
    state=text(r.state,128),activity=text(r.activity,256,true),capabilities={}}
  for _,k in ipairs{'cwd','model','error'}do if r[k]~=nil then out[k]=text(r[k],k=='cwd'and 4096 or 1024,true)end end
  for _,k in ipairs{'pid','exit_status','term_signal','bytes','session_id','input_revision','draft_bytes','worker_incarnation'}do
    if r[k]~=nil then need(int(r[k],k=='exit_status'and -1 or 0),'invalid Fleet number');out[k]=r[k]end
  end
  -- the pane's OSC title, bell/notification counts and last notification (BMUX-318)
  if r.title~=nil then out.title=text(r.title,256,true)end
  for _,k in ipairs{'bells','notifications'}do if r[k]~=nil then need(int(r[k],0),'invalid Fleet signal count');out[k]=r[k]end end
  if r.notification~=nil then
    local n=object(r.notification);out.notification={}
    if n.title~=nil then out.notification.title=text(n.title,256,true)end
    if n.body~=nil then out.notification.body=text(n.body,1024,true)end
  end
  if r.attention~=nil then need(type(r.attention)=='boolean','invalid Fleet attention');out.attention=r.attention end
  -- idle, running, needs_you, unread or error (BMUX-41)
  if r.attention_state~=nil then need(States[r.attention_state],'invalid Fleet attention state');out.attention_state=r.attention_state end
  -- a worker's transcript tail (BMUX-57)
  if r.tail~=nil then
    local t=array(r.tail);need(#t<=8,'Fleet tail limit exceeded');out.tail={}
    for i,line in ipairs(t)do out.tail[i]=text(line,256,true)end
  end
  if r.cost_usd~=nil then
    need(type(r.cost_usd)=='number'and r.cost_usd==r.cost_usd and r.cost_usd>=0 and r.cost_usd<1e9,'invalid Fleet cost');out.cost_usd=r.cost_usd
  end
  -- the git state of the agent's cwd (BMUX-44); absent outside a repository
  if r.git~=nil then
    local g=object(r.git);out.git={}
    if g.branch~=nil then out.git.branch=text(g.branch,256)end
    for _,k in ipairs{'detached','dirty'}do if g[k]~=nil then need(type(g[k])=='boolean','invalid Fleet git state');out.git[k]=g[k]end end
    for _,k in ipairs{'files','added','removed','ahead','behind'}do need(int(g[k],0),'invalid Fleet git count');out.git[k]=g[k]end
  end
  if r.discovered~=nil then need(r.discovered==true,'invalid discovered flag');out.discovered=true end
  if r.parent~=nil then out.parent=identity(r.parent);need(out.parent~=out.id,'self-parented Fleet record')end
  -- a structured foreign agent (BMUX-182) executes through the server's
  -- adapter, not a terminal; its provider session is the provider's string id
  if r.structured~=nil then need(r.structured==true,'invalid structured flag');out.structured=true end
  if r.provider_session~=nil then out.provider_session=text(r.provider_session,256)end
  -- the OS jail a launched agent runs in (BSWARM-36)
  if r.sandbox~=nil then local v=object(r.sandbox);out.sandbox={mode=text(v.mode,32),network=text(v.network,32)}end
  -- the one roster (BMUX-161): source, thread and the parent's thread
  if r.source~=nil then out.source=text(r.source,64)end
  if r.thread_id~=nil then out.thread_id=text(r.thread_id,256)end
  if r.parent_id~=nil then out.parent_id=text(r.parent_id,256)end
  if r.terminal_id~=nil or r.terminal_generation~=nil then
    out.terminal_id=host(r.terminal_id);need(int(r.terminal_generation),'invalid terminal generation');out.terminal_generation=r.terminal_generation
  end
  object(r.capabilities)
  for _,k in ipairs(caps)do
    need(r.capabilities[k]==nil or type(r.capabilities[k])=='boolean','invalid Fleet capability')
    out.capabilities[k]=r.capabilities[k]==true
    need(not out.capabilities[k]or out.terminal_id or out.structured,'capability has no execution reference')
  end
  -- a saved agent a restart brought back (BMUX-335): resumable under its id,
  -- which only an agent with no process can be
  need(r.capabilities.resume==nil or type(r.capabilities.resume)=='boolean','invalid Fleet capability')
  if r.capabilities.resume==true then
    need(out.state=='exited'or out.state=='failed'or out.state=='stopped','a running agent cannot be resumed')
    out.capabilities.resume=true
  end
  -- a stopped thread's row (BSWARM-45): what it waits on and since when
  if r.wait~=nil then
    local v=object(r.wait);out.wait={kind=text(v.kind,32)}
    if v.since~=nil then need(int(v.since,0),'invalid Fleet wait');out.wait.since=v.since end
    if v.reason~=nil then out.wait.reason=text(v.reason,64)end
  end
  need(r.capabilities.remove==nil or type(r.capabilities.remove)=='boolean','invalid Fleet capability')
  if r.capabilities.remove==true then
    need(out.state=='exited'or out.state=='failed'or out.state=='stopped','a running agent cannot be removed')
    out.capabilities.remove=true
  end
  if r.request~=nil then
    local v=object(r.request);need(v.kind=='approval','unsupported Fleet request')
    out.request={id=text(v.id,128),kind=v.kind,name=text(v.name,256,true),summary=text(v.summary,2048,true)}
    -- the hunk or command it asks about, a bounded preview (BMUX-157)
    if v.diff~=nil then need(Ask.valid(v.diff,Ask.PREVIEW),'invalid Fleet approval diff');out.request.diff=v.diff end
    if v.input_preview~=nil then need(Ask.valid_input(v.input_preview),'invalid Fleet approval input');out.request.input_preview=v.input_preview end
  end
  if r.control_result~=nil then
    local v=object(r.control_result);need(type(v.accepted)=='boolean','invalid control result')
    out.control_result={id=text(v.id,128),accepted=v.accepted}
    if v.error~=nil then out.control_result.error=text(v.error,1024,true)end
  end
  need(not out.capabilities.prompt or out.input_revision~=nil,'prompt capability has no input revision')
  need(not out.capabilities.approve or out.request,'approval capability has no request')
  if out.state=='exited'or out.state=='failed'or out.state=='stopped'then
    for _,k in ipairs(caps)do need(not out.capabilities[k],'ended runtime advertises execution')end
  end
  return out
end
local function validate(input)
  object(input);need(input.v==1 and int(input.revision,0),'invalid Fleet version/revision')
  local out={v=1,host_id=host(input.host_id),revision=input.revision,agents={}};local ids={}
  for i,r in ipairs(array(input.agents))do
    local copy=record(r);need(not ids[copy.id],'duplicate Fleet identity');ids[copy.id]=copy;out.agents[i]=copy
  end
  for _,r in ipairs(out.agents)do
    local parent=r.parent;local seen={[r.id]=true};local depth=0
    while parent and ids[parent]do
      need(not seen[parent]and depth<32,'cyclic/deep Fleet parent chain');seen[parent]=true;depth=depth+1;parent=ids[parent].parent
    end
  end
  return out,ids
end
function M.validate(input)
  local ok,snapshot,ids=pcall(validate,input)
  if not ok then return nil,{kind='protocol',message='Invalid Fleet snapshot: '..tostring(snapshot)}end
  return snapshot,ids
end
return M
