-- init.lua -- the codemode pack's boot extension: `boggart codemode ...`.
--
--   boggart codemode config <claude|codex|json> [--name N] [--bin PATH]
--   boggart codemode check [--bin PATH]
--
-- config prints what a client needs to start `boggart mcp --code-mode`, with
-- this binary's absolute path; check starts that server as a client would and
-- says which step fails. The skill this pack declares is activated by the
-- pack loader before this runs.
local USAGE = "boggart codemode config <claude|codex|json> [--name N] [--bin PATH]\n"
  .. "boggart codemode check [--bin PATH]"

return {
  init = function(bog, ctx)
    local clients = ctx.pack.require("clients")
    local check = ctx.pack.require("check")
    -- The running binary, not argv[0]: a client's PATH may not find what the
    -- shell found, so the snippet names the file itself.
    local function this_bin()
      local ok, uv = pcall(require, "uv")
      return ok and uv.exepath and uv.exepath() or nil
    end
    bog.modes.register("codemode", {
      help = "register `boggart mcp --code-mode` with an MCP client, or check it answers",
      usage = USAGE,
      flags = { name = { value = true, help = "server name in the client (default boggart-code)" },
                bin = { value = true, help = "boggart binary to register (default: this one)" } },
      run = function(m)
        local verb = m.args[1]
        local bin = m.flags.bin or this_bin()
        if verb == "config" then
          local text, err = clients.snippet(m.args[2], bin, m.flags.name)
          if not text then io.stderr:write("boggart codemode: ", err, "\n"); return 2 end
          io.write(text, "\n")
          return 0
        elseif verb == "check" then
          local r = check.run(bin)
          io.write(check.format(r), "\n")
          return r.ok and 0 or 1
        end
        io.stderr:write("usage:\n  ", USAGE:gsub("\n", "\n  "), "\n")
        return 2
      end,
    })
  end,
}
