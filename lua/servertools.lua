-- servertools.lua -- Anthropic's server-side web search (`/websearch anthropic`).
--
-- With the anthropic provider the search runs on the model's own servers: the
-- request carries the server tool definition instead of boggart's web_search,
-- and the reply carries `server_tool_use` and `web_search_tool_result` blocks
-- beside the text. Nothing runs here. Those blocks stay in the transcript
-- exactly as they came (results carry `encrypted_content` the server needs back
-- to cite them), and this module says how to send, show and translate them.
--
-- Pure functions over blocks, with no other module required, so the wire
-- builders in lua/api.lua can use it without a load cycle.
local M = {}

-- The basic tool version, not the dynamic-filtering one (web_search_20260318):
-- that one runs code in a server container whose id has to be carried from
-- reply to reply, and the basic one has no state and works on every Claude
-- model that has web search.
M.SEARCH_TYPE = "web_search_20250305"
M.MAX_USES = 5

-- The tool definition sent in place of boggart's own web_search.
function M.search_tool()
  return { type = M.SEARCH_TYPE, name = "web_search", max_uses = M.MAX_USES }
end

-- Is `b` a block the server produced for a server tool (a call or a result)?
-- A client tool_result is not one.
function M.is_server_block(b)
  if type(b) ~= "table" or type(b.type) ~= "string" then return false end
  if b.type == "server_tool_use" then return true end
  return b.type ~= "tool_result" and b.type:match("_tool_result$") ~= nil
end

-- A server call as one line: "[web_search: query]".
local function call_line(b)
  local input = type(b.input) == "table" and b.input or {}
  local hint = input.query or input.url
  return "[" .. tostring(b.name or "server tool") .. (hint and (": " .. tostring(hint)) or "") .. "]"
end

-- A result block as lines of text. A search's content is a list of results;
-- an error is a single object with an error_code, not a list.
local function result_lines(b)
  local c = b.content
  if type(c) == "table" and c.error_code then
    return { "[" .. b.type .. ": error " .. tostring(c.error_code) .. "]" }
  end
  if type(c) ~= "table" then return { "[" .. b.type .. "]" } end
  local lines = {}
  for _, r in ipairs(c) do
    if type(r) == "table" and r.url then
      local age = r.page_age and ("  (" .. tostring(r.page_age) .. ")") or ""
      lines[#lines + 1] = string.format("%d. %s\n   %s%s", #lines + 1,
        tostring(r.title or r.url), tostring(r.url), age)
    end
  end
  if #lines == 0 then return { "[web search: no results]" } end
  table.insert(lines, 1, string.format("[web search: %d result%s]", #lines, #lines == 1 and "" or "s"))
  return lines
end

-- What a front end shows for a server block, as it streams in.
function M.render(b)
  if not M.is_server_block(b) then return nil end
  if b.type == "server_tool_use" then return "\n" .. call_line(b) .. "\n" end
  return table.concat(result_lines(b), "\n") .. "\n"
end

-- The same block as plain text, for a request that cannot carry it: another
-- wire, a non-Claude model, or a request without the server tool (the API
-- accepts these blocks only beside the tool that made them). The model keeps
-- what was found, as text.
function M.as_text(b)
  if b.type == "server_tool_use" then return call_line(b) end
  return table.concat(result_lines(b), "\n")
end

-- Replace the server blocks in each message with text blocks. Messages with
-- none are returned as they are (the same tables).
function M.flatten(messages)
  local out = {}
  for i, m in ipairs(messages or {}) do
    local has = false
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do if M.is_server_block(b) then has = true; break end end
    end
    if not has then
      out[i] = m
    else
      local mm = {}
      for k, v in pairs(m) do mm[k] = v end
      mm.content = {}
      for _, b in ipairs(m.content) do
        if M.is_server_block(b) then
          mm.content[#mm.content + 1] = { type = "text", text = M.as_text(b) }
        else
          mm.content[#mm.content + 1] = b
        end
      end
      out[i] = mm
    end
  end
  return out
end

return M
