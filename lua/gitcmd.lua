-- gitcmd.lua -- deterministic slash commands for common git tasks, with a MODEL
-- FALLBACK: run the plain git command directly (fast, no tokens), and only when
-- it fails hand the situation to the agent to resolve. Simple stuff stays simple;
-- the model is spent only when there is actually judgement to apply (a rejected
-- push, a rebase conflict, a missing commit message).
--
-- run(name, arg) returns one of:
--   { text = "..." }   -- show this and we're done
--   { run  = "prompt" } -- hand this prompt to the front-end's turn driver
--   nil                 -- not a git command handled here
local M = {}

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end
-- resolved per call so a test (or a reload) can swap the module
local function ship() return require("ship") end

-- words(cmd, arg) -> the [remote [branch]] words of a /push or /sync, or nil
-- and why. Anything a shell would interpret, or an option, is refused rather
-- than guessed at.
local function words(cmd, arg)
  local usage = "; use /" .. cmd .. " [remote [branch]]"
  if arg:find("[;&|<>$`\\\"'(){}*?!#~%[%]\n]") then
    return nil, cmd .. ": refusing shell metacharacters in arguments" .. usage
  end
  local out = {}
  for w in arg:gmatch("%S+") do out[#out + 1] = w end
  if #out > 2 then return nil, cmd .. ": refusing extra arguments" .. usage end
  for _, w in ipairs(out) do
    if w:sub(1, 1) == "-" then return nil, cmd .. ": refusing option " .. w .. usage end
  end
  return out
end

function M.run(name, arg)
  arg = trim(arg)

  if name == "status" then
    return { text = trim(sys.exec("git status --short --branch", 30).out) }

  elseif name == "diff" then
    -- Through the C `git.diff` (argv, no shell): the working tree INCLUDING
    -- untracked files versus a ref. The arg is never spliced into a command:
    -- /diff [ref] [-- path...], where a ref is one word not starting with '-'.
    -- Git-diff options are refused.
    local ref, paths, bad = nil, nil, false
    for w in arg:gmatch("%S+") do
      if paths then paths[#paths + 1] = w
      elseif w == "--" then paths = {}
      elseif ref or w:sub(1, 1) == "-" then bad = true
      else ref = w end
    end
    if bad or (paths and #paths == 0) then
      return { text = "usage: /diff [ref] [-- path...]  -- one ref (default HEAD); "
        .. "git-diff options are not supported here" }
    end
    ref = ref or "HEAD"
    if type(_G.git) ~= "table" or type(_G.git.diff) ~= "function" then
      return { text = "git capability unavailable" }
    end
    local o, err = git.diff(".", ref, paths)
    if o == nil then return { text = trim(err) } end
    o = trim(o)
    return { text = o ~= "" and o or ("(no changes against " .. ref .. ")") }

  elseif name == "commit" then
    if arg == "" then
      -- no message given: this needs judgement, so go straight to the
      -- model to write one from the diff and commit.
      return { run = "Stage all changes (git add -A) and commit them with a "
        .. "concise, conventional commit message you write from the diff. "
        .. "Then show `git log --oneline -1`." }
    end
    -- argv-only through ship (lua/ship.lua): the message is data, never
    -- shell. A human typed this, so it is not gated and not an agent push.
    -- The session id rides along as a Boggart-Session trailer (lua/trailers.lua).
    local s = bog and bog.active_session and bog.active_session()
    local r, err = ship().commit({ cwd = ".", message = arg, session_id = s and s.id or nil })
    if r then
      local n = #(r.files or {})
      return { text = string.format("[%s %s] %s\n %d file%s changed", tostring(r.branch or "?"),
        tostring(r.sha or ""):sub(1, 7), arg, n, n == 1 and "" or "s") }
    end
    return { run = "This git commit failed:\n\n" .. trim(err)
      .. "\n\nResolve it and commit the staged changes with this message: " .. arg }

  elseif name == "push" then
    -- /push [remote [branch]], argv-only
    local ws, why = words("push", arg)
    if not ws then return { text = why } end
    -- the human at the REPL may push the default branch
    local r, err = ship().push({ cwd = ".", remote = ws[1], branch = ws[2], allow_default = true })
    if r then
      return { text = string.format("pushed %s to %s/%s (%s).\n%s", r.branch, r.remote, r.dest or r.branch,
        tostring(r.pushed_sha or ""):sub(1, 7), trim(r.output)) }
    end
    return { run = "git push failed:\n\n" .. trim(err)
      .. "\n\nDiagnose and resolve it -- set the upstream, pull --rebase if the "
      .. "remote moved, or tell me exactly what to do." }

  elseif name == "pr" then
    -- /pr [title]: push the branch and open a pull request with gh, on the
    -- same path (guards, perm, link on the thread) as `boggart thread pr`.
    -- With no title one is made from the commits. A deny rule still holds;
    -- typing the command is the yes an ask wants.
    local r, code, why = require("threadops").pr_here({ cwd = ".", title = arg ~= "" and arg or nil, confirmed = true })
    if r then
      return { text = string.format("%s %s (%s -> %s)", r.existing and "updated" or "opened", tostring(r.url),
        tostring(r.head), tostring(r.base)) }
    end
    if code ~= "internal" then return { text = "pr: " .. trim(why) } end
    return { run = "Opening a pull request failed:\n\n" .. trim(why)
      .. "\n\nDiagnose it and tell me what to do; do not open the pull request another way." }

  elseif name == "sync" then
    -- /sync [remote [branch]]: argv, no shell, with /push's word checks,
    -- network environment and deadline
    local ws, why = words("sync", arg)
    if not ws then return { text = why } end
    local out, code = ship().run_git(".", { "pull", "--rebase", table.unpack(ws) }, ship().NET_TIMEOUT_S, {})
    if out and code == 0 then return { text = "synced.\n" .. trim(out) } end
    return { run = "git pull --rebase failed:\n\n" .. trim(out or code)
      .. "\n\nResolve it (conflicts, a diverged branch, etc.) so the branch is up to date." }
  end

  return nil
end

M.commands = { "status", "diff", "commit", "push", "pr", "sync" }

return M
