# Workflows and tool revisions in the Library

The Studio Library shows what the agent has learned to do.
Two of its sections have owner actions, not just a listing.

## Tools: test, export, revisions, roll back

`define_tool` writes a generated tool to `<tools dir>/<name>.lua`. Before it
replaces that file, it copies the old one to
`<tools dir>/.revisions/<name>/<seq>-<hash>.lua` (`lua/toolrevisions.lua`). A
revision is named by the hash of its file. The same body saved twice is kept
once, and a revision file is never rewritten. Deleting a tool from the Library
archives it first.

A generated tool's detail pane has these actions:

| Action | What it does |
|---|---|
| Test | Runs the live tool once through the normal invocation path, so permissions, hooks and usage stats apply. Arguments come from each schema property's `default` or first `examples` entry. The result and timing show under the description. |
| Export | Writes the same data file `define_tool` writes to `~/.boggart/exports/<name>.lua` and copies it to the clipboard. Drop it into any tools directory to load it. |
| Roll back to `<id>` | Makes the newest earlier revision live and reloads tools. The revision must compile first. The file it replaces is archived, so you can roll back again to undo it. |

The detail pane lists the revisions, newest first, and marks the one that is live.

### Saving from a run, revisions and pins

A program (the `lua` tool, a code-mode `exec`, or another generated tool) can
save a function it wrote with `tools.save`. It passes the function itself,
not its source as a string (`lua/toolsave.lua`):

```lua
local UNIT = "ms"
local function fmt(n) return string.format("%d %s", n, UNIT) end
local r = tools.save{ name = "elapsed", fn = function(args) return fmt(args.n) end,
  description = "format a duration", scope = "project",
  input_schema = { type = "object", properties = { n = { type = "integer" } } },
  example = { n = 5 } }
-- r = { ok = true, revision = "3f2a...", warnings = { ... }, source = "..." }
```

The host recovers the function's source from the text the program was
compiled from. It also brings along the locals the function reaches: helper
functions from the same program, and plain-data constants written out as
literals. An upvalue that is neither, such as a coroutine or a table holding
functions, makes the save fail, and the error names that upvalue. The save
goes through `define_tool` under the program's own policy. The default scope is
`project`. The stored body re-creates those locals on every call, so state a
helper mutates does not carry over between calls.

Validation is advisory. A missing description, a schema that is not an object
schema, untyped properties, `required` names that are not properties, a
function that does not take one `args` table, and an `example` call that raises
or returns something other than a string or JSON data all come back as
`warnings`. None of them stops the save.

Every saved tool has a revision: the first 12 hex digits of its tool file's
hash, the same id the revision list uses. `define_tool` reports it
(`revision=...`). `tools.save` returns it, and `tools.search` shows it. An
update can pass `expected_revision`. If the tool has moved on, the save is
refused with `revision conflict` and the live revision. `"none"` means
"create only".

