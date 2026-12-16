-- approvals_inbox: one approval inbox over every source (BMUX-163). A serve
-- ask (perm.track, as a serve turn parks one) and a Fleet agent waiting for
-- approval (a roster row with a request and an approve capability) are both
-- listed by GET /approvals over real HTTP (control on a unix socket), with
-- distinct ids and thread ids. POST allow on the Fleet item reaches the
-- agent's own approve, which completes its write, and the item goes; the same
-- id again is 409 stale_request. approval:new and approval:resolved go out
-- once per item (on the bus, which /events mirrors). An idle inbox is
-- {"approvals":[]}.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local proc=require 'proc'
local control=require 'control';local perm=require 'perm';local fleet=require 'fleet'
local dir=assert(uv.fs_mkdtemp('/tmp/bog-inbox-XXXXXX'));local socket=dir..'/sock'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function http(method,path,body)
  local data=body and (" -H 'content-type: application/json' --data-binary "..q(json.encode(body)))or ''
  local r=proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' -X '..method..data
    ..' -w "\\n%{http_code}" http://localhost'..path,8)
  assert(r.code==0,r.out)
  local text,code=r.out:match('^(.*)\n(%d+)$')
  local okj,dec=pcall(json.decode,text)
  return tonumber(code),okj and dec or text,text
end
local fails=0
local function ck(c,msg)if not c then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return c end
local function eq(a,b,msg)return ck(a==b,string.format('%s (got %s, want %s)',msg,tostring(a),tostring(b)))end

local news,resolved={},{}
local h1=bog.events.on('approval:new',function(_,d)news[#news+1]=d end)
local h2=bog.events.on('approval:resolved',function(_,d)resolved[#resolved+1]=d end)

local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  local s,b,raw=http('GET','/approvals')
  eq(s,200,'GET /approvals')
  eq(raw,'{"approvals":[]}','an idle serve has an empty inbox')

  -- a serve turn's ask, the way serveloop tags one
  local rec=perm.request('write',{path=dir..'/serve.txt',content='from serve\n'})
  rec.serve_job,rec.thread_id,rec.durable,rec.deadline='job-1','t_aaaa',true,os.time()+600
  perm.track(rec)

  -- a Fleet agent waiting for approval; its approve completes its write
  local wrote
  local reg=fleet.default
  local agent=reg:register{provider='test',name='writer',cwd=dir}
  reg:bind(agent.id,agent.generation,{approve=function(r,payload)
    if payload.decision=='approve' then
      local f=assert(io.open(dir..'/fleet.txt','w'));f:write('from fleet\n');f:close();wrote=true
    end
    reg:update(r.id,r.generation,{state='running',request=false})
    return true,'cmd-1'
  end})
  reg:update(agent.id,agent.generation,{state='waiting_for_approval',
    request={id='req-7',name='write',summary='fleet.txt'},capabilities={approve=true}})

  s,b=http('GET','/approvals')
  eq(s,200,'GET /approvals with two pending')
  local items=type(b)=='table'and b.approvals or {}
  eq(#items,2,'both asks are listed')
  local serve_item,fleet_item
  for _,it in ipairs(items)do
    if it.source=='serve' then serve_item=it elseif it.source=='fleet' then fleet_item=it end
  end
  ck(serve_item and fleet_item,'one serve item and one fleet item')
  if serve_item and fleet_item then
    ck(serve_item.id~=fleet_item.id,'distinct ids')
    eq(serve_item.thread_id,'t_aaaa','the serve ask carries its thread')
    eq(fleet_item.thread_id,json.null,'the fleet agent has no thread (no session)')
    ck(serve_item.thread_id~=fleet_item.thread_id,'distinct thread ids')
    eq(fleet_item.agent_id,agent.id,'the fleet item names its agent')
    eq(serve_item.tool,'write','tool');eq(fleet_item.tool,'write','fleet tool')
    ck(type(serve_item.diff)=='table'and serve_item.diff.hunk and serve_item.diff.hunk[1]
      and serve_item.diff.hunk[1][1]=='+','the serve ask carries its hunk')
    eq(serve_item.deadline,rec.deadline,'the serve ask carries its deadline')
    -- one shape: the same keys on every item
    for _,k in ipairs{'id','source','thread_id','agent_id','tool','summary','diff','created','deadline','state'}do
      ck(serve_item[k]~=nil and fleet_item[k]~=nil,'both items have `'..k..'`')
    end

    s,b=http('POST','/approvals/'..fleet_item.id,{decision='always'})
    eq(s,400,'always is refused for a Fleet agent')
    s,b=http('POST','/approvals/'..fleet_item.id,{decision='allow'})
    eq(s,200,'allow the fleet item')
    ck(wrote,'the agent received the approval and wrote its file')
    s,b=http('GET','/approvals')
    eq(#(b.approvals or {}),1,'the fleet item is gone')
    s,b=http('POST','/approvals/'..fleet_item.id,{decision='allow'})
    eq(s,409,'the same id again')
    eq(type(b)=='table'and b.code,'stale_request','is stale_request')

    -- deny the serve ask
    s,b=http('POST','/approvals/'..serve_item.id,{decision='nope'})
    eq(s,400,'an unknown decision is a bad request')
    s,b=http('POST','/approvals/'..serve_item.id,{decision='deny'})
    eq(s,200,'deny the serve ask')
    eq(rec.decision,'reject','the waiter sees a reject')
    perm.settle(rec)
    eq(bog.store.kv_get('approval:'..serve_item.id),nil,'its waitpoint is gone once it settles')
    s,b=http('POST','/approvals/'..serve_item.id,{decision='allow'})
    eq(s,409,'a decided serve ask is stale')
    s,b,raw=http('GET','/approvals')
    eq(raw,'{"approvals":[]}','the inbox is empty again')

    local function count(list,id)local n=0;for _,e in ipairs(list)do if e.id==id then n=n+1 end end;return n end
    eq(count(news,serve_item.id),1,'approval:new once for the serve ask')
    eq(count(news,fleet_item.id),1,'approval:new once for the fleet ask')
    eq(count(resolved,serve_item.id),1,'approval:resolved once for the serve ask')
    eq(count(resolved,fleet_item.id),1,'approval:resolved once for the fleet ask')
  end
  reg:retire(agent.id,agent.generation,'stopped')
end,debug.traceback)
bog.events.off(h1);bog.events.off(h2)
control.stop();uv.run('nowait');pcall(os.remove,socket);pcall(os.remove,dir..'/fleet.txt');pcall(uv.fs_rmdir,dir)
if not ok then io.stderr:write(why,'\n');os.exit(1)end
if fails>0 then io.write('FAIL approvals_inbox: ',fails,' check(s)\n');os.exit(1)end
print('approvals_inbox: ok')
