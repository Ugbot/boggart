-- tests/usage_route.lua -- GET /usage and `/usage` (BMUX-212) over real HTTP
-- (tests/serve_fixture.lua).
--
--   * #6247: a seeded store (span:turn records at known ages, two threads, one
--     record from before the provider field, a local call, a decision row and
--     a 40-day-old row) -> GET /usage?range=24h|7d|30d returns input, output
--     and cache tokens and an estimated cost grouped by provider, model and
--     thread, each range counting only its window
--   * a real thread turn against the stand-in model records provider "local"
--     and is attributed to that thread, at no per-token cost
--   * a bad range or an unknown query field is 400
--   * #6248 (the cTUI half): `/usage 7d` through bog.handle_command, the path the
--     cTUI captures its slash commands through, prints the same totals the
--     route returned for the same range
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("usage_route")
local ck, eq = F.ck, F.eq

-- the prices api.PRICING gives these ids (USD per 1M tokens)
local function cost(pin, pout, i, o, cr, cw)
  return (i * pin + o * pout + cr * pin * 0.1 + cw * pin * 1.25) / 1e6
end
local function near(a, b, msg) return ck(type(a) == "number" and math.abs(a - b) < 1e-6, msg .. " (got " .. tostring(a) .. ", want " .. b .. ")") end

