-- Writes the termbench scenario corpora to files, so a harness outside Lua
-- (tools/ghostty/bench_parse.py) times exactly the bytes termbench times.
-- Usage: boggart --eval tools/termbench/dump_corpus.lua -- DIR [BYTES]
local source = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local tools = assert(source:match("^(.*)/termbench/[^/]+$"))
package.path = tools .. "/?.lua;" .. package.path
local scenarios = require "termbench.scenarios"
local args = boggart.args or {}
local dir = assert(args[1], "usage: dump_corpus.lua DIR [BYTES]")
for _, case in ipairs(scenarios.generate(tonumber(args[2] or "1048576"))) do
  local f = assert(io.open(dir .. "/" .. case.name .. ".bin", "wb"))
  f:write(case.data); f:close()
  print(case.name .. " " .. #case.data)
end
