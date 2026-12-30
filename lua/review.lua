-- review.lua -- one thread-review model for every surface.
--
-- Answers "what did thread X change against its base" as plain, JSON-able
-- tables, so the CLI, the TUI, Studio, bmux and `boggart serve` all read the
-- same shape instead of each scraping `git diff` text:
--
--   review.thread(t, opts)          the whole thread vs the merge-base with t.base
--   review.turn(t, n, opts)         one turn: refs/boggart/<id>/turn-(n-1) .. turn-n
--   review.file(t, path, opts)      one file's patch vs the merge-base
--   review.uncommitted(t, opts)     the working tree against HEAD
--   review.commits(t, opts)         the thread's commits, merge-base..HEAD
--   review.commit(t, sha, opts)     one of those commits against its parent
--   review.commits_for_thread(id)   commits carrying a `Boggart-Thread: <id>` trailer
--
-- t = { cwd = <worktree dir>, base = <branch or rev>, id = <thread id, optional> }
--
-- The thread side is the WORKING TREE, untracked files included: git.snapshot
-- writes it as a tree object through a throwaway index, so neither the user's
-- index nor any ref is touched. The base side is `git merge-base <base> HEAD`,
-- so commits that land on the base after the thread forked are not counted as
-- the thread's change.
--
-- File entries: { path, old_path?, status = "A"|"M"|"D"|"R"|"C"|"T",
--                 added, removed, binary }. Binary files count 0/0.
-- Empty lists are plain {} (lua/json.lua encodes those as {}).
--
-- Every git call goes through the `git` C capability (src/lgit.c) as an argv
-- list -- never a shell string. On a scheduler actor lgit runs it on libuv's
-- threadpool and the actor yields (lua/work.lua), so other agents and the UI
-- keep running; inside an offloop actor (ship.offloop: the serve's thread
-- routes run there, BMUX-237) each call is a proc child with a deadline
-- instead. Anywhere else (a route handler, the top level) it runs inline.
local M = {}

M.DEFAULT_MAX_BYTES = 262144