local result_ok, err = xpcall(function()
  local out, code = F.eval([[
    if not bog.db then bog.store.open() end
    local ts = require("threadstore")
    local a = assert(ts.create({ title = "Alpha \27[31mthread", session_id = 101, state = "idle" }))
    local b = assert(ts.create({ title = "Beta", session_id = 102, state = "idle" }))
    local now = os.time()
    local function rec(age, agent, kind, p)
      assert(bog.db:run("INSERT INTO records(ts,run_id,agent_id,parent_id,kind,payload) VALUES(?,?,?,?,?,?)",
        { now - age, agent, agent, 0, kind, require("json").encode(p) }))
    end
    rec(3600, 101, "span:turn", { model = "claude-opus-5-5", provider = "anthropic", in_tokens = 1000,
      out_tokens = 200, cache_read = 500, cache_write = 100 })
    rec(1800, 101, "span:turn", { model = "claude-opus-5-5", provider = "anthropic", in_tokens = 10,
      out_tokens = 20, usage_reported = false })
    rec(60, 7, "span:turn", { model = "claude-sonnet-4-6", in_tokens = 300, out_tokens = 30 })
    rec(2 * 86400, 102, "span:turn", { model = "deepseek-chat", provider = "deepseek", in_tokens = 2000,
      out_tokens = 100 })
    rec(10 * 86400, 999, "span:turn", { model = "qwen", provider = "local", in_tokens = 5000, out_tokens = 50 })
    rec(40 * 86400, 101, "span:turn", { model = "claude-opus-5-5", provider = "anthropic", in_tokens = 9e6,
      out_tokens = 9e6 })
    rec(10, 101, "decision", { tool = "bash", decision = "allow" })
    print("seeded " .. a.id .. " " .. b.id)
    for _, r in ipairs(bog.db:query("EXPLAIN QUERY PLAN SELECT id FROM records WHERE kind='span:turn' AND ts>=1 "
      .. "ORDER BY ts DESC,id DESC LIMIT 5")) do print("PLAN " .. tostring(r.detail)) end
  ]])
  ck(out:find("PLAN SEARCH records USING", 1, true) and not out:find("TEMP B-TREE", 1, true),
    "a window is read through an index, newest first, not by a table scan [" .. F.oneline(out) .. "]")
  local ta, tb = out:match("seeded (%S+) (%S+)")
  ck(code == 0 and ta, "store seeded [" .. F.oneline(out) .. "]")
  F.start_model({ { text = "on it" } })
  if not F.start_serve() then return end

  -- ---- a real turn: provider local, attributed to its thread ----
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "Live", prompt = "hello", approvals = "headless" })
  eq(s, 201, "POST /threads with a prompt [" .. F.oneline(json.encode(b)) .. "]")
  local live = type(b) == "table" and b.thread and b.thread.id
  F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. tostring(live))
    return s2 == 200 and b2.thread.state ~= "running" and #(b2.thread.recent_turns or {}) > 0
  end, 300)

  -- ---- #6247: 24h ----
  s, b = F.http("GET", "/usage?range=24h")
  eq(s, 200, "GET /usage?range=24h [" .. F.oneline(json.encode(b)) .. "]")
  local t = b.totals or {}
  eq(b.range, "24h", "the range is echoed")
  eq(b.estimate, true, "the figures say they are an estimate")
  ck(type(b.note) == "string" and b.note:find("estimate", 1, true), "the note labels the cost an estimate")
  -- the seeded 24h rows plus the live turn (100 in, 1 out from the stand-in)
  eq(t.input_tokens, 1000 + 10 + 300 + 100, "24h input tokens")
  eq(t.output_tokens, 200 + 20 + 30 + 1, "24h output tokens")
  eq(t.cache_read_tokens, 500, "24h cache reads")
  eq(t.cache_write_tokens, 100, "24h cache writes")
  eq(t.calls, 4, "24h calls (a decision row is not a call)")
  eq(t.unreported_calls, 1, "a call with no reported usage is counted as such")
  eq(t.local_calls, 1, "the live turn went to a local endpoint")
  local want24 = cost(4, 20, 1010, 220, 500, 100) + cost(3, 15, 300, 30, 0, 0)
  near(t.estimated_cost_usd, want24, "24h estimated cost")
  local prov = {}
  for _, p in ipairs(b.by_provider or {}) do prov[p.provider] = p end
  eq(prov.anthropic and prov.anthropic.input_tokens, 1010, "by provider: anthropic")
  eq(prov.unknown and prov.unknown.input_tokens, 300, "a record without a provider groups as unknown")
  eq(prov["local"] and prov["local"].estimated_cost_usd, 0, "a local call costs nothing")
  eq(b.by_provider[1].provider, "anthropic", "providers sort by cost")
  local models = {}
  for _, m in ipairs(b.by_model or {}) do models[m.provider .. "/" .. m.model] = m end
  eq(models["anthropic/claude-opus-5-5"] and models["anthropic/claude-opus-5-5"].calls, 2, "by model: opus")
  eq(models["local/claude-test-local"] and models["local/claude-test-local"].calls, 1, "by model: the live turn's model")
  local threads = {}
  for _, th in ipairs(b.by_thread or {}) do threads[th.thread_id] = th end
  eq(threads[ta] and threads[ta].input_tokens, 1010, "by thread: the seeded thread")
  eq(threads[ta] and threads[ta].title, "Alpha \27[31mthread", "a thread row carries its title as stored (JSON-escaped)")
  eq(threads[live] and threads[live].calls, 1, "by thread: the live thread's turn")
  eq(threads[tb], nil, "a thread with nothing in range is left out")

  -- ---- 7d and 30d windows ----
  local s7, b7 = F.http("GET", "/usage?range=7d")
  eq(s7, 200, "GET /usage?range=7d")
  eq(b7.totals.input_tokens, 1410 + 2000, "7d adds the 2-day-old row")
  local th7 = {}
  for _, th in ipairs(b7.by_thread or {}) do th7[th.thread_id] = th end
  eq(th7[tb] and th7[tb].input_tokens, 2000, "7d by thread: the second thread")
  near(b7.totals.estimated_cost_usd, want24 + cost(0.30, 1.20, 2000, 100, 0, 0), "7d estimated cost")
  s, b = F.http("GET", "/usage?range=30d")
  eq(b.totals.input_tokens, 3410 + 5000, "30d adds the 10-day-old row, not the 40-day-old one")
  eq(b.totals.local_calls, 2, "30d: two local calls")
  s, b = F.http("GET", "/usage")
  eq(s == 200 and b.range, "24h", "the default range is 24h")

  -- ---- refusals ----
  s, b = F.http("GET", "/usage?range=1y")
  eq(s, 400, "an unknown range is 400")
  s, b = F.http("GET", "/usage?range=7d&thread=x")
  eq(s, 400, "an unknown query field is 400")

  -- ---- #6248: the cTUI's /usage shows the route's totals ----
  out, code = F.eval([[
    local buf = {}
    local w = io.write
    io.write = function(...) for _, v in ipairs({ ... }) do buf[#buf + 1] = tostring(v) end end
    local ok, e = pcall(bog.handle_command, "/usage 7d")
    io.write = w
    print(ok and "OUT<<" .. table.concat(buf) .. ">>" or ("ERR " .. tostring(e)))
  ]])
  local text = out:match("OUT<<(.*)>>") or ""
  ck(code == 0 and text ~= "", "/usage ran [" .. F.oneline(out) .. "]")
  local U = require("usage")
  local head = string.format("usage, last 7d: %d calls  in %s  out %s  cache read %s  cache write %s  est. $%.4f",
    b7.totals.calls, U.fmt_tokens(b7.totals.input_tokens), U.fmt_tokens(b7.totals.output_tokens),
    U.fmt_tokens(b7.totals.cache_read_tokens), U.fmt_tokens(b7.totals.cache_write_tokens), b7.totals.estimated_cost_usd)
  ck(text:find(head, 1, true), "the command's totals line matches the route's 7d totals [" .. F.oneline(text) .. "] want [" .. head .. "]")
  ck(text:find("by thread", 1, true) and text:find(ta, 1, true), "the command lists threads")
  ck(not text:find("\27", 1, true), "a stored title's control bytes never reach the terminal")
  ck(text:find("estimates", 1, true), "the command labels costs as estimates")
end, debug.traceback)

F.finish(result_ok, err)
