-- toolresult.lua -- a tool's string result as a typed value (BBONE-127).
--
-- Tools answer with a string, and a failure is a string that starts
-- "Tool error: [kind] message" (the model-facing form, lua/prompt.lua). That
-- string stays the wire text: models, transcripts and older MCP clients read
-- it. What a program needs is the type behind it, so this parses the string
-- once, here, rather than every caller matching the prefix itself:
--
--   parse(text)        -> { ok = true, text, value? }
--                       | { ok = false, kind, message, status, text }
--   mcp(text, data)    -> an MCP CallToolResult: the same text in content[1],
--                         isError, and structuredContent -- the decoded JSON
--                         object (or { text = ... }) on success, and
--                         { kind, message, status, data } on failure.
--   complete(result)   -> a CallToolResult built elsewhere, given the
--                         structuredContent its text implies when it has none.
local json = require("json")
local M = {}

M.PREFIX = "Tool error:"

-- The kind a failure without a [kind] tag gets: the tool said it failed and
-- no more, which is what runtime_error means to the model.
M.UNTAGGED = "runtime_error"

-- An HTTP-style status per kind, so a caller can branch on one number (retry
-- on 5xx, fix the call on 4xx) without knowing every kind. Several kinds have
-- older short spellings still in use; they map the same way.
M.STATUS = {
  validation_error = 400, validation = 400, invalid = 400,
  permission_error = 403, denied = 403,
  tool_not_found = 404, not_found = 404,
  resource_limit = 413, result_too_large = 413,
  conflict = 409,
  quota_overrun = 429,
  runtime_error = 500, runtime = 500,
  host_capability_error = 503, capability_error = 503, capability = 503,
  timeout = 504, deadline = 504,
}
M.DEFAULT_STATUS = 500

local function status_of(kind) return M.STATUS[kind] or M.DEFAULT_STATUS end

-- The kind for an HTTP status (or a serve error code) an inner call answered,
-- for a tool that passes a server's refusal on.
local BY_STATUS = { [400] = "validation_error", [401] = "permission_error", [403] = "permission_error",
                    [404] = "not_found", [409] = "conflict", [413] = "resource_limit",
                    [429] = "quota_overrun", [504] = "timeout" }
local BY_CODE = { bad_request = "validation_error", stale_request = "conflict",
                  not_found = "not_found", forbidden = "permission_error", unauthorized = "permission_error" }
function M.kind_for(status)
  local n = tonumber(status)
  if n then
    return BY_STATUS[n] or (n >= 500 and "host_capability_error") or (n >= 400 and "validation_error")
      or M.UNTAGGED
  end
  return BY_CODE[status] or (M.STATUS[status] and status) or M.UNTAGGED
end

function M.is_error(text)
  return type(text) == "string" and text:sub(1, #M.PREFIX) == M.PREFIX
end

-- A JSON object or array in the text, decoded; nil for anything else. Only
-- text that starts like JSON is tried, so a large plain read costs nothing.
local function decode_json(text)
  local head = text:match("^%s*(.)")
  if head ~= "{" and head ~= "[" then return nil end
  local ok, v = pcall(json.decode, text)
  if ok and type(v) == "table" then return v end
end

function M.parse(text)
  if type(text) ~= "string" then text = tostring(text) end
  if not M.is_error(text) then
    return { ok = true, text = text, value = decode_json(text) }
  end
  local rest = text:sub(#M.PREFIX + 1):gsub("^%s+", "")
  local kind, message = rest:match("^%[([%w_%.%-]+)%]%s*(.*)$")
  if not kind then kind, message = M.UNTAGGED, rest end
  return { ok = false, kind = kind, message = message, status = status_of(kind), text = text }
end

-- Build the "Tool error: [kind] message" text from parts, the inverse of parse.
function M.error_text(kind, message)
  return M.PREFIX .. " [" .. tostring(kind or M.UNTAGGED) .. "] " .. tostring(message or "")
end

local function structured(r, data)
  if not r.ok then
    return { kind = r.kind, message = r.message, status = r.status, data = data or json.null }
  end
  local v = r.value
  -- structuredContent is an object; an array answer is carried under result.
  if type(v) == "table" then
    if r.text:match("^%s*%[") then return { result = next(v) == nil and json.array or v } end
    return v
  end
  return { text = r.text }
end

function M.mcp(text, data)
  if type(text) ~= "string" then text = tostring(text) end
  local r = M.parse(text)
  return { content = { { type = "text", text = text } },
           structuredContent = structured(r, data), isError = not r.ok }
end

function M.complete(res, data)
  if type(res) ~= "table" or res.structuredContent ~= nil then return res end
  local first = type(res.content) == "table" and res.content[1]
  local text = type(first) == "table" and first.type == "text" and first.text
  if type(text) ~= "string" then return res end
  local r = M.parse(text)
  -- isError is the producer's word; a "Tool error:" text with isError unset
  -- is still a failure, and an error with untyped text is a runtime_error.
  if res.isError and r.ok then
    r = { ok = false, kind = M.UNTAGGED, message = text, status = status_of(M.UNTAGGED), text = text }
  end
  res.structuredContent = structured(r, data)
  res.isError = not r.ok
  return res
end

return M
