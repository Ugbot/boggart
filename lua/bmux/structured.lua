-- Structured Fleet adapters for foreign agents (BMUX-182): Claude Code and
-- Codex driven through their headless JSON interfaces instead of a terminal.
--   claude: one long-lived `claude --print --input-format stream-json
--           --output-format stream-json ...`; a prompt is one user message
--           line on its stdin.
--   codex:  one `codex exec --json` per prompt; the second and later prompts
--           `exec resume` the session the first one started.
-- Interrupt sends SIGINT to the agent's process group. Approve is never
-- offered: neither interface carries an approval channel back to Fleet, and
-- the agent runs read-only (plan / read-only sandbox) unless the launch asked
-- for edits (acceptEdits / workspace-write). No permission-bypass flag is ever
-- passed (lua/foreignagent.lua builds and checks every argv).
local uv=require 'uv';local json=require 'json'
local FA=require 'foreignagent'
local M={};local S={};S.__index=S
M.PROVIDERS={claude=true,codex=true}
local SIGINT=2

local function policy(mode)
  local edit=mode=='edit'
  return {read_only=not edit,claude_mode=edit and 'acceptEdits' or 'plan',
    sandbox=edit and 'workspace-write' or 'read-only'}
end

-- new{provider, cwd, mode?, cmd?, registry, rec, changed?} -> adapter (not started)
function M.new(o)
  assert(M.PROVIDERS[o.provider],'structured Fleet agents are claude or codex')
  local self=setmetatable({provider=o.provider,cwd=o.cwd,cmd=o.cmd,pol=policy(o.mode),registry=o.registry,
    rec=o.rec,changed=o.changed,revision=0,serial=0,closed=false},S)
  return self
end

function S:_update(fields)
  if self.registry.agents[self.rec.id]~=self.rec then return end
  self.registry:update(self.rec.id,self.rec.generation,fields)
  if self.changed then pcall(self.changed)end
end

function S:_caps()
  local live=not self.closed
  local can_prompt=live and (self.provider=='claude' and self.handle~=nil or self.provider=='codex' and self.handle==nil)
  return {prompt=can_prompt,interrupt=live and self.handle~=nil,approve=false}
end

function S:_argv(prompt)
  local argv,why=FA.argv(self.provider,{prompt=prompt,cwd=self.cwd,policy=self.pol,
    mcp_config=self.mcp,resume=self.provider=='codex' and self.session or nil,stream_input=self.provider=='claude'})
  if not argv then return nil,why end
  if self.cmd then argv[1]=self.cmd end
  return argv
end

