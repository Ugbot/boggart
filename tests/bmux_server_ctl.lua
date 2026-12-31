-- BMUX-179: a bmux server pane carries the pane context, so `boggart ctl`
-- works inside it, wrapped agents register with the server's Fleet, the pane
-- token never leaves the child, and closing the pane retires its token.
-- Criteria #6054 (ctl agents EXIT=0), #6055 (ctl run --provider claude shows
-- in ctl agents and exits 0) and #6056 (a closed pane's token gets 403).
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local SG=dofile('tests/scratch_guard.lua')('ctl');local dir=SG.root;local socket=dir..'/control.sock'
local input=dir..'/request.json';local exe=uv.exepath()
-- Deadlines here bound a hang, not a step's speed: a loaded machine (ctest -j8
-- beside other work) stretches every request and spawn (BTEST-33).
assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/work',448))
local function curl(sock,method,path,body)
  local file=assert(io.open(input,'w'));file:write(type(body)=='string' and body or json.encode(body or {}));file:close()
  local result=proc.run('curl -sS --max-time 30 --unix-socket '..q(sock)..' -X '..method..' '
    ..(body~=nil and '--data-binary @'..q(input)..' ' or '')..q('http://localhost'..path).." -w '\n%{http_code}'",35)
  assert(result.code==0,result.out)
  local text,status=result.out:match('^(.*)\n(%d+)$');status=tonumber(status)
  local decoded,value=pcall(json.decode,text)
  return status,decoded and value or {error=text},text
end
local function request(method,path,body)return curl(socket,method,path,body)end
local daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
  ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),150)
local function await(check,label)
  local until_at=uv.hrtime()+40e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>until_at
  error((label or 'server ctl deadline')..': '..daemon:result().out)
