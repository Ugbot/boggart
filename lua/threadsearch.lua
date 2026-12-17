-- threadsearch.lua -- find threads by what they are about (BMUX-210).
--
-- One query language for every surface: GET /threads?q=, `boggart thread list
-- --q`, and the cTUI Threads home's / filter all hand the query to the route,
-- so they answer with the same ids.
--
--   q = 'parser "fix the lexer" #42'
--
-- The query is split into terms: a "double-quoted phrase" is one term, every
-- other run of non-space characters is one. A thread matches when EVERY term
-- matches at least one of:
--
--   title     case-insensitive substring of the thread's title
--   branch    case-insensitive substring of its branch name
--   PR        `42` or `#42` names a pull request linked to the thread
--             (meta.prs, meta.pr_status, meta.pr_source)
--   messages  the text of its conversation, through the store's FTS5 index
--             (sessions_fts, kept current on every save): a phrase matches
--             its words adjacent and in order; a bare word also matches as
--             a prefix ("pars" finds "parser")
--
-- The FTS expression is always one double-quoted FTS5 string (an embedded
-- quote doubled) bound as a parameter, so nothing a person types is read as
-- an FTS operator or as SQL.
local M = {}

M.Q_MAX = 512     -- bytes in a query
M.TERMS_MAX = 16  -- terms in a query

local function lower(s) return tostring(s or ""):lower() end

-- parse(q) -> {{text, phrase}} | nil, why
function M.parse(q)
  if type(q) ~= "string" then return nil, "the query must be a string" end
  if #q > M.Q_MAX then return nil, "the query is longer than " .. M.Q_MAX .. " bytes" end
  local terms = {}
  local rest = q:gsub('"([^"]*)"', function(p)
    p = p:match("^%s*(.-)%s*$")
    if p ~= "" then terms[#terms + 1] = { text = p, phrase = true } end
    return " "
  end)
  -- an unpaired quote is not a phrase: it is dropped
  rest = rest:gsub('"', " ")
  for w in rest:gmatch("%S+") do terms[#terms + 1] = { text = w, phrase = false } end
  if #terms > M.TERMS_MAX then return nil, "the query has more than " .. M.TERMS_MAX .. " terms" end
  return terms
end

-- The pull request numbers linked to a thread row.
function M.pr_numbers(row)
  local out = {}
  local meta = type(row) == "table" and type(row.meta) == "table" and row.meta or {}
  local function add(p)
    if type(p) ~= "table" then return end
    local n = math.tointeger(tonumber(p.number))
    if not n and type(p.url) == "string" then n = math.tointeger(tonumber(p.url:match("/pull/(%d+)"))) end
    if n then out[n] = true end
  end
  if type(meta.prs) == "table" then for _, p in ipairs(meta.prs) do add(p) end end
  add(meta.pr_status); add(meta.pr_source)
  return out
end

-- The FTS5 MATCH expression for one term: a single string token, so the
-- tokenizer reads it as a phrase and no operator inside it is live.
function M.fts_expr(term)
  local s = '"' .. term.text:gsub('"', '""') .. '"'
  if not term.phrase and term.text:find("[%w\128-\255]$") then s = s .. "*" end
  return s
end

-- session ids whose transcript matches the term (a set)
local function fts_sessions(term)
  local db = bog.db
  if not db then return {} end
  local okq, rows = pcall(db.query, db, "SELECT rowid AS id FROM sessions_fts WHERE sessions_fts MATCH ?",
    { M.fts_expr(term) })
  local out = {}
  if okq and type(rows) == "table" then
    for _, r in ipairs(rows) do out[math.tointeger(r.id) or r.id] = true end
  end
  return out
end

local function term_hits_row(term, row, prs)
  local t = lower(term.text)
  if lower(row.title):find(t, 1, true) or lower(row.branch):find(t, 1, true) then return true end
  if not term.phrase then
    local n = math.tointeger(tonumber(term.text:match("^#?(%d+)$")))
    if n and prs[n] then return true end
  end
  return false
end

-- filter(rows, q) -> the rows that match, in their order | nil, why.
-- An empty or blank query keeps every row.
function M.filter(rows, q)
  local terms, why = M.parse(q or "")
  if not terms then return nil, why end
  if #terms == 0 then return rows end
  local by_term = {}
  for i, term in ipairs(terms) do by_term[i] = fts_sessions(term) end
  local out = {}
  for _, row in ipairs(rows) do
    local prs = M.pr_numbers(row)
    local sid = math.tointeger(row.session_id) or row.session_id
    local all = true
    for i, term in ipairs(terms) do
      if not (term_hits_row(term, row, prs) or (sid ~= nil and by_term[i][sid])) then all = false; break end
    end
    if all then out[#out + 1] = row end
  end
  return out
end

-- ids(rows, q) -> a set of the matching ids | nil, why
function M.ids(rows, q)
  local hit, why = M.filter(rows, q)
  if not hit then return nil, why end
  local set = {}
  for _, r in ipairs(hit) do set[r.id] = true end
  return set
end

return M
