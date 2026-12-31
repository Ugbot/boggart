# The approval inbox

One list of every gated tool call a person must answer, one shape, one door
(BMUX-163). `boggart serve` holds it; every surface (bmux Threads and its
inbox, `boggart thread`, the console, Studio, a script with curl) is a client.
Why there is one approval core, and how it differs from `/waitpoints`:
[adr/approvals-and-threads.md](adr/approvals-and-threads.md).

Studio's **Inbox** tab (`inbox:open`, or **Inbox** on the Fleet toolbar,
BMUX-164) shows the joined serve's list together with Studio's own local
sub-agents' parked asks, oldest first. The selected item shows why it asks and
the hunk it would write; **Allow** and **Deny** answer one call, **Always**
appears only where the item lists it and asks first, and **Open** goes to the
item's thread or its agent's Fleet row.

## Routes

`GET /approvals` lists every pending ask, oldest first. `?thread=<id>` narrows
it to one thread. An idle serve answers `{"approvals":[]}`.

`POST /approvals/:id` with `{"decision": "allow" | "deny" | "always" | "block"}`
answers one (`approve` and `reject` are accepted too). `block` denies the call
and every later call of that tool. `always` and `block` take a `scope`, one of
the item's `scopes` (see "Where a rule is kept"). The answer is
`{id, source, decision, outcome, scope?, rule_error?}`; `rule_error` says the
call was answered but the rule could not be saved. An id that is no longer pending (answered,
expired, cancelled, or never seen) is `409 {"code":"stale_request"}`. `always`
is refused (`400 unsupported_decision`) where it means nothing: a Fleet agent,
an ask parked before a restart that has no thread, and an orphan answered from
a process with no serve loop take allow or deny. `block` and `scope` are for an
ask parked in the serve that answers it; elsewhere they are refused the same way.

## Items

```
{ id, source, thread_id, session, agent_id, job, tool, summary, diff, why, args, credential,
  scope, run_id, program,
  created, deadline, state, orphaned?, decisions, scopes? }
```

