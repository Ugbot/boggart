-- Studio's project-server probe must not start a second daemon, or give up,
-- while an existing socket's listener is still coming up. A daemon binds the
-- path, then sets 0600, then listens and answers; under CPU load another
-- process can see each of those steps for as long as the scheduler likes.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json'
package.path='studio/data/?.lua;studio/data/?/init.lua;'..package.path
local dir=dofile('tests/scratch_guard.lua').dir('local')
local marker=dir..'/spawned'
local fake=dir..'/boggart'
local file=assert(io.open(fake,'wb'))
assert(file:write('#!/bin/sh\necho "$@" >>"'..marker..'"\nexit 1\n'));assert(file:close())
assert(uv.fs_chmod(fake,448))
package.loaded.core={error=function()end}
package.loaded['core.agentlauncher']={boggart_command=function()return fake end}
bog.userdir=dir
local Local=require 'core.bmuxlocal'

local function pump(seconds,done)
  local end_at=uv.hrtime()+seconds*1e9
  repeat uv.run('nowait');if done and done()then return true end;uv.sleep(2)until uv.hrtime()>end_at
  return done==nil
end
-- Every wait ends on its event; this only bounds a hang. Recovering a stale
-- socket takes the 3 s it is given to settle, a retry, and however long a loaded
-- machine needs to start a process.
local HANG=60
local function spawned()return uv.fs_lstat(marker)~=nil end
local function project(name)
  local path=dir..'/'..name;assert(uv.fs_mkdir(path,448));package.loaded.core.project_dir=path
  return path,assert(Local.project_paths(path,dir))
end
local function serve_session(paths)
  return assert(serve.listen{socket=paths.socket,handler=function(req)
    if req.path~='/layout/session'then return 404,'{}'end
    return 200,json.encode{persistent=true,name=paths.session,host_id='host-1',blocked=false}
  end})
end
-- Hold a half-started listener for `hold` seconds, then become the real server
-- in one loop turn, as a daemon finishing serve.listen would.
local function starting(name,prepare,hold)
  local path,paths=project(name)
  local raw=uv.new_pipe(false);assert(raw:bind(paths.socket));prepare(raw,paths)
  local done,why,info=false
  Local.ensure(function(e,i)done=true;why=e;info=i end)
  pump(hold,function()return done end)
  local early=done
  raw:close() -- no loop turn: a probe never sees the path missing
  local server=serve_session(paths)
  pump(HANG,function()return done end)
  local state=Local.status(path)
  server:stop()
  return early,why,info,state
end

-- 1. Bound but not yet chmod 0600: the path is not yet a private socket.
local early,why,info,state=starting('mode',function()end,0.3)
assert(not early and not why and info and info.managed,
  'a socket still being bound is re-probed, not refused: '..tostring(why and why.message))
assert(not state.spawned and not spawned(),'no daemon is spawned beside a binding listener')

-- 2. Private but not yet listening: connect is refused for a moment.
early,why,info,state=starting('refused',function(_,paths)assert(uv.fs_chmod(paths.socket,384))end,0.3)
assert(not early and not why and info,'a socket whose listener is starting is adopted once it answers')
assert(not state.spawned and not spawned(),'a refused connect to a fresh socket does not start a second daemon')

-- 3. Listening, but the loop is too busy to answer within one probe deadline.
early,why,info,state=starting('slow',function(raw,paths)
  assert(uv.fs_chmod(paths.socket,384))
  local held={} -- accepted, never answered
  assert(raw:listen(8,function()local c=uv.new_pipe(false);raw:accept(c);held[#held+1]=c end))
end,1.6)
assert(not early and not why and info,'a slow live listener is re-probed, not reported as failed')
assert(not state.spawned and not spawned(),'a slow live listener never gets a second daemon')

-- 4. Listening, with a probe's connect still in the backlog when the listener
-- goes away (a daemon restarting its listener; case 3 under load, when
-- raw:close() came before the turn that would have accepted). The probe reads
-- end-of-file with no response at all: a listener coming up, not a foreign
-- server, so it is re-probed rather than refused.
early,why,info,state=starting('backlog',function(raw,paths)
  assert(uv.fs_chmod(paths.socket,384))
  assert(raw:listen(8,function()end)) -- never accepted
end,0.6)
assert(not early and not why and info,
  'a connection dropped unanswered by a starting listener is re-probed: '..tostring(why and why.message))
assert(not state.spawned and not spawned(),'a dropped connection never gets a second daemon')

-- 5. A socket nobody will ever serve (a crashed daemon) still gets a daemon.
local path,paths=project('stale')
local raw=uv.new_pipe(false);assert(raw:bind(paths.socket));assert(uv.fs_chmod(paths.socket,384))
Local.ensure(function()end)
assert(pump(HANG,spawned),'a stale socket is recovered by spawning the project daemon')
Local.cancel(path);raw:close();pump(0.1)
print('bmux local probe: starting listeners are awaited, stale sockets recovered')
