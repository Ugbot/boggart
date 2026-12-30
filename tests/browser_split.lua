-- BMUX-50, gate #1458: a script opens a browser pane beside itself, on a page
-- a local server gives it, reads the page's accessibility tree, fills a field
-- and clicks a button by the references in it, and reads the page's console.
-- All in one run: the script is typed into a terminal pane of the real cTUI,
-- as a person or an agent there would run it, and speaks to the serve with
-- `boggart ctl` alone. The pane it opened then shows what it did to the page.
-- Run against the stand-in browser everywhere, then against an installed one.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local proc=require 'proc'
local terminal=require 'terminal';local Browser=require 'browser';local serve=require 'serve'
local function q(t)return "'"..t:gsub("'","'\\''").."'"end
local function put(path,text)local f=assert(io.open(path,'w'));f:write(text);f:close();assert(uv.fs_chmod(path,493))end
local function get(path)local f=io.open(path);if not f then return ''end;local t=f:read('a');f:close();return t end
local function has(text,needle,what)assert(text:find(needle,1,true),what..': wanted '..needle..' in:\n'..text)end
local exe=uv.exepath()

local PAGE=[[<!doctype html><html><head><title>Dev app</title></head><body>
<h1 id="at"></h1><label>Name <input id="name"></label> <button id="go">Go</button>
<script>
document.getElementById('at').textContent = 'At ' + location.href;
document.getElementById('go').onclick = async () => {
  const name = document.getElementById('name').value;
  console.log('sent', name, await (await fetch('/app/api?name=' + encodeURIComponent(name))).text());
};
</script></body></html>]]
local hits={}
local site=assert(serve.listen{host='127.0.0.1',port=0,token=serve.token(16),handler=function(req)
  hits[#hits+1]=req.path..'?'..tostring(req.query or '')
  if req.path=='/app'then return 200,PAGE,{content_type='text/html'}end
  if req.path=='/app/api'then return 200,'ok',{content_type='text/plain'}end
  return 404,'no',{content_type='text/plain'}
end})
site:set_public{'/app'}
local url='http://127.0.0.1:'..site:port()..'/app'

-- What an agent would write: every reference comes out of the snapshot, and the
-- wait for the console ends on what the page logs, not on a time.
local SCRIPT=[[#!/bin/sh
set -eu
b() { "$BOGGART" ctl browser --session dev "$@"; }
ref() { sed -n "s/.*$1 \"$2\".*\[ref=\(e[0-9]*\)\].*/\1/p" page | head -n 1; }
"$BOGGART" ctl new-split --browser dev --url "$URL" right > pane
b open "$URL" > opened
b snapshot > page
b fill "$(ref textbox Name)" Ada
b click "$(ref button Go)"
tries=0
until b console > console && grep -qF "$WANT" console; do
  tries=$((tries + 1)); if [ "$tries" -gt 300 ]; then echo "the console never said $WANT"; exit 1; fi
  sleep 0.1
done
b snapshot > after
]]

-- One whole run. `chrome` is the browser the serve is told to use; `want` is
-- the line the page logs when its button is clicked.
local function run(label,chrome,want)
  local dir=dofile('tests/scratch_guard.lua').dir('browser-split');local socket=dir..'/sock'
  assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/work',448))
  if not chrome then
    chrome=dir..'/fake-chrome'
    put(chrome,'#!/bin/sh\nexec '..q(exe)..' --eval '..q(assert(uv.fs_realpath('tests/fixtures/browser_fake_cdp.lua')))..'\n')
  end
  put(dir..'/agent.sh',SCRIPT)
  put(dir..'/go','#!/bin/sh\ncd '..q(dir..'/work')..'\nBOGGART='..q(exe)..' URL='..q(url)..' WANT='..q(want)
    ..' '..q(dir..'/agent.sh')..' > log 2>&1\necho "agent exit=$?"\n')
  local child,daemon
  local function screen()
    if not child then return ''end
    local out={};local _,rows=child:geometry()
    for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
    return table.concat(out)
  end
  local function await(check,what)
    local deadline=uv.hrtime()+90e9 -- a hang bound, not an expectation
    repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
    error(label..': '..what..'\n'..screen()..'\n'..get(dir..'/work/log')..'\n'..(daemon and daemon:result().out or ''))
  end
  local function see(needle)await(function()return screen():find(needle,1,true)end,'waiting for '..needle)end
  local function key(text)assert(child:write(text)==#text)end
  local function ctl(args)
    local r=proc.run('env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN BOGGART_SERVE_SOCKET='..q(socket)
      ..' '..q(exe)..' ctl '..args..' 2>&1',60)
    return r.code,r.out
  end
  local ok,why=xpcall(function()
    daemon=proc.start('exec env -u BOGGART_SOCKET -u BOGGART_PANE_ID -u BOGGART_PANE_TOKEN HOME='..q(dir..'/home')
      ..' BOGGART_HOME='..q(dir..'/home/.boggart')..' BOGGART_BROWSER='..q(chrome)..' SHELL=/bin/sh '..q(exe)
      ..' serve --socket '..q(socket),400)
    await(function()return uv.fs_stat(socket)and (ctl('tree'))==0 end,'the serve answers')
    child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(exe)..' bmux --socket '..q(socket)},cols=150,rows=30,history=0,
      env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
    see('| live')
    key('\2t');see('[read-only]');key('\2c');see('[controlling]')
    key(dir..'/go\r');see('agent exit=')
    assert(screen():find('agent exit=0',1,true),label..': the script failed\n'..get(dir..'/work/log')..'\n'..screen())

    -- what the script was told
    has(get(dir..'/work/opened'),'navigated to '..url,'open')
    has(get(dir..'/work/page'),'heading "At '..url..'"','the tree is the page\'s')
    local log=get(dir..'/work/log');has(log,'filled e','fill by reference');has(log,'clicked e','click by reference')
    has(get(dir..'/work/console'),want,'the console')
    has(get(dir..'/work/after'),'textbox "Name"','a second reading');has(get(dir..'/work/after'),'"Ada"','the field holds the text')

    -- the pane it opened stands beside the terminal it ran in, on that session
    local c,out=ctl('tree --json');assert(c==0,out)
    local w=json.decode(out).workspaces[1];local tree=w.surfaces[1].tree
    assert(tree.type~='leaf'and tree.a.views[1].kind~='browser'and #w.surfaces==1,out)
    local view=tree.b.views[1]
    assert(view.kind=='browser'and view.session=='dev'and view.url==url,out)
    assert(tostring(tree.b.id)==get(dir..'/work/pane'):match('^(%d+)\n$'),'new-split printed the pane\'s id')

    -- and shows the same page as the script left it, and what it logged. The
    -- pane reads after its own actions, so a page another hand moved needs `u`
    key('\2l');see('> dev [');key('u')
    see('heading "At '..url);see('textbox "Name": "Ada"')
    key('d');see('-- console --');see(want)
    c,out=ctl('browser --session dev close');assert(c==0,out)
    key('\2q');await(function()local s=child:process_state();return s.exited and s.eof end,'clean detach')
  end,debug.traceback)
  if child then child:close()end
  if daemon then daemon:kill('sigkill');daemon:wait()end
  pcall(sys.rmtree,dir)
  assert(ok,why)
end

run('stand-in',nil,'[log] click at 20 30')
print('browser_split: the scripted run passes with the stand-in browser')
-- An installed browser that will not start here is tests/browser.lua's to
-- judge: it tells a machine Chrome cannot run on from a fault of ours.
local real,cannot=Browser.find(),nil
if real then
  local first,why=Browser.open{exe=real}
  if first then first:close()else cannot=tostring(why)end
end
if not real or cannot then print('browser_split: not run with a real browser: '..(cannot or 'none is installed'))
else
  hits={}
  run('real browser',real,'[log] sent Ada ok')
  local seen=table.concat(hits,' ');has(seen,'/app?','the page came from the local server');has(seen,'/app/api?name=Ada','the click ran the page\'s handler')
  print('browser_split: the scripted run passes with '..real)
end
site:stop();Browser.close_all()
os.exit(cannot and 77 or 0)
