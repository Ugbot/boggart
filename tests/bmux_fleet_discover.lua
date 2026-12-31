-- bmux_fleet_discover: a provider CLI started in a server pane without the
-- registration wrapper shows up in Fleet on its own (BMUX-337).
--   * M.provider names the provider from a command line, through node/python
--     interpreters, and nothing else
--   * terminal:foreground_process reads the pane's foreground job
--   * `claude` started in a pane's interactive shell becomes a Fleet row with
--     its pid, cwd and terminal, no control capability; when it leaves the
--     foreground the row ends
--   * a pane with no output is not read again and again
--   * a non-provider foreground job lists nothing; a Fleet launch's own
--     terminal running claude is not listed twice
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local control=require 'control'
local D=require 'bmux.discover'

assert(D.provider{'claude','--resume','x'}=='claude')
assert(D.provider{'/usr/local/bin/codex'}=='codex')
assert(D.provider{'node','--no-warnings','/opt/lib/node_modules/@openai/codex/bin/codex.js','exec'}=='codex')
assert(D.provider{'/usr/bin/python3.12','/home/u/.local/bin/gemini'}=='gemini')
assert(D.provider{'node','/usr/local/bin/claude'}=='claude')
assert(D.provider{'-zsh'}==nil and D.provider{'sleep','30'}==nil and D.provider{'node'}==nil and D.provider{}==nil)
assert(D.provider{'boggart','ctl','run','--provider','claude','--','claude'}==nil,'the wrapper registers itself')

local dir=assert(uv.fs_realpath(dofile('tests/scratch_guard.lua').dir('discover')))
local socket=dir..'/sock';local bin=dir..'/bin';assert(uv.fs_mkdir(bin,448))
-- a stand-in provider CLI: its command line says claude, it runs sleep
assert(uv.fs_symlink('/bin/sleep',bin..'/claude'))
local function await(check,label)
  local end_at=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return true end;uv.sleep(10)until uv.hrtime()>end_at
  error(label or 'deadline')
end
local function rows(provider)
  local out={}
  for _,r in ipairs(control.fleet:snapshot().agents)do if r.provider==provider then out[#out+1]=r end end
  return out
end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  assert(control.panes,'the pane host is up')
  -- a home too long for a socket: the pane socket goes in TMPDIR, not in /tmp
  if #sys.tmpdir()<=60 then
    local home=bog.userdir;bog.userdir=dir..'/'..('h'):rep(80)
    local long=assert(require('bmux.panes').new{terminals={pane_context=function()end}});bog.userdir=home
    long:close()
    assert(long.directory:find(sys.tmpdir()..'/boggart-pane-',1,true)==1 and not uv.fs_stat(long.directory),long.directory)
  end
  local T=control.terminals
  -- a pane whose program is the provider CLI itself
  local direct=assert(T:open{cmd=bin..'/claude',args={'30'},cwd=dir})
  local entry=assert(T:find(direct.id,direct.generation))
  local fg=entry.term:foreground_process()
  assert(fg and fg.pid==direct.pid and fg.argv[1]==bin..'/claude'and fg.argv[2]=='30','foreground job read: '..json.encode(fg or {}))
  control.panes:sweep()
  local found=rows('claude')
  assert(#found==1,'one discovered row: '..json.encode(found))
  local r=found[1]
  assert(r.discovered==true and r.pid==direct.pid and r.cwd==dir and r.terminal_id==direct.id,'the row names its pane: '..json.encode(r))
  assert(r.state=='alive'and not r.capabilities.prompt and not r.capabilities.stop,'an observation, no control: '..json.encode(r))
  assert(require('bmux.fleetsnapshot').validate(control.fleet:snapshot()),'a client accepts the snapshot')
  control.panes:sweep()
  assert(#rows('claude')==1,'a second sweep lists it once')
  local id=r.id
  T:close(direct.id,direct.generation)
  await(function()control.panes:sweep();local a=control.fleet.registry.agents[id];return a and a.retired end,'the row ends with its pane')
  assert(control.fleet.registry.agents[id].state=='exited')

  -- an interactive shell pane: claude started by hand, then ended
  -- a shell drops what is typed before its first prompt, and macOS's says
  -- something else first: so the prompt has a name of its own
  local shell=assert(T:open{cmd='/bin/sh',args={'-i'},cwd=dir,env={'PS1=READY$ '}})
  local sentry=assert(T:find(shell.id,shell.generation))
  await(function()return table.concat(sentry.term:plain_tail()):find('READY$',1,true)end,'the shell shows its prompt')
  control.panes:sweep()
  local before=#rows('claude')
  -- it is there only a while after the echo, and says nothing: it is seen because
  -- the pane is still read then. A busy machine may need longer than that takes
  local recheck=D.RECHECK_MS;D.RECHECK_MS=15000
  assert(T:write(shell.id,shell.generation,"/bin/sh -c \"sleep 0.3; exec '"..bin.."/claude' 30\"\n"))
  local listed
  await(function()
    control.panes:sweep()
    for _,x in ipairs(rows('claude'))do if x.terminal_id==shell.id and x.state=='alive'then listed=x end end
    return listed
  end,'claude typed in a shell is discovered')
  assert(#rows('claude')==before+1)
  assert(T:write(shell.id,shell.generation,'\3'))
  await(function()control.panes:sweep();local a=control.fleet.registry.agents[listed.id];return a and a.state=='exited'end,
    'the row ends when claude leaves the foreground')
  await(function()local fg2=sentry.term:foreground_process();return fg2 and fg2.pid==shell.pid end,'the shell is back in front')
  assert(D.provider(sentry.term:foreground_process().argv)==nil)
  -- a pane that says nothing is soon not read at all: what a hundred idle
  -- panes cost (bmux_idle_cpu measures it, but not on every machine)
  D.RECHECK_MS=recheck
  local sweep=control.panes.discover;local reads,quiet=0,0
  function sweep:check(e,p)if e==sentry then reads=reads+1 end;return getmetatable(self).check(self,e,p)end
  -- first for a while after its last output, however many sweeps that is
  control.panes:sweep();local from,looks=uv.hrtime(),reads
  if sweep.recheck[sentry]then
    for _=1,20 do control.panes:sweep()end
    assert(reads==looks+20 or uv.hrtime()-from>1e9,'20 quick sweeps do not use up the time: '..reads-looks)
  end
  await(function()local n=reads;control.panes:sweep();quiet=reads==n and quiet+1 or 0;return quiet==20 end,'an idle shell is left alone')
  sweep.check=nil

  -- a Fleet launch running the same CLI is listed once, as the launch
  local host=control.fleet.host_id
  local launched=assert(control.fleet:submit('launch',{host_id=host,client_id='d',command_seq=1,provider='claude',
    name='Launched',cmd=bin..'/claude',args={'30'},cwd=dir}))
  control.panes:sweep()
  local mine=0
  for _,x in ipairs(rows('claude'))do if x.state~='exited'and x.state~='stopped'then mine=mine+1;assert(x.id==launched.agent_id and not x.discovered)end end
  assert(mine==1,'the launched terminal is not discovered again')
end,debug.traceback)
pcall(control.stop);uv.run('nowait')
if not ok then io.stderr:write(tostring(why),'\n');os.exit(1)end
print('bmux_fleet_discover ok')