`session` is the conversation that asks: `GET /trace?session=` has the calls it
made before ([invocation.md](invocation.md#reading-it-the-trace-bbone-181)).

- `source: "serve"`: an ask parked by this serve process, from a thread turn,
  a plain serve job (`POST /prompt`), or anything else that parked through
  perm. `id` is its `request_id`. `always` runs the call it answers and stops
  asking for that tool, inside the workspace, in the place the ask came from
  (see "What `always` covers", below). It is not persisted.
- A stopped agent's asks go with it: a cancel, or an operator's kill
  (`supervisor.kill`, `kill_all`), rejects what the agent had parked
  (`permission:resolved`, reason `killed by operator`). An agent it had
  started runs on after a kill, and keeps its own asks.
- An approved write or edit runs only where its ask said it lands (BMUX-247):
  the ask keeps the resolved target, and when the approved call runs the path
  is resolved again. If a link or a path component was repointed while the
  ask waited, the call is refused with `permission_error` naming the old and
  new target, nothing is written to either, and `permission:target_changed
  {request_id, tool, was, now, thread_id}` goes out. An ask parked before a
  restart keeps its resolved target (each file's, for a patch) in its saved
  row and is checked the same way when it is replayed, inside the workspace as
  well as outside; a refusal there is the `thread:approval_applied` event with
  `ok: false` and the reason.
- An approved call to an MCP server's tool runs only against the server and
  account its ask named (BBONE-146). The ask keeps an id made from the server's
  configuration (endpoint or command, headers, env) and its OAuth sign-in,
  and it is worked out again when the approved call runs, a replay after a
  restart included. A changed key, a new sign-in or a server no longer
  configured refuses the call with `permission_error`, and
  `permission:credential_changed {request_id, tool, was, now, thread_id}`
  goes out; a refreshed token is the same sign-in. Replacing the secret behind
  a `${NAME}` is a change too. The credential store makes the id
  (`auth.approval_id`): for a secret it uses which writing of the value this
  is, never the value, and it is keyed with the store's own key, so an id
  tells nobody who reads it what went in. In a store that is not
  sealed any write to the file counts as a change. A saved ask that names no
  account, or was parked by a version that made its ids another way, is refused.
- A call that goes out with git's or gh's own login is held to the same: the
  `push`, `pr_comments` and `pr_reply` tools, a tracker `issue` call, and a
  `bash` command that runs `git push`, `fetch`, `pull`, `clone` or `ls-remote`,
  or `gh`. `credential` says which address and login, for example `git push:
  github.com/acme/app over https, with gh's login alice`, and the approved call
  is refused when the remote, the helper, the ssh command or gh's account is
  another by then (`lua/gitlogin.lua`). It is read from git's configuration and
  the account names in gh's file: no helper, `gh` or `ssh` is run, and
  a secret is named by where it is, not read. Not told: which key an ssh agent
  offers, whose login a helper such as `osxkeychain` keeps, a token replaced
  under the same account, and anything a script, a makefile or a git alias runs
  by itself. A call to a [tracker](tracker.md) an MCP server serves is held to
  that server's account, like one of its own tools.
- `args` is what the call was given: one entry per argument, a nested value as
  its JSON text, control bytes stripped, credentials redacted (any string under
  a name like `password` or `token`), at most 2000 bytes each and 8000 in all;
  `"...": true` says some are left out. `credential` names the server, or the
  git or GitHub address, and how it is signed in to, never a secret. `scope` is the project the call was made
  in, `run_id` the run it belongs to, and `program` the source of the code-mode
  program that made it (`POST /mcp/code`), redacted the same way and cut at 4000
  bytes. Each is null where it does not apply. The bmux inbox, the Studio Inbox
  and `boggart thread approvals` show them all.
- `source: "fleet"`: a Fleet agent (`fleet.lua` roster, bmux-launched agents
  included) waiting for approval. The decision goes to the agent's own
  `approve` capability; `thread_id` is the thread the agent's session belongs
  to, or the one it was launched on while it has reported no session. A structured Claude Code row (`POST /fleet/launch` with
  `structured: true`, BMUX-334) runs with `--permission-prompt-tool stdio`:
  each tool call its permission mode does not already allow is listed here,
  oldest first, with the edit's hunk in `diff` for Edit/Write/MultiEdit, and
  allow/deny is written back to the agent as its `control_response`. A
  structured Codex row runs `codex exec --json` by default, which has no
  approval channel: it lists nothing here and its sandbox is the only gate.
  A serve started with `BOGGART_CODEX_PROTOCOL=app-server` drives Codex rows
  over `codex app-server` instead (Codex marks it experimental): the thread
  runs with `approvalPolicy: on-request`, each command or file-change
  approval Codex asks for is listed here (a file change with its hunk in
  `diff`), and allow/deny is answered as `accept`/`decline`.
- `source: "waitpoint"`, `orphaned: true`: an ask a serve process parked and
  did not live to hear answered (BSWARM-43, below). An orphan with no
  `thread_id` (a plain serve job's ask) has nowhere to run any more, so its
  `decisions` are `["deny"]` and `allow` is refused with
  `400 unsupported_decision`.

### Where a rule is kept

| `scope` | `always` / `block` holds for |
|---|---|
| `thread` | the thread the ask came from, until the serve stops or the thread's mode changes; the default for a thread's ask |
| `process` | this serve process, for an ask that came from no thread; the default there |
| `project` | the current project, saved; offered only while a project is current |
| `global` | every project, saved |

The two saved scopes write an entry in the per-tool table
([policy.md](policy.md), "The persisted per-tool table"), where it can be seen
and cleared. A saved block outranks any `always`. In the bmux inbox `A` and `B`
are pressed twice, and Tab between the presses changes the scope.

### What `always` covers

`always` is "stop asking about this tool here". It is never a grant to reach
outside the workspace, and it never widens anything but the place the ask
came from:

- **Scope.** An ask from a thread (its turn, a sub-agent the turn spawned, the
  turn resumed after a restart) widens that thread only, for as long as this
  serve process runs or until the thread's mode changes (BMUX-246). Other
  threads keep asking, and the process's `tool_policy` (`GET /permissions`)
  does not change. That holds for an ask parked before a restart and answered
  `always` after it too: the replay runs that call, and the grant is held for
  the thread by the serve that ran it. An ask with no thread (a plain
  `POST /prompt` job) widens the serve process, as before.
- **Writes, edits and ship verbs.** A path outside the workspace (a `../`
  path, an absolute path, a link whose target is outside) still asks,
  whatever `always` grants are held. Only a path rule in `permissions.lua`
  can allow one. The ask's `summary` and `diff.target` name where such a
  write lands.
- **integrate** and the other tools that confirm a second step. An `always`
  lets the call run without an ask, so nobody said yes to that call: when a
  rule asks about the git commands of an `approve: true` integrate, it is
  refused with `confirm_required`. The same goes for an ask parked before a
  restart and answered after it, and for `BOGGART_HEADLESS_POLICY=allow`. See
  [Integrate](serve-threads-api.md#integrate).
- **bash** (BMUX-243). What `always` covers is judged on the command's text,
  since the OS jail ([sandbox.md](sandbox.md)) is off in an interactive
  session unless asked for. Under an `always` for `bash` a
  command runs unasked only when every word in it resolves inside the
  workspace: relative names, paths below the workspace, absolute paths inside
  it, and the devices `/dev/null`, `/dev/stdout`, `/dev/stderr`, `/dev/stdin`,
  `/dev/tty`, `/dev/fd/N`. It still asks when the command:
  - names a path outside the workspace: an absolute path, `~`, a `../` climb
    past the workspace, or a name that is a link pointing out (`echo x >
    ../../outside/f`, `cp a /etc/x`, `cat ~/.profile`, `cd link-out`), in
    any position, quotes included;
  - holds a `cd`, `pushd` or `popd` that does not name its target, wherever
    the word appears: in command position or after any prefix (`eval cd`,
    `command -p cd`, `time -p cd`), as an argument (`xargs cd`), quoted
    (`eval "cd"`), or as an alias body (`alias x=cd`). A bare `cd`, `cd -`,
    `cd --`, `pushd +N`, `pushd`/`popd` without an argument and every `popd`
    ask, and so does `cd ''` and a target with a glob in it (`cd s*`). A
    named target is checked like any other word, so it must be inside the
    workspace. Even `echo cd` asks: the check does not try to tell command
    position apart;
  - names a relative path that leads out from where a `cd` or `pushd` in the
    command could have gone. After a named `cd`, every word is judged from
    the start and from every directory the command's `cd`s could reach, in
    any order (loops, functions and traps run text out of the order it is
    written in): `cd sub && touch link/x` asks when `sub/link` points out,
    and so does `cd sub && cd link`. A program told to work in another
    directory counts as a `cd` to it: `-C dir` (`git`, `make`, `tar`, `env`;
    also `tar -xC dir` and `make -Cdir`), `--chdir` and `--directory`. A
    glob there asks;
  - runs `find` with `-execdir` or `-okdir`: the command runs in each
    directory `find` picks, which the text cannot say;
  - holds a glob that could expand to one of the words checked by name:
    `cd`, `pushd`, `popd`, `source`, `.`, `alias`, `eval`, `CDPATH`,
    `cdable_vars`, a prefix such as `command`, `time` or `exec`, or one of
    `export`, `declare`, `typeset`, `readonly`, `local`, `env` (`c?`,
    `c[d]`, `c*`, `ev?l`, `??`, `*`). This asks whatever the directory holds
    now, because a file of that name can be made between the check and the
    run. In a command that holds one of those last six words, a glob that
    could match a name starting `CDPATH=` asks too (`export *.txt`);
  - changes what a later word means: an `alias`, `source` or `.` (a script
    run in this shell), or anything that mentions `CDPATH` or `cdable_vars`;
  - holds an expansion that could hide a path: `$VAR`, `${...}`, `$(...)`,
    backticks, `$'...'` quoting, or a `~user`, `~+` or `~-` prefix;
  - holds a brace expansion (`{a,b}`, `{1..3}`), or a glob (`*`, `?`,
    `[...]`) in a directory name. A glob in a word's last name is allowed
    when nothing it matches in that directory is outside (no link pointing
    out, and no `.*` that can match `..`);
  - has an unclosed quote at the top level;
  - holds quoted text that is read as a command (below) and either holds
    `$'...'` or `$"..."` quoting or does not read as a command at all.

  The words are read the way `sh` reads them, not split on punctuation:
  backslashes and quotes are removed first, so `\.\./x` and `.''./x` are
  judged as `../x`, and `#` comments are skipped. Words are split on space,
  tab and newline only: a carriage return is part of a word, as it is to
  `sh` (so `EOF\r` does not end a `<<EOF` here-document). Any quoted text
  holding shell punctuation is read again as a command, whatever command it
  is passed to (`sh -c '...'`, `eval '...'`, `echo '...' | sh`, a `trap`),
  and so is a here-document's body (`sh <<EOF`); `eval`'s words are joined
  and read as the command `eval` would run. In quoted text an unclosed quote
  (an apostrophe in a commit message) takes the rest of the text as one
  quoted word, which is itself read again: `sh` would stop at that quote, so
  this judges more than `sh` could run, never less. Text the reading cannot
  settle asks; nothing falls back to a looser reading.

  What this does not cover: text that becomes a command only after a
  program turns it into one (`printf 'cd\n' | sh`, `base64 -d | sh`, a
  script file run by `bash x.sh`, the names `xargs` or `find -exec` puts in
  a command) is the program's doing, like a build's.

  For a thread turn the workspace is the thread's worktree; for any other
  job it is the serve's directory, the project's roots and the directory
  `bash` starts in. This is a check on what the command names, not a jail:
  unless `--sandbox` puts it in one ([sandbox.md](sandbox.md)), a program the
  command starts (a build, a script) can still open what it likes. That is why a command needs an `always` for every new tool it
  reaches for, and why `auto` mode, which never asks, is a separate choice.
  A `bash` rule in `permissions.lua` names its commands: its allow is not
  held to the paths they name, but it has to cover every command on the line,
  and it says nothing about a `cwd` outside the workspace
  ([policy.md](policy.md), "Rules of your own").

The workspace the guards judge against (BMUX-244): a thread turn's workspace
is its worktree, and only that. A relative path resolves from it, a thread's
`bash` starts in it (whatever characters its name has), and the serve's own checkout and the project's other
roots are outside it.

`diff` is the write or edit hunk (`{path, added, removed, hunk, truncated}`),
the same shape as on `permission:ask`. `created` and `deadline` are unix
seconds. Times and ids are the server's. In a `summary`, control characters
other than newline and tab, and the characters that reorder text, are replaced
by `?`: the model wrote what it quotes, and the card must read as what will run.

## Events

An ask still unanswered after ten seconds goes out once as an OS notification
and as `inbox:waiting`, with a `bmux://inbox/<id>` link that opens the ask and
never answers it ([bmux-ctui](bmux-ctui.md)). A browser that subscribed is told
with its page closed too ([web-push](web-push.md)).

On the bus, and so on `GET /events`: `approval:new {id, thread_id?, item}`
once per item, and `approval:resolved {id, decision, reason, outcome,
thread_id?, decided_by?}` once per item, whether it was answered, expired, cancelled or
answered elsewhere (an agent's own pane). Both are on `GET /threads/events`
too, replayed with `since`, with `thread_id: null` for an ask that belongs to no
thread. Thread asks also appear on the thread's own log (`permission:ask`,
`thread:approval_decided`, `thread:approval_expired`,
`thread:approval_applied`, `thread:approval_deferred`).

`decided_by` is `{principal?, token?}`: who answered. The serve's own token is
the person running the serve; a paired token is the principal it is bound to,
with the token's id (never the token). It is also in the answer to the POST, in
`thread:approval_decided` and `thread:approval_applied`, and is kept when the
decision is applied by a later serve. An ask that expired, was cancelled or was
answered in an agent's own pane has none.

## Headless policy

`BOGGART_HEADLESS_POLICY=inbox` (BMUX-165) makes serve park every job's
gated calls in the inbox, not only a thread turn's; without it, a job that is
not a `park` thread turn resolves asks through the headless policy (unset:
deny). A code-mode program's gated calls (`POST /mcp/code`) park here with the
variable unset too, as `agent: "code mode"`; an explicit `deny`, `allow` or
`queue` decides them instead
([be-driven.md](be-driven.md)). The park deadlines apply: an ask expires after
`BOGGART_SERVE_PARK_TIMEOUT` seconds (default 600), or
`BOGGART_SERVE_PARK_CONTENDED` (default 60) once other work is queued, and an
expired ask counts as a deny. A timeout that is not a positive finite number
falls back to the default, and one above a week is clamped to a week, so every
deadline can be computed and stored. Outside serve there is no inbox: `-p` and
`--headless` refuse those calls and exit 3 with `refused` on stderr, as they do
for any refused call.

An extension can answer these asks before the headless policy does by
registering an approval provider (`perm.add_provider`, see
[extending.md](extending.md), "Core hooks for extensions"). Its asks are
tracked like any other, so they show in the pending list and
`perm.resolve` answers them; the record names the provider
(`rec.provider`), whoever decided (`rec.actor`) and, for an ask raised inside a
model tool call, that call's `rec.tool_use_id` and `rec.thread_id`, so a
provider that keeps its own record of the ask elsewhere can key it by the
call. An ask a sub-agent's actor relays to the main thread keeps its id. An ask a provider leaves
unanswered expires after `BOGGART_APPROVAL_TIMEOUT` seconds (default 900).

A provider can also claim asks that a person here would answer (`claims`, the
same section). The ask is listed with `decisions: ["allow", "deny"]`; an answer
to it goes to the provider and has the outcome `sent`, and the ask stays listed
until the provider decides. `always` and `block` are refused with
`400 unsupported_decision`, and a second answer the provider does not take with
`409 stale_request`. An ask parked before a restart and allowed after it is not
run if a provider claims it: the call has to be asked for again.

## Waitpoints: asks survive a restart

Every serve ask is written to the store (`kv` key `approval:<id>`) before it
is announced, and deleted when it settles. When serve stops (SIGTERM,
`POST /shutdown`) with asks parked, their rows stay; the next serve lists them
as orphans.

The row holds the call's full tool input (up to 256 KiB) in plain text in
`$BOGGART_HOME/boggart.db`: the same trust level as the transcripts kept
there, and the reason the home directory is 0700.

Several serves can run on one `BOGGART_HOME` at once (each on its own port,
with its own token file), and they share one store. So every row names its
owner, `{tag, pid, host, mid, space}`: the process that parked it, or later the one
applying it. A row whose owner is alive belongs to that process: no other
serve lists it, and `POST /approvals/:id` on another serve returns
`409 stale_request` ("belongs to a live serve"). A row becomes an orphan only
once its owner is gone: its pid no longer runs on this host, or this host's
pid now carries a different process tag (a restart that got the same pid). An
owner on another host cannot be probed and is trusted until the row's
deadline. Where the kernel says what a pid belongs to (Linux), `space` holds
the boot id and the pid namespace: the same one is this host whatever it is
called, and a different one under another hostname (a container that mounts the
host's `/etc/machine-id`, a cloned VM) cannot be probed (BMUX-303). Otherwise
"this host" is judged by `mid`, the machine's stable id (the
platform UUID on macOS, `/etc/machine-id` on Linux), when the row has one,
and by the hostname only for older rows: macOS renames the host on a
network change, and a dead owner on this very machine must not look remote
(BMUX-235). A thread's lease names its holder's machine the same way. A pending row more than 60 s past its deadline is treated as
ownerless whoever holds its pid, since a live owner expires its own asks at
the deadline; this frees rows whose pid was reused. A running serve re-reads
the rows every second, so an ask whose owner dies is listed without a
restart, and one another serve settled drops out.

Every change of state after the park is a compare-and-set on the row exactly
as it was read from the store at decision time, never on a copy held in
memory: `pending -> applying` (claimed by this serve), `pending -> decided`,
`decided -> applying`, or delete. When two serves answer one orphan, one wins
and the other gets `409 stale_request`, and the call runs once.

The turn that parked an orphan ended with its process, so:

- approving it queues a replay job that runs that exact call once, in the
  thread's worktree, through the ordinary gate (a guard that denies still
  denies). The stored input is checked against its `input_hash` first; a row
  that does not match, or whose input was too large to keep (256 KiB), fails
  cleanly and nothing runs. The row is claimed (`applying`, owned by this
  serve) before the job is queued, so a replay whose serve dies mid-run is
  reported as outcome unknown by the next serve to see it and never run twice;
  a replay cancelled while it ran is reported the same way. The thread's log
  gets `thread:approval_applied {request_id, ok, result, resumed, note?}`.
  When the thread's transcript still ends in the round that made the call
  (its result was recorded `[interrupted]` at the restart), the real result
  takes that place and the turn is queued again with no new prompt
  (`resumed: true`), so the model sees what it did and goes on, as after a
  live approval. Otherwise `note` says the turn ended at the restart and
  needs a new prompt. A replay that never started (the thread is leased by
  another live process, the job was cancelled while queued, or serve stopped
  with it still queued) puts the row back to pending, owned by whoever
  parked it, and logs `thread:approval_deferred`: the ask is listed again
  rather than lost.
- denying it deletes the row and writes the denial to the thread's log.
- a process with no serve loop (a script, or a TUI or Studio surface that
  calls `approvals.decide` against the store) cannot run the call, so it
  records the answer: the row becomes `decided` (`outcome: "decided"`), and
  the next serve to start, or the next sweep of one already running, applies
  it once (an allow is replayed, a deny is written to the thread's log).
- it keeps the deadline it was parked with: past it, it expires (every wait
  has a deadline).

The replay is a queued job, so it runs after any turn ahead of it, including
one that is itself parked on an ask.

## Non-interactive permission mode

Runs with nobody at a terminal (serve, `-p`, `--headless`, workers, the
in-process thread CLI, a swarm without its dashboard) do not take the mode the
TUI or Studio saved (`config.perm.mode`, BSWARM-29). They use
`BOGGART_PERM_MODE` (default `smart`) and say once on stderr when the saved
mode differs. `--perm MODE` does the same on the command line and beats the
variable. An unknown mode stops the run
([policy](policy.md#a-mode-nobody-knows)). `POST /permissions` changes the
serve process's mode only.
