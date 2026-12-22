# Remote and team support

Remote and team support is coming. Local Boggart will remain usable on its own.

Client connection code and documentation for supported integrations are part of
this repository. See [control surfaces](control-surfaces.md) for the current API.

What is built so far is below: who did something, which teams they are in
and what that lets them see, and passing work from one of them to another.
Team artifacts and the `.boggart/team/` folder that carries them through git
are in [moot](moot.md).

## Principals

A principal is whoever acts through Boggart: a person (`human:<name>`) or an
agent (`agent:<name>`). The kind is part of the id, so an id in a column, a
log or a commit trailer says which it is. They live in the store
(`lua/principals.lua`, tables `principals`, `surface_bindings`,
`sponsorships`).

- **The local principal** is `BOGGART_PRINCIPAL`, else the setting
  `config.principal` (kv), else the OS user. It is recorded on first use, and
  the OS account is bound to it on the `local` surface.
- **Surface bindings** map an identity a surface knows to a principal: a serve
  token (`token`, by token id), a Fleet agent (`agent`, by agent id), an
  account on a forge or chat. One identity names one principal; rebinding
  moves it. `principals.bind(surface, id, principal)` and
  `principals.resolve(surface, id)`.
- **Sponsorship**: every agent principal has at most one human who answers
  for it. A named swarm agent (`spec.agent`) becomes `agent:<name>`, sponsored
  by the human behind the session that started it.

### Attribution

`sessions`, `memory` and `records` carry a `principal` column:

| row | principal |
|---|---|
| session | who started it; a named agent's session is the agent; an unnamed child works as its parent |
| memory | the last principal to write it |
| record | the producing agent session's principal, so a permission decision (`kind = decision`) names who it was for |

The journal has no column: its sender is the `from_id` session, and
`store.journal_list` / `journal_for` return that session's principal. A
claim's holder is a session, and `claims.list()` adds `writer_principal` and
`reader_principals`. Rows written before principals existed stay `NULL`.

### Commits

When a commit belongs to an agent principal (`ship.commit{principal=...}`,
else the principal bound to its `agent_id` on the `agent` surface, else the
agent's or session's principal), the agent is the author and its sponsor a
co-author:

```
Author: reviewer <reviewer@agents.boggart.invalid>

    fix the parser

    Co-Authored-By: Ana <ana@example.com>
    Boggart-Principal: agent:reviewer
```

The committer stays the repository's identity, and a human principal's commit
is left as the repository would make it. A sponsor with no email of its own
uses the repository's `user.email`.

## Teams

A team is a name (`eng`, `ops`) and the principals in it (`lua/access.lua`,
table `team_members`). The local principal's teams are its memberships plus
the user setting `teams` (`BOGGART_TEAMS` overrides); any other principal is
in only the teams it was made a member of.

```sh
boggart team join eng [PRINCIPAL]     # the local principal when none is named
boggart team leave eng [PRINCIPAL]
boggart team list | mine [PRINCIPAL]
```

**The access rule** is one function, `access.visible(principal, artifact)`:
an artifact is visible iff its owner is the principal, or its teams and the
principal's teams share one. There is no "shared" flag: an artifact in no
team is its owner's alone. Teams are bits over an append-only index (kv
`team.index`), so the check is one AND. Something with neither an owner nor
teams (a built-in tool, a server in your own config) is not a team artifact
and the rule does not apply to it.

It is checked where an artifact becomes usable, not only where it is listed:

| where | what a principal outside it gets |
|---|---|
| the skill loader | the skill is unknown: not listed, not loadable, an agent naming it fails as for a typo |
| the tools offered to a model | a tool with `access = {owner, teams}` in its registry entry is not in the list |
| dispatch | calling such a tool by name is `unknown tool`, as if it did not exist |
| MCP servers | a server tagged with teams connects only for a member ([servers per team](use-what-you-have.md)) |
| the file binding | `moot.read` (what `boggart team artifacts` shows, and what a sync serves) leaves it out |

A membership change applies at the next check; nothing has to restart.

## Handoffs

A handoff passes a piece of work to another principal, or to anyone
(`lua/handoff.lua`). It names who it is from, who it is for, a title, an
optional body (what is done, what is left), and what it points at: a thread, a
session, and free-form `refs`.

- `open -> accepted | declined | expired`. Only the addressee answers; a
  handoff to anyone can be taken by anyone but its sender. A decline needs a
  reason. Of two answers, one lands.
- Each has a TTL (default 7 days, at most 90). One nobody answers expires and
  leaves the inbox, including a deadline that passed while nothing was running.
- **The inbox** is the open handoffs for a principal: the ones addressed to
  them first, then the ones to anyone.

Where it shows:

| surface | |
|---|---|
| `/handoff` | the inbox; `accept <id> [note]`, `decline <id> <reason>`, `to <principal\|*> <title>` |
| `/sessions` | the inbox above the session list |
| the `handoff` tool | `create`, `accept`, `decline`, `inbox`, `show` (effect `record`) |
| the prompt frame | `# Handoffs waiting for you` at the start of a turn; nothing when the inbox is empty |
| the thread sidebar | `h<n>` on a thread with open handoffs (`handoffs` in threads/1) |
| serve | `GET /handoffs` (`?state= ?to= ?from= ?thread= ?inbox=1`), `POST /handoffs`, `POST /handoffs/:id/accept`, `POST /handoffs/:id/decline`; `GET /sessions` adds the caller's `handoffs` |

Over HTTP the caller acts as the principal bound to its token on the `token`
surface, else as the serve's own principal. Events: `handoff:new`,
`handoff:accepted`, `handoff:declined`, `handoff:expired`.
