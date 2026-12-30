-- extensions.lua -- versioned packs (lua/extensions/loader.lua): install,
-- upgrade and roll back while a run started on the old version finishes on
-- it; refusals (name clashes, cycles, host API, a bad revision) that leave
-- nothing half-registered; skills resolved at a run's pinned revision with
-- provenance for every grant (BRAIN-37, BSWARM-12); pack tools pinned per
-- call, so an in-flight agent calling a tool by name gets the version it
-- started with; and a pack's profile (model, policy, MCP servers) applied to
-- the agents that run under it.
local util = require("util")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- Isolate the store: packs install under <userdir>/packs.
bog.userdir = os.tmpname() .. "_packs"
sys.mkdir_p(bog.userdir)
-- A store of its own: agents built below create thread rows.
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.thread.max_agents = 64
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end
local perm = require("perm")
local src_root = bog.userdir .. "/src"

local loader = require("extensions.loader")
local skills = require("skills")
local tools = require("tools")
local events = require("events")
local workflow = require("workflow")
local invoke = require("invoke")
local auth = invoke.context { state = { mode = "auto", guards = false } }

local function q(s) return string.format("%q", s) end
local function tool_file(body) return "return { description = 'fixture tool', body = " .. q(body) .. " }\n" end

-- write_pack(dirname, manifest_text, files) -> path
local function write_pack(dirname, manifest, files)
  local dir = src_root .. "/" .. dirname
  sys.mkdir_p(dir)
  util.write_file(dir .. "/pack.lua", manifest)
  for rel, text in pairs(files or {}) do
    sys.mkdir_p((dir .. "/" .. rel):match("^(.*)/[^/]*$"))
    util.write_file(dir .. "/" .. rel, text)
  end
  return dir
end

local function review_pack(version, opts)
  opts = opts or {}
  local wf = opts.yield
    and "return { run = function(ctx) ctx:yield('paused'); return 'flow " .. version .. "' end }"
    or "return { run = function(ctx) return 'flow " .. version .. "' end }"
  local tools_line = opts.extra_tool and "tools = { acme_lint = 'tools/lint.lua', acme_extra = 'tools/extra.lua' },"
    or "tools = { acme_lint = 'tools/lint.lua' },"
  return write_pack("review-" .. version, table.concat({
    "return {",
    "  format = 1, id = 'acme.review', version = " .. q(version) .. ", host = '^1.0',",
    "  skills = { review_notes = 'skills/review_notes.lua' },",
    "  " .. tools_line,
    "  workflows = { ['acme.flow'] = 'workflows/flow.lua' },",
    "  hooks = { { on = 'acme:ping', file = 'hooks/ping.lua' } },",
    "  profile = { model = 'role:reviewer', policy = { mode = 'smart' } },",
    "}",
  }, "\n"), {
    ["skills/review_notes.lua"] = opts.bad_skill
      and "return { description = 'broken', tools = 'nope' }"
      or ("return { description = 'Review notes " .. version .. "', instructions = 'notes " .. version .. "', tools = { 'acme_lint' }"
        -- only v1 checks its answer, with the pack's tool
        .. (version == "1.0.0" and ", verify = { tool = 'acme_lint', code = true }" or "") .. " }"),
    ["tools/lint.lua"] = tool_file("return 'lint " .. version .. "'"),
    ["tools/extra.lua"] = tool_file("return 'extra'"),
    ["workflows/flow.lua"] = wf,
    ["hooks/ping.lua"] = "return { body = 'return nil' }",
  })
end

