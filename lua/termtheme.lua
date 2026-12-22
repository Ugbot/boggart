-- termtheme.lua -- which way round the terminal's colours are, and what that
-- does to a palette (docs/tui-quality.md 10.4).
--
-- Every hex in the terminal palettes (termrender, the cTUI chrome, the
-- composer's highlight) was picked for a dark background; on a light one the
-- pale greys and the accent near-white vanish. This module decides light or
-- dark once and adapts a palette to it: foregrounds are darkened until they
-- reach a readable contrast against white, backgrounds are inverted so a dark
-- band (the status bar, a code block) becomes a light one.
--
-- Detection, first match wins:
--   BOGGART_BACKGROUND=light|dark   the manual override
--   COLORFGBG="fg;bg"               set by rxvt, Konsole, iTerm2 and others;
--                                   bg 7 or 9-15 is light, the rest dark
--   otherwise dark, which is what every palette here was written for.
-- OSC 11 (asking the terminal itself) is not queried yet: it needs a reply
-- read off the input stream before the first frame. COLORFGBG and the
-- override cover the terminals that do not set it.
local M = {}

local forced -- set_background's value, ahead of the environment

-- "light" or "dark", and where the answer came from.
function M.background(getenv)
  if forced then return forced, "set" end
  getenv = getenv or os.getenv
  local o = (getenv("BOGGART_BACKGROUND") or ""):lower()
  if o == "light" or o == "dark" then return o, "BOGGART_BACKGROUND" end
  local fgbg = getenv("COLORFGBG")
  if fgbg and fgbg ~= "" then
    -- "fg;bg" or rxvt's "fg;default;bg": the background is the last field.
    local bg = tonumber(fgbg:match("(%d+)%s*$"))
    if bg then
      return ((bg == 7) or (bg >= 9 and bg <= 15)) and "light" or "dark", "COLORFGBG"
    end
  end
  return "dark", "default"
end

-- Force the answer ahead of the environment (tests); nil clears.
function M.set_background(bg)
  forced = (bg == "light" or bg == "dark") and bg or nil
end

-- ---- contrast -------------------------------------------------------------------
local function rgb(hex)
  hex = hex:gsub("^#", "")
  return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16)
end
local function hexof(r, g, b)
  local function c(v) return math.max(0, math.min(255, math.floor(v + 0.5))) end
  return string.format("%02x%02x%02x", c(r), c(g), c(b))
end
-- WCAG relative luminance.
local function luminance(r, g, b)
  local function lin(v)
    v = v / 255
    return v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
  end
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end
function M.contrast(hex1, hex2)
  local l1, l2 = luminance(rgb(hex1)), luminance(rgb(hex2))
  if l1 < l2 then l1, l2 = l2, l1 end
  return (l1 + 0.05) / (l2 + 0.05)
end

-- The contrast a foreground has to reach against white. 4.5 is WCAG AA for
-- body text; the dim roles get a lower floor so dim still reads as dimmer.
M.MIN_CONTRAST = 4.5
M.DIM_CONTRAST = 3.0

-- A foreground for a light background: the same hue, scaled toward black
-- until it reaches `min` contrast against white. Already-dark colours pass
-- through unchanged.
function M.fg_for_light(hex, min)
  min = min or M.MIN_CONTRAST
  local r, g, b = rgb(hex)
  local k = 1.0
  while k > 0 and M.contrast(hexof(r * k, g * k, b * k), "ffffff") < min do k = k - 0.02 end
  return hexof(r * k, g * k, b * k)
end

-- A background band for a light terminal: the mirror image, so a near-black
-- band becomes a near-white one and keeps its small offset from the page.
function M.bg_for_light(hex)
  local r, g, b = rgb(hex)
  return hexof(255 - r, 255 - g, 255 - b)
end

-- adapt(pal, roles, bg) -> a new table. pal maps names to "rrggbb"; roles
-- marks the names that are backgrounds ("bg") or dim foregrounds ("dim"), the
-- rest are plain foregrounds. Dark: pal unchanged (a copy). Light: each entry
-- mapped as above. bg defaults to M.background().
function M.adapt(pal, roles, bg)
  bg = bg or M.background()
  roles = roles or {}
  local out = {}
  for k, v in pairs(pal) do
    if bg ~= "light" or type(v) ~= "string" or not v:match("^#?%x%x%x%x%x%x$") then
      out[k] = v
    elseif roles[k] == "bg" then
      out[k] = M.bg_for_light(v)
    else
      out[k] = M.fg_for_light(v, roles[k] == "dim" and M.DIM_CONTRAST or M.MIN_CONTRAST)
    end
  end
  return out
end

return M
