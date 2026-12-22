-- resultshape.lua -- the keys and types of the tool results a failed program
-- received, never the values (BBONE-128).
--
-- A program that crashes on a tool result most often guessed its shape wrong:
-- it read `r.items` where the tool answered `r.results`, or indexed an array
-- whose elements differ. Showing it the data would leak values into a reply
-- that may be logged anywhere, so a failed run carries the shape instead, as
-- TypeScript-like text:
--
--   read_issues x3: { id: number; labels: Array<{ name: string }>; body?: string | null }
--
-- An array shows the union of its elements' shapes, and a key some of the
-- merged objects lack is optional, since mixed elements are where programs
-- trip. An object keyed by data (ids, paths, emails, tokens) shows as
-- Record<string, V>: its keys are values, so they are not shown.
--
-- Bounds, so a failure reply stays small whatever the program received:
-- objects nest MAX_DEPTH levels before showing {…}, one object shows
-- KEYS_SHOWN keys and counts the rest, and every shape of one failure fits in
-- MAX_BYTES (the largest is shrunk a level at a time, then the earliest are
-- dropped and counted as unsketched).
local json = require("json")
local M = {}

M.MAX_DEPTH = 6
M.KEYS_SHOWN = 16
M.KEYS_TRACKED = 256
M.FIELD_NAME_MAX = 40
M.MAP_MIN_UNIFORM_KEYS = 12
M.MAX_BYTES = 4096
-- What one run keeps to sketch from, newest first (see M.recorder).
M.RESULTS_KEPT = 64
M.RESULTS_MAX_BYTES = 4 * 1024 * 1024

local function union() return { prims = {} } end

local function is_array(t)
  if t == json.array then return true end
  if getmetatable(t) ~= nil then return false end
  local n = #t
  if n == 0 then return false end
  local count = 0
  for _ in pairs(t) do
    count = count + 1
    if count > n then return false end
  end
  return true
end

local function field_like(k)
  return type(k) == "string" and #k <= M.FIELD_NAME_MAX and k:match("^[%a_$][%w_$%-]*$") ~= nil
end

-- An object whose keys are data: any key that does not read as a field name,
-- too many keys to be a fixed record, or a dozen-plus keys whose values are
-- all objects (or all arrays), the way a collection keyed by id looks.
local function map_like(t)
  local n, objs, arrs = 0, 0, 0
  for k, v in pairs(t) do
    n = n + 1
    if not field_like(k) or n > M.KEYS_TRACKED then return true end
    if type(v) == "table" and v ~= json.null then
      if is_array(v) then arrs = arrs + 1 else objs = objs + 1 end
    end
  end
  return n >= M.MAP_MIN_UNIFORM_KEYS and (objs == n or arrs == n)
end

