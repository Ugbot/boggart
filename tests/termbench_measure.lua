package.path='tools/?.lua;'..package.path
local m=require 'termbench.measure'
assert(loadfile('tools/termbench/studio_latency.lua'))
assert(loadfile('tools/termbench/system.lua'))
assert(loadfile('tools/termbench/studio_system.lua'))
local raw={};for i=100,1,-1 do raw[#raw+1]=i end
local s=m.summary(raw)
assert(s.count==100 and s.min==1 and s.max==100 and s.p50==50 and s.p95==95 and s.p99==99)
assert(raw[1]==100,'summary preserves raw ordering')
assert(not m.summary{1,2,3}.p99 and not m.summary{1,2,3}.p95)
assert(not pcall(m.summary,{}))
assert(not pcall(m.summary,{0/0})and not pcall(m.summary,{math.huge})and not pcall(m.summary,{-1}))
local f={valid=true,serial=2,ns=101,rgba={65,64,192,255}}
assert(m.matches(f,1,100,65))
assert(not m.matches(f,2,100,65),'old present rejected')
assert(not m.matches(f,1,102,65),'pre-input present rejected')
assert(not m.matches(f,1,100,66),'wrong pixel rejected')
f.valid=false;assert(not m.matches(f,1,100,65),'failed readback rejected')
local before={processes={{pid=1,start_ticks=10,sampled_ns=100,user_ns=20,system_ns=10,rss_bytes=1000}}}
local after={processes={{pid=1,start_ticks=10,sampled_ns=200,user_ns=30,system_ns=15,rss_bytes=1200}}}
local u=m.resources(before,after,{[1]='server'})
assert(u.roles.server.cpu_ns==15 and u.roles.server.cpu_percent==15 and u.roles.server.rss_end_bytes==1200)
after.processes[1].start_ticks=11;assert(not pcall(m.resources,before,after,{[1]='server'}),'PID reuse rejected')
after.processes[1].start_ticks=10;after.processes[1].user_ns=19
assert(not pcall(m.resources,before,after,{[1]='server'}),'backwards CPU rejected')
after.processes[1].user_ns=30;assert(not pcall(m.resources,before,after,{}),'unclassified PID rejected')
local json=require 'json';local log={'ordinary app message'}
for i,name in ipairs{'main_enter','sdl_initialized','window_created','renderer_initialized',
  'libraries_opened','harness_booted','assets_registered','core_required','core_initialized','run_enter'}do
  log[#log+1]='BMUX_STARTUP '..json.encode{phase=name,ns=100+i*10}
end
local trace=table.concat(log,'\n')
local phases=m.startup_phases(trace,100,250);local total=0
for _,p in ipairs(phases)do total=total+p.elapsed_ns end
assert(#phases==11 and phases[1].elapsed_ns==10 and phases[11].elapsed_ns==50 and total==150)
assert(not pcall(m.startup_phases,'',100,250),'missing trace rejected')
assert(not pcall(m.startup_phases,trace..'\n'..log[2],100,250),'duplicate phase rejected')
assert(not pcall(m.startup_phases,trace,115,250),'pre-spawn timestamp rejected')
assert(not pcall(m.startup_phases,trace,100,150),'post-present timestamp rejected')
-- BMUX-29 Metal decision gate.
local function samples(latency,render)
  local r={};for i=1,100 do r[i]={latency_ns=latency(i),render_ns=render and render(i)} end;return r
end
local g=m.renderer_gate(samples(function()return 3e6 end,function()return 1e6 end))
assert(g.verdict=='met' and g.spike==false,'p99 under target needs no spike')
g=m.renderer_gate(samples(function(i)return i>98 and 17e6 or 3e6 end,function()return 1e6 end))
assert(g.verdict=='not-renderer-bound' and g.spike==false and g.non_render_ns.p99==16e6,
  'a miss that survives removing render time is not a renderer problem')
g=m.renderer_gate(samples(function(i)return i>98 and 12e6 or 3e6 end,function(i)return i>98 and 9e6 or 1e6 end))
assert(g.verdict=='renderer-bound' and g.spike==true and g.render_ns.p99==9e6,
  'a miss that render time alone explains warrants the spike')
g=m.renderer_gate(samples(function(i)return i>98 and 17e6 or 3e6 end))
assert(g.verdict=='undetermined','old reports without render_ns cannot decide')
assert(m.renderer_gate({{latency_ns=1}}).verdict=='insufficient-samples')
assert(not pcall(m.renderer_gate,{{latency_ns=1,render_ns=2}}),'render longer than latency rejected')
assert(loadfile('tools/termbench/metal_gate.lua'))
-- The recorded Metal captures miss the target but carry no render_ns, so the
-- gate must refuse to decide from them rather than guess.
for _,path in ipairs{'docs/benchmarks/2026-10-16-studio-key-present.json','docs/benchmarks/2026-10-17-studio-key-present-120.json'}do
  local file=assert(io.open(path,'rb'));local saved=json.decode(file:read('a'));file:close()
  local verdict=m.renderer_gate(saved.raw)
  assert(verdict.verdict=='undetermined' and verdict.latency_ns.p99>=m.KEY_TO_PIXEL_P99_TARGET_NS,path)
end
print('termbench measurement accounting: raw ordering, quantiles and stale/wrong/invalid frame rejection passed')
