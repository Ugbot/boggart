-- Production host qualification for a learned workflow candidate.
--
-- learning.evaluate runs a candidate in an isolated interpreter with mock
-- adapters, so its report says nothing about whether the shipped workflow
-- runtime and the capability adapters registered in this process can run it.
-- This step runs the exact candidate source through workflow.register/start,
-- resolving every pinned capability from the real capability registry, and
-- returns a plain record the promotion gate cites. It makes no external
-- effects: any capability whose effect is not pure or read must be stood in
-- for by a host-supplied double, pinned under a distinct version, so the real
-- write adapter is never dispatched. Reads go to the real adapter.
local identity=require('learning.identity')
local M={}
M.RUNTIME='workflow-runtime-v1'
local MAX_CASES=64
local function text(s)return type(s)=='string' and #s>0 and #s<=256 end
local function fail(code)error({code=code},0)end
local function plain(v,seen)
 if type(v)~='table' then
  if type(v)=='function' or type(v)=='userdata' or type(v)=='thread' then return nil end
  return v
 end
 seen=seen or {};if seen[v] then return nil end;seen[v]=true
 local out={};for k,x in pairs(v)do out[k]=plain(x,seen) end
 seen[v]=nil;return out
end
local safe={pure=true,read=true}
-- A double's version names the double's own identity, so a changed double is a
-- different pin. Hosts must bump the revision when its behavior changes.
local function double_version(cap,version,double)
 return 'qualification:'..#double.id..':'..double.id..':'..double.revision..':'..version
end
local function register_double(cap,version,real,double)
 local pinned=double_version(cap,version,double)
 if require('capability').resolve(cap,pinned) then return pinned end
 -- The real adapter's bound comes along: a policy with a limit refuses a call
 -- that cannot promise one, so without it qualification would need a looser
 -- policy than production. A double that reports no usage spent none.
 local descriptor={id=cap,version=pinned,effect=real.effect,target=real.target,
  input_schema=real.input_schema,output_schema=real.output_schema,bounded=real.bounded,estimate=real.estimate}
 local ok,why=require('capability').register(descriptor,function(args,execution)
  local value,meta=double.call(plain(args),execution)
  if not real.bounded then return value,meta end
  local out={};for k,v in pairs(meta or {})do out[k]=v end
  out.usage={};for k,v in pairs(meta and meta.usage or {})do out.usage[k]=v end
  for metric in pairs(real.bounded)do if out.usage[metric]==nil then out.usage[metric]=0 end end
  return value,out
 end)
 if not ok then fail('qualification_double_invalid') end
 return pinned
