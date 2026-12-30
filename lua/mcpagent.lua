-- mcpagent.lua -- boggart itself as MCP tools (BTEAM-58).
--
-- lua/mcpserve.lua exposes boggart's *tools*; these expose the *agent*:
--
--   boggart_run         run one agent turn and return the -p json result object
--                       (lua/turnevents.lua) as structuredContent, with progress
--                       notifications while it works          (opt-in: --allow)
--   boggart_sessions    recent sessions                        (read-only)
--   boggart_transcript  a session's messages, flattened, bounded (read-only)
--   boggart_diff        git diff of the working tree, or of a thread's worktree
--                                                              (read-only)
--   boggart_approve     answer a pending approval in serve's inbox (opt-in)
--
-- Same rules as every other tool here: a caller sees only what the allow-list
-- names, and a boggart_run turn follows the headless permission rules (no
-- prompts; refusals are in the result's refused[]). Every wait has a deadline:
-- boggart_run takes timeout_s (default the server's --timeout), git calls 30 s.
--
-- Over `boggart mcp` (stdio) boggart_run runs the turn in this process and
-- answers when it ends. Over serve's HTTP /mcp a handler cannot run a turn
-- (it runs on the serve loop), so boggart_run queues the turn like POST /prompt
-- and answers {accepted, job_id}; the /mcp route (lua/control.lua) then holds
-- the reply until the job ends, up to wait_s, and answers with the turn's
-- answer instead (BTEAM-67). Past wait_s the caller gets the job id, and
-- boggart_sessions / boggart_transcript follow it.
local json = require("json")
local M = {}

local function arr(t) if #t == 0 then return json.array end return t end

local function result(structured, text, is_err)
  return { content = { { type = "text", text = text or json.encode(structured) } },
           structuredContent = structured, isError = is_err and true or false }
end
-- A typed failure: the "Tool error: [kind] message" text a model reads, and
-- { kind, message, status, data } in structuredContent (lua/toolresult.lua).
local function tool_error(kind, msg)
  local TR = require("toolresult")
  return TR.mcp(TR.error_text(kind, msg))
end

-- A message's content as one bounded string.
local TEXT_CAP = 4000
local function flatten(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if type(b) == "table" then
      if b.type == "text" then parts[#parts + 1] = tostring(b.text or "")
      elseif b.type == "tool_use" then parts[#parts + 1] = "[tool_use " .. tostring(b.name) .. "]"
      elseif b.type == "tool_result" then
        local c = b.content
        if type(c) == "table" then
          local t = {}
          for _, x in ipairs(c) do t[#t + 1] = type(x) == "table" and tostring(x.text or "") or tostring(x) end
          c = table.concat(t)
        end
        parts[#parts + 1] = "[tool_result] " .. tostring(c or "")
      end
    end
  end
  return table.concat(parts, "\n")
end

-- Shell quoting, not Lua's %q: inside double quotes the shell still expands
-- $(...) and backticks, and a directory name is not ours to trust.
local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end

local function git(dir, args)
  local r = sys.exec("git -C " .. shq(dir) .. " " .. args .. " 2>/dev/null", 30)
  if type(r) ~= "table" or r.code ~= 0 then return nil end
  return r.out or ""
end

local function cwd() return (sys.cwd and sys.cwd()) or os.getenv("PWD") or "." end

M.TOOLS = {}
local function tool(t) M.TOOLS[#M.TOOLS + 1] = t; return t end

tool {
  name = "boggart_sessions",
  description = "Recent boggart sessions: id, title, model, updated.",
  input_schema = { type = "object", properties = {
    limit = { type = "integer", description = "how many (default 20, at most 200)" } } },
  run = function(a)
    local n = math.min(math.max(tonumber(a.limit) or 20, 1), 200)
    local list = bog.store.sess_list(n) or {}
    local out = {}
    for i, s in ipairs(list) do
      out[i] = { id = s.id, title = s.title or json.null, model = s.model or json.null,
                 updated = s.updated or json.null }
    end
    return result({ sessions = arr(out) })
  end,
}

tool {
  name = "boggart_transcript",
  description = "A session's messages (role and flattened text, newest last, bounded).",
  input_schema = { type = "object", required = { "session_id" }, properties = {
    session_id = { type = "integer" },
    limit = { type = "integer", description = "the last N messages (default 50, at most 500)" } } },
  run = function(a)
    local id = tonumber(a.session_id)
    if not id then return tool_error("validation_error", "session_id is required") end
    local s = bog.store.sess_load(id)
    if not s then return tool_error("not_found", "no session " .. tostring(id)) end
    local msgs = s.messages or {}
    local n = math.min(math.max(tonumber(a.limit) or 50, 1), 500)
    local out = {}
    for i = math.max(1, #msgs - n + 1), #msgs do
      local m = msgs[i]
      local text = flatten(m.content)
      if #text > TEXT_CAP then text = text:sub(1, TEXT_CAP) .. "..." end
      out[#out + 1] = { role = m.role, text = text }
    end
    return result({ session_id = id, title = s.title or json.null, model = s.model or json.null,
                    total = #msgs, messages = arr(out) })
  end,
}

local DIFF_CAP = 200000
tool {
  name = "boggart_diff",
  description = "The uncommitted git diff (status and patch) of the working tree, or of a thread's worktree.",
  input_schema = { type = "object", properties = {
    thread_id = { type = "string", description = "a /threads thread id (serve); default: the working directory" } } },
  run = function(a)
    local dir = cwd()
    if a.thread_id ~= nil then
      local id = tostring(a.thread_id)
      if not id:match("^t_[2-7a-z]+$") or #id > 40 then return tool_error("validation_error", "invalid thread id") end
      local ok, row = pcall(function() return require("threadstore").get(id) end)
      if not ok or not row then return tool_error("not_found", "no thread " .. id) end
      dir = row.cwd or dir
    end
    local status = git(dir, "status --porcelain=v1 --untracked-files=all")
    if not status then return tool_error("host_capability_error", "not a git work tree: " .. dir) end
    local files = {}
    for line in status:gmatch("[^\n]+") do
      files[#files + 1] = { status = line:sub(1, 2), path = line:sub(4) }
    end
    local patch = git(dir, "diff HEAD --no-color") or git(dir, "diff --no-color") or ""
    local cut = #patch > DIFF_CAP
    if cut then patch = patch:sub(1, DIFF_CAP) end
    return result({ cwd = dir, files = arr(files), patch = patch, truncated = cut },
      #patch > 0 and patch or "(no changes)")
  end,
}

tool {
  name = "boggart_run",
  description = "Run one boggart agent turn on a prompt and return its result: ok, answer, verdict, "
    .. "session_id, diff.files, refused[] (gated tools follow the headless permission rules; nobody is asked).",
  direct = true, -- runs the scheduler itself; must not be driven from inside it
  input_schema = { type = "object", required = { "prompt" }, properties = {
    prompt = { type = "string" },
    session_id = { type = "integer", description = "continue this session (default: a new one)" },
    model = { type = "string" },
    timeout_s = { type = "integer", description = "deadline for the whole turn in seconds" },
    wait_s = { type = "integer", description = "over serve's HTTP /mcp: seconds to wait for the answer "
      .. "(default 50); past it the reply is the job id to follow. 0 answers with the job id at once" } } },
  run = function(a, env)
    if type(a.prompt) ~= "string" or a.prompt == "" then return tool_error("validation_error", "prompt is required") end
    local ctx = env and env.ctx or {}
    local note = env and env.notify or function() end
    if ctx.transport == "http" then
      -- The serve loop cannot wait for a turn: queue it, as POST /prompt does.
      -- A session that belongs to a thread is that thread: its turn goes
      -- through the thread's door (one active turn, none during a commit or
      -- push, the job carries thread_id), the same way POST /prompt routes it.
      local C = require("control")
      local sid = a.session_id
      if sid ~= nil and math.type(sid) ~= "integer" then return tool_error("validation_error", "session_id must be an integer") end
      if sid ~= nil then
        if not bog.store.sess_exists(sid) then return tool_error("not_found", "no session " .. sid) end
        local okb, row = pcall(require("threadstore").by_session, sid)
        if okb and row then
          local status, body = require("threadapi").prompt_thread(row, a.prompt,
            { source = "mcp", approvals = "headless" })
          local okd, b = pcall(json.decode, body or "")
          b = okd and type(b) == "table" and b or {}
          if tonumber(status) == nil or tonumber(status) >= 300 then
            return tool_error(require("toolresult").kind_for(b.code or status), tostring(b.code or status) .. ": " .. tostring(b.error or "refused"))
          end
          if b.delivery == "queue" then
            -- behind a prompt the thread held from before a restart: the job
            -- that will run this one does not exist yet
            local item = type(b.item) == "table" and b.item.id or nil
            return result({ accepted = true, item_id = item, session_id = sid, thread_id = row.id },
              "queued as follow-up " .. tostring(item) .. " on thread " .. row.id .. ", behind an older prompt it held; "
              .. "follow it with boggart_sessions and boggart_transcript")
          end
          return result({ accepted = true, job_id = b.id, session_id = sid, thread_id = row.id },
            "queued as job " .. tostring(b.id) .. " on thread " .. row.id
            .. "; follow it with boggart_sessions and boggart_transcript")
        end
      end
      local job, why = C.enqueue_prompt(a.prompt, "mcp", { sid = sid })
      if not job then return tool_error("validation_error", why) end
      return result({ accepted = true, job_id = job, session_id = sid or json.null },
        "queued as job " .. tostring(job) .. "; follow it with boggart_sessions and boggart_transcript")
    end
    if coroutine.isyieldable() then return tool_error("host_capability_error", "boggart_run cannot run inside another turn") end
    local te = require("turnevents")
    if a.session_id ~= nil then
      if not bog.resume_session(tonumber(a.session_id)) then
        return tool_error("not_found", "no session " .. tostring(a.session_id))
      end
      require("threadmode").hold_session(a.session_id)
    else
      bog.new_session()
      require("threadmode").hold_session(nil)
    end
    local S = bog.active_session()
    if type(a.model) == "string" and a.model ~= "" then S.model = a.model end
    local c = te.collector({ on_line = function(obj)
      if obj.type == "system" then note("started session " .. tostring(obj.session_id))
      elseif obj.type == "tool_call" then note("tool " .. tostring(obj.name))
      elseif obj.type == "approval_refused" then note("refused " .. tostring(obj.tool))
      end
    end })
    local deadline = tonumber(a.timeout_s) or ctx.deadline_s
    local res = te.run(S, a.prompt, c, { deadline_s = deadline })
    local text = res.ok and res.answer or ("Tool error: " .. tostring(res.error ~= json.null and res.error or res.verdict))
    return result(res, text ~= "" and text or "(no text)", not res.ok)
  end,
}

tool {
  name = "boggart_approve",
  description = "Answer a pending approval in boggart serve's inbox: decision allow | deny | always.",
  input_schema = { type = "object", required = { "id", "decision" }, properties = {
    id = { type = "string" }, decision = { type = "string", enum = { "allow", "deny", "always" } } } },
  run = function(a, env)
    local ctx = env and env.ctx or {}
    if ctx.transport ~= "http" then
      return tool_error("host_capability_error", "only `boggart serve` has an approval inbox; use its /mcp endpoint")
    end
    local res, code, why = require("approvals").decide(tostring(a.id or ""), a.decision, ctx.decided_by)
    if not res then return tool_error(require("toolresult").kind_for(code), tostring(code) .. ": " .. tostring(why)) end
    return result(res, "decided " .. tostring(a.id))
  end,
}

return M
