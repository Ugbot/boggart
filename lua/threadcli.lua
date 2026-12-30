-- threadcli.lua -- `boggart thread ...`: the thread loop from a shell (BMUX-190).
--
-- A client of the /threads contract (docs/serve-threads-api.md, threads/1)
-- and nothing else. It never calls threadops, threadstore or perm itself, so
-- the CLI cannot drift from what bmux, Studio and a web console see:
--
--   * when a serve is configured (--socket, --url, BOGGART_SERVE_SOCKET,
--     BOGGART_SERVE_URL) or one is found running (a live token file under
--     $BOGGART_HOME/serve/), the CLI talks to it over HTTP;
--   * otherwise it runs the same serve core in this process: control.start on
--     a private unix socket in a 0700 directory, the serve job loop
--     (lua/serveloop.lua), and this client talking to that socket. One code
--     path for the logic either way: the routes in lua/threadapi.lua.
--
-- docs/thread-cli.md is the user-facing reference, including the exit codes.
local json = require("json")
local uv = require("uv")
local transport = require("terminal.transport")

local M = {}

-- ---- exit codes (docs/thread-cli.md) ---------------------------------------
M.EXIT = {
  ok = 0,           -- done; a turn that finished, an op that succeeded
  failed = 1,       -- the turn failed or was cancelled, the op failed, a 5xx
  usage = 2,        -- bad arguments, 400 bad_request, 413 too_large
  not_found = 3,    -- 404: no such thread, ask, op
  refused = 4,      -- 401, 403 forbidden, 428 confirm_required (no --yes)
  conflict = 5,     -- 409: turn_active, busy, conflict, dirty, no_active_turn
  unreachable = 6,  -- the configured serve did not answer
  interrupted = 130,-- Ctrl-C during a turn: the turn was cancelled
}

function M.exit_for(status)
  if status == 400 or status == 413 then return M.EXIT.usage
  elseif status == 404 then return M.EXIT.not_found
  elseif status == 401 or status == 403 or status == 428 then return M.EXIT.refused
  elseif status == 409 then return M.EXIT.conflict end
  return M.EXIT.failed
end

