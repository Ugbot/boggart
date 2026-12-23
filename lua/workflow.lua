-- Versioned ordinary Lua workflows. Host registry/handles never enter source environments.
local M = {}
local evidence=require("evidence")
local invoke, context, capability = require('invoke'), require('context'), require('capability')
local tools = require('tools')
local registry, active, serial = {}, {}, 0
local current=setmetatable({}, {__mode='k'})
local function copy(v, seen)
  if type(v)~='table' or getmetatable(v) then return v end
  seen=seen or {}; if seen[v] then return seen[v] end
  local t={}; seen[v]=t; for k,x in pairs(v) do t[k]=copy(x,seen) end; return t
end
function M.current() return copy(current[coroutine.running()]) end
-- Wall-clock deadlines read this; tests replace it to move time without waiting.
M.clock=os.time
function M.inherit(co) current[co]=M.current() end
local function err(code) return {code=code,message=code,retryable=false} end
local function text(v) return type(v)=='string' and #v>0 end
-- SHA-256 (FIPS 180-4), operating on the exact supplied source bytes.
local K={0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2}
local function rotr(x,n) return ((x>>n)|(x<<(32-n)))&0xffffffff end
function M.hash(source)
  assert(type(source)=='string','source must be a string')
  local len=#source
  source=source..'\128'..string.rep('\0',(55-len)%64)..string.pack('>I8',len*8)
  local h={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}
  for offset=1,#source,64 do
    local w={}
    for i=1,16 do w[i]=string.unpack('>I4',source,offset+(i-1)*4) end
    for i=17,64 do
      local x,y=w[i-15],w[i-2]
      w[i]=(w[i-16]+(rotr(x,7)~rotr(x,18)~(x>>3))+w[i-7]+(rotr(y,17)~rotr(y,19)~(y>>10)))&0xffffffff
    end
    local a,b,c,d,e,f,g,j=table.unpack(h)
    for i=1,64 do
      local t1=(j+(rotr(e,6)~rotr(e,11)~rotr(e,25))+((e&f)~((~e)&g))+K[i]+w[i])&0xffffffff
      local t2=((rotr(a,2)~rotr(a,13)~rotr(a,22))+((a&b)~(a&c)~(b&c)))&0xffffffff
      j,g,f,e,d,c,b,a=g,f,e,(d+t1)&0xffffffff,c,b,a,(t1+t2)&0xffffffff
    end
    for i,v in ipairs({a,b,c,d,e,f,g,j}) do h[i]=(h[i]+v)&0xffffffff end
  end
  local out={};for i,v in ipairs(h) do out[i]=string.format('%08x',v) end
  return table.concat(out)
end
local function identity(d)
  return {id=d.id,version=d.version,source_kind=d.source and 'lua_source' or 'trusted_host',
    source_hash=d.source and M.hash(d.source) or nil,hash_algorithm=d.source and 'sha256' or nil,
    capabilities=copy(d.capabilities),workflows=copy(d.workflows),metadata=copy(d.metadata),durable=d.durable}
end
local function bindings(values)
  assert(values==nil or type(values)=='table','context must be a table')
  local result={}
  for key,value in pairs(values or {}) do
    if type(value)=='table' and type(value.resolve)=='function' then
      -- Pin the implementation/configuration; opaque concrete values retain identity.
      local provider={};for k,v in pairs(value) do provider[k]=v end
      result[key]=provider
    else result[key]=value end
  end
  return result
end
-- Which tier of the ladder (lua/ladder.lua) a capability call is: code, jev (a typed
-- judgement) or llm (a model turn). By declaration (set_tier -- harden.propose
-- declares residual model decisions), else by id: model.* is llm, jev.* and
-- judge.* are jev, everything else is code. Recorded on every invocation so a run
-- says how much of it needed a model, which is what harden reads.
local tier_of_cap={}
function M.set_tier(id,tier)
  if not text(id) or (tier~='code' and tier~='jev' and tier~='llm') then return nil,err('workflow_invalid') end
  tier_of_cap[id]=tier;return true
end
function M.tier_of(id)
  if tier_of_cap[id] then return tier_of_cap[id] end
  if type(id)~='string' then return 'code' end
  if id:match('^model[%.:_]') then return 'llm' end
  if id:match('^jev[%.:_]') or id:match('^judge[%.:_]') then return 'jev' end
  return 'code'
