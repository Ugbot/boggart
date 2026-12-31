# boggart — product-surface peers

How the **front ends** stack up against the three coding agents people actually
compare boggart to. The architecture studies ("could you rebuild X on the
kernel?") live in [`comparisons.md`](./comparisons.md); the ranked feature map
and backlog across the wider 2026 field (Qwen Code, DeepSeek Harness, Devin,
OpenCode) lives in [`feature-gaps.md`](./feature-gaps.md). This file is the
**product** snapshot: TUI chrome, studio, permissions, MCP UX.

Snapshot date: 2026-08-19. What it says about boggart was checked against the
code on 2026-12-30 and corrected; what it says about the other three was not
checked again. The kernel verdict is the same in all three: **boggart already is
that core**. The remaining gaps are polish and distribution, not the agent loop.

The list once skipped by design (voice, images, vim, your own key bindings and
going back to an earlier turn) has been built since. OSC-8 links have not.

---

## 1. OpenAI Codex — sandboxed TUI

**What it is.** A Rust terminal coding agent (`codex-rs`) with a thin CLI
wrapper, plus IDE and desktop apps. The TUI is the product people mean. Its
defining investment is **OS sandboxing + an approvals state machine**, not
composer polish.

Codex modes: sandbox `read-only` / `workspace-write` / `danger-full-access`
(Seatbelt on macOS, Landlock+seccomp on Linux); approval policies `untrusted` /
`on-failure` / `on-request` / `never`. File edits go through structured
`apply_patch`. Project guidance is `AGENTS.md`. MCP consume + serve. Headless
`codex exec`. Session resume from rollout files.

The architectural comparison (sandbox as the one heavy C lift, `apply_patch`,
provider lock-in) is [`comparisons.md` §2](./comparisons.md). This section is
what you *feel* in the terminal and in studio.

### Kernel

Peer. Streaming tool loop, read/write/edit/shell, sessions + resume, headless,
project-instructions file (`CLAUDE.md` / `AGENTS.md` / `BOGGART.md` loader).
Boggart exceeds Codex on **runtime self-modification** and **native swarm**.
Both have an OS sandbox, an approval policy and a multi-file `apply_patch`.
Boggart's sandbox has no Windows backend ([sandbox](./sandbox.md)).

### TUI

| Surface | Codex | boggart `--tui` |
|---|---|---|
| Composer (multiline, history, paste, Tab / `@` / `/`) | ✅ | ✅ |
| Permission bar | ✅ defining chrome | ✅ Shift-Tab and `/mode`, one gate for every tool |
| Status footer | ✅ mode, tokens, sandbox | ✅ mode; tokens through `/cost` and `/usage` |
| Approvals | ✅ | ✅ (`lua/perm.lua`, `/toolpolicy`) |
| OS sandbox | ✅ | ✅ Seatbelt and Landlock (`lua/jail.lua`); off by default in an interactive session |

The composer and the permission bar caught up. What is left is the default:
boggart does not put an interactive session's commands in the sandbox.

### Studio

Studio is closer to Codex **desktop** than to the Codex TUI: AGENT / EDIT /
FLEET / BMUX, diffs, approval gate, recents rail, recipes, MCP add/edit. It uses
the same sandbox and the same `apply_patch` as the command line.

### Biggest holes vs Codex

1. **The sandbox is off for interactive sessions**, and Windows has none.
   Unattended runs have it on ([sandbox](./sandbox.md)).
2. **Distribution.** Boggart has no published release, so you build it.

**Bottom line.** Codex is still the safer daily driver until boggart's sandbox is
on by default. Boggart is the better kernel (mutable Lua, swarm).

---

## 2. Goose (Block) — MCP desktop + CLI

**What it is.** [block/goose](https://github.com/block/goose) is an open-source
coding agent with a **desktop app and a CLI**, built around **MCP extensions**.
The product story is: pick a provider, add extensions, pick a permission mode,
run. Recipes are shareable prompt+tool packs. `/mode` and `goose configure`
are first-class.

Permission modes (the ones boggart copied into `lua/perm.lua`):

| Goose | boggart `perm.lua` | Behaviour |
|---|---|---|
| `auto` | `auto` | tools run without asking |
| `smart_approve` | `smart` | ask before writes / edits / commands |
| `approve` | `manual` | ask before every tool |
| `chat` | `chat` | no tools |

Goose also has per-tool Always Allow / Ask / Never, a smart-approval classifier
for borderline calls, `/plan`, and an extensions configure flow (builtin,
stdio MCP, streamable HTTP).

### Kernel

Peer on the loop. Goose's differentiator is **extensions as the growth path**
(MCP-first); boggart's is **Lua `define_tool` + overlay** (MCP is one of the
growth paths, not the only one). Swarm / FLEET is ahead of Goose's single-agent
default. Both work with many model providers (boggart's list is
`lua/models.json`, shown by `boggart models`).

### TUI / CLI

Goose CLI has `/mode`, `/plan`, extension flags, and an external-editor
prompt. Boggart `--tui` now matches Goose on **input** (composer, completion,
slash, `@` files) **and** on **mode cycling** (Shift-Tab / `/mode`).

### Studio vs Goose desktop

| Goose desktop | boggart studio (shell) |
|---|---|
| Mode button, per-tool permissions | AgentView Shift-Tab; `perm.lua` modes **match** |
| Add / toggle / remove extensions | MCP add/edit — landed; no extension marketplace |
| Recipes | recipes menu → `send_prompt` |
| Sessions sidebar | AGENT docks the recents rail |
| Provider configure wizard | Studio Welcome: catalog provider presets, key, test turn; CLI is env / flags / `/auth` |
| Plan mode | `plan` tool + HTN/GOAP; not a session UX mode |

Studio already has the Goose **permission shape**. The missing Goose-like
piece is **extension UX as a product**: a configure wizard, enable/disable
without editing Lua, and a browsable catalog. MCP add/edit is the start, not
the store.

### Biggest holes vs Goose

1. **Extensions as a product.** MCP servers can be added and edited in Studio;
   there is no catalogue to browse.
2. **A configure wizard in the terminal.** Studio's Welcome screen has one. The
   command line has `/auth`, `/model` and `boggart doctor`.

**Bottom line.** Goose is the template for **studio permissions and MCP
extensions**. The modes and the permission bar are copied. Do not build a plugin
marketplace unless the studio configure flow is already boring.

---

## 3. Claude Code — the named TUI floor

**What it is.** Anthropic's coding-agent **product**: TUI, desktop, VS Code /
JetBrains, web, Slack. The TUI is the bar this repo already names
([`tui-quality.md`](./tui-quality.md), [`tui-complete.md`](./tui-complete.md)).

Signature pieces (2026):

- **Permission modes** on Shift-Tab: `default` → `acceptEdits` → `plan` →
  `auto` / `dontAsk` / `bypassPermissions`. Rules: deny > ask > allow.
  `/permissions`. `--dangerously-skip-permissions`.
- **Hooks**: JSON configs, ~29 events (`PreToolUse`, `PostToolUse`,
  `SessionStart`, `Stop`, `SubagentStart`, …). Exit 2 from PreToolUse **blocks**
  the tool. Prompt-based hooks. `StopFailure` can auto-continue.
- **Skills**: project/user/plugin `SKILL.md`, auto-discovery, `/skills`.
- **Subagents**: `/agents`, Explore/Plan built-ins, fork (`--agent`,
  `--delegate`), `/subtask`, background agents, `/loop`.
- **MCP**: `/mcp`, OAuth, resources, server instructions.
- **Memory**: `CLAUDE.md` / `CLAUDE.local.md` hierarchy, `/memory`, auto-memory.
- **Worktrees**: `/rewind`, isolated checkouts, `/resume`, `/session`.
- **Chrome**: `?` overlay, status footer (mode / tokens / MCP / vim), Esc
  interrupt, `/clear` `/compact` `/cost`, `!` bash, Ctrl-G editor, `/copy`,
  vim, transcript search `{` `}`, thinking blocks, tool cards + diffs.
- **Plugins / marketplace**, LSP, voice, images, desktop.

### Kernel — already in the same league

| Claude Code | Boggart |
|---|---|
| Tools, streaming, sessions, git, web | Same idea: `bog.*`, `run_tool`, `api.run_on` |
| Skills (`SKILL.md`) | First-class **Lua** skills + `SKILL.md` **import** (compile, not native markdown runtime) |
| Subagents / Task / Explore | **Swarm** + FLEET + `subagent` / `task` / `explore` / `plan` tools |
| MCP | `bog.mcp`, `/mcp`, `mcp_add`; OAuth via `boggart mcp auth` or `/mcp auth` (auth code + PKCE, device grant, CIMD/DCR, sealed tokens, refresh, RFC 7009 revocation) |
| `CLAUDE.md` | `BOGGART.md` / `AGENTS.md` / `CLAUDE.md` (`lua/prompt.lua`) + `boggart init` |
| Worktrees | `git_worktree` skill + `worktree` tool |
| Hooks | `lua/events.lua` + `on_event`: **nvim-style globs** in Lua, not JSON. A `tool:authorize` handler can deny a call |
| Permissions | `lua/perm.lua` — **both surfaces**; TUI gates `run_tool` and draws the bar |
| ReAct / loops | Inner Thought→Act→Obs; `/until`; `/react` |

Boggart is **more programmable** (Lua REPL, live `src/`, swarm as a first-class
UI). Claude Code is **more productized**.

### TUI — this is where Claude Code still wins

**Shipped (matches CC well enough).** Readline, multiline (Shift-Enter /
Ctrl-J), history, Ctrl-R, paste, Tab / `@` / `/`, files+skills+MCP in `@`,
slash registry. The old [`tui-complete.md`](./tui-complete.md) "Next" list has
since landed too (the key list is `lua/tui/help.lua`):

- **Permission bar + Shift-Tab**; Studio and TUI share `perm.lua`.
- **Status footer**: mode on the status row, tokens via `/cost` and `/usage`.
- **`?` shortcuts overlay** and **too-small terminal** handling (`lua/tui/help.lua`).
- **Esc interrupts a turn** (or clears the draft).
- **`/clear` `/compact` `/cost` `/copy`**, **`!` shell commands**, **Ctrl-G**
  edits the prompt in `$VISUAL`.
- **Transcript as cards** (`lua/tui/cards.lua`): tool cards that fold,
  thinking cards that collapse, `/find` search, `{` `}` to step between prompts.

**Still open:**

1. **Plan mode** is a thread's mode (`perm.PLAN`, read-only turn ending in a
   plan), not a process-wide Shift-Tab mode as in CC.
