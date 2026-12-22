-- BSTUD-99: a Markdown-aware composer and maths in replies.
--   * composermd.runs colours markup without moving a byte: every byte of the
--     draft is in exactly one run, in order;
--   * the drawn composer rows carry those kinds (bold, code, heading, math...),
--     a wrapped line keeps its runs across rows, an open fence colours the
--     lines after it as code;
--   * a reply's inline $..$ and display $$..$$ maths draw as Unicode, the
--     delimiters gone; "$5 and $10" stays prose.
local ok,err=xpcall(function()
  local core=require 'core'; local AgentView=require 'core.agentview'
  local md=require 'core.composermd'
  local view=AgentView();view.entries={};view.edit_mode='insert'
  core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end

  -- runs cover each line exactly
  local lines={'# Title','Some **bold**, `code`, *it* and $x^2$','- item [link](http://x)','```lua','local x = 1','```','> quoted','costs $5 and $10'}
  local runs=md.runs(lines)
  for i,l in ipairs(lines)do
    local pos=1
    for _,r in ipairs(runs[i])do assert(r.from==pos,'runs are contiguous on line '..i);pos=r.to+1 end
    assert(pos==#l+1,'runs cover line '..i)
  end
  local function kinds_of(i)
    local out={}
    for _,r in ipairs(runs[i])do out[#out+1]=r.kind..'='..lines[i]:sub(r.from,r.to) end
    return table.concat(out,' ')
  end
  assert(kinds_of(1)=='marker=# heading= Title','heading: '..kinds_of(1))
  local k2=kinds_of(2)
  for _,want in ipairs{'bold=bold','code=code','italic=it','math=$x^2$','marker=**','marker=`'}do
    assert(k2:find(want,1,true),'line 2 has '..want..': '..k2)
  end
  assert(kinds_of(3):find('list=- ',1,true) and kinds_of(3):find('link=link',1,true),'list and link: '..kinds_of(3))
  assert(kinds_of(5)=='code=local x = 1','inside a fence is code: '..kinds_of(5))
  assert(kinds_of(7):find('quote=quoted',1,true),'quote: '..kinds_of(7))
  assert(kinds_of(8)=='text=costs $5 and $10','dollar amounts are text: '..kinds_of(8))

  -- the drawn composer
  view:set_input('**bold** and `code`\n```\nstill code\n# not a heading inside a fence')
  frame()
  local drawn={}
  for _,r in ipairs(view.composer_rows)do
    local ks={};for _,k in ipairs(r.kinds or {})do ks[#ks+1]=k.kind..'='..k.text end
    drawn[#drawn+1]=table.concat(ks,' ')
  end
  assert(drawn[1]:find('bold=bold',1,true) and drawn[1]:find('code=code',1,true),'row 1 coloured: '..drawn[1])
  assert(drawn[3]=='code=still code','an open fence colours the next line: '..tostring(drawn[3]))
  assert(drawn[4]:find('^code='),'still code, not a heading: '..tostring(drawn[4]))
  -- the drawn text is the typed text, byte for byte
  for i,r in ipairs(view.composer_rows)do
    local t={};for _,k in ipairs(r.kinds or {})do t[#t+1]=k.text end
    assert(table.concat(t)==r.line,'row '..i..' draws its own bytes')
  end
  -- a long line wraps and keeps its colours on every row
  view:set_input(string.rep('word ',40)..'**late bold**')
  frame()
  assert(#view.composer_rows>1,'the line wraps')
  local last=view.composer_rows[#view.composer_rows]
  local lk={};for _,k in ipairs(last.kinds or {})do lk[#lk+1]=k.kind end
  assert(table.concat(lk,','):find('bold',1,true),'the bold on the wrapped row: '..table.concat(lk,','))
  view:set_input('')

  -- maths in a reply
  local e=view:push('assistant','The area is $\\pi r^2$, costs $5 and $10.\n$$\n\\frac{a+b}{2}\n$$\nand \\(\\alpha \\leq \\beta\\).')
  frame()
  local text=table.concat(view:entry_row_texts(e,80),'\n')
  assert(text:find('π r²',1,true),'inline maths rendered: '..text)
  assert(text:find('$5 and $10',1,true),'dollar amounts left alone: '..text)
  assert(text:find('(a+b)/2',1,true),'display maths rendered: '..text)
  assert(not text:find('$$',1,true) and not text:find('\\frac',1,true),'delimiters and commands gone: '..text)
  assert(text:find('α ≤ β',1,true),'\\(..\\) rendered: '..text)
  -- streaming: an open display block lays out, then closes, without stale rows
  local s=view:push('assistant','x\n$$\n')
  view:layout(s,80);s.text=s.text..'a^2\n';view:layout(s,80);s.text=s.text..'$$\nafter $y$\n'
  local st=table.concat(view:entry_row_texts(s,80),'\n')
  assert(st:find('a²',1,true) and st:find('after y',1,true) and not st:find('$$',1,true),'streamed maths: '..st)

  print('Studio composer markdown: runs cover every byte, drawn rows coloured, fences carry, maths in replies')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