M.USAGE = [[
usage: boggart thread [options] <command> [args]

commands:
  list                      threads (--view active|all|archived|settled|removed,
                            where all is every thread but removed ones;
                            --repo PATH, --state S, --limit N, --q QUERY:
                            title, branch, PR number and message text;
                            "a phrase" matches exactly, every term must match)
  new | open | start        open a thread on its own worktree and branch
                            (--repo PATH (default: .), --project NAME, --title T,
                            --base REF, --branch NAME, --model ID, --provider P,
                            --prompt TEXT, --repos PATH[,PATH]: a worktree on
                            the same branch in each more repository, or
                            --repos project: every other git root of --project,
                            --setup: run the repo's setup command, --trust-setup,
                            --mode MODE, --sandbox MODE, --sandbox-network N as
                            for `mode`); start it from a source with one of
                            --pr N (an open PR: its head branch, linked; a push
                            updates the PR), --issue N (a GitHub issue: its text
                            seeds the first prompt, the PR says Fixes #N),
                            --task KEY (a tracker ticket: branch <key>-<slug>,
                            title, description and criteria seed the prompt);
                            --run sends the seed as the first turn (streamed);
                            --in ID opens it in thread ID's worktree and
                            branch instead (refused while ID runs a turn)
  show <id>                 one thread, with its recent turns
  prompt <id> [text|-]      run a turn and stream it until it ends
                            (text from the arguments, or stdin with - or a pipe;
                            --seed sends the thread's issue or ticket seed first;
                            --queue holds it for the next turn and --steer folds
                            it into the running turn, when one is active
                            (with no serve running both just run it);
                            --attach PATH[,PATH] sends files, stored under the
                            thread; @thread:<id> and #N are references)
  queue <id> [drop|send|edit QID] [text]
                            the follow-ups queued for the thread's next turns;
                            drop removes one, send steers it into the running
                            turn now, edit replaces its text
  children <id>             the child threads the thread's turns spawned
  cancel <id>               cancel the thread's active turn (on a child
                            thread: stop that child)
  diff <id>                 the change against the thread's base
                            (--stat, --file PATH, --turn N, --max-bytes N)
  mode <id> [MODE]          show the thread's permission mode, or set it:
                            auto, edits, smart, manual, chat, plan, or
                            process (follow the serve's mode);
                            --sandbox read-only|workspace-write gives it a
                            sandbox of its own, stricter than the serve's
                            (--sandbox-network deny|loopback|allow with it;
                            --sandbox process takes it away)
  model <id> [MODEL]        show the thread's model, or switch it (a model id,
                            a preset, provider/model; --provider P; serve
                            follows the serve's model); the next turn runs on
                            it with a handoff summary of what came before
  fork <id> --turn N        a new thread from the end of turn N: its own
                            worktree (that turn's files) and branch, the
                            transcript up to there (--title T, --branch NAME);
                            the source is not touched
  move <id> --to-url URL --to-repo PATH
                            move the thread to another serve (another home or
                            machine): its unpushed commits, uncommitted edits
                            and transcript go in a hashed bundle; the target
                            makes the thread in its clone PATH and must show the
                            same diff before this one is marked moved (it then
                            refuses prompts). --to-token T, --to-token-file F
                            or BOGGART_MOVE_TO_TOKEN for the target's token
                            (--to-socket PATH instead of --to-url). The bundle
                            travels through this client over HTTP, so the two
                            serves need no shared filesystem; --branch,
                            --title rename it there. Prints the new thread id
  plan <id> [text|-]        run a read-only plan turn and print the plan; with
                            no text, print the thread's newest plan
  accept <id>               accept the proposed plan: back to the earlier mode,
                            and a turn carries the plan out (streamed)
  reject <id>               drop the proposed plan, back to the earlier mode
  questions <id>            the agent's open questions
  answer <id> KEY|TEXT      answer the open question with an option key or
                            your own words (--question ID names one)
  approvals <id>            pending approval asks
  approve <id> [request]    approve an ask (the only pending one by default)
  deny <id> [request]       deny an ask
  commit <id> [-m MESSAGE]  commit the worktree (Boggart-Thread trailer);
                            without -m the model writes the message
  push <id> [--remote R]    push the thread's branch (never the default branch)
                            (commit, push and pr in a multi-repo thread act on
                            every repository, or --repo NAME; one line per
                            repository, exit 1 when one of them failed)
  turns <id>                the per-turn checkpoints (turn 0 is the start)
  discard <id> [PATH...]    files back to the base: PATH as it was there (a
                            new file is deleted), --hunk PATH:N[,PATH:N] one
                            hunk of the thread diff; --to turn:N for turn N's
                            content (hunks then count in the diff against
                            turn N); worktree only, a pre-reject ref keeps the
                            state before; --yes off a terminal, --force while
                            a turn runs. A hunk is shown before the question;
                            without --yes off a terminal the refusal prints
                            PATH:N@HASH, which names that hunk alone
  revert <id> --turn N      files and conversation back to the end of turn N
                            (--force drops unpushed commits; --discard-foreign
                            drops edits no turn made, each its own yes;
                            --files-only restores the files and keeps a
                            conversation compacted since; asks first on a
                            terminal; off a terminal it needs --yes)
  resume <id>               pick the thread back up (unarchive, resume its
                            session, enter its worktree)
  comment <id> PATH:LINE TEXT
                            a pending review comment on that line of the
                            thread diff (--side old for a removed line)
  comments <id>             the pending comments; --send [TEXT] sends them to
                            the agent as one turn (streamed) and clears them
  history <id>              the transcript (--limit N, --before INDEX)
  events <id>               the thread's event log (--since SEQ)
  archive <id>              archive (unarchive <id> brings it back)
  remove <id>               remove the worktree after a final checkpoint
                            (refs/boggart/<id>/final); keeps the branch unless
                            --delete-branch. Refused while a turn or job drives
                            it, when dirty (--discard throws
                            away uncommitted changes), or with commits on no
                            remote (--force)
  cleanup <id>              after landing: remove worktree and branch, keep one
                            archive ref (--dry-run, --fetch, --discard)
  gc                        clean up landed threads and job worktrees idle for
                            --older-than DAYS (default 7); --dry-run, --fetch,
                            --orphans (delete unclaimed dirs under worktrees/)
  setup <id>                run the repo's setup command (worktree.setup)
                            (--yes to run it, --trust to remember the yes,
                            --retry after a failure)
  pr [open] <id>            push the branch and open a pull request with gh
                            (--title T, --body B|- (stdin), --base REF,
                            --remote R; --yes as for commit); without --title
                            or --body the model writes them from the commits
  pr status <id>            the PR's state, review, mergeability and checks,
                            read through gh now (--cached: the last read)
  pr checks <id>            each CI check; exits 1 when one fails
  pr watch <id> on|off      send a failing check to the agent as a turn
  pr fix <id> [CHECK...]    send the failing checks (with the tail of their
                            logs) to the agent now, streamed
  integrate BRANCH...       merge branches (or thread ids) onto --base in a
                            scratch worktree and report conflicts per branch
                            (--repo PATH, --keep leaves the scratch worktree);
                            --apply moves the base when all merged clean (--yes
                            as for commit)
  merge <id>                merge the PR with gh (--method squash|merge|rebase,
                            --yes as for commit, --force past failing or
                            pending checks, --sha the reviewed commit,
                            --cleanup: remove the worktree and branch after)

options:
  --json                    machine-readable output (one JSON object; prompt
                            writes one JSON event per line)
  --socket PATH             talk to the serve on this private unix socket
  --url http://HOST:PORT    talk to the serve on TCP (token: --token,
                            BOGGART_SERVE_TOKEN, or the token file of the
                            local serve on that loopback host and port)
  --token TOKEN             bearer token for --url
  --local                   run in this process even if a serve is running
  --approvals park|headless how a turn's gated tool calls are answered
  --yes                     a person has said yes: commit/push/pr/revert skip the
                            428 ask
  --detach                  prompt/commit/push/pr: return once accepted (needs a
                            running serve)

exit codes: 0 ok, 1 failed, 2 usage, 3 not found, 4 refused (403/428/401),
            5 conflict (409), 6 serve unreachable, 130 interrupted
]]

-- ---- argument parsing ----------------------------------------------------------
local VALUE = { view = true, repo = true, state = true, limit = true, project = true,
  title = true, base = true, branch = true, model = true, prompt = true, file = true,
  turn = true, ["max-bytes"] = true, message = true, m = true, remote = true,
  before = true, since = true, socket = true, url = true, token = true, approvals = true,
  body = true, ["older-than"] = true, mode = true, question = true, hunk = true, to = true,
  line = true, side = true, method = true, sha = true, pr = true, issue = true, task = true,
  provider = true, ["in"] = true, ["to-url"] = true, ["to-token"] = true, ["to-token-file"] = true, ["to-repo"] = true,
  ["to-socket"] = true, q = true, attach = true, repos = true, sandbox = true, ["sandbox-network"] = true }
local FLAG = { json = true, stat = true, ["local"] = true, yes = true, y = true,
  detach = true, discard = true, help = true, h = true, force = true, ["discard-foreign"] = true, ["delete-branch"] = true,
  ["dry-run"] = true, orphans = true, fetch = true, setup = true, ["trust-setup"] = true, trust = true,
  retry = true, send = true, ["files-only"] = true, cached = true, cleanup = true, run = true, seed = true,
  apply = true, keep = true, queue = true, steer = true }

function M.parse(args)
  local o, pos = {}, {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--" then
      for j = i + 1, #args do pos[#pos + 1] = args[j] end
      break
    end
    local name, inline = a:match("^%-%-?([%w%-]+)=(.*)$")
    if not name then name = a:match("^%-%-([%w%-]+)$") or a:match("^%-(%a)$") end
    if name and (VALUE[name] or FLAG[name]) then
      if VALUE[name] then
        local v = inline
        if v == nil then
          i = i + 1
          v = args[i]
          if v == nil then return nil, "--" .. name .. " needs a value" end
        end
        o[name] = v
      else
        if inline ~= nil then return nil, "--" .. name .. " takes no value" end
        o[name] = true
      end
    elseif a ~= "-" and a:sub(1, 1) == "-" then
      return nil, "unknown option " .. a
    else
      pos[#pos + 1] = a
    end
    i = i + 1
  end
  o.message = o.message or o.m
  o.yes = o.yes or o.y
  o.help = o.help or o.h
  return o, pos
end

-- ---- output --------------------------------------------------------------------
-- Text a model, a repository or a forge wrote can hold escape sequences a
-- terminal would obey, and it is in nearly everything printed here, errors
-- included, so out and errw drop them (tabs and newlines stay). verbatim is
-- for what must not change: JSON, which escapes them, and a patch being piped.
local function clean(s) return require("threadsource").clean(s) end
local function verbatim(s) io.stdout:write(s); io.stdout:flush() end
local function out(s) verbatim(clean(s)) end
-- The text each decoded body came from: --json writes what serve sent, byte
-- for byte, so an empty array stays [] (json.lua decodes it as a plain table).
local RAW = setmetatable({}, { __mode = "k" })
local function errw(s) io.stderr:write(clean(s)); io.stderr:flush() end
local function isnull(v) return v == nil or v == json.null end
-- A title, a name, a reason: on one line, so it cannot pass for the next one.
local function plain(s) return (clean(tostring(s)):gsub("[\t\n]+", " ")) end

-- raw_items(raw, key) -> the source text of each element of the array at the
-- top-level `key` of the JSON object `raw`; {} when there is none. The events
-- inside a stream's replay frame are printed from this (BMUX-231).
function M.raw_items(raw, key)
  local items, depth, from, inside, last = {}, 0, nil, false, nil
  local i = 1
  while true do
    i = raw:find('["{}%[%],:]', i)
    if not i then return items end
    local c = raw:sub(i, i)
    if c == '"' then
      local j = i + 1
      while true do
        j = raw:find('["\\]', j)
        if not j then return items end
        if raw:sub(j, j) == '"' then break end
        j = j + 2
      end
      if depth == 1 then last = raw:sub(i + 1, j - 1) end
      i = j
    elseif c == "{" or c == "[" then
      depth = depth + 1
      if c == "[" and depth == 2 and last == key then inside, from = true, i + 1 end
    else
      if inside and depth == 2 and (c == "," or c == "]") then
        local item = raw:sub(from, i - 1):match("^%s*(.-)%s*$")
        if item ~= "" then items[#items + 1] = item end
        from = i + 1
        if c == "]" then return items end
      end
      if c == "}" or c == "]" then depth = depth - 1 end
    end
    i = i + 1
  end
end
local function interactive()
  local okg, k0 = pcall(uv.guess_handle, 0)
  local okg2, k2 = pcall(uv.guess_handle, 2)
  return okg and okg2 and k0 == "tty" and k2 == "tty"
end

-- ---- the connection --------------------------------------------------------------
-- The token file a serve writes for its generated token (<port>.token, the
-- bare token) and the host it is bound to (<port>.host beside it; nil for a
-- serve that predates it).
local function first_word(path)
  local f, _, errno = io.open(path, "r")
  if not f then return nil, errno == 1 or errno == 13 end -- EPERM, EACCES
  local s = f:read("l"); f:close()
  return s and s:match("^%s*(%S+)%s*$")
end
local function read_token_file(path)
  local tok, refused = first_word(path)
  if not tok then return nil, nil, refused end
  return tok, first_word((path:gsub("%.token$", ".host")))
end
-- The sandbox an agent's commands run in keeps the owner's token from them
-- (jail.guard). Said here, or the command would go on to run in this process.
local SANDBOXED = "this command runs in an agent's sandbox, which keeps a serve's token from it: "
  .. "it cannot act as the owner"

local function is_loopback(h)
  return h == "::1" or (type(h) == "string" and h:match("^127%.%d+%.%d+%.%d+$") ~= nil)
end
M.is_loopback = is_loopback

-- May the local serve's token file (written by a serve bound to `bound`, nil
-- for an older file) be sent to `host` (from --url, on the same port)? Only to
-- a loopback host that is the listener that wrote it: the same host, or the
-- matching loopback for a wildcard bind; an old file without a host only to
-- 127.0.0.1, the default bind. Never to a non-loopback host: a token for one
-- of those must be given explicitly (--token, BOGGART_SERVE_TOKEN) (BMUX-228).
function M.token_file_matches(host, bound)
  if not is_loopback(host) then return false end
  if bound == nil then return host == "127.0.0.1" end
  if bound == "localhost" then bound = "127.0.0.1" end
  if bound == host then return true end
  if bound == "0.0.0.0" then return host:match("^127%.") ~= nil end
  if bound == "::" then return true end
  return false
end

-- Where a client on this machine reaches a serve bound to `bound`: the bound
-- loopback itself, 127.0.0.1 for an IPv4 wildcard, ::1 for an IPv6 one; nil
-- for a serve bound to a non-loopback address (not auto-discovered).
local function local_host_for(bound)
  if bound == nil or bound == "localhost" or bound == "0.0.0.0" then return "127.0.0.1" end
  if bound == "::" then return "::1" end
  if is_loopback(bound) then return bound end
  return nil
end

-- The token `boggart connect --pair` keeps for one serve, by its exact host
-- and port (BMUX-316): nil without a data directory.
function M.paired_token_path(host, port)
  if not bog.userdir then return nil end
  return bog.userdir .. "/serve/remotes/" .. host:lower():gsub(":", "-") .. "_" .. port .. ".token"
end

-- url_token(host, port) -> token | nil: with none given, the token file the
-- local serve on that port wrote, else the one a pairing left
function M.url_token(host, port)
  if not bog.userdir then return nil end
  local tok, bound = read_token_file(bog.userdir .. "/serve/" .. port .. ".token")
  if tok and M.token_file_matches(host, bound) then return tok end
  return first_word(M.paired_token_path(host, port))
end

local function parse_url(u)
  local host, port = u:match("^http://%[([%x:]+)%]:(%d+)/?$")
  if not host then host, port = u:match("^http://([%w%.%-]+):(%d+)/?$") end
  if not host then return nil end
  if host == "localhost" then host = "127.0.0.1" end
  port = math.tointeger(tonumber(port))
  if not port or port < 1 or port > 65535 then return nil end
  return host, port
end

-- Await a callback inside the scheduler: `start(cb)` begins the work and
-- returns a handle; the actor parks on "proc" so the loop sleeps in uv.run
-- until a handle fires.
local function await(start)
  local done, res = false, nil
  local handle = start(function(...) res = table.pack(...); done = true end)
  while not done do coroutine.yield("proc", handle) end
  return table.unpack(res, 1, res.n)
end

local function sleep(s) require("proc").sleep(s) end

local Conn = {}
Conn.__index = Conn

-- call(method, path, body?, timeout_ms?) -> status, decoded body | nil, transport error
function Conn:call(method, path, body, timeout_ms)
  local okr, why, raw, status = pcall(await, function(cb)
    return transport.request({ socket = self.socket, tcp = self.tcp, token = self.token,
      method = method, path = path, body = body ~= nil and json.encode(body) or nil,
      timeout_ms = timeout_ms or 60000 }, cb)
  end)
  if not okr then return nil, { kind = "request", message = tostring(why) } end
  if why then return nil, why end
  local okj, dec = pcall(json.decode, raw or "")
  if not okj or type(dec) ~= "table" then
    dec = { error = tostring(raw or ""):gsub("%s+$", ""), code = "http_" .. tostring(status) }
  else
    RAW[dec] = raw
  end
  return status, dec
end

-- stream(path, on_event) -> op. on_event(name, decoded) for every SSE frame;
-- on_close(why) once it ends.
function Conn:stream(path, on_event, on_close)
  local okr, op = pcall(transport.request, { socket = self.socket, tcp = self.tcp, token = self.token,
    method = "GET", path = path, stream = true, timeout_ms = 15000,
    on_event = function(name, raw)
      local okj, dec = pcall(json.decode, raw)
      if okj and type(dec) == "table" then RAW[dec] = raw; on_event(name, dec) end
    end }, function(why, raw, status)
      on_close(why or { kind = "http", status = status, message = tostring(raw or "stream ended") })
    end)
  if not okr then on_close({ kind = "request", message = tostring(op) }); return nil end
  return op
end

local function new_conn(t) return setmetatable(t, Conn) end
-- `boggart connect` (lua/connect.lua, BTEAM-21) is a client of the same serve
-- over the same transport; it shares the connection and the token rules.
M.new_conn, M.parse_url, M.read_token_file = new_conn, parse_url, read_token_file

-- Which serve to talk to: explicit flags, then the environment, then a running
-- serve found by its token file. nil means run in-process.
local function find_serve(o)
  if o["local"] then
    if o.socket or o.url then return nil, "--local cannot be combined with --socket or --url" end
    return nil
  end
  local socket = o.socket or os.getenv("BOGGART_SERVE_SOCKET")
  if socket and socket ~= "" then
    if socket:sub(1, 1) ~= "/" then socket = uv.cwd() .. "/" .. socket end
    if #socket > 91 then return nil, "socket path too long (91 bytes at most): " .. socket end
    return new_conn({ socket = socket, where = socket, explicit = true })
  end
  local url = o.url or os.getenv("BOGGART_SERVE_URL")
  local token = o.token or os.getenv("BOGGART_SERVE_TOKEN")
  if token == "" then token = nil end
  if url and url ~= "" then
    local host, port = parse_url(url)
    if not host then return nil, "--url must look like http://127.0.0.1:PORT" end
    if not token then token = M.url_token(host, port) end
    return new_conn({ tcp = { host = host, port = port }, token = token, where = url, explicit = true })
  end
  -- a serve started with a generated token keeps it in serve/<port>.token
  -- while it runs: try each, newest first, and take the first that answers
  if not bog.userdir then return nil end
  local dir = bog.userdir .. "/serve"
  local found = {}
  local h, _, errname = uv.fs_scandir(dir)
  local refused = errname == "EPERM" or errname == "EACCES"
  while h do
    local name = uv.fs_scandir_next(h)
    if not name then break end
    local port = name:match("^(%d+)%.token$")
    if port then
      local st = uv.fs_stat(dir .. "/" .. name)
      found[#found + 1] = { port = math.tointeger(tonumber(port)), mtime = st and st.mtime and st.mtime.sec or 0 }
    end
  end
  table.sort(found, function(a, b) return a.mtime > b.mtime end)
  for _, f in ipairs(found) do
    local tok, bound, no = read_token_file(dir .. "/" .. f.port .. ".token")
    refused = refused or no
    local lhost = local_host_for(bound)
    if tok and f.port and lhost then
      local c = new_conn({ tcp = { host = lhost, port = f.port }, token = tok,
        where = (lhost:find(":", 1, true) and "http://[" .. lhost .. "]:" or "http://" .. lhost .. ":") .. f.port })
      local status = c:call("GET", "/health", nil, 1500)
      if status == 200 then return c end
    end
  end
  if refused then return nil, SANDBOXED end
  return nil
end

-- ---- in-process serve ----------------------------------------------------------
local function private_dir()
  local pid = uv.os_getpid()
  local tag = string.format("%d-%06x", pid, math.random(0, 0xffffff))
  local candidates = {}
  if bog.userdir then candidates[#candidates + 1] = bog.userdir .. "/run/cli-" .. tag end
  candidates[#candidates + 1] = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/bgt-" .. tag
  candidates[#candidates + 1] = "/tmp/bgt-" .. tag
  for _, dir in ipairs(candidates) do
    if #dir + 2 <= 91 then
      local parent = dir:match("^(.*)/[^/]+$")
      if parent and parent ~= "" then pcall(sys.mkdir_p, parent) end
      if uv.fs_mkdir(dir, 448) then
        pcall(sys.chmod, dir, 448)
        return dir
      end
    end
  end
  return nil, "no private directory for the in-process socket"
end

local function start_local(o)
  local dir, why = private_dir()
  if not dir then return nil, why end
  local control = require("control")
  -- the CLI renders tool calls from the thread's events; the REPL's own
  -- "» tool" line on stdout would land in the middle of --json output
  bog.log_tool = function() end
  -- boot leaves the opt-in gateway client to us: turns run here from now on
  if bog.mode == "thread" then bog.try(bog.gestalt.register) end
  bog.activate_agents()
  bog.new_session()
  local sock = dir .. "/s"
  -- no auto cleanup timer: that is the long-running serve's job, not a CLI command's
  local srv, url = control.start({ socket = sock, auto_cleanup = false })
  if not srv then
    pcall(uv.fs_rmdir, dir)
    return nil, "could not start the in-process serve: " .. tostring(url)
  end
  -- the user's MCP servers are for turns: connected before the first one, not
  -- for a list or a diff (BMUX-354)
  local loop = require("serveloop").start({ control = control, actor = "serve:cli",
    before_first_turn = bog.mode == "thread" and function() bog.try(bog.mcphost.load) end or nil })
  local conn = new_conn({ socket = sock, where = "in-process", in_process = true })
  conn.close = function()
    loop:stop("shutdown")
    -- let the loop actor see the stop and cancel a parked turn
    for _ = 1, 100 do
      if loop:done() then break end
      sleep(0.02)
    end
    control.stop()
    os.remove(sock .. ".lock")
    os.remove(sock)
    pcall(uv.fs_rmdir, dir)
  end
  return conn
end
-- `boggart acp` (lua/acp.lua) runs its sessions on this same in-process serve
-- core: one contract, one turn loop, one approval path.
M.start_local = start_local

-- ---- commands --------------------------------------------------------------------
local C = {}

local function esc(s)
  return (tostring(s):gsub("[^%w%-_%.~]", function(ch) return string.format("%%%02X", ch:byte()) end))
end

local function qs(t)
  local parts = {}
  for _, k in ipairs(t) do
    local v = t[k]
    if v ~= nil then parts[#parts + 1] = k .. "=" .. esc(v) end
  end
  return #parts > 0 and ("?" .. table.concat(parts, "&")) or ""
end

-- Report an API refusal and return its exit code.
local function refusal(ctx, status, body)
  body = type(body) == "table" and body or {}
  -- the API's hint names its query string; the CLI's spelling is a flag
  if ctx.cmd == "remove" and body.code == "dirty" then
    body = { error = "the thread has uncommitted changes; run again with --discard to throw them away",
      code = body.code }
  end
  if ctx.o.json then
    verbatim(json.encode({ error = body.error or "request failed", code = body.code, status = status }) .. "\n")
  else
    errw("boggart thread: " .. tostring(body.error or ("HTTP " .. tostring(status)))
      .. (body.code and (" (" .. body.code .. ")") or "") .. "\n")
  end
  return M.exit_for(status)
end

local function unreachable(ctx, why)
  local msg = "cannot reach serve at " .. tostring(ctx.conn.where) .. ": " .. tostring(why and why.message or why)
  if ctx.o.json then verbatim(json.encode({ error = msg, code = "unreachable" }) .. "\n")
  else errw("boggart thread: " .. msg .. "\n") end
  return M.EXIT.unreachable
end

-- api(ctx, method, path, body, want) -> body | nil, exit code. want is the
-- success status (or a set of them).
local function api(ctx, method, path, body, want)
  local status, dec = ctx.conn:call(method, path, body)
  if not status then return nil, unreachable(ctx, dec) end
  local okst = want == nil and (status >= 200 and status < 300)
    or (type(want) == "table" and want[status]) or status == want
  if not okst then return nil, refusal(ctx, status, dec), status, dec end
  return dec, nil, status
end

local function emit_json(body)
  local sent = RAW[body]
  verbatim((sent and sent:gsub("%s+$", "") or json.encode(body)) .. "\n")
end

local function need_id(ctx, pos)
  local id = pos[1]
  if not id then
    errw("boggart thread " .. ctx.cmd .. ": a thread id is required\n")
    return nil
  end
  return id
end

local function diff_text(d)
  if isnull(d) or type(d) ~= "table" then return "?" end
  return string.format("%d file%s +%d -%d", d.files or 0, (d.files == 1) and "" or "s", d.added or 0, d.removed or 0)
end

local function ago(t)
  t = tonumber(t)
  if not t then return "-" end
  local s = os.time() - t
  if s < 60 then return s .. "s" elseif s < 3600 then return math.floor(s / 60) .. "m"
  elseif s < 86400 then return math.floor(s / 3600) .. "h" end
  return math.floor(s / 86400) .. "d"
end

-- An in-process serve has just started, so its dirty and diff caches are
-- empty (null) until git answers; a one-shot read waits briefly for them
-- instead of always printing "?". A long-running serve answers from cache.
local function settled_get(ctx, path, field)
  local body, code = api(ctx, "GET", path, nil, 200)
  if not body or not ctx.conn.in_process then return body, code end
  for _ = 1, 50 do
    local list = field == "threads" and body.threads or { body.thread }
    local waiting = false
    for _, t in ipairs(list or {}) do
      if type(t) == "table" and (t.diff == json.null or t.dirty == json.null)
        and t.state ~= "removed" then waiting = true end
    end
    if not waiting then break end
    sleep(0.1)
    local b2, c2 = api(ctx, "GET", path, nil, 200)
    if not b2 then return b2, c2 end
    body = b2
  end
  return body
end

function C.list(ctx, pos)
  local o = ctx.o
  local q = { "view", "repo", "state", "limit", "q", view = o.view, repo = o.repo, state = o.state, limit = o.limit,
    q = o.q }
  local body, code = settled_get(ctx, "/threads" .. qs(q), "threads")
  if not body then return code end
  if o.json then emit_json(body); return 0 end
  local rows = body.threads or {}
  if #rows == 0 then
    out((o.view == nil or o.view == "active" or o.view == "all")
      and "no threads (removed ones: --view removed)\n" or "no threads\n")
    return 0
  end
  for _, t in ipairs(rows) do
    local flag = (not isnull(t.active_turn)) and "*" or ((t.pending_approvals or 0) > 0 and "?" or " ")
    out(string.format("%s %-22s %-8s %-20s %4s  %-28s %s\n", flag, t.id, t.state,
      diff_text(t.diff), ago(t.last_activity), plain(t.branch or "-"), plain(t.title or "")))
  end
  return 0
end

local function show_thread(t)
  local lines = {
    { "id", t.id }, { "title", t.title }, { "state", t.state }, { "repo", t.repo },
    { "worktree", t.cwd }, { "branch", t.branch }, { "base", tostring(t.base or "-") .. " "
      .. tostring(isnull(t.base_sha) and "" or (t.base_sha or ""):sub(1, 12)) },
    { "session", isnull(t.sid) and "-" or t.sid }, { "turns", t.turns },
    { "diff", diff_text(t.diff) },
    { "dirty", isnull(t.dirty) and "?" or (t.dirty and ("yes, " .. tostring(t.dirty_files) .. " file(s)") or "no") },
    { "active turn", isnull(t.active_turn) and "-" or (t.active_turn.id .. " " .. t.active_turn.state) },
    { "mode", isnull(t.perm_mode) and ("(serve) " .. tostring(t.effective_mode or "?")) or t.perm_mode },
    { "sandbox", (isnull(t.sandbox) and "(serve) " or "") .. require("jail").text(t.effective_sandbox) },
    { "model", isnull(t.model) and ("(serve) " .. tostring(isnull(t.effective_model) and "?" or t.effective_model))
      or (isnull(t.provider) and t.model or (tostring(t.provider) .. "/" .. tostring(t.model))) },
    { "forked from", type(t.forked_from) == "table" and (tostring(t.forked_from.thread) .. " @ turn "
      .. tostring(t.forked_from.turn)) or nil },
    { "plan", (isnull(t.plan) or type(t.plan) ~= "table") and "-" or tostring(t.plan.state) },
    { "approvals", t.pending_approvals or 0 },
    { "questions", t.pending_questions or 0 },
    { "op", isnull(t.op) and "-" or (t.op.kind .. " " .. t.op.state) },
  }
  for _, l in ipairs(lines) do
    if l[1] ~= "forked from" or l[2] ~= nil then
      out(string.format("%-12s %s\n", l[1], plain(l[2] == nil and "-" or l[2])))
    end
  end
  if type(t.recent_turns) == "table" and #t.recent_turns > 0 then
    out("recent turns:\n")
    for _, r in ipairs(t.recent_turns) do
      out(string.format("  %s %s%s\n", r.id, r.state, isnull(r.error) and "" or (": " .. tostring(r.error):sub(1, 200))))
    end
  end
end

-- The thread's turns from what is durable: its per-turn checkpoints
-- (GET /threads/:id/turns) and, for each, the prompt that opened it from the
-- transcript (GET /threads/:id/history). Used when the serve has no turn
-- summaries for the thread (BMUX-242): a thread whose turns ran before
-- summaries were stored, or whose summaries were lost, still lists them.
M.SHOW_TURNS = 10
local function durable_turns(ctx, id)
  local tb = api(ctx, "GET", "/threads/" .. esc(id) .. "/turns", nil, 200)
  local turns = {}
  for _, t in ipairs(type(tb) == "table" and type(tb.turns) == "table" and tb.turns or {}) do
    if math.tointeger(t.n) and t.n >= 1 then turns[#turns + 1] = t end
  end
  if #turns == 0 then return {} end
  local hb = api(ctx, "GET", "/threads/" .. esc(id) .. "/history?limit=1000", nil, 200)
  local items = type(hb) == "table" and type(hb.items) == "table" and hb.items or {}
  local lines, prev = {}, 0
  local all = type(tb.turns) == "table" and tb.turns or {}
  for _, t in ipairs(all) do
    if t.n == 0 then prev = math.tointeger(t.messages) or 0 end
  end
  for _, t in ipairs(turns) do
    local upto = math.tointeger(t.messages) or prev
    local prompt
    for _, it in ipairs(items) do
      local ix = math.tointeger(it.index)
      if it.kind == "user" and ix and ix > prev and ix <= upto then prompt = it.text; break end
    end
    lines[#lines + 1] = string.format("  turn %d %s%s", t.n, tostring(isnull(t.sha) and "" or (t.sha or "")):sub(1, 7),
      prompt and ("  > " .. tostring(prompt):gsub("%s+", " "):sub(1, 120)) or "")
    prev = upto
  end
  while #lines > M.SHOW_TURNS do table.remove(lines, 1) end
  return lines
end

function C.show(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = settled_get(ctx, "/threads/" .. esc(id), "thread")
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  show_thread(body.thread)
  local t = body.thread
  if not (type(t.recent_turns) == "table" and #t.recent_turns > 0) and (math.tointeger(t.turns) or 0) > 0 then
    local lines = durable_turns(ctx, t.id or id)
    if #lines > 0 then out("turns:\n" .. table.concat(lines, "\n") .. "\n") end
  end
  return 0
end

-- ---- turns -------------------------------------------------------------------------
local function prompt_text(ctx, pos, first)
  local parts = {}
  for i = first, #pos do parts[#parts + 1] = pos[i] end
  local text = table.concat(parts, " ")
  local piped = not interactive() and uv.guess_handle(0) ~= "tty"
  if text == "-" or (text == "" and piped) then text = io.read("a") or "" end
  return text
end

-- tty_line(over) -> a line typed on the terminal ("" at its end), or nil once
-- over() says nobody wants it any more. The terminal is a uv handle, so the
-- event stream (and an in-process serve) goes on while the prompt waits.
local tty_rest = ""
local function tty_line(over)
  local h = uv.new_tty(0, true)
  if not h then return io.read("l") or "" end
  local eof = false
  h:read_start(function(rerr, data)
    if data then tty_rest = tty_rest .. data end
    if rerr or not data then eof = true end
  end)
  local line
  while true do
    -- first: an answer typed after the ask was settled is not an answer
    if over() then tty_rest = ""; break end
    local a, b = tty_rest:find("\r?\n")
    if a then line = tty_rest:sub(1, a - 1); tty_rest = tty_rest:sub(b + 1); break end
    if eof then line = tty_rest; tty_rest = ""; break end
    coroutine.yield("proc", h)
  end
  h:read_stop(); h:close()
  return line
end

local function answer_ask(ctx, id, ask, over)
  errw(string.format("\napproval: %s %s\n", plain(ask.tool or "?"), plain(ask.summary or "")))
  if not isnull(ask.why) and ask.why then errw("  why: " .. plain(ask.why) .. "\n") end
  errw("approve? [y/N] ")
  local line = tty_line(over)
  if not line then errw("\n[approval " .. tostring(ask.request_id) .. " settled elsewhere]\n"); return end
  local decision = line:match("^%s*[yY]") and "approve" or "deny"
  local status, dec = ctx.conn:call("POST", "/threads/" .. esc(id) .. "/approvals/" .. esc(ask.request_id),
    { decision = decision })
  if status ~= 200 then
    errw("  could not answer: " .. tostring(type(dec) == "table" and (dec.error or dec.message) or status) .. "\n")
  end
end

-- Show an agent question (BMUX-197); on a terminal, read the answer.
local function question_text(d)
  local lines = { "question: " .. plain(d.prompt or "?") }
  for _, o in ipairs(type(d.options) == "table" and d.options or {}) do
    lines[#lines + 1] = string.format("  %s) %s", tostring(o.key), plain(o.label))
  end
  return table.concat(lines, "\n") .. "\n"
end

local function answer_body(text)
  text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return { cancel = true } end
  if #text == 1 and text:match("^%w$") then return { key = text:lower() } end
  return { text = text }
end

local function answer_question(ctx, id, d, over)
  errw("\n" .. question_text(d))
  errw(d.allow_input and "answer (a letter, or your own words; empty dismisses): " or "answer (a letter): ")
  local line = tty_line(over)
  if not line then errw("\n[question " .. tostring(d.id) .. " settled elsewhere]\n"); return end
  local status, dec = ctx.conn:call("POST", "/threads/" .. esc(id) .. "/questions/" .. esc(d.id), answer_body(line))
  if status ~= 200 then
    errw("  could not answer: " .. tostring(type(dec) == "table" and (dec.error or dec.message) or status) .. "\n")
  end
end

-- Follow one turn on the thread's event stream until it ends. Returns the
-- turn object as the API last described it.
--
-- start_turn() -> the accepted turn (taken(body)), or nil and an exit code. A
-- prompt queued behind an older one has no turn yet, only its item: the turns
-- before it are waited for (their asks are still asked, their text goes to
-- stderr) and the one that sends it is the one followed.
local function taken(body)
  if body.delivery ~= "queue" then return body.turn end
  errw("note: a prompt from before the restart had not run; it runs first and yours is queued after it\n")
  return { waiting = body.item.id }
end
local function follow_turn(ctx, id, start_turn)
  local o = ctx.o
  -- 1. where the log is now, so the stream replays nothing older
  local log, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/events/log?since=9007199254740991", nil, 200)
  if not log then return nil, code end
  local pending, closed, ready = {}, nil, false
  local stream = ctx.conn:stream("/threads/" .. esc(id) .. "/events?since=" .. tostring(log.last_seq or 0),
    function(name, ev)
      if name == "message" and ev.type == "replay" then
        ready = true
        -- each event as serve wrote it, so --json prints its [] as []
        local raws = o.json and RAW[ev] and M.raw_items(RAW[ev], "events") or {}
        for i, e in ipairs(ev.events or {}) do RAW[e] = raws[i]; pending[#pending + 1] = e end
      else
        pending[#pending + 1] = ev
      end
    end, function(why) closed = why or true end)
  local function wait_until(pred)
    while not pred() do coroutine.yield("proc", stream) end
  end
  if stream then wait_until(function() return ready or closed end) end
  -- 2. the turn itself
  local turn, accepted, status, dec = nil, nil, nil, nil
  turn, accepted, status, dec = start_turn()
  if not turn then
    if stream then stream:cancel() end
    return nil, accepted
  end
  local tid, waiting = turn.id, turn.waiting
  if o.json then
    emit_json({ type = "accepted", thread_id = id, turn = (not waiting) and turn or nil, item = waiting })
  end
  local result, interrupted, cancel_sent = nil, false, false
  local function not_sent(why)
    result = { id = waiting, state = "not started", error = why }
  end
  local STILL = "it is still queued; `boggart thread queue " .. id .. "` lists it"
  local sigint = uv.new_signal()
  pcall(function() sigint:start("sigint", function() interrupted = true end) end)
  -- the answer as it streams: an escape cut by the end of a delta waits for
  -- the next one, and end_text prints what is left and ends the line
  local text_open, text = false, require("threadsource").cleaner()
  local function end_text()
    if text_open then out(text() .. "\n"); text_open = false end
  end
  -- is a prompt on the terminal out of date: its ask or question settled
  -- elsewhere or expired, the turn over, or ctrl-c?
  local function settled(key, value, names)
    return function()
      if interrupted then return true end
      for _, e in ipairs(pending) do
        local d = type(e.data) == "table" and e.data or {}
        if names[e.event] and d[key] == value then return true end
        if e.event == "thread:turn_end" and type(d.turn) == "table" and d.turn.id == tid then return true end
      end
      return false
    end
  end
  local function ask_person(d)
    answer_ask(ctx, id, d, settled("request_id", d.request_id, { ["permission:resolved"] = true }))
  end
  local function question_person(d)
    answer_question(ctx, id, d, settled("id", d.id, { ["question:answered"] = true, ["question:expired"] = true,
      ["question:resolved"] = true }))
  end
  local function handle(ev)
    local name, d = ev.event, type(ev.data) == "table" and ev.data or {}
    if o.json then emit_json(ev) end
    if name == "thread:turn_end" and type(d.turn) == "table" and d.turn.id == tid then
      if not waiting then result = d.turn
      elseif d.turn.state == "cancelled" or d.turn.state == "interrupted" then
        not_sent("the turn before it was " .. d.turn.state .. "; " .. STILL)
      end
      return
    end
    if waiting then
      local item = type(d.item) == "table" and d.item.id or nil
      if name == "thread:turn_queued" and type(d.turn) == "table" then
        tid = d.turn.id
        if d.turn.item == waiting then waiting = nil end
      elseif name == "thread:followup_sent" and d.steered and item == waiting then
        waiting = nil   -- someone steered it into the turn that is running
      elseif name == "thread:followup_removed" and item == waiting then
        not_sent("it was removed from the queue")
      elseif name == "thread:followup_blocked" then
        not_sent("the thread could not start its next turn; " .. STILL)
      end
      if result then return end
    end
    if o.json then
      if name == "permission:ask" and o.ask_interactive then ask_person(d) end
      if name == "question:asked" and o.ask_interactive then question_person(d) end
      return
    end
    if name == "turn:text" and type(d.text) == "string" then
      if waiting then errw(d.text) else verbatim(text(d.text)); text_open = true end
    elseif name == "tool:before" then
      end_text()
      errw("[tool] " .. tostring(d.name or "?") .. "\n")
    elseif name == "tool:refused" then
      errw("[refused] " .. tostring(d.name or "?") .. ": " .. plain(d.reason or ""):sub(1, 200) .. "\n")
    elseif name == "turn:error" then
      errw("[error] " .. plain(d.message or "") .. "\n")
    elseif name == "permission:ask" then
      end_text()
      if o.ask_interactive then ask_person(d)
      else
        errw(string.format("[approval needed] %s %s\n  answer with: boggart thread approve %s %s  (or deny)\n",
          plain(d.tool or "?"), plain(d.summary or ""), id, tostring(d.request_id)))
      end
    elseif name == "question:asked" then
      end_text()
      if o.ask_interactive then question_person(d)
      else
        errw("[question] " .. question_text(d) .. "  answer with: boggart thread answer " .. id .. " <key|text>\n")
      end
    elseif name == "question:expired" then
      errw("[question expired] " .. tostring(d.id) .. ": " .. plain(d.reason or "") .. "\n")
    elseif name == "thread:mode" then
      errw("[mode] " .. tostring(isnull(d.mode) and ("serve " .. tostring(d.effective)) or d.mode)
        .. (isnull(d.sandbox) and "" or (", sandbox " .. plain(require("jail").text(d.sandbox)))) .. "\n")
    elseif name == "permission:resolved" and d.decision == "expired" then
      errw("[approval expired] " .. tostring(d.request_id) .. ": " .. plain(d.reason or "") .. "\n")
    elseif name == "thread:turn_cancel_requested" then
      errw("[cancel requested]\n")
    end
  end
  -- 3. events until our turn ends; polling if the stream drops
  while not result do
    if interrupted and not cancel_sent then
      cancel_sent = true
      errw("\ncancelling the turn...\n")
      ctx.conn:call("POST", "/threads/" .. esc(id) .. "/cancel", { turn = tid })
    end
    if #pending > 0 then
      -- one at a time: what is still in `pending` tells a prompt it is stale
      handle(table.remove(pending, 1))
    elseif closed or not stream then
      -- the stream ended: ask the thread directly
      local st, b = ctx.conn:call("GET", "/threads/" .. esc(id))
      if st == 200 and type(b.thread) == "table" then
        local at = b.thread.active_turn
        if waiting then
          -- the turn that took it off the queue says so
          local mine = not isnull(at) and at.item == waiting and at or nil
          for _, r in ipairs(b.thread.recent_turns or {}) do if r.item == waiting then mine = r end end
          if mine then tid, waiting = mine.id, nil
          elseif isnull(at) then not_sent("the turn before it ended; " .. STILL)
          else tid = at.id end
        end
        if not waiting and (isnull(at) or at.id ~= tid) then
          for _, r in ipairs(b.thread.recent_turns or {}) do if r.id == tid then result = r end end
          result = result or { id = tid, state = "unknown" }
        end
      elseif not st then
        result = { id = tid, state = "unknown", error = "serve went away" }
      end
      if not result then sleep(0.3) end
    else
      coroutine.yield("proc", stream)
    end
  end
  if stream then stream:cancel() end
  pcall(function() sigint:stop(); sigint:close() end)
  end_text()
  return result, nil, interrupted
end

local function turn_exit(ctx, turn, interrupted)
  if ctx.o.json then emit_json({ type = "result", turn = turn })
  else
    if turn.state ~= "done" then
      errw("turn " .. tostring(turn.id) .. " " .. tostring(turn.state)
        .. (isnull(turn.error) and "" or (": " .. tostring(turn.error))) .. "\n")
    end
  end
  if interrupted then return M.EXIT.interrupted end
  return turn.state == "done" and M.EXIT.ok or M.EXIT.failed
end

local function approvals_mode(ctx)
  local a = ctx.o.approvals
  if a and a ~= "park" and a ~= "headless" then return nil end
  if a then return a end
  -- nobody else can answer an in-process ask unless a person is here
  if ctx.conn.in_process and not interactive() then return "headless" end
  return "park"
end

-- --attach PATH[,PATH...] (BMUX-219): files sent with the prompt, stored
-- under the thread by the serve; text as content, anything else as base64
local function read_attachments(spec)
  if spec == nil then return nil end
  local out = {}
  for path in tostring(spec):gmatch("[^,]+") do
    local f = io.open(path, "rb")
    if not f then return nil, "cannot read " .. path end
    local data = f:read("a"); f:close()
    local name = path:match("([^/]+)$") or path
    if not data:find("%z") and utf8.len(data) then out[#out + 1] = { name = name, content = data }
    else out[#out + 1] = { name = name, content_base64 = require("b64").encode(data) } end
  end
  return out
end

-- --detach: the id of the turn, or of the queued item when an older prompt
-- runs first
local function print_accepted(ctx, body)
  if ctx.o.json then emit_json(body); return end
  local t = taken(body)
  out(tostring(t and (t.waiting or t.id)) .. "\n")
end

local function run_prompt(ctx, id, text, seed)
  local o = ctx.o
  local mode = approvals_mode(ctx)
  if not mode then errw("boggart thread: --approvals must be park or headless\n"); return M.EXIT.usage end
  local atts, awhy = read_attachments(o.attach)
  if o.attach and not atts then errw("boggart thread prompt: " .. tostring(awhy) .. "\n"); return M.EXIT.usage end
  o.ask_interactive = mode == "park" and interactive()
  if o.queue and o.steer then errw("boggart thread prompt: --queue or --steer, not both\n"); return M.EXIT.usage end
  -- with no serve there is no running turn to wait for or steer, and nothing
  -- left behind to run it: it is run and followed like any prompt
  if (o.queue or o.steer) and not ctx.conn.in_process then
    -- a follow-up (BMUX-196): queued or steered while a turn is active; with
    -- no active turn the serve starts it as a turn, which is not followed here
    local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/prompt", { text = text, approvals = mode,
      seed = seed, delivery = o.steer and "steer" or "queue", attachments = atts }, 202)
    if not body then return code end
    if o.json then emit_json(body)
    elseif body.delivery == "steer" then out("steered into the running turn\n")
    elseif body.delivery == "queue" then out("queued " .. tostring(body.item and body.item.id) .. "\n")
    else out("started turn " .. tostring(body.id) .. "\n") end
    return 0
  end
  if o.detach then
    if ctx.conn.in_process then
      errw("boggart thread: --detach needs a running serve (the turn would end with this process)\n")
      return M.EXIT.usage
    end
    local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/prompt", { text = text, approvals = mode,
      seed = seed, attachments = atts }, 202)
    if not body then return code end
    print_accepted(ctx, body)
    return 0
  end
  local turn, code, interrupted = follow_turn(ctx, id, function()
    local body, c = api(ctx, "POST", "/threads/" .. esc(id) .. "/prompt", { text = text, approvals = mode,
      seed = seed, attachments = atts }, 202)
    if not body then return nil, c end
    return taken(body)
  end)
  if not turn then return code end
  return turn_exit(ctx, turn, interrupted)
end

function C.prompt(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  if ctx.o.seed then
    local parts = {}
    for i = 2, #pos do parts[#parts + 1] = pos[i] end
    return run_prompt(ctx, id, #parts > 0 and table.concat(parts, " ") or nil, true)
  end
  local text = prompt_text(ctx, pos, 2)
  if not text:find("%S") then errw("boggart thread prompt: no prompt text\n"); return M.EXIT.usage end
  return run_prompt(ctx, id, text)
end

-- ---- review comments (BMUX-211) ------------------------------------------------------
-- comment <id> PATH:LINE TEXT... [--side old]: a pending comment on a diff line
function C.comment(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local p, line = tostring(pos[2] or ""):match("^(.+):(%d+)$")
  if not p then errw("boggart thread comment: PATH:LINE is required (the line in the thread diff)\n"); return M.EXIT.usage end
  local text = prompt_text(ctx, pos, 3)
  if not text:find("%S") then errw("boggart thread comment: no comment text\n"); return M.EXIT.usage end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/comments",
    { path = p, line = math.tointeger(tonumber(line)), side = o.side, text = text }, 201)
  if not body then return code end
  if o.json then emit_json(body) else
    out(string.format("%s %s:%d (%d pending)\n", body.comment.id, body.comment.path, body.comment.line, body.pending))
  end
  return 0
end

-- comments <id> [--send [TEXT]]: the pending comments, or send them as one turn
function C.comments(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  if not o.send then
    local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/comments", nil, 200)
    if not body then return code end
    if o.json then emit_json(body); return 0 end
    if #(body.comments or {}) == 0 then out("no pending comments\n"); return 0 end
    for _, c in ipairs(body.comments) do
      out(string.format("%s %s:%d%s  %s\n", c.id, c.path, c.line, c.side == "old" and " (old)" or "",
        (tostring(c.text):gsub("\n", " "))))
    end
    return 0
  end
  local mode = approvals_mode(ctx)
  if not mode then errw("boggart thread: --approvals must be park or headless\n"); return M.EXIT.usage end
  o.ask_interactive = mode == "park" and interactive()
  local extra = #pos >= 2 and prompt_text(ctx, pos, 2) or nil
  local path = "/threads/" .. esc(id) .. "/comments/send"
  if o.detach and not ctx.conn.in_process then
    local body, code = api(ctx, "POST", path, { text = extra, approvals = mode }, 202)
    if not body then return code end
    print_accepted(ctx, body)
    return 0
  end
  local turn, code, interrupted = follow_turn(ctx, id, function()
    local body, c = api(ctx, "POST", path, { text = extra, approvals = mode }, 202)
    if not body then return nil, c end
    return taken(body)
  end)
  if not turn then return code end
  return turn_exit(ctx, turn, interrupted)
end

-- wait_op: poll an op at `oppath(op)` until it ends. The wait has a deadline
-- (BOGGART_THREAD_OP_WAIT, as for commit and push): an op that does not end
-- in time keeps running in the serve and the CLI exits 1 saying so.
local function wait_op(ctx, op, oppath, what)
  local wait_s = tonumber(os.getenv("BOGGART_THREAD_OP_WAIT")) or M.OP_WAIT
  local deadline = os.time() + wait_s
  while op.state == "running" do
    if os.time() >= deadline then
      local msg = string.format("the %s (%s) did not finish within %ds; it is still running in the serve",
        what, tostring(op.id), wait_s)
      if ctx.o.json then emit_json({ error = msg, code = "timeout", op = op }) else errw("boggart thread: " .. msg .. "\n") end
      return nil, M.EXIT.failed
    end
    sleep(0.3)
    local b, c2 = api(ctx, "GET", oppath(op), nil, 200)
    if not b then return nil, c2 end
    op = b.op
  end
  return op
end

-- --sandbox MODE [--sandbox-network N] -> what the serve takes | nil (not given)
-- | nil, why
local function sandbox_option(o)
  if o.sandbox == nil then
    if o["sandbox-network"] then return nil, "--sandbox-network goes with --sandbox workspace-write or read-only" end
    return nil
  end
  if o["sandbox-network"] == nil then return o.sandbox end
  return { mode = o.sandbox, network = o["sandbox-network"] }
end

function C.new(ctx, pos)
  local o = ctx.o
  local sandbox, sbwhy = sandbox_option(o)
  if sbwhy then errw("boggart thread: " .. sbwhy .. "\n"); return M.EXIT.usage end
  local b = { title = o.title or pos[1], base = o.base, branch = o.branch, model = o.model, provider = o.provider,
    mode = o.mode, sandbox = sandbox }
  for _, k in ipairs({ "pr", "issue" }) do
    if o[k] then
      local n = math.tointeger(tonumber((tostring(o[k]):gsub("^#", ""))))
      if not n or n < 1 then errw("boggart thread: --" .. k .. " takes a number\n"); return M.EXIT.usage end
      b[k] = n
    end
  end
  if o.task then b.task_key = o.task end
  -- --in <id>: a new thread in that thread's worktree and branch (BMUX-208)
  if o["in"] then
    if b.base or b.branch or o.pr or o.issue or o.task or o.repos or o.repo or o.project then
      errw("boggart thread: --in takes the other thread's repository, branch and base; drop "
        .. "--repo, --project, --base, --branch, --repos, --pr, --issue and --task\n")
      return M.EXIT.usage
    end
    b = { reuse_worktree_of = o["in"], title = b.title, model = b.model, provider = b.provider, mode = b.mode,
      sandbox = sandbox }
  end
  if (b.pr and 1 or 0) + (b.issue and 1 or 0) + (b.task_key and 1 or 0) > 1 then
    errw("boggart thread: one of --pr, --issue or --task\n"); return M.EXIT.usage
  end
  -- the seed runs as the first turn with --run (streamed below, not here)
  local run_seed = o.run and (b.issue or b.task_key) and true or false
  if b.reuse_worktree_of then -- its repository is the other thread's
  elseif o.project then b.project = o.project
  else
    local repo = o.repo or "."
    if repo:sub(1, 1) ~= "/" then repo = (uv.cwd() .. "/" .. repo):gsub("/%.$", "") end
    b.repo = repo
  end
  -- more repositories for the thread (BMUX-221): paths, or "project"
  if o.repos then
    if o.repos == "project" then
      if not o.project then errw("boggart thread: --repos project needs --project\n"); return M.EXIT.usage end
      b.repos = "project"
    else
      local list = {}
      for raw in tostring(o.repos):gmatch("[^,]+") do
        local p = raw:match("^%s*(.-)%s*$")
        if p ~= "" then
          if p:sub(1, 1) ~= "/" then p = (uv.cwd() .. "/" .. p):gsub("/%.$", "") end
          list[#list + 1] = p
        end
      end
      if #list == 0 then errw("boggart thread: --repos needs at least one path\n"); return M.EXIT.usage end
      b.repos = list
    end
  end
  if o.setup then b.setup = true end
  if o["trust-setup"] then b.setup, b.trust_setup = true, true end
  local body, code
  if b.pr or b.issue then
    -- gh and git fetch run in the serve: an op, waited for here
    local dec, c1 = api(ctx, "POST", "/threads", b, 202)
    if not dec then return c1 end
    if not o.json then errw("opening a thread from " .. (b.pr and ("PR #" .. b.pr) or ("issue #" .. b.issue)) .. "...\n") end
    local op, c2 = wait_op(ctx, dec.op, function(x) return "/threads/open/" .. esc(x.id) end, "open")
    if not op then return c2 end
    if op.state ~= "done" then
      if o.json then emit_json({ op = op }) else
        errw("boggart thread: " .. tostring(op.error) .. (isnull(op.code) and "" or (" (" .. tostring(op.code) .. ")")) .. "\n")
      end
      local codes = { forbidden = M.EXIT.refused, conflict = M.EXIT.conflict, not_found = M.EXIT.not_found,
        bad_request = M.EXIT.usage }
      return codes[op.code] or M.EXIT.failed
    end
    body = op.result
  else
    body, code = api(ctx, "POST", "/threads", b, 201)
    if not body then return code end
  end
  local t = body.thread
  if type(body.setup) == "table" and body.setup.id and not o.detach then
    if not o.json then errw("bootstrapping " .. t.id .. " (setup)...\n") end
    local op, c2 = wait_op(ctx, body.setup,
      function(x) return "/threads/" .. esc(t.id) .. "/ops/" .. esc(x.id) end, "setup")
    if not op then return c2 end
    body.setup = op
    if op.state ~= "done" then
      if not o.json then errw("boggart thread: setup failed: " .. tostring(op.error) .. "\n") end
      if o.json then emit_json(body) end
      return M.EXIT.failed
    end
    local r = type(op.result) == "table" and op.result or {}
    if not o.json and type(r.setup) == "table" and r.setup.state == "untrusted" then
      errw("setup not run (untrusted): " .. tostring(r.setup.cmd) .. "\n  boggart thread setup "
        .. t.id .. " --yes [--trust] runs it\n")
    end
  end
  local seeded = not isnull(body.seed) and type(body.seed) == "string"
  if (o.prompt and o.prompt:find("%S")) or (run_seed and seeded) then
    if o.json then emit_json(body) else
      out(t.id .. "\n")
      if body.warning then errw("warning: " .. tostring(body.warning) .. "\n") end
    end
    return run_prompt(ctx, t.id, o.prompt, seeded or nil)
  end
  if o.json then emit_json(body) else
    out(t.id .. "\n")
    errw(string.format("opened %s on %s in %s\n", t.id, tostring(t.branch), tostring(t.cwd)))
    for i, e in ipairs(type(t.repos) == "table" and t.repos or {}) do
      if i > 1 then errw(string.format("  and %s in %s\n", tostring(e.name), tostring(e.cwd))) end
    end
    local prs = type(t.prs) == "table" and t.prs or {}
    if #prs > 0 then errw("linked " .. tostring(prs[#prs].url) .. "\n") end
    if type(t.issue) == "table" and t.issue.number then errw("for issue #" .. tostring(t.issue.number) .. "\n") end
    if seeded then errw("seeded; `boggart thread prompt " .. t.id .. " --seed` sends it\n") end
    if body.warning then errw("warning: " .. tostring(body.warning) .. "\n") end
  end
  return 0
end
C.open = C.new
C.start = C.new

-- ---- follow-ups and child threads (BMUX-196, BMUX-206) --------------------------
function C.queue(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local verb, qid = pos[2], pos[3]
  local base = "/threads/" .. esc(id) .. "/queue"
  local body, code
  if verb == nil or verb == "list" then
    body, code = api(ctx, "GET", base, nil, 200)
    if not body then return code end
    if ctx.o.json then emit_json(body); return 0 end
    if #(body.items or {}) == 0 then out("(nothing queued)\n") end
    for _, it in ipairs(body.items or {}) do
      out(string.format("%s\t%s\n", tostring(it.id), (tostring(it.text):gsub("%s+", " "):sub(1, 100))))
    end
    return 0
  end
  if not qid then errw("boggart thread queue: " .. tostring(verb) .. " needs a queued id\n"); return M.EXIT.usage end
  if verb == "drop" or verb == "delete" then
    body, code = api(ctx, "DELETE", base .. "/" .. esc(qid), nil, 200)
  elseif (verb == "send" or verb == "send-now") and ctx.conn.in_process then
    -- no serve is left to run it once this command ends: follow it
    local turn, c, interrupted = follow_turn(ctx, id, function()
      local b, c2 = api(ctx, "POST", base .. "/" .. esc(qid) .. "/send-now", {}, 202)
      if not b then return nil, c2 end
      return b.turn
    end)
    if not turn then return c end
    return turn_exit(ctx, turn, interrupted)
  elseif verb == "send" or verb == "send-now" then
    body, code = api(ctx, "POST", base .. "/" .. esc(qid) .. "/send-now", {}, 202)
  elseif verb == "edit" then
    local text = prompt_text(ctx, pos, 4)
    if not text:find("%S") then errw("boggart thread queue edit: no text\n"); return M.EXIT.usage end
    body, code = api(ctx, "PATCH", base .. "/" .. esc(qid), { text = text }, 200)
  else
    errw("boggart thread queue: unknown verb " .. tostring(verb) .. " (drop, send, edit)\n"); return M.EXIT.usage
  end
  if not body then return code end
  if ctx.o.json then emit_json(body) else out(verb .. " " .. qid .. ": ok\n") end
  return 0
end

function C.children(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/children", nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  if #(body.children or {}) == 0 then out("(no child threads)\n") end
  for _, c in ipairs(body.children or {}) do
    out(string.format("%s\t%s\t%s\t%s%s\n", tostring(c.id), tostring(c.state), plain(c.name),
      tostring(c.outcome), c.branch and ("\t" .. plain(c.branch) .. (c.diff_stat and (" " .. plain(c.diff_stat)) or "")) or ""))
  end
  return 0
end

function C.cancel(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/cancel", {}, 202)
  if not body then return code end
  if ctx.o.json then emit_json(body) else out("cancel requested for " .. tostring(body.turn and body.turn.id or body.thread_id) .. "\n") end
  return 0
end

-- ---- diff, approvals, history, events ---------------------------------------------------
function C.diff(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local path
  local q = { "format", "max_bytes", format = o.stat and "stat" or nil, max_bytes = o["max-bytes"] }
  if o.file then
    path = "/threads/" .. esc(id) .. "/files/" .. o.file:gsub("[^/]+", esc) .. qs({ "max_bytes", max_bytes = o["max-bytes"] })
  elseif o.turn then
    path = "/threads/" .. esc(id) .. "/turns/" .. esc(o.turn) .. "/diff" .. qs(q)
  else
    path = "/threads/" .. esc(id) .. "/diff" .. qs(q)
  end
  local body, code = api(ctx, "GET", path, nil, 200)
  if not body then return code end
  if o.json then emit_json(body); return 0 end
  if not o.file then
    for _, f in ipairs(body.files or {}) do
      out(string.format("%s %5s %5s  %s%s\n", tostring(f.status or "?"), f.binary and "-" or ("+" .. tostring(f.added or 0)),
        f.binary and "-" or ("-" .. tostring(f.removed or 0)), tostring(f.path),
        isnull(f.old_path) and "" or (" (from " .. tostring(f.old_path) .. ")")))
    end
    out(string.format("%d file(s), +%d -%d\n", #(body.files or {}), body.added or 0, body.removed or 0))
  end
  if type(body.patch) == "string" and body.patch ~= "" then
    if not o.file then out("\n") end
    -- cleaned for a terminal only: a patch sent to a file or a pipe is to be applied
    local okg, kind = pcall(uv.guess_handle, 1)
    if okg and kind == "tty" then out(body.patch) else verbatim(body.patch) end
    if body.patch:sub(-1) ~= "\n" then out("\n") end
  end
  if body.truncated == true then
    errw("(patch truncated; raise --max-bytes)\n")
    -- what went to a file or a pipe is not the patch: `&& git apply` must not go on
    local okg, kind = pcall(uv.guess_handle, 1)
    if not o.stat and not o.file and not (okg and kind == "tty") then return M.EXIT.failed end
  end
  return 0
end

function C.approvals(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/approvals", nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  if #(body.approvals or {}) == 0 then out("no pending approvals\n"); return 0 end
  for _, a in ipairs(body.approvals) do
    out(string.format("%s  %s  %s%s\n", tostring(a.request_id), plain(a.tool), plain(a.summary or ""),
      (isnull(a.why) or a.why == "") and "" or ("  why: " .. plain(a.why))))
    for _, l in ipairs(require("bmux.threadview").call_lines(a, 120)) do out("    " .. plain(l) .. "\n") end
  end
  return 0
end

local function decide(ctx, pos, decision)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local rid = pos[2]
  if not rid then
    local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/approvals", nil, 200)
    if not body then return code end
    local list = body.approvals or {}
    if #list ~= 1 then
      local msg = #list == 0 and "no pending approvals" or (#list .. " pending approvals: name one")
      if ctx.o.json then emit_json({ error = msg, code = #list == 0 and "not_found" or "bad_request" })
      else errw("boggart thread " .. ctx.cmd .. ": " .. msg .. "\n") end
      return #list == 0 and M.EXIT.not_found or M.EXIT.usage
    end
    rid = list[1].request_id
  end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/approvals/" .. esc(rid), { decision = decision }, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body) else out(tostring(body.request_id) .. " " .. tostring(body.decision) .. "\n") end
  return 0
end
function C.approve(ctx, pos) return decide(ctx, pos, "approve") end
function C.deny(ctx, pos) return decide(ctx, pos, "deny") end

-- ---- mode, plan, questions (BMUX-194, BMUX-195, BMUX-197) -----------------------------------
function C.mode(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local want = pos[2] or ctx.o.mode
  local sandbox, sbwhy = sandbox_option(ctx.o)
  if sbwhy then errw("boggart thread: " .. sbwhy .. "\n"); return M.EXIT.usage end
  -- an agent would otherwise lift its own limit from its own shell
  if sandbox and (os.getenv("BOGGART_AGENT_SHELL") or "") ~= "" then
    errw("boggart thread mode: --sandbox is a person's to give, and this shell is an agent's\n")
    return M.EXIT.refused
  end
  local body, code
  if want or sandbox then
    body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/mode", { mode = want, sandbox = sandbox }, 200)
  else
    body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/mode", nil, 200)
  end
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  if isnull(body.mode) then out("serve (" .. tostring(body.effective) .. ")\n")
  else out(tostring(body.mode) .. "\n") end
  -- a second line only for a thread with a sandbox of its own, or when asked
  if type(body.effective_sandbox) == "table" and (sandbox or not isnull(body.sandbox)) then
    out("sandbox " .. (isnull(body.sandbox) and "serve (" or "") .. plain(require("jail").text(body.effective_sandbox))
      .. (isnull(body.sandbox) and ")" or "") .. "\n")
  end
  return 0
end

-- model (BMUX-204): show or switch the thread's model
function C.model(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local want = pos[2] or ctx.o.model
  local body, code
  if want then
    body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/model", { model = want, provider = ctx.o.provider }, 200)
  else
    body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/model", nil, 200)
  end
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  local r = type(body.route) == "table" and body.route or {}
  local where = (not isnull(r.wire) and r.wire or "?") .. (isnull(r.host) and "" or (" @ " .. tostring(r.host)))
  if body.follows_serve then out("serve (" .. tostring(body.effective) .. ", " .. where .. ")\n")
  else out(tostring(body.effective) .. " (" .. where .. ")\n") end
  local h = body.handoff
  if want and body.changed and type(h) == "table" then
    errw(string.format("switched from %s; the next request carries a %s-token handoff summary of %s message(s) "
      .. "(cap %s); the history keeps them all\n", tostring(body.from), tostring(h.tokens), tostring(h.at), tostring(h.cap)))
  elseif want and body.changed == false then
    errw("unchanged\n")
  end
  return 0
end

-- fork (BMUX-205): a new thread from the end of turn N
function C.fork(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local n = math.tointeger(tonumber(ctx.o.turn or pos[2] or ""))
  if not n or n < 0 then errw("boggart thread fork: --turn N is required (N >= 0)\n"); return M.EXIT.usage end
  local dec, c1 = api(ctx, "POST", "/threads/" .. esc(id) .. "/fork", { turn = n, title = ctx.o.title,
    branch = ctx.o.branch }, 202)
  if not dec then return c1 end
  local op, c2 = wait_op(ctx, dec.op, function(x) return "/threads/open/" .. esc(x.id) end, "fork")
  if not op then return c2 end
  if op.state ~= "done" then
    if ctx.o.json then emit_json({ op = op }) else
      errw("boggart thread: " .. tostring(op.error) .. (isnull(op.code) and "" or (" (" .. tostring(op.code) .. ")")) .. "\n")
    end
    local codes = { forbidden = M.EXIT.refused, conflict = M.EXIT.conflict, compacted = M.EXIT.conflict, rewritten = M.EXIT.conflict,
      not_found = M.EXIT.not_found, bad_request = M.EXIT.usage }
    return codes[op.code] or M.EXIT.failed
  end
  local r = op.result or {}
  if ctx.o.json then emit_json(r); return 0 end
  local t = r.thread or {}
  out(tostring(t.id) .. "\n")
  errw(string.format("forked %s at turn %s on %s in %s (%s message(s)%s)\n", id, tostring(n), tostring(t.branch),
    tostring(t.cwd), tostring(r.messages), r.exact == false and "; the files differ from the checkpoint" or ""))
  return 0
end

-- move (BMUX-225): export here, import on the target, confirm here. The
-- source is marked moved only after the target reports a diff equal to the
-- exported one; a failure at any step leaves it as it was.
local function target_conn(ctx)
  local o = ctx.o
  if o["to-socket"] then
    local sock = o["to-socket"]
    if sock:sub(1, 1) ~= "/" then sock = uv.cwd() .. "/" .. sock end
    return new_conn({ socket = sock, where = sock })
  end
  local url = o["to-url"]
  if not url then return nil, "--to-url URL (or --to-socket PATH) names the target serve" end
  local host, port = parse_url(url)
  if not host then return nil, "--to-url must look like http://127.0.0.1:PORT" end
  local token = o["to-token"] or os.getenv("BOGGART_MOVE_TO_TOKEN")
  if (not token or token == "") and o["to-token-file"] then token = first_word(o["to-token-file"]) end
  if not token or token == "" then
    return nil, "the target's token is needed: --to-token, --to-token-file or BOGGART_MOVE_TO_TOKEN"
  end
  return new_conn({ tcp = { host = host, port = port }, token = token, where = url })
end

local function op_failed(ctx, what, op)
  if ctx.o.json then emit_json({ step = what, op = op }) else
    errw("boggart thread move: " .. what .. ": " .. tostring(op.error)
      .. (isnull(op.code) and "" or (" (" .. tostring(op.code) .. ")")) .. "\n")
  end
  local codes = { conflict = M.EXIT.conflict, moved = M.EXIT.conflict, changed = M.EXIT.conflict,
    diff_mismatch = M.EXIT.conflict, not_found = M.EXIT.not_found, bad_request = M.EXIT.usage }
  return codes[op.code] or M.EXIT.failed
end

-- carry_bundle: copy every file of the export from the source serve to the
-- target's staging area, chunk by chunk -> bytes sent | nil, exit code. The
-- target verifies the staged copy against the manifest hash on import, so
-- this only has to move bytes in order.
local function carry_bundle(ctx, tctx, id, ex)
  local man = type(ex.manifest) == "table" and ex.manifest or {}
  local names = {}
  for name in pairs(type(man.files) == "table" and man.files or {}) do names[#names + 1] = name end
  table.sort(names)
  table.insert(names, 1, "manifest.json")
  local total = 0
  for _, name in ipairs(names) do
    local offset = 0
    repeat
      local ch, c1 = api(ctx, "GET", "/threads/" .. esc(id) .. "/move/bundle?sha256=" .. esc(ex.sha256)
        .. "&file=" .. esc(name) .. "&offset=" .. offset, nil, 200)
      if not ch then return nil, c1 end
      local up, c2 = api(tctx, "POST", "/threads/import/upload", { sha256 = ex.sha256, file = name,
        offset = offset, data_base64 = ch.data_base64 or "" }, 200)
      if not up then return nil, c2 end
      local n = math.tointeger(up.bytes) or -1
      -- a chunk that adds nothing before the end would loop for ever
      if n < offset or (n == offset and ch.eof ~= true) then
        errw("boggart thread move: the target staged " .. tostring(up.bytes) .. " byte(s) of " .. name .. "\n")
        return nil, M.EXIT.failed
      end
      total = total + (n - offset)
      offset = n
    until ch.eof == true
  end
  if not ctx.o.json then errw("sent " .. total .. " byte(s) to " .. tostring(tctx.conn.where) .. "\n") end
  return total
end

function C.move(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local repo = ctx.o["to-repo"]
  if not repo or repo:sub(1, 1) ~= "/" then
    errw("boggart thread move: --to-repo must be the absolute path of the target's clone\n")
    return M.EXIT.usage
  end
  local tconn, why = target_conn(ctx)
  if not tconn then errw("boggart thread move: " .. tostring(why) .. "\n"); return M.EXIT.usage end
  local tctx = { o = ctx.o, cmd = ctx.cmd, conn = tconn }
  local st = tconn:call("GET", "/health", nil, 3000)
  if not st then return unreachable(tctx, "no answer") end
  if st == 401 then return refusal(tctx, 401, { error = "the target serve refused the token", code = "unauthorized" }) end

  -- 1. export on the source
  local dec, c1 = api(ctx, "POST", "/threads/" .. esc(id) .. "/move", {}, 202)
  if not dec then return c1 end
  local op, c2 = wait_op(ctx, dec.op, function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "export")
  if not op then return c2 end
  if op.state ~= "done" then return op_failed(ctx, "export", op) end
  local ex = op.result or {}
  if not ctx.o.json then errw("exported " .. id .. " to " .. tostring(ex.dir) .. " (sha256 " .. tostring(ex.sha256):sub(1, 12) .. ")\n") end

  -- 2. carry the bundle to the target over HTTP and import it there. The
  -- export's dir is a path on the source's machine; the target may be on
  -- another one, so the bytes go through this client (BMUX-315).
  local sent, c3a = carry_bundle(ctx, tctx, id, ex)
  if not sent then
    errw("boggart thread move: the bundle did not reach the target; " .. id .. " is unchanged here\n")
    return c3a
  end
  local idec, c3 = api(tctx, "POST", "/threads/import", { staged = true, sha256 = ex.sha256, repo = repo,
    title = ctx.o.title, branch = ctx.o.branch }, 202)
  if not idec then
    errw("boggart thread move: the target did not import it; " .. id .. " is unchanged here\n")
    return c3
  end
  local iop, c4 = wait_op(tctx, idec.op, function(x) return "/threads/open/" .. esc(x.id) end, "import")
  if not iop then return c4 end
  if iop.state ~= "done" then
    local code = op_failed(ctx, "import on the target", iop)
    errw("boggart thread move: " .. id .. " is unchanged here\n")
    return code
  end
  local ir = iop.result or {}
  local nt = type(ir.thread) == "table" and ir.thread or {}
  -- its own sandbox went with it; a serve too old to know of one dropped it
  local src, c4b = api(ctx, "GET", "/threads/" .. esc(id), nil, 200)
  if not src then return c4b end
  local own = type(src.thread) == "table" and src.thread.sandbox or nil
  if type(own) == "table" and not require("jail").at_least(nt.effective_sandbox, own) then
    errw("boggart thread move: the target did not keep the thread's sandbox (" .. plain(require("jail").text(own))
      .. "), so " .. id .. " was not marked moved; the target holds " .. tostring(nt.id) .. ". Update boggart there\n")
    return M.EXIT.failed
  end

  -- 3. confirm on the source
  local cdec, c5 = api(ctx, "POST", "/threads/" .. esc(id) .. "/move/confirm", { sha256 = ex.sha256,
    diff_sha256 = ir.diff_sha256, to = { thread_id = nt.id, url = ctx.o["to-url"] or ctx.o["to-socket"] } }, 202)
  if not cdec then
    errw("boggart thread move: the target holds " .. tostring(nt.id) .. " but " .. id
      .. " was not marked moved; both are usable\n")
    return c5
  end
  local cop, c6 = wait_op(ctx, cdec.op, function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "confirm")
  if not cop then return c6 end
  if cop.state ~= "done" then
    local code = op_failed(ctx, "confirm", cop)
    errw("boggart thread move: the target holds " .. tostring(nt.id) .. " but " .. id
      .. " was not marked moved; both are usable\n")
    return code
  end
  if ctx.o.json then
    emit_json({ moved = true, from = id, thread = nt, sha256 = ex.sha256, diff_sha256 = ir.diff_sha256 })
    return 0
  end
  out(tostring(nt.id) .. "\n")
  errw(string.format("moved %s to %s as %s on %s (%s commit(s), %s message(s)); %s now refuses prompts\n",
    id, tostring(ctx.o["to-url"] or ctx.o["to-socket"]), tostring(nt.id), tostring(nt.branch),
    tostring(ir.commits), tostring(ir.messages), id))
  return 0
end

local function print_plan(ctx, id)
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/plan", nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  local p = body.plan or {}
  errw(string.format("plan (%s, turn %s):\n", tostring(p.state), tostring(p.turn)))
  out(tostring(p.text or "") .. "\n")
  if p.state == "proposed" then
    errw("accept with: boggart thread accept " .. id .. "   (or: boggart thread reject " .. id .. ")\n")
  end
  return 0
end

function C.plan(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local text = prompt_text(ctx, pos, 2)
  if not text:find("%S") then return print_plan(ctx, id) end
  local o = ctx.o
  local mode = approvals_mode(ctx)
  if not mode then errw("boggart thread: --approvals must be park or headless\n"); return M.EXIT.usage end
  o.ask_interactive = mode == "park" and interactive()
  local turn, code, interrupted = follow_turn(ctx, id, function()
    local body, c = api(ctx, "POST", "/threads/" .. esc(id) .. "/plan", { text = text, approvals = mode }, 202)
    if not body then return nil, c end
    return taken(body)
  end)
  if not turn then return code end
  if turn.state == "done" and not interrupted then
    local pc = print_plan(ctx, id)
    if pc ~= 0 then return pc end
    if o.json then emit_json({ type = "result", turn = turn }) end
    return 0
  end
  return turn_exit(ctx, turn, interrupted)
end

function C.accept(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local o = ctx.o
  local mode = approvals_mode(ctx)
  if not mode then errw("boggart thread: --approvals must be park or headless\n"); return M.EXIT.usage end
  o.ask_interactive = mode == "park" and interactive()
  if o.detach and not ctx.conn.in_process then
    local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/plan/accept", { approvals = mode }, 202)
    if not body then return code end
    print_accepted(ctx, body)
    return 0
  end
  local turn, code, interrupted = follow_turn(ctx, id, function()
    local body, c = api(ctx, "POST", "/threads/" .. esc(id) .. "/plan/accept", { approvals = mode }, 202)
    if not body then return nil, c end
    if not o.json then errw("plan accepted; mode " .. tostring(isnull(body.mode) and "serve" or body.mode) .. "\n") end
    return taken(body)
  end)
  if not turn then return code end
  return turn_exit(ctx, turn, interrupted)
end

function C.reject(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/plan/reject", {}, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body) else
    out("plan rejected; mode " .. tostring(isnull(body.mode) and ("serve " .. tostring(body.effective)) or body.mode) .. "\n")
  end
  return 0
end

function C.questions(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/questions", nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  if #(body.questions or {}) == 0 then out("no open questions\n"); return 0 end
  for _, qn in ipairs(body.questions) do out(tostring(qn.id) .. "  " .. question_text(qn)) end
  return 0
end

function C.answer(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local parts = {}
  for i = 2, #pos do parts[#parts + 1] = pos[i] end
  local text = table.concat(parts, " ")
  if not text:find("%S") then errw("boggart thread answer: an option key or an answer is required\n"); return M.EXIT.usage end
  local b = answer_body(text)
  b.question = ctx.o.question
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/answer", b, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body) else
    local a = type(body.answer) == "table" and (body.answer.key .. ") " .. tostring(body.answer.label))
      or body.text or "dismissed"
    out(tostring(body.id) .. " answered: " .. tostring(a) .. "\n")
  end
  return 0
end

function C.history(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/history"
    .. qs({ "before", "limit", before = o.before, limit = o.limit }), nil, 200)
  if not body then return code end
  if o.json then emit_json(body); return 0 end
  for _, it in ipairs(body.items or {}) do
    if it.kind == "user" then out("> " .. tostring(it.text) .. "\n")
    elseif it.kind == "text" then out(tostring(it.text) .. "\n")
    elseif it.kind == "tool" then out("[tool " .. tostring(it.name) .. "]\n")
    elseif it.kind == "tool_result" then
      out("[" .. (it.ok and "ok" or "error") .. "] " .. tostring(it.preview or ""):sub(1, 200):gsub("\n", " ") .. "\n")
    end
  end
  return 0
end

function C.events(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/events/log"
    .. qs({ "since", since = ctx.o.since }), nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  for _, e in ipairs(body.events or {}) do
    out(string.format("%6d %s %s\n", e.seq or 0, tostring(e.event), json.encode(e.data or {}):sub(1, 160)))
  end
  if body.gap == true then errw("(gap: older events were trimmed)\n") end
  return 0
end

-- ---- commit, push --------------------------------------------------------------------------
local function confirm_prompt(msg)
  errw(msg .. "\nconfirm? [y/N] ")
  local line = io.read("l") or ""
  return line:match("^%s*[yY]") ~= nil
end

M.OP_WAIT = 900   -- seconds the CLI waits for a commit, push or pr op to end

-- ---- turns, revert, resume (BMUX-140, BMUX-145) ------------------------------------------
function C.turns(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/turns", nil, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  for _, t in ipairs(body.turns or {}) do
    out(string.format("%4d  %s  %4d msg  %s\n", t.n or 0, tostring(t.sha or "?"):sub(1, 12),
      t.messages or 0, t.n == 0 and "start" or ago(t.created) .. " ago"))
  end
  return 0
end

function C.resume(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/resume", {}, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  out(string.format("resumed %s (session %s, %d turn%s)\n", id, tostring(body.sid or "-"),
    math.max(0, #(body.turns or {}) - 1), #(body.turns or {}) == 2 and "" or "s"))
  return 0
end

local function run_op(ctx, id, kind, body)
  local o = ctx.o
  body.confirm = body.confirm or (o.yes and true or nil)
  local path = "/threads/" .. esc(id) .. "/" .. kind
  local status, dec = ctx.conn:call("POST", path, body)
  if not status then return unreachable(ctx, dec) end
  if status == 428 and not o.yes and interactive() and not o.json then
    if confirm_prompt(tostring(dec.error or (kind .. " needs confirmation"))) then
      body.confirm = true
      status, dec = ctx.conn:call("POST", path, body)
      if not status then return unreachable(ctx, dec) end
    end
  end
  if status ~= 202 then
    if kind == "revert" and status == 409 and type(dec) == "table" and dec.code == "unpushed_commits" and not o.json then
      refusal(ctx, status, dec)
      errw("  push them first (boggart thread push), or run again with --force\n")
      return M.exit_for(status)
    end
    if status == 428 and not o.json then
      errw("boggart thread: " .. tostring(dec.error) .. "\n  run again with --yes once a person has said yes\n")
      return M.EXIT.refused
    end
    return refusal(ctx, status, dec)
  end
  local op = dec.op
  -- every wait has a deadline: an op the serve never finishes does not hang
  -- the CLI (the op keeps running in the serve; `show` reports it later)
  local wait_s = tonumber(os.getenv("BOGGART_THREAD_OP_WAIT")) or M.OP_WAIT
  local deadline = os.time() + wait_s
  if o.detach then
    if ctx.conn.in_process then
      errw("boggart thread: --detach needs a running serve; waiting for the " .. kind .. " instead\n")
    else
      if o.json then emit_json(dec) else out(tostring(op.id) .. "\n") end
      return 0
    end
  end
  while op.state == "running" do
    if os.time() >= deadline then
      local msg = string.format("the %s (%s) did not finish within %ds; it is still running in the serve",
        kind, tostring(op.id), wait_s)
      if o.json then emit_json({ error = msg, code = "timeout", op = op }) else errw("boggart thread: " .. msg .. "\n") end
      return M.EXIT.failed
    end
    sleep(0.2)
    local b, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/ops/" .. esc(op.id), nil, 200)
    if not b then return code end
    op = b.op
  end
  local per_repo = op.state == "done" and type(op.result) == "table" and type(op.result.repos) == "table"
    and (kind == "commit" or kind == "push" or kind == "pr")
  if o.json then emit_json({ api = dec.api, op = op })
  elseif per_repo then
    -- a multi-repo thread (BMUX-221): one line per repository, and what did
    -- not happen said plainly (the exit status is 1 when one failed)
    for _, e in ipairs(op.result.repos) do
      local line
      if e.error then line = "FAILED  " .. tostring(e.error)
      elseif e.nothing then line = "nothing to " .. (kind == "pr" and "propose" or kind)
      elseif kind == "commit" then line = "committed " .. tostring(e.sha or "?"):sub(1, 12)
      elseif kind == "push" then line = "pushed " .. tostring(e.branch) .. " to " .. tostring(e.remote)
        .. " (" .. tostring(e.sha or "?"):sub(1, 12) .. ")"
      else line = (e.existing and "updated " or "opened ") .. tostring(e.url) end
      out(string.format("%-16s %s\n", tostring(e.name), line))
    end
    if op.result.warning then errw("warning: " .. tostring(op.result.warning) .. "\n") end
  elseif op.state == "done" then
    local r = type(op.result) == "table" and op.result or {}
    if kind == "pr" then
      out(string.format("%s %s (%s -> %s)\n", r.existing and "updated" or "opened", tostring(r.url), tostring(r.head),
        tostring(r.base)))
    elseif kind == "merge" then
      out(string.format("%s #%s (%s, %s)\n", r.merged and "merged" or r.unknown and
        "sent the merge, but could not read back its outcome for" or "queued", tostring(r.number),
        tostring(r.method), tostring(r.sha or "?"):sub(1, 12)))
      local cl = type(r.cleanup) == "table" and r.cleanup or nil
      if cl and cl.error then errw("cleanup refused: " .. tostring(cl.error) .. "\n")
      elseif cl then out(string.format("cleaned up %s (worktree removed, branch %s)\n", id,
        cl.branch_deleted and "deleted" or "kept")) end
    elseif kind == "commit" then
      local n = type(r.files) == "table" and #r.files or tonumber(r.files) or 0
      out(string.format("committed %s on %s (%d file%s)\n", tostring(r.sha or "?"):sub(1, 12), tostring(r.branch),
        n, n == 1 and "" or "s"))
    elseif kind == "revert" then
      out(string.format("reverted %s to turn %d (%s): %d message%s kept, %d later turn%s dropped%s\n", id,
        r.turn or body.turn, tostring(r.sha or "?"):sub(1, 12), r.messages or 0, r.messages == 1 and "" or "s",
        r.removed_turns or 0, r.removed_turns == 1 and "" or "s",
        (type(r.dropped_commits) == "table" and #r.dropped_commits > 0)
          and (", " .. #r.dropped_commits .. " commit(s) dropped") or ""))
      if r.safety_ref then errw("the state before the revert is kept at " .. tostring(r.safety_ref) .. "\n") end
    elseif kind == "reject" then
      for _, p in ipairs(type(r.paths) == "table" and r.paths or {}) do
        out(string.format("%s %s\n", tostring(p.action), tostring(p.path)))
      end
      for _, h in ipairs(type(r.hunks) == "table" and r.hunks or {}) do
        local ks = {}
        for _, k in ipairs(type(h.hunks) == "table" and h.hunks or {}) do ks[#ks + 1] = tostring(k) end
        out(string.format("rejected hunk%s %s of %s\n", #ks == 1 and "" or "s", table.concat(ks, ","), tostring(h.path)))
      end
      if r.safety_ref then errw("the state before is kept at " .. tostring(r.safety_ref) .. "\n") end
    else
      out(string.format("pushed %s to %s (%s)\n", tostring(r.branch), tostring(r.remote), tostring(r.sha or "?"):sub(1, 12)))
    end
  else
    errw("boggart thread: " .. kind .. " failed: " .. tostring(op.error) .. (isnull(op.code) and "" or (" (" .. tostring(op.code) .. ")")) .. "\n")
    if kind == "revert" and op.code == "tree_changed" then
      errw("  edits no turn made would be dropped; run again with --discard-foreign (a pre-revert ref keeps them)\n")
    elseif kind == "revert" and (op.code == "compacted" or op.code == "rewritten") then
      errw("  run again with --files-only to restore the files and keep the conversation\n")
    elseif kind == "merge" and (op.code == "checks_failed" or op.code == "checks_pending"
        or op.code == "changes_requested") then
      errw("  run again with --force to merge anyway\n")
    end
  end
  if op.state == "done" then return (type(op.result) == "table" and op.result.partial == true) and M.EXIT.failed or 0 end
  local codes = { forbidden = M.EXIT.refused, confirm_required = M.EXIT.refused, conflict = M.EXIT.conflict,
    tree_changed = M.EXIT.conflict, hunk_changed = M.EXIT.conflict, compacted = M.EXIT.conflict, rewritten = M.EXIT.conflict, head_moved = M.EXIT.conflict,
    not_mergeable = M.EXIT.conflict, checks_failed = M.EXIT.conflict, checks_pending = M.EXIT.conflict,
    changes_requested = M.EXIT.conflict,
    busy = M.EXIT.conflict, not_found = M.EXIT.not_found, bad_request = M.EXIT.usage }
  return codes[op.code] or M.EXIT.failed
end

function C.revert(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local n = math.tointeger(tonumber(o.turn or pos[2] or ""))
  if not n or n < 0 then errw("boggart thread revert: --turn N (an integer >= 0) is required\n"); return M.EXIT.usage end
  if not o.yes then
    -- dropping later turns needs a person's yes: asked on a terminal, given
    -- as --yes otherwise; a pipe, a script or an agent driving the CLI
    -- through a shell never reverts by default (BMUX-242, BMUX-237)
    if o.json or not interactive() then
      return refusal(ctx, 428, { error = "revert drops the later turns' files and messages: run again with --yes",
        code = "confirm_required" })
    end
    if not confirm_prompt(string.format("revert %s to the end of turn %d: later files and messages are dropped "
      .. "(a pre-revert ref keeps them)", id, n)) then
      errw("not reverted\n"); return M.EXIT.refused
    end
  end
  -- the server asks for a person's yes too (428 without confirm); it was
  -- given above. The revert runs as an op in the serve; run_op waits for it.
  return run_op(ctx, id, "revert", { turn = n, force = o.force and true or nil,
    discard_foreign = o["discard-foreign"] and true or nil,
    files_only = o["files-only"] and true or nil, confirm = true })
end

-- discard <id> PATH... [--hunk PATH:N[,PATH:N...]] [--to base|turn:N] [--force]
-- POST /threads/:id/reject: the files (or single hunks of them) back to the
-- thread's base or to the end of turn N; worktree only (BMUX-160).
--
-- A hunk is a number in a diff that an edit renumbers, so the one there now is
-- read first, shown with the question, and sent as `expect`: the serve refuses
-- when another has its number by then (BMUX-348). PATH:N@HASH, which the
-- refusal without a yes prints, holds a later --yes to the hunk shown there.
local HASH_LEN = 12

-- shown_hunks(ctx, id, hunks) -> the hunks' text, each hunk given its expect |
-- nil, exit code
local function shown_hunks(ctx, id, hunks)
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/diff"
    .. qs({ "to", "max_bytes", to = ctx.o.to, max_bytes = 1 << 30 }), nil, 200)
  if not body then return nil, code end
  local parse = require("bmux.threadview").parse_patch
  local files, renamed, text = {}, {}, {}
  for _, f in ipairs(parse(body.patch)) do files[f.path] = f end
  for _, f in ipairs(body.files or {}) do renamed[f.path] = not isnull(f.old_path) end
  for _, h in ipairs(hunks) do
    local path = h.path:gsub("^%./", "")
    -- a diff cut at the serve's limit may end inside the hunk: ask for the file
    if body.truncated == true and not renamed[path] then
      local one, c2 = api(ctx, "GET", "/threads/" .. esc(id) .. "/files/" .. path:gsub("[^/]+", esc)
        .. qs({ "to", "max_bytes", to = ctx.o.to, max_bytes = 1 << 30 }), nil, 200)
      if not one then return nil, c2 end
      files[path] = parse(one.patch)[1]
    end
    local f = files[path]
    local hk = f and f.hunks[h.hunk]
    if not hk then
      return nil, refusal(ctx, 404, { code = "not_found", error = string.format("no hunk %d of %s in the diff%s; nothing was discarded",
        h.hunk, h.path, body.truncated == true and " (it is too large to read whole)" or "") })
    end
    local s = hk.header .. "\n" .. table.concat(hk.lines, "\n")
    local digest = require("review").hunk_digest(s)
    if h.pin and digest:sub(1, #h.pin) ~= h.pin then
      return nil, refusal(ctx, 409, { code = "hunk_changed", error = string.format("hunk %d of %s is not the one %s names any more "
        .. "(the file was edited since); nothing was discarded, read the diff again", h.hunk, h.path, h.pin) })
    end
    h.expect = digest
    text[#text + 1] = "== " .. h.path .. " hunk " .. h.hunk .. "\n" .. s .. "\n"
  end
  return table.concat(text)
end

function C.discard(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local paths, hunks = {}, {}
  for i = 2, #pos do paths[#paths + 1] = pos[i] end
  for spec in tostring(o.hunk or ""):gmatch("[^,]+") do
    local p, k, pin = spec:match("^(.+):(%d+)$")
    if not p then p, k, pin = spec:match("^(.+):(%d+)@(%x+)$") end
    if not p or (pin and (#pin < HASH_LEN or #pin > 64)) then
      errw("boggart thread discard: --hunk takes PATH:N (N from 1), or the PATH:N@HASH a refusal printed\n")
      return M.EXIT.usage
    end
    hunks[#hunks + 1] = { path = p, hunk = math.tointeger(tonumber(k)), pin = pin and pin:lower() }
  end
  if #paths + #hunks == 0 then
    errw("boggart thread discard: name a PATH or --hunk PATH:N\n"); return M.EXIT.usage
  end
  if #hunks > 0 then
    local text, code = shown_hunks(ctx, id, hunks)
    if not text then return code end
    if not o.yes and not o.json then errw(text) end
  end
  if not o.yes then
    if o.json or not interactive() then
      local again = {}
      for i, h in ipairs(hunks) do again[i] = h.path .. ":" .. h.hunk .. "@" .. h.expect:sub(1, HASH_LEN) end
      return refusal(ctx, 428, { error = "discard throws away the named changes: run again with --yes"
        .. (#again > 0 and " --hunk '" .. table.concat(again, ",") .. "'" or ""), code = "confirm_required" })
    end
    if not confirm_prompt(string.format("discard in %s: back to %s (a pre-reject ref keeps the current state)",
      id, tostring(o.to or "base"))) then
      errw("nothing discarded\n"); return M.EXIT.refused
    end
  end
  for _, h in ipairs(hunks) do h.pin = nil end
  return run_op(ctx, id, "reject", { paths = #paths > 0 and paths or nil, hunks = #hunks > 0 and hunks or nil,
    to = o.to, force = o.force and true or nil, confirm = true })
end

function C.commit(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local msg = ctx.o.message
  if not msg and pos[2] then msg = table.concat(pos, " ", 2) end
  -- no message: the serve's utility model writes one from the diff (BMUX-193)
  if msg and not msg:find("%S") then msg = nil end
  return run_op(ctx, id, "commit", { message = msg, repo = ctx.o.repo })
end

function C.push(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  return run_op(ctx, id, "push", { remote = ctx.o.remote, repo = ctx.o.repo })
end

-- ---- metadata, removal ------------------------------------------------------------------------
local function patch(ctx, pos, fields, verb)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body, code = api(ctx, "PATCH", "/threads/" .. esc(id), fields, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body) else out(body.thread.id .. " " .. verb .. "\n") end
  return 0
end
function C.archive(ctx, pos) return patch(ctx, pos, { archived = true }, "archived") end
function C.unarchive(ctx, pos) return patch(ctx, pos, { archived = false }, "unarchived") end

function C.remove(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local o = ctx.o
  local q = { "discard", "force", "delete_branch",
    discard = o.discard and "1" or nil, force = o.force and "1" or nil,
    delete_branch = o["delete-branch"] and "1" or nil }
  local body, code = api(ctx, "DELETE", "/threads/" .. esc(id) .. qs(q), nil, 200)
  if not body then return code end
  if o.json then emit_json(body)
  else
    out(body.thread.id .. " removed (branch " .. tostring(body.thread.branch)
      .. (body.branch_deleted and " deleted" or " kept") .. ")\n")
    if type(body.checkpoint) == "string" then errw("final checkpoint: " .. body.checkpoint .. "\n") end
  end
  return 0
end
C.rm = C.remove

-- POST, then wait for the op at `oppath(op)` (wait_op above).
local function post_and_wait(ctx, path, body, oppath, what)
  local dec, code, status, refused = api(ctx, "POST", path, body, 202)
  if not dec then return nil, code, refused end
  return wait_op(ctx, dec.op, oppath, what or "operation")
end

function C.cleanup(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local o = ctx.o
  local op, code = post_and_wait(ctx, "/threads/" .. esc(id) .. "/cleanup",
    { dry_run = o["dry-run"] or nil, fetch = o.fetch or nil, discard = o.discard or nil,
      force = o.force or nil },
    function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "cleanup")
  if not op then return code end
  if o.json then emit_json({ op = op })
  elseif op.state == "done" then
    local r = type(op.result) == "table" and op.result or {}
    local l = type(r.landed) == "table" and r.landed or {}
    out(string.format("%s %s (landed: %s into %s)\n", id, r.dry_run and "would be cleaned up" or "cleaned up",
      tostring(l.how), tostring(l.into)))
  else
    errw("boggart thread: cleanup refused: " .. tostring(op.error) .. "\n")
  end
  if op.state == "done" then return 0 end
  return (op.code == "conflict" or op.code == "busy") and M.EXIT.conflict
    or op.code == "forbidden" and M.EXIT.refused or M.EXIT.failed
end

function C.gc(ctx, pos)
  local o = ctx.o
  local days
  if o["older-than"] then
    days = tonumber((tostring(o["older-than"]):gsub("d$", "")))
    if not days or days < 0 then errw("boggart thread gc: --older-than takes days (7 or 7d)\n"); return M.EXIT.usage end
  end
  local op, code = post_and_wait(ctx, "/threads/gc", { older_than_days = days, dry_run = o["dry-run"] or nil,
    fetch = o.fetch or nil, discard = o.discard or nil, orphans = o.orphans or nil },
    function(x) return "/threads/gc/" .. esc(x.id) end, "gc")
  if not op then return code end
  if o.json then emit_json({ op = op }); return op.state == "done" and 0 or M.EXIT.failed end
  if op.state ~= "done" then errw("boggart thread: gc failed: " .. tostring(op.error) .. "\n"); return M.EXIT.failed end
  local r = op.result
  local verb = r.dry_run and "would clean" or "cleaned"
  for _, t in ipairs(r.cleaned or {}) do out(string.format("%s %s %s (landed: %s)\n", verb, t.id, tostring(t.branch), tostring(t.how))) end
  for _, t in ipairs(r.removed or {}) do
    out(string.format("%s %s %s (old job worktree%s)\n", r.dry_run and "would remove" or "removed", t.id,
      tostring(t.branch), t.branch_deleted and ", empty branch deleted" or ", branch kept"))
  end
  for _, t in ipairs(r.kept or {}) do out(string.format("kept %s %s: %s\n", t.id, tostring(t.branch), tostring(t.why))) end
  for _, d in ipairs(r.orphans or {}) do
    out(string.format("orphan %s (%s KiB%s)\n", d.path, tostring(d.kb), d.registered and ", registered with git" or ""))
  end
  out(string.format("worktrees: %s KiB before, %s KiB after; refs collapsed: %d\n", tostring(r.disk_before_kb),
    tostring(r.disk_after_kb), r.refs_collapsed or 0))
  return 0
end

function C.setup(ctx, pos)
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local o = ctx.o
  local op, code, refused = post_and_wait(ctx, "/threads/" .. esc(id) .. "/setup",
    { confirm = o.yes or nil, trust = o.trust or nil, retry = o.retry or nil },
    function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "setup")
  if not op then
    if type(refused) == "table" and refused.code == "confirm_required" and not o.json then
      errw("  run again with --yes once a person has said yes (--trust remembers it for this repo)\n")
    end
    return code
  end
  if o.json then emit_json({ op = op })
  elseif op.state == "done" then
    local r = type(op.result) == "table" and op.result or {}
    local st = type(r.setup) == "table" and r.setup or {}
    out(string.format("%s bootstrapped: setup %s%s\n", id, tostring(st.state or "none"),
      st.secs and string.format(" in %.1fs", st.secs) or ""))
  else
    errw("boggart thread: setup failed: " .. tostring(op.error) .. "\n")
  end
  return op.state == "done" and 0 or M.EXIT.failed
end

-- pr: POST /threads/:id/pr, which pushes the branch and runs `gh pr create`
-- in the serve; confirm semantics as commit and push (428 -> --yes).
-- pr status|checks|watch|fix (BMUX-46, BMUX-199): the PR after it is opened;
-- pr open is `pr` spelled out (BMUX-278).
local PR_SUB = { status = true, checks = true, watch = true, fix = true, open = true }

local function check_line(c)
  return string.format("%-8s %s%s", tostring(c.state), tostring(c.name), c.url and ("  " .. tostring(c.url)) or "")
end

local function pr_summary(st)
  local s = type(st.summary) == "table" and st.summary or {}
  return string.format("checks: %d passed, %d failed, %d pending%s (%s)", s.passed or 0, s.failed or 0,
    s.pending or 0, (s.skipped or 0) > 0 and (", " .. s.skipped .. " skipped") or "", tostring(s.state or "none"))
end

-- read the PR: through gh now (an op in the serve), or the last read (--cached)
local function pr_read(ctx, id)
  if not ctx.o.cached then
    local op, code = post_and_wait(ctx, "/threads/" .. esc(id) .. "/pr/refresh", {},
      function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "pr status")
    if not op then return nil, code end
    if op.state ~= "done" then
      if ctx.o.json then emit_json({ op = op })
      else errw("boggart thread: pr status failed: " .. tostring(op.error) .. "\n") end
      return nil, op.code == "not_found" and M.EXIT.not_found or M.EXIT.failed
    end
  end
  local body, code = api(ctx, "GET", "/threads/" .. esc(id) .. "/pr", nil, 200)
  if not body then return nil, code end
  if isnull(body.pr) then
    if ctx.o.json then emit_json(body) else errw("boggart thread: " .. id .. " has no pull request read yet\n") end
    return nil, M.EXIT.not_found, body
  end
  return body
end

local function pr_status(ctx, id)
  local body, code = pr_read(ctx, id)
  if not body then return code end
  if ctx.o.json then emit_json(body); return 0 end
  local st = body.pr
  out(string.format("#%s %s%s  %s\n", tostring(st.number), tostring(st.state), st.draft and " (draft)" or "",
    tostring(st.url)))
  out(string.format("review: %s  mergeable: %s%s  head: %s\n", tostring(st.review), tostring(st.mergeable),
    isnull(st.merge_state) and "" or (" (" .. tostring(st.merge_state) .. ")"), tostring(st.head_sha or "?"):sub(1, 12)))
  out(pr_summary(st) .. "\n")
  for _, c in ipairs(type(st.checks) == "table" and st.checks or {}) do
    if c.state == "fail" then out("  " .. check_line(c) .. "\n") end
  end
  out("watch: " .. (body.watch and "on (a failing check goes to the agent)" or "off") .. "\n")
  return 0
end

local function pr_checks(ctx, id)
  local body, code = pr_read(ctx, id)
  if not body then return code end
  local st = body.pr
  if ctx.o.json then emit_json({ api = body.api, thread_id = id, checks = st.checks, summary = st.summary })
  else
    for _, c in ipairs(type(st.checks) == "table" and st.checks or {}) do out(check_line(c) .. "\n") end
    out(pr_summary(st) .. "\n")
  end
  local s = type(st.summary) == "table" and st.summary or {}
  return (s.failed or 0) > 0 and M.EXIT.failed or 0
end

local function pr_watch(ctx, id, v)
  if v ~= "on" and v ~= "off" then errw("boggart thread pr watch: on or off\n"); return M.EXIT.usage end
  local body, code = api(ctx, "POST", "/threads/" .. esc(id) .. "/pr/watch", { on = v == "on" }, 200)
  if not body then return code end
  if ctx.o.json then emit_json(body) else out(id .. ": pr watch " .. v .. "\n") end
  return 0
end

local function pr_fix(ctx, id, names)
  local b = { checks = #names > 0 and names or nil }
  local failed
  local function start()
    local op, code = post_and_wait(ctx, "/threads/" .. esc(id) .. "/pr/fix", b,
      function(x) return "/threads/" .. esc(id) .. "/ops/" .. esc(x.id) end, "pr fix")
    if not op then return nil, code end
    if op.state ~= "done" then
      failed = op
      return nil, (op.code == "conflict" or op.code == "busy" or op.code == "turn_active") and M.EXIT.conflict
        or op.code == "not_found" and M.EXIT.not_found or M.EXIT.failed
    end
    local r = type(op.result) == "table" and op.result or {}
    if not ctx.o.json then
      out("sent " .. table.concat(type(r.checks) == "table" and r.checks or {}, ", ") .. " to the agent\n")
    end
    return r.turn
  end
  if ctx.o.detach then
    local turn, code = start()
    if not turn then
      if failed then errw("boggart thread: pr fix failed: " .. tostring(failed.error) .. "\n") end
      return code
    end
    if ctx.o.json then emit_json({ turn = turn }) end
    return 0
  end
  -- the turn the fix queued, streamed as `prompt` streams one; the stream is
  -- open before the fix is sent, so nothing of the turn is missed
  local turn, code, interrupted = follow_turn(ctx, id, start)
  if not turn then
    if failed then
      if ctx.o.json then emit_json({ op = failed })
      else errw("boggart thread: pr fix failed: " .. tostring(failed.error) .. "\n") end
    end
    return code
  end
  return turn_exit(ctx, turn, interrupted)
end

function C.pr(ctx, pos)
  local o = ctx.o
  local sub = pos[1]
  if sub and PR_SUB[sub] then
    table.remove(pos, 1)
    local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
    if sub == "status" then return pr_status(ctx, id)
    elseif sub == "checks" then return pr_checks(ctx, id)
    elseif sub == "watch" then return pr_watch(ctx, id, pos[2])
    elseif sub == "fix" then return pr_fix(ctx, id, { table.unpack(pos, 2) }) end
    -- `pr open <id>` is the spelled-out form of `pr <id>` (BMUX-278): the id
    -- is now pos[1], and it opens the pull request below
  end
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local body = o.body
  if body == "-" then body = io.read("a") or "" end
  return run_op(ctx, id, "pr", { title = o.title, body = body, base = o.base, remote = o.remote, repo = o.repo })
end

-- integrate BRANCH|THREAD... --base B [--repo P] [--apply] [--keep] (BSWARM-22)
function C.integrate(ctx, pos)
  local o = ctx.o
  if #pos == 0 then errw("boggart thread integrate: name the branches (or thread ids) to merge\n"); return M.EXIT.usage end
  if not o.base then errw("boggart thread integrate: --base BRANCH is required\n"); return M.EXIT.usage end
  local repo = o.repo or "."
  if repo:sub(1, 1) ~= "/" then repo = (uv.cwd() .. "/" .. repo):gsub("/%.$", "") end
  local b = { repo = repo, base = o.base, branches = {}, threads = {}, approve = o.apply or nil,
    confirm = (o.apply and o.yes) or nil, keep = o.keep or nil }
  for _, n in ipairs(pos) do
    if n:match("^t_[2-7a-z]+$") then b.threads[#b.threads + 1] = n else b.branches[#b.branches + 1] = n end
  end
  if #b.threads == 0 then b.threads = nil end
  if #b.branches == 0 then b.branches = nil end
  local status, dec = ctx.conn:call("POST", "/integrate", b)
  if not status then return unreachable(ctx, dec) end
  if status == 428 and not o.yes and interactive() and not o.json then
    if confirm_prompt(tostring(dec.error or "integrate needs confirmation")) then
      b.confirm = true
      status, dec = ctx.conn:call("POST", "/integrate", b)
      if not status then return unreachable(ctx, dec) end
    end
  end
  if status ~= 202 then
    if status == 428 and not o.json then
      errw("boggart thread: " .. tostring(dec.error) .. "\n  run again with --yes once a person has said yes\n")
      return M.EXIT.refused
    end
    return refusal(ctx, status, dec)
  end
  local op, c2 = wait_op(ctx, dec.op, function(x) return "/integrate/" .. esc(x.id) end, "integrate")
  if not op then return c2 end
  local r = type(op.result) == "table" and op.result or nil
  if o.json then emit_json({ op = op })
  else
    for _, e in ipairs(r and type(r.branches) == "table" and r.branches or {}) do
      local conf = type(e.conflicts) == "table" and #e.conflicts > 0 and (": " .. table.concat(e.conflicts, ", ")) or ""
      out(string.format("%-10s %s%s\n", tostring(e.state), tostring(e.name), conf))
    end
    if r and not isnull(r.worktree) and r.worktree then out("scratch worktree kept: " .. tostring(r.worktree) .. "\n") end
    if op.state == "done" then
      if type(r.applied) == "table" then
        out(string.format("%s moved %s -> %s (%s)\n", tostring(r.base), tostring(r.applied.from):sub(1, 12),
          tostring(r.applied.to):sub(1, 12), tostring(r.applied.how)))
      elseif r.clean and r.merged and r.merged > 0 then
        out(string.format("clean: %d branch%s would merge into %s (--apply to move it)\n", r.merged,
          r.merged == 1 and "" or "es", tostring(r.base)))
      elseif not r.clean then
        out("conflicts: not every branch merges into " .. tostring(r.base) .. "\n")
      else
        out(tostring(r.note or "nothing to integrate") .. "\n")
      end
    else
      errw("boggart thread: integrate refused: " .. tostring(op.error) .. "\n")
    end
  end
  if op.state ~= "done" then
    return (op.code == "conflict" and M.EXIT.conflict) or ((op.code == "forbidden" or op.code == "confirm_required")
      and M.EXIT.refused) or (op.code == "not_found" and M.EXIT.not_found)
      or (op.code == "bad_request" and M.EXIT.usage) or M.EXIT.failed
  end
  return (r and r.clean) and 0 or M.EXIT.conflict
end

-- merge: POST /threads/:id/merge (BMUX-201); confirm as commit (428 -> --yes)
function C.merge(ctx, pos)
  local o = ctx.o
  local id = need_id(ctx, pos); if not id then return M.EXIT.usage end
  local method = o.method or "squash"
  if method ~= "squash" and method ~= "merge" and method ~= "rebase" then
    errw("boggart thread merge: --method is squash, merge or rebase\n"); return M.EXIT.usage
  end
  return run_op(ctx, id, "merge", { method = method, force = o.force or nil, sha = o.sha,
    cleanup = o.cleanup or nil })
end

-- ---- entry ------------------------------------------------------------------------------------
-- main(args) -> exit code. Runs as a scheduler actor so HTTP and the
-- in-process serve share the one uv loop.
function M.main(args)
  local o, pos = M.parse(args or {})
  if not o then
    errw("boggart thread: " .. tostring(pos) .. "\n" .. M.USAGE)
    return M.EXIT.usage
  end
  local cmd = table.remove(pos, 1)
  if o.help or cmd == nil or cmd == "help" then
    (cmd == nil and not o.help and errw or out)(M.USAGE)
    return (cmd == nil and not o.help) and M.EXIT.usage or 0
  end
  local fn = C[cmd]
  if not fn then
    errw("boggart thread: unknown command " .. cmd .. "\n" .. M.USAGE)
    return M.EXIT.usage
  end
  local code = M.EXIT.failed
  bog.sched = bog.sched or require("sched")
  local co = coroutine.create(function()
    local ok, e = xpcall(function()
      local conn, why = find_serve(o)
      if not conn and why then
        errw("boggart thread: " .. why .. "\n")
        code = M.EXIT.usage
        return
      end
      if conn and conn.explicit then
        local status, h = conn:call("GET", "/health", nil, 3000)
        if not status then
          code = unreachable({ o = o, conn = conn }, h)
          return
        elseif status == 401 then
          code = refusal({ o = o, conn = conn }, 401, { error = "the serve refused the token", code = "unauthorized" })
          return
        end
      end
      if not conn then
        require("threadapi").one_shot = true
        local c2, w2 = start_local(o)
        if not c2 then
          errw("boggart thread: " .. tostring(w2) .. "\n")
          code = M.EXIT.failed
          return
        end
        conn = c2
      end
      local ctx = { o = o, cmd = cmd, conn = conn }
      local okc, r = xpcall(fn, debug.traceback, ctx, pos)
      if conn.close then conn.close() end
      if not okc then error(r, 0) end
      code = r or 0
    end, debug.traceback)
    if not ok then
      errw("boggart thread: " .. tostring(e) .. "\n")
      code = M.EXIT.failed
    end
  end)
  bog.sched.add("thread:cli", co)
  bog.sched.run({ should_stop = function() return bog.sched.by_id["thread:cli"] == nil end })
  return code
end

return M
