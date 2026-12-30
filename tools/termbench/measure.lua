-- Benchmark accounting only; no product imports or timing budgets.
local M={}
function M.summary(samples)
  assert(type(samples)=='table' and #samples>0,'samples required')
  local sorted={}
  for i,v in ipairs(samples)do
    assert(type(v)=='number' and v>=0 and v<math.huge,'invalid sample')
    sorted[i]=v
  end
  table.sort(sorted)
  local function percentile(p)return sorted[math.max(1,math.ceil(#sorted*p))]end
  return {count=#sorted,min=sorted[1],max=sorted[#sorted],p50=percentile(.5),
    p95=#sorted>=20 and percentile(.95)or nil,p99=#sorted>=100 and percentile(.99)or nil,
    quantile_method='nearest-rank; p95 requires 20 samples, p99 requires 100'}
end
function M.matches(frame,serial,sent,red)
  return frame.valid and frame.serial>serial and frame.ns>=sent
    and frame.rgba[1]==red and frame.rgba[2]==64 and frame.rgba[3]==192 and frame.rgba[4]==255
end
-- BMUX-29: a native Metal backend is only worth a spike if the SDL_Renderer
-- is what misses the keypress-to-pixel target. A backend swap can shorten at
-- most each sample's render_ns (replay, compose and present), so subtract it:
-- if the rest alone still misses at p99, even a free renderer would miss and
-- the fix lies in pacing or the pipeline, not in Metal.
M.KEY_TO_PIXEL_P99_TARGET_NS=8e6
function M.renderer_gate(raw,target_ns)
  target_ns=target_ns or M.KEY_TO_PIXEL_P99_TARGET_NS
  assert(type(raw)=='table' and type(target_ns)=='number' and target_ns>0,'raw samples and a target required')
  local latency,render,rest={},{},{}
  for i,s in ipairs(raw)do
    assert(type(s.latency_ns)=='number' and s.latency_ns>=0,'sample '..i..' lacks latency_ns')
    latency[i]=s.latency_ns
    if s.render_ns~=nil then
      assert(type(s.render_ns)=='number' and s.render_ns>=0 and s.render_ns<=s.latency_ns,
        'sample '..i..' render_ns outside its latency')
      render[#render+1]=s.render_ns;rest[#rest+1]=s.latency_ns-s.render_ns
    end
  end
  local out={target_ns=target_ns,latency_ns=M.summary(latency)}
  if not out.latency_ns.p99 then out.verdict='insufficient-samples';return out end
  if out.latency_ns.p99<target_ns then out.verdict='met';out.spike=false;return out end
  if #render~=#latency then
    out.verdict='undetermined';out.reason='report predates per-sample render_ns';return out
  end
  out.render_ns=M.summary(render);out.non_render_ns=M.summary(rest)
  if out.non_render_ns.p99>=target_ns then
    out.verdict='not-renderer-bound';out.spike=false
  else
    out.verdict='renderer-bound';out.spike=true
  end
  return out
end
-- BMUX-28: does Studio keep its frame rate, its loop and its keys while a pane
-- floods? `run` is one measured flood. The verdict is
--   pass     every check held on a run that can count;
--   fail     a check missed on a run that can count;
--   invalid  the run cannot count either way (`invalid` says why): the checks
--            are still listed, so a smoke run shows what it saw.
-- A paced loop sleeps out each frame and so lands just under its cap, never on
-- it: 5% under is still "120 fps". A gap of three frame periods is two frames
-- missed in a row, which is where scrolling visibly hitches.
M.FLOOD_FPS=120
M.FLOOD_FPS_TOLERANCE=.95
M.FLOOD_STALL_FRAMES=3
M.FLOOD_MIN_BYTES_PER_SECOND=1e6
function M.flood_gate(run)
  for _,name in ipairs{'elapsed_ns','presents','bytes','longest_loop_gap_ns','fps_cap'}do
    local v=run[name]
    assert(type(v)=='number'and v>=0 and v<math.huge,'flood run lacks '..name)
  end
  assert(run.elapsed_ns>0,'flood run has no duration')
  local seconds=run.elapsed_ns/1e9
  local latency=M.summary(run.latencies)
  local out={presented_fps=run.presents/seconds,bytes_per_second=run.bytes/seconds,
    longest_loop_gap_ns=run.longest_loop_gap_ns,latency_ns=latency,invalid={},checks={}}
  local function cannot(ok,why)if not ok then out.invalid[#out.invalid+1]=why end end
  cannot(latency.p99,'fewer than 100 key samples, so no p99')
  cannot(run.fps_cap>=M.FLOOD_FPS,'frame cap below '..M.FLOOD_FPS..' fps')
  cannot(out.bytes_per_second>=M.FLOOD_MIN_BYTES_PER_SECOND,'the pane was not flooded')
  cannot(run.real_display,'no real display')
  local function check(name,value,limit,ok)out.checks[#out.checks+1]={name=name,value=value,limit=limit,ok=ok}end
  local fps=M.FLOOD_FPS*M.FLOOD_FPS_TOLERANCE;local stall=M.FLOOD_STALL_FRAMES*1e9/M.FLOOD_FPS
  check('presented_fps',out.presented_fps,fps,out.presented_fps>=fps)
  check('longest_loop_gap_ns',run.longest_loop_gap_ns,stall,run.longest_loop_gap_ns<stall)
  if latency.p99 then
    check('key_to_present_p99_ns',latency.p99,M.KEY_TO_PIXEL_P99_TARGET_NS,latency.p99<M.KEY_TO_PIXEL_P99_TARGET_NS)
  end
  local held=true;for _,c in ipairs(out.checks)do held=held and c.ok end
  out.verdict=#out.invalid>0 and 'invalid' or held and 'pass' or 'fail'
  return out
end
-- One report holds several floods; it passes only if every one does.
function M.flood_verdict(gates)
  assert(#gates>0,'no floods measured')
  local seen={}
  for _,g in ipairs(gates)do seen[g.verdict]=true end
  return seen.invalid and 'invalid' or seen.fail and 'fail' or 'pass'
end
-- A deadline that a slow host does not trip: overdue(now, done) returns a reason
-- once `done` has set no new high for stall_ns, or after cap_ns in all. The high
-- mark, not the last value, so a count that flaps does not pass for progress.
function M.progress_deadline(start,stall_ns,cap_ns)
  local best,since=0,start
  return function(now,done)
    if done>best then best,since=done,now end
    if now-start>=cap_ns then return ('still unfinished after %.0f s'):format(cap_ns/1e9)end
    if now-since>=stall_ns then return ('no progress for %.0f s'):format(stall_ns/1e9)end
  end
end
function M.startup_phases(log,spawned,presented)
  local names={'main_enter','sdl_initialized','window_created','renderer_initialized',
    'libraries_opened','harness_booted','assets_registered','core_required','core_initialized','run_enter'}
  local json=require 'json';local rows={};local previous=spawned
  assert(presented>=spawned,'presentation precedes spawn')
  for line in log:gmatch('[^\r\n]+')do
    local encoded=line:match('^BMUX_STARTUP (.*)$')
    if encoded then
      local row=assert(json.decode(encoded),'invalid startup trace JSON')
      assert(row.phase==names[#rows+1]and #rows<#names,'unexpected startup phase')
      assert(math.type(row.ns)=='integer'and row.ns>=previous and row.ns<=presented,'invalid startup timestamp')
      rows[#rows+1]={phase=row.phase,ns=row.ns,elapsed_ns=row.ns-previous};previous=row.ns
    end
  end
  assert(#rows==#names,'incomplete startup trace')
  rows[#rows+1]={phase='first_terminal_present',ns=presented,elapsed_ns=presented-previous}
  return rows
end
-- The sampler knows a PID and why it could not be measured, the caller which
-- process that is: names maps PIDs to 'server', 'pty of pane 7' and so on.
function M.sampler_failure(text,names)
  text=tostring(text):gsub('%s+$','')
  local pid=tonumber(text:match('cannot sample PID (%d+)'))
  return 'sampler failed'..(pid and ' on the '..(names[pid]or 'unknown process')or '')..': '..text
end
function M.resources(before,after,roles)
  local prior,seen,rows,groups={},{},{},{}
  assert(#before.processes==#after.processes,'process count changed during idle sample')
  for _,p in ipairs(before.processes)do assert(not prior[p.pid],'duplicate PID');prior[p.pid]=p end
  for _,p in ipairs(after.processes)do
    local b=assert(prior[p.pid],'idle PID changed')
    assert(not seen[p.pid]and p.start_ticks==b.start_ticks,'PID reused or duplicated');seen[p.pid]=true
    local dt=p.sampled_ns-b.sampled_ns;local cpu=p.user_ns+p.system_ns-b.user_ns-b.system_ns
    assert(dt>0 and p.user_ns>=b.user_ns and p.system_ns>=b.system_ns,'nonmonotonic process sample')
    local role=assert(roles[p.pid],'unclassified benchmark PID')
    local row={pid=p.pid,role=role,interval_ns=dt,cpu_ns=cpu,cpu_percent=100*cpu/dt,
      rss_start_bytes=b.rss_bytes,rss_end_bytes=p.rss_bytes}
    rows[#rows+1]=row
    local g=groups[role]or {count=0,cpu_ns=0,cpu_percent=0,rss_start_bytes=0,rss_end_bytes=0};groups[role]=g
    g.count=g.count+1;g.cpu_ns=g.cpu_ns+cpu;g.cpu_percent=g.cpu_percent+row.cpu_percent
    g.rss_start_bytes=g.rss_start_bytes+b.rss_bytes;g.rss_end_bytes=g.rss_end_bytes+p.rss_bytes
  end
  return {processes=rows,roles=groups}
end
return M