end
function M.register(d)
  if type(d)~='table' or getmetatable(d)~=nil or not text(d.id) or not text(d.version) then return nil,err('workflow_invalid') end
  if registry[d.id] and registry[d.id][d.version] then return nil,err('workflow_version_exists') end
  if d.durable~=nil and (d.durable~='replay-v1' or type(d.source)~='string') then return nil,err('workflow_non_resumable') end
  if d.source~=nil then
    if type(d.source)=="string" and #d.source>1024*1024 then return nil,err("workflow_source_too_large") end
    if d.source_hash~=nil and (type(d.source)~='string' or d.source_hash~=M.hash(d.source)) then return nil,err('workflow_source_hash_mismatch') end
    if type(d.source)~='string' or d.run~=nil or d.verify~=nil or d.defaults~=nil then return nil,err('workflow_source_conflict') end
    if not load(d.source,'@workflow:'..d.id..':'..d.version,'t',{}) then return nil,err('workflow_source_invalid') end
  elseif type(d.run)~='function' or (d.verify~=nil and type(d.verify)~='function') then return nil,err('workflow_invalid') end
  for _,field in ipairs({'capabilities','workflows'}) do
    if d[field]~=nil and (type(d[field])~='table' or getmetatable(d[field])~=nil) then return nil,err('workflow_invalid') end
    for k,v in pairs(d[field] or {}) do if not text(k) or not text(v) then return nil,err('workflow_invalid') end end
  end
  local function plain(v,seen)
    if type(v)~='table' then return v end
    seen=seen or {};if seen[v] then return seen[v] end
    local out={};seen[v]=out;for k,x in next,v do out[k]=plain(x,seen) end;return out
  end
  local saved=copy(d);saved.metadata=plain(d.metadata);saved.defaults=bindings(d.defaults);saved.capabilities=saved.capabilities or {};saved.workflows=saved.workflows or {}
  registry[d.id]=registry[d.id] or {};registry[d.id][d.version]=saved
  if d.inactive~=true then active[d.id]=active[d.id] or d.version end
  return identity(saved)
end
function M.activate(id,version)
  if not (registry[id] and registry[id][version]) then return nil,err('workflow_not_found') end
  active[id]=version;return true
end
-- No version is current: start(id) without an explicit version is refused.
-- Registered versions stay, so runs that hold one and starts that name one
-- still work (a disabled pack, lua/extensions/loader.lua).
function M.deactivate(id) active[id]=nil;return true end
function M.resolve(id,version)
  local d=registry[id] and registry[id][version]
  if not d then return nil,err('workflow_not_found') end
  return identity(d)
