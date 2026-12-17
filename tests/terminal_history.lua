-- BMUX-27 (the rest of scrollback): find past the attached tail and clear
-- scrollback through the registry, over the real control routes.
--   * GET /terminals/:id/find searches the WHOLE retained history and the
--     screen (lines from the oldest history row), not the 256-row tail an
--     attachment holds; up and down, from a line, bounded
--   * POST /terminals/:id/clear drops the scrollback and keeps the screen; a
--     controlled terminal takes it only from its controller
--   * bad queries are 400, a stale generation 409
if package.config:sub(1,1)=='\\'then return end
local uv=require 'uv';local proc=require 'proc';local json=require 'json';local control=require 'control'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-hist-XXXXXX'));local socket=dir..'/control.sock'
local input=dir..'/request.json'
local function request(method,path,body)
  local file=assert(io.open(input,'w'));file:write(type(body)=='string' and body or json.encode(body or {}));file:close()
  local command='curl -sS --max-time 5 --unix-socket '..q(socket)..' -X '..method..' '
    ..(body~=nil and '--data-binary @'..q(input)..' ' or '')..q('http://localhost'..path).." -w '\n%{http_code}'"
  local result=proc.run(command,8);assert(result.code==0,result.out)
  local text,status=result.out:match('^(.*)\n(%d+)$');status=tonumber(status)
  local decoded,value=pcall(json.decode,text)
  return status,decoded and value or {error=text}
end
local function await(check,what)
  local deadline=uv.hrtime()+10e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>deadline
  error('deadline: '..what)
end
local ok,err=pcall(function()
  assert(control.start{socket=socket})
  -- 600 numbered lines, then wait: far more history than an attachment's tail
  local status,t=request('POST','/terminals',{cmd='/bin/sh',args={'-c',
    'i=1; while [ $i -le 600 ]; do printf "row-%03d\\n" $i; i=$((i+1)); done; IFS= read -r line'},
    cols=20,rows=4,history=2000})
  assert(status==201,json.encode(t))
  local base='/terminals/'..t.id
  await(function()local _,_,h=control.terminals.entries[t.id].term:geometry();return h and h>=597 end,'history filled')
  local s,b=request('GET',base..'/find?q=ROW-010&generation=1')
  assert(s==200,json.encode(b))
  assert(b.total>=600 and b.history>=597,'the whole history is searched: '..json.encode(b))
  assert(#b.matches==1 and b.matches[1].line==10 and b.matches[1].text=='row-010','newest match first going up, case-insensitive: '..json.encode(b.matches))
  assert(b.matches[1].line<b.history-256,'the match lies before any 256-row attachment tail')
  s,b=request('GET',base..'/find?q=row-5&dir=down&limit=3')
  assert(s==200 and #b.matches==3 and b.matches[1].line==500 and b.matches[3].line==502,'down from the oldest: '..json.encode(b.matches))
  s,b=request('GET',base..'/find?q=row-5&dir=down&from=502&limit=1')
  assert(s==200 and b.matches[1].line==503,'from is exclusive')
  s,b=request('GET',base..'/find?q=row-00&from=5')
  assert(s==200 and #b.matches==4 and b.matches[1].line==4 and b.matches[4].line==1,'up from a line, no wrap: '..json.encode(b.matches))
  s,b=request('GET',base..'/find?q=nothing-here')
  assert(s==200 and #b.matches==0,'no match is an empty list')
  for _,bad in ipairs{'?q=','?dir=up','?q=x&dir=sideways','?q=x&limit=65','?q=x&limit=0','?q=x&from=-1',
    '?q=x&other=1','?q=%01x','?q='..string.rep('a',257)}do
    assert(request('GET',base..'/find'..bad)==400,'refused: '..bad)
  end
  assert(request('GET',base..'/find?q=x&generation=2')==409,'a stale generation is refused')
  assert(request('GET','/terminals/nope/find?q=x')==404)

  -- clear: history gone, the screen stays
  local before=control.terminals:screen(t.id)
  assert(request('POST',base..'/clear',{generation=2})==409,'clear checks the generation')
  assert(request('POST',base..'/clear',{generation=1,extra=true})==400,'unknown fields are refused')
  s,b=request('POST',base..'/clear',{generation=1})
  assert(s==200 and b.history==0,'cleared: '..json.encode(b))
  local _,_,h=control.terminals.entries[t.id].term:geometry();assert(h==0,'no history after clear')
  local after=control.terminals:screen(t.id)
  assert(json.encode(after.screen)==json.encode(before.screen),'the screen is kept')
  s,b=request('GET',base..'/find?q=row-010')
  assert(s==200 and #b.matches==0,'cleared lines are not found')

  -- a controlled terminal: only its controller clears
  local attach=base..'/attachments'
  local _,viewer=request('POST',attach,{generation=1,tail=0})
  local cs,lease=request('POST',attach..'/'..viewer.attachment_id..'/control',{generation=1,attachment_token=viewer.attachment_token})
  assert(cs==200 and lease.control_token,'control acquired: '..json.encode(lease))
  assert(request('POST',base..'/clear',{generation=1})==403,'no controller credentials: refused')
  s,b=request('POST',base..'/clear',{generation=1,attachment_id=viewer.attachment_id,attachment_token=viewer.attachment_token,
    control_token=lease.control_token,command_seq=1})
  assert(s==200 and b.history==0,'the controller clears: '..json.encode(b))
end)
control.stop();uv.run('nowait')
proc.run('rm -rf '..q(dir),5)
assert(ok,err)
print('terminal_history: find past the attached tail (up/down/from/limits), clear scrollback keeps the screen, controller-only when controlled pass')
return 0
