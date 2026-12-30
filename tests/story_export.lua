-- story_export.lua -- a book as an EPUB and as a Word file (lua/story/export.lua,
-- lua/story/markdown.lua): what the reader sees goes in, whole and escaped,
-- the author's working material stays out, and both files are what they say:
-- a zip that unpacks, XML that parses, references that lead somewhere.
for _, t in ipairs{ "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, md, ex = require("story.core"), require("story.book"), require("story.markdown"), require("story.export")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s):sub(1, 3000)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s):sub(1, 3000)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/stx-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d)
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

-- ---- readers of our own: a zip by its directory, and XML that must be well formed ------------------------------------
local function unzip(data)
  local at = assert(data:find("PK\5\6", 1, true), "no end of central directory")
  local n, size, off = string.unpack("<I2I4I4", data, at + 10)
  local out, order = {}, {}
  local p = off + 1
  for _ = 1, n do
    assert(data:sub(p, p + 3) == "PK\1\2", "a directory entry")
    local method, _, _, crc, csize, usize, nlen, xlen, clen = string.unpack("<I2I2I2I4I4I4I2I2I2", data, p + 10)
    local where = string.unpack("<I4", data, p + 42)
    local name = data:sub(p + 46, p + 45 + nlen)
    assert(data:sub(where + 1, where + 4) == "PK\3\4", "a local header for " .. name)
    local lcrc, _, lsize, lnlen, lxlen = string.unpack("<I4I4I4I2I2", data, where + 15)
    local body = data:sub(where + 31 + lnlen + lxlen, where + 30 + lnlen + lxlen + usize)
    assert(data:sub(where + 31, where + 30 + lnlen) == name and lsize == usize and csize == usize, "the two headers of " .. name .. " agree")
    assert(method == 0 and crc == lcrc and ex.crc32(body) == crc, "the checksum of " .. name)
    out[name] = body
    order[#order + 1] = { name = name, at = where, extra = lxlen }
    p = p + 46 + nlen + xlen + clen
  end
  assert(p == off + size + 1 and p == at, "the directory is as long as it says")
  return out, order
end

-- -> list of elements { name, attrs, text } | nil, err
local function parse_xml(s)
  if not utf8.len(s) or s:find("[\0-\8\11\12\14-\31]") then return nil, "a byte XML does not allow" end
  local stack, els, i, roots = {}, {}, 1, 0
  local function refs_ok(t) return not t:gsub("&(#?%w+);", function(e)
    return (e == "amp" or e == "lt" or e == "gt" or e == "quot" or e == "apos" or e:find("^#%d+$")) and "" or nil end):find("&", 1, true) end
  while i <= #s do
    if s:sub(i, i) ~= "<" then
      local e = (s:find("<", i, true) or #s + 1) - 1
      local t = s:sub(i, e)
      if not refs_ok(t) then return nil, "a loose & in: " .. t:sub(1, 80) end
      if #stack == 0 and t:find("%S") then return nil, "text outside the root" end
      if stack[#stack] then stack[#stack].text = stack[#stack].text .. t end
      i = e + 1
    elseif s:find("^<%?", i) then i = select(2, s:find("?>", i, true)) + 1
    elseif s:find("^<!DOCTYPE", i) then i = s:find(">", i, true) + 1
    elseif s:find("^</", i) then
      local name, e = s:match("^</([%w:_%-]+)>()", i)
      local top = table.remove(stack)
      if not name or not top or top.name ~= name then return nil, "</" .. tostring(name) .. "> closes " .. tostring(top and top.name) end
      if stack[#stack] then stack[#stack].text = stack[#stack].text .. top.text end
      i = e
    else
      local name, e = s:match("^<([%a_][%w:_%-]*)()", i)
      if not name then return nil, "a loose < at " .. s:sub(i, i + 40) end
      local el = { name = name, attrs = {}, text = "", up = stack[#stack] }
      while true do
        local k, v, ne = s:match('^%s+([%a_][%w:_%-]*)="([^"<]*)"()', e)
        if not k then break end
        if el.attrs[k] or not refs_ok(v) then return nil, "attribute " .. k .. " of " .. name end
        el.attrs[k] = v:gsub("&amp;", "&")
        e = ne
      end
      local close, ne = s:match("^%s*(/?)>()", e)
      if not close then return nil, "the tag <" .. name .. " does not end" end
      if #stack == 0 then roots = roots + 1 end
      els[#els + 1] = el
      if close == "" then stack[#stack + 1] = el end
      i = ne
    end
  end
  if #stack > 0 or roots ~= 1 then return nil, "not one whole element" end
  return els
end
ok(parse_xml('<?xml version="1.0"?><a b="1"><c/>x &amp; y</a>') ~= nil, "the test's own reader takes good XML")
for _, bad in ipairs{ "<a><b></a></b>", "<a>x & y</a>", "<a>x < y</a>", "<a/><b/>", "<a b=1/>", '<a b="1" b="2"/>', "<a>\1</a>", "<a>&nbsp;</a>" } do
  ok(parse_xml(bad) == nil, "and refuses " .. bad)
end
ok(ex.crc32("123456789") == 0xCBF43926 and ex.crc32("") == 0, "the checksum is CRC-32")

local function every(parts, n)
  local all = {}
  for name, body in pairs(parts) do
    if name:find("%.xml$") or name:find("%.rels$") or name:find("%.opf$") or name:find("%.xhtml$") then
      local els, e = parse_xml(body)
      ok(els ~= nil, n .. ": " .. name .. " parses -- " .. tostring(e))
      all[name] = els or {}
    end
  end
  return all
end
local function find_all(els, name) local o = {}; for _, e in ipairs(els or {}) do if e.name == name then o[#o + 1] = e end end return o end

-- ---- a book with everything in it ------------------------------------------------------------------------------------------
local B = fresh_dir("book")
put(B .. "/.boggart/story.json", [[{"title":"Salt & <Rust>","author":"A. \"Nib\" Quill","language":"en-GB",
  "manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":["revised",""],"done":["revised"],"named":{}},
  "drop_sections":["Canon flags"]}]])
put(B .. "/chapters/01.md", "---\nstatus: draft\npov: ada\n---\n# The *First* Door [^t]\n\n"
  .. "\"Come in,\" said Ada, 'or don't' & <wait>. <!-- l:1.1 B1 -->\n\n"
  .. "\u{201C}No,\u{201D} he *said*, **loudly**, ***twice***, and a snake_case_word, 2 * 3 * 4, _once more_.\n\n"
  .. "<!-- NOTE TO SELF: check the door\n\nand the lamp -->\n"
  .. "A long line\nthat wraps.  \nA hard break.\n\n"
  .. "* * *\n\n"
  .. "\u{2014} You are late.\n\u{2014} I know.\n\n"
  .. "She read[^1] it twice[^1] and again[^long].^[An *inline* note.] A lost one[^nope].\n\n"
  .. "> Dear Ada,\n>\n> The key is under the *stone*.\n> \u{2014} B.\n\n"
  .. "- salt\n- rust\n\n1. first\n2. second\n\n"
  .. "## A Smaller Heading ##\n\n"
  .. "After it, `code & <x>`, ~~gone~~, [a link](https://example.org/a?b=1&c=\"2\") and [another](javascript:x).\n\n"
  .. "![a map](map.png)\n\n```\nline <1>\n\n\tline 2\n```\n\nCaf\u{E9} &mdash; na\\*ive.\n\n"
  .. "[^1]: The first *note*, with & and <.\n[^long]: Two paragraphs.\n\n    The second one.\n\n[^t]: On the title.\n[^unused]: Never called.\n\n"
  .. "## Canon flags\n\nThe door is really a window.\n")
put(B .. "/chapters/02.md", "# Old\n\nThe old version.\n")
put(B .. "/chapters/02_revised.md", "No heading here.\n\n***\n\nIt ends.\n\n## Tension map\n\nHigh, then low.\n")
put(B .. "/chapters/03.md", "# Metamorphosis\n\nA chapter whose name begins like a working section.\n\n\1\2Bad bytes: \xff\xfe.\n")
put(B .. "/chapters/04.md", "# Empty\n\n<!-- nothing yet -->\n")
put(B .. "/chapters/ideas.md", "An idea that is not a chapter.\n")
put(B .. "/.boggart/plans/ch01.md", "- A plan that is not manuscript.\n")
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end

iserr(A{ noun = "book", action = "export" }, "which format")
iserr(A{ noun = "book", action = "export", format = "pdf" }, "one there is")
iserr(A{ noun = "book", action = "export", format = "epub", lang = "English!" }, "a language that is no tag")
iserr(A{ noun = "book", action = "export", format = "epub", chapters = "x" }, "chapters that are no list")
iserr(A{ noun = "book", action = "export", format = "epub", chapters = "9" }, "no such chapter")
local rep = A{ noun = "book", action = "export", format = "epub" }
has(rep, "Wrote " .. B .. "/build/salt-rust.epub", "where it is")
has(rep, "\"Salt & <Rust>\" by A. \"Nib\" Quill, 3 chapters", "what it is")
has(rep, "chapter 1: left out from \"Canon flags\" on (6 words)", "a dropped section is named")
has(rep, "chapter 2: left out from \"Tension map\" on (3 words)", "and one that is working material in any book")
has(rep, "chapter 1: 1 picture left out", "pictures are said")
has(rep, "footnote [^nope] has no text", "a footnote with no text")
has(rep, "footnote [^unused] is not called", "and one that nothing calls")
has(rep, "chapter 4: nothing to export", "an empty chapter")
has(rep, "2 of 3 chapters not marked done", "what is not finished")
has(rep, "1 file without a chapter number left out: chapters/ideas.md", "and what is no chapter")

-- ---- EPUB -----------------------------------------------------------------------------------------------------------------------
local file = B .. "/build/salt-rust.epub"
local parts, order = unzip(sb.read(file))
ok(order[1].name == "mimetype" and order[1].at == 0 and order[1].extra == 0, "mimetype is the first entry, with nothing extra")
ok(sb.read(file):sub(31, 58) == "mimetypeapplication/epub+zip", "at the place a reader looks for it")
local xml = every(parts, "epub")
ok(find_all(xml["META-INF/container.xml"], "rootfile")[1].attrs["full-path"] == "OEBPS/content.opf", "the container names the package")
local opf = xml["OEBPS/content.opf"]
ok(find_all(opf, "dc:title")[1].text == "Salt &amp; &lt;Rust&gt;", "title")
ok(find_all(opf, "dc:creator")[1].text == "A. &quot;Nib&quot; Quill", "author")
ok(find_all(opf, "dc:language")[1].text == "en-GB", "language")
ok(find_all(opf, "dc:identifier")[1].text:find("^urn:uuid:%x%x%x%x%x%x%x%x%-%x%x%x%x%-5%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil, "identifier")
ok(find_all(opf, "meta")[1].text:find("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil, "date")
local ids, listed = {}, {}
for _, it in ipairs(find_all(opf, "item")) do
  ids[it.attrs.id] = it.attrs.href
  listed["OEBPS/" .. it.attrs.href] = true
  ok(parts["OEBPS/" .. it.attrs.href] ~= nil, "the manifest's " .. it.attrs.href .. " is in the file")
end
for name in pairs(parts) do
  if name:find("^OEBPS/") and name ~= "OEBPS/content.opf" then ok(listed[name], name .. " is in the manifest") end
end
local spine = {}
for _, r in ipairs(find_all(opf, "itemref")) do spine[#spine + 1] = ids[r.attrs.idref] or "?" end
ok(table.concat(spine, " ") == "title.xhtml nav.xhtml ch001.xhtml ch002.xhtml ch003.xhtml", "reading order -- got " .. table.concat(spine, " "))
local toc = {}
for _, l in ipairs(find_all(xml["OEBPS/nav.xhtml"], "a")) do toc[#toc + 1] = l.attrs.href .. "=" .. l.text end
ok(table.concat(toc, "|") == "ch001.xhtml=The First Door|ch002.xhtml=Chapter 2|ch003.xhtml=Metamorphosis", "contents -- got " .. table.concat(toc, "|"))
for name, els in pairs(xml) do
  local here = {}
  for _, el in ipairs(els) do
    if el.attrs.id then ok(not here[el.attrs.id], name .. ": id " .. el.attrs.id .. " is there once"); here[el.attrs.id] = true end
  end
  for _, el in ipairs(els) do
    local to = el.name == "a" and el.attrs.href:match("^#(.+)$")
    if to then ok(here[to], name .. ": #" .. to .. " leads somewhere") end
  end
end
local one = parts["OEBPS/ch001.xhtml"]
has(one, "<h1>The <em>First</em> Door <a class=\"ref\"", "the chapter's heading, once, with its emphasis")
has(one, "<p>&quot;Come in,&quot; said Ada, &#39;or don&#39;t&#39; &amp; &lt;wait&gt;.</p>", "dialogue as typed, escaped, without its anchor")
has(one, "<p>\u{201C}No,\u{201D} he <em>said</em>, <strong>loudly</strong>, <strong><em>twice</em></strong>, and a snake_case_word, 2 * 3 * 4, <em>once more</em>.</p>", "emphasis, and what is none")
has(one, "<p>A long line that wraps.<br/>A hard break.</p>", "line ends")
has(one, '<p class="break">* * *</p>', "a scene break")
has(one, "<p>\u{2014} You are late.</p>\n<p>\u{2014} I know.</p>", "a new speaker is a new paragraph")
has(one, "<blockquote>\n<p>Dear Ada,</p>\n<p>The key is under the <em>stone</em>. \u{2014} B.</p>\n</blockquote>", "a quoted letter")
has(one, '<p class="item">\u{2022} salt</p>', "a list")
has(one, '<p class="item">2. second</p>', "a numbered one")
has(one, "<h2>A Smaller Heading</h2>", "a heading inside")
has(one, "<code>code &amp; &lt;x&gt;</code>, <del>gone</del>", "code and a deletion")
has(one, '<a href="https://example.org/a?b=1&amp;c=%222%22">a link</a> and another.', "a web link; any other kind is its text")
has(one, "<pre>line &lt;1&gt;\n\n\tline 2</pre>", "a block kept as it is")
has(one, "<p>Caf\u{E9} \u{2014} na*ive.</p>", "an entity and an escape")
has(one, 'She read<a class="ref" epub:type="noteref" role="doc-noteref" href="#n2" id="r2">2</a> it twice<a class="ref" epub:type="noteref" role="doc-noteref" href="#n2" id="r2-2">2</a>', "a note called twice is one note")
has(one, "The first <em>note</em>, with &amp; and &lt;.</p>\n</aside>", "its text")
has(one, "Two paragraphs.</p>\n<p>The second one.</p>\n</aside>", "a note of two paragraphs")
has(one, "An <em>inline</em> note.", "an inline one")
has(one, "A lost one[^nope].", "a call without a note stays as typed")
for _, w in ipairs{ "NOTE TO SELF", "and the lamp", "really a window", "l:1.1", "status:", "Never called", "map.png", "javascript" } do hasnt(one, w, "not in the chapter: " .. w) end
hasnt(parts["OEBPS/ch002.xhtml"], "old version", "the preferred variant is the chapter")
hasnt(parts["OEBPS/ch002.xhtml"], "High, then low", "without its tension map")
has(parts["OEBPS/ch003.xhtml"], "A chapter whose name begins like a working section.", "a chapter called Metamorphosis is a chapter")
has(parts["OEBPS/ch003.xhtml"], "Bad bytes: \u{FFFD}\u{FFFD}.", "bytes that are no text are marked, and control bytes gone")
for _, body in pairs(parts) do hasnt(body, "A plan that is not manuscript", "no plan"); hasnt(body, "An idea that is not", "no idea") end

-- ---- Word ------------------------------------------------------------------------------------------------------------------------------
local rep2 = A{ noun = "book", action = "export", format = "docx", chapters = "1-2", title = "Two", author = "Someone" }
has(rep2, "build/two.docx: \"Two\" by Someone, 2 chapters", "a part of the book, under another title")
hasnt(rep2, "ideas.md", "and nothing about files nobody asked for")
local wp = unzip(sb.read(B .. "/build/two.docx"))
local wx = every(wp, "docx")
for _, o in ipairs(find_all(wx["[Content_Types].xml"], "Override")) do ok(wp[o.attrs.PartName:sub(2)] ~= nil, o.attrs.PartName .. " is there") end
for _, r in ipairs(find_all(wx["_rels/.rels"], "Relationship")) do ok(wp[r.attrs.Target] ~= nil, r.attrs.Target .. " is there") end
for _, r in ipairs(find_all(wx["word/_rels/document.xml.rels"], "Relationship")) do ok(wp["word/" .. r.attrs.Target] ~= nil, r.attrs.Target .. " is there") end
local styles, notes = {}, {}
for _, s in ipairs(find_all(wx["word/styles.xml"], "w:style")) do styles[s.attrs["w:styleId"]] = true end
for _, s in ipairs(find_all(wx["word/styles.xml"], "w:basedOn")) do ok(styles[s.attrs["w:val"]], "a style is based on one there is") end
for _, f in ipairs(find_all(wx["word/footnotes.xml"], "w:footnote")) do ok(not notes[f.attrs["w:id"]], "note ids are not used twice"); notes[f.attrs["w:id"]] = f end
local text, used, nrefs = {}, {}, 0
for _, el in ipairs(wx["word/document.xml"]) do
  if el.name == "w:pStyle" then used[el.attrs["w:val"]] = true; ok(styles[el.attrs["w:val"]], "style " .. el.attrs["w:val"] .. " is defined") end
  if el.name == "w:footnoteReference" then nrefs = nrefs + 1; ok(notes[el.attrs["w:id"]] ~= nil, "note " .. el.attrs["w:id"] .. " has its text") end
  if el.name == "w:p" then text[#text + 1] = el.text end
end
ok(nrefs == 5, "five calls, each with a note of its own -- got " .. nrefs)
for _, s in ipairs{ "Title", "Author", "Heading1", "Heading2", "FirstParagraph", "BodyText", "SceneBreak", "Quote", "ListParagraph", "Preformatted" } do ok(used[s], s .. " is used") end
local whole = table.concat(text, "\n")
has(whole, "Two\nSomeone\nThe First Door \n&quot;Come in,&quot; said Ada", "title, author, chapter, text, in order")
has(whole, "\nChapter 2\nNo heading here.\n* * *\nIt ends.", "a chapter without a heading gets its number")
hasnt(whole, "Metamorphosis", "chapter 3 was not asked for")
hasnt(whole, "NOTE TO SELF", "no working notes")
local doc = wp["word/document.xml"]
has(doc, '<w:r><w:rPr><w:b/><w:bCs/><w:i/><w:iCs/></w:rPr><w:t xml:space="preserve">twice</w:t></w:r>', "bold italic")
has(doc, 'wraps.</w:t></w:r><w:r><w:br/></w:r>', "a hard break")
has(notes["1"].text, "On the title.", "a note's text")
has(wp["docProps/core.xml"], "<dc:title>Two</dc:title><dc:creator>Someone</dc:creator><dc:language>en-GB</dc:language>", "what Word shows as properties")

-- ---- where it may be written ---------------------------------------------------------------------------------------------------------------
has(Mdl{ noun = "book", action = "export", format = "docx" }, "/build/salt-rust.docx", "the model's export goes into the book's build directory")
iserr(Mdl{ noun = "book", action = "export", format = "docx", to = B .. "/out.docx" }, "and nowhere else")
has(Mdl{ noun = "book", action = "export", format = "epub", title = "../../../etc/x" }, B .. "/build/etc-x.epub", "a title is no way out of it")
has(A{ noun = "book", action = "export", to = "out.epub" }, B .. "/out.epub", "the author's goes where they say, in the format it names")
has(A{ noun = "book", action = "export", to = "out.epub" }, B .. "/out.epub", "over an earlier export")
put(B .. "/letter.docx", "not a zip")
iserr(A{ noun = "book", action = "export", to = "letter.docx" }, "but not over a file that is none")
ok(sb.read(B .. "/letter.docx") == "not a zip", "which is left alone")
iserr(A{ noun = "book", action = "export", to = "nowhere/out.epub" }, "nor in a directory that is not there")
has(sc.call{ noun = "book", action = "check_layout", book = B }, "chapters/ideas.md", "the export changes nothing in the book")
local clean = function(p) local o = {}; for _, e in ipairs(p) do o[#o + 1] = e[2] end return table.concat(o) end
local d1 = ex.gather(sb.resolve(B), {})
ok(clean(ex.docx_parts(d1)) == clean(ex.docx_parts((ex.gather(sb.resolve(B), {})))), "the same book gives the same file")

local turns, co = 0, coroutine.wrap(function() return "done", A{ noun = "book", action = "export", format = "epub" } end)
local done, said
repeat done, said = co(); turns = turns + 1 until done == "done"
ok(turns > 4 and said:find("^Wrote ") ~= nil, "on a coroutine it gives way between chapters -- " .. turns .. " turns")

-- ---- a few things about Markdown ------------------------------------------------------------------------------------------------------------------
local function R(s)
  local o = {}
  for _, r in ipairs(md.inline(s, {})) do o[#o + 1] = (r.b and "B" or "") .. (r.i and "I" or "") .. (r.s and "S" or "") .. "(" .. (r.text or (r.br and "/" or "?")) .. ")" end
  return table.concat(o)
end
for _, c in ipairs{
  { "a *b **c** d* e", "(a )I(b )BI(c)I( d)( e)" }, { "**b *i***", "B(b )BI(i)" }, { "*open", "(*open)" }, { "a * b * c", "(a * b * c)" },
  { "*\u{201C}Go!\u{201D}* she said", "I(\u{201C}Go!\u{201D})( she said)" }, { "un*frigging*believable", "(un)I(frigging)(believable)" },
  { "snake_case_name", "(snake_case_name)" }, { "\u{201C}_No,_\u{201D}", "(\u{201C})I(No,)(\u{201D})" }, { "\\*no\\*", "(*no*)" },
  { "*a* *b*", "I(a)( )I(b)" }, { "~~x~~ ~y~", "S(x)( ~y~)" }, { "**", "(**)" }, { "", "" }, { "a <br> b", "(a )(/)(b)" },
  { "&amp;&#8212;&bogus;&#0;", "(&\u{2014}&bogus;&#0;)" },
} do ok(R(c[1]) == c[2], c[1] .. " -> " .. c[2] .. " -- got " .. R(c[1])) end
for s, want in pairs{ ["***"] = true, ["* * *"] = true, ["---"] = true, ["#"] = true, ["\u{2042}"] = true, ["-"] = false, ["**"] = false, ["***x***"] = false, [""] = false } do
  ok(sb.is_break(s) == want, "a scene break? " .. s)
end
ok(md.strip("---\n\nIt began.\n\n---\n") == "---\n\nIt began.\n\n---\n", "a chapter that opens with a scene break keeps its text")
local big = {}
for i = 1, 6000 do big[i] = "Ada said *something* to Bram, and " .. string.rep("the rain went on and on ", 4) .. "_quietly_." end
put(B .. "/chapters/05.md", "# Long\n\n" .. table.concat(big, "\n\n") .. "\n")
local t0 = sys.now and sys.now() or os.clock()
has(A{ noun = "book", action = "export", format = "docx", chapters = "5" }, "1 chapter, 186000 words", "a long book too")
io.write(string.format("186,000 words in %.2f s\n", (sys.now and sys.now() or os.clock()) - t0))

-- ---- other people's readers, where the machine has them -----------------------------------------------------------------------------------------------
local function there(cmd) return os.execute("command -v " .. cmd .. " >/dev/null 2>&1") == true end
local q = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
if there("unzip") then
  for _, name in ipairs{ "salt-rust.epub", "two.docx" } do
    local dir = B .. "/unpacked-" .. name
    sys.mkdir_p(dir)
    ok(os.execute("unzip -qq " .. q(B .. "/build/" .. name) .. " -d " .. q(dir)) == true, "unzip unpacks " .. name)
    if there("xmllint") then
      ok(os.execute("find " .. q(dir) .. " -type f \\( -name '*.xml' -o -name '*.rels' -o -name '*.opf' -o -name '*.xhtml' \\) -print0"
        .. " | xargs -0 xmllint --nonet --noout") == true, "xmllint reads every part of " .. name)
    end
  end
end

io.write(string.format("story_export: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
