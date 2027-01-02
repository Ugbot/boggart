-- tools/process_bench_model.lua -- what learning costs, and saves, with a real model.
-- Run from the source root with a scratch HOME:
--   PROCESS_BENCH_URL=https://HOST/v1/messages PROCESS_BENCH_KEY=... PROCESS_BENCH_MODEL=NAME \
--   PROCESS_BENCH_PRICE=0.66/0.022/1.98 PROCESS_BENCH_MAX_USD=0.50 [PROCESS_BENCH_OUT=DIR] \
--     boggart --eval tools/process_bench_model.lua
--
-- tools/process_bench.lua prices the learning cycle in invented credits and
-- starts from Lua that already exists. This one pays for both: a model writes
-- each family's program, that program goes through the whole cycle, and the
-- production tasks are then done three ways with the same model. The services
-- and the inputs are the same synthetic ones, and the same outside verifier
-- decides. docs/process-benchmark.md, "With a real model".
--
-- PROCESS_BENCH_PRICE is dollars per million tokens: input/cached input/output.
-- No call goes out once PROCESS_BENCH_MAX_USD is spent.
local M = {}
local json = require("json")
M.TRIES = 3            -- goes at writing a program, each told what was wrong
M.MAX_TOKENS = 32000   -- a reply's limit, thinking included
M.SEED = 20261223
local FAMILIES = { "slack", "novel" }

-- ---- the model -----------------------------------------------------------------

