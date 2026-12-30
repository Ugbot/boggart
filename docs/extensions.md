# Packs: versioned Lua extensions

A pack is a directory of Lua files with a `pack.lua` manifest. It brings
skills, tools, workflows and event hooks as one versioned unit, says which host
API it was written for and which other packs it needs, and can carry a profile
(model, policy, MCP servers) for the runs that use it. The loader is
`lua/extensions/loader.lua`; its suite is `tests/extensions.lua`.

There is one pack format and one loader. A boot extension
(`lua/ext.lua`, [extending.md](extending.md)) named `pack:<id>` is this same
manifest with an `entry`; its declared parts are activated here. A single
skill file, a `define_tool` file and a plain extension module are still
edited in place. A pack exists for what in-place editing cannot do:
change several files at once or not at all, and let a run that started on the
old code finish on it.

## The manifest

    -- pack.lua: data only. It loads with an empty environment and a capped
    -- instruction count, so code in it cannot run.
    return {
      format  = 1,                    -- manifest format; required, checked exactly
      id      = "acme.review",        -- lower-case letters, digits, . - _
      version = "1.2.0",              -- MAJOR.MINOR.PATCH
      host    = "^1.0",               -- host API range this pack works with
      core    = "0.2.0",              -- optional: oldest boggart it runs on
      depends = { ["acme.base"] = "^1.0" },
      skills    = { review_notes = "skills/review_notes.lua" },
      tools     = { acme_lint    = "tools/lint.lua" },
      workflows = { ["acme.flow"] = "workflows/flow.lua" },
      hooks     = { { on = "tool:after", file = "hooks/audit.lua" } },
      profile   = { model = "role:reviewer",
                    policy = { mode = "smart", tool_policy = { bash = "ask" } },
                    mcp = { "github" } },
      entry     = "init",             -- optional: a boot extension (see below)
      files     = { "util.lua" },     -- optional: modules the entry requires
      capabilities = { tools = { "read", "grep" }, mcp = { "github" },
                       exec = false, write = false, network = true },
    }

Every path is relative to the pack and ends in `.lua`; `..` is refused. The
manifest and the skill, tool and hook files are read once, as strings, numbers,
booleans and tables of them; one that holds a function is refused. Code goes in
a tool or hook `body`, a workflow or the `entry`.

