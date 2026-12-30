local t=bog.test
t.it("gives a cluster to the part its first byte is in", function()
  local cases={'éX','👩‍💻X','🇬🇧X','❤️X','⌚︎X'}
  for _,text in ipairs(cases)do
    local cluster=sys.cell_first(text);assert(cluster==text:sub(1,-2))
    for cut=1,#cluster do
      local parts=sys.cell_partition(text,{cut,#text})
      assert(#parts==2 and parts[1][1]==1 and parts[1][2]==cluster and parts[2][1]==2 and parts[2][2]=='X')
    end
  end
end)
t.it("cuts an over-long cluster nowhere", function()
  local text='e'..('́'):rep(100)..'X';local cluster=sys.cell_first(text)
  assert(cluster==text:sub(1,-2) and sys.cell_width(cluster)==1)
  local spans=sys.cell_partition(text,{1,#text});assert(spans[1][2]==cluster and spans[2][2]=='X')
end)
t.it("takes empty, ignored and malformed bytes as they are", function()
  assert(sys.cell_partition('X',{0,1,1})[1][1]==2)
  assert(#sys.cell_partition('',{})==0 and sys.cell_first('')=='')
  assert(sys.cell_first('a\0b')=='a\0')
  local malformed='\255\128X';local pieces=sys.cell_partition(malformed,{1,2,3})
  assert(#pieces==3 and pieces[1][2]=='\255' and pieces[2][2]=='\128' and pieces[3][2]=='X')
end)
t.it("refuses ends that are not ends", function()
  for _,ends in ipairs{{1},{2,1},{5},{-1,3}}do assert(not pcall(sys.cell_partition,'abc',ends))end
  assert(not pcall(sys.cell_partition,'abc',false))
end)
return t.finish()
