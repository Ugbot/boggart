-- toolrevisions.lua -- earlier versions of the tools the agent wrote (BBONE-110).
--
-- define_tool overwrites <tools dir>/<name>.lua. Before this, a tool that the
-- agent "improved" into something broken had no way back: the working body was
-- gone. Now the file being replaced is first copied to
-- <tools dir>/.revisions/<name>/<seq>-<hash>.lua, so the Library can list the
-- versions, roll back to one, export one, and test what is live.
--
-- A revision is keyed by the hash of its file: saving the same body twice keeps
-- one copy, and a revision file is never rewritten once made. The sequence
-- number only orders them, because mtime is a second wide and a tool redefined
-- twice in a second is ordinary. load_scope only reads *.lua directly inside
-- the tools dir, so a dot-directory beside them is never loaded as a tool.
local M = {}

local util = require("util")
local function hash(s) return require("workflow").hash(s) end

function M.dir(tooldir, name) return tooldir .. "/.revisions/" .. name end

-- Newest first. `current` marks the revision whose bytes the live file holds.
function M.list(tooldir, name)
  local dir, out = M.dir(tooldir, name), {}
  if sys.stat(dir) ~= "dir" then return out end
  local live = util.read_file(tooldir .. "/" .. name .. ".lua")
  local live_hash = live and hash(live)
  for _, f in ipairs(sys.listdir(dir) or {}) do
    local seq, h = f:match("^(%d+)%-(%x+)%.lua$")
    if seq then
      local path = dir .. "/" .. f
      local _, mtime = sys.stat(path)
      out[#out + 1] = { id = h, seq = tonumber(seq), path = path, time = mtime,
        current = live_hash ~= nil and live_hash:sub(1, #h) == h }
    end
  end
  table.sort(out, function(a, b) return a.seq > b.seq end)
  return out
end

-- Copy the live file into the revision store. Returns the revision, or nil when
-- there is nothing on disk to keep.
function M.archive(tooldir, name)
  local live = util.read_file(tooldir .. "/" .. name .. ".lua")
  if not live then return nil end
  local h = hash(live):sub(1, 12)
  local existing = M.list(tooldir, name)
  for _, r in ipairs(existing) do if r.id == h then return r end end
  local dir = M.dir(tooldir, name)
  sys.mkdir_p(dir)
  local seq = (existing[1] and existing[1].seq or 0) + 1
  local path = string.format("%s/%06d-%s.lua", dir, seq, h)
  local ok, err = util.write_file(path, live)
  if not ok then return nil, err end
  return { id = h, seq = seq, path = path }
end

-- Make revision `id` the live file. The file it replaces is archived first, so
-- a rollback is itself undoable. The caller reloads the tool registry.
function M.restore(tooldir, name, id)
  local target
  for _, r in ipairs(M.list(tooldir, name)) do if r.id == id then target = r end end
  if not target then return nil, "no revision " .. tostring(id) .. " of " .. name end
  local body = util.read_file(target.path)
  if not body then return nil, "could not read " .. target.path end
  -- Compile before replacing: a revision that no longer loads must not take
  -- the place of one that does.
  local chunk, cerr = load(body, "@" .. target.path, "t", {})
  if not chunk then return nil, cerr end
  local okd, def = pcall(chunk)
  if not okd or type(def) ~= "table" or type(def.body) ~= "string" then
    return nil, "revision " .. id .. " is not a tool file"
  end
  local okb, berr = pcall(bog.tools.build_def, name, def.description or name, def.input_schema, def.body)
  if not okb then return nil, tostring(berr) end
  local _, aerr = M.archive(tooldir, name)
  if aerr then return nil, aerr end
  local ok, werr = util.write_file(tooldir .. "/" .. name .. ".lua", body)
  if not ok then return nil, werr end
  return target
end

-- The same data file define_tool writes, so an export drops into any tools
-- directory (or ~/.boggart/lua/tools) and loads through the one sandboxed path.
function M.export_text(name, def)
  return bog.tools.render_tool_file(name, def.description or name,
    def.input_schema or { type = "object", properties = {} }, def.body, def.cpu)
end

function M.export(name, def, dir)
  dir = dir or (bog.userdir .. "/exports")
  sys.mkdir_p(dir)
  local path = dir .. "/" .. name .. ".lua"
  local text = M.export_text(name, def)
  local ok, err = util.write_file(path, text)
  if not ok then return nil, err end
  return path, text
end

-- Arguments a test run can use without asking: each property's `default`, or
-- its first `examples` entry. A tool whose required inputs have neither is run
-- with what there is, and its own validation error is the useful answer.
function M.sample_args(schema)
  local args = {}
  for k, p in pairs(type(schema) == "table" and schema.properties or {}) do
    if type(p) == "table" then
      if p.default ~= nil then args[k] = p.default
      elseif type(p.examples) == "table" and p.examples[1] ~= nil then args[k] = p.examples[1] end
    end
  end
  return args
end

-- Run the live tool once through the normal invocation path (so permissions,
-- hooks and usage stats apply as for any call). Returns ok, text, ms.
function M.test(name, args)
  local t0 = require("uv").hrtime()
  local okr, out = pcall(bog.tools.run, name, args or {})
  local ms = (require("uv").hrtime() - t0) / 1e6
  if not okr then return false, tostring(out), ms end
  local text = type(out) == "string" and out or require("json").encode(out)
  local failed = type(out) == "string" and out:match("^Tool error:") ~= nil
  return not failed, text, ms
end

return M
