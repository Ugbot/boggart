-- story/export.lua -- a book as one file for other people: Word (.docx) or
-- EPUB 3 (docs/story-model.md, "Export").
--
--   book export format=epub|docx [chapters=1-5,7] [title=] [author=] [lang=] [to=]
--
-- What goes in is the manuscript and nothing else: the chapters the manifest
-- names, each in its preferred variant, as the reader sees them. Left out, and
-- said: working sections (`drop_sections`, and the headings every book has for
-- them), HTML comments and paragraph anchors, YAML headers, pictures, files the
-- manifest gives no chapter number. Plans, proposals and notes live elsewhere
-- in the book and are never read.
--
-- Both formats are zip files of XML parts. The parts are stored, not
-- compressed, which both formats allow and which needs no library. The same
-- book gives the same file, but for the date an EPUB has to carry.
local sb = require("story.book")
local md = require("story.markdown")
local M = {}

local function E(m) return "Error: " .. m end
local function plural(n, s) return n .. " " .. s .. (n == 1 and "" or "s") end
-- Between chapters: a long book is a second's work, and the loop has others.
local function breathe() if coroutine.isyieldable() then coroutine.yield() end end

-- ---- zip, stored entries only -------------------------------------------------------------------------------
local CRC = {}
for n = 0, 255 do
  local c = n
  for _ = 1, 8 do c = (c & 1 == 1) and (0xEDB88320 ~ (c >> 1)) or (c >> 1) end
  CRC[n] = c
end

function M.crc32(s)
  local c, byte, T = 0xFFFFFFFF, string.byte, CRC
  for i = 1, #s - 7, 8 do
    local a, b, d, e, f, g, h, k = byte(s, i, i + 7)
    c = T[(c ~ a) & 255] ~ (c >> 8); c = T[(c ~ b) & 255] ~ (c >> 8)
    c = T[(c ~ d) & 255] ~ (c >> 8); c = T[(c ~ e) & 255] ~ (c >> 8)
    c = T[(c ~ f) & 255] ~ (c >> 8); c = T[(c ~ g) & 255] ~ (c >> 8)
    c = T[(c ~ h) & 255] ~ (c >> 8); c = T[(c ~ k) & 255] ~ (c >> 8)
  end
  for i = #s - #s % 8 + 1, #s do c = T[(c ~ byte(s, i)) & 255] ~ (c >> 8) end
  return c ~ 0xFFFFFFFF
end

