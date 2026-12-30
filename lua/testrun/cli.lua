-- testrun/cli.lua -- `boggart test` (docs/testrun.md, "boggart test").
--
--   local out, code = require("testrun.cli").main(args, { cwd = dir })
--
-- A shell or CI step runs the project's declared builds and suites and gets
-- the verdict as its exit code: 0 pass, 1 fail, 2 inconclusive, 3 infra. No
-- model and no agent session are involved, so the exit code is the runner's
-- verdict and nothing else. A usage error, or a manifest that cannot be loaded
-- or planned, is 2: nothing was proven either way.
local json = require("json")

local M = {}

M.USAGE = [[usage: boggart test [options]
       boggart test export ctest [options]
                    write the plan as CTestTestfile.cmake at the root (or --out DIR)
  --profile NAME    the manifest's profile (its labels, retries, policies)
  --suite NAME      run only this suite (repeatable)
  --label LABEL     run only suites carrying this label (repeatable)
  --mode loop|gate  TERM->KILL grace and policies (default loop)
  --jobs N          suites at once (default 1)
  --root DIR        the project root (default: nearest boggart.tests.lua upward,
                    else the current directory with an inferred manifest)
  --list            print the plan and run nothing
  --init            write boggart.tests.lua at the root from what is there; run nothing
  --json            print verdict.json (with --list: the plan) instead of the summary
  --accept-drop     fewer tests than the last green run is intended: count this run
  --no-cache        run every suite, also one whose inputs have not changed since it passed
  --since COMMIT    run only the suites whose inputs changed since then (loop mode)
  --cell NAME       run this cell of the project's matrix (default: the first for this machine)
  --twice           run it all a second time with the same seed; any difference is a failure
  --clear-tamper WHY  you looked at the test changes this gate run flags and accept them
  --until-fail ID   run one test (<suite>::<test>) up to --times N times (default 20),
                    stop at the first failure and say which run it was
  --quarantine ID   propose that this test runs without gating; needs --owner WHO,
                    --ticket KEY, --days N (at most 90) and --why TEXT
  --quarantine-approve N, --quarantine-end N, --quarantine-list
                    a person's yes to proposal N, its end, and all of them
  --explain-env     print each step's environment names and what was dropped; run nothing
exit: 0 pass, 1 fail, 2 inconclusive (or a usage or manifest error), 3 infra]]

local EXIT = { pass = 0, fail = 1, inconclusive = 2, infra = 3 }
M.EXIT = EXIT

