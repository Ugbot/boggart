#include "renderer.h"
#include "termgrid.h"
#include "termrender.h"
#include <ft2build.h>
#include FT_FREETYPE_H
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(c) do{if(!(c)){fprintf(stderr,"line %d: %s\n",__LINE__,#c);exit(1);}}while(0)
static bool allocation_fails,face_fails;
static void *font_calloc(size_t n,size_t bytes){return allocation_fails ? NULL : calloc(n,bytes);}
static FT_Error font_face(FT_Library lib,const FT_Byte *bytes,FT_Long n,FT_Long index,FT_Face *face){
  return face_fails ? FT_Err_Invalid_Argument : FT_New_Memory_Face(lib,bytes,n,index,face);
}
#define calloc font_calloc
#define FT_New_Memory_Face font_face
#include "../../studio/src/renderer.c"
#include "../../studio/src/fontglyph.c"
#undef calloc
#undef FT_New_Memory_Face
static uint64_t atlas_hash(GlyphSet *set) {
  uint64_t hash=UINT64_C(14695981039346656037);
  CHECK(set->image);const unsigned char *bytes=(const unsigned char *)set->image->pixels;
  size_t n=(size_t)set->image->width*(size_t)set->image->height*sizeof(RenColor);
  for(size_t i=0;i<n;i++){hash^=bytes[i];hash*=UINT64_C(1099511628211);}return hash;
}
#ifndef _WIN32
#include <sys/stat.h>
/* Real style faces (BMUX-25). A "real bold" is manufactured from the bundled
 * regular by setting its OS/2 and head bold bits: the outlines stay regular, so
 * a variant that used the face as shipped draws exactly the regular's pixels,
 * and one that still emboldened it does not. The files go to a directory the
 * build owns and are rewritten on every run. */
static unsigned char *slurp(const char *path,size_t *len){
  FILE *fp=fopen(path,"rb");CHECK(fp);CHECK(fseek(fp,0,SEEK_END)==0);long n=ftell(fp);CHECK(n>0);
  CHECK(fseek(fp,0,SEEK_SET)==0);unsigned char *b=malloc((size_t)n);CHECK(b && fread(b,1,(size_t)n,fp)==(size_t)n);
  fclose(fp);*len=(size_t)n;return b;
}
static void spit(const char *path,const unsigned char *b,size_t n){
  FILE *fp=fopen(path,"wb");CHECK(fp && fwrite(b,1,n,fp)==n);fclose(fp);
}
static uint32_t be32(const unsigned char *p){return (uint32_t)p[0]<<24|(uint32_t)p[1]<<16|(uint32_t)p[2]<<8|p[3];}
static void put32(unsigned char *p,uint32_t v){p[0]=(unsigned char)(v>>24);p[1]=(unsigned char)(v>>16);p[2]=(unsigned char)(v>>8);p[3]=(unsigned char)v;}
static unsigned char *table(unsigned char *font,const char *tag){
  unsigned n=(unsigned)font[4]<<8|font[5];
  for(unsigned i=0;i<n;i++){unsigned char *r=font+12+16*i;if(!memcmp(r,tag,4))return font+be32(r+8);}
  return NULL;
}
static unsigned char *bolden(const unsigned char *src,size_t n){
  unsigned char *b=malloc(n);CHECK(b);memcpy(b,src,n);
  unsigned char *os2=table(b,"OS/2"),*head=table(b,"head");CHECK(os2 && head);
  unsigned sel=(unsigned)os2[62]<<8|os2[63];sel=(sel|32u)&~64u;os2[62]=(unsigned char)(sel>>8);os2[63]=(unsigned char)sel;
  head[45]|=1;return b;
}
/* Two fonts in one TrueType collection: the table offsets of each move by
 * where that font now starts in the file. */
static unsigned char *collect(const unsigned char *a,size_t an,const unsigned char *b,size_t bn,size_t *out){
  size_t oa=12+8,ob=(oa+an+3)&~(size_t)3;*out=ob+bn;
  unsigned char *c=calloc(1,*out);CHECK(c);memcpy(c,"ttcf",4);put32(c+4,0x00010000);put32(c+8,2);
  put32(c+12,(uint32_t)oa);put32(c+16,(uint32_t)ob);memcpy(c+oa,a,an);memcpy(c+ob,b,bn);
  size_t at[2]={oa,ob};
  for(int f=0;f<2;f++){unsigned char *font=c+at[f];unsigned n=(unsigned)font[4]<<8|font[5];
    for(unsigned i=0;i<n;i++){unsigned char *r=font+12+16*i;put32(r+8,be32(r+8)+(uint32_t)at[f]);}}
  return c;
}
static bool same_raster(RenFont *a,RenFont *b,unsigned cp){
  FT_UInt ga=FT_Get_Char_Index(a->faces[0].face,cp),gb=FT_Get_Char_Index(b->faces[0].face,cp);
  RawGlyph ra,rb;CHECK(render_glyph(a,a->faces[0].face,ga,0,&ra)==1 && render_glyph(b,b->faces[0].face,gb,0,&rb)==1);
  bool same=ra.w==rb.w && ra.h==rb.h && !memcmp(ra.bits,rb.bits,(size_t)ra.w*(size_t)ra.h);
  free(ra.bits);free(rb.bits);return same;
}
static void style_faces(const char *regular_path,const char *dir){
  mkdir(dir,0755);
  char reg[1024],bold[1024],ital[1024],ttc[1024];
  snprintf(reg,sizeof reg,"%s/Mono-Regular.ttf",dir);snprintf(bold,sizeof bold,"%s/Mono-Bold.ttf",dir);
  snprintf(ital,sizeof ital,"%s/Mono-Italic.ttf",dir);snprintf(ttc,sizeof ttc,"%s/Mono.ttc",dir);
  size_t n;unsigned char *regular=slurp(regular_path,&n),*bolder=bolden(regular,n);
  spit(reg,regular,n);spit(bold,bolder,n);
  /* A sibling that calls itself Italic but is not: ignored, italic stays synthetic. */
  spit(ital,regular,n);
  RenFont *base=ren_load_font(reg,16,NULL);CHECK(base);
  RenFont *b=ren_get_font_variant(base,REN_STYLE_BOLD);CHECK(b);
  CHECK(b->owns_data && b->data!=base->data && b->synth==0 && b->style==REN_STYLE_BOLD);
  CHECK(b->height==base->height && b->baseline==base->baseline && b->cell==base->cell);
  CHECK(same_raster(b,base,'H'));
  RenFont *i=ren_get_font_variant(base,REN_STYLE_ITALIC);CHECK(i);
  CHECK(!i->owns_data && i->data==base->data && i->synth==REN_STYLE_ITALIC && !same_raster(i,base,'H'));
  /* Bold-italic finds no BoldItalic file and synthesises both from the regular. */
  RenFont *bi=ren_get_font_variant(base,REN_STYLE_BOLD|REN_STYLE_ITALIC);CHECK(bi);
  CHECK(!bi->owns_data && bi->synth==(REN_STYLE_BOLD|REN_STYLE_ITALIC));
  /* The synthetic bold the bundled path gets is visibly not the real face. */
  RenFont *plain=ren_load_font(regular_path,16,NULL);CHECK(plain);
  RenFont *fake=ren_get_font_variant(plain,REN_STYLE_BOLD);CHECK(fake && fake->synth==REN_STYLE_BOLD && !same_raster(fake,base,'H'));
  ren_free_font(plain);ren_free_font(base);
  /* Inside a collection the bold subfont is found by its style bits. */
  size_t cn;unsigned char *c=collect(regular,n,bolder,n,&cn);spit(ttc,c,cn);
  base=ren_load_font(ttc,16,NULL);CHECK(base && base->faces[0].face->num_faces==2);
  b=ren_get_font_variant(base,REN_STYLE_BOLD);CHECK(b && b->face_index==1 && !b->owns_data && b->data==base->data && b->synth==0);
  CHECK(same_raster(b,base,'H') && b->cell==base->cell);
  i=ren_get_font_variant(base,REN_STYLE_ITALIC);CHECK(i && i->face_index==0 && i->synth==REN_STYLE_ITALIC);
  ren_free_font(base);free(regular);free(bolder);free(c);
}
#endif
int main(int argc,char **argv) {
  CHECK(argc==2 || argc==3);RenFont *base=ren_load_font(argv[1],16,NULL);CHECK(base);
  int width=ren_get_font_width(base,"Ag日é"),height=base->height;
  void *data=base->data;size_t bytes=base->datalen;
  allocation_fails=true;CHECK(!ren_get_font_variant(base,REN_STYLE_BOLD));allocation_fails=false;
  CHECK(base->data==data && base->datalen==bytes && ren_get_font_width(base,"Ag日é")==width);
  face_fails=true;CHECK(!ren_get_font_variant(base,REN_STYLE_ITALIC));face_fails=false;
  CHECK(ren_get_font_width(base,"Ag日é")==width);
  RenFont *fonts[4]={base,NULL,NULL,NULL};uint64_t hashes[4];
  for(unsigned flags=0;flags<4;flags++) {
    fonts[flags]=ren_get_font_variant(base,flags);CHECK(fonts[flags]);
    CHECK(fonts[flags]==ren_get_font_variant(base,flags));
    CHECK(fonts[flags]->data==data && fonts[flags]->datalen==bytes);
    CHECK(fonts[flags]->style==flags && fonts[flags]->height==height && fonts[flags]->cell==base->cell);
    CHECK(ren_get_font_width(fonts[flags],"Ag日é")==width);
    hashes[flags]=atlas_hash(get_glyphset(fonts[flags],'A',0));
    RenRect bounds=ren_get_text_bounds(fonts[flags],"Ag日é");CHECK(bounds.x<=0 && bounds.width>=width && bounds.height>=height);
    for(unsigned cp='!';cp<='~';cp++) {
      char text[2]={(char)cp,0};Glyph *glyph=&get_glyphset(fonts[flags],cp,0)->glyphs[cp];
      if(glyph->x1>glyph->x0 && glyph->y1>glyph->y0) {
        bounds=ren_get_text_bounds(fonts[flags],text);
        CHECK(bounds.x<=(int)floorf(glyph->xoff) && bounds.y<=(int)floorf(glyph->yoff));
        CHECK(bounds.x+bounds.width>=(int)ceilf(glyph->xoff+glyph->x1-glyph->x0));
        CHECK(bounds.y+bounds.height>=(int)ceilf(glyph->yoff+glyph->y1-glyph->y0));
      }
    }
  }
  for(unsigned a=0;a<4;a++)for(unsigned b=a+1;b<4;b++)CHECK(fonts[a]!=fonts[b] && hashes[a]!=hashes[b]);
  CHECK(ren_get_font_variant(fonts[1],REN_STYLE_ITALIC)==fonts[3]);
  ren_set_font_tab_width(base,23);
  CHECK(ren_get_font_tab_width(ren_get_font_variant(base,REN_STYLE_BOLD))==23);
  ren_set_font_tab_width(base,0);CHECK(ren_get_font_tab_width(ren_get_font_variant(base,REN_STYLE_BOLD))==0);
  /* FreeType faces and atlases must go before their single shared byte owner. */
  ren_free_font(base);
  RenFontOptions opt={REN_AA_GRAYSCALE,REN_HINT_SLIGHT,REN_STYLE_BOLD};
  base=ren_load_font(argv[1],16,&opt);CHECK(base);
  CHECK(ren_get_font_variant(base,0)==base && ren_get_font_variant(base,REN_STYLE_BOLD)==base);
  CHECK(ren_get_font_variant(base,REN_STYLE_ITALIC)->style==(REN_STYLE_BOLD|REN_STYLE_ITALIC));ren_free_font(base);
  base=ren_load_font(argv[1],16,NULL);CHECK(base);
  bterm *term=bterm_create(4,1,0,NULL,NULL);CHECK(term);
  const char *styled="\033[1;3mA";CHECK(bterm_feed(term,(const uint8_t *)styled,strlen(styled)));
  tg_row *row=tg_capture(term,lpage_visible(bterm_screen(term),0),4);CHECK(row);
  RenRect bounds={11,22,33,44},before=bounds;
  allocation_fails=true;CHECK(!tg_measure(row,base,8,16,&bounds));allocation_fails=false;
  CHECK(!memcmp(&before,&bounds,sizeof bounds));
  face_fails=true;CHECK(!tg_measure(row,base,8,16,&bounds));face_fails=false;
  CHECK(!memcmp(&before,&bounds,sizeof bounds));
  CHECK(tg_measure(row,base,8,16,&bounds));
  bterm_destroy(term);tg_release(row);ren_free_font(base);
  opt.style=REN_STYLE_UNDERLINE|REN_STYLE_STRIKETHROUGH;
  base=ren_load_font(argv[1],16,&opt);CHECK(base);
  base->underline=base->height+3;
  bounds=ren_get_text_bounds(base,"A");CHECK(bounds.y<=-3);
  CHECK(bounds.y+bounds.height>=base->baseline-base->height/6+base->underline);
  ren_free_font(base);
#ifndef _WIN32
  if(argc==3)style_faces(argv[1],argv[2]);
#endif
  puts("font variants: real style faces from collections and siblings, shared bytes/cache, stable metrics, styled atlases, failure recovery and teardown pass");return 0;
}
