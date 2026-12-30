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

`proc.run` and the global `sys.exec` are also how trusted internals start
programs (git probes, the test runner), and those keep the agent's reach. The
wrap is applied by the runners above, never inside `lua/proc.lua`.

### Verify commands

A verify command runs the tests and makefiles the agent has just edited, so it
runs in the same jail, at the same mode and network, as that agent's `bash`
(`lua/verify_cmd.lua` `M.exec`, the one place). It may write:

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

They hold for everything the run starts, not for the verify command alone.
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
Unix-domain sockets are not network here: they are files, and the write rules
decide which can be created.

A program whose connection is stopped reports an ordinary network error, so a
failed command whose output looks like one gets a line naming the policy and
`--sandbox-network` as a possible cause. The default holds for a spawned
child's commands too, on a worker thread or not: in an unattended run
`npm install` or `git fetch` needs `--sandbox-network allow`.

Fetches the agent makes itself (`web_fetch`) are not jailed commands; they
follow the egress policy in [egress.md](egress.md).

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
own shell: `thread mode --sandbox` is refused there. That is no wall by itself.
A command that can reach the serve's port and read its token file can call the
API as its owner, so give a thread that must not `--sandbox-network deny`.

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
own bash tool holds the model's commands to the same mode. The Fleet row
carries `sandbox = { mode, network }`, which the terminal and Studio Fleet
views show. The session checkpoint keeps the `sandbox` asked for: a restart, and
a later resume, start the agent in the same jail, and where that cannot be
applied the agent stays stopped with the reason.

## Choosing the mode

Highest first:

1. `jail.set{ mode =, network =, write_roots = }` from a front end
2. `--sandbox <mode>` and `--sandbox-network <policy>` on the command line
3. `BOGGART_SANDBOX`, `BOGGART_SANDBOX_NETWORK`
4. the default: `workspace-write` + `loopback` for unattended runs (`serve`,
   `-p`, `--headless`, `build`) where the build has a jail backend; `off` for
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
writes and the network.

On Linux the limits are the kernel's, and the jail states them rather than
papering over them:

- Landlock is an allow-list. It cannot take one path out of a tree it allows,
  so `read_deny` is not enforced; `--print` says so. A profile that must hold
  reads gives `read_roots` (and must list the system trees a program needs:
  `/usr`, `/lib`, `/etc`...). `/proc` and `/dev` stay readable with it.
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
- Unix sockets are not held: a command can connect to any the user can, an
  abstract one included, whatever the network policy. Where the program behind
  one starts things for whoever asks (the user's `systemd`, by
  `systemd-run --user`; a Docker daemon), what it starts is outside the
  sandbox. On a machine with such a socket the jail stops mistakes, not a
  command that means to get out: run as a user without one, or in a container.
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
  read-only one. A network limit does not reach them.
- A Fleet agent launched without `sandbox` runs unconfined, as before.
