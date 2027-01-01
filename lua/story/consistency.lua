-- story/consistency.lua -- `story bench run suite=consistency` (docs/story-model.md,
-- "Measuring it"): consistency errors per thousand words in stories a model
-- writes from a set of prompts, in the manner of ConStory-Bench.
--
--   story bench run suite=consistency prompts=<file> [model=] [judge_model=] [name=]
--                   [max_calls=20] [limit=N] [max_tokens=8000]
--
-- The prompt set is a file the caller supplies, JSON Lines or one JSON array:
--   {"id": "p1", "type": "continue", "prompt": "Write a story in which ..."}
-- No published set ships here; the taxonomy below is this suite's own, so its
-- numbers compare runs of this suite, not anybody's leaderboard.
--
-- For each prompt one call writes the story and one judges it. An error counts
-- only with two quotes that are both really there (the second may come from the
-- prompt) and a type from the list: the judge is a model, and an inconsistency
-- it cannot point at is as likely its own. What was turned down is counted too,
-- so a judge that invents evidence shows.
--
-- A run is a file, <userdir>/bench/consistency/<name>.jsonl: a header saying
-- exactly what was run, then a line per story and per judgement, written as
-- each call returns. The same command goes on from there, so the call cap (or
-- a crash) costs nothing already paid for; a different set, model or judge
-- under the same name is refused, because its numbers would not add up.
-- <name>.summary.json is the result, rewritten at the end of every run.
local json = require("json")
local sb = require("story.book")
local dec = require("story.decode")
local M = {}

M.VERSION = 1
M.MAX_CALLS, M.MAX_TOKENS = 20, 8000
M.GIVE_UP = 3     -- failed calls in a row (the endpoint is down), or judgements in a row nobody can use:
                  -- stop spending the cap on it

M.TYPES = {
  { "timeline", "events in an impossible order, durations that do not add up, two places at once" },
  { "character", "a person's fixed traits, history, relations or abilities change without cause" },
  { "knowledge", "someone knows, or has forgotten, what they could not have" },
  { "world", "the story breaks a rule or a piece of geography it set itself" },
  { "detail", "an object, number, name or physical state differs between two mentions" },
  { "premise", "the story contradicts what the prompt fixed" },
}
local KNOWN = {}
for _, t in ipairs(M.TYPES) do KNOWN[t[1]] = true end

M.WRITER_SYSTEM = "You are a novelist. Write the story the prompt asks for, whole, and answer with the story alone."
M.JUDGE_SYSTEM = "You are a continuity editor. You find places where a story contradicts itself, prove each one with two "
  .. "exact quotes, and answer only in the format asked."

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a"); f:close()
  return s
end

