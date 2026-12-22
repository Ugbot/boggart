-- BMUX-325: tmux-style named-session verbs for saved bmux sessions.
--   * a running server's session lists as live and cannot be renamed or killed
--   * once it stops: ls lists it as saved, rename moves it (refused onto a
--     name that exists), kill deletes it, a missing name is an error
--   * the real CLI: `boggart bmux ls | rename | kill` on the same store, with
--     usage errors for wrong arity
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local control=require 'control';local Journal=require 'bmux.journal'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-named-XXXXXX'))
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function names()
  local out={};for _,r in ipairs(Journal.list())do out[#out+1]=r.name..(r.live and '*' or '')end
  return table.concat(out,',')
end
local function cli(words)
  -- the exit code rides on the output: the loop's SIGCHLD handling can reap
  -- the child before pclose sees its status
  local p=assert(io.popen('BOGGART_HOME='..q(os.getenv('BOGGART_HOME'))..' '..q(uv.exepath())..' bmux '..words..' 2>&1; echo "EXIT:$?"'))
  local text=p:read('a');p:close()
  local body,code=text:match('^(.*)EXIT:(%d+)%s*$')
  return body or text,tonumber(code)
end
local ok,why=xpcall(function()
  for _,r in ipairs(Journal.list())do assert(Journal.remove(r.name))end -- a rerun starts clean
  assert(control.start{socket=dir..'/sock',session='alpha'})
  assert(control.journal and control.journal.claimed,'the server owns alpha')
  assert(control.journal:flush())
  local rows=Journal.list()
  assert(#rows==1 and rows[1].name=='alpha' and rows[1].live and rows[1].pid==uv.os_getpid() and rows[1].bytes>0,'a running session is live: '..names())
  local r,e=Journal.rename('alpha','beta');assert(not r and e.status==409 and e.message:find('live',1,true),'no rename under a live server')
  r,e=Journal.remove('alpha');assert(not r and e.status==409,'no kill under a live server')
  local text,code=cli('ls');assert(code==0 and text:find('alpha\tlive (pid '..math.tointeger(uv.os_getpid())..')',1,true),'CLI ls shows live: '..text)
  control.stop();uv.run('nowait')
  assert(names()=='alpha','stopped: saved, not live')
  -- a second saved session to collide with
  assert(control.start{socket=dir..'/sock2',session='gamma'});control.stop();uv.run('nowait')
  assert(names()=='alpha,gamma')
  r,e=Journal.rename('alpha','gamma');assert(not r and e.status==409 and e.message:find('already exists',1,true),'rename onto an existing name')
  assert(names()=='alpha,gamma','a refused rename changes nothing')
  r,e=Journal.rename('nope','x');assert(not r and e.status==404)
  local before=bog.store.kv_get('bmux.session.v1:alpha')
  assert(Journal.rename('alpha','beta'))
  assert(names()=='beta,gamma' and bog.store.kv_get('bmux.session.v1:beta')==before,'the checkpoint moved intact')
  assert(bog.store.kv_get('bmux.owner.v1:alpha')==nil and bog.store.kv_get('bmux.owner.v1:beta')==nil,'no owner claim left behind')
  -- the renamed session restores under its new name
  assert(control.start{socket=dir..'/sock3',session='beta'})
  assert(control.journal.restored and not control.journal.blocked,'beta restores')
  control.stop();uv.run('nowait')
  -- the CLI
  text,code=cli('ls');assert(code==0 and text:find('beta\tsaved',1,true)and text:find('gamma\tsaved',1,true),text)
  text,code=cli('rename beta delta');assert(code==0 and text:find('renamed beta to delta',1,true),text)
  text,code=cli('kill gamma');assert(code==0 and text:find('killed gamma',1,true),text)
  text,code=cli('kill gamma');assert(code~=0 and text:find('No saved session named gamma',1,true),'kill a missing name: '..text)
  text,code=cli('rename onlyone');assert(code==2 and text:find('usage: boggart bmux ls',1,true),text)
  assert(names()=='delta')
  text,code=cli('kill delta');assert(code==0)
  text,code=cli('ls');assert(code==0 and text:find('no saved bmux sessions',1,true),text)
end,debug.traceback)
pcall(control.stop);uv.run('nowait')
os.execute('rm -rf '..q(dir))
assert(ok,why)
print('bmux_named_sessions: ls (live and saved), rename, kill, owner guard, CLI pass')
return 0
