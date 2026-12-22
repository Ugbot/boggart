#include "termrender.h"
#include "fontglyph.h"
#include "boxdraw.h"
#include "fontshape.h"
#include <math.h>
#include <string.h>
static RenFont *cell_font(RenFont *font,const tg_cell *cell) {
  unsigned style=0;
  if(cell->style.attrs&LP_BOLD)style|=REN_STYLE_BOLD;
  if(cell->style.attrs&LP_ITALIC)style|=REN_STYLE_ITALIC;
  return ren_get_font_variant(font,style);
}
bool tg_measure(const tg_row *row,RenFont *font,int cw,int ch,RenRect *bounds) {
  int left=0,right=(int)row->columns*cw,top=ch<3 ? ch-3 : 0,bottom=ch;
  for(uint32_t i=0;i<row->columns;i++) {
    const tg_cell *cell=&row->cells[i];
    if(cell->width && cell->length) {
      RenFont *variant=cell_font(font,cell);if(!variant)return false;
      RenRect ink;
      if(!ren_get_cluster_bounds(variant,tg_text(row,cell),cell->length,cell->width*cw,&ink))return false;
      int x=(int)i*cw+ink.x,end=x+ink.width;
      if(x<left)left=x;if(end>right)right=end;
      if(ink.y<top)top=ink.y;if(ink.y+ink.height>bottom)bottom=ink.y+ink.height;
    }
  }
  *bounds=(RenRect){left,top,right-left+1,bottom-top};return true;
}
static RenColor resolve(uint32_t value,const tg_theme *theme,bool bold,RenColor fallback) {
  if(!value)return fallback;
  if(value&LP_COLOR_RGB)return (RenColor){.r=(uint8_t)(value>>16),.g=(uint8_t)(value>>8),.b=(uint8_t)value,.a=255};
  unsigned index=value&255;
  if(index<16)return theme->palette[bold && index<8 ? index+8 : index];
  if(index>=232){uint8_t level=(uint8_t)(8+(index-232)*10);return (RenColor){.r=level,.g=level,.b=level,.a=255};}
  static const uint8_t cube[]={0,95,135,175,215,255};unsigned n=index-16;
  return (RenColor){.r=cube[n/36],.g=cube[n/6%6],.b=cube[n%6],.a=255};
}
static void colors(const tg_cell *cell,const tg_theme *theme,RenColor *fg,RenColor *bg,RenColor *line) {
  bool bold=(cell->style.attrs&LP_BOLD)!=0;
  *fg=resolve(cell->style.fg,theme,bold,bold ? theme->palette[15] : theme->foreground);
  *bg=resolve(cell->style.bg,theme,false,(RenColor){0});
  if(cell->style.attrs&LP_INVERSE){RenColor previous=*fg;*fg=cell->style.bg ? *bg : theme->background;*bg=previous;}
  if(cell->style.attrs&LP_FAINT){fg->r/=2;fg->g/=2;fg->b/=2;}
  *line=resolve(cell->style.underline,theme,false,*fg);
}
/* A ligature run is made of single-cell printable ASCII cells with one style:
 * a style change, a wide or empty cell, or anything outside ASCII ends it, as
 * in other terminals, so a substitution never spans a colour change. */
static bool ligature_cell(const tg_row *row,const tg_cell *cell) {
  if(cell->width!=1 || cell->length!=1 || (cell->style.attrs&LP_INVISIBLE))return false;
  unsigned char c=(unsigned char)tg_text(row,cell)[0];
  return c>0x20 && c<0x7f;
}
/* Shape cells [start,start+count) with the style's primary face and, when the
 * font substituted anything, draw the run's glyphs, each anchored to the cell
 * of the cluster it came from so the grid never drifts. False (nothing drawn)
 * leaves the cells to the ordinary per-cell path. */
