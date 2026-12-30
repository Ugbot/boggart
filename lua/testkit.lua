-- testkit.lua -- `bog.test`: write a test file as named cases (docs/testrun.md, "bog.test").
--
--   local t = bog.test                       -- in a file run by `boggart --eval`
--   t.describe("the parser", function()
--     t.before_each(function() ... end)      -- also t.after_each
--     t.it("reads a number #quick", function() t.eq(parse("1"), 1) end)
--     t.pending("reads a date", "no dates yet")
--   end)
--   return t.finish()                        -- runs them; 0, 1, or 77 when nothing ran
--
-- A case runs in a coroutine and may wait: proc.run and proc.sleep do, t.await waits for a
-- callback. A case that never comes back fails when the file's time is up, by name.
local uv = require("uv")

-- time_left(limit, keep) -> seconds a runner's limit still allows, less the share of it
-- (two seconds at least, of a limit that has them) kept to write a report in.
-- TEST_ENDS_NS is when the runner stops this program: what starting it took is gone
-- already, which on a busy machine is most of a short limit.
local function time_left(limit, keep)
  local ends = tonumber(os.getenv("TEST_ENDS_NS") or "")
  local left = ends and (ends - uv.hrtime()) / 1e9 or limit
  return math.max(0.05, math.min(limit, left) - math.max(limit * keep, math.min(2, limit / 4)))
end

local M = { MAX_SHOWN = 200 }

-- A value as short text for a failure: keys in order, long ones cut.
local function show(v, depth)
  depth = depth or 0
  if type(v) == "string" then
    local s = string.format("%q", v:sub(1, M.MAX_SHOWN)):gsub("\\\n", "\\n")
    return #v > M.MAX_SHOWN and s .. "... (" .. #v .. " bytes)" or s
  end
  if type(v) ~= "table" then return tostring(v) end
  if depth > 4 then return "{...}" end
  local keys, out = {}, {}
  for k in next, v do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    if type(a) == "number" and type(b) == "number" then return a < b end
    if type(a) ~= type(b) then return type(a) < type(b) end
    return tostring(a) < tostring(b)
  end)
  for i, k in ipairs(keys) do
    if i > 20 then out[i] = "..." break end
    out[i] = (k == i and "" or (type(k) == "string" and k:match("^[%a_][%w_]*$") or "[" .. show(k, 4) .. "]") .. " = ") .. show(v[k], depth + 1)
  end
  return "{ " .. table.concat(out, ", ") .. " }"
end

local function same(a, b, seen)
  if a == b or a ~= a and b ~= b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  if seen[a] == b then return true end
  seen[a] = b
  for k, v in next, a do if not same(v, rawget(b, k), seen) then return false end end
  for k in next, b do if rawget(a, k) == nil then return false end end
  return true
end

-- Puts back which globals and loaded modules there are, and what they are.
local function snapshot()
  local was = {}
  for i, t in ipairs({ _G, package.loaded }) do
    was[i] = { t = t, kept = {} }
    for k, v in next, t do was[i].kept[k] = v end
  end
  return function()
    for _, w in ipairs(was) do
      for k in next, w.t do if w.kept[k] == nil then rawset(w.t, k, nil) end end
      for k, v in next, w.kept do rawset(w.t, k, v) end
    end
  end
end

