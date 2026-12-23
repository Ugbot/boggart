-- Real UDS transport, native client, endpoint ownership and handle teardown.
if package.config:sub(1,1)=='\\' then return end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function quote(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-control-XXXXXX'))
local path=dir..'/control.sock';local reached=0
-- Deadlines here bound a hang, not a step's speed: a loaded machine (ctest -j8
-- beside other work) stretches every request and spawn (BTEST-33).
local function handler(req)
  reached=reached+1
  assert(req.authenticated and req.remote=='unix')
  if req.path=='/events' then return 'stream' end
  if req.path=='/error' then error(string.rep('x',2048))end
  return 200,json.encode{ok=true,body=req.body}
end
local server=assert(serve.listen{socket=path,body_limit=64,handler=handler})
assert(server:socket()==path and server:port()==nil)
assert(uv.fs_stat(path).mode%512==384,'socket permissions are 0600')
local function request(extra)
  local r=proc.run('curl -sS --max-time 30 --unix-socket '..quote(path)..' '..(extra or '')..' http://localhost/health',35)
  assert(r.code==0,r.out);return r.out
end
assert(json.decode(request()).ok,'UDS request reaches Lua with authenticated local peer')
for _,headers in ipairs{"-H 'Origin: http://localhost'","-H 'Host: evil.invalid'"}do
  assert(request(headers.." -o /dev/null -w '%{http_code}'")=='403','browser origins/foreign host refused')
end
assert(reached==1,'transport rejects before route dispatch')
assert(request("-H 'Content-Length: 65' -d x -o /dev/null -w '%{http_code}'")=='400','per-listener body cap')
assert(json.decode(request("-X POST -d 'hello' ")).body=='hello')
assert(request("--request-target /error -o /dev/null -w '%{http_code}'")=='500','long Lua error is bounded')
local cli=quote(uv.exepath())..' ctl --socket '..quote(path)
local health=proc.run(cli..' health',30);assert(health.code==0 and json.decode(health.out).ok,health.out)
local collision=serve.listen{socket=path,handler=handler};assert(not collision and uv.fs_stat(path),'live socket is never replaced')
local public=assert(uv.fs_mkdtemp('/tmp/bmux-public-XXXXXX'));assert(uv.fs_chmod(public,493))
assert(not serve.listen{socket=public..'/unsafe.sock',handler=handler},'public parent refused')
assert(uv.fs_rmdir(public))
assert(not serve.listen{socket='relative.sock',handler=handler},'relative socket refused')
local link=dir..'/link';assert(uv.fs_symlink(path,link))
assert(not serve.listen{socket=link,handler=handler},'symlink collision refused');assert(uv.fs_unlink(link))
assert(serve.verify_token('secret','secret') and not serve.verify_token('secret','secrex') and not serve.verify_token('secret','secret\0'))

-- A retained replacement must survive both stop and libuv's close callback.
assert(uv.fs_unlink(path));local file=assert(io.open(path,'w'));file:write('replacement');file:close()
assert(server:stop() and not server:stop());uv.run('nowait')
file=assert(io.open(path));assert(file:read('*a')=='replacement');file:close();assert(uv.fs_unlink(path))
server=nil;collectgarbage('collect');uv.run('nowait')
local lock_path=path..'.lock'
file=assert(io.open(lock_path,'w'));file:write('user file');file:close();assert(uv.fs_chmod(lock_path,384))
assert(not serve.listen{socket=path,handler=handler},'an unrelated lock-path file is not adopted')
file=assert(io.open(lock_path));assert(file:read('*a')=='user file');file:close();assert(uv.fs_unlink(lock_path))
assert(uv.fs_symlink(path,lock_path));assert(not serve.listen{socket=path,handler=handler},'a lock-path symlink is refused')
assert(uv.fs_lstat(lock_path).type=='link');assert(uv.fs_unlink(lock_path))

-- SIGKILL cannot unlink its socket. A private stale inode is recoverable,
-- while the live/file/link collision checks above retain their guarantees.
-- The kill lands as soon as the path shows up, which is the moment a crash
-- between bind and chmod would leave a 0755 socket nobody may recover: the
-- path must only ever appear already private. (Startup is slow under a loaded
-- ctest run, hence the long wait.)
local stale=proc.start('BOGGART_TEST_SOCKET='..quote(path)..' exec '..quote(uv.exepath())..' --eval tests/fixtures/control_stale.lua',40)
local until_stale=uv.hrtime()+35e9
repeat uv.run('nowait');if uv.fs_lstat(path)then break end;uv.sleep(1)until uv.hrtime()>until_stale
local first=assert(uv.fs_lstat(path));stale:kill('sigkill');stale:wait()
assert(first.mode%512==384,'the socket path is never visible before it is 0600')
assert(uv.fs_lstat(path),'crash leaves the owned socket inode')
-- A crash can also leave the bind side name behind; it is a stale socket of
-- ours and must not block the next listen.
assert(os.rename(path,path..'~'))
server=assert(serve.listen{socket=path,handler=handler});server:stop();uv.run('nowait')
assert(not uv.fs_lstat(path..'~'),'a stale side-name socket is recovered')
file=assert(io.open(path..'~','w'));file:write('user file');file:close()
assert(not serve.listen{socket=path,handler=handler},'a file at the side name is refused')
file=assert(io.open(path..'~'));assert(file:read('*a')=='user file');file:close();assert(uv.fs_unlink(path..'~'))

