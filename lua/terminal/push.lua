-- Deferred native readiness -> authorized attachment channels. No polling
-- timer: native changes are paced per terminal (terminal.pacer), so a flood
-- sends at most opts.fps frames a second and the last state always follows.
local Pacer=require 'terminal.pacer';local uv=require 'uv'
local M={};local Push={};Push.__index=Push
function M.new(registry,server,opts)
  opts=opts or {}
  local push=setmetatable({registry=registry,host=registry.attachments,server=server,
    fps=opts.fps or Pacer.DEFAULT_FPS,now=opts.now,defer=opts.defer},Push)
  registry.attachments.streams=push;return push
end
function Push:connected(reader)
  return reader.channel~=nil and self.server:clients(reader.channel)>0
end
function Push:unwatch_if_idle(entry)
  for _,reader in pairs(self.host.readers)do if reader.entry==entry and reader.channel then return end end
  self.registry:observe(entry,'attachments',nil)
  entry.push_watch=false
  if entry.sync_timer then entry.sync_timer:stop();if not entry.sync_timer:is_closing()then entry.sync_timer:close()end;entry.sync_timer=nil end
  if entry.animation_timer then entry.animation_timer:stop();if not entry.animation_timer:is_closing()then entry.animation_timer:close()end;entry.animation_timer=nil end
  if entry.push_pacer then entry.push_pacer:close();entry.push_pacer=nil end
end
function Push:remove(reader)
  if reader.channel then self.server:close_streams(reader.channel);reader.channel=nil end
  self:unwatch_if_idle(reader.entry)
end
function Push:send(reader,frame)
  if not reader.channel then return end
  if not self:connected(reader) or self.server:broadcast('message',frame,reader.channel)==0 then
    reader.channel=nil;self:unwatch_if_idle(reader.entry)
  end
end
-- A reader whose stream still holds unsent bytes is skipped, not sent to: a
-- scroll resends the whole history window (megabytes at 120 columns), and
-- piling frames behind a reader that has not drained the last one hit the
-- write-queue cap, which closes the stream (BMUX-313). Its cursor stays put,
-- so the frame it gets once drained is a delta from what it really has.
function Push:backlogged(reader)
  return self.server.backlog~=nil and self.server:backlog(reader.channel)>0
end
function Push:changed(entry)
  self.host:expire()
  local waiting=false
  for _,reader in pairs(self.host.readers)do if reader.entry==entry and reader.channel then
    if not self:connected(reader)then reader.channel=nil
    elseif self:backlogged(reader)then waiting=true;entry.push_deferred=(entry.push_deferred or 0)+1
    else
      local frame,why=self.host:capture(reader)
      -- image pixels held back for size follow in the next frame
      if frame and reader.image_pending then waiting=true end
      if frame then self:send(reader,frame)
      elseif frame~=false then
        entry.push_error=why.message;self.host:drop(reader)
      end
    end
  end end
  self:unwatch_if_idle(entry)
  -- Retry at the next frame boundary; a quiet pane would otherwise leave the
  -- skipped reader on a stale screen.
  if waiting and entry.push_pacer then entry.push_pacer:request()end
  -- A synchronized frame held back with no further output would otherwise
  -- wait for the next change; wake when the hold lapses (BMUX-322).
  local wait=entry.push_watch and entry.term and self.host:holding(entry,entry.term:state())
  -- A kitty animation's next frame changes no cell: wake for it (BMUX-330).
  local due=entry.push_watch and entry.animation_due
  if due then
    entry.animation_timer=entry.animation_timer or uv.new_timer()
    entry.animation_timer:start(math.max(1,due-math.floor(self.host.clock()*1000)),0,function()
      if entry.push_pacer then entry.push_pacer:request()end
    end)
  elseif entry.animation_timer then entry.animation_timer:stop()end
  if wait then
    entry.sync_timer=entry.sync_timer or uv.new_timer()
    entry.sync_timer:start(math.max(1,math.ceil(wait*1000)),0,function()
      if entry.push_pacer then entry.push_pacer:request()end
    end)
  end
end
function Push:open(entry,opts)
  local reader,why=self.host:lookup(entry,opts.attachment_id,opts.attachment_token)
  if not reader then return nil,why end
  local frame,error=self.host:updates(entry,opts);if not frame then return nil,error end
  reader.channel='terminal:'..reader.id
  if not entry.term then return nil,{status=409,message='terminal grid is closed'}end
  if not entry.push_watch or not self.registry:observing(entry,'attachments') then
    entry.push_watch=true;entry.push_error=nil
    if entry.push_pacer then entry.push_pacer:close()end
    local pacer
    pacer=Pacer.new({fps=self.fps,now=self.now,defer=self.defer},function()
      local ok,err=pcall(self.changed,self,entry)
      if not ok then
        entry.push_error='terminal push failed; reattach'
        for _,other in pairs(self.host.readers)do if other.entry==entry then self:remove(other)end end
        error(err)
      end
    end)
    entry.push_pacer=pacer
    local observed,observe_error=self.registry:observe(entry,'attachments',function()pacer:request()end)
    if not observed then reader.channel=nil;entry.push_watch=false;pacer:close();entry.push_pacer=nil;return nil,observe_error end
  end
  return 'stream',reader.channel,frame
end
return M
