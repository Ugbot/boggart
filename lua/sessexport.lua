-- sessexport.lua -- a session's transcript out to Markdown or JSON (BBENCH-30).
--
-- Two ways in, one code path: `/export [md|json] [path]` in the REPL exports
-- the open session, and `boggart sessions export [id] [--format md|json]
-- [--out path]` exports a stored one from a shell. `boggart models export`
-- is the model catalog and is not this.
--
-- The transcript is Anthropic blocks (lua/transcript.lua), so that is what the
-- JSON carries: a reader that knows the Messages API knows the format, and
-- from_json() gives back the messages a resume would load. Markdown is for
-- people: each user message, each reply, and one `» <tool> <input>` line per
-- tool call with its result in a fence under it. Thinking is left out of the
-- Markdown; it is the model's scratch, not the conversation.
--
-- Images are written as references, not bytes: base64 in an export makes a
-- share-sized file into megabytes. The reference is the same sha256 marker
-- lua/images.lua resolves, `[image sha256=<hex> image/png 1234 bytes]`, so an
-- image this machine stored can be found again. `images = "inline"` keeps the
-- raw blocks for a lossless JSON copy.
local json = require("json")

local M = {}

M.FORMAT = "boggart.session"
M.VERSION = 1
M.RESULT_MAX = 4000 -- bytes of one tool result shown in Markdown

-- ---- images ----------------------------------------------------------------

local function sha256(s)
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return nil
end

