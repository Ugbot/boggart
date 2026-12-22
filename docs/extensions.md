# Packs: versioned Lua extensions

A pack is a directory of Lua files with a `pack.lua` manifest. It brings
skills, tools, workflows and event hooks as one versioned unit, says which host
API it was written for and which other packs it needs, and can carry a profile
(model, policy, MCP servers) for the runs that use it. The loader is
`lua/extensions/loader.lua`; its suite is `tests/extensions.lua`.

Packs sit beside the other ways code reaches boggart. A single skill file, a
`define_tool` file and a boot extension (`lua/ext.lua`, [extending.md](extending.md))
are still edited in place. A pack exists for what in-place editing cannot do:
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
      depends = { ["acme.base"] = "^1.0" },
      skills    = { review_notes = "skills/review_notes.lua" },
      tools     = { acme_lint    = "tools/lint.lua" },
      workflows = { ["acme.flow"] = "workflows/flow.lua" },
      hooks     = { { on = "tool:after", file = "hooks/audit.lua" } },
      profile   = { model = "role:reviewer", policy = { ... }, mcp = { ... } },
    }

Every path is relative to the pack and ends in `.lua`; `..` is refused.

| Entry | File format | How it runs |
|---|---|---|
| `skills` | a skill table, as in `lua/skills/*.lua` (data; no `provides`) | resolved like any skill |
| `tools` | the `define_tool` file: `return { description, input_schema, body }` | the tool sandbox, the same as `define_tool` |
| `workflows` | ordinary workflow source (`lua/workflow.lua`) | the workflow sandbox; registered at the pack's version |
| `hooks` | `return { body = "..." }` | the tool sandbox, bounded, with `args = { event, data }`; an error is logged, never raised into the emitter |
| `profile` | data | read with `profile(id)`; not applied yet |

Version ranges are space-separated comparators that must all hold: `^1.2`
(same major, at least 1.2), `~1.2.3` (same minor), `>=1 <2`, `=1.0.0` or a
bare version (exact), `*`. The host API is `loader.HOST_API` (now `1.0.0`);
its major changes when the manifest, the tool file format, the hook payload or
the workflow contract changes shape.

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
  at boot (not in `--eval` or a worker). An installed file that no longer
  matches its recorded hash is refused (`hash_mismatch`).

Errors come back as `nil, "<code>: <reason>"`, with code one of
`manifest_invalid`, `version_exists`, `not_installed`, `hash_mismatch`,
`host_unsupported`, `dependency_cycle`, `dependency_missing`,
`dependency_conflict`, `dependents_active`, `name_conflict`, `stage_failed`,
`in_use`, `not_active`, `activate_failed`.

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
- `retain(pin, label)` / `release(ref)` hold a pin for any other kind of run.

## Not built yet

- The `profile` is validated and readable but not applied: nothing yet sets
  the run's model, policy or MCP servers from it.
- Tools are pinned through workflows and skill grants, not per call: a tool
  an in-flight agent calls by name is the active version's. Workflow sources
  cannot call tools by name anyway (`workflow_unversioned_effect`).
- No CLI or Studio surface; packs are driven from Lua.
- No signatures or trust tiers (BTEAM-18/19); a pack is code the user chose
  to install, and runs in the same sandboxes as model-written tools.
