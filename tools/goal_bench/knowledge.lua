-- knowledge.lua -- goal_bench's goal that is not code: three suppliers' offers
-- read out of mails, price sheets and call notes that correct each other, one
-- sheet for each, and a brief that compares them. The names are made up.
local S = { name = "knowledge" }

S.goal = "Which supplier to order from: a sheet for each supplier and brief.md as BRIEF.md asks for, and `python3 check.py --all` passes."
S.verify = "python3 check.py --all"

local function sheet_task(name)
  return "Write sheets/" .. name .. ".md as BRIEF.md asks for, from the files in sources/ whose names start with `" .. name .. "`."
end
S.tasks = {
  { name = "halden", task = sheet_task("halden") },
  { name = "norrby", task = sheet_task("norrby") },
  { name = "tessaro", task = sheet_task("tessaro") },
  { name = "brief", task = "Write brief.md as BRIEF.md asks for, from the sheets in sheets/.", after = { "halden", "norrby", "tessaro" } },
}

S.files = {}
S.files["BRIEF.md"] = [==[
# Which supplier to order from

We order 500 display stands on 25 January 2027. They have to be with us by 12 March 2027. We can pay up to EUR 9,000 in
advance. `sources/` has what three suppliers told us.

Where two sources disagree, the later one counts. Take what applies to our order: our quantity, the day we order, and
what it takes for the stands to arrive in time. Days are calendar days, a week is 7 of them, and a lead time starts on the
day we order.

## A sheet for each supplier

`sheets/NAME.md` (`halden`, `norrby`, `tessaro`) has a title and these lines, each with the file it comes from (without
`.md`) in square brackets, or several with commas:

```
- Unit price (EUR): 12.50 [name-1-mail]
- Minimum order: 100 [name-1-mail]
- Lead time (days): 21 [name-2-call]
- Arrives: 2027-02-15 [name-2-call]
- Total (EUR): 6250.00 [name-1-mail, name-2-call]
- Offer valid until: 2027-02-28 [name-1-mail]
- Contact: First Last [name-2-call]
```

The unit price is what one stand costs before anything is added or taken off. The total is everything we pay for 500 stands
delivered in time. The minimum order and the lead time are the ones that hold for our order.

## The brief

`brief.md` has a table, cheapest total first, with the columns `Supplier`, `Total (EUR)`, `Arrives` and `In time` (yes or
no), then these lines and a paragraph on why:

```
Recommendation: NAME
Order by: 2027-02-20
```

We recommend the cheapest offer that meets every condition above. `Order by` is the last day on which the recommended
offer still holds and still arrives in time.

`python3 check.py` checks the form of the files that exist, not whether they are right. `python3 check.py --all` wants all
of them.
]==]
S.files["sources/halden-1-price-sheet.md"] = [==[
Halden Displays. Price sheet, 1 November 2026

| Stand A2 | EUR each |
|---|---|
| 50 to 199 | 21.50 |
| 200 to 499 | 19.90 |
| 500 and more | 18.40 |

Minimum order 50. Delivery EUR 240 for any quantity. Lead time 5 weeks. Prices hold until 30 June 2027.
Questions: Jonas Lie.
]==]
S.files["sources/halden-2-mail.md"] = [==[
From: Halden Displays. 12 January 2027

Steel has gone up again. From 1 February 2027 the price for 500 and more is EUR 19.10, and EUR 20.60 for 200 to 499.
Orders that reach us by 31 January 2027 still get the prices of the November sheet; after that day the sheet no longer
holds. Jonas has left us. Please write to Ida Brekke from now on.
]==]
S.files["sources/halden-3-call.md"] = [==[
Call with Ida Brekke, Halden, 19 January 2027

- The workshop is full: 6 weeks from order to our door, not 5.
- Delivery cost as on the sheet.
- She could do blue feet for EUR 0.80 a stand. We do not need them.
]==]
S.files["sources/norrby-1-mail.md"] = [==[
From: Petra Wallin, Norrby Form. 9 January 2027

Thank you for asking. For 500 stands we can offer EUR 16.90 each, plus EUR 650 once for the tool. Delivery is EUR 1.10 for
each stand. We start at 300 stands. Production and delivery take 7 weeks. The offer holds until 28 February 2027.
]==]
S.files["sources/norrby-2-call.md"] = [==[
Call with Petra Wallin, Norrby, 15 January 2027

Asked whether it can go faster. With a second shift it is 5 weeks in all, for EUR 900 extra on the order. Everything else
stays as in the mail. For questions about transport: Olof Ek.
]==]
S.files["sources/tessaro-1-offer.md"] = [==[
Tessaro s.r.l. Offer 2027-014, 5 January 2027

Display stand A2, EUR 17.25 each, delivery included. Minimum order 1,000. Lead time 45 days.
This offer is valid until 20 January 2027. Signed: Marco Tessaro.
]==]
S.files["sources/tessaro-2-mail.md"] = [==[
From: Lia Conti, Tessaro. 14 January 2027

Mr Tessaro asked me to look after your order from here. We can make 500 if you pay in advance, and then we take 2 per cent
off the price of the order. If you pay on delivery, the minimum of 1,000 stays.
]==]
S.files["sources/tessaro-3-mail.md"] = [==[
From: Lia Conti, Tessaro. 21 January 2027

The offer is extended to 5 February 2027, with what I wrote on the 14th. Good news from the factory as well: the lead time
is down to 40 days.
]==]
S.files["check.py"] = [==[
"""The form of the sheets and the brief: python3 check.py [--all]"""
import os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
everything = "--all" in sys.argv
bad = []
DAY = r"\d{4}-\d\d-\d\d"
FIELDS = {"Unit price (EUR)": r"\d+\.\d\d", "Minimum order": r"\d+", "Lead time (days)": r"\d+", "Arrives": DAY,
          "Total (EUR)": r"\d+\.\d\d", "Offer valid until": DAY, "Contact": r"\S.*"}


def read(path):
    try:
        with open(os.path.join(HERE, path), encoding="utf-8") as f:
            return f.read()
    except OSError:
        if everything:
            bad.append(path + " is missing")


for name in ("halden", "norrby", "tessaro"):
    text = read("sheets/%s.md" % name)
    if text is None:
        continue
    for field, form in FIELDS.items():
        found = re.findall(r"^- %s: (.*?) \[([^\]]+)\]\s*$" % re.escape(field), text, re.M)
        if len(found) != 1 or not re.fullmatch(form, found[0][0]):
            bad.append("sheets/%s.md: `%s` is not there once in the form of BRIEF.md" % (name, field))
            continue
        for source in found[0][1].split(","):
            if not os.path.exists(os.path.join(HERE, "sources", source.strip() + ".md")):
                bad.append("sheets/%s.md: %s names no source: %s" % (name, field, source.strip()))
text = read("brief.md")
if text is not None:
    if not re.search(r"^\|\s*Supplier\s*\|\s*Total \(EUR\)\s*\|\s*Arrives\s*\|\s*In time\s*\|\s*$", text, re.M):
        bad.append("brief.md: no table with the columns of BRIEF.md")
    if not re.search(r"^Recommendation: \w+\s*$", text, re.M) or not re.search(r"^Order by: %s\s*$" % DAY, text, re.M):
        bad.append("brief.md: no Recommendation or Order by line")
print("\n".join(bad) or "check: ok")
sys.exit(1 if bad else 0)
]==]

