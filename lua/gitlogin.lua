-- gitlogin.lua -- which git or GitHub login a call would use (BBONE-146).
--
-- An ask for `git push` or a reply on a pull request goes out as somebody, and
-- who that is depends on the remote, on git's credential helpers and on what gh
-- is signed in to. M.of works it out for the ask, so the person sees it, and so
-- the approved call is refused when it has changed by the time it runs
-- (perm.credential_of, perm.credential_changed).
--
-- Nothing here contacts a host, runs a helper, or can prompt: git is asked for
-- its configuration (git.read, bounded), and gh's own file for its account
-- names. No secret is read for it either. Where a setting may hold one, only
-- its name is asked for: an extra HTTP header, a credential helper written as a
-- shell command, a token in the environment or in gh's file. A login in a
-- remote's address is said to be there, and never shown.
--
-- What a command runs by itself (a script, a makefile, a git alias) is not
-- seen: only `git` and `gh` as the command's own words are.
local M = {}
local uv = require("uv")

M.TIMEOUT_S = 5     -- one question to git
M.BUDGET_S = 10     -- all of them for one call; past it the login is not known
M.MAX = 8           -- folders and logins looked at for one command
M.GH_FILE_MAX = 64 * 1024

local function clean(s, n) return require("mcpconfig").clean(s, n or 120) end
local function env(name) local v = os.getenv(name); return v ~= "" and v or nil end

-- ---- git's answers ----------------------------------------------------------

-- A question git cannot answer in time raises: a login that is not known is
-- never taken for one that has not changed.
local function ask(cx, dir, args)
  if uv.hrtime() > cx.deadline then error("git took too long") end
  local out, code = git.read(dir, args, { timeout_s = M.TIMEOUT_S })
  if out == nil then error(tostring(code)) end
  if args[1] == "config" and code > 1 then error("git cannot read its configuration") end   -- 1: nothing is set
  return out, code