static bool draw_ligature_run(const tg_row *row,uint32_t start,unsigned count,RenFont *font,
                              const tg_theme *theme,double x,int y,int cw) {
  static FontShapeRun run;
  const tg_cell *first=&row->cells[start];
  RenFont *variant=cell_font(font,first);FontShape *shape=NULL;
  if(!variant || !ren_font_face_shape(variant,0,&shape) || !shape)return false;
  uint32_t scalars[FONT_SHAPE_SCALARS];
  for(unsigned i=0;i<count;i++)scalars[i]=(unsigned char)tg_text(row,&row->cells[start+i])[0];
  if(!fontshape_run(shape,scalars,count,&run))return false;
  bool substituted=run.count!=count;
  for(unsigned i=0;i<run.count && !substituted;i++) {
    uint32_t nominal;
    if(run.glyphs[i].cluster>=count || !fontshape_nominal(shape,scalars[run.glyphs[i].cluster],&nominal))return false;
    substituted=run.glyphs[i].id!=nominal;
  }
  if(!substituted)return false;
  RenColor fg,bg,line;colors(first,theme,&fg,&bg,&line);
  uint8_t intensity=first->style.attrs&LP_FAINT ? 127 : 255;
  int dark=ren_glyph_slot(0,fg);
  for(unsigned i=0;i<run.count;i++) {
    const FontShapeGlyph *g=&run.glyphs[i];
    if(g->cluster>=count)return false;
    float px=(float)(x+(double)(start+g->cluster)*cw)+g->cell_x;
    float origin=floorf(px);int phase=(int)((px-origin)*REN_GLYPH_PHASES);
    if(phase<0)phase=0;if(phase>=REN_GLYPH_PHASES)phase=REN_GLYPH_PHASES-1;
    RenGlyph glyph;
    if(!ren_font_glyph_id(variant,0,g->id,phase+dark,&glyph))continue;
    if(glyph.x1>glyph.x0 && glyph.y1>glyph.y0)ren_draw_glyph_intensity(glyph,origin,(float)y+g->y,1,fg,intensity);
  }
  return true;
}
/* A kitty Unicode placeholder (U+10EEEE, BMUX-330) is a slot for an image
 * the view draws over the grid; its marks and colours are the image's
 * coordinates, not text, so the cell shows only its background. */
static bool image_placeholder(const tg_row *row,const tg_cell *cell) {
  return cell->length>=4 && !memcmp(tg_text(row,cell),"\xF4\x8E\xBB\xAE",4);
}
void tg_draw(const tg_row *row,RenFont *font,const tg_theme *theme,double x,int y,int cw,int ch) {
  for(uint32_t i=0;i<row->columns;i++){
    RenColor fg,bg,line;colors(&row->cells[i],theme,&fg,&bg,&line);
    if(bg.a)ren_draw_rect((RenRect){(int)(x+(double)i*cw),y,cw,ch},bg);
  }
  /* Cells whose glyphs a ligature run already drew; decorations still follow
   * per cell below. Rows are at most 4096 columns (tg_capture). */
  uint8_t shaped[4096];bool any=false;
  if(theme->ligatures && row->columns<=sizeof shaped) {
    memset(shaped,0,row->columns);
    for(uint32_t i=0;i<row->columns;) {
      if(!ligature_cell(row,&row->cells[i])){i++;continue;}
      uint32_t end=i+1;
      while(end<row->columns && end-i<FONT_SHAPE_SCALARS && ligature_cell(row,&row->cells[end])
        && !memcmp(&row->cells[end].style,&row->cells[i].style,sizeof row->cells[i].style))end++;
      if(end-i>1 && draw_ligature_run(row,i,end-i,font,theme,x,y,cw)){memset(shaped+i,1,end-i);any=true;}
      i=end;
    }
  }
  for(uint32_t i=0;i<row->columns;i++){
    const tg_cell *cell=&row->cells[i];if(!cell->width || image_placeholder(row,cell))continue;
    RenColor fg,bg,line;colors(cell,theme,&fg,&bg,&line);int px=(int)(x+(double)i*cw),width=cell->width*cw;
    if(cell->length && !(cell->style.attrs&LP_INVISIBLE) && !(any && shaped[i])){
      RenFont *variant=cell_font(font,cell);
      if(variant && !boxdraw_cluster(tg_text(row,cell),cell->length,px,y,width,ch,ren_font_metrics(font).underline,fg))
        ren_draw_cluster_intensity(variant,tg_text(row,cell),cell->length,px,y,width,fg,
        cell->style.attrs&LP_FAINT ? 127 : 255);
    }
    unsigned underline=(cell->style.attrs&LP_UNDERLINE_MASK)>>LP_UNDERLINE_SHIFT;
    if(underline){
      if(underline==3){for(int dx=0;dx<width;dx++){int wave=dx%4-2;if(wave<0)wave=-wave;ren_draw_rect((RenRect){px+dx,y+ch-3+wave,1,1},line);}}
      else if(underline==4 || underline==5){int span=underline==4 ? 1 : 3;for(int dx=0;dx<width;dx+=span+1)ren_draw_rect((RenRect){px+dx,y+ch-1,span<width-dx ? span : width-dx,1},line);}
      else ren_draw_rect((RenRect){px,y+ch-1,width,1},line);
      if(underline==2)ren_draw_rect((RenRect){px,y+ch-3,width,1},line);
    }
    if(cell->style.attrs&LP_STRIKE)ren_draw_rect((RenRect){px,y+ch/2,width,1},fg);
    if(cell->style.attrs&LP_OVERLINE)ren_draw_rect((RenRect){px,y,width,1},fg);
  }
}