local add
-- Merge value `v` into union `u`.
add = function(u, v)
  if v == nil or v == json.null then u.prims.null = true; return end
  local tv = type(v)
  if tv ~= "table" then
    u.prims[(tv == "number" or tv == "boolean") and tv or "string"] = true
    return
  end
  if is_array(v) then
    u.arr = u.arr or union()
    for i = 1, #v do add(u.arr, v[i]) end
    return
  end
  if next(v) == nil then u.empty = true; return end
  if map_like(v) then
    u.rec = u.rec or union()
    for _, x in pairs(v) do add(u.rec, x) end
    return
  end
  local o = u.obj
  if not o then o = { fields = {}, order = {}, count = 0 }; u.obj = o end
  o.count = o.count + 1
  -- First-seen key order, sorted within one object so a reply is stable.
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local f = o.fields[k]
    if not f then
      f = { u = union(), n = 0 }
      o.fields[k] = f
      o.order[#o.order + 1] = k
    end
    f.n = f.n + 1
    add(f.u, v[k])
  end
end

local PRIM_ORDER = { "string", "number", "boolean", "null" }

local render
render = function(u, depth)
  local parts = {}
  for _, p in ipairs(PRIM_ORDER) do if u.prims[p] then parts[#parts + 1] = p end end
  if u.obj then
    if depth <= 0 then
      parts[#parts + 1] = "{…}"
    else
      local o, fs = u.obj, {}
      for i, k in ipairs(o.order) do
        if i > M.KEYS_SHOWN then break end
        local f = o.fields[k]
        fs[#fs + 1] = k .. (f.n < o.count and "?" or "") .. ": " .. render(f.u, depth - 1)
      end
      if #o.order > M.KEYS_SHOWN then fs[#fs + 1] = "…" .. (#o.order - M.KEYS_SHOWN) .. " more" end
      parts[#parts + 1] = "{ " .. table.concat(fs, "; ") .. " }"
    end
  end
  if u.empty and not u.obj then parts[#parts + 1] = "{}" end
  if u.rec then
    parts[#parts + 1] = depth <= 0 and "{…}" or ("Record<string, " .. render(u.rec, depth - 1) .. ">")
  end
  if u.arr then
    local inner = render(u.arr, depth)
    parts[#parts + 1] = inner == "never" and "[]" or ("Array<" .. inner .. ">")
  end
  if #parts == 0 then return "never" end
  return table.concat(parts, " | ")
end

-- The shape of one decoded value, as text.
function M.shape(v, depth)
  local u = union()
  add(u, v)
  return render(u, depth or M.MAX_DEPTH)
end

-- The shape of one tool result as the program saw it: tools.call hands back
-- text, so JSON text is shaped as what json.decode gives, a failure by its
-- kind (a kind is not a value), and anything else is a string.
local function result_value(text)
  if type(text) ~= "string" then return nil, "string" end
  if text:sub(1, 11) == "Tool error:" then
    local kind = text:match("^Tool error:%s*%[([%w_%.%-]+)%]")
    return nil, "Tool error [" .. (kind or "runtime_error") .. "]"
  end
  local head = text:match("^%s*(.)")
  if head == "{" or head == "[" then
    local ok, v = pcall(json.decode, text)
    if ok and type(v) == "table" then return v end
  end
  return nil, "string"
end

-- received: { { tool = name, text = string }, ... } in call order.
-- unread: results received earlier that were not kept.
-- -> { shapes = { { tool, calls, shape }, ... }, unsketched = n }
function M.sketch(received, unread)
  local drafts = {}
  for _, r in ipairs(received or {}) do
    local v, fixed = result_value(r.text)
    local d = { tool = tostring(r.tool), calls = 1, value = v, fixed = fixed, depth = M.MAX_DEPTH }
    d.shape = fixed or M.shape(v, d.depth)
    local same
    for _, o in ipairs(drafts) do
      if o.tool == d.tool and o.shape == d.shape then same = o; break end
    end
    if same then same.calls = same.calls + 1 else drafts[#drafts + 1] = d end
  end
  local function bytes(d) return #d.tool + #d.shape + 16 end
  local function total()
    local n = 0
    for _, d in ipairs(drafts) do n = n + bytes(d) end
    return n
  end
  local unsketched = tonumber(unread) or 0
  -- Shrink the largest shape a level at a time, then drop the earliest.
  while #drafts > 0 and total() > M.MAX_BYTES do
    local largest
    for _, d in ipairs(drafts) do
      if not d.fixed and d.depth > 0 and (not largest or bytes(d) > bytes(largest)) then largest = d end
    end
    if largest then
      largest.depth = largest.depth - 1
      largest.shape = M.shape(largest.value, largest.depth)
    else
      unsketched = unsketched + table.remove(drafts, 1).calls
    end
  end
  local shapes = {}
  for _, d in ipairs(drafts) do shapes[#shapes + 1] = { tool = d.tool, calls = d.calls, shape = d.shape } end
  return { shapes = shapes, unsketched = unsketched }
end

-- A bounded log of the results one run received: the newest RESULTS_KEPT,
-- within RESULTS_MAX_BYTES. -> rec with rec:add(tool, text) and rec:sketch().
function M.recorder()
  local rec = { list = {}, bytes = 0, unread = 0 }
  function rec:add(tool, text)
    if type(text) ~= "string" then text = tostring(text) end
    if #text > M.RESULTS_MAX_BYTES then self.unread = self.unread + 1; return end
    self.list[#self.list + 1] = { tool = tool, text = text }
    self.bytes = self.bytes + #text
    while #self.list > M.RESULTS_KEPT or self.bytes > M.RESULTS_MAX_BYTES do
      local old = table.remove(self.list, 1)
      self.bytes = self.bytes - #old.text
      self.unread = self.unread + 1
    end
  end
  function rec:empty() return #self.list == 0 and self.unread == 0 end
  function rec:sketch() return M.sketch(self.list, self.unread) end
  return rec
end

return M
