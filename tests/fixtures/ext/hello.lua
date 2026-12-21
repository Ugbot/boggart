-- tests/fixtures/ext/hello.lua -- an extension that registers a mode and a
-- global flag (tests/modes_registry.lua). Prints what the mode received so
-- the test can read it back from stdout.
return {
  version = "1.0",
  init = function(bog)
    bog.flags.declare{ name = "trace-id", value = true, help = "a run id for the logs" }
    bog.modes.register("hello", {
      help = "say hello (test fixture)",
      usage = "[words...]",
      flags = { ["node-id"] = { value = true, help = "which node" },
                verbose = { help = "say more" } },
      run = function(ctx)
        local f = {}
        for k, v in pairs(ctx.flags) do f[#f + 1] = k .. "=" .. tostring(v) end
        table.sort(f)
        io.write("ARGS=", table.concat(ctx.args, ","), "\n")
        io.write("FLAGS=", table.concat(f, ","), "\n")
        io.write("MODE=", tostring(ctx.bog.mode), "/", tostring(ctx.bog.extension_mode), "\n")
        return tonumber(ctx.flags.exit or 0) or 0
      end,
    })
  end,
}
