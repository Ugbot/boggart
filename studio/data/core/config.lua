local config = {}

config.project_scan_rate = 5
config.fps = 60
config.max_log_items = 80
config.message_timeout = 3
config.mouse_wheel_scroll = 50 * SCALE
config.file_size_limit = 10
config.ignore_files = "^%."
config.symbol_pattern = "[%a_][%w_]*"
config.non_word_chars = " \t\n/\\()\"':,.;<>~!@#$%^&*|+=[]{}`?-"
config.undo_merge_timeout = 0.3
config.max_undos = 10000
config.highlight_current_line = true
config.line_height = 1.2
config.indent_size = 2
config.tab_type = "soft"
config.line_limit = 80
-- Open .md/.markdown files as a rendered preview (MarkdownView) rather than raw
-- source. `markdown:toggle-source` switches to editing per-file at runtime.
config.markdown_preview = true
-- Soft-wrap long lines in the editor to the view width instead of scrolling
-- horizontally. Off by default; `doc:toggle-line-wrapping` (or :set on a view)
-- turns it on per DocView.
config.line_wrap = false
-- Modal editing is now one setting for every surface: lua/vimmode.lua
-- (off/on/mandatory), read by the TUI, the composer, and the DocView editor.
-- config.vim_mode is retired; vim:toggle and :set vim go through vimmode.

config.large_file_mb = 8   -- files larger than this open read-only as lazy views (BOG-25)
-- OSC 52 in terminal panes: "off", "write" or "read-write". Left nil, the
-- choice falls to $BOGGART_TERMINAL_CLIPBOARD, then "terminal_clipboard" in
-- config.json, then "write" (lua/terminal/clipboard.lua).
config.terminal_clipboard = nil
-- Programming-font ligatures in terminal panes (-> => != ...): runs of
-- same-styled ASCII cells are shaped together and the font's liga/calt
-- substitutions drawn across cells, still anchored to the cell grid. Off by
-- default, as a ligature can hide which characters are really on screen.
config.terminal_ligatures = false

return config
