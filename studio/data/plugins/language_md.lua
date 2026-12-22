local syntax = require "core.syntax"

-- A fence's body is tokenized as the language its info string names (the
-- tokenizer's subsyntax). The close is anchored to the start of a line so a
-- "```" inside the code -- in a string, say -- does not end the block early.
local function fence_language(open)
  return syntax.fence_file(open:match("^```%s*([%w_+#%-]+)"))
end

syntax.add {
  files = { "%.md$", "%.markdown$" },
  patterns = {
    { pattern = "\\.",                    type = "normal"   },
    { pattern = { "<!%-%-", "%-%->" },    type = "comment"  },
    { pattern = { "```%s*[%w_+#%-]+[^\n]*\n", "^%s*```" }, type = "string",
      syntax = fence_language },
    { pattern = { "```", "```" },         type = "string"   },
    { pattern = { "``", "``", "\\" },     type = "string"   },
    { pattern = { "`", "`", "\\" },       type = "string"   },
    { pattern = { "~~", "~~", "\\" },     type = "keyword2" },
    { pattern = "%-%-%-+",                type = "comment" },
    { pattern = "%*%s+",                  type = "operator" },
    { pattern = { "%*", "[%*\n]", "\\" }, type = "operator" },
    { pattern = { "%_", "[%_\n]", "\\" }, type = "keyword2" },
    { pattern = "#.-\n",                  type = "keyword"  },
    { pattern = "!?%[.-%]%(.-%)",         type = "function" },
    { pattern = "https?://%S+",           type = "function" },
  },
  symbols = { },
}