-- new() -> a kit with no cases yet. bog.test is one; a test of the kit makes its own.
function M.new()
  local T, cases, names = {}, {}, {}
  local block, running = { before = {}, after = {} }, nil

  local function add(name, case)
    if running then error("a case cannot declare another one", 3) end
    case.name = (block.name and block.name .. ": " or "") .. tostring(name)
    if names[case.name] then error("two cases are called '" .. case.name .. "'", 3) end
    names[case.name], case.block, case.tags = true, block, {}
    for tag in case.name:gmatch("#([%w_%-]+)") do case.tags[tag] = true end
    cases[#cases + 1] = case
  end

  function T.describe(name, fn, insulated)
    if running then error("a case cannot declare a block", 2) end
    local outer = block
    block = { name = (outer.name and outer.name .. ": " or "") .. name, outer = outer, before = {}, after = {},
              insulated = insulated or outer.insulated }
    local put_back = insulated and snapshot()
    local ok, err = xpcall(fn, debug.traceback)
    if put_back then put_back() end
    if not ok then add("(the block itself)", { fn = function() error(err, 0) end }) end
    block = outer
  end
  -- A block whose cases each leave the globals and the loaded modules as they were.
  function T.insulate(name, fn) return T.describe(name, fn, true) end
  function T.it(name, fn) add(name, { fn = fn }) end
  function T.pending(name, why) add(name, { skip = why or "pending" }) end
  function T.before_each(fn) table.insert(block.before, fn) end
  function T.after_each(fn) table.insert(block.after, fn) end

  local function fail(text, what) error((what and what .. ": " or "") .. text, 3) end
  function T.ok(v, what) if not v then fail("got " .. show(v), what) end return v end
  function T.eq(got, want, what) if not same(got, want, {}) then fail("got " .. show(got) .. ", want " .. show(want), what) end end
  function T.neq(got, other, what) if same(got, other, {}) then fail("got " .. show(got) .. " again", what) end end
  -- fn raises, and with `text` the error has it in it. Returns the error.
  function T.raises(fn, text, what)
    local ok, err = pcall(fn)
    if ok then fail("nothing was raised", what) end
    if text and not (type(err) == "string" and err or show(err)):find(text, 1, true) then fail("raised " .. show(err) .. ", without " .. show(text), what) end
    return err
  end
  function T.skip(why) error({ testkit_skip = tostring(why or "skipped") }, 0) end
  -- await(function(done) ... end) -> what the callback `done` was given
  function T.await(start)
    local got
    start(function(...) got = got or table.pack(...) end)
    while not got do coroutine.yield("proc") end
    return table.unpack(got, 1, got.n)
  end
  -- A directory of this case's own, gone when it ends.
  function T.tmpdir()
    if not running then error("tmpdir is for a running case", 2) end
    local dir = assert(uv.fs_mkdtemp((os.getenv("TEST_TMPDIR") or sys.tmpdir()):gsub("/+$", "") .. "/testkit-XXXXXX"))
    running.dirs[#running.dirs + 1] = dir
    return dir
  end

  local function run(case, seconds)
    local problem, over
    local function step(fn)
      local ok, err = xpcall(fn, function(e)
        if type(e) == "table" and e.testkit_skip then return e end
        return debug.traceback(type(e) == "string" and e or show(e), 2)
      end)
      if not ok and not problem then problem = err end
      return ok
    end
    local put_back = case.block.insulated and snapshot()
    running = { dirs = {} }
    local co = coroutine.create(function()
      local chain, ready = {}, true
      local b = case.block
      while b do table.insert(chain, 1, b) b = b.outer end
      for _, x in ipairs(chain) do for _, fn in ipairs(x.before) do ready = ready and step(fn) end end
      if ready then step(case.fn) end
      for i = #chain, 1, -1 do for _, fn in ipairs(chain[i].after) do step(fn) end end
      over = true
    end)
    -- the timer is what wakes the loop when nothing else does
    local timer, late = uv.new_timer(), false
    uv.update_time()
    uv.timer_start(timer, math.ceil(seconds * 1000) + 1, 0, function() late = true end)
    while true do
      local ok, kind = coroutine.resume(co)
      if not ok and not problem then problem = tostring(kind) end
      if over or not ok or late then break end
      uv.run(kind and "once" or "nowait")
    end
    uv.close(timer)
    if not over and not problem then problem = string.format("timed out after %.1f s, waiting at\n%s", seconds, debug.traceback(co)) end
    for _, dir in ipairs(running.dirs) do pcall(sys.rmtree, dir) end
    running = nil
    if put_back then put_back() end
    if type(problem) == "table" then return "skip", problem.testkit_skip end
    return problem and "fail" or "pass", problem
  end

  -- finish(opts) -> 0 all passed, 1 one failed or there are no cases, 77 none ran; and the
  -- results. opts: tags (a list, any of them), seed (shuffle with it), timeout_s or size
  -- (for the whole file), report (a JUnit file), out (a function for the text). What a run by
  -- `boggart test` sets in TEST_* is the default; without a seed cases run as declared.
  local finished = false
  function T.unfinished() return #cases > 0 and not finished end
  function T.finish(opts)
    opts, finished = opts or {}, true
    local out = opts.out or function(s) io.write(s) end
    local seed = opts.seed or tonumber(os.getenv("TEST_RANDOM_SEED") or "")
    local tags = opts.tags
    if not tags and os.getenv("TESTKIT_TAGS") then
      tags = {}
      for tag in os.getenv("TESTKIT_TAGS"):gmatch("[^,]+") do tags[#tags + 1] = tag end
    end
    -- of a runner's limit, some is kept to write the report in
    local limit = tonumber(os.getenv("TEST_TIMEOUT") or "")
    limit = opts.timeout_s or limit and time_left(limit, 0.1) or require("testrun.dsl").SIZES[opts.size or "medium"]
    local ends = uv.hrtime() + limit * 1e9
    local list = {}
    for _, c in ipairs(cases) do
      local wanted = not tags
      for _, tag in ipairs(tags or {}) do wanted = wanted or c.tags[tag] end
      if wanted then list[#list + 1] = c end
    end
    if seed then list = require("testrun.sched").shuffled(list, seed) end
    local n, results = { pass = 0, fail = 0, skip = 0 }, {}
    for i, c in ipairs(list) do
      local t0, status, message = uv.hrtime(), "skip", c.skip
      if not c.skip then
        local left = (ends - t0) / 1e9
        if left > 0 then status, message = run(c, left)
        else status, message = "fail", string.format("not run: the file's %.1f s were over", limit) end
      end
      n[status] = n[status] + 1
      results[i] = { id = c.name, status = status, message = message, ms = (uv.hrtime() - t0) / 1e6 }
      if status == "fail" then out("FAIL: " .. c.name .. ": " .. message .. "\n") end
    end
    out(string.format("%d passed, %d failed, %d skipped%s\n", n.pass, n.fail, n.skip, seed and " (seed " .. seed .. ")" or ""))
    local report = opts.report or os.getenv("TEST_REPORT")
    if report and report ~= "" then M.write_report(report, results) end
    if n.fail > 0 or #cases == 0 then return 1, results end
    return n.pass > 0 and 0 or 77, results
  end
  return T
end

-- write_report(path, results): JUnit, of results { file, id, status, message, ms }.
function M.write_report(path, results)
  local tests = {}
  for i, r in ipairs(results) do
    -- the message is one attribute: its first line, and where that is one of ours
    tests[i] = { suite = r.file or "bog.test", id = r.id, status = r.status, ms = r.ms, message = r.message and r.message:match("^[^\n]*"):sub(1, 1000) }
  end
  assert(require("util").write_file(path, require("testrun.report").junit({ tests = tests, builds = {}, suites = {} })))
end

-- run_files(files, tags) -> exit code. What the `boggart` adapter starts: each file in a
-- process and a home of its own, one report for them all. A file that writes none is one
-- case, "(exit code)".
function M.run_files(files, tags)
  local proc, junit, util = require("proc"), require("testrun.junit"), require("util")
  local base, results, bad = uv.os_environ(), {}, false
  local ends = uv.hrtime() + time_left(tonumber(base.TEST_TIMEOUT) or 300, 0.05) * 1e9
  local dir = assert(uv.fs_mkdtemp((base.TEST_TMPDIR or sys.tmpdir()):gsub("/+$", "") .. "/testkit-XXXXXX"))
  for i, file in ipairs(files) do
    local function add(r) r.file = file results[#results + 1] = r bad = bad or r.status == "fail" end
    local report, home = dir .. "/" .. i .. ".xml", dir .. "/home" .. i
    sys.mkdir_p(home)
    local env = {}
    for k, v in pairs(base) do env[k] = v end
    env.HOME, env.TEST_REPORT, env.XML_OUTPUT_FILE = home, report, report
    env.TESTKIT_TAGS = tags and #tags > 0 and table.concat(tags, ",") or nil
    local left = (ends - uv.hrtime()) / 1e9
    env.TEST_TIMEOUT = string.format("%.2f", left)
    env.TEST_ENDS_NS = string.format("%d", math.floor(ends))   -- by the machine's monotonic clock
    if left <= 0 then add({ id = "(exit code)", status = "fail", message = "not run: the suite's time was over", ms = 0 })
    else
      local t0 = uv.hrtime()
      io.write("== ", file, "\n")
      io.flush()
      local r = proc.run{ argv = { uv.exepath(), "--eval", file }, env = env, timeout_s = left }
      io.write(r.out or "", (r.out or ""):sub(-1) == "\n" and "" or "\n")
      local cases, why = nil, nil
      if uv.fs_stat(report) then cases, why = junit.read(util.read_file(report) or "") end
      local failed = false
      for _, c in ipairs(cases or {}) do
        local status = (c.failure or c.error) and "fail" or c.skipped and "skip" or "pass"
        failed = failed or status == "fail"
        add({ id = c.name, status = status, message = c.message or c.skip_message, ms = (c.time or 0) * 1000 })
      end
      local how = r.timed_out and "timed out" or r.truncated and "printed too much" or why or "exit " .. tostring(r.code)
      local clean = not (r.timed_out or r.truncated or why) and (r.code == 0 or r.code == 77)
      if not cases or not clean and not failed then
        add({ id = "(exit code)", status = clean and (r.code == 77 and "skip" or "pass") or "fail", message = how, ms = (uv.hrtime() - t0) / 1e6 })
      end
    end
  end
  pcall(sys.rmtree, dir)
  M.write_report(assert(base.TEST_REPORT, "run_files needs TEST_REPORT"), results)
  return bad and 1 or 0
end

return M
