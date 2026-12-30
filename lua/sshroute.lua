-- sshroute.lua -- `boggart ssh HOST` (BMUX-56): attach the Bmux workspace of a
-- boggart serve running on another machine, over ssh.
--
-- The route is three commands, each of which a person could type (and
-- `--print-only` prints them):
--
--   1. ensure  ssh HOST /bin/sh -c '<script>' boggart-ssh NAME [BIN]
--              finds the remote binary (BIN, PATH, the install layout
--              ~/.local/opt/boggart/current/bin, then ~/.local/bin, which a
--              command run over ssh often lacks), asks `ctl health` on
--              ~/boggart-run/NAME.sock and starts a detached
--              `serve --socket ... --bmux-session NAME` only when nothing
--              answers. It prints `socket=<absolute path>` for step 2.
--   2. forward ssh -N -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes
--              -L LOCAL:REMOTE HOST
--   3. attach  boggart bmux --socket LOCAL
--
-- LOCAL is $BOGGART_HOME/remote/<host>-<name>.sock in a 0700 directory: the
-- forward carries no token (a socket serve trusts whoever can open the
-- socket), so the directory's mode is the only lock on it.
--
-- A running serve is never restarted: it holds the session's terminals and
-- agents, and the second attach is the case this exists for. The forward is
-- torn down and the local socket removed when the attach exits.
--
-- Commands run with the terminal's stdin and stderr so ssh can ask for a
-- password or a host key; they are not detached, so a Ctrl-C reaches them too.
local uv = require("uv")
local M = {}

M.DEFAULT_SESSION = "main"
M.REMOTE_DIR = "boggart-run"
M.HOME_BINS = { ".local/opt/boggart/current/bin/boggart", ".local/bin/boggart" }
M.FORWARD_WAIT_S = 20

M.USAGE = [[
usage: boggart ssh HOST [--session NAME] [--print-only] [--check]
                        [--remote-bin PATH] [--ssh PROGRAM]

Attach the Bmux workspace of a boggart serve on HOST over ssh. Starts
`boggart serve --socket ~/boggart-run/NAME.sock --bmux-session NAME` on HOST
when none answers there (a running one is reused, never restarted), forwards
its socket to $BOGGART_HOME/remote/, attaches `boggart bmux` and removes the
forward when the attach exits.

  --session NAME     the remote serve and Bmux session (default: main)
  --print-only       print the three commands; run nothing
  --check            instead of attaching, ask `ctl health` through the
                     forward and exit with its status
  --remote-bin PATH  the boggart binary on HOST (default: PATH, then
                     ~/.local/opt/boggart/current/bin/boggart, then
                     ~/.local/bin/boggart)
  --ssh PROGRAM      the ssh client to run (default: $BOGGART_SSH, else ssh)
]]

local function shq(v)
  v = tostring(v)
  if v:match("^[%w%._/:=@{}%-]+$") then return v end
  return "'" .. v:gsub("'", "'\\''") .. "'"
end

-- Runs under the remote login shell's `/bin/sh -c '...'`, so it must hold no
-- single quote: the wrapper is the one quoting rule sh, bash, zsh and fish
-- agree on. One line, so --print-only prints one command per line (hence no
-- entry may end in `&`, which `; ` would turn into a syntax error). NAME and
-- BIN arrive as positional parameters, never spliced in.
M.ENSURE = table.concat({
  'name="$1"; bin="$2"',
  'if [ -z "$bin" ]; then bin=$(command -v boggart 2>/dev/null || true); fi',
  'for b in ' .. table.concat(M.HOME_BINS, " ")
    .. '; do if [ -z "$bin" ] && [ -x "$HOME/$b" ]; then bin="$HOME/$b"; fi; done',
  'if [ -z "$bin" ]; then echo "boggart ssh: no boggart on the remote PATH, nor ~/'
    .. table.concat(M.HOME_BINS, " or ~/") .. '; pass --remote-bin" >&2; exit 127; fi',
  'if [ ! -x "$bin" ]; then echo "boggart ssh: $bin is not an executable on this host" >&2; exit 127; fi',
  'run="$HOME/' .. M.REMOTE_DIR .. '"; mkdir -p "$run" && chmod 700 "$run" || exit 1',
  'sock="$run/$name.sock"',
  'if "$bin" ctl --socket "$sock" health >/dev/null 2>&1; then echo "socket=$sock"; echo "state=running"; exit 0; fi',
  'nohup "$bin" serve --socket "$sock" --bmux-session "$name" </dev/null >"$run/$name.log" 2>&1 & i=0',
  'while [ "$i" -lt 150 ]; do if "$bin" ctl --socket "$sock" health >/dev/null 2>&1; then'
    .. ' echo "socket=$sock"; echo "state=started"; exit 0; fi; sleep 0.2; i=$((i+1)); done',
  'echo "boggart ssh: the serve on this host did not answer; see $run/$name.log" >&2; exit 1',
}, "; ")
assert(not M.ENSURE:find("'", 1, true), "ensure script must not contain a single quote")

