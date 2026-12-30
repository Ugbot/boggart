-- story/cli.lua -- `boggart story ...`: the story layer from a shell or a git hook.
--
--   boggart story                                  the books (what /story shows)
--   boggart story chapters [book]                  the chapter navigator
--   boggart story <noun> <action> key=value ...    any `story` tool call, e.g.
--       boggart story book init path=.
--       boggart story style check n=7 book=novel
--       boggart story kb search query="red door"     (the optional shared KB: docs/story-kb.md)
--
-- Run from an agent's shell (the bash tool marks it), a write is a proposal and
-- proposal accept/reject is refused: only a person is the author.
--
-- Exit status is 1 when the answer is an error (a style check that finds
-- issues is NOT an error; grep its VERDICT line).
local M = {}

M.USAGE = [[
usage: boggart story                                    the books
       boggart story chapters [BOOK]                    the chapters
       boggart story NOUN ACTION [name=value ...]       any call the agent's story tool takes:
           boggart story book init path=.
           boggart story style check n=7 book=novel
           boggart story kb search query="red door"
       boggart story help                               every view, as /story has them

Exit 1 when the answer is an error. A style check that finds something is not
one: read its VERDICT line. (docs/story-model.md)]]

-- -> text, exit code
function M.run(args)
  args = args or {}
  if args[1] == "-h" or args[1] == "--help" then return M.USAGE, 0 end
  local parts = {}
  for _, w in ipairs(args) do
    local k, v = w:match("^([%w_]+)=(.*)$")
    if k and v:find("%s") then parts[#parts + 1] = k .. '="' .. v .. '"' else parts[#parts + 1] = w end
  end
  local width = tonumber(os.getenv("COLUMNS")) or 100
  -- A person at a shell is the author; the same command from an agent's shell
  -- is a proposal for the author to decide (BSWARM-66).
  local sv = require("story.view")
  local out = sv.command(table.concat(parts, " "), width, { author = not sv.agent_invoked() })
  return out, (out:find("^Error:") or out:find("^story: ")) and 1 or 0
end

return M
