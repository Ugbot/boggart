-- testrun -- Boggart's build and test runner (docs/testrun.md).
--
-- Built so far: the child environment (testrun.env) and the manifest:
--
--   local testrun = require("testrun")
--   local m, err, kind = testrun.load("/repo")        -- /repo/boggart.tests.lua
--   local p, perr = testrun.plan(m, { profile = "quick" })
--   for _, s in ipairs(p.suites) do ... end           -- ordered, with argv/trust
--
-- Loading runs the manifest as data only: see testrun.dsl and testrun.load.
local load = require("testrun.load")
local dsl = require("testrun.dsl")
local plan = require("testrun.plan")

local M = {}

M.MANIFEST = load.MANIFEST
M.LIMITS = load.LIMITS

-- Load <root>/boggart.tests.lua. Returns the manifest or nil, err, kind.
function M.load(root, opts) return load.file(root, opts) end

-- Load a manifest from source text (opts.root names the project root).
function M.load_source(src, opts) return load.source(src, opts) end

-- Resolve a loaded manifest for a host, cell and profile.
function M.plan(m, opts) return plan.make(m, opts) end

-- Canonical encoding of a plan (what plan_digest hashes).
M.encode = plan.encode

-- Substitute the fixed tokens (${root}, ${run.home}, ${run.tmp}, ${run.out},
-- ${cell.os}, ${cell.tier}, $TEST_REPORT) in a string. Evaluates nothing.
M.expand = dsl.expand

return M
