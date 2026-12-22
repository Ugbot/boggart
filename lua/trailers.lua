-- trailers.lua -- the traceability trailers every agent commit carries.
--
-- An agent commit is authored by the human (the repo identity); what it gains
-- here is a way back to the conversation that made it:
--
--   Co-Authored-By: Boggart (<model>) <noreply@boggart.invalid>
--   Boggart-Thread: <thread id>      when the commit belongs to a thread
--   Boggart-Agent: <agent id>        when a Fleet/runtime agent made it
--   Boggart-Session: <session id>    when a session is known
--
-- These keys are a contract: review.commits_for_thread and external consumers
-- read them back with `git log --format=%(trailers)`. Keep them exactly.
--
-- The co-author line is the setting `commit.coauthor` (kv key
-- config.commit.coauthor): unset uses DEFAULT_COAUTHOR, '' turns the line off,
-- anything else is a template where {model} is replaced by the model id. The
-- Boggart-* trailers are not affected by it.
local M = {}

M.COAUTHOR_KEY = "config.commit.coauthor"
M.DEFAULT_COAUTHOR = "Boggart ({model}) <noreply@boggart.invalid>"
M.KEYS = {
  coauthor = "Co-Authored-By",
  thread   = "Boggart-Thread",
  agent    = "Boggart-Agent",
  session  = "Boggart-Session",
  -- the agent principal a commit is authored as (lua/ship.lua, BTEAM-10)
  principal = "Boggart-Principal",
}

-- A trailer value is one line: a newline in an id would forge a second trailer.
local function clean(v)
  if v == nil then return nil end
  local s = tostring(v):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s
end

local function setting()
  local st = bog and bog.store
  if not (st and st.kv_get) then return nil end
  local okk, v = pcall(st.kv_get, M.COAUTHOR_KEY)
  if okk then return v end
  return nil
end

-- The model a commit is attributed to: the caller's, else the session a turn
-- runs on, else the configured default.
function M.model(opts)
  opts = opts or {}
  if clean(opts.model) then return clean(opts.model) end
  local s = bog and bog.active_session and bog.active_session()
  if s and clean(s.model) then return clean(s.model) end
  if bog and bog.session and clean(bog.session.model) then return clean(bog.session.model) end
  if bog and bog.cfg and clean(bog.cfg.model) then return clean(bog.cfg.model) end
  return "unknown"
end

-- The co-author identity, or nil when disabled. opts.coauthor overrides the
-- setting (false or '' disables).
function M.coauthor(opts)
  opts = opts or {}
  local tpl = opts.coauthor
  if tpl == nil then tpl = setting() end
  if tpl == nil then tpl = M.DEFAULT_COAUTHOR end
  if tpl == false or tpl == "" then return nil end
  local model = M.model(opts)
  return clean((tostring(tpl):gsub("{model}", function() return model end)))
end

-- The ordered list of "Key: value" trailer lines for a commit.
function M.for_commit(opts)
  opts = opts or {}
  local out = {}
  local co = M.coauthor(opts)
  if co then out[#out + 1] = M.KEYS.coauthor .. ": " .. co end
  local th, ag, se = clean(opts.thread_id), clean(opts.agent_id), clean(opts.session_id)
  if th then out[#out + 1] = M.KEYS.thread .. ": " .. th end
  if ag then out[#out + 1] = M.KEYS.agent .. ": " .. ag end
  if se then out[#out + 1] = M.KEYS.session .. ": " .. se end
  return out
end

-- `git commit` argv entries: { "--trailer", line, ... } (git >= 2.32).
function M.argv(list)
  local out = {}
  for _, line in ipairs(list or {}) do
    out[#out + 1] = "--trailer"
    out[#out + 1] = line
  end
  return out
end

-- The fallback for a git without --trailer: append a trailer block to the
-- message, after a blank line, as git itself would.
function M.append_block(message, list)
  if not list or #list == 0 then return message end
  local msg = tostring(message or ""):gsub("%s+$", "")
  return msg .. "\n\n" .. table.concat(list, "\n")
end

return M
