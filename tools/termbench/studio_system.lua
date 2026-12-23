-- Child of system.lua: observe the first actual terminal frame, then leave the
-- normal app idle. No benchmark polling thread/timer remains after readiness.
local core=require 'core';local uv=require 'uv';local json=require 'json'
local measure=assert(loadfile((os.getenv('BOGGART_STUDIO_SCRIPT'):gsub('studio_system%.lua$','measure.lua'))))()
local socket=assert(os.getenv('BMUX_SYSTEM_SOCKET'))
local ready=assert(os.getenv('BMUX_SYSTEM_READY'))
local expected=assert(tonumber(os.getenv('BMUX_SYSTEM_PANES')))
-- Optional bounded boundary evidence, never request bodies/tokens or payloads.
local control_trace=os.getenv('BMUX_SYSTEM_DIAGNOSTICS')=='1'and {}or nil
local control_count=0
local transport=require 'terminal.transport';local request=transport.request
if control_trace then
  transport.request=function(opts,callback)
    control_count=control_count+1
    if #control_trace>=512 then return request(opts,callback)end
    local row={method=opts.method,path=opts.path,stream=opts.stream==true,start_ns=uv.hrtime(),bytes=0,reads=0,events=0}
    control_trace[#control_trace+1]=row
    local copy={};for k,v in pairs(opts)do copy[k]=v end
    copy.on_headers=function(status,...)
      row.status=status;row.headers_ns=uv.hrtime()
      if opts.on_headers then opts.on_headers(status,...)end
    end
    if opts.on_event then copy.on_event=function(event,data)
      row.events=row.events+1;row.first_event_ns=row.first_event_ns or uv.hrtime()
      opts.on_event(event,data)
    end end
    local op=request(copy,function(why,...)
      row.done_ns=uv.hrtime();row.error=why and why.kind or nil
      callback(why,...)
    end)
    if op.parser then
      local feed=op.parser.feed
      op.parser.feed=function(parser,data)
        row.bytes=row.bytes+#data;row.reads=row.reads+1;row.last_read_ns=uv.hrtime()
        feed(parser,data);row.expected_bytes=parser.length;row.buffered_bytes=#parser.buffer
      end
    end
    return op
  end
end
local function save_control_trace()
  if not control_trace then return end
  transport.request=request
  local f=assert(io.open(ready..'.control.json','wb'))
  assert(f:write(json.encode{pid=uv.os_getpid(),ns=uv.hrtime(),panes=expected,
    loop=system.loop_stats(),request_count=control_count,truncated=control_count>#control_trace,requests=control_trace},'\n'));assert(f:close())
end
local tracing=os.getenv('BOGGART_STUDIO_STARTUP_TRACE')=='1'
local milestones={}
local resumes={}
local resume=coroutine.resume
local resume_count=0
if os.getenv('BOGGART_STUDIO_COROUTINE_TRACE')=='1'then
  assert(tracing,'coroutine trace requires startup trace')
  coroutine.resume=function(co,...)
    local started=uv.hrtime();local result=table.pack(resume(co,...));local finished=uv.hrtime()
    resume_count=resume_count+1
    if #resumes<128 then
      resumes[#resumes+1]={start_ns=started,end_ns=finished,elapsed_ns=finished-started,
        stack=debug.traceback(co):sub(1,4096),status=coroutine.status(co)}
    end
    return table.unpack(result,1,result.n)
  end
end
local function mark(name)
  if tracing and not milestones[name]then milestones[name]=uv.hrtime()end
end
mark('script_loaded')
if tracing then
  local step,begin=core.step,renderer.begin_frame
  core.step=function(...)
    mark('first_step_enter');core.step=step;return step(...)
  end
  renderer.begin_frame=function(...)
    mark('first_draw_enter');renderer.begin_frame=begin;return begin(...)
  end
end
local joined,first_frame,view
local original_end=renderer.end_frame
local function fail(why)save_control_trace();io.stderr:write(tostring(why),'\n');os.exit(1)end
system.set_window_size(1000,800)
renderer.end_frame=function()
  local ok,why=xpcall(function()
    mark('first_present_enter')
    if not first_frame and joined and view and view.remote.snapshot and view.size.x>0 then
      mark('terminal_probe_armed')
      local x,y=view:get_content_offset()
      system._test_present_probe(math.floor(x+view.cw/2),math.floor(y+view:header_height()+view.lh/2))
    end
    original_end()
    mark('first_present_return')
    mark('first_draw_return')
    if not first_frame then
      local p=system._test_present_probe()
      if p.valid and p.rgba[1]==0 and p.rgba[2]==64 and p.rgba[3]==192 and p.rgba[4]==255 then
        first_frame=p;system._test_present_probe(false);renderer.end_frame=original_end
      end
    end
  end,debug.traceback)
  if not ok then fail(why)end
end
core.add_thread(function()
  local ok,why=xpcall(function()
    local done,problem=false
    mark('join_requested')
    require('core.bmuxlayout').join(socket,nil,function(e,s)
      joined=s;problem=e;done=true;mark('join_callback');coroutine.resume=resume
    end)
    -- Attachments are served one at a time, so their total time scales with the
    -- host's speed and the pane count. A deadline on the total fails a slow but
    -- healthy host; only a stretch without progress means an attachment is stuck.
    local overdue=measure.progress_deadline(uv.hrtime(),30e9,120e9);local diagnostic={}
    local why_overdue
    while true do
      if problem then error(problem.message)end
      local live,total=0,0
      if done and joined then
        diagnostic.errors={}
        for _,v in pairs(joined.pool)do
          total=total+1
          if v.remote and v.remote.snapshot and v.remote:status()=='read-only'then live=live+1 end
          if v.remote and v.remote:status()~='read-only' and #diagnostic.errors<4 then
            diagnostic.errors[#diagnostic.errors+1]={status=v.remote:status(),error=v.remote.error,id=v.remote.id}
          end
        end
        view=core.active_view
        if view and view.remote then
          -- The fixed benchmark window fits the 24-row fixture. Explicit top
          -- position avoids startup scroll interpolation moving the marker.
          view.scroll.y=0;view.scroll.to.y=0
        end
      end
      diagnostic.total=total;diagnostic.live=live;diagnostic.frame=first_frame or system._test_present_probe()
      if first_frame and total==expected and live==expected then
        save_control_trace()
        assert(view.cols==80 and view.rows==24 and view.history_rows==0,'unexpected fixture geometry')
        local function identify(path)
          local f=io.open(path,'rb')
          if not f then return {kind='embedded; executable hash identifies asset'}end
          local identity={kind='file',path=path,sha256=require('hash_c').sha256(f:read('a'))}
          f:close();return identity
        end
        local core_source=identify(DATADIR..'/core/init.lua')
        local font_assets={}
        for _,name in ipairs{'font.ttf','monospace.ttf','icons.ttf'}do
          font_assets[name]=identify(DATADIR..'/fonts/'..name)
        end
        local out={schema=1,pid=uv.os_getpid(),panes=total,attached=live,first_present_ns=first_frame.ns,
          core_source=core_source,
          font_assets=font_assets,font_scope='bundled requested fonts; OS-selected fallback faces are not fingerprinted',
          home=os.getenv('HOME'),store=bog.paths.data,
          all_attached_ns=uv.hrtime(),first_frame=first_frame,cols=view.cols,rows=view.rows,
          startup_milestones=tracing and milestones or nil,
          startup_resumes=#resumes>0 and resumes or nil,
          startup_resume_count=resume_count,startup_resumes_truncated=resume_count>#resumes,
          frame_limit=require('core.config').fps,window_points={1000,800},
          native_sources=require('terminal').source(),renderer_sources=renderer.terminal_sources()}
        -- A signal observer adds no idle wakeup/poll. Parent requests normal
        -- client detach/quit after sampling instead of killing a live window.
        local stop=uv.new_signal()
        stop:start('sigusr1',function()
          joined:disconnect();stop:stop();stop:close();core.quit(true)
        end)
        local f=assert(io.open(ready..'.tmp','wb'));assert(f:write(json.encode(out),'\n'));assert(f:close())
        assert(uv.fs_rename(ready..'.tmp',ready))
        return
      end
      why_overdue=overdue(uv.hrtime(),live+(first_frame and 1 or 0))
      if why_overdue then break end
      coroutine.yield(0)
    end
    error('system benchmark Studio readiness deadline ('..why_overdue..'); '..json.encode(diagnostic))
  end,debug.traceback)
  if not ok then fail(why)end
end)
