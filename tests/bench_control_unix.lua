-- Diagnostic only; no timing assertion. Run with the native CLI --eval.
-- Registered with label gate (BTEST-3): it checks 1100 health round trips.
if package.config:sub(1,1)=='\\' then print('bench_control_unix: skipped (Unix sockets under /tmp)');os.exit(77)end
local uv=require 'uv';local json=require 'json';local control=require 'control'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-rtt-XXXXXX'));local path=dir..'/control.sock'
local registrar=os.getenv('BMUX_BENCH_REGISTRAR')=='1'
local server
if registrar then
  local service=require('manualfleet').new{registry=require('fleet').default,clock=function()return uv.hrtime()/1e9 end}
  server=assert(serve.listen{socket=path,body_limit=32768,handler=function(req)return service:handle(req)end})
else server=assert(control.start{socket=path})end
-- Wall RTT on a shared machine mostly measures the scheduler, so the report
-- also gives process CPU per request and the durable evidence records each
-- request writes: on the full-policy route those records (start, admission,
-- terminal: three committed transactions) are most of the cost (BMUX-36).
local function evidence_rows()
  local db=bog.db;if not db then return nil end
  local ok,rows=pcall(db.query,db,'SELECT COUNT(*) AS n FROM evidence_events')
  return ok and rows and rows[1] and rows[1].n or nil
end
local samples={}
local cpu_start,rows_start
for i=1,1100 do
  if i==101 then cpu_start=os.clock();rows_start=evidence_rows()end
  local client=uv.new_pipe(false);local done=false;local received='';local start=uv.hrtime()
  client:connect(path,function(err)
    assert(not err,err)
    client:read_start(function(read_error,data)
      assert(not read_error,read_error)
      if data then received=received..data else
        local elapsed=(uv.hrtime()-start)/1000
        if i>100 then samples[#samples+1]=elapsed end
        done=true;client:close()
      end
    end)
    client:write('GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n')
  end)
  while not done do uv.run('once')end
  assert(received:find('200 OK',1,true) and received:find('"ok":true',1,true))
end
local cpu_us=(os.clock()-cpu_start)/1000*1e6
local rows_end=evidence_rows()
local evidence_per_request=rows_start and rows_end and (rows_end-rows_start)/1000 or json.null
if registrar then server:stop()else control.stop()end
uv.run('nowait');assert(uv.fs_rmdir(dir));table.sort(samples)
print(json.encode{benchmark='control_unix_health',transport='HTTP/1.1 over UDS',samples=#samples,warmup=100,
  unit='microseconds',cpu_per_request=cpu_us,evidence_records_per_request=evidence_per_request,min=samples[1],median=samples[500],p95=samples[950],p99=samples[990],max=samples[1000],
  route=registrar and 'manual Fleet registrar health' or 'full policy-scoped control health',
  scope='same-process libuv client/listener, connect through response EOF; no Studio frame scheduling or process startup'})
return 0
