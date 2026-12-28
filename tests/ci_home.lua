-- ci_home.lua -- the CI workflow Boggart ships (examples/ci/boggart.yml,
-- BTEAM-15) stays true: both jobs run a `boggart` command its own argument
-- parser accepts, on the events they claim, from an ephemeral data directory
-- whose state comes from and goes to an artifact. A workflow with an option
-- that does not exist fails the same check.
-- Run: boggart --eval tests/ci_home.lua (from the source root)
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end

local PARSERS = { review = require("prreview").parse, build = require("build").parse }

-- The commands in a workflow's text: every line whose first word is
-- `boggart`, with or without a `run:` before it. -> { {verb, args} }
local function commands(text)
  local out = {}
  for line in text:gmatch("[^\n]+") do
    local cmd = line:match("^%s*run:%s*boggart%s+(.*)$") or line:match("^%s*boggart%s+(.*)$")
    if cmd then
      local words = {}
      -- "$X" is one value a run supplies; a number stands in for it
      for w in cmd:gsub('"%$[%u_]+"', "7"):gmatch("%S+") do words[#words + 1] = w end
      out[#out + 1] = { verb = table.remove(words, 1), args = words, line = cmd }
    end
  end
  return out
end

-- check(text) -> why a command in it is not one this Boggart has, or nil
local function check(text)
  local cmds = commands(text)
  if #cmds == 0 then return "no boggart command" end
  for _, c in ipairs(cmds) do
    local parse = PARSERS[c.verb]
    if not parse then return "boggart " .. tostring(c.verb) .. " is not review or build" end
    local o, err = parse(c.args)
    if not o then return c.line .. ": " .. tostring(err) end
    if not (o.pr or o.issue) then return c.line .. ": names no PR or issue" end
    if c.verb == "build" and not o.verify then return c.line .. ": no --verify" end
  end
end

local f = assert(io.open("examples/ci/boggart.yml", "r"))
local text = f:read("a"); f:close()
ck(not text:find("\t", 1, true), "no tabs: YAML refuses them")
local why = check(text)
ck(why == nil, "every boggart command parses: " .. tostring(why))
ck(tostring(check((text:gsub("%-%-no%-watch", "--no-wait")))):find("--no-wait", 1, true),
  "an option that does not exist is caught")

-- the two jobs, each from its header to the next
local jobs = assert(text:match("\njobs:\n(.*)$"), "a jobs: section") .. "  end:\n"
local review, build = jobs:match("^  review:\n(.-\n)  build:\n(.-\n)  end:\n$")
if ck(review and build, "a review job and a build job") then
  ck(text:find("\n  pull_request:\n", 1, true) and review:find("github.event_name == 'pull_request'", 1, true),
    "review runs on pull requests")
  ck(text:find("\n  issues:\n    types: [labeled]\n", 1, true) and build:find("label.name == 'boggart-build'", 1, true),
    "build runs on a labelled issue")
  for name, job in pairs({ review = review, build = build }) do
    local cs = commands(job)
    ck(#cs == 1 and cs[1].verb == name, name .. ": runs boggart " .. name .. " once")
    local dir = name .. "s"
    ck(job:find("sha256sum -c", 1, true), name .. ": the downloaded binary is checked")
    ck(job:find('gh run download --name "boggart-' .. name .. '-$NUMBER" --dir "$BOGGART_HOME/' .. dir .. '"', 1, true),
      name .. ": restores its artifact into <data dir>/" .. dir)
    ck(job:find("name: boggart-" .. name .. "-${{", 1, true)
      and job:find("path: ${{ runner.temp }}/boggart-home/" .. dir .. "/", 1, true), name .. ": uploads the same directory")
    ck(job:find("if: always()", 1, true), name .. ": also when the run failed")
  end
end
-- where the verbs write is where the workflow looks
local src = require("util").read_file
ck(src("lua/prreview.lua"):find('"%s/reviews/%s-pr%d-%s.json"', 1, true), "review writes under <data dir>/reviews")
ck(src("lua/build.lua"):find('data_dir() .. "/builds/"', 1, true), "build writes under <data dir>/builds")

if fails > 0 then io.write("FAIL ci_home: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("ci_home: " .. count .. " checks passed")
