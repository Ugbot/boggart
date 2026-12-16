-- testrun -- Boggart's build and test runner (docs/testrun.md).
--
-- Built so far: the child environment (testrun.env), the manifest, running
-- a plan hermetically (testrun.sched) and reading each suite's result through
-- its adapter (testrun.adapters: exit, ctest, pytest, tap):
--
--   local testrun = require("testrun")
--   local m, err, kind = testrun.load("/repo")        -- /repo/boggart.tests.lua
--   local p, perr = testrun.plan(m, { profile = "quick" })
--   for _, s in ipairs(p.suites) do ... end           -- ordered, with argv/trust
--   local res = testrun.run(p, { jobs = 4 })          -- per-step status, trust, tests, logs
--
-- Loading runs the manifest as data only: see testrun.dsl and testrun.load.
local load = require("testrun.load")
local dsl = require("testrun.dsl")
local plan = require("testrun.plan")
local sched = require("testrun.sched")
local adapters = require("testrun.adapters")

local M = {}

M.MANIFEST = load.MANIFEST
M.LIMITS = load.LIMITS

-- Load <root>/boggart.tests.lua. Returns the manifest or nil, err, kind.
function M.load(root, opts) return load.file(root, opts) end

-- Load a manifest from source text (opts.root names the project root).
function M.load_source(src, opts) return load.source(src, opts) end

-- Resolve a loaded manifest for a host, cell and profile.
function M.plan(m, opts) return plan.make(m, opts) end

-- Run a plan: builds, then suites, each in its own run dir with an environment
-- built from scratch, a size-class timeout and spooled output (testrun.sched).
function M.run(p, opts) return sched.run(p, opts) end

-- Size classes in seconds, and the timeout a step gets under a multiplier.
M.SIZES = sched.SIZES
M.timeout_for = sched.timeout_for

-- The adapter registry and trust levels (testrun.adapters).
M.adapters = adapters

-- Canonical encoding of a plan (what plan_digest hashes).
M.encode = plan.encode

-- Substitute the fixed tokens (${root}, ${run.home}, ${run.tmp}, ${run.out},
-- ${cell.os}, ${cell.tier}, $TEST_REPORT) in a string. Evaluates nothing.
M.expand = dsl.expand

return M
