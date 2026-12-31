# First run, upgrades and limits

What to expect of a fresh Boggart: a first run that needs no account and no
other program, what the optional services add, how to undo an upgrade, and what
Boggart does not do. The ctest `first_run` runs the commands and the policy
file on this page.

## Quickstart, with nothing else installed

Build it ([README](../README.md)) or unpack a release
([install.md](install.md)). Then, from the source root, in a home of its own so
that nothing of yours is touched:

```sh
export HOME=$(mktemp -d)
./boggart --version
./boggart doctor || true     # exits 1 until there is a model to reach
./boggart --eval tools/process_bench.lua
./boggart store snapshots
```

`doctor` says what it found and what is missing; here that is only a model. The
third command is the demonstration: it
observes a task being done, turns it into a workflow, qualifies and promotes
it, runs it on requests it has not seen, and rolls it back. Every service and
model in it is a stub ([process-benchmark.md](process-benchmark.md)), so its
costs are fixture numbers. It exits 1 if any gate fails.

To talk to a model, set `ANTHROPIC_API_KEY`, or pick another provider or a
local server with `/model`, and run `boggart`.

## Optional services

Boggart runs in full with none of these. Each adds only what its row says.

| service | adds | without it |
|---|---|---|
| a model provider, or a local model server | conversation, agents, reviews, builds | the tools, the store, `--eval` and the demonstration still run |
| [LLM Station](station-zmq.md) | language-server queries and semantic code search | `code_search` and `symbol_search` use Boggart's own index |
| MCP servers | their tools | nothing is missing |
| `git` and `gh` | worktrees and checkpoints; issues, pull requests and CI | a folder with no repository gets file snapshots ([workspace.md](workspace.md)); `review`, `build` and `thread pr` refuse |
| Slack, Telegram, DingTalk | summons and approvals in a channel or chat ([slack.md](slack.md), [telegram.md](telegram.md), [dingtalk.md](dingtalk.md)) | the same approvals in the inbox |

What Boggart learns, records and remembers stays in `BOGGART_HOME`. History
from another agent is imported only when you ask ([imports.md](imports.md)),
and nothing is uploaded except what a model call or a tool you allowed sends.

## Policy recipes

The permission mode (`/mode`) says how much is asked in general. Standing
choices about one tool go in the tool policy, which lasts across sessions. This
one never asks about searching, always asks before a push or a pull request,
and never runs one server's delete tool:

```
/toolpolicy allow builtin/code_search
/toolpolicy ask builtin/push
/toolpolicy ask builtin/pr
/toolpolicy block mcp:github/delete_*
```

`/toolpolicy project ...` keeps an entry to the current project, and
`/toolpolicy` lists them.

- **Nobody at the terminal** (CI, a service): gated calls are refused and
  reported. `BOGGART_HEADLESS_POLICY=inbox` on a serve parks them for a person
  instead ([approvals.md](approvals.md)).
- **Commands you do not trust**: `--sandbox` puts them in an OS jail
  ([sandbox.md](sandbox.md)).
- **A cap on spending**: `deadline_s` and `budget_usd` on a goal or a spawned
  agent.
- **Limits per person or project**: [policy.md](policy.md) and
  [quota.md](quota.md).

## Recovery

| what happened | what to do |
|---|---|
| a release misbehaves | `boggart update --rollback`; add `--restore-snapshot` when the newer release had migrated the store ([install.md](install.md#rollback-and-the-store)) |
| the store was migrated by a build you started by hand | quit every boggart, `boggart store snapshots`, then `boggart store restore NAME` |
| an edit to its own Lua broke it | `boggart --safe` ignores the overlay; move the bad file out of `$BOGGART_HOME/lua` |
| a turn changed files it should not have | `restore` a checkpoint, or `boggart thread revert` ([threads.md](threads.md)) |
| it died in the middle of a turn | resume the session; a call whose outcome is unknown is not repeated ([durability.md](durability.md)) |
| a learned workflow went wrong | disable or roll it back in the library ([workflow-ui.md](workflow-ui.md)) |

An upgrade copies the store before migrating it, and restoring that copy moves
the newer store aside and does not delete it. Skills kept as files under
`$BOGGART_HOME/lua/skills` are not part of the store: neither an upgrade nor a
restore touches them. A build older than the store refuses to open it; there is
no migration downwards, only the snapshot.

## Platforms

| | macOS | Linux | Windows |
|---|---|---|---|
| release binaries | arm64, x86_64 | x86_64; static x86_64 and arm64 | x86_64 |
| tested before a change lands | yes (arm64) | no: [container runs](research/qualification/README.md) from time to time | no: not while GitHub Actions is off |
| terminal agent and Studio | yes | yes (the static build has no Studio) | yes |
| OS jail for commands | Seatbelt | Landlock and seccomp, kernel 5.13 or later | none |
| `boggart update`, rollback, uninstall | yes | yes | no: unpack the zip |
| Bmux server terminals | yes | yes | not qualified |

## Launch gates

What has to hold before a release is called good:

1. `BOGGART_SAFE=1 ./boggart test --profile gate --mode gate` passes
   ([testrun.md](testrun.md)). Inconclusive is not a pass.
2. CI is green on the three platforms.
3. The demonstration above passes from a clean home (ctest `first_run`).
4. An older store upgrades and restores with its sessions, memory and skills
   (ctests `store_snapshot`, `store_restore`).
5. The release's binaries are signed and start on an old Linux
   ([static-build.md](static-build.md)).

## Known limits

- The permission rules judge what a command names. Without the jail, a program
  the command starts can open what it likes ([approvals.md](approvals.md)).
- There is no jail on Windows.
- The demonstration's savings are invented numbers. What learning saves on real
  work has not been measured.
- A tool call that was running when the process died is reported as unknown.
  Nothing checks the outside world to find out.
- One store belongs to one machine. A team shares artifacts and handoffs
  through a hub ([team.md](team.md)), not a store.
- Downgrading needs the snapshot, so what was written since the upgrade is only
  in the store that was set aside.
