-- keybindings.lua -- your key bindings, for the studio and the bmux cTUI.
--
-- This shipped copy binds nothing. To change a binding, copy it to
-- ~/.boggart/lua/keybindings.lua (the overlay directory: a file there wins over
-- the one built in) and edit the tables. lua/keyfile.lua reads it; see
-- docs/keybindings.md for the whole story.
--
--   studio  a key stroke -> a command name, a list of them (tried in order),
--           or false to unbind the stroke. Strokes are written the way the
--           studio's keymap writes them: modifiers in the order
--           cmd, ctrl, alt, altgr, shift, joined with "+", then the key
--           ("ctrl+shift+p", "cmd+k", "f5"). Command names are the ones the
--           command palette lists ("core:find-command").
--   bmux    a Ctrl-B key (one printable character) -> a bmux action name, or
--           "none" to unbind it. Applied on top of BOGGART_HOME/bmux/keys.json.
--
-- An entry that names an unknown command, action or malformed key is skipped
-- with a logged message and the default stays; a file that fails to load
-- changes nothing.
return {
  studio = {
    -- ["ctrl+shift+p"] = "core:find-command",
    -- ["ctrl+q"] = false,
  },
  bmux = {
    -- g = "threads",
    -- T = "none",
  },
}
