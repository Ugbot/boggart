-- BMUX-29 decision: does a saved studio_latency report justify a Metal spike?
-- Usage: boggart --eval tools/termbench/metal_gate.lua -- REPORT.json [--target-ms N]
local source=debug.getinfo(1,'S').source:sub(2):gsub('\\','/')
local tools=assert(source:match('^(.*)/termbench/[^/]+$'))
package.path=tools..'/?.lua;'..package.path
local json=require 'json';local measure=require 'termbench.measure'
local args=boggart.args or {}
local path,target=nil,measure.KEY_TO_PIXEL_P99_TARGET_NS
local i=1
while i<=#args do
  if args[i]=='--target-ms' then target=assert(tonumber(args[i+1]),'--target-ms needs a number')*1e6;i=i+2
  else assert(not path,'one report path expected');path=args[i];i=i+1 end
end
if not path then io.stderr:write('usage: metal_gate.lua REPORT.json [--target-ms N]\n');return 2 end
local f=assert(io.open(path,'rb'));local report=assert(json.decode(f:read('a')),'invalid JSON: '..path);f:close()
local gate=measure.renderer_gate(assert(report.raw,'report has no raw samples'),target)
gate.report=path;gate.fps=report.fps;gate.renderer=report.renderer
io.write(json.encode(gate),'\n')
return 0