end
local function screen(id)
  local code,page=request('GET','/terminals/'..id..'/screen');assert(code==200)
  local out={};for _,row in ipairs(page.screen)do for _,cell in ipairs(row.cells)do out[#out+1]=cell.text end;out[#out+1]='\n'end
  return table.concat(out)
end
local function read(path)local f=io.open(path);if not f then return end;local t=f:read('*a');f:close();return t end
local held
local ok,failure=xpcall(function()
  await(function()return uv.fs_stat(socket)end,'daemon socket')
  -- A client cannot forge or pre-empt the pane context.
  assert(request('POST','/terminals',{cmd='/bin/sh',env={'BOGGART_PANE_TOKEN=forged'}})==400,'reserved pane variable refused')
  assert(request('POST','/terminals',{cmd='/bin/sh',env={'BOGGART_SOCKET=/tmp/x'}})==400,'reserved socket variable refused')
  local code,term=request('POST','/terminals',{cmd='/bin/sh',cwd=dir..'/work',env={'PS1=$ '},cols=160,rows=40,history=0})
  assert(code==201 and term.pid>0,json.encode(term));held=term
  local function send(text)assert(request('POST','/terminals/'..term.id..'/input',{generation=1,text=text})==200)end
  send('B='..q(exe)..'\n')
  -- #6054: ctl agents in a server pane exits 0.
  send('"$B" ctl agents >/dev/null; echo EXIT=$?\n')
  await(function()return screen(term.id):find('EXIT=0',1,true)end,'ctl agents EXIT=0')
  -- The context reaches the child only; capture it to files, not the screen.
  send('printf %s "$BOGGART_PANE_TOKEN" > ctx.token; printf %s "$BOGGART_PANE_ID" > ctx.pane; printf %s "$BOGGART_SOCKET" > ctx.sock; printf %s "$BOGGART_SERVE_SOCKET" > ctx.serve; echo SAVED=$?\n')
  await(function()return screen(term.id):find('SAVED=0',1,true)end,'context saved')
  local token,pane,pane_socket=read(dir..'/work/ctx.token'),read(dir..'/work/ctx.pane'),read(dir..'/work/ctx.sock')
  assert(token and #token>=24 and pane and pane:match('^pane:') and pane_socket and pane_socket~=socket)
  assert(read(dir..'/work/ctx.serve')==socket,'pane knows the serve that owns it')
  local info=assert(uv.fs_stat(pane_socket));assert(info.mode&63==0,'pane socket is private')
  -- #6055: a wrapped claude run registers with the server's Fleet and exits 0.
  send('"$B" ctl run --provider claude --name t -- sleep 3 & P=$!\n')
  local listed
  -- it is listed as starting before the wrapper says which process it is
  await(function()
    send('"$B" ctl agents > list.tmp && mv list.tmp list.json\n')
    local text=read(dir..'/work/list.json');local good,page=pcall(json.decode,text or '')
    if good and type(page)=='table' and page.total==1 and page.agents[1].pid then listed=page.agents[1];return true end
    uv.sleep(100)
  end,'wrapped agent listed')
  assert(listed.provider=='claude' and listed.name=='t' and listed.pid and listed.pid>0,json.encode(listed))
  send('wait $P; echo RUN=$?\n')
  await(function()return screen(term.id):find('RUN=0',1,true)end,'ctl run exits 0')
  send('"$B" ctl agents > done.json; echo DONE=$?\n')
  await(function()return screen(term.id):find('DONE=0',1,true)end)
  local finished=json.decode(read(dir..'/work/done.json')).agents[1]
  assert(finished.id==listed.id and finished.state=='exited',json.encode(finished))
  -- A wrapped agent, registered or not, does not get the serve's own API: it
  -- can answer parked approvals there (BMUX-291). ctl's pane context stays.
  local show='sh -c '..q('printf "%s|" "${BOGGART_SERVE_SOCKET-unset}" "${BOGGART_SERVE_URL-unset}" '
    ..'"${BOGGART_SERVE_TOKEN-unset}" "${BOGGART_SERVE_TOKEN_FILE-unset}" "$BOGGART_PANE_ID"')
  local lead='BOGGART_SERVE_URL=http://127.0.0.1:1 BOGGART_SERVE_TOKEN=t BOGGART_SERVE_TOKEN_FILE=/f '
  local want='unset|unset|unset|unset|'..pane..'|'
  send(lead..'"$B" ctl run --provider custom --name env -- '..show..' > wrapped.env; echo WRAPPED=$?\n')
  await(function()return screen(term.id):find('WRAPPED=0',1,true)end,'wrapped env shown')
  assert(read(dir..'/work/wrapped.env')==want,'a wrapped agent has no serve API: '..tostring(read(dir..'/work/wrapped.env')))
  send(lead..'BOGGART_PANE_TOKEN=bad "$B" ctl run --best-effort --provider custom --name env -- '..show..' > bare.env; echo BARE=$?\n')
  await(function()return screen(term.id):find('BARE=0',1,true)end,'unregistered env shown')
  assert(read(dir..'/work/bare.env')==want,'nor does one started without registration: '..tostring(read(dir..'/work/bare.env')))
  -- a person can still hand it over, by name
  send('S="$BOGGART_SERVE_SOCKET"; "$B" ctl run --provider custom --name env -- env BOGGART_SERVE_SOCKET="$S" '..show..' > given.env; echo GIVEN=$?\n')
  await(function()return screen(term.id):find('GIVEN=0',1,true)end,'given env shown')
  assert(read(dir..'/work/given.env'):sub(1,#socket+1)==socket..'|','an explicit env reaches the agent')
  -- The token is not in any route response or the daemon output.
  local _,_,raw_list=request('GET','/terminals');local _,_,raw_one=request('GET','/terminals/'..term.id)
  assert(not raw_list:find(token,1,true) and not raw_one:find(token,1,true),'terminal metadata never carries the pane token')
  assert(not screen(term.id):find(token,1,true),'token never painted')
  assert(curl(pane_socket,'POST','/bmux/agents/list',{pane=pane,pane_token=token})==200)
  assert(curl(pane_socket,'POST','/bmux/agents/list',{pane=pane,pane_token='wrong'})==403)
  -- #6056: closing the pane retires its token.
  assert(request('POST','/terminals/'..term.id..'/close',{generation=1})==200);held=nil
  assert(curl(pane_socket,'POST','/bmux/agents/list',{pane=pane,pane_token=token})==403,'closed pane token is refused')
  -- A pane whose shell exits is retired too, without a close.
  local _,short=request('POST','/terminals',{cmd='/bin/sh',args={'-c','printf %s "$BOGGART_PANE_ID $BOGGART_PANE_TOKEN" > '..q(dir..'/work/short')},cwd=dir..'/work'})
  await(function()local t=read(dir..'/work/short');return t and #t>30 end)
  local short_pane,short_token=read(dir..'/work/short'):match('^(%S+) (%S+)$')
  await(function()return select(2,request('GET','/terminals/'..short.id)).state=='exited'end)
  assert(curl(pane_socket,'POST','/bmux/agents/list',{pane=short_pane,pane_token=short_token})==403,'exited pane token is refused')
  assert(not daemon:result().out:find(token,1,true),'daemon output never carries the pane token')
  assert(uv.kill(daemon.pid,'sigterm'));local result=daemon:wait()
  assert(result.code==0,result.out)
  assert(not uv.fs_stat(pane_socket),'serve stop removes the pane socket')
end,debug.traceback)
if not ok then
  if held then pcall(request,'POST','/terminals/'..held.id..'/close',{generation=1})end
  daemon:kill('sigkill');daemon:wait();error(failure)
end
local left=SG.finish();assert(#left==0,table.concat(left,'; '))
print('bmux_server_ctl: pane context in serve panes, ctl agents/run against the server Fleet, reserved names, token privacy and pane retirement pass')
return 0
