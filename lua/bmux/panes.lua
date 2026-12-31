-- Pane context for server-owned terminals (BMUX-179).
--
-- Studio gives each local pane a private control socket and a pane token
-- (studio/data/core/manualagents.lua) so `boggart ctl agents|run` inside it can
-- register wrapped agents with the Fleet. A serve terminal had neither, so
-- `ctl` failed in every bmux server pane. This host gives serve the same door:
--
--   * one private Unix socket (0600 in a 0700 directory) served by the
--     manual-agent routes, verified by pane id + constant-time pane token;
--   * every non-control terminal the registry opens is registered as a pane and
--     gets BOGGART_SOCKET / BOGGART_PANE_ID / BOGGART_PANE_TOKEN, its own
--     terminal id (BOGGART_TERMINAL_ID, so `boggart ctl read-screen` and the
--     other terminal verbs default to the pane they run in), plus the
--     serve address (BOGGART_SERVE_SOCKET or BOGGART_SERVE_URL) so `boggart
--     thread` in the pane finds the server that owns it;
--   * closing or losing the terminal retires the pane: its token is dropped and
--     its wrapped agents are retired as the Studio host does.
--
-- Tokens live only in this table and the child's environment. They are never
-- put on the terminal entry, in a route response, an event or a log line.
local uv=require 'uv'
local M={};local Host={};Host.__index=Host
-- The pane token also gets an MCP client in the pane a token of the serve for
-- its code mode (lua/bmux/codetokens.lua), which ends with the pane too.
local NAMES={'BOGGART_SOCKET','BOGGART_PANE_ID','BOGGART_PANE_TOKEN','BOGGART_AGENT_ID',
  'BOGGART_AGENT_EVENT_TOKEN','BOGGART_AGENT_PROVIDER','BOGGART_SERVE_SOCKET','BOGGART_SERVE_URL','BOGGART_TERMINAL_ID',
  'BOGGART_TEAM_TOKEN','BOGGART_TEAM_BIN'}
M.names=NAMES

local function directory()
  local home=bog and bog.userdir
  local template=home and home..'/bmux-pane-XXXXXX'
  -- sun_path is 104 bytes on macOS: keep '<dir>/pane.sock' well inside it.
  if not template or #template>80 then template=sys.tmpdir()..'/boggart-pane-XXXXXX'end
  if #template>80 then template='/tmp/boggart-pane-XXXXXX'end
  return uv.fs_mkdtemp(template)
end

-- new{terminals=, registry=, serve_socket=, serve_url=, layout=, owned=, jailed=, code_client=, code_ended=} -> host | nil, why
-- layout() is the server's layout host, where an agent team's panes are shown;
-- owned(entry) is the Fleet id of the launch a terminal belongs to, which discovery skips;
-- jailed(entry) that its program runs in the OS jail; code_client(entry, pid)
-- that process pid is a client launched there with code mode registered;
-- code_ended(token_id) runs when a code-mode token of a pane ends
function M.new(opts)
  local terminals=assert(opts.terminals,'pane host needs a terminal registry')
  local dir,why=directory();if not dir then return nil,why end
  uv.fs_chmod(dir,448)
  local self=setmetatable({terminals=terminals,directory=dir,socket=dir..'/pane.sock',by_entry={},
    serve_socket=opts.serve_socket,serve_url=opts.serve_url,layout=opts.layout,owned=opts.owned or function()return false end,
    jailed=opts.jailed or function()return false end},Host)
  self.service=require('manualfleet').new{registry=opts.registry or require('fleet').default,
    clock=function()return uv.hrtime()/1e9 end,changed=opts.changed}
  self.code=require('bmux.codetokens').new{jailed=opts.jailed,ended=opts.code_ended}
  self.code_client=opts.code_client or function()return false end
  -- whether a peer is sandboxed is asked as the serve's own socket asks it
  local home=bog and bog.userdir
  local server,failure=serve.listen{socket=self.socket,body_limit=32768,sandbox_dir=(home and uv.fs_realpath(home)or home or dir)..'/serve',
    handler=function(req)return self.service:handle(req)end}
  if not server then uv.fs_rmdir(dir);return nil,failure end
  self.server=server
  terminals:pane_context{names=NAMES,env=function(entry,pane)return self:_open(entry,pane)end,
    ended=function(entry)self:retire(entry)end}
  -- provider CLIs started in a pane without the wrapper (BMUX-337)
  self.discover=require('bmux.discover').new{registry=self.service.registry,service=self.service,
    owned=opts.owned,changed=opts.changed}
  -- One sweep for every pane: wrapper heartbeats, attached TUIs that stopped
  -- syncing (gone within 2 s, BMUX-162), dead shells and unwrapped agents in
  -- the foreground, ended threads' terminals gone idle. No per-pane timer.
  self.timer=uv.new_timer()
  self.timer:start(500,500,function()if self.server then self:sweep()end end)
  self.timer:unref()
  return self
