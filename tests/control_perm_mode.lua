-- The approval mode governs the model's tool calls, not the operator's control
-- plane. With config.perm.mode=manual persisted, serve once answered 403
-- "approval required or rejected" to every route, /health included, because a
-- route was admitted like a tool call that needed a human and serve has no one
-- to ask; chat mode denied them outright. bmux could not connect at all.
-- Authentication and the client's capability scope still apply.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local proc=require 'proc'
local perm=require 'perm';local control=require 'control'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-perm-mode-XXXXXX'));local socket=dir..'/sock'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function get(path,method)
  local r=proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' -X '..(method or 'GET')
    ..' -w "\\n%{http_code}" http://localhost'..path,8)
  assert(r.code==0,r.out)
  local body,code=r.out:match('^(.*)\n(%d+)$')
  return tonumber(code),body
end
local ok,why=xpcall(function()
  for _,mode in ipairs{'manual','chat','smart'}do
    perm.set_mode(mode)
    assert(bog.store.kv_get(perm.MODE_KEY)==mode and perm.state().mode==mode)
    assert(control.start{socket=socket})
    -- Repeated reads are how clients poll; the model's doom-loop guard must
    -- not turn the fourth identical read into an approval prompt either.
    for i=1,4 do
      local code,body=get('/health');assert(code==200,mode..' /health #'..i..' -> '..code..' '..body)
      assert(json.decode(body).ok==true)
    end
    local code,body=get('/fleet');assert(code==200,mode..' /fleet -> '..code..' '..body)
    assert(json.decode(body).host_id)
    -- The persisted mode still means what it says for the model.
    assert(perm.policy_for('bash')==(mode=='chat'and 'deny'or 'ask'),'model tools still gated in '..mode)
    -- An explicit global deny is policy, not an approval prompt: it still binds.
    local policy=perm.state().tool_policy;policy['control:GET:/fleet']='deny'
    code=get('/fleet');policy['control:GET:/fleet']=nil
    assert(code==403,mode..' explicit deny of a route still refuses it')
    control.stop();uv.run('nowait')
    -- A scoped client keeps its scope: only what it was granted is reachable.
    assert(control.start{socket=socket,capabilities={'control:GET:/health'}})
    assert(get('/health')==200,mode..' scoped /health')
    assert(get('/fleet')==403,mode..' scoped client stays scoped')
    -- bmux says why it was refused instead of a bare refusal.
    local app=require('bmux.tui').new{socket=socket};app:start()
    local deadline=uv.hrtime()+5e9
    repeat uv.run('nowait');uv.sleep(1)until app.message or uv.hrtime()>deadline
    assert(app.status=='disconnected'and tostring(app.message):find('(403: ',1,true),tostring(app.message))
    app:close()
    control.stop();uv.run('nowait')
  end
end,debug.traceback)
control.stop();uv.run('nowait');pcall(uv.fs_rmdir,dir)
perm.set_mode('smart')
if not ok then io.stderr:write(why,'\n');os.exit(1)end
print('control_perm_mode: ok')
