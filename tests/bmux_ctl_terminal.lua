-- BMUX-38: `boggart ctl` drives and observes a serve's terminals with no GUI:
-- send-text, send-keys (tmux-style names through the native key encoder),
-- read-screen (plain and --json), screenshot (SVG and ANSI), wait-for (text, --regex, --prompt on the
-- OSC 133 prompt counter) and shell completion. Everything goes over the
-- serve's private socket, as a script or an agent would use it.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local json=require 'json'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-ctlterm-XXXXXX'));local socket=dir..'/control.sock'
local input=dir..'/request.json';local exe=uv.exepath()
assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/work',448))
local function request(method,path,body)
  local file=assert(io.open(input,'w'));file:write(json.encode(body or {}));file:close()
  local result=proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' -X '..method..' '
    ..(body~=nil and '--data-binary @'..q(input)..' ' or '')..q('http://localhost'..path).." -w '\n%{http_code}'",8)
  assert(result.code==0,result.out)
  local text,status=result.out:match('^(.*)\n(%d+)$')
  local decoded,value=pcall(json.decode,text)
  return tonumber(status),decoded and value or {error=text}
end
-- ctl runs as an outside script would: no pane context, the serve named by env.
local function ctl(args,stdin)
  local feed=stdin and ('printf %s '..q(stdin)..' | ') or ''
  local result=proc.run(feed..'env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN -u BOGGART_TERMINAL_ID BOGGART_SERVE_SOCKET='
    ..q(socket)..' '..q(exe)..' ctl '..args..' 2>&1',30)
  return result.code,result.out
end
local daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
  ..' SHELL=/bin/sh '..q(exe)..' serve --socket '..q(socket),60)
local function await(check,label)
  local until_at=uv.hrtime()+20e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(5)until uv.hrtime()>until_at
  error((label or 'ctl terminal deadline')..': '..daemon:result().out)