-- parse(args) -> opts | nil, err
function M.parse(args)
  -- A copy: --flag=value is split in place below.
  args = { table.unpack(args) }
  local export = args[1] == "export"
  if export then
    if args[2] ~= "ctest" then return nil, "export writes ctest: boggart test export ctest" end
    table.remove(args, 1)
    table.remove(args, 1)
  end
  local o = { suites = nil, labels = nil, mode = "loop", export = export }
  local i = 1
  local function value(flag)
    local v = args[i + 1]
    if v == nil or v == "" then return nil, flag .. " needs a value" end
    i = i + 1
    return v
  end
  while i <= #args do
    local a = args[i]
    local flag, inline = a:match("^(%-%-[%w%-]+)=(.*)$")
    if flag then
      -- --flag=value: split it and reread, so both spellings take one path.
      table.insert(args, i + 1, inline)
      a = flag
    end
    local v, err
    if a == "-h" or a == "--help" then o.help = true
    elseif a == "--list" then o.list = true
    elseif a == "--init" then o.init = true
    elseif a == "--json" then o.json = true
    elseif a == "--accept-drop" then o.accept_drop = true
    elseif a == "--no-cache" then o.no_cache = true
    elseif a == "--twice" then o.twice = true
    elseif a == "--clear-tamper" then v, err = value(a); o.clear_tamper = v
    elseif a == "--until-fail" then v, err = value(a); o.until_fail = v
    elseif a == "--quarantine" then v, err = value(a); o.quarantine = v
    elseif a == "--quarantine-list" then o.quarantine_list = true
    elseif a == "--owner" or a == "--ticket" or a == "--why" then v, err = value(a); o[a:sub(3)] = v
    elseif a == "--times" or a == "--days" or a == "--quarantine-approve" or a == "--quarantine-end" then
      v, err = value(a)
      local n = v and math.tointeger(tonumber(v))
      if v and (not n or n < 1) then err = a .. " wants a whole number >= 1" end
      o[a:sub(3):gsub("%-", "_")] = n
    elseif a == "--explain-env" then o.explain_env = true
    elseif a == "--profile" or a == "--since" or a == "--cell" or a == "--out" then v, err = value(a); o[a:sub(3)] = v
    elseif a == "--suite" then
      v, err = value(a)
      if v then o.suites = o.suites or {}; o.suites[#o.suites + 1] = v end
    elseif a == "--label" then
      v, err = value(a)
      if v then o.labels = o.labels or {}; o.labels[#o.labels + 1] = v end
    elseif a == "--mode" then
      v, err = value(a)
      if v and v ~= "loop" and v ~= "gate" then err = "--mode is loop or gate, not '" .. v .. "'" end
      o.mode = v
    elseif a == "--jobs" or a == "-j" then
      v, err = value(a)
      local n = tonumber(v)
      if v and (not n or n < 1 or n ~= math.floor(n)) then err = a .. " wants a whole number >= 1" end
      o.jobs = n
    elseif a == "--root" or a == "-C" then v, err = value(a); o.root = v
    else
      err = "unknown argument '" .. tostring(a) .. "'"
    end
    if err then return nil, err end
    i = i + 1
  end
  if o.since and o.mode == "gate" then return nil, "--since is for loop mode: a gate run leaves nothing out" end
  if o.out and not export then return nil, "--out goes with export" end
  -- What overrules the runner is a person's to say, not the worker's.
  local switch = o.accept_drop and "--accept-drop" or o.clear_tamper and "--clear-tamper"
    or o.quarantine_approve and "--quarantine-approve"
  if switch and require("story.view").agent_invoked() then
    return nil, switch .. " is a person's to give, and this shell is an agent's"
  end
  if o.clear_tamper and o.mode ~= "gate" then return nil, "--clear-tamper needs --mode gate: only a gate run is held by a flag" end
  return o
end

-- The nearest directory at or above `dir` holding a manifest, so `boggart
-- test` works from a subdirectory the way git does.
function M.find_root(dir)
  local load = require("testrun.load")
  local d = dir
  while d and d ~= "" do
    if sys.stat(d .. "/" .. load.MANIFEST) then return d end
    local parent = d:match("^(.*)/[^/]*$")
    if parent == nil or parent == d then break end
    if parent == "" then
      if d == "/" then break end
      parent = "/"
    end
    d = parent
  end
  return nil
end

local function argv_text(argv)
  if type(argv) ~= "table" then return tostring(argv) end
  local parts = {}
  for i, a in ipairs(argv) do
    a = tostring(a)
    parts[i] = a:match("^[%w%-%./_=:,@+%%${}]+$") and a or ("'" .. a:gsub("'", "'\\''") .. "'")
  end
  return table.concat(parts, " ")
end

-- until_fail(m, { id, n }, opts) -> testrun.until_fail's result, planned from a
-- loaded manifest
function M.until_fail(m, want, opts)
  local testrun = require("testrun")
  local suite, test = tostring(want.id):match("^([^:]+)::(.+)$")
  if not suite then return nil, "until_fail runs one test, as <suite>::<test>" end
  local p, err = testrun.plan(m, { suites = { suite }, tests = { [suite] = { test } } })
  if not p then return nil, tostring(err) end
  return testrun.until_fail(p, want, opts)
end

-- The plan as lines: what would run, and nothing is started to find out.
local function list_text(p, cells)
  local out = {}
  if p.manifest_source == "inferred" then
    out[#out + 1] = "manifest inferred (no boggart.tests.lua): every step is trust inferred; gate mode counts none"
  end
  out[#out + 1] = string.format("plan %s profile %s cell %s", p.plan_digest:sub(1, 12),
    p.profile and p.profile.name or "-", require("testrun.sched").cell_name(p.cell))
  for _, b in ipairs(p.builds) do
    out[#out + 1] = string.format("build %s [%s] %s", b.name, b.trust or "-", argv_text(b.argv or b.cmd))
  end
  for _, s in ipairs(p.suites) do
    local labels = table.concat(s.labels or {}, ",")
    out[#out + 1] = string.format("suite %s adapter=%s labels=%s needs=%s%s", s.name, tostring(s.adapter),
      labels ~= "" and labels or "-", #(s.needs or {}) > 0 and table.concat(s.needs, ",") or "-",
      s.cmd and (" cmd: " .. argv_text(s.argv or s.cmd)) or "")
  end
  if p.affected then
    out[#out + 1] = string.format("left out, not touched since %s: %s", p.affected.base:sub(1, 12),
      #p.affected.left_out > 0 and table.concat(p.affected.left_out, ", ") or "none")
  end
  for _, c in ipairs(cells) do
    out[#out + 1] = string.format("cell %s plan %s%s", c.name, c.digest:sub(1, 12), c.here and "" or " (not for this machine)")
  end
  if #p.suites == 0 then out[#out + 1] = "no suites selected: a run would be inconclusive" end
  return table.concat(out, "\n")
end

local function explain_text(x)
  local out = {}
  for _, st in ipairs(x.steps) do
    out[#out + 1] = string.format("%s %s", st.kind, st.name)
    out[#out + 1] = "  passed: " .. table.concat(st.names, " ")
    for _, d in ipairs(st.dropped) do
      out[#out + 1] = string.format("  dropped: %s (%s)", d.name, d.reason)
    end
    for _, s in ipairs(st.secret_ok) do
      out[#out + 1] = string.format("  secret_ok: %s (%s)", s.name, s.reason)
    end
  end
  if #x.steps == 0 then out[#out + 1] = "no steps selected" end
  return table.concat(out, "\n")
end

-- The quarantine switches: text, exit code. m: the loaded manifest.
local function quarantine(m, o)
  local q = require("testrun.quarantine")
  local p, perr = require("testrun").plan(m, {})
  if not p then return "boggart test: " .. tostring(perr), 2 end
  local okq, e, err = pcall(function()
    local name = os.getenv("USER") or os.getenv("USERNAME") or "?"
    if o.quarantine_approve then return q.approve(p, o.quarantine_approve, name) end
    if o.quarantine_end then return q.finish(p, o.quarantine_end, name) end
    if o.quarantine then
      return q.propose(p, { test = o.quarantine, owner = o.owner, ticket = o.ticket, days = o.days, reason = o.why,
                            by = require("story.view").agent_invoked() and "agent" or "human" })
    end
    return { list = q.list(p) }
  end)
  if not okq then return "boggart test: the quarantine list cannot be read: " .. tostring(type(e) == "table" and e.code or e), 2 end
  if not e then return "boggart test: " .. tostring(err), 2 end
  if e.list then
    if o.json then return json.encode(#e.list > 0 and e.list or json.array), 0 end
    local lines = {}
    for i, x in ipairs(e.list) do lines[i] = q.line(x) end
    return #lines > 0 and table.concat(lines, "\n") or "no test is in quarantine", 0
  end
  return q.line(e) .. (e.state == "pending" and "\n" .. q.PENDING:format(e.id) or ""), 0
end

-- main(args, ctx) -> text, exit code
--   ctx.cwd        where to look for the manifest (default the process cwd)
--   ctx.run_opts   extra testrun.test opts (tests: base, disk_floor, evidence)
function M.main(args, ctx)
  ctx = ctx or {}
  local o, perr = M.parse(args or {})
  if not o then return "boggart test: " .. perr .. "\n" .. M.USAGE, 2 end
  if o.help then return M.USAGE, 0 end
  local testrun = require("testrun")

  local MANIFEST = require("testrun.load").MANIFEST
  local cwd = ctx.cwd or require("uv").cwd()
  local root = o.root
  if root then
    root = root:gsub("/+$", "")
    if root == "" then root = "/" end
  elseif not o.init then
    root = M.find_root(cwd)
  end

  if o.init then
    local path, ierr = testrun.init(root or cwd)
    if not path then return "boggart test --init: " .. tostring(ierr), 2 end
    return "wrote " .. path .. ": a draft from what is at the root; review it, then commit it", 0
  end

  -- No manifest anywhere: guess one at the root asked for, or the current
  -- directory. Loop mode runs it at trust inferred; gate mode refuses it in
  -- the verdict (inconclusive), so a guess never passes a gate.
  local m, lerr, kind
  -- lstat too: a dangling manifest symlink is a broken declaration, not an
  -- absent one, and the loader says so.
  if root and (sys.stat(root .. "/" .. MANIFEST) or require("uv").fs_lstat(root .. "/" .. MANIFEST)) then
    m, lerr, kind = testrun.load(root)
  else
    root = root or cwd
    m, lerr, kind = testrun.infer(root)
    if not m and kind == "none" then
      return "boggart test: no " .. MANIFEST .. " here or in any parent of " .. cwd .. ", and " .. tostring(lerr), 2
    end
  end
  if not m then return string.format("boggart test: manifest (%s): %s", tostring(kind), tostring(lerr)), 2 end
  if o.quarantine or o.quarantine_approve or o.quarantine_end or o.quarantine_list then return quarantine(m, o) end
  if o.until_fail then
    local r, uerr = M.until_fail(m, { id = o.until_fail, n = o.times or 20 }, ctx.run_opts)
    if not r then return "boggart test: " .. uerr, 2 end
    return o.json and json.encode(r) or testrun.until_fail_text(r), EXIT[r.status]
  end
  local popts = { profile = o.profile, suites = o.suites, labels = o.labels, cell = o.cell }
  local p, plerr = testrun.plan(m, popts)
  if not p then return "boggart test: " .. tostring(plerr), 2 end
  if o.export then
    local path, werr = require("testrun.export").write(p, o.out and o.out:gsub("(.)/+$", "%1") or p.root)
    if not path then return "boggart test export: " .. werr, 2 end
    return string.format("wrote %s: %d builds, %d suites\nrun them with: ctest --test-dir %s", path, #p.builds, #p.suites,
      argv_text({ path:match("^(.*)/") })), 0
  end

  if o.explain_env then
    local x = require("testrun.sched").explain_env(p, ctx.run_opts)
    if o.json then return json.encode(x), 0 end
    return explain_text(x), 0
  end
  if o.list then
    p = testrun.narrow(p, { mode = o.mode, since = o.since, cache = not o.no_cache })
    if o.json then return testrun.encode(p), 0 end
    local cells = testrun.cells(m)
    for _, c in ipairs(cells) do
      popts.cell = c.cell
      local cp, cerr = testrun.plan(m, popts)
      if not cp then return "boggart test: cell " .. c.name .. ": " .. tostring(cerr), 2 end
      c.digest = cp.plan_digest
    end
    return list_text(p, cells), 0
  end

  for _, c in ipairs(testrun.cells(m)) do
    if c.name == o.cell and not c.here then return "boggart test: cell " .. c.name .. " is not for this machine", 2 end
  end
  local ropts = { since = o.since, mode = o.mode, jobs = o.jobs, accept_drop = o.accept_drop, clear_tamper = o.clear_tamper,
                  twice = o.twice }
  if o.no_cache then ropts.cache = false end
  for k, v in pairs(ctx.run_opts or {}) do ropts[k] = v end
  local v, info = testrun.test(p, ropts)
  local code = EXIT[v.status] or 2
  if o.json then return json.encode(v), code end
  local text = info.summary or ""
  if p.manifest_source == "inferred" then
    text = "no " .. MANIFEST .. (o.mode == "gate" and ": inferred one, which gate mode does not run"
      or ": ran an inferred manifest") .. " (boggart test --init writes it for review)\n" .. text
  end
  if info.write_error then text = text .. "\nverdict files not written: " .. tostring(info.write_error) end
  if info.history_error then text = text .. "\ntest history not used: " .. tostring(info.history_error) end
  return text, code
end

return M