end
-- plan = {id, revision, authority, cases={{id, context, expect={status, calls}}},
--         doubles={[capability]={id, revision, call=function(args) ... end}}}
-- Returns a record (qualified=true|false with reasons), or nil,{code} when the
-- plan itself is unusable.
function M.run(candidate,plan)
 local ok,result=pcall(function()
  if type(candidate)~='table' or type(candidate.source)~='string' or type(candidate.manifest)~='table' or
   type(candidate.manifest.capabilities)~='table' then fail('candidate_invalid') end
  if candidate.source_hash~=require('workflow').hash(candidate.source) then fail('candidate_source_hash_mismatch') end
  if type(plan)~='table' or not text(plan.id) or not text(plan.revision) then fail('qualification_plan_invalid') end
  if type(plan.authority)~='table' then fail('current_authority_required') end
  if type(plan.cases)~='table' or #plan.cases<1 or #plan.cases>MAX_CASES then fail('qualification_cases_required') end
  local doubles=plan.doubles or {}
  if type(doubles)~='table' then fail('qualification_plan_invalid') end
  for cap,double in pairs(doubles)do
   if not text(cap) or type(double)~='table' or not text(double.id) or not text(double.revision) or type(double.call)~='function' then fail('qualification_double_invalid') end
   if candidate.manifest.capabilities[cap]==nil then fail('qualification_double_unused') end
  end
  local seen={}
  for _,case in ipairs(plan.cases)do
   if type(case)~='table' or not text(case.id) or seen[case.id] then fail('qualification_cases_required') end
   seen[case.id]=true
   if case.expect~=nil and type(case.expect)~='table' then fail('qualification_cases_required') end
  end
  local record={schema_version=1,kind='host_qualification',runtime=M.RUNTIME,qualified=false,reasons={},
   plan={id=plan.id,revision=plan.revision},
   candidate={contract_hash=identity.hash(candidate),source_hash=candidate.source_hash},
   capabilities={},cases={}}
  local function reason(code,detail)record.reasons[#record.reasons+1]={code=code,detail=detail} end
  local pins,routed={},{}
  local names={};for cap in pairs(candidate.manifest.capabilities)do names[#names+1]=cap end;table.sort(names)
  for _,cap in ipairs(names)do
   local version=candidate.manifest.capabilities[cap]
   local real=type(version)=='string' and require('capability').resolve(cap,version)
   local entry={version=version}
   record.capabilities[cap]=entry
   if not real then
    entry.adapter='unavailable';reason('capability_unavailable',cap)
   else
    entry.adapter='registered';entry.effect=real.effect;entry.target=real.target
    local double=doubles[cap]
    if double then
     pins[cap]=register_double(cap,version,real,double)
     entry.double={id=double.id,revision=double.revision};routed[cap]=pins[cap]
    elseif safe[real.effect] then pins[cap]=version
    else reason('effect_double_required',cap) end
   end
  end
  if #record.reasons>0 then return record end
  local workflow=require('workflow')
  local definition={id='learning-qualification:'..record.candidate.contract_hash,version=identity.hash({plan=record.plan,pins=pins}),
   source=candidate.source,source_hash=candidate.source_hash,capabilities=pins,inactive=true}
  if not workflow.resolve(definition.id,definition.version) then
   local registered,why=workflow.register(definition)
   if not registered then fail(type(why)=='table' and why.code or 'qualification_runtime_unavailable') end
  end
  for _,case in ipairs(plan.cases)do
   local expect=case.expect or {}
   local entry={id=case.id,passed=false,reasons={}}
   record.cases[#record.cases+1]=entry
   local handle,why=workflow.start(definition.id,{version=definition.version,authority=plan.authority,context=case.context,scope=plan.scope})
   if not handle then
    entry.status='refused';entry.reasons[1]=type(why)=='table' and why.code or 'workflow_start_failed'
   else
    local snapshot=handle:snapshot()
    entry.status=snapshot.status;entry.run_id=snapshot.id
    entry.result_hash=identity.hash(plain(snapshot.result))
    entry.calls={}
    for _,call in ipairs(snapshot.invocations or {})do
     entry.calls[#entry.calls+1]={id=call.id,version=call.version,status=call.status,double=routed[call.id]~=nil or nil}
     -- The pin is what kept writes away from real adapters; prove it held.
     if routed[call.id] and call.version~=routed[call.id] then entry.reasons[#entry.reasons+1]='double_bypassed' end
    end
    if snapshot.status~=(expect.status or 'succeeded') then entry.reasons[#entry.reasons+1]='status_unexpected' end
    if expect.calls~=nil then
     if type(expect.calls)~='table' or #expect.calls~=#entry.calls then entry.reasons[#entry.reasons+1]='calls_unexpected'
     else for i,id in ipairs(expect.calls)do if entry.calls[i].id~=id then entry.reasons[#entry.reasons+1]='calls_unexpected';break end end end
    end
   end
   entry.passed=#entry.reasons==0
   if not entry.passed then reason('case_failed',case.id) end
  end
  record.qualified=#record.reasons==0
  return record
 end)
 if ok then return result end
 return nil,type(result)=='table' and result.code and result or {code='qualification_failed',message=tostring(result)}
end
return M
