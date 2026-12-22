-- A 400-line burst under an attached stream (BMUX-313). At 120 columns with a
-- 256-row tail every scroll resends a ~3.5MB history window; frames queued
-- behind a reader that had not drained the last one reached the 8MB write
-- cap and the server closed the stream ("stream disconnected"). Push now
-- waits for a reader's backlog to drain and then sends one newer frame.
if package.config:sub(1,1)=='\\'then return end
local uv=require 'uv';local json=require 'json';local control=require 'control'
local tclient=require 'terminal.client'
local Stream=dofile('tests/fixtures/terminal_stream_client.lua')
local directory=assert(uv.fs_mkdtemp('/tmp/bmux-burst-XXXXXX'));assert(uv.fs_chmod(directory,448))
local path=directory..'/control.sock'
assert(control.start{socket=path})
local function await(check,seconds,what)
  local deadline=uv.hrtime()+(seconds or 10)*1e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('terminal burst deadline: '..what)
end
local function text(screen)
  local out={}
  for _,row in ipairs(screen or {})do for _,cell in ipairs(row.cells or {})do out[#out+1]=cell.text or ''end;out[#out+1]='\n'end
  return table.concat(out)
end
-- Each burst waits for a line on stdin, so it starts only once the reader is up.
-- pause>0 splits the burst into 20-line chunks that far apart, so it spans
-- many frame intervals however fast the machine prints: frame count, not
-- timing luck, decides whether a stalled reader's queue overflows.
local function burst(tag,pause)
  return 'IFS= read -r go; i=0; while [ $i -lt 400 ]; do i=$((i+1)); '
    ..'echo "'..tag..' line $i of the burst, padded so the row is wide: 0123456789abcdef"; '
    ..(pause and '[ $((i % 20)) -eq 0 ] && sleep '..pause..'; ' or '')
    ..'done; printf "'..tag..'_DONE"'
end
local script='stty -echo; '..burst('A')..'; '..burst('B','0.03')..'; IFS= read -r x'

-- 1. The product client over POST /terminals, the path Studio takes.
local client=tclient.new{socket=path}
local rec
client:request('POST','/terminals',{cmd='/bin/sh',args={'-c',script},cols=120,rows=40,history=1000},function(why,value)
  assert(not why,json.encode(why or {}));rec=value
end)
await(function()return rec end,5,'terminal created')
local entry=control.terminals.entries[rec.id]
local disconnected,attached
local session=client:attach(rec.id,rec.generation,{tail=256,on_disconnect=function(why)disconnected=why end},function(why)
  assert(not why,json.encode(why or {}));attached=true
end)
await(function()return attached end,5,'attached')
entry.term:write('go\n')
await(function()return disconnected or text(session:view().screen):find('A_DONE',1,true)end,20,'first burst reaches the viewer')
assert(not disconnected,'stream dropped during the burst: '..json.encode(disconnected or {}))
assert(session.status=='live','session still live after the burst: '..tostring(session.status))
assert(text(session:view().screen):find('A line 400 ',1,true),'the last burst line is on the final screen')

-- 2. A viewer that stops reading for the whole burst. Its backlog must stay at
-- one frame, never reach the cap, and it gets the final screen once it reads.
local snap=json.decode(assert(control.terminals.attachments:attach(entry,{generation=rec.generation,tail=256})))
local stalled=Stream.connect(path,'/terminals/'..rec.id..'/attachments/'..snap.attachment_id..'/stream',
  {generation=rec.generation,attachment_token=snap.attachment_token,after=snap.cursor},snap,{paused=true})
local channel='terminal:'..snap.attachment_id
await(function()return control.server:clients(channel)>0 end,5,'stalled stream registered')
local deferred=entry.push_deferred or 0
entry.term:write('go\n')
await(function()return text(session:view().screen):find('B_DONE',1,true)end,20,'second burst reaches the live viewer')
uv.sleep(50);uv.run('nowait')
assert(control.server:clients(channel)==1,'the stalled stream stays open through the burst')
assert(control.server:backlog(channel)>0,'the stalled reader really holds a backlog')
assert((entry.push_deferred or 0)>deferred,'frames for the stalled reader were deferred, not queued')
assert(not disconnected and session.status=='live','the live viewer is unaffected by the stalled one')
stalled:resume()
await(function()stalled.events={};return text(stalled.view.screen):find('B_DONE',1,true)end,10,'stalled reader catches up')
assert(not stalled.closed,'stalled reader still connected after catching up')
assert(control.server:backlog(channel)==0,'backlog drained')

session:close();client:close();stalled:close()
control.stop();uv.run('nowait');assert(uv.fs_rmdir(directory))
print('terminal_burst: 2 x 400-line bursts at 120x40/tail 256; live and stalled readers kept their streams')
return 0
