-- Reading a terminal pane's grid as text (BMUX-26): what a selection covers,
-- the words and URLs under the pointer, and where a search match sits in its
-- row. Rows come from TerminalView:visible_row, so a local pane and a remote
-- one (its attached tail) read the same way. Lines are numbered as the view
-- draws them: 1 is the oldest history row, history+rows the last screen row.
local M={}

-- A wide glyph's trailing cell has width 0 and no text of its own; a blank
-- cell may carry '' rather than a space. Either way a column maps to exactly
-- one piece of the row's string, so byte offsets can be turned back into cells.
local function cell_text(cell)
  if not cell or cell.width==0 then return '' end
  local text=cell.text
  if not text or text=='' then return ' ' end
  return text
end
M.cell_text=cell_text

-- line_string(row) -> text, starts: starts[col] is the 1-based byte offset
-- of that column's text, starts[#cells+1] one past the end.
function M.line_string(row)
  local parts,starts,at={},{},1
  for col,cell in ipairs(row and row.cells or {})do
    starts[col]=at;local text=cell_text(cell);parts[#parts+1]=text;at=at+#text
  end
  starts[#starts+1]=at
  return table.concat(parts),starts
end

-- The column whose text holds byte `offset`.
local function column_at(starts,offset)
  for col=#starts-1,1,-1 do if starts[col]<=offset then return col end end
  return 1
end

local function is_word(text)
  return text~='' and text~=' ' and not text:find('^[%s%(%)%[%]{}<>"\'`,;|]$')
end

-- word_bounds(row, col) -> first, last: the run of word cells around col.
-- Separators match what a shell user expects to double-click: paths, URLs
-- and flags stay whole; brackets, quotes and commas split.
function M.word_bounds(row,col)
  local cells=row and row.cells or {}
  if not cells[col] or not is_word(cell_text(cells[col]))then
    -- the trailing half of a wide glyph belongs to the cell before it
    if cells[col] and cells[col].width==0 and col>1 then col=col-1 else return col,col end
  end
  local first,last=col,col
  while first>1 and (cells[first-1].width==0 or is_word(cell_text(cells[first-1])))do first=first-1 end
  while last<#cells and (cells[last+1].width==0 or is_word(cell_text(cells[last+1])))do last=last+1 end
  return first,last
end

-- range(view, sel) -> l1, c1, l2, c2, rect: ordered, inclusive, with word and
-- line modes widened to whole words and lines.
function M.range(view,sel)
  local a,h=sel.anchor,sel.head
  if h.line<a.line or (h.line==a.line and h.col<a.col)then a,h=h,a end
  local l1,c1,l2,c2=a.line,a.col,h.line,h.col
  if sel.rect then
    return l1,math.min(c1,c2),l2,math.max(c1,c2),true
  end
  if sel.mode=='word' then
    c1=(M.word_bounds(view:visible_row(l1),c1))
    local _,last=M.word_bounds(view:visible_row(l2),c2);c2=last
  elseif sel.mode=='line' then
    c1,c2=1,math.max(1,view.cols)
  end
  return l1,c1,l2,c2,false
end

-- The columns line l contributes to a selection, or nil.
function M.span(l1,c1,l2,c2,rect,line,cols)
  if line<l1 or line>l2 then return nil end
  if rect then return c1,c2 end
  local first=line==l1 and c1 or 1
  local last=line==l2 and c2 or cols
  if last<first then return nil end
  return first,last
end

-- text(view, sel): the selection as the user means it. Trailing blanks on
-- each line go (they are padding, not output); a soft-wrapped row joins the
-- next without a newline so a long command copies back as one line. A
-- rectangle is always line-per-row.
function M.text(view,sel)
  local l1,c1,l2,c2,rect=M.range(view,sel)
  local out={}
  for line=l1,l2 do
    local row=view:visible_row(line)
    local cells=row and row.cells or {}
    local first,last=M.span(l1,c1,l2,c2,rect,line,#cells)
    local parts={}
    if first then for col=first,math.min(last,#cells)do parts[#parts+1]=cell_text(cells[col])end end
    local text=table.concat(parts)
    local joins=not rect and line<l2 and row and row.wrapped and last and last>=#cells
    if not joins then text=text:gsub(' +$','') end
    out[#out+1]=text
    if line<l2 and not joins then out[#out+1]='\n' end
  end
  return table.concat(out)
end

-- Schemes a click may hand to the OS. file: is left out on purpose: output
-- from any program in the pane would otherwise get to open local files and
-- applications with a single click.
M.SCHEMES={http=true,https=true,mailto=true,ftp=true}

local function plain_url(text,col_byte)
  -- every scheme://... or mailto:... run in the line; the one under the click
  local at=1
  while true do
    local s,e=text:find('%a[%w+.%-]*://[^%s<>"\'`]+',at)
    local m_s,m_e=text:find('mailto:[^%s<>"\'`]+',at)
    if m_s and (not s or m_s<s)then s,e=m_s,m_e end
    if not s then return nil end
    -- sentence punctuation and a closing bracket that opened before the URL
    -- are not part of it
    local url=text:sub(s,e)
    while url:find('[%.,;:!%?%)%]\'"]$')do
      local last=url:sub(-1)
      if last==')' and select(2,url:gsub('%(',''))>=select(2,url:gsub('%)',''))then break end
      if last==']' and select(2,url:gsub('%[',''))>=select(2,url:gsub('%]',''))then break end
      url=url:sub(1,-2)
    end
    e=s+#url-1
    if col_byte>=s and col_byte<=e then return url end
    at=e+1
  end
end

-- url_at(row, col) -> url, explicit: an OSC 8 hyperlink on the cell wins;
-- otherwise a URL written in plain text that covers the column.
function M.url_at(row,col)
  local cells=row and row.cells
  local cell=cells and cells[col]
  if not cell then return nil end
  if cell.link and cell.link.uri and cell.link.uri~='' then return cell.link.uri,true end
  local text,starts=M.line_string(row)
  return plain_url(text,starts[col]),false
end

function M.safe_url(url)
  if type(url)~='string' or #url==0 or #url>4096 then return nil end
  if url:find('[%z\1-\32\127]')then return nil end
  local scheme=url:match('^(%a[%w+.%-]*):')
  if not scheme or not M.SCHEMES[scheme:lower()]then return nil end
  return url
end

-- find_in_row(row, needle) -> first, last: the first ASCII case-insensitive
-- occurrence, in columns. The same rule as the C grid's find, so a line it
-- reports always yields a span here.
function M.find_in_row(row,needle)
  local text,starts=M.line_string(row)
  local s,e=text:lower():find(needle:lower(),1,true)
  if not s then return nil end
  return column_at(starts,s),column_at(starts,e)
end

return M
