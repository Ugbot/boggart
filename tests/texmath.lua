-- texmath.lua -- LaTeX maths as Unicode for grid-drawn chat (BSTUD-99):
--
--   * render: Greek, operators, super/subscripts, fractions, roots,
--     blackboard bold, accents, \text, and a linear fallback where Unicode
--     has no form (never the raw command);
--   * spans: $..$ and \(..\) in prose, with Pandoc's rules so "$5 and $10"
--     stays prose and an escaped \$ is not a delimiter;
--   * block_delim: $$ / \[ \] display blocks.
local T = require("texmath")
local passed, failed = 0, 0
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

eq(T.render("x^2 + y^2 = z^2"), "x² + y² = z²", "superscript digits")
eq(T.render("\\alpha_i \\leq \\beta^{n+1}"), "αᵢ ≤ βⁿ⁺¹", "greek, relation, group scripts")
eq(T.render("\\frac{a+b}{c}"), "(a+b)/c", "a fraction keeps its numerator grouped")
eq(T.render("\\frac{n(n+1)}{2}"), "n(n+1)/2", "a bracketed operand needs no more brackets")
eq(T.render("\\frac12"), "1/2", "single-token arguments")
eq(T.render("\\sum_{i=1}^{n} i"), "∑ᵢ₌₁ⁿ i", "big operator with limits")
eq(T.render("\\sqrt{x+1}"), "√(x+1)", "square root of a sum")
eq(T.render("\\sqrt[3]{x}"), "∛x", "cube root")
eq(T.render("\\mathbb{R}^n"), "ℝⁿ", "blackboard bold")
eq(T.render("\\vec{v} \\cdot \\hat{n}"), "v\u{20D7} · n\u{0302}", "combining accents")
eq(T.render("\\text{if } x > 0"), "if x > 0", "text keeps its words, spaces not doubled")
eq(T.render("e^{i\\pi}+1=0"), "e^iπ+1=0", "a script with no Unicode form stays linear")
eq(T.render("\\left( \\frac{1}{2} \\right)"), "( 1/2 )", "sizing commands draw nothing")
eq(T.render("\\int_0^1 f(x)\\,dx"), "∫₀¹ f(x) dx", "integral, thin space")
eq(T.render("A \\Rightarrow B"), "A ⇒ B", "arrow")
eq(T.render("\\unknowncmd"), "\\unknowncmd", "an unknown command is kept, not dropped")

local function srcs(line)
  local out = {}
  for _, s in ipairs(T.spans(line)) do out[#out + 1] = s.src end
  return table.concat(out, "|")
end
eq(srcs("the value $x^2$ grows"), "x^2", "inline $..$")
eq(srcs("costs $5 and $10 total"), "", "dollar amounts are not maths")
eq(srcs("a \\$5 fee and $y$"), "y", "an escaped dollar is not a delimiter")
eq(srcs("inline \\(\\alpha\\) here"), "\\alpha", "\\(..\\)")
eq(srcs("a $$E=mc^2$$ b"), "E=mc^2", "$$..$$ written inline")
eq(srcs("$ x$ and $x $"), "", "a space inside the delimiters is not maths")
eq(srcs("$a$ and $b$"), "a|b", "two spans on a line")
local sp = T.spans("is $x$.")[1]
eq(sp and ("is $x$."):sub(sp.s, sp.e), "$x$", "span bounds cover the delimiters")

eq(T.block_delim("$$"), "toggle", "$$ alone toggles a block")
eq(T.block_delim("  \\[ "), "open", "\\[ opens")
eq(T.block_delim("\\]"), "close", "\\] closes")
local k, body = T.block_delim("$$ a^2 + b^2 $$")
eq(k, "oneline", "a one-line display block")
eq(body, " a^2 + b^2 ", "and its body")
eq(T.block_delim("prose $x$"), nil, "prose is no block")

io.write(string.format("texmath: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
