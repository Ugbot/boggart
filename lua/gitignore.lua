-- gitignore.lua -- which files git ignores, worked out without git.
--
-- For a walk of a repository when git itself cannot be asked (it is not
-- installed, it timed out, it refuses the checkout). Reads what
-- `git ls-files --exclude-standard` reads: the user's ignore file, the
-- repository's info/exclude, and each directory's .gitignore; the last pattern
-- that matches decides, a deeper file over a shallower one. Not read: a
-- core.excludesFile set in a git config, and core.ignorecase.
local M = {}

-- wild(p, s): does glob p match the whole of s? `*` and `?` stop at a slash,
-- `**` between slashes is any number of directories. A pattern is a
-- repository's text, so no pair of positions is tried twice.
local function wild(p, s)
  local dead = {}
  local m
  local function class(i, ch)             -- p:sub(i,i) is "[" -> matches, index after "]"
    local j, neg, hit = i + 1, false, false
    if p:find("^[!^]", j) then neg, j = true, j + 1 end
    local first = true
    while j <= #p and (first or p:sub(j, j) ~= "]") do
      first = false
      if p:sub(j, j) == "\\" then j = j + 1 end
      local lo, hi = p:sub(j, j), p:sub(j, j)
      if p:sub(j + 1, j + 1) == "-" and p:sub(j + 2, j + 2) ~= "]" and j + 2 <= #p then hi, j = p:sub(j + 2, j + 2), j + 2 end
      if ch >= lo and ch <= hi then hit = true end
      j = j + 1
    end
    if j > #p then return nil end         -- never closed
    return hit ~= neg, j + 1
  end
  local function try(i, j)
    while i <= #p do
      local c, ch = p:sub(i, i), s:sub(j, j)
      if c == "*" then
        local whole = p:sub(i, i + 1) == "**" and (i == 1 or p:sub(i - 1, i - 1) == "/")
        if whole and i + 1 == #p then return j <= #s end
        if whole and p:sub(i + 2, i + 2) == "/" then
          local k = j
          while k do
            if m(i + 3, k) then return true end
            local slash = s:find("/", k, true)
            k = slash and slash + 1
          end
          return false
        end
        while p:sub(i, i) == "*" do i = i + 1 end
        for k = j, #s + 1 do
          if m(i, k) then return true end
          if s:sub(k, k) == "/" then break end
        end
        return false
      end
      if ch == "" then return false end
      if c == "?" then
        if ch == "/" then return false end
        i = i + 1
      elseif c == "[" then
        local hit, after = class(i, ch)
        if not hit or ch == "/" then return false end
        i = after
      else
        if c == "\\" and i < #p then i = i + 1; c = p:sub(i, i) end
        if c ~= ch then return false end
        i = i + 1
      end
      j = j + 1
    end
    return j > #s
  end
  function m(i, j)
    local at = i * (#s + 2) + j
    if dead[at] then return false end
    if try(i, j) then return true end
    dead[at] = true
    return false
  end
  return m(1, 1)
end
M.wild = wild

-- One ignore file's patterns, in order.
local function parse(text)
  local out = {}
  for raw in (text or ""):gsub("^\239\187\191", ""):gmatch("[^\n]+") do
    local line = raw:gsub("\r$", "")
    -- trailing spaces go unless escaped
    while line:find(" $") and not line:find("\\ $") do line = line:sub(1, -2) end
    local keep = false
    if line:sub(1, 1) == "!" then keep, line = true, line:sub(2)
    elseif line:sub(1, 1) == "#" then line = "" end
    local dir = line:sub(-1) == "/"
    if dir then line = line:sub(1, -2) end
    local anchored = line:find("/", 1, true) ~= nil
    if line:sub(1, 1) == "/" then line = line:sub(2) end
    if line ~= "" then out[#out + 1] = { p = line, dir = dir, anchored = anchored, keep = keep } end
  end
  return out
end
M.parse = parse

local function read(path)
  local f = io.open(path, "rb")
  local s = f and f:read(1024 * 1024) or nil
  if f then f:close() end
  return s
end

-- A chain is { rules, base, up }: base is the directory the rules are of,
-- relative to the repository ("" or "sub/dir/").
local function add(up, base, path)
  local rules = parse(read(path))
  return rules[1] and { rules = rules, base = base, up = up } or up
end

-- ignored(chain, rel, is_dir) -> does git ignore this path (relative to the
-- repository)? The directories above it are the caller's to have checked.
function M.ignored(chain, rel, is_dir)
  local name = rel:match("[^/]+$")
  while chain do
    for i = #(chain.rules or {}), 1, -1 do
      local r = chain.rules[i]
      if (is_dir or not r.dir) and wild(r.p, r.anchored and rel:sub(#chain.base + 1) or name) then return not r.keep end
    end
    chain = chain.up
  end
  return false
end

-- enter(chain, root, rel) -> the chain with the .gitignore of root/rel on it.
function M.enter(chain, root, rel)
  return add(chain, rel == "" and "" or rel .. "/", root .. (rel == "" and "" or "/" .. rel) .. "/.gitignore")
end

-- open(dir) -> { chain, root, prefix } for a walk that starts in dir, or nil
-- outside a repository; chain is false when dir itself is ignored.
function M.open(dir)
  local root = require("mcpconfig").root_of(dir)
  local kind = root and sys.stat(root .. "/.git")
  if kind ~= "dir" and kind ~= "file" then return nil end
  -- a linked worktree's .git is a file; the exclude file is the repository's
  local git = root .. "/.git"
  if kind == "file" then
    git = (read(git) or ""):match("^gitdir: *([^\r\n]+)") or git
    if git:sub(1, 1) ~= "/" and not git:find("^%a:") then git = root .. "/" .. git end
    local common = (read(git .. "/commondir") or ""):match("^[^\r\n]+")
    if common then git = (common:sub(1, 1) == "/" or common:find("^%a:")) and common or git .. "/" .. common end
  end
  local conf = os.getenv("XDG_CONFIG_HOME")
  if not conf or conf == "" then conf = (os.getenv("HOME") or os.getenv("USERPROFILE") or "") .. "/.config" end
  local chain = add(add({}, "", conf .. "/git/ignore"), "", git .. "/info/exclude")
  chain = M.enter(chain, root, "")
  local rel = dir:gsub("/+$", ""):sub(#root + 2)
  local at = ""
  for part in rel:gmatch("[^/]+") do
    at = at == "" and part or at .. "/" .. part
    if M.ignored(chain, at, true) then chain = false; break end
    chain = M.enter(chain, root, at)
  end
  return { chain = chain, root = root, prefix = rel == "" and "" or rel .. "/" }
end

return M
