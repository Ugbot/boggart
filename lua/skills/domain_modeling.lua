-- skill: domain_modeling -- the bootstrap pass that turns a description of a
-- domain plus some sources into a domain-pack (lua/domainpack.lua, BCALL-4):
-- vocabulary, actions, skills and verifiers, registered to the current
-- project. The output is executable capability, not a document.
local function pack_tool(a) return require("domainpack").tool(a) end

return {
  description = "Model a domain (a codebase area, a service, a book's world) as executable "
    .. "capability for this project: its vocabulary, its actions as tools, its ways of "
    .. "working as skills, and its verifiers as code checks, installed as one domain-pack.",
  invocation = "model",
  fallback = { "core" },
  tools = { "read", "list", "code_search", "recall" },
  keywords = { "domain", "model", "modeling", "vocabulary", "glossary", "ubiquitous",
               "language", "pack", "bootstrap", "onboard" },
  instructions = [[
Model the domain you were given as a domain-pack and install it with
`skill__domain_modeling__domain_pack` (action "install"). The pack belongs to the
current project; nothing is installed for other projects.

1. Read the sources first (files, docs, the description). Collect the domain's
   own words and what each means here. Do not invent terms the sources do not use.
2. Actions: the domain's verbs, as tools. Each is { description, input_schema,
   body }, where body is Lua that receives `args` and returns a string, with the
   same capabilities as define_tool (sys, json, gold.fs, tools.call).
3. Verifiers: what correct means in the domain, as code that returns a string
   starting "ok" when the check passes and says what is wrong when it does not.
   Prefer a check against the real system or files over an opinion.
4. Skills: the domain's ways of working over those actions. Each has
   instructions, `uses` (the actions and verifiers it needs) and `verify` (the
   verifier that decides whether it worked).
5. Capabilities: what the bodies reach, for when the pack is shared. On a
   colleague's machine it may use only this until they bless it: `tools` lists
   the tools the bodies call (sys.read needs "read", sys.listdir and sys.glob
   "list"), and `exec`, `write` and `network` are true only if a body does that.
6. Install. A rejected manifest names the part that failed; fix that part and
   install again. Installing a pack again replaces it.
7. Check it: action "list" shows what is installed. Call one action and one
   verifier on a real input before saying the domain is modeled.

Manifest shape:
  { "name": "k8s", "description": "...",
    "vocabulary": [ { "term": "...", "meaning": "..." } ],
    "actions":   { "<tool>": { "description": "...", "input_schema": {...}, "body": "..." } },
    "verifiers": { "<tool>": { "description": "...", "body": "..." } },
    "skills":    { "<skill>": { "description": "...", "instructions": "...",
                                "uses": ["<tool>"], "verify": "<verifier>" } },
    "capabilities": { "tools": ["read"], "exec": false, "write": false } }
Installed names: skills are <name>_<skill>, tools skill__domain_<name>__<tool>.
]],
  provides = {
    domain_pack = {
      description = "Install, list, export or uninstall this project's domain-packs. "
        .. "install takes `manifest` (the pack object); export and uninstall take `name`.",
      -- install writes skills, tools and memories into the project
      effect = "write",
      input_schema = { type = "object",
        properties = {
          action = { type = "string", enum = { "install", "list", "export", "uninstall" } },
          manifest = { type = "object", description = "the domain-pack, for install" },
          name = { type = "string", description = "the pack, for export or uninstall" },
          project = { type = "string", description = "the project; default the current one" },
        },
        required = { "action" } },
      run = pack_tool,
    },
  },
}
