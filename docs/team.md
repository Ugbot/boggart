# Remote and team support

Remote and team support is coming. Local Boggart will remain usable on its own.

Client connection code and documentation for supported integrations are part of
this repository. See [control surfaces](control-surfaces.md) for the current API.

What is built so far is below: who did something.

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

