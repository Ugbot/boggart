local common = require "core.common"

local syntax = {}
syntax.items = {}

local plain_text_syntax = { patterns = {}, symbols = {} }


function syntax.add(t)
  table.insert(syntax.items, t)
end


local function find(string, field)
  for i = #syntax.items, 1, -1 do
    local t = syntax.items[i]
    if common.match_pattern(string, t[field] or {}) then
      return t
    end
  end
end

function syntax.get(filename, header)
  -- header is optional: the agent panel asks only by filename ("code.lua").
  -- Walking headers with nil used to crash match_pattern on the first
  -- unmatched language, which took the whole window down on first paint.
  return find(filename or "", "files")
      or (header and find(header, "headers"))
      or plain_text_syntax
end


-- A fenced code block's info string ("lua", "Python", "c++") -> the filename
-- syntax.get should be asked for, or nil when it names nothing. Shared by the
-- transcript renderer and the markdown editor syntax, so a block highlights as
-- the same language in both places.
local FENCE_EXT = {
  lua = "lua", c = "c", h = "h", cpp = "cpp", cc = "cpp", ["c++"] = "cpp",
  py = "py", python = "py", js = "js", javascript = "js", jsx = "js",
  ts = "js", json = "json", sh = "sh", bash = "sh", zsh = "sh", shell = "sh",
  html = "html", xml = "xml", css = "css", md = "md", markdown = "md",
}

function syntax.fence_file(lang)
  if not lang or lang == "" then return nil end
  local ext = FENCE_EXT[lang:lower()] or lang:lower():match("^%w+$")
  return ext and ("code." .. ext) or nil
end


return syntax
