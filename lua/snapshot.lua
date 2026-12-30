-- snapshot.lua -- the git-free checkpoint backend, and the choice between it
-- and git (docs/workspace.md §3).
--
-- In a git work tree, checkpoints are hidden refs written by the C `git`
-- capability (src/lgit.c). A folder with no repo -- a non-coder's ~/Contracts,
-- a scratch directory -- got nothing: every checkpoint tool said "not a git
-- work tree" and per-turn undo silently did not happen. This is the same
-- guarantee without git: a checkpoint is a manifest of path -> content hash,
-- the contents kept content-addressed in boggart's data directory, so
-- checkpoint / restore / diff / history work in any project.
--
-- Layout, per root (keyed by a hash of its canonical path):
--   <data>/snapshots/<key>/ROOT                 the root, for people and doctor
--   <data>/snapshots/<key>/objects/ab/<sha256>  file contents and manifests
--   <data>/snapshots/<key>/refs/boggart/...     one file per ref, holding an id
-- Refs use the git backend's names (refs/boggart/checkpoints/<label>,
-- refs/boggart/sessions/<sid>/turn-<n>), so the tools and their output read
-- the same whichever backend a root uses.
--
-- The whole tree is snapshotted, not only the files a turn touched: a turn
-- can change files through a shell command the journal never sees, and an
-- undo that missed those would be a lie. It stays cheap because a file whose
-- size and mtime match the previous snapshot is not re-read (unless its mtime
-- is not strictly older than that snapshot, the "racy" case where a same-second
-- edit would otherwise be missed), and identical contents are stored once.
local M = {}

M.MAX_FILES = 20000                 -- a tree bigger than this is refused, not cut short
M.MAX_FILE_BYTES = 16 * 1024 * 1024 -- larger files are left out, and left alone by restore
M.MAX_TOTAL_BYTES = 512 * 1024 * 1024
-- Directories that are someone else's store or a rebuildable cache.
M.SKIP_DIRS = { [".git"] = true, [".hg"] = true, [".svn"] = true, ["node_modules"] = true }

local function sha256(s) return require("hash_c").sha256(s) end
local function json() return require("json") end

