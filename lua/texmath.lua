-- texmath.lua -- LaTeX math as Unicode text, for chat surfaces drawn on a
-- character grid (Studio's transcript; any terminal renderer may use it).
--
-- Models write maths as `$x^2$`, `$$\frac{a}{b}$$` or `\( ... \)`. Shown raw,
-- `\frac{\alpha}{2}` is noise; a grid of one monospace font cannot typeset a
-- fraction bar either. Unicode covers most of what replies actually use:
-- Greek, operators and relations, super- and subscripts, blackboard bold,
-- roots and accents. What has no Unicode form degrades to a readable linear
-- form ("(a+b)/(c+d)", "^(n+1)"), never to the raw command.
--
--   render(src)        -> text           one expression, no delimiters
--   spans(line)        -> {{s, e, src}}  inline math in a line of prose
--   block_delim(line)  -> "toggle"|"open"|"close"|"oneline", body|nil
local M = {}

local SYM = {
  -- Greek
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ϵ", varepsilon = "ε",
  zeta = "ζ", eta = "η", theta = "θ", vartheta = "ϑ", iota = "ι", kappa = "κ",
  lambda = "λ", mu = "μ", nu = "ν", xi = "ξ", pi = "π", varpi = "ϖ", rho = "ρ",
  varrho = "ϱ", sigma = "σ", varsigma = "ς", tau = "τ", upsilon = "υ", phi = "ϕ",
  varphi = "φ", chi = "χ", psi = "ψ", omega = "ω",
  Gamma = "Γ", Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ", Pi = "Π",
  Sigma = "Σ", Upsilon = "Υ", Phi = "Φ", Psi = "Ψ", Omega = "Ω",
  -- operators
  times = "×", cdot = "·", div = "÷", pm = "±", mp = "∓", ast = "∗", star = "⋆",
  circ = "∘", bullet = "•", oplus = "⊕", otimes = "⊗", wedge = "∧", land = "∧",
  vee = "∨", lor = "∨", neg = "¬", lnot = "¬", setminus = "∖",
  sum = "∑", prod = "∏", coprod = "∐", int = "∫", iint = "∬", iiint = "∭", oint = "∮",
  partial = "∂", nabla = "∇", infty = "∞", emptyset = "∅", varnothing = "∅",
  forall = "∀", exists = "∃", nexists = "∄", aleph = "ℵ", hbar = "ℏ", ell = "ℓ",
  Re = "ℜ", Im = "ℑ", wp = "℘", angle = "∠", triangle = "△", prime = "′",
  cap = "∩", cup = "∪", bigcap = "⋂", bigcup = "⋃",
  -- relations
  leq = "≤", le = "≤", geq = "≥", ge = "≥", neq = "≠", ne = "≠", approx = "≈",
  sim = "∼", simeq = "≃", cong = "≅", equiv = "≡", propto = "∝", ll = "≪", gg = "≫",
  ["in"] = "∈", notin = "∉", ni = "∋", subset = "⊂", supset = "⊃", subseteq = "⊆",
  supseteq = "⊇", perp = "⊥", parallel = "∥", mid = "∣", models = "⊨", vdash = "⊢",
  -- arrows
  to = "→", rightarrow = "→", leftarrow = "←", gets = "←", leftrightarrow = "↔",
  Rightarrow = "⇒", Leftarrow = "⇐", Leftrightarrow = "⇔", implies = "⟹",
  iff = "⟺", mapsto = "↦", uparrow = "↑", downarrow = "↓",
  longrightarrow = "⟶", longleftarrow = "⟵",
  -- dots and spacing
  ldots = "…", dots = "…", cdots = "⋯", vdots = "⋮", ddots = "⋱",
  quad = "  ", qquad = "    ", [","] = " ", [";"] = " ", [":"] = " ", ["!"] = "",
  [" "] = " ", ["{"] = "{", ["}"] = "}", ["%"] = "%", ["$"] = "$", ["#"] = "#",
  ["&"] = "&", ["_"] = "_", ["\\"] = " ",
  -- delimiters
  langle = "⟨", rangle = "⟩", lfloor = "⌊", rfloor = "⌋", lceil = "⌈", rceil = "⌉",
  lvert = "|", rvert = "|", vert = "|", Vert = "‖", lVert = "‖", rVert = "‖",
  lbrace = "{", rbrace = "}",
  -- named functions print as their name
  sin = "sin", cos = "cos", tan = "tan", cot = "cot", sec = "sec", csc = "csc",
  arcsin = "arcsin", arccos = "arccos", arctan = "arctan", sinh = "sinh",
  cosh = "cosh", tanh = "tanh", log = "log", ln = "ln", exp = "exp", lim = "lim",
  max = "max", min = "min", sup = "sup", inf = "inf", det = "det", gcd = "gcd",
  deg = "°", arg = "arg", dim = "dim", ker = "ker", Pr = "Pr", mod = "mod",
}

-- sizing and grouping commands that only change how TeX draws a delimiter
local IGNORE = { left = true, right = true, big = true, Big = true, bigg = true, Bigg = true,
  bigl = true, bigr = true, Bigl = true, Bigr = true, displaystyle = true, textstyle = true,
  limits = true, nolimits = true }

-- \mathrm{..} and friends: the argument as plain text
local TEXTUAL = { text = true, mathrm = true, textrm = true, mathit = true, textit = true,
  mathbf = true, textbf = true, boldsymbol = true, operatorname = true, mathsf = true,
  mathtt = true, texttt = true, emph = true, mbox = true }

local BB = { R = "ℝ", N = "ℕ", Z = "ℤ", Q = "ℚ", C = "ℂ", P = "ℙ", H = "ℍ", E = "𝔼", ["1"] = "𝟙" }
local CAL = { A = "𝒜", B = "ℬ", C = "𝒞", D = "𝒟", E = "ℰ", F = "ℱ", G = "𝒢", H = "ℋ", L = "ℒ",
  M = "ℳ", N = "𝒩", O = "𝒪", P = "𝒫", R = "ℛ", S = "𝒮", T = "𝒯", X = "𝒳" }

-- combining accents, placed after the character they sit on
local ACCENT = { hat = "\u{0302}", widehat = "\u{0302}", bar = "\u{0304}", overline = "\u{0305}",
  vec = "\u{20D7}", dot = "\u{0307}", ddot = "\u{0308}", tilde = "\u{0303}",
  widetilde = "\u{0303}", acute = "\u{0301}", grave = "\u{0300}", check = "\u{030C}" }

local SUP = { ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴", ["5"] = "⁵",
  ["6"] = "⁶", ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹", ["+"] = "⁺", ["-"] = "⁻", ["="] = "⁼",
  ["("] = "⁽", [")"] = "⁾", n = "ⁿ", i = "ⁱ", a = "ᵃ", b = "ᵇ", c = "ᶜ", d = "ᵈ", e = "ᵉ",
  f = "ᶠ", g = "ᵍ", h = "ʰ", j = "ʲ", k = "ᵏ", l = "ˡ", m = "ᵐ", o = "ᵒ", p = "ᵖ", r = "ʳ",
  s = "ˢ", t = "ᵗ", u = "ᵘ", v = "ᵛ", w = "ʷ", x = "ˣ", y = "ʸ", z = "ᶻ", T = "ᵀ",
  ["′"] = "′", ["∗"] = "*", ["*"] = "*" }
local SUB = { ["0"] = "₀", ["1"] = "₁", ["2"] = "₂", ["3"] = "₃", ["4"] = "₄", ["5"] = "₅",
  ["6"] = "₆", ["7"] = "₇", ["8"] = "₈", ["9"] = "₉", ["+"] = "₊", ["-"] = "₋", ["="] = "₌",
  ["("] = "₍", [")"] = "₎", a = "ₐ", e = "ₑ", h = "ₕ", i = "ᵢ", j = "ⱼ", k = "ₖ", l = "ₗ",
  m = "ₘ", n = "ₙ", o = "ₒ", p = "ₚ", r = "ᵣ", s = "ₛ", t = "ₜ", u = "ᵤ", v = "ᵥ", x = "ₓ" }

-- the whole of s in a script alphabet, or nil when any character has none
local function script(s, map)
  if s == "" then return "" end
  local out = {}
  for _, c in utf8.codes(s) do
    local ch = utf8.char(c)
    local m = map[ch]
    if not m then return nil end
    out[#out + 1] = m
  end
  return table.concat(out)
end

-- "a" stays "a"; "a+b" becomes "(a+b)" so a linear fraction or root keeps
-- its meaning. A run of letters and digits needs no parentheses.
local function atomic(s)
  if utf8.len(s) == 1 or s:match("^[%w%.]+$") then return s end
  -- only an operator outside any brackets splits the operand: n(n+1) is one
  local flat, depth = {}, 0
  for _, c in utf8.codes(s) do
    local ch = utf8.char(c)
    if ch == "(" or ch == "[" then depth = depth + 1
    elseif ch == ")" or ch == "]" then depth = math.max(0, depth - 1)
    elseif depth == 0 then flat[#flat + 1] = ch end
  end
  local top = table.concat(flat)
  if top:find("[%s%+%-%*/=<>,]") or top:find("±", 1, true) or top:find("·", 1, true)
     or top:find("×", 1, true) then
    return "(" .. s .. ")"
  end
  return s
end

-- ---- the parser ---------------------------------------------------------------
-- A recursive descent over the source: seq() reads atoms until a closing
-- brace or the end, an atom is a group, a command (with its arguments) or a
-- character, and ^ / _ attach to whatever came before.

local P = {}
P.__index = P

local function parser(src) return setmetatable({ s = src, i = 1 }, P) end

function P:peek() return self.s:sub(self.i, self.i) end
function P:eof() return self.i > #self.s end
function P:skip_space() while self:peek():match("^%s$") do self.i = self.i + 1 end end

-- read one argument: a {group} or a single token, rendered
function P:arg()
  self:skip_space()
  if self:eof() then return "" end
  if self:peek() == "{" then
    self.i = self.i + 1
    local out = self:seq("}")
    if self:peek() == "}" then self.i = self.i + 1 end
    return out
  end
  return self:atom() or ""
end

-- the raw text of a {group}, for \text{..}: spaces kept, commands left as written
function P:raw_arg()
  self:skip_space()
  if self:peek() ~= "{" then return self:atom() or "" end
  local depth, j = 0, self.i
  while j <= #self.s do
    local c = self.s:sub(j, j)
    if c == "\\" then j = j + 1
    elseif c == "{" then depth = depth + 1
    elseif c == "}" then depth = depth - 1; if depth == 0 then break end end
    j = j + 1
  end
  local body = self.s:sub(self.i + 1, j - 1)
  self.i = j + 1
  return body
end

function P:command()
  local name = self.s:match("^\\([%a]+)", self.i)
  if name then self.i = self.i + 1 + #name
  else
    name = self.s:sub(self.i + 1, self.i + 1)
    self.i = self.i + 2
  end
  if IGNORE[name] then return "" end
  if name == "frac" or name == "dfrac" or name == "tfrac" then
    local a, b = self:arg(), self:arg()
    return atomic(a) .. "/" .. atomic(b)
  elseif name == "binom" then
    local a, b = self:arg(), self:arg()
    return "C(" .. a .. ", " .. b .. ")"
  elseif name == "sqrt" then
    self:skip_space()
    local index
    if self:peek() == "[" then
      local close = self.s:find("]", self.i, true)
      if close then index = self.s:sub(self.i + 1, close - 1); self.i = close + 1 end
    end
    local body = atomic(self:arg())
    local root = (index == "3" and "∛") or (index == "4" and "∜") or "√"
    if index and root == "√" then root = (script(index, SUP) or ("(" .. index .. ")")) .. "√" end
    return root .. body
  elseif TEXTUAL[name] then
    local inner = self:raw_arg()
    if name == "text" or name == "mbox" or name == "textrm" or name == "textit"
       or name == "textbf" or name == "texttt" or name == "emph" then
      return inner
    end
    return M.render(inner)
  elseif name == "mathbb" or name == "mathbbm" then
    local inner = self:arg()
    return (inner:gsub(".", function(c) return BB[c] or c end))
  elseif name == "mathcal" or name == "mathscr" then
    local inner = self:arg()
    return (inner:gsub(".", function(c) return CAL[c] or c end))
  elseif ACCENT[name] then
    local inner = self:arg()
    -- the mark sits on the last character: \vec{AB} -> AB⃗
    return inner .. ACCENT[name]
  elseif name == "begin" or name == "end" then
    -- environments (matrix, cases, aligned): drop the markers; & and \\
    -- become spacing, which keeps a cases block readable on one line
    self:raw_arg()
    return ""
  end
  local sym = SYM[name]
  if sym then return sym end
  -- an unknown command keeps its name, so nothing silently vanishes
  return "\\" .. name
end

function P:atom()
  local c = self:peek()
  if c == "" then return nil end
  if c == "\\" then return self:command() end
  if c == "{" then
    self.i = self.i + 1
    local out = self:seq("}")
    if self:peek() == "}" then self.i = self.i + 1 end
    return out
  end
  if c == "&" then self.i = self.i + 1; return "  " end
  if c == "~" then self.i = self.i + 1; return " " end
  if c == "'" then self.i = self.i + 1; return "′" end
  -- one UTF-8 character
  local ch = self.s:match("^[\0-\127\194-\244][\128-\191]*", self.i) or c
  self.i = self.i + #ch
  return ch
end

function P:seq(close)
  local out = {}
  while not self:eof() do
    local c = self:peek()
    if c == close then break end
    if c == "^" or c == "_" then
      self.i = self.i + 1
      local body = self:arg()
      local map = c == "^" and SUP or SUB
      local s = script(body, map)
      if not s then s = c .. atomic(body) end
      out[#out + 1] = s
    elseif c:match("^%s$") then
      self.i = self.i + 1
      -- TeX ignores spaces in maths; keep one between words, never runs
      if #out > 0 and not out[#out]:match("%s$") then out[#out + 1] = " " end
    else
      out[#out + 1] = self:atom()
    end
  end
  return table.concat(out)
end

-- render(src) -> Unicode text for one math expression (no $ delimiters)
function M.render(src)
  src = tostring(src or "")
  local p = parser(src)
  local out = p:seq(nil)
  -- spaces TeX would not draw: around nothing, doubled, at the ends
  out = out:gsub("^ +", ""):gsub(" +$", "")
  return out
end

-- ---- finding maths in prose ------------------------------------------------------
-- `$...$` is the trap: "costs $5 and $10" is not maths. Pandoc's rule is the
-- one models are trained on: the opening $ is followed by a non-space, the
-- closing $ is preceded by a non-space and not followed by a digit. `\(...\)`
-- is unambiguous.

-- spans(line) -> {{s = first byte, e = last byte, src = the maths}}
function M.spans(line)
  local out, i = {}, 1
  while i <= #line do
    local a = line:find("[\\$]", i)
    if not a then break end
    local c = line:sub(a, a)
    if c == "\\" then
      if line:sub(a + 1, a + 1) == "(" then
        local b = line:find("\\)", a + 2, true)
        if b then
          out[#out + 1] = { s = a, e = b + 1, src = line:sub(a + 2, b - 1) }
          i = b + 2
        else i = a + 2 end
      else
        i = a + 2   -- an escaped character, \$ included
      end
    elseif line:sub(a + 1, a + 1) == "$" then
      -- $$x$$ inside a line: display maths written inline
      local b = line:find("$$", a + 2, true)
      if b and b > a + 2 then
        out[#out + 1] = { s = a, e = b + 1, src = line:sub(a + 2, b - 1) }
        i = b + 2
      else i = a + 2 end
    else
      local first = line:sub(a + 1, a + 1)
      local found
      if first ~= "" and not first:match("%s") then
        local j = a + 1
        while true do
          local b = line:find("$", j, true)
          if not b then break end
          local before, after = line:sub(b - 1, b - 1), line:sub(b + 1, b + 1)
          if line:sub(b - 1, b - 1) == "\\" then
            j = b + 1
          elseif b > a + 1 and not before:match("%s") and not after:match("%d") then
            found = b
            break
          else
            j = b + 1
          end
        end
      end
      if found then
        out[#out + 1] = { s = a, e = found, src = line:sub(a + 1, found - 1) }
        i = found + 1
      else
        i = a + 1
      end
    end
  end
  return out
end

-- block_delim(line) -> kind, body. A display block is `$$` on a line of its
-- own (toggle: it both opens and closes), `\[` (open) and `\]` (close), or
-- the whole line wrapped in either (oneline, with the maths as body).
function M.block_delim(line)
  local t = line:match("^%s*(.-)%s*$")
  if t == "$$" then return "toggle" end
  if t == "\\[" then return "open" end
  if t == "\\]" then return "close" end
  local body = t:match("^%$%$(.+)%$%$$") or t:match("^\\%[(.+)\\%]$")
  if body then return "oneline", body end
  return nil
end

return M
