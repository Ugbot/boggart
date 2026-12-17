-- questions.lua -- the agent's `choose` questions, parked for a client that is
-- not the local front end (BMUX-197).
--
-- lua/choose.lua parks a turn on an A/B/C/D menu that only a live cTUI,
-- Studio or REPL could answer; a serve turn had none, so the tool printed the
-- menu and carried on as if nobody was there. While a serve job runs, the
-- serve loop binds it here (bind/unbind), and choose parks its question in
-- this registry instead: it gets an id, its thread, and a deadline, the bus
-- hears question:asked, and any client answers it over HTTP
-- (POST /threads/:id/questions/:qid, or /threads/:id/answer). As with parked
-- approvals, every wait has a deadline: the serve loop expires a question
-- nobody answered (question:expired, the tool tells the model so) and a
-- cancelled or stopped turn's questions are dropped (question:resolved).
--
-- Answers are data: the option picked or the text typed. An option's `run`
-- action is not executed for a parked question (it would bypass the
-- permission gate); the model is told what was picked and does the work
-- through its own gated tools.
local M = {}

M.pending = {}                 -- id -> rec (decision == nil while waiting)
M.TEXT_MAX = 16 * 1024         -- longest typed answer accepted
local serial = 0
local bound                    -- the serve job whose turn is running

function M.bind(job) bound = job end
function M.unbind() bound = nil end
function M.bound() return bound end

local function clock() return require("perm").clock() end

local function public_options(rec)
  local out = {}
  for i, o in ipairs(rec.options or {}) do out[i] = { key = o.key, label = o.label } end
  return out
end

function M.view(rec)
  local json = require("json")
  return { id = rec.id, thread_id = rec.thread_id or json.null, job = rec.job, prompt = rec.prompt,
    options = public_options(rec), allow_input = rec.allow_input == true,
    created = rec.created, deadline = rec.deadline, state = rec.decision == nil and "pending" or "answered" }
end

-- Can a question be parked here now? Only inside a bound serve job's turn,
-- from a coroutine that may yield.
function M.available()
  return bound ~= nil and coroutine.isyieldable and coroutine.isyieldable()
end

-- park(rec, timeout_s) -> true once a decision is set (an answer, an expiry or
-- a cancel). Yields on the scheduler until then.
function M.park(rec, timeout_s)
  local job = bound
  serial = serial + 1
  rec.id = "q:" .. require("perm").process_tag() .. "-" .. serial
  rec.thread_id, rec.job = job and job.thread_id, job and job.id
  rec.asked_at, rec.created = clock(), os.time()
  rec.deadline = os.time() + math.ceil(tonumber(timeout_s) or 600)
  rec.parked = true
  M.pending[rec.id] = rec
  local v = M.view(rec)
  bog.events.emit("question:asked", v)
  local proc = require("proc")
  while rec.decision == nil do proc.sleep(0.05) end
  M.pending[rec.id] = nil
  return true
end

-- answer(id, a) -> view | nil, code, why. a: {key = "b"} | {index = 2} |
-- {text = "..."} | {cancel = true}.
function M.answer(id, a)
  local rec = M.pending[id]
  if not rec or rec.decision ~= nil then return nil, "stale_request", "no pending question " .. tostring(id) end
  if type(a) ~= "table" then return nil, "bad_request", "an answer is {key|index|text|cancel}" end
  local CH = require("choose")
  local d
  if a.cancel == true then d = { cancel = true }
  elseif a.key ~= nil then
    local i = type(a.key) == "string" and CH.index_for_key(rec, a.key)
    if not i then return nil, "bad_request", "no option " .. tostring(a.key) end
    d = { index = i }
  elseif a.index ~= nil then
    local i = math.tointeger(tonumber(a.index))
    if not i or not rec.options[i] then return nil, "bad_request", "no option " .. tostring(a.index) end
    d = { index = i }
  elseif type(a.text) == "string" and a.text:find("%S") then
    if not rec.allow_input then return nil, "bad_request", "this question takes one of its options" end
    if #a.text > M.TEXT_MAX then return nil, "too_large", "answer too long" end
    d = { text = a.text }
  else
    return nil, "bad_request", "an answer is {key|index|text|cancel}"
  end
  rec.decision = d
  M.pending[id] = nil
  local o = d.index and rec.options[d.index]
  local out = { id = id, thread_id = rec.thread_id or require("json").null,
    answer = o and { key = o.key, label = o.label } or nil, text = d.text, cancelled = d.cancel or nil }
  bog.events.emit("question:answered", out)
  return out
end

-- expire(rec, reason): nobody answered in time. The tool tells the model.
function M.expire(rec, reason)
  if not rec or rec.decision ~= nil then return false end
  rec.decision = { cancel = true, expired = true, reason = reason or "timeout" }
  if rec.id then M.pending[rec.id] = nil end
  bog.events.emit("question:expired", { id = rec.id, thread_id = rec.thread_id or require("json").null,
    reason = rec.decision.reason })
  return true
end

-- drop(job_id, reason): a cancelled or stopped turn's questions can never be
-- answered now.
function M.drop(job_id, reason)
  for id, rec in pairs(M.pending) do
    if rec.job == job_id and rec.decision == nil then
      rec.decision = { cancel = true, reason = reason }
      M.pending[id] = nil
      bog.events.emit("question:resolved", { id = id, thread_id = rec.thread_id or require("json").null,
        state = reason or "cancelled" })
    end
  end
end

function M.list(filter)
  filter = filter or {}
  local out = {}
  for _, rec in pairs(M.pending) do
    if rec.decision == nil and (filter.thread_id == nil or rec.thread_id == filter.thread_id) then
      out[#out + 1] = M.view(rec)
    end
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

return M