end

-- The `tmux` an agent team's lead finds first on its PATH
function Host:_shim()
  if self.bin then return self.bin end
  local bin=self.directory..'/bin'
  local ok,why=uv.fs_mkdir(bin,448);if not ok then return nil,why end
  local fd;fd,why=uv.fs_open(bin..'/tmux','wx',448);if not fd then uv.fs_rmdir(bin);return nil,why end
  uv.fs_write(fd,"#!/bin/sh\nexec '"..uv.exepath():gsub("'","'\\''").."' ctl tmux \"$@\"\n",-1);uv.fs_close(fd)
  self.bin=bin;return bin
end
-- lead(entry, pane, rec, alive) -> what the lead of a new team is started with
-- (lua/bmux/teampanes.lua), or nil and why this pane holds none
function Host:lead(entry,pane,rec,alive)
  if self.jailed(entry)then return nil,'a sandboxed agent opens no panes'end
  if pane.member_of then return nil,'a teammate has no team of its own'end
  if pane.team and pane.team.alive()then return nil,'an agent in this pane leads a team already'end
  local bin,why=self:_shim();if not bin then return nil,why end
  local token=serve.token(24)
  pane.team=require('bmux.teampanes').new{terminals=self.terminals,layout=self.layout,service=self.service,
    entry=entry,rec=rec,alive=alive,token=token,launched=function()return self.owned(entry)end}
  return {tmux=('%s,%d,0'):format(self.socket,uv.os_getpid()),pane='%0',token=token,bin=bin}
end

-- opened: what this server's own code opened the terminal as, if it did
-- ({lead=rec, alive=fn} or {team=, member=}, lua/bmux/teampanes.lua)
function Host:_open(entry,opened)
  local terminals=self.terminals
  local pane=self.service:pane{cwd=entry.cwd,terminal={id=entry.id,generation=entry.generation},alive=function()
    if entry.closed or terminals.entries[entry.id]~=entry or not entry.term then return false end
    return not terminals:status(entry).process_exited
  end}
  self.by_entry[entry]=pane.id
  pane.code_token=function(cwd)return self.code:grant(entry,cwd)end
  pane.code_client=function(pid)return self.code_client(entry,pid)end
  pane.end_code_token=function(id)return self.code:drop(entry,id)end
  pane.ended=function()self.code:retire(entry)end
  pane.lead=function(rec,alive)return self:lead(entry,pane,rec,alive)end
  local env={'BOGGART_SOCKET='..self.socket,'BOGGART_PANE_ID='..pane.id,'BOGGART_PANE_TOKEN='..pane.token,
    'BOGGART_TERMINAL_ID='..entry.id,
    -- An outer pane's agent identity must not leak into this one; empty is "unset" to bctl.
    'BOGGART_AGENT_ID=','BOGGART_AGENT_EVENT_TOKEN=','BOGGART_AGENT_PROVIDER='}
  if opened and opened.team then
    -- a program an agent started: listed under it, stoppable by a person, and
    -- not told where approvals are answered
    pane.member_of=opened.team.rec.id
    pane.stop=function()return opened.team:stop(opened.member)end
    return env
  end
  if opened and opened.lead then
    local team=self:lead(entry,pane,opened.lead,opened.alive)
    if team then
      for _,value in ipairs{'TMUX='..team.tmux,'TMUX_PANE='..team.pane,'BOGGART_TEAM_TOKEN='..team.token,
        'BOGGART_TEAM_BIN='..team.bin,'PATH='..team.bin..':'..(os.getenv('PATH')or '/usr/bin:/bin'),
        'CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1'}do env[#env+1]=value end
    end
  end
  if self.serve_socket then env[#env+1]='BOGGART_SERVE_SOCKET='..self.serve_socket
  elseif self.serve_url then env[#env+1]='BOGGART_SERVE_URL='..self.serve_url end
  return env
end

function Host:sweep()
  pcall(self.service.expire,self.service)
  pcall(self.discover.sweep,self.discover,self.by_entry)
  -- terminals an ended thread left busy (BMUX-290)
  local terms=package.loaded.threadterm
  if terms then pcall(terms.sweep)end
end

function Host:pane_of(entry)return self.by_entry[entry]end

function Host:retire(entry)
  local id=self.by_entry[entry];if not id then return end
  self.by_entry[entry]=nil;self.service:revoke(id)
  if self.discover then self.discover:_end(entry,'owning pane closed; exit status unknown')end
end

function Host:close()
  if not self.server then return end
  self.terminals:pane_context(nil)
  for entry in pairs(self.by_entry)do self:retire(entry)end
  if self.timer then self.timer:stop();self.timer:close();self.timer=nil end
  self.server:stop();self.server=nil
  if self.bin then os.remove(self.bin..'/tmux');uv.fs_rmdir(self.bin);self.bin=nil end
  os.remove(self.socket);uv.fs_rmdir(self.directory)
end

return M
