-- Frame pacer semantics on a fake clock (BMUX-28): leading edge immediate,
-- bursts coalesce to one trailing emission, idle arms nothing.
local Pacer=require 'terminal.pacer'
local clock,armed=0,nil
local function defer(ms,callback)
  if callback==nil then armed=nil;return end
  assert(armed==nil,'only one trailing wake is ever owed');armed={at=clock+ms,run=callback}
end
local function advance(ms)
  clock=clock+ms
  if armed and armed.at<=clock then local run=armed.run;armed=nil;run()end
end
local emits=0
local p=Pacer.new({fps=100,now=function()return clock end,defer=defer},function()emits=emits+1 end)

assert(p:request()==true and emits==1,'first change after quiet emits at once')
for _=1,1000 do assert(p:request()==false)end
assert(emits==1 and armed and armed.at==10,'a burst inside the interval arms one wake at the frame boundary')
advance(9);assert(emits==1,'nothing before the boundary')
advance(1);assert(emits==2 and not p:pending(),'the burst collapses into one trailing emission')
local s=p:stats();assert(s.requests==1001 and s.emitted==2 and s.coalesced==1000,'stats count the coalescing')

-- A sustained flood: one request per simulated millisecond for one second
-- emits at most fps frames, and the last state is always delivered.
emits=0
for _=1,1000 do p:request();advance(1)end
advance(20)
assert(emits>=95 and emits<=101,'1s of continuous change emits ~fps frames, got '..emits)
assert(not p:pending() and armed==nil,'quiet after the flood: nothing owed, no timer')

-- Quiet periods longer than the interval never delay a change.
advance(500);local before=emits;assert(p:request()==true and emits==before+1,'idle keypress echo is not delayed')

-- A trailing emission's error is kept, not thrown into the loop.
local q=Pacer.new({fps=10,now=function()return clock end,defer=defer},function()error('boom')end)
assert(not pcall(q.request,q),'an immediate emission error reaches the caller')
q:request();advance(100)
assert(q:stats().error and q:stats().error:find('boom'),'trailing error is recorded')

-- close releases the owed wake and stops further emissions.
emits=0;p:request();p:request();assert(armed)
p:close();assert(armed==nil and not p:pending(),'close disarms the trailing wake')
advance(100);assert(p:request()==false and emits==1,'a closed pacer never emits the owed frame or another')

assert(not pcall(Pacer.new,{fps=0},function()end),'fps is validated')

-- The real libuv-backed default delivers the trailing emission.
local uv=require 'uv'
local real,count=Pacer.new({fps=50},function()end),0
real.emit=function()count=count+1 end
real:request();real:request()
local deadline=uv.hrtime()+2e9
while count<2 and uv.hrtime()<deadline do uv.run('once')end
assert(count==2,'libuv timer delivers the trailing frame');real:close();uv.run('nowait')
print('terminal_pacer: leading edge, coalesced trailing frame, fps bound, idle silence, error capture, close pass')
return 0