2. **Diffs in the transcript**: an edit's diff is not drawn as its own card.

### Studio vs Claude Code desktop

Studio is the closer analogue to **Claude Code desktop / Cowork**, not the TUI.

| Claude Code desktop | Boggart studio (shell) |
|---|---|
| Chat + editor + permissions | AGENT / EDIT / FLEET, perm in AgentView |
| File attach, session mgmt | attach, search/rename/delete |
| Skills / MCP UI | recipes, MCP add/edit |
| Subagents panel | FLEET + SwarmView |
| Plan / hooks / marketplace | thinner; no plugin store |
| Rewind, voice, Slack | `/revert`; voice in a build with `BOGGART_VOICE=ON`; [Slack](./slack.md), [Telegram](./telegram.md) and [DingTalk](./dingtalk.md) through `boggart serve` |

Studio is **ahead of the TUI** on sessions, MCP UX, and swarm. It is **behind
Claude Code** on hooks-as-product, plan mode, marketplace, and the polished
transcript.

### Permission model (important mismatch)

Claude Code: **policy engine** (settings.json allow/deny/ask) + **mode** (how
aggressive) + **hooks** (PreToolUse can veto).

Boggart: the **mode** (`perm.lua`) on every surface, **`/toolpolicy`** for a
standing allow, ask or block per tool, permission **rules** on each agent, and
**Lua events**, where a `tool:authorize` handler can deny a call.

