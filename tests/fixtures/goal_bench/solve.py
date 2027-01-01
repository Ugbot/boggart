"""What a good agent leaves: python3 solve.py NAME... in a goal_bench repository.

The stand-in model's agents run this, so the bench is tested on work that is
known to be right, and its hidden checks are known to be passable. `slip:NAME`
is the same work with one mistake in it."""
import os
import sys

MODULES = {}
MODULES["duration"] = '''import re

UNITS = (("w", 604800), ("d", 86400), ("h", 3600), ("m", 60), ("s", 1))
FORM = re.compile(r"(-?)" + r"\\s*".join(r"(?:(\\d+)%s)?" % u for u, _ in UNITS))


def parse(text):
    text = text.strip()
    if text == "0":
        return 0
    m = FORM.fullmatch(text)
    if not m or not any(m.groups()[1:]):
        raise ValueError("not a length: %r" % text)
    n = sum(int(c or 0) * size for c, (_, size) in zip(m.groups()[1:], UNITS))
    return -n if m.group(1) else n


def show(seconds):
    if seconds == 0:
        return "0s"
    out, left = "-" if seconds < 0 else "", abs(seconds)
    for unit, size in UNITS:
        n, left = divmod(left, size)
        if n:
            out += "%d%s" % (n, unit)
    return out
'''
MODULES["wildcard"] = '''import re


def _regex(pattern):
    out, i = "", 0
    while i < len(pattern):
        c = pattern[i]
        i += 1
        if c == "*":
            if pattern[i:i + 1] == "*":
                out, i = out + ".*", i + 1
            else:
                out += "[^/]*"
        elif c == "?":
            out += "[^/]"
        elif c == "[" and "]" in pattern[i + 1:]:
            end = pattern.index("]", i + 1)
            body, i = pattern[i:end], end + 1
            no = body.startswith("!")
            body = (body[1:] if no else body).replace("\\\\", "\\\\\\\\").replace("[", "\\\\[").replace("^", "\\\\^")
            out += "(?!/)[" + ("^" if no else "") + body + "]"
        elif c == "\\\\" and i < len(pattern):
            out, i = out + re.escape(pattern[i]), i + 1
        else:
            out += re.escape(c)
    return re.compile(out, re.S)


def match(pattern, text):
    return _regex(pattern).fullmatch(text) is not None


def pick(patterns, names):
    out = []
    for name in names:
        wanted = False
        for p in patterns:
            if match(p[1:] if p.startswith("!") else p, name):
                wanted = not p.startswith("!")
        if wanted:
            out.append(name)
    return out
'''
MODULES["table"] = '''def render(rows, header=None, align=""):
    cells = [["" if c is None else str(c).replace("\\n", " ") for c in r] for r in rows]
    head = [str(c).replace("\\n", " ") for c in header] if header else None
    every = ([head] if head else []) + cells
    if not every:
        return ""
    n = max(len(r) for r in every)
    every = [r + [""] * (n - len(r)) for r in every]
    wide = [max(len(r[i]) for r in every) for i in range(n)]
    right = [align[i:i + 1] == "r" for i in range(n)]
    lines = ["  ".join(c.rjust(w) if a else c.ljust(w) for c, w, a in zip(r, wide, right)).rstrip() for r in every]
    if head:
        lines.insert(1, "  ".join("-" * w for w in wide).rstrip())
    return "\\n".join(lines)
'''
MODULES["report"] = '''from .duration import parse, show
from .table import render
from .wildcard import pick


def report(entries, only=()):
    wanted = set(pick(only, [n for n, _ in entries])) if only else None
    sums = {}
    for name, length in entries:
        if wanted is None or name in wanted:
            sums[name] = sums.get(name, 0) + parse(length)
    if not sums:
        return "nothing to report"
    total = sum(sums.values())
    rows = [[n, show(s), "%d%%" % ((200 * s + total) // (2 * total)) if total else "0%"]
            for n, s in sorted(sums.items(), key=lambda x: (-x[1], x[0]))]
    return render(rows + [["total", show(total), "100%"]], ["name", "time", "share"], "lrr")
'''
EXPORTS = {
    "duration": "from .duration import parse as parse_duration, show as show_duration",
    "wildcard": "from .wildcard import match, pick",
    "table": "from .table import render",
    "report": "from .report import report",
}
SHEETS = {
    "halden": [("Unit price (EUR)", "18.40", "halden-1-price-sheet"), ("Minimum order", "50", "halden-1-price-sheet"),
               ("Lead time (days)", "42", "halden-3-call"), ("Arrives", "2027-03-08", "halden-3-call"),
               ("Total (EUR)", "9440.00", "halden-1-price-sheet, halden-2-mail"),
               ("Offer valid until", "2027-01-31", "halden-2-mail"), ("Contact", "Ida Brekke", "halden-2-mail")],
    "norrby": [("Unit price (EUR)", "16.90", "norrby-1-mail"), ("Minimum order", "300", "norrby-1-mail"),
               ("Lead time (days)", "35", "norrby-2-call"), ("Arrives", "2027-03-01", "norrby-2-call"),
               ("Total (EUR)", "10550.00", "norrby-1-mail, norrby-2-call"),
               ("Offer valid until", "2027-02-28", "norrby-1-mail"), ("Contact", "Petra Wallin", "norrby-1-mail")],
    "tessaro": [("Unit price (EUR)", "17.25", "tessaro-1-offer"), ("Minimum order", "500", "tessaro-2-mail"),
                ("Lead time (days)", "40", "tessaro-3-mail"), ("Arrives", "2027-03-06", "tessaro-3-mail"),
                ("Total (EUR)", "8452.50", "tessaro-1-offer, tessaro-2-mail"),
                ("Offer valid until", "2027-02-05", "tessaro-3-mail"), ("Contact", "Lia Conti", "tessaro-2-mail")],
}
BRIEF = """# The brief

| Supplier | Total (EUR) | Arrives | In time |
|---|---|---|---|
| Tessaro | 8452.50 | 2027-03-06 | yes |
| Halden | 9440.00 | 2027-03-08 | yes |
| Norrby | 10550.00 | 2027-03-01 | yes |

Recommendation: tessaro
Order by: 2027-01-31

Tessaro is the cheapest, arrives in time, and what it wants in advance is under the limit.
"""


def put(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def add(path, line):
    """One more line in a list others add to as well; where a merge met there, both sides stay."""
    have = []
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            have = [l for l in f.read().split("\n")[:-1] if not l.startswith(("<<<<<<< ", "=======", ">>>>>>> "))]
    put(path, "\n".join(have + [line] * (line not in have)) + "\n")


for arg in sys.argv[1:]:
    name = arg.split(":")[-1]
    if name in MODULES:
        put("kit/%s.py" % name, MODULES[name])
        add("kit/__init__.py", EXPORTS[name])
        add("CHANGES.md", "- %s: see BRIEF.md" % name)
    elif name in SHEETS:
        text = "# %s\n\n" % name + "".join("- %s: %s [%s]\n" % f for f in SHEETS[name])
        put("sheets/%s.md" % name, text.replace("Ida Brekke", "Jonas Lie") if arg.startswith("slip:") else text)
    elif name == "brief":
        put("brief.md", BRIEF)
    else:
        sys.exit("solve.py: what is " + arg)
