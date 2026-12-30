-- threadmove.lua -- move a thread to another serve (BMUX-225).
--
-- A move is three steps, and work is never in only one place until the
-- target has confirmed it holds an equal copy:
--
--   1. export (on the source serve): write a move bundle, a directory under
--      $BOGGART_HOME/moves/ (0700), and remember it on the thread
--      (meta.move_export). The source thread is not changed otherwise and
--      stays usable.
--   2. import (on the target serve, its own home): verify the bundle by hash,
--      fetch its commits into the target's clone, make a managed thread on the
--      same branch, apply the uncommitted edits, give it the transcript, and
--      check that its thread diff hashes the same as the source's did.
--      Anything short of that undoes the import; the source is untouched.
--   3. confirm (on the source serve): given the bundle's hash and the target's
--      diff hash, and only while the source still has the exported diff and
--      transcript, the source is marked `moved` (meta.moved names the target)
--      and refuses prompts from then on. Its worktree and branch stay as they
--      were, as a copy, until the person removes them.
--
-- The bundle is self-contained so that it can be carried between machines
-- (the move client copies it over HTTP, BMUX-315): every file is listed in
-- manifest.json with its sha256 and size, and the manifest's own sha256 is
-- the bundle's identity. Files:
--   manifest.json       format, ids, branch, base, head, merge base, counts
--                       and the hashes of everything below
--   branch.bundle       `git bundle` of the branch's commits past the merge
--                       base (absent when there are none)
--   uncommitted.patch   the worktree against HEAD (tracked and untracked, not
--                       ignored files), `git diff --binary --full-index`
--   transcript.json     the thread's conversation
--   thread.json         the row's portable fields (title, model, provider,
--                       base) and the meta a person set (mode, links, PRs)
-- Nothing else goes in: no serve token, no environment, no keys, no paths of
-- the source's home except the bundle's own.
--
-- "The thread diff" is what the thread's diff views show: the worktree,
-- untracked files included, against merge-base(base_sha, HEAD), staged into a
-- throwaway index (as threadapi's diff summary). Two checkouts with the same
-- commits and the same files give the same text, so its sha256 is the
-- equality the move checks.
--
-- Not carried: per-turn checkpoint refs (the target's turn 0 is the moved
-- state, with the whole transcript), ignored files, the git index's staging
-- (edits arrive unstaged), child threads.
--
-- export/import/confirm run git as deadline-bound proc children; the serve
-- calls them inside threadlife.async, never on the loop's own stack.
local json = require("json")
local M = {}

M.FORMAT = "boggart-move/1"
M.MAX_FILE_BYTES = 512 * 1024 * 1024   -- one bundle file read for hashing
M.GIT_TIMEOUT_S = 300
M.BUNDLE_TTL_S = 24 * 3600             -- a bundle or staged copy nobody confirmed or imported

local function TS() return require("threadstore") end
local function T() return require("threadops") end

-- the meta keys a person set that mean the same thing on the target
M.META_KEYS = { "perm_mode", "perm_mode_source", "sandbox", "handoff", "seed_prompt", "issue", "task_key", "prs",
  "pr_source", "pr_watch", "comments", "comment_seq", "pinned", "settled" }

local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end

local function sha256(s)
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(s) end
  error("sha256 unavailable")
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end")
  if size and size > M.MAX_FILE_BYTES then f:close(); return nil, "too_large" end
  f:seek("set", 0)
  local s = f:read("a"); f:close()
  return s
end

local function write_file(path, s)
  local f, why = io.open(path, "wb")
  if not f then return nil, why end
  f:write(s); f:close()
  pcall(sys.chmod, path, 384)            -- 0600
  return true
end

local function file_hash(path)
  local s, why = read_file(path)
  if not s then return nil, why end
  return sha256(s), #s
end

-- run a shell script in dir -> stdout | nil, why
local function sh(dir, script, timeout_s)
  local proc = require("proc")
  local okr, r = pcall(proc.run, { cmd = script, cwd = dir, timeout_s = timeout_s or M.GIT_TIMEOUT_S,
    env = require("ship").git_env() })
  if not okr then return nil, tostring(r) end
  if type(r) ~= "table" then return nil, "no result" end
  if r.code ~= 0 then
    local o = tostring(r.out or ""):gsub("%s+$", "")
    return nil, (o ~= "" and o or ("exited " .. tostring(r.code))), r
  end
  return r.out or ""
end

local function git1(dir, args)
  local out, code = require("ship").git_any(dir, args, M.GIT_TIMEOUT_S)
  if code ~= 0 then return nil, tostring(out) end
  return (tostring(out or ""):gsub("%s+$", ""))
end

local function rmtree_flat(dir)
  -- a bundle directory holds plain files only
  local uv = require("uv")
  local h = uv.fs_scandir(dir)
  while h do
    local name = uv.fs_scandir_next(h)
    if not name then break end
    os.remove(dir .. "/" .. name)
  end
  pcall(uv.fs_rmdir, dir)
end
M._rmtree_flat = rmtree_flat

-- How a diff is written, said in full: it is hashed on one machine and compared on
-- another, and applied there, so neither person's git config may change it.
local AS_WRITTEN = "--binary --full-index --no-renames --no-color --no-ext-diff --no-textconv "
  .. "--src-prefix=a/ --dst-prefix=b/ --diff-algorithm=default --indent-heuristic -U3 --inter-hunk-context=0 "

-- The thread diff of the checkout at cwd against base, written to `path`.
-- -> sha256 of the patch, merge base | nil, why
local function diff_script(base, path)
  return table.concat({
    "set -e",
    "mb=$(git merge-base " .. shq(base) .. " HEAD)",
    "idx=$(mktemp \"${TMPDIR:-/tmp}/boggart-mv.XXXXXX\")",
    "trap 'rm -f \"$idx\"' EXIT",
    "real=$(git rev-parse --git-path index)",
    "if [ -f \"$real\" ]; then cp \"$real\" \"$idx\"; else rm -f \"$idx\"; GIT_INDEX_FILE=\"$idx\" git read-tree HEAD; fi",
    "GIT_INDEX_FILE=\"$idx\" git add -A",
    "GIT_INDEX_FILE=\"$idx\" git -c core.quotepath=off diff --cached " .. AS_WRITTEN .. "\"$mb\" > " .. shq(path),
    "printf '%s\\n' \"$mb\"",
  }, "\n")
end

function M.diff_digest(cwd, base, path)
  local out, why = sh(cwd, diff_script(base, path))
  if not out then return nil, why end
  local mb = out:match("(%x+)%s*$")
  local h, herr = file_hash(path)
  os.remove(path)
  if not h then return nil, "diff: " .. tostring(herr) end
  return h, mb
end

-- the thread's transcript: the live session when it is the thread's, else the store
local function messages_of(row)
  if row.session_id == nil then return {} end
  local S = bog.active_session and bog.active_session()
  if S and S.id ~= nil and tostring(S.id) == tostring(row.session_id) then return S.messages or {} end
  local okl, s = pcall(bog.store.sess_load, row.session_id)
  return (okl and type(s) == "table" and s.messages) or {}
end

local function msg_digest(msgs)
  local n = #msgs
  if n == 0 then return "" end
  return T()._msg_digest(msgs, n) or ""
end

local function moves_root()
  local root = (bog.userdir or ".") .. "/moves"
  pcall(sys.mkdir_p, root)
  pcall(sys.chmod, root, 448)            -- 0700
  return root
end
M.moves_root = moves_root

local function now_ms()
  local s, us = require("uv").gettimeofday()
  if s then return s * 1000 + (us or 0) // 1000 end
  return os.time() * 1000
end

-- drop_stale(): every bundle (or staged copy) not written to for BUNDLE_TTL_S.
-- One whose move was never confirmed holds the whole transcript and patch, and
-- nothing else removes it (BMUX-296). A move that is still going on is young.
local function drop_stale()
  local uv = require("uv")
  local root = moves_root()
  local limit = os.time() - M.BUNDLE_TTL_S
  local okl, names = pcall(sys.listdir, root)
  if not okl or type(names) ~= "table" then return end
  for _, name in ipairs(names) do
    local dir = root .. "/" .. name
    if name:sub(1, 1) ~= "." and sys.stat(dir) == "dir" then
      local newest = 0
      local function look(path)
        local st = uv.fs_stat(path)
        newest = math.max(newest, st and st.mtime and st.mtime.sec or os.time())
      end
      look(dir)
      local okf, files = pcall(sys.listdir, dir)
      for _, f in ipairs(okf and type(files) == "table" and files or {}) do look(dir .. "/" .. f) end
      if newest < limit then rmtree_flat(dir) end
    end
  end
end
M._drop_stale = drop_stale

-- ---- 1. export -----------------------------------------------------------------------
-- export(id) -> {dir, sha256, manifest} | nil, code, why
function M.export(id)
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  if row.state == "moved" then return nil, "moved", "thread " .. id .. " was already moved" end
  if row.state == "removed" or row.state == "landed" then
    return nil, "conflict", "thread " .. id .. " is " .. row.state
  end
  if not row.managed or type(row.repo) ~= "string" or type(row.branch) ~= "string" or row.branch == "" then
    return nil, "conflict", "only a managed thread (its own worktree and branch) can be moved"
  end
  if require("threadkids").is_child(row) then
    return nil, "conflict", "thread " .. id .. " is a child thread; move its parent's work instead"
  end
  -- a bundle carries one repository: moving would leave the others behind
  if TS().multi_repo(row) then
    return nil, "conflict", "thread " .. id .. " works in several repositories; it cannot be moved (BMUX-221)"
  end
  if type(row.cwd) ~= "string" or sys.stat(row.cwd) ~= "dir" then
    return nil, "conflict", "the thread has no worktree"
  end
  local cwd = row.cwd
  local head = git1(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local tip = git1(cwd, { "rev-parse", "--verify", "-q", "refs/heads/" .. row.branch })
  if not head or head ~= tip then
    return nil, "conflict", "the worktree's HEAD is not the tip of the thread's branch " .. row.branch
  end
  local base = row.base_sha or row.base or "HEAD"

  -- a fresh directory; an earlier export of this thread is dropped
  local meta = type(row.meta) == "table" and row.meta or {}
  if type(meta.move_export) == "table" and type(meta.move_export.dir) == "string"
      and meta.move_export.dir:find("/moves/", 1, true) then
    rmtree_flat(meta.move_export.dir)
  end
  drop_stale()
  local dir = moves_root() .. "/" .. id .. "-" .. tostring(now_ms())
  if not sys.mkdir_p(dir) then return nil, "internal", "cannot create " .. dir end
  pcall(sys.chmod, dir, 448)
  local function fail(code, why) rmtree_flat(dir); return nil, code, why end

  local dhash, mb = M.diff_digest(cwd, base, dir .. "/.thread.diff")
  if not dhash then return fail("internal", "thread diff: " .. tostring(mb)) end

  -- uncommitted edits (tracked and untracked) against HEAD, through a throwaway index
  local okp, perr = sh(cwd, table.concat({
    "set -e",
    "idx=$(mktemp \"${TMPDIR:-/tmp}/boggart-mv.XXXXXX\")",
    "trap 'rm -f \"$idx\"' EXIT",
    "real=$(git rev-parse --git-path index)",
    "if [ -f \"$real\" ]; then cp \"$real\" \"$idx\"; else rm -f \"$idx\"; GIT_INDEX_FILE=\"$idx\" git read-tree HEAD; fi",
    "GIT_INDEX_FILE=\"$idx\" git add -A",
    "GIT_INDEX_FILE=\"$idx\" git diff --cached " .. AS_WRITTEN .. "HEAD > "
      .. shq(dir .. "/uncommitted.patch"),
  }, "\n"))
  if not okp then return fail("internal", "uncommitted edits: " .. tostring(perr)) end

  local commits = math.tointeger(tonumber(git1(cwd, { "rev-list", "--count", mb .. "..HEAD" }) or "")) or 0
  if commits > 0 then
    local okb, berr = sh(cwd, "git bundle create " .. shq(dir .. "/branch.bundle") .. " "
      .. shq("refs/heads/" .. row.branch) .. " " .. shq("^" .. mb) .. " 2>&1")
    if not okb then return fail("internal", "git bundle: " .. tostring(berr)) end
  end

  local msgs = messages_of(row)
  local okt, tjson = pcall(json.encode, msgs)
  if not okt then return fail("internal", "the transcript could not be encoded") end
  if not write_file(dir .. "/transcript.json", tjson) then return fail("internal", "cannot write the transcript") end

  local keep = {}
  for _, k in ipairs(M.META_KEYS) do if meta[k] ~= nil then keep[k] = meta[k] end end
  local thread = { id = row.id, title = row.title, base = row.base, base_sha = row.base_sha, branch = row.branch,
    model = row.model, provider = row.provider, meta = next(keep) and keep or nil }
  if not write_file(dir .. "/thread.json", json.encode(thread)) then return fail("internal", "cannot write thread.json") end

  local files = {}
  for _, name in ipairs({ "branch.bundle", "uncommitted.patch", "transcript.json", "thread.json" }) do
    if sys.stat(dir .. "/" .. name) == "file" then
      local h, n = file_hash(dir .. "/" .. name)
      if not h then return fail("internal", name .. ": " .. tostring(n)) end
      files[name] = { sha256 = h, bytes = n }
    end
  end
  local manifest = { format = M.FORMAT, thread_id = row.id, created = os.time(), branch = row.branch,
    base = row.base, base_sha = row.base_sha, head = head, merge_base = mb, commits = commits,
    messages = #msgs, diff_sha256 = dhash, files = files }
  local mtext = json.encode(manifest)
  if not write_file(dir .. "/manifest.json", mtext) then return fail("internal", "cannot write the manifest") end
  local msha = sha256(mtext)

  local fresh = TS().get(id) or row
  local m2 = type(fresh.meta) == "table" and fresh.meta or {}
  m2.move_export = { dir = dir, sha256 = msha, diff_sha256 = dhash, head = head, messages = #msgs,
    msg_hash = msg_digest(msgs), at = os.time() }
  TS().set(id, { meta = m2 })
  return { dir = dir, sha256 = msha, manifest = manifest }
end

-- ---- verify a bundle (either side) -----------------------------------------------------
-- verify(dir, want_sha) -> manifest | nil, code, why
function M.verify(dir, want)
  if type(dir) ~= "string" or dir:sub(1, 1) ~= "/" then return nil, "bad_request", "`bundle` must be an absolute path" end
  if type(want) ~= "string" or not want:match("^%x+$") or #want ~= 64 then
    return nil, "bad_request", "`sha256` must be the bundle's 64-hex manifest hash"
  end
  local mtext, rerr = read_file(dir .. "/manifest.json")
  if not mtext then return nil, "not_found", "no readable manifest.json in " .. dir .. (rerr and (": " .. rerr) or "") end
  if sha256(mtext) ~= want:lower() then return nil, "hash_mismatch", "manifest.json does not match the given sha256" end
  local okj, man = pcall(json.decode, mtext)
  if not okj or type(man) ~= "table" or man.format ~= M.FORMAT then
    return nil, "bad_request", "not a " .. M.FORMAT .. " bundle"
  end
  if type(man.files) ~= "table" then return nil, "bad_request", "the manifest lists no files" end
  for _, need in ipairs({ "uncommitted.patch", "transcript.json", "thread.json" }) do
    if type(man.files[need]) ~= "table" then return nil, "bad_request", "the manifest lacks " .. need end
  end
  if (math.tointeger(man.commits) or 0) > 0 and type(man.files["branch.bundle"]) ~= "table" then
    return nil, "bad_request", "the manifest lacks branch.bundle"
  end
  for name, f in pairs(man.files) do
    if type(name) ~= "string" or not name:match("^[%w][%w%.%-_]*$") then
      return nil, "bad_request", "bad file name in the manifest"
    end
    local h = file_hash(dir .. "/" .. name)
    if not h or type(f) ~= "table" or h ~= f.sha256 then
      return nil, "hash_mismatch", name .. " does not match its hash in the manifest"
    end
  end
  for _, k in ipairs({ "head", "merge_base", "diff_sha256" }) do
    if type(man[k]) ~= "string" or not man[k]:match("^%x+$") then return nil, "bad_request", "manifest " .. k .. " is missing" end
  end
  if type(man.branch) ~= "string" or man.branch == "" then return nil, "bad_request", "manifest branch is missing" end
  return man
end

-- ---- carrying a bundle over HTTP (BMUX-315) ---------------------------------------------
-- Two serves on two machines share no filesystem, so the bundle path the
-- source exported means nothing to the target. The client that runs the move
-- reads the bundle from the source in chunks and stages it on the target,
-- under the target's own home; import then reads the staged copy. Nothing is
-- trusted on the way: import verifies every file against the manifest hash
-- exactly as it does for a path, so a short or altered upload is refused.
M.CHUNK_BYTES = 4 * 1024 * 1024        -- raw bytes per chunk; base64 stays under the serve's 8 MiB body cap
M.BUNDLE_FILES = { ["manifest.json"] = true, ["branch.bundle"] = true, ["uncommitted.patch"] = true,
  ["transcript.json"] = true, ["thread.json"] = true }

local function hex64(s) return type(s) == "string" and #s == 64 and s:match("^%x+$") ~= nil end

-- read_chunk(id, sha256, file, offset) -> {file, offset, size, eof, data} | nil, code, why
-- Only the thread's newest export is served, and only its own files.
function M.read_chunk(id, sha, file, offset)
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local ex = type(row.meta) == "table" and type(row.meta.move_export) == "table" and row.meta.move_export or nil
  if not ex or type(ex.dir) ~= "string" then return nil, "not_found", "thread " .. id .. " has no export" end
  if not hex64(sha) or sha:lower() ~= ex.sha256 then return nil, "conflict", "that is not this thread's newest export" end
  if not M.BUNDLE_FILES[file] then return nil, "bad_request", "not a bundle file: " .. tostring(file) end
  offset = math.tointeger(offset) or 0
  if offset < 0 then return nil, "bad_request", "`offset` must be >= 0" end
  local f = io.open(ex.dir .. "/" .. file, "rb")
  if not f then return nil, "not_found", file .. " is not in the export" end
  local size = f:seek("end")
  if offset > size then f:close(); return nil, "bad_request", "`offset` is past the end of " .. file end
  f:seek("set", offset)
  local data = f:read(M.CHUNK_BYTES) or ""
  f:close()
  return { file = file, offset = offset, size = size, eof = offset + #data >= size, data = data }
end

local function staged_dir(sha) return moves_root() .. "/in-" .. sha:lower() end
M.staged_dir = staged_dir

-- stage_chunk(sha256, file, offset, data) -> bytes now staged | nil, code, why
-- Chunks are appended in order: offset 0 starts the file over, any other
-- offset must be where the staged file ends, so a resent or skipped chunk is
-- refused instead of silently making a different file.
function M.stage_chunk(sha, file, offset, data)
  if not hex64(sha) then return nil, "bad_request", "`sha256` must be the bundle's 64-hex manifest hash" end
  if not M.BUNDLE_FILES[file] then return nil, "bad_request", "not a bundle file: " .. tostring(file) end
  offset = math.tointeger(offset)
  if not offset or offset < 0 then return nil, "bad_request", "`offset` must be an integer >= 0" end
  if type(data) ~= "string" then return nil, "bad_request", "no data" end
  if offset + #data > M.MAX_FILE_BYTES then return nil, "too_large", file .. " is over " .. M.MAX_FILE_BYTES .. " bytes" end
  if offset == 0 then drop_stale() end
  local dir = staged_dir(sha)
  if not sys.mkdir_p(dir) then return nil, "internal", "cannot create " .. dir end
  pcall(sys.chmod, dir, 448)             -- 0700
  local path = dir .. "/" .. file
  local f
  if offset == 0 then
    f = io.open(path, "wb")
  else
    local cur = io.open(path, "rb")
    local have = cur and cur:seek("end") or 0
    if cur then cur:close() end
    if have ~= offset then
      return nil, "conflict", string.format("%s has %d byte(s) staged, not %d", file, have, offset)
    end
    f = io.open(path, "ab")
  end
  if not f then return nil, "internal", "cannot write " .. path end
  f:write(data); f:close()
  pcall(sys.chmod, path, 384)            -- 0600
  return offset + #data
end

-- drop_staged(sha256): the staged copy is only needed by one import
function M.drop_staged(sha)
  if hex64(sha) and sys.stat(staged_dir(sha)) == "dir" then rmtree_flat(staged_dir(sha)) end
end

-- ---- 2. import -------------------------------------------------------------------------
-- import{bundle | staged, sha256, repo, branch?, title?} -> public row, info | nil, code, why
-- `staged = true` imports the copy uploaded with stage_chunk, and drops it
-- afterwards whatever the outcome.
function M.import(o)
  o = o or {}
  if o.staged then
    if not hex64(o.sha256) then return nil, "bad_request", "`sha256` must be the bundle's 64-hex manifest hash" end
    if sys.stat(staged_dir(o.sha256)) ~= "dir" then
      return nil, "not_found", "nothing is staged for bundle " .. o.sha256:sub(1, 12) .. "; upload it first"
    end
    local r = table.pack(pcall(M.import, { bundle = staged_dir(o.sha256), sha256 = o.sha256, repo = o.repo,
      title = o.title, branch = o.branch }))
    M.drop_staged(o.sha256)
    if not r[1] then error(r[2], 0) end
    return table.unpack(r, 2, r.n)
  end
  local man, code, why = M.verify(o.bundle, o.sha256)
  if not man then return nil, code, why end
  if type(o.repo) ~= "string" or o.repo:sub(1, 1) ~= "/" then return nil, "bad_request", "`repo` must be an absolute path" end
  if sys.stat(o.repo) ~= "dir" then return nil, "not_found", "no directory " .. o.repo end
  local repo = git1(o.repo, { "rev-parse", "--show-toplevel" })
  if not repo then return nil, "bad_request", "not a git repository: " .. o.repo end
  local dir = o.bundle
  local okt, thread = pcall(json.decode, read_file(dir .. "/thread.json") or "")
  if not okt or type(thread) ~= "table" then return nil, "bad_request", "thread.json is not JSON" end
  local okm, msgs = pcall(json.decode, read_file(dir .. "/transcript.json") or "")
  if not okm or type(msgs) ~= "table" then return nil, "bad_request", "transcript.json is not JSON" end

  -- the commits: the merge base must be here already (a clone of the same origin)
  local mb = man.merge_base
  if not git1(repo, { "cat-file", "-e", mb .. "^{commit}" }) then
    -- its HEAD is named so that a sender which knows that commit can send a
    -- bundle from there instead (M.pack{have=}, lua/machines.lua)
    return nil, "conflict", "the target repository lacks the thread's merge base " .. mb
      .. "; fetch its origin first (its HEAD is " .. tostring(git1(repo, { "rev-parse", "HEAD" })) .. ")"
  end
  local base_sha = (type(man.base_sha) == "string" and man.base_sha:match("^%x+$")) and man.base_sha or nil
  if base_sha and not git1(repo, { "cat-file", "-e", base_sha .. "^{commit}" }) then
    return nil, "conflict", "the target repository lacks the thread's base " .. base_sha .. "; fetch its origin first"
  end
  local tmpref = "refs/boggart-move/" .. o.sha256:sub(1, 16)
  local function drop_tmpref() pcall(git1, repo, { "update-ref", "-d", tmpref }) end
  local head = mb
  if (math.tointeger(man.commits) or 0) > 0 then
    local bpath = dir .. "/branch.bundle"
    local okv, verr = sh(repo, "git bundle verify " .. shq(bpath) .. " 2>&1")
    if not okv then return nil, "conflict", "the bundle's commits do not apply here: " .. tostring(verr) end
    local okf, ferr = sh(repo, "git fetch --no-tags --no-write-fetch-head -q " .. shq(bpath) .. " "
      .. shq("+refs/heads/" .. man.branch .. ":" .. tmpref) .. " 2>&1")
    if not okf then drop_tmpref(); return nil, "internal", "fetching the bundle failed: " .. tostring(ferr) end
    head = git1(repo, { "rev-parse", "--verify", "-q", tmpref }) or ""
    if head ~= man.head then drop_tmpref(); return nil, "hash_mismatch", "the bundle's branch tip is not the manifest's head" end
  elseif man.head ~= mb then
    return nil, "bad_request", "the manifest has no commits but its head is not its merge base"
  end

  local title = (type(o.title) == "string" and o.title ~= "") and o.title or thread.title or "moved thread"
  local branch = (type(o.branch) == "string" and o.branch ~= "") and o.branch or man.branch
  local new, warn = TS().create_worktree({ repo = repo, title = title, base = head, branch = branch,
    model = thread.model, provider = thread.provider, sandbox = require("threadmode").sandbox(thread) })
  drop_tmpref()
  if not new then
    warn = tostring(warn)
    local c = (warn:find("^invalid branch name:") and "bad_request")
      or ((warn:find("^branch exists:") or warn:find("^path exists:")) and "conflict") or "internal"
    return nil, c, warn
  end
  local function undo(c, w)
    pcall(TS().undo_worktree, new.repo, new.cwd, new.branch, new.id)
    return nil, c, w
  end

  -- the uncommitted edits, onto the worktree only
  local pinfo = man.files["uncommitted.patch"]
  if (math.tointeger(pinfo.bytes) or 0) > 0 then
    local oka, aerr = sh(new.cwd, "git apply --binary --whitespace=nowarn " .. shq(dir .. "/uncommitted.patch") .. " 2>&1")
    if not oka then return undo("conflict", "applying the uncommitted edits failed: " .. tostring(aerr)) end
  end

  -- the thread's base is the source's, so its diff is the same diff
  local fields = { base = thread.base or man.base, base_sha = base_sha or mb }
  local dhash, dmb = M.diff_digest(new.cwd, fields.base_sha, moves_root() .. "/.import-" .. new.id .. ".diff")
  if not dhash then return undo("internal", "thread diff: " .. tostring(dmb)) end
  if dhash ~= man.diff_sha256 then
    return undo("diff_mismatch", "the imported thread's diff does not equal the source's ("
      .. dhash:sub(1, 12) .. " here, " .. man.diff_sha256:sub(1, 12) .. " there)")
  end

  -- the transcript, as a session of its own
  local sid
  if #msgs > 0 then
    local model = thread.model or require("threadmodel").effective(new)
    local oks, s2 = pcall(bog.store.sess_create, title, model, nil)
    if not oks or not s2 then return undo("internal", "the session could not be created") end
    sid = s2
    if not pcall(bog.store.sess_save, sid, title, model, msgs) then return undo("internal", "the transcript could not be saved") end
    fields.session_id = sid
  end

  -- turn 0 is the moved state: the files as they arrived and the whole transcript
  local ref0 = "refs/boggart/" .. new.id .. "/turn-0"
  local okc, cp, cerr = pcall(git.checkpoint, new.cwd, ref0)
  if not okc or not cp then return undo("internal", "turn-0 checkpoint: " .. tostring(okc and cerr or cp)) end
  local okr, rerr = TS().turn_record(new.id, 0, { sha = cp, ref = ref0, head = head, msg_count = #msgs,
    session_id = sid, msg_hash = #msgs > 0 and T()._msg_digest(msgs, #msgs) or nil })
  if not okr then return undo("internal", "turn-0 record: " .. tostring(rerr)) end

  local cur = TS().get(new.id) or new
  local m = type(cur.meta) == "table" and cur.meta or {}
  for _, k in ipairs(M.META_KEYS) do
    if type(thread.meta) == "table" and thread.meta[k] ~= nil then m[k] = thread.meta[k] end
  end
  -- the mode was chosen on another serve: here it is at most this one's, like
  -- a repository's (BMUX-296)
  if m.perm_mode ~= nil then
    local perm = require("perm")
    m.perm_mode = perm.valid_mode(m.perm_mode, true) and perm.cap_mode(m.perm_mode, perm.state().mode or "smart")
      or (type(m.perm_mode) == "string" and perm.STRICTEST or nil) -- a mode this serve does not know
  end
  m.moved_from = { thread = man.thread_id, sha256 = o.sha256, head = man.head, at = os.time() }
  m.turns = 0
  fields.meta, fields.state = m, "idle"
  local final = TS().set(new.id, fields) or cur
  if bog.events and bog.events.emit then
    pcall(bog.events.emit, "thread:imported", { thread_id = final.id, from = man.thread_id, sha256 = o.sha256 })
  end
  return T().public(final), { diff_sha256 = dhash, from = man.thread_id, head = head, commits = man.commits,
    messages = #msgs, warning = warn }
end

-- ---- a commit there and back, with no thread here (BBONE-221) -----------------------------
-- lua/machines.lua runs a child agent on another serve. What it starts from is
-- a commit of this checkout, not a thread, and what comes back becomes a branch
-- here, not a worktree. Both travel in the same hashed bundle as a move.

-- The commits a bundle may leave out: the newest commit of `head` that is on a
-- remote-tracking branch here, so any clone of the same origin should have it.
-- `have`: a commit the target said it has. -> sha | nil (send everything)
local function shared_base(cwd, head, have)
  if have then return git1(cwd, { "merge-base", head, have }) end
  local out = git1(cwd, { "rev-list", "--boundary", "--topo-order", head, "--not", "--remotes" })
  if not out then return nil end
  if out == "" then return head end                    -- head itself is on a remote
  return out:match("%-(%x+)") or (git1(cwd, { "for-each-ref", "--count=1", "refs/remotes" }) == "" and head or nil)
end

local function tree_diff_digest(cwd, from, to, path)
  local okd, why = sh(cwd, "git -c core.quotepath=off diff " .. AS_WRITTEN
    .. shq(from) .. " " .. shq(to) .. " > " .. shq(path))
  if not okd then return nil, why end
  local h, herr = file_hash(path)
  os.remove(path)
  return h, herr
end

-- pack{cwd, head, branch, title?, model?, mode?, sandbox?, have?}
--   -> {dir, sha256, manifest, base} | nil, code, why
-- A bundle of the commit `head` of the checkout at cwd, to be imported there as
-- a thread on `branch`. Uncommitted edits are not in it. The caller removes it
-- with M.drop_bundle.
function M.pack(o)
  local cwd, head = o.cwd, o.head
  local base = shared_base(cwd, head, o.have)
  if not base then return nil, "conflict", "this repository and the target share no commit" end
  drop_stale()
  local dir = moves_root() .. "/out-" .. head:sub(1, 12) .. "-" .. tostring(require("uv").hrtime())
  if not sys.mkdir_p(dir) then return nil, "internal", "cannot create " .. dir end
  pcall(sys.chmod, dir, 448)
  local function fail(code, why) rmtree_flat(dir); return nil, code, why end
  local commits = math.tointeger(tonumber(git1(cwd, { "rev-list", "--count", base .. ".." .. head }) or "")) or 0
  if commits > 0 then
    -- a bundle carries a named ref, and the target fetches this branch from it
    local ref = "refs/heads/" .. o.branch
    local okr, rerr = git1(cwd, { "update-ref", ref, head, "" })
    if not okr then return fail("conflict", "branch " .. o.branch .. " exists here: " .. tostring(rerr)) end
    local okb, berr = sh(cwd, "git bundle create " .. shq(dir .. "/branch.bundle") .. " " .. shq(ref) .. " "
      .. shq("^" .. base) .. " 2>&1")
    git1(cwd, { "update-ref", "-d", ref, head })
    if not okb then return fail("internal", "git bundle: " .. tostring(berr)) end
  end
  local dhash, derr = tree_diff_digest(cwd, base, head, dir .. "/.thread.diff")
  if not dhash then return fail("internal", "diff: " .. tostring(derr)) end
  local thread = { title = o.title, base = base, base_sha = base, branch = o.branch, model = o.model,
    meta = { perm_mode = o.mode, sandbox = o.sandbox } }
  local files = {}
  for name, text in pairs({ ["uncommitted.patch"] = "", ["transcript.json"] = "[]", ["thread.json"] = json.encode(thread) }) do
    if not write_file(dir .. "/" .. name, text) then return fail("internal", "cannot write " .. name) end
  end
  for _, name in ipairs({ "branch.bundle", "uncommitted.patch", "transcript.json", "thread.json" }) do
    if sys.stat(dir .. "/" .. name) == "file" then
      local h, n = file_hash(dir .. "/" .. name)
      if not h then return fail("internal", name .. ": " .. tostring(n)) end
      files[name] = { sha256 = h, bytes = n }
    end
  end
  local manifest = { format = M.FORMAT, created = os.time(), branch = o.branch, base = base, base_sha = base,
    head = head, merge_base = base, commits = commits, messages = 0, diff_sha256 = dhash, files = files }
  local mtext = json.encode(manifest)
  if not write_file(dir .. "/manifest.json", mtext) then return fail("internal", "cannot write the manifest") end
  return { dir = dir, sha256 = sha256(mtext), manifest = manifest, base = base }
end

-- read one chunk of a packed bundle -> data, eof | nil, why
function M.pack_chunk(pack, file, offset)
  local f = io.open(pack.dir .. "/" .. file, "rb")
  if not f then return nil, file .. " is not in the bundle" end
  local size = f:seek("end")
  f:seek("set", offset)
  local data = f:read(M.CHUNK_BYTES) or ""
  f:close()
  return data, offset + #data >= size
end
function M.drop_bundle(pack)
  if type(pack) == "table" and type(pack.dir) == "string" and pack.dir:find("/moves/out-", 1, true) then
    rmtree_flat(pack.dir)
  end
end

-- take_branch{sha256, repo, branch, head, message} -> {head, commits, files, stat, messages} | nil, code, why
-- A staged bundle as a branch of `repo`: its commits, with any uncommitted
-- edits as one more commit. No worktree is made and none is touched. `head` is
-- the commit the work started from. The branch is written last, and only when
-- the diff from the merge base is the sender's, so a bad copy leaves nothing.
-- With no change since `head`, no branch is made (commits = 0).
function M.take_branch(o)
  local dir, repo = staged_dir(o.sha256), o.repo
  local man, code, why = M.verify(dir, o.sha256)
  if not man then return nil, code, why end
  local okm, msgs = pcall(json.decode, read_file(dir .. "/transcript.json") or "")
  msgs = okm and type(msgs) == "table" and msgs or {}
  if not git1(repo, { "cat-file", "-e", man.merge_base .. "^{commit}" }) then
    return nil, "conflict", "the work starts from a commit this repository lacks: " .. man.merge_base
  end
  local tmpref = "refs/boggart-move/" .. o.sha256:sub(1, 16)
  local function done(...) pcall(git1, repo, { "update-ref", "-d", tmpref }); return ... end
  local tip = man.merge_base
  if (math.tointeger(man.commits) or 0) > 0 then
    local bpath = dir .. "/branch.bundle"
    local okf, ferr = sh(repo, "git bundle verify " .. shq(bpath) .. " >/dev/null 2>&1 && git fetch --no-tags "
      .. "--no-write-fetch-head -q " .. shq(bpath) .. " " .. shq("+refs/heads/" .. man.branch .. ":" .. tmpref) .. " 2>&1")
    if not okf then return done(nil, "conflict", "the returned commits do not apply here: " .. tostring(ferr)) end
    tip = git1(repo, { "rev-parse", "--verify", "-q", tmpref }) or ""
  end
  if tip ~= man.head then return done(nil, "hash_mismatch", "the returned branch tip is not the manifest's head") end
  if (math.tointeger(man.files["uncommitted.patch"].bytes) or 0) > 0 then
    local who = require("ship").commit_identity(repo, { agent_id = o.agent_id })
    local name, email = nil, nil
    if who and type(who.author) == "string" then name, email = who.author:match("^(.-)%s*<([^<>]+)>$") end
    local out, cerr = sh(repo, table.concat({
      "set -e",
      "idx=$(mktemp \"${TMPDIR:-/tmp}/boggart-mv.XXXXXX\")",
      "trap 'rm -f \"$idx\"' EXIT",
      "rm -f \"$idx\"; export GIT_INDEX_FILE=\"$idx\"",
      "git read-tree " .. shq(tip),
      "git apply --cached --binary --whitespace=nowarn " .. shq(dir .. "/uncommitted.patch"),
      "tree=$(git write-tree)",
      (name and email) and ("export GIT_AUTHOR_NAME=" .. shq(name) .. " GIT_AUTHOR_EMAIL=" .. shq(email)) or ":",
      "git commit-tree \"$tree\" -p " .. shq(tip) .. " -m " .. shq(o.message or "work of a child agent"),
    }, "\n"))
    local sha = out and out:match("(%x+)%s*$")
    if not sha then return done(nil, "internal", "committing the returned edits failed: " .. tostring(cerr)) end
    tip = sha
  end
  local dhash, derr = tree_diff_digest(repo, man.merge_base, tip, moves_root() .. "/.take-" .. o.sha256:sub(1, 16) .. ".diff")
  if dhash ~= man.diff_sha256 then
    return done(nil, "diff_mismatch", "the returned work does not equal the sender's diff" .. (derr and (": " .. derr) or ""))
  end
  local r = { head = tip, messages = msgs, commits = 0 }
  if git1(repo, { "rev-parse", tip .. "^{tree}" }) ~= git1(repo, { "rev-parse", o.head .. "^{tree}" }) then
    r.commits = math.tointeger(tonumber(git1(repo, { "rev-list", "--count", o.head .. ".." .. tip }) or "")) or 0
    r.stat = git1(repo, { "diff", "--shortstat", o.head, tip })
    local oku, uerr = git1(repo, { "update-ref", "refs/heads/" .. o.branch, tip, "" })
    if not oku then return done(nil, "conflict", "branch " .. o.branch .. " could not be made: " .. tostring(uerr)) end
    r.branch = o.branch
  end
  return done(r)
end

-- ---- 3. confirm ------------------------------------------------------------------------
-- confirm(id, {sha256, diff_sha256, to = {url?, thread_id}}) -> row | nil, code, why
function M.confirm(id, o)
  o = o or {}
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  if row.state == "moved" then return nil, "moved", "thread " .. id .. " was already moved" end
  local meta = type(row.meta) == "table" and row.meta or {}
  local ex = type(meta.move_export) == "table" and meta.move_export or nil
  if not ex then return nil, "conflict", "thread " .. id .. " has no export to confirm; export it first" end
  if o.sha256 ~= ex.sha256 then return nil, "conflict", "that is not this thread's newest export" end
  if o.diff_sha256 ~= ex.diff_sha256 then
    return nil, "diff_mismatch", "the target's diff does not equal the exported diff"
  end
  local to = type(o.to) == "table" and o.to or {}
  if type(to.thread_id) ~= "string" or to.thread_id == "" then return nil, "bad_request", "`to.thread_id` is required" end
  -- the source must still be what was exported: nothing may be left behind
  local head = git1(row.cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  if head ~= ex.head then return nil, "changed", "the thread's HEAD moved since the export; move it again" end
  local dhash = M.diff_digest(row.cwd, row.base_sha or row.base or "HEAD",
    moves_root() .. "/.confirm-" .. id .. ".diff")
  if dhash ~= ex.diff_sha256 then return nil, "changed", "the thread's files changed since the export; move it again" end
  local msgs = messages_of(row)
  if #msgs ~= ex.messages or msg_digest(msgs) ~= (ex.msg_hash or "") then
    return nil, "changed", "the thread's conversation changed since the export; move it again"
  end
  local fresh = TS().get(id) or row
  local m2 = type(fresh.meta) == "table" and fresh.meta or {}
  m2.move_export = nil
  m2.moved = { to = { url = type(to.url) == "string" and to.url or nil, thread_id = to.thread_id },
    sha256 = ex.sha256, diff_sha256 = ex.diff_sha256, at = os.time() }
  local new, why = TS().set(id, { state = "moved", meta = m2 })
  if not new then return nil, "internal", tostring(why) end
  if type(ex.dir) == "string" and ex.dir:find("/moves/", 1, true) then rmtree_flat(ex.dir) end
  if bog.events and bog.events.emit then
    pcall(bog.events.emit, "thread:moved", { thread_id = id, to = m2.moved.to })
  end
  return new
end

return M