A run pins the saved tools as they were when it was admitted. A tool redefined
or rolled back while a run is going changes only the runs admitted after it.
Nested runs (a saved tool's own body) keep their parent's pins. The exception
is a tool the run saves itself: `tools.call` after `tools.save` gets the new
revision.

`tools.search` results for saved tools carry a `saved` block: scope, live
revision, calls, failures, last use and, for a project tool written against an
older HEAD, a staleness note. Provider and built-in tools have none, so the two
kinds rank in one list but can still be told apart.

### Private and shared tools: publish and removal

`session`, `project` and `global` tools are private: only your own agent wrote
them and only your own agent loads them. The `shared` scope is a tools directory
that other people's sessions load too: `$BOGGART_SHARED_TOOLS` when it is set
(a synced or mounted folder), else `~/.boggart/shared/tools`. Shared tools load
first, so a private tool of the same name shadows a shared one.

`define_tool` never writes to the shared scope. A tool gets there only through
`publish_tool` (`lua/toolshare.lua`):

```lua
publish_tool{ name = "elapsed", expected_revision = "3f2a...",
  cases = { { args = { n = 5 }, expect = "5 ms" } } }
```

- **Owner review.** The permission ask shows the exact source as a diff against
  the shared copy it replaces. It asks in every mode below auto, even where a
  rule would allow the call. Auto mode, approve-all and your own "always" for
  `publish_tool` skip it.
- **Expected revision.** `expected_revision` names the private revision you
  reviewed. If the source has moved on, the publish is refused. Replacing a
  shared tool also needs `shared_revision`, the shared revision being replaced.
  The published file is byte-for-byte the reviewed one, so its revision id is
  the same.
- **Evidence gate.** `harden.tool_gate` needs one passing case, run against the
  exact source at publish time, or enough recorded calls with no failure
  (`HARDEN.min_obs`, overridable with `min_obs`). A failing case refuses the
  publish. The cases compute in an executor worker, so other agents carry on; a
  change to either copy made meanwhile refuses the publish too.
- **Dependencies.** A tool may call only shared or built-in tools. A call by
  literal name to a private tool is refused with that tool named.
- **Pinned at admission.** A run admitted before a publish keeps the revision it
  pinned. Runs admitted afterwards get the shared one.

Once published, the private copy is archived in its revisions and removed, so it
does not shadow the shared tool for its owner.

A client of `boggart serve` asks for the same publish over HTTP
(`lua/savedtools.lua`; the Bmux terminal's Ctrl-B `L` is one):

| route | what |
| --- | --- |
| `GET /tools/saved` | `{private, shared, reviews}`: the tools of each scope and the publishes asked for |
| `GET /tools/saved/<scope>/<name>` | the tool, its `revisions` newest first, `shared_revision`, and `sample_args` for a test run |
| `GET /tools/saved/<scope>/<name>/diff?from=&to=` | what changed; by default the live revision against the one before it |
| `POST /tools/saved/<scope>/<name>/publish` | `{expected_revision, shared_revision?, cases?}` -> 202 `{review}` |

The POST publishes nothing. It puts a `publish_tool` call in the approval inbox
([approvals.md](approvals.md)) with the exact source, whatever mode the server
runs in, and the review's `state` says what came of it: `waiting`, `publishing`,
`published` or `refused`, with the reason. A tool has one open review at a time
and a server holds eight. A review ends with its server, or unanswered after
`BOGGART_SERVE_PARK_TIMEOUT` seconds (600); the tool stays private and can be
asked for again.

`remove_tool{name, scope}` and the Library's Delete both go through
`toolshare.remove`, which archives the file first. A shared tool that another
shared tool calls cannot be removed: the refusal names the callers. Removing a
tool brings back any tool it shadowed.

## Workflows: inspect, mode, disable, roll back, compare

Learned workflows live in a learning registry (`lua/learning/registry.lua`,
see `learning-promotion.md`). Any registry the host opens appears in the
Workflows section and on the control plane. Both read the same model,
`lua/learning/inspect.lua`, so Studio and the CLI cannot show different numbers.

A workflow's detail pane shows:

- **Mode.** The effective promotion mode, with project and workflow controls combined.
- **Active version.** The active and previous versions, the generation, and the rollout percentage.
- **Status and cost.** Status is one of `saving`, `amortized-negative`, `not yet paid back`, `unknown` or `not evaluated`.
  - The total cost is the evaluation's `costs.candidate.total_known`, unchanged.
  - Per-task and amortized costs are set against the by-hand baseline.
  - Break-even is shown when it is known.
- **Cost table.** One row per cost component, candidate against baseline. The learning rows (discovery, imports, mining, synthesis, evaluation) are paid once. The execution rows (execution, failed runs, fallback, repairs) are summed over the evaluated examples. Each side's rows add up to the total shown above. A component the evaluation could not price is left blank, not shown as zero.
- **Examples.** For each evaluated example: whether the applicability check selected it, the outcome status, whether it verified, and which verifiers failed. An uncertain remote effect is named as such.
- **Saved.** Saved work is `(baseline per task - candidate per task) x verified outcomes - learning cost`. Failed and uncertain outcomes are counted apart and are never included in it.
- **Versions.** Each version's state, status and cost, and why it is not eligible when it is not.
- **Why it ran.** The recent runs and the version each one pinned at admission, then the audit history (activate, rollback, control, disable), with the authority reference each activation was checked against.
- **What each run left behind.** Under each pinned run: how it ended, the context it resolved (key, status, whether it was injected or a default, and its revision, never the value), and any job it delegated to another system (backend, remote id and the last state the run recorded). Nothing here asks the remote system. A missing fact is shown as `unknown`. `none` appears only when the run was recorded to its end with no capture gap, so its record can prove it.
- **Outline.** The source's functions and its `step`, `call`, `workflow` and `resolve` calls, nested as written and read from the syntax tree. Click one to jump to its lines.
- **Source.** The selected version's Lua source, with every `ctx:step` and `ctx:call` line marked. These are the lines where a run can have an effect.
- **Compare.** A line diff from the previous version to the active one.

The controls are Mode auto / review / off, Disable the active version,
Roll back to the previous version, and Compare. Each one is a single registry
method (`control`, `set_state`, `rollback`), so the registry's own checks apply.
These are the generation CAS (read fresh for each click), the review/off
controls, current authority and runtime qualification. If a rollback is refused
or queued for review, the Library says so. It does not report that as success.

### Control plane

| Route | |
|---|---|
| `GET /learning` | Every workflow: mode, active version, status, total cost |
| `GET /learning/<project>/<id>` | The summary above, as JSON. Add `?format=text` for the plain text rendering. |
| `GET /learning/<project>/<id>/source?version=V` | Source, outline and step lines |
| `GET /learning/<project>/<id>/source?compare=A&version=B` | A diff, with both versions' costs |
| `POST /learning/<project>/<id>/mode` `{"mode":"auto"\|"review"\|"off"}` | Set the workflow's control |
| `POST /learning/<project>/<id>/disable` `{"version":V,"reason":...}` | Block a version. New runs that would resolve to it are refused. |
| `POST /learning/<project>/<id>/rollback` `{"version":V}` | Roll back. With no version, rolls back to the previous one. |

### Command line

`boggart learning` reads the same model and calls the same registry methods:

```sh
boggart learning                                   # every workflow: mode, active version, status, total
boggart learning show <id> [--project P] [--json]  # the summary, cost table and examples
boggart learning source <id> [--version V]         # source, step (S) and call (C) lines marked
boggart learning source <id> --at NAME|LINE        # just that function, step or call (kind:name also works)
boggart learning outline <id> [--version V]        # functions, steps and calls, nested, with their lines
boggart learning compare <id> <a> <b>              # line diff with both versions' costs (JSON)
boggart learning mode <id> auto|review|off
boggart learning disable <id> <version> [reason]
boggart learning rollback <id> [version]
```

The default project is `session`, the registry a session's learning switch
writes to. `show` prints exactly the text that `?format=text` returns. A
refusal from the registry exits 1 with the registry's code.

Not built yet: mining controls separate from promotion controls. Mining today is
the session-wide `/learn on|off` switch.

A pinned run and its evidence have different ids: the pin holds the caller's run
id, and evidence is kept under the workflow's own. `registry:start` writes a
`run` record to the learning audit that ties the two. Runs started before that
record existed read as `unknown`.

Rollback and `mode=auto` widen what can run, so a scoped client is refused them,
as it is for `/permissions`. Disable, `review` and `off` only narrow.
