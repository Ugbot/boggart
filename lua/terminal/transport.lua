-- Native control-server HTTP subset over libuv UDS, with bounded framing.
local uv=require 'uv'
local M={MAX_BODY=4*1024*1024,MAX_HEADERS=16384}
local active,shutting_down={},false
local Parser={};Parser.__index=Parser
local function fail(message)return error(message,0)end
function M.parser(stream,emit,complete,ready)
  return setmetatable({stream=stream,emit=emit,complete=complete,ready=ready,buffer='',event_bytes=0,data={}},Parser)
end
function Parser:feed(chunk)
  if self.done then return end
  -- A line of a stream can be megabytes long (a picture) and comes 64 KiB at a
  -- time: its pieces are joined once, when its end arrives.
  if self.streaming then
    local held=self.pieces;local n=(self.held or 0)+#chunk
    if not chunk:find('\n',1,true)then
      if n+#self.buffer+self.event_bytes>M.MAX_BODY+4096 then fail('SSE event too large')end
      if not held then held={};self.pieces=held end
      held[#held+1]=chunk;self.held=n;return
    end
    if held then held[#held+1]=chunk;chunk=table.concat(held);self.pieces,self.held=nil,nil end
  end
  self.buffer=self.buffer..chunk
  if not self.headers then
    local at=self.buffer:find('\r\n\r\n',1,true)
    if not at then if #self.buffer>M.MAX_HEADERS then fail('response headers too large')end;return end
    if at+3>M.MAX_HEADERS then fail('response headers too large')end
    local head=self.buffer:sub(1,at-1);self.buffer=self.buffer:sub(at+4)
    local status,rest=head:match('^HTTP/1%.[01] (%d%d%d) [^\r\n]*\r\n(.*)$')
    if not status then fail('invalid HTTP response')end
    self.status=tonumber(status);local headers={}
    for line in (rest..'\r\n'):gmatch('(.-)\r\n')do
      local key,value=line:match('^([%w-]+):[ \t]*(.-)[ \t]*$')
      if not key or value:find('[%z\1-\8\10-\31\127]')then fail('invalid response header')end
      key=key:lower();if headers[key]then fail('duplicate response header')end;headers[key]=value
    end
    if headers['transfer-encoding'] or headers['content-encoding']then fail('unsupported response encoding')end
    local length=headers['content-length'];local content=(headers['content-type'] or ''):lower()
    self.streaming=self.stream and self.status==200
    if self.streaming then
      if length or not content:match('^text/event%-stream[; ]*$')then fail('invalid SSE response')end
    elseif not length and (self.status<200 or self.status>=300) then
      -- An error status with no Content-Length (a proxy's or another
      -- server's 401, say): the body runs to the close. Its status is the
      -- answer, so report it rather than a framing error (BMUX-242).
      self.to_eof=true
    else
      if not length or not length:match('^%d+$') or #length>10 then fail('invalid response length')end
      self.length=tonumber(length);if self.length>M.MAX_BODY then fail('response body too large')end
      if self.status>=200 and self.status<300 and content~='application/json' and not content:match('^application/json%s*;')then fail('expected JSON response')end
    end
    self.headers=headers
    if self.ready then self.ready(self.status,headers)end
  end
  if self.to_eof then
    if #self.buffer>M.MAX_BODY then fail('response body too large')end
    return
  end
  if not self.streaming then
    if #self.buffer>self.length then fail('bytes after response body')end
    if #self.buffer==self.length then self.done=true;self.complete(self.status,self.buffer);self.buffer=''end
    return
  end
  while not self.done do
    local at=self.buffer:find('\n',1,true)
    if not at then break end
    local line=self.buffer:sub(1,at-1):gsub('\r$','');self.buffer=self.buffer:sub(at+1)
    self.event_bytes=self.event_bytes+at
    if self.event_bytes>M.MAX_BODY+4096 then fail('SSE event too large')end
    if line==''then
      if #self.data>0 then
        local payload=table.concat(self.data,'\n')
        if #payload>M.MAX_BODY then fail('SSE data too large')end
        local event=self.event or 'message';self.data={};self.event=nil;self.event_bytes=0
        self.emit(event,payload)
      else self.event=nil;self.event_bytes=0 end
    elseif line:sub(1,1)~=':'then
      local key,value=line:match('^([^:]+): ?(.*)$')
      if key=='data'then self.data[#self.data+1]=value
      elseif key=='event'then if #value>128 or value:find('[%z\1-\31\127]')then fail('invalid SSE event name')end;self.event=value end
    end
  end
  if #self.buffer+self.event_bytes>M.MAX_BODY+4096 then fail('SSE event too large')end
end
function Parser:eof()
  if not self.done and self.to_eof then
    self.done=true;self.complete(self.status,self.buffer);self.buffer='';return
  end
  if not self.done then fail(self.streaming and 'stream disconnected' or 'truncated HTTP response')end
end
local function close(handle)
  if handle and not handle:is_closing()then handle:close()end
end
local Operation={};Operation.__index=Operation
function Operation:finish(why,body,status)
  if self.done then return end
  self.done=true;self.error=why
  active[self]=nil
  if self.parser then self.parser.done=true;self.parser.buffer='';self.parser.pieces=nil;self.parser.data={}end
  close(self.timer);close(self.pipe)
  if self.lookup then pcall(uv.cancel,self.lookup);self.lookup=nil end
  local callback=self.callback;self.callback=nil
  if callback then local ok,err=pcall(callback,why,body,status);if not ok then self.callback_error=tostring(err):sub(1,256)end end
end
function Operation:cancel()self:finish({kind='cancelled',message='request cancelled'})end
-- Native executable teardown calls this BEFORE lua_close: luv loop_gc may
-- deliver cancelled connects after their timer/pipe userdata were finalized.
-- Close the admission gate first, including callback-created replacement work.
function M.shutdown()
  if shutting_down then return end;shutting_down=true
  local pending={};for op in pairs(active)do pending[#pending+1]=op end
  for _,op in ipairs(pending)do op:finish({kind='closed',message='control transport shutting down'})end
end
local function guarded(op,fn,...)
  if op.done then return end
  local ok,why=pcall(fn,...)
  if not ok then op:finish({kind='protocol',message=tostring(why):sub(1,256)})end
end
local function literal(host)return host:match('^%d+%.%d+%.%d+%.%d+$') or host:match('^[%x:]*:[%x:]*$')end
-- connect to a host by name: looked up by the loop's own threads, so nothing
-- here waits for a name server, then each address the name has in turn (a name
-- often has an IPv6 address the serve does not listen on). The request's
-- deadline covers all of it.
local function connect_named(op,host,port,connected)
  op.lookup=assert(uv.getaddrinfo(host,nil,{socktype='stream'},function(why,found)
    op.lookup=nil
    if op.done then return end
    if why or #found==0 then
      op:finish({kind='transport',message='cannot find the host '..host..(why and ' ('..tostring(why)..')' or '')});return
    end
    local at=0
    local function next_address(last)
      if op.done then return end
      at=at+1
      if not found[at] then connected(last);return end
      if at>1 then close(op.pipe);op.pipe=uv.new_tcp()end
      local ok,started,refused=pcall(op.pipe.connect,op.pipe,found[at].addr,port,function(failed)
        if failed then next_address(failed)else connected()end
      end)
      if not ok or not started then next_address(refused or started or 'connect failed')end
    end
    guarded(op,next_address)
  end))
end
function M.request(opts,callback)
  assert(type(callback)=='function','request callback required')
  -- A private UDS, or (opts.tcp={host,port}) an IP address or host name and
  -- port for a TCP serve that carries a bearer token (lua/threadcli.lua).
  local tcp=opts.tcp
  if tcp then
    assert(type(tcp)=='table' and type(tcp.host)=='string' and (literal(tcp.host) or #tcp.host<=253 and tcp.host:match('^%w[%w.-]*$'))
      and math.type(tcp.port)=='integer' and tcp.port>0 and tcp.port<65536,'invalid TCP address')
  else
    assert(type(opts.socket)=='string' and opts.socket:sub(1,1)=='/' and #opts.socket<=91 and not opts.socket:find('%z'),'invalid UDS path')
  end
  -- The threads/1 routes use PATCH and DELETE, and their paths carry ask ids
  -- (perm:3), file paths (src/x.txt) and percent escapes. The request line is
  -- built by concatenation, so nothing that could end it (space, CR, LF, NUL,
  -- '#') is ever allowed.
  assert(opts.method=='GET' or opts.method=='POST' or opts.method=='PATCH' or opts.method=='DELETE','unsupported control method')
  assert(type(opts.path)=='string' and #opts.path<=4096 and opts.path:match('^/[%w_/%-?=&.~:%%+,@]*$'),'invalid control path')
  assert(opts.body==nil or type(opts.body)=='string' and #opts.body<=M.MAX_BODY,'invalid request body')
  assert(opts.token==nil or type(opts.token)=='string' and #opts.token>0 and #opts.token<=4096 and not opts.token:find('[%z\1-\32\127]'),'invalid bearer token')
  local extra=''
  for name,value in pairs(opts.headers or {})do
    assert(type(name)=='string' and name:match('^X%-[%w-]+$') and type(value)=='string' and #value<=256 and not value:find('[%z\1-\31\127]'),'invalid request header')
    extra=extra..name..': '..value..'\r\n'
  end
  local timeout=opts.timeout_ms or 5000
  assert(type(timeout)=='number' and timeout%1==0 and timeout>=1 and timeout<=60000,'invalid request deadline')
  if shutting_down then
    local op=setmetatable({callback=callback},Operation)
    op:finish({kind='closed',message='control transport shutting down'});return op
  end
  local op=setmetatable({pipe=tcp and uv.new_tcp() or uv.new_pipe(false),timer=uv.new_timer(),callback=callback},Operation)
  active[op]=true
  op.parser=M.parser(opts.stream,function(event,data)
    if op.done then return end
    if opts.on_event then opts.on_event(event,data)end
    if op.timer then close(op.timer);op.timer=nil end -- only first complete event, not headers/comments
  end,function(status,body)op:finish(nil,body,status)end,opts.on_headers)
  op.timer:start(timeout,0,function()op:finish({kind='timeout',message='control request deadline exceeded'})end)
  guarded(op,function()
    local function connected(why)
      if op.done then return end
      if why then op:finish({kind='transport',message='control socket connect failed'});return end
      guarded(op,function()
        -- Grow small Unix socket buffers at both ends; keep larger OS/user
        -- settings. Refusal is only a missed performance hint, not an error.
        local receive=op.pipe:recv_buffer_size()
        if receive and receive<256*1024 then op.pipe:recv_buffer_size(256*1024)end
        local send=op.pipe:send_buffer_size()
        if send and send<256*1024 then op.pipe:send_buffer_size(256*1024)end
        assert(op.pipe:read_start(function(error,data)
          if op.done then return end
          if error then op:finish({kind='transport',message='control socket read failed'})
          elseif data then guarded(op,op.parser.feed,op.parser,data)
          elseif not op.parser.headers and op.parser.buffer=='' then
            -- Closed without a byte of reply: the connection was dropped (a
            -- connect left in the backlog of a listener that closed), not a
            -- malformed answer, so callers that re-probe a starting server
            -- see the same kind as a refused connect.
            op:finish({kind='transport',message='control socket closed before a response'})
          else guarded(op,op.parser.eof,op.parser)end
        end))
        local body=opts.body or ''
        local host=tcp and ((tcp.host:find(':',1,true) and '['..tcp.host..']' or tcp.host)..':'..tcp.port) or 'localhost'
        local request=opts.method..' '..opts.path..' HTTP/1.1\r\nHost: '..host..'\r\n'
          ..(opts.token and 'Authorization: Bearer '..opts.token..'\r\n' or '')..extra
          ..'Content-Type: application/json\r\nContent-Length: '..#body..'\r\n\r\n'..body
        assert(op.pipe:write(request,function(error)
          if error then op:finish({kind='transport',message='control socket write failed'})end
        end))
      end)
    end
    if tcp and not literal(tcp.host) then connect_named(op,tcp.host,tcp.port,connected)
    elseif tcp then op.pipe:connect(tcp.host,tcp.port,connected) else op.pipe:connect(opts.socket,connected) end
  end)
  return op
end
return M