-- spawn one process: stdin a pipe for claude, /dev/null for codex
function S:_spawn(argv)
  local out,err=uv.new_pipe(false),uv.new_pipe(false)
  local stdin=self.provider=='claude' and uv.new_pipe(false) or nil
  local args={};for i=2,#argv do args[#args+1]=argv[i]end
  local parser=FA.parser(self.provider);local pending=''
  -- the serve's endpoint and keys stay behind (FA.child_env, BSWARM-65)
  local envmap=FA.child_env()
  if not envmap then
    for _,h in ipairs{stdin,out,err}do if h then pcall(uv.close,h)end end
    return nil,'cannot read the environment to scrub it'
  end
  local env={};for k,v in pairs(envmap)do env[#env+1]=k..'='..v end;table.sort(env)
  local handle,pid
  handle,pid=uv.spawn(argv[1],{args=args,cwd=self.cwd,env=env,stdio={stdin,out,err},detached=true},function(code,signal)
    for _,h in ipairs{stdin,out,err,handle}do if h and not uv.is_closing(h)then pcall(uv.close,h)end end
    if self.handle==handle then self.handle,self.pid,self.stdin=nil,nil,nil end
    local caps=sys.caps();if caps.process_groups then pcall(sys.kill_tree,pid,caps.SIGKILL)end
    if self.closed then return end
    if self.provider=='claude' then
      self.closed=true
      local ok=code==0 and (signal or 0)==0
      self:_update{state=ok and 'exited' or 'failed',activity='claude '..(ok and 'exited' or 'failed'),
        exit_status=code,term_signal=signal or 0,error=ok and nil or ('claude exited '..tostring(code))}
    else
      local failed=parser.state.error or code~=0
      self:_update{state='idle',activity=failed and ('codex turn failed: '..tostring(parser.state.error or code)) or 'codex turn done',
        capabilities=self:_caps()}
    end
  end)
  if not handle then
    for _,h in ipairs{stdin,out,err}do if h then pcall(uv.close,h)end end
    return nil,'failed to start '..self.provider..': '..tostring(pid)
  end
  local function line(l)
    local ev=parser.feed(l)
    if parser.state.session_id and parser.state.session_id~=self.session then
      self.session=parser.state.session_id;self:_update{provider_session=self.session}
    end
    if not ev then return end
    if ev.kind=='assistant' or ev.kind=='tool' then
      self:_update{state='running',activity=tostring(ev.text):gsub('%s+',' '):sub(1,200)}
    elseif ev.kind=='result' and self.provider=='claude' then
      -- a new turn's parser state for the next prompt
      parser=FA.parser('claude');parser.state.session_id=self.session
      self:_update{state='idle',activity=ev.text=='success' and 'turn done' or ('turn ended: '..tostring(ev.text))}
    end
  end
  uv.read_start(out,function(e,chunk)
    if e or not chunk then return end
    pending=pending..chunk
    while true do
      local nl=pending:find('\n',1,true);if not nl then break end
      local l=pending:sub(1,nl-1);pending=pending:sub(nl+1);pcall(line,l)
    end
    if #pending>1048576 then pending=''end
  end)
  uv.read_start(err,function()end)
  self.handle,self.pid,self.stdin=handle,pid,stdin
  return true
end

function S:start()
  if self.provider=='claude' then
    self.mcp=FA.empty_mcp_config()
    if not self.mcp then return nil,'cannot write the empty MCP config'end
    local argv,why=self:_argv(nil);if not argv then return nil,why end
    local ok,serr=self:_spawn(argv);if not ok then return nil,serr end
  end
  self:_update{state='idle',activity='waiting for a prompt',pid=self.pid,input_revision=self.revision,
    capabilities=self:_caps()}
  return true
end

function S:prompt(_,payload)
  if self.closed then return nil,'agent has ended'end
  local text=payload and payload.text
  if type(text)~='string'or text==''then return nil,'prompt text required'end
  if self.provider=='claude' then
    if not self.stdin then return nil,'agent has ended'end
    local msg=json.encode{type='user',message={role='user',content={{type='text',text=text}}}}
    uv.write(self.stdin,msg..'\n')
  else
    if self.handle then return nil,'a codex turn is running'end
    local argv,why=self:_argv(text);if not argv then return nil,why end
    local ok,serr=self:_spawn(argv);if not ok then return nil,serr end
  end
  self.revision=self.revision+1;self.serial=self.serial+1
  self:_update{state='running',activity='prompt sent',input_revision=self.revision,pid=self.pid,capabilities=self:_caps()}
  return true,'prompt-'..self.serial
end

function S:interrupt()
  if not self.pid then return nil,'nothing is running'end
  local caps=sys.caps()
  local ok=caps.process_groups and pcall(sys.kill_tree,self.pid,SIGINT) or pcall(uv.process_kill,self.handle,'sigint')
  if not ok then return nil,'interrupt failed'end
  self.serial=self.serial+1
  self:_update{activity='interrupt sent'}
  return true,'interrupt-'..self.serial
end

function S:approve()return nil,'unsupported by provider'end

function S:stop()
  self.closed=true
  if self.stdin and not uv.is_closing(self.stdin)then pcall(uv.close,self.stdin);self.stdin=nil end
  if self.pid then
    local caps,pid,handle=sys.caps(),self.pid,self.handle
    pcall(sys.kill_tree,pid,caps.SIGTERM)
    -- every wait has a deadline: KILL what TERM left after two seconds
    local t=uv.new_timer()
    uv.timer_start(t,2000,0,function()
      if handle and not uv.is_closing(handle)then pcall(sys.kill_tree,pid,caps.SIGKILL)end
      pcall(uv.close,t)
    end)
    if uv.unref then pcall(uv.unref,t)end
  end
  self:_update{state='stopped',activity='stopped from Fleet'}
  return true
end

return M