-- ---- arguments ---------------------------------------------------------------
function M.parse(args)
  local o, i = { session = M.DEFAULT_SESSION }, 1
  local function value(flag)
    i = i + 1
    local v = args[i]
    if v == nil or v == "" then error(flag .. " needs a value", 0) end
    return v
  end
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then o.help = true
    elseif a == "--print-only" then o.print_only = true
    elseif a == "--check" then o.check = true
    elseif a == "--session" then o.session = value(a)
    elseif a == "--remote-bin" then o.remote_bin = value(a)
    elseif a == "--ssh" then o.ssh = value(a)
    elseif a:sub(1, 1) == "-" then error("unknown option " .. a, 0)
    elseif o.host then error("one host only (got " .. o.host .. " and " .. a .. ")", 0)
    else o.host = a end
    i = i + 1
  end
  if o.help then return o end
  if not o.host then error("a host is required", 0) end
  -- A host or session that starts with '-' would be read as an ssh option or
  -- a shell flag on the far side; neither has a reason to.
  if not o.host:match("^[%w_][%w%._@:%-]*$") then error("not a host: " .. o.host, 0) end
  if not o.session:match("^[%w_][%w%._%-]*$") then error("not a session name: " .. o.session, 0) end
  if o.remote_bin and (o.remote_bin:find("[%s'\"]") or o.remote_bin:sub(1, 1) == "-") then
    error("--remote-bin must be a plain path", 0)
  end
  return o
end

-- ---- the three commands ------------------------------------------------------
function M.local_dir(home) return home .. "/remote" end

function M.local_socket(home, host, session)
  return M.local_dir(home) .. "/" .. host:gsub("[^%w%._%-]", "_") .. "-" .. session .. ".sock"
end

function M.ensure_argv(o)
  local argv = { o.host, "/bin/sh -c '" .. M.ENSURE .. "' boggart-ssh " .. o.session }
  if o.remote_bin then argv[2] = argv[2] .. " " .. o.remote_bin end
  return argv
end

function M.forward_argv(o, local_sock, remote_sock)
  return { "-N", "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindUnlink=yes",
           "-L", local_sock .. ":" .. remote_sock, o.host }
end

