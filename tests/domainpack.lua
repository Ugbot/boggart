-- domainpack.lua -- a domain modeled as executable capability, registered to
-- a project (BCALL-4, docs/compounding.md "widen").
--
--   * a manifest with one bad part installs nothing, and says which part
--   * a good one installs vocabulary as project memories, actions and
--     verifiers as callable tools, and skills over them whose verify is the
--     domain's verifier, all keyed to the project
--   * another project does not see the skills or the vocabulary
--   * installing again replaces the pack: a dropped action's tool is gone
--   * export gives the manifest back; installing it in a second project
--     shares the skills, and uninstalling from one leaves the other working
--   * the domain_modeling skill offers the install as a tool
-- Run: boggart --eval tests/domainpack.lua
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

bog.userdir = os.tmpname() .. "_boggart_domainpack_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.skills = bog.skills or require("skills")
local P = require("project")
local DP = require("domainpack")
local skills = require("skills")
local tools = require("tools")
bog.approve = function() return true end
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")
assert(P.create("shop"))
assert(P.create("blog"))

local function manifest()
  return {
    name = "orders", description = "the order lifecycle of the shop",
    vocabulary = {
      { term = "basket", meaning = "items chosen but not yet paid for" },
      { term = "settled", meaning = "an order whose payment has cleared" },
    },
    actions = {
      order_total = { description = "sum the line prices",
        input_schema = { type = "object", properties = { lines = { type = "array" } } },
        body = "local t = 0 for _, l in ipairs(args.lines or {}) do t = t + l end return tostring(t)" },
      order_state = { description = "the state of an order",
        body = "return args.paid and 'settled' or 'basket'" },
    },
    verifiers = {
      total_positive = { description = "a total must be positive",
        body = "local n = tonumber(args.total) if n and n > 0 then return 'ok' end "
          .. "return 'total must be positive, got ' .. tostring(args.total)" },
    },
    skills = {
      checkout = { description = "take a basket to a settled order",
        instructions = "Total the basket with order_total, then check it.",
        uses = { "order_total" }, verify = "total_positive" },
    },
  }
end

local function call(tool, args)
  local d = tools.registry[tool]
  if not d then return nil end
  return tools.run(tool, args)
end

