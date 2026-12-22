# Roles

A role is a named, versioned bundle over the catalog: the skills, tools and
MCP servers an agent may use, plus an optional default model and agent spec
(lua/roles.lua). A conversation runs *as* a role: it is offered only the
role's set, and a call to anything outside it is refused at dispatch.

Not the model roles of `boggart models role` (lua/catalog.lua), which bind an
intent such as `critic` to a model.

## Making one

```sh
boggart role create reviewer skill:code_review tool:read tool:code_search mcp:github
boggart role add reviewer tool:git_diff
boggart role remove reviewer tool:code_search
boggart role set reviewer --model MODEL_ID    # --agent NAME adds an agent spec's skills and system prompt
boggart role show reviewer [--json]
boggart role list [--json]
boggart role delete reviewer
```

A member is `skill:NAME`, `tool:NAME` (a trailing `*` matches a prefix, as in
`tool:mcp__github__*`) or `mcp:SERVER` (every tool of that server). A bare
name is a skill when one of that name exists, else a tool. A skill's tools
are part of the role. Each change that alters the set raises the version.

## Running as one

```sh
boggart -p "review the last commit" --role reviewer [--output-format json]
```

In a session, `/role` shows the current role and the ones there are,
`/role NAME` runs the next turn as NAME, and `/role off` goes back to every
tool. A role's model becomes the session's unless `--model` names one. An
unknown `--role` exits 2 before any request; a role deleted while a session
uses it stops that session's next turn rather than widening it to every tool.
A role with no members is offered nothing. The JSON result of `-p` carries
`role`.

`boggart export --role NAME` writes a role bundle in the formats Claude Code
and AGENTS.md agents read (see [use what you have](use-what-you-have.md)).

## How it is stored

Membership is a bitset over a catalog index kept in the store (`kv
role.catalog`, a list of `kind:name`; the position is the bit). The index is
append-only, so a member keeps its bit as the catalog grows and a role
written before decodes the same afterwards. A role is `kv role.def.<name>`:
its name, version, the bitset as hex, and the optional model and agent.
Checking a member is one AND.

Not yet: memory scopes as members, team tags on roles (the access rule is
in [team](team.md#teams), and a role is an artifact kind in [moot](moot.md),
but roles are not yet loaded from the team binding), and the Studio's role
picker and Library view.