-- entries = { { name, data } } in the order they are written -> the file
function M.zip(entries)
  local out, dir, at = {}, {}, 0
  for _, e in ipairs(entries) do
    local name, data = e[1], e[2]
    -- version 2.0, no flags, stored, 1980-01-01 00:00
    local meta = string.pack("<I2I2I2I2I2I4I4I4I2I2", 20, 0, 0, 0, 0x21, M.crc32(data), #data, #data, #name, 0)
    out[#out + 1] = "PK\3\4" .. meta .. name
    out[#out + 1] = data
    dir[#dir + 1] = "PK\1\2" .. string.pack("<I2", 20) .. meta .. string.pack("<I2I2I2I4I4", 0, 0, 0, 0, at) .. name
    at = at + 30 + #name + #data
  end
  local d = table.concat(dir)
  out[#out + 1] = d .. "PK\5\6" .. string.pack("<I2I2I2I2I4I4I2", 0, 0, #entries, #entries, #d, at, 0)
  return table.concat(out)
end

-- ---- XML ----------------------------------------------------------------------------------------------------------
local ESC = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;" }
local function x(s) return (md.clean(s):gsub("[&<>\"']", ESC)) end
M.escape = x
local HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n'

-- ---- the book, read -------------------------------------------------------------------------------------------------
local function heading_of(line) return line:match("^ ? ? ?#+%s+(.-)%s*#*%s*$") end

-- The sections after a heading that is never manuscript, in any book: cut as
-- drop_sections are, but only on the whole heading, and never where the chapter
-- opens (it may well be called "Meta").
local function drop_meta(text)
  local names, seen, at = {}, false, 1
  for _, s in ipairs(require("story.style").META_SECTIONS) do names[s:lower()] = true end
  while at <= #text do
    local s, e, l = text:find("([^\n]*)\n?", at)
    local h = heading_of(l)
    if h and seen and names[(h:lower():gsub("%s*:$", ""))] then return text:sub(1, s - 1) end
    seen = seen or l:find("%S") ~= nil
    at = e + 1
  end
  return text
end

local function first_heading(text)
  for l in (text .. "\n"):gmatch("(.-)\n") do
    if heading_of(l) then return heading_of(l) end
  end
end

-- "1-5,7" -> { [n] = true } | nil, err
local function chapter_set(spec)
  if spec == nil or spec == "" then return nil end
  if type(spec) == "table" then spec = table.concat(spec, ",") end
  local set = {}
  for part in tostring(spec):gmatch("[^,%s]+") do
    local lo, hi = part:match("^(%d+)%-(%d+)$")
    lo = math.tointeger(tonumber(lo or part))
    hi = math.tointeger(tonumber(hi or part))
    if not lo or not hi or hi < lo or hi - lo > 10000 then return nil, "chapters= is a list like 1-5,7" end
    for n = lo, hi do set[n] = true end
  end
  return set
end

-- One chapter's file as blocks. -> { title, runs, blocks, notes, words }, and
-- what was left out of it is added to `said`
local function read_chapter(b, c, said)
  local raw = sb.read(b.root .. "/" .. c.path)
  if not raw then return nil, "cannot read " .. c.path end
  local text, open = md.strip(md.clean(raw))
  local where = "chapter " .. c.n .. ": "
  if open then said[#said + 1] = where .. "a comment is opened (<!--) and never closed; what follows it is in the export" end
  local defs
  text, defs = md.lift_notes(text)
  local body = drop_meta(sb.drop_sections(text, b.m.drop_sections))
  local cut = text:sub(#body + 1)
  if cut:find("%S") then
    said[#said + 1] = string.format("%sleft out from \"%s\" on (%s)", where, first_heading(cut) or "?", plural(sb.word_count(cut), "word"))
  end
  local env = { notes = {}, lost = {}, inline = {}, used = {} }
  for id in pairs(defs) do env.notes[id] = true end
  local blocks = md.blocks(body, env)
  local ch = { n = c.n, blocks = blocks, notes = {}, words = sb.word_count(body) }
  if blocks[1] and blocks[1].t == "h" then ch.runs = table.remove(blocks, 1).runs end
  ch.title = ch.runs and md.plain(ch.runs) or ""
  if ch.title == "" then
    local ok, row = pcall(function() return require("story.structure").chapter(b.name, c.n) end)
    ch.title = ok and row and row.title ~= "" and row.title
      or c.label and (c.label:sub(1, 1):upper() .. c.label:sub(2)) or ("Chapter " .. c.n)
    ch.runs = { { text = ch.title } }
  end
  for id, t in pairs(defs) do ch.notes[id] = md.blocks(t) end
  for k, t in ipairs(env.inline) do ch.notes["^" .. k] = md.blocks(t) end
  if env.images then said[#said + 1] = where .. plural(env.images, "picture") .. " left out" end
  if env.tags then said[#said + 1] = where .. plural(env.tags, "HTML tag") .. " kept as typed" end
  for _, id in ipairs(env.lost) do said[#said + 1] = where .. "footnote [^" .. id .. "] has no text" end
  for id in pairs(defs) do
    if not env.used[id] then said[#said + 1] = where .. "footnote [^" .. id .. "] is not called in the text: left out" end
  end
  return ch
end

-- -> { title, author, lang, chapters }, what to tell the author | nil, err
function M.gather(b, a)
  a = a or {}
  local said = {}
  local only, oe = chapter_set(a.chapters)
  if oe then return nil, oe end
  local list, unnumbered = sb.chapters(b)
  local doc = { chapters = {} }
  local function field(k) local v = md.clean(a[k] or b.m[k] or ""):gsub("%s+", " "); return v:find("%S") and v or nil end
  doc.title = field("title") or b.name
  doc.author = field("author")
  doc.lang = a.lang or b.m.language or "en"
  if not (type(doc.lang) == "string" and (doc.lang:find("^%a%a%a?$") or doc.lang:find("^%a%a%a?%-[%w%-]*%w$"))) or doc.lang:find("--", 1, true) then
    return nil, "the language is a tag like en, en-GB or pl (lang=, or \"language\" in the manifest)"
  end
  if not doc.author then said[#said + 1] = "no author: author=, or \"author\" in " .. sb.MANIFEST end
  local undone = 0
  for _, c in ipairs(list) do
    if not only or only[c.n] then
      breathe()
      local ch, e = read_chapter(b, c, said)
      if not ch then return nil, e end
      if #ch.blocks == 0 then said[#said + 1] = "chapter " .. c.n .. ": nothing to export, left out"
      else
        doc.chapters[#doc.chapters + 1] = ch
        if not c.done then undone = undone + 1 end
      end
    end
  end
  if #doc.chapters == 0 then return nil, "no chapter to export (story book check_layout shows what the manifest matches)" end
  if undone > 0 and #sb.as_list(b.m.manuscript.done) > 0 then
    said[#said + 1] = string.format("%d of %s not marked done", undone, plural(#doc.chapters, "chapter"))
  end
  if not only and #(unnumbered or {}) > 0 then
    said[#said + 1] = string.format("%s without a chapter number left out: %s%s", plural(#unnumbered, "file"),
      table.concat(unnumbered, ", ", 1, math.min(5, #unnumbered)), #unnumbered > 5 and ", ..." or "")
  end
  return doc, said
end

-- ---- EPUB ------------------------------------------------------------------------------------------------------------
local CSS = [[
body { margin: 0 5%; line-height: 1.5; }
h1 { text-align: center; margin: 3em 0 2em; page-break-before: always; }
h2, h3, h4, h5, h6 { margin: 2em 0 1em; }
p { margin: 0; text-indent: 1.5em; }
h1 + p, h2 + p, h3 + p, h4 + p, .break + p, blockquote p:first-child, p.first { text-indent: 0; }
p.break { text-align: center; text-indent: 0; margin: 1.5em 0; }
p.item { text-indent: -1.2em; margin-left: 2.4em; }
blockquote { margin: 1em 2em; }
pre { white-space: pre-wrap; margin: 1em 0; }
.titlepage { text-align: center; margin-top: 30%; }
.titlepage h1 { page-break-before: auto; margin: 0 0 1em; }
.titlepage p { text-indent: 0; }
aside { margin: 1em 0; font-size: 0.9em; }
aside p { text-indent: 0; }
a.ref { vertical-align: super; font-size: 0.75em; line-height: 0; }
]]

local function safe_href(h)
  return h and h:find("^[hH][tT][tT][pP][sS]?://[^%s]+$") and h or h and h:find("^[mM][aA][iI][lL][tT][oO]:[^%s]+$") and h or nil
end

-- note(id) -> the markup of a reference to it
local function html_runs(runs, note)
  local out = {}
  for _, r in ipairs(runs) do
    if r.br then out[#out + 1] = "<br/>"
    elseif r.note then out[#out + 1] = note and note(r.note) or ""
    else
      local t = x(r.text)
      if r.code then t = "<code>" .. t .. "</code>" end
      if r.s then t = "<del>" .. t .. "</del>" end
      if r.i then t = "<em>" .. t .. "</em>" end
      if r.b then t = "<strong>" .. t .. "</strong>" end
      local href = safe_href(r.href)
      -- a URL may hold only what a URL may hold
      if href then t = '<a href="' .. x((href:gsub("[^%w%-%._~:/%?#%[%]@!%$&'%(%)%*%+,;=%%]",
        function(ch) return string.format("%%%02X", ch:byte()) end))) .. '">' .. t .. "</a>" end
      out[#out + 1] = t
    end
  end
  return table.concat(out)
end

local function html_blocks(blocks, note, out)
  for _, bl in ipairs(blocks) do
    if bl.t == "p" then out[#out + 1] = "<p>" .. html_runs(bl.runs, note) .. "</p>"
    elseif bl.t == "item" then out[#out + 1] = '<p class="item">' .. html_runs(bl.runs, note) .. "</p>"
    elseif bl.t == "h" then
      local l = math.max(2, bl.level)
      out[#out + 1] = string.format("<h%d>%s</h%d>", l, html_runs(bl.runs, note), l)
    elseif bl.t == "break" then out[#out + 1] = '<p class="break">* * *</p>'
    elseif bl.t == "quote" then
      if #bl.blocks > 0 then
        out[#out + 1] = "<blockquote>"
        html_blocks(bl.blocks, note, out)
        out[#out + 1] = "</blockquote>"
      end
    elseif bl.t == "pre" then out[#out + 1] = "<pre>" .. x(table.concat(bl.lines, "\n")) .. "</pre>" end
  end
end

local function page(lang, title, body)
  return HEAD .. '<!DOCTYPE html>\n<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="'
    .. x(lang) .. '" xml:lang="' .. x(lang) .. '">\n<head>\n<title>' .. x(title)
    .. '</title>\n<link rel="stylesheet" type="text/css" href="style.css"/>\n</head>\n<body>\n' .. body .. "\n</body>\n</html>\n"
end

-- An id that stays the same from one export of a book to the next, so a reading
-- app sees a new edition of the same book.
local function book_uuid(doc)
  local h = require("workflow").hash("boggart story\n" .. doc.title .. "\n" .. (doc.author or ""))
  return string.format("%s-%s-5%s-%x%s-%s", h:sub(1, 8), h:sub(9, 12), h:sub(14, 16), 8 | (tonumber(h:sub(17, 17), 16) & 3),
    h:sub(18, 20), h:sub(21, 32))
end

-- -> { { name, data } }
function M.epub_parts(doc, now)
  local items, spine, nav, pages = {}, {}, {}, {}
  for k, ch in ipairs(doc.chapters) do
    breathe()
    local file = string.format("ch%03d.xhtml", k)
    local asides, order, refs = {}, {}, {}
    local function note(id)
      if not order[id] then asides[#asides + 1] = id; order[id] = #asides; refs[id] = 0 end
      refs[id] = refs[id] + 1
      return string.format('<a class="ref" epub:type="noteref" role="doc-noteref" href="#n%d" id="r%d%s">%d</a>', order[id],
        order[id], refs[id] > 1 and ("-" .. refs[id]) or "", order[id])
    end
    local out = { '<section epub:type="chapter" role="doc-chapter">', "<h1>" .. html_runs(ch.runs, note) .. "</h1>" }
    html_blocks(ch.blocks, note, out)
    for n, id in ipairs(asides) do
      out[#out + 1] = string.format('<aside epub:type="footnote" role="doc-footnote" id="n%d">', n)
      local inner = {}
      html_blocks(ch.notes[id], nil, inner)
      -- the number, a link back to where the note is called, goes in front
      local back = string.format('<a href="#r%d">%d</a> ', n, n)
      if inner[1] and inner[1]:find("^<p>") then inner[1] = "<p>" .. back .. inner[1]:sub(4) else table.insert(inner, 1, "<p>" .. back .. "</p>") end
      out[#out + 1] = table.concat(inner, "\n")
      out[#out + 1] = "</aside>"
    end
    out[#out + 1] = "</section>"
    pages[#pages + 1] = { "OEBPS/" .. file, page(doc.lang, ch.title, table.concat(out, "\n")) }
    items[#items + 1] = string.format('<item id="c%d" href="%s" media-type="application/xhtml+xml"/>', k, file)
    spine[#spine + 1] = string.format('<itemref idref="c%d"/>', k)
    nav[#nav + 1] = string.format('<li><a href="%s">%s</a></li>', file, x(ch.title))
  end
  local front = '<section epub:type="titlepage" class="titlepage">\n<h1>' .. x(doc.title) .. "</h1>\n"
    .. (doc.author and ("<p>" .. x(doc.author) .. "</p>\n") or "") .. "</section>"
  local opf = HEAD .. '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id" xml:lang="' .. x(doc.lang) .. '">\n'
    .. '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n<dc:identifier id="id">urn:uuid:' .. book_uuid(doc)
    .. "</dc:identifier>\n<dc:title>" .. x(doc.title) .. "</dc:title>\n<dc:language>" .. x(doc.lang) .. "</dc:language>\n"
    .. (doc.author and ("<dc:creator>" .. x(doc.author) .. "</dc:creator>\n") or "")
    .. '<meta property="dcterms:modified">' .. os.date("!%Y-%m-%dT%H:%M:%SZ", now) .. "</meta>\n</metadata>\n<manifest>\n"
    .. '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\n'
    .. '<item id="css" href="style.css" media-type="text/css"/>\n'
    .. '<item id="title" href="title.xhtml" media-type="application/xhtml+xml"/>\n' .. table.concat(items, "\n")
    .. '\n</manifest>\n<spine>\n<itemref idref="title"/>\n<itemref idref="nav"/>\n' .. table.concat(spine, "\n") .. "\n</spine>\n</package>\n"
  local parts = {
    -- first, and stored: how a reader knows the file for what it is
    { "mimetype", "application/epub+zip" },
    { "META-INF/container.xml", HEAD .. '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
      .. '<rootfiles>\n<rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>\n</rootfiles>\n</container>\n' },
    { "OEBPS/content.opf", opf },
    { "OEBPS/nav.xhtml", page(doc.lang, doc.title, '<nav epub:type="toc" role="doc-toc" id="toc">\n<h1>' .. x(doc.title) .. "</h1>\n<ol>\n"
      .. table.concat(nav, "\n") .. "\n</ol>\n</nav>") },
    { "OEBPS/style.css", CSS },
    { "OEBPS/title.xhtml", page(doc.lang, doc.title, front) },
  }
  for _, p in ipairs(pages) do parts[#parts + 1] = p end
  return parts
end

-- ---- Word ---------------------------------------------------------------------------------------------------------------
local W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'

local function style(id, name, base, ppr, rpr, nxt)
  return '<w:style w:type="paragraph" w:styleId="' .. id .. '"><w:name w:val="' .. name .. '"/>'
    .. (base and ('<w:basedOn w:val="' .. base .. '"/>') or "") .. (nxt and ('<w:next w:val="' .. nxt .. '"/>') or "") .. "<w:qFormat/>"
    .. (ppr and ("<w:pPr>" .. ppr .. "</w:pPr>") or "") .. (rpr and ("<w:rPr>" .. rpr .. "</w:rPr>") or "") .. "</w:style>"
end

local function styles_xml(doc)
  local out = { HEAD .. "<w:styles " .. W .. '><w:docDefaults><w:rPrDefault><w:rPr>'
    .. '<w:rFonts w:ascii="Times New Roman" w:hAnsi="Times New Roman" w:eastAsia="Times New Roman" w:cs="Times New Roman"/>'
    .. '<w:sz w:val="24"/><w:szCs w:val="24"/><w:lang w:val="' .. x(doc.lang) .. '"/></w:rPr></w:rPrDefault>'
    .. "<w:pPrDefault/></w:docDefaults>",
    '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>',
    '<w:style w:type="character" w:default="1" w:styleId="DefaultParagraphFont"><w:name w:val="Default Paragraph Font"/></w:style>',
    style("BodyText", "Body Text", "Normal", '<w:spacing w:line="360" w:lineRule="auto"/><w:ind w:firstLine="425"/>'),
    style("FirstParagraph", "First Paragraph", "BodyText", '<w:ind w:firstLine="0"/>', nil, "BodyText"),
    style("Title", "Title", "Normal", '<w:spacing w:before="4800" w:after="480"/><w:jc w:val="center"/>', '<w:sz w:val="52"/><w:szCs w:val="52"/>'),
    style("Author", "Author", "Normal", '<w:jc w:val="center"/>', '<w:sz w:val="28"/><w:szCs w:val="28"/>'),
    style("SceneBreak", "Scene Break", "Normal", '<w:spacing w:before="240" w:after="240"/><w:jc w:val="center"/>', nil, "FirstParagraph"),
    style("Quote", "Quote", "Normal", '<w:spacing w:after="120" w:line="300" w:lineRule="auto"/><w:ind w:left="720" w:right="720"/>'),
    style("ListParagraph", "List Paragraph", "Normal", '<w:spacing w:line="360" w:lineRule="auto"/><w:ind w:left="720" w:hanging="360"/>'),
    style("Preformatted", "Preformatted", "Normal", '<w:spacing w:after="120"/>',
      '<w:rFonts w:ascii="Courier New" w:hAnsi="Courier New" w:cs="Courier New"/><w:sz w:val="20"/><w:szCs w:val="20"/>'),
    style("FootnoteText", "footnote text", "Normal", nil, '<w:sz w:val="20"/><w:szCs w:val="20"/>'),
    '<w:style w:type="character" w:styleId="FootnoteReference"><w:name w:val="footnote reference"/><w:rPr><w:vertAlign w:val="superscript"/></w:rPr></w:style>',
  }
  for l = 1, 6 do
    out[#out + 1] = style("Heading" .. l, "heading " .. l, "Normal",
      "<w:keepNext/>" .. (l == 1 and "<w:pageBreakBefore/>" or "")
        .. (l == 1 and '<w:spacing w:before="1200" w:after="600"/><w:jc w:val="center"/>' or '<w:spacing w:before="360" w:after="180"/>')
        .. '<w:outlineLvl w:val="' .. (l - 1) .. '"/>',
      "<w:b/><w:bCs/>" .. (l == 1 and '<w:sz w:val="32"/><w:szCs w:val="32"/>' or ""), "FirstParagraph")
  end
  out[#out + 1] = "</w:styles>"
  return table.concat(out, "\n")
end

local function word_text(t) return '<w:t xml:space="preserve">' .. x(t) .. "</w:t>" end

local function word_runs(runs, note)
  local out = {}
  for _, r in ipairs(runs) do
    if r.note then out[#out + 1] = note and note(r.note) or ""
    elseif r.br then out[#out + 1] = "<w:r><w:br/></w:r>"
    else
      -- in the order the schema has them
      local pr = (r.code and '<w:rFonts w:ascii="Courier New" w:hAnsi="Courier New" w:cs="Courier New"/>' or "")
        .. (r.b and "<w:b/><w:bCs/>" or "") .. (r.i and "<w:i/><w:iCs/>" or "") .. (r.s and "<w:strike/>" or "")
      out[#out + 1] = "<w:r>" .. (pr ~= "" and ("<w:rPr>" .. pr .. "</w:rPr>") or "")
        .. word_text((r.text:gsub("\t", " "))) .. "</w:r>"
    end
  end
  return table.concat(out)
end

local function para(st, inner) return '<w:p><w:pPr><w:pStyle w:val="' .. st .. '"/></w:pPr>' .. inner .. "</w:p>" end

-- within: the style of the plain paragraphs (a quote's, a footnote's)
local function word_blocks(blocks, note, out, within)
  local first = true
  for _, bl in ipairs(blocks) do
    local was = first
    first = false
    if bl.t == "p" then out[#out + 1] = para(within or (was and "FirstParagraph" or "BodyText"), word_runs(bl.runs, note))
    elseif bl.t == "item" then out[#out + 1] = para("ListParagraph", word_runs(bl.runs, note))
    elseif bl.t == "h" then out[#out + 1] = para("Heading" .. math.max(2, bl.level), word_runs(bl.runs, note)); first = true
    elseif bl.t == "break" then out[#out + 1] = para("SceneBreak", "<w:r>" .. word_text("* * *") .. "</w:r>"); first = true
    elseif bl.t == "quote" then word_blocks(bl.blocks, note, out, "Quote")
    elseif bl.t == "pre" then
      local ls = {}
      for _, l in ipairs(bl.lines) do ls[#ls + 1] = word_text((l:gsub("\t", "    "))) end
      out[#out + 1] = para("Preformatted", "<w:r>" .. table.concat(ls, "<w:br/>") .. "</w:r>")
    end
  end
end

function M.docx_parts(doc)
  local out, notes = {}, {}
  out[#out + 1] = para("Title", "<w:r>" .. word_text(doc.title) .. "</w:r>")
  if doc.author then out[#out + 1] = para("Author", "<w:r>" .. word_text(doc.author) .. "</w:r>") end
  for _, ch in ipairs(doc.chapters) do
    breathe()
    -- Word wants a note of its own for every reference
    local function note(id)
      local n, body = #notes + 1, {}
      word_blocks(ch.notes[id], nil, body, "FootnoteText")
      if not body[1] then body[1] = para("FootnoteText", "") end
      body[1] = body[1]:gsub("</w:pPr>", function(s)
        return s .. '<w:r><w:rPr><w:rStyle w:val="FootnoteReference"/></w:rPr><w:footnoteRef/></w:r><w:r>' .. word_text(" ") .. "</w:r>"
      end, 1)
      notes[n] = '<w:footnote w:id="' .. n .. '">' .. table.concat(body) .. "</w:footnote>"
      return '<w:r><w:rPr><w:rStyle w:val="FootnoteReference"/></w:rPr><w:footnoteReference w:id="' .. n .. '"/></w:r>'
    end
    out[#out + 1] = para("Heading1", word_runs(ch.runs, note))
    word_blocks(ch.blocks, note, out)
  end
  local P = "application/vnd.openxmlformats-officedocument.wordprocessingml."
  local R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
  local function rels(list)
    local r = {}
    for k, v in ipairs(list) do r[k] = string.format('<Relationship Id="rId%d" Type="%s" Target="%s"/>', k, v[1], v[2]) end
    return HEAD .. '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' .. table.concat(r) .. "</Relationships>"
  end
  return {
    { "[Content_Types].xml", HEAD .. '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      .. '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>'
      .. '<Override PartName="/word/document.xml" ContentType="' .. P .. 'document.main+xml"/>'
      .. '<Override PartName="/word/styles.xml" ContentType="' .. P .. 'styles+xml"/>'
      .. '<Override PartName="/word/settings.xml" ContentType="' .. P .. 'settings+xml"/>'
      .. '<Override PartName="/word/footnotes.xml" ContentType="' .. P .. 'footnotes+xml"/>'
      .. '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/></Types>' },
    { "_rels/.rels", rels{ { R .. "officeDocument", "word/document.xml" },
      { "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties", "docProps/core.xml" } } },
    { "docProps/core.xml", HEAD .. '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
      .. 'xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>' .. x(doc.title) .. "</dc:title>"
      .. (doc.author and ("<dc:creator>" .. x(doc.author) .. "</dc:creator>") or "") .. "<dc:language>" .. x(doc.lang) .. "</dc:language></cp:coreProperties>" },
    { "word/document.xml", HEAD .. "<w:document " .. W .. "><w:body>\n" .. table.concat(out, "\n")
      .. '\n<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="708" '
      .. 'w:footer="708" w:gutter="0"/></w:sectPr></w:body></w:document>' },
    { "word/_rels/document.xml.rels", rels{ { R .. "styles", "styles.xml" }, { R .. "settings", "settings.xml" }, { R .. "footnotes", "footnotes.xml" } } },
    { "word/styles.xml", styles_xml(doc) },
    { "word/settings.xml", HEAD .. "<w:settings " .. W .. '><w:footnotePr><w:footnote w:id="-1"/><w:footnote w:id="0"/></w:footnotePr></w:settings>' },
    { "word/footnotes.xml", HEAD .. "<w:footnotes " .. W .. '><w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:separator/></w:r></w:p></w:footnote>'
      .. '<w:footnote w:type="continuationSeparator" w:id="0"><w:p><w:r><w:continuationSeparator/></w:r></w:p></w:footnote>' .. table.concat(notes) .. "</w:footnotes>" },
  }
end

-- ---- the noun's action ----------------------------------------------------------------------------------------------------
M.FORMATS = { epub = M.epub_parts, docx = M.docx_parts }
M.DIR = "build"     -- in the book; not indexed, as sb.SKIP_DIRS has it

local function file_name(title)
  local s = title:lower():gsub("[^%w\128-\255]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if #s > 80 then s = s:sub(1, (utf8.offset(s, 0, 81) or 81) - 1) end
  return s ~= "" and s or "book"
end

-- to= is the author's: anywhere, but never over a file that is no zip. The
-- model's export goes to its own place in the book. -> path | nil, err
local function target(b, a, doc, fmt)
  local name = file_name(doc.title) .. "." .. fmt
  if a.to == nil or a.to == "" then
    if not sys.stat(b.root .. "/" .. M.DIR) then sys.mkdir_p(b.root .. "/" .. M.DIR) end
    return b.root .. "/" .. M.DIR .. "/" .. name
  end
  if not a._author then return nil, "only the author says where the file goes (to=); without it the export is written to " .. M.DIR .. "/" .. name end
  local to = tostring(a.to)
  if to:sub(1, 2) == "~/" then to = sys.home() .. to:sub(2) elseif to:sub(1, 1) ~= "/" then to = b.root .. "/" .. to end
  if sys.stat(to) == "dir" then to = to:gsub("/+$", "") .. "/" .. name end
  local dir = to:match("^(.*)/[^/]*$")
  if sys.stat(dir ~= "" and dir or "/") ~= "dir" then return nil, "no directory " .. dir end
  if sys.stat(to) and (sb.read(to) or ""):sub(1, 2) ~= "PK" and a.force ~= true then
    return nil, to .. " is there already and is not an export (force=true writes over it)"
  end
  return to
end

function M.export(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  local fmt = tostring(a.format or ""):lower():gsub("^%.", "")
  if fmt == "" and type(a.to) == "string" then fmt = (a.to:match("%.(%w+)$") or ""):lower() end
  if fmt == "word" then fmt = "docx" end
  if not M.FORMATS[fmt] then return E("format= is epub or docx") end
  local doc, said = M.gather(b, a)
  if not doc then return E(said) end
  local path, pe = target(b, a, doc, fmt)
  if not path then return E(pe) end
  local data = M.zip(M.FORMATS[fmt](doc, os.time()))
  local tmp = path .. ".tmp"
  local f, fe = io.open(tmp, "wb")
  if not f then return E(tostring(fe)) end
  local ok, we = f:write(data)
  ok = f:close() and ok
  if ok then ok, we = os.rename(tmp, path) end
  if not ok then return E("could not write " .. path .. ": " .. tostring(we)) end
  local words = 0
  for _, ch in ipairs(doc.chapters) do words = words + ch.words end
  local out = { string.format("Wrote %s: \"%s\"%s, %s, %d words, %d KB.", path, doc.title, doc.author and (" by " .. doc.author) or "",
    plural(#doc.chapters, "chapter"), words, math.ceil(#data / 1024)) }
  for _, l in ipairs(said) do out[#out + 1] = "  " .. l end
  return table.concat(out, "\n")
end

M.DESCRIPTION = "book export format=epub|docx [chapters=1-5,7] [title=] [author=] [lang=] writes the manuscript as an EPUB or a "
  .. "Word file to the book's build/ (working sections, comments and notes left out, and said; to= another place is the author's)."
M.PROPS = {
  format = { type = "string", description = "book export: epub|docx" },
  chapters = { type = "string", description = "book export: which chapters, e.g. 1-5,7 (default all)" },
  author = { type = "string", description = "book export: the author's name (default the manifest's)" },
  lang = { type = "string", description = "book export: language tag (default the manifest's \"language\", else en)" },
}

return M
