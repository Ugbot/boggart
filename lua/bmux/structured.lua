-- Structured Fleet adapters for foreign agents (BMUX-182): Claude Code and
-- Codex driven through their headless JSON interfaces instead of a terminal.
--   claude: one long-lived `claude --print --input-format stream-json
--           --output-format stream-json ...`; a prompt is one user message
--           line on its stdin.
--   codex:  one `codex exec --json` per prompt; the second and later prompts
--           `exec resume` the session the first one started.
-- Interrupt sends SIGINT to the agent's process group. The agent runs
-- read-only (plan / read-only sandbox) unless the launch asked for edits
-- (acceptEdits / workspace-write). No permission-bypass flag is ever passed
-- (lua/foreignagent.lua builds and checks every argv).
--
-- Approvals (BMUX-334): claude is started with `--permission-prompt-tool
-- stdio`, so a tool call its permission mode does not already allow arrives
-- here as a `control_request` (subtype can_use_tool) on its stdout and waits
-- for a `control_response` on its stdin. The oldest one becomes the row's
-- `request` (tool, summary, a diff for an edit) and the row offers approve,
-- which is how GET /approvals lists it and POST /approvals/:id answers it.
-- codex exec has no such channel: approve stays unsupported for it, and its
-- sandbox is the only gate.
--
-- Codex app-server (BMUX-334, opt in with BOGGART_CODEX_PROTOCOL=app-server):
-- one long-lived `codex app-server` speaking JSON-RPC lines on stdio. The
-- adapter initializes it, starts (or resumes) a thread with the row's sandbox
-- and approvalPolicy on-request, sends each prompt as turn/start and an
-- interrupt as turn/interrupt. Codex asks before a command or a file change
-- with a server request (item/commandExecution/requestApproval,
-- item/fileChange/requestApproval); those become the row's request exactly
-- like claude's, and approve answers them accept/decline. It is opt-in
-- because Codex marks app-server experimental; exec --json stays the default.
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

-- new{provider, cwd, mode?, cmd?, session?, model?, cost_usd?, registry, rec, changed?} -> adapter (not started)
-- cost_usd is what the row spent before (a resume), so its spend carries on.
-- session resumes a provider session the agent had before (BMUX-335): claude
-- starts with --resume, codex's first prompt is already an `exec resume`.
-- protocol? overrides BOGGART_CODEX_PROTOCOL for one codex row ('exec' or
-- 'app-server').
function M.new(o)
  assert(M.PROVIDERS[o.provider],'structured Fleet agents are claude or codex')
  assert(o.session==nil or M.session_id(o.session),'invalid provider session')
  local self=setmetatable({provider=o.provider,cwd=o.cwd,cmd=o.cmd,pol=policy(o.mode),registry=o.registry,
    rec=o.rec,changed=o.changed,revision=0,serial=0,closed=false,asks={},session=o.session,
    model=type(o.model)=='string'and o.model or nil,cost_base=tonumber(o.cost_usd)},S)
  self.rpc=o.provider=='codex'and (o.protocol or M.codex_protocol())=='app-server'
  if self.rpc then self.calls={};self.next_id=0;self.items={}end
  return self
end
-- How codex rows are driven: 'app-server' only when the serve was started
-- with BOGGART_CODEX_PROTOCOL=app-server, else 'exec'.
function M.codex_protocol()
  return os.getenv('BOGGART_CODEX_PROTOCOL')=='app-server'and 'app-server'or 'exec'
end
-- A provider session id as Claude and Codex print them. It goes into an argv
-- after a flag, so nothing that could read as an option or a path is taken.
function M.session_id(v)
  return type(v)=='string'and #v>0 and #v<=256 and v:match('^[%w][%w._:-]*$')~=nil
end
-- the mode a launch asked for, as the launch names it
function S:mode()return self.pol.read_only and 'read-only' or 'edit'end

-- Only claude's stream-json session and codex app-server carry a permission
-- channel back.
function S:can_approve()return self.provider=='claude'or self.rpc==true end

