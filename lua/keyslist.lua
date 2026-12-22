-- keyslist.lua -- `boggart keys list`: every bound command with its keys, for
-- the studio and the bmux cTUI (docs/keybindings.md, BMUX-216).
--
-- The bmux map is computed here: its defaults are a table in bmux/palette.lua
-- and the user's changes are files, so the listing is exactly what a new cTUI
-- would bind. The studio's map is not: its bindings are made by sixty-odd
-- modules and plugins as they load, which needs the GUI. So the studio writes
-- its live keymap to a snapshot file when it starts and on
-- core:reload-keybindings, and this lists that snapshot, saying when it was
-- taken. A listing that guessed from source text would drift the first time a
-- plugin built a binding in code.
local M = {}

local json = require("json")

local function home()
  local h = os.getenv("BOGGART_HOME")
  if not h or h == "" then h = (os.getenv("HOME") or ".") .. "/.boggart" end
  return h
end

function M.snapshot_path()
  return home() .. "/studio/keymap.json"
end

-- snapshot(keymap) -> the table write_snapshot stores: stroke -> commands,
-- in the order the keymap tries them. Copied so a later rebind cannot alter it.
function M.snapshot(keymap)
  local map = {}
  for stroke, cmds in pairs(keymap.map or {}) do
    if type(cmds) == "table" and #cmds > 0 then
      local copy = {}
      for i, c in ipairs(cmds) do copy[i] = tostring(c) end
      map[stroke] = copy
    end
  end
  return { version = 1, taken_at = os.time(), map = map }
end

-- write_snapshot(keymap, path) -> ok, err. Written to a temporary name and
-- renamed, so a `keys list` running at the same moment reads the old file or
-- the new one, never half of one.
function M.write_snapshot(keymap, path)
  path = path or M.snapshot_path()
  local dir = path:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then
    local okuv, uv = pcall(require, "uv")
    if okuv then uv.fs_mkdir(dir, 448) end
  end
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  f:write(json.encode(M.snapshot(keymap)))
  f:close()
  local ok, rerr = os.rename(tmp, path)
  if not ok then return nil, rerr end
  return true
end

-- read_snapshot(path) -> snapshot | nil, why
function M.read_snapshot(path)
  path = path or M.snapshot_path()
  local f = io.open(path, "rb")
  if not f then return nil, "missing" end
  local text = f:read("a") or ""
  f:close()
  local ok, t = pcall(json.decode, text)
  if not ok or type(t) ~= "table" or type(t.map) ~= "table" then
    return nil, path .. " does not parse"
  end
  return t
end

-- studio_rows(snapshot) -> { {command=, keys={...}} } sorted by command. A
-- command bound to several strokes lists each; a stroke that tries several
-- commands appears under each of them.
function M.studio_rows(snap)
  local by = {}
  for stroke, cmds in pairs(snap and snap.map or {}) do
    for _, c in ipairs(cmds) do
      by[c] = by[c] or {}
      by[c][#by[c] + 1] = stroke
    end
  end
  local rows = {}
  for c, keys in pairs(by) do
    table.sort(keys)
    rows[#rows + 1] = { command = c, keys = keys }
  end
  table.sort(rows, function(a, b) return a.command < b.command end)
  return rows
end

-- bmux_rows(keys_path, keyfile_path) -> rows, problems. Every action, bound or
-- not, so an action the user unbound still shows (with no key) and can be
-- found to bind again.
function M.bmux_rows(keys_path, keyfile_path)
  local P = require("bmux.palette")
  local map, problems = P.load_all(keys_path, nil, keyfile_path)
  local keys = {}
  for k, id in pairs(map) do
    keys[id] = keys[id] or {}
    keys[id][#keys[id] + 1] = k
  end
  local rows = {}
  for _, a in ipairs(P.ACTIONS) do
    local ks = keys[a.id] or {}
    table.sort(ks)
    rows[#rows + 1] = { command = a.id, keys = ks, text = a.text }
  end
  return rows, problems
end

local USAGE = [[usage: boggart keys list [--json] [--studio|--bmux]
  every bound command with its keys: the studio (from the keymap the studio
  recorded when it last started or reloaded its bindings) and the bmux cTUI
  (Ctrl-B, then the key). docs/keybindings.md]]

-- main(args, opts) -> text, exit code. opts (tests) may name the files:
-- snapshot, keys_path, keyfile_path.
function M.main(args, opts)
  opts = opts or {}
  args = args or {}
  local verb, want_json, only = nil, false, nil
  for _, a in ipairs(args) do
    if a == "--json" then want_json = true
    elseif a == "--studio" then only = "studio"
    elseif a == "--bmux" then only = "bmux"
    elseif a == "--help" or a == "-h" then return USAGE, 0
    elseif not verb and a:sub(1, 1) ~= "-" then verb = a
    else return "keys: unknown argument " .. a .. "\n" .. USAGE, 2 end
  end
  verb = verb or "list"
  if verb ~= "list" then return "keys: unknown command " .. verb .. "\n" .. USAGE, 2 end

  local snap_path = opts.snapshot or M.snapshot_path()
  local snap, why = M.read_snapshot(snap_path)
  local studio = snap and M.studio_rows(snap) or {}
  local bmux, problems = M.bmux_rows(opts.keys_path, opts.keyfile_path)

  if want_json then
    local out = {}
    if only ~= "bmux" then
      out.studio = { rows = studio, taken_at = snap and snap.taken_at or nil,
        note = not snap and (why == "missing" and "no snapshot: start the studio once" or why) or nil }
    end
    if only ~= "studio" then out.bmux = { rows = bmux, problems = problems } end
    return json.encode(out), 0
  end

  local L = {}
  local function width(rows)
    local w = 0
    for _, r in ipairs(rows) do if #r.command > w then w = #r.command end end
    return math.min(w, 44)
  end
  if only ~= "bmux" then
    if snap then
      L[#L + 1] = string.format("studio (recorded %s, when the studio last started or reloaded its bindings)",
        os.date("%Y-%m-%d %H:%M", tonumber(snap.taken_at) or 0))
      local w = width(studio)
      for _, r in ipairs(studio) do
        L[#L + 1] = string.format("  %-" .. w .. "s  %s", r.command, table.concat(r.keys, ", "))
      end
    else
      L[#L + 1] = "studio: " .. (why == "missing"
        and "no keymap recorded yet; start the studio once and run this again"
        or why)
    end
  end
  if only ~= "studio" then
    if #L > 0 then L[#L + 1] = "" end
    L[#L + 1] = "bmux cTUI (Ctrl-B, then the key)"
    local w = width(bmux)
    for _, r in ipairs(bmux) do
      L[#L + 1] = string.format("  %-" .. w .. "s  %-4s %s", r.command,
        #r.keys > 0 and table.concat(r.keys, " ") or "-", r.text or "")
    end
    for _, p in ipairs(problems or {}) do L[#L + 1] = "  problem: " .. p end
  end
  return table.concat(L, "\n"), 0
end

return M