end
local function segment(s) return #s..':'..s end
-- Process-wide terminal observers (the learning runtime, lua/learning/runtime.lua).
-- Unlike options.on_terminal they see every run without the starter opting in;
-- each gets its own copy and a failing observer never changes the run.
local observers={}
function M.observe(fn)
  assert(type(fn)=='function','workflow_observer_invalid')
  local key={}
  observers[#observers+1]={key=key,fn=fn}
  return function()
    for i,o in ipairs(observers) do if o.key==key then table.remove(observers,i);return true end end
    return false
  end
end
function M.start(id, options)
  options=options or {}
  if type(options)~='table' then return nil,err('workflow_invalid') end
  -- Instruction quanta bound CPU, not time: a run parked on a wait burns no
  -- instructions, so only a wall-clock deadline bounds it (BSWARM-93).
  local deadline_s=options.deadline_s
  if deadline_s~=nil and (type(deadline_s)~='number' or deadline_s~=deadline_s or deadline_s<=0 or deadline_s==math.huge) then return nil,err('workflow_invalid_deadline') end
  if options.clock~=nil and type(options.clock)~='function' then return nil,err('workflow_invalid_deadline') end
  local clock=options.clock or function() return require('limits').now_ms()/1000 end
  local deadline_at=deadline_s and clock()+deadline_s
  local root=registry[id] and registry[id][options.version or active[id]]
  if not root then return nil,err('workflow_not_found') end
  local definitions, manifest={}, {workflows={},capabilities={},providers={injected={},occurrences={}}}
  local function pin(d)
    local key=segment(d.id)..segment(d.version)
    if definitions[key] then return end
    definitions[key]=d;manifest.workflows[key]=identity(d)
    for cap,version in pairs(d.capabilities) do
      local found=capability.resolve(cap,version)
      if not found then error(err('capability_not_found'),0) end
      if root.durable and (type(found.revision)~='string' or found.revision=='') then error(err('dependency_revision_required'),0) end
      manifest.capabilities[segment(cap)..segment(version)]=root.durable and require('runstore').identity(found) or {id=cap,version=version}
    end
    for child,version in pairs(d.workflows) do
      local nested=registry[child] and registry[child][version]
      if not nested then error(err('workflow_dependency_missing'),0) end
      pin(nested)
    end
  end
  local ok,why=pcall(pin,root);if not ok then return nil,why end
  local inherited=invoke.correlation()
  local scope=(inherited and inherited.scope) or options.scope or require('project').current()
  if inherited.scope and options.scope and options.scope~=scope then return nil,err('retention_scope_mismatch') end
  local authority=invoke.context({policy=options.policy},options.authority)
  local injected=bindings(options.context)
  local source_revisions=copy(options.source_revisions)
  for key,value in pairs(injected) do
    if type(value)=='function' or type(value)=='table' and type(value.resolve)=='function' then
      manifest.providers.injected[key]={kind='trusted_host',revision=type(value)=='table' and value.revision or nil}
    end
  end
  local recovery=options._durable_resume
  if recovery and not root.durable then return nil,err('workflow_non_resumable') end
  local wall=options.wall_clock
  if wall~=nil and (type(wall)~='number' or wall~=wall or wall<=0 or wall==math.huge) then return nil,err('workflow_invalid_budget') end
  local deadline=wall and M.clock()+wall
  local durable,run_package
  if root.durable then
    local ok,result=pcall(function()
      local rs=require('runstore')
      local sources={}
      for _,d in pairs(definitions) do
        if d.durable~='replay-v1' or not d.source then error(err('workflow_non_resumable'),0) end
        sources[#sources+1]={id=d.id,version=d.version,source=d.source,source_hash=M.hash(d.source),durable=d.durable,capabilities=d.capabilities,workflows=d.workflows}
      end
      table.sort(sources,function(a,b)return a.id..'@'..a.version<b.id..'@'..b.version end)
      if not options.authority then error(err('current_authority_required'),0) end
      injected=rs.snapshot(injected)
      local package={scope=scope,runtime=rs.runtime(),root=root.id,version=root.version,sources=sources,context=injected,source_revisions=source_revisions,
        capabilities=manifest.capabilities,instructions=options.instructions or tools.LIMITS.instructions,restrictions=invoke.durable_restrictions(authority),
        deadline=deadline}
      if recovery then
        for _,field in ipairs({'sources','capabilities'}) do
          local _,old=rs.snapshot(recovery.package[field]);local _,now=rs.snapshot(package[field])
          if old~=now then error(err('dependency_changed'),0) end
        end
        package=recovery.package
      end
      -- The deadline is the run's, fixed at its first start: a resume never extends it.
      deadline=package.deadline
      return package
    end)
    if not ok then return nil,type(result)=='table' and result or err('workflow_non_resumable') end
    run_package=result
  end
  if root.source and (not sys.memcapable or not sys.memcapable()) then return nil,err("workflow_allocator_unavailable") end
  serial=serial+1
  local state={id=recovery and recovery.id or evidence.id('workflow-run'),workflow=identity(root),manifest=manifest,status='created',
    steps={},invocations={},resolutions={},verified=false,learning=copy(options.learning)}
  local capture_failures=evidence.status().failures
  local run_span=evidence.begin("workflow",{run_id=state.id,scope=scope,parent_id=inherited.parent_id or inherited.step_id,correlation_id=state.id},{workflow=state.workflow,manifest=manifest,context=injected,source_revisions=source_revisions})
  if not run_span.event_id and run_span.error~='evidence_disabled' and evidence.status().failure_policy=='stop' then return nil,err('evidence_unavailable') end
  local scope_ok=pcall(function()evidence.assert_scope(scope);evidence.assert_run(state.id)end)
  if not scope_ok then return nil,err('retention_scope_unavailable') end
  -- A host's note of the run id, taken before any source runs. It is only a
  -- note: failing to take it must not stop the run.
  if options.on_start then pcall(options.on_start,state.id) end
  if run_package then
    local ok,value=pcall(require('runstore').open_run,state.id,run_package,authority,recovery)
    if not ok then return nil,type(value)=='table' and value or err('runstore_unavailable') end
    durable=value
  end
  local safe=tools.tool_env().coroutine
  local fatal, cancelled, budget_failed, deadline_failed, ticks=nil,false,false,false,0
  -- The journal charges executed instructions against the run's cumulative budget.
  if durable then durable.ticks=function() return ticks end end
  local deadline_hit=false
  -- Sticky like the budget: source that catches the error meets it again.
  local function overdue()
    if deadline_hit then return true end
    if deadline_at and clock()>=deadline_at then deadline_hit=true end
    return deadline_hit
  end
  local budget=options.instructions or tools.LIMITS.instructions
  if type(budget)~='number' or budget~=budget or budget<1 or budget==math.huge then return nil,err('workflow_invalid_budget') end
  local function mark(status,e)
    if not fatal or status=='uncertain' then fatal={status=status,error=copy(e or err('workflow_'..status))} end
  end
  if durable then durable.on_error=function(why) mark(why.code=='reconciliation_uncertain' and 'uncertain' or 'failed',why) end end
  local function guard()
    if cancelled then error(err('workflow_cancelled'),0) end
    if overdue() then error(err('workflow_deadline'),0) end
    ticks=ticks+1000
    if ticks>budget then budget_failed=true;error(err('workflow_budget'),0) end
    if deadline and M.clock()>=deadline then
      deadline_failed=true;mark('failed',err('workflow_deadline'));error(err('workflow_deadline'),0)
    end
  end
  local execute
  execute=function(d,values,path)
    if durable then values=require('runstore').snapshot(values) end
    local thread=coroutine.running();local previous=current[thread]
    current[thread]={run_id=state.id,scope=scope,workflow_id=d.id,version=d.version,step_id=path,attempt=1}
    local spec=d
    if d.source then
      local env=tools.tool_env()
      local function unversioned()
        mark('failed',err('workflow_unversioned_effect'))
        error(err('workflow_unversioned_effect'),0)
      end
      -- Generated tool mediation alone does not pin its mutable legacy registry.
      -- All workflow-source effects must use declared versioned ctx:call adapters.
      for name in pairs(env.sys) do env.sys[name]=unversioned end
      env.tools={call=unversioned,names=unversioned,search=unversioned,describe=unversioned}
      for name in pairs(env.gold.fs) do env.gold.fs[name]=unversioned end
      env.events={notify=unversioned}
      env.os.getenv=unversioned
      if durable then
        require('runstore').environment(env,function()
          mark('failed',err('workflow_nondeterministic'));error(err('workflow_nondeterministic'),0)
        end)
      end
      spec=tools.protected_source(assert(load(d.source,'@workflow:'..d.id..':'..d.version,'t',env)))
      if type(spec)=='function' then spec={run=spec} end
      if type(spec)~='table' or type(spec.run)~='function' or (spec.verify~=nil and type(spec.verify)~='function') then error(err('workflow_source_contract'),0) end
    end
    local defaults=bindings(spec.defaults)
    if durable then defaults=require('runstore').snapshot(defaults) end
    local occurrence={workflow_id=d.id,version=d.version,injected={},defaults={}}
    manifest.providers.occurrences[path]=occurrence
    local function describe_providers(map,out,source_kind,source_hash)
      for key,value in pairs(map) do
        if type(value)=='function' or type(value)=='table' and type(value.resolve)=='function' then
          out[key]={kind=source_kind,revision=type(value)=='table' and value.revision or nil,source_hash=source_hash}
        end
      end
    end
    describe_providers(values,occurrence.injected,'trusted_host')
    local selected_defaults={};for key,value in pairs(defaults) do if values[key]==nil then selected_defaults[key]=value end end
    describe_providers(selected_defaults,occurrence.defaults,d.source and 'lua_source' or 'trusted_host',d.source and M.hash(d.source) or nil)
    local resolver=context.new(values,defaults,authority,{run_id=state.id,
      capabilities=d.capabilities,source_revisions=source_revisions,admit=options.admit})
    local thread_serial=0
    local frames=setmetatable({}, {__mode='k'})
    local function frame()
      local co=coroutine.running()
      if not frames[co] then
        thread_serial=thread_serial+1
        local inherited=current[co];local parent=inherited and inherited.run_id==state.id and inherited.step_id or path
        frames[co]={path=parent..'/thread#'..thread_serial,counts={}}
        evidence.append{run_id=state.id,step_id=frames[co].path,parent_id=parent,kind="workflow.thread",payload={observation="entered_context"}}
      end
      return frames[co]
    end
    local ctx={}
    local durable_depth=0
    local function correlate()
      local f=frame()
      current[coroutine.running()]={run_id=state.id,scope=scope,workflow_id=d.id,version=d.version,step_id=f.path,attempt=1,attempt_id="1"}
      return M.current()
    end
    local function alive()
      if options.admit then local allowed,why=options.admit();if allowed~=true then mark('denied',why);error(why or err('workflow_admission_denied'),0)end end
      if state.status~='running' then error(err('workflow_not_running'),0) end
      if cancelled then error(err('workflow_cancelled'),0) end
      if overdue() then error(err('workflow_deadline'),0) end
      if not pcall(evidence.assert_run,state.id) then mark('failed',err('retention_scope_unavailable'));error(err('retention_scope_unavailable'),0) end
      if durable then durable:check() end
      if budget_failed then error(err('workflow_budget'),0) end
      if deadline and (deadline_failed or M.clock()>=deadline) then
        deadline_failed=true;mark('failed',err('workflow_deadline'));error(err('workflow_deadline'),0)
      end
    end
    -- A step attempt that failed for an ordinary reason may run again or be
    -- compensated. Run-level stops (budget, deadline, cancellation, lost
    -- ownership, nondeterminism) and uncertain or denied effects never are:
    -- repeating an effect whose outcome is unknown could do it twice.
    local final_codes={workflow_budget=true,workflow_deadline=true,workflow_cancelled=true,workflow_not_running=true,
      workflow_nondeterministic=true,durable_step_required=true,capability_unpinned=true,retention_scope_unavailable=true,
      workflow_admission_denied=true,workflow_unversioned_effect=true}
    local function ordinary_failure(failure,raised,first_invocation)
      if cancelled or budget_failed or deadline_failed or deadline_hit or (durable and durable.fault) then return false end
      -- An adapter that raised mid-call leaves its record running: whether its
      -- effect happened is unknown, which is the same as uncertain.
      for i=first_invocation or #state.invocations+1,#state.invocations do
        local status=state.invocations[i].status
        if status=='running' or status=='uncertain' then return false end
      end
      if failure and (failure.status~='failed' or final_codes[type(failure.error)=='table' and failure.error.code or '']) then return false end
      if type(raised)=='table' and final_codes[raised.code or ''] then return false end
      return true
    end
    local function step_policy(opts)
      if opts==nil then return 1,nil end
      if type(opts)~='table' or getmetatable(opts) then error(err('workflow_step_invalid'),0) end
      local attempts=1
      if opts.retry~=nil then
        local r=opts.retry
        if type(r)~='table' or getmetatable(r) or math.type(r.attempts)~='integer' or r.attempts<1 or r.attempts>10 then error(err('workflow_step_invalid'),0) end
        attempts=r.attempts
      end
      if opts.compensate~=nil and type(opts.compensate)~='function' then error(err('workflow_step_invalid'),0) end
      return attempts,opts.compensate
    end
    function ctx:resolve(key,request,opts)
      if d.source then tools.restricted_data(request);tools.restricted_data(opts) end
      alive();correlate()
      local req=request
      if req==nil then req={} end
      if type(req)=='table' and getmetatable(req)==nil then
        req=copy(req);req.step_id=frame().path
      end
      local resolution={step_id=frame().path,status='running'}
      state.resolutions[#state.resolutions+1]=resolution
      local value,provenance,failure_provenance
      if durable then
        value,provenance,failure_provenance=durable:resolve({key=key,request=req,step=frame().path},function()return resolver:resolve(key,req)end)
      else value,provenance,failure_provenance=resolver:resolve(key,req) end
      local observed=value==nil and failure_provenance or provenance
      resolution.provenance=copy(observed);resolution.error=value==nil and copy(provenance) or nil
      resolution.status=value==nil and 'failed' or 'succeeded'
      local required=not (opts and opts.required==false)
      if value==nil and required then mark('failed',provenance) end
      local function failures(p)
        if not p then return end
        for _,field in ipairs({'capabilities','cached_capabilities'}) do
          for _,call in ipairs(p[field] or {}) do
            if call.status=='uncertain' or required and call.status~='succeeded' then
              mark(call.status,err('workflow_provider_capability_'..call.status))
            end
          end
        end
        for _,field in ipairs({'dependencies','cached_dependencies'}) do
          for _,child in ipairs(p[field] or {}) do failures(child) end
        end
      end
      failures(observed)
      return value,provenance,failure_provenance
    end
    function ctx:call(cap,args,opts)
      if d.source then tools.restricted_data(args);tools.restricted_data(opts) end
      alive();correlate()
      local record={step_id=frame().path,id=cap,version=d.capabilities[cap],status='running',tier=M.tier_of(cap)}
      state.invocations[#state.invocations+1]=record
      local outcome
      if durable then
        if durable_depth==0 then mark('failed',err('durable_step_required'));error(err('durable_step_required'),0) end
        if not d.capabilities[cap] then error(err('capability_unpinned'),0) end
        outcome=durable:call(cap,d.capabilities[cap],args,frame().path)
      else outcome=resolver:call(cap,args) end
      record.status=outcome.status;record.receipt=copy(outcome.receipt);record.usage=copy(outcome.usage);record.artifacts=copy(outcome.artifacts);record.error=copy(outcome.error)
      if durable and durable.last_reused then record.historical_usage=record.usage;record.usage={};record.reused='resume' end
      if outcome.status=='uncertain' or outcome.status~='succeeded' and not (opts and opts.required==false) then mark(outcome.status,outcome.error) end
      return outcome
    end
    function ctx:step(site,fn,opts)
      alive()
      if not text(site) or type(fn)~='function' then error(err('workflow_step_invalid'),0) end
      local attempts,compensate=step_policy(opts)
      local co=coroutine.running();local parent=frame();local previous_correlation=current[co]
      parent.counts[site]=(parent.counts[site] or 0)+1
      local occurrence=parent.path..'/'..segment(site)..'#'..parent.counts[site]
      if durable then durable:boundary('step.start',opts and {id=occurrence,site=site,attempts=attempts,compensate=compensate~=nil} or {id=occurrence,site=site}) end
      local record={id=occurrence,site=site,parent_id=parent.path,status='running',workflow=identity(d)}
      state.steps[#state.steps+1]=record
      current[co]={run_id=state.id,scope=scope,workflow_id=d.id,version=d.version,step_id=occurrence,attempt=1}
      local span=evidence.begin("step",{run_id=state.id,step_id=occurrence,parent_id=parent.path,correlation_id=occurrence},{site=site,workflow=identity(d)})
      local packed,failed,attempt,before,settled
      repeat
        attempt=(attempt or 0)+1
        if attempt>1 then
          record.attempts=attempt
          -- Journaled so a replay re-walks the same attempts in the same order.
          if durable then durable:boundary('step.retry',{id=occurrence,attempt=attempt}) end
        end
        frames[co]={path=attempt==1 and occurrence or occurrence..'~'..attempt,counts={}}
        before=fatal
        local first_invocation=#state.invocations+1
        durable_depth=durable_depth+1
        packed=table.pack(pcall(fn,ctx))
        durable_depth=durable_depth-1
        failed=not packed[1] or fatal~=before
        settled=not failed or ordinary_failure(fatal~=before and fatal or nil,not packed[1] and packed[2] or nil,first_invocation)
        local again=failed and attempt<attempts and settled
        if again then fatal=before end
      until not again
      evidence.finish(span,{status=failed and "failed" or (fatal and fatal.status or "succeeded"),results=packed[1] and {table.unpack(packed,2,packed.n)} or nil,attempts=attempt})
      frames[co]=parent;current[co]=previous_correlation
      if failed and compensate and settled then
        -- The compensation is an ordinary sibling step, so its calls are gated,
        -- journaled and evidenced like any other. The step's failure stands
        -- whatever the compensation does.
        local failure=fatal~=before and fatal or {status='failed',error=type(packed[2])=='table' and copy(packed[2]) or err('workflow_step_error')}
        local because=copy(failure.error)
        fatal=before
        local compensated=pcall(self.step,self,site..':compensate',function(c) return compensate(c,because) end)
        record.compensation=compensated and fatal==before and 'succeeded' or 'failed'
        fatal=failure
      end
      if not packed[1] then record.status='failed';record.error=err('workflow_step_error');mark('failed',record.error);error(record.error,0) end
      record.status=fatal and fatal.status or 'succeeded'
      if durable then durable:boundary('step.terminal',{id=occurrence,results={n=packed.n-1,table.unpack(packed,2,packed.n)}}) end
      return table.unpack(packed,2,packed.n)
    end
    function ctx:workflow(child,opts)
      alive();opts=opts or {}
      local version=d.workflows[child]
      local nested=version and definitions[segment(child)..segment(version)]
      if not nested then mark('failed',err('workflow_dependency_unpinned'));error(err('workflow_dependency_unpinned'),0) end
      return self:step(opts.site or ('workflow:'..child),function()
        return execute(nested,opts.context and bindings(opts.context) or values,frame().path..'/'..segment(child)..segment(version))
      end)
    end
    function ctx:observe(kind,value,links)
      if d.source then tools.restricted_data(value);tools.restricted_data(links) end
      alive()
      if kind~="branch" and kind~="dataflow" then error(err("workflow_observation_invalid"),0) end
      local e=correlate();e.kind="observation."..kind;e.payload={value=value,links=links,source="explicit_annotation"}
      if durable then return durable:resolve({kind='observe',event=e},function()return evidence.append(e)end) end
      return evidence.append(e)
    end
    function ctx:yield(...) alive();if durable then mark('failed',err('workflow_nondeterministic'));error(err('workflow_nondeterministic'),0) end;return coroutine.yield(...) end
    local result,run_error
    if d.source then result,run_error=tools.protected_source(spec.run,ctx)
    else result,run_error=spec.run(ctx) end
    if d.source then tools.restricted_data(result);tools.restricted_data(run_error) end
    if result==nil and run_error~=nil then mark('failed',err('workflow_returned_error')) end
    alive()
    local verified=false
    if not fatal and spec.verify then
      local verified_result
      if d.source then verified_result=tools.protected_source(spec.verify,ctx,result)
      else verified_result=spec.verify(ctx,result) end
      if verified_result~=true then mark('failed',err('workflow_verification_failed')) else verified=true end
    end
    current[thread]=previous
    return result,verified
  end
  local co=safe.create(function()
    return invoke.with_context(authority,function()
      local previous,mask,count=debug.gethook()
      if durable then
        local hook=require('runstore').source_hook(previous,mask or '',function()
          mark('failed',err('workflow_nondeterministic'));error(err('workflow_nondeterministic'),0)
        end)
        debug.sethook(hook,(mask or '')..'c',count)
      end
      local called=table.pack(pcall(tools.with_count_hook,guard,1000,execute,root,injected,
        segment(root.id)..segment(root.version)))
      if durable then debug.sethook(previous,mask,count) end
      if not called[1] then error(called[2],0) end
      local passed,result,verified=table.unpack(called,2,called.n)
      if budget_failed then error(err('workflow_budget'),0) end
      if deadline_hit then error(err('workflow_deadline'),0) end
      if not passed then error(err('workflow_runtime_error'),0) end
      return result,verified
    end)
  end)
  if root.source then tools.restrict_coroutine(co) end
  local handle={}
  local finalized=false
  local timer
  local expire_if_due,arm
  local function disarm()
    if timer then local t=timer;timer=nil;pcall(function()local uv=require('uv');uv.timer_stop(t);uv.close(t)end) end
  end
  local function finish_run()
    if finalized then return end;finalized=true
    disarm()
    if durable then
      local ok,why=pcall(durable.finish,durable,state.status)
      if not ok then state.status='failed';state.error=type(why)=='table' and why or err('runstore_unavailable');state.verified=false end
    end
    local event,why=evidence.finish(run_span,{status=state.status,result=state.result,error=state.error,verified=state.verified,manifest=state.manifest,effects_incomplete=state.effects_incomplete})
    state.evidence={terminal_event_id=event,coverage=run_span.event_id and event and evidence.status().failures==capture_failures and "observed" or "incomplete",error=why or run_span.error}
    if state.evidence.coverage~='observed' then state.verified=false end
    if options.on_terminal then
      local ok,value,why=pcall(options.on_terminal,copy(state))
      state.monitoring=ok and (value or {error=why}) or {error={code='terminal_observer_failed'}}
    end
    if #observers>0 then
      local info={scope=scope,nested=inherited.run_id~=nil and inherited.run_id~=state.id}
      for _,o in ipairs({table.unpack(observers)}) do pcall(o.fn,copy(state),info) end
    end
  end
  function handle:snapshot()
    expire_if_due()
    if not pcall(function()evidence.assert_scope(scope);evidence.assert_run(state.id)end) then
      return {id=state.id,status='failed',verified=false,error=err('retention_scope_unavailable')}
    end
    return copy(state)
  end
  function handle:resume(...)
    if state.status~='created' and state.status~='suspended' then return self:snapshot() end
    if expire_if_due() then return self:snapshot() end
    local allowed=pcall(evidence.assert_run,state.id)
    if not allowed then
      state.status='failed';state.error=err('retention_scope_unavailable');state.verified=false;state.result=nil
      state.steps={};state.invocations={};state.resolutions={};current[co]=nil
      finish_run()
      return self:snapshot()
    end
    state.status='running'
    local result=table.pack(safe.resume(co,...))
    if cancelled then current[co]=nil;return self:snapshot() end
    if deadline_hit and not (fatal and fatal.status=='uncertain') then
      -- The deadline outranks the generic failures it caused on its way out
      -- (a step reports workflow_step_error), but never hides uncertainty.
      state.status='deadline';state.error=err('workflow_deadline');state.verified=false
    elseif not result[1] then
      state.status=fatal and fatal.status or 'failed';state.error=fatal and fatal.error or err(deadline_failed and 'workflow_deadline' or budget_failed and 'workflow_budget' or 'workflow_runtime_error')
    elseif coroutine.status(co)=='dead' then
      state.status=fatal and fatal.status or 'succeeded';state.error=fatal and fatal.error
      state.result=result[2];state.verified=state.status=='succeeded' and result[3]==true
    else state.status='suspended';arm();return self:snapshot(),table.unpack(result,2,result.n) end
    current[co]=nil
    for _,records in ipairs({state.resolutions,state.invocations}) do
      for _,record in ipairs(records) do
        if record.status=='running' then
          record.status='incomplete';state.effects_incomplete=true;state.verified=false
          if state.status=='succeeded' then state.status='uncertain';state.error=err('workflow_incomplete_effect') end
        end
      end
    end
    for _,record in ipairs(state.steps) do if record.status=='running' then record.status=state.status end end
    finish_run()
    return self:snapshot()
  end
  local function stop(status)
    if state.status=='created' or state.status=='suspended' or state.status=='running' then
      if coroutine.status(co)=="suspended" then pcall(safe.close,co) end
      cancelled=true;state.status=status;state.error=err('workflow_'..status);state.verified=false
      for _,record in ipairs(state.steps) do if record.status=='running' then record.status=status end end
      for _,record in ipairs(state.resolutions) do if record.status=='running' then record.status='incomplete';state.effects_incomplete=true end end
      for _,record in ipairs(state.invocations) do if record.status=='running' then record.status='incomplete';state.effects_incomplete=true end end
      finish_run()
    end
  end
  -- A parked run is stopped when its deadline passes, not when someone next
  -- resumes it: nobody may ever resume it. Lazily on snapshot/resume, and by a
  -- timer when the event loop runs. Unreferenced, so a parked run alone does
  -- not keep the process alive.
  expire_if_due=function()
    if (state.status=='created' or state.status=='suspended') and overdue() then stop('deadline');return true end
  end
  arm=function()
    if timer or not deadline_at or options.clock then return end
    local ok,uv=pcall(require,'uv')
    if not ok or type(uv)~='table' or not uv.new_timer then return end
    pcall(function()
      if uv.update_time then uv.update_time() end
      local t=uv.new_timer();timer=t
      local function start_timer()
        uv.timer_start(t,math.max(1,math.ceil((deadline_at-clock())*1000)),0,function()
          if timer~=t then return end
          if not expire_if_due() and state.status=='suspended' then start_timer() end
        end)
      end
      start_timer();if uv.unref then uv.unref(t) end
    end)
  end
  function handle:cancel()
    stop('cancelled')
    return self:snapshot()
  end
  if options.defer~=true then handle:resume() end
  return handle
end
-- SHA-256 in C (src/lhash.c, BOG-14): the same digest, ~100x faster. The Lua
-- function above stays as the fallback and the oracle in tests/hash_c.lua.
M.lua_hash = M.hash
do
  local okc, c = pcall(require, "hash_c")
  if okc and type(c) == "table" and c.sha256 then
    M.hash = function(source)
      assert(type(source) == 'string', 'source must be a string')
      return c.sha256(source)
    end
  end
end
return M