Claude Code's one settings file of rules has no single equivalent, and plan mode
belongs to a thread.

### Skills / agents

- CC: drop `SKILL.md`, auto-loads, `/skills`.
- Boggart: Lua modules in `lua/skills/`; a `SKILL.md` you already have for Claude
  Code is picked up where it is ([use what you have](./use-what-you-have.md)) and
  compiled to Lua, so markdown is an **import path**.

- CC: named subagents with their own tools/prompts, foreground or background.
- Boggart: swarm + `subagent` tool + FLEET. Similar **capability**, different
  **UX** (`/agents` shows the running fleet, it is not a wizard; no `--agent`
  flag on the command line in the CC sense).

### Honest ranking

| Layer | vs Claude Code |
|---|---|
| Agent runtime / tools / MCP / git | **Peer** (different language) |
| Swarm / multi-agent | **Peer or stronger** (FLEET is a real UI) |
| Studio | **Same category**, less polish, no marketplace |
| cTUI composer | **Caught up** on input |
| cTUI chrome + permissions + transcript | **Caught up** on chrome and permissions; transcript cards still thinner |

Claude Code's remaining moat is **product chrome + permission/hook policy +
distribution** (IDE, web), not the agent loop. Boggart's moat is
**Lua-as-the-harness**.

---

## What to do with this

The list this file ended with is done: the permission bar, the terminal chrome,
tool cards with folding and search, hooks that can deny a call, and the OS
sandbox. What is left, by peer:

| Peer | Their moat | Ours | Next honest step |
|---|---|---|---|
| Codex | OS sandbox + approvals | Lua mutability, swarm | the sandbox on by default |
| Goose | MCP extensions + mode UX | same modes on every surface | a catalogue of extensions |
| Claude Code | chrome, distribution | kernel + FLEET | diffs in the transcript |