end
local function lines(s)
  local out = {}
  for l in s:gmatch("[^\r\n]+") do out[#out + 1] = l end
  return out
end

-- An address git connects to -> { scheme, user, login, host, path }; nil for a
-- folder on this machine. login: the address itself has a password in it.
local function address(u)
  local scheme, rest = u:match("^(%a[%w+.-]*)://(.*)$")
  if scheme then
    if scheme == "file" then return nil end
    local auth, path = rest:match("^([^/]*)/?(.*)$")
    local who, host = auth:match("^(.*)@([^@]*)$")
    return { scheme = scheme:lower(), host = (host or auth):lower(), path = path,
             user = who and who:match("^[^:]*"), login = who ~= nil and who:find(":", 1, true) ~= nil }
  end
  local helper = u:match("^([%w-]+)::")
  if helper then return { scheme = helper, host = "", path = "" } end
  if u:match("^%a:[/\\]") then return nil end
  local where, path = u:match("^([^/:]+):(.*)$")
  if not where then return nil end
  local who, host = where:match("^(.*)@([^@]*)$")
  return { scheme = "ssh", user = who, host = (host or where):lower(), path = path }
end
local function shown(a)
  local path = a.path:gsub("[?#].*$", ""):gsub("^/+", ""):gsub("%.git/*$", "")
  return (require("secretscan").redact(clean(a.host .. (path ~= "" and "/" .. path or ""))))
end

-- The addresses a remote stands for, as git would use them (insteadOf applied).
local function addresses(cx, dir, remote, push)
  local out, code = ask(cx, dir, push and { "remote", "get-url", "--push", "--all", remote }
    or { "remote", "get-url", "--all", remote })
  if code ~= 0 then out, code = ask(cx, dir, { "ls-remote", "--get-url", remote }) end
  if code ~= 0 then error("git cannot say where " .. clean(remote) .. " is") end
  return lines(out)
end
local function default_remote(cx, dir, push)
  local head, code = ask(cx, dir, { "symbolic-ref", "-q", "HEAD" })
  if code == 0 then
    local r = ask(cx, dir, { "for-each-ref", "--format=" .. (push and "%(push:remotename)" or "%(upstream:remotename)"),
      lines(head)[1] })
    if lines(r)[1] then return lines(r)[1] end
  end
  local all = lines((ask(cx, dir, { "remote" })))
  return #all == 1 and all[1] or "origin"
end

-- The settings that pick a login: every one by name, and the values that hold
-- no secret, which are one plain word (a helper, a user), git's own helpers,
-- gh's, and an ssh command line.
local NAMES = "^(credential\\..*|core\\.sshcommand|http\\..*extraheader)$"
local PLAIN = "^([^! ]*|(store|cache|osxkeychain|manager|libsecret|wincred)( .*)?|![^ ]* auth git-credential|([^ ]*/)?ssh( .*)?)$"
local function settings(cx, dir)
  if cx.settings[dir] then return cx.settings[dir] end
  local s = { names = {}, values = {} }
  local out = ask(cx, dir, { "config", "-z", "--name-only", "--get-regexp", NAMES })
  for k in out:gmatch("[^\0]+") do s.names[#s.names + 1] = k end
  s.fact = out
  out = ask(cx, dir, { "config", "-z", "--get-regexp", "^(credential\\..*|core\\.sshcommand)$", PLAIN })
  s.fact = s.fact .. "\0" .. out
  for rec in out:gmatch("[^\0]+") do
    local k, v = rec:match("^([^\n]*)\n(.*)$")
    s.values[#s.values + 1] = { key = k or rec, value = v or "" }
  end
  cx.settings[dir] = s
  return s
end

-- Whether credential.<where>.<var> or http.<where>.<var> is about this address.
local function about(key, var, a)
  local low = key:lower()
  if low:sub(-#var - 1) ~= "." .. var then return false end
  local where = key:sub(1, -#var - 2):match("^%a+%.(.+)$")
  if not where then return true end
  local w = address(where) or { host = where:lower(), path = "" }
  local host = "^" .. w.host:gsub("%p", "%%%0"):gsub("%%%*", "[^.]*") .. "$"
  return (w.scheme == nil or w.scheme == a.scheme) and a.host:find(host) ~= nil
    and a.path:sub(1, #w.path) == w.path
end

-- ---- gh ---------------------------------------------------------------------

-- The hosts gh is signed in to and the account active on each -> { host = user
-- or true }, how many. gh keeps its tokens in this same file where there is no
-- keyring, so it is read a character at a time and the value of any other
-- key than `user` is passed over, never put together.
local function gh_accounts()
  local dir = env("GH_CONFIG_DIR") or env("XDG_CONFIG_HOME") and env("XDG_CONFIG_HOME") .. "/gh"
    or env("AppData") and env("AppData") .. "/GitHub CLI" or (env("HOME") or sys.home() or "") .. "/.config/gh"
  local f = io.open(dir .. "/hosts.yml", "rb")
  if not f then return {}, 0 end
  local left, out, n = M.GH_FILE_MAX, {}, 0
  local host, inner
  local function char() left = left - 1; return left >= 0 and f:read(1) or nil end
  local c = char()
  while c do
    local indent, key = 0, {}
    while c == " " do indent = indent + 1; c = char() end
    while c and c ~= ":" and c ~= "\n" do
      if #key < 100 then key[#key + 1] = c end
      c = char()
    end
    local name = table.concat(key):gsub("[\"'\r]", "")
    if c == ":" and indent == 0 then
      host, inner = name:lower(), nil
      if not out[host] then out[host] = true; n = n + 1 end
    elseif c == ":" and host then
      inner = inner or indent
      if indent == inner and name == "user" then
        local v = {}
        c = char()
        while c and c ~= "\n" do
          if #v < 100 then v[#v + 1] = c end
          c = char()
        end
        v = table.concat(v):gsub("[\"'\r]", ""):match("^%s*(.-)%s*$")
        out[host] = v ~= "" and v or true
      end
    end
    while c and c ~= "\n" do c = char() end
    c = c and char()
  end
  f:close()
  return out, n
end

local function gh_login(host)
  local own = host == "github.com" or host:find("%.ghe%.com$") ~= nil
  for _, name in ipairs(own and { "GH_TOKEN", "GITHUB_TOKEN" } or { "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN" }) do
    if env(name) then return "the token in " .. name end
  end
  local user = gh_accounts()[host]
  if type(user) == "string" then return "gh's login " .. clean(user, 60) end
  return user and "gh's login" or "gh, which has no login there"
end

-- The host a gh command talks to: the one it names, else the one the folder's
-- remotes are on, else gh's default.
local function gh_host(cx, dir, repo, host)
  repo = repo or env("GH_REPO")
  if host then return host:lower() end
  if repo then
    local a = address(repo)
    local h = a and a.host or repo:match("^([^/]+)/[^/]+/[^/]+$")
    if h then return h:lower() end
  end
  local known, n = gh_accounts()
  if not repo and dir and sys.stat(dir) == "dir" then
    for _, l in ipairs(lines((ask(cx, dir, { "remote", "-v" })))) do
      local a = address(l:match("^%S+\t(.-) %(%a+%)$") or "")
      if a and known[a.host] then return a.host end
    end
  end
  return (env("GH_HOST") or n == 1 and next(known) or "github.com"):lower()
end

-- ---- one connection of git's ------------------------------------------------

local function by_ssh(s)
  local command, from = env("GIT_SSH_COMMAND"), "GIT_SSH_COMMAND"
  if not command then
    for _, k in ipairs(s.names) do if k:lower() == "core.sshcommand" then command, from = "?", "core.sshCommand" end end
    for _, e in ipairs(s.values) do if e.key:lower() == "core.sshcommand" then command = e.value end end
  end
  if not command then return "with the key ssh picks" end
  local key = (command:match("^%S*ssh%s") and command or ""):match("%s%-i%s*[\"']?([^%s\"']+)")
  return "with the key " .. (key and clean(key, 80) .. " (" .. from .. ")" or "the ssh command in " .. from .. " picks")
end

local function by_http(s, a)
  if a.login then return "with the login in the remote's address" end
  for _, k in ipairs(s.names) do
    if k:lower():sub(1, 5) == "http." and about(k, "extraheader", a) then return "with the header in git's http.extraHeader" end
  end
  local helpers, user, named, read = {}, nil, 0, 0
  for _, k in ipairs(s.names) do if about(k, "helper", a) then named = named + 1 end end
  for _, e in ipairs(s.values) do
    if about(e.key, "username", a) then user = e.value end
    if about(e.key, "helper", a) then
      read = read + 1
      local first = e.value:match("^%S+") or ""
      if first == "" then helpers = {}                 -- git's way to forget the ones before it
      elseif first:sub(1, 1) == "!" then helpers[#helpers + 1] = gh_login(a.host)
      else helpers[#helpers + 1] = "the login " .. clean(first:match("[^/\\]*$"):gsub("^git%-credential%-", ""), 40) .. " keeps" end
    end
  end
  if named > read then helpers[#helpers + 1] = "a credential helper of its own" end
  local home = env("HOME") or sys.home()
  if home and sys.stat(home .. "/.netrc") then helpers[#helpers + 1] = "~/.netrc" end
  local how = #helpers > 0 and "with " .. table.concat(helpers, ", or ") or "with no credential helper"
  if a.user then return how .. ", for the user in the remote's address" end
  return how .. (user and user ~= "" and ", for " .. clean(user, 60) or "")
end

-- Adds what git would use for a remote (nil: the one it takes by itself).
local function connection(cx, what, dir, remote, push)
  if sys.stat(dir) ~= "dir" then       -- made by the command itself: only an address can be told
    if not (remote and address(remote)) then return cx.add(what .. ": the remote is worked out as the command runs", "?") end
    while sys.stat(dir) ~= "dir" do dir = dir:match("^(.+)/[^/]*$") or "/" end
  end
  for _, u in ipairs(addresses(cx, dir, remote or default_remote(cx, dir, push), push)) do
    local a = address(u)
    if a then
      local how
      if a.scheme == "ssh" or a.scheme == "git+ssh" or a.scheme == "ssh+git" then how = "over ssh, " .. by_ssh(settings(cx, dir))
      elseif a.scheme == "https" or a.scheme == "http" then how = "over " .. a.scheme .. ", " .. by_http(settings(cx, dir), a)
      elseif a.scheme == "git" then how = nil         -- no login at all
      else how = "through git's remote helper " .. clean(a.scheme, 40) end
      if how then cx.add(what .. ": " .. shown(a) .. " " .. how, u .. "\0" .. settings(cx, dir).fact) end
    end
  end
end

-- ---- a bash command ---------------------------------------------------------

local function set(s) local t = {}; for w in s:gmatch("%S+") do t[w] = true end; return t end
-- git's commands that connect, and whether they push
local CONNECTS = { push = true, fetch = false, pull = false, clone = false, ["ls-remote"] = false }
-- options that take the next word, before the command and after it
local BEFORE = set("-C -c --git-dir --work-tree --namespace --config-env --exec-path --super-prefix --attr-source")
local AFTER = set("-o --push-option --receive-pack --exec --depth --deepen --shallow-since --shallow-exclude --upload-pack "
  .. "-j --jobs --refmap --server-option --negotiation-tip --filter --sort")
local IN = { clone = set("-b --branch -c --config -u --origin --reference --reference-if-able --template --separate-git-dir --bundle-uri"),
             pull = set("-s --strategy -X --strategy-option") }
-- gh's commands that use no login
local GH_LOCAL = set("help version completion alias config")
-- what a command can set for itself that picks another login
local PICKS = set("GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST GH_REPO GH_CONFIG_DIR "
  .. "GIT_SSH_COMMAND GIT_SSH GIT_ASKPASS SSH_ASKPASS SSH_AUTH_SOCK GIT_DIR HOME XDG_CONFIG_HOME")

local function hidden(w) return w:find("[$`]") ~= nil end
local function into(base, to)
  if not base or not to or to == "-" or hidden(to) then return false end
  if to == "~" or to:sub(1, 2) == "~/" then to = (env("HOME") or sys.home() or "") .. to:sub(2) end
  if to:sub(1, 1) == "/" or to:match("^%a:[/\\]") then return to end
  return base .. "/" .. to
end

-- Where in a command's words git or gh is what runs -> index, name.
local function tool_at(words, plain)
  for _, p in ipairs(plain) do
    local name = p:match("^%S+")
    if name == "git" or name == "gh" then
      for i, w in ipairs(words) do if w:match("[^/\\]*$"):lower() == name then return i, name end end
    end
  end
end

local function command(cx, text, start)
  -- Every folder it may be in by then: a cd counts, and so does the folder
  -- before it, unless the line plainly starts with `cd there &&`.
  local dirs, first, own = { start }, true, {}
  local function each(fn)
    for _, d in ipairs(dirs) do
      if d then fn(d) else cx.add("git: its folder is worked out as the command runs", "?") end
    end
  end
  require("perm").each_command(text, function(words, plain)
    for _, w in ipairs(words) do
      local n = w:match("^([%a_][%w_]*)%+?=") or w
      if PICKS[n] or n:find("^GIT_CONFIG") then own[n] = true end
    end
    if words[1] == "cd" or words[1] == "pushd" then
      local n = #dirs
      local moved = {}
      for i = 1, n do moved[i] = into(dirs[i], words[2]) end
      if first and text:find("^%s*cd%s[^;|&\n]*&&") then dirs = moved
      else for i = 1, math.min(n, M.MAX - n) do dirs[#dirs + 1] = moved[i] end end
    end
    first = false
    local i, name = tool_at(words, plain)
    if not i then return end
    if name == "gh" then
      local sub, repo, host
      for k = i + 1, #words do
        local w, nxt = words[k], words[k + 1]
        if w == "-R" or w == "--repo" then repo = nxt elseif w == "--hostname" then host = nxt end
        repo = w:match("^%-%-repo=(.+)") or w:match("^%-R=?(.+)") or repo
        host = w:match("^%-%-hostname=(.+)") or host
        if not sub and w:find("^%l[%l-]*$") then sub = w end
      end
      if not sub or GH_LOCAL[sub] then return end
      if hidden((repo or "") .. (host or "")) then
        return cx.add("gh " .. sub .. ": the repository is worked out as the command runs", "?")
      end
      return each(function(d) cx.gh("gh " .. sub, d, repo, host) end)
    end
    local at, k = nil, i + 1
    while words[k] and words[k]:sub(1, 1) == "-" do
      local w, nxt = words[k], words[k + 1]
      if w == "-C" then at = nxt or "$" elseif w == "--git-dir" then at = nxt or "$" end
      at = w:match("^%-%-git%-dir=(.+)") or at
      if (w == "-c" or w == "--config-env") and nxt then
        local key = nxt:match("^[^=]*")
        if key:lower():find("^credential%.") or key:lower():find("^http%.") or key:lower():find("^url%.")
          or key:lower():find("^remote%.") or key:lower() == "core.sshcommand" then own["-c " .. clean(key:match("^%a+"), 20)] = true end
      end
      k = k + (BEFORE[w] and 2 or 1)
    end
    local sub = words[k]
    local push = CONNECTS[sub]
    if push == nil then return end
    local remote
    k = k + 1
    while words[k] and not remote do
      local w = words[k]
      if w:find("^%-%-repo") or not push and (w == "--all" or w == "--multiple") then remote = "$" end
      if w:sub(1, 1) ~= "-" then remote = w end
      k = k + ((AFTER[w] or IN[sub] and IN[sub][w]) and 2 or 1)
    end
    each(function(d)
      if at then d = into(d, at) end
      if not d or remote and hidden(remote) then
        return cx.add("git " .. sub .. ": the remote is worked out as the command runs", "?")
      end
      connection(cx, "git " .. sub, d, remote, push)
    end)
  end)
  local names = {}
  for n in pairs(own) do names[#names + 1] = n end
  table.sort(names)
  if #names > 0 and #cx.labels > 0 then
    cx.labels[#cx.labels] = cx.labels[#cx.labels] .. " (the command sets " .. table.concat(names, ", ") .. " itself)"
  end
end

-- ---- which calls ------------------------------------------------------------

-- of(name, input) -> { label, id } | nil: the login a call to this tool goes
-- out with; nil when it uses none. label is for a person. id changes when the
-- address, the account or the way git signs in does, and is made so that
-- nothing can be guessed back from it (auth.approval_id). Raises when it cannot
-- be worked out.
function M.of(name, input)
  input = type(input) == "table" and input or {}
  local facts, seen, more = {}, {}, 0
  local cx = { deadline = uv.hrtime() + M.BUDGET_S * 1000000000, settings = {}, labels = {} }
  function cx.add(label, fact)
    facts[#facts + 1] = label .. "\0" .. tostring(fact)
    if seen[label] then return end
    seen[label] = true
    if #cx.labels < M.MAX then cx.labels[#cx.labels + 1] = label else more = more + 1 end
  end
  function cx.gh(what, dir, repo, host)
    local h = gh_host(cx, dir, repo, host)
    cx.add(what .. ": " .. clean(h, 80) .. " with " .. gh_login(h), h)
  end
  local function str(v) return type(v) == "string" and v ~= "" and v or nil end
  if name == "push" then
    if input.plan == true then return nil end
    local tools = require("tools")
    connection(cx, "git push", str(input.cwd) or tools.project_root() or ".", str(input.remote) or "origin", true)
  elseif name == "pr_comments" or name == "pr_reply" then
    local ops = require("threadops")
    local row = require("threadstore").get(ops.current() or "")
    local prs = row and ops.prs(row) or {}
    local url = #prs > 0 and str(prs[#prs].url)
    if url then cx.gh("gh pr", row.cwd or row.repo, nil, url:match("^https?://([^/]+)/")) end
  elseif name == "tracker" then
    local to = require("tracker_core").goes_to(input)
    if to and to.gh then cx.gh("gh issue", sys.cwd(), str(to.gh)) end
  elseif name == "bash" and str(input.command) and input.command:lower():find("g[ih]") then
    local start = require("tools").bash_dir() or sys.cwd()
    command(cx, input.command, str(input.cwd) and into(start, input.cwd) or start)
  end
  if #cx.labels == 0 then return nil end
  local label = table.concat(cx.labels, "; ") .. (more > 0 and "; and " .. more .. " more" or "")
  return { label = label, id = assert(auth.approval_id(table.concat(facts, "\0\0"))) }
end

return M
