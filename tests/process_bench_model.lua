-- process_bench_model: tools/process_bench_model.lua with a scripted model in
-- place of a paid one. What each way of doing the tasks costs is added up from
-- the replies' usage, a wrong program is sent back with what was wrong, the
-- program that works goes through the whole cycle, and the limit stops it.
local json = require("json")
rawset(_G, "PROCESS_BENCH_MODEL_LIBRARY", true)
local T = dofile("tools/process_bench_model.lua")
rawset(_G, "PROCESS_BENCH_MODEL_LIBRARY", nil)
local world = dofile("tests/fixtures/process_bench/world.lua")

local passed, failed = 0, 0
local function ok(c, name) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end; return c end
local function eq(a, b, name) return ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b))) end
local function near(a, b, name) return ok(type(a) == "number" and math.abs(a - b) < 1e-9, string.format("%s (got %s, want %s)", name, tostring(a), b)) end

-- A model that is right, but for its first program and one judgement.
local asked, mistakes
local function model(body)
  local p = body.messages[1].content
  asked[#asked + 1] = p
  local text
  local family = p:find("chases missing replies", 1, true) and "slack" or p:find("checks a novel's notes", 1, true) and "novel"
  if family then
    if family == "slack" and not p:find("It failed", 1, true) then
      text = "```lua\nreturn {run=function(ctx) return {missing={}} end}\n```"
    else
      text = "Here it is:\n```lua\n" .. world.sources[family] .. "\n```"
    end
  elseif p:find("^These people replied") then
    local list, who = p:match("replied: (.-)%.\nIs (%S+) missing")
    text = (", " .. list .. ","):find(", " .. who .. ",", 1, true) and "No." or "Yes."
  elseif p:find("^Notes so far") then
    local before, a, v = p:match("^Notes so far:\n(.-)\nNew note: (%S+) = (%S+)\n")
    local first = ("\n" .. before .. "\n"):match("\n" .. a:gsub("%-", "%%-") .. " = (%S+)\n")
    text = first and first ~= v and "yes" or "no"
    if text == "yes" and mistakes > 0 then mistakes = mistakes - 1; text = "no" end
  elseif p:find("^Expected: ") then
    local want, got = p:match("^Expected: (%b[])\nReplied: (%b[])")
    local seen, missing = {}, {}
    for _, x in ipairs(json.decode(got)) do seen[x] = true end
    for _, x in ipairs(json.decode(want)) do if not seen[x] then missing[#missing + 1] = x end end
    text = "```json\n" .. json.encode({ missing = #missing > 0 and missing or json.array, report = #missing > 0 and "done" or nil }) .. "\n```"
  elseif p:find("^Notes on one character") then
    text = "I cannot say."
  else
    text = "Some words."
  end
  return { content = { { type = "thinking", thinking = "..." }, { type = "text", text = text } },
    usage = { input_tokens = 100, cache_read_input_tokens = 50, output_tokens = 10 } }
end
local PRICE = { input = 1, cached = 0.1, output = 2 }   -- so a call is $0.000125
local CALL = (100 * 1 + 50 * 0.1 + 10 * 2) / 1e6

asked, mistakes = {}, 1
local r = T.run{ post = model, model = "scripted", price = PRICE, max_usd = 1 }
eq(r.stopped, nil, "it ran to its end")
eq(r.calls, #asked, "every call is counted")
near(r.usd, #asked * CALL, "and paid for")
local slack, novel = r.families[1], r.families[2]
eq(slack.author_tries, 2, "the first slack program is wrong, the second right")
local again = ""
for _, p in ipairs(asked) do if p:find("It failed", 1, true) then again = p end end
ok(again:find("sent 0 reminders", 1, true) and again:find("return {missing={}}", 1, true), "the model is shown its program and what it did")
near(slack.author_usd, 2 * CALL, "writing it took two calls")
eq(novel.author_tries, 1, "the novel program is right at once")
-- observed on three inputs and qualified on one; a text is asked for when there is something to write
near(slack.learning_usd - slack.author_usd, 3 * CALL, "the observed runs' texts are part of learning")
for _, f in ipairs(r.families) do
  eq(f.ways.learned.verified, f.tasks, f.family .. ": the program does every task")
  ok(f.ways.learned.calls < f.ways.per_item.calls, f.family .. ": with fewer calls than a judgement per item")
end
eq(slack.ways.per_item.verified, 4, "slack, per item: all right")
eq(novel.ways.per_item.verified, 2, "novel, per item: the wrong judgement fails its task")
eq(#novel.ways.per_item.wrong, 1, "which is named")
eq(slack.ways.one_call.verified, 4, "slack, in one call: all right")
eq(slack.ways.one_call.calls, 4, "a call each")
eq(novel.ways.one_call.verified, 0, "an answer that is not JSON is wrong")
eq(novel.ways.one_call.break_even_tasks, nil, "and has no price per verified task")
ok(slack.ways.per_item.break_even_tasks and slack.ways.per_item.break_even_tasks >= 1, "learning is paid back after some tasks")
ok(r.cycle and r.cycle.passed, "the programs go through the whole cycle: " .. json.encode(r.cycle or {}))
local text = T.report(r)
ok(text:find("| slack | written in 2 |", 1, true) and text:find("every gate passed", 1, true), "the report says so")

asked, mistakes = {}, 0
r = T.run{ post = model, model = "scripted", price = PRICE, max_usd = 5 * CALL, cycle = false }
ok(tostring(r.stopped):find("limit", 1, true), "it stops at the limit: " .. tostring(r.stopped))
eq(#asked, 5, "no call goes out after it")
ok(T.report(r):find("Stopped early", 1, true), "and the report says it is not whole")

-- ---- one request: a refusal that passes, a reply, a refusal that stays ----
local http = require("http")
local real, got = http.request, {}
local answers = { { 503, "Busy" }, { 200, json.encode({ content = { { type = "text", text = "hello" } } }) }, { 401, "No" } }
http.request = function(o) got[#got + 1] = o; return table.unpack(table.remove(answers, 1)) end
local post = T.post("http://model.invalid/v1/messages", "k-123")
local okr, reply = pcall(post, { model = "m", messages = { { role = "user", content = "hi" } } })
local okp, why = pcall(post, { model = "m", messages = {} })
http.request = real
eq(okr and reply.content[1].text or reply, "hello", "a busy server is asked again")
eq(json.decode(got[2].body).messages[1].content, "hi", "with the same message")
ok(table.concat(got[2].headers, "\n"):find("Authorization: Bearer k-123", 1, true), "and the key")
ok(not okp and tostring(why):find("401", 1, true), "a refusal that stays is an error: " .. tostring(why))
eq(#got, 3, "and is not repeated")

io.write(string.format("process_bench_model: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