| Entry | File format | How it runs |
|---|---|---|
| `skills` | a skill table, as in `lua/skills/*.lua` (data: no function anywhere in it, no `provides`, no `components`) | resolved like any skill |
| `tools` | the `define_tool` file: `return { description, input_schema, body, cpu? }` | the tool sandbox, the same as `define_tool` |
| `workflows` | ordinary workflow source (`lua/workflow.lua`) | the workflow sandbox; registered at the pack's version |
| `hooks` | `return { body = "..." }` | the tool sandbox, bounded, with `args = { event, data }`; an error is logged, never raised into the emitter |
| `profile` | data | applied to agents run under the pack (below) |
| `capabilities` | data | what the pack's skills may reach; held at activation (below) |
| `entry` | a boot extension (`lua/ext.lua`) | host authority; only when the pack is named as an extension and [trusted](#trust-what-a-pack-may-do), never by `activate` |

Version ranges are space-separated comparators that must all hold: `^1.2`
(same major, at least 1.2), `~1.2.3` (same minor), `>=1 <2`, `=1.0.0` or a
bare version (exact), `*`. The host API is `loader.HOST_API` (now `1.0.0`);
its major changes when the manifest, the tool file format, the hook payload or
the workflow contract changes shape.

`pack.lua`, skill and tool files are plain data, at most 50,000 values and 8 MB of
text once every reference is written out in full, built in at most 64 MB.

## Capabilities and signatures

`capabilities` says what the pack's skills may reach: the tools they name
(`tools`), the MCP servers whose tools they name (`mcp`), and whether any of
those run programs (`exec`), write (`write`) or go to the network
(`network`). The tools that run git (`commit`, `push`, `integrate`, `worktree`,
`checkpoint`, `restore`, `history`, `git_diff`, `tracker`, and `pr_comments` and
`pr_reply` through `gh`) need `exec`: git runs the hooks, filters and commands
the repository names. Tools the pack brings itself are always within reach. A pack
that declares capabilities is held to them when it activates: a skill naming
a tool outside them, or a tool that needs a flag the manifest leaves false,
refuses the whole pack (`capability_exceeded`). A pack without the field
declares nothing, which matters once it is not yours ([trust](#trust-what-a-pack-may-do)).

A skill pack is made from the skills table with `lua/skillpack.lua`:

    local SP = require("skillpack")
    local out = SP.export("triage")              -- pack dir, signed as you
    SP.verify(out.dir)                           -- { principal, key, trusted }
    SP.trust("human:bo", "04ab...")              -- record a colleague's key

From a shell (`lua/packcli.lua`):

    boggart pack export triage [--dir D] [--pack-version 1.2.0] [--no-sign]
    boggart pack key                             # your public key, to hand over
    boggart pack trust human:ana 04ab...         # on their machine: record it
    boggart pack verify DIR                      # signer, and whether the key is recorded
    boggart pack install DIR
    boggart pack review ID                       # what it holds, as a diff
    boggart pack bless ID [--reviewed TOKEN]     # lift it out of its sandbox
    boggart pack unbless ID
    boggart pack activate ID[@VERSION]           # switch it on; an older version is the way back
    boggart pack disable ID                      # switch it off; it stays installed
    boggart pack uninstall ID@VERSION
    boggart pack list | keys | sign DIR

Export writes the skill as a data skill file, each tool it `provides` as a
pack tool, and capabilities derived from its tool list. A skill with
functions in it (a built-in) cannot be exported, nor can one that came in
somebody else's pack or domain-pack: share that pack. A signed export names its
signer in the manifest.

The signature (`pack.sig`, JSON) is ECDSA P-256 over the pack hash install
records, which covers `pack.lua` (capabilities included) and every file it
names. Each principal's private key is made on first use and kept sealed in
the credential store; Lua only sees the public key and the signature. Install
checks a signed pack before writing anything and refuses one whose files
changed after signing, whose signature does not verify, or that names a
principal whose recorded key is a different one. An unsigned pack, or one by
a signer with no recorded key, installs; its record says so (`signature` is
absent, or `trusted = false`), and it runs sandboxed. `sign` refuses a pack
that carries someone else's signature and has not changed: vouching for it is a
blessing, not a signature.

`signer = "human:ana"` in `pack.lua` is optional and says whose signature the
pack should have. `sign` and install refuse any other signer, and with
`pack.sig` removed the pack is still not taken for an unsigned one. Name it in a
pack that has an `entry`.

Signing needs ECDSA from mbedTLS, so a Windows
build cannot sign or check, and every pack there is unsigned.

## Trust: what a pack may do

Installing and activating a pack gives it no authority. `lua/packtrust.lua`
decides that, each time the pack's code is called, from who signed it and
whether a person here blessed it:

| Tier | The pack is | Until blessed | To bless it |
|---|---|---|---|
| own | signed with your own key on this machine | full authority already | nothing to do |
| crew | signed by a principal whose key is recorded here | sandboxed | `pack bless ID` |
| registry | by an unknown signer, or unsigned | sandboxed | `pack review ID`, then `pack bless ID --reviewed TOKEN` |

Full authority means what a `define_tool` tool has: the tool sandbox and your
permission rules. **Sandboxed** means that and the capability manifest. Every
call a tool or hook body makes, directly, through a coroutine, through another
tool or through a program it starts, is refused (`permission_error`) unless
the manifest covers it:

- `sys.read` needs `read` in `tools`; `sys.listdir` and `sys.glob` need `list`;
  `sys.stat` either. `sys.write`, `mkdir_p`, `rmtree` and `chmod` need
  `write = true`; `sys.exec` and `sys.shell` need `exec = true`.
- `tools.call(name)` needs `name` in `tools` (or its server in `mcp`), and the
  flags that tool's effect needs. The pack's own tools are within reach.
- Never, whatever is declared: tools that register code or agents to act later
  (`define_tool`, `on_event`, `spawn` and the like), `sql` and `kv`, any
  file path inside boggart's own home, and writing to the shared tools directory
  or a `BOGGART_PACK_PATH` directory.
- Writing where git takes commands from needs `exec` as well as `write`: inside a
  `.git` directory, under `core.hooksPath` or to a script a hook links to, and to
  your git config (`~/.gitconfig`, `~/.config/git/`, `GIT_CONFIG_GLOBAL` and every
  file they include). Git is asked where these are for the repository written to
  and the one boggart runs in (`lua/gitpaths.lua`); if it cannot read its config,
  the write is refused. `write` is otherwise not confined to the workspace:
  your permission rules decide where.
- Its skills may grant only what the manifest lists, with no wildcards and no
  `fallback` outside the pack, or the pack does not activate. A skill is
  instructions to an agent, though: the agent's other tools are held by your
  permission rules, not by the manifest.
- A hook gets a copy of the event's data.
- Its `entry` does not run.

`exec = true` is a wide grant: a shell command runs in the OS jail
([sandbox](sandbox.md)) but is not held to the rest of the manifest.

A blessing is a record in the store: who, when, which pack hash, its tier and
signer, and the review it followed, signed with the blesser's key. A row that
person did not sign is ignored. It covers those exact bytes, so a new version
starts sandboxed, and its review is the diff from the last version blessed.
Only this machine's own person can bless, so a record by anyone else is ignored
too, even one whose key is recorded here. A crew pack blessed without
`--reviewed` was blessed on its signer's word: if that signer's key is removed or
replaced, the pack is registry and sandboxed again until it is reviewed. A review
of a registry pack is a diff only from a version that was itself reviewed.
`unbless` adds a second record. Which record stands is also kept, signed, outside
the store, in `<BOGGART_HOME>/pack-blessings/`, so writing an old row back does not
restore a withdrawn blessing. Copy that directory with the store: a blessing whose
file is missing does not count, and is given again with `pack bless`. Both take effect on the pack's next call, and
are emitted as `pack:bless` and `pack:revoke` events.

The review token is a hash of the diff that was printed, so a registry pack
cannot be blessed without its review having been produced for those bytes.
Control, bidirectional and invisible characters are spelled out in it. Blessing,
`pack trust` and everything that makes a signature (`pack sign`, a signed
`pack export`, `team share domainpack`) are refused to an agent, to a tool call, and to a
shell an agent started; the last is told by an environment marker, which a
program set on removing it can remove.

An unsigned pack directory you name as an extension yourself (its path, or
`BOGGART_PACK_PATH`) runs its `entry` like any extension file you name: with no
review and no blessing. These need full authority for it instead:

- a pack with a `pack.sig`, whoever signed it;
- a pack whose manifest names a `signer`, or that has the `.pack-hash` an
  installed copy carries, even with `pack.sig` removed;
- any directory that is really inside `<BOGGART_HOME>/packs`, whatever path or
  symlink it is named by. A single file in there is refused as an extension.

A signed source tree whose manifest names no signer cannot be told from an
unsigned one once its `pack.sig` is removed, so its `entry` then runs. An entry
that needed authority, and every module it requires, runs from the bytes that
were checked, not from what is on disk by then.

## Lifecycle

    local packs = require("extensions.loader")
    local rec = packs.install("/path/to/pack")     -- { id, version, hash, files, dir }
    packs.activate("acme.review", "1.2.0")         -- or omit the version: newest installed
    packs.disable("acme.review")
    packs.remove("acme.review", "1.1.0")

- **install** copies the pack to `<BOGGART_HOME>/packs/<id>/<version>/` with
  the SHA-256 of each file and of the whole pack. It is written beside the
  destination and renamed into place. Installing the same bytes again is a
  no-op. Different bytes under an installed version are refused
  (`version_exists`): bump the version.
- **activate** plans first: the version's dependencies (the active version
  when it satisfies the range, else the newest installed one that does), host
  API checks, cycle detection, and a check that no active pack outside the
  plan would lose a dependency it needs. Then it stages everything: tool and
  hook bodies compiled, skills loaded and validated, workflow sources
  compiled, and every tool, skill and workflow name checked against what is
  registered now and against the rest of the plan. Only then does it
  register. A refusal leaves the tool registry, the event handlers and the
  active set as they were. Activating an older installed version is the
  rollback.
- **disable** unregisters the pack's tools and hooks and makes its workflows
  unstartable. It is refused while an active pack depends on it.
- **remove** deletes an installed version. It is refused while that version
  is active or a live run holds it.
- The active set is saved to `<BOGGART_HOME>/packs/active.json` and restored
  at boot (not in `--eval` or a worker). Each change writes only the packs it
  switched, so a shell and an open Studio do not undo each other; a Boggart that
  is already running takes up another one's change when it next starts. An
  installed file that no longer matches its recorded hash is refused
  (`hash_mismatch`).

Errors come back as `nil, "<code>: <reason>"`, with code one of
`manifest_invalid`, `version_exists`, `not_installed`, `hash_mismatch`,
`host_unsupported`, `dependency_cycle`, `dependency_missing`,
`dependency_conflict`, `dependents_active`, `name_conflict`, `stage_failed`,
`in_use`, `not_active`, `activate_failed`.

`plan(id, version)` answers what activating a version would switch on, its
dependencies first, each with its trust and capabilities, and changes nothing.

## In Studio

The Library's **Packs** section lists what `boggart pack list` prints: each
installed version with its author, whether it is trusted and whether it is on, and
the domain-packs a project got from someone else. The pane beside it says what the
pack brings and what it asks for.

- **Switch on**, **Switch off** and **Back to VERSION** are `activate` and `disable`.
  When switching on would start a pack that is not trusted, that one or one it
  needs, what each asks for is shown first and it takes a second click.
- **Read what it holds** is `pack review`. **Trust** is `pack bless` with the token of
  the review on screen; its button is under the review's last line. **Take back
  trust** is `pack unbless`. Only this machine's own person can do either: there is no
  command or route for it, and in a Studio that an agent's shell started the button
  is not there.
- A pack that changed after it was installed or signed shows why it is refused, and
  has no buttons.

These are the packs of the Studio you are looking at. When it has joined a server
(`boggart serve`), that server runs its own, which no route lists; the section says
so. Use `boggart pack` on that machine.

## Pins: runs keep the version they started on

`pin()` returns the active set as `{ packs = { [id] = { version, hash } } }`.

- `start_workflow(id, opts)` starts the workflow version of the pack that
  provides it in the pin (`opts.pin`, else now). The run holds the pin until
  it ends, so its version cannot be removed under it, and
  `handle.dependencies` says what it ran on: `pack_id`, `pack_version`,
  `pack_hash`, `packs`. A pack upgraded while the run is suspended changes
  new runs only.
- `skills.resolve(names, { pin = pin })` resolves pack skills at the pinned
  versions. Its fourth return is provenance: for each skill, `source`, and for
  a pack skill `pack`, `version`, the skill file's `hash`, and the `grants`
  that revision made. Agents (`thread.session_agent`, `thread.new_agent`)
  take a pin when they start and keep `skill_pin` and `skill_provenance` on
  their record, so a refresh mid-run changes agents started after it, and
  every tool grant names the revision that made it.
- An agent that starts on a skill from a team ([team.md](team.md#versions-of-a-shared-skill))
  has its version in the pin as well: `pin.team = { [skill] = { root, scope,
  version, hash } }`, added by `skills.pin_team` and carried to workers by
  `share`. Its provenance has `teams`, `from`, `version`, `signed` and `hash`.
- Tool calls resolve through the pin too. An agent's calls run under its pin
  (`with_pin(pin, fn, ...)`, applied by `thread.agent_opts` and by the tool
  runners of the REPL and of a Studio chat), and the tool registry's lookup
  gives a pack tool at the version the pin holds. An agent that started on v1 and calls `acme_lint`
  after v2 went live runs v1's `acme_lint`. A pinned version that is no
  longer installed, or that has no tool of that name, fails the call rather
  than running the active one. Tools from packs the pin does not name, and
  every other tool, are the registry's. The schema an agent is offered is
  still the active version's.
- A skill run as code (`bog.C(name)`, `skills.as_callable`, `skills.invoke`)
  is the pinned version too, whether a tool call of the agent runs it or one of
  its skills' own steps does (`run_pin()`). A pinned version that is refused, or
  that has no such skill, is an error and not the active one.
- `retain(pin, label)` / `release(ref)` hold a pin for any other kind of run.

### Sharing a pin with a worker thread

A worker thread (`worker.spawn`, src/lworker.c) is a separate Lua state: no
packs are loaded in it and the active set is not restored there.

`bog.worker.spawn` and `bog.worker.map` (lua/workers.lua) hand the pin over
on their own. Called while an agent runs (inside one of its tool calls, or
from the agent the scheduler is running), the worker inherits that agent's
pin before its code starts: `skill()`, `skills.resolve`, pinned tools and
`pin()` there all answer at the agent's revisions with no pin passed.
`opts.pin = false` hands nothing over; `opts.pin = <pin>` hands that one.
A hand-over the worker cannot adopt stops the worker with the error rather
than running it unpinned. Outside any agent nothing is handed over. Worker
threads cannot spawn workers of their own, so the chain stops there.

The raw `worker.spawn` hands nothing over; pass the pin yourself:

    local h = worker.spawn(src, { arg = packs.share(agent.skill_pin) })
    -- in the worker:
    local pin = assert(require("extensions.loader").adopt(worker.arg))
    local instr, allow, unknown, prov = require("skills").resolve({ "review_notes" }, { pin = pin })

- `share(pin?)` encodes the pin (the current one when omitted) with the
  packs store it refers to; `adopt(text)` reads it back and refuses
  anything malformed (`pin_invalid`) rather than treating it as no pin.
- The worker reads each pinned version from the store and checks it still
  hashes to what the pin recorded. A version that is gone (`not_installed`)
  or whose bytes changed (`hash_mismatch`) is refused by name: `skill()` and
  `skills.load` return the reason, and nothing falls through to the active
  version.
- The pin is the grant: only the packs it names are looked in, so a worker
  sees no other pack's skills, whatever else is installed. Provenance gives
  `pack`, `version`, the skill file's `hash` and the `pack_hash`.
- An upgrade changes new pins only: a worker given an older pin keeps that
  revision; activating an older version again (the rollback) is what new
  pins then get.

## Profiles: what a run under a pack uses

`spawn{ pack = "<id>" }` (or `thread.new_agent{ pack = }`, or `pack = ` in an
agent spec) runs the agent under the profile of the version its pin holds;
`profile(id, pin?)` reads it.

- `model`: the agent's model, unless the spawn names one. Precedence: the
  spawn's `model`, the profile's, the agent spec's, its role, the parent's.
- `policy`: `mode`, `rules`, `tool_policy`, `guards` (other keys are refused
  at install). It is an extra permission state in the agent's chain, and the
  strictest verdict wins, so a pack can make its runs ask or refuse more and
  never less. A key it leaves out decides nothing.
- `mcp`: a list of MCP server names. MCP tools from any other server are not
  offered to the agent and are refused if it calls them.
- An inactive pack is refused (`pack: not_active`), not ignored. The agent's
  record keeps `pack = { id, version }`.

## Loading a pack as an extension

`BOGGART_EXTENSIONS=pack:<id>` (or the pack directory's path, or the other
extension lists) finds the pack in `BOGGART_PACK_PATH`, then among the
installed versions here (the active one, else the newest). Its declared parts
are installed (from a source tree) and activated as above, then its `entry`
runs as the extension's init. Unloading the extension restores the version
that was active before, or disables the pack. Packs are restored from
`active.json` before extensions load, so an already-active version is left
as it is. [extending.md](extending.md) has the extension side.

## Not built yet

- A server's packs cannot be listed or switched over its HTTP routes.
- An agent's pin is not retained: removing a version an agent pinned makes
  that agent's calls to its tools fail (closed) rather than blocking removal.
- There is no pack registry to install from. The registry tier is what a pack
  from anywhere unknown gets.