local function await(check)
  local deadline=uv.hrtime()+20e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('UDS callback deadline')
end
-- Collect an owner while native clients and pending writes still exist.
for i=1,12 do
  server=assert(serve.listen{socket=path,handler=handler})
  local client=uv.new_pipe(false);local connected,done=false,false
  client:connect(path,function(err)
    assert(not err,err);connected=true
    client:read_start(function(read_error,data)
      assert(not read_error,read_error)
      if not data then done=true;client:close()end
    end)
    client:write('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')
  end)
  await(function()return connected and server:clients()==1 end)
  server:broadcast('fixture',string.rep('q',65536))
  server=nil;collectgarbage('collect')
  await(function()return done end)
  assert(not uv.fs_stat(path),'GC removes only owned socket')
end

-- The path appears only once it accepts. Clients (ctl, bmux, the test
-- harnesses) wait for the socket path and then connect; a path linked into
-- place before listen() refused them in that gap, which a loaded machine
-- widens enough to fail suites (BTEST-33). A worker thread connects as fast
-- as it can whenever the path exists while this thread listens and stops 200
-- times; before the fix it saw 150-200 refusals a run, now none.
do
  local done=dir..'/race.done'
  local w=worker.spawn(string.format([[
    local uv=require 'uv';local path,done=%q,%q;local refused,accepted,served=0,0,nil
    worker.post('ready')
    while not uv.fs_stat(done) do
      local before=uv.fs_lstat(path)
      -- One connection per listener: the main thread does not accept while
      -- it sleeps, and a full backlog refuses for a reason of its own.
      if before and before.ino~=served then
        local p=uv.new_pipe(false);local res
        p:connect(path,function(err)res=err or true end)
        while res==nil do uv.run('once') end
        p:close();uv.run('nowait')
        if res==true then accepted=accepted+1;served=before.ino
        elseif tostring(res):find('ECONNREFUSED',1,true) then
          -- A connect that overlaps stop() is refused rightly; only a path
          -- that was there before and is the same socket after counts.
          local after=uv.fs_lstat(path)
          if after and after.ino==before.ino then refused=refused+1 end
        end
      end
    end
    worker.post(refused..' '..accepted)
  ]],path,done))
  assert(worker.recv(w,30000)=='ready')
  local failure
  for _=1,200 do
    local listener,err=serve.listen{socket=path,handler=handler}
    if not listener then failure=err;break end
    uv.sleep(1);listener:stop();uv.run('nowait')
  end
  file=assert(io.open(done,'w'));file:close()
  local counts=worker.recv(w,30000);assert(worker.join(w));assert(uv.fs_unlink(done))
  assert(not failure,'listen during the race: '..tostring(failure))
  local refused,accepted=tostring(counts):match('^(%d+) (%d+)$')
  assert(tonumber(refused)==0 and tonumber(accepted)>0,'a visible socket path refused connections ('..tostring(counts)..' refused/accepted)')
end

-- High-level routes share this transport; no bearer is needed for private UDS.
local control=require 'control';server=assert(control.start{socket=path})
assert(json.decode(request()).ok);control.stop();uv.run('nowait')

-- Application shutdown must close retained listeners before luv finalization.
local r=proc.run('BOGGART_TEST_SOCKET='..quote(path)..' '..quote(uv.exepath())..' --eval tests/fixtures/control_shutdown.lua',30)
assert(r.code==0,r.out);assert(not uv.fs_stat(path),'application shutdown removes retained socket')
local w=worker.spawn(string.format([[
  rawset(_G,'retained_control_listener',assert(serve.listen{socket=%q,
    handler=function()return 200,'{}'end}))
  worker.post('worker owns control listener')
]],path))
assert(worker.recv(w,30000)=='worker owns control listener');assert(worker.join(w))
assert(not uv.fs_stat(path),'worker shutdown removes retained socket')
assert(uv.fs_rmdir(dir));print('control_unix: permissions, real requests, native ctl, ownership, GC and shutdown pass')
return 0