-- (block) -> { sha256, media_type, bytes } for a base64 image block. The sha
-- is of the decoded bytes, the key images.lua stores them under.
local function image_ref(b)
  local src = type(b.source) == "table" and b.source or {}
  if src.type ~= "base64" or type(src.data) ~= "string" then
    return { media_type = src.media_type, sha256 = src.sha256, bytes = src.bytes }
  end
  local okd, raw = pcall(function() return require("b64").decode(src.data) end)
  raw = okd and raw or nil
  return { media_type = src.media_type, bytes = raw and #raw or nil, sha256 = raw and sha256(raw) or nil }
end

local function image_marker(b)
  local r = image_ref(b)
  local parts = { "[image" }
  if r.sha256 then parts[#parts + 1] = "sha256=" .. r.sha256 end
  parts[#parts + 1] = tostring(r.media_type or "image")
  if r.bytes then parts[#parts + 1] = r.bytes .. " bytes" end
  return table.concat(parts, " ") .. "]"
end

-- A copy of a content list with every base64 image (tool results included)
-- swapped for a reference block. The originals are left alone: the export
-- must not change the live session.
local function deref_blocks(content)
  if type(content) ~= "table" then return content end
  local out = {}
  for i, b in ipairs(content) do
    if type(b) == "table" and b.type == "image" then
      local r = image_ref(b)
      out[i] = { type = "image", source = { type = "reference", media_type = r.media_type,
                                            sha256 = r.sha256, bytes = r.bytes } }
    elseif type(b) == "table" and b.type == "tool_result" and type(b.content) == "table" then
      local c = {}
      for k, v in pairs(b) do c[k] = v end
      c.content = deref_blocks(b.content)
      out[i] = c
    else
      out[i] = b
    end
  end
  return out
end

-- ---- JSON ------------------------------------------------------------------

local function meta(sess)
  return { id = sess.id, title = sess.title, model = sess.model, project = sess.project,
           created = sess.created, updated = sess.updated }
end

-- json(sess, opts) -> text. opts.images = "inline" keeps image bytes.
function M.json(sess, opts)
  opts = opts or {}
  local msgs = {}
  for i, m in ipairs(sess.messages or {}) do
    if opts.images == "inline" then msgs[i] = m
    else
      local c = {}
      for k, v in pairs(m) do c[k] = v end
      c.content = deref_blocks(m.content)
      msgs[i] = c
    end
  end
  return json.encode({
    format = M.FORMAT, version = M.VERSION,
    exported = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    session = meta(sess),
    messages = #msgs > 0 and msgs or json.array,
  })
end

-- from_json(text) -> { id, title, model, project, messages } | nil, why
function M.from_json(text)
  local ok, t = pcall(json.decode, text or "")
  if not ok or type(t) ~= "table" then return nil, "not JSON" end
  if t.format ~= M.FORMAT then return nil, "not a boggart session export" end
  if type(t.messages) ~= "table" then return nil, "no messages" end
  local s = {}
  for k, v in pairs(type(t.session) == "table" and t.session or {}) do s[k] = v end
  s.messages = t.messages
  return s
end

-- ---- Markdown --------------------------------------------------------------

-- A fence longer than any backtick run in s, so a result holding ``` cannot
-- close it early.
local function fence(s)
  local longest = 2
  for run in s:gmatch("`+") do if #run > longest then longest = #run end end
  return string.rep("`", longest + 1)
end

local function fenced(s)
  local f = fence(s)
  return f .. "\n" .. s .. (s:sub(-1) == "\n" and "" or "\n") .. f .. "\n"
end

local function one_line(s, max)
  s = tostring(s or ""):gsub("%s+", " ")
  if #s > max then s = s:sub(1, max - 3) .. "..." end
  return s
end

local function result_text(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if type(b) == "table" then
      if b.type == "text" then parts[#parts + 1] = tostring(b.text or "")
      elseif b.type == "image" then parts[#parts + 1] = image_marker(b) end
    end
  end
  return table.concat(parts, "\n")
end

-- The tool's input as one short line: a lone string argument (a command, a
-- path) bare, anything else as compact JSON.
local function input_line(input)
  if type(input) ~= "table" then return "" end
  local n, only = 0, nil
  for _, v in pairs(input) do n = n + 1; only = v end
  if n == 0 then return "" end
  if n == 1 and type(only) == "string" then return one_line(only, 200) end
  local ok, s = pcall(json.encode, input)
  return ok and one_line(s, 200) or ""
end

local function render_result(out, b)
  local body = result_text(b.content)
  if #body > M.RESULT_MAX then
    body = body:sub(1, M.RESULT_MAX) .. "\n... (" .. (#body - M.RESULT_MAX) .. " more bytes)"
  end
  if b.is_error then out[#out + 1] = "error:\n\n" end
  if body ~= "" then out[#out + 1] = fenced(body) .. "\n" end
end

-- markdown(sess) -> text
function M.markdown(sess)
  local out = {}
  out[#out + 1] = "# " .. one_line(sess.title ~= "" and sess.title or "Session " .. tostring(sess.id or ""), 200) .. "\n\n"
  local m = meta(sess)
  for _, k in ipairs({ "id", "model", "project" }) do
    if m[k] ~= nil and m[k] ~= "" then out[#out + 1] = string.format("- %s: %s\n", k, tostring(m[k])) end
  end
  out[#out + 1] = "- exported: " .. os.date("!%Y-%m-%dT%H:%M:%SZ") .. "\n"

  -- A tool result arrives in the next user message; it is shown under its
  -- call, so a user message that carries only results gets no heading.
  local last_role
  for _, msg in ipairs(sess.messages or {}) do
    local role = msg.role
    local blocks = type(msg.content) == "string" and { { type = "text", text = msg.content } }
      or (type(msg.content) == "table" and msg.content or {})
    local seen = false
    for _, b in ipairs(blocks) do
      if type(b) ~= "table" then goto continue end
      if b.type == "tool_result" then
        render_result(out, b)
      elseif b.type == "thinking" or b.type == "redacted_thinking" then
        -- left out on purpose (see the header)
      elseif (b.type == "text" and tostring(b.text or ""):match("%S")) or b.type == "image" or b.type == "tool_use" then
        if not seen and role ~= last_role then
          out[#out + 1] = "\n## " .. (role == "assistant" and "Assistant" or "User") .. "\n\n"
          last_role = role
        end
        seen = true
        if b.type == "text" then
          out[#out + 1] = tostring(b.text):gsub("%s+$", "") .. "\n\n"
        elseif b.type == "image" then
          out[#out + 1] = image_marker(b) .. "\n\n"
        else
          local args = input_line(b.input)
          out[#out + 1] = "» " .. tostring(b.name or "tool") .. (args ~= "" and (" " .. args) or "") .. "\n\n"
        end
      end
      ::continue::
    end
  end
  return (table.concat(out):gsub("\n\n\n+", "\n\n"))
end

-- ---- writing ---------------------------------------------------------------

function M.render(sess, fmt, opts)
  if fmt == "json" then return M.json(sess, opts) end
  if fmt == "md" or fmt == "markdown" or fmt == nil then return M.markdown(sess) end
  return nil, "unknown format " .. tostring(fmt) .. " (md or json)"
end

local function write_file(path, text)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  f:write(text); f:close()
  return true
end

-- load(id) -> session | nil. What a resume would see: the session log when it
-- is ahead of the stored blob.
function M.load(id)
  local s = bog.store.sess_load(id)
  if not s then return nil end
  if bog.sessionlog and bog.sessionlog.for_resume then
    local okr, msgs = pcall(bog.sessionlog.for_resume, s.id, s.messages)
    if okr and type(msgs) == "table" then s.messages = msgs end
  end
  return s
end

-- /export [md|json] [path] on the open session -> message line
function M.command(rest, sess)
  if not (sess and sess.messages) or #sess.messages == 0 then return "nothing to export." end
  local fmt, path
  for w in tostring(rest or ""):gmatch("%S+") do
    if not fmt and (w == "md" or w == "markdown" or w == "json") then fmt = w
    elseif not path then path = w
    else return "usage: /export [md|json] [path]" end
  end
  fmt = (fmt == "markdown") and "md" or (fmt or "md")
  path = path or string.format("session-%s.%s", tostring(sess.id or "export"), fmt)
  local text, why = M.render(sess, fmt)
  if not text then return "export: " .. why end
  local ok, err = write_file(path, text)
  if not ok then return "export: cannot write " .. path .. ": " .. tostring(err) end
  return string.format("exported %d message%s to %s", #sess.messages, #sess.messages == 1 and "" or "s", path)
end

local USAGE = [[usage: boggart sessions [list]
       boggart sessions export [id] [--format md|json] [--out path] [--images inline]

  list      the 20 most recent sessions: id, when it was last used, title
  export    one session as Markdown or JSON, to stdout or the --out file; with
            no id the most recent one. --images inline puts its images in too]]

-- `boggart sessions ...` -> out, exit code (0, 1 on an error, 2 on usage)
function M.cli(args)
  args = args or {}
  local verb = args[1] or "list"
  if verb == "help" or verb == "-h" or verb == "--help" then return USAGE, 0 end
  if verb == "list" or verb == "ls" then
    local rows = bog.store.sess_list(20)
    local lines = {}
    for _, s in ipairs(rows) do
      lines[#lines + 1] = string.format("%5d  %s  %s", s.id, os.date("%Y-%m-%d %H:%M", s.updated or 0), s.title or "")
    end
    return #lines > 0 and table.concat(lines, "\n") or "no sessions", 0
  end
  if verb ~= "export" then return USAGE, 2 end
  local id, fmt, out, images
  local i = 2
  while args[i] do
    local a = args[i]
    if a == "--format" or a == "-f" then i = i + 1; fmt = args[i]
    elseif a == "--out" or a == "-o" then i = i + 1; out = args[i]
    elseif a == "--images" then i = i + 1; images = args[i]
    elseif a == "--json" then fmt = "json"
    elseif a == "--md" then fmt = "md"
    elseif not id and tonumber(a) then id = tonumber(a)
    else return USAGE, 2 end
    i = i + 1
  end
  if not id then
    -- bare: the most recent session, what `--resume` would open
    local recent = bog.store.sess_list(1)
    id = recent and recent[1] and recent[1].id
    if not id then return "sessions: no sessions yet", 1 end
  end
  local sess = M.load(id)
  if not sess then return "sessions: no such session: " .. tostring(id), 1 end
  local text, why = M.render(sess, fmt or "md", { images = images })
  if not text then return "sessions: " .. why, 2 end
  if not out then return text, 0 end
  local ok, err = write_file(out, text)
  if not ok then return "sessions: cannot write " .. out .. ": " .. tostring(err), 1 end
  return string.format("exported session %s (%d messages) to %s", tostring(id), #sess.messages, out), 0
end

return M
