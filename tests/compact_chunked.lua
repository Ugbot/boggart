-- tests/compact_chunked.lua -- an oversize compaction is summarised in chunks (BBENCH-31).
--
-- A conversation too big for one summary request, even with its largest
-- parts cut, used to lose its oldest messages: the first message (usually the
-- task) survived only as a shortened opener and everything between it and the
-- recent tail never reached the summary. It is now split into chunks along
-- message boundaries that never separate a tool call from its result, each
-- chunk summarised, and the chunk summaries merged in one last request.
-- Run: boggart --eval tests/compact_chunked.lua
bog.store.open()
local json = require("json")
local api = bog.api

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

-- keep the summary on the session's own (20k) window, not a seeded utility model
require("catalog").bind_role("utility", "none")

local WIN = 20000
local function prompt_of(body)
  return #json.encode({ system = body.system, messages = body.messages }) // 4
end

-- A summariser that keeps every marker it is shown, so what reaches the final
-- summary is exactly what reached some request.
local bodies = {}
local function mock(body)
  bodies[#bodies + 1] = body
  local p = prompt_of(body)
  ck(p + body.max_tokens <= WIN, string.format("request %d: %d + max_tokens %d fits the %d window",
    #bodies, p, body.max_tokens, WIN))
  local seen, out = {}, {}
  for mk in json.encode(body.messages):gmatch("[A-Z]+%-%d+") do
    if not seen[mk] then seen[mk] = true; out[#out + 1] = mk end
  end
  return { role = "assistant", content = { { type = "text", text = "summary: " .. table.concat(out, " ") } },
           usage = { input_tokens = p, output_tokens = 20 } }, "end_turn"
end

-- ~80k tokens: the task (with ALPHA-7) then 200 tool steps of ~1.6 KB each,
-- under COMPACT_HEAD so cutting large parts cannot make it fit.
local msgs = { { role = "user", content = "Port the parser; the ticket is ALPHA-7." } }
for i = 1, 200 do
  msgs[#msgs + 1] = { role = "assistant", content = { { type = "text", text = "step " .. i },
    { type = "tool_use", id = "c" .. i, name = "bash", input = { command = "make " .. i } } } }
  local out = string.rep("compiling unit\n", 100)
  if i == 60 then out = out .. "found BRAVO-3 in the grammar\n" end
  msgs[#msgs + 1] = { role = "user", content = { { type = "tool_result", tool_use_id = "c" .. i, content = out } } }
end
local s = { id = 4431, model = "cc-uncatalogued", context_limit = WIN, messages = msgs }
ck(require("window").tokens_of(msgs) > 70000, "the conversation is ~80k tokens")

local compacted
local sub = bog.events and bog.events.on and bog.events.on("context:compacted", function(_, e) compacted = e end)
local ok, err = pcall(api.compact, s, { stream = mock, system = function() return "be brief" end })
ck(ok, "compacts (" .. tostring(err) .. ")")
ck(#bodies >= 3 and #bodies <= api.COMPACT_MAX_CHUNKS + 1,
   "several chunk requests and one merge (" .. #bodies .. " requests)")

-- every request: starts with a user message, roles alternate, each tool result
-- has its call in the same request and each call its result
for k, b in ipairs(bodies) do
  local m = b.messages
  ck(m[1] and m[1].role == "user", "request " .. k .. " starts with a user message")
  local uses, results = {}, {}
  for i, x in ipairs(m) do
    if i > 1 then ck(x.role ~= m[i - 1].role, "request " .. k .. ": roles alternate at " .. i) end
    if type(x.content) == "table" then
      for _, blk in ipairs(x.content) do
        if blk.type == "tool_use" then uses[blk.id] = true end
        if blk.type == "tool_result" then
          results[blk.tool_use_id] = true
          ck(uses[blk.tool_use_id], "request " .. k .. ": result " .. tostring(blk.tool_use_id) .. " has its call")
        end
      end
    end
  end
  for id in pairs(uses) do ck(results[id], "request " .. k .. ": call " .. id .. " has its result") end
  ck(not json.encode(m):find("earlier messages left out", 1, true), "request " .. k .. " leaves nothing out")
end

-- the merge request carries the chunk summaries, not the transcript
local last = bodies[#bodies]
ck(last and #last.messages == 1 and type(last.messages[1].content) == "string"
   and last.messages[1].content:find("Part 1", 1, true), "the last request merges the part summaries")

local first = s.messages[1].content
ck(type(first) == "string" and first:find("ALPHA-7", 1, true), "the summary keeps ALPHA-7 from message 1")
ck(type(first) == "string" and first:find("BRAVO-3", 1, true), "the summary keeps BRAVO-3 from the middle")
ck(not (s.usage and s.usage.compact_dropped), "nothing counted as dropped")
if sub then ck(compacted and compacted.chunks == #bodies - 1, "context:compacted reports the chunk count") end

if fails == 0 then
  io.write("ok  compact_chunked: an oversize compaction is summarised in chunks, nothing dropped\n")
else
  io.write(string.format("FAIL compact_chunked: %d check(s) failed\n", fails))
  os.exit(1)
end
