# Key bindings

One file holds your key bindings for the studio and the bmux cTUI:
`~/.boggart/lua/keybindings.lua`. It is an ordinary overlay module. A file in
`~/.boggart/lua` wins over the one built in (`lua/keybindings.lua`, which
binds nothing), so start by copying the shipped file there and editing it.
There is no separate format and no editor: the file is Lua that returns a table.

```lua
-- ~/.boggart/lua/keybindings.lua
return {
  studio = {
    ["ctrl+shift+p"] = "core:find-command",   -- rebind a stroke
    ["ctrl+q"] = false,                       -- unbind a stroke
  },
  bmux = {
    g = "threads",                            -- Ctrl-B g opens Threads
    T = "none",                               -- Ctrl-B T does nothing
  },
}
```

## studio

Keys are strokes as the studio's keymap writes them: the modifiers in the order
`cmd`, `ctrl`, `alt`, `altgr`, `shift`, joined with `+`, then the key name
(`ctrl+shift+p`, `cmd+k`, `f5`). A stroke with its modifiers in another order
could never match a key press, so it is refused. Values are command names, the
ones the command palette lists, a list of them (tried in order, the first
that applies runs), or `false` to remove the stroke's binding.

The file is applied at start-up, after plugins and before your `user` module
(which still has the last word). `core:reload-keybindings` applies it again
after an edit. A reload re-applies the entries that are in the file; to bring
back a default you removed with `false`, delete the entry and restart.

## bmux

Keys are single printable Ctrl-B keys, values are bmux action names (the ones
the `:` palette lists) or `"none"`. The table is applied on top of
`BOGGART_HOME/bmux/keys.json` (BMUX-53), so either file works. The cTUI
re-reads both when either changes, the same way it already reloads keys.json:
on opening the palette and on "Reload config".

## Listing what is bound

`boggart keys list` prints every bound command with its keys, for the studio
and then the bmux cTUI. `--studio` or `--bmux` lists one; `--json` gives rows of
`{command, keys}` for scripts.

The bmux list is computed from the defaults, `keys.json` and this file, so it
is what the next cTUI will bind. The studio's keymap is built by its modules and
plugins as they load, which needs the GUI, so the studio records the finished
keymap in `BOGGART_HOME/studio/keymap.json` when it starts and on
`core:reload-keybindings`; the listing shows that record and says when it was
taken. Until the studio has run once there is no record, and the listing says
so.

## When something is wrong

An entry that names an unknown command or action, or a malformed key, is
skipped and logged (the studio's log; the bmux message line); the default for
that key stays. A file that does not load or does not return a table changes
nothing. Safe mode (`--safe`) skips the overlay directory, so it is how to start
with the built-in bindings.

The loader is `lua/keyfile.lua` and the listing `lua/keyslist.lua`; tests are
in `tests/keyfile.lua` and `tests/keys_list.lua`.
