-- Flood a real PTY pane and watch an attached stream (BMUX-28, relates to
-- BMUX-313). Under `yes` the server must keep parsing as fast as the PTY
-- delivers, send at most `fps` frames a second, keep the loop responsive, and
-- still deliver the final screen once the flood stops.
if package.config:sub(1,1)=='\\'then return end
local uv=require 'uv';local json=require 'json';local control=require 'control'
local Stream=dofile('tests/fixtures/terminal_stream_client.lua')
local FPS=20
local directory=assert(uv.fs_mkdtemp('/tmp/bmux-flood-XXXXXX'));local path=directory..'/control.sock'
local server=assert(control.start{socket=path,terminal_limits={push={fps=FPS}}})
local registry=control.terminals;local host=registry.attachments
local function await(check,seconds)
  local deadline=uv.hrtime()+(seconds or 10)*1e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('terminal flood deadline')
end
-- The flood starts only after the stream is up (the shell waits for a line),
-- so every frame it causes is counted.
local script='stty -echo; printf READY; IFS= read -r go; yes | head -n 400000; printf "\\nFLOOD_DONE"; IFS= read -r line'
local rec=assert(registry:open{cmd='/bin/sh',args={'-c',script},cols=80,rows=24,history=200})
local entry=registry.entries[rec.id]
await(function()return entry.term:process_state().bytes_read>0 end)
local snap=json.decode(assert(host:attach(entry,{generation=1,tail=0})))
local client=Stream.connect(path,'/terminals/'..rec.id..'/attachments/'..snap.attachment_id..'/stream',
  {generation=1,attachment_token=snap.attachment_token,after=snap.cursor},snap)
await(function()return client.status==200 end)
local function screen_text()
  local out={}
  for _,row in ipairs(client.view.screen)do
    local line={};for _,cell in ipairs(row.cells or {})do line[#line+1]=cell.text or ''end
    out[#out+1]=table.concat(line)
  end
  return table.concat(out,'\n')
end

-- A 2ms ticker stands in for input handling: if a flood monopolised the loop,
-- its gaps would grow to the length of the flood. A stall is a gap the process
-- spent running (os.clock is process CPU time): on a loaded machine the whole
-- process can be descheduled for a long wall-clock gap while using no CPU,
-- which is the scheduler, not the server, and is not counted.
local ticker=uv.new_timer();local last_tick,last_cpu,max_gap,max_busy=uv.hrtime(),os.clock(),0,0
ticker:start(2,2,function()
  local now,cpu=uv.hrtime(),os.clock()
  local gap=now-last_tick
  max_gap=math.max(max_gap,gap)
  if (cpu-last_cpu)*1e9>=gap/2 then max_busy=math.max(max_busy,gap)end
  last_tick,last_cpu=now,cpu
end)

local start_cursor=client.view.cursor
entry.term:write('go\n')
local started=uv.hrtime()
await(function()
  client.events={} -- the fixture bounds history; frames are counted by cursor
  return screen_text():find('FLOOD_DONE',1,true)~=nil
end,120) -- only bounds a failure: at load 100 a healthy flood took over 30 s
local elapsed=(uv.hrtime()-started)/1e9
ticker:stop();ticker:close()

local bytes=entry.term:process_state().bytes_read
local frames=client.view.cursor-start_cursor
assert(bytes>=800000,'the flood really ran: '..bytes..' bytes')
-- Each paced frame costs at most one interval; +3 covers the leading frame,
-- the trailing frame and timer slop. Unpaced, this is one frame per loop turn.
local bound=math.ceil(elapsed*FPS)+3
assert(frames<=bound,('flood sent %d frames in %.2fs, pacing allows %d'):format(frames,elapsed,bound))
-- a fast host (Linux) can deliver the whole flood inside two intervals, and a frame
-- waits for the loop's longest turn, which can be half of that flood
assert(frames>=math.min(2,math.floor((elapsed-max_gap/1e9)*FPS)),('the flood still produces frames while it runs: %d in %.3fs'):format(frames,elapsed))
assert(entry.push_pacer and entry.push_pacer:stats().coalesced>0,'bursts were coalesced')
assert(max_busy<250e6,('loop stalled for %.1fms under flood (busy, not descheduled)'):format(max_busy/1e6))
assert(client.view.cursor>start_cursor and not client.closed,'the stream survives the flood')

-- After the flood, a single change is delivered at once (no pacing debt).
uv.sleep(math.ceil(1000/FPS)+5);uv.run('nowait')
local before=client.view.cursor;entry.term:feed('\27[1;1HQUIET')
await(function()client.events={};return client.view.cursor>before end,2)
assert(screen_text():find('QUIET',1,true),'post-flood change reaches the viewer')

control.stop();uv.run('nowait');assert(uv.fs_rmdir(directory))
print(('terminal_flood: %d bytes in %.2fs -> %d frames (bound %d), max loop gap %.1fms (%.1fms busy), final screen delivered')
  :format(bytes,elapsed,frames,bound,max_gap/1e6,max_busy/1e6))
return 0