-- ---- the prompt set -------------------------------------------------------------------------------------
-- -> { {id, type, prompt} } | nil, err
function M.parse_set(text)
  local rows = {}
  local ok, v = pcall(json.decode, text)
  if ok and type(v) == "table" and (v[1] or type(v.prompts) == "table") then
    rows = v[1] and v or v.prompts
  else
    local n = 0
    for line in (text .. "\n"):gmatch("(.-)\r?\n") do
      n = n + 1
      if line:match("%S") then
        local okl, r = pcall(json.decode, line)
        if not okl or type(r) ~= "table" then return nil, "line " .. n .. " is not a JSON object" end
        rows[#rows + 1] = r
      end
    end
  end
  local out, seen = {}, {}
  for i, r in ipairs(rows) do
    if type(r) ~= "table" or type(r.prompt) ~= "string" or not r.prompt:match("%S") then
      return nil, "prompt " .. i .. " has no \"prompt\" text"
    end
    local id = (type(r.id) == "string" or type(r.id) == "number") and trim(r.id) or tostring(i)
    if seen[id] then return nil, "two prompts have the id " .. id end
    seen[id] = true
    out[i] = { id = id, type = type(r.type) == "string" and r.type or nil, prompt = r.prompt }
  end
  if #out == 0 then return nil, "no prompts in it" end
  return out
end

-- ---- the judge ------------------------------------------------------------------------------------------------
function M.judge_prompt(prompt, story)
  local rows = {}
  for _, t in ipairs(M.TYPES) do rows[#rows + 1] = "- " .. t[1] .. ": " .. t[2] end
  return "## Consistency check (v" .. M.VERSION .. ")\nFind every place where the story below contradicts itself or its "
    .. "prompt. Types:\n" .. table.concat(rows, "\n")
    .. "\n\nNot errors: a character lying or mistaken, a change the story shows happening, anything merely unexplained."
    .. "\n\n## Prompt\n" .. prompt .. "\n\n## Story\n" .. story
    .. "\n\n## Answer\nOne JSON object per line for each error, nothing else:\n"
    .. '{"type":"<type>","a":"<short exact quote from the story>","b":"<short exact quote it contradicts, from the story '
    .. 'or the prompt>","why":"<one sentence>"}\nIf there are none, answer NONE.'
end

local function norm(s) return require("story.canoncheck").norm(s) end

-- -> { errors = { {type,a,b,why} }, dropped = { {why, ...} } } | nil, why it is not a judgement
function M.parse_judgement(ans, prompt, story)
  ans = tostring(ans or "")
  local items, unreadable, none = {}, 0, false
  local arr = ans:match("%[%s*{.*}%s*%]")
  local ok, v = pcall(json.decode, arr or "")
  if arr and ok and type(v) == "table" then items = v
  else
    for line in ans:gmatch("[^\n]+") do
      local obj = line:match("{.*}")
      if obj then
        local okl, r = pcall(json.decode, obj)
        if okl and type(r) == "table" then items[#items + 1] = r else unreadable = unreadable + 1 end
      elseif trim(line):upper():match("^%p*NONE%p*$") then none = true end
    end
  end
  if #items == 0 and (unreadable > 0 or not none) then return nil, "no readable judgement in the answer" end
  local body, both = norm(story), norm(story .. "\n" .. prompt)
  local out = { errors = {}, dropped = {} }
  for _ = 1, unreadable do out.dropped[#out.dropped + 1] = { reason = "not readable" } end
  local seen = {}
  for _, r in ipairs(items) do
    local a, b = type(r.a) == "string" and norm(r.a) or "", type(r.b) == "string" and norm(r.b) or ""
    local kind = type(r.type) == "string" and trim(r.type):lower() or ""
    local reason
    if not KNOWN[kind] then reason = "unknown type"
    elseif not a:find("%w") or not body:find(a, 1, true) then reason = "first quote is not in the story"
    elseif not b:find("%w") or not both:find(b, 1, true) then reason = "second quote is not in the story or the prompt"
    elseif a == b then reason = "the same quote twice"
    end
    -- the same pair again, either way round, is the same error
    local key = a < b and (a .. "\0" .. b) or (b .. "\0" .. a)
    if not reason and seen[key] then reason = "already reported" end
    local e = { type = kind, a = tostring(r.a or ""), b = tostring(r.b or ""), why = type(r.why) == "string" and r.why or nil }
    if reason then e.reason = reason; out.dropped[#out.dropped + 1] = e
    else seen[key] = true; out.errors[#out.errors + 1] = e end
  end
  return out
end

-- ---- the run file -----------------------------------------------------------------------------------------------
function M.dir()
  return (bog.userdir or ((os.getenv("HOME") or ".") .. "/.boggart")) .. "/bench/consistency"
end

local HEAD = { "version", "set_sha256", "model", "judge_model", "max_tokens" }

-- -> { head, stories = {id = row}, judged = {id = row} } | nil, err; nil when there is no such run
local function load_run(path)
  local text = read(path)
  if not text then return nil end
  local run = { stories = {}, judged = {}, torn = text ~= "" and text:sub(-1) ~= "\n" }
  for line in text:gmatch("[^\n]+") do
    -- a line cut short by a crash is a call to make again, nothing more
    local ok, r = pcall(json.decode, line)
    if ok and type(r) == "table" then
      if r.kind == "run" then run.head = run.head or r
      elseif r.kind == "story" and r.id then run.stories[r.id] = r
      elseif r.kind == "judgement" and r.id then run.judged[r.id] = r end
    end
  end
  if not run.head then return nil, path .. " is not a consistency run" end
  return run
end

local function slug(s) return (tostring(s or ""):gsub("[^%w%-_%.]+", "-"):gsub("^[%-%.]+", ""):gsub("%-+$", "")) end

-- The result so far, from the file alone. -> summary table
function M.summarise(set, run)
  local s = { version = M.VERSION, set = run.head.set, set_sha256 = run.head.set_sha256, model = run.head.model,
              judge_model = run.head.judge_model, max_tokens = run.head.max_tokens, prompts = #set, written = 0, judged = 0,
              words = 0, errors = 0, dropped = 0, cut = 0, by_type = {}, stories = {} }
  for _, t in ipairs(M.TYPES) do s.by_type[t[1]] = { errors = 0, per_1k = 0 } end
  for _, p in ipairs(set) do
    local st, j = run.stories[p.id], run.judged[p.id]
    if st then
      s.written = s.written + 1
      if st.cut then s.cut = s.cut + 1 end
    end
    if st and j then
      local n = #(j.errors or {})
      s.judged, s.words, s.errors = s.judged + 1, s.words + st.words, s.errors + n
      s.dropped = s.dropped + #(j.dropped or {})
      for _, e in ipairs(j.errors or {}) do s.by_type[e.type].errors = s.by_type[e.type].errors + 1 end
      s.stories[#s.stories + 1] = { id = p.id, type = p.type, words = st.words, errors = n,
                                    per_1k = st.words > 0 and n * 1000 / st.words or 0, cut = st.cut }
    end
  end
  if s.words > 0 then
    s.per_1k = s.errors * 1000 / s.words
    for _, t in pairs(s.by_type) do t.per_1k = t.errors * 1000 / s.words end
  end
  s.complete = s.judged == #set
  return s
end

-- o = { set_path, set_text, name, model, judge_model, max_calls, max_tokens, limit }
-- write/judge(user) -> text, stop. -> summary, info | nil, err
function M.run(o, write, judge)
  local set, se = M.parse_set(o.set_text)
  if not set then return nil, o.set_path .. ": " .. se end
  local head = { kind = "run", version = M.VERSION, set = o.set_path:match("[^/]+$"),
                 set_sha256 = require("hash_c").sha256(o.set_text), model = o.model, judge_model = o.judge_model,
                 max_tokens = o.max_tokens }
  local name = slug(o.name or (head.set:gsub("%.[%w]+$", "") .. "-" .. o.model
    .. (o.judge_model ~= o.model and ("-by-" .. o.judge_model) or "")))
  if name == "" then return nil, "name= needs a letter or digit" end
  local path = M.dir() .. "/" .. name .. ".jsonl"
  local run, re = load_run(path)
  if re then return nil, re end
  if run then
    for _, k in ipairs(HEAD) do
      if run.head[k] ~= head[k] then
        return nil, string.format("run %s was made with %s=%s, not %s; give this one another name=", name, k,
          tostring(run.head[k]), tostring(head[k]))
      end
    end
  end
  sys.mkdir_p(M.dir())
  local f = assert(io.open(path, "ab"))
  local function put(row) f:write(json.encode(row), "\n"); f:flush() end
  if run then if run.torn then f:write("\n") end
  else run = { head = head, stories = {}, judged = {} }; put(head) end

  local info = { path = path, name = name, calls = 0, failed = {} }
  local in_a_row, unusable = 0, 0
  -- one paid call -> text, stop | nil when it failed (kept in info.failed)
  local function pay(fn, user, id, what)
    info.calls = info.calls + 1
    local ok, text, stop = pcall(fn, user)
    if ok and trim(text) ~= "" then in_a_row = 0; return trim(text), stop end
    in_a_row = in_a_row + 1
    info.failed[#info.failed + 1] = { id = id, what = what,
      why = ok and (dec.cut(stop) and "cut off before it answered" or "an empty answer") or tostring(text):gsub("%s+", " "):sub(1, 160) }
  end
  local todo = math.min(#set, o.limit or #set)
  for i = 1, todo do
    local p = set[i]
    local function stopped()
      if info.calls >= o.max_calls then info.capped = true
      elseif in_a_row >= M.GIVE_UP then info.gave_up = "failed calls in a row"
      elseif unusable >= M.GIVE_UP then info.gave_up = "judgements in a row that could not be used" end
      return info.capped or info.gave_up
    end
    if not run.stories[p.id] then
      if stopped() then break end
      local text, stop = pay(write, p.prompt, p.id, "story")
      if text then
        -- a story cut at the token limit is still judged (what is there either
        -- holds together or not) but says so: it had less room to go wrong
        local row = { kind = "story", id = p.id, text = text, words = sb.word_count(text), cut = dec.cut(stop) or nil }
        run.stories[p.id] = row
        put(row)
      end
    end
    local st = run.stories[p.id]
    if st and not run.judged[p.id] then
      if stopped() then break end
      local ans, stop = pay(judge, M.judge_prompt(p.prompt, st.text), p.id, "judgement")
      if ans then
        local j, why = M.parse_judgement(ans, p.prompt, st.text)
        -- half a list of errors would read as a better story
        if dec.cut(stop) then j, why = nil, "the judgement was cut off" end
        if j then
          local row = { kind = "judgement", id = p.id, errors = j.errors, dropped = j.dropped }
          run.judged[p.id] = row
          put(row)
          unusable = 0
        else
          unusable = unusable + 1
          info.failed[#info.failed + 1] = { id = p.id, what = "judgement", why = why }
        end
      end
    end
  end
  f:close()

  local s = M.summarise(set, run)
  info.summary_path = M.dir() .. "/" .. name .. ".summary.json"
  local tmp = info.summary_path .. ".tmp"
  local sf = assert(io.open(tmp, "wb"))
  sf:write(json.encode(s), "\n")
  sf:close()
  assert(os.rename(tmp, info.summary_path))
  return s, info
end

-- ---- the report ---------------------------------------------------------------------------------------------------
function M.report(s, info)
  local out = { string.format("consistency  %s, written by %s, judged by %s (types v%d)", s.set, s.model, s.judge_model, s.version),
    string.format("  %d of %d judged, %d words: %s", s.judged, s.prompts, s.words,
      s.per_1k and string.format("%d error(s), %.2f per 1k words", s.errors, s.per_1k) or "no number yet") }
  if s.per_1k then
    for _, t in ipairs(M.TYPES) do
      local b = s.by_type[t[1]]
      out[#out + 1] = string.format("  %-10s %3d  %.2f/1k", t[1], b.errors, b.per_1k)
    end
    for _, r in ipairs(s.stories) do
      out[#out + 1] = string.format("  %-14s %6d words  %3d error(s)  %.2f/1k%s", r.id, r.words, r.errors, r.per_1k,
        r.cut and "  (cut at the token limit)" or "")
    end
  end
  if s.dropped > 0 then
    out[#out + 1] = string.format("  %d claim(s) not counted (no real quotes, unknown type or repeated)", s.dropped)
  end
  if s.model == s.judge_model then out[#out + 1] = "  the writer judged its own stories: name another judge_model= to compare models" end
  for _, x in ipairs(info.failed) do out[#out + 1] = string.format("  ! %s: no %s: %s", x.id, x.what, x.why) end
  if info.capped then
    out[#out + 1] = string.format("  stopped at the cap of %d call(s); the same command goes on from here", info.calls)
  elseif info.gave_up then
    out[#out + 1] = string.format("  stopped after %d %s; the same command goes on from here", M.GIVE_UP, info.gave_up)
  end
  out[#out + 1] = string.format("  %d call(s) made. Record: %s", info.calls, info.path)
  out[#out + 1] = "  Summary: " .. info.summary_path
  return table.concat(out, "\n")
end

-- The action. files(path) -> text | nil; call(system, model, max_tokens) -> fn(user)
function M.action(a, files, call)
  if not a.prompts or a.prompts == "" then
    return nil, "suite=consistency needs prompts=<file>: JSON lines of {\"id\", \"prompt\"}"
  end
  local text = files(a.prompts)
  if not text then return nil, "cannot read " .. tostring(a.prompts) end
  local function whole(v, default, what)
    if v == nil or v == "" then return default end
    v = math.tointeger(tonumber(v))
    if not v or v < 1 then return nil, what .. "= is a whole number from 1" end
    return v
  end
  local cap, e1 = whole(a.max_calls, M.MAX_CALLS, "max_calls"); if not cap then return nil, e1 end
  local toks, e2 = whole(a.max_tokens, M.MAX_TOKENS, "max_tokens"); if not toks then return nil, e2 end
  local limit, e3 = whole(a.limit, math.maxinteger, "limit"); if not limit then return nil, e3 end
  -- the header needs the model's real name: "the session's model" changes
  local model = a.model
  if not model or model == "" then
    local ok, rt = pcall(function() return require("route").current() end)
    model = ok and type(rt) == "table" and rt.model or "session-model"
  end
  local jm = (a.judge_model and a.judge_model ~= "") and a.judge_model or model
  local s, info = M.run({ set_path = tostring(a.prompts), set_text = text, name = a.name, model = model, judge_model = jm,
      max_calls = cap, max_tokens = toks, limit = limit },
    call(M.WRITER_SYSTEM, a.model, toks), call(M.JUDGE_SYSTEM, a.judge_model or a.model, 4000))
  if not s then return nil, info end
  return M.report(s, info)
end

return M
