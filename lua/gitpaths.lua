-- gitpaths.lua -- the files outside .git that decide what git runs (BTEAM-86).
--
-- Git runs hooks, and the commands its config names (fsmonitor, filters,
-- editors, aliases), whoever starts it. Everything inside a .git directory is
-- plainly git's, but core.hooksPath can point the hooks at an ordinary directory
-- of the work tree, and the user's config and the files it includes sit in their
-- home. A sandboxed pack that may write but not run programs is kept out of all
-- of them (tools.pack_refusal), or a write would be a program that runs later.
--
-- Git is asked where these are, rather than its config being parsed here: which
-- files count depends on the environment, on includes and on what the repository
-- itself sets. It is asked each time, since the answer changes without boggart.
local M = {}

local shq = require("turnevents").shq
local TIMEOUT_S = 60

local function home() return os.getenv("HOME") or os.getenv("USERPROFILE") or (sys.home and sys.home()) end

local function absolute(p, base)
  if p:sub(1, 1) == "~" then
    local h = home()
    -- ~user is another person's home, which git resolves and this does not
    return h and (p == "~" or p:sub(2, 2) == "/") and (h .. p:sub(2)) or nil
  end
  if p:sub(1, 1) == "/" or p:match("^%a:[/\\]") then return p end
  if p:sub(1, 2) == "%(" then return nil end   -- %(prefix)/: git's own install
  return base .. "/" .. p
end

local function parent(p)
  local d = p:match("^(.*)/[^/]*$")
  return d == "" and "/" or d
end

-- The top of the work tree dir is in, or the nearest directory that exists.
local function top_of(dir)
  while sys.stat(dir) ~= "dir" do
    local up = parent(dir)
    if not up or up == dir then return "/" end
    dir = up
  end
  local d = dir
  while d do
    if sys.stat((d == "/" and "" or d) .. "/.git") then return d end
    local up = parent(d)
    if up == d then break end
    d = up
  end
  return dir
end

-- Waited for without yielding: the caller is deciding whether a call may go
-- ahead, and a sandboxed body that never waited on a write does not start to.
local function git(top, args)
  local cmd = "git -C " .. shq(top) .. " " .. args .. " 2>/dev/null"
  local proc = require("proc")
  if proc.spawn_blocked then
    -- Called from inside a loop callback, where the loop cannot be turned.
    local f = io.popen(cmd, "r")
    if not f then return nil end
    local text = f:read("a")
    local _, _, code = f:close()
    return code or 0, text
  end
  local ok, r = pcall(function() return proc.start({ cmd = cmd, timeout_s = TIMEOUT_S }):wait() end)
  if not ok or type(r) ~= "table" or r.timed_out then return nil end
  return r.code, r.out
end

-- runs_from(dirs) -> { { path, what }, ... } | nil, why: what git, run in the
-- repositories holding `dirs`, takes hooks and commands from. A path covers
-- everything under it. nil when git is here and would not say.
function M.runs_from(dirs)
  local out = {}
  local function add(path, what) if path then out[#out + 1] = { path = path, what = what } end end
  local CONFIG = "a git config file"
  -- Named whether or not they exist, since creating one is enough.
  local h = home()
  if h then add(h .. "/.gitconfig", CONFIG) end
  local xdg = os.getenv("XDG_CONFIG_HOME")
  if xdg and xdg ~= "" then add(xdg .. "/git", CONFIG) elseif h then add(h .. "/.config/git", CONFIG) end
  for _, v in ipairs({ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM" }) do
    local p = os.getenv(v)
    if p and p ~= "" then add(absolute(p, sys.cwd()), CONFIG) end
  end

  local function hooks(dir)
    if not dir then return end
    add(dir, "in git's hooks directory")
    -- husky's hooks, in <dir>/_, each run the file of the same name in <dir>
    if dir:gsub("/+$", ""):match("/_$") then add(parent((dir:gsub("/+$", ""))), "in git's hooks directory") end
    -- a hook is often a link to a script kept somewhere else
    if sys.stat(dir) == "dir" then
      for _, f in ipairs(sys.listdir(dir) or {}) do add(dir .. "/" .. f, "a git hook") end
    end
  end

  local done = {}
  for _, dir in ipairs(dirs) do
    local top = top_of(dir)
    if not done[top] then
      done[top] = true
      -- A linked worktree's hooks and config are in the main repository, which
      -- need not be called .git.
      local code, text = git(top, "rev-parse --git-dir --git-common-dir")
      if code == 0 then
        for line in text:gmatch("[^\r\n]+") do
          local d = absolute(line, top)
          add(d, "inside a git repository's own directory")
          hooks(d .. "/hooks")
        end
      end
      code, text = git(top, "config --list --includes --show-origin -z")
      if code == nil then return nil, "git did not answer" end
      -- Any other failure is no git here, or no config at all.
      if code == 128 then return nil, "git cannot read its config" end
      if code == 0 then
        for origin, entry in text:gmatch("([^%z]*)%z([^%z]*)%z") do
          local file = origin:match("^file:(.+)$")
          file = file and absolute(file, top)
          add(file, CONFIG)
          local key, value = entry:match("^([^\n]*)\n(.+)$")
          if key == "core.hookspath" then hooks(absolute(value, top))
          elseif key and (key == "include.path" or key:match("^includeif%..*%.path$")) then
            -- one that does not exist yet has no entries of its own to list
            add(absolute(value, file and parent(file) or top), CONFIG)
          end
        end
      end
    end
  end
  return out
end

return M
