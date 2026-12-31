# The subprocess jail

The permission layer (`lua/perm.lua`, [approvals.md](approvals.md)) decides
whether a command may run by reading its text. It cannot see what the program
does once it starts: a build, a script or `python -c` can open whatever it
likes. The jail is the other half. The commands the model asks for run inside
an OS sandbox that holds their writes to the workspace and their network to
what the policy says, in the kernel, whatever the text said.

## What runs in it

- the `bash` tool
- `sys.exec` called by model-written Lua (a `define_tool` body, a skill's
  `provides` code)
- MCP stdio servers (below)
- a spawned agent's commands, at the stricter of its own `sandbox` and its
  parent's, and Fleet agents launched with a `sandbox` (below)
- verify commands: a skill's check, a goal's, a job's (`lua/runjob.lua`,
  `boggart build`) and the perf skills' builds and benchmarks (below)
- every build and suite of a [test run](testrun.md#the-callers-own-sandbox):
  the `test_run` tool, an agent's exit contract and `boggart test`

`proc.run` and the global `sys.exec` are also how trusted internals start
programs (git probes), and those keep the process's reach. The wrap is applied
by the runners above, never inside `lua/proc.lua`.

### Verify commands

A verify command runs the tests and makefiles the agent has just edited, so it
runs in the same jail, at the same mode and network, as that agent's `bash`. It
is a run of the test runner, which applies it (`lua/testrun/confine.lua`, the one
place). It may write:

- the folder it runs in: a job's worktree, the tree a goal was merged in, else
  the agent's own workspace. A `cd` in the command, or a skill's `dir`, does not
  move it
- its run folder, which holds the private `HOME`, `TMPDIR` and `XDG_*` it is
  given and is removed when it ends. This one also in `read-only`
- the temp dirs, and what `BOGGART_SANDBOX_WRITE` names

It reaches what the network policy allows. A command that failed after the jail
refused it something ends its output with the `sandbox (...) refused an
operation` line; a job's verdict carries that line as `reason`, and it goes back
to the agent with the rest of the output. If the sandbox was asked for and there
is none on this platform, the command is refused (exit 126), not run without it.

For a project that needs more, the person running it says so:

| the tests need | give |
|---|---|
| a cache folder that outlives the run | `BOGGART_SANDBOX_WRITE=/path/to/cache`, and name it in the command, since the command starts with a fresh environment: `CARGO_HOME=/path/to/cache cargo test` |
| to download something | `--sandbox-network allow` |
| a local service, on Linux | `--sandbox-network loopback` with `BOGGART_SANDBOX_PORTS=5432` |
| none of this | `--sandbox off` |

They hold for everything the run starts, not for the verify command alone. The
declared suites of a test run need the same: in a serve's default sandbox they
write to the workspace and the temp dirs and reach this machine only, and a
suite that starts a sandbox of its own cannot do that on macOS.
`git worktree add` in a linked worktree writes to the main repository's
`.git/worktrees`, so `perf_bisect` and `worktree_bench` run in a sandboxed
thread need that folder in `BOGGART_SANDBOX_WRITE`.

A job's agent runs in a child process, which is given its parent's settings, so
its own commands and its verify command are held to the same thing. `boggart
review` runs none of the model's commands: it reads the diff and answers.

### MCP stdio servers

`mcphost.add` takes a `sandbox` on a stdio spec (`lua/jail.lua`
`M.policy`):

| `sandbox` | the server runs |
|---|---|
| absent | under the process's mode (`--sandbox`, the unattended default) |
| `"off"` | unconfined |
| a mode | in that mode, rooted at the spec's `cwd` (else the current dir) |
| `{ mode, network, write_roots, tmp, ports }` | as stated; `write_roots` replaces the workspace, and `tmp` then defaults to false |

An unknown key is refused and nothing starts. A server the model adds with
`mcp_add` is always jailed (`workspace-write`, the session's network) unless
it asks for `sandbox="off"`, and that asks a person below auto mode (with
nobody to ask, it is refused). Under a thread's or an agent's own sandbox the
server gets the stricter of that and what was asked, `"off"` included. A server
a person set up is shared by every thread, so it follows the process and not the
thread that first calls it. The policy shows as `mode/network` (or `off`)
in `mcphost.list()`, `mcphost.servers()` (doctor, `/mcp`) and the `mcp` tool.

## Modes

| mode | writable |
|---|---|
| `off` | everything the user can write (the behaviour before the jail) |
| `workspace-write` | the workspace, its linked-worktree git metadata, the temp dirs, `/dev/null` and the tty |
| `read-only` | nothing but `/dev/null` and the tty |

"The tty" is the terminal the command runs in and, on macOS, any it opens itself, as `script`, `expect` and the tests of
terminal programs do. Your other terminal windows cannot be written to. On Linux they can: Landlock allows `/dev/pts`
as a whole.

The workspace is the agent's own: a thread's worktree, else the project root,
else the current directory. `bash`'s `cwd` argument only says where a command
starts. It never changes what is writable: from a subdirectory the whole
workspace still is, and a `cwd` outside it is no more writable than any other
outside path, even when a person approved the call. To let commands write in
another directory, name it in `BOGGART_SANDBOX_WRITE`. For a linked git worktree the
worktree's own git dir and the main repository's `objects`, `refs`, `logs` and
`packed-refs` (with its lock) are writable too, so a commit works; that repository's `hooks`
and `config` are not, since a hook written there would later run outside the
jail. The temp dirs are `$TMPDIR`, `/tmp` and, on macOS, the per-user temp and
cache dirs compilers keep their caches in. `BOGGART_SANDBOX_WRITE` adds more
(`:`-separated).

Hooks that a project keeps in its own files are not held back in this way. When
`core.hooksPath` names a folder of the work tree, or a hook runs a script or a
test from it, a sandboxed agent can change what that hook does, and the next commit
or push outside the sandbox runs it. That includes the commits boggart makes of a
child agent's work, where hooks run so that they can refuse one. Look at
changes to such files before you commit. `boggart build`, which nobody watches,
[runs no hooks](build.md#git-hooks) on its own commits and pushes.

In every mode but `off`, the credential files `perm.SECRETS` names (`.env`,
`.ssh/`, `.aws/credentials`, `.netrc`, private keys) cannot be read or written
on macOS. On Linux they cannot be written (they are outside the write roots
unless they sit in the workspace) but Landlock cannot hide them from reads:
see [Platforms](#platforms).

That list is paths only, so a key printed by a command, kept in a file nobody
listed, or returned by an MCP server is caught by content instead:
`lua/secretscan.lua` scans every tool result before it reaches the model, the
transcript or the evidence store. Known key formats (AWS access key ids,
GitHub, Anthropic, OpenAI, Slack, Stripe and Google API keys), PEM private key
blocks, `Bearer` tokens, and random-looking values assigned to a name such as
`password`, `token` or `api_key` become `[REDACTED:<kind>]`, and a
`tool:redacted` event `{name, count}` fires. Output with nothing to redact
comes back unchanged. The scan is linear in the output; `secretscan.enabled =
false` turns it off. The live `tool:output` stream of a running bash call is
not scanned, since a key can straddle two chunks; only the final result is.

Network (`--sandbox-network`, `BOGGART_SANDBOX_NETWORK`):

| policy | IP traffic |
|---|---|
| `loopback` (default on macOS) | localhost only; with `BOGGART_SANDBOX_PORTS` only those ports |
| `deny` (default on Linux) | none |
| `allow` | any |

On Linux, `loopback` needs the TCP ports it may use, in
`BOGGART_SANDBOX_PORTS` (`8080,5432`) or `jail.set{ ports = }`: Landlock
checks the port, not the address. Without ports the default there is `deny`,
and an explicit `loopback` is refused before anything runs.
Unix sockets are not part of this policy: see [Unix sockets](#unix-sockets).

A program whose connection is stopped reports an ordinary network error, so a
failed command whose output looks like one gets a line naming the policy and
`--sandbox-network` as a possible cause. The default holds for a spawned
child's commands too, on a worker thread or not: in an unattended run
`npm install` or `git fetch` needs `--sandbox-network allow`.

Fetches the agent makes itself (`web_fetch`) are not jailed commands; they
follow the egress policy in [egress.md](egress.md).

### Boggart's own serve

A command an agent runs is the same user as you. If it could read a serve's
token, or reach a serve that asks for none, it could answer its own approvals,
change a thread's mode and lift its own sandbox. In every mode but `off` it is
kept from acting as the owner:

| | macOS | Linux |
|---|---|---|
| the token files (`serve/` in the data directory, a `BOGGART_SERVE_TOKEN_FILE` elsewhere, the token files of [your other machines](machines.md)) | not read or written, and not reached by moving a folder they are in | not read, unless they lie in a folder the command may write in |
| `BOGGART_SERVE_TOKEN`, and a pane's own tokens | taken out of the command's environment | the same |
| the TCP port of the serve that runs the agent | refused under every network policy | refused with `deny` and `loopback`; with `allow` it connects, and is asked for the token |
| that serve's Unix socket | refused | connects on most kernels ([below](#unix-sockets)), and is answered 401 |
| any other serve's Unix socket | refused outside the workspace and the temp dirs; answered 401 where it connects | answered 401 |

On a Unix socket the serve asks the system about the program that connected. One
in a sandbox the serve itself is not in needs a [scoped token](serve-threads-api.md),
and gets what that token allows. So `boggart thread`, `boggart ctl` and `boggart
connect` do not work as you from an agent's sandboxed shell. Most often they stop
at the data directory, "is not writable", which there is the sandbox and not its
permissions; where they may write in it they say that the token is kept from
them. An agent does not need them: it has tools for spawning, worktrees and the
rest.

What this does not hold:

- **With the sandbox off nothing here is held.** That is the default of an
  interactive session, and of every run where there is no backend: a command can
  then read the token and act as you.
- On Linux before 7.1 a command that can reach your `systemd` or a Docker daemon
  through its socket has it run a program outside the sandbox, and that program
  can do all of this. `BOGGART_SANDBOX_SOCKETS=none` closes it ([Unix
  sockets](#unix-sockets)).
- The `test_run` tool runs the project's declared tests outside the sandbox
  unless their profile asks for one ([testrun.md](testrun.md)), and an agent can
  edit the files they run. A profile with `sandbox = "required"` holds them.
- A data directory inside a folder commands may write in (the workspace is your
  home folder, or `BOGGART_SANDBOX_WRITE` names it) is not hidden on Linux.
- A token given in `BOGGART_SERVE_TOKEN` or on a command line is in the serve's
  own process, where macOS shows it to every program of the same user. Use a
  token file; `boggart service` does.
- With the network policy `allow`, or a port in `BOGGART_SANDBOX_PORTS`, a
  command can still reach other services of yours, among them an `ssh` server
  that takes a key from your agent.

### Unix sockets

A program behind a Unix socket works outside the sandbox, whoever asks it: a
Docker daemon starts containers, a `tmux` server or the user's `systemd` starts
commands. So a command connects only to

- the sockets in its workspace, in `BOGGART_SANDBOX_WRITE` and in the temp dirs,
  where its own are, but not to those of `tmux`, `screen`, Emacs and VS Code
  there
- on macOS, the system's name lookup and log
- those the person running it names: `BOGGART_SANDBOX_SOCKETS=/var/run/docker.sock`
  (`:`-separated, a folder means all in it)

`BOGGART_SANDBOX_SOCKETS=none` allows no Unix socket at all, not even one of the
command's own. Some test suites and build daemons need theirs.

macOS holds this. On Linux it depends on the kernel:

| Landlock ABI (`boggart doctor`) | held |
|---|---|
| 9 (Linux 7.1) and later | all of it, and a command's own sockets work wherever they are. The names in the temp dirs above are not told apart |
| 6 to 8 (Linux 6.12 to 7.0) | abstract sockets only |
| below 6 | none |

`boggart doctor` says so where a socket's path is not held. There
`systemd-run --user touch FILE` writes a file the sandbox would refuse, and so
does a container started through Docker. On such a kernel
set `BOGGART_SANDBOX_SOCKETS=none`, which every kernel with a backend holds, or
run as a user with no such socket.

### A thread's own sandbox

One thread of a serve can run its commands in a stricter sandbox than the serve
does:

    boggart thread new "read the code" --sandbox read-only
    boggart thread mode t_... --sandbox workspace-write --sandbox-network deny
    boggart thread mode t_... --sandbox process     # back to the serve's

or `{"sandbox": "read-only"}` / `{"sandbox": {"mode": ..., "network": ...}}` on
`POST /threads` and `POST /threads/:id/mode`. It only narrows. A command gets
the stricter mode and the stricter network (`allow` < `loopback` < `deny`) of the
process's and the thread's, so `off` is refused here and a serve in `read-only`
stays read-only whatever a thread asks for. Where there is no sandbox a thread
cannot be given one.

It holds for everything the thread's turns start: `bash`, `sys.exec`, verify
commands, a job, an event handler or a workflow set up in the turn, a call
approved after a restart, and the agents it spawns, here or
[on another machine](machines.md). A thread that work makes (a child's, a
worktree's) gets it as its own, and so do a fork, a second thread on the same
checkout and a thread moved to another serve. It is kept over a restart, and
when the thread's conversation is resumed outside the serve with `--resume` or
`/resume`.

A change counts from the next command. An agent whose turn runs on a worker
thread takes it at its next turn, and an agent already running never gets a
looser one than it was started with. A stored value this version cannot read counts
as `read-only` without a network.

`GET /threads/:id` (`sandbox`, `effective_sandbox`), `boggart thread show` and
`boggart thread mode` say what a thread has. An agent cannot change it from its
own shell: `thread mode --sandbox` is refused there, and the sandbox keeps its
commands from the serve's token ([above](#boggarts-own-serve)).

Like the rest of this page it is about commands. The file tools (`write`,
`edit`, `apply_patch`) follow the thread's permission mode, so a thread that is
to change nothing also needs `--mode plan`.

A `boggart` in a terminal and a `boggart -p` run one session, so there
`--sandbox` is that session's own setting. Give it again when you resume.

### Spawned and Fleet agents

`spawn{ sandbox = "read-only" | "workspace-write" | "off" }` sets the jail
mode for that child's commands. It only narrows: the child runs at the
stricter of what it asked for and what its parent runs under (`off` <
`workspace-write` < `read-only`, its thread's own included), so a child of a
read-only agent that asks for `off` stays read-only, and its own children
inherit the same floor. The mode
is on the agent record (`rec.sandbox`), the spawn result says it, and the
child's `bash` and `sys.exec` apply the stricter of it and the process's mode.
An unknown mode refuses the spawn.

`POST /fleet/launch` takes `sandbox = { mode, network, write_roots, tmp,
ports }`. An unknown key or value is 400 and nothing starts. The terminal's
program is started through `boggart jail`: with `workspace-write` and no
`write_roots` it writes to its `cwd` (the thread's worktree), that worktree's
git metadata, the temp dirs, and, for a Boggart agent, its data dir; never
into another thread's worktree. A Boggart agent is also given
`BOGGART_SANDBOX`, `BOGGART_SANDBOX_NETWORK` and, with `ports`,
`BOGGART_SANDBOX_PORTS` in its environment, and
`--sandbox` and `--sandbox-network` when it has its default arguments, so its
own bash tool holds the model's commands to the same mode. On macOS a Boggart
agent has only that: a sandbox cannot be started inside a sandbox there, so its
program starts outside one, its file tools answer to the permission mode alone,
and `write_roots` or `tmp = false` for it is 400. One launched with a `cmd` or
`args` of its own is started in the jail all the same, and its bash tool is
refused. The Fleet row
carries `sandbox = { mode, network }`, which the terminal and Studio Fleet
views show. The session checkpoint keeps the `sandbox` asked for: a restart, and
a later resume, start the agent in the same jail, and where that cannot be
applied the agent stays stopped with the reason.

## Choosing the mode

Highest first:

1. `jail.set{ mode =, network =, write_roots =, sockets = }` from a front end
2. `--sandbox <mode>` and `--sandbox-network <policy>` on the command line
3. `BOGGART_SANDBOX`, `BOGGART_SANDBOX_NETWORK`
4. the default: `workspace-write` + `loopback` for unattended runs (`serve`,
   `-p`, `--headless`, `build`, and a [mode an extension
   registered](extending.md)) where the build has a jail backend; `off` for
   interactive sessions and everywhere there is no backend

`--sandbox off` (or `BOGGART_SANDBOX=off`) is the opt-out. A mode other than
`off` asked for explicitly on a platform with no backend is refused: the
command does not run, and the tool error says why. It is never quietly run
unsandboxed.

When the jail refuses something, the program sees `EPERM` ("Operation not
permitted"), and the tool result is a `permission_error` that starts
`sandbox (<mode>, network <policy>) refused an operation`, so the model knows
it was the sandbox and not the command. It ends with the switches above, for
the person who reads it.

## `boggart jail`

The mechanism is a subcommand of the one binary (`src/ljail.c`):

    boggart jail --profile '<json>' [--print] -- program [args...]

It applies the sandbox to itself and execs the program, so the policy binds
the program and everything it starts, and not the agent process. The profile:

| field | value | default |
|---|---|---|
| `write_roots` | absolute paths | none |
| `tmp` | `true`/`false`: also the temp and cache dirs | `true` |
| `read_deny` | globs (`**`, `*`, `?`, `~/`): no read or write | none |
| `network` | `allow` \| `loopback` \| `deny` | `deny` |
| `env_allow` | variable names: the program's whole environment | all of ours |
| `fallback` | `refuse` \| `none`: what to do with no backend | `refuse` |
| `ports` | TCP ports `loopback` allows (1..65535) | any on macOS; required on Linux |
| `read_roots` | Linux only: the trees it may read and run from | everywhere |
| `hide` | absolute paths: no read, write or connection. On Linux reads only, and not in a write root | none |
| `sockets` | absolute paths of Unix sockets, or folders of them, it may connect to besides those in `write_roots` | none |
| `no_sockets` | `true`/`false`: no Unix socket at all | `false` |
| `deny_ports` | TCP ports it may not connect to; on Linux not with `allow` | none |
| `env_drop` | variable names the program does not get | none |

Exit codes: 2 for a bad invocation or profile (an unknown field is
`jail: unknown profile field '<name>'`: a typo in a policy must not become a
weaker policy), 125 when no sandbox could be applied, 127 when the program
could not start. In each case nothing ran. Otherwise the exit code is the
program's. `--print` shows the generated policy (SBPL on macOS, the rule
list on Linux).

## Platforms

| OS | backend | `sys.caps().jail` |
|---|---|---|
| macOS | Seatbelt (`sandbox_init` with a generated SBPL profile) | `"seatbelt"` |
| Linux 5.13+ | Landlock (files) + seccomp (network), after `PR_SET_NO_NEW_PRIVS` | `"landlock"`, with `jail_abi` |
| Linux without Landlock | none | absent |
| Windows | none | absent |

`boggart doctor` prints a `jail:` line: `seatbelt`, `landlock abi N`, or
`unavailable`.

The Seatbelt profile starts from `allow default` and takes away writes,
secret reads and IP networking. A `deny default` profile would have to list
every service, sysctl and framework a shell and a compiler touch, and the
first one it missed would be a build failing for no visible reason. The jail
is about keeping a command's effects inside the workspace, which is about
writes and the network. It also refuses `open` and Apple events (`osascript`
telling another program what to do), which have a program outside do the work.

On Linux the limits are the kernel's, and the jail states them rather than
papering over them:

- Landlock is an allow-list. It cannot take one path out of a tree it allows,
  so `read_deny` is not enforced; `--print` says so. A profile that must hold
  reads gives `read_roots` (and must list the system trees a program needs:
  `/usr`, `/lib`, `/etc`...). `/proc` and `/dev` stay readable with it. `hide`
  is held by allowing everything beside the hidden path instead: a file put
  straight into a folder above it (`~` for `~/.boggart/serve`) while a command
  runs cannot be read by that command, only by the next.
- Writes: the write roots, `$TMPDIR`, `/tmp`, `/var/tmp`, `/dev/shm`, the XDG
  cache dir, and `/dev/null`, `/dev/zero`, `/dev/full`, `/dev/tty`,
  `/dev/pts`. A refused write is `EACCES` ("Permission denied").
- A write root that does not exist when the command starts is left out, so in
  a linked worktree git cannot create `packed-refs.lock` in the main
  repository: a commit works, deleting a branch or a tag there does not.
- `deny`: a seccomp filter lets `socket()` make `AF_UNIX` and `AF_NETLINK`
  sockets (files, and questions to this machine's own kernel) and nothing
  else: `AF_INET`, `AF_INET6`, `AF_PACKET`, `AF_VSOCK`, `AF_SMC` and the rest
  fail with `EACCES`. So does `io_uring_setup`, since io_uring can open
  sockets without `socket()`. A syscall from another architecture's table
  (x32, 32-bit) kills the program: the filter reads numbers for the native
  table only.
- `loopback`: Landlock ABI 4 port rules (bind and connect) for the listed
  ports, plus the same filter with TCP let through. The port rules see only
  TCP's `bind` and `connect`, so everything else that could carry IP is
  refused: UDP, raw, SCTP and MPTCP sockets, and a send with `MSG_FASTOPEN`,
  which connects by itself. Landlock matches ports, not addresses: a listed
  port is reachable on any host. Without ABI 4 or without ports it is exit 2,
  `jail: loopback needs landlock abi>=4 and ports`.
- Unix sockets are held as far as the kernel can: [Unix sockets](#unix-sockets).
- A command in the jail is marked, so that a serve on a socket can tell it from
  you: its hard limit for POSIX message queues is one byte below yours
  (`Max msgqueue size` in `/proc/PID/limits`). It cannot raise it again. Where
  that limit is 0 already the jail refuses (exit 125), and a program that has a
  lower one than the serve for another reason is taken for a sandboxed one.
- Landlock holds what files contain and where they are, not their mode, times
  or extended attributes: a command can still `chmod` or `touch` a file of the
  user's outside the write roots, which macOS refuses. It can also signal the
  user's other processes, as on macOS.
- Inside a container whose own seccomp profile hides the Landlock syscalls,
  there is no backend, and the jail refuses as on any platform without one.

## Not covered yet

- A Windows backend.
- Spawned foreign agents (`backend = "claude" | "codex"`) keep their own
  read-only/edit policy and are not run through `boggart jail`. Under a
  `read-only` sandbox, or with `sandbox = "read-only"`, they get their
  read-only one, asked for again at every start. Nothing else on this page
  reaches them: not a network limit, nor what keeps a command from the serve's
  token. Below auto mode a person is asked before one that can edit starts.
- A Fleet agent launched without `sandbox` runs unconfined, as before.
