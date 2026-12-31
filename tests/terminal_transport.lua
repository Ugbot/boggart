local T=require 'terminal.transport';local uv=require 'uv'
local function response(body,extra)return 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: '..#body..'\r\n'..(extra or '')..'\r\n'..body end
local count,received=0
local parser=T.parser(false,nil,function(status,body)assert(status==200);count=count+1;received=body end)
for c in response('{"emoji":"🦊"}'):gmatch('.')do parser:feed(c)end
assert(count==1 and received=='{"emoji":"🦊"}');parser:eof()
for _,streaming in ipairs{false,true}do
  local refusal=T.parser(streaming,nil,function(status,body)assert(status==401 and body=='Denied')end)
  refusal:feed('HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\nDenied');refusal:eof()
end
-- BMUX-242: an error status with no Content-Length (another server's 401)
-- runs to the close and is reported by its status, not as a framing error
for _,streaming in ipairs{false,true}do
  local got
  local bare=T.parser(streaming,nil,function(status,body)got={status,body}end)
  bare:feed('HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain\r\n\r\nno ');bare:feed('entry')
  assert(got==nil,'a close-delimited body is not complete before the close')
  bare:eof()
  assert(got and got[1]==401 and got[2]=='no entry','a 401 without Content-Length reports 401')
end
local events={};local stream=T.parser(true,function(event,body)events[#events+1]={event,body}end,function()error('stream completed')end)
local bytes='HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n: hello\r\n\r\nevent: message\r\ndata: first\r\ndata: second\r\n\r\ndata: tail\n\n'
for c in bytes:gmatch('.')do stream:feed(c)end
assert(#events==2 and events[1][1]=='message' and events[1][2]=='first\nsecond' and events[2][2]=='tail')
local function rejects(bytes,sse,eof)
  local p=T.parser(sse,function()end,function()end)
  local ok=pcall(function()p:feed(bytes);if eof then p:eof()end end);assert(not ok,'malformed response accepted')
end
rejects(response('{}','Content-Length: 2\r\n'))
rejects(response('{}','Transfer-Encoding: chunked\r\n'))
rejects(response('{}','Content-Encoding: gzip\r\n'))
rejects((response('{}'):gsub('application/json','application/jsonp')))
rejects(response('{}')..'junk')
rejects(response('{}'):sub(1,-2),false,true)
rejects('HTTP/1.1 200 OK\r\nX: '..string.rep('x',T.MAX_HEADERS))
rejects('HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 99999999\r\n\r\n')
rejects('HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: '..string.rep('x',T.MAX_BODY+4097),true)
-- a line of megabytes comes in pieces: whole, in order, with what follows it, and
-- bounded while its end has not come
do
  local got={};local p=T.parser(true,function(_,body)got[#got+1]=body end,function()end)
  local long=('0123456789abcdef'):rep(200000)
  local text='HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: a\n\ndata: '..long..'\n\ndata: b\n\ndata: '..long..'\r\n\r\n'
  for at=1,#text,65536 do p:feed(text:sub(at,at+65535))end
  assert(#got==4 and got[1]=='a'and got[2]==long and got[3]=='b'and got[4]==long)
  local fed,ok=0,true
  while ok and fed<3*T.MAX_BODY do ok=pcall(p.feed,p,long:sub(1,65536));fed=fed+65536 end
  assert(not ok and fed<=T.MAX_BODY+3*65536,'a line with no end is refused at the limit')
end
if package.config:sub(1,1)=='\\'then return 0 end
local dir=dofile('tests/scratch_guard.lua').dir('transport');local socket=dir..'/sock'
local listener=uv.new_pipe(false);assert(listener:bind(socket));local peers={}
assert(listener:listen(16,function(error)
  assert(not error);local peer=uv.new_pipe(false);listener:accept(peer);peers[#peers+1]=peer
end))
local function await(check)
  local deadline=uv.hrtime()+2e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('transport test deadline')
end
local calls=0
local op=T.request({socket=socket,path='/idle',method='GET',timeout_ms=15},function(why)assert(why.kind=='timeout');calls=calls+1 end)
await(function()return op.done end);assert(calls==1 and op.pipe:is_closing() and op.timer:is_closing())
local cancel=T.request({socket=socket,path='/idle',method='GET'},function(why)assert(why.kind=='cancelled');calls=calls+1 end)
cancel:cancel();cancel:cancel();uv.run('nowait');assert(calls==2)
-- threads/1 paths and methods are accepted; anything that could end the
-- request line is not (BMUX-154).
for _,case in ipairs{{'POST','/threads/t_ab/approvals/perm:3'},{'GET','/threads/t_ab/files/src/x.txt'},
    {'GET','/threads/t_ab/files/a%20b.txt?max_bytes=10'},{'DELETE','/threads/t_ab?discard=1'},{'PATCH','/threads/t_ab'}}do
  local good=T.request({socket=socket,path=case[2],method=case[1]},function(why)assert(why.kind=='cancelled')end)
  good:cancel();uv.run('nowait');assert(good.done,case[1]..' '..case[2]..' accepted')
end
for _,case in ipairs{{'GET','/a b'},{'GET','/a\r\nX: y'},{'GET','/a#frag'},{'GET','/a\0'},{'PUT','/threads'},{'GET','relative'}}do
  assert(not pcall(T.request,{socket=socket,path=case[2],method=case[1]},function()end),case[1]..' '..case[2]..' refused')
end
-- a serve named by its host name: looked up without holding the loop, every
-- address tried (localhost is often ::1 first, where nothing listens here)
do
  local asked,peer=''
  local tcp=uv.new_tcp();assert(tcp:bind('127.0.0.1',0));local port=tcp:getsockname().port
  assert(tcp:listen(8,function(error)
    assert(not error);peer=uv.new_tcp();tcp:accept(peer)
    peer:read_start(function(_,data)
      asked=asked..(data or '')
      if asked:find('\r\n\r\n',1,true)then peer:write(response('{"ok":true}'))end
    end)
  end))
  local why,body,status
  local named=T.request({tcp={host='localhost',port=port},path='/x',method='GET',timeout_ms=20000},function(e,b,s)why,body,status=e,b,s end)
  assert(not named.done and body==nil,'the request returns before the name is looked up')
  await(function()return named.done end)
  assert(why==nil and status==200 and body=='{"ok":true}','a host name reaches the serve: '..tostring(why and why.message))
  assert(asked:find('Host: localhost:'..port..'\r\n',1,true),'the Host header is the name asked for')
  peer:close();tcp:close()
  local lookup,answer=uv.getaddrinfo
  uv.getaddrinfo=function(host,_,_,cb)assert(host=='build-host.example');answer=cb;return {} end
  local lost=T.request({tcp={host='build-host.example',port=port},path='/x',method='GET'},function(e)why=e end)
  answer('EAI_NONAME')
  assert(lost.done and why.kind=='transport' and why.message:find('cannot find the host build-host.example',1,true),'an unknown name says so')
  local dropped=T.request({tcp={host='build-host.example',port=port},path='/x',method='GET'},function(e)why=e end)
  dropped:cancel();answer(nil,{{addr='127.0.0.1'}})
  assert(why.kind=='cancelled' and dropped.pipe:is_closing(),'a cancel during the lookup is final')
  uv.getaddrinfo=lookup
  for _,host in ipairs{'','a b','a/b','-a','a\r\nX: y',('a'):rep(254)}do
    assert(not pcall(T.request,{tcp={host=host,port=port},path='/x',method='GET'},function()end),'not a host: '..host)
  end
end
local replacement
local pending=T.request({socket=socket,path='/idle',method='GET'},function(why)
  assert(why.kind=='closed');calls=calls+1
  replacement=T.request({socket=socket,path='/idle',method='GET'},function(e)assert(e.kind=='closed');calls=calls+1 end)
end)
T.shutdown();T.shutdown()
assert(pending.done and replacement.done and not replacement.pipe and calls==4,'shutdown gates callback-created replacement work')
for _,peer in ipairs(peers)do if not peer:is_closing()then peer:close()end end
listener:close();uv.run('nowait');uv.fs_unlink(socket);assert(uv.fs_rmdir(dir))
print('terminal_transport: fragmented JSON/SSE, strict bounded framing, truncation, deadlines and cancellation pass')
return 0