-- git with fixed, review-safe global options: no pager, no colour, no external
-- diff driver, paths printed raw, and pathspecs taken literally (so a path
-- like ':(top)x' is a file name, not pathspec magic).
local function run(cwd, args, raw)
  local argv = { "--no-pager", "--literal-pathspecs", "-c", "core.quotepath=false",
                 "-c", "diff.noprefix=false", "-c", "diff.mnemonicprefix=false" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local out, code = require("ship").git_any(cwd, argv, nil, raw)
  if out == nil then return nil, code end
  if code ~= 0 then return nil, (out ~= "" and out or ("git exited " .. tostring(code))) end
  return out
end

local DIFF = { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "-M" }
local function diff_args(extra)
  local a = {}
  for _, x in ipairs(DIFF) do a[#a + 1] = x end
  for _, x in ipairs(extra) do a[#a + 1] = x end
  return a
end

-- hunk_digest(text) -> hex sha256 of one hunk, its "@@" line and its lines: what
-- a client sends with a discard so that the server can tell the hunk it was
-- shown from another that has its number by then (BMUX-298). Both sides call
-- this: line endings, the final newline and bytes that JSON does not carry
-- must not make the same hunk differ.
function M.hunk_digest(text)
  text = tostring(text or ""):gsub("\r\n", "\n"):gsub("[\r\n]+$", "")
  local okj, t = pcall(function() local json = require("json"); return json.decode(json.encode({ text }))[1] end)
  return require("hash_c").sha256(okj and t or text)
end

-- split a -z output into its NUL-separated tokens
local function tokens(s)
  local t = {}
  for tok in (s .. "\0"):gmatch("([^\0]*)\0") do t[#t + 1] = tok end
  if t[#t] == "" then t[#t] = nil end
  return t
end

-- `--name-status -z`: "S\0path\0" or "R100\0old\0new\0" (C likewise)
local function parse_name_status(s)
  local by, order = {}, {}
  local tk, i = tokens(s), 1
  while i <= #tk do
    local st = tk[i]
    local letter = st:sub(1, 1)
    if letter == "R" or letter == "C" then
      local e = { status = letter, old_path = tk[i + 1], path = tk[i + 2] }
      by[e.path] = e; order[#order + 1] = e.path
      i = i + 3
    elseif st ~= "" then
      local e = { status = letter, path = tk[i + 1] }
      by[e.path] = e; order[#order + 1] = e.path
      i = i + 2
    else
      i = i + 1
    end
  end
  return by, order
end

-- `--numstat -z`: "a\tr\tpath\0" or, for a rename, "a\tr\t\0old\0new\0";
-- a binary file has "-" for both counts
local function parse_numstat(s)
  local out = {}
  local tk, i = tokens(s), 1
  while i <= #tk do
    local a, r, p = tk[i]:match("^([%d%-]+)\t([%d%-]+)\t(.*)$")
    if not a then i = i + 1
    else
      local e = { binary = (a == "-" or r == "-") }
      e.added = tonumber(a) or 0
      e.removed = tonumber(r) or 0
      if p == "" then e.old_path, e.path = tk[i + 1], tk[i + 2]; i = i + 3
      else e.path = p; i = i + 1 end
      out[#out + 1] = e
    end
  end
  return out
end

-- cut s to at most max bytes without splitting a UTF-8 sequence
local function cut(s, max)
  if #s <= max then return s, false end
  local n = max
  while n > 0 do
    local b = s:byte(n + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    n = n - 1
  end
  return s:sub(1, n), true
end

-- files + totals between two tree-ish revs
local function stat_between(cwd, from, to)
  local ns, err = run(cwd, diff_args({ "--numstat", "-z", from, to }))
  if not ns then return nil, "numstat failed: " .. tostring(err) end
  local st, err2 = run(cwd, diff_args({ "--name-status", "-z", from, to }))
  if not st then return nil, "name-status failed: " .. tostring(err2) end
  local status_of = parse_name_status(st)
  local files, added, removed = {}, 0, 0
  for _, e in ipairs(parse_numstat(ns)) do
    local s = status_of[e.path]
    files[#files + 1] = {
      path = e.path, old_path = e.old_path or (s and s.old_path),
      status = s and s.status or "M",
      added = e.added, removed = e.removed, binary = e.binary,
    }
    added = added + e.added
    removed = removed + e.removed
  end
  return files, added, removed
end

local function with_patch(res, cwd, from, to, opts, paths)
  if opts.stat_only then return res end
  local args = diff_args({ from, to })
  if paths then
    args[#args + 1] = "--"
    for _, p in ipairs(paths) do args[#args + 1] = p end
  end
  local patch, err = run(cwd, args, true)   -- as git wrote it: it is applied, too
  if not patch then return nil, "diff failed: " .. tostring(err) end
  res.patch, res.truncated = cut(patch, opts.max_bytes or M.DEFAULT_MAX_BYTES)
  return res
end

-- resolve a caller-supplied revision to a commit sha, or nil + reason.
-- The rev is placed in git argv, so it must never be read as an option: a
-- leading '-' is refused outright (git log --output=<file> would write a
-- file), as are whitespace and control characters, and the lookup itself runs
-- after --end-of-options. Only one commit-ish is accepted (no ranges); every
-- later git call gets the resolved 40/64-hex sha, never the caller's string.
local function resolve_rev(cwd, rev, what)
  what = what or "rev"
  if type(rev) ~= "string" or rev == "" then return nil, what .. " must be a non-empty string" end
  if rev:sub(1, 1) == "-" then return nil, what .. " may not start with '-'" end
  if rev:find("[%c%s]") then return nil, what .. " may not contain whitespace or control characters" end
  local sha = run(cwd, { "rev-parse", "--verify", "-q", "--end-of-options", rev .. "^{commit}" })
  if not sha then return nil, what .. " " .. string.format("%q", rev) .. " is not a commit" end
  sha = sha:match("^%s*(%x+)%s*$")
  if not sha or (#sha ~= 40 and #sha ~= 64) then return nil, what .. " did not resolve to a commit sha" end
  return sha
end
M.resolve_rev = resolve_rev
-- shared with lua/gitdiff.lua (the same answers through proc children)
M.parse_name_status, M.parse_numstat, M.cut = parse_name_status, parse_numstat, cut

local function check_thread(t)
  if type(t) ~= "table" then return nil, "review: thread must be a table {cwd, base, id?}" end
  if type(t.base) ~= "string" or t.base == "" then return nil, "review: thread has no base" end
  return t.cwd or "."
end

-- the two sides of a thread review: merge-base (or t.from, a turn's checkpoint)
-- and a working-tree snapshot
local function sides(t)
  local cwd, err = check_thread(t)
  if not cwd then return nil, err end
  local base, eb = resolve_rev(cwd, t.base, "base")
  if not base then return nil, "review: " .. eb end
  local mb, e1
  if t.from then mb, e1 = resolve_rev(cwd, t.from, "turn") else mb, e1 = run(cwd, { "merge-base", base, "HEAD" }) end
  if not mb then return nil, t.from and "review: " .. e1
    or "review: no merge-base of " .. t.base .. " and HEAD: " .. tostring(e1) end
  local tree, e2 = require("ship").snapshot_any(cwd)
  if not tree then return nil, "review: " .. tostring(e2) end
  return cwd, mb, tree
end

-- review.thread(t, opts) -> {thread_id, cwd, base, merge_base, head_sha, branch,
--                            files, added, removed, patch, truncated} | nil, err
-- opts.max_bytes (default 262144) caps the patch; opts.stat_only omits it.
function M.thread(t, opts)
  opts = opts or {}
  local cwd, mb, tree = sides(t)
  if not cwd then return nil, mb end
  local head, e1 = run(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, "review: no HEAD: " .. tostring(e1) end
  local files, added, removed = stat_between(cwd, mb, tree)
  if not files then return nil, "review: " .. tostring(added) end
  local res = {
    thread_id = t.id, cwd = cwd, base = t.base, merge_base = not t.from and mb or nil, from = t.from, head_sha = head,
    branch = require("ship").current_branch_any(cwd), files = files, added = added, removed = removed,
  }
  local r, err = with_patch(res, cwd, mb, tree, opts)
  if not r then return nil, "review: " .. tostring(err) end
  return r
end

-- review.uncommitted(t, opts) -> {thread_id, cwd, head_sha, branch, files,
--                                 added, removed, patch, truncated} | nil, err
-- What is not committed yet: HEAD against the working tree, untracked files
-- included (the same snapshot as review.thread, so the two agree).
function M.uncommitted(t, opts)
  opts = opts or {}
  local cwd, err = check_thread(t)
  if not cwd then return nil, err end
  local head, e1 = run(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, "review: no HEAD: " .. tostring(e1) end
  head = head:gsub("%s+$", "")
  local tree, e2 = require("ship").snapshot_any(cwd)
  if not tree then return nil, "review: " .. tostring(e2) end
  local files, added, removed = stat_between(cwd, head, tree)
  if not files then return nil, "review: " .. tostring(added) end
  local res = { thread_id = t.id, cwd = cwd, base = "HEAD", head_sha = head, branch = require("ship").current_branch_any(cwd),
    files = files, added = added, removed = removed }
  local r, perr = with_patch(res, cwd, head, tree, opts)
  if not r then return nil, "review: " .. tostring(perr) end
  return r
end

M.COMMITS_MAX = 200

-- review.commits(t, opts) -> {merge_base, head_sha, commits = {{sha, subject,
--                             author, at}...} newest first, more} | nil, err
-- The thread's own commits: merge-base(base, HEAD)..HEAD, at most opts.limit
-- (default and cap COMMITS_MAX).
function M.commits(t, opts)
  opts = opts or {}
  local cwd, err = check_thread(t)
  if not cwd then return nil, err end
  local base, eb = resolve_rev(cwd, t.base, "base")
  if not base then return nil, "review: " .. eb end
  local mb, e1 = run(cwd, { "merge-base", base, "HEAD" })
  if not mb then return nil, "review: no merge-base of " .. t.base .. " and HEAD: " .. tostring(e1) end
  mb = mb:gsub("%s+$", "")
  local head = (run(cwd, { "rev-parse", "--verify", "-q", "HEAD" }) or ""):gsub("%s+$", "")
  local limit = math.max(1, math.min(math.tointeger(opts.limit) or M.COMMITS_MAX, M.COMMITS_MAX))
  local out, e2 = run(cwd, { "log", "--no-color", "--format=%H%x1f%s%x1f%an%x1f%at%x1e",
    "--max-count=" .. (limit + 1), "--end-of-options", mb .. ".." .. head, "--" })
  if not out then return nil, "review: git log failed: " .. tostring(e2) end
  local list = {}
  for sha, subject, author, at in out:gmatch("%s*(%x+)\31(.-)\31(.-)\31(%d*)\30") do
    list[#list + 1] = { sha = sha, subject = subject, author = author, at = tonumber(at) }
  end
  local more = #list > limit
  if more then list[#list] = nil end
  return { thread_id = t.id, merge_base = mb, head_sha = head, commits = list, more = more }
end

-- review.commit(t, rev, opts) -> {thread_id, sha, parent, subject, files,
--                                 added, removed, patch, truncated} | nil, err
-- One of the thread's commits against its first parent. A commit that is not
-- the thread's own (not in merge-base..HEAD) is refused, so this never reads
-- arbitrary history.
function M.commit(t, rev, opts)
  opts = opts or {}
  local cwd, err = check_thread(t)
  if not cwd then return nil, err end
  local sha, why = resolve_rev(cwd, rev, "commit")
  if not sha then return nil, "review: " .. why end
  local base, eb = resolve_rev(cwd, t.base, "base")
  if not base then return nil, "review: " .. eb end
  local mb = run(cwd, { "merge-base", base, "HEAD" })
  mb = mb and mb:gsub("%s+$", "")
  local function ancestor(a, b)
    local _, code = require("ship").git_any(cwd, { "merge-base", "--is-ancestor", a, b })
    return code == 0
  end
  if not mb or sha == mb or not ancestor(sha, "HEAD") or ancestor(sha, mb) then
    return nil, "review: " .. rev .. " is not one of the thread's commits", "not_found"
  end
  local parent = run(cwd, { "rev-parse", "--verify", "-q", sha .. "^1" })
  parent = parent and parent:gsub("%s+$", "") or "4b825dc642cb6eb9a060e54bf8d69288fbee4904" -- the empty tree
  local subject = (run(cwd, { "log", "-1", "--format=%s", sha }) or ""):gsub("%s+$", "")
  local files, added, removed = stat_between(cwd, parent, sha)
  if not files then return nil, "review: " .. tostring(added) end
  local res = { thread_id = t.id, sha = sha, parent = parent, subject = subject,
    files = files, added = added, removed = removed }
  local r, perr = with_patch(res, cwd, parent, sha, opts)
  if not r then return nil, "review: " .. tostring(perr) end
  return r
end

-- a thread id must be usable as one ref path component
local function ref_safe(id)
  return type(id) == "string" and id:match("^[%w][%w._-]*$") ~= nil
     and not id:find("..", 1, true) and not id:find("%.lock$") and not id:find("%.$")
end

local function turn_ref(cwd, id, n)
  local ref = string.format("refs/boggart/%s/turn-%d", id, n)
  local sha = run(cwd, { "rev-parse", "--verify", "-q", ref .. "^{commit}" })
  return sha, ref
end

-- review.turn(t, n, opts) -> {available=true, thread_id, turn, from_ref, to_ref,
--                             from, to, files, added, removed, patch, truncated}
--                          | {available=false, why}
-- Diffs the checkpoints refs/boggart/<id>/turn-(n-1) and turn-n. Never raises.
-- opts.from_sha / opts.to_sha name the two checkpoint commits directly (the
-- thread_turns rows, BMUX-140); the refs are the fallback.
function M.turn(t, n, opts)
  opts = opts or {}
  if type(t) ~= "table" then return { available = false, why = "thread must be a table" } end
  if not ref_safe(t.id) then return { available = false, why = "thread has no ref-safe id" } end
  if math.type(n) ~= "integer" or n < 1 then return { available = false, why = "turn must be an integer >= 1" } end
  local cwd = t.cwd or "."
  local from, from_ref = turn_ref(cwd, t.id, n - 1)
  local to, to_ref = turn_ref(cwd, t.id, n)
  local function commit_of(sha)
    if type(sha) ~= "string" or not sha:match("^%x+$") then return nil end
    return run(cwd, { "rev-parse", "--verify", "-q", sha .. "^{commit}" })
  end
  local fs, tsha = commit_of(opts.from_sha), commit_of(opts.to_sha)
  if fs then from = fs:gsub("%s+$", "") end
  if tsha then to = tsha:gsub("%s+$", "") end
  if not to then return { available = false, why = "no checkpoint " .. to_ref } end
  if not from then return { available = false, why = "no checkpoint " .. from_ref } end
  local files, added, removed = stat_between(cwd, from, to)
  if not files then return { available = false, why = tostring(added) } end
  local res = {
    available = true, thread_id = t.id, turn = n, from_ref = from_ref, to_ref = to_ref,
    from = from, to = to, files = files, added = added, removed = removed,
  }
  local r, err = with_patch(res, cwd, from, to, opts)
  if not r then return { available = false, why = tostring(err) } end
  return r
end

-- a repo-relative path: not absolute (POSIX or Windows), no '..' segment and
-- no '.git' segment (any case: a linked worktree's .git is a file a reject
-- would otherwise delete, cutting the worktree off from its repository)
local function safe_path(p)
  if type(p) ~= "string" or p == "" then return nil, "path must be a non-empty string" end
  if p:find("\0", 1, true) then return nil, "path contains NUL" end
  if p:sub(1, 1) == "/" or p:sub(1, 1) == "\\" or p:match("^%a:") then
    return nil, "path must be relative to the worktree, not absolute"
  end
  for seg in p:gmatch("[^/\\]+") do
    if seg == ".." then return nil, "path may not contain a '..' segment" end
    if seg:lower() == ".git" then return nil, "path may not name or enter .git" end
  end
  return p
end

M.safe_path = safe_path

-- review.file(t, path, opts) -> {path, patch, truncated} | nil, reason
function M.file(t, path, opts)
  opts = opts or {}
  local p, why = safe_path(path)
  if not p then return nil, "review: " .. why end
  local cwd, mb, tree = sides(t)
  if not cwd then return nil, mb end
  local res, err = with_patch({ path = p }, cwd, mb, tree, { max_bytes = opts.max_bytes }, { p })
  if not res then return nil, "review: " .. tostring(err) end
  return res
end

-- review.commits_for_thread(id, cwd?, rev?) -> { sha, ... } (newest first)
-- Commits on rev (default HEAD) whose message carries the exact trailer
-- `Boggart-Thread: <id>`. id may also be a thread table {id, cwd}.
-- rev is one commit-ish (see resolve_rev); an invalid id or rev gives an
-- empty list plus a reason as the second value.
function M.commits_for_thread(id, cwd, rev)
  if type(id) == "table" then cwd = cwd or id.cwd; id = id.id end
  if type(id) ~= "string" or id == "" or id:find("[%c]") then return {}, "review: bad thread id" end
  cwd = cwd or "."
  local sha, why = resolve_rev(cwd, rev or "HEAD", "rev")
  if not sha then return {}, "review: " .. why end
  local out, err = run(cwd, { "log", "--format=%H%x1f%B%x1e", "--fixed-strings",
                              "--grep=Boggart-Thread: " .. id, "--end-of-options", sha, "--" })
  local shas = {}
  if not out then return shas, "review: git log failed: " .. tostring(err) end
  for sha, body in out:gmatch("(%x+)\31(.-)\30") do
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
      local v = line:match("^Boggart%-Thread:%s*(.-)%s*$")
      if v == id then shas[#shas + 1] = sha; break end
    end
  end
  return shas
end

return M
