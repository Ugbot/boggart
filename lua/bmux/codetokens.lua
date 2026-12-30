-- Code-mode tokens for server panes (BBONE-176).
--
-- An agent CLI in a server pane (Claude Code, Codex) reaches the server's code
-- mode, POST /mcp/code, through `boggart mcp --code-mode --pane`
-- (lua/mcppane.lua). That client asks here, over the pane's private socket and
-- with the pane's own token, for a token of the serve. Each one:
--
--   * comes from the serve's token store (lua/servetokens.lua) with the scope
--     "code", which reaches POST /mcp/code and nothing else;
--   * is made when a client asks, so a pane nobody runs one in has none, and
--     each client has its own: two agents in one pane do not share run ids or
--     cancel each other's calls;
--   * is handed over once and kept here as an id only. The store has its hash;
--     the client holds it in memory. It is never in argv, the environment, a
--     file or a log;
--   * ends when its client leaves, its pane closes or this process ends, and
--     the runs it started end with it.
--
-- Its programs run in the directory the client was started in. A pane whose
-- program is in the OS jail gets none: the server is outside that jail, and
-- would make the calls the jail is there to stop.
local uv=require 'uv'
local M={};local Host={};Host.__index=Host

M.PER_PANE=16           -- clients one pane may have at a time; the oldest goes

local function store()return require 'servetokens'end
local function gone(pid)
  if type(pid)~='number'then return true end
  local ok,_,name=uv.kill(pid,0)
  return not ok and name=='ESRCH'
end

-- new{jailed=fn(entry)->boolean, ended=fn(token_id)} -> host
function M.new(opts)
  opts=opts or {}
  return setmetatable({jailed=opts.jailed or function()return false end,ended=opts.ended or function()end,
    by_entry={},by_id={}},Host)
end

-- tokens of a serve that was killed: nothing accepts them any more
-- (servetokens.verify), so this only keeps the store short
function Host:_sweep()
  if self.swept then return end;self.swept=true
  local mine=require('perm').process_tag()
  pcall(store().remove_where,function(r)return r.scope=='code'and r.serve~=mine and gone(r.pid)end)
end

-- grant(entry, cwd?) -> {token, id} | nil, status, why
function Host:grant(entry,cwd)
  if self.jailed(entry)then return nil,403,'this pane is sandboxed; the server would run its calls outside the sandbox'end
  cwd=cwd or entry.cwd
  local info=type(cwd)=='string'and cwd:sub(1,1)=='/'and uv.fs_stat(cwd)
  if not info or info.type~='directory'then return nil,400,'cwd must be an existing absolute directory'end
  self:_sweep()
  local list=self.by_entry[entry]or {}
  while #list>=M.PER_PANE do self:drop(entry,list[1])end
  local okm,secret,rec=pcall(store().mint,'code','code mode in '..entry.id,
    {pane=entry.id,serve=require('perm').process_tag(),pid=uv.os_getpid()})
  if not okm or not secret then return nil,503,tostring(okm and rec or secret)end
  self.by_entry[entry]=list;list[#list+1]=rec.id
  self.by_id[rec.id]={cwd=cwd,terminal_id=entry.id}
  return {token=secret,id=rec.id}
end

-- drop(entry, id) -> true when it was this pane's: the token and its runs end
function Host:drop(entry,id)
  local list=self.by_entry[entry]or {}
  for i,v in ipairs(list)do if v==id then
    table.remove(list,i);self.by_id[id]=nil
    pcall(store().rm,id);pcall(self.ended,id)
    return true
  end end
  return false
end

-- where the programs of a token run: {cwd, terminal_id}, or nil
function Host:of(id)return id and self.by_id[id]or nil end

function Host:retire(entry)
  local list=self.by_entry[entry];if not list then return end
  while #list>0 do self:drop(entry,list[#list])end
  self.by_entry[entry]=nil
end

return M
