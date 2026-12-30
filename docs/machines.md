# Child agents on your other machines

An agent can start a child on another of your computers, the way it starts one
here. The child works in its own checkout there, its approvals come to you
here, and its changes come back as a branch of your repository.

## Setting it up

The other machine needs a running `boggart serve`, a clone of the repository,
and a model it can use. This machine needs a way to reach that serve: normally
its unix socket, forwarded over ssh.

```
# on the other machine
boggart serve --socket ~/.boggart/run/serve.sock

# here
ssh -N -L ~/.boggart/remote/attic.sock:/home/me/.boggart/run/serve.sock attic
```

Keep the forwarded socket in a directory only you can enter (`chmod 700`).
Whoever can open it can run agents on that machine.

Then name the machine in `~/.boggart/config.json`:

```json
{
  "machines": {
    "attic": {
      "socket": "/home/me/.boggart/remote/attic.sock",
      "repos": { "/home/me/src/app": "/home/me/src/app" }
    },
    "lab": {
      "url": "http://127.0.0.1:7790",
      "token_file": "/home/me/lab.token",
      "repos": { "git@example.com:me/app.git": "/srv/app" },
      "max": 2,
      "model": "claude-sonnet-5-6"
    }
  }
}
```

| Key | Meaning |
|---|---|
| `socket` or `url` | where its serve answers. A `url` is a forwarded port on this machine |
| `token_file` | a file holding that serve's token. Not needed after `boggart connect --pair LINK`, which keeps one. A token written in `config.json` is refused |
| `repos` | which clone there belongs to which repository here: a path here, or the origin's URL, and the path there |
| `max` | children of yours it runs at a time, 4 unless you say otherwise |
| `model` | the model its children use when the agent names none |

Only your own `config.json` counts. A project's settings cannot add a machine,
and an agent cannot name a directory on one.

The first machine is offered to agents after a restart of Boggart. Later edits
count from the next child on.

`boggart connect machines` shows each one and whether it answers. A machine's
name also works wherever `boggart connect` takes an address:
`boggart connect attic sessions`.

## What the agent does

With at least one machine set up, `spawn` accepts it as a placement:

```json
{ "task": "Port the parser tests to the new fixture", "name": "tests",
  "placement": { "machine": "attic" } }
```

`await`, `peek`, `kill` and `list_agents` work on the child as on any other.

- The child starts from the parent's **last commit**, whether or not it has
  been pushed. Uncommitted changes are not sent, and the answer to `spawn` says
  so when there are some.
- Its result says which branch here holds its work. Files it left uncommitted
  become one commit. Nothing is merged and your checkout is not touched.
- Once the work is here, its thread, worktree and branch on the other machine
  are removed.

Arguments another machine cannot honour are refused, not ignored: `verify`,
`deliverables`, `agent`, `skills`, `fork`, budgets and the rest. `task`,
`name`, `model`, `sandbox` and `deadline_s` are taken.

A goal run as tasks can send one of them to a machine: `machine` on the task in
`POST /goals` ([serve-threads-api.md](serve-threads-api.md)). The work is
reviewed and merged here, like that of the tasks done here.

## Approvals

The child runs in the parent's permission mode, or a stricter one if the other
serve is set to that. The same goes for the [sandbox](sandbox.md) its commands
run in: the parent's, this serve's own included, becomes the child's thread's
own there, with the other serve's own write folders. If that serve would run
them in a looser one, or does not say (a boggart from before threads had a
sandbox), the child is not started. When a call of its needs a yes, the question appears
where the parent's own questions appear, under the child's name, with the
machine, the tool and the diff. Nothing runs there until you answer.

A serve left at its default mode, `smart`, asks about every write and command,
also when the parent runs in `auto`. For children that work unattended, start
the serve on that machine with `BOGGART_PERM_MODE=auto`. The parent's own mode
still caps the child.

- "Always" and "block" are kept on the child's thread there. They add no rule
  here.
- If nobody can answer (a run with `-p`, for example), the call is refused.
- A question the child asks in words is answered with "decide yourself".

An agent that is held to more than a mode cannot start a child elsewhere: a
rule that asks or denies, an allow list, a policy, a profile or a budget is
enforced by this process, and the other machine would not know of it.
`spawn` says which limit it was.

## When something stops

| What happens | What the child does |
|---|---|
| the parent's turn ends or is cancelled | its turn is cancelled; what it had written comes back as a branch |
| its deadline passes | the same, and the parent is told |
| the network drops | it goes on working; this side keeps trying for 5 minutes |
| this side's process dies | it finishes alone and its thread waits there |

In the last case, and when work could not be brought back, `boggart connect
machines` lists what is waiting and `boggart connect machines recover` fetches
it. Nothing on the other machine is removed before its work is here.
