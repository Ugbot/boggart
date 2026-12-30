-- BMUX-50: the browser verbs on the control socket. A serve started with a
-- stand-in browser ($BOGGART_BROWSER, tests/fixtures/browser_fake_cdp.lua) is
-- driven from outside any agent turn, by `boggart ctl browser` and by plain
-- HTTP on its private socket, the way a script would: open a page, snapshot
-- it, click by ref, read the console and network logs, eval, close.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=dofile('tests/scratch_guard.lua').dir('browser-ctl');local socket=dir..'/control.sock'
local input=dir..'/request.json';local exe=uv.exepath()
assert(uv.fs_mkdir(dir..'/home',448))
local fake=assert(uv.fs_realpath('tests/fixtures/browser_fake_cdp.lua'))
local chrome=dir..'/fake-chrome'
local f=assert(io.open(chrome,'w'))
f:write('#!/bin/sh\nexec '..q(exe)..' --eval '..q(fake)..'\n');f:close()
assert(uv.fs_chmod(chrome,493))

local function request(method,path,body)
  local file=assert(io.open(input,'w'));file:write(json.encode(body or {}));file:close()
  local result=proc.run('curl -sS --max-time 20 --unix-socket '..q(socket)..' -X '..method..' '
    ..(body~=nil and '--data-binary @'..q(input)..' ' or '')..q('http://localhost'..path).." -w '\n%{http_code}'",25)
  assert(result.code==0,result.out)
  local text,status=result.out:match('^(.*)\n(%d+)$')
  local decoded,value=pcall(json.decode,text)
  return tonumber(status),decoded and value or {error=text}
end
local function ctl(args)
  local result=proc.run('env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN BOGGART_SERVE_SOCKET='
    ..q(socket)..' '..q(exe)..' ctl browser '..args..' 2>&1',60)
  return result.code,result.out
end
local daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
  ..' BOGGART_BROWSER='..q(chrome)..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),120)
local function await(check,label)
  local until_at=uv.hrtime()+20e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>until_at
  error((label or 'browser ctl deadline')..': '..daemon:result().out)
end
local function has(s,needle,what)assert(type(s)=='string' and s:find(needle,1,true),what..': wanted '..needle..' in: '..tostring(s))end

local ok,failure=xpcall(function()
  await(function()return uv.fs_stat(socket)end,'daemon socket')

  -- Nothing open yet, and the serve says a browser can be started.
  local code,list=request('GET','/browser')
  assert(code==200 and #list.sessions==0 and list.available==true,json.encode(list))

  -- open loads the page and prints what the agent's tool would.
  local c,out=ctl('open http://fake/')
  assert(c==0,out);has(out,'navigated to http://fake/','open');has(out,'title: Fake','open')

  -- snapshot gives refs; click acts on one.
  c,out=ctl('snapshot');assert(c==0,out);has(out,'- button "Go" [ref=e2]','snapshot')
  c,out=ctl('click e2');assert(c==0 and out:find('clicked e2',1,true),out)

  -- console and network: what the page logged and requested.
  c,out=ctl('console');assert(c==0,out)
  has(out,'[warning] loaded http://fake/','console');has(out,'[log] click at 20 30','the click landed at the centre')
  c,out=ctl('network');assert(c==0,out);has(out,'GET 200 http://fake/','network')

  -- --json gives the structured answer.
  c,out=ctl('--json eval 6*7');assert(c==0,out)
  local v=json.decode(out);assert(v.ok==true and v.value==42 and v.session=='default',out)
  c,out=ctl('--json console --clear');assert(c==0,out)
  v=json.decode(out);assert(type(v.entries)=='table' and #v.entries>=2,out)
  c,out=ctl('--json console');assert(c==0,out)
  v=json.decode(out);assert(type(v.entries)=='table' and #v.entries==0,'clear emptied the log: '..out)

  -- history: back stops at the first page opened, not the blank one before it
  c,out=ctl('navigate http://fake/two');assert(c==0,out)
  c,out=ctl('back');assert(c==0,out);has(out,'went back to http://fake/','back')
  c,out=ctl('--json info');v=json.decode(out);assert(c==0 and v.can_back==false and v.can_forward==true,out)
  c,out=ctl('back');assert(c==1,out);has(out,'nothing to go back to','no history')
  c,out=ctl('forward');assert(c==0,out);has(out,'http://fake/two','forward')
  c,out=ctl('reload');assert(c==0,out);has(out,'reloaded http://fake/two','reload')

  -- Failures carry the server's reason and a non-zero exit.
  c,out=ctl('click e9');assert(c==1,out);has(out,'unknown ref e9','stale ref');has(out,'(400)','stale ref status')
  c,out=ctl('--session other snapshot');assert(c==1,out);has(out,'no browser session other','missing session')
  has(out,'(404)','missing session status')
  c,out=ctl('dance');assert(c==2,'an unknown verb is a usage error: '..out)
  c,out=ctl('--session ../x snapshot');assert(c==2,'a session name is a plain name: '..out)

  -- The same routes over plain HTTP: the list names the session and its browser.
  code,list=request('GET','/browser')
  assert(code==200 and #list.sessions==1 and list.sessions[1].session=='default'
    and list.sessions[1].product=='FakeChrome/1',json.encode(list))
  local status,body=request('POST','/browser/default/eval',{js='6*7'})
  assert(status==200 and body.value==42 and body.text=='42',json.encode(body))
  status,body=request('POST','/browser/default/dance',{})
  assert(status==404,json.encode(body))
  status,body=request('POST','/browser/default/navigate',{url='http://bad/'})
  assert(status==502 and tostring(body.error):find('ERR_NAME_NOT_RESOLVED',1,true),json.encode(body))

  -- A second named session is its own browser.
  c,out=ctl('--session two open');assert(c==0,out);has(out,'browser session two ready (FakeChrome/1)','second session')
  code,list=request('GET','/browser');assert(#list.sessions==2,json.encode(list))

  -- shell completion knows the verb
  local comp=proc.run(q(exe)..' ctl completion bash',10)
  assert(comp.code==0 and comp.out:find('browser) COMPREPLY',1,true),comp.out)

  c,out=ctl('close');assert(c==0,out);has(out,'closed browser session default','close')
  c,out=ctl('--session two close');assert(c==0,out)
  code,list=request('GET','/browser');assert(code==200 and #list.sessions==0,json.encode(list))
end,debug.traceback)
daemon:kill('sigkill');daemon:wait()
pcall(sys.rmtree,dir)
if not ok then error(failure,0)end
print('browser_ctl: ok')
