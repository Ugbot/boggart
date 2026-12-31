-- Strict network shapes. Execution and capability checks stay with the owner.
local json=require 'json';local M={};local MAX=9007199254740991
function M.integer(n,min)return type(n)=='number' and n%1==0 and n>=(min or 1)and n<=MAX end
local function text(s,n,empty)return type(s)=='string'and #s<=(n or 256)and (empty or #s>0)and not s:find('%z')and utf8.len(s)~=nil end
local function label(s,n)return text(s,n)and not s:find('[\1-\31\127]')end
local function object(t)return type(t)=='table'and getmetatable(t)==nil end
local function only(t,keys)for k in pairs(t)do if not keys[k]then return false end end;return true end
local envelope={host_id=true,client_id=true,command_seq=true}
local launch={provider=true,name=true,cmd=true,args=true,cwd=true,cols=true,rows=true,history=true,resume_id=true,structured=true,mode=true,
  worktree=true,model=true,effort=true,thread_id=true,title=true,sandbox=true,teams=true}
local worktree_keys={base=true,branch=true,repo=true}
-- The OS jail an agent's terminal runs in (lua/jail.lua M.policy keys): an
-- unknown key or value is refused, so a misspelt policy never launches as a
-- weaker one. Whether this host can apply it is the owner's question.
local SANDBOX={mode=true,network=true,write_roots=true,tmp=true,ports=true}
local MODES={off=true,['workspace-write']=true,['read-only']=true}
local NETWORKS={allow=true,loopback=true,deny=true}
function M.sandbox(t)
  if not object(t)or not only(t,SANDBOX)then return nil,'invalid agent sandbox'end
  if t.mode~=nil and not MODES[t.mode]then return nil,'invalid agent sandbox mode'end
  if t.network~=nil and not NETWORKS[t.network]then return nil,'invalid agent sandbox network'end
  if t.tmp~=nil and type(t.tmp)~='boolean'then return nil,'invalid agent sandbox'end
  for _,k in ipairs{'write_roots','ports'}do
    local v=t[k]
    if v~=nil and v~=json.array then
      if not object(v)or #v>64 then return nil,'invalid agent sandbox '..k end
      local count=0
      for i,x in pairs(v)do
        count=count+1
        if not M.integer(i)or i>#v then return nil,'invalid agent sandbox '..k end
        if k=='ports'and not (M.integer(x)and x<=65535)then return nil,'invalid agent sandbox port'end
        if k=='write_roots'and not (text(x,4096)and x:sub(1,1)=='/')then return nil,'invalid agent sandbox write root'end
      end
      if count~=#v then return nil,'invalid agent sandbox '..k end
    end
  end
  return true