local function line(prog, argv)
  local out = { shq(prog) }
  for _, a in ipairs(argv) do out[#out + 1] = shq(a) end
  return table.concat(out, " ")
end

function M.plan(o, home)
  local ssh = o.ssh or "ssh"
  local local_sock = M.local_socket(home, o.host, o.session)
  return {
    "# {socket} is the socket= line the first command prints",
    line(ssh, M.ensure_argv(o)),
    line(ssh, M.forward_argv(o, local_sock, "{socket}")),
    line("boggart", o.check and { "ctl", "--socket", local_sock, "health" } or { "bmux", "--socket", local_sock }),
  }
end

-- ---- running them ------------------------------------------------------------
-- A child with the terminal's stdin and stderr. stdout is the terminal too,
-- unless capture is asked for. Not detached: Ctrl-C belongs to it as well.
local function spawn(prog, argv, capture)
  local h = { done = false, out = {} }
  local pipe = capture and uv.new_pipe(false) or nil
  local handle, perr = uv.spawn(prog, { args = argv, stdio = { 0, pipe or 1, 2 } }, function(code, sig)
    h.code = (sig and sig ~= 0) and 128 + sig or code
    h.done = true
  end)
  if not handle then
    if pipe then uv.close(pipe) end
    h.done, h.code, h.err = true, 127, tostring(perr)
    return h
  end
  h.handle, h.pipe = handle, pipe
  if pipe then
    h.eof = false
    uv.read_start(pipe, function(err, chunk)
      if chunk then h.out[#h.out + 1] = chunk else h.eof = true; uv.close(pipe) end
    end)
  end
  return h
end

local function wait(h, deadline_s)
  local stop = deadline_s and uv.hrtime() + deadline_s * 1e9
  while not h.done or (h.pipe and not h.eof) do
    if stop and uv.hrtime() > stop then return false end
    uv.run("once")
  end
  return true
end

local function kill(h)
  if h.handle and not h.done then pcall(uv.process_kill, h.handle, "sigterm") end
  local stop = uv.hrtime() + 5e9
  while not h.done and uv.hrtime() < stop do uv.run("nowait"); uv.sleep(10) end
  if not h.done then pcall(uv.process_kill, h.handle, "sigkill"); wait(h, 2) end
end

-- `ctl health` against a socket, quietly: is anything answering there?
local function healthy(exe, sock)
  local h = spawn(exe, { "ctl", "--socket", sock, "health" }, true)
  wait(h, 10)
  return h.done and h.code == 0
end

local function ensure_dir(dir)
  if not uv.fs_stat(dir) then
    local ok, err = uv.fs_mkdir(dir, 448)
    if not ok and not uv.fs_stat(dir) then return nil, err end
  end
  -- An existing directory may have been made with a looser umask; the forward
  -- has no token, so the mode is what keeps other users off it.
  local ok, err = uv.fs_chmod(dir, 448)
  if not ok then return nil, err end
  return true
end

function M.run(o, env)
  local out, err = env.out, env.err
  local ssh, exe = o.ssh or os.getenv("BOGGART_SSH") or "ssh", env.exe
  if o.ssh == nil and ssh ~= "ssh" then o.ssh = ssh end
  if o.print_only then
    out(table.concat(M.plan(o, env.home), "\n") .. "\n")
    return 0
  end

  local dir = M.local_dir(env.home)
  local okd, derr = ensure_dir(dir)
  if not okd then err("boggart ssh: cannot make " .. dir .. ": " .. tostring(derr) .. "\n"); return 1 end
  local local_sock = M.local_socket(env.home, o.host, o.session)
  if uv.fs_stat(local_sock) and healthy(exe, local_sock) then
    -- StreamLocalBindUnlink would take the path from under the session that
    -- owns this forward; the person most likely wants that session instead.
    err("boggart ssh: " .. local_sock .. " is already forwarded (another `boggart ssh` is attached);\n"
      .. "attach it with: boggart bmux --socket " .. local_sock .. "\n")
    return 1
  end

  -- 1. ensure
  local ens = spawn(ssh, M.ensure_argv(o), true)
  wait(ens)
  local text = table.concat(ens.out)
  local remote_sock = text:match("socket=([^\r\n]+)")
  if ens.code ~= 0 or not remote_sock then
    err("boggart ssh: could not reach or start the serve on " .. o.host
      .. " (exit " .. tostring(ens.code) .. (ens.err and ", " .. ens.err or "") .. ")\n")
    return ens.code ~= 0 and ens.code or 1
  end
  local state = text:match("state=(%w+)") or "running"
  err("boggart ssh: " .. o.host .. " serve " .. (state == "started" and "started" or "already running")
    .. " at " .. remote_sock .. "\n")

  -- 2. forward
  local fwd = spawn(ssh, M.forward_argv(o, local_sock, remote_sock), false)
  local up, stop = false, uv.hrtime() + M.FORWARD_WAIT_S * 1e9
  while not fwd.done and uv.hrtime() < stop do
    if uv.fs_stat(local_sock) and healthy(exe, local_sock) then up = true; break end
    uv.run("nowait"); uv.sleep(100)
  end
  local function teardown()
    kill(fwd)
    -- ssh leaves the bound path behind; a dead socket file would make the
    -- next run's "already forwarded" probe slower and the directory untidy.
    os.remove(local_sock)
  end
  if not up then
    teardown()
    err("boggart ssh: the forward to " .. o.host .. " did not come up"
      .. (fwd.done and " (ssh exited " .. tostring(fwd.code) .. ")" or "") .. "\n")
    return 1
  end

  -- 3. attach (or the health check that stands in for it)
  local argv = o.check and { "ctl", "--socket", local_sock, "health" } or { "bmux", "--socket", local_sock }
  local att = spawn(exe, argv, false)
  wait(att)
  teardown()
  return att.code or 1
end

-- `boggart ssh ...`: (text, exit code) like the other scripted verbs, except
-- that the attach writes to the terminal itself.
function M.cli(args, env)
  local okp, o = pcall(M.parse, args or {})
  if not okp then return "boggart ssh: " .. tostring(o) .. "\n" .. M.USAGE, 2 end
  if o.help then return M.USAGE, 0 end
  return nil, M.run(o, env)
end

return M