local function hooks_of(prefix)
  local n = 0
  for _, h in ipairs(events.list()) do
    if tostring(h.source or ""):sub(1, #prefix) == prefix then n = n + 1 end
  end
  return n
end

local function lint() return tools.registry.acme_lint and tools.registry.acme_lint.run({}) end

-- ---- versions and ranges ---------------------------------------------------------
ok(loader.satisfies("1.4.2", "^1.2"), "caret within major")
ok(not loader.satisfies("2.0.0", "^1.2"), "caret stops at next major")
ok(loader.satisfies("1.2.9", "~1.2.0") and not loader.satisfies("1.3.0", "~1.2.0"), "tilde within minor")
ok(loader.satisfies("1.5.0", ">=1 <2") and not loader.satisfies("2.0.0", ">=1 <2"), "comparator pair")
ok(loader.satisfies("1.0.0", "1.0.0") and not loader.satisfies("1.0.1", "=1.0.0"), "exact version")

-- ---- manifest format is explicit ---------------------------------------------------
do
  local dir = write_pack("noformat", "return { id = 'x.y', version = '1.0.0', host = '^1.0' }")
  local rec, err = loader.install(dir)
  ok(rec == nil and tostring(err):match("^manifest_invalid") and err:match("format"), "a manifest must name its format")
  dir = write_pack("escape", "return { format = 1, id = 'x.esc', version = '1.0.0', host = '^1.0', tools = { t = '../t.lua' } }")
  rec, err = loader.install(dir)
  ok(rec == nil and tostring(err):match("^manifest_invalid"), "files must stay inside the pack")
end

-- ---- install, activate, run on v1 --------------------------------------------------
local v1 = assert(loader.install(review_pack("1.0.0", { yield = true })))
ok(v1.id == "acme.review" and v1.version == "1.0.0" and #v1.hash == 64, "install returns the package version")
ok(sys.stat(bog.userdir .. "/packs/acme.review/1.0.0/pack.lua") == "file", "installed under the home's packs dir")
ok(loader.install(review_pack("1.0.0", { yield = true })).hash == v1.hash, "reinstalling the same bytes is a no-op")
do
  local changed = write_pack("review-1.0.0-changed", util.read_file(src_root .. "/review-1.0.0/pack.lua"), {
    ["skills/review_notes.lua"] = "return { description = 'other', instructions = 'other' }",
    ["tools/lint.lua"] = tool_file("return 'x'"), ["tools/extra.lua"] = tool_file("return 'x'"),
    ["workflows/flow.lua"] = "return function() return 0 end", ["hooks/ping.lua"] = "return { body = 'return nil' }",
  })
  local rec, err = loader.install(changed)
  ok(rec == nil and tostring(err):match("^version_exists"), "an installed version is immutable")
end

assert(loader.activate("acme.review", "1.0.0"))
ok(lint() == "lint 1.0.0", "v1 tool registered")
ok(tools.registry.acme_lint.pack.version == "1.0.0", "tool records its pack and version")
ok(hooks_of("pack:acme.review@") == 1, "v1 hook registered once")
ok(loader.profile("acme.review").model == "role:reviewer", "profile is readable from the active version")
ok(pcall(events.emit, "acme:ping", {}), "a pack hook runs without raising into the emitter")

local pin_v1 = loader.pin()
local old_run = assert(loader.start_workflow("acme.flow", { authority = auth }))
ok(old_run:snapshot().status == "suspended", "v1 run parks mid-flight")

-- ---- upgrade while the v1 run is in flight ---------------------------------------
assert(loader.install(review_pack("2.0.0")))
assert(loader.activate("acme.review", "2.0.0"))
ok(lint() == "lint 2.0.0", "v2 tool replaced v1")
ok(hooks_of("pack:acme.review@") == 1 and hooks_of("pack:acme.review@2.0.0") == 1, "upgrade swaps the hook, never doubles it")
local new_run = assert(loader.start_workflow("acme.flow", { authority = auth }))
ok(new_run:snapshot().result == "flow 2.0.0", "new run uses v2")
ok(new_run.dependencies.pack_version == "2.0.0", "new run pinned to v2")

do
  local rok, rerr = loader.remove("acme.review", "1.0.0")
  ok(not rok and tostring(rerr):match("^in_use"), "a version a live run holds cannot be removed")
end

local res = old_run:resume()
ok(res.status == "succeeded" and res.result == "flow 1.0.0", "old run completes on v1")
assert(old_run.dependencies.pack_version == "1.0.0")
ok(old_run.dependencies.pack_hash == v1.hash, "old run records the pack hash it ran")

-- ---- BSWARM-12: skills pinned per run, with provenance -------------------------
do
  local instr_old, allow_old, _, prov_old = skills.resolve({ "review_notes" }, { pin = pin_v1 })
  local instr_new, _, _, prov_new = skills.resolve({ "review_notes" })
  ok(instr_old:find("notes 1.0.0", 1, true) and not instr_old:find("notes 2.0.0", 1, true), "pinned run keeps v1 skill text")
  ok(instr_new:find("notes 2.0.0", 1, true), "later work gets v2 skill text")
  ok(allow_old.acme_lint, "pinned skill still grants its tool")
  ok(prov_old.review_notes.pack == "acme.review" and prov_old.review_notes.version == "1.0.0", "provenance names v1")
  ok(prov_new.review_notes.version == "2.0.0", "provenance names v2")
  ok(prov_old.review_notes.grants[1] == "acme_lint", "provenance lists the grants the revision made")
  ok(prov_old.review_notes.hash ~= prov_new.review_notes.hash and #prov_new.review_notes.hash == 64, "provenance carries the skill file hash")
  local listed
  for _, r in ipairs(skills.list()) do if r.name == "review_notes" then listed = r.source end end
  ok(listed == "pack:acme.review@2.0.0", "skills.list names the pack")
end

-- An agent record carries the pin and provenance it resolved with.
do
  local thread = require("thread")
  local rec = thread.session_agent({ id = "pack-sess", skills = { "review_notes" } }, nil, "hi")
  ok(rec.skill_pin and rec.skill_pin.packs["acme.review"].version == "2.0.0", "an agent records its skill pin")
  ok(rec.skill_provenance.review_notes.version == "2.0.0", "an agent records skill provenance")
  thread.live_recs[rec.id] = nil
end

-- ---- BSWARM-12: tools pinned per call ------------------------------------------------
-- An agent that started on v1 and calls acme_lint by name after v2 went live
-- gets v1's tool; one started now gets v2's. Before, every call went to
-- whatever the registry held.
do
  local G = perm.state()
  local old_mode = G.mode
  G.mode = "auto"
  local function called(out) return tostring(out) end
  ok(called(loader.with_pin(pin_v1, invoke.string, auth, "acme_lint", {})):find("lint 1.0.0", 1, true),
     "a call under the v1 pin runs the v1 tool")
  ok(called(invoke.string(auth, "acme_lint", {})):find("lint 2.0.0", 1, true), "an unpinned call runs the active tool")
  local thread = require("thread")
  local rec = thread.session_agent({ id = "pin-sess", skills = { "review_notes" } }, nil, "hi")
  rec.skill_pin = pin_v1
  rec.opts = thread.agent_opts(rec)
  ok(called(rec.opts.run_tool("acme_lint", {})):find("lint 1.0.0", 1, true),
     "an in-flight agent pinned to v1 calls the v1 tool by name after v2 went live")
  local fresh = thread.session_agent({ id = "pin-sess2", skills = { "review_notes" } }, nil, "hi")
  ok(called(fresh.opts.run_tool("acme_lint", {})):find("lint 2.0.0", 1, true), "an agent started after the upgrade calls v2")
  local gone = { packs = { ["acme.review"] = { version = "9.9.9" } } }
  ok(not called(loader.with_pin(gone, invoke.string, auth, "acme_lint", {})):find("lint 2.0.0", 1, true),
     "a pin to a version that is not installed fails closed, never runs the active tool")
  local d = tools.lookup("acme_lint")
  ok(d and d.pack.version == "2.0.0", "outside a pin, lookup is the registry's")
  -- the skill run as code, by each way there is: v1's fails its check, which
  -- quotes the tool that made it; v2's has none
  local V1, V2 = "lint 1.0.0", "no check"
  local function said(fn, ...)
    local okr, why = pcall(fn, ...)
    return okr and V2 or tostring(why):match("lint [%d.]+") or tostring(why)
  end
  local ways = {
    as_callable = function() return assert(skills.as_callable("review_notes"))({}) end,
    invoke = function() return skills.invoke("review_notes", {}) end,
    ["bog.C"] = function() return bog.C("review_notes")({}) end,
  }
  local was = bog.current_agent
  for way, run in pairs(ways) do
    ok(said(loader.with_pin, pin_v1, run) == V1, way .. " in a pinned run's tool call runs v1")
    ok(said(run) == V2, way .. " outside a run is the active version")
    -- a skill's own steps run as the agent, outside any tool call of its
    bog.current_agent = "pin-sess"
    ok(said(run) == V1, way .. " in the agent's own steps runs v1")
    bog.current_agent = "pin-sess2"
    ok(said(run) == V2, way .. " for an agent started after the upgrade runs v2")
    bog.current_agent = was
    local okg, whyg = pcall(loader.with_pin, gone, run)
    ok(not okg and tostring(whyg):find("9.9.9", 1, true), way .. " never runs the active one for a pin that is gone ("
      .. tostring(whyg) .. ")")
    ok(said(loader.with_pin, { packs = {} }, run) == V2, way .. " of a pack the pin does not name is the active one")
  end
  -- and a child whose job is the skill: its check is v1's tool as well
  local unit = skills.unit({ "review_notes" }, function() return "an answer" end, { pin = pin_v1 })
  ok(said(unit, {}) == V1, "a unit of a pinned agent is checked by the pinned version's tool (" .. said(unit, {}) .. ")")
  thread.live_recs["pin-sess"] = nil; thread.live_recs["pin-sess2"] = nil
  G.mode = old_mode
end

-- ---- an invalid revision is refused and v2 stays whole -------------------------------
do
  assert(loader.install(review_pack("2.1.0", { bad_skill = true, extra_tool = true })))
  local hooks_before = hooks_of("pack:")
  local rec, err = loader.activate("acme.review", "2.1.0")
  ok(rec == nil and tostring(err):match("^stage_failed"), "a bad skill refuses the revision")
  ok(loader.active()["acme.review"] == "2.0.0", "v2 stays active")
  ok(lint() == "lint 2.0.0" and tools.registry.acme_extra == nil, "no tool of the bad revision registered")
  ok(hooks_of("pack:") == hooks_before, "no hook of the bad revision registered")
  ok(select(1, skills.resolve({ "review_notes" })):find("notes 2.0.0", 1, true), "v2 skill intact")
end

-- ---- roll back ---------------------------------------------------------------------------
assert(loader.activate("acme.review", "1.0.0"))
ok(lint() == "lint 1.0.0", "rollback restores the v1 tool")
ok(hooks_of("pack:acme.review@") == 1, "rollback leaves one hook")
do
  local back = assert(loader.start_workflow("acme.flow", { authority = auth }))
  ok(back.dependencies.pack_version == "1.0.0", "a run after rollback pins v1")
  back:cancel()
end
assert(loader.activate("acme.review", "2.0.0"))
ok(loader.remove("acme.review", "1.0.0") == true, "an unreferenced old version can be removed")
ok(sys.stat(bog.userdir .. "/packs/acme.review/1.0.0") == nil, "removal deletes its files")

-- ---- profiles apply to the runs that use them --------------------------------------------
-- spawn{ pack = id } / new_agent{ pack = id }: the profile's model (unless the
-- spawn names one), its policy as an extra restriction, and its mcp list as
-- the only MCP servers the agent may use; all from the version it pins.
do
  local function profiled(version, model)
    return write_pack("profiled-" .. version, table.concat({
      "return { format = 1, id = 'acme.profiled', version = " .. q(version) .. ", host = '^1.0',",
      "  profile = { model = " .. q(model) .. ", policy = { tool_policy = { acme_lint = 'deny' } }, mcp = { 'allowed' } } }",
    }, "\n"))
  end
  assert(loader.install(profiled("1.0.0", "pack-model-one")))
  assert(loader.install(profiled("1.1.0", "pack-model-two")))
  assert(loader.activate("acme.profiled", "1.0.0"))
  local G = perm.state()
  local old_mode = G.mode
  G.mode = "auto"
  tools.registry["mcp__allowed__ping"] = { description = "fixture", run = function() return "pong allowed" end }
  tools.registry["mcp__other__ping"] = { description = "fixture", run = function() return "pong other" end }
  local thread = require("thread")
  local route = require("route")

  local plain = thread.new_agent{ title = "plain", model = "mock" }
  ok(tostring(plain.opts.run_tool("acme_lint", {})):find("lint 2.0.0", 1, true),
     "without a pack the agent runs acme_lint under the auto session")
  local rec = thread.new_agent{ title = "profiled", pack = "acme.profiled" }
  ok(rec.session.model == route.resolve("pack-model-one").model, "the agent runs on the profile's model")
  ok(rec.pack and rec.pack.id == "acme.profiled" and rec.pack.version == "1.0.0", "the agent records the pack version it runs under")
  ok(tostring(rec.opts.run_tool("acme_lint", {})):match("^Tool error: %[permission_error%]"),
     "the profile's policy refuses what the session would allow")
  ok(tostring(rec.opts.run_tool("mcp__allowed__ping", {})):find("pong allowed", 1, true), "an MCP server on the profile's list runs")
  ok(tostring(rec.opts.run_tool("mcp__other__ping", {})):match("^Tool error: %[capability_error%]"),
     "an MCP server off the profile's list is refused")
  local offered = {}
  for _, t in ipairs(rec.opts.tools()) do offered[t.name] = true end
  ok(offered["mcp__allowed__ping"] and not offered["mcp__other__ping"], "and is not offered")
  local over = thread.new_agent{ title = "override", pack = "acme.profiled", model = "mock" }
  ok(over.session.model == route.resolve("mock").model, "a model named on the spawn wins over the profile's")

  local pin_p1 = loader.pin()
  assert(loader.activate("acme.profiled", "1.1.0"))
  ok(loader.profile("acme.profiled", pin_p1).model == "pack-model-one", "a pin reads the profile of the version it holds")
  local later = thread.new_agent{ title = "later", pack = "acme.profiled" }
  ok(later.session.model == route.resolve("pack-model-two").model, "an agent started after the upgrade runs the new profile")
  local okn, nerr = pcall(thread.new_agent, { title = "nope", pack = "acme.absent" })
  ok(not okn and tostring(nerr):match("^pack: not_active"), "an inactive pack is refused, not ignored")
  for _, r in ipairs({ plain, rec, over, later }) do thread.live_recs[r.id] = nil end
  tools.registry["mcp__allowed__ping"], tools.registry["mcp__other__ping"] = nil, nil
  G.mode = old_mode
  assert(loader.disable("acme.profiled"))

  local dir = write_pack("loose-policy", "return { format = 1, id = 'x.loose', version = '1.0.0', host = '^1.0', profile = { policy = { headless = 'allow' } } }")
  local r, e = loader.install(dir)
  ok(r == nil and tostring(e):match("^manifest_invalid"), "a profile policy key that could widen a run is refused")
end

-- ---- refusals leave nothing behind --------------------------------------------------------
local function refused(dirname, manifest, files, code, label)
  local before_hooks = #events.list()
  local before_active = loader.active()
  local rec = assert(loader.install(write_pack(dirname, manifest, files)))
  local res2, err = loader.activate(rec.id, rec.version)
  ok(res2 == nil and tostring(err):match("^" .. code), label .. " (" .. tostring(err) .. ")")
  ok(#events.list() == before_hooks, label .. ": no hook leaked")
  local after = loader.active()
  local same = true
  for k, v in pairs(before_active) do if after[k] ~= v then same = false end end
  for k in pairs(after) do if before_active[k] == nil then same = false end end
  ok(same, label .. ": active set unchanged")
  return err
end

local hook = { ["h.lua"] = "return { body = 'return nil' }" }
local function with_tool(t, extra)
  local f = { ["t.lua"] = tool_file("return 'clash'") }
  for k, v in pairs(hook) do f[k] = v end
  for k, v in pairs(extra or {}) do f[k] = v end
  return f
end

local read_before = tools.registry.read
refused("clash-builtin", [[return { format = 1, id = 'x.clash', version = '1.0.0', host = '^1.0',
  tools = { read = 't.lua', x_fresh = 't.lua' }, hooks = { { on = 'x:*', file = 'h.lua' } } }]],
  with_tool(), "name_conflict", "a tool named like a built-in is refused")
ok(tools.registry.read == read_before and tools.registry.x_fresh == nil, "built-in untouched, sibling tool not registered")

refused("clash-pack", [[return { format = 1, id = 'x.clash2', version = '1.0.0', host = '^1.0',
  tools = { acme_lint = 't.lua' } }]], with_tool(), "name_conflict", "a tool another pack owns is refused")
ok(lint() == "lint 2.0.0", "the owning pack's tool is untouched")

refused("clash-skill", [[return { format = 1, id = 'x.clash3', version = '1.0.0', host = '^1.0',
  skills = { core = 's.lua' } }]], { ["s.lua"] = "return { description = 'shadow core', instructions = 'x' }" },
  "name_conflict", "a skill named like a built-in is refused")

refused("host", [[return { format = 1, id = 'x.future', version = '1.0.0', host = '^2.0',
  tools = { x_future = 't.lua' } }]], with_tool(), "host_unsupported", "an unsupported host API is refused")
ok(tools.registry.x_future == nil, "host refusal registers nothing")

assert(loader.install(write_pack("cyc-b", [[return { format = 1, id = 'cyc.b', version = '1.0.0', host = '^1.0',
  depends = { ['cyc.a'] = '^1.0' }, tools = { cyc_b_tool = 't.lua' }, hooks = { { on = 'cyc:*', file = 'h.lua' } } }]], with_tool())))
local cerr = refused("cyc-a", [[return { format = 1, id = 'cyc.a', version = '1.0.0', host = '^1.0',
  depends = { ['cyc.b'] = '^1.0' }, tools = { cyc_a_tool = 't.lua' }, hooks = { { on = 'cyc:*', file = 'h.lua' } } }]],
  with_tool(), "dependency_cycle", "a dependency cycle is refused")
ok(tostring(cerr):find("cyc.a -> cyc.b -> cyc.a", 1, true), "the cycle is named")
ok(tools.registry.cyc_a_tool == nil and tools.registry.cyc_b_tool == nil, "cycle registers neither side")

refused("core", [[return { format = 1, id = 'x.newcore', version = '1.0.0', host = '^1.0', core = '999.0.0',
  tools = { x_newcore = 't.lua' } }]], with_tool(), "host_unsupported", "a pack needing a newer core is refused at activation")

refused("missing-dep", [[return { format = 1, id = 'x.orphan', version = '1.0.0', host = '^1.0',
  depends = { ['x.nowhere'] = '^1.0' } }]], {}, "dependency_missing", "a missing dependency is refused")

-- ---- dependencies activate together, and guard their dependents -------------------------
assert(loader.install(write_pack("base-1", [[return { format = 1, id = 'dep.base', version = '1.0.0', host = '^1.0',
  tools = { dep_base_tool = 't.lua' } }]], with_tool())))
assert(loader.install(write_pack("base-2", [[return { format = 1, id = 'dep.base', version = '2.0.0', host = '^1.0',
  tools = { dep_base_tool = 't.lua' } }]], with_tool())))
assert(loader.install(write_pack("top-1", [[return { format = 1, id = 'dep.top', version = '1.0.0', host = '^1.0',
  depends = { ['dep.base'] = '^1.0' } }]], {})))
assert(loader.activate("dep.top", "1.0.0"))
ok(loader.active()["dep.base"] == "1.0.0", "activating a pack activates the dependency version it accepts")
do
  local r, e = loader.activate("dep.base", "2.0.0")
  ok(r == nil and tostring(e):match("^dependents_active"), "an upgrade that breaks a dependent is refused")
  r, e = loader.disable("dep.base")
  ok(r == nil and tostring(e):match("^dependents_active"), "disabling a dependency in use is refused")
end
ok(loader.disable("dep.top") == true and loader.disable("dep.base") == true, "disable in dependency order")
ok(tools.registry.dep_base_tool == nil, "disable unregisters the pack's tools")

-- ---- disable stops new workflow runs; restart restores the active set ----------------------
ok(loader.disable("acme.review") == true, "disable a pack")
ok(tools.registry.acme_lint == nil and hooks_of("pack:acme.review@") == 0, "disable drops tools and hooks")
ok(workflow.start("acme.flow", { authority = auth }) == nil, "no run starts on a disabled pack's workflow")
ok(select(1, skills.resolve({ "review_notes" })) == "", "a disabled pack's skill no longer resolves")
assert(loader.activate("acme.review", "2.0.0"))

loader._reset()
ok(tools.registry.acme_lint == nil, "reset forgets registrations")
local failures = loader.restore()
ok(#failures == 0 and loader.active()["acme.review"] == "2.0.0", "restore re-activates the saved set")
ok(lint() == "lint 2.0.0", "restored tool works")

-- ---- an installed version edited on disk is not that version any more -------------------
loader._reset()
util.write_file(bog.userdir .. "/packs/acme.review/2.0.0/tools/lint.lua", tool_file("return 'tampered'"))
do
  local r, e = loader.activate("acme.review", "2.0.0")
  ok(r == nil and tostring(e):match("^hash_mismatch"), "a tampered install is refused")
  ok(tools.registry.acme_lint == nil, "nothing of the tampered version registered")
end

sys.rmtree(bog.userdir)
print(string.format("extensions: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