local function read_file(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

-- Write through a temp file and rename, so a reader (another boggart on the
-- same root) never sees half an object or half a ref.
local function write_atomic(path, s)
  local tmp = path .. ".tmp-" .. tostring(sys.pid and sys.pid() or 0) .. "-" .. tostring(math.random(1 << 30))
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  local okw, werr = f:write(s)
  f:close()
  if not okw then os.remove(tmp); return nil, werr end
  local okr, rerr = os.rename(tmp, path)
  if not okr then os.remove(tmp); return nil, rerr end
  return true
end

local function canon(p)
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and proj.canon then return proj.canon(p) end
  return p
end

local function data_dir()
  if bog and bog.userdir then return bog.userdir end
  local okp, p = pcall(sys.paths)
  return okp and type(p) == "table" and p.data or nil
end

-- A root that is the filesystem root or the home directory is refused: a
-- per-turn snapshot of all of $HOME is not an undo point, it is a disk-filler.
local function unsafe_root(root)
  if root == "/" then return "refusing to snapshot the filesystem root" end
  local home = sys.home and sys.home()
  if home and home ~= "" and home ~= "." and canon(home) == root then
    return "refusing to snapshot the home directory; run boggart in a project folder"
  end
  return nil
end

-- backend(cwd) -> "git" | "files" | nil, why
-- git when the C capability is there and cwd is in a work tree (its refs live
-- in the repo and git already knows what to ignore); the file store otherwise.
function M.backend(cwd)
  cwd = cwd or "."
  if type(_G.git) == "table" and type(_G.git.is_repo) == "function" then
    local ok, is = pcall(_G.git.is_repo, cwd)
    if ok and is then return "git" end
  end
  if not (sys and sys.listdir and sys.lstat) then return nil, "no filesystem capability" end
  local okh = pcall(require, "hash_c")
  if not okh then return nil, "no hash capability" end
  local root = canon(cwd)
  if not root then return nil, "cannot resolve " .. tostring(cwd) end
  local why = unsafe_root(root)
  if why then return nil, why end
  if not data_dir() then return nil, "no data directory" end
  return "files"
end

-- The store directory for a root, created 0700 (it holds copies of the files).
local function store_for(cwd, create)
  local root = canon(cwd or ".")
  if not root then return nil, "cannot resolve " .. tostring(cwd) end
  local why = unsafe_root(root)
  if why then return nil, why end
  local data = data_dir()
  if not data then return nil, "no data directory" end
  local dir = data .. "/snapshots/" .. sha256(root):sub(1, 16)
  if create then
    local ok, err = sys.mkdir_p(dir .. "/objects")
    if not ok then return nil, "cannot create " .. dir .. ": " .. tostring(err) end
    if sys.chmod then pcall(sys.chmod, data .. "/snapshots", 448) end
    if sys.stat(dir .. "/ROOT") ~= "file" then write_atomic(dir .. "/ROOT", root .. "\n") end
  end
  return { dir = dir, root = root, data = canon(data) }
end

-- describe(cwd) -> one line for doctor: which backend this root uses and where.
function M.describe(cwd)
  local b, why = M.backend(cwd)
  if b == "git" then return "git (hidden refs under refs/boggart/ in the repo)" end
  if b == "files" then
    local st = store_for(cwd, false)
    return "files (" .. (st and st.dir or "?") .. ")"
  end
  return "none: " .. tostring(why)
end

local function obj_path(st, id) return st.dir .. "/objects/" .. id:sub(1, 2) .. "/" .. id end

local function put_object(st, id, content)
  local p = obj_path(st, id)
  if sys.stat(p) == "file" then return true end
  local ok, err = sys.mkdir_p(st.dir .. "/objects/" .. id:sub(1, 2))
  if not ok then return nil, err end
  return write_atomic(p, content)
end

local function get_object(st, id) return read_file(obj_path(st, id)) end

-- ---- refs ----------------------------------------------------------------------

local function valid_ref(ref)
  return type(ref) == "string" and ref:match("^refs/boggart/[%w_%-%./]+$") ~= nil
    and not ref:find("%.%.") and not ref:find("//") and not ref:find("/$")
end

local function write_ref(st, ref, id)
  if not valid_ref(ref) then return nil, "invalid ref: " .. tostring(ref) end
  local parent = (st.dir .. "/" .. ref):match("^(.*)/[^/]+$")
  local ok, err = sys.mkdir_p(parent)
  if not ok then return nil, err end
  return write_atomic(st.dir .. "/" .. ref, id .. "\n")
end

local function read_ref(st, ref)
  if not valid_ref(ref) then return nil end
  local s = read_file(st.dir .. "/" .. ref)
  return s and s:match("^(%x+)") or nil
end

local function delete_ref(st, ref)
  if valid_ref(ref) then os.remove(st.dir .. "/" .. ref) end
end

-- Every ref under prefix (a directory name like "refs/boggart/sessions/7/").
local function list_refs(st, prefix)
  prefix = prefix:gsub("/+$", "")
  local out, stack = {}, { prefix }
  while #stack > 0 do
    local rel = table.remove(stack)
    local names = sys.listdir(st.dir .. "/" .. rel)
    for _, n in ipairs(names or {}) do
      if not n:find("%.tmp%-") then
        local r = rel .. "/" .. n
        local k = sys.lstat(st.dir .. "/" .. r)
        if k == "dir" then stack[#stack + 1] = r
        elseif k == "file" then out[#out + 1] = r end
      end
    end
  end
  table.sort(out)
  return out
end

-- ---- manifests -----------------------------------------------------------------

local function load_manifest(st, id)
  if type(id) ~= "string" or not id:match("^%x+$") or #id ~= 64 then return nil end
  local s = get_object(st, id)
  if not s then return nil end
  local ok, m = pcall(json().decode, s)
  if not ok or type(m) ~= "table" or m.version ~= 1 or type(m.files) ~= "table" then return nil end
  m.skipped = type(m.skipped) == "table" and m.skipped or {}
  m.id = id
  return m
end

local LAST = "refs/boggart/LAST" -- the newest snapshot: the stat cache's base

-- walk(st, prev, store) -> files, skipped | nil, err
-- files: rel -> { h, s, m, p }. Symlinks and special files are left out: a
-- link is followed by nobody here, so a restore cannot be steered outside the
-- root through one. With store=false (diff) nothing is written.
local function walk(st, prev, store)
  local files, skipped = {}, {}
  local count, total = 0, 0
  local pf = prev and prev.files or {}
  local ptime = prev and tonumber(prev.time) or 0
  local stack = { "" }
  while #stack > 0 do
    local rel = table.remove(stack)
    local dir = rel == "" and st.root or (st.root .. "/" .. rel)
    local names, err = sys.listdir(dir)
    if not names then
      if rel == "" then return nil, "cannot list " .. dir .. ": " .. tostring(err) end
      names = {}
    end
    for _, n in ipairs(names) do
      local r = rel == "" and n or (rel .. "/" .. n)
      local full = st.root .. "/" .. r
      local k = sys.lstat(full)
      if k == "dir" then
        -- a data directory inside the root would snapshot its own store
        if not M.SKIP_DIRS[n] and full ~= st.data then stack[#stack + 1] = r end
      elseif k == "file" then
        local _, mtime, size, mode = sys.stat(full)
        size, mtime = tonumber(size) or 0, tonumber(mtime) or 0
        if size > M.MAX_FILE_BYTES then
          skipped[r] = true
        else
          count = count + 1
          total = total + size
          if count > M.MAX_FILES then
            return nil, string.format("more than %d files under %s; too big to snapshot", M.MAX_FILES, st.root)
          end
          if total > M.MAX_TOTAL_BYTES then
            return nil, string.format("more than %d MB under %s; too big to snapshot",
              M.MAX_TOTAL_BYTES // (1024 * 1024), st.root)
          end
          local pe = pf[r]
          local h
          if pe and tonumber(pe.s) == size and tonumber(pe.m) == mtime and mtime < ptime then
            h = pe.h
          else
            local content = read_file(full)
            if content then
              h = sha256(content)
              if store then
                local ok, perr = put_object(st, h, content)
                if not ok then return nil, "cannot store " .. r .. ": " .. tostring(perr) end
              end
            end
          end
          if h then files[r] = { h = h, s = size, m = mtime, p = math.tointeger(mode) or 420 } end
        end
      end
    end
  end
  return files, skipped
end

local function same_tree(a, b)
  for p, e in pairs(a.files) do
    local o = b.files[p]
    if not o or o.h ~= e.h or o.p ~= e.p then return false end
  end
  for p in pairs(b.files) do if not a.files[p] then return false end end
  for p in pairs(a.skipped) do if not b.skipped[p] then return false end end
  for p in pairs(b.skipped) do if not a.skipped[p] then return false end end
  return true
end

-- snapshot(st) -> manifest (stored) | nil, err
local function snapshot(st)
  local prev = load_manifest(st, read_ref(st, LAST))
  -- the time is taken before the walk: a file written during it has an mtime
  -- no older than this, so the next walk re-reads it
  local t = os.time()
  local files, skipped = walk(st, prev, true)
  if not files then return nil, skipped end
  local m = { version = 1, root = st.root, time = t, files = files, skipped = skipped }
  local s = json().encode(m)
  local id = sha256(s)
  local ok, err = put_object(st, id, s)
  if not ok then return nil, err end
  write_ref(st, LAST, id)
  m.id = id
  return m
end

-- ---- public operations ---------------------------------------------------------

-- checkpoint(cwd, ref) -> id | nil, err
function M.checkpoint(cwd, ref)
  local st, err = store_for(cwd, true)
  if not st then return nil, err end
  if not valid_ref(ref) then return nil, "invalid ref: " .. tostring(ref) end
  local m, merr = snapshot(st)
  if not m then return nil, merr end
  local ok, werr = write_ref(st, ref, m.id)
  if not ok then return nil, werr end
  return m.id
end

-- resolve(st, what) -> manifest | nil, err. what: an id or a unique prefix of
-- one (7+ hex), a full ref, a ref under refs/boggart/, or a checkpoint label.
local function resolve(st, what)
  if type(what) ~= "string" or what == "" then return nil, "no checkpoint named" end
  -- the last is the label as the checkpoint tool writes it (gittools.sanitize)
  for _, ref in ipairs({ what, "refs/boggart/" .. what, "refs/boggart/checkpoints/" .. what,
      "refs/boggart/checkpoints/" .. what:gsub("[^%w_%-%.]", "_") }) do
    local id = read_ref(st, ref)
    if id then
      local m = load_manifest(st, id)
      if m then return m end
    end
  end
  if what:match("^%x+$") and #what >= 7 then
    what = what:lower()
    if #what == 64 then
      local m = load_manifest(st, what)
      if m then return m end
    else
      local found
      for _, n in ipairs(sys.listdir(st.dir .. "/objects/" .. what:sub(1, 2)) or {}) do
        if n:sub(1, #what) == what and #n == 64 and load_manifest(st, n) then
          if found then return nil, "ambiguous checkpoint id: " .. what end
          found = n
        end
      end
      if found then return load_manifest(st, found) end
    end
  end
  return nil, "no checkpoint " .. what
end

-- Each parent of rel, inside the root, must be a real directory (or absent):
-- a symlinked directory made since the checkpoint must not carry a write out.
local function safe_parent(root, rel)
  local acc = root
  for seg in (rel:match("^(.*)/[^/]+$") or ""):gmatch("[^/]+") do
    acc = acc .. "/" .. seg
    local k = sys.lstat(acc)
    if k == nil then return true end
    if k ~= "dir" then return false end
  end
  return true
end

-- restore(cwd, what) -> { written, removed, safety } | nil, err
-- Puts the files back as they were at the checkpoint: changed and deleted
-- files rewritten, files made since removed. Files too big to snapshot are
-- left alone. The tree as it stood is checkpointed first (refs/boggart/
-- checkpoints/pre-restore-<time>[-<k>]), so a restore is itself undoable.
function M.restore(cwd, what)
  local st, err = store_for(cwd, true)
  if not st then return nil, err end
  local target, terr = resolve(st, what)
  if not target then return nil, terr end
  local cur, cerr = snapshot(st)
  if not cur then return nil, "cannot checkpoint the current tree first: " .. tostring(cerr) end
  -- on a name no earlier restore holds: two in one second are two undo points
  local stamp = "refs/boggart/checkpoints/pre-restore-" .. os.time()
  local safety, k = stamp, 1
  while sys.lstat(st.dir .. "/" .. safety) do k = k + 1; safety = stamp .. "-" .. k end
  local oks, serr = write_ref(st, safety, cur.id)
  if not oks then return nil, "cannot checkpoint the current tree first: " .. tostring(serr) end
  local written, removed, failed = 0, 0, {}
  -- removed first: on a disk that ignores case, a file renamed by case only is
  -- the one about to be written, and removing it after would lose it
  for p in pairs(cur.files) do
    if not target.files[p] and not target.skipped[p] then
      if os.remove(st.root .. "/" .. p) then removed = removed + 1
      else failed[#failed + 1] = p .. " (could not remove)" end
    end
  end
  local paths = {}
  for p in pairs(target.files) do paths[#paths + 1] = p end
  table.sort(paths)
  for _, p in ipairs(paths) do
    local e, c = target.files[p], cur.files[p]
    local full = st.root .. "/" .. p
    if not c or c.h ~= e.h then
      local content = get_object(st, e.h)
      if not content then failed[#failed + 1] = p .. " (contents missing from the store)"
      elseif not safe_parent(st.root, p) then failed[#failed + 1] = p .. " (a parent is not a directory)"
      else
        local parent = full:match("^(.*)/[^/]+$")
        if parent and parent ~= st.root then sys.mkdir_p(parent) end
        local k = sys.lstat(full)
        if k and k ~= "file" then failed[#failed + 1] = p .. " (in the way: a " .. k .. ")"
        else
          local ok, werr = write_atomic(full, content)
          if ok then
            written = written + 1
            if sys.chmod then pcall(sys.chmod, full, math.tointeger(e.p) or 420) end
          else failed[#failed + 1] = p .. " (" .. tostring(werr) .. ")" end
        end
      end
    elseif c.p ~= e.p and sys.chmod then
      pcall(sys.chmod, full, math.tointeger(e.p) or 420)
    end
  end
  if #failed > 0 then
    table.sort(failed)
    return nil, "restore incomplete (the tree before it is " .. safety .. "): " .. table.concat(failed, "; ")
  end
  return { written = written, removed = removed, safety = safety, id = target.id }
end

local function is_binary(s) return s:find("\0", 1, true) ~= nil end

local function file_diff(out, path, old, new)
  local a = old == nil and "/dev/null" or ("a/" .. path)
  local b = new == nil and "/dev/null" or ("b/" .. path)
  out[#out + 1] = "diff " .. "a/" .. path .. " b/" .. path
  if is_binary(old or "") or is_binary(new or "") then
    out[#out + 1] = "Binary files " .. a .. " and " .. b .. " differ"
    return
  end
  out[#out + 1] = "--- " .. a
  out[#out + 1] = "+++ " .. b
  local d = require("diff").compute(old or "", new or "", 3)
  local nctx, lead = 0, 0
  for _, h in ipairs(d.hunk) do if h[1] == " " then nctx = nctx + 1 end end
  for _, h in ipairs(d.hunk) do if h[1] == " " then lead = lead + 1 else break end end
  if d.unchanged then
    -- same lines, different bytes (a trailing newline, say)
    out[#out + 1] = "(contents differ only in line endings or a final newline)"
    return
  end
  local from = d.start_line - lead
  out[#out + 1] = string.format("@@ -%d,%d +%d,%d @@", from, d.removed + nctx, from, d.added + nctx)
  for _, h in ipairs(d.hunk) do out[#out + 1] = h[1] .. h[2] end
end

-- diff(cwd, what) -> text | nil, err. The working tree against a checkpoint;
-- with no checkpoint named, against the newest snapshot of this root.
function M.diff(cwd, what)
  local st, err = store_for(cwd, false)
  if not st then return nil, err end
  local target, terr
  if what == nil or what == "" or what == "HEAD" then
    target = load_manifest(st, read_ref(st, LAST))
    if not target then return nil, "no checkpoints yet in " .. st.root end
  else
    target, terr = resolve(st, what)
    if not target then return nil, terr end
  end
  local files, skipped = walk(st, target, false)
  if not files then return nil, skipped end
  local paths, seen = {}, {}
  for p in pairs(target.files) do paths[#paths + 1] = p; seen[p] = true end
  for p in pairs(files) do if not seen[p] then paths[#paths + 1] = p end end
  table.sort(paths)
  local out = {}
  for _, p in ipairs(paths) do
    local e, c = target.files[p], files[p]
    if not (e and c and e.h == c.h) and not (not c and (skipped[p] or target.skipped[p])) then
      local old = e and get_object(st, e.h) or nil
      local new = c and read_file(st.root .. "/" .. p) or nil
      if e and not old then out[#out + 1] = "diff a/" .. p .. " b/" .. p .. "\n(contents missing from the store)"
      else file_diff(out, p, old, new) end
    end
  end
  return table.concat(out, "\n")
end

-- series_of(ref) -> label, turn, key. Shared with the git backend's history
-- so the two read alike.
function M.series_of(ref)
  local rest = ref:sub(#"refs/boggart/" + 1)
  local sid, n = rest:match("^sessions/([^/]+)/turn%-(%d+)$")
  if sid then return "session " .. sid, tonumber(n), "sessions/" .. sid end
  local tid, tn = rest:match("^([^/]+)/turn%-(%d+)$")
  if tid then return "thread " .. tid, tonumber(tn), tid end
  local label = rest:match("^checkpoints/(.+)$")
  if label then return "checkpoint " .. label, nil, "checkpoints" end
  return rest, nil, rest:match("^(.*)/[^/]*$") or rest
end

local function changed(a, b)
  local out = {}
  for p, e in pairs(b.files) do
    local o = a and a.files[p]
    if not o or o.h ~= e.h then out[#out + 1] = p end
  end
  if a then for p in pairs(a.files) do if not b.files[p] then out[#out + 1] = p end end end
  table.sort(out)
  return out
end

-- history(opts) -> entries | nil, why. The git backend's shape:
-- { ref, sha, time, series, turn, files, more }, newest first. files are what
-- changed against the previous entry of the same series; the oldest of a
-- series is compared with the checkpoint taken just before it, if any.
function M.history(opts)
  opts = opts or {}
  local st, err = store_for(opts.cwd or ".", false)
  if not st then return nil, err end
  local limit = math.tointeger(tonumber(opts.limit) or 20) or 20
  limit = math.max(1, math.min(opts.max or 100, limit))
  local scope = "refs/boggart"
  if opts.session ~= nil and opts.session ~= "" then
    scope = "refs/boggart/sessions/" .. tostring(opts.session):gsub("[^%w_%-%.]", "_")
  end
  local all, cache = {}, {}
  local function man(id)
    if cache[id] == nil then cache[id] = load_manifest(st, id) or false end
    return cache[id] or nil
  end
  for _, ref in ipairs(list_refs(st, scope)) do
    if ref ~= LAST then
      local id = read_ref(st, ref)
      local m = id and man(id)
      if m then
        local series, turn, key = M.series_of(ref)
        all[#all + 1] = { ref = ref, sha = id, time = tonumber(m.time) or 0, series = series,
          turn = turn, key = key }
      end
    end
  end
  table.sort(all, function(a, b)
    if a.time ~= b.time then return a.time > b.time end
    if a.key == b.key and a.turn and b.turn then return a.turn > b.turn end
    return a.ref > b.ref
  end)
  local prev_in = {}
  for i = #all, 1, -1 do
    local e = all[i]
    e.prev = prev_in[e.key] or (all[i + 1] and all[i + 1].sha)
    prev_in[e.key] = e.sha
  end
  local path = opts.path
  if type(path) == "string" then path = path:gsub("^%./", ""):gsub("/+$", "") end
  if path == "" then path = nil end
  local res = {}
  for _, e in ipairs(all) do
    if #res >= limit then break end
    local files = changed(e.prev and man(e.prev) or nil, man(e.sha))
    if path then
      local keep = {}
      for _, f in ipairs(files) do
        if f == path or f:sub(1, #path + 1) == path .. "/" then keep[#keep + 1] = f end
      end
      files = keep
    end
    if not path or #files > 0 then
      local more = 0
      local cap = opts.files or 20
      if #files > cap then
        more = #files - cap
        for i = #files, cap + 1, -1 do files[i] = nil end
      end
      res[#res + 1] = { ref = e.ref, sha = e.sha, time = e.time, series = e.series,
        turn = e.turn, files = files, more = more }
    end
  end
  return res
end

-- checkpoint_session_turn(cwd, sid, keep) -> {n, sha, ref, reused} | nil, why
-- The git backend's rule: a turn that changed nothing points at the previous
-- turn's snapshot, and only the newest `keep` turn refs are kept.
function M.checkpoint_session_turn(cwd, sid, keep)
  if sid == nil then return nil, "no session" end
  local st, err = store_for(cwd, true)
  if not st then return nil, err end
  local prefix = "refs/boggart/sessions/" .. tostring(sid):gsub("[^%w_%-%.]", "_") .. "/"
  local ns = {}
  for _, ref in ipairs(list_refs(st, prefix)) do
    local n = tonumber(ref:match("/turn%-(%d+)$"))
    if n then ns[#ns + 1] = math.tointeger(n) end
  end
  table.sort(ns)
  local last = ns[#ns]
  local n = (last or 0) + 1
  local ref = prefix .. "turn-" .. n
  local m, merr = snapshot(st)
  if not m then return nil, merr end
  local id, reused = m.id, nil
  if last then
    local pm = load_manifest(st, read_ref(st, prefix .. "turn-" .. last))
    if pm and same_tree(pm, m) then id, reused = pm.id, true end
  end
  local ok, werr = write_ref(st, ref, id)
  if not ok then return nil, werr end
  local drop = #ns + 1 - (keep or 200)
  for i = 1, drop do delete_ref(st, prefix .. "turn-" .. ns[i]) end
  return { n = n, sha = id, ref = ref, reused = reused }
end

return M
