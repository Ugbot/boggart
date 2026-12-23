-- Flood half of studio_latency.lua (BMUX-28): Studio's frame rate, loop gaps and
-- key-to-present latency while the attached pane scrolls as fast as it can.
-- studio_latency.lua owns the server, the pane and the key probe; `ctx` lends them.
local M={}
M.CAT_COPIES=16
local function quote(s)return "'"..s:gsub("'","'\\''").."'"end
-- Studio presents only a frame that differs from the last. Bare `yes` repeats
-- one line, so its scrolled screen never changes and there is nothing to
-- present; numbering the lines makes every frame a real one. The cat file is
-- numbered for the same reason.
function M.floods(dir,megabytes)
  local path=dir..'/flood.txt'
  local file=assert(io.open(path,'wb'))
  local pad=(' the quick brown fox jumps over the lazy dog'):rep(2)
  local line,written=0,0
  while written<megabytes*1e6 do
    local block={}
    for i=1,1000 do line=line+1;block[i]=string.format('%09d%s\n',line,pad)end
    local bytes=table.concat(block);assert(file:write(bytes));written=written+#bytes
  end
  assert(file:close())
  -- The fixture restarts a command that ends, so the cat has no fixed total:
  -- the report's byte count says how much went through the pane.
  return {{name='yes',command='yes | cat -n'},
    {name='cat',command='exec cat'..(' '..quote(path)):rep(M.CAT_COPIES),file=path,file_bytes=written}}
end
function M.run(ctx,floods,opts)
  local core,uv,measure,view=ctx.core,require 'uv',ctx.measure,ctx.view
  local function press(text)
    system._test_event{type='keypressed',key=text}
    system._test_event{type='textinput',text=text}
    system._test_event{type='keyreleased',key=text}
  end
  local function marker()
    local ox,oy=view:get_content_offset()
    return math.floor(ox+view.cw/2),
      math.floor(oy+view:header_height()+(view.history_rows+view.rows-1)*view.lh+view.lh/2)
  end
  local out={}
  for index,flood in ipairs(floods)do
    press(tostring(index))
    -- History fills and the view follows it to the bottom before the marker
    -- stops moving; only then can a pixel be armed.
    local stable,last=0,nil
    ctx.await(function()
      local x,y=marker()
      local origin=table.concat({x,y,view.history_rows},':')
      local still=view.history_rows>0 and math.abs(view.scroll.y-view.scroll.to.y)<.01 and origin==last
      stable=still and stable+1 or 0;last=origin
      return stable>=10
    end,flood.name..' flood fills history')
    local x,y=marker();system._test_present_probe(x,y)
    for i=1,opts.warmups do ctx.sample(i,x,y,marker)end
    local before=ctx.terminal()
    -- The gap between two turns of the loop is what a stall is: one long frame,
    -- or one long callback, both show here whichever thread or view caused it.
    local step,last_turn,longest,turns=core.step,nil,0,0
    core.step=function()
      local now=uv.hrtime()
      if last_turn then longest=math.max(longest,now-last_turn);turns=turns+1 end
      last_turn=now
      return step()
    end
    local raw,ok,why={},nil,nil
    local started,serial=uv.hrtime(),system._test_present_probe().serial
    ok,why=xpcall(function()
      local i=0
      repeat
        i=i+1;raw[i]=ctx.sample(opts.warmups+i,x,y,marker)
      until i>=opts.samples and uv.hrtime()-started>=opts.min_ns
    end,debug.traceback)
    local elapsed,presents=uv.hrtime()-started,system._test_present_probe().serial-serial
    core.step=step
    assert(ok,why)
    -- Read after the clock stops: the request itself takes turns of the loop.
    local after=ctx.terminal()
    assert(after.bytes>before.bytes,flood.name..' flood sent nothing')
    local latencies={};for i,s in ipairs(raw)do latencies[i]=s.latency_ns end
    local run={elapsed_ns=elapsed,presents=presents,bytes=after.bytes-before.bytes,longest_loop_gap_ns=longest,
      fps_cap=opts.fps,real_display=opts.real_display,latencies=latencies}
    local gate=measure.flood_gate(run)
    run.latencies=nil
    out[#out+1]={name=flood.name,command=flood.command,file_bytes=flood.file_bytes,loop_turns=turns,
      pixel={x=x,y=y},run=run,gate=gate,raw=raw}
    print(string.format('Flood %s: %.1f presented fps; longest loop gap %.1f ms; key-to-present p50 %.2f ms, p99 %s; %.0f MB/s; %s%s',
      flood.name,gate.presented_fps,longest/1e6,gate.latency_ns.p50/1e6,
      gate.latency_ns.p99 and string.format('%.2f ms',gate.latency_ns.p99/1e6)or 'n/a',gate.bytes_per_second/1e6,
      gate.verdict,#gate.invalid>0 and ' ('..table.concat(gate.invalid,'; ')..')'or ''))
  end
  press('0')
  return out
end
return M