-- ===== a bad part installs nothing ==========================================
do
  local cases = {
    { function(m) m.name = "Orders!" end, "name" },
    { function(m) m.skills.checkout.uses = { "refund" } end, "does not define" },
    { function(m) m.skills.checkout.verify = "order_total" end, "verifiers" },
    { function(m) m.actions.order_total.body = "return (" end, "order_total" },
    { function(m) m.vocabulary[2] = { term = "x" } end, "vocabulary[2]" },
  }
  for _, c in ipairs(cases) do
    local m = manifest(); c[1](m)
    local r, why = DP.install(m, { project = "shop" })
    ok(r == nil and tostring(why):find(c[2], 1, true), "refused: " .. c[2] .. " (" .. tostring(why) .. ")")
  end
  eq(skills.load("orders_checkout"), nil, "no skill was written")
  eq(bog.store.mem_get("basket (orders)", "shop"), nil, "no memory was written")
  eq(#DP.list("shop"), 0, "no pack is listed")
  local r, why = DP.install(manifest(), { project = "global" })
  ok(r == nil and why:find("project", 1, true), "a pack needs a project, not global")
end

-- ===== install ============================================================
do
  local r = assert(DP.install(manifest(), { project = "shop" }))
  eq(r.project, "shop", "installed into the project")
  eq(#r.skills, 2, "the carrier and one skill")
  eq(r.terms, 2, "two vocabulary terms")
  eq(r.replaced, false, "first install")
  local total = DP.tool_name("orders", "order_total")
  local check = DP.tool_name("orders", "total_positive")
  eq(call(total, { lines = { 3, 4 } }), "7", "the action runs as a tool")
  eq(call(check, { total = "7" }), "ok", "the verifier passes a good total")
  ok(tostring(call(check, { total = "0" })):find("must be positive", 1, true), "and names what is wrong")

  local sk = skills.load("orders_checkout")
  ok(sk ~= nil, "the skill exists")
  local instr, allow = skills.resolve({ "orders_checkout" })
  ok(allow and allow[total] and allow[check], "granting the skill grants its action and verifier")
  ok(instr:find("total_positive", 1, true), "its instructions carry the verifier nudge")
  ok(instr:find("items chosen but not yet paid for", 1, true), "and the domain's vocabulary")

  eq((bog.store.mem_get("basket (orders)", "shop") or {}).body, "items chosen but not yet paid for",
     "a term is a memory in the project")
  local function listed(project, name)
    P.switch(project)
    for _, s in ipairs(skills.list()) do if s.name == name then return true end end
    return false
  end
  ok(listed("shop", "orders_checkout"), "the project lists the skill")
  ok(not listed("blog", "orders_checkout"), "another project does not")
  local other = bog.store.mem_get("basket (orders)", "blog")
  ok(other == nil, "nor sees the vocabulary")
  P.switch("global")
  eq(DP.list("shop")[1].name, "orders", "the pack is listed for its project")
end

-- ===== a verifier is a code check on a unit run ============================
-- A stored skill cannot hold a verify function, so the pack's verifier tool
-- runs in code on the unit's answer: a bad answer fails the run with the
-- verifier's reason, a good one passes, and the model is told it runs.
do
  local m = {
    name = "pricing",
    verifiers = {
      quotes_a_price = { description = "the answer must quote a price",
        body = "if tostring(args.output):match('%$%d+') then return 'ok' end "
          .. "return 'no price quoted in: ' .. tostring(args.output)" },
    },
    skills = { quote = { instructions = "Quote a price for the task.", verify = "quotes_a_price" } },
  }
  assert(DP.install(m, { project = "shop" }))
  local sn = DP.skill_name("pricing", "quote")
  local sk = skills.load(sn)
  eq(type(sk.verify) == "table" and sk.verify.code, true, "the stored skill marks its verify as a code check")

  local node, any = skills.unit({ sn }, function() return "it comes to $12" end)
  ok(any, "a unit of the skill has a lifecycle to run")
  local out = node:result({ task = "price a mug" })
  eq(out.status, "success", "an answer the verifier accepts passes")
  ok(out.verification and out.verification.ok, "and is marked verified")

  node = skills.unit({ sn }, function() return "it is quite cheap" end)
  out = node:result({ task = "price a mug" })
  eq(out.status, "failed", "an answer the verifier rejects fails the unit")
  ok(tostring(out.error):find("no price quoted in: it is quite cheap", 1, true),
     "with the verifier's reason: " .. tostring(out.error))

  local instr = skills.resolve({ sn })
  ok(instr:find("also runs in code", 1, true), "the model is told the check runs in code")

  eq(skills.tool_verdict("ok"), true, "ok passes")
  eq(skills.tool_verdict({ ok = true }), true, "{ ok = true } passes")
  eq((skills.tool_verdict("total must be positive")), false, "any other text fails")
  eq(skills.tool_verdict("checked 3 rules\nVERDICT: PASS (0 errors)"), true, "a VERDICT: PASS line passes")
  local vok, vwhy = skills.tool_verdict("line 4: banned word\nVERDICT: ISSUE -- 1 banned word\n")
  eq(vok, false, "a VERDICT: ISSUE line fails")
  eq(vwhy, "VERDICT: ISSUE -- 1 banned word", "and the line is the reason")
  eq((skills.tool_verdict("VERDICT: PASS\nVERDICT: ISSUE -- later")), false, "the last verdict decides")
  eq((skills.tool_verdict("VERDICT: unsure")), false, "an unknown verdict is not a pass")
  eq((skills.tool_verdict("the draft says VERDICT: PASS")), false, "a quoted verdict is not one")
  eq((skills.tool_verdict("Tool error: cannot read\nVERDICT: PASS")), false, "a checker that failed to run never passes")
  assert(DP.uninstall("pricing", { project = "shop" }))
end

-- ===== reinstall replaces ===================================================
do
  local m = manifest()
  m.actions.order_state = nil
  local r = assert(DP.install(m, { project = "shop" }))
  ok(r.replaced, "a second install replaces")
  eq(tools.registry[DP.tool_name("orders", "order_state")], nil, "a dropped action's tool is gone")
  ok(tools.registry[DP.tool_name("orders", "order_total")] ~= nil, "a kept one stays")
end

-- ===== export, share, uninstall ============================================
do
  local m = assert(DP.export("orders", { project = "shop" }))
  local r = assert(DP.install(json.decode(json.encode(m)), { project = "blog" }))
  eq(r.project, "blog", "the exported manifest installs in a second project")
  local keys = skills.project_keys()["orders_checkout"] or {}
  table.sort(keys)
  eq(table.concat(keys, ","), "blog,shop", "both projects key the shared skill")
  assert(DP.uninstall("orders", { project = "shop" }))
  ok(skills.load("orders_checkout") ~= nil, "uninstalling from one project keeps the other's skill")
  eq(table.concat(skills.project_keys()["orders_checkout"] or {}, ","), "blog", "keyed to the remaining project")
  eq(bog.store.mem_get("basket (orders)", "shop"), nil, "the uninstalled project's vocabulary is gone")
  eq(call(DP.tool_name("orders", "order_total"), { lines = { 1 } }), "1", "the other project's tools still run")
  assert(DP.uninstall("orders", { project = "blog" }))
  eq(skills.load("orders_checkout"), nil, "the last uninstall removes the skill")
  eq(tools.registry[DP.tool_name("orders", "order_total")], nil, "and its tools")
end

-- ===== a skill the pack did not create is not taken over ===================
do
  assert(skills.save("orders_checkout", { description = "mine", instructions = "hands off" }, nil, "db"))
  local r, why = DP.install(manifest(), { project = "shop" })
  ok(r == nil and why:find("already exists", 1, true), "an existing skill is not overwritten")
  eq((skills.load("orders_checkout").instructions:gsub("%s+$", "")), "hands off", "and is untouched")
  bog.store.kv_del("skill:orders_checkout"); skills._dbcache["orders_checkout"] = nil
end

-- ===== the bootstrap skill offers the install ==============================
do
  tools.materialize_skill("domain_modeling", true)
  local tname = "skill__domain_modeling__domain_pack"
  ok(tools.registry[tname] ~= nil, "domain_modeling provides the domain_pack tool")
  P.switch("shop")
  local out = tools.run(tname, { action = "install", manifest = manifest() })
  ok(tostring(out):find("Installed domain-pack 'orders' in project shop", 1, true), "install through the tool: " .. tostring(out))
  ok(tostring(tools.run(tname, { action = "list" })):find("orders: 2 skills", 1, true), "list through the tool")
  ok(tostring(tools.run(tname, { action = "install", manifest = { name = "x", skills = { s = {} } } })):find("Tool error", 1, true),
     "a bad manifest is a tool error")
  P.switch("global")
end

io.write(string.format("domainpack: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
