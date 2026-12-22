-- ghostty_config_import.lua -- reading a Ghostty config into boggart terminal
-- settings (BMUX-54).
--
--   parse       key = value, # comments, quoted values, bare keys
--   includes    config-file relative to its file, ? optional, ~/, cycles
--   theme       a theme file sits beneath the config; light:/dark: picks dark
--   mapping     font, hex colors, palette 0-15, keybinds onto studio commands
--   report      every key not taken says why and where
--   fonts       a family name finds its regular face by file name
local G = require("ghosttyconfig")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end

-- A fake file system: path -> text. Nothing here touches the real home.
local function files(t) return function(path) return t[path] end end

-- parse
local e = G.parse('# comment\n\nfont-size = 14\nfont-family = "Iosevka Term"\r\nwindow-decoration\n  background=#112233  \n')
ck(#e == 4, "four entries, comments and blanks skipped: " .. #e)
ck(e[1].key == "font-size" and e[1].value == "14" and e[1].line == 3, "plain key = value with its line")
ck(e[2].value == "Iosevka Term", "quotes are stripped and CR dropped")
ck(e[3].key == "window-decoration" and e[3].value == "", "a bare key has an empty value")
ck(e[4].key == "background" and e[4].value == "#112233", "no spaces around = is fine")

-- includes and themes
local fs = files {
  ["/h/.config/ghostty/config"] = table.concat({
    "config-file = extra/colors",
    "config-file = ?missing-optional",
    "config-file = required-missing",
    "config-file = ~/shared/ghostty",
    "theme = light:Paper,dark:Night",
    "font-family = JetBrains Mono",
    "font-family = Symbols Nerd Font",
    "font-size = 15.5",
    "foreground = cdd6f4",
    "palette = 1=#f38ba8",
    "palette = 3=#abc",
    "palette = 200=#000000",
    "palette = 4=blue",
    "cursor-color = red",
    "keybind = super+c=copy_to_clipboard",
    "keybind = super+shift+equal=increase_font_size:1",
    "keybind = ctrl+alt+arrow_up=jump_to_prompt:-1",
    "keybind = super+==reset_font_size",
    "keybind = cmd+d=new_split:right",
    "keybind = global:ctrl+grave_accent=toggle_quick_terminal",
    "keybind = ctrl+a>n=new_window",
    "keybind = super+t=new_tab",
    "keybind = hyper+x=copy_to_clipboard",
    "window-padding-x = 4",
    "config-file = config",
  }, "\n"),
  ["/h/.config/ghostty/extra/colors"] = "background = #1e1e2e\nselection-background = 45475a\nconfig-file = ../config\n",
  ["/h/shared/ghostty"] = "font-size = 13\n",
  ["/h/.config/ghostty/themes/Night"] = "background = #000000\nforeground = #ffffff\npalette = 0=#010101\ncursor-color = #f5e0dc\n",
}
local plan = G.import { paths = { "/h/.config/ghostty/config" }, home = "/h", read = fs, theme_dirs = {} }
ck(plan.found, "the config was found")
ck(plan.theme == "light:Paper,dark:Night", "the theme value is kept")
ck(plan.font.family == "JetBrains Mono", "the first font-family is the face; repeats are fallbacks")
ck(plan.font.size == 15.5, "the later font-size wins over the included 13: " .. tostring(plan.font.size))
ck(plan.colors.background == "#1e1e2e", "an included file's color beats the theme")
ck(plan.colors.foreground == "#cdd6f4", "hex without # and the config beats the theme")
ck(plan.colors.cursor == "#f5e0dc", "the theme fills what the config could not (named red)")
ck(plan.colors.selection_background == "#45475a", "selection background from the include")
ck(plan.colors.palette[0] == "#010101" and plan.colors.palette[1] == "#f38ba8", "palette from theme and config")
ck(plan.colors.palette[3] == "#aabbcc", "#rgb expands")
ck(plan.colors.palette[200] == nil and plan.colors.palette[4] == nil, "out-of-range and named palette entries are not taken")

local binds = {}
for _, b in ipairs(plan.keybinds) do binds[b.stroke] = b.command end
ck(binds["cmd+c"] == "terminal:copy", "super+c copies")
ck(binds["cmd+shift+="] == "terminal:zoom-in", "named keys and modifier order follow the studio")
ck(binds["ctrl+alt+up"] == "terminal:previous-prompt", "jump_to_prompt:-1")
ck(binds["cmd+="] == "terminal:zoom-reset", "a trigger whose key is =")
ck(binds["cmd+d"] == "root:split-right", "new_split:right")
ck(#plan.keybinds == 5, "only the mappable keybinds are taken: " .. #plan.keybinds)

local why = {}
for _, u in ipairs(plan.unsupported) do why[u.key .. "=" .. (u.value or "")] = u.reason end
ck(why["config-file=/h/.config/ghostty/required-missing"] == "not found", "a missing required include is reported")
ck(not why["config-file=/h/.config/ghostty/missing-optional"], "a missing ?optional include is not")
ck(why["window-padding-x=4"] == "no boggart equivalent", "unknown keys are reported")
ck(why["palette=200=#000000"] and why["palette=4=blue"] and why["cursor-color=red"], "rejected colors are reported")
ck(why["keybind=global:ctrl+grave_accent=toggle_quick_terminal"], "global binds are reported")
ck((why["keybind=ctrl+a>n=new_window"] or ""):find("sequence"), "sequences are reported")
ck((why["keybind=super+t=new_tab"] or ""):find("no studio command"), "unmapped actions are reported")
ck((why["keybind=hyper+x=copy_to_clipboard"] or ""):find("modifier"), "unknown modifiers are reported")
local lines = G.report(plan)
ck(#lines == #plan.unsupported and lines[1]:find("%(/h/"), "the report names file and line: " .. tostring(lines[1]))

-- keybind = clear drops what came before; a missing theme is reported
plan = G.import { paths = { "/c" }, read = files { ["/c"] = "keybind = super+c=copy_to_clipboard\nkeybind = clear\ntheme = Nope\n" }, theme_dirs = {} }
ck(#plan.keybinds == 0, "keybind = clear")
local missing = false
for _, u in ipairs(plan.unsupported) do if u.key == "theme" and u.reason == "theme file not found" then missing = true end end
ck(missing, "an unknown theme is reported")
ck(G.theme_name("Catppuccin Mocha") == "Catppuccin Mocha" and G.theme_name("light:A") == "A", "theme names")

-- no config at all: an empty plan, not an error
plan = G.import { paths = { "/none" }, read = files {} }
ck(not plan.found and #plan.unsupported == 0 and not plan.font.size, "no config, nothing to import")

-- the default paths follow XDG, plus Application Support on macOS
local env = function(k) return ({ HOME = "/u", XDG_CONFIG_HOME = "/x" })[k] end
local paths = G.default_paths(env, true)
ck(paths[1] == "/x/ghostty/config" and paths[2] == "/u/Library/Application Support/com.mitchellh.ghostty/config", "default paths")
ck(G.default_paths(function(k) return k == "HOME" and "/u" or nil end, false)[1] == "/u/.config/ghostty/config", "XDG default")

-- a real file through the default reader, under this suite's throwaway HOME
local home = assert(os.getenv("HOME"))
local path = home .. "/ghostty-import-config"
local f = assert(io.open(path, "wb")); f:write("font-size = 18\n"); f:close()
plan = G.import { paths = { path } }
ck(plan.found and plan.font.size == 18, "reads a real file")
os.remove(path)

-- fonts by file name
local dirs = { ["/f1"] = { "JetBrainsMono-Bold.ttf", "readme.txt", "JetBrainsMono-Italic.ttf" },
  ["/f2"] = { "JetBrainsMono-Regular.ttf", "Iosevka.ttc" } }
local function list(d) return dirs[d] end
ck(G.find_font("JetBrains Mono", { "/f1", "/f2" }, list) == "/f2/JetBrainsMono-Regular.ttf", "the regular face wins")
ck(G.find_font("Iosevka", { "/f1", "/f2" }, list) == "/f2/Iosevka.ttc", "a bare collection file")
ck(G.find_font("Fira Code", { "/f1", "/f2" }, list) == nil, "an absent family is nil")

if fails == 0 then
  io.write(string.format("ok  ghostty_config_import: %d checks\n", passes))
else
  io.write(string.format("FAIL ghostty_config_import: %d of %d checks failed\n", fails, fails + passes))
  os.exit(1)
end
