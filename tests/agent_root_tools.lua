-- tests/agent_root_tools.lua -- the file and search tools work in the calling
-- agent's root.
--
-- Two agents run in one process, each with a working directory of its own
-- (thread rec.workdir). Each writes x.txt and searches; the writes land in,
-- and the searches read, its own tree and not the process's directory, whose
-- index code_search would otherwise answer from.
--
-- Fully offline: model calls go through a scripted transport.
-- Run: boggart --eval tests/agent_root_tools.lua
local uv = require("uv")
local F = dofile("tests/agent_root_fixture.lua")("agent_root_tools")
local ck, write, read = F.ck, F.write, F.read

for _, n in ipairs({ "A", "B", "P" }) do
  sys.mkdir_p(F[n] .. "/src")
  write(F[n] .. "/src/" .. n .. ".lua", "local function needle_fn() return '" .. n .. "' end\n")
  write(F[n] .. "/src/words.txt", "alpha " .. n .. "\nbeta " .. n .. "\n")
end
uv.chdir(F.P)
bog.store.code_reindex({})     -- the process's index exists and has the needle

local function calls(n)
  return { { "write", { path = "x.txt", content = "from " .. n .. "\n" } }, { "bash", { command = "pwd -P" } },
    { "code_search", { query = "needle_fn" } }, { "symbol_search", { query = "needle_fn" } },
    { "find_references", { symbol = "needle_fn" } }, { "find_references", { symbol = "needle_fn", path = "src" } },
    { "code_search", { query = "beta alpha" } } }
end
local out = F.run({ A = calls("A"), B = calls("B") })

for n, other in pairs({ A = "B", B = "A" }) do
  local r = out[n]
  ck(#r == 7, n .. " got every result (" .. #r .. ")")
  ck(read(F[n] .. "/x.txt") == "from " .. n .. "\n", n .. "'s x.txt is in its root")
  ck(r[2]:find(F[n], 1, true), "pwd in " .. n .. " prints " .. n .. ": " .. r[2])
  for i, what in pairs({ [3] = "code_search", [4] = "symbol_search", [5] = "find_references",
      [6] = "find_references with a relative path" }) do
    ck(r[i]:find(F[n] .. "/src/" .. n .. ".lua", 1, true), n .. "'s " .. what .. " finds its own file: " .. r[i])
    ck(not r[i]:find(other .. ".lua", 1, true) and not r[i]:find("P.lua", 1, true), n .. "'s " .. what .. " finds nobody else's")
  end
  ck(r[7]:find(F[n] .. "/src/words.txt", 1, true), n .. "'s code_search ranks files by words when no line has the phrase: " .. r[7])
end
ck(sys.stat(F.P .. "/x.txt") == nil, "the process's directory has no x.txt")

-- no root set: code_search answers for the process's directory, as before
local d = bog.tools.run("code_search", { query = "needle_fn" })
ck(d:find("P.lua", 1, true) and not d:find("A.lua", 1, true), "with no agent root code_search is the process's directory: " .. d)

F.finish()
