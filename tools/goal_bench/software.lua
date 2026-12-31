-- software.lua -- goal_bench's software goal: a small Python library written
-- to a specification. Three modules can be written at the same time; the
-- fourth uses them. Each also adds a line to two files they share, so agents
-- working at once can meet in a merge, as they do in real work.
local S = { name = "software" }

S.goal = "The kit library: every module in BRIEF.md, exported, listed in CHANGES.md, and `python3 check.py --all` passes."
S.verify = "python3 check.py --all"

local function module_task(name)
  return "Write the module `" .. name .. "` as BRIEF.md specifies it, export its functions in kit/__init__.py and add its "
    .. "line to CHANGES.md."
end
S.tasks = {
  { name = "duration", task = module_task("duration") },
  { name = "wildcard", task = module_task("wildcard") },
  { name = "table", task = module_task("table") },
  { name = "report", task = module_task("report"), after = { "duration", "wildcard", "table" } },
}

S.files = {}
S.files["BRIEF.md"] = [==[
# kit

A Python library, standard library only, Python 3.8 or later. Each module below is one file in `kit/`. `kit/__init__.py`
exports the functions named here under the names in the last section. `CHANGES.md` has one line for each module:
`- NAME: what it does`.

`python3 check.py` runs the examples of the modules that exist. `python3 check.py --all` wants all of them. The examples
are not the whole specification: this page is.

## duration

`parse(text)` returns whole seconds. The text is one or more parts, each a whole number and its unit: `w`, `d`, `h`, `m`,
`s`. Units go from large to small and each is used at most once. There may be spaces between parts and around the text,
but not inside a part. A leading `-` makes the whole length negative. `0` alone is 0. Everything else raises
`ValueError`: `""`, `"10"`, `"1x"`, `"30m1h"`, `"1h1h"`, `"1.5h"`, `"h"`, `"-"`, `"1 h"`.

`show(seconds)` returns the length in the same form, largest units first, without the parts that are zero and without
spaces: `5400` is `1h30m`, `0` is `0s`, `-60` is `-1m`, `604800` is `1w`. `parse(show(n)) == n` for every whole number.

## wildcard

`match(pattern, text)` says whether the whole text matches. Case counts.

- `*` is any run of characters without `/`, also none. `**` is any run of characters, `/` too.
- `?` is one character, not `/`.
- `[abc]`, `[a-z]` and `[!a-z]` are one character of (or not of) the set, never `/`. A `[` without a `]` is a plain `[`.
- `\` makes the next character plain. At the end of the pattern it is a plain `\`.
- Every other character stands for itself, `.` and `+` too. A text may contain newlines.

`pick(patterns, names)` returns the names that are wanted, in their order. For each name the last pattern that matches
decides: a pattern that starts with `!` leaves the name out, another one takes it. A name that no pattern matches is left
out.

## table

`render(rows, header=None, align="")` returns a text table.

- A cell is `str()` of its value, and `None` is an empty cell. A newline in a cell becomes a space.
- Every column is as wide as its widest cell, the header's too. Two spaces go between columns. No line ends in a space.
- With a header, the second line has as many dashes under each column as the column is wide.
- `align` has a letter for each column, `l` or `r`. Columns without a letter are `l`. The header is aligned the same way.
- A row that is too short gets empty cells. No newline at the end. Without rows and header the result is `""`.

## report

`report(entries, only=())` returns a text. An entry is `(name, length)`, the length as `duration.parse` reads it.

- With `only`, the entries are the ones that `wildcard.pick(only, names)` takes.
- Lengths of the same name are added up. The longest total comes first; equal ones go by name.
- The result is `table.render` with the header `name`, `time`, `share` and the last two columns to the right. `time` is
  `duration.show`. `share` is the whole percentage of the total of what is shown, a half rounded up, with a `%`. When that
  total is 0 every share is `0%`.
- The last row is `total`, the added time and `100%`.
- Without entries the result is `nothing to report`.

## Names

`kit/__init__.py` exports `parse_duration`, `show_duration`, `match`, `pick`, `render` and `report`.
]==]
S.files["CHANGES.md"] = "# Changes\n\n- kit: the package\n"
S.files["kit/__init__.py"] = '"""Small text tools. See BRIEF.md."""\n'
S.files["check.py"] = [==[
"""The examples of BRIEF.md: python3 check.py [--all]"""
import importlib, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
everything = "--all" in sys.argv
bad = []


def want(got, expected, what):
    if got != expected:
        bad.append("%s: got %r, want %r" % (what, got, expected))


def duration(m):
    want(m.parse("1h30m"), 5400, "parse 1h30m")
    want(m.show(5400), "1h30m", "show 5400")
    try:
        m.parse("30m1h")
        bad.append("parse 30m1h: no ValueError")
    except ValueError:
        pass


def wildcard(m):
    want(m.match("*.txt", "a.txt"), True, "match *.txt a.txt")
    want(m.match("*.txt", "a/b.txt"), False, "match *.txt a/b.txt")
    want(m.pick(["*", "!b"], ["a", "b", "c"]), ["a", "c"], "pick")


def table(m):
    want(m.render([["a", 1], ["bb", 22]], ["n", "v"], "lr"), "n    v\n--  --\na    1\nbb  22", "render")


def report(m):
    want(m.report([]), "nothing to report", "report of nothing")
    want(m.report([("a", "1h")]).split("\n")[-1].split(), ["total", "1h", "100%"], "last row")


EXPORTS = {"duration": ["parse_duration", "show_duration"], "wildcard": ["match", "pick"], "table": ["render"],
           "report": ["report"]}
for name in ("duration", "wildcard", "table", "report"):
    if not os.path.exists(os.path.join(HERE, "kit", name + ".py")):
        if everything:
            bad.append("kit/%s.py is missing" % name)
        continue
    try:
        globals()[name](importlib.import_module("kit." + name))
        for f in EXPORTS[name]:
            if not callable(getattr(importlib.import_module("kit"), f, None)):
                bad.append("kit does not export " + f)
    except Exception as e:
        bad.append("%s: %s: %s" % (name, type(e).__name__, e))
    if not any(l.startswith("- %s:" % name) for l in open(os.path.join(HERE, "CHANGES.md"), encoding="utf-8")):
        bad.append("CHANGES.md has no line for " + name)
print("\n".join(bad) or "check: ok")
sys.exit(1 if bad else 0)
]==]

-- What the goal is scored on. No agent sees it: it is written after the goal
-- has ended, outside its tree, and run on the merged result.
S.hidden = [==[
import random, sys
sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
results = []


def check(name, f):
    try:
        ok = f() is True
    except Exception:
        ok = False
    results.append((name, ok))


def raises(f, *a):
    try:
        f(*a)
    except ValueError:
        return True
    return False


def duration():
    from kit.duration import parse, show
    check("all units", lambda: parse("1w2d3h4m5s") == 788645)
    check("spaces between and around", lambda: parse("  1h 30m ") == 5400)
    check("negative", lambda: parse("-1h30m") == -5400)
    check("zero alone", lambda: parse("0") == 0)
    check("large counts", lambda: parse("90m") == 5400 and parse("100s") == 100)
    for t in ("", " ", "10", "1x", "1h1h", "1.5h", "h", "-", "1 h", "1h-30m", "1H", "--1h", "1h 30"):
        check("refuses %r" % t, lambda t=t: raises(parse, t))
    check("show zero and negative", lambda: show(0) == "0s" and show(-60) == "-1m")
    check("show leaves zero parts out", lambda: show(604800) == "1w" and show(604801) == "1w1s")
    rnd = random.Random(4)
    ns = [rnd.randrange(-10 ** 7, 10 ** 7) for _ in range(200)]
    check("there and back", lambda: all(parse(show(n)) == n for n in ns))


def wildcard():
    from kit.wildcard import match, pick
    yes = [("*", ""), ("a*c", "ac"), ("**", "a/b/c"), ("a/**/c", "a/x/y/c"), ("?.py", "a.py"), ("[a-c]x", "bx"), ("[!a-c]x", "dx"),
           ("\\*", "*"), ("a[", "a["), ("a\\", "a\\"), ("a+b", "a+b"), ("a*", "a\nb"), ("(x)", "(x)"), ("a|b", "a|b")]
    no = [("*", "a/b"), ("?", "/"), ("[!a]", "/"), ("a.c", "abc"), ("A", "a"), ("\\*", "a"), ("[!a-c]x", "bx"), ("a", "a\n"), ("a+b", "aab")]
    for p, t in yes:
        check("%r matches %r" % (p, t), lambda p=p, t=t: bool(match(p, t)))
    for p, t in no:
        check("%r does not match %r" % (p, t), lambda p=p, t=t: not match(p, t))
    check("the last pattern decides", lambda: list(pick(["*.py", "!test_*", "test_keep.py"], ["b.py", "test_a.py", "test_keep.py", "c.txt", "b.py"]))
          == ["b.py", "test_keep.py", "b.py"])
    check("no patterns take nothing", lambda: list(pick([], ["a"])) == [])


def table():
    from kit.table import render
    check("nothing", lambda: render([]) == "")
    check("header alone", lambda: render([], ["ab", "c"]) == "ab  c\n--  -")
    check("no space at a line's end", lambda: render([["a", ""], ["bbb", "c"]]) == "a\nbbb  c")
    check("None and short rows", lambda: render([[None, "x"], ["y"]], ["h1", "h2"]) == "h1  h2\n--  --\n    x\ny")
    check("newline in a cell", lambda: render([["a\nb", 1]]) == "a b  1")
    check("header aligned too", lambda: render([[1000]], ["n"], "r") == "   n\n----\n1000")
    check("missing letters are left", lambda: render([[1, 2], [10, 20]], None, "r") == " 1  2\n10  20")
    check("numbers and zero", lambda: render([[0, 1.5, False]]) == "0  1.5  False")


def report():
    from kit.report import report as r
    a = [("b", "30m"), ("a", "1h"), ("b", "30m"), ("c", "2h")]
    rows = lambda *x, **k: [l.split() for l in r(*x, **k).split("\n")]
    check("added up and sorted", lambda: [x[0] for x in rows(a)[2:]] == ["c", "a", "b", "total"])
    check("times", lambda: [x[1] for x in rows(a)[2:]] == ["2h", "1h", "1h", "4h"])
    check("shares", lambda: [x[2] for x in rows(a)[2:]] == ["50%", "25%", "25%", "100%"])
    check("a half goes up", lambda: rows([("a", "1s"), ("b", "7s")])[2:] == [["b", "7s", "88%"], ["a", "1s", "13%"], ["total", "8s", "100%"]])
    check("only", lambda: [x[0] for x in rows(a, only=["*", "!c"])[2:]] == ["a", "b", "total"])
    check("only takes nothing", lambda: r(a, only=["zz"]) == "nothing to report")
    check("a total of 0", lambda: rows([("a", "0")])[2][2] == "0%")
    check("layout", lambda: r([("job", "1h")]) == "name   time  share\n-----  ----  -----\njob      1h   100%\ntotal    1h   100%")


def exports():
    import kit
    check("exports", lambda: kit.parse_duration("1m") == 60 and kit.show_duration(60) == "1m" and bool(kit.match("a", "a"))
          and list(kit.pick(["a"], ["a"])) == ["a"] and kit.render([]) == "" and kit.report([]) == "nothing to report")
    lines = open(sys.argv[1] + "/CHANGES.md", encoding="utf-8").read().split("\n")
    for m in ("kit", "duration", "wildcard", "table", "report"):
        check("one line in CHANGES.md for " + m, lambda m=m: sum(l.startswith("- %s:" % m) for l in lines) == 1)
    check("no conflict marks", lambda: not any(l.startswith(("<<<<<<<", ">>>>>>>")) for l in lines))


COUNT = {"duration": 21, "wildcard": 25, "table": 8, "report": 8, "exports": 7}
for f in (duration, wildcard, table, report, exports):
    before = len(results)
    try:
        f()
    except Exception as e:
        print("- %s: %s: %s" % (f.__name__, type(e).__name__, e))
    results += [(f.__name__, False)] * (COUNT[f.__name__] - (len(results) - before))
for name, ok in results:
    if not ok:
        print("- " + name)
print("SCORE %d %d" % (sum(ok for _, ok in results), len(results)))
]==]

return S
