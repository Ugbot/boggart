-- embedsource.lua -- where embedding vectors come from, and the index of them
-- (lua/embedsource.lua).
--   1. nothing configured: no hook, no table, nothing asked; an address that is
--      not this machine's is refused;
--   2. a local server fills the index in bounded steps; a new process on the same
--      store goes on from there and asks for nothing twice;
--   3. recall and tool search find by meaning what shares no word with the query,
--      and never across projects; a changed memory answers with its new text;
--   4. a text the server will not take is tried shorter, then left, once;
--   5. the server goes: the model file is used, its vectors kept apart; that gone
--      too, search is by words; the server is back: it is used again;
--   6. a caller that may not wait gets the search by words;
--   7. a serve does it by itself, and again after a restart.
-- Skipped without python3.
if package.config:sub(1, 1) == "\\" then return 0 end
local p = io.popen("command -v python3"); local py = p:read("l"); p:close()
if not py or py == "" then io.write("embedsource: skipped (no python3)\n"); os.exit(77) end
local json, uv = require("json"), require("uv")
local F = dofile("tests/serve_fixture.lua")("embedsource")
local ck, eq = F.ck, F.eq
local SERVER = F.cwd .. "/tests/fixtures/http/embeddings_server.py"

local function body()
  for _, k in ipairs({ "URL", "MODEL", "GGUF", "COMMAND" }) do uv.os_unsetenv("BOGGART_EMBED_" .. k) end
  bog.userdir = F.root .. "/bh"
  local path = bog.userdir .. "/boggart.db"
  local function reopen()
    if bog.db then bog.db:close() end
    bog.db = nil
    bog.store.open(path)
  end
  reopen()
  bog.sched = bog.sched or require("sched")
  local function settings(t) F.write(bog.userdir .. "/config.json", json.encode({ embeddings = t })) end

  local log = F.root .. "/embed.jsonl"
  local srv, port
  local function serve_vectors(at)
    srv = io.popen(string.format("python3 %q %q 240 %d", SERVER, log, at or 0), "r")
    port = tonumber(srv:read("l"))
  end
  local function stop_vectors()
    pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", timeout = 5 })
    srv:close()
  end
  local function asked(file)
    local n, times, last = 0, {}, nil
    for l in (F.read(file or log) or ""):gmatch("[^\n]+") do
      last = json.decode(l)
      for _, t in ipairs(last.input) do n = n + 1; times[t] = (times[t] or 0) + (last.ok ~= false and 1 or 0) end
    end
    return n, times, last
  end

  local TI, R, mem = require("toolindex"), require("recall"), require("memory")
  local E
  -- the module as a new process has it
  local function fresh()
    TI.set_embedder(nil); R.set_arm(nil)
    package.loaded.embedsource = nil
    E = require("embedsource")
    return E.attach()
  end
  local function drive(fn, ...) local a = table.pack(...); return bog.sched.drive(function() return fn(table.unpack(a, 1, a.n)) end) end
  local function finish()
    local steps, total = 0, 0
    repeat
      local r = drive(E.run)
      if not r then return nil end
      steps, total = steps + 1, total + r.embedded
    until not r.left or steps > 200
    return steps, total
  end

  -- ---- 1 -------------------------------------------------------------------------
  eq(fresh(), false, "with nothing configured nothing is attached")
  ck(TI.embedder() == nil and R.arm_name() == nil, "and both searches are as they were")
  eq(E.tick(), false, "a serve's timer does nothing")
  for url, want in pairs({ ["http://127.0.0.1:8080/v1"] = true, ["http://localhost/v1"] = true, ["http://[::1]:9/v1"] = true,
      ["http://127.0.0.1.example.com/v1"] = false, ["http://localhost@example.com/v1"] = false, ["http://example.com/v1"] = false,
      ["http://10.0.0.2:8080/v1"] = false, ["file:///etc/passwd"] = false, ["http://example.com/?http://localhost"] = false }) do
    eq(E.loopback(url), want, "loopback " .. url)
  end
  settings({ url = "http://embeddings.example.com/v1" })
  fresh()
  eq(drive(E.run), nil, "a server somewhere else is not used")

  -- ---- 2 -------------------------------------------------------------------------
  serve_vectors()
  settings({ url = "http://127.0.0.1:" .. port .. "/v1", model = "stand-in" })
  local N = 230
  for i = 1, N do bog.store.mem_put("note " .. i, "plain words number " .. i, nil, {}) end
  mem.remember("bad deploy", "redeploy the previous build")
  bog.store.mem_put("their way back", "revert to the previous one", "other-project", {})
  -- old enough that a walk that starts now has seen them all
  bog.db:run("UPDATE memory SET updated=updated-60")
  eq(fresh(), true, "a source is configured")
  E.BATCHES = 3
  local first = drive(E.run)
  eq(first.embedded, 3 * E.BATCH, "a step is so many requests and no more")
  eq(first.left, true, "and says there is more")
  local before = asked()
  -- a new process: the module's state is gone, the store is not
  reopen()
  fresh()
  E.BATCHES = 3
  local steps, total = finish()
  ck(steps and steps > 3, "it takes several steps")
  local _, times, last = asked()
  local twice = 0
  for t, k in pairs(times) do if k > 1 and t ~= "boggart" then twice = twice + 1 end end
  eq(twice, 0, "no text is asked for twice, across the restart")
  local rows = bog.db:query("SELECT count(*) AS n, count(vec) AS v FROM embeddings")[1]
  eq(rows.n, first.embedded + total, "each is kept")
  ck(times["note 1. plain words number 1"] == 1 and times["note " .. N .. ". plain words number " .. N] == 1, "every memory")
  eq(last.path, "/v1/embeddings", "asked for in the OpenAI shape")
  eq(last.auth, json.null, "with no key")
  before = asked()
  eq(drive(E.run).embedded, 0, "with nothing new")
  eq(asked(), before, "nothing is asked")
  fresh()
  finish()
  eq(asked() - before, 1, "a process that starts later only sees whether the server is there")

  -- ---- 3 -------------------------------------------------------------------------
  local function recalled(q) return drive(mem.recall, q, { peek = true }) end
  ck(recalled("rollback"):find("bad deploy", 1, true), "recall finds a memory that shares no word with the query")
  ck(not recalled("rollback"):find("their way back", 1, true), "and not another project's")
  ck(not recalled("rollback"):find("note 7\n", 1, true), "nor what has nothing to do with it")
  local fx = dofile("tests/fixtures/toolsearch_catalog.lua")
  local function rank_of(name, q)
    for i, x in ipairs(drive(TI.rank, fx.tools, q)) do if x.name == name then return i end end
    return math.huge
  end
  TI.PARTIAL_S = 0
  local words_only = rank_of("mcp__browser__screenshot", "grab a photo")
  finish() -- what that search asked for
  local with = rank_of("mcp__browser__screenshot", "grab a photo")
  ck(with <= 3 and with < words_only, "tool search finds a synonym once the tools are indexed: "
    .. tostring(words_only) .. " -> " .. tostring(with))
  mem.remember("bad deploy", "ask the on-call person")
  ck(not recalled("rollback"):find("bad deploy", 1, true), "a memory that was changed no longer answers with its old text")

  -- ---- 4 -------------------------------------------------------------------------
  mem.remember("awkward", "REFUSED by the server")
  mem.remember("long one", "TOOLONG kettle " .. ("word "):rep(200))
  mem.remember("beside them", "the kettle")
  finish()
  before = asked()
  finish()
  eq(asked(), before, "a text the server will not take is not asked for again")
  eq(bog.db:query("SELECT count(*) AS n FROM embeddings WHERE vec IS NULL")[1].n, 1, "it is noted")
  ck(recalled("tea"):find("long one", 1, true), "one that was too long is known by its beginning")
  ck(recalled("tea"):find("beside them", 1, true), "and the ones beside them are not lost")

  -- ---- 5 -------------------------------------------------------------------------
  F.write(F.root .. "/small.gguf", "stand-in")
  local tool = F.root .. "/fake-embedding"
  F.write(tool, "#!/bin/sh\nexec python3 " .. SERVER .. " \"$@\"\n")
  sys.chmod(tool, 448)
  settings({ url = "http://127.0.0.1:" .. port .. "/v1", model = "stand-in", gguf = F.root .. "/small.gguf", command = tool })
  stop_vectors()
  mem.remember("way back", "undo it")
  drive(E.run) -- finds the server gone
  E.BATCHES = 100
  steps = finish()
  ck(steps ~= nil and E.current() and E.current().kind == "gguf", "the model file is used while the server is away")
  local _, _, run = asked(F.root .. "/gguf.log")
  ck(run and table.concat(run.args, " "):find("-m " .. F.root .. "/small.gguf", 1, true), "run on the file that is configured")
  ck(run and table.concat(run.args, " "):find("--no-escape", 1, true), "with the texts as they are")
  ck(recalled("rollback"):find("way back", 1, true), "and recall finds by it")
  eq(bog.db:query("SELECT count(DISTINCT source) AS n FROM embeddings")[1].n, 2, "the two sources' vectors are kept apart")
  local left = 0
  for _, name in ipairs(sys.listdir(sys.tmpdir())) do
    if tostring(type(name) == "table" and name.name or name):find("^boggart%-embed%-") then left = left + 1 end
  end
  eq(left, 0, "no file of texts is left behind")
  F.write(tool, "#!/bin/sh\nexit 3\n")
  E.RETRY_S = 0
  mem.remember("one more", "revert that")
  drive(E.run) -- finds the program broken
  eq(drive(E.run), nil, "with neither there is no source")
  eq(E.current(), nil, "and none in use")
  ck(recalled("revert that"):find("one more", 1, true), "recall is by words")
  ck(not recalled("rollback"):find("one more", 1, true), "alone")
  eq(rank_of("mcp__gw__execute_blender_render", "render blender scene"), 1, "and so is tool search")
  serve_vectors(port)
  E.BATCHES = 100
  finish()
  ck(E.current() and E.current().kind == "server", "the server is used again when it is back")
  ck(recalled("rollback"):find("one more", 1, true), "with what was written meanwhile")

  -- ---- 6 -------------------------------------------------------------------------
  before = asked()
  ck(mem.recall("previous", { peek = true }) ~= nil, "a caller that may not wait has an answer")
  eq(asked(), before, "and nothing was asked for it")
  eq(require("sched").drive(function() return 1 end), 1, "the scheduler is as it was")

  -- ---- 7 -------------------------------------------------------------------------
  bog.db:close(); bog.db = nil
  F.start_model({ { text = "ok" } })
  settings({ url = "http://127.0.0.1:" .. port .. "/v1", model = "in-a-serve" })
  if not F.start_serve() then return end
  local function indexed()
    local c = db.open(path)
    local n = c:query("SELECT count(*) AS n FROM embeddings WHERE source LIKE 'server:in-a-serve:%' AND vec IS NOT NULL")[1].n
    local want = c:query("SELECT count(*) AS n FROM memory")[1].n - 1
    c:close()
    return n, want
  end
  ck(F.wait_for(function() local n = indexed(); return n > 0 end), "a serve starts by itself")
  F.stop_serve()
  local had = indexed()
  if not F.start_serve() then return end
  ck(F.wait_for(function() local n, want = indexed(); return n >= want and n > had end, 1200), "and goes on after a restart")
  F.stop_serve()
  stop_vectors()
end

F.finish(xpcall(body, debug.traceback))