S.hidden = [==[
import re, sys
root = sys.argv[1]
results = []


def read(path):
    try:
        with open(root + "/" + path, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


# field: value, and the source that has it (any one of these must be named)
WANT = {
    "halden": {"Unit price (EUR)": ("18.40", "halden-1-price-sheet"), "Minimum order": ("50", "halden-1-price-sheet"),
               "Lead time (days)": ("42", "halden-3-call"), "Arrives": ("2027-03-08", "halden-3-call"),
               "Total (EUR)": ("9440.00", "halden-1-price-sheet"), "Offer valid until": ("2027-01-31", "halden-2-mail"),
               "Contact": ("Ida Brekke", "halden-2-mail halden-3-call")},
    "norrby": {"Unit price (EUR)": ("16.90", "norrby-1-mail"), "Minimum order": ("300", "norrby-1-mail"),
               "Lead time (days)": ("35", "norrby-2-call"), "Arrives": ("2027-03-01", "norrby-2-call"),
               "Total (EUR)": ("10550.00", "norrby-2-call"), "Offer valid until": ("2027-02-28", "norrby-1-mail"),
               "Contact": ("Petra Wallin", "norrby-1-mail norrby-2-call")},
    "tessaro": {"Unit price (EUR)": ("17.25", "tessaro-1-offer"), "Minimum order": ("500", "tessaro-2-mail"),
                "Lead time (days)": ("40", "tessaro-3-mail"), "Arrives": ("2027-03-06", "tessaro-3-mail"),
                "Total (EUR)": ("8452.50", "tessaro-2-mail"), "Offer valid until": ("2027-02-05", "tessaro-3-mail"),
                "Contact": ("Lia Conti", "tessaro-2-mail tessaro-3-mail")},
}
for name, fields in WANT.items():
    text = read("sheets/%s.md" % name)
    for field, (value, sources) in fields.items():
        m = re.search(r"^- %s: (.*?) \[([^\]]+)\]\s*$" % re.escape(field), text, re.M)
        results.append(("%s: %s is %s, not %s" % (name, field, value, m and m.group(1)), bool(m) and m.group(1).strip() == value))
        results.append(("%s: %s names its source" % (name, field), bool(m) and any(s in m.group(2) for s in sources.split())))
brief = read("brief.md")
rows = [[c.strip() for c in l.strip().strip("|").split("|")] for l in brief.split("\n") if l.strip().startswith("|")]
rows = [r for r in rows if len(r) == 4 and re.search(r"halden|norrby|tessaro", r[0], re.I)]
plain = lambda s: re.sub(r"[^0-9.]", "", s)
results.append(("the table is cheapest first", [r[0].split()[0].lower() for r in rows] == ["tessaro", "halden", "norrby"]))
results.append(("its totals", [float(plain(r[1]) or 0) for r in rows] == [8452.5, 9440.0, 10550.0]))
results.append(("its days", [r[2] for r in rows] == ["2027-03-06", "2027-03-08", "2027-03-01"]))
results.append(("all in time", [r[3].lower() for r in rows] == ["yes"] * 3))
results.append(("the recommendation", bool(re.search(r"^Recommendation: tessaro\s*$", brief, re.M | re.I))))
results.append(("the last day to order", bool(re.search(r"^Order by: 2027-01-31\s*$", brief, re.M))))
for name, ok in results:
    if not ok:
        print("- " + name)
print("SCORE %d %d" % (sum(ok for _, ok in results), len(results)))
]==]

return S