function S:_update(fields)
  if self.registry.agents[self.rec.id]~=self.rec then return end
  self.registry:update(self.rec.id,self.rec.generation,fields)
  if self.changed then pcall(self.changed)end
end

function S:_caps()
  local live=not self.closed
  if self.rpc then
    local ready=live and self.handle~=nil and self.ready==true
    return {prompt=ready and self.turn==nil,interrupt=ready and type(self.turn)=='string',approve=live and self.asks[1]~=nil}
  end
  local can_prompt=live and (self.provider=='claude' and self.handle~=nil or self.provider=='codex' and self.handle==nil)
  return {prompt=can_prompt,interrupt=live and self.handle~=nil,approve=live and self.asks[1]~=nil}
end

-- ---- permission asks (BMUX-334) -----------------------------------------------
local ASK_LINES=200   -- the most diff rows one ask carries; the inbox shows a hunk, not a file

local function lines_of(s)
  local out={}
  if type(s)~='string'then return out end
  for l in (s:sub(-1)=='\n' and s or s..'\n'):gmatch('(.-)\n')do out[#out+1]=l end
  return out
end

-- What the inbox shows for one tool call: a one-line summary and, for an
-- edit, the hunk it would write. Claude's own tool names and input fields.
local function describe(tool,input)
  input=type(input)=='table'and input or {}
  local path=type(input.file_path)=='string'and input.file_path or type(input.notebook_path)=='string'and input.notebook_path or nil
  local summary=type(input.command)=='string'and input.command or path or type(input.url)=='string'and input.url
    or type(input.pattern)=='string'and input.pattern or nil
  if not summary then local ok,e=pcall(json.encode,input);summary=ok and e or ''end
  summary=summary:gsub('%s+',' '):sub(1,512)
  local hunk,added,removed={},0,0
  local function row(kind,text)
    if #hunk>=ASK_LINES then return end
    hunk[#hunk+1]={kind,text};if kind=='+'then added=added+1 else removed=removed+1 end
  end
  local edits=type(input.edits)=='table'and input.edits or {input}
  for _,e in ipairs(edits)do
    if type(e)=='table'then
      for _,l in ipairs(lines_of(e.old_string))do row('-',l)end
      for _,l in ipairs(lines_of(e.new_string))do row('+',l)end
    end
  end
  for _,l in ipairs(lines_of(input.content))do row('+',l)end
  local diff=(path and #hunk>0)and {path=path,hunk=hunk,added=added,removed=removed,start_line=1}or nil
  return summary,diff
end

-- The head of the ask queue is the row's request; an empty queue clears it.
function S:_show_ask()
  local a=self.asks[1]
  if a then
    self:_update{state='waiting_for_approval',activity='waiting for approval: '..a.name..' '..a.summary:sub(1,120),
      request={id=a.id,name=a.name,summary=a.summary,diff=a.diff,created=a.created},capabilities=self:_caps()}
  else
    local busy=self.handle and (not self.rpc or self.turn~=nil)
    self:_update{state=busy and 'running' or 'idle',request=false,capabilities=self:_caps()}
  end
end

-- ---- spend (BMUX-338) ----------------------------------------------------------
-- What the row has spent so far, as Fleet's cost_usd. Claude reports its own
-- total_cost_usd on every result: the whole process's spend so far, so the
-- latest one is the process's total, added to what earlier processes of this
-- row (a resume) spent. Codex reports only tokens per turn; they are priced
-- off the pricing table at the row's model, else its default rate, so a
-- Codex figure is an estimate.
function S:_spent(usd)
  if type(usd)~='number'or usd~=usd or usd<0 or usd>=1e9 then return end
  self.cost_usd=usd;self:_update{cost_usd=usd}
end
function S:_claude_cost(total)
  total=tonumber(total);if not total or total<0 then return end
  self.process_cost=math.max(self.process_cost or 0,total)
  self:_spent((self.cost_base or 0)+self.process_cost)
end
function S:_codex_cost(usage)
  if type(usage)~='table'then return end
  local pin,pout=3,15
  local api=rawget(_G,'bog')and bog.api
  if api and api.price_known then pin,pout=api.price_known(self.model)end
  local turn=((tonumber(usage.input)or 0)*pin+(tonumber(usage.output)or 0)*pout)/1e6
  if turn>0 then self:_spent((self.cost_usd or self.cost_base or 0)+turn)end
end

function S:_write(obj)
  if not self.stdin or uv.is_closing(self.stdin)then return nil,'agent has ended'end
  uv.write(self.stdin,json.encode(obj)..'\n')
  return true
end

-- One line from claude that is part of its control protocol, not the
-- transcript. Returns true when the line was one.
function S:_control(ev)
  if ev.type=='control_cancel_request' then
    for i,a in ipairs(self.asks)do if a.id==ev.request_id then table.remove(self.asks,i);self:_show_ask();break end end
    return true
  end
  if ev.type~='control_request'then return false end
  local rid=ev.request_id;local req=type(ev.request)=='table'and ev.request or {}
  if type(rid)~='string'and type(rid)~='number'then return true end
  rid=tostring(rid)
  if req.subtype=='can_use_tool'and type(req.tool_name)=='string'then
    local summary,diff=describe(req.tool_name,req.input)
    self.asks[#self.asks+1]={id=rid,name=req.tool_name,input=type(req.input)=='table'and req.input or {},
      summary=summary,diff=diff,created=os.time()}
    if #self.asks==1 then self:_show_ask()end
  else
    -- nothing else is asked of Fleet (no hooks or SDK MCP servers are
    -- registered); answering keeps claude from waiting on it forever
    self:_write{type='control_response',response={subtype='error',request_id=rid,
      error='unsupported control request: '..tostring(req.subtype)}}
  end
  return true
end

-- ---- codex app-server (BMUX-334) -------------------------------------------------
local RPC_DEADLINE_MS=30000  -- the handshake's deadline: a server that never answers is stopped

-- One request to codex; on(result, err) runs when its response arrives.
function S:_call(method,params,on)
  self.next_id=self.next_id+1
  local id=self.next_id
  self.calls[id]={method=method,on=on}
  local ok,why=self:_write{id=id,method=method,params=params}
  if not ok then self.calls[id]=nil end
  return ok,why
end

-- Rows of a unified diff as the inbox shows them; an added or deleted file's
-- diff is its whole text.
local function codex_hunk(change)
  local kind=type(change.kind)=='table'and change.kind.type or change.kind
  local hunk,added,removed={},0,0
  for _,l in ipairs(lines_of(change.diff))do
    if #hunk>=ASK_LINES then break end
    local mark,text
    if kind=='add'then mark,text='+',l
    elseif kind=='delete'then mark,text='-',l
    elseif l:sub(1,3)~='+++'and l:sub(1,3)~='---'then
      local c=l:sub(1,1)
      if c=='+'or c=='-'then mark,text=c,l:sub(2)end
    end
    if mark then
      hunk[#hunk+1]={mark,text}
      if mark=='+'then added=added+1 else removed=removed+1 end
    end
  end
  return hunk,added,removed
end

-- A server request: an approval becomes an ask; anything else is refused so
-- codex never waits on Fleet for it.
function S:_rpc_request(msg)
  local p=type(msg.params)=='table'and msg.params or {}
  local ask
  if msg.method=='item/commandExecution/requestApproval'then
    local cmd=type(p.command)=='string'and p.command or type(p.reason)=='string'and p.reason or 'run a command'
    ask={name='command',summary=cmd:gsub('%s+',' '):sub(1,512)}
  elseif msg.method=='item/fileChange/requestApproval'then
    local item=self.items[p.itemId]
    local changes=item and type(item.changes)=='table'and item.changes or {}
    local paths={}
    for _,c in ipairs(changes)do if type(c)=='table'and type(c.path)=='string'then paths[#paths+1]=c.path end end
    local first=changes[1]
    local diff
    if type(first)=='table'and type(first.path)=='string'then
      local hunk,added,removed=codex_hunk(first)
      if #hunk>0 then diff={path=first.path,hunk=hunk,added=added,removed=removed,start_line=1}end
    end
    local summary=#paths>0 and table.concat(paths,' ')or type(p.reason)=='string'and p.reason or 'change files'
    ask={name='Edit',summary=summary:sub(1,512),diff=diff}
  end
  if not ask then
    self:_write{id=msg.id,error={code=-32601,message='not supported by Boggart Fleet: '..tostring(msg.method)}}
    return
  end
  ask.id=tostring(msg.id);ask.rpc_id=msg.id;ask.created=os.time()
  self.asks[#self.asks+1]=ask
  if #self.asks==1 then self:_show_ask()end
end

function S:_turn_over(turn)
  self.turn=nil
  -- an ask outlives its turn only on codex's side; Fleet drops it
  self.asks={}
  local status=type(turn)=='table'and turn.status or 'completed'
  local err=type(turn)=='table'and type(turn.error)=='table'and turn.error.message
  self:_update{state='idle',request=false,capabilities=self:_caps(),
    activity=status=='completed'and 'codex turn done'or ('codex turn '..tostring(status)..(err and (': '..tostring(err))or ''))}
end

-- Codex reports a thread's running token total; what this process spent is
-- that total less what the thread had spent before its first report here.
function S:_rpc_tokens(usage)
  if type(usage)~='table'or type(usage.total)~='table'then return end
  local total,last=usage.total,type(usage.last)=='table'and usage.last or {}
  local tin,tout=tonumber(total.inputTokens)or 0,tonumber(total.outputTokens)or 0
  if not self.token_base then
    self.token_base={tin-(tonumber(last.inputTokens)or 0),tout-(tonumber(last.outputTokens)or 0)}
  end
  local pin,pout=3,15
  local api=rawget(_G,'bog')and bog.api
  if api and api.price_known then pin,pout=api.price_known(self.model)end
  local spent=((tin-self.token_base[1])*pin+(tout-self.token_base[2])*pout)/1e6
  self:_spent((self.cost_base or 0)+math.max(0,spent))
end

-- turn/interrupt names the turn, so a turn can be interrupted only once its id
-- is here: the row offers it from then on, not from the prompt
function S:_turn_id(id)
  if type(id)~='string'or type(self.turn)=='string'then return end
  self.turn=id
  self:_update{capabilities=self:_caps()}
end

function S:_rpc_notify(msg)
  local p=type(msg.params)=='table'and msg.params or {}
  local m=msg.method
  if m=='turn/started'and type(p.turn)=='table'then
    self:_turn_id(p.turn.id)
  elseif m=='turn/completed'then
    self:_turn_over(p.turn)
  elseif m=='item/started'or m=='item/completed'then
    local item=type(p.item)=='table'and p.item or {}
    if item.type=='fileChange'and item.id then self.items[item.id]=m=='item/started'and item or nil end
    local text=item.type=='agentMessage'and m=='item/completed'and item.text
      or item.type=='commandExecution'and m=='item/started'and item.command
    if type(text)=='string'and text~=''and not self.asks[1]then
      self:_update{state='running',activity=text:gsub('%s+',' '):sub(1,200)}
    end
  elseif m=='thread/tokenUsage/updated'then
    self:_rpc_tokens(p.tokenUsage)
  elseif m=='serverRequest/resolved'then
    for i,a in ipairs(self.asks)do
      if a.id==tostring(p.requestId)then table.remove(self.asks,i);if i==1 then self:_show_ask()end;break end
    end
  elseif m=='error'and type(p.error)=='table'and not p.willRetry then
    self:_update{activity='codex error: '..tostring(p.error.message):sub(1,200)}
  end
end

function S:_rpc_line(msg)
  if msg.method~=nil and msg.id~=nil then return self:_rpc_request(msg)end
  if msg.method~=nil then return self:_rpc_notify(msg)end
  local call=msg.id~=nil and self.calls[msg.id]
  if not call then return end
  self.calls[msg.id]=nil
  local err=msg.error and (type(msg.error)=='table'and tostring(msg.error.message)or tostring(msg.error))
  if call.on then call.on(type(msg.result)=='table'and msg.result or {},err)end
end

-- The handshake: initialize, initialized, then the row's thread.
function S:_rpc_open()
  local function failed(why)
    if self.closed then return end
    self:_update{state='failed',activity='codex app-server failed: '..tostring(why):sub(1,200),error=tostring(why)}
    self:stop(true)
  end
  local deadline=uv.new_timer()
  uv.timer_start(deadline,RPC_DEADLINE_MS,0,function()
    pcall(uv.close,deadline)
    if not self.ready and not self.closed then failed('no answer to the handshake')end
  end)
  if uv.unref then pcall(uv.unref,deadline)end
  return self:_call('initialize',{clientInfo={name='boggart',title='Boggart Fleet',version='1'}},function(_,err)
    if err then return failed(err)end
    self:_write{method='initialized'}
    local params={cwd=self.cwd,sandbox=self.pol.sandbox,approvalPolicy='on-request',model=self.model}
    local method='thread/start'
    if self.session then method='thread/resume';params.threadId=self.session end
    self:_call(method,params,function(res,terr)
      if terr then return failed(terr)end
      local thread=type(res.thread)=='table'and res.thread or {}
      if M.session_id(thread.id)then self.session=thread.id end
      self.ready=true
      self:_update{state='idle',activity=method=='thread/resume'and 'resumed; waiting for a prompt'or 'waiting for a prompt',
        provider_session=self.session,capabilities=self:_caps()}
    end)
  end)
end

function S:_argv(prompt)
  -- the app-server takes its sandbox and approval policy per thread, so its
  -- argv carries nothing but the subcommand
  if self.rpc then return {self.cmd or FA.exe('codex'),'app-server'}end
  local argv,why=FA.argv(self.provider,{prompt=prompt,cwd=self.cwd,policy=self.pol,
    mcp_config=self.mcp,resume=(self.provider=='codex' or self.resume_on_start) and self.session or nil,
    stream_input=self.provider=='claude'})
  if not argv then return nil,why end
  if self.cmd then argv[1]=self.cmd end
  return argv
end

-- spawn one process: stdin a pipe for claude and codex app-server, /dev/null
-- for codex exec
function S:_spawn(argv)
  local out,err=uv.new_pipe(false),uv.new_pipe(false)
  local stdin=(self.provider=='claude'or self.rpc)and uv.new_pipe(false) or nil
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
    if self.provider=='claude' or self.rpc then
      self.closed=true;self.asks={};self.turn=nil
      local ok=code==0 and (signal or 0)==0
      local what=self.rpc and 'codex app-server' or 'claude'
      self:_update{state=ok and 'exited' or 'failed',activity=what..' '..(ok and 'exited' or 'failed'),
        exit_status=code,term_signal=signal or 0,error=ok and nil or (what..' exited '..tostring(code))}
    else
      local failed=parser.state.error or code~=0
      self:_codex_cost(parser.state.usage)
      self:_update{state='idle',activity=failed and ('codex turn failed: '..tostring(parser.state.error or code)) or 'codex turn done',
        capabilities=self:_caps()}
    end
  end)
  if not handle then
    for _,h in ipairs{stdin,out,err}do if h then pcall(uv.close,h)end end
    return nil,'failed to start '..self.provider..': '..tostring(pid)
  end
  local function line(l)
    if self.rpc then
      local okj,msg=pcall(json.decode,l)
      if okj and type(msg)=='table'then self:_rpc_line(msg)end
      return
    end
    if self.provider=='claude' and l:find('"control_',1,true)then
      local okj,cev=pcall(json.decode,l)
      if okj and type(cev)=='table'and self:_control(cev)then return end
    end
    local ev=parser.feed(l)
    if parser.state.session_id and parser.state.session_id~=self.session then
      self.session=parser.state.session_id;self:_update{provider_session=self.session}
    end
    if not ev then return end
    if ev.kind=='assistant' or ev.kind=='tool' then
      self:_update{state='running',activity=tostring(ev.text):gsub('%s+',' '):sub(1,200)}
    elseif ev.kind=='result' and self.provider=='claude' then
      self:_claude_cost(parser.state.cost)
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
  if self.rpc then
    local argv=self:_argv(nil)
    local ok,serr=self:_spawn(argv);if not ok then return nil,serr end
    local sent,why=self:_rpc_open()
    if not sent then self:stop(true);return nil,why end
    self:_update{state='idle',activity='starting codex app-server',pid=self.pid,input_revision=self.revision,
      provider_session=self.session,capabilities=self:_caps(),cost_usd=self.cost_base}
    return true
  end
  if self.provider=='claude' then
    self.mcp=FA.empty_mcp_config()
    if not self.mcp then return nil,'cannot write the empty MCP config'end
    self.resume_on_start=self.session~=nil
    local argv,why=self:_argv(nil);self.resume_on_start=nil
    if not argv then return nil,why end
    local ok,serr=self:_spawn(argv);if not ok then return nil,serr end
  end
  self:_update{state='idle',activity=self.session and 'resumed; waiting for a prompt' or 'waiting for a prompt',
    pid=self.pid,input_revision=self.revision,provider_session=self.session,capabilities=self:_caps(),
    cost_usd=self.cost_base}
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
  elseif self.rpc then
    if not self.ready then return nil,'codex is still starting'end
    if self.turn then return nil,'a codex turn is running'end
    -- the turn is busy from the request on; its id arrives with the answer
    self.turn=true
    local ok,why=self:_call('turn/start',{threadId=self.session,input={{type='text',text=text,text_elements={}}}},function(res,err)
      if err then return self:_turn_over{status='failed',error={message=err}}end
      if self.turn==true and type(res.turn)=='table'then self:_turn_id(res.turn.id)end
    end)
    if not ok then self.turn=nil;return nil,why end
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
  if self.rpc then
    -- a signal would end the whole server; codex stops just the turn
    if type(self.turn)~='string'then return nil,'nothing is running'end
    local ok,why=self:_call('turn/interrupt',{threadId=self.session,turnId=self.turn})
    if not ok then return nil,why end
    self.serial=self.serial+1
    self:_update{activity='interrupt sent'}
    return true,'interrupt-'..self.serial
  end
  if not self.pid then return nil,'nothing is running'end
  local caps=sys.caps()
  local ok=caps.process_groups and pcall(sys.kill_tree,self.pid,SIGINT) or pcall(uv.process_kill,self.handle,'sigint')
  if not ok then return nil,'interrupt failed'end
  self.serial=self.serial+1
  self:_update{activity='interrupt sent'}
  return true,'interrupt-'..self.serial
end

-- approve(payload{request_id, decision approve|reject}): answer the oldest
-- ask, which is the one the row shows; the next one (if any) takes its place.
function S:approve(payload)
  if not self:can_approve()then return nil,'unsupported by provider'end
  local a=self.asks[1]
  payload=type(payload)=='table'and payload or {}
  if not a or tostring(payload.request_id)~=a.id then return nil,'approval request changed'end
  local allow=payload.decision=='approve'
  if not allow and payload.decision~='reject'then return nil,'decision must be approve or reject'end
  local ok,why
  if self.rpc then
    -- decline lets the turn carry on without it, as claude's deny does
    ok,why=self:_write{id=a.rpc_id,result={decision=allow and 'accept' or 'decline'}}
  else
    local body=allow and {behavior='allow',updatedInput=a.input}
      or {behavior='deny',message='Denied from the Fleet approval inbox'}
    ok,why=self:_write{type='control_response',response={subtype='success',request_id=a.id,response=body}}
  end
  if not ok then return nil,why end
  table.remove(self.asks,1)
  self.serial=self.serial+1
  self:_show_ask()
  self:_update{activity=(allow and 'approved ' or 'denied ')..a.name}
  return true,'approve-'..self.serial
end

-- stop(failed?): a failed handshake stops the process but keeps the row's
-- failed state.
function S:stop(failed)
  self.closed=true;self.asks={};self.turn=nil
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
  if not failed then self:_update{state='stopped',activity='stopped from Fleet'}end
  return true
end

return M
