-- Frame pacing for flooded terminals (BMUX-28).
--
-- A PTY under `yes` or a large cat changes on every loop turn. Rendering or
-- sending a frame per change spends the loop on frames nobody can see and, for
-- streamed attachments, queues frames faster than a client drains them. The
-- pacer turns any number of change requests into at most `fps` emissions a
-- second: the first change after a quiet interval emits at once (no added
-- latency for a keypress echo), later changes inside the interval collapse
-- into one trailing emission at the interval boundary, so the last state is
-- always delivered. Nothing runs while idle: the one-shot timer exists only
-- while a trailing emission is owed.
local uv=require 'uv'
local M={};local Pacer={};Pacer.__index=Pacer
M.DEFAULT_FPS=120
local function default_defer()
  local timer
  return function(ms,callback)
    if callback==nil then
      if timer then timer:stop();if not timer:is_closing()then timer:close()end;timer=nil end
      return
    end
    timer=timer or uv.new_timer();timer:start(ms,0,callback)
  end
end
-- opts.fps: emissions per second (1..1000). opts.now: millisecond clock.
-- opts.defer(ms,callback) arms a one-shot wake; defer(nil,nil) releases it.
-- Both are injectable so pacing can be tested without wall-clock sleeps.
function M.new(opts,emit)
  opts=opts or {}
  local fps=opts.fps or M.DEFAULT_FPS
  assert(math.type(fps)=='integer' and fps>=1 and fps<=1000,'pacer fps must be an integer in 1..1000')
  assert(type(emit)=='function','pacer emit must be a function')
  return setmetatable({interval=1000/fps,fps=fps,emit=emit,now=opts.now or uv.now,
    defer=opts.defer or default_defer(),requests=0,emitted=0,coalesced=0,owed=false},Pacer)
end
function Pacer:_fire(now)
  self.last=now;self.emitted=self.emitted+1;self.emit()
end
-- Returns true when the emission ran now. Errors from an immediate emission
-- reach the caller; errors from a trailing one are kept in `error`, because a
-- timer callback has no caller to report to.
function Pacer:request()
  if self.closed then return false end
  self.requests=self.requests+1
  if self.owed then self.coalesced=self.coalesced+1;return false end
  local now=self.now();local due=self.last and self.last+self.interval or now
  if now>=due then self:_fire(now);return true end
  self.coalesced=self.coalesced+1;self.owed=true
  self.defer(math.max(1,math.ceil(due-now)),function()
    self.owed=false
    if self.closed then return end
    local ok,why=pcall(self._fire,self,self.now())
    if not ok then self.error=tostring(why):sub(1,256)end
  end)
  return false
end
function Pacer:pending()return self.owed end
function Pacer:stats()
  return {fps=self.fps,requests=self.requests,emitted=self.emitted,coalesced=self.coalesced,pending=self.owed,error=self.error}
end
function Pacer:close()
  if self.closed then return end
  self.closed=true;self.owed=false;self.defer(nil,nil)
end
return M
