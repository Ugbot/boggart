-- bmux_ctui_follow: the read-along pane (BTEAM-32). Someone else's `boggart
-- serve` shares a session; the real `boggart bmux`, on a serve of its own,
-- opens the link with Ctrl-B F: the saved messages, a turn as it is written,
-- then its saved text; the pane sends nothing, a followed share opens again
-- from the list, and an ended one says so.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local proc=require 'proc'
local dir=dofile('tests/scratch_guard.lua').dir('ctui-fol');local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/server',448));assert(uv.fs_mkdir(dir..'/hub',448))
local child,daemon,hub
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+45e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'deadline')..'\n'..screen())
end
local function has(text)return screen():find(text,1,true)~=nil end
local function write(text)assert(child:write(text)==#text)end
local ok,why=xpcall(function()
  hub=dofile('tests/readalong_hub.lua')(dir..'/hub',uv.exepath(),await)
  daemon=proc.start('exec env HOME='..q(dir..'/server')..' BOGGART_HOME='..q(dir..'/server/.boggart')..' '
    ..q(uv.exepath())..' serve --socket '..q(socket),170)
  await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end,'serve socket')
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=110,rows=30,history=32,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return has('Bmux |')and has('live')end,'bmux up')
  write('\2F');await(function()return has('Follow link:')end,'Ctrl-B F asks for the link')
  write('\27[200~'..hub.link()..'\27[201~');await(function()return has('#follow=')end,'the link is pasted')
  write('\r');await(function()return has('fix the parser')and has('looking at the lexer')and has('| live')end,'what was said is replayed')
  assert(has('parser work | read-only'),screen())
  hub.prompt('now the grammar')
  await(function()return has('assistant, writing')and has('written as you watch')end,'the reply is shown while it is written')
  await(function()return has('[4] assistant')and has('and then finished')and not has('assistant, writing')end,'then as it was saved')
  assert(has('[3] user')and has('now the grammar'),screen())
  write('q');await(function()return has('Follow link:')and has(hub.share)end,'q leaves it, and it is listed')
  write('\27[B\r');await(function()return has('looking at the lexer')and has('| live')end,'picked from the list, it opens again')
  hub.unshare()
  await(function()return has('ended: the share was revoked')end,'an ended share says so')
  write('q');await(function()return has('Follow link:')end);write('\27');await(function()return not has('Follow link:')end,'Escape closes')
  write('\2q');await(function()local s=child:process_state();return s.exited and s.eof end,'detach')
end,debug.traceback)
if child then child:close()end
if daemon and not daemon.done then uv.kill(daemon.pid,'sigterm');daemon:wait()end
if hub then hub.stop()end
uv.run('nowait')
if ok then sys.rmtree(dir)end
assert(ok,why)
print('ok  bmux_ctui_follow')
return 0
