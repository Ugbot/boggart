-- context_hook.lua -- one optional "context provider" that planning consults
-- before it writes anything down.
--
-- A plan or a ticket written without looking at what is already known (past
-- decisions, research, related work) repeats it or contradicts it. A skill
-- hint asking the model to look first is easy to skip, so plan_new and
-- `tracker task create` call the provider themselves and record what it cited
-- in the plan's context / the ticket's description, where a later reader sees
-- which records the work was planned against.
--
-- The provider is whatever an extension, pack or init file installs; core
-- knows no knowledge base by name:
--
--   require("context_hook").set_provider("my-kb", function(req)
--     -- req = { topic = "...", kind = "plan"|"task", timeout = seconds }
--     return { { id = "rec:1", title = "...", status = "decided" }, ... }
--     -- or nil, "why not"
--   end)
--
-- With no provider installed nothing happens. A provider that fails, raises
-- or overruns its budget never blocks the write: the work is recorded with a
-- one-line "unreachable" note instead, so the reader knows the check did not
-- happen rather than assuming nothing was found.
local M = {}

-- The provider gets this many seconds and is told so in req.timeout. A Lua
-- provider cannot be pre-empted, so an answer that comes back later than this
-- is discarded: planning waits at most one slow call, never acts on it.
M.TIMEOUT = 5
M.MAX_RECORDS = 5

local provider -- { name, fn }

function M.set_provider(name, fn)
  if fn == nil then provider = nil; return true end
  if type(name) ~= "string" or name == "" then return nil, "provider needs a name" end
  if type(fn) ~= "function" then return nil, "provider must be a function" end
  provider = { name = name, fn = fn }
  return true
end

function M.provider() return provider and provider.name or nil end

local okuv, uv = pcall(require, "uv")
local function clock()
  if okuv and uv and uv.hrtime then return uv.hrtime() / 1e9 end
  return os.time()
end

local function one_line(s, n)
  s = tostring(s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #s > n then s = s:sub(1, n - 3) .. "..." end
  return s
end

-- Ask the provider about `topic`. Returns nil when no provider is installed,
-- else { provider, records = {{id,title,status}}, err = string|nil }.
function M.consult(topic, kind)
  if not provider then return nil end
  local req = { topic = tostring(topic or ""), kind = kind, timeout = M.TIMEOUT }
  local t0 = clock()
  local ok, recs, e = pcall(provider.fn, req)
  local res = { provider = provider.name, records = {} }
  if not ok then res.err = "raised: " .. one_line(recs, 160); return res end
  if clock() - t0 > M.TIMEOUT then res.err = "timed out after " .. M.TIMEOUT .. "s"; return res end
  if type(recs) ~= "table" then res.err = one_line(e or "no answer", 160); return res end
  for _, r in ipairs(recs) do
    local id = type(r) == "table" and (r.id or r.iri)
    if type(id) == "string" and id ~= "" then
      res.records[#res.records + 1] = {
        id = id, title = one_line(r.title, 120), status = one_line(r.status, 24) }
      if #res.records >= M.MAX_RECORDS then break end
    end
  end
  return res
end

-- The text recorded with the plan or ticket. Empty when no provider is set.
function M.render(res)
  if not res then return "" end
  if res.err then
    return string.format("Context: %s unreachable (%s); planned without it.", res.provider, res.err)
  end
  if #res.records == 0 then
    return string.format("Context: %s returned no related records.", res.provider)
  end
  local out = { string.format("Context cited (%s):", res.provider) }
  for _, r in ipairs(res.records) do
    local line = "- " .. r.id
    if r.status ~= "" then line = line .. " [" .. r.status .. "]" end
    if r.title ~= "" then line = line .. " " .. r.title end
    out[#out + 1] = line
  end
  return table.concat(out, "\n")
end

-- Append the consult's note to `text` (a plan context or ticket description).
-- Returns text unchanged when no provider is installed.
function M.annotate(text, topic, kind)
  local note = M.render(M.consult(topic, kind))
  if note == "" then return text, nil end
  text = text or ""
  if text ~= "" then text = text .. "\n\n" end
  return text .. note, note
end

return M
