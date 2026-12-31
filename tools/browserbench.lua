-- What a browser pane costs and how quickly it answers, over the whole path:
-- Studio's event -> boggart serve -> an installed Chrome -> its picture ->
-- Studio's present. The numbers in docs/adr/studio-browser-pane.md come from it.
--
--   HOME=<scratch> BOGGART_HOME=<scratch>/.boggart SDL_VIDEODRIVER=dummy \
--     BOGGART_SCALE=2 BOGGART_STUDIO_SCRIPT=tools/browserbench.lua ./boggart-studio .
--
-- BENCH_SECONDS (5) for each phase, BENCH_SAMPLES (60) for each latency,
-- BENCH_SHOT=<path.bmp> saves the window. No window opens: with SDL's dummy
-- driver Studio draws in software, so its CPU here is more than on a GPU.
local core=require 'core'
core.add_thread(function()
  local uv=require 'uv';local proc=require 'proc';local Client=require 'terminal.client';local View=require 'core.browserview'
  local seconds=tonumber(os.getenv('BENCH_SECONDS'))or 5;local samples=tonumber(os.getenv('BENCH_SAMPLES'))or 60
  local dir=dofile('tests/scratch_guard.lua').dir('browserbench')
  local daemon,session
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local function say(...)io.write(string.format(...),'\n');io.flush()end
  local function await(check,label)
    local until_at=uv.hrtime()+60e9
    repeat local v=check();if v then return v end;coroutine.yield(.005)until uv.hrtime()>until_at
    error('deadline: '..label..'; '..(daemon and daemon:result().out or''))
  end
  local function tree(pid)
    local kids,time,rss={},{},{}
    for p,pp,m,s,r in proc.run('ps -axo pid=,ppid=,time=,rss=',20).out:gmatch('(%d+)%s+(%d+)%s+(%d+):([%d.]+)%s+(%d+)')do
      local id,parent=tonumber(p),tonumber(pp)
      time[id]=m*60+s;rss[id]=tonumber(r)/1024;kids[parent]=kids[parent]or{};table.insert(kids[parent],id)
    end
    local function sum(p)local t,m=time[p]or 0,rss[p]or 0;for _,k in ipairs(kids[p]or{})do local a,b=sum(k);t=t+a;m=m+b end;return t,m end
    local ct,cm=0,0;for _,k in ipairs(kids[pid]or{})do local a,b=sum(k);ct=ct+a;cm=cm+b end
    local me=sys.pid();return {serve=time[pid],serve_mb=rss[pid],chrome=ct,chrome_mb=cm,studio=time[me],studio_mb=rss[me]}
  end
  local ok,err=xpcall(function()
    system.set_window_size(math.floor(1240*SCALE),math.floor(960*SCALE))
    local rows={};for i=1,400 do rows[i]=('<p>%d The quick brown fox jumps over the lazy dog, and sphinx of black quartz judge my vow; 0123456789.'):format(i)end
    local f=assert(io.open(dir..'/page.html','w'))
    f:write([[<!doctype html><title>bench</title><style>body{font:14px sans-serif;margin:8px}
#lamp{position:fixed;right:0;top:0;width:120px;height:120px;background:#c00}#box{position:fixed;right:0;top:140px;width:300px;height:300px}
input{position:fixed;right:0;top:460px}</style><div id=lamp></div><div id=box></div><input id=in>
<script>let on=false,go=false;const flip=()=>{on=!on;lamp.style.background=on?'#00c':'#c00'};
addEventListener('mousedown',flip);document.getElementById('in').addEventListener('input',flip);
function run(){if(!go)return;box.style.background=`hsl(${performance.now()/10%360},80%,50%)`;requestAnimationFrame(run)}</script>]]..table.concat(rows));f:close()
    assert(uv.fs_mkdir(dir..'/home',448));local socket=dir..'/sock'
    daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' SHELL=/bin/sh '
      ..q(require('core.agentlauncher').boggart_command())..' serve --socket '..q(socket),900)
    await(function()local i=uv.fs_lstat(socket);return i and i.mode&63==0 end,'the socket')
    local admin=Client.new{socket=socket,timeout_ms=60000}
    local function request(method,path,body)
      local out;admin:request(method,path,body,function(why,v)out={why,v}end)
      await(function()return out end,path);assert(not out[1],out[1]and out[1].message);return out[2]
    end
    local function eval(js)return request('POST','/browser/bench/eval',{js=js}).value end
    request('POST','/browser/bench/open',{url='file://'..dir..'/page.html'})
    local function edit(op,args)
      local l=request('GET','/layout');local c={op=op,host_id=l.host_id,revision=l.revision}
      for k,v in pairs(args or{})do c[k]=v end;return request('POST','/layout/commands',c)
    end
    local w=edit('workspace_create',{title='Bench'}).workspaces[1];local s=w.surfaces[1]
    edit('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view={kind='browser',session='bench',title='Bench'}})
    require('core.bmuxlayout').join(socket,nil,function(why,v)assert(not why,why and why.message);session=v end)
    local view=await(function()for _,v in pairs(session and session.pool or{})do if v:is(View)and v.shown then return v end end end,'the pane')
    local function fits()local a,b=view:wanted(),view.frame;return b and a.width==b.width and a.height==b.height end
    await(fits,'the size');coroutine.yield(1)
    local size=view:wanted()
    say('page %d x %d points at %gx; %d samples a latency, %g s a phase; load %s',size.width,size.height,size.scale,samples,seconds,
      proc.run('uptime',5).out:match('average[s]?: (.-)%s*$'))
    -- pictures taken, and presents of the window
    local taken,presents=0,0;local take,finish=view.take_picture,renderer.end_frame
    local r=view.shown;local px,py=math.floor(r.x+r.w-60*SCALE),math.floor(r.y+60*SCALE)
    system._test_present_probe(px,py)
    local lamp,turned
    function view:take_picture(...)local was=self.frame;take(self,...);if self.frame~=was then taken=taken+1 end end
    function renderer.end_frame(...)
      finish(...);local p=system._test_present_probe();presents=p.serial
      local now=p.rgba[1]>p.rgba[3]and'red'or'blue';if p.valid and now~=lamp then lamp,turned=now,p.ns end
    end
    local function phase(name,go,stop)
      if go then go()end
      coroutine.yield(.5);local a,t=tree(daemon.pid),uv.hrtime();local n,d=taken,presents
      coroutine.yield(seconds)
      local e=(uv.hrtime()-t)/1e9;n,d=taken-n,presents-d;local b=tree(daemon.pid);if stop then stop()end
      say('%-9s %5.1f pictures/s  %5.1f presents/s  CPU serve %5.1f%% chrome %5.1f%% studio %5.1f%%  MB serve %.0f chrome %.0f studio %.0f',name,
        n/e,d/e,(b.serve-a.serve)/e*100,(b.chrome-a.chrome)/e*100,(b.studio-a.studio)/e*100,b.serve_mb,b.chrome_mb,b.studio_mb)
    end
    local function latency(name,act)
      local all={}
      for i=1,samples do
        coroutine.yield(.03+math.random()*.03);local was=turned;local t=uv.hrtime();act(i)
        await(function()return turned~=was end,name);all[i]=(turned-t)/1e6
      end
      table.sort(all)
      say('%-9s to the present: median %.1f ms, p90 %.1f, worst %.1f (n=%d)',name,all[(#all+1)//2],all[math.ceil(#all*.9)],all[#all],#all)
    end
    phase('at rest')
    phase('animating',function()eval('go=true;run()')end,function()eval('go=false')end)
    local scrolling
    phase('scrolling',function()
      scrolling=true;local n=0
      core.add_thread(function()while scrolling do
        n=n+1;system._test_event{type='mousewheel',x=math.floor(r.x+200),y=math.floor(r.y+200),amount=n//90%2==0 and -1 or 1};coroutine.yield(1/60)
      end end)
    end,function()scrolling=false end)
    coroutine.yield(1)
    local function press(kind)system._test_event{type=kind,button=1,x=math.floor(r.x+300*SCALE),y=math.floor(r.y+300*SCALE)}end
    turned=turned or 0
    latency('press',function()press('mousepressed');press('mousereleased')end)
    eval("document.getElementById('in').focus()");coroutine.yield(.3)
    latency('key',function()
      system._test_event{type='keypressed',key='H'};system._test_event{type='textinput',text='h'};system._test_event{type='keyreleased',key='H'}
    end)
    eval('document.activeElement.blur()');coroutine.yield(.5)
    local shot=os.getenv('BENCH_SHOT')or''
    if shot~=''then core.redraw=true;coroutine.yield(.1);assert(system.save_screenshot(shot))end
    local sizes={}
    for i=1,10 do
      local t=uv.hrtime();system.set_window_size(math.floor((i%2==1 and 900 or 1240)*SCALE),math.floor(960*SCALE))
      local was=view:wanted().width
      await(function()return view:wanted().width~=was and fits()end,'a new size');sizes[i]=(uv.hrtime()-t)/1e6
    end
    table.sort(sizes);say('resize    to a picture of that size: median %.0f ms, worst %.0f (n=10)',sizes[5],sizes[10])
    -- beside it, a viewer that takes nothing while the page changes all the time
    local stuck=uv.new_pipe(false)
    stuck:connect(socket,function()stuck:write('POST /browser/bench/frames HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}')end)
    phase('stalled',function()eval('go=true;run()')end,function()eval('go=false')end);stuck:close()
    require('shell').switch('edit');coroutine.yield(1);phase('hidden',function()eval('go=true;run()')end,function()eval('go=false')end)
    system._test_present_probe(false);renderer.end_frame=finish
    request('POST','/browser/bench/close');session:disconnect();admin:close()
  end,debug.traceback)
  if daemon then daemon:kill('sigterm');daemon:wait(20000)end
  if not ok then io.stderr:write(tostring(err),'\n')end
  os.exit(ok and 0 or 1)
end)
