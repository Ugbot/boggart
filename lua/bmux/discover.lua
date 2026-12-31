-- Fleet discovery of agents nobody registered (BMUX-337).
--
-- A provider CLI typed into a server pane goes through the PATH wrapper and
-- registers itself (lua/manualfleet.lua). One started some other way (an
-- absolute path, an alias, a shell that reset PATH) never did, so Fleet did
-- not list it. The pane host's half-second sweep (lua/bmux/panes.lua) asks
-- each pane that had I/O lately for its foreground job
-- (terminal:foreground_process, read from the kernel; see Sweep:_due) and
-- lists a known provider CLI it finds there as a Fleet row of its own.
--
-- A discovered row is an observation only: liveness, pid and cwd. It has no
-- control capability and no event token, and it ends ("exited", exit status
-- unknown) when that job leaves the foreground. A pane whose wrapper already
-- registered an agent is left alone, and so is a terminal a Fleet launch owns.
local M={}

-- the CLI name a command line runs -> its Fleet provider
M.PROVIDERS={claude='claude',codex='codex',gemini='gemini',opencode='opencode'}
-- an npm/pip-installed CLI runs as `node /path/to/claude` or
-- `node .../codex.js`: the script names the provider, not the interpreter
local INTERPRETERS={node=true,nodejs=true,bun=true,deno=true,python=true,python3=true}

local function base(path)return path:match('([^/]+)$')or path end

-- provider(argv) -> provider name | nil
function M.provider(argv)
  if type(argv)~='table'or type(argv[1])~='string'then return nil end
  local name=base(argv[1]):gsub('^%-','') -- a login shell's argv[0] is "-zsh"
  if INTERPRETERS[name]or name:match('^python%d[%d.]*$')or name:match('^node%d+$')then
    name=nil
    for i=2,#argv do
      local a=argv[i]
      if type(a)=='string'and a:sub(1,1)~='-'then name=base(a):gsub('%.[mc]?js$','');break end
    end
    if not name then return nil end
  end
  return M.PROVIDERS[name]
end

local Sweep={};Sweep.__index=Sweep

-- new{registry, service (manualfleet), owned = fn(entry) -> bool?, changed?,
--     focus = fn(entry) -> ok?}
-- An entry is a terminal owner: {term, closed?, frozen?, cwd, id?, generation?}.
-- focus, when given, makes a discovered row focusable: Studio's local panes
-- (BMUX-337) have a view to bring forward, a serve pane has its terminal id.
function M.new(opts)
  return setmetatable({registry=assert(opts.registry),service=assert(opts.service),owned=opts.owned,
    changed=opts.changed,focus=opts.focus,rows={},seen=setmetatable({},{__mode='k'}),recheck=setmetatable({},{__mode='k'})},Sweep)
end

-- a wrapper's live registration in this pane already lists the agent
function Sweep:_wrapped(pane_id)
  for _,e in pairs(self.service.entries)do
    if e.pane==pane_id and not e.finished and not e.managed then return true end
  end
  return false
end

function Sweep:_end(entry,why)
  local d=self.rows[entry];if not d then return end
  self.rows[entry]=nil
  local rec=d.rec
  if self.registry.agents[rec.id]==rec and not rec.retired then
    self.registry:update(rec.id,rec.generation,{state='exited',activity=why})
    self.registry:retire(rec.id,rec.generation,'exited')
  end
  if self.changed then pcall(self.changed)end
end

-- check(entry, pane_id): one pane's foreground, against what is listed for it
function Sweep:check(entry,pane_id)
  local found
  if entry.term and not entry.closed and not entry.frozen and not(self.owned and self.owned(entry))then
    local ok,v=pcall(entry.term.foreground_process,entry.term)
    if ok and type(v)=='table'then found=v end
  end
  local provider=found and M.provider(found.argv)
  local d=self.rows[entry]
  -- an unreadable command line is not an end: the listed job must have left
  -- the foreground, or be gone, before its row ends (no flapping ids)
  if d and not found and entry.term and not entry.closed then
    local okg,group=pcall(entry.term.foreground_group,entry.term)
    if okg and group==d.pid and require('uv').kill(d.pid,0)then return end
  end
  if d and(not provider or d.pid~=found.pid)then
    self:_end(entry,'discovered process left the foreground; exit status unknown');d=nil
  end
  if not provider or d or self:_wrapped(pane_id)then return end
  local okr,rec=pcall(self.registry.register,self.registry,{provider=provider,name=provider,cwd=entry.cwd})
  if not okr then return end
  rec.manual=true;rec.discovered=true;rec.pane_id=pane_id
  rec.terminal_id=entry.id;rec.terminal_generation=entry.generation
  local owner={evictable_history=true}
  if self.focus then local focus=self.focus;owner.focus=function()return focus(entry)end end
  self.registry:bind(rec.id,rec.generation,owner)
  self.registry:update(rec.id,rec.generation,{state='alive',pid=found.pid,
    activity='discovered in a pane; agent activity unknown'})
  self.rows[entry]={rec=rec,pid=found.pid}
  if self.changed then pcall(self.changed)end
end

-- Whether a pane is worth reading this sweep. Reading a foreground job's
-- command line costs syscalls, and with 100 idle panes twice a second that
-- was the server's whole idle CPU (BMUX-43's 0% gate). A new foreground job
-- comes with I/O: the echo of the command typed, or the program's own output.
-- So a pane is read when it is new, when its PTY produced bytes since the last
-- sweep, and for RECHECK_MS after that (a job exec'd just after the echo that
-- announced it), however often it is swept; a pane with a listed row is always
-- read, so its end is seen even if it ends silently.
M.RECHECK_MS=2000
local function now()return require('uv').hrtime()/1e6 end
function Sweep:_due(entry)
  if self.rows[entry]or not entry.term or entry.closed then return true end
  local ok,p=pcall(entry.term.process_state,entry.term)
  local bytes=ok and type(p)=='table'and p.bytes_read or nil
  if bytes==nil then return true end
  local seen=self.seen[entry];self.seen[entry]=bytes
  if seen==nil or seen~=bytes then self.recheck[entry]=now();return true end
  local since=self.recheck[entry]
  if since and now()-since<=M.RECHECK_MS then return true end
  self.recheck[entry]=nil
  return false
end

-- sweep(panes): panes is entry -> pane id; a pane that is gone ends its row
function Sweep:sweep(panes)
  for entry in pairs(self.rows)do if not panes[entry]then self:_end(entry,'owning pane closed; exit status unknown')end end
  for entry,pane_id in pairs(panes)do if self:_due(entry)then self:check(entry,pane_id)end end
end

function Sweep:close()
  for entry in pairs(self.rows)do self:_end(entry,'server stopped; exit status unknown')end
end

return M
