-- Inline images on the attachment stream (BMUX-330). The server sends, with
-- each frame of a pane that has any, its placements, its kitty placeholder
-- runs and the metadata of every image they name, as images()/placeholders()/
-- image() return them; pixels go once per (serial, frame, version), base64,
-- within a byte budget per frame, and the rest follow in later frames.
--
-- Both ends keep the same set of pixels without telling each other: after
-- each frame, the frames of every image the frame names at its current
-- version, and nothing else. An animation's frames are therefore sent once a
-- version, not once a loop, and a deleted image is let go on both sides.
local b64=require 'b64';local json=require 'json'
local M={}
local MAX=9007199254740991
local LIMIT=4096 -- placements or runs in one frame
local FORMATS={rgba=true,png=true,jpeg=true,gif=true}
-- A frame's pixels are 64 MiB at most in the core (BT_IMAGE_MAX).
local MAX_PIXELS=64*1024*1024

local function placement_wire(g)
  return {serial=g.serial,id=g.id,placement=g.placement,format=g.format,width=g.width,height=g.height,
    frame=g.frame,frames=g.frames,version=g.version,row=g.row,col=g.col,columns=g.columns,rows=g.rows,
    display_width=g.display_width,display_height=g.display_height,cell_width=g.cell_width,cell_height=g.cell_height,z=g.z}
end
local function meta_wire(g)
  return {serial=g.serial,id=g.id,format=g.format,width=g.width,height=g.height,frame=g.frame,frames=g.frames,version=g.version}
end

-- Server: the images part of a frame for a reader that holds known (what
-- the last frame it was sent left it), or nil when the pane shows none.
-- top..bottom are the rows the reader holds (images() numbering); budget
-- bounds the base64 bytes added. Also returns what the reader will hold once
-- it has the frame, and whether pixels were held back for a later one.
function M.capture(term,known,top,bottom,budget)
  local list=term:images()
  local runs=term.placeholders and term:placeholders(top,bottom) or {}
  if #list==0 and #runs==0 then return nil,nil,false end
  local out={placements={},placeholders={},images={},data={}}
  local metas={}
  local function name(serial,g)
    if metas[serial]==nil then metas[serial]=g and meta_wire(g) or false end
    return metas[serial]
  end
  for i,g in ipairs(list)do if i<=LIMIT then out.placements[i]=placement_wire(g);name(g.serial,g)end end
  for i,r in ipairs(runs)do
    if i<=LIMIT and name(r.serial,term:image(r.serial))then
      out.placeholders[#out.placeholders+1]={serial=r.serial,id=r.id,placement=r.placement,row=r.row,col=r.col,
        columns=r.columns,source_row=r.source_row,source_col=r.source_col,grid_columns=r.grid_columns,grid_rows=r.grid_rows}
    end
  end
  known=known or {};local kept,spent,pending={},0,false
  for serial,meta in pairs(metas)do if meta then
    out.images[#out.images+1]=meta
    local had=known[serial];local frames={}
    if had and had.version==meta.version then for f in pairs(had.frames)do frames[f]=true end end
    kept[serial]={version=meta.version,frames=frames}
    if not frames[meta.frame]then
      local bytes=term:image_data(serial)
      local encoded=bytes and b64.encode(bytes)
      if encoded and spent+#encoded<=budget then
        spent=spent+#encoded;frames[meta.frame]=true
        out.data[#out.data+1]={serial=serial,frame=meta.frame,version=meta.version,base64=encoded}
      elseif encoded then pending=true end
    end
  end end
  table.sort(out.images,function(a,b)return a.serial<b.serial end)
  for key,v in pairs(out)do if #v==0 then out[key]=json.array end end
  return out,kept,pending
end

-- Client: validate a frame's images against what the reader already holds
-- (previous, as returned last time) and return the new holding. Raises on
-- anything malformed, like the rest of the replica.
local function need(ok,message)if not ok then error(message,0)end end
local function int(n,lo,hi)need(type(n)=='number' and n%1==0 and n>=lo and n<=hi,'invalid image integer');return n end
local function list(t,limit)
  need(type(t)=='table' and getmetatable(t)==nil,'invalid image list');local n=#t
  need(n<=limit,'image list limit exceeded')
  local count=0;for k in pairs(t)do need(math.type(k)=='integer' and k>=1 and k<=n,'sparse image list');count=count+1 end
  need(count==n,'sparse image list');return t
end
local function object(t)need(type(t)=='table' and getmetatable(t)==nil,'invalid image object');return t end
function M.validate(wire,previous,rows)
  if wire==nil then return nil end
  object(wire);previous=previous or {store={}}
  local metas,store={},{}
  for _,m in ipairs(list(wire.images,LIMIT))do
    object(m);need(FORMATS[m.format],'invalid image format')
    local meta={serial=int(m.serial,1,MAX),id=int(m.id,0,0xffffffff),format=m.format,width=int(m.width,1,16384),
      height=int(m.height,1,16384),frame=int(m.frame,1,MAX),frames=int(m.frames,1,MAX),version=int(m.version,0,MAX)}
    need(meta.frame<=meta.frames and not metas[meta.serial],'invalid image frame')
    metas[meta.serial]=meta
    local had=previous.store[meta.serial]
    store[meta.serial]={version=meta.version,frames=had and had.version==meta.version and had.frames or {}}
  end
  for _,d in ipairs(list(wire.data,LIMIT))do
    object(d);local held=store[int(d.serial,1,MAX)]
    need(held and held.version==int(d.version,0,MAX),'image data for an unnamed image')
    need(type(d.base64)=='string' and #d.base64<=MAX_PIXELS*4//3+4,'invalid image data')
    local bytes=b64.decode(d.base64);local meta=metas[d.serial]
    need(bytes and #bytes>0 and #bytes<=MAX_PIXELS,'invalid image data')
    need(meta.format~='rgba' or #bytes==meta.width*meta.height*4,'image data does not match its size')
    held.frames[int(d.frame,1,meta.frames)]=bytes
  end
  local placements,placeholders={},{}
  for i,g in ipairs(list(wire.placements,LIMIT))do
    object(g);local meta=metas[g.serial];need(meta,'placement of an unnamed image')
    placements[i]={serial=g.serial,id=meta.id,placement=int(g.placement,0,0xffffffff),format=meta.format,
      width=meta.width,height=meta.height,frame=meta.frame,frames=meta.frames,version=meta.version,
      row=int(g.row,-100000,rows),col=int(g.col,1,4096),columns=int(g.columns,1,65535),rows=int(g.rows,1,65535),
      display_width=int(g.display_width,1,1<<20),display_height=int(g.display_height,1,1<<20),
      cell_width=int(g.cell_width,1,4096),cell_height=int(g.cell_height,1,4096),z=int(g.z,-2147483648,2147483647)}
  end
  for i,r in ipairs(list(wire.placeholders,LIMIT))do
    object(r);need(metas[r.serial],'placeholder of an unnamed image')
    placeholders[i]={serial=r.serial,id=int(r.id,1,0xffffffff),placement=int(r.placement,0,0xffffff),
      row=int(r.row,-100000,rows),col=int(r.col,1,4096),columns=int(r.columns,1,4096),
      grid_columns=int(r.grid_columns,1,MAX),grid_rows=int(r.grid_rows,1,MAX),
      source_row=int(r.source_row,1,MAX),source_col=int(r.source_col,1,MAX)}
    need(placeholders[i].source_row<=placeholders[i].grid_rows and placeholders[i].source_col<=placeholders[i].grid_columns,'placeholder outside its grid')
  end
  return {placements=placements,placeholders=placeholders,metas=metas,store=store}
end
return M
