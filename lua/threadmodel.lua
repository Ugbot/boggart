-- threadmodel.lua -- a thread's own model (BMUX-204).
--
-- Every thread row carries `model` (a model id, a preset name or
-- provider/model, what lua/route.lua resolves) and `provider` (a preset or a
-- catalog provider; when set the spec is provider/model). A thread with no
-- model follows the serve's model.
--
-- One serve runs many threads, one turn at a time, all on the one process
-- session object (bog.active_session). That object's `model` used to carry
-- whatever the last thread set into the next one: a thread opened with a
-- model set it when its session was made, and a thread without one then ran
-- on it. So the model is set per turn, from the row, every time
-- (turn_opts): the thread's own, else the process's. The process's is what
-- the serve started with, kept up to date by bog.set_model (/model), and is
-- never written by a thread.
--
-- Switching mid-thread (switch): the transcript is always Anthropic blocks,
-- and the wire adapters translate it only at the request boundary, so the
-- conversation itself never changes. What changes is what the new model is
-- sent. A switch records meta.handoff = {from, to, at, summary, ...}: from then
-- on a request sends a handoff summary (bounded by thread.handoff_tokens,
-- lua/threadconfig.lua) in place of the first `at` messages, followed by every
-- message after them. The full transcript stays in the store, so GET
-- /threads/:id/history still reads all of it. The summary is built from the
-- transcript without a model call (deterministic, no cost, no wait); it keeps
-- the first request on the new model small whatever the old one's window was,
-- and leaves out provider-specific blocks (signed reasoning, another
-- provider's tool ids) the new wire could not replay.
local json = require("json")
local M = {}

M.SPEC_MAX = 200
M.LINE_MAX = 600   -- bytes of one message in the summary

local process_model   -- the serve's own model; nil until install()
local installed = false

-- install(): remember the process's model and follow /model changes to it.
-- Idempotent.
function M.install()
  if installed then return end
  installed = true
  process_model = bog.session and bog.session.model or nil
  local orig = bog.set_model
  if type(orig) == "function" then
    bog.set_model = function(m, ...)
      if type(m) == "string" and m ~= "" then process_model = m end
      return orig(m, ...)
    end
  end
end

-- The model a thread without one runs on.
function M.process_model()
  if not installed then M.install() end
  if type(process_model) == "string" and process_model ~= "" then return process_model end
  local ok, m = pcall(function() return auth.model() end)
  if ok and type(m) == "string" and m ~= "" then return m end
  return bog.session and bog.session.model or nil
end

-- spec(row) -> the thread's own model spec, or nil when it follows the serve.
function M.spec(row)
  if type(row) ~= "table" then return nil end
  local m = type(row.model) == "string" and row.model ~= "" and row.model or nil
  if not m then return nil end
  local p = type(row.provider) == "string" and row.provider ~= "" and row.provider or nil
  if p and m:sub(1, #p + 1) ~= p .. "/" then return p .. "/" .. m end
  return m
end

-- The spec a thread's turn runs on.
function M.effective(row)
  return M.spec(row) or M.process_model()
end

-- route(row) -> the resolved route the thread's turns use (lua/route.lua)
function M.route(row)
  return require("route").resolve(M.effective(row))
end

-- known_provider(name) -> true when `name` is a preset or a catalog provider
function M.known_provider(name)
  if type(name) ~= "string" or name == "" then return false end
  local okp, t = pcall(function() return require("presets").load() end)
  if okp and type(t) == "table" and t[name] then return true end
  local okc, p = pcall(function() return require("catalog").provider(name) end)
  return okc and p ~= nil
end

-- ---- the handoff summary ----------------------------------------------------------
local function clip(s, n)
  s = tostring(s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #s > n then
    s = s:sub(1, n)
    -- never end inside a UTF-8 sequence
    while #s > 0 and (s:byte(#s) & 0xC0) == 0x80 do s = s:sub(1, -2) end
    if #s > 0 and s:byte(#s) >= 0xC0 then s = s:sub(1, -2) end
    s = s .. "..."
  end
  return s
end

-- one line per message: who, and what it said or did
local function line_of(m)
  if type(m) ~= "table" then return nil end
  local who = m.role == "assistant" and "assistant" or "user"
  if type(m.content) == "string" then return who .. ": " .. clip(m.content, M.LINE_MAX) end
  local parts = {}
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if type(b) == "table" then
      if b.type == "text" and type(b.text) == "string" and b.text:find("%S") then
        parts[#parts + 1] = b.text
      elseif b.type == "tool_use" then
        local okj, input = pcall(json.encode, b.input or {})
        parts[#parts + 1] = "[called " .. tostring(b.name) .. " " .. (okj and input or "") .. "]"
      elseif b.type == "tool_result" then
        local c = b.content
        local text = type(c) == "string" and c or ""
        if type(c) == "table" then
          local t = {}
          for _, x in ipairs(c) do if type(x) == "table" and x.type == "text" then t[#t + 1] = tostring(x.text) end end
          text = table.concat(t, " ")
        end
        parts[#parts + 1] = "[result" .. (b.is_error and " (error)" or "") .. ": " .. clip(text, 200) .. "]"
      end
    end
  end
  if #parts == 0 then return nil end
  return who .. ": " .. clip(table.concat(parts, " "), M.LINE_MAX)
end

local function tokens(s) return (#s + 3) // 4 end

-- summary(msgs, n, cap, from, to) -> text, tokens. The first n messages as
-- one text of at most `cap` estimated tokens (characters / 4, the rule
-- lua/window.lua uses): the opening request first when it fits, then the most
-- recent messages, newest kept first, in the order they were said.
function M.summary(msgs, n, cap, from, to)
  cap = math.max(64, math.tointeger(cap) or 2000)
  local head = string.format("[Handoff] This thread ran on %s and continues on %s. The %d earlier "
    .. "message%s, summarised (the full transcript stays in the thread's history):",
    tostring(from), tostring(to), n, n == 1 and "" or "s")
  local budget = cap * 4 - #head - 64
  local lines = {}
  for i = 1, n do lines[i] = line_of(msgs[i]) end
  local keep = {}
  local first
  for i = 1, n do if lines[i] and msgs[i].role ~= "assistant" then first = i; break end end
  if first and #lines[first] + 1 <= budget then
    keep[first] = true
    budget = budget - #lines[first] - 1
  end
  local omitted = 0
  for i = n, 1, -1 do
    if lines[i] and not keep[i] then
      if #lines[i] + 1 <= budget then keep[i] = true; budget = budget - #lines[i] - 1
      else omitted = omitted + 1 end
    end
  end
  local out = { head }
  local gap = false
  for i = 1, n do
    if keep[i] then
      if gap then out[#out + 1] = "(... earlier messages left out ...)"; gap = false end
      out[#out + 1] = lines[i]
    elseif lines[i] then
      gap = true
    end
  end
  if gap then out[#out + 1] = "(... earlier messages left out ...)" end
  local text = table.concat(out, "\n")
  -- a cap too small for the header and one line still holds: cut the text
  if tokens(text) > cap then text = clip(text, cap * 4 - 3) end
  return text, tokens(text), omitted
end

-- ---- the request view ------------------------------------------------------------
local function digest(msgs, n)
  local ok, d = pcall(function() return require("threadops")._msg_digest(msgs, n) end)
  return ok and d or nil
end

-- view(h) -> function(messages) -> the messages a request sends, or nil when
-- the handoff does not apply (no handoff, or the transcript no longer starts
-- with the messages it summarised: a revert cut it, or a compaction rewrote it).
-- The handoff each view was made from (weak: a view dies with its turn), so
-- a turn that crosses to a worker actor carries the view as data (spec_of)
-- and the actor builds the same view (workers.session_turn).
local view_specs = setmetatable({}, { __mode = "k" })

-- spec_of(view) -> the plain handoff a view from M.view was made from, or nil
-- for any other function.
function M.spec_of(v)
  local h = view_specs[v]
  if not h then return nil end
  return { summary = h.summary, at = h.at, digest = h.digest }
end

function M.view(h)
  if type(h) ~= "table" or type(h.summary) ~= "string" then return nil end
  local at = math.tointeger(h.at) or 0
  if at < 1 then return nil end
  local function view(msgs)
    if type(msgs) ~= "table" or #msgs <= at then return msgs end
    if h.digest and digest(msgs, at) ~= h.digest then return msgs end
    local out = {}
    local first = msgs[at + 1]
    local summary_block = { type = "text", text = h.summary }
    if type(first) == "table" and first.role == "user" then
      -- the first message after the cut carries the summary; a tool result
      -- whose call was summarised away goes with the call
      local content = { summary_block }
      if type(first.content) == "string" then
        content[2] = { type = "text", text = first.content }
      else
        for _, b in ipairs(type(first.content) == "table" and first.content or {}) do
          if not (type(b) == "table" and b.type == "tool_result") then content[#content + 1] = b end
        end
      end
      local copy = {}
      for k, v in pairs(first) do copy[k] = v end
      copy.content = content
      out[1] = copy
    else
      out[1] = { role = "user", content = { summary_block } }
      out[2] = first
    end
    for i = at + 2, #msgs do out[#out + 1] = msgs[i] end
    return out
  end
  view_specs[view] = h
  return view
end

-- turn_opts(job, S, opts): a thread job's turn runs on its thread's model.
-- Sets S.model (the session the turn runs in) and opts.model, and the
-- request view when the thread switched model with a handoff. Any other job
-- runs on the process's model: a thread's model never outlives its turn.
function M.turn_opts(job, S, opts)
  if not installed then M.install() end
  job = job or {}
  -- the thread the turn runs in: named by the job, or bound by begin_turn
  -- from the job's session (POST /prompt {session} of a thread's session)
  local tid = job.thread_id
  if tid == nil then
    local okc, cur = pcall(function() return require("threadops").current() end)
    if okc then tid = cur end
  end
  local row = tid and require("threadstore").get(tid) or nil
  -- a job on a plain session keeps the model that session was saved with
  if not row and job.sid ~= nil then return opts end
  local spec = row and M.spec(row) or nil
  local eff = spec or M.process_model()
  if S and eff then S.model = eff end
  if spec and opts then opts.model = spec end
  if row and opts then
    local meta = type(row.meta) == "table" and row.meta or {}
    local h = meta.handoff
    if type(h) == "table" and h.to == eff then
      local v = M.view(h)
      if v then opts.messages_view = v end
    end
  end
  return opts
end

-- ---- switch ----------------------------------------------------------------------
local function session_messages(row)
  local sid = row.session_id
  if sid == nil then return {} end
  local S = bog.active_session and bog.active_session()
  if S and S.id ~= nil and tostring(S.id) == tostring(sid) then return S.messages or {} end
  local okl, s = pcall(bog.store.sess_load, sid)
  return (okl and s and s.messages) or {}
end

-- describe(row) -> {model, provider, effective, follows_serve, route = {model,
-- wire, url host, name}, handoff = {...} | nil}
function M.describe(row)
  local r = M.route(row)
  local meta = type(row.meta) == "table" and row.meta or {}
  local h = type(meta.handoff) == "table" and meta.handoff or nil
  local host = type(r.url) == "string" and r.url:match("^https?://([^/]+)") or nil
  return {
    model = (type(row.model) == "string" and row.model ~= "") and row.model or nil,
    provider = (type(row.provider) == "string" and row.provider ~= "") and row.provider or nil,
    effective = M.effective(row), follows_serve = M.spec(row) == nil,
    route = { model = r.model, wire = r.wire or "anthropic", host = host, name = r.name },
    handoff = h and { from = h.from, to = h.to, from_wire = h.from_wire, to_wire = h.to_wire, at = h.at,
      tokens = h.tokens, cap = h.cap, omitted = h.omitted, created = h.created, summary = h.summary } or nil,
  }
end

-- switch(id, {model, provider?}) -> row, info | nil, code, why
-- model "" or "serve" returns the thread to the serve's model.
function M.switch(id, o)
  o = o or {}
  local TS = require("threadstore")
  local row = TS.get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  if row.state == "removed" or row.state == "archived" or row.state == "landed" or row.state == "moved" then
    return nil, "conflict", "thread " .. row.id .. " is " .. row.state
  end
  local model, provider = o.model, o.provider
  if type(model) ~= "string" or #model > M.SPEC_MAX or model:find("[%c]") then
    return nil, "bad_request", "`model` must be a model id, a preset or provider/model"
  end
  if provider ~= nil and (type(provider) ~= "string" or #provider > 64) then
    return nil, "bad_request", "`provider` must be a preset or provider name"
  end
  if model == "serve" then model = "" end
  if model == "" then provider = nil end
  if provider == "" then provider = nil end
  if provider and not M.known_provider(provider) then
    return nil, "bad_request", "unknown provider " .. provider .. " (a preset or a catalog provider)"
  end
  local before = M.effective(row)
  local from_route = M.route(row)
  local probe = { model = model, provider = provider or "" }
  local after = M.spec(probe) or M.process_model()
  local to_route = require("route").resolve(after)
  local meta = type(row.meta) == "table" and row.meta or {}
  local info = { from = before, to = after, from_wire = from_route.wire or "anthropic",
    to_wire = to_route.wire or "anthropic", changed = before ~= after }
  local fields = { model = model, provider = provider or "" }
  if info.changed then
    local msgs = session_messages(row)
    local n = #msgs
    if n > 0 then
      local cap = require("threadconfig").resolve("thread.handoff_tokens", row.repo) or 2000
      local text, toks, omitted = M.summary(msgs, n, cap, before, after)
      meta.handoff = { from = before, to = after, from_wire = info.from_wire, to_wire = info.to_wire,
        at = n, digest = digest(msgs, n), summary = text, tokens = toks, cap = cap,
        omitted = omitted > 0 and omitted or nil, created = os.time() }
      info.handoff = { at = n, tokens = toks, cap = cap, omitted = omitted }
    else
      meta.handoff = nil
    end
    fields.meta = meta
  end
  local new, why = TS.set(row.id, fields)
  if not new then return nil, "internal", tostring(why) end
  -- the next thread in this repository starts on it (BMUX-336)
  pcall(require("threadconfig").remember, row.repo, "model",
    model ~= "" and { model = model, provider = provider } or nil)
  if info.changed and bog.events and bog.events.emit then
    pcall(bog.events.emit, "thread:model", { thread_id = row.id, from = before, to = after,
      from_wire = info.from_wire, to_wire = info.to_wire, handoff = info.handoff })
  end
  return new, info
end

return M