end
local function read(path)local f=io.open(path);if not f then return end;local t=f:read('*a');f:close();return t end
local held
local ok,failure=xpcall(function()
  await(function()return uv.fs_stat(socket)end,'daemon socket')
  -- The prompt marks itself with OSC 133;A, as shell integration does.
  local code,term=request('POST','/terminals',{cmd='/bin/sh',cwd=dir..'/work',env={'PS1=\27]133;A\7$ '},cols=100,rows=30,history=200})
  assert(code==201,json.encode(term));held=term
  local T=' -t '..term.id..' '
  await(function()local c,out=ctl('read-screen'..T);return c==0 and out:find('$ ',1,true)end,'first prompt')

  -- terminals lists the target so a script can find it.
  local c,out=ctl('terminals');assert(c==0,out);assert(out:find(term.id,1,true),out)

  -- Positive waits end on their match; their timeouts only bound a hang, so
  -- they are wide enough for a loaded machine (and inside ctl's 30 s cap).
  -- send-text writes exact bytes; wait-for sees the output on the screen.
  c,out=ctl('send-text'..T..q('echo hello-$((6*7))\n'));assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 hello-42');assert(c==0,'wait-for text: '..out)
  c,out=ctl('read-screen'..T);assert(c==0 and out:find('\nhello%-42\n'),out)
  assert(not out:find('\27',1,true),'read-screen never passes escape bytes through')

  -- send-text - reads stdin.
  c,out=ctl('send-text'..T..'-','echo piped-$((1+1))\n');assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 piped-2');assert(c==0,out)

  -- A pattern that never appears times out with status 1, not a hang.
  local started=uv.hrtime()
  c,out=ctl('wait-for'..T..'--timeout 300 never-printed');assert(c==1 and out:find('timed out',1,true),out)
  assert(uv.hrtime()-started<5e9,'timeout honoured')

  -- send-keys: words are typed literally, names are keys.
  c,out=ctl('send-keys'..T..'echo Space '..q('x$((2+3))y')..' Enter');assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 --regex '..q('^x[0-9]y$'));assert(c==0,'regex: '..out)

  -- C-c interrupts; --wait-prompt returns when the shell prompts again. The
  -- prompt counter is read before the keys go out, so no race.
  c,out=ctl('send-text'..T..q('sleep 30\n'));assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 '..q('$ sleep 30'));assert(c==0,out)
  started=uv.hrtime()
  c,out=ctl('send-keys'..T..'--wait-prompt --timeout 20000 C-c');assert(c==0,'C-c then prompt: '..out)
  assert(uv.hrtime()-started<15e9,'the sleep was interrupted')

  -- read-screen --json: lines, cursor and the prompt counter.
  c,out=ctl('read-screen'..T..'--json');assert(c==0,out)
  local page=json.decode(out)
  assert(page.id==term.id and page.cols==100 and page.rows==30 and page.generation==1,out)
  assert(type(page.lines)=='table' and page.cursor.row>=1 and page.prompts>=4,out)
  local seen=false;for _,line in ipairs(page.lines)do if line=='x5y' then seen=true end end;assert(seen,out)

  -- wait-for --prompt: --since the current count waits for a new one.
  c,out=ctl('wait-for'..T..'--timeout 300 --prompt --since '..page.prompts);assert(c==1,out)
  c,out=ctl('wait-for'..T..'--timeout 300 --prompt --since '..(page.prompts-1));assert(c==0,out)
  c,out=ctl('send-keys'..T..'--wait-prompt --timeout 20000 Enter');assert(c==0,'Enter then prompt: '..out)

  -- screenshot: the screen with its colours and attributes, no GUI needed.
  -- printf in the shell paints red, bold truecolour, inverse and an escape-y
  -- string; the SVG draws each as its own run and the ANSI form keeps SGR.
  c,out=ctl('send-text'..T..q([[printf '\033[31mRED\033[0m \033[1;38;2;1;2;3mRGB\033[0m \033[7mINV\033[0m <a&b>\n']]..'\n'))
  assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 '..q('RED RGB INV'));assert(c==0,out)
  c,out=ctl('screenshot'..T);assert(c==0,out)
  assert(out:find('^<svg xmlns="http://www.w3.org/2000/svg"'),out:sub(1,200))
  assert(out:find('</svg>\n$'),'a complete document')
  assert(out:find('fill="#cd3131">RED</text>',1,true),'palette red: '..out:sub(1,400))
  assert(out:find('fill="#010203" font-weight="bold">RGB</text>',1,true),'bold truecolour')
  assert(out:find('<rect x="[%d.]+" y="[%d.]+" width="25.2" height="17.0" fill="#e1e1e6"/>'),'inverse paints the foreground as background')
  assert(out:find('&lt;a&amp;b&gt;',1,true),'text is escaped for XML')
  assert(not out:find('\27',1,true),'no escape bytes in an SVG')
  c,out=ctl('screenshot'..T..'--format ansi');assert(c==0,out)
  assert(out:find('\27[0;38;2;205;49;49mRED',1,true),'ANSI keeps the colour: '..out:sub(1,300))
  assert(out:find('\27[0;1;38;2;1;2;3mRGB',1,true),'and bold truecolour')
  c,out=ctl('screenshot'..T..'-o '..q(dir..'/work/shot.svg'));assert(c==0 and out=='',out)
  local shot=read(dir..'/work/shot.svg');assert(shot and shot:find('RED</text>',1,true),'-o writes the file')
  c,out=ctl('screenshot'..T..'--format png');assert(c==2,out)

  -- A pane's own terminal is the default target (BOGGART_TERMINAL_ID).
  c,out=ctl('send-text'..T..q('B='..q(exe)..'\n'));assert(c==0,out)
  c,out=ctl('send-text'..T..q('"$B" ctl read-screen > own.txt; echo OWN2=$?\n'));assert(c==0,out)
  c,out=ctl('wait-for'..T..'--timeout 20000 OWN2=0');assert(c==0,out)
  local own=read(dir..'/work/own.txt');assert(own and own:find('x5y',1,true),own)

  -- Refusals: no terminal, unknown key, a socket that is not private.
  c,out=ctl('read-screen');assert(c==2 and out:find('no terminal',1,true),out)
  c,out=ctl('send-keys'..T..'C-NoSuchKey');assert(c==2 and out:find('unknown key',1,true),out)
  c,out=ctl('read-screen -t term-nope-1');assert(c==1,out)
  local r=proc.run('env BOGGART_SERVE_SOCKET=/tmp/missing.sock '..q(exe)..' ctl read-screen -t '..term.id..' 2>&1',10)
  assert(r.code==1 and r.out:find('private serve socket',1,true),r.out)

  -- Completion scripts parse and name the verbs.
  for _,shell in ipairs{'bash','zsh'}do
    c,out=ctl('completion '..shell);assert(c==0 and out:find('send-keys',1,true) and out:find('wait-for',1,true),out)
    if proc.run('command -v '..shell,5).code==0 then
      local f=assert(io.open(dir..'/completion.'..shell,'w'));f:write(out);f:close()
      local check=proc.run(shell..' -n '..q(dir..'/completion.'..shell)..' 2>&1',10)
      assert(check.code==0,shell..' completion: '..check.out)
    end
  end

  assert(request('POST','/terminals/'..term.id..'/close',{generation=1})==200);held=nil
  assert(uv.kill(daemon.pid,'sigterm'));local result=daemon:wait()
  assert(result.code==0,result.out)
end,debug.traceback)
if not ok then
  if held then pcall(request,'POST','/terminals/'..held.id..'/close',{generation=1})end
  daemon:kill('sigkill');daemon:wait();error(failure)
end
for _,name in ipairs{'own.txt','shot.svg'}do os.remove(dir..'/work/'..name)end
os.remove(dir..'/completion.bash');os.remove(dir..'/completion.zsh')
os.remove(input);uv.fs_rmdir(dir..'/work')
print('bmux_ctl_terminal: send-text, send-keys, read-screen, wait-for (text/regex/prompt), pane default and completion pass')
return 0