end
local actions={prompt={text=true,input_revision=true},interrupt={},approve={request_id=true,decision=true},stop={},resume={}}
for k in pairs(envelope)do launch[k]=true end
function M.validate(route,b)
  if not object(b)or not label(b.host_id,128)or not label(b.client_id,64)or not b.client_id:match('^[%w_-]+$')or not M.integer(b.command_seq)then return nil,'invalid Fleet command envelope'end
  if route=='launch'then
    if not only(b,launch)or not label(b.provider,128)or b.name~=nil and not label(b.name,256)
      or b.cmd~=nil and not text(b.cmd,4096)or b.cwd~=nil and not text(b.cwd,4096)
      or b.resume_id~=nil and not (M.integer(b.resume_id)or label(b.resume_id,128))then return nil,'invalid agent launch options'end
    if b.resume_id~=nil and (b.provider~='boggart'or b.args~=nil)then return nil,'resume requires a Boggart default profile'end
    -- the thread an agent works in (BMUX-142): a new managed worktree or an
    -- existing thread, never both, and its directory is the thread's
    if b.worktree~=nil then
      local w=b.worktree
      if not object(w)or not only(w,worktree_keys)or w.base~=nil and not label(w.base,256)
        or w.branch~=nil and not label(w.branch,256)or w.repo~=nil and not (label(w.repo,4096)and w.repo:sub(1,1)=='/')then
        return nil,'worktree is {base?, branch?, repo?} with repo an absolute path'end
    end
    if b.thread_id~=nil and not (label(b.thread_id,128)and b.thread_id:match('^[%w_-]+$'))then return nil,'invalid thread id'end
    if b.worktree~=nil and b.thread_id~=nil then return nil,'launch takes a worktree or a thread_id, not both'end
    if (b.worktree~=nil or b.thread_id~=nil)and b.cwd~=nil then return nil,"a thread launch works in the thread's directory; drop cwd"end
    if b.thread_id~=nil and b.resume_id~=nil then return nil,"a thread launch resumes the thread's session; drop resume_id"end
    if b.title~=nil and (not label(b.title,256)or b.worktree==nil)then return nil,'title names a new worktree thread'end
    if b.model~=nil and not label(b.model,256)then return nil,'invalid model'end
    if b.effort~=nil and not (label(b.effort,32)and b.effort:match('^[%w_-]+$'))then return nil,'invalid effort'end
    if (b.model~=nil or b.effort~=nil)and (b.provider~='boggart'or b.args~=nil)then return nil,'model and effort need a Boggart default profile'end
    if b.sandbox~=nil then
      local okb,why=M.sandbox(b.sandbox);if not okb then return nil,why end
      if b.structured~=nil then return nil,'a structured agent takes its own mode, not a sandbox'end
      if b.resume_id~=nil then return nil,'a resumed agent keeps the sandbox it was launched with'end
    end
    -- the lead of an agent team, whose teammates get panes (lua/bmux/teampanes.lua)
    if b.teams~=nil then
      if b.teams~=true or b.provider~='claude'then return nil,'teams must be true, for a claude agent'end
      if b.sandbox~=nil or b.structured~=nil then return nil,'an agent that opens panes is neither sandboxed nor structured'end
    end
    -- a structured foreign agent (BMUX-182): claude or codex through its JSON
    -- interface, no terminal and no literal argv
    if b.structured~=nil or b.mode~=nil then
      if b.structured~=true then return nil,'structured must be true'end
      if b.provider~='claude'and b.provider~='codex'then return nil,'structured agents are claude or codex'end
      if b.args~=nil or b.resume_id~=nil then return nil,'a structured agent takes no literal arguments'end
      if b.worktree~=nil or b.thread_id~=nil then return nil,'a structured agent takes no thread yet'end
      if b.mode~=nil and b.mode~='read-only'and b.mode~='edit'then return nil,'mode must be read-only or edit'end
      return true
    end
    for _,k in ipairs{'cols','rows','history'}do
      if b[k]~=nil and not (M.integer(b[k],k=='history'and 0 or 1)and b[k]<=(k=='history'and 100000 or 4096))then return nil,'invalid agent geometry'end
    end
    if b.args~=nil and b.args~=json.array then
      if not object(b.args)or #b.args>128 then return nil,'invalid literal agent arguments'end
      local count,bytes=0,0
      for k,v in pairs(b.args)do
        if not M.integer(k)or k>#b.args or not text(v,16384,true)then return nil,'invalid literal agent argument'end
        count=count+1;bytes=bytes+#v
      end
      if count~=#b.args or bytes>65536 then return nil,'agent argument limit exceeded'end
    end
    if b.provider~='boggart'and b.cmd==nil then return nil,'foreign agent executable required'end
  else
    local schema=actions[b.action];if not schema or not label(b.agent_id,256)or not M.integer(b.generation)then return nil,'invalid agent action'end
    local allowed={agent_id=true,generation=true,action=true};for k in pairs(envelope)do allowed[k]=true end;for k in pairs(schema)do allowed[k]=true end
    if not only(b,allowed)then return nil,'unknown agent command field'end
    if b.action=='prompt'and (not text(b.text,16384,true)or not M.integer(b.input_revision,0))then return nil,'prompt text and observed input revision required'end
    if b.action=='approve'and (not label(b.request_id,128)or b.decision~='approve'and b.decision~='reject')then return nil,'exact approval request and decision required'end
  end
  return true
end
return M