-- client{ post, price = {input, cached, output}, max_usd } -> ask(stage, prompt) -> text
-- and ask.spent: {stage = {calls, input, cached, output, usd}}, ask.usd.
function M.client(o)
  local c = { spent = {}, usd = 0, calls = 0 }
  function c.ask(stage, prompt)
    if c.usd >= o.max_usd then error({ stopped = string.format("the limit of $%.2f is reached", o.max_usd) }, 0) end
    local reply = o.post({ model = o.model, max_tokens = M.MAX_TOKENS, messages = { { role = "user", content = prompt } } })
    local u = type(reply.usage) == "table" and reply.usage or {}
    local fresh, hit, out = u.input_tokens or 0, u.cache_read_input_tokens or 0, u.output_tokens or 0
    local usd = (fresh * o.price.input + hit * o.price.cached + out * o.price.output) / 1e6
    local s = c.spent[stage] or { calls = 0, input = 0, cached = 0, output = 0, usd = 0 }
    c.spent[stage] = s
    s.calls, s.input, s.cached, s.output, s.usd = s.calls + 1, s.input + fresh, s.cached + hit, s.output + out, s.usd + usd
    c.usd, c.calls = c.usd + usd, c.calls + 1
    local text = {}
    for _, b in ipairs(type(reply.content) == "table" and reply.content or {}) do
      if b.type == "text" then text[#text + 1] = b.text end
    end
    return table.concat(text)
  end
  return c
end

local function yes(text) return text:lower():match("%a+") == "yes" end
local function object(text)
  local at, to = text:find("{", 1, true), text:match(".*()}")
  local ok, v = pcall(json.decode, at and to and text:sub(at, to) or "")
  return ok and type(v) == "table" and v or nil
end

-- ---- running one program -------------------------------------------------------

-- The program sees what the cycle gives it: ctx:resolve and ctx:call, and the
-- same services. Its text call goes to `say`, the model or a stand-in.
local function run(program, case, say)
  local sent = {}
  local ctx = {}
  function ctx:resolve(name) return case.inputs[name] end
  function ctx:call(id, args)
    if id == "pbench.replies" then return { result = { people = case.replied, schema = "1" } } end
    if id == "pbench.send" then sent[#sent + 1] = args.recipient; return { result = { recipient = args.recipient } } end
    if id == "pbench.assertions" then return { result = { rows = case.rows } } end
    if id == "model.pbench_report" or id == "model.pbench_note" then return { result = { text = say(args) } } end
    error("no such capability: " .. tostring(id), 0)
  end
  local ok, result = pcall(program, ctx)
  return ok and result or nil, sent, not ok and tostring(result) or nil
end

local function load_program(source)
  local env = { ipairs = ipairs, pairs = pairs, tostring = tostring, tonumber = tonumber, type = type, table = table,
    string = string, math = math, next = next, select = select, error = error }
  local fn, why = load(source, "=program", "t", env)
  if not fn then return nil, why end
  local ok, v = pcall(fn)
  if not ok then return nil, tostring(v) end
  if type(v) ~= "table" or type(v.run) ~= "function" then return nil, "it must return a table with a function `run`" end
  return v.run
end

-- ---- a model writes it ---------------------------------------------------------

-- The last five are what the miner can read (docs/mining-compile.md). Without
-- them a model writes ordinary Lua, which works and is refused there.
local RULES = [[
Write it in Lua 5.5 as `return {run=function(ctx) ... end}`. Inside, use only:
- ctx:resolve('NAME') -> an input;
- ctx:call('CAPABILITY', {args}) -> {result = ...}, with the capability's name written out as a string;
- locals, `for _, x in ipairs(list) do`, conditions and tables.
A tool reads the program afterwards, so also keep to this:
- every ctx:call is a statement of its own that keeps the result, `local sent = ctx:call(...)`, needed or not;
- a local gets its value where it is declared and never again; what changes is a table, set with `t[key] = value`;
- append with `list[#list+1] = value`, and build a record at once, `{first = a, second = b}`, never field by field;
- the only functions are ipairs, type and assert;
- no string but the names of inputs and capabilities, and no number but 0 and 1.
Call a model capability only when there is something to write about. Answer with one Lua code block and nothing else.]]
M.TASKS = {
  slack = [[
Write a program that chases missing replies in a chat channel.
Inputs: 'expected' (list of people), 'channel', 'period'.
Capabilities:
- 'pbench.replies' {channel, period} -> result.people: who has replied;
- 'pbench.send' {channel, period, recipient} -> result.recipient: sends one reminder;
- 'model.pbench_report' {missing} -> result.text: a model writes a short report.
Send one reminder to each expected person who has not replied, in the order of 'expected'. Return
{missing = list of the people reminded, report = the text}. With nobody missing, return {missing = {}} and no report.]],
  novel = [[
Write a program that checks a novel's notes on one character for contradictions.
Inputs: 'novel', 'character'.
Capabilities:
- 'pbench.assertions' {novel, character} -> result.rows: list of {attribute, value}, in the book's order;
- 'model.pbench_note' {conflicts} -> result.text: a model writes a short note.
A row contradicts when an earlier row has the same attribute with another value; the first value of an attribute stays the
reference. Return {conflicts = list of {attribute, first, second}, note = the text}. With no contradiction, return
{conflicts = {}} and no note.]],
}

-- author(world, cases, family, c) -> source | nil, why, tries
function M.author(world, cases, family, c)
  local prompt, why = M.TASKS[family] .. "\n\n" .. RULES, nil
  for try = 1, M.TRIES do
    local text = c.ask("author", prompt)
    local source = text:match("```%a*\n(.-)```") or text
    local program
    program, why = load_program(source)
    for _, case in ipairs(program and cases[family].training or {}) do
      local result, sent, err = run(program, case, function() return "text" end)
      local v = world.verify(case, result, sent)
      if not v.passed then
        why = err or "wrong for input " .. json.encode({ inputs = case.inputs, replied = case.replied, rows = case.rows })
          .. ": it returned " .. json.encode(result or {}) .. " and sent " .. #sent .. " reminders"
        program = nil; break
      end
    end
    if program then return source, nil, try end
    prompt = M.TASKS[family] .. "\n\n" .. RULES .. "\n\nAn earlier answer was:\n```lua\n" .. source .. "\n```\nIt failed: "
      .. tostring(why):sub(1, 1500)
  end
  return nil, why, M.TRIES
end

-- ---- three ways to do a task ---------------------------------------------------

local function told(stage, c, family)
  return function(args)
    return c.ask(stage, (family == "slack" and "Write a two-sentence report: these people were reminded because they had not replied: "
      or "Write a two-sentence editor's note on these contradictions: ") .. json.encode(args.missing or args.conflicts))
  end
end

local WAYS = {}
-- the program, with a model only for the text
function WAYS.learned(case, c, program)
  return run(program, case, told("learned", c, case.family))
end
-- tools/process_bench.lua's reference: a plan, a judgement per item, a text
function WAYS.per_item(case, c)
  local say, sent = told("per_item", c, case.family), {}
  if case.family == "slack" then
    c.ask("per_item", "Plan in one sentence: remind everyone in a channel who has not replied this week.")
    local missing, got = {}, table.concat(case.replied, ", ")
    for _, person in ipairs(case.inputs.expected) do
      if yes(c.ask("per_item", "These people replied: " .. (got ~= "" and got or "nobody") .. ".\nIs " .. person
          .. " missing from that list? Answer yes or no.")) then
        missing[#missing + 1] = person; sent[#sent + 1] = person
      end
    end
    return { missing = missing, report = #missing > 0 and say({ missing = missing }) or nil }, sent
  end
  c.ask("per_item", "Plan in one sentence: check a novel's notes on one character for contradictions.")
  local conflicts, first, seen = {}, {}, {}
  for _, row in ipairs(case.rows) do
    local before = #seen > 0 and table.concat(seen, "\n") or "(none)"
    if yes(c.ask("per_item", "Notes so far:\n" .. before .. "\nNew note: " .. row.attribute .. " = " .. row.value
        .. "\nDoes an earlier note give the same attribute another value? Answer yes or no.")) then
      conflicts[#conflicts + 1] = { attribute = row.attribute, first = first[row.attribute], second = row.value }
    end
    first[row.attribute] = first[row.attribute] or row.value
    seen[#seen + 1] = row.attribute .. " = " .. row.value
  end
  return { conflicts = conflicts, note = #conflicts > 0 and say({ conflicts = conflicts }) or nil }, sent
end
-- everything in one call, the cheapest way to have a model do it
function WAYS.one_call(case, c)
  if case.family == "slack" then
    local r = object(c.ask("one_call", "Expected: " .. json.encode(case.inputs.expected) .. "\nReplied: "
      .. json.encode(#case.replied > 0 and case.replied or json.array) .. "\nWho of the expected has not replied? Answer with JSON only: "
      .. '{"missing": [names, in the order of Expected], "report": "two sentences on who was reminded"}. Leave "report" out when nobody is missing.'))
    return r, type(r) == "table" and type(r.missing) == "table" and r.missing or {}
  end
  local r = object(c.ask("one_call", "Notes on one character, in the book's order: " .. json.encode(case.rows)
    .. "\nA note contradicts when an earlier note has the same attribute with another value. Answer with JSON only: "
    .. '{"conflicts": [{"attribute": ..., "first": the earlier value, "second": the later value}], "note": "two sentences for the editor"}. '
    .. 'Leave "note" out when there is no contradiction.'))
  return r, {}
end
M.WAYS = { "learned", "per_item", "one_call" }

-- ---- the whole measurement -----------------------------------------------------

-- run{ post, model, price, max_usd, seed?, cycle? } -> report table
function M.run(o)
  local world = dofile("tests/fixtures/process_bench/world.lua")
  local cases = world.cases(o.seed or M.SEED)
  local c = M.client(o)
  local out = { schema_version = 1, kind = "process_learning_with_a_model", model = o.model, price = o.price, seed = o.seed or M.SEED,
    families = {}, build = boggart.build and boggart.build.core }
  local sources = {}
  local ok, err = pcall(function()
    for _, family in ipairs(FAMILIES) do
      local f = { family = family, tasks = #cases[family].production, ways = {} }
      out.families[#out.families + 1] = f
      local function since(fn)
        local before, calls = c.usd, c.calls
        fn()
        return c.usd - before, c.calls - calls
      end
      local source, why
      f.author_usd = since(function() source, why, f.author_tries = M.author(world, cases, family, c) end)
      f.authored, f.author_error = source ~= nil, why
      if source then
        sources[family] = source
        f.source = source
        -- the text calls of the observed runs and the qualification run
        f.learning_usd = f.author_usd + since(function()
          for _, split in ipairs({ "training", "validation" }) do
            for _, case in ipairs(cases[family][split]) do run(load_program(source), case, told("observe", c, family)) end
          end
        end)
      end
      for _, way in ipairs(M.WAYS) do
        if way ~= "learned" or source then
          local w = { verified = 0, wrong = {} }
          f.ways[way] = w
          w.usd, w.calls = since(function()
            for _, case in ipairs(cases[family].production) do
              local result, sent = WAYS[way](case, c, source and load_program(source))
              if world.verify(case, result, sent).passed then w.verified = w.verified + 1 else w.wrong[#w.wrong + 1] = case.id end
            end
          end)
          w.usd_per_verified = w.verified > 0 and w.usd / w.verified or nil
        end
      end
      for _, way in ipairs({ "per_item", "one_call" }) do
        local mine, theirs = f.ways.learned and f.ways.learned.usd_per_verified, f.ways[way].usd_per_verified
        if mine and theirs then
          f.ways[way].break_even_tasks = theirs > mine and math.ceil(f.learning_usd / (theirs - mine)) or nil
        end
      end
    end
  end)
  if not ok then out.stopped = type(err) == "table" and err.stopped or tostring(err) end
  out.usd, out.calls, out.spent = c.usd, c.calls, c.spent
  -- the program a model wrote goes through the cycle like any observed one
  if sources.slack and sources.novel and o.cycle ~= false then
    rawset(_G, "PROCESS_BENCH_LIBRARY", true)
    local bench = dofile("tools/process_bench.lua")
    rawset(_G, "PROCESS_BENCH_LIBRARY", nil)
    local okc, m = pcall(bench.run, { seed = o.seed, sources = sources })
    out.cycle = okc and { passed = m.passed, gates = m.gates } or { passed = false, error = tostring(m) }
  end
  return out
end

function M.report(r)
  local L = {}
  local function add(...) L[#L + 1] = string.format(...) end
  local function usd(v) return v and string.format("$%.5f", v) or "-" end
  add("# Process learning with a real model"); add("")
  add("Model `%s` at $%s, $%s cached and $%s output per million tokens. %d calls, %s in all.", r.model, r.price.input, r.price.cached,
    r.price.output, r.calls, usd(r.usd))
  if r.stopped then add(""); add("**Stopped early:** %s", r.stopped) end
  add(""); add("| Family | Program | Learning | Way | Verified | Calls | Per verified task | Learning is paid back after |"); add("|---|---|---|---|---|---|---|---|")
  for _, f in ipairs(r.families) do
    for _, way in ipairs(M.WAYS) do
      local w = f.ways[way]
      if w and w.usd then   -- one that was cut off has no figures
        add("| %s | %s | %s | %s | %d of %d | %d | %s | %s |", f.family, f.authored and "written in " .. f.author_tries or "not written",
          usd(f.learning_usd), way, w.verified, f.tasks, w.calls, usd(w.usd_per_verified),
          way == "learned" and "-" or w.break_even_tasks and w.break_even_tasks .. " tasks" or "never, at this price")
      end
    end
  end
  add("")
  if r.cycle then
    add("The cycle with these programs: %s", r.cycle.passed and "every gate passed" or "FAILED " .. tostring(r.cycle.error or ""))
    for _, g in ipairs(r.cycle.gates or {}) do if not g.passed then add("- %s: %s", g.name, g.detail) end end
    add("")
  end
  return table.concat(L, "\n")
end

-- post(url, key) -> the request function: one Messages call, three goes at a
-- refusal that passes.
function M.post(url, key)
  local http = require("http")
  return function(body)
    local why
    for try = 1, 3 do
      local status, reply = http.request({ url = url, method = "POST", timeout = 300, body = json.encode(body),
        headers = { "Content-Type: application/json", "anthropic-version: 2023-06-01", "Authorization: Bearer " .. key, "x-api-key: " .. key } })
      if status == 200 then return json.decode(reply) end
      why = tostring(status) .. " " .. tostring(reply):sub(1, 300)
      if status and status < 500 and status ~= 429 then break end
      require("uv").sleep(1000 * try)
    end
    error("the model did not answer: " .. why, 0)
  end
end

function M.main(env)
  local url, key, model = env("PROCESS_BENCH_URL"), env("PROCESS_BENCH_KEY"), env("PROCESS_BENCH_MODEL")
  local pin, pcached, pout = tostring(env("PROCESS_BENCH_PRICE")):match("^([%d.]+)/([%d.]+)/([%d.]+)$")
  local max = tonumber(env("PROCESS_BENCH_MAX_USD") or "")
  if not (url and key and model and tonumber(pin) and tonumber(pcached) and tonumber(pout) and max and max > 0) then
    io.stderr:write("process_bench_model: set PROCESS_BENCH_URL, _KEY, _MODEL, _PRICE (input/cached/output, $ per million tokens) and _MAX_USD\n")
    return 2
  end
  local r = M.run{ post = M.post(url, key), model = model, max_usd = max,
    price = { input = tonumber(pin), cached = tonumber(pcached), output = tonumber(pout) } }
  local text, dir = M.report(r), env("PROCESS_BENCH_OUT")
  if dir then
    for name, body in pairs({ ["model.json"] = json.encode(r) .. "\n", ["model.md"] = text }) do
      local f = assert(io.open(dir .. "/" .. name, "wb")); f:write(body); f:close()
    end
  end
  io.write(text)
  return not r.stopped and r.cycle and r.cycle.passed and 0 or 1
end
if not rawget(_G, "PROCESS_BENCH_MODEL_LIBRARY") then os.exit(M.main(os.getenv)) end
return M
